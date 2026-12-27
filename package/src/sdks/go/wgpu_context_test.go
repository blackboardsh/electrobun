//go:build cgo

package electrobun

import (
	"bytes"
	"testing"
	"unsafe"
)

// Real FFI, no display. Every role has a distinct address. A wrong release
// function, a double release or use of a borrowed view changes the trace.
const wgpuContextFixture = `
#include <string.h>
static int mode, instance, surface, adapter, device, queue;
static char trace[24];
static void note(char c, void *actual, void *expected) {
	size_t n = strlen(trace);
	if (n < sizeof(trace)-1) trace[n] = actual == expected ? c : '!';
}
FIXTURE_EXPORT void* wgpuCreateInstance(void *unused) {
	memset(trace, 0, sizeof(trace));
	fixture_error[0] = 0;
	return ++mode == 1 ? NULL : &instance;
}
FIXTURE_EXPORT void* wgpuCreateSurfaceForView(void *i, void *view) {
	return i == &instance && view && mode != 2 ? &surface : NULL;
}
FIXTURE_EXPORT void wgpuCreateAdapterDeviceMainThread(void *i, void *s, void *out) {
	void **pair = out;
	if (i != &instance || s != &surface) return;
	pair[0] = mode == 4 ? NULL : &adapter;
	pair[1] = mode == 3 ? NULL : &device;
	if (mode == 5) strcpy(fixture_error, "request failed");
}
FIXTURE_EXPORT bool wgpuReleaseSurfaceForView(void *s) {
	fixture_error[0] = 0;
	if (mode == 3) return false;
	note('W', s, &surface);
	return true;
}
FIXTURE_EXPORT void wgpuSurfaceUnconfigure(void *s) { note('U', s, &surface); }
FIXTURE_EXPORT void wgpuSurfaceRelease(void *s) { note('S', s, &surface); }
FIXTURE_EXPORT void wgpuDeviceRelease(void *d) { note('D', d, &device); }
FIXTURE_EXPORT void wgpuAdapterRelease(void *a) { note('A', a, &adapter); }
FIXTURE_EXPORT void wgpuInstanceRelease(void *i) { note('I', i, &instance); }
FIXTURE_EXPORT void* wgpuDeviceGetQueue(void *d) { return d ? (void *)&queue : (void *)trace; }
FIXTURE_EXPORT void wgpuQueueRelease(void *q) { note('Q', q, &queue); }
`

func TestWgpuContextFailureReleasesOnlyOwnedHandles(t *testing.T) {
	core := loadCoreFixture(t, false, wgpuContextFixture, "wgpuCreateSurfaceForView", "wgpuCreateAdapterDeviceMainThread")
	defer pinCoreCall()() // Keep the fixture's thread-local error for the whole sequence.
	native := &WgpuNative{
		lib:            core.lib,
		createInstance: lookupLibrarySymbol(core.lib, "wgpuCreateInstance"),
		deviceGetQueue: lookupLibrarySymbol(core.lib, "wgpuDeviceGetQueue"),
	}
	ptr, err := native.DeviceGetQueue(nil)
	if err != nil {
		t.Fatal(err)
	}
	released := func() string {
		return string(bytes.TrimRight(unsafe.Slice((*byte)(ptr), 24), "\x00"))
	}
	for i, want := range []string{"", "I", "USAI", "UWDI", "UWDAI"} {
		ctx, err := CreateWgpuContextForView(core, native, core.lib)
		if err == nil || ctx != (WgpuContext{}) || released() != want {
			t.Fatalf("mode %d: got %+v, %v, released %q, want %q", i+1, ctx, err, released(), want)
		}
		if i == 4 && err.Error() != "request failed" {
			t.Fatalf("lost original request error: %v", err)
		}
	}
	ctx, err := CreateWgpuContextForView(core, native, core.lib)
	if err != nil || ctx.View != core.lib || ctx.Device == nil || released() != "" {
		t.Fatalf("success must transfer ownership: %+v, %v, %q", ctx, err, released())
	}
	for range 2 {
		queue, err := ctx.GetQueue(native)
		if err != nil {
			t.Fatal(err)
		}
		native.ReleaseQueue(queue)
	}
	ctx.Release(core, native)
	ctx.Release(core, native)
	if ctx != (WgpuContext{}) || released() != "QQUWDAI" {
		t.Fatalf("release must clear once: %+v, %q", ctx, released())
	}
	if _, err := ctx.GetQueue(native); err == nil {
		t.Fatal("released context returned a queue")
	}
}
