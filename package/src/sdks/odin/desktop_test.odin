package electrobun

import "core:dynlib"
import "core:encoding/json"
import "core:testing"

desktop_no_error :: proc "c" () -> cstring { return "" }

@(test)
desktop_operations_are_optional_on_older_core :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	_, list_err := listWindowIds(&core)
	_, read_err := clipboardReadPNG(&core)
	_, bounds_err := getWindowContentBounds(&core, 5)
	_, origin_err := getWindowContentOrigin(&core, 5)
	for err in ([]Error{list_err, read_err, bounds_err, origin_err,
		clipboardWritePNG(&core, nil), webviewFocus(&core, 5),
		setTrayMenuJson(&core, 8, "[]"), setTrayImage(&core, 8, ""),
		showNotificationWithOptions(&core, {}), setNotificationHandler(&core, nil)}) {
		testing.expect_value(t, err, Error.MissingCoreSymbol)
	}
	testing.expect_value(t, notificationCapabilities(&core), NotificationCapabilities{})
}

desktop_png_size: uintptr
desktop_png_written: bool
desktop_png_bytes :: "\x89PNG\r\n\x1a\n\x00\xff"

desktop_copy_png :: proc "c" (dest: [^]u8, size: uintptr) -> uintptr {
	if dest == nil && size == 0 { return desktop_png_size }
	if size != len(desktop_png_bytes) { return 0 }
	copy(dest[:len(desktop_png_bytes)], desktop_png_bytes)
	return size
}

desktop_write_png :: proc "c" (data: rawptr, size: u64) {
	desktop_png_written = string(([^]u8)(data)[:int(size)]) == desktop_png_bytes
}

@(test)
clipboard_owns_bytes_and_bounds_changed_png :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.electrobun_core_last_error = desktop_no_error
	core.symbols.clipboardCopyPNG = desktop_copy_png
	core.symbols.clipboardWriteImage = desktop_write_png
	desktop_png_size = 0
	empty, empty_err := clipboardReadPNG(&core)
	testing.expect(t, empty_err == .None && empty == nil)
	for invalid_size in ([]uintptr{7, CLIPBOARD_PNG_LIMIT+1, len(desktop_png_bytes)+1}) {
		desktop_png_size = invalid_size
		bad, err := clipboardReadPNG(&core)
		testing.expect(t, bad == nil && err == .InvalidPNG)
	}
	desktop_png_size = len(desktop_png_bytes)
	bytes, err := clipboardReadPNG(&core)
	testing.expect_value(t, err, Error.None)
	if err != .None { return }
	defer delete(bytes, core.allocator)
	testing.expect_value(t, string(bytes), desktop_png_bytes)
	desktop_png_written = false
	testing.expect_value(t, clipboardWritePNG(&core, bytes[1:]), Error.InvalidPNG)
	testing.expect(t, !desktop_png_written)
	testing.expect_value(t, clipboardWritePNG(&core, bytes), Error.None)
	testing.expect(t, desktop_png_written)
}

desktop_list_calls: int
desktop_list_ids :: proc "c" (ids: [^]u32, capacity: u32, count: ^u32) -> u32 {
	desktop_list_calls += 1
	count^ = capacity == 0 ? 1 : 2
	if capacity < count^ { return 7 }
	ids[0], ids[1] = 4, 9
	return 0
}

desktop_growing_ids :: proc "c" (_: [^]u32, capacity: u32, count: ^u32) -> u32 {
	count^ = capacity + 1
	return 7
}

desktop_content_size :: proc "c" (id: u32, w, h: ^f64) {
	if id == 9 { w^, h^ = 480.5, 350 }
}

desktop_content_origin :: proc "c" (id: u32, x, y: ^f64) {
	if id == 9 { x^, y^ = -17.5, 40 }
}

@(test)
window_list_retries_and_distinguishes_client_from_screen_coordinates :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.electrobun_core_last_error = desktop_no_error
	core.symbols.getWindowContentSize = desktop_content_size
	core.symbols.getWindowContentOrigin = desktop_content_origin
	core.symbols.electrobunListWindowIds = desktop_list_ids
	desktop_list_calls = 0
	ids, err := listWindowIds(&core)
	testing.expect_value(t, err, Error.None)
	if err != .None { return }
	defer delete(ids, core.allocator)
	testing.expect(t, len(ids) == 2 && ids[0] == 4 && ids[1] == 9)
	testing.expect_value(t, desktop_list_calls, 3)
	core.symbols.electrobunListWindowIds = desktop_growing_ids
	failed, growth_err := listWindowIds(&core)
	testing.expect(t, failed == nil && growth_err == .ElectrobunCoreFailure)
	registry := WindowRegistry{core = &core}
	bounds, bounds_err := getContentBounds({registry = &registry, id = 9})
	testing.expect_value(t, bounds_err, Error.None)
	testing.expect_value(t, bounds, Rect{width = 480.5, height = 350})
	origin, origin_err := getWindowContentOrigin(&core, 9)
	testing.expect_value(t, origin_err, Error.None)
	testing.expect_value(t, origin, Point{-17.5, 40})
	_, invalid := getWindowContentBounds(&core, 10)
	testing.expect_value(t, invalid, Error.ElectrobunCoreFailure)
}

desktop_click_handler: NotificationHandler
desktop_clicked: bool
desktop_notification: [1024]u8
desktop_notification_size: int

desktop_listen :: proc "c" (handler: NotificationHandler) -> bool {
	desktop_click_handler = handler
	return true
}

desktop_click :: proc "c" (id: u32, data: cstring) {
	desktop_clicked = id == 0 && string(data) == `{"id":"test"}`
}

desktop_notification_flags :: proc "c" () -> i32 { return 3 }

desktop_notify :: proc "c" (options: cstring) -> bool {
	desktop_notification_size = copy(desktop_notification[:], string(options))
	return desktop_notification_size == len(string(options))
}

@(test)
notifications_encode_metadata_and_detach_only_the_current_listener :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.notificationCapabilities = desktop_notification_flags
	core.symbols.setNotificationHandler = desktop_listen
	core.symbols.showNotificationWithOptions = desktop_notify
	testing.expect_value(t, notificationCapabilities(&core), NotificationCapabilities{true, true})
	request := defaultInteractiveNotificationOptions("test", "a \"quote\" ☺")
	request.data = json.Integer(42)
	testing.expect_value(t, showNotificationWithOptions(&core, request), Error.None)
	parsed, parse_err := json.parse_string(string(desktop_notification[:desktop_notification_size]), spec = .JSON)
	testing.expect_value(t, parse_err, json.Error.None)
	if parse_err != .None { return }
	defer json.destroy_value(parsed)
	obj := parsed.(json.Object)
	testing.expect_value(t, obj["title"].(json.String), request.title)
	testing.expect_value(t, obj["data"].(json.Float), f64(42))
	testing.expect(t, obj["showWhenFocused"].(json.Boolean))
	request.id = ""
	testing.expect_value(t, showNotificationWithOptions(&core, request), Error.InvalidNotification)
	request = defaultInteractiveNotificationOptions("test", "No data")
	testing.expect_value(t, showNotificationWithOptions(&core, request), Error.None)
	oversize := make([]u8, 65536)
	defer delete(oversize)
	for &ch in oversize { ch = 'x' }
	request.data = string(oversize)
	testing.expect_value(t, showNotificationWithOptions(&core, request), Error.InvalidNotification)
	cycle := make(json.Array, 1)
	defer delete(cycle)
	cycle[0] = cycle
	request.data = cycle
	testing.expect_value(t, showNotificationWithOptions(&core, request), Error.InvalidNotification)

	library_name := "libc.so.6"
	when ODIN_OS == .Darwin { library_name = "/usr/lib/libSystem.B.dylib" }
	when ODIN_OS == .Windows { library_name = "kernel32.dll" }
	old := core
	for handle in ([]^Core{&old, &core}) {
		lib, loaded := dynlib.load_library(library_name)
		testing.expect(t, loaded)
		if !loaded { return }
		handle.symbols.__handle = lib
		testing.expect_value(t, setNotificationHandler(handle, desktop_click), Error.None)
	}
	coreClose(&old)
	testing.expect(t, desktop_click_handler != nil)
	desktop_clicked = false
	if desktop_click_handler != nil { desktop_click_handler(0, `{"id":"test"}`) }
	testing.expect(t, desktop_clicked)
	coreClose(&core)
	testing.expect(t, desktop_click_handler == nil)
}

desktop_tray_callback: StatusItemHandler
desktop_tray_clicked: bool
desktop_create_tray :: proc "c" (_: cstring, _: cstring, _: bool, _: u32, _: u32, handler: StatusItemHandler) -> u32 {
	desktop_tray_callback = handler
	return 41
}
desktop_tray_click :: proc "c" (id: u32, action: cstring) {
	desktop_tray_clicked = id == 41 && string(action) == "open"
}
desktop_image_set, desktop_menu_set, desktop_view_focused: bool
desktop_tray_image :: proc "c" (id: u32, text: cstring) {
	desktop_image_set = id == 41 && string(text) == "icon new.png"
}
desktop_tray_menu :: proc "c" (id: u32, text: cstring) {
	desktop_menu_set = id == 41 && string(text) == `[{"label":"Open"}]`
}
desktop_focus :: proc "c" (id: u32) { desktop_view_focused = id == 93 }

@(test)
tray_replacement_and_view_focus_preserve_ids :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.electrobun_core_last_error = desktop_no_error
	core.symbols.createTray = desktop_create_tray
	core.symbols.setTrayImage = desktop_tray_image
	core.symbols.setTrayMenu = desktop_tray_menu
	core.symbols.webviewFocus = desktop_focus
	desktop_image_set, desktop_menu_set, desktop_view_focused = false, false, false
	id, err := createTrayWithHandler(&core, defaultTrayOptions("icon.png"), desktop_tray_click)
	testing.expect(t, id == 41 && err == .None)
	testing.expect_value(t, setTrayImage(&core, id, "bad\x00icon.png"), Error.InvalidTrayValue)
	testing.expect_value(t, setTrayMenuJson(&core, id, "[]\x00"), Error.InvalidTrayValue)
	testing.expect_value(t, setTrayImage(&core, id, "icon new.png"), Error.None)
	testing.expect_value(t, setTrayMenuJson(&core, 41, `[{"label":"Open"}]`), Error.None)
	testing.expect_value(t, webviewFocus(&core, 93), Error.None)
	desktop_tray_clicked = false
	if desktop_tray_callback != nil { desktop_tray_callback(id, "open") }
	testing.expect(t, desktop_image_set && desktop_menu_set && desktop_view_focused && desktop_tray_clicked)
}
