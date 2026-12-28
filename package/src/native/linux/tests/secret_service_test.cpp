#include "../secret_service.h"

#include <array>
#include <atomic>
#include <cassert>
#include <string>
#include <thread>

namespace electrobun::secrets {
struct Value {
    char* bytes;
    gsize length;
    GDestroyNotify destroy;
};
}

namespace {
using namespace electrobun::secrets;
using Buffer = std::array<uint8_t, capacity>;
const std::string service = "Electrobun.v1." + std::string(64, 'a');
const std::string account(64, 'b');
Buffer stored{};
gsize storedSize = 0;
int resolutions = 0, objects = 0, searches = 0, writes = 0, releases = 0, loads = 0;
bool storeLocked = false, itemLocked = false, missingStore = false, duplicate = false;
bool cancelWrite = false, denyDelete = false, plaintext = false, oversized = false;

template<typename T> T* object() {
    auto* obj = G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr));
    ++objects;
    g_object_weak_ref(obj, [](gpointer, GObject*) { --objects; }, nullptr);
    return reinterpret_cast<T*>(obj);
}

bool matches(GHashTable* attrs) {
    assert(g_hash_table_size(attrs) == 2);
    return g_str_equal(g_hash_table_lookup(attrs, "electrobun-service"), service.c_str()) &&
        g_str_equal(g_hash_table_lookup(attrs, "electrobun-account"), account.c_str());
}

// No dependency on a real desktop, libsecret, session bus, or user profile.
const Api* mock() {
    ++resolutions;
    static const Api api{
        [] { return g_quark_from_static_string("mock-secret-error"); },
        [] { return G_TYPE_OBJECT; },
        [](GType type, const char* bus, guint flags, GCancellable*, GError**) {
            assert(type == G_TYPE_OBJECT && g_str_equal(bus, "org.freedesktop.secrets"));
            assert(flags == openSession);
            return object<Service>();
        },
        [](Service*) { return plaintext ? "plain" : "dh-ietf1024-sha256-aes128-cbc-pkcs7"; },
        [](Service*, const char* alias, guint flags, GCancellable*, GError**) {
            assert(g_str_equal(alias, "default") && flags == 0 && !plaintext);
            return missingStore ? nullptr : object<Collection>();
        },
        [](Collection*) -> gboolean { return storeLocked; },
        [](Collection*, const Schema*, GHashTable* attrs, guint flags, GCancellable*, GError**) -> GList* {
            assert(flags == 2 && !storeLocked);
            ++searches;
            if (!storedSize || !matches(attrs)) return nullptr;
            GList* list = g_list_append(nullptr, object<Item>());
            return duplicate ? g_list_append(list, object<Item>()) : list;
        },
        [](Item*) -> gboolean { return itemLocked; },
        [](Item*, GCancellable*, GError**) -> gboolean { ++loads; return TRUE; },
        [](Item*) {
            return new Value{reinterpret_cast<char*>(stored.data()), oversized ? capacity + 1 : storedSize, nullptr};
        },
        [](Collection*, const Schema*, GHashTable* attrs, const char* label, Value* value,
           guint flags, GCancellable*, GError**) -> Item* {
            assert(matches(attrs) && flags == 2 && !itemLocked);
            assert(g_str_equal(label, "Electrobun application secret"));
            ++writes;
            if (cancelWrite) return nullptr;
            stored.fill(0);
            storedSize = value->length;
            memcpy(stored.data(), value->bytes, storedSize);
            return object<Item>();
        },
        [](Item*, GCancellable*, GError** error) -> gboolean {
            assert(!itemLocked);
            if (denyDelete) {
                g_set_error_literal(error, G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED, "not for the caller");
                return FALSE;
            }
            stored.fill(0);
            storedSize = 0;
            return TRUE;
        },
        [](char* bytes, gssize length, const char* type, GDestroyNotify destroy) {
            assert(g_str_equal(type, "application/octet-stream") && destroy == discard);
            return new Value{bytes, static_cast<gsize>(length), destroy};
        },
        [](Value* value, gsize* length) -> const char* { *length = value->length; return value->bytes; },
        [](gpointer value) {
            auto* v = static_cast<Value*>(value);
            if (v->destroy) { v->destroy(v->bytes); ++releases; }
            delete v;
        },
    };
    return &api;
}

void expectError(GQuark domain, int code, Result expected) {
    g_autoptr(GError) error = g_error_new_literal(domain, code, "private backend message");
    assert(status(*mock(), error) == expected);
}

// When libsecret is installed, check the actual dynamic interface against
// a denial-only mock. Start a private bus before any session bus connection.
void checkPrivateBus() {
    g_autofree char* daemon = g_find_program_in_path("dbus-daemon");
    if (!daemon) return;
    g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus);
    assert(g_strcmp0(g_getenv("DBUS_SESSION_BUS_ADDRESS"), g_test_dbus_get_bus_address(bus)) == 0);
    g_autoptr(GDBusConnection) connection = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    assert(connection);
    const char* xml =
        "<node><interface name='org.freedesktop.Secret.Service'>"
        "<method name='OpenSession'><arg type='s' direction='in'/><arg type='v' direction='in'/>"
        "<arg type='v' direction='out'/><arg type='o' direction='out'/></method>"
        "<property name='Collections' type='ao' access='read'/></interface></node>";
    g_autoptr(GDBusNodeInfo) info = g_dbus_node_info_new_for_xml(xml, nullptr);
    unsigned count = 0;
    static const GDBusInterfaceVTable vtable{
        [](GDBusConnection*, const char*, const char*, const char*, const char* method,
           GVariant*, GDBusMethodInvocation* request, gpointer data) {
            assert(g_str_equal(method, "OpenSession"));
            ++*static_cast<unsigned*>(data);
            g_dbus_method_invocation_return_dbus_error(request,
                "org.freedesktop.DBus.Error.AccessDenied", "mock denial");
        },
        [](GDBusConnection*, const char*, const char*, const char*, const char*, GError**, gpointer) {
            return g_variant_new_objv(nullptr, 0);
        },
        nullptr, {},
    };
    const auto objectId = g_dbus_connection_register_object(connection, "/org/freedesktop/secrets",
        info->interfaces[0], &vtable, &count, nullptr, nullptr);
    assert(objectId);
    g_autoptr(GVariant) result = g_dbus_connection_call_sync(connection, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
        g_variant_new("(su)", "org.freedesktop.secrets", 4), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, nullptr, nullptr);
    guint32 acquired = 0;
    assert(result);
    g_variant_get(result, "(u)", &acquired);
    assert(acquired == 1);
    if (systemApi()) {
        std::atomic<bool> done{false};
        std::thread worker([&] {
            Buffer output{};
            uint32_t used = 999;
            assert(run(false, 1, service.c_str(), account.c_str(), output.data(), capacity, &used) == denied);
            assert(!used);
            done.store(true);
        });
        while (!done.load()) {
            g_main_context_iteration(nullptr, FALSE);
            g_usleep(1000);
        }
        worker.join();
        assert(count == 1);
    }
    g_dbus_connection_unregister_object(connection, objectId);
    g_clear_object(&connection);
    g_test_dbus_down(bus);
}
}

int main() {
    uint32_t used = 999;
    Buffer data{}, empty{};
    auto call = [&](uint32_t op, uint32_t length, bool ui = false) {
        auto result = run(ui, op, service.c_str(), account.c_str(),
            op == 3 ? nullptr : data.data(), length, &used, mock);
        assert(!objects);
        if (op != 1 || result != ok) assert(used == 0);
        if (op == 1 && length == capacity && result != ok) assert(data == empty);
        return result;
    };
    data.fill(0xa5);
    assert(call(1, capacity, true) == wouldBlock);
    assert(call(2, 1, true) == wouldBlock && call(3, 0, true) == wouldBlock);
    assert(call(0, 0) == invalidArgument && call(1, 0) == invalidArgument);
    assert(call(2, 0) == invalidArgument && call(2, capacity + 1) == invalidArgument);
    assert(call(3, 1) == invalidArgument);
    assert(run(false, 1, "invalid", account.c_str(), data.data(), capacity, &used, mock) == invalidArgument);
    assert(run(false, 1, service.c_str(), "bad", data.data(), capacity, &used, mock) == invalidArgument);
    assert(!resolutions);
    assert(run(false, 1, service.c_str(), account.c_str(), data.data(), capacity, &used,
               []() -> const Api* { return nullptr; }) == unavailable);
    plaintext = true;
    assert(call(2, 1) == unavailable);
    plaintext = false;
    missingStore = true;
    assert(call(1, capacity) == unavailable);
    missingStore = false;
    storeLocked = true;
    assert(call(1, capacity) == locked && call(2, 1) == locked && call(3, 0) == locked);
    assert(!searches && !writes);
    storeLocked = false;
    assert(call(1, capacity) == notFound && call(3, 0) == notFound);
    data[0] = 0;
    data[1] = 0xff;
    assert(call(2, 2) == ok && data[1] == 0xff);
    data.fill(0xa5);
    assert(call(1, capacity) == ok && used == 2 && data == stored && loads == 1);
    for (size_t i = 0; i < data.size(); ++i) data[i] = static_cast<uint8_t>(i);
    assert(call(2, capacity) == ok && call(1, capacity) == ok);
    assert(used == capacity && data == stored && loads == 2);
    const std::string other(64, 'e');
    assert(run(false, 1, service.c_str(), other.c_str(), data.data(), capacity, &used, mock) == notFound);
    assert(run(false, 1, ("Electrobun.v1." + other).c_str(), account.c_str(),
               data.data(), capacity, &used, mock) == notFound);

    itemLocked = true;
    assert(call(1, capacity) == locked && call(2, 1) == locked && call(3, 0) == locked);
    itemLocked = false;
    duplicate = true;
    assert(call(1, capacity) == failed && call(3, 0) == failed);
    duplicate = false;
    assert(loads == 2 && writes == 2);
    oversized = true;
    assert(call(1, capacity) == failed);
    oversized = false;
    cancelWrite = true;
    assert(call(2, 1) == cancelled && releases == writes);
    denyDelete = true;
    assert(call(3, 0) == denied);
    denyDelete = false;
    assert(call(3, 0) == ok && call(3, 0) == notFound && call(1, capacity) == notFound);
    expectError(mock()->error_get_quark(), 2, locked);
    expectError(mock()->error_get_quark(), 3, notFound);
    expectError(G_IO_ERROR, G_IO_ERROR_CANCELLED, cancelled);
    expectError(G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED, denied);
    expectError(G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN, unavailable);
    expectError(G_IO_ERROR, G_IO_ERROR_TIMED_OUT, failed);
    assert(!objects);
    checkPrivateBus();
    g_print("PASS mock Secret Service\n");
}
