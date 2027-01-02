// Standalone, single-scene Spark host. Both guest engines dispatch through this
// table. No pointers into guest memory survive a host import callback.
#include "platform.h"
#include "../scene_input.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#else
#include <dlfcn.h>
#include <unistd.h>
#include <limits.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#endif

extern "C" {
int thunderCreate(const void *, unsigned, const uint32_t *, unsigned, unsigned, unsigned);
bool thunderRelease(int);
bool thunderIndexed(const float *, unsigned, int32_t);
void thunderBegin();
}

namespace compact {
Window window = {"Spark", 940, 610};
Menu menu;
Input input;
bool smoke;
static bool dirty, failed, submitted, inFrame;
static unsigned frames, draws;
static void fail(const char *why) {
    if (!failed)
        fprintf(stderr, "Spark compact: %s\n", why);
    failed = true;
}

void key(unsigned code, const char *name, unsigned mods, bool down, bool repeat) {
    auto &s = sceneInput();
    s.keys = input.keys;
    s.pressedKeys = input.pressed;
    // Both hosts use Thunder's key mapping. Slot zero belongs to this window.
    sceneViews[0] = &input;
    sceneKey(&input, code, mods, down, repeat, nullptr, name);
    input.keys = s.keys;
    input.pressed = s.pressedKeys;
}

struct Memory {
    uint8_t *data;
    size_t size;
    void *at(uint32_t p, size_t n, unsigned alignment = 1) {
        if (!data || p > size || n > size - p || p % alignment)
            return nullptr;
        return data + p;
    }
    const float *floats(uint32_t p, unsigned n) {
        auto v = (const float *)at(p, n * 4, 4);
        if (!v)
            return nullptr;
        for (unsigned i = 0; i < n; i++)
            if (!isfinite(v[i]))
                return nullptr;
        return v;
    }
    // AssemblyScript strings are length-prefixed UTF-16LE.
    template <size_t N> bool string(uint32_t p, char (&out)[N]) {
        if (p < 4 || !at(p - 4, 4, 2))
            return false;
        uint32_t n;
        memcpy(&n, data + p - 4, 4);
        auto s = (const uint16_t *)at(p, n, 2);
        if (!s || (n & 1) || n / 2 > maxTextUnits || n / 2 >= N)
            return false;
        size_t used = 0;
        for (unsigned i = 0; i < n / 2; i++) {
            unsigned u = s[i];
            if (!u)
                return false;
            if (u >= 0xd800 && u <= 0xdfff) {
                if (u >= 0xdc00 || ++i == n / 2 || (s[i] & 0xfc00) != 0xdc00)
                    return false;
                u = 65536 + ((u - 0xd800) << 10) + (s[i] - 0xdc00);
            }
            unsigned len = u < 128 ? 1 : u < 2048 ? 2 : u < 65536 ? 3 : 4;
            if (used + len >= N)
                return false;
            for (unsigned j = len - 1; j > 0; j--) {
                out[used + j] = char(128 | (u & 63));
                u >>= 6;
            }
            out[used] = char(u | (len == 1 ? 0 : len == 2 ? 192 : len == 3 ? 224 : 240));
            used += len;
        }
        out[used] = 0;
        return true;
    }
};
static uint32_t pack(float x) {
    uint32_t v;
    memcpy(&v, &x, 4);
    return v;
}
static float unpack(uint32_t x) {
    float v;
    memcpy(&v, &x, 4);
    return v;
}

#define IMPORTS(X) \
    X(env, abort, viiii) \
    X(hop, window, vi) \
    X(hop, size, vff) \
    X(hop, transparent, vi) \
    X(hop, alwaysOnTop, vi) \
    X(hop, pointerPassthrough, vi) \
    X(hop, move, vii) \
    X(hop, tray, vi) \
    X(hop, trayItem, vii) \
    X(hop, trayCheckbox, viii) \
    X(hop, cursorPoint, ii) \
    X(hop, displays, iiii) \
    X(hop, input, ii) \
    X(hop, resource, iiiiii) \
    X(hop, indexed, viii) \
    X(hop, submit, vii)
struct Entry {
    const char *module, *name, *signature;
};
#define BIND(m, n, s) {#m, #n, #s},
static const Entry imports[] = {IMPORTS(BIND)};
#define ID(m, n, s) n,
enum class Op { IMPORTS(ID) };
static constexpr unsigned importCount = sizeof imports / sizeof imports[0];
using HostCall = uint64_t (*)(void *, uint32_t, uint8_t *, size_t, const uint64_t *);

// Labels are replaced by action name. Own both strings independently of
// the guest, and keep the action stable while its callback edits the menu.
static bool setItem(const char *label, const char *action, bool checkbox, bool checked) {
    unsigned i = 0;
    while (i < menu.count && strcmp(menu.items[i].action, action))
        ++i;
    if (i == menu.capacity) {
        if (menu.capacity > UINT32_MAX / 2) return false;
        unsigned capacity = menu.capacity ? menu.capacity * 2 : 8;
        auto items = static_cast<Item *>(realloc(menu.items, sizeof(Item) * capacity));
        if (!items) return false;
        menu.items = items;
        menu.capacity = capacity;
    }
    auto title = strdup(label);
    if (!title) return false;
    if (i == menu.count) {
        auto name = strdup(action);
        if (!name) {
            free(title);
            return false;
        }
        menu.items[i] = {};
        menu.items[i].action = name;
        ++menu.count;
    }
    Item &item = menu.items[i];
    free(const_cast<char *>(item.title));
    item.title = title;
    item.checkbox = checkbox;
    item.checked = checked;
    dirty = true;
    return true;
}

static void clearMenu() {
    for (unsigned i = 0; i < menu.count; ++i) {
        free(const_cast<char *>(menu.items[i].action));
        free(const_cast<char *>(menu.items[i].title));
    }
    free(menu.items);
    menu = {};
}

static int upload(Memory m, const uint64_t *a) {
    int kind = (int32_t)a[0];
    if (kind > 0)
        return thunderRelease(kind) ? 0 : -1;
    unsigned x = a[2], y = a[4];
    if (!x || !y)
        return -1;
    if (kind == -1) {
        if (x > 2048 || y > 2048)
            return -1;
        unsigned length = x * y * 4;
        auto pixels = m.at(a[1], length);
        return pixels ? thunderCreate(pixels, length, nullptr, 0, x, y) : -1;
    }
    if (kind || x > 65536 || y > 393216 || y % 3)
        return -1;
    auto data = m.floats(a[1], x * 11);
    auto indices = (const uint32_t *)m.at(a[3], y * 4, 4);
    if (!data || !indices)
        return -1;
    for (unsigned i = 0; i < y; i++)
        if (indices[i] >= x)
            return -1;
    return thunderCreate(data, x * 44, indices, y, 0, 0);
}

static uint64_t dispatch(void *, uint32_t index, uint8_t *data, size_t size, const uint64_t *a) {
    if (failed)
        return 0;
    Memory m{data, size};
    switch (Op(index)) {
    case Op::abort:
        fail("guest aborted");
        return 0;
    case Op::window:
        if (m.string(a[0], window.title))
            return 0;
        break;
    case Op::size: {
        float w = unpack(a[0]), h = unpack(a[1]);
        if (!(w >= 64 && w <= 8192 && h >= 64 && h <= 8192))
            break;
        window.width = int(w);
        window.height = int(h);
        return 0;
    }
    case Op::transparent:
        window.transparent = a[0] != 0;
        return 0;
    case Op::alwaysOnTop:
        window.topmost = a[0] != 0;
        return 0;
    case Op::pointerPassthrough:
        window.passthrough = a[0] != 0;
        return 0;
    case Op::move:
        move((int32_t)a[0], (int32_t)a[1]);
        return 0;
    case Op::tray:
        if (m.string(a[0], menu.show))
            return 0;
        break;
    case Op::trayItem:
    case Op::trayCheckbox: {
        Text title, action;
        if (!m.string(a[0], title) || !m.string(a[1], action) || !action[0])
            break;
        const bool checkbox = Op(index) == Op::trayCheckbox;
        if (setItem(title, action, checkbox, checkbox && a[2])) return 0;
        break;
    }
    case Op::cursorPoint: {
        double xy[2];
        void *p = m.at(a[0], sizeof xy);
        if (!p || !cursor(xy))
            return 0;
        memcpy(p, xy, sizeof xy);
        return 1;
    }
    case Op::displays: {
        double records[32 * 11];
        if (!a[1] || a[1] > 32)
            return 0;
        void *p = m.at(a[0], a[1] * 11 * sizeof(double));
        if (!p)
            return 0;
        unsigned count = displays(records, a[1], a[2] != 0);
        if (count > a[1])
            break;
        memcpy(p, records, count * 11 * sizeof(double));
        return count;
    }
    case Op::input: {
        if (a[0] == 5)
            return pack(reducedMotion() ? 1 : 0);
        auto &s = sceneInput();
        s.width = window.width;
        s.height = window.height;
        s.pixelWidth = input.pixelWidth;
        s.pixelHeight = input.pixelHeight;
        s.x = input.x;
        s.y = input.y;
        s.moved = input.moved;
        s.keys = input.keys;
        s.pressedKeys = input.pressed;
        s.wheel = input.wheel;
        s.secondary = input.secondary;
        // Only the key bitset is returned as a numeric i32. The other channels
        // carry the bit pattern of a float, including boolean inputs.
        const float value = thunderInput(a[0]);
        return a[0] == 2 ? uint32_t(value) : pack(value);
    }
    case Op::resource: {
        if ((int32_t)a[0] <= 0 && (!inFrame || submitted))
            return 0;
        int handle = upload(m, a);
        if (handle < 0 || (!handle && (int32_t)a[0] <= 0))
            break;
        return handle;
    }
    case Op::indexed:
    case Op::submit: {
        if (!inFrame || submitted)
            break;
        unsigned count = a[1];
        const float *vertices = nullptr;
        if (Op(index) == Op::indexed) {
            if (count > 1024)
                break;
            auto d = m.floats(a[0], 48 * count);
            if (!d || !thunderIndexed(d, count, a[2]))
                break;
        } else {
            if (count > 49152 || count % 3)
                break;
            vertices = m.floats(a[0], 7 * count);
            if (!vertices)
                break;
        }
        submitted = true;
        if (!present(vertices, vertices ? count : 0))
            fail("presentation failed");
        else
            draws++;
        return 0;
    }
    }
    fail(index < importCount ? imports[index].name : "invalid import");
    return 0;
}

#ifdef _WIN32
using Path = const wchar_t *;
#else
using Path = const char *;
#endif
#ifdef COMPACT_AOT
static void *guest;
static const Entry *exports;
static uint32_t exportCount, mapping[importCount];
using Call = int (*)(void *, uint32_t, const uint64_t *, size_t, uint64_t *);
static Call invoke;
static void (*closeGuest)(void *);
static uint64_t bridge(void *, uint32_t index, uint8_t *data, size_t size, const uint64_t *a) {
    if (index >= importCount) {
        fail("bad import index");
        return 0;
    }
    return dispatch(nullptr, mapping[index], data, size, a);
}
static bool load(Path path) {
#ifdef _WIN32
    auto lib = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    auto symbol = [lib](const char *s) { return GetProcAddress(lib, s); };
#else
    auto lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    auto symbol = [lib](const char *s) { return dlsym(lib, s); };
#endif
    if (!lib)
        return false;
    auto entries = (const Entry *(*)(int, uint32_t *))symbol("spark_aot_v1_entries");
    auto open = (void *(*)(void *, HostCall))symbol("spark_aot_v1_open");
    closeGuest = (void (*)(void *))symbol("spark_aot_v1_close");
    invoke = (Call)symbol("spark_aot_v1_call");
    if (!entries || !open || !closeGuest || !invoke)
        return false;
    uint32_t n;
    const Entry *table = entries(1, &n);
    if (n > importCount)
        return false;
    for (unsigned i = 0; i < n; i++) {
        unsigned j = 0;
        for (; j < importCount; j++)
            if (!strcmp(imports[j].module, table[i].module) && !strcmp(imports[j].name, table[i].name) &&
                !strcmp(imports[j].signature, table[i].signature))
                break;
        if (j == importCount)
            return false;
        mapping[i] = j;
    }
    exports = entries(0, &exportCount);
    guest = open(nullptr, bridge);
    return guest != nullptr;
}
static bool call(const char *name, const uint64_t *args = nullptr, unsigned count = 0) {
    for (unsigned i = 0; i < exportCount; i++) {
        if (strcmp(exports[i].name, name))
            continue;
        uint64_t result;
        if (strcmp(exports[i].signature, count ? "vffffi" : "v"))
            return false;
        return !invoke(guest, i, args, count, &result);
    }
    return false;
}
static void close() { closeGuest(guest); }
#else
extern "C" bool compact_open(const uint8_t *, size_t, const Entry *, uint32_t, HostCall);
extern "C" bool compact_call(const char *, const uint64_t *, uint32_t);
extern "C" void compact_close();
static bool load(Path path) {
#ifdef _WIN32
    auto f = _wfopen(path, L"rb");
#else
    auto f = fopen(path, "rb");
#endif
    if (!f)
        return false;
    bool ok = false;
    if (!fseek(f, 0, SEEK_END)) {
        long size = ftell(f);
        if (size > 0 && size <= 16 * 1024 * 1024 && !fseek(f, 0, SEEK_SET)) {
            auto bytes = (uint8_t *)malloc(size);
            ok = bytes && fread(bytes, 1, size, f) == size_t(size) &&
                 compact_open(bytes, size, imports, importCount, dispatch);
            free(bytes);
        }
    }
    fclose(f);
    return ok;
}
static bool call(const char *name, const uint64_t *args = nullptr, unsigned count = 0) {
    return compact_call(name, args, count);
}
static void close() { compact_close(); }
#endif

// Resolve only fixed bundle-relative locations. Launcher arguments never
// select a guest or a DLL, even when a file association starts the app.
static bool openBundle() {
#ifdef _WIN32
    static wchar_t path[32768];
    DWORD n = GetModuleFileNameW(nullptr, path, 32768);
    if (!n || n >= 32768)
        return false;
    auto last = wcsrchr(path, L'\\');
    if (!last)
        return false;
#ifdef COMPACT_AOT
    const wchar_t *file = L"spark-guest.dll";
#else
    const wchar_t *file = L"..\\Resources\\main.wasm";
#endif
    if (size_t(last - path) + 1 + wcslen(file) >= 32768)
        return false;
    wcscpy(last + 1, file);
#else
    char path[PATH_MAX];
#ifdef __APPLE__
    uint32_t length = sizeof path;
    if (_NSGetExecutablePath(path, &length))
        return false;
    const char *library = "spark-guest.dylib";
#else
    auto length = readlink("/proc/self/exe", path, sizeof path);
    if (length <= 0 || length >= sizeof path)
        return false;
    path[length] = 0;
    const char *library = "spark-guest.so";
#endif
    auto last = strrchr(path, '/');
    if (!last)
        return false;
#ifdef COMPACT_AOT
    auto file = library;
#else
    auto file = "../Resources/main.wasm";
#endif
    if (size_t(last - path) + 1 + strlen(file) >= sizeof path)
        return false;
    strcpy(last + 1, file);
#endif
    return load(path);
}

bool start() {
    if (!call("start") || failed)
        return false;
    dirty = false;
    return true;
}
void activate(unsigned index) {
    if (index >= menu.count || inFrame || failed)
        return;
    Item item = menu.items[index];
    if (!call(item.action))
        fail("tray callback failed");
    if (dirty) {
        dirty = false;
        refreshMenu();
    }
}
bool frame(double elapsed) {
    if (failed)
        return false;
    if (inFrame)
        return true;
    inFrame = true;
    submitted = false;
    auto &scene = sceneInput();
    if (input.clicked)
        scene.press(input.pressX, input.pressY, input.pressShift ? 1 : 0);
    uint64_t args[] = {pack(fmin(.05, fmax(0., elapsed))), pack(float(window.width) / fmax(1, window.height)),
                       pack(input.dx), pack(input.dy), scene.sampleButton(input.down)};
    if (!call("frame", args, 5))
        fail("frame failed");
    thunderBegin();
    input.dx = input.dy = input.wheel = 0;
    scene.clearPresses();
    input.clicked = false;
    input.pressed = 0;
    inFrame = false;
    if (dirty) {
        dirty = false;
        refreshMenu();
    }
    if (smoke && ++frames == 120) {
        if (!draws)
            fail("no draw submissions");
        else
            fprintf(stderr, "Spark compact smoke: %u frames, %u submissions\n", frames, draws);
        return false;
    }
    return !failed;
}
} // namespace compact

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++)
        if (!strcmp(argv[i], "--spark-compact-smoke"))
            compact::smoke = true;
    if (!compact::openBundle()) {
        fprintf(stderr, "Spark compact: failed to load bundled guest\n");
        return 1;
    }
    int status = compact::run();
    compact::clearMenu();
    compact::close();
    return compact::failed ? 1 : status;
}
