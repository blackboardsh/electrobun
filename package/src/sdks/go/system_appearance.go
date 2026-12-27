//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
extern void electrobunGoSystemAppearanceChanged(uint32_t available, uint32_t flags, uint32_t accent);
typedef struct { uint32_t status, available, flags, accent; } eb_appearance;
static eb_appearance eb_get_appearance(void* fn) {
	eb_appearance out = {0};
	out.status = ((uint32_t (*)(uint32_t*, uint32_t*, uint32_t*))fn)(&out.available, &out.flags, &out.accent);
	return out;
}
static uint32_t eb_set_appearance_handler(void* fn, bool enable) {
	return ((uint32_t (*)(void (*)(uint32_t, uint32_t, uint32_t)))fn)(enable ? electrobunGoSystemAppearanceChanged : 0);
}
*/
import "C"

// SystemAppearance describes OS preferences independent of the app theme.
// A nil field is unavailable. Dark is false for a known light preference.
// AccentRGBA is straight-alpha sRGB packed as 0xRRGGBBAA.
type SystemAppearance struct {
	Dark          *bool
	AccentRGBA    *uint32
	HighContrast  *bool
	ReducedMotion *bool
}

func decodeSystemAppearance(available, flags, accent C.uint32_t) SystemAppearance {
	const (
		schemeBit = 1 << iota
		accentBit
		contrastBit
		motionBit
	)
	var out SystemAppearance
	if available&schemeBit != 0 {
		out.Dark = new(flags&schemeBit != 0)
	}
	if available&accentBit != 0 {
		out.AccentRGBA = new(uint32(accent))
	}
	if available&contrastBit != 0 {
		out.HighContrast = new(flags&contrastBit != 0)
	}
	if available&motionBit != 0 {
		out.ReducedMotion = new(flags&motionBit != 0)
	}
	return out
}

// GetSystemAppearance returns the current preferences. Use errors.Is with
// errors.ErrUnsupported if Core or the system provides no source.
func (c *Core) GetSystemAppearance() (SystemAppearance, error) {
	fn := c.symbol("electrobunGetSystemAppearance")
	if fn == nil {
		return SystemAppearance{}, DesktopUnavailable
	}
	out := C.eb_get_appearance(fn)
	if err := desktopResult(out.status); err != nil {
		return SystemAppearance{}, err
	}
	return decodeSystemAppearance(out.available, out.flags, out.accent), nil
}

var systemAppearanceWake desktopWake[func(SystemAppearance)]

//export electrobunGoSystemAppearanceChanged
func electrobunGoSystemAppearanceChanged(available, flags, accent C.uint32_t) {
	if handler := systemAppearanceWake.get(); handler != nil {
		handler(decodeSystemAppearance(available, flags, accent))
	}
}

// SetSystemAppearanceChangeHandler registers one app-wide handler for changes.
// Register before GetSystemAppearance, since registration emits no initial
// snapshot. Queue the payload without blocking the native UI thread. Pass nil
// to detach.
func (c *Core) SetSystemAppearanceChangeHandler(handler func(SystemAppearance)) error {
	fn := c.symbol("electrobunSetSystemAppearanceChangeHandler")
	if fn == nil {
		return DesktopUnavailable
	}
	return systemAppearanceWake.set(handler, func(enable bool) error {
		return desktopResult(C.eb_set_appearance_handler(fn, cbool(enable)))
	})
}
