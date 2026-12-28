#include "../tray_menu.h"
#include <cassert>

using electrobun::tray::replaceMenu;
static int clicked;
static GtkWidget* build(const std::vector<electrobun::MenuItemJson>& items) {
    auto* menu = gtk_menu_new();
    for (const auto& entry : items) {
        auto* item = gtk_menu_item_new_with_label(entry.label.c_str());
        g_signal_connect(item, "activate", G_CALLBACK(+[](GtkMenuItem*, gpointer) { ++clicked; }), nullptr);
        gtk_menu_shell_append(GTK_MENU_SHELL(menu), item);
    }
    return menu;
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    auto* indicator = app_indicator_new("electrobun-private-test", "application-default-icon",
                                        APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
    assert(indicator);
    GtkWidget* current = nullptr;
    const char* json = R"([{"label":"Example 雪","action":"test"}])";
    assert(replaceMenu(nullptr, current, json, build) == 1);
    assert(replaceMenu(indicator, current, json, build) == 0);
    assert(current && app_indicator_get_menu(indicator) == GTK_MENU(current));
    auto* first = current;
    assert(replaceMenu(indicator, current, "[42]", build) == 5);
    assert(replaceMenu(indicator, current, "{}", build) == 5);
    assert(replaceMenu(indicator, current, json, [](const auto&) -> GtkWidget* { return nullptr; }) == 4);
    assert(current == first && app_indicator_get_menu(indicator) == GTK_MENU(first));
    gtk_menu_popup(GTK_MENU(first), nullptr, nullptr, nullptr, nullptr, 0, GDK_CURRENT_TIME);
    assert(gtk_widget_get_mapped(first));
    assert(replaceMenu(indicator, current, "[]", build) == 8 && current == first);
    gtk_menu_popdown(GTK_MENU(first));
    for (int i = 0; i < 32; ++i) {
        auto* old = current;
        g_object_add_weak_pointer(G_OBJECT(old), reinterpret_cast<gpointer*>(&old));
        assert(replaceMenu(indicator, current, i % 2 ? json : "[ ]", build) == 0);
        while (g_main_context_iteration(nullptr, FALSE)) {}
        assert(!old);
    }
    assert(clicked == 0);
    auto* children = gtk_container_get_children(GTK_CONTAINER(current));
    assert(g_list_length(children) == 1);
    auto* item = GTK_MENU_ITEM(children->data);
    assert(!strcmp(gtk_menu_item_get_label(item), "Example 雪"));
    gtk_menu_item_activate(item);
    assert(clicked == 1);
    g_list_free(children);
    gtk_widget_destroy(current);
    g_object_unref(indicator);
}
