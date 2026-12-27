//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
extern void electrobunGoSaveAsWake(uint64_t);
static uint32_t eb_save_start(void *fn, uint32_t owner, const char *folder, const char *filename, const char *filters, uint64_t *token) {
	return ((uint32_t (*)(uint32_t, const char*, const char*, const char*, void (*)(uint64_t), uint64_t*))fn)(
		owner, folder, filename, filters, electrobunGoSaveAsWake, token);
}
static uint32_t eb_save_read(void *fn, uint32_t owner, uint64_t token, uint8_t *dst, uint32_t capacity, uint32_t *length) {
	return ((uint32_t (*)(uint32_t, uint64_t, uint8_t*, uint32_t, uint32_t*))fn)(owner, token, dst, capacity, length);
}
static uint32_t eb_save_action(void *fn, uint32_t owner, uint64_t token) {
	return ((uint32_t (*)(uint32_t, uint64_t))fn)(owner, token);
}
*/
import "C"

import (
	"path/filepath"
	"strings"
	"sync"
	"unsafe"
)

const maxDesktopPath = 128 << 10

func validDesktopPath(path string) bool {
	return len(path) <= maxDesktopPath && validLaunchText(path) && filepath.IsAbs(path)
}

// SaveAsOptions supplies hints to the system dialog. Leave fields empty for
// defaults. Folder must be absolute. Extensions omit the leading dot.
type SaveAsOptions struct {
	Folder     string
	Filename   string
	Extensions []string
}

func (o SaveAsOptions) valid() bool {
	if o.Folder != "" && !validDesktopPath(o.Folder) {
		return false
	}
	if len(o.Filename) > 255 || !validLaunchText(o.Filename) || len(o.Extensions) > 32 {
		return false
	}
	// Core validates the component and extension grammar. Reject separators
	// here too so a single slice element cannot add extra filter entries.
	for _, ext := range o.Extensions {
		if len(ext) == 0 || len(ext) > 63 || !validLaunchText(ext) || strings.Contains(ext, ",") {
			return false
		}
	}
	return true
}

// SaveAsRequest owns one native dialog result. Do not copy. Call Close
// after reading, or to abandon a pending request.
type SaveAsRequest struct {
	core  *Core
	owner uint32
	token C.uint64_t
	done  chan struct{}
}

// Native calls and user code run outside this lock. There is at most one
// request per window and Core bounds the total at 32.
var saveDialogs struct {
	sync.Mutex
	active map[uint32]*SaveAsRequest
}

func signalDoneLocked(done chan struct{}) {
	select {
	case <-done:
	default:
		close(done)
	}
}

//export electrobunGoSaveAsWake
func electrobunGoSaveAsWake(token C.uint64_t) {
	if token == 0 {
		return
	}
	saveDialogs.Lock()
	for _, r := range saveDialogs.active {
		if r.token == token {
			signalDoneLocked(r.done)
			break
		}
	}
	saveDialogs.Unlock()
}

func invalidateSaveAs(owner uint32) {
	saveDialogs.Lock()
	for id, r := range saveDialogs.active {
		if owner == 0 || owner == id {
			delete(saveDialogs.active, id)
			signalDoneLocked(r.done)
		}
	}
	saveDialogs.Unlock()
}

func (r *SaveAsRequest) retire() {
	saveDialogs.Lock()
	if saveDialogs.active[r.owner] == r {
		delete(saveDialogs.active, r.owner)
		signalDoneLocked(r.done)
	}
	saveDialogs.Unlock()
}

func (r *SaveAsRequest) active() bool {
	saveDialogs.Lock()
	defer saveDialogs.Unlock()
	return saveDialogs.active[r.owner] == r
}

// SaveAs starts an asynchronous native Save As dialog owned by windowID.
// It does not create a file. Only a successful Read yields a chosen path.
func (c *Core) SaveAs(windowID uint32, options SaveAsOptions) (*SaveAsRequest, error) {
	start := c.symbol("electrobunSaveAs")
	if start == nil || c.symbol("electrobunReadSaveAs") == nil || c.symbol("electrobunCancelSaveAs") == nil || c.symbol("electrobunReleaseSaveAs") == nil {
		return nil, DesktopUnavailable
	}
	if windowID == 0 {
		return nil, DesktopInvalidHandle
	}
	if !options.valid() {
		return nil, DesktopInvalidArgument
	}
	folder := C.CString(options.Folder)
	defer C.free(unsafe.Pointer(folder))
	name := C.CString(options.Filename)
	defer C.free(unsafe.Pointer(name))
	filters := C.CString(strings.Join(options.Extensions, ","))
	defer C.free(unsafe.Pointer(filters))

	r := &SaveAsRequest{core: c, owner: windowID, done: make(chan struct{})}
	saveDialogs.Lock()
	if saveDialogs.active == nil {
		saveDialogs.active = make(map[uint32]*SaveAsRequest)
	}
	if saveDialogs.active[windowID] != nil || len(saveDialogs.active) >= 32 {
		saveDialogs.Unlock()
		return nil, DesktopWouldBlock
	}
	saveDialogs.active[windowID] = r
	saveDialogs.Unlock()

	var token C.uint64_t
	status := C.eb_save_start(start, C.uint32_t(windowID), folder, name, filters, &token)
	if status != 0 || token == 0 {
		r.retire()
		if status != 0 {
			return nil, DesktopError(status)
		}
		return nil, DesktopFailed
	}
	saveDialogs.Lock()
	if saveDialogs.active[windowID] != r {
		saveDialogs.Unlock()
		return nil, DesktopInvalidHandle
	}
	r.token = token
	saveDialogs.Unlock()
	// Core may wake before returning the token. Probe after publication to
	// cover this race without keeping a second queue of unclaimed tokens.
	if _, status := r.probe(); status != DesktopWouldBlock {
		saveDialogs.Lock()
		signalDoneLocked(r.done)
		saveDialogs.Unlock()
	}
	return r, nil
}

// Done closes on completion or owner teardown. Never block the UI thread
// waiting for it. A ready request can be read repeatedly until released.
func (r *SaveAsRequest) Done() <-chan struct{} { return r.done }

func (r *SaveAsRequest) probe() (C.uint32_t, DesktopError) {
	var n C.uint32_t
	status := C.eb_save_read(r.core.symbol("electrobunReadSaveAs"), C.uint32_t(r.owner), r.token, nil, 0, &n)
	return n, DesktopError(status)
}

// Read returns DesktopWouldBlock while pending, DesktopCancelled on user
// cancellation or DesktopInvalidHandle after window closure or release.
func (r *SaveAsRequest) Read() (string, error) {
	if !r.active() {
		return "", DesktopInvalidHandle
	}
	size, status := r.probe()
	if status != 0 && status != DesktopBufferTooSmall {
		return "", status
	}
	if status != DesktopBufferTooSmall || size == 0 || size > maxDesktopPath {
		return "", DesktopFailed
	}
	buf := make([]byte, size)
	var written C.uint32_t
	code := C.eb_save_read(r.core.symbol("electrobunReadSaveAs"), C.uint32_t(r.owner), r.token, (*C.uint8_t)(&buf[0]), size, &written)
	if code != 0 {
		return "", DesktopError(code)
	}
	if written != size {
		return "", DesktopFailed
	}
	path := string(buf)
	if !validDesktopPath(path) {
		return "", DesktopFailed
	}
	return path, nil
}

// Cancel requests dismissal. A completed selection wins over a later cancel.
func (r *SaveAsRequest) Cancel() error {
	if !r.active() {
		return DesktopInvalidHandle
	}
	return desktopResult(C.eb_save_action(r.core.symbol("electrobunCancelSaveAs"), C.uint32_t(r.owner), r.token))
}

// Release discards a completed result. A pending request returns DesktopWouldBlock.
func (r *SaveAsRequest) Release() error {
	if !r.active() {
		return DesktopInvalidHandle
	}
	err := desktopResult(C.eb_save_action(r.core.symbol("electrobunReleaseSaveAs"), C.uint32_t(r.owner), r.token))
	if err == nil || err == DesktopInvalidHandle {
		r.retire()
	}
	return err
}

// Close cancels and releases this request. It is safe to call more than once.
func (r *SaveAsRequest) Close() error {
	if err := r.Cancel(); err != nil && err != DesktopInvalidHandle {
		return err
	}
	err := r.Release()
	if err == DesktopInvalidHandle {
		return nil
	}
	return err
}
