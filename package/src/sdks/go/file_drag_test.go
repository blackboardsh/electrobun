//go:build cgo

package electrobun

import (
	"errors"
	"runtime"
	"strings"
	"testing"
)

// Window 1 owns view 101. Deliberately use distinct IDs and tokens above
// JavaScript's integer range to catch accidental narrowing in the C bridge.
const fileDragFixture = `
#include <stdint.h>
#include <string.h>
#include <math.h>
#ifdef _WIN32
#define FIRST "C:\\文書 One"
#define SECOND "C:\\b.txt"
#else
#define FIRST "/文書 One"
#define SECOND "/b.txt"
#endif
typedef void (*DropWake)(uint32_t);
typedef void (*DragWake)(uint64_t);
typedef struct { uint32_t actions, remaining, result; DropWake drop; DragWake drag; uint64_t token, old; } View;
static View views[120];
static uint64_t next = UINT64_C(0x7000000000000001);
FIXTURE_EXPORT uint32_t createWGPUView(uint32_t w,double x,double y,double width,double height,bool a,bool b,bool c) {
    return w+100;
}
FIXTURE_EXPORT void removeWGPUView(uint32_t id) { memset(&views[id],0,sizeof(View)); }
FIXTURE_EXPORT uint32_t electrobunSetFileDrop(uint32_t id,uint32_t actions,DropWake wake) {
    if(id<=100 || id>=120) return 6;
    if(!wake != !actions) return 5;
    if(id==103 && actions==2) return 2;
    View *v=&views[id];
    v->actions=actions; v->remaining=2; v->drop=wake;
    if(wake){ wake(id); wake(id); }
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadFileDrop(uint32_t id,uint8_t *dst,uint32_t cap,uint32_t *length,double *x,double *y,uint32_t *action) {
    View *v=&views[id];
    if(!v->drop) return 6;
    if(!length||!x||!y||!action) return 5;
    if(!v->remaining) return 8;
    const char *path = id==105?"relative":v->remaining==2?FIRST:SECOND;
    *length=id==106?131073:(uint32_t)strlen(path);
    if(!dst||cap<*length) return 7;
    memcpy(dst,path,*length);
    *x=id==107?NAN:1.25;
    *y=v->remaining+0.5;
    *action=id==108?3:(v->actions&1)?1:2;
    --v->remaining;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunDragFiles(uint32_t id,const char *const *paths,uint32_t count,uint32_t actions,DragWake wake,uint64_t *token) {
    if(id<=100 || id>=120) return 6;
    if(!wake||count!=2||strcmp(paths[0],FIRST)||strcmp(paths[1],SECOND)) return 5;
    if(id==103) return 2;
    if(id==104) return 0;
    View *v=&views[id];
    if(v->token)return 8;
    v->token=*token=next++;
    v->drag=wake;
    v->result=id==101?1:id==105?3:0;
    if(v->result) wake(*token);
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadDragFiles(uint32_t id,uint64_t token,uint32_t *action) {
    View *v=&views[id];
    if(!token||token!=v->token)return 6;
    if(!v->result)return 8;
    if(v->result==4)return 3;
    *action=v->result;
    return 0;
}
FIXTURE_EXPORT uint32_t electrobunReleaseDragFiles(uint32_t id,uint64_t token) {
    View *v=&views[id];
    if(!token||token!=v->token)return 6;
    v->old=token; v->token=0; return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetWindowResizable(uint32_t id,bool accept) {
    View *v=&views[id];
    if(v->old) {v->drag(v->old); v->old=0;}
    else {v->result=accept?2:4; v->drag(v->token);}
    return 0;
}
`

func fileDragCore(t *testing.T) (*Core, []string) {
	t.Helper()
	c := loadCoreFixture(t, false, fileDragFixture, "createWGPUView", "removeWGPUView")
	t.Cleanup(func() { invalidateFileViews(0) })
	for w := uint32(1); w <= 8; w++ {
		id, err := c.CreateWGPUView(NewWGPUViewOptions(w, NewRect(0, 0, 100, 100)))
		if err != nil || id != w+100 {
			t.Fatalf("create view: %d %v", id, err)
		}
	}
	if runtime.GOOS == "windows" {
		return c, []string{"C:\\文書 One", "C:\\b.txt"}
	}
	return c, []string{"/文書 One", "/b.txt"}
}

func channelReady(ch <-chan struct{}) bool {
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

func TestFileDropRegistration(t *testing.T) {
	c, paths := fileDragCore(t)
	if _, err := c.SetFileDrop(1, FileCopy); err != DesktopInvalidHandle {
		t.Fatal("window ID accepted")
	}
	if _, err := c.SetFileDrop(101, 4); err != DesktopInvalidArgument {
		t.Fatal("move allowed")
	}
	s, err := c.SetFileDrop(101, FileCopy|FileLink)
	if err != nil || !channelReady(s.Wake()) || channelReady(s.Wake()) {
		t.Fatalf("inline wake coalescing: %v", err)
	}
	for i, path := range paths {
		e, err := s.Read()
		if err != nil || e.Path != path || e.X != 1.25 || e.Y != 2.5-float64(i) || e.Action != FileCopy {
			t.Fatalf("FIFO %d: %+v %v", i, e, err)
		}
	}
	if _, err := s.Read(); err != DesktopWouldBlock {
		t.Fatalf("empty: %v", err)
	}
	replacement, err := c.SetFileDrop(101, FileLink)
	if err != nil || !channelReady(replacement.Wake()) {
		t.Fatal(err)
	}
	select {
	case _, ok := <-s.Wake():
		if ok {
			t.Fatal("old wake left open")
		}
	default:
		t.Fatal("old wake was not closed")
	}
	if _, err := s.Read(); err != DesktopInvalidHandle {
		t.Fatal("old reader consumed new event")
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	if e, err := replacement.Read(); err != nil || e.Action != FileLink {
		t.Fatalf("stale detach: %+v %v", e, err)
	}
	if err := replacement.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := replacement.Read(); err != DesktopInvalidHandle {
		t.Fatal("detached reader accepted")
	}
	keep, err := c.SetFileDrop(103, FileCopy)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SetFileDrop(103, FileLink); err != DesktopDenied {
		t.Fatal(err)
	}
	if e, err := keep.Read(); err != nil || e.Action != FileCopy {
		t.Fatal("failed replacement revoked original")
	}
	for id := uint32(105); id <= 108; id++ {
		s, err := c.SetFileDrop(id, FileCopy)
		if err != nil {
			t.Fatal(err)
		}
		if e, err := s.Read(); err != DesktopFailed || e.Path != "" {
			t.Fatalf("malformed event %d: %+v %v", id, e, err)
		}
	}
}

func TestFileDragDelivery(t *testing.T) {
	c, paths := fileDragCore(t)
	r, err := c.DragFiles(101, paths, FileCopy|FileLink)
	if err != nil || !channelReady(r.Done()) {
		t.Fatalf("early wake: %v", err)
	}
	for range 2 {
		if a, err := r.Read(); err != nil || a != FileCopy {
			t.Fatalf("terminal read: %d %v", a, err)
		}
	}
	if err := r.Release(); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Read(); err != DesktopInvalidHandle {
		t.Fatal("released request read")
	}
	pending, err := c.DragFiles(102, paths, FileLink)
	if err != nil || channelReady(pending.Done()) {
		t.Fatal(err)
	}
	if _, err := pending.Read(); err != DesktopWouldBlock {
		t.Fatal(err)
	}
	if _, err := c.DragFiles(102, paths, FileLink); err != DesktopWouldBlock {
		t.Fatal("second concurrent drag")
	}
	if err := pending.Release(); err != nil || !channelReady(pending.Done()) {
		t.Fatal(err)
	}
	next, err := c.DragFiles(102, paths, FileLink)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(102, true); err != nil || channelReady(next.Done()) {
		t.Fatal("stale token woke new request")
	}
	completed := make(chan error, 1)
	go func() { completed <- c.SetWindowResizable(102, true) }()
	if err := <-completed; err != nil || !channelReady(next.Done()) {
		t.Fatal(err)
	}
	if a, err := next.Read(); err != nil || a != FileLink {
		t.Fatalf("action: %d %v", a, err)
	}
	if err := next.Release(); err != nil {
		t.Fatal(err)
	}
	cancel, err := c.DragFiles(106, paths, FileCopy)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(106, false); err != nil {
		t.Fatal(err)
	}
	if a, err := cancel.Read(); a != 0 || err != DesktopCancelled {
		t.Fatalf("cancel: %d %v", a, err)
	}
	if err := cancel.Release(); err != nil {
		t.Fatal(err)
	}
}

func TestFileDragInvalidation(t *testing.T) {
	c, paths := fileDragCore(t)
	for _, id := range []uint32{102, 106, 107} {
		in, err := c.SetFileDrop(id, FileCopy)
		if err != nil || !channelReady(in.Wake()) {
			t.Fatal(err)
		}
		out, err := c.DragFiles(id, paths, FileCopy)
		if err != nil {
			t.Fatal(err)
		}
		switch id {
		case 102:
			err = c.RemoveWGPUView(id)
		case 106:
			electrobunWindowCloseHandler(6)
		case 107:
			err = c.StopEventLoop()
		}
		if err != nil || !channelReady(in.Wake()) || !channelReady(out.Done()) {
			t.Fatalf("teardown %d: %v", id, err)
		}
		if _, err := in.Read(); err != DesktopInvalidHandle {
			t.Fatal("drop survived teardown")
		}
		if _, err := out.Read(); err != DesktopInvalidHandle {
			t.Fatal("drag survived teardown")
		}
	}
}

func TestFileDragRejectedStarts(t *testing.T) {
	c, paths := fileDragCore(t)
	for _, id := range []uint32{103, 104} {
		want := DesktopDenied
		if id == 104 {
			want = DesktopFailed
		}
		for range 2 {
			if r, err := c.DragFiles(id, paths, FileCopy); r != nil || err != want {
				t.Fatalf("%d: %v", id, err)
			}
		}
	}
	bad, err := c.DragFiles(105, paths, FileCopy)
	if err != nil {
		t.Fatal(err)
	}
	if a, err := bad.Read(); err != DesktopFailed || a != 0 {
		t.Fatalf("bad action %d: %v", a, err)
	}
	if err := bad.Release(); err != nil {
		t.Fatal(err)
	}
	long := paths[0] + strings.Repeat("x", 120<<10)
	for _, invalid := range [][]string{nil, make([]string, 65), {"relative"}, {paths[1] + "\x00x"}, {paths[1] + "\xff"}, {strings.Repeat("x", 131073)}, {long, long, long, long, long, long, long, long, long}} {
		if _, err := c.DragFiles(101, invalid, FileCopy); err != DesktopInvalidArgument {
			t.Fatalf("invalid paths: %v", err)
		}
	}
	for _, mask := range []FileAction{0, 4, 7} {
		if _, err := c.DragFiles(101, paths, mask); err != DesktopInvalidArgument {
			t.Fatal("invalid mask")
		}
	}
	legacy := loadCoreFixture(t, false, "")
	_, drop := legacy.SetFileDrop(101, FileCopy)
	_, drag := legacy.DragFiles(101, paths, FileLink)
	if !errors.Is(drop, errors.ErrUnsupported) || !errors.Is(drag, errors.ErrUnsupported) {
		t.Fatal("legacy Core")
	}
}
