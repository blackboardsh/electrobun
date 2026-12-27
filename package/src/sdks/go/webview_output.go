//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
extern void electrobunGoOutputWake(uint64_t);
static uint32_t eb_output_caps(void *fn, uint32_t id, uint32_t* flags) {
	return ((uint32_t (*)(uint32_t, uint32_t*))fn)(id, flags);
}
static uint32_t eb_output_start(void *fn, uint32_t id, uint32_t kind, const char* path, const char* settings, uint64_t* token) {
	return ((uint32_t (*)(uint32_t, uint32_t, const char*, const char*, void (*)(uint64_t), uint64_t*))fn)(
		id, kind, path, settings, electrobunGoOutputWake, token);
}
static uint32_t eb_output_call(void *fn, uint32_t id, uint64_t token) {
	return ((uint32_t (*)(uint32_t, uint64_t))fn)(id, token);
}
*/
import "C"

import (
	"encoding/json"
	"path/filepath"
	"strings"
	"unsafe"
)

// WebviewOutput is a capabilities mask. Pass exactly one of the first three
// constants to StartWebviewOutput.
type WebviewOutput uint32

const (
	WebviewPrintDialog WebviewOutput = 1 << iota
	WebviewPDF
	WebviewSnapshotPNG
	WebviewPrintPageSettings
	WebviewPDFPageSettings
	// WebviewPrintLaunchOnly means successful print completion confirms only
	// that the dialog opened. Submission and dismissal are unobservable.
	WebviewPrintLaunchOnly
)

// PageSettings specifies all dimensions in points (72 per inch).
// Swap width and height for landscape orientation.
type PageSettings struct {
	Width        float64 `json:"width"`
	Height       float64 `json:"height"`
	MarginTop    float64 `json:"marginTop"`
	MarginRight  float64 `json:"marginRight"`
	MarginBottom float64 `json:"marginBottom"`
	MarginLeft   float64 `json:"marginLeft"`
}

func (s PageSettings) valid() bool {
	return s.Width >= 36 && s.Width <= 14400 && s.Height >= 36 && s.Height <= 14400 &&
		s.MarginTop >= 0 && s.MarginBottom >= 0 && s.MarginLeft >= 0 && s.MarginRight >= 0 &&
		s.Width-s.MarginLeft-s.MarginRight >= 1 && s.Height-s.MarginTop-s.MarginBottom >= 1
}

func (c *Core) trackWebviews() bool {
	return c.hasWebviewPolicy() || c.symbol("electrobunStartWebviewOutput") != nil
}

// WebviewOutputCapabilities queries the actual renderer without printing
// or capturing anything.
func (c *Core) WebviewOutputCapabilities(id uint32) (WebviewOutput, error) {
	fn := c.symbol("electrobunWebviewOutputCapabilities")
	if fn == nil {
		return 0, DesktopUnavailable
	}
	var flags C.uint32_t
	if err := desktopResult(C.eb_output_caps(fn, C.uint32_t(id), &flags)); err != nil {
		return 0, err
	}
	return WebviewOutput(flags), nil
}

// WebviewOutputRequest owns the result until Release. Do not copy.
type WebviewOutputRequest struct {
	core  *Core
	id    uint32
	token C.uint64_t
	done  chan struct{}
}

//export electrobunGoOutputWake
func electrobunGoOutputWake(token C.uint64_t) {
	if token == 0 {
		return
	}
	callbackMu.Lock()
	for _, state := range webviewCallbackRegistry {
		if r := state.output; r != nil && r.token == token {
			signalDoneLocked(r.done)
			break
		}
	}
	callbackMu.Unlock()
}

// StartWebviewOutput begins a host-initiated print dialog, PDF export or
// visible viewport PNG snapshot. Use an empty path for print, otherwise an
// absolute host-selected path to a new file. Nil settings use renderer defaults.
// Only one request may be active per SDK-created Webview until Release.
func (c *Core) StartWebviewOutput(id uint32, kind WebviewOutput, path string, settings *PageSettings) (*WebviewOutputRequest, error) {
	fn := c.symbol("electrobunStartWebviewOutput")
	if fn == nil || c.symbol("electrobunReadWebviewOutput") == nil || c.symbol("electrobunCancelWebviewOutput") == nil || c.symbol("electrobunReleaseWebviewOutput") == nil {
		return nil, DesktopUnavailable
	}
	switch kind {
	case WebviewPrintDialog:
		if path != "" {
			return nil, DesktopInvalidArgument
		}
	case WebviewPDF, WebviewSnapshotPNG:
		ext := ".pdf"
		if kind == WebviewSnapshotPNG {
			if settings != nil {
				return nil, DesktopInvalidArgument
			}
			ext = ".png"
		}
		if !validDesktopPath(path) || !strings.EqualFold(filepath.Ext(path), ext) {
			return nil, DesktopInvalidArgument
		}
	default:
		return nil, DesktopInvalidArgument
	}
	var options *C.char
	if settings != nil {
		if !settings.valid() {
			return nil, DesktopInvalidArgument
		}
		raw, err := json.Marshal(settings)
		if err != nil {
			return nil, DesktopInvalidArgument
		}
		options = C.CString(string(raw))
		defer C.free(unsafe.Pointer(options))
	}
	var destination *C.char
	if path != "" {
		destination = C.CString(path)
		defer C.free(unsafe.Pointer(destination))
	}
	callbackMu.Lock()
	view, ok := webviewCallbackRegistry[id]
	if !ok {
		callbackMu.Unlock()
		return nil, DesktopInvalidHandle
	}
	if view.output != nil {
		callbackMu.Unlock()
		return nil, DesktopWouldBlock
	}
	r := &WebviewOutputRequest{core: c, id: id, done: make(chan struct{})}
	view.output = r
	webviewCallbackRegistry[id] = view
	callbackMu.Unlock()

	var token C.uint64_t
	status := C.eb_output_start(fn, C.uint32_t(id), C.uint32_t(kind), destination, options, &token)
	callbackMu.Lock()
	if webviewCallbackRegistry[id].output != r {
		callbackMu.Unlock()
		return nil, DesktopInvalidHandle
	}
	if status != 0 || token == 0 {
		r.retireLocked()
		callbackMu.Unlock()
		if status != 0 {
			return nil, DesktopError(status)
		}
		return nil, DesktopFailed
	}
	r.token = token
	callbackMu.Unlock()
	// A completion can precede publication of the token to the Go callback.
	if r.Read() != DesktopWouldBlock {
		callbackMu.Lock()
		signalDoneLocked(r.done)
		callbackMu.Unlock()
	}
	return r, nil
}

func (r *WebviewOutputRequest) retireLocked() {
	if v := webviewCallbackRegistry[r.id]; v.output == r {
		v.output = nil
		webviewCallbackRegistry[r.id] = v
		signalDoneLocked(r.done)
	}
}

func (r *WebviewOutputRequest) call(symbol string) error {
	callbackMu.RLock()
	active := webviewCallbackRegistry[r.id].output == r
	callbackMu.RUnlock()
	if !active {
		return DesktopInvalidHandle
	}
	return desktopResult(C.eb_output_call(r.core.symbol(symbol), C.uint32_t(r.id), r.token))
}

// Done closes on completion or teardown. Never wait on the UI thread.
func (r *WebviewOutputRequest) Done() <-chan struct{} { return r.done }

// Read returns DesktopWouldBlock while pending. A terminal status can be
// read repeatedly until Release.
func (r *WebviewOutputRequest) Read() error { return r.call("electrobunReadWebviewOutput") }

// Cancel requests cancellation without retracting any submitted print.
func (r *WebviewOutputRequest) Cancel() error { return r.call("electrobunCancelWebviewOutput") }

// Release discards a terminal result. Pending operations remain active.
func (r *WebviewOutputRequest) Release() error {
	err := r.call("electrobunReleaseWebviewOutput")
	if err == nil || err == DesktopInvalidHandle {
		callbackMu.Lock()
		r.retireLocked()
		callbackMu.Unlock()
	}
	return err
}
