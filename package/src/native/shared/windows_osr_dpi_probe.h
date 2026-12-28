#pragma once

#include <Windows.h>
#include <cstdint>

// Disposable CI instrument. All accesses are on CEF's browser UI thread.
struct OSRDpiProbe {
    UINT dpi = 0;
    UINT frame = 0, screenQueries = 0;
    int dipWidth = 0, dipHeight = 0;
    int width = 0, height = 0;
    BOOL uploaded = FALSE;
    DWORD error = 0;
    uint32_t clear = 0, opaque = 0, half = 0;
};
