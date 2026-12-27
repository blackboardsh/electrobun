//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
extern void electrobunGoDownloadWake(uint32_t);
static uint32_t eb_download_configure(void *fn, uint32_t id) {
	return ((uint32_t (*)(uint32_t, void (*)(uint32_t)))fn)(id, electrobunGoDownloadWake);
}
static uint32_t eb_download_control(void *fn, uint32_t id, uint32_t download, uint32_t action, const char *path) {
	return ((uint32_t (*)(uint32_t, uint32_t, uint32_t, const char*))fn)(id, download, action, path);
}
*/
import "C"

import (
	"sync"
	"unsafe"
)

type DownloadPhase string

const (
	DownloadRequested DownloadPhase = "requested"
	DownloadStarted   DownloadPhase = "started"
	DownloadProgress  DownloadPhase = "progress"
	DownloadCompleted DownloadPhase = "completed"
	DownloadCancelled DownloadPhase = "cancelled"
	DownloadFailed    DownloadPhase = "failed"
	DownloadPaused    DownloadPhase = "paused"
)

// WebviewDownload describes one transition. TotalBytes is -1 when unknown.
// Treat URL, Filename and ErrorMessage as untrusted. DestinationPath on
// completion is the actual absolute path reported by the engine.
type WebviewDownload struct {
	WebviewID       uint32        `json:"webviewId"`
	DownloadID      uint32        `json:"downloadId"`
	Phase           DownloadPhase `json:"phase"`
	CanPause        bool          `json:"canPause"`
	CanResume       bool          `json:"canResume"`
	ReceivedBytes   int64         `json:"receivedBytes"`
	TotalBytes      int64         `json:"totalBytes"`
	URL             string        `json:"url"`
	Filename        string        `json:"filename"`
	DestinationPath string        `json:"destinationPath"`
	ErrorMessage    string        `json:"errorMessage"`
}

// WebviewDownloads owns the host download queue for one view until teardown.
// Do not copy. Only one consumer may drain the queue.
type WebviewDownloads struct {
	core *Core
	id   uint32
	wake chan struct{}
}

//export electrobunGoDownloadWake
func electrobunGoDownloadWake(id C.uint32_t) {
	callbackMu.RLock()
	if d := webviewCallbackRegistry[uint32(id)].downloads; d != nil {
		select {
		case d.wake <- struct{}{}:
		default:
		}
	}
	callbackMu.RUnlock()
}

// ConfigureWebviewDownloads opts an SDK-created view into host approval for
// its lifetime. Configure before navigating to content. If configuration
// fails, remove the view before loading content that requires this protection.
func (c *Core) ConfigureWebviewDownloads(id uint32) (*WebviewDownloads, error) {
	fn := c.symbol("electrobunConfigureWebviewDownloads")
	if fn == nil || c.symbol("electrobunReadWebviewDownload") == nil || c.symbol("electrobunControlWebviewDownload") == nil {
		return nil, DesktopUnavailable
	}
	callbackMu.Lock()
	view, ok := webviewCallbackRegistry[id]
	if !ok {
		callbackMu.Unlock()
		return nil, DesktopInvalidHandle
	}
	if view.downloads != nil || view.policy != nil || view.resourceWake != nil {
		callbackMu.Unlock()
		return nil, DesktopDenied
	}
	d := &WebviewDownloads{core: c, id: id, wake: make(chan struct{}, 1)}
	view.downloads = d
	webviewCallbackRegistry[id] = view
	callbackMu.Unlock()

	err := desktopResult(C.eb_download_configure(fn, C.uint32_t(id)))
	callbackMu.Lock()
	defer callbackMu.Unlock()
	current := webviewCallbackRegistry[id]
	if current.downloads != d {
		return nil, DesktopInvalidHandle
	}
	if err != nil {
		current.downloads = nil
		webviewCallbackRegistry[id] = current
		close(d.wake)
		return nil, err
	}
	return d, nil
}

// Wake coalesces notifications. Drain Read until DesktopWouldBlock after
// every wake. A closed channel means the view was removed or Core stopped.
func (d *WebviewDownloads) Wake() <-chan struct{} { return d.wake }

func (d *WebviewDownloads) active() bool {
	callbackMu.RLock()
	defer callbackMu.RUnlock()
	return webviewCallbackRegistry[d.id].downloads == d
}

const maxDownloadPath = 16 << 10

type downloadBuffer [256 << 10]byte

var downloadBuffers = sync.Pool{New: func() any { return new(downloadBuffer) }}

// Read takes one queued transition. Intermediate progress may be coalesced.
// Promptly Accept or Cancel requests. Unresolved requests expire after 30s.
func (d *WebviewDownloads) Read() (WebviewDownload, error) {
	var empty, event WebviewDownload
	if !d.active() {
		return empty, DesktopInvalidHandle
	}
	buf := downloadBuffers.Get().(*downloadBuffer)
	defer downloadBuffers.Put(buf)
	if err := readWebviewJSON(d.core.symbol("electrobunReadWebviewDownload"), d.id, buf[:], &event); err != nil {
		return empty, err
	}
	if event.WebviewID != d.id || event.DownloadID == 0 || event.ReceivedBytes < 0 || event.TotalBytes < -1 {
		return empty, DesktopFailed
	}
	switch event.Phase {
	case DownloadRequested:
		if event.DestinationPath != "" {
			return empty, DesktopFailed
		}
	case DownloadStarted, DownloadCompleted:
		if !validDownloadPath(event.DestinationPath) {
			return empty, DesktopFailed
		}
	case DownloadProgress, DownloadPaused, DownloadCancelled, DownloadFailed:
	default:
		return empty, DesktopFailed
	}
	return event, nil
}

func validDownloadPath(path string) bool {
	return len(path) <= maxDownloadPath && validDesktopPath(path)
}

func (d *WebviewDownloads) control(id, action uint32, path *C.char) error {
	if id == 0 {
		return DesktopInvalidArgument
	}
	if !d.active() {
		return DesktopInvalidHandle
	}
	return desktopResult(C.eb_download_control(d.core.symbol("electrobunControlWebviewDownload"), C.uint32_t(d.id), C.uint32_t(id), C.uint32_t(action), path))
}

// Accept authorizes a pending request at an absolute host-selected path.
// Never use the suggested filename directly or delegate approval to a page.
func (d *WebviewDownloads) Accept(id uint32, destination string) error {
	if !validDownloadPath(destination) {
		return DesktopInvalidArgument
	}
	path := C.CString(destination)
	defer C.free(unsafe.Pointer(path))
	return d.control(id, 1, path)
}

// Cancel rejects a pending request or cancels a running download.
func (d *WebviewDownloads) Cancel(id uint32) error { return d.control(id, 2, nil) }

// Pause requests a pause when CanPause is true.
func (d *WebviewDownloads) Pause(id uint32) error { return d.control(id, 3, nil) }

// Resume requests resumption when CanResume is true.
func (d *WebviewDownloads) Resume(id uint32) error { return d.control(id, 4, nil) }
