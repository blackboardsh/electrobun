//go:build cgo

package electrobun

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"testing"
)

const mockHostWebviews = `
#include <stdint.h>
#include <string.h>
FIXTURE_EXPORT void setNextWebviewAllowedProtocols(bool views, bool appData) {}
FIXTURE_EXPORT uint32_t createWebview(uint32_t window,uint32_t host,const char* renderer,const char* url,
	double x,double y,double width,double height,bool resize,const char* partition,
	uint32_t (*decide)(uint32_t,const char*),void (*event)(uint32_t,const char*,const char*),
	void (*bridge)(uint32_t,const char*),void (*rpc)(uint32_t,const char*),void (*internal)(uint32_t,const char*),
	const char* secret,const char* preload,const char* root,bool sandbox,bool transparent,bool passthrough,bool spell) {
	return window+100;
}
FIXTURE_EXPORT void webviewRemove(uint32_t id) {}
`

func mockHostCore(t *testing.T, fixture string) *Core {
	t.Helper()
	c := loadCoreFixture(t, false, mockHostWebviews+fixture, "setNextWebviewAllowedProtocols", "createWebview", "webviewRemove", "webviewReload")
	t.Cleanup(func() { invalidateWebviews(0) })
	for window := uint32(1); window <= 3; window++ {
		if id, err := c.CreateWebview(NewWebviewOptions(window, "views://app/index.html", Rect{})); err != nil || id != window+100 {
			t.Fatalf("create: %d %v", id, err)
		}
	}
	return c
}

const outputFixture = `
typedef struct {uint64_t token; uint32_t status; void (*wake)(uint64_t);} Output;
static Output outputs[104];
static uint64_t outputSerial = UINT64_C(0x9000000000000000);
static uint64_t document = UINT64_C(0xf000000000000001);
static uint32_t starts, wakes;
FIXTURE_EXPORT uint32_t electrobunWebviewOutputCapabilities(uint32_t id, uint32_t* flags) {
	if (!flags) return 5;
	// Fixture-only counters to detect unexpected starts and completion callbacks.
	if (id==103) { *flags=(starts<<16)|wakes; return 0; }
	*flags=55;
	return id==101 ? 0:6;
}
FIXTURE_EXPORT uint32_t electrobunStartWebviewOutput(uint32_t id,uint32_t kind,const char *path,const char* opts,void (*wake)(uint64_t),uint64_t *token){
	if (!wake || !token || id>103) return 5;
	if (kind==1 && (path || opts)) return 4;
	if (kind==2 && (!path || !strstr(path,"文.PDF") || !opts ||
		strcmp(opts,"{\"width\":612,\"height\":792,\"marginTop\":36,\"marginRight\":36,\"marginBottom\":36,\"marginLeft\":36}"))) return 4;
	if (kind==4 && (!path || !strstr(path,".png") || opts)) return 4;
	if (path && strstr(path,"exists")) return 2;
	Output* o=&outputs[id];
	if (o->token) return 8;
	starts++;
	o->token=*token=++outputSerial;
	o->status=(kind==2 || (path && strstr(path,"complete.png")))?0:8;
	o->wake=wake;
	if (!o->status) {wakes++; wake(*token);}
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadWebviewOutput(uint32_t id,uint64_t token){
	return outputs[id].token==token ? outputs[id].status:6;
}
FIXTURE_EXPORT uint32_t electrobunCancelWebviewOutput(uint32_t id,uint64_t token){
	Output* o=&outputs[id];
	if (o->token!=token) return 6;
	if (o->status==8){o->status=3; wakes++; o->wake(token);}
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReleaseWebviewOutput(uint32_t id,uint64_t token){
	Output* o=&outputs[id];
	if (o->token!=token) return 6;
	if (o->status==8) return 8;
	o->token=0;
	return 0;
}
FIXTURE_EXPORT void webviewReload(uint32_t id){
	if (id==102) document++;
	Output* o=&outputs[id];
	if (o->token) {o->status=0;wakes++;o->wake(o->token);}
}
`

func TestWebviewOutput(t *testing.T) {
	c := mockHostCore(t, outputFixture)
	flags, err := c.WebviewOutputCapabilities(101)
	if err != nil || flags != WebviewPrintDialog|WebviewPDF|WebviewSnapshotPNG|WebviewPDFPageSettings|WebviewPrintLaunchOnly {
		t.Fatalf("caps: %d %v", flags, err)
	}
	if flags, err := c.WebviewOutputCapabilities(999); flags != 0 || err != DesktopInvalidHandle {
		t.Fatalf("missing: %d %v", flags, err)
	}
	dir := t.TempDir()
	settings := &PageSettings{612, 792, 36, 36, 36, 36}
	pdf := filepath.Join(dir, "文.PDF")
	png := filepath.Join(dir, "snap.png")
	for _, bad := range []struct {
		kind WebviewOutput
		path string
		s    *PageSettings
		want error
	}{
		{WebviewPrintDialog, pdf, nil, DesktopInvalidArgument},
		{WebviewPDF, "relative.pdf", nil, DesktopInvalidArgument},
		{WebviewPDF, png, nil, DesktopInvalidArgument},
		{WebviewSnapshotPNG, png, settings, DesktopInvalidArgument},
		{WebviewPDF | WebviewPrintDialog, pdf, nil, DesktopInvalidArgument},
		{WebviewPDF, pdf, &PageSettings{Width: math.NaN(), Height: 792}, DesktopInvalidArgument},
		{WebviewPDF, pdf, &PageSettings{Width: 36, Height: 792, MarginLeft: 35.5}, DesktopInvalidArgument},
		{WebviewSnapshotPNG, filepath.Join(dir, "exists.png"), nil, DesktopDenied},
	} {
		if r, err := c.StartWebviewOutput(101, bad.kind, bad.path, bad.s); r != nil || err != bad.want {
			t.Fatalf("bad start %d: %v", bad.kind, err)
		}
	}
	r, err := c.StartWebviewOutput(101, WebviewPDF, pdf, settings)
	if err != nil || !channelReady(r.Done()) || r.Read() != nil || r.Cancel() != nil || r.Read() != nil {
		t.Fatalf("early completion: %v", err)
	}
	if _, err := c.StartWebviewOutput(101, WebviewPrintDialog, "", nil); err != DesktopWouldBlock {
		t.Fatalf("busy: %v", err)
	}
	if r.Release() != nil || r.Read() != DesktopInvalidHandle {
		t.Fatal("release")
	}
	start := func(id uint32) *WebviewOutputRequest {
		t.Helper()
		r, err := c.StartWebviewOutput(id, WebviewPrintDialog, "", nil)
		if err != nil || channelReady(r.Done()) || r.Read() != DesktopWouldBlock || r.Release() != DesktopWouldBlock {
			t.Fatalf("pending: %v", err)
		}
		return r
	}
	first, second := start(101), start(102)
	if first.Cancel() != nil || first.Cancel() != nil || !channelReady(first.Done()) || first.Read() != DesktopCancelled || first.Release() != nil || channelReady(second.Done()) {
		t.Fatal("cancel isolation")
	}
	if err := c.ReloadWebview(102); err != nil || !channelReady(second.Done()) || second.Read() != nil || second.Release() != nil {
		t.Fatal("late completion")
	}
	a, b, d := start(101), start(102), start(103)
	if err := c.RemoveWebview(101); err != nil || !channelReady(a.Done()) || a.Cancel() != DesktopInvalidHandle {
		t.Fatal("view teardown")
	}
	electrobunWindowCloseHandler(2)
	if !channelReady(b.Done()) || b.Read() != DesktopInvalidHandle || channelReady(d.Done()) {
		t.Fatal("parent teardown")
	}
	if err := c.StopEventLoop(); err != nil || !channelReady(d.Done()) || d.Read() != DesktopInvalidHandle {
		t.Fatal("shutdown")
	}
}

func TestWebviewOutputOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, caps := c.WebviewOutputCapabilities(1)
	_, start := c.StartWebviewOutput(1, WebviewPrintDialog, "", nil)
	if !errors.Is(caps, errors.ErrUnsupported) || !errors.Is(start, errors.ErrUnsupported) {
		t.Fatal("unexpected fallback")
	}
}

const guardedOutputFixture = `
FIXTURE_EXPORT uint32_t electrobunGetWebviewOutputDocument(uint32_t id, uint64_t *out){
	if (id==101) return 8;
	if (id==103) return 0; // Malformed success with zero ticket.
	if (id!=102) return 6;
	*out=document;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunStartWebviewOutputForDocument(uint32_t id,uint64_t captured,uint32_t kind,
	const char *path,const char* opts,void (*wake)(uint64_t),uint64_t *token){
	if (id==101) return 1; // Renderer has no guarded output.
	if (id!=102) return 6;
	if (!token || *token || !captured) return 5;
	if (captured!=document) return 3;
	return electrobunStartWebviewOutput(id,kind,path,opts,wake,token);
}
`

func TestWebviewOutputDocumentSaveAs(t *testing.T) {
	pdf := filepath.Join(t.TempDir(), "文.PDF")
	c := mockHostCore(t, outputFixture+guardedOutputFixture+fmt.Sprintf("\n#define DEST %q\n", pdf)+saveAsFixture)
	t.Cleanup(func() { invalidateSaveAs(0) })
	const id = 102
	document, err := c.GetWebviewOutputDocument(id)
	if err != nil || document != 0xf000000000000001 {
		t.Fatalf("capture: %#x %v", document, err)
	}
	for view, want := range map[uint32]error{101: DesktopWouldBlock, 103: DesktopFailed, 999: DesktopInvalidHandle} {
		if ticket, err := c.GetWebviewOutputDocument(view); ticket != 0 || err != want {
			t.Fatalf("capture %d: %#x %v", view, ticket, err)
		}
	}

	// Window 2's Save As fixture stays pending until the host accepts it.
	dialog, err := c.SaveAs(2, SaveAsOptions{Folder: filepath.Dir(pdf), Filename: filepath.Base(pdf)})
	if err != nil || saveAsReady(dialog) {
		t.Fatalf("open Save As: %v", err)
	}
	if err := c.ReloadWebview(id); err != nil {
		t.Fatal(err)
	}
	if err := c.SetWindowResizable(2, true); err != nil || !saveAsReady(dialog) {
		t.Fatalf("complete Save As: %v", err)
	}
	path, err := dialog.Read()
	if err != nil || path != pdf || dialog.Release() != nil {
		t.Fatalf("destination: %q %v", path, err)
	}
	settings := &PageSettings{612, 792, 36, 36, 36, 36}
	if r, err := c.StartWebviewOutputForDocument(id, document, WebviewPDF, path, settings); r != nil || err != DesktopCancelled {
		t.Fatalf("stale ticket: %v %v", r, err)
	}
	if _, err := os.Stat(pdf); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("stale output touched destination: %v", err)
	}
	if counts, err := c.WebviewOutputCapabilities(103); err != nil || counts != 0 {
		t.Fatalf("unexpected output starts/wakes: %#x %v", counts, err)
	}

	fresh, err := c.GetWebviewOutputDocument(id)
	if err != nil || fresh != document+1 {
		t.Fatalf("recapture: %#x %v", fresh, err)
	}
	r, err := c.StartWebviewOutputForDocument(id, fresh, WebviewPDF, path, settings)
	if err != nil || r.token != 0x9000000000000001 || !channelReady(r.Done()) || r.Read() != nil || r.Release() != nil {
		t.Fatalf("guarded PDF: %v", err)
	}
	if counts, err := c.WebviewOutputCapabilities(103); err != nil || counts != 1<<16|1 {
		t.Fatalf("expected one output and wake: %#x %v", counts, err)
	}
}

func TestWebviewOutputDocumentOptional(t *testing.T) {
	c := mockHostCore(t, outputFixture+guardedOutputFixture)
	png := filepath.Join(t.TempDir(), "capture.png")
	const ticket = 0xf000000000000001
	start := func(id uint32, doc uint64, want error) {
		t.Helper()
		if r, err := c.StartWebviewOutputForDocument(id, doc, WebviewSnapshotPNG, png, nil); r != nil || err != want {
			t.Fatalf("start: %v %v, wanted %v", r, err, want)
		}
	}
	start(102, 0, DesktopInvalidArgument)
	start(101, ticket, DesktopUnavailable)
	for _, name := range []string{
		"electrobunGetWebviewOutputDocument", "electrobunStartWebviewOutputForDocument",
		"electrobunReadWebviewOutput", "electrobunCancelWebviewOutput", "electrobunReleaseWebviewOutput",
	} {
		fn := c.symbols[name]
		delete(c.symbols, name)
		if doc, err := c.GetWebviewOutputDocument(102); doc != 0 || err != DesktopUnavailable {
			t.Fatalf("missing %s: %#x %v", name, doc, err)
		}
		start(102, ticket, DesktopUnavailable)
		c.symbols[name] = fn
	}
	if counts, err := c.WebviewOutputCapabilities(103); err != nil || counts != 0 {
		t.Fatalf("unexpected fallback: %#x %v", counts, err)
	}
	if err := c.RemoveWebview(102); err != nil {
		t.Fatal(err)
	}
	start(102, ticket, DesktopInvalidHandle)
}

func TestWebviewOutputDocumentGuardedOnly(t *testing.T) {
	// No legacy start symbol or user callbacks: guarded requests still need
	// per-view ownership and teardown tracking.
	c := mockHostCore(t, "#define electrobunStartWebviewOutput fixtureOutput\n"+outputFixture+guardedOutputFixture)
	document, err := c.GetWebviewOutputDocument(102)
	if err != nil {
		t.Fatal(err)
	}
	png := filepath.Join(t.TempDir(), "capture.png")
	if r, err := c.StartWebviewOutput(102, WebviewSnapshotPNG, png, nil); r != nil || err != DesktopUnavailable {
		t.Fatalf("legacy start unexpectedly available: %v", err)
	}
	if r, err := c.StartWebviewOutputForDocument(102, document, WebviewSnapshotPNG, png, &PageSettings{Width: 612, Height: 792}); r != nil || err != DesktopInvalidArgument {
		t.Fatalf("PNG accepted page settings: %v", err)
	}
	r, err := c.StartWebviewOutputForDocument(102, document, WebviewSnapshotPNG, filepath.Join(t.TempDir(), "complete.png"), nil)
	if err != nil || !channelReady(r.Done()) || r.Read() != nil || r.Release() != nil {
		t.Fatalf("guarded PNG: %v", err)
	}
	r, err = c.StartWebviewOutputForDocument(102, document, WebviewSnapshotPNG, png, nil)
	if err != nil || channelReady(r.Done()) || r.Read() != DesktopWouldBlock {
		t.Fatalf("pending PNG: %v", err)
	}
	if r.Cancel() != nil || !channelReady(r.Done()) || r.Read() != DesktopCancelled || r.Release() != nil {
		t.Fatal("guarded PNG cancellation")
	}
}
