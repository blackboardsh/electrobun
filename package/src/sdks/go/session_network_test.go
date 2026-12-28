//go:build cgo

package electrobun

import (
	"errors"
	"strings"
	"testing"
)

// These stubs compare bytes only. No engine is configured or network used.
const networkFixture = `
#include <stdint.h>
#include <string.h>
static int configured;
FIXTURE_EXPORT uint32_t electrobunConfigureSessionNetwork(const char *profile,const char *json){
	if(!strcmp(profile,"unsupported"))return 1;
	if(!strcmp(profile,"proxy"))return strcmp(json,"{\"proxy\":\"http://proxy.invalid:8080\"}")?4:0;
	if(strcmp(profile,"persist:demo-2"))return 5;
	if(configured)return 2;
	if(strcmp(json,"{\"rules\":[{\"origin\":\"https://example.invalid\",\"method\":\"GET\",\"action\":\"observe\"},{\"origin\":\"http://ads.invalid\",\"action\":\"block\"},{\"origin\":\"https://api.invalid\",\"action\":\"setHeader\",\"name\":\"X-Electrobun-Channel\",\"value\":\"beta.1\"}]}"))return 4;
	configured=1;return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadSessionNetwork(const char *profile,uint8_t* dst,uint32_t cap,uint32_t *len){
	if(!configured)return 8;
	if(!strcmp(profile,"overflow")){*len=cap+1;return 0;}
	const char* json=!strcmp(profile,"bad")?"{\"matches\":[9007199254740992]}":
		!strcmp(profile,"proxy")?"{\"matches\":[]}":"{\"matches\":[9007199254740991,null,0]}";
	*len=(uint32_t)strlen(json);
	if(!dst||cap<*len)return 7;
	memcpy(dst,json,*len);return 0;
}
`

func TestSessionNetwork(t *testing.T) {
	c := loadCoreFixture(t, false, networkFixture)
	name := "persist:demo-2"
	rules := []SessionNetworkRule{
		{Origin: "https://example.invalid", Method: "GET", Action: NetworkObserve},
		{Origin: "http://ads.invalid", Action: NetworkBlock},
		{Origin: "https://api.invalid", Action: NetworkSetHeader, Name: "X-Electrobun-Channel", Value: "beta.1"},
	}
	cfg := SessionNetworkConfig{Rules: rules}
	if _, err := c.ReadSessionNetwork(name); err != DesktopWouldBlock {
		t.Fatalf("busy: %v", err)
	}
	if c.ConfigureSessionNetwork("unsupported", cfg) != DesktopUnavailable || c.ConfigureSessionNetwork(name, cfg) != nil || c.ConfigureSessionNetwork(name, cfg) != DesktopDenied {
		t.Fatal("profile setup")
	}
	s, err := c.ReadSessionNetwork(name)
	if err != nil || len(s.Matches) != 3 || s.Matches[0] == nil || *s.Matches[0] != 1<<53-1 || s.Matches[1] != nil || s.Matches[2] == nil || *s.Matches[2] != 0 {
		t.Fatalf("counts: %+v %v", s, err)
	}
	if err := c.ConfigureSessionNetwork("proxy", SessionNetworkConfig{Proxy: "http://proxy.invalid:8080"}); err != nil {
		t.Fatal(err)
	}
	if s, err := c.ReadSessionNetwork("proxy"); err != nil || len(s.Matches) != 0 {
		t.Fatalf("empty: %+v %v", s, err)
	}
	for _, profile := range []string{"bad", "overflow"} {
		if _, err := c.ReadSessionNetwork(profile); err != DesktopFailed {
			t.Fatalf("malformed %s: %v", profile, err)
		}
	}
	for _, profile := range []string{"", "persist:", "system", "persist:private", "default", "A", "a\x00", "a/b", strings.Repeat("x", 49)} {
		if _, err := c.ReadSessionNetwork(profile); err != DesktopInvalidArgument {
			t.Fatalf("profile: %v", err)
		}
	}
	for _, bad := range []SessionNetworkConfig{
		{}, {Proxy: "http://user@proxy.invalid:8080"}, {Rules: make([]SessionNetworkRule, 65)},
		{Rules: []SessionNetworkRule{{Origin: rules[1].Origin, Action: NetworkSetHeader, Name: rules[2].Name, Value: "a"}}},
		{Rules: []SessionNetworkRule{{Origin: rules[2].Origin, Action: NetworkSetHeader, Name: "Authorization", Value: "a"}}},
		{Rules: []SessionNetworkRule{{Origin: rules[2].Origin, Action: NetworkSetHeader, Name: rules[2].Name, Value: "a\nb"}}},
		{Rules: []SessionNetworkRule{{Origin: rules[2].Origin, Method: "get", Action: NetworkObserve}}},
	} {
		if err := c.ConfigureSessionNetwork(name, bad); err != DesktopInvalidArgument {
			t.Fatalf("invalid config: %v", err)
		}
	}
}

func TestSessionNetworkOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, read := c.ReadSessionNetwork("demo")
	if !errors.Is(read, errors.ErrUnsupported) || !errors.Is(c.ConfigureSessionNetwork("demo", SessionNetworkConfig{}), errors.ErrUnsupported) {
		t.Fatal("unexpected fallback")
	}
}
