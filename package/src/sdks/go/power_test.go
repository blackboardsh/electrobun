//go:build cgo

package electrobun

import (
	"errors"
	"strings"
	"testing"
)

// In-memory ABI fixture only. No system notification or inhibitor calls.
const powerFixture = `
#include <stdint.h>
#include <string.h>
static void (*listener)(uint32_t,uint32_t,uint32_t,uint32_t);
static uint32_t mode;
static uint64_t slots[3];
static uint64_t token=UINT64_C(0x9000000000000000);
FIXTURE_EXPORT uint32_t electrobunGetPowerState(uint32_t* available,uint32_t* flags,uint32_t* percent){
	if(!available||!flags||!percent)return 5;
	*available=63; *flags=19; *percent=mode==5?101:0;
	return mode==6?2:0;
}
FIXTURE_EXPORT uint32_t electrobunSetPowerEventHandler(void (*wake)(uint32_t,uint32_t,uint32_t,uint32_t)){
	if(mode==6)return 1;
	listener=wake;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetWindowResizable(uint32_t id,bool enabled){
	mode=id;
	if(listener&&id<4)listener(id, id==1 ? 0 : 9,0,75);
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunAcquireSleepInhibitor(uint32_t kind,const char* reason,uint64_t* out){
	if(!out || kind>2 || !kind || !reason)return 5;
	if(!strcmp(reason,"zero"))return 0;
	if(strcmp(reason,"Export 文書"))return 2;
	if(slots[kind])return 8;
	slots[kind]=*out=++token;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReleaseSleepInhibitor(uint64_t id){
	for(int i=1;i<=2;i++)if(id && slots[i]==id){
		slots[i]=0;
		return i==2?4:0;
	}
	return 6;
}
FIXTURE_EXPORT uint32_t electrobunReleaseAllSleepInhibitors(void){
	if(listener)return 8;
	memset(slots,0,sizeof(slots));
	return 0;
}
`

func TestPowerStateAndInhibitors(t *testing.T) {
	c := loadCoreFixture(t, false, powerFixture)
	t.Cleanup(c.shutdownPower)
	emit := func(mode uint32) {
		t.Helper()
		if err := c.SetWindowResizable(mode, true); err != nil {
			t.Fatal(err)
		}
	}
	var seen []PowerEvent
	handler := func(e PowerEvent) { seen = append(seen, e) }
	emit(6)
	if err := c.SetPowerEventHandler(handler); err != DesktopUnavailable {
		t.Fatalf("failed registration: %v", err)
	}
	if s, err := c.GetPowerState(); err != DesktopDenied || s != (PowerState{}) {
		t.Fatalf("failed snapshot: %+v %v", s, err)
	}
	emit(5)
	if _, err := c.GetPowerState(); err != DesktopFailed {
		t.Fatalf("bad percent: %v", err)
	}
	emit(4)
	if err := c.SetPowerEventHandler(handler); err != nil {
		t.Fatal(err)
	}
	s, err := c.GetPowerState()
	if err != nil || s.OnExternalPower == nil || !*s.OnExternalPower || s.BatteryPresent == nil || !*s.BatteryPresent ||
		s.Charging == nil || *s.Charging || s.SessionLocked == nil || !*s.SessionLocked || s.BatteryPercent == nil || *s.BatteryPercent != 0 ||
		!s.SupportsSleepWake || len(seen) != 0 {
		t.Fatalf("initial snapshot %+v %v", s, err)
	}
	emit(0)
	emit(1)
	emit(2)
	emit(3)
	if len(seen) != 3 || seen[0].Kind != PowerStateChanged || seen[1].Kind != PowerWillSleep || seen[2].Kind != PowerDidWake ||
		seen[1].State != (PowerState{}) || seen[2].State.BatteryPercent == nil || *seen[2].State.BatteryPercent != 75 ||
		seen[0].State.SessionLocked != nil || seen[0].State.OnExternalPower == nil || *seen[0].State.OnExternalPower {
		t.Fatalf("edges: %+v", seen)
	}

	for _, reason := range []string{"", "\xff", "a\x00b", strings.Repeat("x", 256)} {
		if r, err := c.AcquireSleepInhibitor(PreventIdleSleep, reason); r != nil || err != DesktopInvalidArgument {
			t.Fatalf("reason: %v", err)
		}
	}
	if _, err := c.AcquireSleepInhibitor(3, "unknown"); err != DesktopInvalidArgument {
		t.Fatalf("kind: %v", err)
	}
	if _, err := c.AcquireSleepInhibitor(1, "zero"); err != DesktopFailed {
		t.Fatalf("token: %v", err)
	}
	acquire := func(kind SleepInhibitorKind) *SleepInhibitor {
		t.Helper()
		r, err := c.AcquireSleepInhibitor(kind, "Export 文書")
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	one, two := acquire(PreventIdleSleep), acquire(PreventIdleDisplayAndSystemSleep)
	if one.Release() != nil || one.Release() != DesktopInvalidHandle || two.Release() != DesktopFailed || two.Release() != DesktopInvalidHandle {
		t.Fatal("token ownership")
	}
	one = acquire(PreventIdleSleep)
	if err := c.StopEventLoop(); err != nil {
		t.Fatal(err)
	}
	emit(2)
	if one.Release() != DesktopInvalidHandle || len(seen) != 3 {
		t.Fatal("shutdown retained inhibitor or callback")
	}
}

func TestPowerOlderCore(t *testing.T) {
	for _, extra := range []string{"", `
#include <stdint.h>
FIXTURE_EXPORT uint32_t electrobunAcquireSleepInhibitor(uint32_t k,const char* r,uint64_t* t){return 4;}
FIXTURE_EXPORT uint32_t electrobunReleaseSleepInhibitor(uint64_t t){return 4;}
`} {
		c := loadCoreFixture(t, false, extra)
		_, get := c.GetPowerState()
		_, acquire := c.AcquireSleepInhibitor(PreventIdleSleep, "test")
		for _, err := range []error{get, acquire, c.SetPowerEventHandler(func(PowerEvent) {}), c.ReleaseAllSleepInhibitors()} {
			if !errors.Is(err, errors.ErrUnsupported) {
				t.Fatalf("unsupported: %v", err)
			}
		}
	}
}
