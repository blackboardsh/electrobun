//go:build cgo

package electrobun

import (
	"errors"
	"math"
	"strings"
	"testing"
)

// Trigger simulated activations through webviewReload. No system tray needed.
const trayFixture = `
#include <stdint.h>
#include <string.h>
#include <math.h>
typedef void (*Click)(uint32_t,const char*);
static Click legacy, clicks[3];
static uint32_t trigger;
static bool menu, hidden;
FIXTURE_EXPORT uint32_t createTray(const char* title,const char* image,bool tpl,uint32_t w,uint32_t h,Click handler){
	legacy=handler;
	return 1;
}
FIXTURE_EXPORT void removeTray(uint32_t id) {} // keep callback to exercise stale deliveries
FIXTURE_EXPORT void hideTray(uint32_t id){ hidden=true; }
FIXTURE_EXPORT bool showTray(uint32_t id){ hidden=false;return true; }
FIXTURE_EXPORT uint32_t electrobunSetTrayClickHandler(uint32_t id,Click handler){
	if (id>2)return 6;
	if (trigger==4 && handler)return 8;
	clicks[id]=handler;
	return 0;
}
FIXTURE_EXPORT void webviewReload(uint32_t id){
	if(clicks[id]) {
		clicks[id](id,"{bad}");
		clicks[id](id,"{\"button\":2}");
		clicks[id](id,id==1?"{\"button\":2,\"modifiers\":13}":"{\"button\":3,\"modifiers\":2}");
	}
	if(legacy)legacy(id,"action");
}
FIXTURE_EXPORT uint32_t electrobunSetTrayMenuTrigger(uint32_t id,uint32_t mode){
	trigger=mode;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetTrayTooltip(uint32_t id,const char* text){
	if (id!=1)return 6;
	return text && (!*text || !strcmp(text,"文書")) ? 0 : 4;
}
FIXTURE_EXPORT uint32_t electrobunUpdateTrayMenu(uint32_t id,const char* text){
	if (!strcmp(text,"[]"))return 8;
	if (strcmp(text,"[{\"label\":\"Open\"}]"))return 4;
	menu=true;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunPopupTrayMenu(uint32_t id,uint32_t pos,double x,double y){
	if(hidden||!menu)return 1;
	return pos==2 ? ((x==-23.5 && y==4)?0:4) : ((!x&&!y)?0:4);
}
FIXTURE_EXPORT uint32_t electrobunGetTrayBounds(uint32_t id,double* rect){
	if(hidden)return 1;
	rect[0]=id==1?-20.5:NAN;rect[1]=-10;rect[2]=22;rect[3]=24;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunGetTrayPopupBounds(uint32_t id,double w,double h,double gap,double* rect){
	if(hidden)return 1;
	rect[0]=-123;rect[1]=gap+14;rect[2]=w;rect[3]=h;
	return 0;
}
`

func mockTrayCore(t *testing.T) *Core {
	t.Helper()
	c := loadCoreFixture(t, false, trayFixture, "createTray", "removeTray", "hideTray", "showTray", "webviewReload")
	t.Cleanup(func() { c.detachTrayClicks(); setStatusItemHandler(nil) })
	return c
}

func TestTrayDetailedClicks(t *testing.T) {
	c := mockTrayCore(t)
	var legacy, first, second int
	id, err := c.CreateTray(TrayOptions{Handler: func(_ uint32, message string) {
		if message == "action" {
			legacy++
		}
	}})
	if err != nil || id != 1 {
		t.Fatal("creation")
	}
	handler := func(id uint32, click TrayClick) {
		switch id {
		case 1:
			if click != (TrayClick{Button: TrayButtonRight, Shift: true, Alt: true, Meta: true}) {
				t.Errorf("right: %+v", click)
			}
			first++
		case 2:
			if click != (TrayClick{Button: TrayButtonMiddle, Control: true}) {
				t.Errorf("middle: %+v", click)
			}
			second++
			if err := c.SetTrayClickHandler(id, nil); err != nil {
				t.Errorf("reentrant detach: %v", err)
			}
		}
	}
	if c.SetTrayClickHandler(1, handler) != nil || c.SetTrayClickHandler(2, handler) != nil || c.SetTrayMenuTrigger(1, TrayMenuManual) != nil {
		t.Fatal("attach")
	}
	if c.SetTrayClickHandler(1, func(uint32, TrayClick) { t.Error("invalid replacement") }) != DesktopWouldBlock {
		t.Fatal("rejection")
	}
	if c.ReloadWebview(1) != nil || c.ReloadWebview(2) != nil || c.ReloadWebview(2) != nil || first != 1 || second != 1 || legacy != 3 {
		t.Fatalf("callbacks %d %d %d", first, second, legacy)
	}
	if c.RemoveTray(1) != nil || c.ReloadWebview(1) != nil || first != 1 {
		t.Fatal("late click")
	}
	if c.SetTrayMenuTrigger(2, TrayMenuEither) != nil || c.SetTrayClickHandler(2, handler) != nil || c.StopEventLoop() != nil || c.ReloadWebview(2) != nil || second != 1 {
		t.Fatal("teardown")
	}
}

func TestTrayMenuAndBounds(t *testing.T) {
	c := mockTrayCore(t)
	if c.SetTrayTooltip(1, "文書") != nil || c.SetTrayTooltip(1, "") != nil || c.SetTrayTooltip(3, "") != DesktopInvalidHandle {
		t.Fatal("tooltip")
	}
	for _, text := range []string{"x\x00", "\xff", strings.Repeat("x", 4097)} {
		if c.SetTrayTooltip(1, text) != DesktopInvalidArgument {
			t.Fatal("invalid tooltip")
		}
	}
	if c.PopupTrayMenu(1, TrayMenuAtCursor, 0, 0) != DesktopUnavailable || c.UpdateTrayMenuJSON(1, `[{"label":"Open"}]`) != nil ||
		c.UpdateTrayMenuJSON(1, "[]") != DesktopWouldBlock || c.UpdateTrayMenuJSON(1, `[{"submenu":42}]`) != DesktopInvalidArgument {
		t.Fatal("live menu")
	}
	if c.SetTrayMenuTrigger(1, 5) != DesktopInvalidArgument || c.PopupTrayMenu(1, TrayMenuAtPoint, math.NaN(), 1) != DesktopInvalidArgument ||
		c.PopupTrayMenu(1, TrayMenuAtPoint, -23.5, 4) != nil || c.PopupTrayMenu(1, TrayMenuAtTray, math.Inf(1), 5) != nil {
		t.Fatal("popup")
	}
	if r, err := c.GetTrayBoundsLogical(1); err != nil || r != NewRect(-20.5, -10, 22, 24) {
		t.Fatalf("icon %+v %v", r, err)
	}
	if _, err := c.GetTrayBoundsLogical(2); err != DesktopFailed {
		t.Fatalf("malformed: %v", err)
	}
	if r, err := c.GetTrayPopupBounds(1, 350, 222, 3); err != nil || r != NewRect(-123, 17, 350, 222) {
		t.Fatalf("popup %+v %v", r, err)
	}
	if _, err := c.GetTrayPopupBounds(1, 350, 222, -1); err != DesktopInvalidArgument {
		t.Fatalf("gap: %v", err)
	}
	if c.HideTray(1) != nil || c.PopupTrayMenu(1, TrayMenuAtTray, 0, 0) != DesktopUnavailable {
		t.Fatal("hidden")
	}
	if _, err := c.GetTrayBoundsLogical(1); err != DesktopUnavailable {
		t.Fatalf("hidden bounds %v", err)
	}
	if c.ShowTray(1) != nil || c.PopupTrayMenu(1, TrayMenuAtCursor, 0, 0) != nil {
		t.Fatal("restored")
	}
}

func TestTrayOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, icon := c.GetTrayBoundsLogical(1)
	_, popup := c.GetTrayPopupBounds(1, 20, 40, 0)
	for _, err := range []error{icon, popup, c.SetTrayTooltip(1, "test"), c.SetTrayClickHandler(1, nil), c.SetTrayMenuTrigger(1, TrayMenuManual), c.PopupTrayMenu(1, TrayMenuAtTray, 0, 0), c.UpdateTrayMenuJSON(1, "[]")} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatalf("missing symbol: %v", err)
		}
	}
}
