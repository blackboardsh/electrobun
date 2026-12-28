//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
extern void electrobunGoPowerEvent(uint32_t, uint32_t, uint32_t, uint32_t);
static uint32_t eb_set_power_handler(void* fn, bool enable) {
	return ((uint32_t (*)(void (*)(uint32_t, uint32_t, uint32_t, uint32_t)))fn)(enable ? electrobunGoPowerEvent : 0);
}
static uint32_t eb_acquire_inhibitor(void* fn, uint32_t kind, const char* reason, uint64_t* token) {
	return ((uint32_t (*)(uint32_t, const char*, uint64_t*))fn)(kind, reason, token);
}
static uint32_t eb_release_inhibitor(void* fn, uint64_t token) {
	return ((uint32_t (*)(uint64_t))fn)(token);
}
static uint32_t eb_release_inhibitors(void* fn) {
	return ((uint32_t (*)(void))fn)();
}
*/
import "C"

import "unsafe"

// PowerState describes system power and desktop session state. Nil means
// unknown. BatteryPercent is in the range 0..100 when present.
type PowerState struct {
	OnExternalPower   *bool
	BatteryPresent    *bool
	Charging          *bool
	BatteryPercent    *uint32
	SessionLocked     *bool
	SupportsSleepWake bool
}

type PowerEventKind uint32

const (
	PowerStateChanged PowerEventKind = iota
	PowerWillSleep
	PowerDidWake
)

type PowerEvent struct {
	Kind  PowerEventKind
	State PowerState
}

func decodePowerState(available, flags, percent C.uint32_t) (PowerState, error) {
	var state PowerState
	if available&1 != 0 {
		state.OnExternalPower = new(flags&1 != 0)
	}
	if available&2 != 0 {
		state.BatteryPresent = new(flags&2 != 0)
	}
	if available&4 != 0 {
		state.Charging = new(flags&4 != 0)
	}
	if available&8 != 0 {
		if percent > 100 {
			return PowerState{}, DesktopFailed
		}
		state.BatteryPercent = new(uint32(percent))
	}
	if available&16 != 0 {
		state.SessionLocked = new(flags&16 != 0)
	}
	state.SupportsSleepWake = available&32 != 0
	return state, nil
}

// GetPowerState takes a fresh snapshot without installing a listener.
func (c *Core) GetPowerState() (PowerState, error) {
	fn := c.symbol("electrobunGetPowerState")
	if fn == nil {
		return PowerState{}, DesktopUnavailable
	}
	out, err := getDesktopState(fn)
	if err != nil {
		return PowerState{}, err
	}
	return decodePowerState(out.available, out.flags, out.value)
}

var powerWake desktopWake[func(PowerEvent)]

//export electrobunGoPowerEvent
func electrobunGoPowerEvent(kind, available, flags, percent C.uint32_t) {
	handler := powerWake.get()
	if handler == nil || PowerEventKind(kind) > PowerDidWake {
		return
	}
	if state, err := decodePowerState(available, flags, percent); err == nil {
		handler(PowerEvent{Kind: PowerEventKind(kind), State: state})
	}
}

// SetPowerEventHandler installs one app-wide observer. Queue the payload
// without blocking the native UI thread. Register before GetPowerState as
// registration emits no initial event. Pass nil to detach.
func (c *Core) SetPowerEventHandler(handler func(PowerEvent)) error {
	fn := c.symbol("electrobunSetPowerEventHandler")
	if fn == nil {
		return DesktopUnavailable
	}
	return powerWake.set(handler, func(enable bool) error { return desktopResult(C.eb_set_power_handler(fn, cbool(enable))) })
}

type SleepInhibitorKind uint32

const (
	PreventIdleSleep                 SleepInhibitorKind = 1
	PreventIdleDisplayAndSystemSleep SleepInhibitorKind = 2
)

// SleepInhibitor holds a single app-owned idle sleep inhibition.
type SleepInhibitor struct {
	core  *Core
	token C.uint64_t
}

func (c *Core) hasSleepInhibitors() bool {
	return c.symbol("electrobunAcquireSleepInhibitor") != nil && c.symbol("electrobunReleaseSleepInhibitor") != nil && c.symbol("electrobunReleaseAllSleepInhibitors") != nil
}

// AcquireSleepInhibitor prevents idle sleep for an explicit reason. It
// cannot prevent user-requested sleep or lock. Defer Release on success.
func (c *Core) AcquireSleepInhibitor(kind SleepInhibitorKind, reason string) (*SleepInhibitor, error) {
	if !c.hasSleepInhibitors() {
		return nil, DesktopUnavailable
	}
	if (kind != PreventIdleSleep && kind != PreventIdleDisplayAndSystemSleep) || len(reason) == 0 || len(reason) > 255 || !validLaunchText(reason) {
		return nil, DesktopInvalidArgument
	}
	text := C.CString(reason)
	defer C.free(unsafe.Pointer(text))
	var token C.uint64_t
	if err := desktopResult(C.eb_acquire_inhibitor(c.symbol("electrobunAcquireSleepInhibitor"), C.uint32_t(kind), text, &token)); err != nil {
		return nil, err
	}
	if token == 0 {
		return nil, DesktopFailed
	}
	return &SleepInhibitor{core: c, token: token}, nil
}

// Release consumes this token, even if the OS reports an error. Repeated
// release returns DesktopInvalidHandle.
func (i *SleepInhibitor) Release() error {
	if i == nil || i.core == nil || i.token == 0 {
		return DesktopInvalidHandle
	}
	return desktopResult(C.eb_release_inhibitor(i.core.symbol("electrobunReleaseSleepInhibitor"), i.token))
}

// ReleaseAllSleepInhibitors releases all tokens owned by this application.
// Only the application owner should call this during teardown.
func (c *Core) ReleaseAllSleepInhibitors() error {
	if !c.hasSleepInhibitors() {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_release_inhibitors(c.symbol("electrobunReleaseAllSleepInhibitors")))
}

func (c *Core) shutdownPower() {
	_ = c.SetPowerEventHandler(nil)
	_ = c.ReleaseAllSleepInhibitors()
}
