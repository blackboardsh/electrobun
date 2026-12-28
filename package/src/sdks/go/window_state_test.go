//go:build cgo

package electrobun

import (
	"math"
	"strings"
	"testing"
)

func TestWindowStateObservations(t *testing.T) {
	label := "editor/雪"
	frame := NewRect(-1010.5, -120, 900, 600)
	s, err := NewWindowState(label, frame)
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []WindowMode{WindowMaximized, WindowMinimized, WindowFullScreen} {
		if err := s.Observe(mode, Rect{}); err != nil {
			t.Fatal(err)
		}
	}
	data, err := s.Encode()
	if err != nil {
		t.Fatal(err)
	}
	want := "{\"schemaVersion\":1,\"label\":\"editor/雪\",\"normalBounds\":{\"x\":-1010.5,\"y\":-120,\"width\":900,\"height\":600},\"maximized\":true}"
	if string(data) != want {
		t.Fatalf("portable schema: %s", data)
	}
	loaded, err := DecodeWindowState(label, data)
	if err != nil || loaded != s || !loaded.Maximized || loaded.NormalBounds != frame {
		t.Fatalf("round trip: %+v %v", loaded, err)
	}
	if err := loaded.Observe(WindowNormal, NewRect(0, 0, math.NaN(), 10)); err == nil || loaded != s {
		t.Fatalf("bad normal frame mutated state: %+v", loaded)
	}
	if err := loaded.Observe(WindowNormal, NewRect(0, 0, 400, 500)); err != nil || loaded.Maximized || loaded.NormalBounds.Width != 400 {
		t.Fatalf("restore normal: %+v %v", loaded, err)
	}
}

func TestWindowStateInvalidRecords(t *testing.T) {
	valid := NewRect(0, 0, 100, 100)
	for _, label := range []string{"", "bad\x00label", "\xff", strings.Repeat("é", 129)} {
		if _, err := NewWindowState(label, valid); err == nil {
			t.Fatal("invalid label")
		}
	}
	for _, frame := range []Rect{{}, NewRect(0, 0, 0.5, 100), NewRect(math.MaxFloat64, 0, math.MaxFloat64, 2), NewRect(0, math.Inf(-1), 50, 100)} {
		if _, err := NewWindowState("x", frame); err == nil {
			t.Fatalf("invalid bounds: %+v", frame)
		}
	}
	const record = "{\"schemaVersion\":1,\"label\":\"a\",\"normalBounds\":{\"x\":0,\"y\":0,\"width\":1,\"height\":1},\"maximized\":false}"
	if _, err := DecodeWindowState("b", []byte(record)); err == nil {
		t.Fatal("another window's label")
	}
	for _, bad := range []string{
		strings.Replace(record, "1,", "2,", 1),
		strings.Replace(record, "\"x\":0,", "", 1),
		strings.Replace(record, "\"x\":0", "\"x\":null", 1),
		strings.Replace(record, ",\"maximized\":false", "", 1),
		record + strings.Repeat(" ", 4096),
	} {
		if _, err := DecodeWindowState("a", []byte(bad)); err == nil {
			t.Fatal("invalid snapshot accepted")
		}
	}
}

func TestWindowStatePlacement(t *testing.T) {
	s, err := NewWindowState("editor", NewRect(-1010.5, -120, 900, 600))
	if err != nil {
		t.Fatal(err)
	}
	if p, err := s.Fit(NewRect(-1440, -340, 1440, 900)); err != nil || p.Frame != s.NormalBounds {
		t.Fatalf("unchanged: %+v %v", p, err)
	}
	s.Maximized = true
	if p, err := s.Fit(NewRect(0, 32, 800, 500)); err != nil || p.Frame != NewRect(0, 32, 800, 500) || !p.Maximized {
		t.Fatalf("removed monitor: %+v %v", p, err)
	}
	if p, err := s.Fit(NewRect(-1440, -320, 1200, 700)); err != nil || p.Frame != NewRect(-1140, -220, 900, 600) {
		t.Fatalf("shifted controls: %+v %v", p, err)
	}
	if _, err := s.Fit(Rect{}); err == nil {
		t.Fatal("invalid work area")
	}
	c := loadCoreFixture(t, false, windowDisplayFixture)
	s.NormalBounds = NewRect(-49, 102, 30, 40)
	displays := []Display{{}, {Bounds: NewRect(-50, 100, 400, 500), ScaleFactor: 1.5, IsPrimary: true, WorkArea: NewRect(-48, 120, 400, 400)}}
	if p, err := s.Restore(c, displays); err != nil || p.Frame != NewRect(-48, 120, 30, 40) || !p.Maximized {
		t.Fatalf("restore: %+v %v", p, err)
	}
	if _, err := s.Restore(c, nil); err != DesktopUnavailable {
		t.Fatalf("no monitor: %v", err)
	}
}
