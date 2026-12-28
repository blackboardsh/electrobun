//go:build cgo

package electrobun

import (
	"errors"
	"os"
	"runtime"
	"strings"
	"testing"
)

const resourceFixture = sandboxFixture + `
#define RID UINT64_C(9007199254740991)
static const char *event;
FIXTURE_EXPORT uint32_t electrobunInstallWebviewResources(uint32_t id,const char* origin,void (*wake)(uint32_t)){
	if(state!=1 || id!=42 || !wake)return 5;
	if(strcmp(origin,"views://app"))return 1;
	notify=wake;state=2;return 0;
}
FIXTURE_EXPORT void loadURLInWebView(uint32_t id,const char* url){
	if(state!=2||id!=42||strcmp(url,"views://app/index.html")){strcpy(fixture_error,"load failed");return;}
	event="{\"requestId\":9007199254740991,\"kind\":\"request\",\"path\":\"img/雪\",\"range\":\"bytes=3-5\"}";
	state=3;notify(id);
}
FIXTURE_EXPORT uint32_t electrobunReadWebviewResourceEvent(uint32_t id,uint8_t* dst,uint32_t cap,uint32_t* len){
	if(id!=42||!state)return 6;
	if(!event)return 8;
	*len=(uint32_t)strlen(event);
	if(cap<*len)return 7;
	memcpy(dst,event,*len);
	event=0;return 0;
}
FIXTURE_EXPORT uint32_t electrobunBeginWebviewResourceResponse(uint32_t id,uint64_t rid,uint32_t status,const char* mime,uint64_t total,uint64_t* offset,uint64_t* length){
	if(id!=42 || !offset || !length || offset==length || status!=200 || strcmp(mime,"image/png"))return 5;
	if(rid==3){*offset=total;*length=1;return 0;}
	if(rid==2 && !total){*offset=*length=0;return 0;}
	if(rid!=RID||total!=RID||state!=3)return 6;
	*offset=3;*length=3;state=4;return 0;
}
FIXTURE_EXPORT uint32_t electrobunWriteWebviewResource(uint32_t id,uint64_t rid,const uint8_t* data,uint32_t n){
	if(id!=42||rid!=RID||n!=3||data[0]!=255||data[1]!=0||data[2]!=1)return 5;
	if(state==4){
		event="{\"requestId\":9007199254740991,\"kind\":\"writable\"}";
		state=5;notify(id);return 8;
	}
	if(state!=5)return 9;
	state=6;return 0;
}
FIXTURE_EXPORT uint32_t electrobunCancelWebviewResource(uint32_t id,uint64_t rid){
	if(id!=42||rid!=3)return 6;
	event="{\"requestId\":3,\"kind\":\"cancelled\"}";
	notify(id);return 0;
}
`

func TestResourceWebview(t *testing.T) {
	c := loadCoreFixture(t, false, resourceFixture, "createWebview", "setNextWebviewAllowedProtocols", "loadURLInWebView", "webviewReload", "webviewRemove")
	t.Cleanup(func() { _ = c.RemoveWebview(42) })
	opts := NewWebviewOptions(2, "views://app/index.html", Rect{})
	opts.Renderer = RendererCEF
	var wakes int
	wake := func(id uint32) {
		if id == 42 {
			wakes++
		}
	}
	for _, url := range []string{"https://example.invalid", "views://app.evil/index", "views://app/__electrobun_resource/a"} {
		bad := opts
		bad.URL = url
		if _, err := c.CreateResourceWebview(bad, "views://app", wake); err != DesktopInvalidArgument {
			t.Fatalf("url: %v", err)
		}
	}
	bad := opts
	bad.URL = "views://unsupported/index"
	if _, err := c.CreateResourceWebview(bad, "views://unsupported", wake); err != DesktopUnavailable {
		t.Fatalf("install: %v", err)
	}
	bad.URL = "views://app/fail"
	if id, err := c.CreateResourceWebview(bad, "views://app", wake); id != 0 || err == nil {
		t.Fatal("failed load retained view")
	}
	id, err := c.CreateResourceWebview(opts, "views://app", wake)
	if id != 42 || err != nil || wakes != 1 {
		t.Fatalf("create: %d %v %d", id, err, wakes)
	}
	e, err := c.ReadWebviewResourceEvent(id)
	if err != nil || e.Kind != ResourceRequest || e.Path != "img/雪" || e.Range != "bytes=3-5" || e.RequestID != maxPolicyID {
		t.Fatalf("request: %+v %v", e, err)
	}
	if _, err := c.ReadWebviewResourceEvent(id); err != DesktopWouldBlock {
		t.Fatalf("empty: %v", err)
	}
	if _, err := c.BeginWebviewResourceResponse(id, e.RequestID, 416, "image/png", 0); err != DesktopInvalidArgument {
		t.Fatalf("reserved status: %v", err)
	}
	span, err := c.BeginWebviewResourceResponse(id, e.RequestID, 200, "image/png", maxPolicyID)
	if err != nil || span != (ResourceSpan{3, 3}) {
		t.Fatalf("range: %+v %v", span, err)
	}
	if c.WriteWebviewResource(id, e.RequestID, make([]byte, 65537)) != DesktopInvalidArgument {
		t.Fatal("oversize")
	}
	chunk := []byte{255, 0, 1}
	if c.WriteWebviewResource(id, e.RequestID, chunk) != DesktopWouldBlock || wakes != 2 {
		t.Fatal("backpressure")
	}
	ready, err := c.ReadWebviewResourceEvent(id)
	if err != nil || ready.Kind != ResourceWritable || ready.RequestID != e.RequestID || c.WriteWebviewResource(id, e.RequestID, chunk) != nil {
		t.Fatalf("retry: %+v %v", ready, err)
	}
	if span, err := c.BeginWebviewResourceResponse(id, 2, 200, "image/png", 0); err != nil || span.Length != 0 {
		t.Fatal("empty representation")
	}
	if _, err := c.BeginWebviewResourceResponse(id, 3, 200, "image/png", 2); err != DesktopFailed {
		t.Fatalf("invalid span: %v", err)
	}
	if event, err := c.ReadWebviewResourceEvent(id); err != nil || event.Kind != ResourceCancelled || event.RequestID != 3 {
		t.Fatal("cancel after bad range")
	}
	electrobunWindowCloseHandler(2)
	if c.ReloadWebview(id) != nil || wakes != 3 {
		t.Fatal("wake after teardown")
	}
}

func TestResourceWebviewOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, create := c.CreateResourceWebview(WebviewOptions{}, "", nil)
	_, read := c.ReadWebviewResourceEvent(1)
	_, begin := c.BeginWebviewResourceResponse(1, 1, 200, "text/plain", 0)
	for _, err := range []error{create, read, begin, c.WriteWebviewResource(1, 1, nil), c.CancelWebviewResource(1, 1)} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("unsupported: %v", err)
		}
	}
}

func TestReservedResourceRoutes(t *testing.T) {
	if _, err := os.Stat("../zig"); os.IsNotExist(err) {
		t.Skip("standalone SDK omits shared test vectors")
	}
	data, err := os.ReadFile("../zig/resource-routes.txt")
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.Lines(string(data)) {
		mode, path, _ := strings.Cut(strings.TrimSpace(line), " ")
		want := mode == "block" || mode == "fold" && (runtime.GOOS == "darwin" || runtime.GOOS == "windows")
		if reservedResourceRoute(path) != want {
			t.Errorf("reservedResourceRoute(%q): expected %v", path, want)
		}
	}
	// A bare host path is not a reserved route.
	if reservedResourceRoute("/") || !reservedResourceRoute("/.\\__electrobun_resource") {
		t.Fatal("unexpected root or separator handling")
	}
}
