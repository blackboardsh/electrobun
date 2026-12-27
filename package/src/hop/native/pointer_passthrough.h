#pragma once

// The host calls this on the native event thread before showing the window.
// Use OS hit testing for the whole window, including the Spark child surface.
extern "C" bool hopEnablePointerPassthrough(void *raw, [[maybe_unused]] bool topmost) {
    if (!raw) return false;
#if defined(__APPLE__)
    NSWindow *window = (__bridge NSWindow *)raw;
    window.ignoresMouseEvents = YES;
    return window.ignoresMouseEvents;
#elif defined(_WIN32)
    HWND window = (HWND)raw;
    // WS_EX_TRANSPARENT alone only changes paint ordering. A layered window
    // lets the system route input to windows belonging to other processes.
    constexpr LONG flags = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE;
    LONG style = GetWindowLongW(window, GWL_EXSTYLE);
    SetWindowLongW(window, GWL_EXSTYLE, style | flags);
    if ((GetWindowLongW(window, GWL_EXSTYLE) & flags) != flags ||
        !SetLayeredWindowAttributes(window, 0, 255, LWA_ALPHA)) return false;
    return !topmost || SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0,
                                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
#else
    // Only NativeWrapper knows whether the opaque parent is GTK or raw X11.
    auto enable = (bool (*)(void *))symbol("enableWindowPointerPassthrough");
    return enable && enable(raw);
#endif
}
