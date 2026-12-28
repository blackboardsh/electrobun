#pragma once

#include "dawn/webgpu.h"
#include <stdint.h>

// The platform owns its native view and timer. All entry points execute on
// the UI thread. Device requests never retain a view, layer or timer.
#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::cube {

using Lookup = WGPUProc (*)(const char* name);
struct Session;
struct Frame {
    uint32_t width, height; // drawable pixels
    float mouseX, mouseY, mouseDown; // normalized by the host
};

// Copies the descriptor into a new Dawn surface during this call. Device
// acquisition continues asynchronously. A null result needs no cleanup.
Session* start(Lookup lookup, const WGPUSurfaceDescriptor& descriptor, bool preferOpaque);
// False ends this session. Stop its timer and call stop before detaching
// the native surface. A pending request or zero-size view can tick again.
bool tick(Session* session, const Frame& frame);
void toggle(Session* session);
void stop(Session* session);

} // namespace electrobun::cube
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
