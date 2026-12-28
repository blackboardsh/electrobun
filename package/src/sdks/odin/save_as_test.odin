package electrobun

import "core:testing"

SAVE_TEST_TOKEN :: 0x1_0000_0001
SAVE_TEST_FOLDER :: "C:/tmp" when ODIN_OS == .Windows else "/tmp"
SAVE_TEST_PATH :: SAVE_TEST_FOLDER + "/雪.txt"
save_test_signal: u64
save_test_calls: int
save_test_state: enum { Pending, Selected, Cancelled, Released }

save_test_wake :: proc "c" (token: u64) {
	save_test_signal = token
}

save_test_start :: proc "c" (id: u32, folder, name, hints: cstring, wake: SaveAsWakeHandler, token: ^u64) -> u32 {
	save_test_calls += 1
	if id != 8 { return 6 }
	if wake != nil {
		if string(folder) != SAVE_TEST_FOLDER || string(name) != "雪.txt" || string(hints) != "txt,tar.gz,c++" { return 5 }
		save_test_state = .Selected
		token^ = SAVE_TEST_TOKEN
		wake(token^)
	} else {
		if string(folder) != "" || string(name) != "" || string(hints) != "" { return 5 }
		save_test_state = .Pending
		token^ = SAVE_TEST_TOKEN
	}
	return 0
}

save_test_read :: proc "c" (id: u32, token: u64, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if id != 8 || token != SAVE_TEST_TOKEN { return 6 }
	switch save_test_state {
	case .Pending: return 8
	case .Released: return 6
	case .Cancelled: return 3
	case .Selected:
		size^ = len(SAVE_TEST_PATH)
		if capacity < size^ { return 7 }
		copy(dst[:size^], SAVE_TEST_PATH)
		return 0
	}
	return 4
}

save_test_cancel :: proc "c" (id: u32, token: u64) -> u32 {
	if id != 8 || token != SAVE_TEST_TOKEN || save_test_state == .Released { return 6 }
	if save_test_state == .Pending { save_test_state = .Cancelled }
	return 0
}

save_test_release :: proc "c" (id: u32, token: u64) -> u32 {
	if id != 8 || token != SAVE_TEST_TOKEN || save_test_state == .Released { return 6 }
	if save_test_state == .Pending { return 8 }
	save_test_state = .Released
	return 0
}

@(test)
save_as_optional_lifecycle_and_early_wake :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	save_test_calls, save_test_signal = 0, 0
	core.symbols.electrobunSaveAs = save_test_start
	core.symbols.electrobunReadSaveAs = save_test_read
	core.symbols.electrobunCancelSaveAs = save_test_cancel
	_, missing := saveAs(&core, 8)
	testing.expect(t, missing == .Unavailable)
	core.symbols.electrobunReleaseSaveAs = save_test_release

	for options in ([]SaveAsOptions{
		{folder = "relative"}, {folder = SAVE_TEST_FOLDER+"\x00suffix"},
		{filename = "a\x00b"}, {filename = "../a"}, {filename = ".."}, {filename = "a:b"},
		{filename = "\xff"}, {extensions = {"a,b"}}, {extensions = {"a..b"}},
		{extensions = {".md"}}, {extensions = {"a\x00"}}, {extensions = {"txt", ""}},
	}) {
		_, invalid := saveAs(&core, 8, options)
		testing.expect(t, invalid == .InvalidArgument)
	}
	testing.expect_value(t, save_test_calls, 0)
	handle, started := saveAs(&core, 8, {SAVE_TEST_FOLDER, "雪.txt", {"txt", "tar.gz", "c++"}}, save_test_wake)
	testing.expect(t, started == .Ok && handle.window_id == 8 && save_test_signal == SAVE_TEST_TOKEN && handle.token == save_test_signal)
	testing.expect(t, cancelSaveAs(&core, handle) == .Ok)
	size, probe := readSaveAs(&core, handle, nil)
	testing.expect(t, probe == .BufferTooSmall && size == len(SAVE_TEST_PATH))
	path: [64]u8
	for _ in 0..<2 {
		n, read := readSaveAs(&core, handle, path[:])
		testing.expect(t, read == .Ok && string(path[:n]) == SAVE_TEST_PATH)
	}
	testing.expect(t, releaseSaveAs(&core, handle) == .Ok)
	_, stale := readSaveAs(&core, handle, nil)
	testing.expect(t, stale == .InvalidHandle)

	pending, ok := saveAs(&core, 8)
	testing.expect(t, ok == .Ok)
	_, waiting := readSaveAs(&core, pending, nil)
	testing.expect(t, waiting == .WouldBlock && releaseSaveAs(&core, pending) == .WouldBlock)
	testing.expect(t, cancelSaveAs(&core, pending) == .Ok && cancelSaveAs(&core, pending) == .Ok)
	_, cancelled := readSaveAs(&core, pending, path[:])
	testing.expect(t, cancelled == .Cancelled && releaseSaveAs(&core, pending) == .Ok)
}

@(test)
save_as_rejects_malformed_read_results :: proc(t: ^testing.T) {
	core: Core
	core.symbols.electrobunReadSaveAs = proc "c" (_: u32, token: u64, dst: [^]u8, _: u32, size: ^u32) -> u32 {
		switch token {
		case 1: size^ = SAVE_AS_PATH_LIMIT+1; return 7
		case 2: size^ = 9
		case 3: size^ = 2; copy(dst[:2], "/\x00")
		case 4: size^ = 2; copy(dst[:2], "/\xff")
		case 5: size^ = 2; copy(dst[:2], "ab")
		}
		return 0
	}
	path: [8]u8
	for token in u64(1)..=6 {
		n, status := readSaveAs(&core, {8, token}, path[:])
		testing.expect(t, status == .Failed && n == 0)
	}
}
