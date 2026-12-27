#pragma once
#include <gio/gio.h>
#include <unistd.h>
#include <cstdint>
#include <cstring>
#include <memory>
#include <initializer_list>
#include <new>

namespace electrobun::power {
using Handler = void (*)(uint32_t, uint32_t, uint32_t, uint32_t);
constexpr auto upower = "org.freedesktop.UPower";
constexpr auto login = "org.freedesktop.login1";
constexpr auto manager = "org.freedesktop.login1.Manager";
constexpr auto loginPath = "/org/freedesktop/login1";
constexpr auto session = "org.gnome.SessionManager";
constexpr auto sessionPath = "/org/gnome/SessionManager";

struct Sample {
    uint32_t available = 0, flags = 0, percent = 0;
    void set(uint32_t bit, bool on) {
        available |= bit;
        if (on) flags |= bit;
    }
};

using Value = std::unique_ptr<GVariant, decltype(&g_variant_unref)>;
inline Value property(GDBusProxy* proxy, const char* name, const GVariantType* type) {
    Value value(proxy ? g_dbus_proxy_get_cached_property(proxy, name) : nullptr, g_variant_unref);
    if (value && !g_variant_is_of_type(value.get(), type)) value.reset();
    return value;
}

// GDBusProxy dispatches changes on the thread-default context of construction.
// Create, read and detach only on the GTK owner thread.
class Observer {
public:
    uint32_t get(uint32_t* available, uint32_t* flags, uint32_t* percent) {
        if (!available || !flags || !percent) return 5;
        if (!handler_) connect();
        const auto state = snapshot();
        if (!handler_) stop();
        if (!state.available) return 1;
        *available = state.available;
        *flags = state.flags;
        *percent = state.percent;
        return 0;
    }

    uint32_t set(Handler handler) {
        if (!handler) {
            stop();
            return 0;
        }
        if (!handler_) connect();
        const auto state = snapshot();
        if (!state.available) {
            if (!handler_) stop();
            return 1;
        }
        handler_ = handler;
        handler(0, state.available, state.flags, state.percent);
        return 0;
    }

    void stop() {
        handler_ = nullptr;
        for (auto* proxy : {&root_, &battery_, &login_, &lock_}) {
            if (!*proxy) continue;
            g_signal_handlers_disconnect_by_data(*proxy, this);
            g_clear_object(proxy);
        }
    }

private:
    Handler handler_ = nullptr;
    GDBusProxy *root_ = nullptr, *battery_ = nullptr, *login_ = nullptr, *lock_ = nullptr;

    Sample snapshot() const {
        Sample state;
        if (auto v = property(root_, "OnBattery", G_VARIANT_TYPE_BOOLEAN))
            state.set(1, !g_variant_get_boolean(v.get()));
        // The aggregate can be a UPS. Don't attribute its charge to a battery.
        if (auto type = property(battery_, "Type", G_VARIANT_TYPE_UINT32);
            type && g_variant_get_uint32(type.get()) == 2) {
            if (auto present = property(battery_, "IsPresent", G_VARIANT_TYPE_BOOLEAN))
                state.set(2, g_variant_get_boolean(present.get()));
            if (state.flags & 2) {
                if (auto v = property(battery_, "State", G_VARIANT_TYPE_UINT32)) {
                    const auto n = g_variant_get_uint32(v.get());
                    if (n >= 1 && n <= 6) state.set(4, n == 1);
                }
                if (auto v = property(battery_, "Percentage", G_VARIANT_TYPE_DOUBLE)) {
                    const auto pct = g_variant_get_double(v.get());
                    if (pct >= 0 && pct <= 100) {
                        state.available |= 8;
                        state.percent = uint32_t(pct + 0.5);
                    }
                }
            }
        }
        if (auto v = property(lock_, "LockedHint", G_VARIANT_TYPE_BOOLEAN))
            state.set(16, g_variant_get_boolean(v.get()));
        if (property(login_, "PreparingForSleep", G_VARIANT_TYPE_BOOLEAN)) state.available |= 32;
        return state;
    }

    void publish(uint32_t event) {
        if (!handler_) return;
        const auto state = snapshot();
        handler_(event, state.available, state.flags, state.percent);
    }
    static void changed(GDBusProxy*, GVariant*, const gchar* const*, gpointer data) {
        static_cast<Observer*>(data)->publish(0);
    }
    static void signal(GDBusProxy*, gchar*, gchar* name, GVariant* args, gpointer data) {
        if (std::strcmp(name, "PrepareForSleep") || !g_variant_is_of_type(args, G_VARIANT_TYPE("(b)"))) return;
        gboolean sleeping;
        g_variant_get(args, "(b)", &sleeping);
        static_cast<Observer*>(data)->publish(sleeping ? 1 : 2);
    }
    void connect() {
        auto* bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, nullptr);
        if (!bus) return;
        auto proxy = [this, bus](const char* name, const char* path, const char* iface) {
            auto* p = g_dbus_proxy_new_sync(bus, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START, nullptr,
                                            name, path, iface, nullptr, nullptr);
            if (p) g_signal_connect(p, "g-properties-changed", G_CALLBACK(changed), this);
            return p;
        };
        root_ = proxy(upower, "/org/freedesktop/UPower", upower);
        battery_ = proxy(upower, "/org/freedesktop/UPower/devices/DisplayDevice", "org.freedesktop.UPower.Device");
        login_ = proxy(login, loginPath, manager);
        if (login_) {
            g_signal_connect(login_, "g-signal", G_CALLBACK(signal), this);
            // Subscribe to the actual session path; /session/self is only an alias.
            Value path(g_dbus_proxy_call_sync(login_, "GetSessionByPID", g_variant_new("(u)", guint32(getpid())),
                G_DBUS_CALL_FLAGS_NO_AUTO_START, 300, nullptr, nullptr), g_variant_unref);
            if (path && g_variant_is_of_type(path.get(), G_VARIANT_TYPE("(o)"))) {
                const char* object;
                g_variant_get(path.get(), "(&o)", &object);
                lock_ = proxy(login, object, "org.freedesktop.login1.Session");
            }
        }
        g_object_unref(bus);
    }
};

// Core validates tokens and calls release exactly once. A logind inhibitor
// lives as long as its FD. GNOME releases a client's idle cookie on disconnect,
// including when an Inhibit reply is lost, so use a private connection per claim.
struct Claim {
    GDBusConnection* client = nullptr;
    GUnixFDList* descriptors = nullptr;
    ~Claim() {
        g_clear_object(&descriptors);
        if (client) {
            g_dbus_connection_close_sync(client, nullptr, nullptr);
            g_object_unref(client);
        }
    }
};

inline uint32_t acquire(uint32_t kind, const char* reason, uint64_t* out) {
    if (!out || !reason || !*reason || strnlen(reason, 256) > 255 || !g_utf8_validate(reason, -1, nullptr)) return 5;
    if (kind != 1 && kind != 2) return 1;
    std::unique_ptr<Claim> claim(new (std::nothrow) Claim);
    if (!claim) return 4;
    GError* error = nullptr;
    GVariant* reply = nullptr;
    if (kind == 1) {
        auto* bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, nullptr);
        if (!bus) return 1;
        // Only automatic IdleAction. Never request the explicit "sleep" lock.
        reply = g_dbus_connection_call_with_unix_fd_list_sync(bus, login, loginPath, manager, "Inhibit",
            g_variant_new("(ssss)", "idle", "Electrobun", reason, "block"), G_VARIANT_TYPE("(h)"),
            G_DBUS_CALL_FLAGS_NO_AUTO_START, 500, nullptr, &claim->descriptors, nullptr, &error);
        g_object_unref(bus);
    } else {
        auto* address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
        if (!address) return 1;
        claim->client = g_dbus_connection_new_for_address_sync(address, GDBusConnectionFlags(
            G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
            nullptr, nullptr, nullptr);
        g_free(address);
        if (!claim->client) return 1;
        reply = g_dbus_connection_call_sync(claim->client, session, sessionPath, session, "Inhibit",
            g_variant_new("(susu)", "Electrobun", 0u, reason, 8u), G_VARIANT_TYPE("(u)"),
            G_DBUS_CALL_FLAGS_NO_AUTO_START, 500, nullptr, &error);
    }
    if (!reply) {
        const auto denied = g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED);
        g_clear_error(&error);
        return denied ? 2 : 1;
    }
    if (kind == 1) {
        gint32 index;
        g_variant_get(reply, "(h)", &index);
        g_variant_unref(reply);
        if (!claim->descriptors || index < 0 || index >= g_unix_fd_list_get_length(claim->descriptors)) return 4;
    } else {
        g_variant_unref(reply);
    }
    *out = reinterpret_cast<uintptr_t>(claim.release());
    return 0;
}
inline uint32_t release(uint64_t handle) {
    if (!handle) return 6;
    delete reinterpret_cast<Claim*>(uintptr_t(handle));
    return 0;
}
} // namespace electrobun::power
