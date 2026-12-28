package electrobun

import "core:testing"

DRAG_TEST_PATH :: "C:/tmp/雪.txt" when ODIN_OS == .Windows else "/tmp/雪.txt"
DRAG_TEST_TOKEN :: 0x2_0000_0001

drop_test_view: u32
drop_test_registered, drop_test_unread: bool

drop_test_set :: proc "c" (view, actions: u32, wake: FileDropWakeHandler) -> u32 {
	if view != 19 { return 6 }
	if actions != 3 && actions != 0 { return 5 }
	drop_test_registered = actions == 3
	drop_test_unread = drop_test_registered
	if wake != nil { wake(view) }
	return 0
}

drop_test_read :: proc "c" (view: u32, dst: [^]u8, capacity: u32, size: ^u32, x, y: ^f64, action: ^u32) -> u32 {
	if view != 19 || !drop_test_registered { return 6 }
	if !drop_test_unread { return 8 }
	x^, y^, action^ = -0.25, 14.5, 2
	size^ = len(DRAG_TEST_PATH)
	if capacity < size^ { return 7 }
	copy(dst[:size^], DRAG_TEST_PATH)
	drop_test_unread = false
	return 0
}

@(test)
file_drop_wake_probe_consume_and_detach :: proc(t: ^testing.T) {
	core: Core
	wake :: proc "c" (view: u32) { drop_test_view = view }
	drop_test_view = 0
	core.symbols.electrobunSetFileDrop = drop_test_set
	testing.expect(t, setFileDrop(&core, 19, .CopyOrLink, wake) == .Unavailable)
	core.symbols.electrobunReadFileDrop = drop_test_read
	testing.expect(t, setFileDrop(&core, 19, .None, wake) == .InvalidArgument)
	testing.expect(t, drop_test_view == 0)
	testing.expect(t, setFileDrop(&core, 19, .CopyOrLink, wake) == .Ok && drop_test_view == 19)
	size, empty, probe := readFileDrop(&core, 19, nil)
	testing.expect(t, probe == .BufferTooSmall && size == len(DRAG_TEST_PATH) && empty.action == .None)
	buf: [64]u8
	n, drop, status := readFileDrop(&core, 19, buf[:])
	testing.expect(t, status == .Ok && string(buf[:n]) == DRAG_TEST_PATH)
	testing.expect(t, drop.action == .Link && drop.position == Point{-0.25, 14.5})
	_, _, drained := readFileDrop(&core, 19, nil)
	testing.expect(t, drained == .WouldBlock)
	testing.expect(t, setFileDrop(&core, 19, .None) == .Ok)
	_, _, stale := readFileDrop(&core, 19, buf[:])
	testing.expect(t, stale == .InvalidHandle)
}

drag_test_signal: u64
drag_test_calls: int
drag_test_status, drag_test_action: u32

drag_test_start :: proc "c" (view: u32, paths: [^]cstring, count, actions: u32, wake: DragFilesWakeHandler, token: ^u64) -> u32 {
	drag_test_calls += 1
	if view != 21 { return 2 }
	if count != 2 || actions != 3 || string(paths[0]) != DRAG_TEST_PATH || string(paths[1]) != DRAG_TEST_PATH+"2" { return 5 }
	token^ = DRAG_TEST_TOKEN
	if wake != nil { wake(token^) }
	return 0
}
drag_test_read :: proc "c" (view: u32, token: u64, action: ^u32) -> u32 {
	if view != 21 || token != DRAG_TEST_TOKEN { return 6 }
	action^ = drag_test_action
	return drag_test_status
}
drag_test_release :: proc "c" (view: u32, token: u64) -> u32 {
	if view != 21 || token != DRAG_TEST_TOKEN { return 6 }
	drag_test_status = 6
	return 0
}

@(test)
drag_files_validates_before_start_and_preserves_terminal_status :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	wake :: proc "c" (token: u64) { drag_test_signal = token }
	drag_test_signal, drag_test_calls = 0, 0
	core.symbols.electrobunDragFiles = drag_test_start
	core.symbols.electrobunReadDragFiles = drag_test_read
	_, missing := dragFiles(&core, 21, {DRAG_TEST_PATH})
	testing.expect(t, missing == .Unavailable)
	core.symbols.electrobunReleaseDragFiles = drag_test_release
	long, _ := make([]u8, 131072)
	defer delete(long)
	for &c in long { c = 'x' }
	copy(long, DRAG_TEST_PATH)
	many: [65]string
	for &s in many { s = string(long) }
	for paths in ([][]string{nil, {"relative"}, {DRAG_TEST_PATH+"\x00"}, {DRAG_TEST_PATH+"\xff"}, many[:], many[:9]}) {
		_, invalid := dragFiles(&core, 21, paths)
		testing.expect(t, invalid == .InvalidArgument)
	}
	testing.expect_value(t, drag_test_calls, 0)
	// Exercise a full 1 MiB heap-backed argument list and gesture denial.
	rejected, denied := dragFiles(&core, 20, many[:8], .Copy, wake)
	testing.expect(t, denied == .Denied && rejected.token == 0 && drag_test_signal == 0)
	handle, started := dragFiles(&core, 21, {DRAG_TEST_PATH, DRAG_TEST_PATH+"2"}, .CopyOrLink, wake)
	testing.expect(t, started == .Ok && handle.view_id == 21 && handle.token == DRAG_TEST_TOKEN && drag_test_signal == handle.token)
	drag_test_action = 1
	for expected in ([]CoreStatus{.WouldBlock, .Cancelled, .Failed}) {
		drag_test_status = u32(expected)
		action, status := readDragFiles(&core, handle)
		testing.expect(t, status == expected && action == .None)
	}
	drag_test_status, drag_test_action = 0, 3
	_, invalid := readDragFiles(&core, handle)
	testing.expect(t, invalid == .Failed)
	drag_test_action = 1
	action, ok := readDragFiles(&core, handle)
	testing.expect(t, ok == .Ok && action == .Copy)
	testing.expect(t, releaseDragFiles(&core, handle) == .Ok)
	_, stale := readDragFiles(&core, handle)
	testing.expect(t, stale == .InvalidHandle)
}
