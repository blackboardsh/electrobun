//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
static uint32_t eb_network_configure(void* fn, const char *partition, const char *json) {
	return ((uint32_t (*)(const char*, const char*))fn)(partition,json);
}
static uint32_t eb_network_read(void* fn, const char *partition, uint8_t* dst, uint32_t cap, uint32_t* length) {
	return ((uint32_t (*)(const char*,uint8_t*,uint32_t,uint32_t*))fn)(partition,dst,cap,length);
}
*/
import "C"

import (
	"encoding/json"
	"strings"
	"unicode/utf8"
	"unsafe"
)

type SessionNetworkAction string

const (
	NetworkObserve   SessionNetworkAction = "observe"
	NetworkBlock     SessionNetworkAction = "block"
	NetworkSetHeader SessionNetworkAction = "setHeader"
)

// SessionNetworkRule matches one exact canonical HTTP(S) origin. Empty Method
// matches all methods. Only non-secret client/channel tags may be set on HTTPS.
type SessionNetworkRule struct {
	Origin string               `json:"origin"`
	Method string               `json:"method,omitempty"`
	Action SessionNetworkAction `json:"action"`
	Name   string               `json:"name,omitempty"`
	Value  string               `json:"value,omitempty"`
}

// SessionNetworkConfig applies rules in order, first match wins. Proxy must
// be an explicit http://host:port without credentials or bypass settings.
type SessionNetworkConfig struct {
	Proxy string               `json:"proxy,omitempty"`
	Rules []SessionNetworkRule `json:"rules,omitempty"`
}

// SessionNetworkSnapshot contains cumulative counts in rule order. A nil
// entry means no observation is available for that rule.
type SessionNetworkSnapshot struct {
	Matches []*uint64 `json:"matches"`
}

func validNetworkPartition(partition string) bool {
	name := strings.TrimPrefix(partition, "persist:")
	if len(name) == 0 || len(name) > 48 || name == "default" || name == "system" || name == "private" || name[0] < 'a' || name[0] > 'z' {
		return false
	}
	for _, ch := range name {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') {
			return false
		}
	}
	return true
}

func (r SessionNetworkRule) valid() bool {
	if len(r.Origin) > 280 || !validLaunchText(r.Origin) {
		return false
	}
	https := strings.HasPrefix(r.Origin, "https://")
	if !https && !strings.HasPrefix(r.Origin, "http://") {
		return false
	}
	switch r.Method {
	case "", "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS":
	default:
		return false
	}
	switch r.Action {
	case NetworkObserve, NetworkBlock:
		return r.Name == "" && r.Value == ""
	case NetworkSetHeader:
		if !https || (r.Name != "X-Electrobun-Client" && r.Name != "X-Electrobun-Channel") || len(r.Value) == 0 || len(r.Value) > 64 {
			return false
		}
		for _, ch := range r.Value {
			if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '.' || ch == '_' || ch == '-') {
				return false
			}
		}
		return true
	}
	return false
}

// ConfigureSessionNetwork sets an immutable profile before its first use by
// any native view or session operation. Core validates canonical origins and
// proxy syntax. On failure do not proceed with an unrestricted fallback.
func (c *Core) ConfigureSessionNetwork(partition string, config SessionNetworkConfig) error {
	fn := c.symbol("electrobunConfigureSessionNetwork")
	if fn == nil {
		return DesktopUnavailable
	}
	if !validNetworkPartition(partition) || len(config.Rules) > 64 || (len(config.Rules) == 0 && config.Proxy == "") {
		return DesktopInvalidArgument
	}
	if p := config.Proxy; p != "" {
		addr, ok := strings.CutPrefix(p, "http://")
		if !ok || len(p) > 280 || !validLaunchText(p) || strings.ContainsAny(addr, "/@?#\\") || !strings.Contains(addr, ":") {
			return DesktopInvalidArgument
		}
	}
	for _, rule := range config.Rules {
		if !rule.valid() {
			return DesktopInvalidArgument
		}
	}
	body, err := json.Marshal(config)
	if err != nil || len(body) > 32768 {
		return DesktopInvalidArgument
	}
	profile := C.CString(partition)
	defer C.free(unsafe.Pointer(profile))
	payload := C.CString(string(body))
	defer C.free(unsafe.Pointer(payload))
	return desktopResult(C.eb_network_configure(fn, profile, payload))
}

// ReadSessionNetwork returns aggregate match counts without exposing URLs,
// credentials or headers.
func (c *Core) ReadSessionNetwork(partition string) (SessionNetworkSnapshot, error) {
	var empty, snapshot SessionNetworkSnapshot
	fn := c.symbol("electrobunReadSessionNetwork")
	if fn == nil {
		return empty, DesktopUnavailable
	}
	if !validNetworkPartition(partition) {
		return empty, DesktopInvalidArgument
	}
	profile := C.CString(partition)
	defer C.free(unsafe.Pointer(profile))
	var data [2048]byte
	var length C.uint32_t
	if err := desktopResult(C.eb_network_read(fn, profile, (*C.uint8_t)(&data[0]), C.uint32_t(len(data)), &length)); err != nil {
		return empty, err
	}
	if length > C.uint32_t(len(data)) || !utf8.Valid(data[:length]) || json.Unmarshal(data[:length], &snapshot) != nil || snapshot.Matches == nil || len(snapshot.Matches) > 64 {
		return empty, DesktopFailed
	}
	for _, n := range snapshot.Matches {
		if n != nil && *n > 1<<53-1 {
			return empty, DesktopFailed
		}
	}
	return snapshot, nil
}
