#pragma once

#include <cstdint>

// Include after cef_permission_handler.h. A true result means the callback has
// been completed and the caller must return true to CEF immediately.
namespace electrobun {

// OnRequestMediaAccessPermission uses cef_media_access_permission_types_t.
// Device consent can never authorize a display, including on views:// or when
// device and desktop bits arrive together. Do not partially grant a request.
template <class Callback>
bool rejectNonDeviceMedia(uint32_t mask, const Callback& callback) {
    constexpr uint32_t devices = CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE |
                                 CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE;
    if (mask != 0 && (mask & ~devices) == 0) return false;
    callback->Cancel();
    return true;
}

// OnShowPermissionPrompt has an unrelated bitmask. Surface control must not
// inherit a generic prompt decision or the cached device-media decision.
template <class Callback>
bool rejectCapturedSurfaceControl(uint32_t mask, const Callback& callback) {
    if ((mask & CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL) == 0) return false;
    callback->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
}

}  // namespace electrobun
