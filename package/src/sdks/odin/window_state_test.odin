package electrobun

import "core:math"
import "core:testing"

@(test)
placement_round_trip_preserves_normal_frame_and_maximize_intent :: proc(t: ^testing.T) {
	normal := Rect{-1010.5, -120, 900, 600}
	label := "editor/雪"
	_, empty := initWindowState("", normal)
	testing.expect(t, empty == .InvalidArgument)
	_, overflow := initWindowState(label, {max(f64), 0, max(f64), 1})
	testing.expect(t, overflow == .InvalidArgument)
	state, init := initWindowState(label, normal)
	testing.expect(t, init == .Ok)
	testing.expect(t, observeWindowState(&state, .Maximized, {0, 0, 1920, 1080}) == .Ok)
	testing.expect(t, observeWindowState(&state, .Minimized, {}) == .Ok)
	testing.expect(t, observeWindowState(&state, .Fullscreen, {}) == .Ok)
	data, encoded := encodeWindowState(state)
	testing.expect(t, encoded == .Ok)
	defer delete(data)
	_, mismatch := decodeWindowState("other", data)
	testing.expect(t, mismatch == .InvalidArgument)
	restored, decoded := decodeWindowState(label, data)
	testing.expect(t, decoded == .Ok && restored.maximized && restored.normalBounds == normal)
	testing.expect(t, observeWindowState(&restored, .Normal, {math.nan_f64(), 0, 800, 600}) == .InvalidArgument)
	testing.expect(t, restored.maximized)
	placed, fit := fitWindowState(restored, {0, 32, 800, 500})
	testing.expect(t, fit == .Ok && placed.maximized && placed.frame == Rect{0, 32, 800, 500})
	testing.expect(t, observeWindowState(&restored, .Normal, placed.frame) == .Ok)
	testing.expect(t, !restored.maximized && restored.normalBounds == placed.frame)
}

@(test)
placement_decodes_shared_schema_and_selects_current_work_area :: proc(t: ^testing.T) {
	input :: `{"schemaVersion":1,"label":"a","normalBounds":{"x":-20.5,"y":-600,"width":900,"height":600},"maximized":true}`
	state, decoded := decodeWindowState("a", transmute([]u8)string(input))
	testing.expect(t, decoded == .Ok)
	core := Core{allocator=context.allocator}
	displays := []Display{
		{isPrimary=true},
		{bounds={-1280, -80, 1280, 800}, workArea={-1280, -50, 1280, 770}, scaleFactor=1.5},
	}
	_, legacy := restoreWindowState(&core, state, displays)
	testing.expect(t, legacy == .Unavailable)
	core.symbols.electrobunBestDisplay = display_test_best
	placed, selected := restoreWindowState(&core, state, displays)
	testing.expect(t, selected == .Ok && placed.maximized && placed.frame == Rect{-900, -50, 900, 600})
	for bad in ([]string{
		input+"{}",
		`{"schemaVersion":2,"label":"a","normalBounds":{"x":0,"y":0,"width":1,"height":1},"maximized":true}`,
		`{"schemaVersion":1,"label":"a","normalBounds":{"x":0,"width":1,"height":1},"maximized":true}`,
		`{"schemaVersion":1,"label":"a","normalBounds":{"x":0,"y":0,"width":1,"height":1}}`,
		`{"schemaVersion":1,"label":"a","normalBounds":{"x":0,"y":0,"width":1,"height":1},"maximized":true`,
	}) {
		_, invalid := decodeWindowState("a", transmute([]u8)bad)
		testing.expect(t, invalid == .InvalidArgument)
	}
}
