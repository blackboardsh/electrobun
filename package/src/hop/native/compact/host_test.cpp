// Drive the ABI used by both the interpreter and the AOT bridge without a display.
#include <assert.h>
#define main compact_entrypoint
#include "host.cpp"
#undef main

extern "C" int thunderCreate(const void *, unsigned, const uint32_t *, unsigned, unsigned, unsigned) {
    return 1;
}
extern "C" bool thunderRelease(int) { return true; }
extern "C" bool thunderIndexed(const float *, unsigned, int32_t) { return true; }
extern "C" void thunderBegin() {}

namespace compact {
static unsigned presentations, tick;
static int left, top;
alignas(4) static uint8_t memory[256];

static uint64_t send(Op op, uint32_t x, uint32_t y = 0) {
    uint64_t args[5] = {x, y};
    return dispatch(nullptr, uint32_t(op), memory, sizeof memory, args);
}

int run() { return 0; }
void move(int x, int y) { left = x; top = y; }
bool cursor(double *) { return false; }
unsigned displays(double *, unsigned, bool) { return 0; }
bool reducedMotion() { return false; }
void refreshMenu() {}
bool present(const void *vertices, unsigned count) {
    assert(vertices && !count);
    presentations++;
    return true;
}

extern "C" bool compact_open(const uint8_t *, size_t, const Entry *, uint32_t, HostCall) { return true; }
extern "C" void compact_close() {}
extern "C" bool compact_call(const char *name, const uint64_t *args, uint32_t count) {
    if (!strcmp(name, "start")) {
        send(Op::move, -123, 42);
        return true;
    }
    assert(!strcmp(name, "frame") && count == 5);
    if (++tick == 1) {
        assert(args[4] == 1);
        assert(send(Op::input, 2) == (1 | sceneShift));
        assert(unpack(send(Op::input, 0)) == -0.5f);
        assert(unpack(send(Op::input, 1)) == 0.5f);
    } else {
        assert(!args[4] && !send(Op::input, 2));
        assert(unpack(send(Op::input, 0)) == 0.5f);
    }
    send(Op::submit, 0, 0);
    return true;
}
} // namespace compact

int main() {
    using namespace compact;
    assert(start() && left == -123 && top == 42);
    window.width = window.height = 200;
    key(123, "ArrowLeft", 0, true, false);
    key(123, "ArrowLeft", 0, false, false);
    input.moved = input.clicked = input.pressShift = true;
    input.pressX = input.pressY = 50;
    input.x = input.y = 150;
    assert(frame(0.016) && frame(0.016) && presentations == 2);
    char name[64];
    for (unsigned i = 0; i < 100; ++i) {
        snprintf(name, sizeof name, "item%u", i);
        assert(setItem("New", name, false, false));
    }
    const char *action = menu.items[50].action;
    assert(setItem("Updated", action, true, true));
    assert(menu.count == 100 && menu.items[50].action == action);
    assert(menu.items[50].checked && !strcmp(menu.items[50].title, "Updated"));
    clearMenu();
    // A malformed draw must fail before native code can read past guest memory.
    inFrame = true;
    submitted = false;
    send(Op::submit, sizeof memory - 4, 3);
    assert(failed && presentations == 2);
}
