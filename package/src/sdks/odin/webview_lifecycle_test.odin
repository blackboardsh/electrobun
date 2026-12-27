package electrobun

import "core:testing"
import "core:fmt"

webview_test_wake_id: u32
webview_test_handler: WebviewLifecycleWakeHandler
webview_test_event: string
webview_test_wake :: proc "c" (id: u32) { webview_test_wake_id = id }
webview_test_set :: proc "c" (handler: WebviewLifecycleWakeHandler) -> u32 {
	webview_test_handler = handler
	if handler != nil { handler(23) }
	return 0
}
webview_test_read :: proc "c" (view: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if view != 23 { return 6 }
	if len(webview_test_event) == 0 { return 8 }
	size^ = u32(len(webview_test_event))
	if capacity < size^ { return 7 }
	copy(dst[:size^], webview_test_event)
	webview_test_event = ""
	return 0
}

@(test)
webview_lifecycle_probes_borrows_and_unsubscribes_only_owner :: proc(t: ^testing.T) {
	first := launch_test_core()
	second := launch_test_core()
	webview_test_wake_id = 0
	_, _, missing := readWebviewLifecycleEvent(&first, 23, nil)
	testing.expect(t, missing == .Unavailable)
	first.symbols.electrobunSetWebviewLifecycleWakeHandler = webview_test_set
	testing.expect(t, setWebviewLifecycleWakeHandler(&first, webview_test_wake) == .Unavailable)
	first.symbols.electrobunReadWebviewLifecycleEvent = webview_test_read
	testing.expect(t, setWebviewLifecycleWakeHandler(&first, webview_test_wake) == .Ok)
	testing.expect_value(t, webview_test_wake_id, 23)
	webview_test_event = `{"webviewId":23,"sequence":18446744073709551615,"navigationId":9223372036854775808,"documentEpoch":0,"phase":"failed","url":"https://雪.test/a\\b","code":-2147483648,"reason":"net\u0077ork"}`
	_, size, probe := readWebviewLifecycleEvent(&first, 23, nil)
	testing.expect(t, probe == .BufferTooSmall && size == len(webview_test_event))
	data: [512]u8
	n, short := readWebviewLifecycleJSON(&first, 23, data[:8])
	testing.expect(t, short == .BufferTooSmall && n == size)
	event, count, ok := readWebviewLifecycleEvent(&first, 23, data[:])
	testing.expect(t, ok == .Ok && count == size && event.phase == .Failed && event.webview_id == 23)
	testing.expect(t, event.sequence == max(u64) && event.navigation_id == 1<<63 && event.document_epoch == 0)
	testing.expect(t, event.code == min(i32) && event.reason == "network")
	testing.expect_value(t, event.url, "https://雪.test/a\\b")
	_, _, drained := readWebviewLifecycleEvent(&first, 23, data[:])
	testing.expect(t, drained == .WouldBlock)
	_, _, stale := readWebviewLifecycleEvent(&first, 99, data[:])
	testing.expect(t, stale == .InvalidHandle)
	second.symbols.electrobunSetWebviewLifecycleWakeHandler = webview_test_set
	second.symbols.electrobunReadWebviewLifecycleEvent = webview_test_read
	testing.expect(t, setWebviewLifecycleWakeHandler(&second, webview_test_wake) == .Ok)
	coreClose(&first)
	testing.expect(t, webview_test_handler != nil)
	coreClose(&second)
	testing.expect(t, webview_test_handler == nil)
}

@(test)
webview_lifecycle_phase_and_integer_validation :: proc(t: ^testing.T) {
	buffer: [512]u8
	phases := [WebviewLifecyclePhase]string{
		.Unknown="", .Started="started", .Redirected="redirected", .Committed="committed",
		.Finished="finished", .Failed="failed", .Blocked="blocked", .RendererGone="renderer-gone",
		.Cancelled="cancelled", .Destroyed="destroyed",
	}
	for name, phase in phases {
		if phase == .Unknown { continue }
		nav := 0 if phase == .RendererGone || phase == .Destroyed else 1
		text := fmt.bprintf(buffer[:], `%s"url":"https://example.test/","reason":"","code":0,"webviewId":1,"sequence":1,"navigationId":%d,"documentEpoch":2,"phase":"%s"}`, "{", nav, name)
		event, ok := decode_webview_lifecycle(buffer[:len(text)], context.allocator)
		testing.expect(t, ok && event.phase == phase && event.document_epoch == 2 && event.url == "https://example.test/")
	}
	for fields in ([]string{
		`"phase":"fake","sequence":1,"navigationId":1`,
		`"phase":"started","sequence":1,"navigationId":0`,
		`"phase":"started","sequence":18446744073709551617,"navigationId":1`,
		`"phase":"started","sequence":-1,"navigationId":1`,
		`"phase":"started","sequence":1,"sequence":1`,
		`"phase":"started","navigationId":1`,
	}) {
		text := fmt.bprintf(buffer[:], `%s"url":"","reason":"","code":0,"webviewId":1,"documentEpoch":2,%s}`, "{", fields)
		_, ok := decode_webview_lifecycle(buffer[:len(text)], context.allocator)
		testing.expect(t, !ok)
	}
}
