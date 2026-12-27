//go:build cgo

package electrobun

import (
	"encoding/json"
	"math"
	"unicode/utf8"
)

// WindowMode describes a settled window. Skip intermediate transition frames.
type WindowMode uint8

const (
	WindowNormal WindowMode = iota
	WindowMaximized
	WindowMinimized
	WindowFullScreen
)

// WindowState stores only normal logical bounds and maximization. The app
// chooses a stable label, storage and when to save. No observers are installed.
type WindowState struct {
	Label        string `json:"label"`
	NormalBounds Rect   `json:"normalBounds"`
	Maximized    bool   `json:"maximized"`
}

func validWindowBounds(r Rect) bool {
	right, bottom := r.X+r.Width, r.Y+r.Height
	return r.Width >= 1 && r.Height >= 1 && !math.IsNaN(right) && !math.IsInf(right, 0) && !math.IsNaN(bottom) && !math.IsInf(bottom, 0)
}

func NewWindowState(label string, normalBounds Rect) (WindowState, error) {
	if len(label) == 0 || len(label) > 256 || !validLaunchText(label) || !validWindowBounds(normalBounds) {
		return WindowState{}, DesktopInvalidArgument
	}
	return WindowState{Label: label, NormalBounds: normalBounds}, nil
}

// Observe updates the saved frame only in normal mode. Minimize and full
// screen preserve both the previous normal frame and maximization flag.
func (s *WindowState) Observe(mode WindowMode, frame Rect) error {
	switch mode {
	case WindowNormal:
		if !validWindowBounds(frame) {
			return DesktopInvalidArgument
		}
		s.NormalBounds = frame
		s.Maximized = false
	case WindowMaximized:
		s.Maximized = true
	case WindowMinimized, WindowFullScreen:
	default:
		return DesktopInvalidArgument
	}
	return nil
}

// Encode returns a portable versioned JSON snapshot for DecodeWindowState.
func (s WindowState) Encode() ([]byte, error) {
	if _, err := NewWindowState(s.Label, s.NormalBounds); err != nil {
		return nil, err
	}
	return json.Marshal(struct {
		SchemaVersion int `json:"schemaVersion"`
		WindowState
	}{1, s})
}

// DecodeWindowState rejects another window's label, incomplete frames and
// unknown schema versions. Keep the app's default placement on error.
func DecodeWindowState(label string, data []byte) (WindowState, error) {
	if len(data) > 4096 || !utf8.Valid(data) {
		return WindowState{}, DesktopInvalidArgument
	}
	// Zero is a valid coordinate and false a valid flag. Require their fields
	// to be present even when their values equal Go's zero values.
	var record struct {
		SchemaVersion int    `json:"schemaVersion"`
		Label         string `json:"label"`
		NormalBounds  struct {
			X      *float64 `json:"x"`
			Y      *float64 `json:"y"`
			Width  *float64 `json:"width"`
			Height *float64 `json:"height"`
		} `json:"normalBounds"`
		Maximized *bool `json:"maximized"`
	}
	if json.Unmarshal(data, &record) != nil || record.SchemaVersion != 1 || record.Label != label || record.Maximized == nil {
		return WindowState{}, DesktopInvalidArgument
	}
	r := record.NormalBounds
	if r.X == nil || r.Y == nil || r.Width == nil || r.Height == nil {
		return WindowState{}, DesktopInvalidArgument
	}
	state, err := NewWindowState(label, NewRect(*r.X, *r.Y, *r.Width, *r.Height))
	if err != nil {
		return WindowState{}, err
	}
	state.Maximized = *record.Maximized
	return state, nil
}

// WindowPlacement is the normal frame to apply before optional maximization.
type WindowPlacement struct {
	Frame     Rect
	Maximized bool
}

// Fit keeps the entire window, including its controls, in the chosen work area.
func (s WindowState) Fit(area Rect) (WindowPlacement, error) {
	r := s.NormalBounds
	if !validWindowBounds(r) || !validWindowBounds(area) {
		return WindowPlacement{}, DesktopInvalidArgument
	}
	r.Width = min(r.Width, area.Width)
	r.Height = min(r.Height, area.Height)
	r.X = max(area.X, min(r.X, area.X+(area.Width-r.Width)))
	r.Y = max(area.Y, min(r.Y, area.Y+(area.Height-r.Height)))
	return WindowPlacement{Frame: r, Maximized: s.Maximized}, nil
}

// Restore chooses a monitor from a single GetAllDisplays snapshot using
// Core's overlap and nearest-display policy. All coordinates remain logical.
func (s WindowState) Restore(core *Core, displays []Display) (WindowPlacement, error) {
	index, err := core.BestDisplay(displays, s.NormalBounds)
	if err != nil {
		return WindowPlacement{}, err
	}
	return s.Fit(displays[index].WorkArea)
}
