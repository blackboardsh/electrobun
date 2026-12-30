#pragma once

namespace electrobun {
// X11 assigns both the extension opcode and the error base per server.
// Xlib's error handler is process-wide. Only match the GTK connection we
// queried, and never call into the server from inside the error handler.
struct GlxErrors {
    const void* connection = nullptr;
    int opcode = 0;
    int firstError = 0;

    bool isWindowTeardown(const void* display, int request, int minor, int error) const {
        // GLX 1.3 wire protocol (glxproto.h). Keep errors from rendering,
        // MakeCurrent, CreateWindow and other requests visible.
        constexpr int destroyWindow = 32;
        constexpr int badDrawable = 2, badWindow = 12;
        return connection && connection == display && opcode && firstError &&
            request == opcode && minor == destroyWindow &&
            (error == firstError + badWindow || error == firstError + badDrawable);
    }
};
} // namespace electrobun
