//go:build cgo

package electrobun

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

const sandboxFixture = `
#include <stdint.h>
#include <string.h>
static uint32_t state;
static void (*notify)(uint32_t);
FIXTURE_EXPORT void setNextWebviewAllowedProtocols(bool views, bool appData) {}
FIXTURE_EXPORT uint32_t createWebview(uint32_t window, uint32_t host, const char* renderer, const char* url,
	double x, double y, double width, double height, bool resize, const char* partition,
	uint32_t (*decide)(uint32_t,const char*), void (*event)(uint32_t,const char*,const char*),
	void (*bridge)(uint32_t,const char*), void (*rpc)(uint32_t,const char*), void (*internal)(uint32_t,const char*),
	const char* secret, const char* preload, const char* root, bool sandbox, bool transparent, bool passthrough, bool spell) {
	int commas = 0;
	for (; *secret; secret++) if (*secret == ',') commas++;
	if (state || !sandbox || *url || *preload || host || bridge || rpc || internal || commas != 31) return 0;
	state = 1;
	return 42;
}
FIXTURE_EXPORT void webviewReload(uint32_t id) { if (notify) notify(id); }
FIXTURE_EXPORT void webviewRemove(uint32_t id) {
	if (id == 42 && state != 99) { state = 0; notify = 0; fixture_error[0] = 0; }
}
`

const policyFixture = sandboxFixture + `
FIXTURE_EXPORT uint32_t electrobunConfigureWebviewPolicy(uint32_t id, const char* policy, void (*wake)(uint32_t)) {
	if (state != 1 || id != 42) return 6;
	if (strstr(policy,"unsupported")) return 1;
	if (strstr(policy,"*")) return 5;
	if (!wake && strcmp(policy,"{\"origin\":\"views://app\",\"grants\":[\"camera\"]}")==0) {
		state = 2;
		return 0;
	}
	if (!wake || strcmp(policy,"{\"origin\":\"https://example.org\",\"methods\":[\"getTheme\"],\"grants\":[\"geolocation\"]}") != 0) return 2;
	notify = wake;
	state = 2;
	return 0;
}
FIXTURE_EXPORT void loadURLInWebView(uint32_t id, const char* url) {
	if (state != 2 || id != 42) {state = 99; return;}
	if (strcmp(url, "https://example.org/start") != 0) {strcpy(fixture_error,"load failed");return;}
	state = 3;
	if (notify) notify(id);
}
FIXTURE_EXPORT uint32_t electrobunReadWebviewRequest(uint32_t id,uint8_t* dst,uint32_t capacity,uint32_t* length) {
	if (id != 42) return 6;
	if (capacity < 65536) return 7;
	if (state == 4) return 8;
	const char* json = state == 3
		? "{\"webviewId\":42,\"requestId\":9007199254740991,\"documentEpoch\":17,\"origin\":\"https://example.org\",\"method\":\"getTheme\",\"params\":{\"key\":9007199254740993}}"
		: "{\"webviewId\":42,\"requestId\":9,\"documentEpoch\":17,\"origin\":\"https://example.org\",\"method\":\"other\",\"params\":null}";
	*length = (uint32_t)strlen(json);
	memcpy(dst,json,*length);
	state = 4;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReplyWebviewRequest(uint32_t id,uint64_t request,bool success,const char* json) {
	if (state != 4 || id != 42 || request != 9007199254740991ULL) return 2;
	if (!success || strcmp(json,"\"dark\"") != 0) return 4;
	state = 5;
	return 0;
}
`

func TestPolicyWebview(t *testing.T) {
	c := loadCoreFixture(t, false, policyFixture, "createWebview", "setNextWebviewAllowedProtocols", "loadURLInWebView", "webviewReload", "webviewRemove")
	t.Cleanup(func() { _ = c.RemoveWebview(42) })
	opts := NewWebviewOptions(2, "https://example.org/start", Rect{})
	policy := WebviewPolicy{Origin: "https://example.org", Methods: []string{"getTheme"}, Grants: []WebviewGrant{WebviewGeolocation}}
	var wakes []uint32
	wake := func(id uint32) { wakes = append(wakes, id) }
	reject := func(options WebviewOptions, p WebviewPolicy, callback func(uint32), expected error) {
		t.Helper()
		if id, err := c.CreatePolicyWebview(options, p, callback); id != 0 || !errors.Is(err, expected) {
			t.Fatalf("expected %v; got %d %v", expected, id, err)
		}
		if _, err := c.ReadWebviewRequest(42); err != DesktopInvalidHandle {
			t.Fatalf("retained view: %v", err)
		}
	}
	reject(opts, policy, nil, DesktopInvalidArgument)
	unsafeOpts := opts
	unsafeOpts.Preload = "legacy()"
	reject(unsafeOpts, policy, wake, DesktopInvalidArgument)
	unsafeOpts = opts
	unsafeOpts.Callbacks.HostBridge = func(uint32, string) {}
	reject(unsafeOpts, policy, wake, DesktopInvalidArgument)
	rejected := policy
	rejected.Origin = "https://unsupported"
	reject(opts, rejected, wake, DesktopUnavailable)
	rejected.Origin = "https://*.example.org"
	reject(opts, rejected, wake, DesktopInvalidArgument)
	failing := opts
	failing.URL = "https://example.org/fail"
	if id, err := c.CreatePolicyWebview(failing, policy, wake); id != 0 || err == nil || err.Error() != "load failed" {
		t.Fatalf("load failure: %d %v", id, err)
	}
	if len(wakes) != 0 {
		t.Fatalf("unexpected wake %v", wakes)
	}
	id, err := c.CreatePolicyWebview(opts, policy, wake)
	if err != nil || id != 42 || len(wakes) != 1 || wakes[0] != 42 {
		t.Fatalf("create: %d %v %v", id, err, wakes)
	}
	policy.Methods[0] = "changed"
	req, err := c.ReadWebviewRequest(id)
	if err != nil || req.WebviewID != 42 || req.Method != "getTheme" || req.DocumentEpoch != 17 || req.RequestID != maxPolicyID || req.Origin != policy.Origin {
		t.Fatalf("request: %+v %v", req, err)
	}
	if _, err := c.ReadWebviewRequest(id); err != DesktopWouldBlock {
		t.Fatalf("empty: %v", err)
	}
	for _, bad := range []json.RawMessage{nil, {0xff}, []byte("null\x00"), []byte("bad"), []byte(strings.Repeat(" ", 32765) + "null")} {
		if err := c.ReplyWebviewRequest(id, req.RequestID, true, bad); err != DesktopInvalidArgument {
			t.Fatalf("invalid reply: %v", err)
		}
	}
	if err := c.ReplyWebviewRequest(id, req.RequestID, true, []byte(`"dark"`)); err != nil {
		t.Fatal(err)
	}
	if err := c.ReplyWebviewRequest(id, req.RequestID, false, []byte("null")); err != DesktopDenied {
		t.Fatalf("duplicate: %v", err)
	}
	if _, err := c.ReadWebviewRequest(id); err != DesktopFailed {
		t.Fatalf("unexpected method: %v", err)
	}
	if string(req.Params) != `{"key":9007199254740993}` {
		t.Fatalf("borrowed params: %s", req.Params)
	}
	electrobunWindowCloseHandler(2)
	if err := c.ReloadWebview(id); err != nil || len(wakes) != 1 {
		t.Fatalf("callback after close: %v %v", wakes, err)
	}
	if err := c.RemoveWebview(id); err != nil {
		t.Fatal(err)
	}
	opts.URL = ""
	opts.SecretKey = strings.Repeat("5,", 31) + "5"
	if id, err := c.CreatePolicyWebview(opts, WebviewPolicy{Origin: "views://app", Grants: []WebviewGrant{WebviewCamera}}, nil); id != 42 || err != nil {
		t.Fatalf("grant only: %d %v", id, err)
	}
}

func TestWebviewPolicyOptional(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, create := c.CreatePolicyWebview(WebviewOptions{}, WebviewPolicy{}, nil)
	_, read := c.ReadWebviewRequest(42)
	for _, err := range []error{create, read, c.ReplyWebviewRequest(42, 1, true, []byte("null"))} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("older Core: %v", err)
		}
	}
}
