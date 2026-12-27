//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdbool.h>
extern void electrobunGoWebviewLifecycleWake(uint32_t id);
static uint32_t eb_set_webview_wake(void* fn, bool enabled) {
	return ((uint32_t (*)(void (*)(uint32_t)))fn)(enabled ? electrobunGoWebviewLifecycleWake : 0);
}
static uint32_t eb_read_webview_event(void* fn, uint32_t id, uint8_t* dst, uint32_t cap, uint32_t* len) {
	return ((uint32_t (*)(uint32_t, uint8_t*, uint32_t, uint32_t*))fn)(id, dst, cap, len);
}
*/
import "C"

import (
	"encoding/json"
	"sync"
	"unicode/utf8"
	"unsafe"
)

type WebviewPhase string

const (
	WebviewStarted    WebviewPhase = "started"
	WebviewRedirected WebviewPhase = "redirected"
	WebviewCommitted  WebviewPhase = "committed"
	WebviewFinished   WebviewPhase = "finished"
	WebviewFailed     WebviewPhase = "failed"
	WebviewBlocked    WebviewPhase = "blocked"
	// WebviewRendererGone requires removing the view and creating a new ID.
	WebviewRendererGone WebviewPhase = "renderer-gone"
	WebviewCancelled    WebviewPhase = "cancelled"
	WebviewDestroyed    WebviewPhase = "destroyed"
)

// WebviewLifecycleEvent describes native main-document activity. A gap in
// Sequence means older events were dropped from the bounded queue.
type WebviewLifecycleEvent struct {
	WebviewID     uint32       `json:"webviewId"`
	Sequence      uint64       `json:"sequence"`
	NavigationID  uint64       `json:"navigationId"`
	DocumentEpoch uint64       `json:"documentEpoch"`
	Phase         WebviewPhase `json:"phase"`
	URL           string       `json:"url"`
	Code          int32        `json:"code"`
	Reason        string       `json:"reason"`
}

// WebviewLifecycleState describes the latest observed main-document activity.
// NavigationID is zero when there is no active navigation. CommittedURL
// records the last native commit, which can precede the active navigation.
// It excludes same-document changes and can be empty if no URL was observed.
type WebviewLifecycleState struct {
	WebviewID     uint32 `json:"webviewId"`
	Sequence      uint64 `json:"sequence"`
	NavigationID  uint64 `json:"navigationId"`
	DocumentEpoch uint64 `json:"documentEpoch"`
	Loading       bool   `json:"loading"`
	RendererGone  bool   `json:"rendererGone"`
	CommittedURL  string `json:"committedURL"`
}

var webviewWake desktopWake[func(uint32)]

//export electrobunGoWebviewLifecycleWake
func electrobunGoWebviewLifecycleWake(id C.uint32_t) {
	handler := webviewWake.get()
	if handler != nil && id != 0 {
		handler(uint32(id))
	}
}

// SetWebviewLifecycleWakeHandler installs one process-wide callback before
// creating views. The producer may wake synchronously during CreateWebview.
// Post a drain to the app loop, avoid blocking or calling UI APIs, and also
// drain after creation returns. Replacing the Go callback preserves pending
// events. Pass nil to unsubscribe and discard queued events.
func (c *Core) SetWebviewLifecycleWakeHandler(handler func(webviewID uint32)) error {
	fn := c.symbol("electrobunSetWebviewLifecycleWakeHandler")
	if fn == nil || c.symbol("electrobunReadWebviewLifecycleEvent") == nil {
		return DesktopUnavailable
	}
	return webviewWake.set(handler, func(enable bool) error {
		return desktopResult(C.eb_set_webview_wake(fn, cbool(enable)))
	})
}

type webviewEventBuffer [32768]byte // Core webview_lifecycle.max_json

// A single read avoids a race with eviction between sizing and consuming.
var webviewEventBuffers = sync.Pool{New: func() any { return new(webviewEventBuffer) }}

// ReadWebviewLifecycleEvent consumes one event for webviewID. Drain until
// DesktopWouldBlock or DesktopInvalidHandle (after destruction). Older Core
// versions return DesktopUnavailable without synthesizing legacy events.
func (c *Core) ReadWebviewLifecycleEvent(webviewID uint32) (WebviewLifecycleEvent, error) {
	var empty WebviewLifecycleEvent
	if webviewID == 0 {
		return empty, DesktopInvalidArgument
	}
	fn := c.symbol("electrobunReadWebviewLifecycleEvent")
	if fn == nil || c.symbol("electrobunSetWebviewLifecycleWakeHandler") == nil {
		return empty, DesktopUnavailable
	}
	buf := webviewEventBuffers.Get().(*webviewEventBuffer)
	defer webviewEventBuffers.Put(buf)
	var event WebviewLifecycleEvent
	if err := readWebviewJSON(fn, webviewID, buf[:], &event); err != nil {
		return empty, err
	}
	if event.WebviewID != webviewID || event.Sequence == 0 {
		return empty, DesktopFailed
	}
	switch event.Phase {
	case WebviewStarted, WebviewRedirected, WebviewCommitted, WebviewFinished, WebviewFailed, WebviewBlocked, WebviewCancelled:
		if event.NavigationID == 0 {
			return empty, DesktopFailed
		}
	case WebviewRendererGone, WebviewDestroyed:
	default:
		return empty, DesktopFailed
	}
	return event, nil
}

// GetWebviewLifecycleState recovers the current state after a sequence gap
// or drain without consuming events. Apply only events newer than Sequence
// when updating this snapshot. It returns DesktopUnavailable on older Cores
// or without a lifecycle wake handler, DesktopWouldBlock before the first
// observation, and DesktopInvalidHandle after removal.
func (c *Core) GetWebviewLifecycleState(webviewID uint32) (WebviewLifecycleState, error) {
	var empty WebviewLifecycleState
	if webviewID == 0 {
		return empty, DesktopInvalidArgument
	}
	fn := c.symbol("electrobunGetWebviewLifecycleState")
	if fn == nil {
		return empty, DesktopUnavailable
	}
	buf := webviewEventBuffers.Get().(*webviewEventBuffer)
	defer webviewEventBuffers.Put(buf)
	// Zero, false and the empty URL are all meaningful. Reject omitted or
	// null fields instead of interpreting an incomplete snapshot as idle.
	var state struct {
		WebviewID     uint32  `json:"webviewId"`
		Sequence      uint64  `json:"sequence"`
		NavigationID  *uint64 `json:"navigationId"`
		DocumentEpoch *uint64 `json:"documentEpoch"`
		Loading       *bool   `json:"loading"`
		RendererGone  *bool   `json:"rendererGone"`
		CommittedURL  *string `json:"committedURL"`
	}
	if err := readWebviewJSON(fn, webviewID, buf[:], &state); err != nil {
		return empty, err
	}
	if state.WebviewID != webviewID || state.Sequence == 0 || state.NavigationID == nil ||
		state.DocumentEpoch == nil || state.Loading == nil || state.RendererGone == nil || state.CommittedURL == nil ||
		*state.Loading != (*state.NavigationID != 0) || (*state.Loading && *state.RendererGone) {
		return empty, DesktopFailed
	}
	return WebviewLifecycleState{
		WebviewID: state.WebviewID, Sequence: state.Sequence, NavigationID: *state.NavigationID,
		DocumentEpoch: *state.DocumentEpoch, Loading: *state.Loading, RendererGone: *state.RendererGone,
		CommittedURL: *state.CommittedURL,
	}, nil
}

// Lifecycle events, state and policy requests share the Core read ABI. Decode
// before returning the buffer to the pool so no borrowed bytes escape.
func readWebviewJSON(fn unsafe.Pointer, id uint32, buf []byte, out any) error {
	var length C.uint32_t
	if err := desktopResult(C.eb_read_webview_event(fn, C.uint32_t(id), (*C.uint8_t)(&buf[0]), C.uint32_t(len(buf)), &length)); err != nil {
		return err
	}
	if length > C.uint32_t(len(buf)) || !utf8.Valid(buf[:length]) || json.Unmarshal(buf[:length], out) != nil {
		return DesktopFailed
	}
	return nil
}
