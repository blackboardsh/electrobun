package electrobun

import "core:strings"
import "core:testing"

resource_test_payload: string
resource_test_writes: int
resource_test_stage: enum { None, Empty, Installed, Loaded, Removed }
resource_test_install_status: u32
resource_test_create :: proc "c" (
	_: u32, _: u32, renderer: cstring, url: cstring, _: f64, _: f64, _: f64, _: f64, _: bool, _: cstring,
	_: DecideNavigationHandler, _: WebviewEventHandler, _: WebviewPostMessageHandler, _: WebviewPostMessageHandler,
	_: WebviewPostMessageHandler, _: cstring, _: cstring, _: cstring, sandbox: bool, _: bool, _: bool, _: bool,
) -> u32 {
	if string(renderer) != "cef" || string(url) != "" || !sandbox { return 0 }
	resource_test_stage = .Empty
	return 72
}
resource_test_read :: proc "c" (view: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if view != 72 { return 6 }
	if resource_test_payload == "" { return 8 }
	size^ = u32(len(resource_test_payload))
	if capacity < size^ { return 7 }
	copy(dst[:size^], resource_test_payload)
	resource_test_payload = ""
	return 0
}

@(test)
webview_resources_bind_before_load_and_retry_without_partial_writes :: proc(t: ^testing.T) {
	core := Core{allocator=context.allocator}
	core.symbols.createWebview = resource_test_create
	core.symbols.setNextWebviewAllowedProtocols = proc "c" (_: bool, _: bool) {}
	core.symbols.electrobun_core_last_error = proc "c" () -> cstring { return "" }
	core.symbols.webviewRemove = proc "c" (_: u32) { resource_test_stage = .Removed }
	core.symbols.loadURLInWebView = proc "c" (_: u32, url: cstring) {
		if resource_test_stage == .Installed && string(url) == "views://app/main" { resource_test_stage = .Loaded }
	}
	core.symbols.electrobunInstallWebviewResources = proc "c" (view: u32, origin: cstring, wake: WebviewResourceWakeHandler) -> u32 {
		if view != 72 || string(origin) != "views://app" || wake == nil || resource_test_stage != .Empty { return 5 }
		resource_test_stage = .Installed
		return resource_test_install_status
	}
	core.symbols.electrobunReadWebviewResourceEvent = resource_test_read
	core.symbols.electrobunBeginWebviewResourceResponse = proc "c" (_: u32, id: u64, code: u32, mime: cstring, total: u64, offset, length: ^u64) -> u32 {
		if id != 4294967297 || code != 200 || string(mime) != "text/plain" || total != 10 { return 5 }
		offset^, length^ = 2, 3
		return 0
	}
	core.symbols.electrobunWriteWebviewResource = proc "c" (_: u32, _: u64, data: [^]u8, size: u32) -> u32 {
		if string(data[:size]) != "234" { return 5 }
		resource_test_writes += 1
		return 8 if resource_test_writes == 1 else 0
	}
	wake :: proc "c" (_: u32) {}
	opts := defaultWebviewOptions(1)
	opts.renderer = .cef
	opts.secret_key, opts.url = POLICY_TEST_KEY, "views://app/main"
	_, partial := createResourceWebview(&core, opts, "views://app", wake)
	testing.expect(t, partial == .Unavailable)
	core.symbols.electrobunCancelWebviewResource = proc "c" (_: u32, _: u64) -> u32 { return 0 }
	_, wrong := createResourceWebview(&core, opts, "views://ap", wake)
	testing.expect(t, wrong == .InvalidArgument)
	resource_test_stage = .None
	unsafe := opts
	unsafe.allowed_protocols.app_data = true
	_, app_data := createResourceWebview(&core, unsafe, "views://app", wake)
	testing.expect(t, app_data == .Denied && resource_test_stage == .None)
	unsafe = opts
	unsafe.url = "views://app/__electrobun_resource/private"
	_, reserved := createResourceWebview(&core, unsafe, "views://app", wake)
	testing.expect(t, reserved == .InvalidArgument && resource_test_stage == .None)
	resource_test_install_status = 1
	_, unsupported := createResourceWebview(&core, opts, "views://app", wake)
	testing.expect(t, unsupported == .Unavailable && resource_test_stage == .Removed)
	resource_test_install_status = 0
	view, configured := createResourceWebview(&core, opts, "views://app", wake)
	testing.expect(t, configured == .Ok && resource_test_stage == .Loaded)
	resource_test_payload = `{"kind":"request","requestId":4294967297,"path":"a/雪","range":"bytes=2-4"}`
	buf: [256]u8
	_, size, probe := readWebviewResourceEvent(&core, view, nil)
	testing.expect(t, probe == .BufferTooSmall && size == len(resource_test_payload))
	ev, _, ok := readWebviewResourceEvent(&core, view, buf[:])
	testing.expect(t, ok == .Ok && ev.kind == .Request && ev.path == "a/雪" && ev.range == "bytes=2-4")
	id := ev.request_id
	_, invalid := beginWebviewResourceResponse(&core, view, id, 416, "text/plain", 10)
	testing.expect(t, invalid == .InvalidArgument)
	span, ready := beginWebviewResourceResponse(&core, view, id, 200, "text/plain", 10)
	testing.expect(t, ready == .Ok && span.offset == 2 && span.length == 3)
	resource_test_writes = 0
	chunk := []u8{'2', '3', '4'}
	testing.expect(t, writeWebviewResource(&core, view, id, chunk) == .WouldBlock)
	resource_test_payload = `{"kind":"writable","requestId":4294967297}`
	writable, _, retry := readWebviewResourceEvent(&core, view, buf[:])
	testing.expect(t, retry == .Ok && writable.kind == .Writable && writable.request_id == id)
	testing.expect(t, writeWebviewResource(&core, view, id, chunk) == .Ok && resource_test_writes == 2)
	resource_test_payload = `{"kind":"cancelled","requestId":9}`
	cancelled, _, terminal := readWebviewResourceEvent(&core, view, buf[:])
	testing.expect(t, terminal == .Ok && cancelled.kind == .Cancelled && cancelled.path == "")
	_, _, empty := readWebviewResourceEvent(&core, view, buf[:])
	testing.expect(t, empty == .WouldBlock)
	testing.expect(t, cancelWebviewResource(&core, view, 10) == .Ok)
}

@(test)
webview_resources_match_cef_routes :: proc(t: ^testing.T) {
	cases := string(#load("../zig/resource-routes.txt"))
	for line in strings.split_lines_iterator(&cases) {
		if line == "" { continue }
		i := strings.index_byte(line, ' ')
		mode, path := line[:i], line[i+1:]
		blocked := mode == "block" || mode == "fold" && (ODIN_OS == .Windows || ODIN_OS == .Darwin)
		testing.expect(t, reserved_resource_route(path) == blocked, path)
	}
	testing.expect(t, !reserved_resource_route("/"))
	testing.expect(t, reserved_resource_route("/.\\__electrobun_resource"))
}
