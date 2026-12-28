//go:build cgo

package electrobun

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

// A real dynamically loaded C ABI with a 3-byte echo queue. The second
// instance can be cancelled independently. Handles deliberately exceed u32.
const sidecarFixture = `
#include <stdint.h>
#include <string.h>
#define FIRST UINT64_C(0x100000007)
static uint64_t next = FIRST;
static unsigned char queue[3];
static uint32_t queued;
static bool released[2], input_closed, cancelled, sent_error;
static bool stale(uint64_t id) { return id < FIRST || id >= next || released[id - FIRST]; }

FIXTURE_EXPORT uint32_t electrobunSidecarStart(const uint8_t* src, uint32_t n, uint64_t* id) {
    const char expected[] = "{\"name\":\"tool\",\"args\":[\"two words\",\"$HOME\"],\"env\":{\"LANG\":\"fr\"}}";
    if (n != sizeof(expected)-1 || memcmp(src, expected, n)) return 2;
    if (next >= FIRST + 2) return 4;
    *id = next++;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSidecarWrite(uint64_t id, const uint8_t* src, uint32_t n, uint32_t* used) {
    if (stale(id)) return 6;
    if (id != FIRST) return cancelled ? 3 : 8;
    if (input_closed) return 9;
    if (queued) return 8;
    queued = *used = n < sizeof(queue) ? n : sizeof(queue);
    memcpy(queue, src, queued);
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSidecarRead(uint64_t id, uint32_t output, uint8_t* dst, uint32_t n, uint32_t* used) {
    if (stale(id)) return 6;
    if (id != FIRST) return cancelled ? 3 : 8;
    if (output == 2 && !sent_error && n) {
        sent_error = true;
        *used = 1;
        dst[0] = '!';
        return 0;
    }
    if (output != 1 || !queued) return input_closed ? 9 : 8;
    *used = n < queued ? n : queued;
    memcpy(dst, queue, *used);
    queued -= *used;
    memmove(queue, queue + *used, queued);
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSidecarReady(uint64_t id, uint32_t stream) {
    if (stale(id)) return 6;
    if (id != FIRST) return cancelled ? 3 : 4;
    if (stream == 0 && !input_closed && !queued) return 0;
    if (stream == 1 && queued) return 0;
    if (stream == 2 && !sent_error) return 0;
    return input_closed ? 9 : 4;
}
FIXTURE_EXPORT uint32_t electrobunSidecarCloseInput(uint64_t id) {
    if (stale(id)) return 6;
    if (id != FIRST) return 5;
    input_closed = true;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSidecarWait(uint64_t id, uint32_t ms, uint32_t* kind, uint32_t* code) {
    if (stale(id)) return 6;
    if (id == FIRST && input_closed && ms == 123) { *kind = 1; *code = 11; return 0; }
    if (id == FIRST+1 && cancelled && ms == 0) { *kind = 2; *code = 9; return 0; }
    return 8;
}
FIXTURE_EXPORT uint32_t electrobunSidecarCancel(uint64_t id) {
    if (stale(id)) return 6;
    if (id != FIRST+1) return 5;
    cancelled = true;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunSidecarRelease(uint64_t id) {
    if (stale(id)) return 6;
    released[id-FIRST] = true;
    return 0;
}
`

func TestSidecarABI(t *testing.T) {
	c := loadCoreFixture(t, false, sidecarFixture)
	opts := SidecarOptions{Name: "tool", Args: []string{"two words", "$HOME"}, Env: map[string]string{"LANG": "fr"}}
	a, err := c.StartSidecar(opts)
	if err != nil {
		t.Fatal(err)
	}
	b, err := c.StartSidecar(opts)
	if err != nil {
		t.Fatal(err)
	}
	if a.ID() != 0x100000007 || b.ID() != a.ID()+1 {
		t.Fatalf("IDs %d, %d", a.ID(), b.ID())
	}
	if _, err := a.Wait(0); !errors.Is(err, SidecarWouldBlock) {
		t.Fatalf("wait %v", err)
	}
	if err := b.Cancel(); err != nil {
		t.Fatal(err)
	}
	if exit, err := b.Wait(0); err != nil || exit != (SidecarExit{SidecarSignal, 9}) {
		t.Fatalf("cancel %v %v", exit, err)
	}
	src := []byte{0, 255, 'x', 'y'}
	dst := make([]byte, 8)
	if _, err := b.ReadOutput(SidecarStdout, dst); !errors.Is(err, SidecarCancelled) {
		t.Fatalf("cancel read %v", err)
	}
	if err := b.WaitReady(SidecarStdout); !errors.Is(err, SidecarCancelled) {
		t.Fatalf("wait after cancel %v", err)
	}
	if err := b.Release(); err != nil {
		t.Fatal(err)
	}
	if n, err := a.ReadOutput(SidecarStdout, dst); n != 0 || !errors.Is(err, SidecarWouldBlock) {
		t.Fatalf("empty read %d %v", n, err)
	}
	if n, err := a.WriteInput(src); n != 3 || err != nil {
		t.Fatalf("partial write %d %v", n, err)
	}
	if n, err := a.WriteInput(src[3:]); n != 0 || !errors.Is(err, SidecarWouldBlock) {
		t.Fatalf("backpressure %d %v", n, err)
	}
	if err := a.WaitReady(SidecarStderr); err != nil {
		t.Fatal(err)
	}
	if n, err := a.ReadOutput(SidecarStderr, dst); n != 1 || err != nil || dst[0] != '!' {
		t.Fatalf("stderr %d %v", n, err)
	}
	if err := a.WaitReady(SidecarStdout); err != nil {
		t.Fatal(err)
	}
	if n, err := a.ReadOutput(SidecarStdout, dst); n != 3 || err != nil || !bytes.Equal(dst[:3], src[:3]) {
		t.Fatalf("stdout %d %v %v", n, dst, err)
	}
	if err := a.WaitReady(SidecarStdin); err != nil {
		t.Fatal(err)
	}
	if n, err := a.WriteInput(src[3:]); n != 1 || err != nil {
		t.Fatalf("retry %d %v", n, err)
	}
	if err := a.CloseInput(); err != nil {
		t.Fatal(err)
	}
	if _, err := a.WriteInput(src); !errors.Is(err, SidecarClosed) {
		t.Fatalf("after EOF %v", err)
	}
	if exit, err := a.Wait(123); exit != (SidecarExit{SidecarExited, 11}) || err != nil {
		t.Fatalf("exit %v %v", exit, err)
	}
	if n, err := a.ReadOutput(SidecarStdout, dst); n != 1 || err != nil || dst[0] != 'y' {
		t.Fatalf("drain %d %v", n, err)
	}
	if _, err := a.ReadOutput(SidecarStdout, dst); !errors.Is(err, SidecarClosed) {
		t.Fatalf("EOF %v", err)
	}
	if err := a.WaitReady(SidecarStdout); !errors.Is(err, SidecarClosed) {
		t.Fatalf("wait EOF %v", err)
	}
	if err := a.Release(); err != nil {
		t.Fatal(err)
	}
	if err := a.Release(); !errors.Is(err, SidecarInvalidHandle) {
		t.Fatalf("release again %v", err)
	}
	if _, err := a.Wait(0); !errors.Is(err, SidecarInvalidHandle) {
		t.Fatalf("stale wait %v", err)
	}
}

func TestSidecarLaunchValidation(t *testing.T) {
	opts := SidecarOptions{Name: "echo"}
	legacy := loadCoreFixture(t, false, `
#include <stdint.h>
FIXTURE_EXPORT uint32_t electrobunSidecarStart(const uint8_t* src, uint32_t n, uint64_t* id) { return 4; }
`)
	if _, err := legacy.StartSidecar(opts); !errors.Is(err, SidecarUnavailable) || !errors.Is(err, errors.ErrUnsupported) {
		t.Fatalf("incomplete ABI %v", err)
	}
	c := loadCoreFixture(t, false, sidecarFixture)
	if _, err := c.StartSidecar(opts); !errors.Is(err, SidecarDenied) {
		t.Fatalf("denied %v", err)
	}
	for _, o := range []SidecarOptions{
		{}, {Name: "tool", Args: []string{"bad\x00arg"}},
		{Name: "tool", Env: map[string]string{"LANG": "\xff"}},
		{Name: "tool", Args: []string{strings.Repeat("\n", 32768)}},
	} {
		if _, err := c.StartSidecar(o); !errors.Is(err, SidecarInvalidArgument) {
			t.Fatalf("invalid options %v", err)
		}
	}
}
