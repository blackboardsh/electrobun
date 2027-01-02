#pragma once
#include <stdint.h>
#include <stddef.h>

// Single-window indexed scene profile. All calls run on the native event thread.
// Strings are zero terminated UTF-8, borrowed for the duration of the call.
namespace compact {
// Match guest_string.zig's limit of 8192 UTF-16 bytes. Three UTF-8
// bytes per code unit also cover a four-byte surrogate pair.
constexpr unsigned maxTextUnits = 4096;
using Text = char[3 * maxTextUnits + 1];
struct Window {
    Text title;
    int width, height; // logical units
    bool transparent, topmost, passthrough;
};
struct Item {
    const char *title, *action;
    bool checkbox, checked;
#if defined(__linux__)
    void *widget;
    bool widgetCheckbox;
#endif
};
struct Menu {
    Text show; // empty means no tray
    Item *items;
    unsigned count, capacity;
};
// Implemented by each platform. main() is provided by shared host.cpp.
// run initializes the OS, calls start once, builds the window + tray, then
// calls frame on a timer until quit. Frame returns false to request clean exit.
int run();
void move(int x, int y); // top-left, virtual desktop coordinates
bool cursor(double xy[2]);
unsigned displays(double *records, unsigned capacity, bool primary); // id,x,y,w,h,workX,Y,W,H,scale,primary
bool reducedMotion();
void refreshMenu(); // ignore before tray exists
// Implemented by shared host.
extern Window window;
extern Menu menu;
bool start();
bool frame(double elapsed);    // seconds
void activate(unsigned index); // menu item ordinal
extern bool smoke;             // --spark-compact-smoke
// Implemented by renderer. On Linux/Windows, caller supplies a premultiplied
// RGBA8 bitmap presenter for alpha windows / software fallback. Copy or use
// the buffer synchronously. X11 Display* and XID (cast to void*) or HWND.
using Bitmap = bool (*)(const uint32_t *, unsigned width, unsigned height);
void mount(void *handle, void *display, Bitmap bitmap);
void resize(unsigned width, unsigned height); // physical pixels
void unmount();
bool present(const void *vertices, unsigned count);
// Top-left logical coordinates, deltas accumulated since the previous frame.
// Host resets dx,dy,wheel and pressed flags after frame. Set keys via key().
struct Input {
    double x, y, dx, dy, wheel, pressX, pressY;
    unsigned pixelWidth, pixelHeight, keys, pressed;
    bool moved, down, secondary, clicked, pressShift;
};
extern Input input;
void key(unsigned macCode, const char *name, unsigned mods, bool down, bool repeat);
} // namespace compact
