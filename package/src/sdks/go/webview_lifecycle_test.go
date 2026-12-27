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
