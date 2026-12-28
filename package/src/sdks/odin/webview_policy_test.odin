package electrobun

import "core:testing"
import "core:encoding/json"

POLICY_TEST_KEY :: "0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31"
POLICY_TEST_URL :: "https://app.example.org/start"
policy_test_stage: enum { None, Empty, Installed, Loaded, Removed, Unexpected }
policy_test_status: u32
policy_test_grants_only: bool
policy_test_json: [1024]u8
policy_test_size: int
policy_test_create :: proc "c" (
	_: u32, _: u32, _: cstring, url: cstring, _: f64, _: f64, _: f64, _: f64, _: bool, _: cstring,
	_: DecideNavigationHandler, _: WebviewEventHandler, event, host, internal: WebviewPostMessageHandler,
	key, preload: cstring, _: cstring, sandbox: bool, _: bool, _: bool, _: bool,
) -> u32 {
	if !sandbox || string(url) != "" || string(key) != POLICY_TEST_KEY || string(preload) != "" ||
	   event != nil || host != nil || internal != nil { return 0 }
	policy_test_stage = .Empty
	return 23
}
policy_test_configure :: proc "c" (id: u32, cfg: cstring, wake: WebviewRequestWakeHandler) -> u32 {
	if policy_test_stage != .Empty || id != 23 || (wake == nil) != policy_test_grants_only { return 4 }
	policy_test_size = copy(policy_test_json[:], string(cfg))
	policy_test_stage = .Installed
	return policy_test_status
}
policy_test_load :: proc "c" (id: u32, url: cstring) {
	policy_test_stage = .Loaded if policy_test_stage == .Installed && id == 23 && string(url) == POLICY_TEST_URL else .Unexpected
}
policy_test_remove :: proc "c" (id: u32) {
	policy_test_stage = .Removed if policy_test_stage == .Installed && id == 23 else .Unexpected
}
policy_test_reply :: proc "c" (id: u32, request: u64, success: bool, result: cstring) -> u32 {
	if id != 23 || request != WEBVIEW_REQUEST_MAX_ID || !success || string(result) != `{"ok":true}` { return 5 }
	return 6 // navigation invalidated this request
}

@(test)
policy_webview_installs_before_navigation_or_removes :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.createWebview = policy_test_create
	core.symbols.setNextWebviewAllowedProtocols = proc "c" (_: bool, _: bool) {}
	core.symbols.electrobun_core_last_error = proc "c" () -> cstring { return "" }
	core.symbols.webviewRemove = policy_test_remove
	core.symbols.loadURLInWebView = policy_test_load
	options := defaultWebviewOptions(5)
	options.secret_key, options.url = POLICY_TEST_KEY, POLICY_TEST_URL
	policy := WebviewPolicy{origin="https://app.example.org", methods={"getTheme"}, grants={.camera, .geolocation}}
	wake :: proc "c" (_: u32) {}
	policy_test_stage = .None
	policy_test_grants_only = false
	_, old := createPolicyWebview(&core, options, policy, wake)
	testing.expect(t, old == .Unavailable)
	core.symbols.electrobunConfigureWebviewPolicy = policy_test_configure
	core.symbols.electrobunReadWebviewRequest = webview_test_read
	_, partial := createPolicyWebview(&core, options, policy, wake)
	testing.expect(t, partial == .Unavailable)
	core.symbols.electrobunReplyWebviewRequest = policy_test_reply
	_, no_wake := createPolicyWebview(&core, options, policy)
	testing.expect(t, no_wake == .InvalidArgument)
	unsafe := options
	unsafe.sandbox = false
	_, denied := createPolicyWebview(&core, unsafe, policy, wake)
	testing.expect(t, denied == .Denied && policy_test_stage == .None)
	unsafe = options
	unsafe.allowed_protocols.app_data = true
	_, app_data := createPolicyWebview(&core, unsafe, policy, wake)
	testing.expect(t, app_data == .Denied && policy_test_stage == .None)
	unsafe = options
	unsafe.callbacks.bun_bridge = proc "c" (_: u32, _: cstring) {}
	_, legacy := createPolicyWebview(&core, unsafe, policy, wake)
	testing.expect(t, legacy == .Denied && policy_test_stage == .None)
	policy_test_status = 1
	id, unsupported := createPolicyWebview(&core, options, policy, wake)
	testing.expect(t, id == 0 && unsupported == .Unavailable && policy_test_stage == .Removed)
	policy_test_status = 0
	view, ok := createPolicyWebview(&core, options, policy, wake)
	testing.expect(t, view == 23 && ok == .Ok && policy_test_stage == .Loaded)
	value, err := json.parse(policy_test_json[:policy_test_size], .JSON)
	testing.expect(t, err == .None)
	defer json.destroy_value(value)
	object := value.(json.Object)
	testing.expect_value(t, object["origin"].(json.String), policy.origin)
	testing.expect_value(t, object["methods"].(json.Array)[0].(json.String), "getTheme")
	testing.expect_value(t, object["grants"].(json.Array)[1].(json.String), "geolocation")

	// A grant-only backend need not expose RPC symbols or a wake callback.
	policy_test_grants_only = true
	policy.methods = nil
	core.symbols.electrobunReadWebviewRequest = nil
	core.symbols.electrobunReplyWebviewRequest = nil
	granted, installed := createPolicyWebview(&core, options, policy)
	testing.expect(t, granted == 23 && installed == .Ok && policy_test_stage == .Loaded)
	grants, grants_err := json.parse(policy_test_json[:policy_test_size], .JSON)
	testing.expect(t, grants_err == .None)
	defer json.destroy_value(grants)
	testing.expect_value(t, len(grants.(json.Object)["methods"].(json.Array)), 0)
}

@(test)
policy_requests_preserve_exact_params_and_reply_status :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	params :: `{"method":"untrusted","n":[true,null,9007199254740993,"}"]}`
	wire :: `{"webviewId":23,"requestId":9007199254740991,"documentEpoch":4,"origin":"https://app.example.org","method":"getTheme","params":`+params+"}"
	core.symbols.electrobunReadWebviewRequest = proc "c" (_: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
		size^ = len(wire)
		if capacity < size^ { return 7 }
		copy(dst[:size^], wire)
		return 0
	}
	core.symbols.electrobunReplyWebviewRequest = policy_test_reply
	_, n, probe := readWebviewRequest(&core, 23, nil)
	testing.expect(t, probe == .BufferTooSmall && n == len(wire))
	dst: [512]u8
	_, _, wrong := readWebviewRequest(&core, 20, dst[:])
	testing.expect(t, wrong == .Failed)
	request, count, ok := readWebviewRequest(&core, 23, dst[:])
	testing.expect(t, ok == .Ok && n == count && request.webview_id == 23 && request.document_epoch == 4)
	testing.expect(t, request.request_id == WEBVIEW_REQUEST_MAX_ID && request.method == "getTheme")
	testing.expect_value(t, request.origin, "https://app.example.org")
	testing.expect_value(t, request.params_json, params)
	testing.expect(t, replyWebviewRequest(&core, 23, request.request_id, true, "null\x00junk") == .InvalidArgument)
	testing.expect(t, replyWebviewRequest(&core, 23, request.request_id, true, `{"ok":true}`) == .InvalidHandle)
}
