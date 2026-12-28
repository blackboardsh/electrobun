//go:build cgo

package electrobun

import (
	"errors"
	"testing"
)

const webviewLifecycleFixture = `
#include <stdint.h>
#include <string.h>
static void (*listener)(uint32_t);
static uint32_t reads;
FIXTURE_EXPORT uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t)) {
	listener = wake;
	if (!wake) reads = 0;
	return 0;
}
FIXTURE_EXPORT void webviewReload(uint32_t id) {
	if (listener) listener(id);
}
FIXTURE_EXPORT uint32_t electrobunReadWebviewLifecycleEvent(uint32_t id, uint8_t* buf, uint32_t capacity, uint32_t* len) {
	if (!listener) return 1;
	if (capacity < 32768) return 7;
	const char* json;
	switch (id) {
	case 7:
		switch (reads++) {
		case 0: json = "{\"webviewId\":7,\"sequence\":9,\"navigationId\":9007199254740993,\"documentEpoch\":123,\"phase\":\"failed\",\"url\":\"https://example.org/雪\",\"code\":-17,\"reason\":\"network\"}"; break;
		case 1: json = "{\"webviewId\":7,\"sequence\":10,\"navigationId\":0,\"documentEpoch\":123,\"phase\":\"destroyed\",\"url\":\"\",\"code\":0,\"reason\":\"\"}"; break;
		default: return 6;
		}
		break;
	case 8: return 8;
	case 9: *len = capacity + 1; return 0;
	case 10: json = "{\"webviewId\":11,\"sequence\":1,\"phase\":\"destroyed\"}"; break;
	case 11: json = "{\"webviewId\":11,\"sequence\":1,\"phase\":\"bogus\"}"; break;
	case 12: json = "{\"webviewId\":12,\"sequence\":1,\"phase\":\"started\"}"; break;
	case 14:
		if (reads++) return 8;
		json = "{\"webviewId\":14,\"sequence\":47,\"navigationId\":12,\"documentEpoch\":5,\"phase\":\"started\",\"url\":\"views://a/new\",\"code\":0,\"reason\":\"\"}";
		break;
	default: json = "{";
	}
	*len = (uint32_t)strlen(json);
	memcpy(buf,json,*len);
	return 0;
}
`

func TestWebviewLifecycle(t *testing.T) {
	c := loadCoreFixture(t, false, webviewLifecycleFixture, "webviewReload")
	t.Cleanup(func() { _ = c.SetWebviewLifecycleWakeHandler(nil) })
	var wake uint32
	listener := func(id uint32) { wake = id }
	if err := c.SetWebviewLifecycleWakeHandler(listener); err != nil {
		t.Fatal(err)
	}
	// A Core with the event stream but no state export still delivers events.
	if _, err := c.GetWebviewLifecycleState(7); err != DesktopUnavailable {
		t.Fatalf("old Core: %v", err)
	}
	if err := c.ReloadWebview(7); err != nil || wake != 7 {
		t.Fatalf("wake %d: %v", wake, err)
	}
	event, err := c.ReadWebviewLifecycleEvent(7)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.ReadWebviewLifecycleEvent(8); err != DesktopWouldBlock {
		t.Fatalf("empty view: %v", err)
	}
	last, err := c.ReadWebviewLifecycleEvent(7)
	if err != nil || last.Phase != WebviewDestroyed || last.Sequence != 10 {
		t.Fatalf("last: %+v %v", last, err)
	}
	want := WebviewLifecycleEvent{WebviewID: 7, Sequence: 9, NavigationID: 9007199254740993, DocumentEpoch: 123, Phase: WebviewFailed, URL: "https://example.org/雪", Code: -17, Reason: "network"}
	if event != want {
		t.Fatalf("event: %+v", event)
	}
	if _, err := c.ReadWebviewLifecycleEvent(7); err != DesktopInvalidHandle {
		t.Fatalf("destroyed: %v", err)
	}
	if _, err := c.ReadWebviewLifecycleEvent(0); err != DesktopInvalidArgument {
		t.Fatalf("zero: %v", err)
	}
	for id := uint32(9); id <= 13; id++ {
		if got, err := c.ReadWebviewLifecycleEvent(id); err != DesktopFailed || got != (WebviewLifecycleEvent{}) {
			t.Fatalf("malformed %d: %+v %v", id, got, err)
		}
	}
	var detachErr error
	if err := c.SetWebviewLifecycleWakeHandler(func(id uint32) { wake = id; detachErr = c.SetWebviewLifecycleWakeHandler(nil) }); err != nil {
		t.Fatal(err)
	}
	if err := c.ReloadWebview(8); err != nil || wake != 8 || detachErr != nil {
		t.Fatalf("detach %d: %v %v", wake, err, detachErr)
	}
	if _, err := c.ReadWebviewLifecycleEvent(7); err != DesktopUnavailable {
		t.Fatalf("detached: %v", err)
	}
	if err := c.SetWebviewLifecycleWakeHandler(listener); err != nil {
		t.Fatal(err)
	}
	if err := c.StopEventLoop(); err != nil {
		t.Fatal(err)
	}
	if err := c.ReloadWebview(9); err != nil || wake != 8 {
		t.Fatalf("teardown %d: %v", wake, err)
	}
}

const webviewLifecycleStateFixture = `
FIXTURE_EXPORT uint32_t electrobunGetWebviewLifecycleState(uint32_t id, uint8_t* buf, uint32_t capacity, uint32_t* len) {
	if (!listener) return 1;
	if (capacity != 32768) return 4;
	const char* json;
	switch (id) {
	case 8: return 8;
	case 9: *len = capacity + 1; return 0;
	case 10: json = "{\"webviewId\":11,\"sequence\":1,\"navigationId\":0,\"documentEpoch\":0,\"loading\":false,\"rendererGone\":false,\"committedURL\":\"\"}"; break;
	case 11: json = "{\"webviewId\":11,\"sequence\":1,\"navigationId\":0,\"documentEpoch\":0,\"loading\":false,\"committedURL\":\"\"}"; break;
	case 12: json = "{\"webviewId\":12,\"sequence\":1,\"navigationId\":0,\"documentEpoch\":0,\"loading\":true,\"rendererGone\":false,\"committedURL\":\"\"}"; break;
	case 13: json = "{\"webviewId\":13,\"sequence\":1,\"navigationId\":1,\"documentEpoch\":0,\"loading\":true,\"rendererGone\":true,\"committedURL\":\"\"}"; break;
	case 14: json = "{\"webviewId\":14,\"sequence\":47,\"navigationId\":12,\"documentEpoch\":5,\"loading\":true,\"rendererGone\":false,\"committedURL\":\"views://a/雪\"}"; break;
	case 15: json = "{\"webviewId\":15,\"sequence\":18446744073709551615,\"navigationId\":0,\"documentEpoch\":9007199254740993,\"loading\":false,\"rendererGone\":true,\"committedURL\":\"\"}"; break;
	case 16: json = "{\"webviewId\":16,\"sequence\":1,\"navigationId\":0,\"documentEpoch\":0,\"loading\":false,\"rendererGone\":false,\"committedURL\":null}"; break;
	default: return 6;
	}
	*len = (uint32_t)strlen(json);
	memcpy(buf, json, *len);
	return 0;
}
`

func TestWebviewLifecycleState(t *testing.T) {
	c := loadCoreFixture(t, false, webviewLifecycleFixture+webviewLifecycleStateFixture, "webviewReload")
	t.Cleanup(func() { _ = c.SetWebviewLifecycleWakeHandler(nil) })
	if _, err := c.GetWebviewLifecycleState(14); err != DesktopUnavailable {
		t.Fatalf("no observer: %v", err)
	}
	if err := c.SetWebviewLifecycleWakeHandler(func(uint32) {}); err != nil {
		t.Fatal(err)
	}
	want := WebviewLifecycleState{WebviewID: 14, Sequence: 47, NavigationID: 12, DocumentEpoch: 5, Loading: true, CommittedURL: "views://a/雪"}
	if got, err := c.GetWebviewLifecycleState(14); err != nil || got != want {
		t.Fatalf("before drain: %+v %v", got, err)
	}
	if event, err := c.ReadWebviewLifecycleEvent(14); err != nil || event.Sequence != want.Sequence || event.URL != "views://a/new" {
		t.Fatalf("pending event: %+v %v", event, err)
	}
	if _, err := c.ReadWebviewLifecycleEvent(14); err != DesktopWouldBlock {
		t.Fatalf("drained: %v", err)
	}
	if got, err := c.GetWebviewLifecycleState(14); err != nil || got != want {
		t.Fatalf("after drain: %+v %v", got, err)
	}
	gone := WebviewLifecycleState{WebviewID: 15, Sequence: 1<<64 - 1, DocumentEpoch: 9007199254740993, RendererGone: true}
	if got, err := c.GetWebviewLifecycleState(15); err != nil || got != gone {
		t.Fatalf("renderer gone: %+v %v", got, err)
	}
	for id, wantErr := range map[uint32]error{
		0: DesktopInvalidArgument, 7: DesktopInvalidHandle, 8: DesktopWouldBlock,
		9: DesktopFailed, 10: DesktopFailed, 11: DesktopFailed, 12: DesktopFailed, 13: DesktopFailed, 16: DesktopFailed,
	} {
		if got, err := c.GetWebviewLifecycleState(id); err != wantErr || got != (WebviewLifecycleState{}) {
			t.Fatalf("view %d: %+v %v, want %v", id, got, err, wantErr)
		}
	}
	if err := c.SetWebviewLifecycleWakeHandler(nil); err != nil {
		t.Fatal(err)
	}
	if _, err := c.GetWebviewLifecycleState(14); err != DesktopUnavailable {
		t.Fatalf("detached: %v", err)
	}
}

func TestWebviewLifecycleOptional(t *testing.T) {
	for _, extra := range []string{"", "#include <stdint.h>\nFIXTURE_EXPORT uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t)){return 0;}"} {
		c := loadCoreFixture(t, false, extra)
		if err := c.SetWebviewLifecycleWakeHandler(func(uint32) {}); !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("registration: %v", err)
		}
		if _, err := c.ReadWebviewLifecycleEvent(7); !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("read: %v", err)
		}
	}
}
