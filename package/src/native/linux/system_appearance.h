#pragma once

#include <gio/gio.h>
#include <cstdint>
#include <cstring>
#include <mutex>

// All operations run on the GTK thread. Read the desktop's preferences,
// independent of GtkSettings application overrides and the active CSS theme.
namespace electrobun::appearance {
constexpr uint32_t scheme = 1, accent = 2, contrast = 4, motion = 8;
using Handler = void (*)(uint32_t, uint32_t, uint32_t);

struct Sample {
    uint32_t available = 0, flags = 0, rgba = 0;

    void set(uint32_t field, bool enabled) {
        available |= field;
        flags = (flags & ~field) | (enabled ? field : 0);
    }

    // org.freedesktop.appearance, org.freedesktop.portal.Settings v2.
    // A present but unset field must also clear a previous preference.
    bool update(const char* key, GVariant* value) {
        if (!std::strcmp(key, "accent-color")) {
            available &= ~accent;
            rgba = 0;
            if (g_variant_is_of_type(value, G_VARIANT_TYPE("(ddd)"))) {
                double r, g, b;
                g_variant_get(value, "(ddd)", &r, &g, &b);
                if (0 <= r && r <= 1 && 0 <= g && g <= 1 && 0 <= b && b <= 1) {
                    auto byte = [](double v) { return uint32_t(v * 255 + 0.5); };
                    rgba = (byte(r) << 24) | (byte(g) << 16) | (byte(b) << 8) | 255;
                    available |= accent;
                }
            }
            return true;
        }
        const uint32_t field = !std::strcmp(key, "color-scheme") ? scheme :
                               !std::strcmp(key, "contrast") ? contrast :
                               !std::strcmp(key, "reduced-motion") ? motion : 0;
        if (!field) return false;
        available &= ~field;
        flags &= ~field;
        if (g_variant_is_of_type(value, G_VARIANT_TYPE_UINT32)) {
            const auto n = g_variant_get_uint32(value);
            if (field == scheme ? n == 1 || n == 2 : n <= 1) set(field, n == 1);
        }
        return true;
    }
};

class Observer {
public:
    uint32_t get(uint32_t* available, uint32_t* flags, uint32_t* rgba) {
        if (!available || !flags || !rgba) return 5;
        if (!handler_) connect();
        const auto sample = snapshot();
        if (!handler_) stop();
        if (!sample.available) return 1;
        *available = sample.available;
        *flags = sample.flags;
        *rgba = sample.rgba;
        return 0;
    }

    uint32_t set(Handler handler) {
        if (!handler) {
            stop();
            return 0;
        }
        if (!handler_) connect();
        const auto baseline = snapshot();
        if (!baseline.available) {
            if (!handler_) stop();
            return 1;
        }
        handler_ = handler;
        // Core consumes this synchronous initial sample before forwarding
        // changes. A handler may detach or replace itself during delivery.
        handler(baseline.available, baseline.flags, baseline.rgba);
        return 0;
    }

    void stop() {
        handler_ = nullptr;
        {
            std::lock_guard<std::mutex> lock(queueMutex_);
            listening_ = false;
            if (pending_) g_source_remove(pending_);
            pending_ = 0;
        }
        disconnect(portal_);
        disconnect(desktop_);
        disconnect(a11y_);
        portalSample_ = {};
    }

private:
    static constexpr auto group = "org.freedesktop.appearance";
    Handler handler_ = nullptr;
    GDBusProxy* portal_ = nullptr;
    GSettings* desktop_ = nullptr;
    GSettings* a11y_ = nullptr;
    Sample portalSample_;
    std::mutex queueMutex_;
    bool listening_ = false;
    guint pending_ = 0;

    template<class T> void disconnect(T*& object) {
        if (!object) return;
        g_signal_handlers_disconnect_by_data(object, this);
        g_clear_object(&object);
    }

    void publish() {
        if (!handler_) return;
        const auto s = snapshot();
        handler_(s.available, s.flags, s.rgba);
    }

    GSettings* settings(const char* name) {
        auto* source = g_settings_schema_source_get_default();
        auto* schema = source ? g_settings_schema_source_lookup(source, name, TRUE) : nullptr;
        if (!schema) return nullptr;
        auto* object = g_settings_schema_get_path(schema) ? g_settings_new_full(schema, nullptr, nullptr) : nullptr;
        g_settings_schema_unref(schema);
        if (object) g_signal_connect(object, "changed", G_CALLBACK(changed), this);
        return object;
    }

    // Some GSettings backends emit synchronously from the writer thread.
    // Post one source to the GTK loop, including when its context is temporarily
    // unowned. g_main_context_invoke could run inline on the wrong thread.
    static void changed(GSettings*, gchar* key, gpointer data) {
        if (std::strcmp(key, "color-scheme") && std::strcmp(key, "enable-animations") &&
            std::strcmp(key, "high-contrast")) return;
        auto& self = *static_cast<Observer*>(data);
        std::lock_guard<std::mutex> lock(self.queueMutex_);
        if (self.listening_ && !self.pending_) self.pending_ = g_idle_add(flush, data);
    }

    static gboolean flush(gpointer data) {
        auto& self = *static_cast<Observer*>(data);
        {
            std::lock_guard<std::mutex> lock(self.queueMutex_);
            self.pending_ = 0;
        }
        self.publish();
        return G_SOURCE_REMOVE;
    }

    static GVariant* value(GSettings* object, const char* key) {
        if (!object) return nullptr;
        GSettingsSchema* schema = nullptr;
        g_object_get(object, "settings-schema", &schema, nullptr);
        const bool present = g_settings_schema_has_key(schema, key);
        g_settings_schema_unref(schema);
        return present ? g_settings_get_value(object, key) : nullptr;
    }

    Sample snapshot() const {
        auto result = portalSample_;
        if (auto* v = value(desktop_, "color-scheme")) {
            if (!(result.available & scheme) && g_variant_is_of_type(v, G_VARIANT_TYPE_STRING)) {
                const auto* s = g_variant_get_string(v, nullptr);
                if (!std::strcmp(s, "prefer-dark")) result.set(scheme, true);
                else if (!std::strcmp(s, "prefer-light")) result.set(scheme, false);
            }
            g_variant_unref(v);
        }
        auto boolean = [&](GSettings* source, const char* key, uint32_t field, bool invert) {
            if (auto* v = value(source, key)) {
                if (!(result.available & field) && g_variant_is_of_type(v, G_VARIANT_TYPE_BOOLEAN))
                    result.set(field, bool(g_variant_get_boolean(v)) != invert);
                g_variant_unref(v);
            }
        };
        boolean(desktop_, "enable-animations", motion, true);
        boolean(a11y_, "high-contrast", contrast, false);
        return result;
    }

    void connect() {
        {
            std::lock_guard<std::mutex> lock(queueMutex_);
            listening_ = true;
        }
        // Other desktops can have GNOME schemas installed without using them.
        if (const auto* current = g_getenv("XDG_CURRENT_DESKTOP")) {
            auto** names = g_strsplit(current, ":", -1);
            if (g_strv_contains(names, "GNOME")) {
                desktop_ = settings("org.gnome.desktop.interface");
                a11y_ = settings("org.gnome.desktop.a11y.interface");
            }
            g_strfreev(names);
        }
        const auto* address = g_getenv("DBUS_SESSION_BUS_ADDRESS");
        if (!address || !*address) return;
        const auto flags = GDBusProxyFlags(G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES |
                                            G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START);
        portal_ = g_dbus_proxy_new_for_bus_sync(G_BUS_TYPE_SESSION, flags, nullptr,
            "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.Settings", nullptr, nullptr);
        if (!portal_) return;
        g_signal_connect(portal_, "g-signal", G_CALLBACK(signal), this);
        g_signal_connect(portal_, "notify::g-name-owner", G_CALLBACK(ownerChanged), this);
        refresh();
    }

    void refresh() {
        portalSample_ = {};
        auto* owner = g_dbus_proxy_get_name_owner(portal_);
        if (!owner) return;
        g_free(owner);
        // Only on explicit first use or a new service owner. No service
        // activation, repeated reads per key, or extra reads for SettingChanged.
        const char* groups[] = {group, nullptr};
        auto* reply = g_dbus_proxy_call_sync(portal_, "ReadAll", g_variant_new("(^as)", groups),
                                              G_DBUS_CALL_FLAGS_NO_AUTO_START, 75, nullptr, nullptr);
        if (!reply) return;
        if (g_variant_is_of_type(reply, G_VARIANT_TYPE("(a{sa{sv}})"))) {
            auto* all = g_variant_get_child_value(reply, 0);
            if (auto* values = g_variant_lookup_value(all, group, G_VARIANT_TYPE("a{sv}"))) {
                GVariantIter it;
                g_variant_iter_init(&it, values);
                const char* key;
                GVariant* v;
                while (g_variant_iter_loop(&it, "{&sv}", &key, &v)) portalSample_.update(key, v);
                g_variant_unref(values);
            }
            g_variant_unref(all);
        }
        g_variant_unref(reply);
    }

    static void ownerChanged(GObject*, GParamSpec*, gpointer data) {
        auto& self = *static_cast<Observer*>(data);
        self.refresh();
        self.publish();
    }

    static void signal(GDBusProxy*, gchar*, gchar* name, GVariant* args, gpointer data) {
        if (std::strcmp(name, "SettingChanged") ||
            !g_variant_is_of_type(args, G_VARIANT_TYPE("(ssv)"))) return;
        const char *ns, *key;
        GVariant* v;
        g_variant_get(args, "(&s&sv)", &ns, &key, &v);
        auto& self = *static_cast<Observer*>(data);
        const bool changed = !std::strcmp(ns, group) && self.portalSample_.update(key, v);
        g_variant_unref(v);
        if (changed) self.publish();
    }
};
} // namespace electrobun::appearance
