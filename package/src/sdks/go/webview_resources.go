//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
extern void electrobunGoResourceWake(uint32_t);
static uint32_t eb_resources(void* fn,uint32_t id,const char* origin) {
	return ((uint32_t(*)(uint32_t,const char*,void(*)(uint32_t)))fn)(id,origin,electrobunGoResourceWake);
}
typedef struct { uint64_t offset,length; uint32_t status; } eb_resource_result;
static eb_resource_result eb_resource_begin(void* fn,uint32_t id,uint64_t request,uint32_t status,const char* mime,uint64_t total) {
	eb_resource_result r={0};
	r.status=((uint32_t(*)(uint32_t,uint64_t,uint32_t,const char*,uint64_t,uint64_t*,uint64_t*))fn)(id,request,status,mime,total,&r.offset,&r.length);
	return r;
}
static uint32_t eb_resource_write(void* fn,uint32_t id,uint64_t request,const uint8_t* bytes,uint32_t n) {
	return ((uint32_t(*)(uint32_t,uint64_t,const uint8_t*,uint32_t))fn)(id,request,bytes,n);
}
static uint32_t eb_resource_cancel(void* fn,uint32_t id,uint64_t request) {
	return ((uint32_t(*)(uint32_t,uint64_t))fn)(id,request);
}
*/
import "C"

import (
	"net/url"
	"runtime"
	"strings"
	"unsafe"
)

type ResourceEventKind string

const (
	ResourceRequest   ResourceEventKind = "request"
	ResourceWritable  ResourceEventKind = "writable"
	ResourceCancelled ResourceEventKind = "cancelled"
)

// WebviewResourceEvent holds a request or a stream notification. Treat Path
// as an untrusted relative resource name, never as a filesystem path.
type WebviewResourceEvent struct {
	Kind      ResourceEventKind `json:"kind"`
	RequestID uint64            `json:"requestId"`
	Path      string            `json:"path"`
	Range     string            `json:"range"`
}

// ResourceSpan is the exact byte interval selected by Core for a response.
type ResourceSpan struct{ Offset, Length uint64 }

//export electrobunGoResourceWake
func electrobunGoResourceWake(id C.uint32_t) {
	callbackMu.RLock()
	wake := webviewCallbackRegistry[uint32(id)].resourceWake
	callbackMu.RUnlock()
	if wake != nil {
		wake(uint32(id))
	}
}

// Match CefWebviewResources::reserved for the initial navigation only.
// The browser lets ".." pop an empty segment in "a//..". Only leading
// empties can be ignored because CEF compares the first nonempty segment.
func reservedResourceRoute(path string) bool {
	const route = "__electrobun_resource"
	if strings.HasPrefix(path, "/"+route+"/") {
		return true
	}
	if i := strings.IndexAny(path, "?#"); i >= 0 {
		path = path[:i]
	}
	depth, reserved := 0, false
	for raw := range strings.SplitSeq(strings.ReplaceAll(path, "\\", "/"), "/") {
		if raw == "" && depth == 0 {
			continue
		}
		part, err := url.PathUnescape(raw)
		if err != nil {
			return false // Invalid paths remain subject to native URL validation.
		}
		switch part {
		case ".":
			continue
		case "..":
			depth = max(0, depth-1)
		default:
			if depth == 0 {
				if runtime.GOOS == "windows" || runtime.GOOS == "darwin" {
					part = strings.TrimRight(part, " .")
					reserved = len(part) == len(route) && strings.EqualFold(part, route)
				} else {
					reserved = part == route
				}
			}
			depth++
		}
	}
	return depth > 0 && reserved
}

// CreateResourceWebview installs a host stream provider for the reserved
// /__electrobun_resource/ route on one views:// origin. Wake must schedule a
// drain on the host loop without blocking and may fire before this returns.
// Current CEF support is limited to the first committed document. Create
// a new view for subsequent navigations. RemoveWebview cancels streams.
func (c *Core) CreateResourceWebview(options WebviewOptions, origin string, wake func(uint32)) (uint32, error) {
	fn := c.symbol("electrobunInstallWebviewResources")
	if fn == nil || c.symbol("electrobunReadWebviewResourceEvent") == nil || c.symbol("electrobunBeginWebviewResourceResponse") == nil || c.symbol("electrobunWriteWebviewResource") == nil || c.symbol("electrobunCancelWebviewResource") == nil {
		return 0, DesktopUnavailable
	}
	host, ok := strings.CutPrefix(origin, "views://")
	if !ok || len(host) == 0 || len(host) > 253 || wake == nil || !options.AllowedProtocols.Views ||
		!strings.HasPrefix(options.URL, origin+"/") || reservedResourceRoute(options.URL[len(origin):]) {
		return 0, DesktopInvalidArgument
	}
	for _, ch := range host {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '.') {
			return 0, DesktopInvalidArgument
		}
	}
	return c.createSandboxWebview(options, webviewGuard{resourceWake: wake}, func(id uint32) error {
		text := C.CString(origin)
		defer C.free(unsafe.Pointer(text))
		return desktopResult(C.eb_resources(fn, C.uint32_t(id), text))
	})
}

func validResourceID(id uint32, request uint64) bool {
	return id != 0 && request > 0 && request <= maxPolicyID
}

// ReadWebviewResourceEvent drains one event. Repeat until DesktopWouldBlock
// after creation and on every wake.
func (c *Core) ReadWebviewResourceEvent(id uint32) (WebviewResourceEvent, error) {
	var empty, event WebviewResourceEvent
	fn := c.symbol("electrobunReadWebviewResourceEvent")
	if fn == nil {
		return empty, DesktopUnavailable
	}
	if id == 0 {
		return empty, DesktopInvalidArgument
	}
	buf := webviewEventBuffers.Get().(*webviewEventBuffer)
	defer webviewEventBuffers.Put(buf)
	if err := readWebviewJSON(fn, id, buf[:], &event); err != nil {
		return empty, err
	}
	if !validResourceID(id, event.RequestID) {
		return empty, DesktopFailed
	}
	switch event.Kind {
	case ResourceRequest:
		if !validResourcePath(event.Path) || len(event.Range) > 64 || !validLaunchText(event.Range) {
			return empty, DesktopFailed
		}
	case ResourceWritable, ResourceCancelled:
		if event.Path != "" || event.Range != "" {
			return empty, DesktopFailed
		}
	default:
		return empty, DesktopFailed
	}
	return event, nil
}

func validResourcePath(path string) bool {
	if path == "" || len(path) > 4096 || strings.ContainsAny(path, "\\\x00") {
		return false
	}
	for part := range strings.SplitSeq(path, "/") {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	return true
}

// BeginWebviewResourceResponse declares the full representation. Core applies
// the requested range. A zero-length span completes without a write.
func (c *Core) BeginWebviewResourceResponse(id uint32, request uint64, status uint32, mime string, total uint64) (ResourceSpan, error) {
	fn := c.symbol("electrobunBeginWebviewResourceResponse")
	if fn == nil {
		return ResourceSpan{}, DesktopUnavailable
	}
	typ, sub, _ := strings.Cut(mime, "/")
	if !validResourceID(id, request) || total > maxPolicyID || (status != 200 && (status < 400 || status > 599 || status == 416)) ||
		len(mime) > 127 || typ == "" || sub == "" || strings.Contains(sub, "/") {
		return ResourceSpan{}, DesktopInvalidArgument
	}
	for _, ch := range mime {
		if ch < 33 || ch > 126 || ch == ';' {
			return ResourceSpan{}, DesktopInvalidArgument
		}
	}
	text := C.CString(mime)
	defer C.free(unsafe.Pointer(text))
	r := C.eb_resource_begin(fn, C.uint32_t(id), C.uint64_t(request), C.uint32_t(status), text, C.uint64_t(total))
	if err := desktopResult(r.status); err != nil {
		return ResourceSpan{}, err
	}
	span := ResourceSpan{uint64(r.offset), uint64(r.length)}
	if span.Offset > total || span.Length > total-span.Offset {
		_ = c.CancelWebviewResource(id, request)
		return ResourceSpan{}, DesktopFailed
	}
	return span, nil
}

// WriteWebviewResource sends a complete 1..65536-byte chunk. Retry that same
// chunk on ResourceWritable after DesktopWouldBlock. Stop at the span length.
func (c *Core) WriteWebviewResource(id uint32, request uint64, chunk []byte) error {
	fn := c.symbol("electrobunWriteWebviewResource")
	if fn == nil {
		return DesktopUnavailable
	}
	if !validResourceID(id, request) || len(chunk) == 0 || len(chunk) > 65536 {
		return DesktopInvalidArgument
	}
	return desktopResult(C.eb_resource_write(fn, C.uint32_t(id), C.uint64_t(request), (*C.uint8_t)(unsafe.SliceData(chunk)), C.uint32_t(len(chunk))))
}

// CancelWebviewResource aborts a request when the host cannot finish it.
func (c *Core) CancelWebviewResource(id uint32, request uint64) error {
	fn := c.symbol("electrobunCancelWebviewResource")
	if fn == nil {
		return DesktopUnavailable
	}
	if !validResourceID(id, request) {
		return DesktopInvalidArgument
	}
	return desktopResult(C.eb_resource_cancel(fn, C.uint32_t(id), C.uint64_t(request)))
}
