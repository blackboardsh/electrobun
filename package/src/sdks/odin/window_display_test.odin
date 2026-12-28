package electrobun

import "core:dynlib"
import "core:testing"

window_test_limits :: proc "c" (id: u32, min_w, min_h, max_w, max_h: f64) -> u32 {
	if id != 7 { return 6 }
	if min_w == 220.5 && min_h == 100 && max_w == 500 && max_h == 0 { return 0 }
	return 5
}

window_test_resize :: proc "c" (id: u32, enabled: bool) -> u32 {
	if id != 7 { return 99 }
	return enabled ? 0 : 2
}

window_test_parent :: proc "c" (child, parent: u32, modal: bool) -> u32 {
	if child != 7 { return 6 }
	if parent == 0 { return modal ? 5 : 0 }
	if parent != 11 { return 5 }
	return modal ? 8 : 0
}

@(test)
window_bindings_preserve_limits_parent_and_runtime_status :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	testing.expect_value(t, setWindowContentLimits(&core, 7, 0, 0, 0, 0), CoreStatus.Unavailable)
	testing.expect_value(t, setWindowResizable(&core, 7, true), CoreStatus.Unavailable)
	testing.expect_value(t, setWindowParent(&core, 7, 11), CoreStatus.Unavailable)
	core.symbols.electrobunSetWindowContentLimits = window_test_limits
	core.symbols.electrobunSetWindowResizable = window_test_resize
	core.symbols.electrobunSetWindowParent = window_test_parent
	testing.expect_value(t, setWindowContentLimits(&core, 7, 220.5, 100, 500, 0), CoreStatus.Ok)
	testing.expect_value(t, setWindowContentLimits(&core, 7, 220, 100, 1, 0), CoreStatus.InvalidArgument)
	testing.expect_value(t, setWindowResizable(&core, 7, false), CoreStatus.Denied)
	testing.expect_value(t, setWindowResizable(&core, 7, true), CoreStatus.Ok)
	testing.expect_value(t, setWindowResizable(&core, 9, true), CoreStatus.Failed)
	testing.expect_value(t, setWindowParent(&core, 7, 11, true), CoreStatus.WouldBlock)
	testing.expect_value(t, setWindowParent(&core, 11, 7), CoreStatus.InvalidHandle)
	testing.expect_value(t, setWindowParent(&core, 7, 11), CoreStatus.Ok)
	testing.expect_value(t, setWindowParent(&core, 7, 0), CoreStatus.Ok)
}

display_test_json :: `{"id":73,"bounds":{"x":-1280,"y":-80,"width":1280,"height":800},"workArea":{"x":-1280,"y":-50,"width":1280,"height":770},"isPrimary":true,"scaleFactor":1.5}`
display_test_list :: "[" + display_test_json + "]"
display_test_legacy_calls: int
display_test_legacy :: proc "c" () -> cstring {
	display_test_legacy_calls += 1
	return display_test_json
}
display_test_copy :: proc "c" (primary: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	payload: string = primary == 1 ? display_test_json : display_test_list
	size^ = u32(len(payload))
	if capacity < size^ { return 7 }
	copy(dst[:len(payload)], payload)
	return 0
}
display_test_grow :: proc "c" (primary: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if capacity < 8192 {
		size^ = capacity + 2048
		return 7
	}
	return display_test_copy(primary, dst, capacity, size)
}
display_test_unstable_calls: int
display_test_unstable :: proc "c" (_: u32, _: [^]u8, capacity: u32, size: ^u32) -> u32 {
	display_test_unstable_calls += 1
	size^ = capacity + 1
	return 7
}
display_test_excess :: proc "c" (_: u32, _: [^]u8, _: u32, size: ^u32) -> u32 {
	size^ = 1024 * 1024 + 1
	return 7
}
display_test_absent :: proc "c" (_: u32, _: [^]u8, _: u32, _: ^u32) -> u32 { return 1 }

@(test)
display_snapshots_handle_short_buffers_growth_and_legacy_wrappers :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.getPrimaryDisplay = display_test_legacy
	display_test_legacy_calls = 0
	p, err := getPrimaryDisplay(&core)
	testing.expect(t, err == .None && p.id == 73)
	core.symbols.electrobunCopyDisplayJSON = display_test_absent
	p, err = getPrimaryDisplay(&core)
	testing.expect(t, err == .None && p.isPrimary)
	core.symbols.electrobunCopyDisplayJSON = display_test_copy
	n, status := copyDisplayJSON(&core, false, nil)
	testing.expect(t, n == len(display_test_list) && status == .BufferTooSmall)
	p, err = getPrimaryDisplay(&core)
	testing.expect(t, err == .None && p.bounds.x == -1280 && p.scaleFactor == 1.5)
	core.symbols.electrobunCopyDisplayJSON = display_test_grow
	all, list_err := getAllDisplays(&core)
	testing.expect(t, list_err == .None && len(all) == 1 && all[0] == p)
	delete(all, core.allocator)
	core.symbols.electrobunCopyDisplayJSON = display_test_excess
	_, err = getPrimaryDisplay(&core)
	testing.expect_value(t, err, Error.ElectrobunCoreFailure)
	display_test_unstable_calls = 0
	core.symbols.electrobunCopyDisplayJSON = display_test_unstable
	_, err = getPrimaryDisplay(&core)
	testing.expect_value(t, err, Error.ElectrobunCoreFailure)
	testing.expect_value(t, display_test_unstable_calls, 3)
	testing.expect_value(t, display_test_legacy_calls, 2)
}

display_test_best :: proc "c" (items: [^]DisplayGeometry, count: u32, rect: ^Rect, index: ^u32) -> u32 {
	if count == 0 { return 1 }
	if items[0].isPrimary != 1 || rect.x != -20.5 { return 5 }
	last := items[count - 1]
	if last.bounds.x != -1280 || last.scaleFactor != 1.5 || last.isPrimary != 0 { return 5 }
	index^ = count - 1
	return 0
}
display_test_pixels :: proc "c" (item: ^DisplayGeometry, logical, pixels: ^Rect) -> u32 {
	if item.bounds.x != -1280 || item.isPrimary != 0 || item.scaleFactor != 1.5 || logical.x != -20.5 {
		return 5
	}
	pixels^ = Rect{1889.25, 120, 9, 9}
	return 0
}
display_test_logical :: proc "c" (_: ^DisplayGeometry, pixels, logical: ^Rect) -> u32 {
	if pixels.x != 1889.25 { return 5 }
	logical^ = Rect{-20.5, 0, 6, 6}
	return 0
}

@(test)
display_geometry_uses_snapshot_indices_and_six_double_records :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	displays: [9]Display
	displays[0] = Display{isPrimary = true, scaleFactor = 2}
	secondary := Display{bounds = {-1280, -80, 1280, 800}, scaleFactor = 1.5}
	displays[1], displays[8] = secondary, secondary
	rect := Rect{-20.5, 0, 6, 6}
	_, unavailable := bestDisplay(&core, displays[:], rect)
	testing.expect_value(t, unavailable, CoreStatus.Unavailable)
	core.symbols.electrobunBestDisplay = display_test_best
	for n in ([]int{2, 9}) {
		index, status := bestDisplay(&core, displays[:n], rect)
		testing.expect(t, status == .Ok && index == n - 1)
	}
	core.symbols.electrobunLogicalToPhysical = display_test_pixels
	core.symbols.electrobunPhysicalToLogical = display_test_logical
	pixels, status := logicalToPhysical(&core, secondary, rect)
	testing.expect(t, status == .Ok && pixels.y == 120)
	logical, inverse := physicalToLogical(&core, secondary, pixels)
	testing.expect(t, inverse == .Ok && logical == rect)
	_, bad := logicalToPhysical(&core, {}, rect)
	testing.expect_value(t, bad, CoreStatus.InvalidArgument)
}

display_test_handler: DisplayChangeHandler
display_test_wakes: int
display_test_set :: proc "c" (handler: DisplayChangeHandler) -> u32 {
	display_test_handler = handler
	return 0
}
display_test_wake :: proc "c" () { display_test_wakes += 1 }

@(test)
display_callback_detaches_only_when_current_owner_closes :: proc(t: ^testing.T) {
	library_name := "libc.so.6"
	when ODIN_OS == .Darwin { library_name = "/usr/lib/libSystem.B.dylib" }
	when ODIN_OS == .Windows { library_name = "kernel32.dll" }
	first, second: Core
	testing.expect_value(t, setDisplayChangeHandler(&first, display_test_wake), CoreStatus.Unavailable)
	display_test_wakes = 0
	for core in ([]^Core{&first, &second}) {
		library, loaded := dynlib.load_library(library_name)
		testing.expect(t, loaded)
		core.symbols.__handle = library
		core.symbols.electrobunSetDisplayChangeHandler = display_test_set
		testing.expect_value(t, setDisplayChangeHandler(core, display_test_wake), CoreStatus.Ok)
	}
	coreClose(&first)
	testing.expect(t, display_test_handler != nil && display_test_wakes == 0)
	if display_test_handler != nil { display_test_handler() }
	coreClose(&second)
	testing.expect(t, display_test_handler == nil && display_test_wakes == 1)
}
