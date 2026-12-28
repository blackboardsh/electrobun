//go:build cgo

package electrobun

/*
#include <stdint.h>
typedef struct { uint32_t status, available, flags, value; } eb_desktop_state;
static eb_desktop_state eb_get_desktop_state(void* fn) {
	eb_desktop_state out = {0};
	out.status = ((uint32_t (*)(uint32_t*, uint32_t*, uint32_t*))fn)(&out.available, &out.flags, &out.value);
	return out;
}
*/
import "C"

import (
	"sync"
	"unsafe"
)

// Appearance and power use the same three-word snapshot ABI.
func getDesktopState(fn unsafe.Pointer) (C.eb_desktop_state, error) {
	state := C.eb_get_desktop_state(fn)
	return state, desktopResult(state.status)
}

// Each native event source owns one permanent C trampoline. A replacement
// only changes the Go callback, preserving pending native events.
type desktopWake[F func() | func(uint32) | func(SystemAppearance) | func(PowerEvent)] struct {
	mu       sync.Mutex
	handler  F
	changing bool
}

func (w *desktopWake[F]) get() F {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.handler
}

func (w *desktopWake[F]) set(handler F, register func(bool) error) error {
	w.mu.Lock()
	if w.changing {
		w.mu.Unlock()
		return DesktopWouldBlock
	}
	enable := handler != nil
	if (w.handler != nil) == enable {
		w.handler = handler
		w.mu.Unlock()
		return nil
	}
	w.changing = true
	if enable {
		w.handler = handler
	}
	w.mu.Unlock()
	// Core may reenter Go or wait for an outstanding wake during detach.
	err := register(enable)
	w.mu.Lock()
	w.changing = false
	// Failed registration restores the empty slot. Failed detach keeps the
	// callback live unless Core explicitly reports it has shut down.
	if (enable && err != nil) || (!enable && err == nil) || err == DesktopClosed {
		w.handler = nil
	}
	w.mu.Unlock()
	return err
}
