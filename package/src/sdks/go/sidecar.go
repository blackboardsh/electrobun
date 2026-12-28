//go:build cgo

package electrobun

/*
#include <stdint.h>

static uint32_t eb_sidecar_start(void* fn, const uint8_t* data, uint32_t n, uint64_t* id) {
	return ((uint32_t (*)(const uint8_t*, uint32_t, uint64_t*))fn)(data, n, id);
}

// Keep transfer counters on the C stack, including on backpressure.
typedef struct { uint32_t status, used; } eb_transfer;
static eb_transfer eb_sidecar_read(void* fn, uint64_t id, uint32_t output, uint8_t* dst, uint32_t n) {
	eb_transfer r = {0};
	r.status = ((uint32_t (*)(uint64_t, uint32_t, uint8_t*, uint32_t, uint32_t*))fn)(id, output, dst, n, &r.used);
	return r;
}
static eb_transfer eb_sidecar_write(void* fn, uint64_t id, const uint8_t* src, uint32_t n) {
	eb_transfer r = {0};
	r.status = ((uint32_t (*)(uint64_t, const uint8_t*, uint32_t, uint32_t*))fn)(id, src, n, &r.used);
	return r;
}
typedef struct { uint32_t status, kind, code; } eb_wait_result;
static eb_wait_result eb_sidecar_wait(void* fn, uint64_t id, uint32_t timeout_ms) {
	eb_wait_result r = {0};
	r.status = ((uint32_t (*)(uint64_t, uint32_t, uint32_t*, uint32_t*))fn)(id, timeout_ms, &r.kind, &r.code);
	return r;
}
static uint32_t eb_sidecar_ready(void* fn, uint64_t id, uint32_t stream) {
	return ((uint32_t (*)(uint64_t, uint32_t))fn)(id, stream);
}
static uint32_t eb_sidecar_control(void* fn, uint64_t id) {
	return ((uint32_t (*)(uint64_t))fn)(id);
}
*/
import "C"

import (
	"encoding/json"
	"errors"
	"strings"
	"unicode/utf8"
	"unsafe"
)

// SidecarError preserves the Core status. Compare using errors.Is.
type SidecarError uint32

const (
	SidecarUnavailable     SidecarError = 1
	SidecarDenied          SidecarError = 2
	SidecarCancelled       SidecarError = 3
	SidecarFailed          SidecarError = 4
	SidecarInvalidArgument SidecarError = 5
	SidecarInvalidHandle   SidecarError = 6
	SidecarBufferTooSmall  SidecarError = 7
	SidecarWouldBlock      SidecarError = 8
	SidecarClosed          SidecarError = 9
)

func (e SidecarError) Error() string {
	names := [...]string{"unknown status", "unavailable", "denied", "cancelled", "failed", "invalid argument", "invalid handle", "buffer too small", "would block", "closed"}
	if e >= SidecarError(len(names)) {
		return "sidecar: unknown status"
	}
	return "sidecar: " + names[e]
}

func (e SidecarError) Is(target error) bool {
	return e == SidecarUnavailable && target == errors.ErrUnsupported
}

func sidecarStatus(status C.uint32_t) error {
	if status == 0 {
		return nil
	}
	return SidecarError(status)
}

// SidecarOptions selects a declared helper by name. Core enforces the
// manifest's argument and environment policy. No shell is involved.
type SidecarOptions struct {
	Name string            `json:"name"`
	Args []string          `json:"args,omitempty"`
	Env  map[string]string `json:"env,omitempty"`
}

type SidecarStream uint32

const (
	SidecarStdin  SidecarStream = 0
	SidecarStdout SidecarStream = 1
	SidecarStderr SidecarStream = 2
)

type SidecarExitKind uint32

const (
	SidecarExited  SidecarExitKind = 1
	SidecarSignal  SidecarExitKind = 2
	SidecarStopped SidecarExitKind = 3
	SidecarUnknown SidecarExitKind = 4
)

// SidecarExit reports termination separately from launch and I/O errors.
type SidecarExit struct {
	Kind SidecarExitKind
	Code uint32
}

// Sidecar refers to one launch. Core owns its process and bounded buffers.
// Drain both outputs during execution, then through SidecarClosed after exit.
// Call Release once when finished, even after cancellation or normal exit.
type Sidecar struct {
	id                                C.uint64_t
	read, write, ready                unsafe.Pointer
	closeInput, wait, cancel, release unsafe.Pointer
}

func (o SidecarOptions) payload() ([]byte, error) {
	// encoding/json silently replaces malformed UTF-8. Never change a user's
	// arguments or environment keys on the way to the process.
	const limit = 64 << 10
	remaining := limit
	valid := func(s string) bool {
		remaining -= len(s)
		return remaining >= 0 && utf8.ValidString(s) && !strings.ContainsRune(s, 0)
	}
	if o.Name == "" || !valid(o.Name) || len(o.Args) > 1024 || len(o.Env) > 256 {
		return nil, SidecarInvalidArgument
	}
	for _, arg := range o.Args {
		if !valid(arg) {
			return nil, SidecarInvalidArgument
		}
	}
	for name, value := range o.Env {
		if !valid(name) || !valid(value) {
			return nil, SidecarInvalidArgument
		}
	}
	payload, err := json.Marshal(o)
	if err != nil || len(payload) > limit {
		return nil, SidecarInvalidArgument
	}
	return payload, nil
}

// StartSidecar launches synchronously. Call it from a worker goroutine. An older or incomplete Core
// returns SidecarUnavailable before launching anything.
func (c *Core) StartSidecar(options SidecarOptions) (*Sidecar, error) {
	if c == nil || c.lib == nil {
		return nil, SidecarUnavailable
	}
	payload, err := options.payload()
	if err != nil {
		return nil, err
	}
	// Resolve only on demand. Never launch unless cleanup is available.
	start := lookupLibrarySymbol(c.lib, "electrobunSidecarStart")
	s := &Sidecar{
		ready:      lookupLibrarySymbol(c.lib, "electrobunSidecarReady"),
		read:       lookupLibrarySymbol(c.lib, "electrobunSidecarRead"),
		write:      lookupLibrarySymbol(c.lib, "electrobunSidecarWrite"),
		closeInput: lookupLibrarySymbol(c.lib, "electrobunSidecarCloseInput"),
		wait:       lookupLibrarySymbol(c.lib, "electrobunSidecarWait"),
		cancel:     lookupLibrarySymbol(c.lib, "electrobunSidecarCancel"),
		release:    lookupLibrarySymbol(c.lib, "electrobunSidecarRelease"),
	}
	if start == nil || s.read == nil || s.write == nil || s.ready == nil ||
		s.closeInput == nil || s.wait == nil || s.cancel == nil || s.release == nil {
		return nil, SidecarUnavailable
	}
	var id C.uint64_t
	status := C.eb_sidecar_start(start, (*C.uint8_t)(&payload[0]), C.uint32_t(len(payload)), &id)
	if err := sidecarStatus(status); err != nil {
		return nil, err
	}
	if id == 0 {
		return nil, SidecarFailed
	}
	s.id = id
	return s, nil
}

// ID identifies this instance, including after the process has exited.
func (s *Sidecar) ID() uint64 { return uint64(s.id) }

func sidecarTransferResult(result C.eb_transfer, capacity int) (int, error) {
	if err := sidecarStatus(result.status); err != nil {
		return 0, err
	}
	if result.used == 0 || int(result.used) > capacity {
		return 0, SidecarFailed
	}
	return int(result.used), nil
}

// ReadOutput attempts one nonblocking read. SidecarWouldBlock means no bytes
// are ready yet. SidecarClosed means this stream is fully drained.
func (s *Sidecar) ReadOutput(output SidecarStream, dst []byte) (int, error) {
	if s == nil || s.id == 0 {
		return 0, SidecarInvalidHandle
	}
	if (output != SidecarStdout && output != SidecarStderr) || len(dst) == 0 || uint64(len(dst)) > 1<<32-1 {
		return 0, SidecarInvalidArgument
	}
	return sidecarTransferResult(C.eb_sidecar_read(s.read, s.id, C.uint32_t(output), (*C.uint8_t)(&dst[0]), C.uint32_t(len(dst))), len(dst))
}

// WriteInput submits one prefix without blocking. Retain src[n:] for a later
// attempt. On SidecarWouldBlock, use WaitReady(SidecarStdin) on a worker.
func (s *Sidecar) WriteInput(src []byte) (int, error) {
	if s == nil || s.id == 0 {
		return 0, SidecarInvalidHandle
	}
	if len(src) == 0 || uint64(len(src)) > 1<<32-1 {
		return 0, SidecarInvalidArgument
	}
	return sidecarTransferResult(C.eb_sidecar_write(s.write, s.id, (*C.uint8_t)(&src[0]), C.uint32_t(len(src))), len(src))
}

// WaitReady blocks a worker goroutine until the stream is ready, closed or
// interrupted by cancellation, release or shutdown. It does not reserve
// bytes. Drain stdout and stderr on separate workers to avoid deadlocks.
func (s *Sidecar) WaitReady(stream SidecarStream) error {
	if s == nil || s.id == 0 {
		return SidecarInvalidHandle
	}
	if stream > SidecarStderr {
		return SidecarInvalidArgument
	}
	return sidecarStatus(C.eb_sidecar_ready(s.ready, s.id, C.uint32_t(stream)))
}

// CloseInput requests EOF after queued input drains.
func (s *Sidecar) CloseInput() error {
	if s == nil || s.id == 0 {
		return SidecarInvalidHandle
	}
	return sidecarStatus(C.eb_sidecar_control(s.closeInput, s.id))
}

// Wait makes one bounded wait. Zero checks immediately. Positive timeouts
// belong on a worker goroutine. Timeout returns SidecarWouldBlock.
func (s *Sidecar) Wait(timeoutMS uint32) (SidecarExit, error) {
	if s == nil || s.id == 0 {
		return SidecarExit{}, SidecarInvalidHandle
	}
	result := C.eb_sidecar_wait(s.wait, s.id, C.uint32_t(timeoutMS))
	if err := sidecarStatus(result.status); err != nil {
		return SidecarExit{}, err
	}
	kind := SidecarExitKind(result.kind)
	if kind < SidecarExited || kind > SidecarUnknown {
		return SidecarExit{}, SidecarFailed
	}
	return SidecarExit{Kind: kind, Code: uint32(result.code)}, nil
}

// Cancel requests forced termination, discarding buffered I/O.
func (s *Sidecar) Cancel() error {
	if s == nil || s.id == 0 {
		return SidecarInvalidHandle
	}
	return sidecarStatus(C.eb_sidecar_control(s.cancel, s.id))
}

// Release invalidates the handle, terminating a running child and joining
// its workers. Call on a worker goroutine. Core rejects stale handles.
func (s *Sidecar) Release() error {
	if s == nil || s.id == 0 {
		return SidecarInvalidHandle
	}
	return sidecarStatus(C.eb_sidecar_control(s.release, s.id))
}
