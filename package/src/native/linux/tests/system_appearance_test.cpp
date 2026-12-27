#include "../system_appearance.h"
#include <cassert>
#include <cmath>
#include <thread>
#include <initializer_list>

namespace a = electrobun::appearance;
static a::Observer observer;
static a::Sample last;
static int count = 0;
static const auto ui = std::this_thread::get_id();
static void record(uint32_t available, uint32_t flags, uint32_t rgba) {
    assert(ui == std::this_thread::get_id());
    last = {available, flags, rgba};
    ++count;
}
static void detach(uint32_t available, uint32_t flags, uint32_t rgba) {
    record(available, flags, rgba);
    assert(observer.set(nullptr) == 0);
}

static void pump() {
    for (int i = 0; i < 50; ++i) {
        while (g_main_context_iteration(nullptr, FALSE)) {}
        g_usleep(1000);
    }
}

static void desktop() {
    uint32_t available, flags, rgba;
    assert(observer.get(nullptr, &flags, &rgba) == 5);
    assert(observer.get(&available, &flags, &rgba) == 0);
    // A default scheme doesn't imply light mode. No accent source.
    assert(available == 12 && flags == 0 && rgba == 0);
    auto* prefs = g_settings_new("org.gnome.desktop.interface");
    auto* a11y = g_settings_new("org.gnome.desktop.a11y.interface");
    assert(observer.set(record) == 0);
    assert(count == 1 && last.available == 12);
    assert(g_settings_set_string(prefs, "color-scheme", "prefer-dark"));
    pump();
    assert(g_settings_set_boolean(a11y, "high-contrast", TRUE));
    pump();
    std::thread worker([&]() { assert(g_settings_set_boolean(prefs, "enable-animations", FALSE)); });
    worker.join();
    pump();
    assert(count == 4 && last.flags == 13 && last.available == 13 && !last.rgba);
    assert(observer.set(detach) == 0);
    assert(count == 5 && last.flags == 13);
    assert(g_settings_set_string(prefs, "color-scheme", "prefer-light"));
    pump();
    assert(count == 5);
    assert(observer.set(record) == 0 && count == 6 && last.flags == 12);
    assert(g_settings_set_boolean(a11y, "high-contrast", FALSE));
    assert(observer.set(nullptr) == 0 && observer.set(nullptr) == 0);
    pump();
    assert(count == 6);
    g_object_unref(prefs);
    g_object_unref(a11y);
}

// A private bus serves a real Settings portal interface from another process.
constexpr auto service = "org.freedesktop.portal.Desktop";
constexpr auto object = "/org/freedesktop/portal/desktop";
constexpr auto iface = "org.freedesktop.portal.Settings";
constexpr auto group = "org.freedesktop.appearance";

static void method(GDBusConnection* bus, const gchar*, const gchar*, const gchar*,
                   const gchar* name, GVariant*, GDBusMethodInvocation* call, gpointer) {
    if (!std::strcmp(name, "ReadAll")) {
        g_dbus_method_invocation_return_value(call, g_variant_new_parsed(
            "({'org.freedesktop.appearance': {'color-scheme': <uint32 1>, "
            "'contrast': <uint32 0>, 'reduced-motion': <uint32 1>, "
            "'accent-color': <(1.0, 0.5, 0.0)>}},)"));
        return;
    }
    assert(!std::strcmp(name, "Change"));
    for (auto* key : {"color-scheme", "accent-color"}) {
        auto* value = !std::strcmp(key, "color-scheme") ? g_variant_new_uint32(2) :
                                                          g_variant_new("(ddd)", -1., 0., 0.);
        assert(g_dbus_connection_emit_signal(bus, nullptr, object, iface, "SettingChanged",
            g_variant_new("(ssv)", group, key, value), nullptr));
    }
    g_dbus_method_invocation_return_value(call, nullptr);
}

static void serve() {
    auto* bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    assert(bus);
    auto* node = g_dbus_node_info_new_for_xml(
        "<node><interface name='org.freedesktop.portal.Settings'>"
        "<method name='ReadAll'><arg direction='in' type='as'/>"
        "<arg direction='out' type='a{sa{sv}}'/></method><method name='Change'/>"
        "</interface></node>", nullptr);
    assert(node);
    GDBusInterfaceVTable methods{};
    methods.method_call = method;
    assert(g_dbus_connection_register_object(bus, object, node->interfaces[0], &methods,
                                              nullptr, nullptr, nullptr));
    g_bus_own_name_on_connection(bus, service, G_BUS_NAME_OWNER_FLAGS_NONE, nullptr, nullptr, nullptr, nullptr);
    g_main_loop_run(g_main_loop_new(nullptr, FALSE));
}

static void portal() {
    assert(observer.set(record) == 0);
    assert(count == 1 && last.available == 15 && last.flags == 9 && last.rgba == 0xff8000ff);
    auto* bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    for (int i = 0; i < 2; ++i) {
        auto* reply = g_dbus_connection_call_sync(bus, service, object, iface, "Change", nullptr,
            nullptr, G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
        assert(reply);
        g_variant_unref(reply);
        if (i == 1) assert(observer.set(nullptr) == 0); // queued events must not escape teardown
        pump();
        assert(count == 3 && last.available == 13 && last.flags == 8 && last.rgba == 0);
    }
    g_object_unref(bus);
}

int main(int argc, char** argv) {
    assert(argc == 2);
    if (!std::strcmp(argv[1], "serve")) serve();
    else if (!std::strcmp(argv[1], "portal")) portal();
    else if (!std::strcmp(argv[1], "desktop")) desktop();
    else {
        assert(observer.set(record) == 1 && count == 0);
        assert(observer.set(nullptr) == 0);
        a::Sample s{};
        auto* invalid = g_variant_ref_sink(g_variant_new("(ddd)", NAN, 0., 0.));
        assert(s.update("accent-color", invalid) && s.available == 0);
        assert(s.update("color-scheme", invalid) && s.available == 0);
        g_variant_unref(invalid);
    }
}
