#include "../power.h"
#include <cassert>
#include <poll.h>
#include <thread>

namespace p = electrobun::power;
static GDBusConnection* bus;
static int pipeReader = -1;
static gchar* client;
static bool changed;
constexpr auto mock = "org.electrobun.MockPower";
constexpr auto root = "/org/freedesktop/UPower";
constexpr auto display = "/org/freedesktop/UPower/devices/DisplayDevice";
constexpr auto path = "/org/freedesktop/login1/session/test";

static GVariant* prop(GDBusConnection*, const char*, const char*, const char*, const char* name,
                      GError**, gpointer) {
    if (!strcmp(name, "Type")) return g_variant_new_uint32(2);
    if (!strcmp(name, "State")) return g_variant_new_uint32(1);
    if (!strcmp(name, "Percentage")) return g_variant_new_double(changed ? 103.0 : 42.6);
    return g_variant_new_boolean(!strcmp(name, "IsPresent") || (!strcmp(name, "LockedHint") && changed));
}

static void method(GDBusConnection*, const char* sender, const char*, const char* iface, const char* name,
                   GVariant* args, GDBusMethodInvocation* call, gpointer) {
    if (!strcmp(name, "GetSessionByPID")) {
        g_dbus_method_invocation_return_value(call, g_variant_new("(o)", path));
    } else if (!strcmp(name, "Change")) {
        changed = true;
        assert(g_dbus_connection_emit_signal(bus, nullptr, display, "org.freedesktop.DBus.Properties",
            "PropertiesChanged", g_variant_new_parsed("('org.freedesktop.UPower.Device', "
            "{'Percentage': <103.0>}, @as [])"), nullptr));
        assert(g_dbus_connection_emit_signal(bus, nullptr, path, "org.freedesktop.DBus.Properties",
            "PropertiesChanged", g_variant_new_parsed("('org.freedesktop.login1.Session', "
            "{'LockedHint': <true>}, @as [])"), nullptr));
        for (bool asleep : {true, false})
            assert(g_dbus_connection_emit_signal(bus, nullptr, p::loginPath, p::manager,
                "PrepareForSleep", g_variant_new("(b)", asleep), nullptr));
        g_dbus_method_invocation_return_value(call, nullptr);
    } else if (!strcmp(name, "Released")) {
        pollfd fd{pipeReader, POLLIN, 0};
        assert(poll(&fd, 1, 1000) == 1 && (fd.revents & POLLHUP));
        assert(client);
        g_dbus_method_invocation_return_value(call, g_variant_new("(s)", client));
    } else if (!strcmp(iface, p::manager)) {
        const char *what, *who, *reason, *mode;
        g_variant_get(args, "(&s&s&s&s)", &what, &who, &reason, &mode);
        assert(!strcmp(what, "idle") && !strcmp(mode, "block") && !strcmp(reason, "test"));
        int fds[2];
        assert(pipe(fds) == 0);
        pipeReader = fds[0];
        auto* list = g_unix_fd_list_new_from_array(&fds[1], 1);
        g_dbus_method_invocation_return_value_with_unix_fd_list(call, g_variant_new("(h)", 0), list);
        g_object_unref(list);
    } else {
        const char *app, *reason;
        guint32 window, flags;
        g_variant_get(args, "(&su&su)", &app, &window, &reason, &flags);
        assert(window == 0 && flags == 8 && !strcmp(reason, "test"));
        client = g_strdup(sender);
        g_dbus_method_invocation_return_value(call, g_variant_new("(u)", 1u));
    }
}

static void serve() {
    GDBusInterfaceVTable vtable{};
    vtable.method_call = method;
    vtable.get_property = prop;
    auto add = [&](const char* object, const char* xml) {
        auto* node = g_dbus_node_info_new_for_xml(xml, nullptr);
        assert(node);
        assert(g_dbus_connection_register_object(bus, object, node->interfaces[0], &vtable,
                                                  nullptr, nullptr, nullptr));
        g_dbus_node_info_unref(node);
    };
    add(root, "<node><interface name='org.freedesktop.UPower'>"
        "<property name='OnBattery' type='b' access='read'/></interface></node>");
    add(display, "<node><interface name='org.freedesktop.UPower.Device'>"
        "<property name='IsPresent' type='b' access='read'/><property name='Type' type='u' access='read'/>"
        "<property name='State' type='u' access='read'/><property name='Percentage' type='d' access='read'/>"
        "</interface></node>");
    add(p::loginPath, "<node><interface name='org.freedesktop.login1.Manager'>"
        "<property name='PreparingForSleep' type='b' access='read'/>"
        "<method name='GetSessionByPID'><arg type='u'/><arg type='o' direction='out'/></method>"
        "<method name='Inhibit'><arg type='s'/><arg type='s'/><arg type='s'/><arg type='s'/>"
        "<arg type='h' direction='out'/></method></interface></node>");
    add(path, "<node><interface name='org.freedesktop.login1.Session'>"
        "<property name='LockedHint' type='b' access='read'/></interface></node>");
    add(p::sessionPath, "<node><interface name='org.gnome.SessionManager'>"
        "<method name='Inhibit'><arg type='s'/><arg type='u'/><arg type='s'/><arg type='u'/>"
        "<arg type='u' direction='out'/></method></interface></node>");
    add("/", "<node><interface name='org.electrobun.MockPower'><method name='Change'/>"
        "<method name='Released'><arg type='s' direction='out'/></method></interface></node>");
    for (auto* service : {p::upower, p::login, p::session, mock})
        g_bus_own_name_on_connection(bus, service, G_BUS_NAME_OWNER_FLAGS_NONE, nullptr, nullptr, nullptr, nullptr);
    g_main_loop_run(g_main_loop_new(nullptr, FALSE));
}

static p::Observer observer;
static const auto ui = std::this_thread::get_id();
static int count;
static void record(uint32_t event, uint32_t available, uint32_t flags, uint32_t pct) {
    assert(ui == std::this_thread::get_id());
    ++count;
    if (count == 1) assert(!event && available == 63 && flags == 7 && pct == 43);
    if (event == 1) assert(available == 55 && flags == 23 && !pct && count == 4);
    if (event == 2) {
        assert(count == 5);
        assert(observer.set(nullptr) == 0);
    }
}

int main(int argc, char** argv) {
    assert(argc == 2 && getenv("DBUS_SYSTEM_BUS_ADDRESS") && getenv("DBUS_SESSION_BUS_ADDRESS"));
    assert(!strcmp(getenv("DBUS_SYSTEM_BUS_ADDRESS"), getenv("DBUS_SESSION_BUS_ADDRESS")));
    bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    assert(bus);
    if (!strcmp(argv[1], "serve")) serve();
    uint32_t available, flags, percent;
    if (!strcmp(argv[1], "unsupported")) {
        assert(observer.get(&available, &flags, &percent) == 1);
        assert(observer.set(record) == 1 && count == 0);
        return 0;
    }
    auto call = [](const char* name) {
        p::Value result(g_dbus_connection_call_sync(bus, mock, "/", mock, name, nullptr, nullptr,
            G_DBUS_CALL_FLAGS_NO_AUTO_START, 2000, nullptr, nullptr), g_variant_unref);
        assert(result);
        return result;
    };
    assert(observer.get(&available, &flags, &percent) == 0 && available == 63 && flags == 7 && percent == 43);
    assert(observer.set(record) == 0 && count == 1);
    call("Change");
    alarm(5);
    while (count < 5) g_main_context_iteration(nullptr, TRUE);
    alarm(0);
    call("Change");
    while (g_main_context_iteration(nullptr, FALSE)) {}
    assert(count == 5 && observer.set(nullptr) == 0);
    uint64_t first = 0, second = 0;
    assert(p::acquire(3, "test", &first) == 1 && !first);
    assert(p::acquire(1, "", &first) == 5 && !first);
    assert(p::acquire(1, "test", &first) == 0 && first);
    assert(p::acquire(2, "test", &second) == 0 && second && first != second);
    assert(p::release(first) == 0 && p::release(second) == 0);
    auto id = call("Released");
    const char* unique;
    g_variant_get(id.get(), "(&s)", &unique);
    auto* answer = g_dbus_connection_call_sync(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "NameHasOwner", g_variant_new("(s)", unique),
        G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
    assert(answer);
    gboolean alive;
    g_variant_get(answer, "(b)", &alive);
    assert(!alive);
    g_variant_unref(answer);
    g_object_unref(bus);
}
