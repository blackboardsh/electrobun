package electrobun

import "core:testing"
import "core:encoding/json"
import "core:math"

// Synthetic callbacks only. No native renderer, printer or file I/O.
OUTPUT_TEST_PATH :: "C:/fixture.Pdf" when ODIN_OS == .Windows else "/fixture.Pdf"
OUTPUT_TEST_TOKEN :: 0x2_1234_5678
output_test_page: [512]u8
output_test_length, output_test_starts: int
output_test_signal: u64
output_test_status: u32

output_test_start :: proc "c" (id, kind: u32, path, options: cstring, wake: WebviewOutputWakeHandler, token: ^u64) -> u32 {
	output_test_starts += 1
	if id != 19 { return 6 }
	if kind == 1 {
		if path != nil || options != nil { return 5 }
	} else if kind == 2 {
		if string(path) != OUTPUT_TEST_PATH { return 5 }
		output_test_length = copy(output_test_page[:], string(options))
	} else {
		return 1
	}
	token^ = OUTPUT_TEST_TOKEN
	if wake != nil { wake(token^) }
	return 0
}

output_test_read :: proc "c" (id: u32, token: u64) -> u32 {
	if id != 19 || token != OUTPUT_TEST_TOKEN { return 6 }
	return output_test_status
}

@(test)
webview_output_keeps_settings_and_terminal_lifetime :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	_, legacy := webviewOutputCapabilities(&core, 19)
	testing.expect(t, legacy == .Unavailable)
	core.symbols.electrobunWebviewOutputCapabilities = proc "c" (_: u32, flags: ^u32) -> u32 {
		flags^ = 51
		return 0
	}
	caps, available := webviewOutputCapabilities(&core, 19)
	testing.expect(t, available == .Ok && caps.print_dialog && caps.pdf && caps.pdf_settings && caps.print_dialog_launch_only && !caps.png && !caps.print_settings)

	output_test_signal, output_test_starts, output_test_status = 0, 0, 8
	core.symbols.electrobunStartWebviewOutput = output_test_start
	core.symbols.electrobunReadWebviewOutput = output_test_read
	core.symbols.electrobunCancelWebviewOutput = proc "c" (id: u32, token: u64) -> u32 {
		if output_test_read(id, token) == 8 { output_test_status = 3 }
		return 0
	}
	_, unavailable := startWebviewOutput(&core, 19, .PrintDialog)
	testing.expect(t, unavailable == .Unavailable)
	core.symbols.electrobunReleaseWebviewOutput = proc "c" (id: u32, token: u64) -> u32 {
		if output_test_read(id, token) == 8 { return 8 }
		output_test_status = 6
		return 0
	}
	page := WebviewPageSettings{612, 792, 11, 12, 13, 14}
	_, invalid := startWebviewOutput(&core, 19, .PrintDialog, OUTPUT_TEST_PATH)
	testing.expect(t, invalid == .InvalidArgument)
	_, snapshot := startWebviewOutput(&core, 19, .PNG, OUTPUT_TEST_PATH+".png", page)
	testing.expect(t, snapshot == .InvalidArgument)
	for path in ([]string{"relative.pdf", OUTPUT_TEST_PATH+".txt", OUTPUT_TEST_PATH+"\x00.pdf"}) {
		_, bad := startWebviewOutput(&core, 19, .PDF, path)
		testing.expect(t, bad == .InvalidArgument)
	}
	for margin in ([]f64{-1, 600, math.nan_f64()}) {
		bad_page := page
		bad_page.margin_left = margin
		_, bad := startWebviewOutput(&core, 19, .PDF, OUTPUT_TEST_PATH, bad_page)
		testing.expect(t, bad == .InvalidArgument)
	}
	testing.expect_value(t, output_test_starts, 0)
	wake :: proc "c" (token: u64) { output_test_signal = token }
	handle, started := startWebviewOutput(&core, 19, .PDF, OUTPUT_TEST_PATH, page, wake)
	testing.expect(t, started == .Ok && output_test_signal == OUTPUT_TEST_TOKEN && handle.token == output_test_signal)
	wire, err := json.parse(output_test_page[:output_test_length], .JSON)
	testing.expect(t, err == .None)
	defer json.destroy_value(wire)
	obj := wire.(json.Object)
	for key, i in ([]string{"width", "height", "marginTop", "marginRight", "marginBottom", "marginLeft"}) {
		expected := [6]f64{612, 792, 11, 12, 13, 14}
		testing.expect_value(t, obj[key].(json.Float), expected[i])
	}
	testing.expect(t, readWebviewOutput(&core, handle) == .WouldBlock)
	testing.expect(t, releaseWebviewOutput(&core, handle) == .WouldBlock)
	testing.expect(t, cancelWebviewOutput(&core, handle) == .Ok)
	testing.expect(t, readWebviewOutput(&core, handle) == .Cancelled)
	testing.expect(t, releaseWebviewOutput(&core, handle) == .Ok)
	testing.expect(t, readWebviewOutput(&core, handle) == .InvalidHandle)
	print, queued := startWebviewOutput(&core, 19, .PrintDialog)
	testing.expect(t, queued == .Ok)
	output_test_status = 0
	testing.expect(t, cancelWebviewOutput(&core, print) == .Ok && readWebviewOutput(&core, print) == .Ok)
	testing.expect(t, releaseWebviewOutput(&core, print) == .Ok)
}

output_test_document, output_test_guard_signal: u64
output_test_guard_calls: int

@(test)
webview_output_binds_the_prompt_to_one_document :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	output_test_document, output_test_guard_signal, output_test_guard_calls = 0, 0, 0
	wake :: proc "c" (token: u64) { output_test_guard_signal = token }
	command :: proc "c" (id: u32, token: u64) -> u32 {
		if id != 19 || token != OUTPUT_TEST_TOKEN { return 6 }
		return 0
	}
	core.symbols.electrobunReadWebviewOutput = command
	core.symbols.electrobunCancelWebviewOutput = command
	core.symbols.electrobunReleaseWebviewOutput = command
	core.symbols.electrobunStartWebviewOutput = proc "c" (_: u32, _: u32, _: cstring, _: cstring, _: WebviewOutputWakeHandler, _: ^u64) -> u32 {
		output_test_guard_calls += 100
		return 4
	}
	core.symbols.electrobunGetWebviewOutputDocument = proc "c" (id: u32, doc: ^u64) -> u32 {
		if id != 19 { return 6 }
		doc^ = output_test_document
		if doc^ == 1 { return 8 }
		return 0
	}
	_, unsupported := getWebviewOutputDocument(&core, 19)
	_, legacy := startWebviewOutputForDocument(&core, 19, 2, .PDF, OUTPUT_TEST_PATH)
	testing.expect(t, unsupported == .Unavailable && legacy == .Unavailable)
	core.symbols.electrobunStartWebviewOutputForDocument = proc "c" (id: u32, doc: u64, kind: u32, path, options: cstring, signal: WebviewOutputWakeHandler, token: ^u64) -> u32 {
		output_test_guard_calls += 1
		if id != 19 { return 6 }
		if doc != output_test_document { return 3 }
		if kind != 2 || string(path) != OUTPUT_TEST_PATH || options != nil || signal == nil { return 5 }
		token^ = OUTPUT_TEST_TOKEN
		signal(token^)
		return 0
	}
	core.symbols.electrobunReleaseWebviewOutput = nil
	_, partial := getWebviewOutputDocument(&core, 19)
	_, incomplete := startWebviewOutputForDocument(&core, 19, 2, .PDF, OUTPUT_TEST_PATH)
	testing.expect(t, partial == .Unavailable && incomplete == .Unavailable)
	core.symbols.electrobunReleaseWebviewOutput = command
	_, malformed := getWebviewOutputDocument(&core, 19)
	_, zero := startWebviewOutputForDocument(&core, 19, 0, .PDF, OUTPUT_TEST_PATH)
	testing.expect(t, malformed == .Failed && zero == .InvalidArgument && output_test_guard_calls == 0)
	output_test_document = 1
	empty, unstable := getWebviewOutputDocument(&core, 19)
	testing.expect(t, empty == 0 && unstable == .WouldBlock)
	output_test_document = 0xfedc_ba98_7654_3210
	doc, captured := getWebviewOutputDocument(&core, 19)
	testing.expect(t, captured == .Ok && doc == output_test_document)
	output_test_document += 1 // Same URL, different committed document while Save As is open.
	stale, cancelled := startWebviewOutputForDocument(&core, 19, doc, .PDF, OUTPUT_TEST_PATH, nil, wake)
	testing.expect(t, cancelled == .Cancelled && stale.token == 0 && output_test_guard_signal == 0 && output_test_guard_calls == 1)
	_, removed := startWebviewOutputForDocument(&core, 20, doc, .PDF, OUTPUT_TEST_PATH, nil, wake)
	testing.expect(t, removed == .InvalidHandle && output_test_guard_calls == 2)
	core.symbols.electrobunStartWebviewOutput = nil
	current, ready := getWebviewOutputDocument(&core, 19)
	handle, started := startWebviewOutputForDocument(&core, 19, current, .PDF, OUTPUT_TEST_PATH, nil, wake)
	testing.expect(t, ready == .Ok && started == .Ok && output_test_guard_calls == 3)
	testing.expect(t, handle.token == OUTPUT_TEST_TOKEN && output_test_guard_signal == handle.token)
	testing.expect(t, readWebviewOutput(&core, handle) == .Ok && releaseWebviewOutput(&core, handle) == .Ok)
}
