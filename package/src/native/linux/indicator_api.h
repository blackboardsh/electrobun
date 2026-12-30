#pragma once
#include <libayatana-appindicator/app-indicator.h>
#include <dlfcn.h>

namespace electrobun::tray {
// Keep a successful handle alive for the process. GTK may retain the
// registered GType and D-Bus callbacks beyond the last tray's lifetime.
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
struct IndicatorApi {
    decltype(&::app_indicator_new) app_indicator_new;
    decltype(&::app_indicator_set_status) app_indicator_set_status;
    decltype(&::app_indicator_set_title) app_indicator_set_title;
    decltype(&::app_indicator_set_icon_full) app_indicator_set_icon_full;
    decltype(&::app_indicator_get_icon) app_indicator_get_icon;
    decltype(&::app_indicator_set_menu) app_indicator_set_menu;
    decltype(&::app_indicator_get_menu) app_indicator_get_menu;

    static IndicatorApi load() {
        auto* handle = dlopen("libayatana-appindicator3.so.1", RTLD_NOW | RTLD_LOCAL);
        if (!handle) return {};
        IndicatorApi api{};
#define LOAD_INDICATOR(name) api.name = reinterpret_cast<decltype(api.name)>(dlsym(handle, #name))
        LOAD_INDICATOR(app_indicator_new);
        LOAD_INDICATOR(app_indicator_set_status);
        LOAD_INDICATOR(app_indicator_set_title);
        LOAD_INDICATOR(app_indicator_set_icon_full);
        LOAD_INDICATOR(app_indicator_get_icon);
        LOAD_INDICATOR(app_indicator_set_menu);
        LOAD_INDICATOR(app_indicator_get_menu);
#undef LOAD_INDICATOR
        if (api.app_indicator_new && api.app_indicator_set_status && api.app_indicator_set_title &&
            api.app_indicator_set_icon_full && api.app_indicator_get_icon &&
            api.app_indicator_set_menu && api.app_indicator_get_menu) return api;
        dlclose(handle);
        return {};
    }
};

G_GNUC_END_IGNORE_DEPRECATIONS

inline const IndicatorApi& indicatorApi() {
    static const auto api = IndicatorApi::load();
    return api;
}
} // namespace electrobun::tray
