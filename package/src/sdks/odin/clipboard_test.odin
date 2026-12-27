package electrobun

import "core:testing"

// Isolated C-ABI fixtures. Never load Core or access a system clipboard.
clipboard_test_writes: int
clipboard_test_reads: int
clipboard_test_write :: proc "c" (
	text, html: cstring, png: [^]u8, png_len: u32, files: [^]cstring, count: u32,
) -> u32 {
	clipboard_test_writes += 1
	if text == nil || string(text) != "" { return 4 }
	if html == nil {
		if png == nil && png_len == 0 && files == nil && count == 0 { return 0 }
		return 4
	}
	if string(html) != "<b>雪</b>" || png == nil || string(png[:png_len]) != desktop_png_bytes ||
	   files == nil || count != 2 || string(files[0]) != DRAG_TEST_PATH || string(files[1]) != DRAG_TEST_PATH+"2" {
		return 4
	}
	// Simulate a backend that cannot publish this combination atomically.
	return 1
}

@(test)
clipboard_publication_is_atomic_with_explicit_fallback :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	clipboard_test_writes = 0
	testing.expect(t, writeClipboard(&core, {text="old"}) == .Unavailable)
	core.symbols.electrobunWriteClipboard = clipboard_test_write
	for invalid in ([]ClipboardContent{
		{}, {html="<b>missing fallback</b>"}, {text="a\x00b"}, {text="x", html="\xff"},
		{files={"relative"}}, {files={DRAG_TEST_PATH+"\x00suffix"}}, {png={1, 2}},
	}) {
		testing.expect(t, writeClipboard(&core, invalid) == .InvalidArgument)
	}
	testing.expect_value(t, clipboard_test_writes, 0)
	testing.expect(t, writeClipboard(&core, {text=""}) == .Ok)
	content := ClipboardContent{
		text="", html="<b>雪</b>", png=transmute([]u8)string(desktop_png_bytes),
		files={DRAG_TEST_PATH, DRAG_TEST_PATH+"2"},
	}
	testing.expect(t, writeClipboard(&core, content) == .Unavailable)
	testing.expect_value(t, clipboard_test_writes, 2)
}

clipboard_test_read :: proc "c" (format: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	clipboard_test_reads += 1
	switch format {
	case 1: size^ = 0; return 0
	case 2:
		if capacity == 0 { size^ = 2; return 7 }
		if capacity < 8 { size^ = 8; return 7 }
		size^ = 4
		copy(dst[:4], "<b/>")
		return 0
	case 4: size^ = capacity+1; return 7
	case 8: size^ = (6 << 20)+1; return 7
	}
	return 4
}

@(test)
clipboard_reads_only_requested_format_with_bounded_snapshot_retries :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	_, missing := readClipboard(&core, .Text, nil)
	testing.expect(t, missing == .Unavailable)
	core.symbols.electrobunReadClipboard = clipboard_test_read
	clipboard_test_reads = 0
	_, invalid := readClipboard(&core, ClipboardFormat(3), nil)
	testing.expect(t, invalid == .InvalidArgument && clipboard_test_reads == 0)
	empty, ok := readClipboardAlloc(&core, .Text)
	testing.expect(t, ok == .Ok && len(empty) == 0 && clipboard_test_reads == 1)
	canary := [2]u8{44, 55}
	n, short := readClipboard(&core, .HTML, canary[:])
	testing.expect(t, short == .BufferTooSmall && n == 8 && canary == [2]u8{44, 55})
	html, read := readClipboardAlloc(&core, .HTML)
	defer delete(html, core.allocator)
	testing.expect(t, read == .Ok && string(html) == "<b/>")
	clipboard_test_reads = 0
	_, unstable := readClipboardAlloc(&core, .PNG)
	testing.expect(t, unstable == .WouldBlock && clipboard_test_reads == 4)
	_, oversized := readClipboardAlloc(&core, .Files)
	testing.expect(t, oversized == .Failed && clipboard_test_reads == 5)
}

@(test)
clipboard_binary_and_files_are_length_delimited :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	paths :: `["`+DRAG_TEST_PATH+`"]`
	core.symbols.electrobunReadClipboard = proc "c" (format: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
		if format != 8 && format != 4 { return 1 }
		data: string = paths if format == 8 else desktop_png_bytes
		size^ = u32(len(data))
		if capacity < size^ { return 7 }
		copy(dst[:size^], data)
		return 0
	}
	_, absent := readClipboardAlloc(&core, .Text)
	testing.expect(t, absent == .Unavailable)
	png, binary := readClipboardAlloc(&core, .PNG)
	defer delete(png, core.allocator)
	testing.expect(t, binary == .Ok && string(png) == desktop_png_bytes)
	files, selected := readClipboardAlloc(&core, .Files)
	defer delete(files, core.allocator)
	testing.expect(t, selected == .Ok && string(files) == paths)
}
