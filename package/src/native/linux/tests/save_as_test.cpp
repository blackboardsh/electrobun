#include "../save_as.h"

#include <cassert>
#include <filesystem>
#include <fstream>
#include <functional>
#include <thread>

namespace {
using Dialog = electrobun::LinuxSaveAs;
GtkWindow* parent = nullptr;
unsigned calls = 0;
uint64_t token = 0;
uint32_t result = 0;
std::string path;

void done(uint64_t t, uint32_t status, const char* value) {
    assert((status == Dialog::ok) == (value != nullptr));
    ++calls;
    token = t;
    result = status;
    path = value ? value : "";
}

template<typename Predicate>
void waitFor(Predicate predicate) {
    const auto deadline = g_get_monotonic_time() + 5000000;
    do {
        g_main_context_iteration(nullptr, FALSE);
        if (predicate()) return;
        g_usleep(1000);
    } while (g_get_monotonic_time() < deadline);
    g_error("Timed out waiting for GTK save dialog (calls=%u, last token=%lu)", calls,
            static_cast<unsigned long>(token));
}

void expect(uint64_t t, uint32_t status) {
    waitFor([&] { return token == t; });
    assert(result == status);
}

// The test runs GTK's local fallback on a private X server so we can inspect
// and answer the same dialog GTK would present, with no desktop automation.
GtkWidget* findDialog(GType type) {
    GList* windows = gtk_window_list_toplevels();
    GtkWidget* found = nullptr;
    for (GList* p = windows; p; p = p->next) {
        if (G_TYPE_CHECK_INSTANCE_TYPE(p->data, type) && gtk_widget_get_visible(GTK_WIDGET(p->data))) {
            found = GTK_WIDGET(p->data);
            break;
        }
    }
    g_list_free(windows);
    return found;
}

GtkWidget* visibleChooser() {
    GtkWidget* chooser = nullptr;
    waitFor([&] { return (chooser = findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG)) != nullptr; });
    return chooser;
}

void waitForPath(GtkFileChooser* chooser, const std::string& expected) {
    waitFor([&] {
        gchar* choice = gtk_file_chooser_get_filename(chooser);
        bool ready = choice && std::string(choice) == expected;
        g_free(choice);
        return ready;
    });
}

void confirmOverwrite(GtkWidget* dialog, const std::function<void(GtkDialog*)>& respond) {
    bool prompted = false;
    std::function<void(GtkDialog*)> action = [&](GtkDialog* prompt) {
        prompted = true;
        respond(prompt);
    };
    g_timeout_add(10, [](gpointer data) -> gboolean {
        auto* prompt = findDialog(GTK_TYPE_MESSAGE_DIALOG);
        if (!prompt) return G_SOURCE_CONTINUE;
        (*static_cast<std::function<void(GtkDialog*)>*>(data))(GTK_DIALOG(prompt));
        return G_SOURCE_REMOVE;
    }, &action);
    gtk_dialog_response(GTK_DIALOG(dialog), GTK_RESPONSE_ACCEPT);
    waitFor([&] { return prompted && !findDialog(GTK_TYPE_MESSAGE_DIALOG); });
}
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    assert(argc == 2);
    const std::string dir = std::filesystem::canonical(argv[1]);
    parent = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    gtk_widget_show(GTK_WIDGET(parent));
    Dialog dialogs([](void* raw, uint32_t id, GtkWindow** out) -> uint32_t {
        if (id == 2) return Dialog::unavailable;
        if (raw != parent || id != 1) return Dialog::invalidHandle;
        *out = parent;
        return Dialog::ok;
    });
    auto open = [&](uint64_t t) {
        return dialogs.start(parent, 1, dir.c_str(), "notes.txt", "txt,tar.gz", t, done);
    };
    assert(dialogs.start(nullptr, 1, "", "", "", 1, done) == Dialog::invalidHandle);
    assert(dialogs.start(parent, 1, "", "../invalid", "", 1, done) == Dialog::invalidArgument);
    assert(dialogs.start(reinterpret_cast<void*>(1), 1, "", "", "", 1, done) == Dialog::ok);
    assert(!calls);
    expect(1, Dialog::invalidHandle);
    assert(dialogs.start(parent, 2, "", "", "", 2, done) == Dialog::ok);
    expect(2, Dialog::unavailable);

    std::thread worker([&] {
        assert(open(3) == Dialog::ok);
        assert(open(30) == Dialog::wouldBlock);
        dialogs.cancel(3);
        dialogs.cancel(3);
    });
    worker.join();
    expect(3, Dialog::cancelled);
    assert(!findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG));

    std::thread start([&] {
        std::string name = "café,文.txt";
        assert(dialogs.start(parent, 1, dir.c_str(), name.c_str(), "txt,tar.gz", 4, done) == Dialog::ok);
        name.assign("stale");
    });
    start.join();
    auto* dialog = visibleChooser();
    assert(gtk_window_get_transient_for(GTK_WINDOW(dialog)) == parent);
    assert(gtk_window_get_modal(GTK_WINDOW(dialog)));
    auto* chooser = GTK_FILE_CHOOSER(dialog);
    assert(gtk_file_chooser_get_action(chooser) == GTK_FILE_CHOOSER_ACTION_SAVE);
    assert(gtk_file_chooser_get_do_overwrite_confirmation(chooser));
    gchar* current = gtk_file_chooser_get_current_name(chooser);
    assert(current && std::string(current) == "café,文.txt");
    g_free(current);
    GtkFileFilter* filter = gtk_file_chooser_get_filter(chooser);
    assert(filter);
    GtkFileFilterInfo info{};
    info.contains = GTK_FILE_FILTER_DISPLAY_NAME;
    info.display_name = "backup.tar.gz";
    assert(gtk_file_filter_filter(filter, &info));
    info.display_name = "other.pdf";
    assert(!gtk_file_filter_filter(filter, &info));
    waitForPath(chooser, dir + "/café,文.txt");
    gtk_dialog_response(GTK_DIALOG(dialog), GTK_RESPONSE_ACCEPT);
    expect(4, Dialog::ok);
    assert(path == dir + "/café,文.txt" && !std::filesystem::exists(path));

    // A real existing file must trigger GTK's own overwrite prompt before
    // completion. Rejecting the prompt must leave the chooser open.
    const auto existing = dir + "/notes.txt";
    assert(!std::filesystem::exists(existing));
    std::ofstream(existing) << "original";
    assert(open(40) == Dialog::ok);
    dialog = visibleChooser();
    waitForPath(GTK_FILE_CHOOSER(dialog), existing);
    confirmOverwrite(dialog, [](GtkDialog* prompt) { gtk_dialog_response(prompt, GTK_RESPONSE_CANCEL); });
    assert(calls == 4 && findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG) == dialog);
    confirmOverwrite(dialog, [&](GtkDialog*) { dialogs.cancel(40); });
    expect(40, Dialog::cancelled);
    assert(!findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG));
    std::string contents;
    std::ifstream(existing) >> contents;
    assert(contents == "original");
    std::filesystem::remove(existing);

    assert(open(41) == Dialog::ok);
    gtk_dialog_response(GTK_DIALOG(visibleChooser()), GTK_RESPONSE_REJECT);
    expect(41, Dialog::failed);

    assert(open(5) == Dialog::ok);
    gtk_dialog_response(GTK_DIALOG(visibleChooser()), GTK_RESPONSE_CANCEL);
    expect(5, Dialog::cancelled);

    assert(open(6) == Dialog::ok);
    visibleChooser();
    std::thread cancel([&] { dialogs.cancel(6); });
    cancel.join();
    expect(6, Dialog::cancelled);
    assert(!findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG));

    assert(open(7) == Dialog::ok);
    visibleChooser();
    gtk_widget_destroy(GTK_WIDGET(parent));
    expect(7, Dialog::closed);
    assert(!findDialog(GTK_TYPE_FILE_CHOOSER_DIALOG));
    parent = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    assert(open(8) == Dialog::ok);
    dialogs.stop();
    assert(open(9) == Dialog::closed);
    expect(8, Dialog::closed);
    gtk_widget_destroy(GTK_WIDGET(parent));
    assert(calls == 10);
    g_print("PASS asynchronous GTK Save As\n");
}
