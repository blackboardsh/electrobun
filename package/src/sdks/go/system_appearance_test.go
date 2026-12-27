//go:build cgo

package electrobun

import (
	"errors"
	"testing"
)

const appearanceFixture = `
#include <stdint.h>
static void (*listener)(uint32_t,uint32_t,uint32_t);
static bool fail = true;
FIXTURE_EXPORT uint32_t electrobunGetSystemAppearance(uint32_t* available, uint32_t* flags, uint32_t* accent) {
	if (!available || !flags || !accent) return 5;
	*available = 15;
	*flags = 5;
	*accent = 0xF1240580u;
	return fail ? 4 : 0;
}
FIXTURE_EXPORT uint32_t electrobunSetSystemAppearanceChangeHandler(void (*fn)(uint32_t,uint32_t,uint32_t)) {
	if (fail) return 1;
	listener = fn;
	return 0;
}
// Drive the producer through a separate optional Core call.
FIXTURE_EXPORT uint32_t electrobunSetWindowResizable(uint32_t sample, bool enabled) {
	fail = !enabled;
	if (listener && sample == 1) listener(9,8,0);
	if (listener && sample == 2) listener(2,0,0);
	return 0;
}
`

func TestSystemAppearance(t *testing.T) {
	c := loadCoreFixture(t, false, appearanceFixture)
	emit := func(sample uint32, enabled bool) {
		t.Helper()
		if err := c.SetWindowResizable(sample, enabled); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { emit(3, true); _ = c.SetSystemAppearanceChangeHandler(nil) })
	var seen []SystemAppearance
	handler := func(a SystemAppearance) { seen = append(seen, a) }
	if a, err := c.GetSystemAppearance(); err != DesktopFailed || a != (SystemAppearance{}) {
		t.Fatalf("discard failed snapshot: %+v %v", a, err)
	}
	if err := c.SetSystemAppearanceChangeHandler(handler); err != DesktopUnavailable {
		t.Fatalf("failed install: %v", err)
	}
	emit(3, true)
	if err := c.SetSystemAppearanceChangeHandler(handler); err != nil {
		t.Fatal(err)
	}
	a, err := c.GetSystemAppearance()
	if err != nil || a.Dark == nil || !*a.Dark || a.AccentRGBA == nil || *a.AccentRGBA != 0xf1240580 ||
		a.HighContrast == nil || !*a.HighContrast || a.ReducedMotion == nil || *a.ReducedMotion || len(seen) != 0 {
		t.Fatalf("snapshot %+v err %v callbacks %d", a, err, len(seen))
	}
	emit(1, false)
	if len(seen) != 1 {
		t.Fatalf("callbacks: %d", len(seen))
	}
	light := seen[0]
	if light.Dark == nil || *light.Dark || light.HighContrast != nil || light.AccentRGBA != nil || light.ReducedMotion == nil || !*light.ReducedMotion {
		t.Fatalf("partial snapshot: %+v", light)
	}
	if err := c.SetSystemAppearanceChangeHandler(nil); err != DesktopUnavailable {
		t.Fatalf("failed detach: %v", err)
	}
	emit(2, true)
	if len(seen) != 2 || seen[1].AccentRGBA == nil || *seen[1].AccentRGBA != 0 || seen[1].Dark != nil || seen[1].ReducedMotion != nil {
		t.Fatalf("known transparent accent after failed detach: %+v", seen)
	}
	var detachErr error
	if err := c.SetSystemAppearanceChangeHandler(func(a SystemAppearance) {
		handler(a)
		detachErr = c.SetSystemAppearanceChangeHandler(nil)
	}); err != nil {
		t.Fatal(err)
	}
	emit(1, true)
	emit(2, true)
	if detachErr != nil || len(seen) != 3 {
		t.Fatalf("reentrant detach: %v %d", detachErr, len(seen))
	}
	if err := c.SetSystemAppearanceChangeHandler(handler); err != nil {
		t.Fatal(err)
	}
	if err := c.StopEventLoop(); err != nil {
		t.Fatal(err)
	}
	emit(1, true)
	if len(seen) != 3 {
		t.Fatal("callback after teardown")
	}
}

func TestSystemAppearanceUnavailable(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	if a, err := c.GetSystemAppearance(); !errors.Is(err, errors.ErrUnsupported) || a != (SystemAppearance{}) {
		t.Fatalf("older Core: %+v %v", a, err)
	}
	if err := c.SetSystemAppearanceChangeHandler(func(SystemAppearance) {}); !errors.Is(err, errors.ErrUnsupported) {
		t.Fatalf("older Core observer: %v", err)
	}
}
