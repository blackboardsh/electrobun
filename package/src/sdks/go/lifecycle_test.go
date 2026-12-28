//go:build cgo

package electrobun

import (
	"errors"
	"strings"
	"testing"
)

const loginFixture = `
#include <stdint.h>
static uint32_t current;
FIXTURE_EXPORT uint32_t electrobunGetLoginItem(uint32_t *state) {
    *state = current;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetLoginItem(bool enabled, uint32_t *state) {
    if (!enabled) current = 0;
    else current++;
    if (current==5) return 2;
    if (current==6) return 0;
    *state = current;
    return current == 2 ? 2 : 0;
}
`

func TestLoginItemStateAndApproval(t *testing.T) {
	c := loadCoreFixture(t, false, loginFixture)
	if state, err := c.GetLoginItem(); state != LoginItemDisabled || err != nil {
		t.Fatalf("initial %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemEnabled || err != nil {
		t.Fatalf("enable %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemRequiresApproval || err != DesktopDenied {
		t.Fatalf("denial %d: %v", state, err)
	}
	if state, err := c.GetLoginItem(); state != LoginItemRequiresApproval || err != nil {
		t.Fatalf("approval %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemNotFound || err != nil {
		t.Fatalf("missing %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemNotFound || err != DesktopFailed {
		t.Fatalf("invalid state %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemNotFound || err != DesktopDenied {
		t.Fatalf("denied without state %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(true); state != LoginItemNotFound || err != DesktopFailed {
		t.Fatalf("missing state %d: %v", state, err)
	}
	if state, err := c.SetLoginItem(false); state != LoginItemDisabled || err != nil {
		t.Fatalf("disable %d: %v", state, err)
	}
}

func TestLifecycleUnavailable(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, get := c.GetLoginItem()
	_, set := c.SetLoginItem(true)
	called := false
	relaunch := c.Relaunch(nil, func() bool { called = true; return true })
	for _, err := range []error{get, set, relaunch} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("missing symbol: %v", err)
		}
	}
	if called {
		t.Fatal("asked approval for unavailable relaunch")
	}
}

func TestRelaunchApprovalAndPayload(t *testing.T) {
	const fixture = `
static int launches;
FIXTURE_EXPORT uint32_t electrobunRelaunchApproved(const uint8_t *json, uint32_t len) {
    launches++;
    if (launches == 1) {
        const char expected[] = "[\"\",\"--\",\"dup\",\"dup\",\"a b/雪\",\"&\"]";
        if (len == sizeof(expected)-1 && !memcmp(json, expected, len)) return 4;
    }
    if (launches == 2 && len == 2 && !memcmp(json, "[]", 2)) return 0;
    if (launches == 3 && len == 65536) return 0;
    return 5;
}
`
	c := loadCoreFixture(t, false, windowDisplayFixture+fixture)
	if err := c.Relaunch(nil, nil); err != DesktopCancelled {
		t.Fatalf("no policy: %v", err)
	}
	if err := c.Relaunch(nil, func() bool { return false }); err != DesktopCancelled {
		t.Fatalf("veto: %v", err)
	}
	approvals := 0
	approve := func() bool { approvals++; return true }
	for _, args := range [][]string{{"interior\x00NUL"}, {"\xff"}, make([]string, 4097), {strings.Repeat("x", 65533)}, {strings.Repeat("\n", 33000)}} {
		if err := c.Relaunch(args, approve); err != DesktopInvalidArgument {
			t.Fatalf("invalid arguments: %v", err)
		}
	}
	if approvals != 0 {
		t.Fatal("approval before validation")
	}
	// Keep a native subscription active to detect eager StopEventLoop calls.
	if err := c.SetDisplayChangeHandler(func() {}); err != DesktopUnavailable {
		t.Fatal(err)
	}
	wakes := 0
	if err := c.SetDisplayChangeHandler(func() { wakes++ }); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.SetDisplayChangeHandler(nil) })
	args := []string{"", "--", "dup", "dup", "a b/雪", "&"}
	if err := c.Relaunch(args, func() bool { args[0] = "mutated"; return approve() }); err != DesktopFailed {
		t.Fatalf("payload or attempt order: %v", err)
	}
	if err := c.SetWindowResizable(7, true); err != nil || wakes != 1 {
		t.Fatal("failure tore down running app")
	}
	if err := c.Relaunch(nil, approve); err != nil {
		t.Fatalf("nil must encode as []: %v", err)
	}
	if err := c.Relaunch([]string{strings.Repeat("x", 65532)}, approve); err != nil {
		t.Fatalf("64 KiB payload: %v", err)
	}
	if approvals != 3 {
		t.Fatalf("approval count %d", approvals)
	}
}
