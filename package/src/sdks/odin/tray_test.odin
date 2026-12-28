package electrobun

import "core:math"
import "core:testing"

// Private stubs only. No tray, native menu or UI event loop is created.
tray_test_handler: StatusItemHandler
tray_test_click: TrayClick
tray_test_changes: int

tray_test_set :: proc "c" (id: u32, callback: StatusItemHandler) -> u32 {
	if id != 51 { return 6 }
	tray_test_handler = callback
	return 0
}
tray_test_callback :: proc "c" (id: u32, payload: cstring) {
	if id == 51 {
		click, status := decodeTrayClick(string(payload))
		if status == .Ok { tray_test_click = click }
	}
}

@(test)
tray_click_decodes_borrowed_detail_and_modifiers :: proc(t: ^testing.T) {
	core: Core
	testing.expect(t, setTrayClickHandler(&core, 51, tray_test_callback) == .Unavailable)
	core.symbols.electrobunSetTrayClickHandler = tray_test_set
	testing.expect(t, setTrayClickHandler(&core, 51, tray_test_callback) == .Ok)
	testing.expect(t, tray_test_handler != nil)
	if tray_test_handler != nil { tray_test_handler(51, `{"button":2,"modifiers":13}`) }
	testing.expect(t, tray_test_click.button == .Right)
	testing.expect(t, tray_test_click.modifiers == TrayModifiers{.Shift, .Alt, .Meta})
	testing.expect(t, setTrayClickHandler(&core, 51, nil) == .Ok && tray_test_handler == nil)
	click, ok := decodeTrayClick(`{"modifiers":2,"button":0}`)
	testing.expect(t, ok == .Ok && click.button == .Unknown && .Control in click.modifiers)
	for wire in ([]string{
		`{"button":1,"modifiers":16}`, `{"button":-1,"modifiers":0}`, `{"button":4294967297,"modifiers":0}`,
		`{"button":1,"button":2}`, `{"button":true,"modifiers":0}`,
	}) {
		_, invalid := decodeTrayClick(wire)
		testing.expect(t, invalid == .InvalidArgument)
	}
}

@(test)
tray_tooltip_menu_and_explicit_popup :: proc(t: ^testing.T) {
	core := Core{allocator=context.allocator}
	testing.expect(t, setTrayTooltip(&core, 51, "") == .Unavailable)
	testing.expect(t, popupTrayMenu(&core, 51) == .Unavailable)
	tray_test_changes = 0
	core.symbols.electrobunSetTrayTooltip = proc "c" (id: u32, text: cstring) -> u32 {
		if id != 51 || text == nil { return 4 }
		tray_test_changes += 1
		return 0 if string(text) == "" || string(text) == "雪" else 5
	}
	core.symbols.electrobunUpdateTrayMenu = proc "c" (_: u32, menu: cstring) -> u32 {
		tray_test_changes += 1
		return 8 if string(menu) == "[]" else 5
	}
	core.symbols.electrobunSetTrayMenuTrigger = proc "c" (_: u32, trigger: u32) -> u32 {
		return 0 if trigger == 4 else 5
	}
	core.symbols.electrobunPopupTrayMenu = proc "c" (_: u32, mode: u32, x, y: f64) -> u32 {
		if mode == 2 { return 0 if x == -122.5 && y == -94 else 5 }
		return 1 if x == 0 && y == 0 else 5
	}
	testing.expect(t, setTrayTooltip(&core, 51, "雪") == .Ok)
	testing.expect(t, setTrayTooltip(&core, 51, "") == .Ok)
	testing.expect(t, setTrayTooltip(&core, 51, "x\x00") == .InvalidArgument)
	testing.expect(t, updateTrayMenuJson(&core, 51, "[]") == .WouldBlock)
	testing.expect(t, updateTrayMenuJson(&core, 51, "[]\x00") == .InvalidArgument && tray_test_changes == 3)
	testing.expect(t, setTrayMenuTrigger(&core, 51, .Manual) == .Ok)
	testing.expect(t, popupTrayMenu(&core, 51, .Cursor, {123, 456}) == .Unavailable)
	testing.expect(t, popupTrayMenu(&core, 51, .GlobalPoint, {-122.5, -94}) == .Ok)
	testing.expect(t, popupTrayMenu(&core, 51, .GlobalPoint, {math.nan_f64(), 0}) == .InvalidArgument)
}

@(test)
tray_reports_only_visible_logical_bounds :: proc(t: ^testing.T) {
	core: Core
	_, legacy := getTrayScreenBounds(&core, 51)
	testing.expect(t, legacy == .Unavailable)
	core.symbols.electrobunGetTrayBounds = proc "c" (id: u32, rect: ^Rect) -> u32 {
		rect^ = {-100.5, 89, 24, 20}
		return 0 if id == 51 else 1
	}
	core.symbols.electrobunGetTrayPopupBounds = proc "c" (id: u32, w, h, gap: f64, rect: ^Rect) -> u32 {
		if id != 51 || w != 420 || h != 310 || gap != 4 { return 6 }
		rect^ = {-420, 113, w, h}
		return 0
	}
	icon, visible := getTrayScreenBounds(&core, 51)
	testing.expect(t, visible == .Ok && icon == Rect{-100.5, 89, 24, 20})
	empty, hidden := getTrayScreenBounds(&core, 52)
	testing.expect(t, hidden == .Unavailable && empty == Rect{})
	popup, placed := getTrayPopupBounds(&core, 51, 420, 310, 4)
	testing.expect(t, placed == .Ok && popup == Rect{-420, 113, 420, 310})
	_, invalid := getTrayPopupBounds(&core, 51, 420, 310, -1)
	testing.expect(t, invalid == .InvalidArgument)
}
