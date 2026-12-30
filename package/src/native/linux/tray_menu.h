#pragma once

#include "indicator_api.h"
#include <cstdint>
#include <cstring>
#include "../shared/json_menu_parser.h"

namespace electrobun::tray {
// Core already validates the full JSON schema, field types and nesting. Use
// the same parser and GTK item builder as setTrayMenu for action compatibility.
template<class Builder>
uint32_t replaceMenu(AppIndicator* indicator, GtkWidget*& current, const char* json, Builder build) {
    if (!indicator) return 1;
    if (!json || strnlen(json, 1048577) > 1048576 || !g_utf8_validate(json, -1, nullptr)) return 5;
    // A local GTK fallback menu may be actively tracking. Remote panels own
    // their own copy of the model and receive the DBusMenu replacement.
    if (current && gtk_widget_get_mapped(current)) return 8;
    GtkWidget* replacement;
    try {
        const std::string text(json);
        const auto start = text.find_first_not_of(" \t\n\r");
        if (start == std::string::npos || text[start] != '[' ||
            text[text.find_last_not_of(" \t\n\r")] != ']') return 5;
        const auto items = parseMenuJson(text);
        if (items.empty() && text.find_first_not_of(" \t\n\r", start + 1) != text.find_last_not_of(" \t\n\r"))
            return 5;
        replacement = build(items);
    } catch (...) {
        return 4;
    }
    if (!replacement) return 4;

    // AppIndicator can own the last reference to the previous menu. Keep
    // both alive across the setter, including on rejection.
    auto* previous = current;
    if (previous) g_object_ref(previous);
    g_object_ref_sink(replacement);
    gtk_widget_show_all(replacement);
    tray::indicatorApi().app_indicator_set_menu(indicator, GTK_MENU(replacement));
    const bool installed = tray::indicatorApi().app_indicator_get_menu(indicator) == GTK_MENU(replacement);
    if (installed) {
        current = replacement;
        if (previous) gtk_widget_destroy(previous);
    } else {
        gtk_widget_destroy(replacement);
    }
    if (previous) g_object_unref(previous);
    g_object_unref(replacement);
    return installed ? 0 : 4;
}
} // namespace electrobun::tray
