package electrobun

import "core:testing"

wgpu_test_mode: int
wgpu_test_requested: bool
wgpu_test_trace: [12]u8
wgpu_test_count: int
wgpu_test_instance, wgpu_test_surface, wgpu_test_adapter, wgpu_test_device, wgpu_test_view: int

wgpu_test_note :: proc "c" (tag: u8, ptr, expected: rawptr) {
	wgpu_test_trace[wgpu_test_count] = ptr == expected ? tag : '!'
	wgpu_test_count += 1
}

wgpu_test_releases :: proc(_: ^Core, _: ^WgpuNative) -> WgpuReleases {
	return WgpuReleases{
		wgpuReleaseSurfaceForView = proc "c" (ptr: rawptr) -> bool {
			if wgpu_test_mode == 2 { return false }
			wgpu_test_note('W', ptr, &wgpu_test_surface)
			return true
		},
		wgpuSurfaceUnconfigure = proc "c" (ptr: rawptr) { wgpu_test_note('U', ptr, &wgpu_test_surface) },
		wgpuSurfaceRelease = proc "c" (ptr: rawptr) { wgpu_test_note('S', ptr, &wgpu_test_surface) },
		wgpuDeviceRelease = proc "c" (ptr: rawptr) { wgpu_test_note('D', ptr, &wgpu_test_device) },
		wgpuAdapterRelease = proc "c" (ptr: rawptr) { wgpu_test_note('A', ptr, &wgpu_test_adapter) },
		wgpuInstanceRelease = proc "c" (ptr: rawptr) { wgpu_test_note('I', ptr, &wgpu_test_instance) },
	}
}

@(test)
wgpu_context_rolls_back_only_owned_handles :: proc(t: ^testing.T) {
	core: Core
	core.symbols.electrobun_core_last_error = proc "c" () -> cstring {
		if wgpu_test_mode == 4 && wgpu_test_requested { return "request failed" }
		return ""
	}
	core.symbols.wgpuCreateSurfaceForView = proc "c" (i, view: rawptr) -> rawptr {
		if wgpu_test_mode == 1 || i != &wgpu_test_instance || view != &wgpu_test_view { return nil }
		return &wgpu_test_surface
	}
	core.symbols.wgpuCreateAdapterDeviceMainThread = proc "c" (i, s, out: rawptr) {
		if i != &wgpu_test_instance || s != &wgpu_test_surface { return }
		wgpu_test_requested = true
		pair := (^[2]uintptr)(out)
		if wgpu_test_mode != 3 { pair[0] = uintptr(&wgpu_test_adapter) }
		if wgpu_test_mode != 2 { pair[1] = uintptr(&wgpu_test_device) }
	}
	native: WgpuNative
	native.symbols.wgpuCreateInstance = proc "c" (_: rawptr) -> rawptr {
		if wgpu_test_mode == 0 { return nil }
		return &wgpu_test_instance
	}
	for expected, mode in ([]string{"", "I", "USAI", "UWDI", "UWDAI"}) {
		wgpu_test_mode = mode
		wgpu_test_count = 0
		wgpu_test_requested = false
		ctx, err := create_for_view_with(&core, &native, &wgpu_test_view, wgpu_test_releases)
		testing.expect(t, err == .ElectrobunCoreFailure && ctx == WgpuContext{})
		testing.expect_value(t, string(wgpu_test_trace[:wgpu_test_count]), expected)
	}
	wgpu_test_mode = 5
	wgpu_test_count = 0
	ctx, err := create_for_view_with(&core, &native, &wgpu_test_view, wgpu_test_releases)
	testing.expect(t, err == .None && ctx.view_ptr == &wgpu_test_view && ctx.device_ptr == &wgpu_test_device)
	testing.expect(t, wgpu_test_count == 0)
	release_wgpu_owned(&ctx, wgpu_test_releases(&core, &native))
	wgpuContextRelease(&ctx, &core, &native)
	testing.expect_value(t, string(wgpu_test_trace[:wgpu_test_count]), "UWDAI")
	testing.expect(t, ctx == WgpuContext{} && getQueue(ctx, &native) == nil)
}
