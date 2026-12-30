#pragma once

#ifdef ELECTROBUN_OPTIONAL_WEBKIT
#include "include/cef_api_hash.h"
#include "include/cef_parser.h"
#else
#include <JavaScriptCore/JavaScript.h>
#endif
#include <gio/gio.h>
#include <atomic>
#include <cstring>
#include <map>
#include <memory>
#include <string>

namespace electrobun::notifications {
using Handler = void (*)(const char *);
struct Options {
    std::string id, title, body, subtitle, payload;
    bool silent = false, showWhenFocused = true;
};

// Use the bundled renderer's JSON API without evaluating script. Keep app metadata
// local: only title, text, sound policy and the default action go to D-Bus.
inline bool parse(const char *json, Options &out) {
    if (!json || strlen(json) > 65536 || !g_utf8_validate(json, -1, nullptr)) return false;
#ifdef ELECTROBUN_OPTIONAL_WEBKIT
    // A direct embedder can submit before CefInitialize negotiates the
    // version. CEF value wrappers require a selected API even for parsing.
    if (!cef_api_hash(CEF_API_VERSION, 0)) return false;
    auto root = CefParseJSON(json, strlen(json), JSON_PARSER_RFC);
    if (!root || root->GetType() != VTYPE_DICTIONARY) return false;
    auto object = root->GetDictionary();
    auto text = [&](const char *key, std::string &dest, bool required) {
        if (!object->HasKey(key)) return !required;
        if (object->GetType(key) != VTYPE_STRING) return false;
        dest = object->GetString(key).ToString();
        return dest.find('\0') == std::string::npos;
    };
    auto flag = [&](const char *key, bool &dest) {
        if (!object->HasKey(key)) return true;
        if (object->GetType(key) != VTYPE_BOOL) return false;
        dest = object->GetBool(key);
        return true;
    };
    auto append = [&](const char *key) {
        if (!object->HasKey(key)) return true;
        auto encoded = CefWriteJSON(object->GetValue(key), JSON_WRITER_DEFAULT).ToString();
        if (encoded.empty()) return false;
        out.payload += std::string(",\"") + key + "\":" + encoded;
        return true;
    };
#else
    auto context = JSGlobalContextCreate(nullptr);
    const auto release = std::unique_ptr<OpaqueJSContext, decltype(&JSGlobalContextRelease)>(
        context, JSGlobalContextRelease);
    JSStringRef source = JSStringCreateWithUTF8CString(json);
    JSValueRef parsed = JSValueMakeFromJSONString(context, source);
    JSStringRelease(source);
    if (!parsed || !JSValueIsObject(context, parsed) || JSValueIsArray(context, parsed)) return false;
    JSObjectRef object = JSValueToObject(context, parsed, nullptr);
    auto field = [&](const char *key) {
        JSStringRef name = JSStringCreateWithUTF8CString(key);
        JSValueRef value = JSObjectGetProperty(context, object, name, nullptr);
        JSStringRelease(name);
        return value;
    };
    auto text = [&](const char *key, std::string &dest, bool required) {
        auto value = field(key);
        if (JSValueIsUndefined(context, value)) return !required;
        if (!JSValueIsString(context, value)) return false;
        auto str = JSValueToStringCopy(context, value, nullptr);
        dest.resize(JSStringGetMaximumUTF8CStringSize(str));
        auto n = JSStringGetUTF8CString(str, dest.data(), dest.size());
        JSStringRelease(str);
        if (!n) return false;
        dest.resize(n - 1);
        return dest.find('\0') == std::string::npos;
    };
    auto flag = [&](const char *key, bool &dest) {
        auto value = field(key);
        if (JSValueIsUndefined(context, value)) return true;
        if (!JSValueIsBoolean(context, value)) return false;
        dest = JSValueToBoolean(context, value);
        return true;
    };
    auto append = [&](const char *key) {
        auto value = field(key);
        if (JSValueIsUndefined(context, value)) return true;
        auto str = JSValueCreateJSONString(context, value, 0, nullptr);
        if (!str) return false;
        std::string encoded(JSStringGetMaximumUTF8CStringSize(str), '\0');
        auto n = JSStringGetUTF8CString(str, encoded.data(), encoded.size());
        JSStringRelease(str);
        if (!n) return false;
        out.payload += std::string(",\"") + key + "\":";
        out.payload.append(encoded, 0, n - 1);
        return true;
    };
#endif
    if (!text("id", out.id, true) || out.id.empty() || out.id.size() > 256 ||
        !text("title", out.title, true) || !text("body", out.body, false) ||
        !text("subtitle", out.subtitle, false) || !flag("silent", out.silent) ||
        !flag("showWhenFocused", out.showWhenFocused)) return false;

    out.payload = R"({"actionIdentifier":"default")";
    if (!append("id") || !append("data")) return false;
    out.payload += '}';
    return out.payload.size() <= 65536;
}

// One process-lifetime controller on the GTK context. Fire-and-forget
// registration is also used before startup and after the UI loop stops.
class Controller {
    static constexpr auto service = "org.freedesktop.Notifications";
    struct Request {
        Controller *owner;
        uint64_t epoch;
        std::string id, payload;
    };
    GDBusProxy *proxy = nullptr;
    std::atomic<Handler> callback{nullptr};
    std::atomic<uint64_t> epoch{0};
    std::map<guint32, Request> active;
    unsigned pending = 0;
    bool stopped = false;

    static void delivered(GObject *source, GAsyncResult *result, gpointer data) {
        std::unique_ptr<Request> request(static_cast<Request *>(data));
        Controller &self = *request->owner;
        --self.pending;
        GVariant *reply = g_dbus_proxy_call_finish(G_DBUS_PROXY(source), result, nullptr);
        if (!reply) return;
        guint32 number = 0;
        if (g_variant_is_of_type(reply, G_VARIANT_TYPE("(u)"))) g_variant_get(reply, "(u)", &number);
        g_variant_unref(reply);
        if (!number || self.stopped || self.epoch.load() != request->epoch) return;
        self.active.insert_or_assign(number, std::move(*request));
    }

    static void signal(GDBusProxy *, gchar *, gchar *name, GVariant *args, gpointer user) {
        auto &self = *static_cast<Controller *>(user);
        guint32 number;
        if (!strcmp(name, "NotificationClosed") && g_variant_is_of_type(args, G_VARIANT_TYPE("(uu)"))) {
            guint32 reason;
            g_variant_get(args, "(uu)", &number, &reason);
            self.active.erase(number);
            return;
        }
        if (strcmp(name, "ActionInvoked") || !g_variant_is_of_type(args, G_VARIANT_TYPE("(us)"))) return;
        const char *action;
        g_variant_get(args, "(u&s)", &number, &action);
        if (strcmp(action, "default")) return;
        auto it = self.active.find(number);
        if (it == self.active.end()) return;
        Request item = std::move(it->second);
        self.active.erase(it);
        Handler handler = self.callback.load();
        if (handler && !self.stopped && self.epoch.load() == item.epoch) handler(item.payload.c_str());
    }

    static void changed(GObject *, GParamSpec *, gpointer user) {
        auto &self = *static_cast<Controller *>(user);
        // A new daemon can reuse every number assigned by its predecessor.
        self.epoch++;
        self.active.clear();
    }

public:
    void listen(Handler handler) {
        if (callback.exchange(handler) != handler) epoch++;
    }
    void stop() {
        stopped = true;
        listen(nullptr);
        active.clear();
        if (proxy) {
            g_signal_handlers_disconnect_by_data(proxy, this);
            g_clear_object(&proxy);
        }
    }
    bool submit(const char *json, const char *app, bool focused) {
        Options options;
        if (stopped || !parse(json, options)) return false;
        if (focused && !options.showWhenFocused) return true;
        if (!proxy) {
            proxy = g_dbus_proxy_new_for_bus_sync(G_BUS_TYPE_SESSION, G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES,
                nullptr, service, "/org/freedesktop/Notifications", service, nullptr, nullptr);
            if (!proxy) return false;
            g_signal_connect(proxy, "g-signal", G_CALLBACK(signal), this);
            g_signal_connect(proxy, "notify::g-name-owner", G_CALLBACK(changed), this);
        }
        gchar *owner = g_dbus_proxy_get_name_owner(proxy);
        if (!owner) return false;
        g_free(owner);
        if (pending >= 64) return false;
        guint32 replaces = 0;
        for (const auto &entry : active) {
            if (entry.second.id == options.id) { replaces = entry.first; break; }
        }
        if (!replaces && pending + active.size() >= 256) return false;
        if (!options.subtitle.empty()) options.body = options.subtitle + (options.body.empty() ? "" : "\n" + options.body);
        gchar *body = g_markup_escape_text(options.body.c_str(), -1);
        const char *actions[] = {"default", "Open", nullptr};
        GVariantBuilder hints;
        g_variant_builder_init(&hints, G_VARIANT_TYPE_VARDICT);
        if (options.silent)
            g_variant_builder_add(&hints, "{sv}", "suppress-sound", g_variant_new_boolean(TRUE));
        ++pending;
        g_dbus_proxy_call(proxy, "Notify", g_variant_new("(susss^asa{sv}i)", app, replaces, "",
            options.title.c_str(), body, actions, &hints, -1), G_DBUS_CALL_FLAGS_NONE, 5000, nullptr,
            delivered, new Request{this, epoch.load(), std::move(options.id), std::move(options.payload)});
        g_free(body);
        return true;
    }
};
} // namespace electrobun::notifications
