// GTK and standalone X11 views both feed DOM key names to the Spark presenter.
// Use the wrapper's transient GTK menu. A persistent menu bar would displace
// guest content, and a tray is optional even on desktops with AppIndicator.
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <string.h>

namespace spark_updates {
using Popup = void (*)(const char *, void *);
static Popup popup;
static void (*activate)();
static char label[96];
static char action[32];
static uintptr_t serial, pending;

static void selected(uint32_t id, const char *name) {
    // A check may have completed while the popup was open. Never reinterpret
    // a stale Cancel command as a fresh Updates request, or vice versa.
    if (id || !activate || !action[0] || !name || strcmp(action, name)) return;
    action[0] = 0;
    activate();
}

static void show(void *ticket) {
    if (!activate || pending != (uintptr_t)ticket) return;
    pending = 0;
    snprintf(action, sizeof(action), "updates-%llu", (unsigned long long)serial);
    char json[192];
    snprintf(json, sizeof(json), "[{\"label\":\"%s\",\"action\":\"%s\"}]", label, action);
    popup(json, (void *)selected);
}
}

extern "C" bool hopInstallUpdates(void *view, void (*callback)()) {
    using namespace spark_updates;
    if (!view || !callback || activate) return false;
    popup = (Popup)symbol("showContextMenu");
    if (!popup) return false;
    strcpy(label, "Updates…");
    activate = callback;
    return true;
}

extern "C" void hopUpdateLabel(const char *title) {
    using namespace spark_updates;
    // Titles are host constants. Do not interpolate JSON or parser metacharacters.
    if (!activate || !title || !*title || strlen(title) >= sizeof(label) ||
        strpbrk(title, "\"\\{}[]")) return;
    for (auto c = (const unsigned char *)title; *c; ++c)
        if (*c < 0x20) return;
    action[0] = 0;
    strcpy(label, title);
}

extern "C" bool hopLinuxUpdateKey(uint32_t mods, uint32_t down, const char *key) {
    using namespace spark_updates;
    if (!activate || mods || !key || strcmp(key, "F10")) return false;
    if (!down || pending) return true;
    // Leave the UI lock before GTK takes the keyboard grab.
    pending = ++serial;
    if (hopSchedule(0, (void *)pending, show)) return true;
    pending = 0;
    return false;
}

extern "C" void hopLinuxRemoveUpdates() {
    using namespace spark_updates;
    activate = nullptr;
    pending = 0;
    action[0] = 0;
}
