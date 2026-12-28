#pragma once

#include "../shared/webview_output.h"
#include <webkit2/webkit2.h>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <vector>

namespace electrobun {

// WebKitGTK 4.1 exposes a viewport snapshot, but no PDF byte sink.
// Its modal print dialog also submits automatically on acceptance, without
// a cancellation handle for navigation while the dialog is open.
class WebKitOutput {
public:
    static constexpr uint32_t capabilities = 4;

    // Track the main resource independently of optional lifecycle observers.
    // A reload may reuse the URI but cannot reuse our retained resource.
    void watch(WebKitWebView* page) {
        g_signal_connect(page, "load-changed", G_CALLBACK(changed), this);
        g_signal_connect(page, "load-failed", G_CALLBACK(failed), this);
        g_signal_connect(page, "web-process-terminated", G_CALLBACK(terminated), this);
        g_signal_connect(page, "destroy", G_CALLBACK(destroyed), this);
    }

    void detach(WebKitWebView* page) {
        g_signal_handlers_disconnect_by_data(page, this);
        retire();
    }

    // View removal can begin off the GTK thread. Block new submissions before
    // the deferred widget destruction and retire the token without waiting.
    void retire() {
        uint64_t token;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            retired_ = true;
            token = token_;
        }
        cancel(token);
    }

    static void cancel(uint64_t token) {
        auto job = take(token);
        if (!job) return;
        g_cancellable_cancel(job->cancel);
        job->done(token, 3, nullptr, 0);
    }

    static void stop() {
        std::map<uint64_t, std::shared_ptr<Job>> active;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            active.swap(jobs_);
        }
        for (auto& [token, job] : active) {
            g_cancellable_cancel(job->cancel);
            job->done(token, 3, nullptr, 0);
        }
    }

    uint32_t queryCapabilities(WebKitWebView* page, uint32_t* out) const {
        if (!out) return 5;
        const auto status = available(page);
        *out = status ? 0 : capabilities;
        return status;
    }

    uint32_t document(WebKitWebView* page, uint64_t* out) const {
        if (!out) return 5;
        *out = 0;
        if (auto status = available(page)) return status;
        if (!document_ || !webkit_web_view_get_main_resource(page) ||
            webkit_web_view_is_loading(page)) return 8;
        *out = document_;
        return 0;
    }

    uint32_t start(WebKitWebView* page, uint32_t kind, const EBPageSettings* settings,
                   uint64_t token, EBWebviewOutputDone done, uint64_t expected = 0) {
        if (!token || !done) return 5;
        if (kind != capabilities || settings) return 1;
        if (auto status = available(page)) return status;
        auto* resource = webkit_web_view_get_main_resource(page);
        const auto current = document_;
        if (!current || !resource || webkit_web_view_is_loading(page)) return expected ? 3 : 8;
        if (expected && expected != current) return 3;
        auto* widget = GTK_WIDGET(page);
        const auto scale = gtk_widget_get_scale_factor(widget);
        if (!bounded(int64_t(gtk_widget_get_allocated_width(widget)) * scale,
                     int64_t(gtk_widget_get_allocated_height(widget)) * scale)) return 4;
        std::shared_ptr<Job> job;
        std::unique_ptr<Request> request;
        try {
            job = std::make_shared<Job>(token, done);
            // Recheck after preparation in the same GTK dispatch as submission.
            if (webkit_web_view_is_loading(page) || webkit_web_view_get_main_resource(page) != resource ||
                document_ != current) return expected ? 3 : 8;
            request.reset(new Request{job, WEBKIT_WEB_RESOURCE(g_object_ref(resource))});
            std::lock_guard<std::mutex> lock(mutex_);
            if (retired_) return 6;
            if (jobs_.count(token_) || !jobs_.emplace(token, job).second) return 8;
            token_ = token;
        } catch (const std::bad_alloc&) {
            return 4;
        }
        webkit_web_view_get_snapshot(page, WEBKIT_SNAPSHOT_REGION_VISIBLE,
                                     WEBKIT_SNAPSHOT_OPTIONS_NONE, job->cancel, captured, request.release());
        return 0;
    }

private:
    struct Job {
        uint64_t token;
        EBWebviewOutputDone done;
        GCancellable* cancel = g_cancellable_new();
        Job(uint64_t id, EBWebviewOutputDone callback) : token(id), done(callback) {}
        ~Job() { g_object_unref(cancel); }
    };
    struct Request {
        std::shared_ptr<Job> job;
        WebKitWebResource* resource;
        ~Request() { g_object_unref(resource); }
    };
    struct Encode {
        std::shared_ptr<Job> job;
        cairo_surface_t* image;
        std::vector<uint8_t> bytes;
        ~Encode() { cairo_surface_destroy(image); }
    };

    uint64_t document_ = 0;
    bool retired_ = false;
    uint64_t token_ = 0;
    inline static std::mutex mutex_;
    inline static std::map<uint64_t, std::shared_ptr<Job>> jobs_;

    // Check the surface before offering Save As and again at submission.
    // Hiding an ancestor unmaps the widget but leaves its document intact.
    uint32_t available(WebKitWebView* page) const {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (retired_) return 6;
        }
        return gtk_widget_get_mapped(GTK_WIDGET(page)) ? 0 : 1;
    }

    // Only one of cancel, worker completion or shutdown may claim a token.
    // Never call Core or WebKit under this lock.
    static std::shared_ptr<Job> take(uint64_t token, Job* expected = nullptr) {
        if (!token) return {};
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = jobs_.find(token);
        if (it == jobs_.end() || (expected && it->second.get() != expected)) return {};
        auto job = std::move(it->second);
        jobs_.erase(it);
        return job;
    }

    void invalidate() {
        document_ = 0;
        cancel(token_);
    }

    static void changed(WebKitWebView*, WebKitLoadEvent event, gpointer data) {
        auto& self = *static_cast<WebKitOutput*>(data);
        if (event == WEBKIT_LOAD_STARTED || event == WEBKIT_LOAD_COMMITTED) {
            self.document_ = event == WEBKIT_LOAD_COMMITTED ? nextOutputDocument() : 0;
            cancel(self.token_);
        }
    }

    static gboolean failed(WebKitWebView*, WebKitLoadEvent, const gchar*, GError*, gpointer data) {
        static_cast<WebKitOutput*>(data)->invalidate();
        return FALSE;
    }
    static void terminated(WebKitWebView*, WebKitWebProcessTerminationReason, gpointer data) {
        static_cast<WebKitOutput*>(data)->invalidate();
    }
    static void destroyed(GtkWidget*, gpointer data) {
        static_cast<WebKitOutput*>(data)->retire();
    }

    static bool bounded(int64_t w, int64_t h) {
        return w > 0 && h > 0 && w <= 16384 && h <= 16384 && w * h <= 64 * 1024 * 1024;
    }

    static cairo_status_t append(void* data, const unsigned char* bytes, unsigned int length) {
        auto& work = *static_cast<Encode*>(data);
        if (g_cancellable_is_cancelled(work.job->cancel) ||
            length > 32u * 1024 * 1024 - work.bytes.size()) return CAIRO_STATUS_WRITE_ERROR;
        try {
            work.bytes.insert(work.bytes.end(), bytes, bytes + length);
        } catch (const std::bad_alloc&) {
            return CAIRO_STATUS_NO_MEMORY;
        }
        return CAIRO_STATUS_SUCCESS;
    }

    static void encode(GTask* task, gpointer, gpointer data, GCancellable*) {
        std::unique_ptr<Encode> work(static_cast<Encode*>(data));
        const bool ok = cairo_surface_write_to_png_stream(work->image, append, work.get()) ==
                            CAIRO_STATUS_SUCCESS && !work->bytes.empty();
        if (auto job = take(work->job->token, work->job.get())) {
            job->done(job->token, ok ? 0 : 4, ok ? work->bytes.data() : nullptr,
                      ok ? static_cast<uint32_t>(work->bytes.size()) : 0);
        }
        g_task_return_boolean(task, ok);
    }

    static void captured(GObject* source, GAsyncResult* result, gpointer data) {
        std::unique_ptr<Request> request(static_cast<Request*>(data));
        auto* page = WEBKIT_WEB_VIEW(source);
        auto& job = *request->job;
        std::unique_ptr<cairo_surface_t, decltype(&cairo_surface_destroy)> image(
            webkit_web_view_get_snapshot_finish(page, result, nullptr), cairo_surface_destroy);
        if (g_cancellable_is_cancelled(job.cancel)) return;
        const bool same = webkit_web_view_get_main_resource(page) == request->resource &&
                          !webkit_web_view_is_loading(page);
        if (!same || !image || cairo_surface_status(image.get()) != CAIRO_STATUS_SUCCESS ||
            cairo_surface_get_type(image.get()) != CAIRO_SURFACE_TYPE_IMAGE ||
            !bounded(cairo_image_surface_get_width(image.get()), cairo_image_surface_get_height(image.get()))) {
            if (take(job.token, &job)) job.done(job.token, same ? 4 : 3, nullptr, 0);
            return;
        }

        // Transfer the standalone Cairo image to GLib's worker pool. No GTK
        // objects or references to the wrapper view cross this boundary.
        auto* work = new (std::nothrow) Encode{request->job, image.release(), {}};
        if (!work) {
            if (take(job.token, &job)) job.done(job.token, 4, nullptr, 0);
            return;
        }
        auto* task = g_task_new(nullptr, nullptr, nullptr, nullptr);
        g_task_set_task_data(task, work, nullptr);
        g_task_run_in_thread(task, encode);
        g_object_unref(task);
    }
};
} // namespace electrobun
