//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <string.h>
extern void electrobunGoDropWake(uint32_t);
extern void electrobunGoDragWake(uint64_t);
static uint32_t eb_drop_set(void *fn, uint32_t id, uint32_t actions) {
	return ((uint32_t (*)(uint32_t, uint32_t, void (*)(uint32_t)))fn)(id, actions, actions ? electrobunGoDropWake : 0);
}
typedef struct { uint32_t status, length, action; double x, y; } eb_drop_result;
static eb_drop_result eb_drop_read(void *fn, uint32_t id, uint8_t *dst, uint32_t cap) {
	eb_drop_result r = {0};
	r.status = ((uint32_t (*)(uint32_t, uint8_t*, uint32_t, uint32_t*, double*, double*, uint32_t*))fn)(
		id, dst, cap, &r.length, &r.x, &r.y, &r.action);
	return r;
}
static uint32_t eb_drag_start(void *fn, uint32_t id, const char *packed, uint32_t count, uint32_t actions, uint64_t *token) {
	const char *paths[64];
	for (uint32_t i = 0; i < count; i++) {
		paths[i] = packed;
		packed += strlen(packed) + 1;
	}
	return ((uint32_t (*)(uint32_t, const char*const*, uint32_t, uint32_t, void (*)(uint64_t), uint64_t*))fn)(
		id, paths, count, actions, electrobunGoDragWake, token);
}
static uint32_t eb_drag_read(void *fn, uint32_t id, uint64_t token, uint32_t *action) {
	return ((uint32_t (*)(uint32_t, uint64_t, uint32_t*))fn)(id, token, action);
}
static uint32_t eb_drag_release(void *fn, uint32_t id, uint64_t token) {
	return ((uint32_t (*)(uint32_t, uint64_t))fn)(id, token);
}
*/
import "C"

import (
	"math"
	"sync"
	"unsafe"
)

// FileAction is a mask of allowed operations. Results select one operation.
type FileAction uint32

const (
	FileCopy FileAction = 1
	FileLink FileAction = 2
)

func (mask FileAction) accepts(action FileAction) bool {
	return (action == FileCopy || action == FileLink) && mask&action != 0
}

// FileDrop is one selected file and its logical position relative to the
// top-left of the receiving WGPU view.
type FileDrop struct {
	Path   string
	X, Y   float64
	Action FileAction
}

// FileDropSubscription identifies one registration. Close it to detach.
type FileDropSubscription struct {
	core    *Core
	id      uint32
	actions FileAction
	wake    chan struct{}
}

// FileDragRequest observes an outgoing drag. Release it when done.
type FileDragRequest struct {
	core    *Core
	id      uint32
	actions FileAction
	token   C.uint64_t
	done    chan struct{}
}

// Core registers one process-wide dispatcher per direction. Keep the owning
// Go window so a destroyed view can unblock observers even without a wake.
type fileView struct {
	window        uint32
	drop          *FileDropSubscription
	drag          *FileDragRequest
	busy, pending bool
}

var fileViews struct {
	sync.Mutex
	byID map[uint32]*fileView
}

func (c *Core) hasFileDrag() bool {
	return c.symbol("electrobunSetFileDrop") != nil || c.symbol("electrobunDragFiles") != nil
}

func trackFileView(id, window uint32) {
	fileViews.Lock()
	defer fileViews.Unlock()
	if fileViews.byID == nil {
		fileViews.byID = make(map[uint32]*fileView)
	}
	removeFileViewLocked(id)
	fileViews.byID[id] = &fileView{window: window}
}

func removeFileViewLocked(id uint32) {
	if v := fileViews.byID[id]; v != nil {
		delete(fileViews.byID, id)
		if v.drop != nil {
			close(v.drop.wake)
		}
		if v.drag != nil {
			signalDoneLocked(v.drag.done)
		}
	}
}

func removeFileView(id uint32) {
	fileViews.Lock()
	removeFileViewLocked(id)
	fileViews.Unlock()
}

func invalidateFileViews(window uint32) {
	fileViews.Lock()
	for id, v := range fileViews.byID {
		if window == 0 || window == v.window {
			removeFileViewLocked(id)
		}
	}
	fileViews.Unlock()
}

// Never invoke user code or call Core from either callback. A one-slot
// channel coalesces hints; the receiver drains the native FIFO.
func (v *fileView) notifyLocked() {
	if v.busy {
		v.pending = true
		return
	}
	if v.drop != nil {
		select {
		case v.drop.wake <- struct{}{}:
		default:
		}
	}
}

func (v *fileView) finishLocked() {
	v.busy = false
	if v.pending {
		v.pending = false
		v.notifyLocked()
	}
}

//export electrobunGoDropWake
func electrobunGoDropWake(id C.uint32_t) {
	fileViews.Lock()
	if v := fileViews.byID[uint32(id)]; v != nil {
		v.notifyLocked()
	}
	fileViews.Unlock()
}

// SetFileDrop installs a receiver for a view returned by CreateWGPUView,
// replacing GPU UI drop handling until detached. A successful replacement
// closes the previous subscription and discards its unread events. Pass zero
// actions to detach. Treat dropped paths as scoped to this registration.
func (c *Core) SetFileDrop(viewID uint32, actions FileAction) (*FileDropSubscription, error) {
	return c.setFileDrop(viewID, actions, nil)
}

func (c *Core) setFileDrop(id uint32, actions FileAction, expected *FileDropSubscription) (*FileDropSubscription, error) {
	fn := c.symbol("electrobunSetFileDrop")
	if fn == nil || c.symbol("electrobunReadFileDrop") == nil {
		return nil, DesktopUnavailable
	}
	if actions & ^(FileCopy|FileLink) != 0 {
		return nil, DesktopInvalidArgument
	}
	fileViews.Lock()
	v := fileViews.byID[id]
	if v == nil || (expected != nil && expected != v.drop) {
		fileViews.Unlock()
		return nil, DesktopInvalidHandle
	}
	if v.busy {
		fileViews.Unlock()
		return nil, DesktopWouldBlock
	}
	v.busy = true
	fileViews.Unlock()
	status := C.eb_drop_set(fn, C.uint32_t(id), C.uint32_t(actions))
	fileViews.Lock()
	defer fileViews.Unlock()
	if fileViews.byID[id] != v {
		return nil, DesktopInvalidHandle
	}
	defer v.finishLocked()
	if status != 0 {
		return nil, DesktopError(status)
	}
	if v.drop != nil {
		close(v.drop.wake)
		v.drop = nil
	}
	if actions != 0 {
		v.drop = &FileDropSubscription{core: c, id: id, actions: actions, wake: make(chan struct{}, 1)}
	}
	return v.drop, nil
}

// Wake signals possible input and closes on detach or teardown. Schedule
// reads on the owner loop. Never wait on that loop.
func (s *FileDropSubscription) Wake() <-chan struct{} { return s.wake }

// Read consumes one path. Use one reader and drain until DesktopWouldBlock.
func (s *FileDropSubscription) Read() (FileDrop, error) {
	fileViews.Lock()
	v := fileViews.byID[s.id]
	if v == nil || v.drop != s {
		fileViews.Unlock()
		return FileDrop{}, DesktopInvalidHandle
	}
	if v.busy {
		fileViews.Unlock()
		return FileDrop{}, DesktopWouldBlock
	}
	v.busy = true
	fileViews.Unlock()
	event, err := s.read()
	fileViews.Lock()
	defer fileViews.Unlock()
	if fileViews.byID[s.id] != v {
		return FileDrop{}, DesktopInvalidHandle
	}
	v.finishLocked()
	return event, err
}

func (s *FileDropSubscription) read() (FileDrop, error) {
	fn := s.core.symbol("electrobunReadFileDrop")
	size := C.eb_drop_read(fn, C.uint32_t(s.id), nil, 0)
	if size.status != 0 && DesktopError(size.status) != DesktopBufferTooSmall {
		return FileDrop{}, DesktopError(size.status)
	}
	if size.length == 0 || size.length > maxDesktopPath || size.status == 0 {
		return FileDrop{}, DesktopFailed
	}
	buf := make([]byte, size.length)
	out := C.eb_drop_read(fn, C.uint32_t(s.id), (*C.uint8_t)(&buf[0]), size.length)
	if out.status != 0 {
		return FileDrop{}, DesktopError(out.status)
	}
	e := FileDrop{Path: string(buf), X: float64(out.x), Y: float64(out.y), Action: FileAction(out.action)}
	if out.length != size.length || !s.actions.accepts(e.Action) || !validDesktopPath(e.Path) ||
		math.IsNaN(e.X) || math.IsNaN(e.Y) || math.IsInf(e.X, 0) || math.IsInf(e.Y, 0) {
		return FileDrop{}, DesktopFailed
	}
	return e, nil
}

// Close cannot detach a newer subscription on the same view.
func (s *FileDropSubscription) Close() error {
	_, err := s.core.setFileDrop(s.id, 0, s)
	if err == DesktopInvalidHandle {
		return nil
	}
	return err
}

//export electrobunGoDragWake
func electrobunGoDragWake(token C.uint64_t) {
	if token == 0 {
		return
	}
	fileViews.Lock()
	for _, v := range fileViews.byID {
		if v.drag != nil && v.drag.token == token {
			signalDoneLocked(v.drag.done)
			break
		}
	}
	fileViews.Unlock()
}

// DragFiles begins a native drag during a primary pointer gesture on a WGPU
// view. Only pass absolute paths the app is authorized to share. A drop
// registration alone is not authorization to export a guest-supplied path.
func (c *Core) DragFiles(viewID uint32, paths []string, actions FileAction) (*FileDragRequest, error) {
	fn := c.symbol("electrobunDragFiles")
	if fn == nil || c.symbol("electrobunReadDragFiles") == nil || c.symbol("electrobunReleaseDragFiles") == nil {
		return nil, DesktopUnavailable
	}
	if actions == 0 || actions & ^(FileCopy|FileLink) != 0 || len(paths) == 0 || len(paths) > 64 {
		return nil, DesktopInvalidArgument
	}
	total := 0
	for _, path := range paths {
		if !validDesktopPath(path) || len(path) > 1<<20-total {
			return nil, DesktopInvalidArgument
		}
		total += len(path)
	}
	// One borrowed buffer for all NUL-terminated paths. The pointer array
	// lives on the C stack only for the duration of the start call.
	buf := make([]byte, 0, total+len(paths))
	for _, path := range paths {
		buf = append(buf, path...)
		buf = append(buf, 0)
	}

	fileViews.Lock()
	v := fileViews.byID[viewID]
	if v == nil {
		fileViews.Unlock()
		return nil, DesktopInvalidHandle
	}
	if v.drag != nil {
		fileViews.Unlock()
		return nil, DesktopWouldBlock
	}
	r := &FileDragRequest{core: c, id: viewID, actions: actions, done: make(chan struct{})}
	v.drag = r
	fileViews.Unlock()

	var token C.uint64_t
	status := C.eb_drag_start(fn, C.uint32_t(viewID), (*C.char)(unsafe.Pointer(&buf[0])), C.uint32_t(len(paths)), C.uint32_t(actions), &token)
	fileViews.Lock()
	if fileViews.byID[viewID] != v {
		fileViews.Unlock()
		return nil, DesktopInvalidHandle
	}
	if status != 0 || token == 0 {
		v.drag = nil
		fileViews.Unlock()
		if status != 0 {
			return nil, DesktopError(status)
		}
		return nil, DesktopFailed
	}
	r.token = token
	fileViews.Unlock()
	// A wake may have arrived before publication of the token in Go.
	if _, err := r.Read(); err != DesktopWouldBlock {
		fileViews.Lock()
		signalDoneLocked(r.done)
		fileViews.Unlock()
	}
	return r, nil
}

// Done closes on completion, release or teardown. Call Read on the owner loop.
func (r *FileDragRequest) Done() <-chan struct{} { return r.done }

func (r *FileDragRequest) active() bool {
	fileViews.Lock()
	defer fileViews.Unlock()
	v := fileViews.byID[r.id]
	return v != nil && v.drag == r
}

// Read returns the selected action or DesktopWouldBlock while pending.
// The terminal result can be read repeatedly until Release.
func (r *FileDragRequest) Read() (FileAction, error) {
	if !r.active() {
		return 0, DesktopInvalidHandle
	}
	var action C.uint32_t
	status := C.eb_drag_read(r.core.symbol("electrobunReadDragFiles"), C.uint32_t(r.id), r.token, &action)
	if status != 0 {
		return 0, DesktopError(status)
	}
	if !r.actions.accepts(FileAction(action)) {
		return 0, DesktopFailed
	}
	return FileAction(action), nil
}

// Release discards the observation, including a pending one. It cannot
// revoke a drag already handed to the system.
func (r *FileDragRequest) Release() error {
	if !r.active() {
		return DesktopInvalidHandle
	}
	err := desktopResult(C.eb_drag_release(r.core.symbol("electrobunReleaseDragFiles"), C.uint32_t(r.id), r.token))
	if err == nil || err == DesktopInvalidHandle {
		fileViews.Lock()
		if v := fileViews.byID[r.id]; v != nil && v.drag == r {
			v.drag = nil
			signalDoneLocked(r.done)
		}
		fileViews.Unlock()
	}
	return err
}
