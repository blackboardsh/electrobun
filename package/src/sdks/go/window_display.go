//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
extern void electrobunGoDisplayChanged(void);
static uint32_t eb_window_limits(void *fn, uint32_t id, double minW, double minH, double maxW, double maxH) {
	return ((uint32_t (*)(uint32_t, double, double, double, double))fn)(id, minW, minH, maxW, maxH);
}
static uint32_t eb_window_resizable(void *fn, uint32_t id, bool enabled) {
	return ((uint32_t (*)(uint32_t, bool))fn)(id, enabled);
}
static uint32_t eb_window_parent(void *fn, uint32_t child, uint32_t parent, bool modal) {
	return ((uint32_t (*)(uint32_t, uint32_t, bool))fn)(child, parent, modal);
}
static uint32_t eb_display_copy(void *fn, uint32_t primary, uint8_t *dst, uint32_t capacity, uint32_t *length) {
	return ((uint32_t (*)(uint32_t, uint8_t*, uint32_t, uint32_t*))fn)(primary, dst, capacity, length);
}
static uint32_t eb_best_display(void *fn, const double *displays, uint32_t count, const double *rect, uint32_t *index) {
	return ((uint32_t (*)(const double*, uint32_t, const double*, uint32_t*))fn)(displays, count, rect, index);
}
static uint32_t eb_convert_display(void *fn, const double *display, const double *rect, double *out) {
	return ((uint32_t (*)(const double*, const double*, double*))fn)(display, rect, out);
}
static uint32_t eb_set_display_handler(void *fn, bool enabled) {
	return ((uint32_t (*)(void (*)(void)))fn)(enabled ? electrobunGoDisplayChanged : 0);
}
*/
import "C"

import (
	"errors"
	"math"
	"sync"
)

// DesktopError preserves Core's status from window and display operations.
// Use errors.Is(err, errors.ErrUnsupported) for older Cores or unavailable features.
type DesktopError uint32

const (
	DesktopUnavailable     DesktopError = 1
	DesktopDenied          DesktopError = 2
	DesktopCancelled       DesktopError = 3
	DesktopFailed          DesktopError = 4
	DesktopInvalidArgument DesktopError = 5
	DesktopInvalidHandle   DesktopError = 6
	DesktopBufferTooSmall  DesktopError = 7
	DesktopWouldBlock      DesktopError = 8
	DesktopClosed          DesktopError = 9
)

func (e DesktopError) Error() string {
	names := [...]string{"unknown status", "unavailable", "denied", "cancelled", "failed", "invalid argument", "invalid handle", "buffer too small", "would block", "closed"}
	if e >= DesktopError(len(names)) {
		return "desktop: unknown status"
	}
	return "desktop: " + names[e]
}

func (e DesktopError) Is(target error) bool {
	return e == DesktopUnavailable && target == errors.ErrUnsupported
}

func desktopResult(status C.uint32_t) error {
	if status != 0 {
		return DesktopError(status)
	}
	return nil
}

// WindowContentLimits specifies content dimensions in logical units. Zero
// clears the corresponding limit. Decorations are excluded.
type WindowContentLimits struct {
	MinWidth, MinHeight, MaxWidth, MaxHeight float64
}

func (c *Core) SetWindowContentLimits(id uint32, limits WindowContentLimits) error {
	fn := c.symbol("electrobunSetWindowContentLimits")
	if fn == nil {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_window_limits(fn, C.uint32_t(id), C.double(limits.MinWidth), C.double(limits.MinHeight), C.double(limits.MaxWidth), C.double(limits.MaxHeight)))
}

func (c *Core) SetWindowResizable(id uint32, enabled bool) error {
	fn := c.symbol("electrobunSetWindowResizable")
	if fn == nil {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_window_resizable(fn, C.uint32_t(id), cbool(enabled)))
}

// SetWindowParent associates a child with a parent, optionally making it
// modal. Use parent 0 and modal false to detach. A conflicting modal returns
// DesktopWouldBlock. Core detaches the relationship when a window closes.
func (c *Core) SetWindowParent(child, parent uint32, modal bool) error {
	fn := c.symbol("electrobunSetWindowParent")
	if fn == nil {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_window_parent(fn, C.uint32_t(child), C.uint32_t(parent), cbool(modal)))
}

// Core releases the wrapper's snapshot with its paired allocator. Never free
// a legacy display string with Go's allocator or Core's freeCoreString.
func (c *Core) displayJSON(primary bool) ([]byte, error) {
	fn := c.symbol("electrobunCopyDisplayJSON")
	var selector C.uint32_t
	legacy := "getAllDisplays"
	if primary {
		selector = 1
		legacy = "getPrimaryDisplay"
	}
	if fn != nil {
		buf := make([]byte, 4096)
		for attempt := 0; ; attempt++ {
			var size C.uint32_t
			status := C.eb_display_copy(fn, selector, (*C.uint8_t)(&buf[0]), C.uint32_t(len(buf)), &size)
			if status == 0 {
				if size == 0 || size > C.uint32_t(len(buf)) {
					return nil, DesktopFailed
				}
				return buf[:size], nil
			}
			if DesktopError(status) == DesktopUnavailable {
				break
			}
			if DesktopError(status) != DesktopBufferTooSmall {
				return nil, DesktopError(status)
			}
			if size <= C.uint32_t(len(buf)) || size > 1<<20 {
				return nil, DesktopFailed
			}
			if attempt >= 3 {
				return nil, DesktopWouldBlock
			}
			buf = make([]byte, size)
		}
	}
	get := c.symbol(legacy)
	if get == nil {
		return nil, DesktopUnavailable
	}
	return legacyDisplayJSON(c, get)
}

func displayRecord(d Display) [6]C.double {
	var primary C.double
	if d.IsPrimary {
		primary = 1
	}
	return [6]C.double{C.double(d.Bounds.X), C.double(d.Bounds.Y), C.double(d.Bounds.Width), C.double(d.Bounds.Height), C.double(d.ScaleFactor), primary}
}

func rectRecord(r Rect) [4]C.double {
	return [4]C.double{C.double(r.X), C.double(r.Y), C.double(r.Width), C.double(r.Height)}
}

// BestDisplay returns the index in this snapshot with the most overlap
// or, for an offscreen rectangle, the closest display. Primary wins ties.
func (c *Core) BestDisplay(displays []Display, logical Rect) (int, error) {
	fn := c.symbol("electrobunBestDisplay")
	if fn == nil {
		return -1, DesktopUnavailable
	}
	if uint64(len(displays)) > math.MaxUint32 {
		return -1, DesktopInvalidArgument
	}
	records := make([][6]C.double, len(displays))
	for i, d := range displays {
		records[i] = displayRecord(d)
	}
	var first *C.double
	if len(records) > 0 {
		first = &records[0][0]
	}
	rect := rectRecord(logical)
	var index C.uint32_t
	if err := desktopResult(C.eb_best_display(fn, first, C.uint32_t(len(records)), &rect[0], &index)); err != nil {
		return -1, err
	}
	if index >= C.uint32_t(len(records)) {
		return -1, DesktopFailed
	}
	return int(index), nil
}

// LogicalToPhysical maps global logical bounds to backing pixels relative
// to this display's top-left, preserving fractional coordinates.
func (c *Core) LogicalToPhysical(display Display, logical Rect) (Rect, error) {
	return c.convertDisplay("electrobunLogicalToPhysical", display, logical)
}

// PhysicalToLogical maps display-local backing pixels to global logical bounds.
func (c *Core) PhysicalToLogical(display Display, pixels Rect) (Rect, error) {
	return c.convertDisplay("electrobunPhysicalToLogical", display, pixels)
}

func (c *Core) convertDisplay(name string, display Display, input Rect) (Rect, error) {
	fn := c.symbol(name)
	if fn == nil {
		return Rect{}, DesktopUnavailable
	}
	d, rect := displayRecord(display), rectRecord(input)
	var out [4]C.double
	if err := desktopResult(C.eb_convert_display(fn, &d[0], &rect[0], &out[0])); err != nil {
		return Rect{}, err
	}
	return NewRect(float64(out[0]), float64(out[1]), float64(out[2]), float64(out[3])), nil
}

var displayWake struct {
	sync.Mutex
	handler  func()
	changing bool
}

//export electrobunGoDisplayChanged
func electrobunGoDisplayChanged() {
	displayWake.Lock()
	handler := displayWake.handler
	displayWake.Unlock()
	if handler != nil {
		handler()
	}
}

// SetDisplayChangeHandler installs one app-wide UI-thread wake callback.
// Schedule a fresh snapshot instead of blocking. Register before taking the
// initial snapshot. Pass nil to detach. A running callback may finish.
func (c *Core) SetDisplayChangeHandler(handler func()) error {
	fn := c.symbol("electrobunSetDisplayChangeHandler")
	if fn == nil {
		return DesktopUnavailable
	}
	displayWake.Lock()
	if displayWake.changing {
		displayWake.Unlock()
		return DesktopWouldBlock
	}
	// A replacement reuses the same native trampoline.
	attached := displayWake.handler != nil
	enable := handler != nil
	if attached == enable {
		displayWake.handler = handler
		displayWake.Unlock()
		return nil
	}
	displayWake.changing = true
	if enable {
		displayWake.handler = handler
	}
	displayWake.Unlock()
	status := C.eb_set_display_handler(fn, cbool(enable))
	displayWake.Lock()
	displayWake.changing = false
	// Failed registration restores an empty slot. Failed detach keeps the
	// old callback live unless Core explicitly reports it has shut down.
	if (!enable && status == 0) || (enable && status != 0) || DesktopError(status) == DesktopClosed {
		displayWake.handler = nil
	}
	displayWake.Unlock()
	return desktopResult(status)
}
