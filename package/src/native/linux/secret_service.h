#pragma once

#include <gio/gio.h>
#include <dlfcn.h>
#include <cstdint>
#include <cstring>
#include <memory>

namespace electrobun::secrets {

enum Result : uint32_t {
    ok = 0, unavailable = 1, denied = 2, cancelled = 3, failed = 4,
    invalidArgument = 5, wouldBlock = 8, notFound = 10, locked = 11,
};
constexpr uint32_t capacity = 2048;

// Only libsecret's public 1.x ABI. The opaque types and flag values keep
// both the dependency and its development package optional.
struct Service;
struct Collection;
struct Item;
struct Value;
struct Schema;
constexpr guint openSession = 1u << 1;
constexpr guint searchAll = 1u << 1; // Neither unlock nor preload values.
constexpr guint replaceItem = 1u << 1;
struct Api {
    GQuark (*error_get_quark)();
    GType (*service_get_type)();
    Service* (*service_open_sync)(GType, const char*, guint, GCancellable*, GError**);
    const char* (*service_get_session_algorithms)(Service*);
    Collection* (*collection_for_alias_sync)(Service*, const char*, guint, GCancellable*, GError**);
    gboolean (*collection_get_locked)(Collection*);
    GList* (*collection_search_sync)(Collection*, const Schema*, GHashTable*, guint, GCancellable*, GError**);
    gboolean (*item_get_locked)(Item*);
    gboolean (*item_load_secret_sync)(Item*, GCancellable*, GError**);
    Value* (*item_get_secret)(Item*);
    Item* (*item_create_sync)(Collection*, const Schema*, GHashTable*, const char*, Value*, guint,
                              GCancellable*, GError**);
    gboolean (*item_delete_sync)(Item*, GCancellable*, GError**);
    Value* (*value_new_full)(char*, gssize, const char*, GDestroyNotify);
    const char* (*value_get)(Value*, gsize*);
    void (*value_unref)(gpointer);
};

inline const Api* systemApi() {
    // Keep a successfully resolved module resident. Its registered GTypes
    // and GIO callbacks can outlive any one operation.
    static const auto api = [] {
        void* module = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
        if (!module) return Api{};
        Api a{};
#define BIND_SECRET(name) \
        a.name = reinterpret_cast<decltype(a.name)>(dlsym(module, "secret_" #name)); \
        if (!a.name) { dlclose(module); return Api{}; }
        BIND_SECRET(error_get_quark)
        BIND_SECRET(service_get_type)
        BIND_SECRET(service_open_sync)
        BIND_SECRET(service_get_session_algorithms)
        BIND_SECRET(collection_for_alias_sync)
        BIND_SECRET(collection_get_locked)
        BIND_SECRET(collection_search_sync)
        BIND_SECRET(item_get_locked)
        BIND_SECRET(item_load_secret_sync)
        BIND_SECRET(item_get_secret)
        BIND_SECRET(item_create_sync)
        BIND_SECRET(item_delete_sync)
        BIND_SECRET(value_new_full)
        BIND_SECRET(value_get)
        BIND_SECRET(value_unref)
#undef BIND_SECRET
        return a;
    }();
    return api.service_open_sync ? &api : nullptr;
}

inline Result status(const Api& api, const GError* error, Result fallback = failed) {
    if (!error) return fallback;
    if (g_error_matches(error, api.error_get_quark(), 2)) return locked; // SECRET_ERROR_IS_LOCKED
    if (g_error_matches(error, api.error_get_quark(), 3)) return notFound; // SECRET_ERROR_NO_SUCH_OBJECT
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) return cancelled;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_AUTH_FAILED)) return denied;
    if (g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NAME_HAS_NO_OWNER) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_DISCONNECTED) ||
        g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED) ||
        g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CONNECTION_REFUSED) ||
        g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND)) return unavailable;
    return failed;
}

inline bool digest(const char* text) {
    if (!text) return false;
    for (unsigned i = 0; i < 64; ++i) {
        const auto c = text[i];
        if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f')) return false;
    }
    return text[64] == '\0';
}

inline void discard(gpointer bytes) {
    explicit_bzero(bytes, capacity + 1);
    g_free(bytes);
}

template<typename T> using Object = std::unique_ptr<T, decltype(&g_object_unref)>;
inline Result run(bool uiThread, uint32_t op, const char* service, const char* account,
                  uint8_t* data, uint32_t length, uint32_t* used,
                  const Api* (*resolve)() = systemApi) {
    if (used) *used = 0;
    if (op == 1 && data && length == capacity) explicit_bzero(data, capacity);
    if (uiThread) return wouldBlock;
    constexpr char prefix[] = "Electrobun.v1.";
    if (!used || !service || strncmp(service, prefix, sizeof(prefix) - 1) ||
        !digest(service + sizeof(prefix) - 1) || !digest(account) ||
        !((op == 1 && data && length == capacity) ||
          (op == 2 && data && length && length <= capacity) ||
          (op == 3 && !data && !length))) return invalidArgument;

    const auto* api = resolve();
    if (!api) return unavailable;
    g_autoptr(GError) error = nullptr;
    // A fresh proxy avoids retaining previously loaded items. Reject a
    // plaintext session before sending attributes or requesting any secret.
    Object<Service> proxy(api->service_open_sync(api->service_get_type(), "org.freedesktop.secrets",
        openSession, nullptr, &error), g_object_unref);
    if (!proxy) return status(*api, error, unavailable);
    if (g_strcmp0(api->service_get_session_algorithms(proxy.get()),
                  "dh-ietf1024-sha256-aes128-cbc-pkcs7") != 0) return unavailable;
    Object<Collection> collection(api->collection_for_alias_sync(
        proxy.get(), "default", 0, nullptr, &error), g_object_unref);
    if (!collection) return status(*api, error, unavailable);
    if (api->collection_get_locked(collection.get())) return locked;

    g_autoptr(GHashTable) attrs = g_hash_table_new(g_str_hash, g_str_equal);
    g_hash_table_insert(attrs, const_cast<char*>("electrobun-service"), const_cast<char*>(service));
    g_hash_table_insert(attrs, const_cast<char*>("electrobun-account"), const_cast<char*>(account));
    g_autolist(GObject) found = api->collection_search_sync(
        collection.get(), nullptr, attrs, searchAll, nullptr, &error);
    if (error) return status(*api, error);
    if (found && found->next) return failed; // Do not choose between ambiguous entries.
    auto* item = found ? static_cast<Item*>(found->data) : nullptr;
    if (item && api->item_get_locked(item)) return locked;

    using Secret = std::unique_ptr<Value, decltype(api->value_unref)>;
    if (op == 2) {
        auto* copy = static_cast<char*>(g_malloc0(capacity + 1));
        memcpy(copy, data, length);
        Secret value(api->value_new_full(copy, length, "application/octet-stream", discard), api->value_unref);
        if (!value) { discard(copy); return failed; }
        Object<Item> created(api->item_create_sync(collection.get(), nullptr, attrs,
            "Electrobun application secret", value.get(), replaceItem, nullptr, &error), g_object_unref);
        return created ? ok : status(*api, error, cancelled);
    }
    if (!item) return notFound;
    if (op == 3) return api->item_delete_sync(item, nullptr, &error)
        ? ok : status(*api, error, cancelled);
    if (!api->item_load_secret_sync(item, nullptr, &error)) return status(*api, error);
    Secret value(api->item_get_secret(item), api->value_unref);
    if (!value) return failed;
    gsize count = 0;
    const char* bytes = api->value_get(value.get(), &count);
    if (!bytes || !count || count > capacity) return failed;
    memcpy(data, bytes, count);
    *used = static_cast<uint32_t>(count);
    return ok;
}

} // namespace electrobun::secrets
