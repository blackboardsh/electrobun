//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
#include <stdbool.h>
extern void electrobunGoWebviewRequestWake(uint32_t id);
static uint32_t eb_webview_policy(void* fn, uint32_t id, const char* policy, bool enabled) {
	return ((uint32_t (*)(uint32_t, const char*, void (*)(uint32_t)))fn)(id, policy, enabled ? electrobunGoWebviewRequestWake : 0);
}
static uint32_t eb_webview_reply(void* fn, uint32_t id, uint64_t request, bool success, const char* result) {
	return ((uint32_t (*)(uint32_t, uint64_t, bool, const char*))fn)(id, request, success, result);
}
*/
import "C"

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"slices"
	"strconv"
	"sync"
	"unicode/utf8"
	"unsafe"
)

type WebviewGrant string

const (
	WebviewCamera      WebviewGrant = "camera"
	WebviewMicrophone  WebviewGrant = "microphone"
	WebviewGeolocation WebviewGrant = "geolocation"
)

// WebviewPolicy allows named methods and browser permissions for one exact
// lowercase HTTPS or views:// origin. Grants still require normal OS consent.
// Core validates the origin and allowlists against the native implementation.
type WebviewPolicy struct {
	Origin  string         `json:"origin"`
	Methods []string       `json:"methods,omitempty"`
	Grants  []WebviewGrant `json:"grants,omitempty"`
}

// WebviewRequest is a native, top-frame request. Params remains untrusted
// application input. DocumentEpoch is local to the policy session.
type WebviewRequest struct {
	WebviewID     uint32          `json:"webviewId"`
	RequestID     uint64          `json:"requestId"`
	DocumentEpoch uint64          `json:"documentEpoch"`
	Origin        string          `json:"origin"`
	Method        string          `json:"method"`
	Params        json.RawMessage `json:"params"`
}

type policyView struct {
	origin  string
	methods []string
	wake    func(uint32)
}

//export electrobunGoWebviewRequestWake
func electrobunGoWebviewRequestWake(id C.uint32_t) {
	callbackMu.RLock()
	policy := webviewCallbackRegistry[uint32(id)].policy
	callbackMu.RUnlock()
	if policy != nil && policy.wake != nil {
		policy.wake(uint32(id))
	}
}

func (c *Core) hasWebviewPolicy() bool {
	return c.symbol("electrobunConfigureWebviewPolicy") != nil &&
		c.symbol("electrobunReadWebviewRequest") != nil &&
		c.symbol("electrobunReplyWebviewRequest") != nil
}

// CreatePolicyWebview starts an empty sandbox, installs an immutable policy,
// then navigates to options.URL. It never falls back to legacy bridges.
// With methods enabled, wake must post a drain to the app loop without
// blocking. It may fire before this call returns. RemoveWebview detaches it.
func (c *Core) CreatePolicyWebview(options WebviewOptions, policy WebviewPolicy, wake func(uint32)) (uint32, error) {
	if !c.hasWebviewPolicy() {
		return 0, DesktopUnavailable
	}
	if len(policy.Origin) > 280 || len(policy.Grants) > 3 || len(policy.Methods) > 64 ||
		(len(policy.Methods) == 0 && len(policy.Grants) == 0) || (len(policy.Methods) > 0 && wake == nil) {
		return 0, DesktopInvalidArgument
	}
	for _, method := range policy.Methods {
		if len(method) == 0 || len(method) > 64 {
			return 0, DesktopInvalidArgument
		}
	}
	for _, grant := range policy.Grants {
		switch grant {
		case WebviewCamera, WebviewMicrophone, WebviewGeolocation:
		default:
			return 0, DesktopInvalidArgument
		}
	}
	data, err := json.Marshal(policy)
	if err != nil || len(data) > 8192 {
		return 0, DesktopInvalidArgument
	}
	guard := webviewGuard{policy: &policyView{policy.Origin, slices.Clone(policy.Methods), wake}}
	return c.createSandboxWebview(options, guard, func(id uint32) error {
		body := C.CString(string(data))
		defer C.free(unsafe.Pointer(body))
		return desktopResult(C.eb_webview_policy(c.symbol("electrobunConfigureWebviewPolicy"), C.uint32_t(id), body, cbool(wake != nil)))
	})
}

type webviewGuard struct {
	policy       *policyView
	resourceWake func(uint32)
}

// Both privileged host services require installing native protection before
// the first navigation. Failure always retires the empty view.
func (c *Core) createSandboxWebview(options WebviewOptions, guard webviewGuard, install func(uint32) error) (uint32, error) {
	cb := options.Callbacks
	if options.HostWebviewID != 0 || options.Preload != "" || options.AllowedProtocols.AppData ||
		cb.HostBridge != nil || cb.BunBridge != nil || cb.InternalBridge != nil || cb.EventBridge != nil ||
		!validLaunchText(options.URL) {
		return 0, DesktopInvalidArgument
	}
	target := options.URL
	options.URL, options.Sandbox = "", true
	// Core creation requires a comma-separated 32-byte key even in a sandbox.
	if options.SecretKey == "" {
		var key [32]byte
		rand.Read(key[:])
		raw := make([]byte, 0, 128)
		for _, b := range key {
			raw = append(strconv.AppendUint(raw, uint64(b), 10), ',')
		}
		options.SecretKey = string(raw[:len(raw)-1])
	}
	id, err := c.CreateWebview(options)
	if err != nil {
		return 0, err
	}
	callbackMu.Lock()
	state, ok := webviewCallbackRegistry[id]
	if !ok {
		callbackMu.Unlock()
		return 0, DesktopInvalidHandle
	}
	state.webviewGuard = guard
	webviewCallbackRegistry[id] = state
	callbackMu.Unlock()
	err = install(id)
	if err == nil && target != "" {
		err = c.LoadURLInWebview(id, target)
	}
	if err != nil {
		if cleanup := c.RemoveWebview(id); cleanup != nil {
			return 0, errors.Join(err, cleanup)
		}
		return 0, err
	}
	return id, nil
}

type webviewRequestBuffer [65536]byte

var webviewRequestBuffers = sync.Pool{New: func() any { return new(webviewRequestBuffer) }}

// ReadWebviewRequest consumes one request. Drain until DesktopWouldBlock
// after each wake and after creation. A renderer loss requires a fresh view.
func (c *Core) ReadWebviewRequest(id uint32) (WebviewRequest, error) {
	var empty, req WebviewRequest
	if !c.hasWebviewPolicy() {
		return empty, DesktopUnavailable
	}
	if id == 0 {
		return empty, DesktopInvalidArgument
	}
	callbackMu.RLock()
	view := webviewCallbackRegistry[id].policy
	callbackMu.RUnlock()
	if view == nil {
		return empty, DesktopInvalidHandle
	}
	buf := webviewRequestBuffers.Get().(*webviewRequestBuffer)
	defer webviewRequestBuffers.Put(buf)
	if err := readWebviewJSON(c.symbol("electrobunReadWebviewRequest"), id, buf[:], &req); err != nil {
		return empty, err
	}
	if req.WebviewID != id || req.RequestID == 0 || req.RequestID > maxPolicyID || req.DocumentEpoch == 0 ||
		len(req.Params) == 0 || len(req.Params) > 32768 || req.Origin != view.origin || !slices.Contains(view.methods, req.Method) {
		return empty, DesktopFailed
	}
	return req, nil
}

const maxPolicyID = 1<<53 - 1

// ReplyWebviewRequest settles a request once. Navigation or removal may
// invalidate the request before delivery. Both success and error use JSON.
func (c *Core) ReplyWebviewRequest(id uint32, requestID uint64, success bool, result json.RawMessage) error {
	if !c.hasWebviewPolicy() {
		return DesktopUnavailable
	}
	if id == 0 || requestID == 0 || requestID > maxPolicyID || len(result) > 32768 || !utf8.Valid(result) || !json.Valid(result) {
		return DesktopInvalidArgument
	}
	text := C.CString(string(result))
	defer C.free(unsafe.Pointer(text))
	return desktopResult(C.eb_webview_reply(c.symbol("electrobunReplyWebviewRequest"), C.uint32_t(id), C.uint64_t(requestID), cbool(success), text))
}
