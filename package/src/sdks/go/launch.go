//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
extern void electrobunGoLaunchWake(void);
static uint32_t eb_launch_set(void* fn, bool enabled) {
	return ((uint32_t (*)(void (*)(void)))fn)(enabled ? electrobunGoLaunchWake : 0);
}
typedef struct { uint32_t status, length; } eb_launch_result;
static eb_launch_result eb_launch_read(void* fn, uint8_t* dst, uint32_t capacity) {
	eb_launch_result result = {0};
	result.status = ((uint32_t (*)(uint8_t*, uint32_t, uint32_t*))fn)(dst, capacity, &result.length);
	return result;
}
static uint32_t eb_launch_release(void* fn) {
	return ((uint32_t (*)(void))fn)();
}
static uint32_t eb_launch_claim(void* fn, const uint8_t* data, uint32_t len, uint32_t* primary) {
	return ((uint32_t (*)(const uint8_t*, uint32_t, uint32_t*))fn)(data, len, primary);
}
*/
import "C"

import (
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"unicode/utf8"
)

// LaunchError preserves the numeric Core status and never includes launch data.
type LaunchError uint32

const (
	LaunchUnavailable     LaunchError = 1
	LaunchDenied          LaunchError = 2
	LaunchCancelled       LaunchError = 3
	LaunchFailed          LaunchError = 4
	LaunchInvalidArgument LaunchError = 5
	LaunchInvalidHandle   LaunchError = 6
	LaunchBufferTooSmall  LaunchError = 7
	LaunchWouldBlock      LaunchError = 8
	LaunchClosed          LaunchError = 9
)

func (e LaunchError) Error() string {
	names := [...]string{"unknown status", "unavailable", "denied", "cancelled", "failed", "invalid argument", "invalid handle", "buffer too small", "would block", "closed"}
	if e >= LaunchError(len(names)) {
		return "launch: unknown status"
	}
	return "launch: " + names[e]
}

func (e LaunchError) Is(target error) bool {
	return e == LaunchUnavailable && target == errors.ErrUnsupported
}

// InstanceOptions identifies the application and optional profile. Argv is the
// application tail, including any "--" but no executable or launcher script.
// Supply an absolute CWD, or omit it to forward the original launcher working directory.
type InstanceOptions struct {
	Identifier string   `json:"identifier"`
	Channel    string   `json:"channel"`
	Profile    string   `json:"profile,omitempty"`
	Argv       []string `json:"argv"`
	CWD        string   `json:"cwd,omitempty"`
}

func validLaunchText(s string) bool {
	return utf8.ValidString(s) && !strings.ContainsRune(s, 0)
}

// ClaimInstance opts into single-instance delivery. Only inspect primary
// when err is nil. False means the existing instance accepted the launch.
// The caller decides whether to exit. No claim is made by default.
// Claim before opening windows, outside the launch wake handler.
func (c *Core) ClaimInstance(options InstanceOptions) (primary bool, err error) {
	fn := c.symbol("electrobunClaimInstance")
	if fn == nil || c.symbol("electrobunReleaseInstance") == nil {
		return false, LaunchUnavailable
	}
	if options.Identifier == "" || len(options.Argv) > 4096 {
		return false, LaunchInvalidArgument
	}
	for _, value := range []string{options.Identifier, options.Channel, options.Profile} {
		if len(value) > 4096 || !validLaunchText(value) {
			return false, LaunchInvalidArgument
		}
	}
	remaining := (256 << 10) - len(options.CWD)
	if remaining < 0 || !validLaunchText(options.CWD) {
		return false, LaunchInvalidArgument
	}
	for _, arg := range options.Argv {
		if len(arg) > remaining || !validLaunchText(arg) {
			return false, LaunchInvalidArgument
		}
		remaining -= len(arg)
	}
	if options.Argv == nil {
		options.Argv = []string{}
	}
	payload, err := json.Marshal(options)
	if err != nil || len(payload) > 1<<20 {
		return false, LaunchInvalidArgument
	}
	var result C.uint32_t
	status := C.eb_launch_claim(fn, (*C.uint8_t)(&payload[0]), C.uint32_t(len(payload)), &result)
	if status != 0 {
		return false, LaunchError(status)
	}
	if result > 1 {
		return false, LaunchFailed
	}
	return result == 1, nil
}

// ReleaseInstance stops the primary listener and joins its worker. Call
// outside the wake handler. Core also releases it on approved shutdown.
func (c *Core) ReleaseInstance() error {
	fn := c.symbol("electrobunReleaseInstance")
	if fn == nil {
		return LaunchUnavailable
	}
	if status := C.eb_launch_release(fn); status != 0 {
		return LaunchError(status)
	}
	return nil
}

// LaunchEvent preserves encoded URLs and argument order. Kind is "url",
// "file" or "second-instance". Launch data can contain private information.
type LaunchEvent struct {
	Kind string   `json:"kind"`
	URL  string   `json:"url"`
	Argv []string `json:"argv"`
	CWD  string   `json:"cwd"`
}

// Core has one process-wide wake slot. A synchronous wake during installation
// must reach the new handler, without holding any locks across user code.
var launchWake struct {
	sync.Mutex
	handler          func()
	setting, pending bool
}

//export electrobunGoLaunchWake
func electrobunGoLaunchWake() {
	launchWake.Lock()
	if launchWake.setting {
		launchWake.pending = true
		launchWake.Unlock()
		return
	}
	handler := launchWake.handler
	launchWake.Unlock()
	if handler != nil {
		handler()
	}
}

func (c *Core) detachLaunchWake() {
	launchWake.Lock()
	attached := launchWake.handler != nil
	launchWake.Unlock()
	if attached {
		_ = c.SetLaunchWakeHandler(nil)
	}
}

// SetLaunchWakeHandler installs the app-wide launch queue in place of legacy
// URL delivery. The callback can run during registration or on a producer
// thread. Only schedule a drain on the application loop. Never wait for
// the loop or stop the launcher from the callback. Pass nil to detach.
//
// A wake covers every pending event. Use one reader and call ReadLaunchEvent
// until LaunchWouldBlock, including events arriving during the drain.
func (c *Core) SetLaunchWakeHandler(handler func()) error {
	fn := c.symbol("electrobunSetLaunchWakeHandler")
	read := c.symbol("electrobunReadLaunchEvent")
	if fn == nil || read == nil {
		return LaunchUnavailable
	}
	launchWake.Lock()
	if launchWake.setting {
		launchWake.Unlock()
		return LaunchWouldBlock
	}
	replacing := launchWake.handler != nil && handler != nil
	launchWake.setting = true
	launchWake.Unlock()
	status := C.eb_launch_set(fn, cbool(handler != nil))
	// All Go handlers share one native trampoline. A replacement might
	// inherit a signalled queue without getting another native wake.
	signal := status == 0 && replacing && LaunchError(C.eb_launch_read(read, nil, 0).status) == LaunchBufferTooSmall
	launchWake.Lock()
	if status == 0 {
		launchWake.handler = handler
	} else if LaunchError(status) == LaunchClosed {
		launchWake.handler = nil
	}
	wake := launchWake.handler
	signal = signal || launchWake.pending
	launchWake.pending = false
	launchWake.setting = false
	launchWake.Unlock()
	if signal && wake != nil {
		wake()
	}
	if status != 0 {
		return LaunchError(status)
	}
	return nil
}

// ReadLaunchEvent copies and consumes one queued launch. An empty queue
// returns LaunchWouldBlock. Register the wake handler before reading.
func (c *Core) ReadLaunchEvent() (LaunchEvent, error) {
	fn := c.symbol("electrobunReadLaunchEvent")
	if fn == nil {
		return LaunchEvent{}, LaunchUnavailable
	}
	probe := C.eb_launch_read(fn, nil, 0)
	if LaunchError(probe.status) != LaunchBufferTooSmall {
		if probe.status == 0 {
			return LaunchEvent{}, LaunchFailed
		}
		return LaunchEvent{}, LaunchError(probe.status)
	}
	if probe.length == 0 || probe.length > 1<<20 {
		return LaunchEvent{}, LaunchFailed
	}
	data := make([]byte, probe.length)
	result := C.eb_launch_read(fn, (*C.uint8_t)(&data[0]), probe.length)
	if result.status != 0 {
		return LaunchEvent{}, LaunchError(result.status)
	}
	if result.length == 0 || result.length > probe.length {
		return LaunchEvent{}, LaunchFailed
	}
	var event LaunchEvent
	if !utf8.Valid(data[:result.length]) || json.Unmarshal(data[:result.length], &event) != nil || event.Kind == "" {
		return LaunchEvent{}, LaunchFailed
	}
	return event, nil
}
