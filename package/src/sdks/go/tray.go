//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
extern void electrobunGoTrayClick(uint32_t, char*);
static void eb_tray_click(uint32_t id, const char* message) {
	electrobunGoTrayClick(id, (char*)message);
}
static uint32_t eb_tray_click_handler(void* fn, uint32_t id, bool enabled) {
	return ((uint32_t (*)(uint32_t, void (*)(uint32_t,const char*)))fn)(id, enabled ? eb_tray_click : 0);
}
static uint32_t eb_tray_text(void* fn, uint32_t id, const char *value) {
	return ((uint32_t (*)(uint32_t,const char*))fn)(id,value);
}
static uint32_t eb_tray_trigger(void* fn, uint32_t id, uint32_t trigger) {
	return ((uint32_t (*)(uint32_t,uint32_t))fn)(id,trigger);
}
static uint32_t eb_tray_popup(void* fn, uint32_t id, uint32_t position, double x, double y) {
	return ((uint32_t (*)(uint32_t,uint32_t,double,double))fn)(id,position,x,y);
}
static uint32_t eb_tray_bounds(void* fn, uint32_t id, double* rect) {
	return ((uint32_t (*)(uint32_t,double*))fn)(id,rect);
}
static uint32_t eb_tray_popup_bounds(void* fn, uint32_t id, double width, double height, double gap, double* rect) {
	return ((uint32_t (*)(uint32_t,double,double,double,double*))fn)(id,width,height,gap,rect);
}
*/
import "C"

import (
	"encoding/json"
	"math"
	"unsafe"
)

type TrayButton uint32

const (
	TrayButtonUnknown TrayButton = iota
	TrayButtonLeft
	TrayButtonRight
	TrayButtonMiddle
)

type TrayClick struct {
	Button                    TrayButton
	Shift, Control, Alt, Meta bool
}

type TrayMenuTrigger uint32

const (
	TrayMenuDefault TrayMenuTrigger = iota
	TrayMenuLeft
	TrayMenuRight
	TrayMenuEither
	TrayMenuManual
)

type TrayMenuPosition uint32

const (
	TrayMenuAtTray TrayMenuPosition = iota
	TrayMenuAtCursor
	TrayMenuAtPoint
)

type TrayClickHandler func(trayID uint32, event TrayClick)

var trayClicks = make(map[uint32]TrayClickHandler)

func setTrayClickCallback(id uint32, handler TrayClickHandler) {
	callbackMu.Lock()
	if handler == nil {
		delete(trayClicks, id)
	} else {
		trayClicks[id] = handler
	}
	callbackMu.Unlock()
}

func (c *Core) detachTrayClicks() {
	callbackMu.Lock()
	previous := trayClicks
	if len(previous) == 0 {
		callbackMu.Unlock()
		return
	}
	trayClicks = make(map[uint32]TrayClickHandler)
	callbackMu.Unlock()
	for id := range previous {
		_ = c.SetTrayClickHandler(id, nil)
	}
}

//export electrobunGoTrayClick
func electrobunGoTrayClick(id C.uint32_t, raw *C.char) {
	callbackMu.RLock()
	handler := trayClicks[uint32(id)]
	callbackMu.RUnlock()
	if handler == nil || raw == nil {
		return
	}
	var wire struct {
		Button    *TrayButton `json:"button"`
		Modifiers *uint32     `json:"modifiers"`
	}
	if json.Unmarshal([]byte(C.GoString(raw)), &wire) != nil || wire.Button == nil || wire.Modifiers == nil {
		return
	}
	b, m := *wire.Button, *wire.Modifiers
	if b > TrayButtonMiddle {
		b = TrayButtonUnknown
	}
	handler(uint32(id), TrayClick{Button: b, Shift: m&1 != 0, Control: m&2 != 0, Alt: m&4 != 0, Meta: m&8 != 0})
}

// SetTrayClickHandler registers detailed clicks in addition to the legacy
// menu and action handler. Pass nil to detach. Serialize tray mutations on
// the owner loop and keep click callbacks short.
func (c *Core) SetTrayClickHandler(id uint32, handler TrayClickHandler) error {
	fn := c.symbol("electrobunSetTrayClickHandler")
	if fn == nil {
		return DesktopUnavailable
	}
	if err := desktopResult(C.eb_tray_click_handler(fn, C.uint32_t(id), cbool(handler != nil))); err != nil {
		return err
	}
	setTrayClickCallback(id, handler)
	return nil
}

// SetTrayMenuTrigger selects automatic menu activation. TrayMenuManual
// leaves activation to PopupTrayMenu.
func (c *Core) SetTrayMenuTrigger(id uint32, trigger TrayMenuTrigger) error {
	fn := c.symbol("electrobunSetTrayMenuTrigger")
	if fn == nil {
		return DesktopUnavailable
	}
	if trigger > TrayMenuManual {
		return DesktopInvalidArgument
	}
	return desktopResult(C.eb_tray_trigger(fn, C.uint32_t(id), C.uint32_t(trigger)))
}

func setTrayText(fn unsafe.Pointer, id uint32, value string) error {
	text := C.CString(value)
	defer C.free(unsafe.Pointer(text))
	return desktopResult(C.eb_tray_text(fn, C.uint32_t(id), text))
}

// SetTrayTooltip replaces the tooltip. An empty string clears it.
func (c *Core) SetTrayTooltip(id uint32, text string) error {
	fn := c.symbol("electrobunSetTrayTooltip")
	if fn == nil {
		return DesktopUnavailable
	}
	if len(text) > 4096 || !validLaunchText(text) {
		return DesktopInvalidArgument
	}
	return setTrayText(fn, id, text)
}

// UpdateTrayMenuJSON replaces a live menu. A rejected update leaves the
// previous menu intact. DesktopWouldBlock means retry after menu tracking.
func (c *Core) UpdateTrayMenuJSON(id uint32, menu string) error {
	fn := c.symbol("electrobunUpdateTrayMenu")
	if fn == nil {
		return DesktopUnavailable
	}
	if len(menu) > 1<<20 || !validLaunchText(menu) || !validTrayMenuJSON(menu) {
		return DesktopInvalidArgument
	}
	return setTrayText(fn, id, menu)
}

// PopupTrayMenu opens the cached menu. Only TrayMenuAtPoint uses x and y,
// in global top-left logical display coordinates including negative origins.
func (c *Core) PopupTrayMenu(id uint32, position TrayMenuPosition, x, y float64) error {
	fn := c.symbol("electrobunPopupTrayMenu")
	if fn == nil {
		return DesktopUnavailable
	}
	switch position {
	case TrayMenuAtTray, TrayMenuAtCursor:
		x, y = 0, 0
	case TrayMenuAtPoint:
		if !(math.Abs(x) <= math.MaxInt32 && math.Abs(y) <= math.MaxInt32) {
			return DesktopInvalidArgument
		}
	default:
		return DesktopInvalidArgument
	}
	return desktopResult(C.eb_tray_popup(fn, C.uint32_t(id), C.uint32_t(position), C.double(x), C.double(y)))
}

func trayRect(out [4]C.double, status C.uint32_t) (Rect, error) {
	if err := desktopResult(status); err != nil {
		return Rect{}, err
	}
	for _, n := range out {
		if math.IsNaN(float64(n)) || math.IsInf(float64(n), 0) {
			return Rect{}, DesktopFailed
		}
	}
	if out[2] <= 0 || out[3] <= 0 {
		return Rect{}, DesktopFailed
	}
	return NewRect(float64(out[0]), float64(out[1]), float64(out[2]), float64(out[3])), nil
}

// GetTrayBoundsLogical returns the visible icon's fresh bounds in global
// top-left logical display coordinates.
func (c *Core) GetTrayBoundsLogical(id uint32) (Rect, error) {
	fn := c.symbol("electrobunGetTrayBounds")
	if fn == nil {
		return Rect{}, DesktopUnavailable
	}
	var out [4]C.double
	status := C.eb_tray_bounds(fn, C.uint32_t(id), &out[0])
	return trayRect(out, status)
}

// GetTrayPopupBounds anchors a separate popup to the tray, clamped to the
// display's work area. All dimensions are logical units.
func (c *Core) GetTrayPopupBounds(id uint32, width, height, gap float64) (Rect, error) {
	fn := c.symbol("electrobunGetTrayPopupBounds")
	if fn == nil {
		return Rect{}, DesktopUnavailable
	}
	if !(width > 0 && height > 0 && gap >= 0) || math.IsInf(width, 0) || math.IsInf(height, 0) || math.IsInf(gap, 0) {
		return Rect{}, DesktopInvalidArgument
	}
	var out [4]C.double
	status := C.eb_tray_popup_bounds(fn, C.uint32_t(id), C.double(width), C.double(height), C.double(gap), &out[0])
	return trayRect(out, status)
}
