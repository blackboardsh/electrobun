//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
static uint32_t eb_login_item_get(void *fn, uint32_t *state) {
	return ((uint32_t (*)(uint32_t*))fn)(state);
}
static uint32_t eb_login_item_set(void *fn, bool enabled, uint32_t *state) {
	return ((uint32_t (*)(bool, uint32_t*))fn)(enabled, state);
}
static uint32_t eb_relaunch_approved(void *fn, const uint8_t *json, uint32_t len) {
	return ((uint32_t (*)(const uint8_t*, uint32_t))fn)(json, len);
}
*/
import "C"

import (
	"bytes"
	"encoding/json"
)

// LoginItemState reports the OS registration for this installed application.
type LoginItemState uint32

const (
	LoginItemDisabled LoginItemState = iota
	LoginItemEnabled
	LoginItemRequiresApproval
	LoginItemNotFound
)

func loginResult(state C.uint32_t, status C.uint32_t) (LoginItemState, error) {
	if status != 0 {
		if DesktopError(status) == DesktopDenied && LoginItemState(state) == LoginItemRequiresApproval {
			return LoginItemRequiresApproval, DesktopDenied
		}
		return LoginItemNotFound, DesktopError(status)
	}
	if LoginItemState(state) > LoginItemNotFound {
		return LoginItemNotFound, DesktopFailed
	}
	return LoginItemState(state), nil
}

// GetLoginItem queries launch at login without changing the registration.
func (c *Core) GetLoginItem() (LoginItemState, error) {
	fn := c.symbol("electrobunGetLoginItem")
	if fn == nil {
		return LoginItemNotFound, DesktopUnavailable
	}
	state := ^C.uint32_t(0)
	status := C.eb_login_item_get(fn, &state)
	return loginResult(state, status)
}

// SetLoginItem changes launch at login. LoginItemRequiresApproval can be
// returned together with DesktopDenied when the user must approve in Settings.
func (c *Core) SetLoginItem(enabled bool) (LoginItemState, error) {
	fn := c.symbol("electrobunSetLoginItem")
	if fn == nil {
		return LoginItemNotFound, DesktopUnavailable
	}
	state := ^C.uint32_t(0)
	status := C.eb_login_item_set(fn, cbool(enabled), &state)
	return loginResult(state, status)
}

// Relaunch restarts the current app with an argument array, without a shell.
// Pass the same approval policy used by SetQuitRequestedHandler, without its
// call to StopEventLoop. A nil or vetoing policy cancels the request. Core
// handles shutdown on success. On error the event loop remains intact.
func (c *Core) Relaunch(args []string, approve func() bool) error {
	fn := c.symbol("electrobunRelaunchApproved")
	if fn == nil {
		return DesktopUnavailable
	}
	if approve == nil {
		return DesktopCancelled
	}
	if len(args) > 4096 {
		return DesktopInvalidArgument
	}
	const limit = 64 << 10
	remaining := limit
	for _, arg := range args {
		if len(arg) > remaining || !validLaunchText(arg) {
			return DesktopInvalidArgument
		}
		remaining -= len(arg)
	}
	if args == nil {
		args = []string{}
	}
	// Freeze the validated payload before invoking app code. Count encoded
	// bytes, including any string escapes but excluding Encoder's newline.
	var buf bytes.Buffer
	encoder := json.NewEncoder(&buf)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(args); err != nil || buf.Len()-1 > limit {
		return DesktopInvalidArgument
	}
	payload := buf.Bytes()[:buf.Len()-1]
	if !approve() {
		return DesktopCancelled
	}
	return desktopResult(C.eb_relaunch_approved(fn, (*C.uint8_t)(&payload[0]), C.uint32_t(len(payload))))
}
