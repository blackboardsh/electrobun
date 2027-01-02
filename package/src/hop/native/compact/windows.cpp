// Single-window Win32 host. No WinRT, COM initialization or C++ standard
// library is needed. All window, tray and guest callbacks share this thread.
#include "platform.h"
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <string.h>
#define ELECTROBUN_DPI_NO_STL
#include "../../../native/shared/windows_dpi.h"
#include "../bitmap.h"

namespace compact {
namespace {
using namespace electrobun;
HWND hwnd;
POINT origin;
bool positioned, closing, moving;
DWORD style, flags;
UINT taskbarCreated;
constexpr UINT trayMessage = WM_APP+1;
NOTIFYICONDATAW icon;

// Reuse the full host's mixed-DPI topology. Recompute on display, scale
// and work-area changes, never on each frame of cursor tracking.
constexpr unsigned limit = 32;
WindowsLogicalMonitor screens[limit];
unsigned screenCount;
BOOL CALLBACK collect(HMONITOR handle, HDC, LPRECT, LPARAM) {
    if (screenCount == limit) return FALSE;
    MONITORINFO info = {};
    info.cbSize = sizeof info;
    if (GetMonitorInfoW(handle, &info)) {
        WindowsLogicalMonitor &m = screens[screenCount++];
        m.handle = handle;
        m.dpi = windowsDpiForMonitor(handle);
        m.physicalBounds = info.rcMonitor;
        m.physicalWorkArea = info.rcWork;
        m.primary = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
    }
    return TRUE;
}
void ensureScreens() {
    if (screenCount) return;
    EnumDisplayMonitors(nullptr, nullptr, collect, 0);
    unsigned char placed[limit];
    size_t parents[limit];
    layoutWindowsLogicalMonitors(screens, screenCount, placed, parents);
}
RECT physicalBounds() {
    ensureScreens();
    auto current = hwnd ? MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) : nullptr;
    auto monitor = windowsMonitorForLogicalPoint(origin.x, origin.y, current, screens, screenCount);
    RECT bounds = logicalToPhysicalScreenRect(origin.x, origin.y, window.width, window.height, monitor);
    if (!window.transparent) {
        using Adjust = BOOL(WINAPI *)(LPRECT,DWORD,BOOL,DWORD,UINT);
        static auto adjust = (Adjust)GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi");
        RECT shape = {0,0,bounds.right-bounds.left,bounds.bottom-bounds.top};
        if (!adjust || !adjust(&shape,style,FALSE,flags,monitor.dpi))
            AdjustWindowRectEx(&shape,style,FALSE,flags);
        bounds.right = bounds.left + shape.right-shape.left;
        bounds.bottom = bounds.top + shape.bottom-shape.top;
    }
    return bounds;
}

// The software renderer emits premultiplied RGBA. Keep a top-down BGRA DIB
// for UpdateLayeredWindow so cursor-following windows retain per-pixel alpha.
// SetLayeredWindowAttributes and UpdateLayeredWindow must not be mixed.
struct BitmapCache {
    HDC dc;
    HBITMAP dib;
    HGDIOBJ previous;
    void *data;
    unsigned width, height;

    void close() {
        if (previous) SelectObject(dc, previous);
        if (dib) DeleteObject(dib);
        if (dc) DeleteDC(dc);
        *this = {};
    }
    bool allocate(unsigned w, unsigned h) {
        if (width == w && height == h) return true;
        close();
        BITMAPINFO info = {};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = LONG(w);
        info.bmiHeader.biHeight = -LONG(h);
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        dc = CreateCompatibleDC(nullptr);
        if (!dc) return false;
        dib = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &data, nullptr, 0);
        if (!dib || !data) return false;
        previous = SelectObject(dc, dib);
        if (!previous) return false;
        width = w;
        height = h;
        return true;
    }
} pixels;

bool presentBitmap(const uint32_t *rgba, unsigned w, unsigned h) {
    if (!pixels.allocate(w, h)) return false;
    packBgra((unsigned char *)pixels.data, (const unsigned char *)rgba, w*h);
    if (window.transparent) {
        SIZE size = {LONG(w), LONG(h)};
        POINT from = {};
        BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        return UpdateLayeredWindow(hwnd, nullptr, nullptr, &size, pixels.dc, &from, 0,
                                   &blend, ULW_ALPHA) != 0;
    }
    HDC dest = GetDC(hwnd);
    if (!dest) return false;
    bool ok = BitBlt(dest, 0, 0, w, h, pixels.dc, 0, 0, SRCCOPY) != 0;
    ReleaseDC(hwnd, dest);
    GdiFlush();
    return ok;
}

struct Label {
    wchar_t value[maxTextUnits + 1];
    explicit Label(const char *text) {
        if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, value, maxTextUnits + 1))
            value[0] = 0;
    }
};
void append(HMENU popup, UINT id, const char *text, bool checked = false) {
    Label label(text);
    wchar_t escaped[2 * maxTextUnits + 1];
    unsigned n = 0;
    for (wchar_t c : label.value) {
        if (!c) break;
        if (c == L'&') escaped[n++] = c;
        escaped[n++] = c;
    }
    escaped[n] = 0;
    AppendMenuW(popup, MF_STRING | (checked ? MF_CHECKED : 0), id, escaped);
}

void showMenu() {
    POINT p;
    if (!GetCursorPos(&p)) return;
    HMENU popup = CreatePopupMenu();
    if (!popup) return;
    constexpr UINT first = 3;
    Item show = {menu.show}, quit = {"Quit"};
    for (unsigned i = 0; i < menu.count; ++i) {
        const auto &item = menu.items[i];
        if (!strcmp(item.action, "@show")) show = item;
        if (!strcmp(item.action, "@quit")) quit = item;
    }
    append(popup, 1, show.title, show.checked);
    for (unsigned i = 0; i < menu.count; ++i) {
        const auto &item = menu.items[i];
        if (strcmp(item.action, "@show") && strcmp(item.action, "@quit"))
            append(popup, first+i, item.title, item.checked);
    }
    AppendMenuW(popup, MF_SEPARATOR, 0, nullptr);
    append(popup, 2, quit.title, quit.checked);
    SetForegroundWindow(hwnd);
    UINT chosen = TrackPopupMenu(popup, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
                                 p.x, p.y, 0, hwnd, nullptr);
    DestroyMenu(popup);
    PostMessageW(hwnd, WM_NULL, 0, 0);
    if (closing) return;
    if (chosen >= first && chosen - first < menu.count) activate(chosen-first);
    if (chosen == 1) {
        ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOWNOACTIVATE);
        if (!window.passthrough) SetForegroundWindow(hwnd);
    } else if (chosen == 2) {
        closing = true;
    }
}

void updateSize(HWND target, unsigned width, unsigned height) {
    if (!moving && width && height) {
        auto dpi = windowsDpiForWindow(target);
        window.width = physicalToLogicalPixel(width, dpi);
        window.height = physicalToLogicalPixel(height, dpi);
    }
    input.pixelWidth = width;
    input.pixelHeight = height;
    resize(width, height);
}

void pointer(LONG x, LONG y, bool drag) {
    if (!input.pixelWidth || !input.pixelHeight) return;
    double px = double(x)*window.width/input.pixelWidth;
    double py = double(y)*window.height/input.pixelHeight;
    if (drag && input.down && input.moved) {
        input.dx += px-input.x;
        input.dy += py-input.y;
    }
    input.x = px;
    input.y = py;
    input.moved = true;
}

void keyboard(WPARAM code, bool down, bool repeat) {
    unsigned mods = 0;
    if (GetKeyState(VK_SHIFT) & 0x8000) mods |= 1;
    if (GetKeyState(VK_CONTROL) & 0x8000) mods |= 2;
    if (GetKeyState(VK_MENU) & 0x8000) mods |= 4;
    if ((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) mods |= 8;
    char letter[] = {char(code), 0};
    const char *name;
    switch (code) {
        case VK_LEFT: name = "ArrowLeft"; break;
        case VK_RIGHT: name = "ArrowRight"; break;
        case VK_UP: name = "ArrowUp"; break;
        case VK_DOWN: name = "ArrowDown"; break;
        case VK_SPACE: name = " "; break;
        case VK_SHIFT: name = "Shift"; break;
        default:
            if (code < 'A' || code > 'Z') return;
            name = letter;
    }
    key(0, name, mods, down, repeat);
}

LRESULT CALLBACK procedure(HWND target, UINT message, WPARAM w, LPARAM l) {
    if (taskbarCreated && message == taskbarCreated && icon.hWnd) {
        Shell_NotifyIconW(NIM_ADD, &icon);
        return 0;
    }
    switch (message) {
        case trayMessage:
            if (l == WM_LBUTTONUP || l == WM_RBUTTONUP) showMenu();
            return 0;
        case WM_CLOSE:
            closing = true;
            return 0;
        case WM_DISPLAYCHANGE:
        case WM_SETTINGCHANGE:
            screenCount = 0;
            break;
        case WM_DPICHANGED: {
            screenCount = 0;
            if (!moving) {
                RECT *suggested = (RECT *)l;
                SetWindowPos(target, nullptr, suggested->left, suggested->top,
                    suggested->right-suggested->left, suggested->bottom-suggested->top,
                    SWP_NOACTIVATE | SWP_NOZORDER);
            }
            return 0;
        }
        case WM_SIZE:
            updateSize(target, LOWORD(l), HIWORD(l));
            return 0;
        case WM_KEYDOWN: case WM_KEYUP:
        case WM_SYSKEYDOWN: case WM_SYSKEYUP:
            keyboard(w, message == WM_KEYDOWN || message == WM_SYSKEYDOWN, (l & (1L << 30)) != 0);
            // Let DefWindowProc handle Alt+F4 and other system shortcuts.
            break;
        case WM_KILLFOCUS:
            input.keys = input.pressed = 0;
            input.dx = input.dy = input.wheel = 0;
            input.pressShift = input.clicked = input.down = input.secondary = false;
            if (GetCapture() == target) ReleaseCapture();
            break;
        case WM_CAPTURECHANGED:
            input.down = input.secondary = false;
            break;
        case WM_MOUSEMOVE:
            pointer((short)LOWORD(l), (short)HIWORD(l), true);
            return 0;
        case WM_LBUTTONDOWN: case WM_RBUTTONDOWN:
            SetFocus(target);
            SetCapture(target);
            pointer((short)LOWORD(l), (short)HIWORD(l), false);
            if (message == WM_LBUTTONDOWN) {
                input.pressShift = (w & MK_SHIFT) != 0;
                input.pressX = input.x;
                input.pressY = input.y;
                input.clicked = input.down = true;
            } else input.secondary = true;
            return 0;
        case WM_LBUTTONUP: case WM_RBUTTONUP:
            pointer((short)LOWORD(l), (short)HIWORD(l), true);
            if (message == WM_LBUTTONUP) input.down = false;
            else input.secondary = false;
            if (!input.down && !input.secondary && GetCapture() == target) ReleaseCapture();
            return 0;
        case WM_MOUSEWHEEL: {
            UINT lines = 3;
            SystemParametersInfoW(SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
            if (lines == WHEEL_PAGESCROLL || !lines) lines = 3;
            input.wheel -= double(GET_WHEEL_DELTA_WPARAM(w))*16*lines/WHEEL_DELTA;
            return 0;
        }
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(target, &ps);
            if (pixels.width && !window.transparent) {
                BitBlt(dc, 0, 0, pixels.width, pixels.height, pixels.dc, 0, 0, SRCCOPY);
                GdiFlush();
            }
            EndPaint(target, &ps);
            return 0;
        }
    }
    return DefWindowProcW(target, message, w, l);
}

int fail(const char *where) {
    fprintf(stderr, "compact Windows: %s failed (%lu)\n", where, GetLastError());
    return 1;
}
} // namespace

bool cursor(double xy[2]) {
    POINT point;
    if (!GetCursorPos(&point)) return false;
    ensureScreens();
    HMONITOR monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
    for (unsigned i = 0; i < screenCount; ++i) {
        if (screens[i].handle != monitor) continue;
        auto logical = physicalScreenPointToLogical(point.x, point.y, screens[i]);
        xy[0] = logical.x;
        xy[1] = logical.y;
        return true;
    }
    return false;
}

unsigned displays(double *records, unsigned capacity, bool primary) {
    ensureScreens();
    unsigned count = 0;
    for (unsigned i = 0; i < screenCount && count < capacity; ++i) {
        const auto &m = screens[i];
        if (primary && !m.primary) continue;
        const RECT &b = m.logicalBounds, &w = m.logicalWorkArea;
        const double record[] = {
            double((uintptr_t)m.handle), double(b.left), double(b.top),
            double(b.right-b.left), double(b.bottom-b.top), double(w.left),
            double(w.top), double(w.right-w.left), double(w.bottom-w.top),
            double(m.dpi)/kWindowsDefaultDpi, double(m.primary)
        };
        memcpy(records + 11*count++, record, sizeof record);
    }
    return count;
}

bool reducedMotion() {
    BOOL animate;
    return SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animate, 0) && !animate;
}

void move(int x, int y) {
    // Keep scaling and monitor-distance arithmetic in range for guest input.
    if (x < -1000000 || x > 1000000 || y < -1000000 || y > 1000000) return;
    positioned = true;
    origin = {x, y};
    if (!hwnd) return;
    auto r = physicalBounds();
    moving = true;
    SetWindowPos(hwnd, nullptr, r.left, r.top, r.right-r.left, r.bottom-r.top,
                 SWP_NOACTIVATE | SWP_NOZORDER);
    moving = false;
}

// The popup is rebuilt from the current menu snapshot immediately before
// tracking, so changes never mutate an HMENU while a selection is in flight.
void refreshMenu() {}

int run() {
    auto user = GetModuleHandleW(L"user32.dll");
    auto setDpi = (BOOL(WINAPI *)(HANDLE))GetProcAddress(user, "SetProcessDpiAwarenessContext");
    if (!setDpi || !setDpi((HANDLE)(INT_PTR)-4)) SetProcessDPIAware();
    if (!start()) return 1;

    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc = {};
    wc.hInstance = instance;
    wc.hIcon = LoadIconW(instance, MAKEINTRESOURCEW(1));
    if (!wc.hIcon) wc.hIcon = LoadIconW(nullptr, MAKEINTRESOURCEW(32512));
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    wc.lpfnWndProc = procedure;
    wc.lpszClassName = L"SparkCompact";
    if (!RegisterClassW(&wc)) return fail("RegisterClass");
    if (!positioned) {
        ensureScreens();
        for (unsigned i = 0; i < screenCount; ++i) if (screens[i].primary) {
            const auto &r = screens[i].logicalWorkArea;
            origin = {(r.left+r.right-window.width)/2, (r.top+r.bottom-window.height)/2};
        }
    }
    style = window.transparent ? WS_POPUP : WS_OVERLAPPEDWINDOW;
    flags = window.topmost ? WS_EX_TOPMOST : 0;
    if (window.transparent || window.passthrough) flags |= WS_EX_LAYERED;
    if (window.passthrough) flags |= WS_EX_NOACTIVATE | WS_EX_TRANSPARENT;
    if (menu.show[0] && window.passthrough) flags |= WS_EX_TOOLWINDOW;
    auto bounds = physicalBounds();
    Label title(window.title);
    hwnd = CreateWindowExW(flags, wc.lpszClassName, title.value, style,
                           bounds.left, bounds.top, bounds.right-bounds.left, bounds.bottom-bounds.top,
                           nullptr, nullptr, instance, nullptr);
    if (!hwnd) return fail("CreateWindow");
    // For opaque passthrough the layered style enables cross-process hit
    // testing. Use global alpha only on this branch, never on per-pixel layers.
    if (window.passthrough && !window.transparent && !SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)) {
        int code = fail("SetLayeredWindowAttributes");
        DestroyWindow(hwnd);
        return code;
    }
    if (menu.show[0]) {
        taskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");
        icon.cbSize = sizeof icon;
        icon.hWnd = hwnd;
        icon.uID = 1;
        icon.uFlags = NIF_ICON | NIF_TIP | NIF_MESSAGE;
        icon.hIcon = wc.hIcon;
        icon.uCallbackMessage = trayMessage;
        lstrcpynW(icon.szTip, title.value, sizeof(icon.szTip)/sizeof(wchar_t));
        if (!Shell_NotifyIconW(NIM_ADD, &icon) && !smoke) {
            // Without a tray a click-through window would have no quit action.
            int code = fail("Shell_NotifyIcon");
            DestroyWindow(hwnd);
            return code;
        }
    }

    // The renderer uses bitmaps for transparency. Opaque click-through
    // windows also need the GDI path because they use WS_EX_LAYERED.
    mount(window.passthrough ? nullptr : hwnd, nullptr, presentBitmap);
    RECT client = {};
    GetClientRect(hwnd, &client);
    updateSize(hwnd, client.right, client.bottom);
    ShowWindow(hwnd, window.passthrough || smoke ? SW_SHOWNOACTIVATE : SW_SHOW);

    LARGE_INTEGER frequency, last;
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&last);
    LONGLONG next = last.QuadPart;
    while (!closing) {
        MSG msg;
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) closing = true;
            if (closing) break;
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (closing) break;
        if (IsIconic(hwnd)) {
            WaitMessage();
            continue;
        }
        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        if (now.QuadPart >= next) {
            // Keep absolute input in sync outside the window, including
            // while moving a transparent surface under a static cursor.
            POINT point;
            if (!input.clicked && GetCursorPos(&point) && ScreenToClient(hwnd, &point))
                pointer(point.x, point.y, false);
            if (!frame(double(now.QuadPart-last.QuadPart)/frequency.QuadPart)) break;
            last = now;
            next = now.QuadPart + frequency.QuadPart/60;
        } else {
            const DWORD wait = DWORD(((next-now.QuadPart)*1000+frequency.QuadPart-1)/frequency.QuadPart);
            MsgWaitForMultipleObjectsEx(0, nullptr, wait, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        }
    }

    if (icon.hWnd) Shell_NotifyIconW(NIM_DELETE, &icon);
    unmount();
    pixels.close();
    DestroyWindow(hwnd);
    return 0;
}
} // namespace compact
