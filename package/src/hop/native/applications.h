// Spark application discovery for Windows and Linux. Resolve the requested
// label against current registrations at launch time. No guest-provided path,
// command, arguments or URI is ever passed to a native launch API.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <shlobj.h>
#include <shellapi.h>
#else
#include <dlfcn.h>
#include <strings.h>
#endif

namespace SparkApplications {
struct Selection {
    const uint8_t *label;
    size_t length;
    char **names;
    size_t count;

    bool visit(const char *name) {
        if (!name || !*name || strpbrk(name, "\r\n")) return false;
        size_t n = strlen(name);
        if (n > 4096) return false;
        if (label) return length == n && !memcmp(name, label, n);
        if (count < 4096) {
            char *copy = (char *)malloc(n+1);
            if (copy) {
                memcpy(copy, name, n+1);
                names[count++] = copy;
            }
        }
        return false;
    }
};

#ifdef _WIN32
static void enumerate(Selection &selection) {
    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return;
    IShellItem *apps = nullptr;
    IEnumShellItems *items = nullptr;
    if (SUCCEEDED(SHGetKnownFolderItem(FOLDERID_AppsFolder, KF_FLAG_DEFAULT,
                    nullptr, IID_PPV_ARGS(&apps))) &&
        SUCCEEDED(apps->BindToHandler(nullptr, BHID_EnumItems, IID_PPV_ARGS(&items)))) {
        IShellItem *item;
        while (items->Next(1, &item, nullptr) == S_OK) {
            PWSTR label = nullptr;
            bool matched = false;
            if (SUCCEEDED(item->GetDisplayName(SIGDN_NORMALDISPLAY, &label))) {
                char name[4097];
                if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, label, -1,
                                         name, sizeof(name), nullptr, nullptr))
                    matched = selection.visit(name);
                CoTaskMemFree(label);
            }
            if (matched) {
                PIDLIST_ABSOLUTE id = nullptr;
                if (SUCCEEDED(SHGetIDListFromObject(item, &id))) {
                    SHELLEXECUTEINFOW action{};
                    action.cbSize = sizeof(action);
                    action.fMask = SEE_MASK_IDLIST | SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC;
                    action.lpIDList = id;
                    action.nShow = SW_SHOWNORMAL;
                    ShellExecuteExW(&action);
                    CoTaskMemFree(id);
                }
            }
            item->Release();
            if (matched) break;
        }
        items->Release();
    }
    if (apps) apps->Release();
    if (SUCCEEDED(init)) CoUninitialize();
}
#else
static void enumerate(Selection &selection) {
    // Use GIO's desktop-entry parser and launcher. It applies the desktop's
    // visibility policy and handles dbus-activatable apps and field codes.
    struct Entry { void *app; Entry *next, *prev; };
    static void *gio = dlopen("libgio-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!gio) return;
    auto all = (Entry *(*)())dlsym(gio, "g_app_info_get_all");
    auto visible = (int (*)(void *))dlsym(gio, "g_app_info_should_show");
    auto name = (const char *(*)(void *))dlsym(gio, "g_app_info_get_display_name");
    auto launch = (int (*)(void *, void *, void *, void *))dlsym(gio, "g_app_info_launch");
    auto unref = (void (*)(void *))dlsym(gio, "g_object_unref");
    auto release = (void (*)(Entry *, void (*)(void *)))dlsym(gio, "g_list_free_full");
    if (!all || !visible || !name || !launch || !unref || !release) return;
    Entry *list = all();
    for (Entry *e = list; e; e = e->next) {
        if (visible(e->app) && selection.visit(name(e->app))) {
            launch(e->app, nullptr, nullptr, nullptr);
            break;
        }
    }
    release(list, unref);
}
#endif

static int compare(const void *a, const void *b) {
    const char *x = *(char *const *)a, *y = *(char *const *)b;
#ifdef _WIN32
    int order = _stricmp(x, y);
#else
    int order = strcasecmp(x, y);
#endif
    return order ? order : strcmp(x, y);
}
}

extern "C" int32_t hopApplicationNames(uint8_t *out, uint32_t size) {
    using namespace SparkApplications;
    char **names = (char **)malloc(4096 * sizeof(char *));
    if (!names) return 0;
    Selection s{nullptr, 0, names, 0};
    enumerate(s);
    qsort(names, s.count, sizeof(char *), compare);
    size_t used = 0;
    for (size_t i = 0; i < s.count; ++i) {
        if (i && !strcmp(names[i], names[i-1])) continue;
        size_t n = strlen(names[i]);
        if (used + (used != 0) + n > size) break;
        if (used) out[used++] = '\n';
        memcpy(out + used, names[i], n);
        used += n;
    }
    for (size_t i = 0; i < s.count; ++i) free(names[i]);
    free(names);
    return (int32_t)used;
}

extern "C" void hopLaunchApplication(const uint8_t *label, size_t length) {
    if (!label || !length || length > 4096) return;
    SparkApplications::Selection s{label, length, nullptr, 0};
    SparkApplications::enumerate(s);
}
