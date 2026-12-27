//go:build cgo

package electrobun

import (
	"errors"
	"slices"
	"strings"
	"testing"
)

// A dynamically loaded Core with a cold queue. As in Core, replacing one Go
// callback with another retains the same trampoline and coalesces wakes.
const launchFixture = `
#include <stdint.h>
#include <string.h>
static void (*listener)(void);
static unsigned pos;
static const char *events[] = {
    "{\"kind\":\"url\",\"url\":\"app://oauth?q=%20\",\"extra\":true}",
    "{\"kind\":\"url\",\"url\":\"app://oauth?q=%20\"}",
    "{\"kind\":\"file\",\"url\":\"file:///tmp/a%20b\"}",
    "{\"kind\":\"second-instance\",\"argv\":[\"--\",\"a\",\"a\"],\"cwd\":\"/tmp/a b\"}"
};
FIXTURE_EXPORT uint32_t electrobunSetLaunchWakeHandler(void (*fn)(void)) {
    bool changed = fn != listener;
    listener = fn;
    if (changed && fn && pos < 4) fn();
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadLaunchEvent(uint8_t *dst, uint32_t cap, uint32_t *length) {
    if (!listener) return 9;
    if (pos == 4) return 8;
    *length = (uint32_t)strlen(events[pos]);
    if (cap < *length) return 7;
    memcpy(dst,events[pos++],*length);
    return 0;
}
static bool owned;
FIXTURE_EXPORT uint32_t electrobunClaimInstance(const uint8_t* src, uint32_t n, uint32_t* primary) {
    const char first[] = "{\"identifier\":\"app\",\"channel\":\"dev\",\"argv\":[]}";
    const char second[] = "{\"identifier\":\"app\",\"channel\":\"dev\",\"profile\":\"work\",\"argv\":[\"--\",\"a\",\"a\"],\"cwd\":\"/tmp/a b\"}";
    if (sizeof(first)-1 == n && !memcmp(src, first, n)) {
        if (owned) return 5;
        *primary = 1; owned = true; return 0;
    }
    if (sizeof(second)-1 == n && !memcmp(src, second, n)) { *primary = 0; return 0; }
    *primary = 1; // junk on failure, must not be observed
    return 2;
}
FIXTURE_EXPORT uint32_t electrobunReleaseInstance(void) {
    if (!owned) return 6;
    owned = false;
    return 0;
}
`

func TestLaunchQueue(t *testing.T) {
	c := loadCoreFixture(t, false, launchFixture)
	t.Cleanup(func() { _ = c.SetLaunchWakeHandler(nil) })
	wakes := 0
	if err := c.SetLaunchWakeHandler(func() {
		wakes++
		if err := c.SetLaunchWakeHandler(nil); err != nil {
			t.Error(err)
		}
	}); err != nil || wakes != 1 {
		t.Fatalf("synchronous wake and detach: %v %d", err, wakes)
	}
	if _, err := c.ReadLaunchEvent(); !errors.Is(err, LaunchClosed) {
		t.Fatalf("detach: %v", err)
	}
	if err := c.SetLaunchWakeHandler(func() { wakes++ }); err != nil || wakes != 2 {
		t.Fatalf("reattach: %v %d", err, wakes)
	}
	replacement := 0
	if err := c.SetLaunchWakeHandler(func() { replacement++ }); err != nil || replacement != 1 || wakes != 2 {
		t.Fatalf("handoff: %v %d %d", err, wakes, replacement)
	}
	for _, url := range []string{"app://oauth?q=%20", "app://oauth?q=%20", "file:///tmp/a%20b"} {
		event, err := c.ReadLaunchEvent()
		kind := "url"
		if strings.HasPrefix(url, "file:") {
			kind = "file"
		}
		if err != nil || event.Kind != kind || event.URL != url {
			t.Fatalf("open event: %v", err)
		}
	}
	event, err := c.ReadLaunchEvent()
	if err != nil || event.Kind != "second-instance" || event.CWD != "/tmp/a b" || !slices.Equal(event.Argv, []string{"--", "a", "a"}) {
		t.Fatalf("second instance: %v", err)
	}
	if _, err := c.ReadLaunchEvent(); !errors.Is(err, LaunchWouldBlock) {
		t.Fatalf("drained: %v", err)
	}
	if err := c.RunMainThread(AppInfo{Identifier: "app", Channel: "dev"}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.ReadLaunchEvent(); !errors.Is(err, LaunchClosed) {
		t.Fatalf("listener not detached after shutdown: %v", err)
	}
}

func TestInstanceClaim(t *testing.T) {
	c := loadCoreFixture(t, false, launchFixture)
	opts := InstanceOptions{Identifier: "app", Channel: "dev"}
	for range 2 {
		if primary, err := c.ClaimInstance(opts); err != nil || !primary {
			t.Fatalf("primary: %v %v", primary, err)
		}
		if err := c.ReleaseInstance(); err != nil {
			t.Fatal(err)
		}
	}
	opts.Profile = "work"
	opts.Argv = []string{"--", "a", "a"}
	opts.CWD = "/tmp/a b"
	if primary, err := c.ClaimInstance(opts); err != nil || primary {
		t.Fatalf("forward: %v %v", primary, err)
	}
	opts.Identifier = "denied"
	if primary, err := c.ClaimInstance(opts); !errors.Is(err, LaunchDenied) || primary {
		t.Fatalf("failure output: %v %v", primary, err)
	}
	for _, args := range [][]string{{"x\x00"}, {"\xff"}, {strings.Repeat("x", 256<<10)}, {strings.Repeat("\x01", 200<<10)}, make([]string, 4097)} {
		opts.Argv = args
		if _, err := c.ClaimInstance(opts); !errors.Is(err, LaunchInvalidArgument) {
			t.Fatalf("invalid launch: %v", err)
		}
	}
}

func TestLaunchLegacyAndPartialCore(t *testing.T) {
	c := loadCoreFixture(t, false, `
#include <stdint.h>
FIXTURE_EXPORT uint32_t electrobunClaimInstance(const uint8_t* src, uint32_t n, uint32_t* primary) { return 4; }
FIXTURE_EXPORT uint32_t electrobunSetLaunchWakeHandler(void (*fn)(void)) { return 4; }
`)
	_, readErr := c.ReadLaunchEvent()
	_, claimErr := c.ClaimInstance(InstanceOptions{Identifier: "app"})
	for _, err := range []error{readErr, claimErr, c.SetLaunchWakeHandler(func() {}), c.ReleaseInstance()} {
		if !errors.Is(err, LaunchUnavailable) || !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("partial ABI: %v", err)
		}
	}
}

func TestLaunchReadBounds(t *testing.T) {
	c := loadCoreFixture(t, false, `
#include <stdint.h>
FIXTURE_EXPORT uint32_t electrobunReadLaunchEvent(uint8_t *dst, uint32_t cap, uint32_t *length) {
    static int step;
    switch (step++) {
        case 0: *length = UINT32_MAX; return 7;
        case 1: *length = 64; return 7;
        default: *length = cap + 1; return 0;
    }
}
`)
	for range 2 {
		if _, err := c.ReadLaunchEvent(); !errors.Is(err, LaunchFailed) {
			t.Fatalf("invalid length %v", err)
		}
	}
}
