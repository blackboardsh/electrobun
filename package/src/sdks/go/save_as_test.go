//go:build cgo

package electrobun

import (
	"errors"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const saveAsFixture = `
#include <stdint.h>
#include <string.h>
typedef void (*Wake)(uint64_t);
typedef struct { uint64_t token; uint32_t status; Wake wake; } Dialog;
static Dialog dialogs[16];
static uint64_t serial = UINT64_C(0x5341000000000001);
#ifndef DEST
#ifdef _WIN32
#define DEST "C:\\Documents\\résumé 文書.txt"
#else
#define DEST "/Documents/résumé 文書.txt"
#endif
#endif
FIXTURE_EXPORT uint32_t electrobunSaveAs(uint32_t id,const char *folder,const char *name,const char *ext,Wake wake,uint64_t *token) {
    if(!id || id>=16) return 6;
    Dialog *d=&dialogs[id];
    if(d->token) return 8;
    if(id==1 && (!folder[0] || strcmp(name,"résumé 文書.txt") || strcmp(ext,"txt,md,tar.gz,c++"))) return 5;
    if(id==7) return 2;
    if(id==8) return 0;
    d->wake=wake;
    d->token=*token=serial++;
    switch(id) {
        case 2: case 6: case 10: d->status=8; return 0;
        case 3: d->status=4; break;
        case 9: d->status=3; break;
        default: d->status=0;
    }
    wake(d->token);
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadSaveAs(uint32_t id,uint64_t token,uint8_t *dst,uint32_t cap,uint32_t *len) {
    const Dialog *d=&dialogs[id];
    if(!token||d->token!=token) return 6;
    if(d->status) return d->status;
    const char *path=id==5 ? "relative.txt" : DEST;
    *len=id==4 ? 131073 : (uint32_t)strlen(path);
    if(cap<*len) return 7;
    memcpy(dst,path,*len);
    if(id==11) (*len)--;
    if(id==12) dst[4]=0;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunCancelSaveAs(uint32_t id,uint64_t token) {
    Dialog *d=&dialogs[id];
    if(!token||d->token!=token) return 6;
    if(d->status==8) { d->status=3; d->wake(token); }
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReleaseSaveAs(uint32_t id,uint64_t token) {
    Dialog *d=&dialogs[id];
    if(!token||d->token!=token) return 6;
    if(d->status==8) return 8;
    d->token=0;
    return 0;
}
// Trigger a late response through a separate ABI call, without polling.
FIXTURE_EXPORT uint32_t electrobunSetWindowResizable(uint32_t id,bool accepted) {
    Dialog *d=&dialogs[id];
    if(!d->token) return 6;
    if(d->status==8) { d->status=accepted?0:3; d->wake(d->token); }
    return 0;
}
`

func saveAsReady(r *SaveAsRequest) bool {
	select {
	case <-r.Done():
		return true
	default:
		return false
	}
}

func loadSaveFixture(t *testing.T) *Core {
	t.Helper()
	c := loadCoreFixture(t, false, saveAsFixture)
	t.Cleanup(func() { invalidateSaveAs(0) })
	return c
}

func TestSaveAsEarlyAndLateDelivery(t *testing.T) {
	c := loadSaveFixture(t)
	want := "/Documents/résumé 文書.txt"
	if runtime.GOOS == "windows" {
		want = "C:\\Documents\\résumé 文書.txt"
	}
	opts := SaveAsOptions{Folder: filepath.Dir(want), Filename: filepath.Base(want), Extensions: []string{"txt", "md", "tar.gz", "c++"}}
	first, err := c.SaveAs(1, opts)
	if err != nil || !saveAsReady(first) {
		t.Fatalf("early wake: %v", err)
	}
	if _, err := c.SaveAs(1, opts); err != DesktopWouldBlock {
		t.Fatalf("overwrote unread result: %v", err)
	}
	second, err := c.SaveAs(2, SaveAsOptions{})
	if err != nil || saveAsReady(second) {
		t.Fatalf("pending: %v", err)
	}
	if path, err := second.Read(); err != DesktopWouldBlock || path != "" {
		t.Fatalf("pending read %q: %v", path, err)
	}
	if err := second.Release(); err != DesktopWouldBlock {
		t.Fatalf("pending release: %v", err)
	}
	delivered := make(chan error, 1)
	go func() { delivered <- c.SetWindowResizable(2, true) }()
	if err := <-delivered; err != nil || !saveAsReady(second) {
		t.Fatalf("late wake: %v", err)
	}
	for _, r := range []*SaveAsRequest{first, second} {
		if err := r.Cancel(); err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if path, err := r.Read(); path != want || err != nil {
				t.Fatalf("owned read %q: %v", path, err)
			}
		}
		if err := r.Release(); err != nil {
			t.Fatal(err)
		}
		if _, err := r.Read(); err != DesktopInvalidHandle {
			t.Fatalf("stale read: %v", err)
		}
		if err := r.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSaveAsCancelAndWindowTeardown(t *testing.T) {
	c := loadSaveFixture(t)
	r, err := c.SaveAs(2, SaveAsOptions{})
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := r.Cancel(); err != nil {
			t.Fatal(err)
		}
	}
	if path, err := r.Read(); !saveAsReady(r) || path != "" || err != DesktopCancelled {
		t.Fatalf("cancel: %v", err)
	}
	if err := r.Close(); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		next, err := c.SaveAs(2, SaveAsOptions{})
		if err != nil {
			t.Fatal(err)
		}
		if err := next.Close(); err != nil || !saveAsReady(next) {
			t.Fatalf("abandon: %v", err)
		}
	}
	pending, err := c.SaveAs(6, SaveAsOptions{})
	if err != nil {
		t.Fatal(err)
	}
	called := false
	registerWindowCallbacks(6, WindowCallbacks{Close: func(id uint32) { called = id == 6 && saveAsReady(pending) }})
	electrobunWindowCloseHandler(6)
	if _, err := pending.Read(); !called || err != DesktopInvalidHandle {
		t.Fatalf("window close: %v", err)
	}
	if err := c.SetWindowResizable(6, true); err != nil {
		t.Fatal(err)
	} // late wake after close
	other, err := c.SaveAs(10, SaveAsOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if err := c.StopEventLoop(); err != nil || !saveAsReady(other) {
		t.Fatalf("shutdown wake: %v", err)
	}
	if _, err := other.Read(); err != DesktopInvalidHandle {
		t.Fatalf("stale after shutdown: %v", err)
	}
}

func TestSaveAsErrorsAndBounds(t *testing.T) {
	c := loadSaveFixture(t)
	for _, opts := range []SaveAsOptions{
		{Folder: "relative"}, {Folder: "/a\x00b"}, {Filename: "name\x00.txt"}, {Filename: strings.Repeat("x", 256)},
		{Extensions: []string{"a,b"}}, {Extensions: []string{"png\x00csv"}}, {Extensions: make([]string, 33)},
	} {
		if r, err := c.SaveAs(2, opts); r != nil || err != DesktopInvalidArgument {
			t.Fatalf("bad options: %v", err)
		}
	}
	for id, want := range map[uint32]DesktopError{0: DesktopInvalidHandle, 7: DesktopDenied, 8: DesktopFailed} {
		for range 2 {
			if r, err := c.SaveAs(id, SaveAsOptions{}); r != nil || err != want {
				t.Fatalf("start %d: %v", id, err)
			}
		}
	}
	for id, want := range map[uint32]DesktopError{3: DesktopFailed, 4: DesktopFailed, 5: DesktopFailed, 9: DesktopCancelled, 11: DesktopFailed, 12: DesktopFailed} {
		r, err := c.SaveAs(id, SaveAsOptions{})
		if err != nil {
			t.Fatal(err)
		}
		if path, err := r.Read(); path != "" || err != want {
			t.Fatalf("read %d: %q %v", id, path, err)
		}
		if err := r.Release(); err != nil {
			t.Fatal(err)
		}
	}
	for _, missing := range []string{"electrobunSaveAs", "electrobunReadSaveAs", "electrobunCancelSaveAs", "electrobunReleaseSaveAs"} {
		saved := c.symbols[missing]
		delete(c.symbols, missing)
		if r, err := c.SaveAs(2, SaveAsOptions{}); r != nil || !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("missing %s: %v", missing, err)
		}
		c.symbols[missing] = saved
	}
}
