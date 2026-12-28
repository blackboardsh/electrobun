// Exercise the real wrapper parser with an isolated popup and event queue.
// No display, tray, desktop session, network or installed app is required.
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include "json_menu_parser.h"

using Task = void (*)(void *);
using Command = void (*)(uint32_t, const char *);
using MenuKey = bool (*)(uint32_t, uint32_t, const char *);
static Task scheduled;
static void *context;
static bool canPost = true, hasPopup = true, hasWebKitHook = true;
static void *menuView;
static MenuKey webKitKey;
static unsigned popups, activations;
static electrobun::MenuItemJson item;
static Command command;

static void menu(const char *json, void *handler) {
    auto entries = electrobun::parseMenuJson(json);
    assert(entries.size() == 1 && handler);
    item = entries[0];
    assert(item.enabled && !item.hidden && item.type == "normal" && !item.action.empty());
    command = (Command)handler;
    ++popups;
}

static void bindMenu(void *view, MenuKey key) {
    assert(view && (key ? !menuView : view == menuView));
    menuView = key ? view : nullptr;
    webKitKey = key;
}

static void *symbol(const char *name) {
    if (!strcmp(name, "wgpuViewSetWebKitMenuKeyHandler"))
        return hasWebKitHook ? (void *)bindMenu : nullptr;
    assert(!strcmp(name, "showContextMenu"));
    return hasPopup ? (void *)menu : nullptr;
}

static bool hopSchedule(uint32_t delay, void *ctx, Task task) {
    assert(!delay && !scheduled && task);
    if (!canPost) return false;
    scheduled = task;
    context = ctx;
    return true;
}

#include "managed_updates_linux.h"

static void drain() {
    assert(scheduled);
    auto task = scheduled;
    scheduled = nullptr;
    task(context);
}

static void openMenu(const char *expected) {
    const auto before = popups;
    assert(hopLinuxUpdateKey(0, 1, "F10"));
    assert(hopLinuxUpdateKey(0, 1, "F10")); // repeated before dispatch
    assert(hopLinuxUpdateKey(0, 0, "F10"));
    assert(popups == before);
    drain();
    assert(popups == before + 1 && item.label == expected);
}

int main() {
    int view;
    auto trigger = +[] { ++activations; };
    assert(!hopLinuxUpdateKey(0, 1, "F10"));
    assert(!hopInstallUpdates(nullptr, trigger));
    assert(!hopInstallUpdates(&view, nullptr));
    hasPopup = false;
    assert(!hopInstallUpdates(&view, trigger));
    assert(!webKitKey && !hopLinuxUpdateKey(0, 1, "F10"));
    hasPopup = true;
    assert(hopInstallUpdates(&view, trigger));
    assert(menuView == &view && webKitKey == hopLinuxUpdateKey);
    assert(!hopInstallUpdates(&view, trigger));
    for (unsigned mods = 1; mods < 16; ++mods)
        assert(!hopLinuxUpdateKey(mods, 1, "F10")); // Shift+F10 remains a context menu
    for (auto key : {"a", "F1", "F11", "ContextMenu", "Escape", ""})
        assert(!hopLinuxUpdateKey(0, 1, key));
    assert(!hopLinuxUpdateKey(0, 1, nullptr));
    assert(hopLinuxUpdateKey(0, 0, "F10"));
    assert(!scheduled && !popups && !activations);

    canPost = false;
    assert(!hopLinuxUpdateKey(0, 1, "F10"));
    canPost = true;
    openMenu("Updates…");
    command(1, item.action.c_str());
    command(0, "guest");
    command(0, nullptr);
    assert(!activations);
    command(0, item.action.c_str());
    command(0, item.action.c_str());
    assert(activations == 1);

    hopUpdateLabel("Cancel Update Check…");
    openMenu("Cancel Update Check…");
    auto stale = item.action;
    hopUpdateLabel("Cancel Update Download…");
    command(0, stale.c_str());
    hopUpdateLabel(nullptr);
    hopUpdateLabel("bad\"},{\"label\":\"item");
    hopUpdateLabel("bad\nlabel");
    hopUpdateLabel(std::string(200, 'x').c_str());
    openMenu("Cancel Update Download…");
    command(0, stale.c_str());
    assert(activations == 1);
    command(0, item.action.c_str());
    assert(activations == 2);

    openMenu("Cancel Update Download…");
    assert(webKitKey(0, 1, "F10"));
    assert(webKitKey(0, 0, "F10"));
    hopLinuxRemoveUpdates();
    assert(!menuView && !webKitKey && !hopLinuxUpdateKey(0, 1, "F10"));
    int next;
    assert(hopInstallUpdates(&next, trigger));
    assert(menuView == &next && webKitKey);
    command(0, item.action.c_str());
    drain(); // delayed work belonging to the previous window
    assert(popups == 4 && activations == 2);
    assert(webKitKey(0, 1, "F10"));
    drain();
    assert(popups == 5 && item.label == "Updates…");
    hopLinuxRemoveUpdates();
    command(0, item.action.c_str());
    assert(activations == 2);

    hasWebKitHook = false; // An older wrapper still supports the X11 presenter.
    assert(hopInstallUpdates(&view, trigger));
    assert(!webKitKey);
    openMenu("Updates…");
    hopLinuxRemoveUpdates();
}
