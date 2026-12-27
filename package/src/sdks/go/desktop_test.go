//go:build cgo

package electrobun

import (
	"bytes"
	"errors"
	"slices"
	"strings"
	"testing"
)

// Exercise the real symbol loader and synchronous Core ABI. The click data and
// window list deliberately change between calls to expose ownership mistakes.
const desktopFixture = `
#include <stdint.h>
#include <string.h>
static unsigned char png[32];
static size_t length;
FIXTURE_EXPORT void clipboardWriteImage(const void *data, uint64_t size) {
    if (size <= sizeof(png)) { memcpy(png, data, size); length = size; }
}
FIXTURE_EXPORT size_t clipboardCopyPNG(unsigned char *dest, size_t cap) {
    if (!dest) return length;
    if (length == 9) return 0; // contents changed after sizing
    if (cap < length) return 0;
    memcpy(dest, png, length);
    return length;
}
static int step;
FIXTURE_EXPORT uint32_t electrobunListWindowIds(uint32_t *ids, uint32_t cap, uint32_t *count) {
    if (step == 0 && !ids && !cap) { *count = 1; step++; return 7; }
    if (step == 1 && ids && cap == 1) { *count = 2; step++; return 7; }
    if (step == 2 && ids && cap == 2) { *count = 2; ids[0] = 5; ids[1] = 8; step++; return 0; }
    if (step == 3 && !cap) { *count = 0; step++; return 0; }
    *count = UINT32_MAX; return 7;
}
FIXTURE_EXPORT void getWindowContentSize(uint32_t id, double *w, double *h) {
    if (id == 8) { *w = 123.5; *h = 456; }
}
static int actions;
FIXTURE_EXPORT void setTrayImage(uint32_t id, const char *image) {
    if (id == 5 && !strcmp(image, "icon.png")) actions |= 1;
}
FIXTURE_EXPORT void setTrayMenu(uint32_t id, const char *menu) {
    if (id == 5 && !strcmp(menu, "[{\"label\":\"new\"}]")) actions |= 2;
}
FIXTURE_EXPORT void webviewFocus(uint32_t id) { if (id == 7) actions |= 4; }
FIXTURE_EXPORT bool webviewCanGoBack(uint32_t id) { return id == 7 && actions == 7; }
FIXTURE_EXPORT void webviewGoBack(uint32_t id) { if (id == 7) actions |= 8; }
FIXTURE_EXPORT bool webviewCanGoForward(uint32_t id) { return id == 7 && actions == 15; }
FIXTURE_EXPORT void webviewGoForward(uint32_t id) { if (id == 7) actions |= 16; }
FIXTURE_EXPORT void webviewReload(uint32_t id) { if (id == 7) actions |= 32; }
static void (*listener)(uint32_t, const char *);
FIXTURE_EXPORT int32_t notificationCapabilities(void) { return 3; }
FIXTURE_EXPORT bool setNotificationHandler(void (*fn)(uint32_t, const char *)) {
    listener = fn; return true;
}
FIXTURE_EXPORT bool showNotificationWithOptions(const char *json) {
    if (strstr(json, "\"id\":\"detached\"")) return !listener;
    if (strstr(json, "\"id\":\"actions\"")) return actions == 63;
    if (!strstr(json, "\"showWhenFocused\":true") || !strstr(json, "\"data\":null")) return false;
    if (listener) {
        char value[] = "{\"id\":\"x\",\"actionIdentifier\":\"open\",\"data\":{\"a\":1}}";
        listener(0, "{\"id\":\"bad\"}");
        listener(0, value);
        memset(value, 0, sizeof(value));
    }
    return true;
}
`

func loadDesktopFixture(t *testing.T) *Core {
	t.Helper()
	core := loadCoreFixture(t, false, desktopFixture, "webviewCanGoBack", "webviewGoBack",
		"webviewCanGoForward", "webviewGoForward", "webviewReload")
	t.Cleanup(func() { _ = core.SetNotificationHandler(nil) })
	return core
}

func TestDesktopBindings(t *testing.T) {
	c := loadDesktopFixture(t)
	ids, err := c.ListWindowIDs()
	if err != nil || !slices.Equal(ids, []uint32{5, 8}) {
		t.Fatalf("snapshot: %v %v", ids, err)
	}
	if next, err := c.ListWindowIDs(); err != nil || len(next) != 0 {
		t.Fatalf("empty: %v %v", next, err)
	}
	if _, err := c.ListWindowIDs(); err == nil {
		t.Fatal("accepted oversized snapshot")
	}
	if rect, err := c.GetWindowContentBounds(8); err != nil || rect != NewRect(0, 0, 123.5, 456) {
		t.Fatalf("bounds: %v %v", rect, err)
	}
	if _, err := c.GetWindowContentBounds(7); err == nil {
		t.Fatal("accepted missing window")
	}
	if c.SetTrayImage(5, "bad\x00path") == nil || c.SetTrayMenuJSON(5, "{}") == nil || c.SetTrayMenuJSON(5, `[{"submenu":[{"label":0}]}]`) == nil {
		t.Fatal("accepted malformed tray data")
	}
	if c.SetTrayImage(5, "icon.png") != nil || c.SetTrayMenuJSON(5, `[{"label":"new"}]`) != nil ||
		c.FocusWebview(7) != nil || !c.CanWebviewGoBack(7) || c.WebviewGoBack(7) != nil ||
		!c.CanWebviewGoForward(7) || c.WebviewGoForward(7) != nil || c.ReloadWebview(7) != nil ||
		c.ShowNotificationWithOptions(DesktopNotification{ID: "actions"}) != nil {
		t.Fatal("tray/navigation forwarding failed")
	}
}

func TestClipboardPNG(t *testing.T) {
	c := loadDesktopFixture(t)
	if _, ok, err := c.ClipboardReadPNG(); err != nil || ok {
		t.Fatalf("empty: %v %v", ok, err)
	}
	png := []byte("\x89PNG\r\n\x1a\n\x00\x01")
	if c.ClipboardWritePNG(png[1:]) == nil {
		t.Fatal("accepted invalid signature")
	}
	if err := c.ClipboardWritePNG(png); err != nil {
		t.Fatal(err)
	}
	data, ok, err := c.ClipboardReadPNG()
	if err != nil || !ok || !bytes.Equal(data, png) {
		t.Fatalf("read: %x %v %v", data, ok, err)
	}
	if err := c.ClipboardWritePNG(png[:9]); err != nil {
		t.Fatal(err)
	}
	if data, ok, err := c.ClipboardReadPNG(); err != nil || ok || data != nil {
		t.Fatalf("racing read: %x %v %v", data, ok, err)
	}
}

func TestNotificationLifetime(t *testing.T) {
	c := loadDesktopFixture(t)
	if caps := c.NotificationCapabilities(); !caps.ClickEvents || !caps.ForegroundPresentation {
		t.Fatalf("capabilities: %+v", caps)
	}
	opts := DesktopNotification{ID: "x", Title: "Hello", Data: []byte("null")}
	var events []NotificationClick
	err := c.SetNotificationHandler(func(value NotificationClick) {
		events = append(events, value)
		if err := c.SetNotificationHandler(nil); err != nil {
			t.Error(err)
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := c.ShowNotificationWithOptions(opts); err != nil {
		t.Fatal(err)
	}
	if len(events) != 1 || events[0].ID != "x" || events[0].ActionIdentifier != "open" || string(events[0].Data) != `{"a":1}` {
		t.Fatalf("notification data: %+v", events)
	}
	detached := DesktopNotification{ID: "detached"}
	if err := c.ShowNotificationWithOptions(detached); err != nil {
		t.Fatal(err)
	}
	opts.Title = strings.Repeat("x", 65536)
	if c.ShowNotificationWithOptions(opts) == nil {
		t.Fatal("accepted oversized request")
	}
	if err := c.SetNotificationHandler(func(NotificationClick) {}); err != nil {
		t.Fatal(err)
	}
	if err := c.StopEventLoop(); err != nil {
		t.Fatal(err)
	}
	if err := c.ShowNotificationWithOptions(detached); err != nil {
		t.Fatal("still subscribed after stop")
	}
}

func TestDesktopLegacyCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, _, readErr := c.ClipboardReadPNG()
	_, listErr := c.ListWindowIDs()
	_, boundsErr := c.GetWindowContentBounds(1)
	for _, err := range []error{readErr, listErr, boundsErr, c.ClipboardWritePNG(nil), c.FocusWebview(7),
		c.SetTrayImage(1, ""), c.SetTrayMenuJSON(1, "[]"), c.ShowNotificationWithOptions(DesktopNotification{}), c.SetNotificationHandler(nil)} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("missing export: %v", err)
		}
	}
	if c.NotificationCapabilities() != (NotificationCapabilities{}) {
		t.Fatal("unexpected capabilities")
	}
}
