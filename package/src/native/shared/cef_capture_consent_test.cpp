#include <cassert>
#include <cstdint>

// Mock both CEF flag domains independently. Desktop video and captured
// surface control occupy the same bit in different callbacks.
enum : uint32_t {
    CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE = 1u << 0,
    CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE = 1u << 1,
    CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE = 1u << 2,
    CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE = 1u << 3,
    CEF_PERMISSION_TYPE_CAMERA_STREAM = 1u << 2,
    CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL = 1u << 3,
};
enum Result { CEF_PERMISSION_RESULT_DENY };
#include "cef_capture_consent.h"

struct MockMedia {
    int cancellations = 0;
    void Cancel() { ++cancellations; }
};

struct MockPrompt {
    int denials = 0;
    void Continue(Result result) {
        assert(result == CEF_PERMISSION_RESULT_DENY);
        ++denials;
    }
};

int main() {
    constexpr uint32_t unknown = 1u << 31;
    constexpr uint32_t desktop = CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE |
                                 CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE;
    for (uint32_t mask = 0; mask <= 15; ++mask) {
        MockMedia media;
        const bool denied = mask == 0 || (mask & desktop) != 0;
        assert(electrobun::rejectNonDeviceMedia(mask, &media) == denied);
        assert(media.cancellations == (denied ? 1 : 0));
        assert(electrobun::rejectNonDeviceMedia(mask | unknown, &media));
        assert(media.cancellations == (denied ? 2 : 1));
    }

    MockPrompt prompt;
    assert(!electrobun::rejectCapturedSurfaceControl(CEF_PERMISSION_TYPE_CAMERA_STREAM, &prompt));
    assert(prompt.denials == 0);
    assert(electrobun::rejectCapturedSurfaceControl(CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL, &prompt));
    assert(electrobun::rejectCapturedSurfaceControl(
        CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL | CEF_PERMISSION_TYPE_CAMERA_STREAM, &prompt));
    assert(prompt.denials == 2);
}
