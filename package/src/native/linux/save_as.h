#pragma once

#include "native_file_dialog.h"
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>

namespace electrobun {

// Calls can arrive from arbitrary SDK threads. Only the GTK thread resolves
// a window, touches the chooser, or takes a request out of the pending map.
class LinuxSaveAs {
public:
    using Done = void (*)(uint64_t, uint32_t, const char*);
    using Resolve = uint32_t (*)(void*, uint32_t, GtkWindow**);
    enum Result : uint32_t {
        ok = 0, unavailable = 1, cancelled = 3, failed = 4, invalidArgument = 5,
        invalidHandle = 6, wouldBlock = 8, closed = 9,
    };

    explicit LinuxSaveAs(Resolve resolve) : resolve_(resolve) {}

    uint32_t start(void* owner, uint32_t id, const char* folder, const char* name,
                   const char* extensions, uint64_t token, Done done) {
        if (!owner || !id) return invalidHandle;
        if (!done || !folder || !name || !extensions ||
            !g_utf8_validate(folder, -1, nullptr) || !g_utf8_validate(name, -1, nullptr) ||
            !g_utf8_validate(extensions, -1, nullptr) || (*folder && !g_path_is_absolute(folder)) ||
            g_str_equal(name, ".") || g_str_equal(name, "..") || g_strstr_len(name, -1, "/"))
            return invalidArgument;
        std::lock_guard lock(mutex_);
        if (stopped_) return closed;
        for (const auto& [key, pending] : requests_) {
            if (key == token || pending->id == id) return wouldBlock;
        }
        auto request = std::make_shared<Request>(this, owner, id, folder, name, extensions, token, done);
        requests_.emplace(token, request);
        scheduleLocked(*request);
        return ok;
    }

    void cancel(uint64_t token) {
        std::lock_guard lock(mutex_);
        auto it = requests_.find(token);
        if (it == requests_.end() || it->second->cancel) return;
        it->second->cancel = true;
        scheduleLocked(*it->second);
    }

    // Run before the GTK event loop quits, including requests not yet shown.
    void stop() {
        std::unique_lock lock(mutex_);
        stopped_ = true;
        while (!requests_.empty()) {
            auto request = requests_.begin()->second;
            lock.unlock();
            finish(*request, closed);
            lock.lock();
        }
    }

private:
    struct Request {
        LinuxSaveAs* controller;
        void* raw;
        uint32_t id;
        std::string folder, name, extensions;
        uint64_t token;
        Done done;
        guint source = 0;
        bool cancel = false;
        GtkWindow* owner = nullptr;
        std::unique_ptr<LinuxNativeFileDialog> dialog;

        Request(LinuxSaveAs* controller, void* raw, uint32_t id, const char* folder, const char* name,
                const char* extensions, uint64_t token, Done done)
            : controller(controller), raw(raw), id(id), folder(folder), name(name),
              extensions(extensions), token(token), done(done) {}
    };
    Resolve resolve_;
    std::mutex mutex_;
    bool stopped_ = false;
    std::map<uint64_t, std::shared_ptr<Request>> requests_;

    static void scheduleLocked(Request& request) {
        if (request.source) return;
        request.source = g_idle_add_full(G_PRIORITY_DEFAULT, [](gpointer data) -> gboolean {
            auto& r = *static_cast<Request*>(data);
            auto& self = *r.controller;
            std::unique_lock lock(self.mutex_);
            auto keepAlive = self.requests_.at(r.token);
            r.source = 0;
            bool cancel = r.cancel;
            lock.unlock();
            if (cancel) self.finish(r, cancelled);
            else self.show(r);
            return G_SOURCE_REMOVE;
        }, &request, nullptr);
    }

    void show(Request& r) {
        const uint32_t status = resolve_(r.raw, r.id, &r.owner);
        if (status != ok) return finish(r, status);
        if (!r.owner || gtk_widget_in_destruction(GTK_WIDGET(r.owner))) return finish(r, invalidHandle);
        r.dialog = std::make_unique<LinuxNativeFileDialog>(
            "Save As", r.owner, GTK_FILE_CHOOSER_ACTION_SAVE, "_Save");
        if (!r.dialog->valid()) return finish(r, unavailable);
        GtkFileChooser* chooser = r.dialog->chooser();
        gtk_file_chooser_set_local_only(chooser, TRUE);
        gtk_file_chooser_set_do_overwrite_confirmation(chooser, TRUE);
        if (!r.folder.empty()) {
            gchar* path = g_filename_from_utf8(r.folder.c_str(), -1, nullptr, nullptr, nullptr);
            bool accepted = path && gtk_file_chooser_set_current_folder(chooser, path);
            g_free(path);
            if (!accepted) return finish(r, failed);
        }
        r.dialog->setCurrentName(r.name.c_str());
        if (!r.extensions.empty()) {
            GtkFileFilter* filter = gtk_file_filter_new();
            gtk_file_filter_set_name(filter, "Allowed files");
            gchar** list = g_strsplit(r.extensions.c_str(), ",", -1);
            for (gchar** item = list; *item; ++item) {
                const std::string pattern = std::string("*.") + *item;
                gtk_file_filter_add_pattern(filter, pattern.c_str());
            }
            g_strfreev(list);
            r.dialog->addFilter(filter);
        }
        g_signal_connect(r.owner, "destroy", G_CALLBACK(ownerDestroyed), &r);
        g_signal_connect(r.dialog->nativeDialog(), "response", G_CALLBACK(response), &r);
        gtk_native_dialog_show(GTK_NATIVE_DIALOG(r.dialog->nativeDialog()));
    }

    static void ownerDestroyed(GtkWidget*, gpointer data) {
        auto& r = *static_cast<Request*>(data);
        r.controller->finish(r, closed);
    }

    static void response(GtkNativeDialog* dialog, gint responseId, gpointer data) {
        auto& r = *static_cast<Request*>(data);
        if (responseId == GTK_RESPONSE_CANCEL || responseId == GTK_RESPONSE_DELETE_EVENT)
            return r.controller->finish(r, cancelled);
        if (responseId != GTK_RESPONSE_ACCEPT) return r.controller->finish(r, failed);
        gchar* filename = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
        gchar* path = filename && g_path_is_absolute(filename)
            ? g_filename_to_utf8(filename, -1, nullptr, nullptr, nullptr) : nullptr;
        g_free(filename);
        r.controller->finish(r, path ? ok : failed, path);
        g_free(path);
    }

    // GTK 3's local chooser runs its overwrite question in a nested main
    // loop and calls gtk_widget_destroy again after that loop returns.
    // Cancelling the chooser destroys its children immediately. Keep the
    // prompt alive until GTK has unwound, without answering it ourselves.
    static void holdOverwritePrompt(GtkWindow* owner) {
        GtkWidget* prompt = gtk_grab_get_current();
        if (!GTK_IS_MESSAGE_DIALOG(prompt)) return;
        GtkWindow* chooser = gtk_window_get_transient_for(GTK_WINDOW(prompt));
        if (!GTK_IS_FILE_CHOOSER_DIALOG(chooser) || gtk_window_get_transient_for(chooser) != owner) return;
        g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, [](gpointer) -> gboolean {
            return G_SOURCE_REMOVE;
        }, g_object_ref(prompt), g_object_unref);
    }

    void finish(Request& r, uint32_t status, const char* path = nullptr) {
        std::unique_lock lock(mutex_);
        auto it = requests_.find(r.token);
        if (it == requests_.end() || it->second.get() != &r) return;
        auto keepAlive = std::move(it->second);
        requests_.erase(it);
        if (stopped_) status = closed;
        else if (r.cancel) status = cancelled;
        lock.unlock();
        // Retire and disconnect before any GTK or SDK re-entry.
        if (r.source) g_source_remove(r.source);
        if (r.owner) g_signal_handlers_disconnect_by_data(r.owner, &r);
        if (r.dialog && r.dialog->valid()) {
            auto* dialog = r.dialog->nativeDialog();
            g_signal_handlers_disconnect_by_data(dialog, &r);
            if (gtk_native_dialog_get_visible(GTK_NATIVE_DIALOG(dialog))) holdOverwritePrompt(r.owner);
            gtk_native_dialog_hide(GTK_NATIVE_DIALOG(dialog));
        }
        r.done(r.token, status, status == ok ? path : nullptr);
    }
};

} // namespace electrobun
