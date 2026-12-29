#include "../notifications.h"
#include <cassert>
#include <vector>

// GTestDBus replaces the session bus address before any GIO connection is
// opened. Never resolve the user's notification daemon, even on desktop CI.
static std::vector<std::string> clicks;
static unsigned calls = 0;
static bool held = false;
static GDBusMethodInvocation *delayed = nullptr;
static const char *service = "org.freedesktop.Notifications";
static const char *path = "/org/freedesktop/Notifications";

static void receive(const char *payload) { clicks.emplace_back(payload); }

static void notify(GDBusConnection *, const gchar *, const gchar *, const gchar *, const gchar *,
                   GVariant *args, GDBusMethodInvocation *call, gpointer) {
    ++calls;
    const char *app, *icon, *title, *body;
    guint32 replacement;
    gchar **actions;
    GVariant *hints;
    gint32 timeout;
    g_variant_get(args, "(&su&s&s&s^as@a{sv}i)", &app, &replacement, &icon, &title, &body,
                  &actions, &hints, &timeout);
    assert(!strcmp(app, "Test") && !strcmp(title, "Hello"));
    assert(!strcmp(body, "Subtitle\n&lt;hello&gt;"));
    assert(g_strv_length(actions) == 2 && !strcmp(actions[0], "default"));
    assert(replacement == (calls == 2 ? 76 : 0));
    gboolean silent = false;
    assert(g_variant_lookup(hints, "suppress-sound", "b", &silent) && silent);
    g_variant_unref(hints);
    g_strfreev(actions);
    if (held) delayed = call;
    else g_dbus_method_invocation_return_value(call, g_variant_new("(u)", 76u));
}

template<class Condition> void waitUntil(Condition condition) {
    auto end = g_get_monotonic_time() + 3000000;
    while (!condition()) {
        assert(g_get_monotonic_time() < end);
        if (!g_main_context_iteration(nullptr, FALSE)) g_usleep(1000);
    }
}

static void drain() {
    auto end = g_get_monotonic_time() + 100000;
    waitUntil([end]() { return g_get_monotonic_time() > end; });
}

int main() {
    auto *bus = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus);
    // No desktop service owns the name yet. A valid request must report
    // refusal so callers can distinguish this from an accepted submission.
    {
        electrobun::notifications::Controller unavailable;
        assert(!unavailable.submit(R"({"id":"attention","title":"Test","body":"Needs input"})", "Test", true));
        unavailable.stop();
    }
    auto *connection = g_dbus_connection_new_for_address_sync(g_test_dbus_get_bus_address(bus),
        GDBusConnectionFlags(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                             G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION), nullptr, nullptr, nullptr);
    assert(connection);
    auto *node = g_dbus_node_info_new_for_xml(
        "<node><interface name='org.freedesktop.Notifications'><method name='Notify'>"
        "<arg type='s'/><arg type='u'/><arg type='s'/><arg type='s'/><arg type='s'/>"
        "<arg type='as'/><arg type='a{sv}'/><arg type='i'/><arg type='u' direction='out'/>"
        "</method></interface></node>", nullptr);
    GDBusInterfaceVTable methods{};
    methods.method_call = notify;
    guint object = g_dbus_connection_register_object(connection, path, node->interfaces[0], &methods,
                                                      nullptr, nullptr, nullptr);
    assert(object);
    auto *reply = g_dbus_connection_call_sync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", service, 0u),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
    assert(reply);
    g_variant_unref(reply);

    electrobun::notifications::Controller controller;
    controller.listen(receive);
    const char *json = R"({"id":"one","title":"Hello","subtitle":"Subtitle","body":"<hello>","silent":true,"showWhenFocused":false,"data":{"n":3,"nested":[true,null]}})";
    for (const char *bad : {static_cast<const char *>(nullptr), "", "[]", "{}", "{", R"({"id":"bad","title":1})",
                            R"({"id":"bad","title":"Hi","silent":"true"})"}) {
        assert(!controller.submit(bad, "Test", false));
    }
    assert(controller.submit(json, "Test", true));
    drain();
    assert(!calls);
    auto send = [&](const char *name, GVariant *args) {
        assert(g_dbus_connection_emit_signal(connection, nullptr, path, service, name, args, nullptr));
    };
    auto click = [&]() { send("ActionInvoked", g_variant_new("(us)", 76u, "default")); };
    auto post = [&]() {
        unsigned before = calls;
        assert(controller.submit(json, "Test", false));
        waitUntil([&]() { return before != calls; });
        drain();
    };
    post();
    post(); // replacement
    send("ActionInvoked", g_variant_new("(us)", 76u, "other"));
    send("ActionInvoked", g_variant_new("(us)", 99u, "default"));
    drain();
    assert(clicks.empty());
    click();
    waitUntil([]() { return !clicks.empty(); });
    assert(clicks.front() == R"({"actionIdentifier":"default","id":"one","data":{"n":3,"nested":[true,null]}})");
    click(); // duplicate
    post();
    send("NotificationClosed", g_variant_new("(uu)", 76u, 2u));
    click();
    drain();
    post();
    controller.listen(nullptr);
    controller.listen(receive);
    click();
    drain();
    held = true;
    post();
    controller.stop();
    assert(delayed);
    g_dbus_method_invocation_return_value(delayed, g_variant_new("(u)", 76u));
    click();
    drain();
    assert(clicks.size() == 1);
    assert(!controller.submit(json, "Test", false));
    g_dbus_connection_unregister_object(connection, object);
    g_dbus_node_info_unref(node);
    g_dbus_connection_close_sync(connection, nullptr, nullptr);
    g_object_unref(connection);
    g_test_dbus_down(bus);
    g_object_unref(bus);
    puts("Private notification bus lifecycle passed");
}
