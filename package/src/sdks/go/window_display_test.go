//go:build cgo

package electrobun

import (
	"errors"
	"testing"
)

// Use the real dynamic loader. Wrong field order, primary flags or status
// conversion will fail the fixture even when the call itself succeeds.
const windowDisplayFixture = `
#include <stdint.h>
#include <string.h>
static void (*wake)(void);
static uint32_t attempts;
FIXTURE_EXPORT uint32_t electrobunSetDisplayChangeHandler(void (*fn)(void)) {
    if (!attempts++) return 1;
    wake = fn;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetWindowContentLimits(uint32_t id, double a, double b, double c, double d) {
    if (id != 7) return 6;
    if (a == 10.25 && b == 11 && c == 100 && d == 0) return 0;
    return !a && !b && !c && !d ? 0 : 5;
}
FIXTURE_EXPORT uint32_t electrobunSetWindowResizable(uint32_t id, bool enable) {
    if (id != 7) return 6;
    if (enable != (wake != NULL)) return 4;
    if (wake) wake();
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetWindowParent(uint32_t child, uint32_t parent, bool modal) {
    if (child == 7 && parent == 3 && modal) return 0;
    if (child == 7 && parent == 0 && !modal) return 0;
    return parent == 8 ? 8 : 5;
}
FIXTURE_EXPORT uint32_t electrobunCopyDisplayJSON(uint32_t primary, uint8_t *dst, uint32_t cap, uint32_t *len) {
    if (primary > 1) return 5;
    if (!primary && cap == 4096) { *len = 4800; return 7; }
    if (!primary && cap == 4800) { *len = 5600; return 7; }
    if (cap != (primary ? 4096 : 5600)) return 4;
    const char *json = primary ? "{\"id\":99,\"scaleFactor\":1.5,\"isPrimary\":true}" :
        "[{\"id\":98},{\"id\":99,\"bounds\":{\"x\":-12.5}}]";
    *len = (uint32_t)strlen(json);
    memset(dst, '#', cap);
    memcpy(dst, json, *len);
    return 0;
}
static bool monitor(const double *d) {
    return d[0]==-50 && d[1]==100 && d[2]==400 && d[3]==500 && d[4]==1.5 && d[5]==1;
}
FIXTURE_EXPORT uint32_t electrobunBestDisplay(const double *d,uint32_t count,const double *rect,uint32_t *index) {
    if (!count && !d) return 1;
    if (count != 2 || d[5] != 0 || !monitor(d+6)) return 5;
    if (rect[0]==123) { *index = count; return 0; }
    if (rect[0]!=-49 || rect[1]!=102 || rect[2]!=30 || rect[3]!=40) return 5;
    *index=1; return 0;
}
FIXTURE_EXPORT uint32_t electrobunLogicalToPhysical(const double *d,const double *r,double *p) {
    if (!monitor(d)) return 5;
    for (int i=0;i<4;i++) p[i]=(r[i]-(i<2?d[i]:0))*d[4];
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunPhysicalToLogical(const double *d,const double *p,double *r) {
    if (!monitor(d)) return 5;
    for (int i=0;i<4;i++) r[i]=p[i]/d[4]+(i<2?d[i]:0);
    return 0;
}
`

func TestWindowConstraintsAndDisplayChanges(t *testing.T) {
	c := loadCoreFixture(t, false, windowDisplayFixture)
	t.Cleanup(func() { _ = c.SetDisplayChangeHandler(nil) })
	if err := c.SetWindowContentLimits(7, WindowContentLimits{MinWidth: 10.25, MinHeight: 11, MaxWidth: 100}); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowContentLimits(7, WindowContentLimits{}); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowContentLimits(9, WindowContentLimits{}); err != DesktopInvalidHandle {
		t.Fatalf("closed window: %v", err)
	}
	if err := c.SetWindowParent(7, 3, true); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowParent(7, 8, true); err != DesktopWouldBlock {
		t.Fatalf("modal conflict: %v", err)
	}
	if err := c.SetWindowParent(7, 0, true); err != DesktopInvalidArgument {
		t.Fatalf("modal detach: %v", err)
	}
	if err := c.SetWindowParent(7, 0, false); err != nil {
		t.Fatal(err)
	}

	var calls int
	if err := c.SetDisplayChangeHandler(func() { calls++ }); !errors.Is(err, errors.ErrUnsupported) {
		t.Fatalf("native unavailable: %v", err)
	}
	if err := c.SetWindowResizable(7, false); err != nil {
		t.Fatal(err)
	}
	if err := c.SetDisplayChangeHandler(func() { calls++ }); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(7, true); err != nil || calls != 1 {
		t.Fatalf("initial handler %d: %v", calls, err)
	}
	var detachErr error
	if err := c.SetDisplayChangeHandler(func() { calls += 10; detachErr = c.SetDisplayChangeHandler(nil) }); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(7, true); err != nil || detachErr != nil || calls != 11 {
		t.Fatalf("reentrant detach %d: %v / %v", calls, err, detachErr)
	}
	if err := c.SetWindowResizable(7, false); err != nil {
		t.Fatal(err)
	}
	if err := c.SetDisplayChangeHandler(func() { calls++ }); err != nil {
		t.Fatal(err)
	}
	if err := c.StopEventLoop(); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(7, false); err != nil || calls != 11 {
		t.Fatalf("teardown %d: %v", calls, err)
	}
}

func TestDisplaySnapshotsAndGeometry(t *testing.T) {
	c := loadCoreFixture(t, false, windowDisplayFixture)
	primary, err := c.GetPrimaryDisplay()
	if err != nil || primary.ID != 99 || primary.ScaleFactor != 1.5 || !primary.IsPrimary {
		t.Fatalf("primary: %+v %v", primary, err)
	}
	all, err := c.GetAllDisplays()
	if err != nil || len(all) != 2 || all[1].Bounds.X != -12.5 {
		t.Fatalf("snapshot: %+v %v", all, err)
	}
	all[1] = primary
	all[1].Bounds = NewRect(-50, 100, 400, 500)
	logical := NewRect(-49, 102, 30, 40)
	idx, err := c.BestDisplay(all, logical)
	if err != nil || idx != 1 {
		t.Fatalf("index: %d %v", idx, err)
	}
	if _, err := c.BestDisplay(nil, logical); err != DesktopUnavailable {
		t.Fatalf("empty: %v", err)
	}
	if _, err := c.BestDisplay(all, NewRect(123, 0, 1, 1)); err != DesktopFailed {
		t.Fatalf("bad index: %v", err)
	}
	pixels, err := c.LogicalToPhysical(all[idx], logical)
	if err != nil || pixels != NewRect(1.5, 3, 45, 60) {
		t.Fatalf("pixels: %+v %v", pixels, err)
	}
	if roundTrip, err := c.PhysicalToLogical(all[idx], pixels); err != nil || roundTrip != logical {
		t.Fatalf("round trip: %+v %v", roundTrip, err)
	}
	if _, err := c.LogicalToPhysical(Display{}, logical); err != DesktopInvalidArgument {
		t.Fatalf("bad record: %v", err)
	}
}

const legacyDisplayFixture = `
#include <stdint.h>
FIXTURE_EXPORT const char *getPrimaryDisplay(void) { return "{\"id\":7}"; }
FIXTURE_EXPORT const char *getAllDisplays(void) { return "[{\"id\":8}]"; }
`

func TestDisplayLegacyAndUnavailable(t *testing.T) {
	for _, extra := range []string{"", `
FIXTURE_EXPORT uint32_t electrobunCopyDisplayJSON(uint32_t p,uint8_t *dst,uint32_t cap,uint32_t *len) { return 1; }
`} {
		c := loadCoreFixture(t, false, legacyDisplayFixture+extra, "getPrimaryDisplay", "getAllDisplays")
		if d, err := c.GetPrimaryDisplay(); err != nil || d.ID != 7 {
			t.Fatalf("legacy primary: %+v %v", d, err)
		}
		if all, err := c.GetAllDisplays(); err != nil || len(all) != 1 || all[0].ID != 8 {
			t.Fatalf("legacy list: %+v %v", all, err)
		}
		_, best := c.BestDisplay(nil, Rect{})
		_, to := c.LogicalToPhysical(Display{}, Rect{})
		_, from := c.PhysicalToLogical(Display{}, Rect{})
		for _, err := range []error{best, to, from, c.SetWindowContentLimits(0, WindowContentLimits{}), c.SetWindowResizable(0, true), c.SetWindowParent(0, 0, false), c.SetDisplayChangeHandler(func() {})} {
			if !errors.Is(err, errors.ErrUnsupported) {
				t.Fatalf("missing symbol: %v", err)
			}
		}
	}
}

func TestDisplaySnapshotFailureBounds(t *testing.T) {
	const invalid = `
static uint32_t n;
FIXTURE_EXPORT uint32_t electrobunCopyDisplayJSON(uint32_t p,uint8_t *dst,uint32_t cap,uint32_t *len) {
    *len=cap+1;
    if (!p) return 7;
    switch(n++) {
        case 0: return 0;
        case 1: *len=1<<21; return 7;
        case 2: *len=cap; return 7;
        default:return 2;
    }
}
`
	c := loadCoreFixture(t, false, legacyDisplayFixture+invalid, "getPrimaryDisplay", "getAllDisplays")
	for _, want := range []DesktopError{DesktopFailed, DesktopFailed, DesktopFailed, DesktopDenied} {
		if _, err := c.GetPrimaryDisplay(); err != want {
			t.Fatalf("want %v got %v", want, err)
		}
	}
	if _, err := c.GetAllDisplays(); err != DesktopWouldBlock {
		t.Fatalf("unbounded growth: %v", err)
	}
}
