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

webview_test_snapshot: string
webview_test_get_state :: proc "c" (view: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if view == 24 { return 1 }
	if view == 25 {
		size^ = WEBVIEW_LIFECYCLE_LIMIT + 1
		return 7
	}
	if view != 23 { return 6 }
	if webview_test_snapshot == "" { return 8 }
	size^ = u32(len(webview_test_snapshot))
	if capacity < size^ { return 7 }
	copy(dst[:size^], webview_test_snapshot)
	return 0
}

@(test)
webview_lifecycle_state_probes_and_repeats_without_consuming :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	_, _, missing := getWebviewLifecycleState(&core, 23, nil)
	testing.expect(t, missing == .Unavailable)
	core.symbols.electrobunGetWebviewLifecycleState = webview_test_get_state
	webview_test_snapshot = ""
	defer webview_test_snapshot = ""
	_, _, disabled := getWebviewLifecycleState(&core, 24, nil)
	_, _, waiting := getWebviewLifecycleState(&core, 23, nil)
	_, _, removed := getWebviewLifecycleState(&core, 99, nil)
	_, _, oversized := getWebviewLifecycleState(&core, 25, nil)
	testing.expect(t, disabled == .Unavailable && waiting == .WouldBlock && removed == .InvalidHandle && oversized == .Failed)
	webview_test_snapshot = `{"webviewId":23,"sequence":18446744073709551615,"navigationId":9223372036854775808,"documentEpoch":7,"loading":true,"rendererGone":false,"committedURL":"https://雪.test/\u0077"}`
	_, size, probe := getWebviewLifecycleState(&core, 23, nil)
	testing.expect(t, probe == .BufferTooSmall && size == len(webview_test_snapshot))
	dst: [WEBVIEW_LIFECYCLE_LIMIT]u8
	n, short := getWebviewLifecycleStateJSON(&core, 23, dst[:8])
	testing.expect(t, short == .BufferTooSmall && n == size)
	for _ in 0..<2 {
		state, count, status := getWebviewLifecycleState(&core, 23, dst[:])
		testing.expect(t, status == .Ok && count == size && state.webview_id == 23)
		testing.expect(t, state.sequence == max(u64) && state.navigation_id == 1<<63 && state.document_epoch == 7)
		testing.expect(t, state.loading && !state.renderer_gone && state.committed_url == "https://雪.test/w")
	}
	webview_test_snapshot = `{"webviewId":23,"sequence":3,"navigationId":0,"documentEpoch":0,"loading":false,"rendererGone":true,"committedURL":""}`
	gone, _, ok := getWebviewLifecycleState(&core, 23, dst[:])
	testing.expect(t, ok == .Ok && gone.renderer_gone && !gone.loading && gone.navigation_id == 0 && gone.committed_url == "")

	buffer: [512]u8
	for fields in ([]string{
		`"webviewId":22,"sequence":1,"loading":false,"navigationId":0`,
		`"webviewId":23,"sequence":0,"loading":false,"navigationId":0`,
		`"webviewId":23,"sequence":18446744073709551616,"loading":false,"navigationId":0`,
		`"webviewId":23,"sequence":1,"loading":1,"navigationId":0`,
		`"webviewId":23,"sequence":1,"loading":true,"navigationId":0`,
		`"webviewId":23,"sequence":1,"loading":true,"navigationId":1`,
		`"webviewId":23,"sequence":1,"loading":false`,
	}) {
		webview_test_snapshot = fmt.bprintf(buffer[:], `%s"documentEpoch":0,"rendererGone":true,"committedURL":"",%s}`, "{", fields)
		_, _, invalid := getWebviewLifecycleState(&core, 23, dst[:])
		testing.expect(t, invalid == .Failed)
	}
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
