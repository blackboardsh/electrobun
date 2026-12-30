#pragma once
#include <windows.h>
#include <cstdint>

namespace electrobun {
class WindowsPointerLock {
    HWND owner = nullptr;
    double dx = 0, dy = 0;
    int hides = 0;
    RECT previous{};

    void release() {
        if (!owner) return;
        owner = nullptr;
        RAWINPUTDEVICE mouse{1, 2, RIDEV_REMOVE, nullptr};
        RegisterRawInputDevices(&mouse, 1, sizeof(mouse));
        ClipCursor(&previous);
        while (hides > 0) { ShowCursor(TRUE); --hides; }
    }

public:
    void message(HWND window, UINT msg, WPARAM key, LPARAM data) {
        if (window != owner) return;
        if (msg == WM_DESTROY || (msg == WM_ACTIVATE && LOWORD(key) == WA_INACTIVE) ||
            ((msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) && key == VK_ESCAPE)) {
            release();
        } else if (msg == WM_INPUT) {
            RAWINPUT input{};
            UINT bytes = sizeof(input);
            if (GetRawInputData(reinterpret_cast<HRAWINPUT>(data), RID_INPUT, &input, &bytes,
                    sizeof(RAWINPUTHEADER)) != UINT(-1) && input.header.dwType == RIM_TYPEMOUSE &&
                    !(input.data.mouse.usFlags & MOUSE_MOVE_ABSOLUTE)) {
                dx += input.data.mouse.lLastX;
                dy += input.data.mouse.lLastY;
            }
        }
    }

    bool update(HWND window, uint32_t operation, double* delta) {
        const bool focused = GetForegroundWindow() == window && IsWindowVisible(window) &&
            !IsIconic(window) && !(GetAsyncKeyState(VK_ESCAPE) & 0x8000);
        if (operation == 1) {
            RECT client{};
            if (owner || !focused || !GetClipCursor(&previous) || !GetClientRect(window, &client)) return false;
            POINT center{client.right / 2, client.bottom / 2};
            if (!ClientToScreen(window, &center)) return false;
            RECT point{center.x, center.y, center.x + 1, center.y + 1};
            RAWINPUTDEVICE mouse{1, 2, 0, window};
            if (!RegisterRawInputDevices(&mouse, 1, sizeof(mouse))) return false;
            owner = window;
            dx = dy = 0;
            if (!ClipCursor(&point)) { release(); return false; }
            do { ++hides; } while (ShowCursor(FALSE) >= 0);
            return true;
        }
        if (owner != window) return false;
        if (!operation || !focused) { release(); return false; }
        delta[0] = dx;
        delta[1] = dy;
        dx = dy = 0;
        return true;
    }
};
} // namespace electrobun
