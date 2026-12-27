//go:build cgo

package electrobun

import (
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
)

// This mock only transitions in memory. It never starts an engine, uses
// the network or opens the supplied path.
const downloadFixture = `
static void (*notify[104])(uint32_t);
static int attempt;
static const char *next;
FIXTURE_EXPORT uint32_t electrobunConfigureWebviewDownloads(uint32_t id,void (*wake)(uint32_t)) {
	if (!wake || id>103) return 5;
	if (id==102 && !attempt++) return 1;
	notify[id]=wake;
	if (id==101) {
		next="{\"webviewId\":101,\"downloadId\":4294967294,\"phase\":\"requested\",\"filename\":\"../unsafe\",\"url\":\"https://example.invalid\",\"totalBytes\":-1}";
		wake(id);
		wake(id);
	}
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadWebviewDownload(uint32_t id,uint8_t* dst,uint32_t cap,uint32_t* len) {
	if(id==102) { *len=cap+1; return 0; }
	if(id==103) next="{\"webviewId\":103,\"downloadId\":2,\"phase\":\"completed\",\"destinationPath\":\"relative\"}";
	if(!next) return 8;
	*len=(uint32_t)strlen(next);
	if(cap<*len) return 7;
	memcpy(dst,next,*len);
	next=0;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunControlWebviewDownload(uint32_t id,uint32_t download,uint32_t action,const char* path) {
	if (id!=101 || download!=(action==2?UINT32_MAX:UINT32_MAX-1)) return 6;
	if (action!=1 && path) return 5;
	switch(action){
	case 1:
		if (!path || strcmp(path,%q)) return 2;
		next=%q; break;
	case 2: next="{\"webviewId\":101,\"downloadId\":4294967295,\"phase\":\"cancelled\"}"; break;
	case 3: next="{\"webviewId\":101,\"downloadId\":4294967294,\"phase\":\"paused\",\"canResume\":true}"; break;
	case 4: next="{\"webviewId\":101,\"downloadId\":4294967294,\"phase\":\"progress\",\"receivedBytes\":9007199254740993}"; break;
	default:return 5;
	}
	notify[id](id);
	return 0;
}
static int complete;
FIXTURE_EXPORT void webviewReload(uint32_t id){
	next=complete++ ? "{\"webviewId\":101,\"downloadId\":4294967295,\"phase\":\"requested\",\"totalBytes\":-1}" : %q;
	notify[id](id);
}
`

func TestWebviewDownloads(t *testing.T) {
	path := filepath.Join(t.TempDir(), "文書 One")
	record := func(phase string) string {
		quoted, _ := json.Marshal(path)
		return fmt.Sprintf(`{"webviewId":101,"downloadId":4294967294,"phase":%q,"canPause":%t,"destinationPath":%s}`, phase, phase == "started", quoted)
	}
	c := mockHostCore(t, fmt.Sprintf(downloadFixture, path, record("started"), record("completed")))
	d, err := c.ConfigureWebviewDownloads(101)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.ConfigureWebviewDownloads(101); err != DesktopDenied {
		t.Fatalf("duplicate: %v", err)
	}
	expected := ^uint32(0) - 1
	read := func(phase DownloadPhase) WebviewDownload {
		t.Helper()
		if !channelReady(d.Wake()) || channelReady(d.Wake()) {
			t.Fatal("missing or duplicate wake")
		}
		ev, err := d.Read()
		if err != nil || ev.Phase != phase || ev.DownloadID != expected {
			t.Fatalf("event: %+v %v", ev, err)
		}
		if _, err := d.Read(); err != DesktopWouldBlock {
			t.Fatalf("empty: %v", err)
		}
		return ev
	}
	request := read(DownloadRequested)
	id := request.DownloadID
	if request.TotalBytes != -1 || request.Filename != "../unsafe" || request.DestinationPath != "" {
		t.Fatalf("request: %+v", request)
	}
	for _, bad := range []string{request.Filename, path + "\x00", path + strings.Repeat("x", maxDownloadPath)} {
		if err := d.Accept(id, bad); err != DesktopInvalidArgument {
			t.Fatalf("unsafe path: %v", err)
		}
	}
	if d.Cancel(0) != DesktopInvalidArgument || d.Cancel(1) != DesktopInvalidHandle || d.Accept(id, path+"other") != DesktopDenied {
		t.Fatal("control validation")
	}
	if err := d.Accept(id, path); err != nil {
		t.Fatal(err)
	}
	if ev := read(DownloadStarted); !ev.CanPause || ev.DestinationPath != path {
		t.Fatalf("start: %+v", ev)
	}
	if d.Pause(id) != nil || !read(DownloadPaused).CanResume {
		t.Fatal("pause")
	}
	if d.Resume(id) != nil || read(DownloadProgress).ReceivedBytes != 9007199254740993 {
		t.Fatal("resume")
	}
	if c.ReloadWebview(101) != nil || read(DownloadCompleted).DestinationPath != path {
		t.Fatal("completion")
	}
	expected++
	if c.ReloadWebview(101) != nil || d.Cancel(read(DownloadRequested).DownloadID) != nil {
		t.Fatal("cancel")
	}
	read(DownloadCancelled)
	if _, err := c.ConfigureWebviewDownloads(102); err != DesktopUnavailable {
		t.Fatalf("unsupported: %v", err)
	}
	a, err := c.ConfigureWebviewDownloads(102)
	if err != nil {
		t.Fatal(err)
	}
	b, err := c.ConfigureWebviewDownloads(103)
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []*WebviewDownloads{a, b} {
		if _, err := bad.Read(); err != DesktopFailed {
			t.Fatalf("malformed: %v", err)
		}
	}
	if c.RemoveWebview(101) != nil || c.ReloadWebview(101) != nil || d.Cancel(id) != DesktopInvalidHandle {
		t.Fatal("late wake or control")
	}
	electrobunWindowCloseHandler(2)
	if !channelReady(a.Wake()) || channelReady(b.Wake()) {
		t.Fatal("owner close")
	}
	if c.StopEventLoop() != nil {
		t.Fatal("stop")
	}
	for _, closed := range []*WebviewDownloads{a, b, d} {
		select {
		case _, ok := <-closed.Wake():
			if ok {
				t.Fatal("unexpected wake")
			}
		default:
			t.Fatal("open channel")
		}
		if _, err := closed.Read(); err != DesktopInvalidHandle {
			t.Fatalf("read after teardown: %v", err)
		}
	}
}

func TestWebviewDownloadsOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	if d, err := c.ConfigureWebviewDownloads(1); d != nil || !errors.Is(err, errors.ErrUnsupported) {
		t.Fatal("unexpected fallback")
	}
}
