package electrobun

/*
#cgo linux LDFLAGS: -ldl
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

extern void electrobunWindowCloseHandler(uint32_t);
extern void electrobunWindowShouldCloseHandler(uint32_t);
extern void electrobunWindowMoveHandler(uint32_t, double, double);
extern void electrobunWindowResizeHandler(uint32_t, double, double, double, double);
extern void electrobunWindowFocusHandler(uint32_t);
extern void electrobunWindowBlurHandler(uint32_t);
extern void electrobunWindowKeyHandler(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
extern uint32_t electrobunDecideNavigationHandler(uint32_t, const char*);
extern void electrobunWebviewEventHandler(uint32_t, const char*, const char*);
extern void electrobunWebviewEventBridgeHandler(uint32_t, const char*);
extern void electrobunWebviewHostBridgeHandler(uint32_t, const char*);
extern void electrobunWebviewInternalBridgeHandler(uint32_t, const char*);
extern void electrobunStatusItemHandler(uint32_t, const char*);
extern void electrobunNotificationHandler(uint32_t, const char*);
extern void electrobunGlobalShortcutHandler(const char*);
extern void electrobunURLOpenHandler(const char*);
extern void electrobunAppReopenHandler(void);
extern void electrobunQuitRequestedHandler(void);

typedef void (*eb_window_close_cb)(uint32_t);
typedef void (*eb_window_move_cb)(uint32_t, double, double);
typedef void (*eb_window_resize_cb)(uint32_t, double, double, double, double);
typedef void (*eb_window_focus_cb)(uint32_t);
typedef void (*eb_window_blur_cb)(uint32_t);
typedef void (*eb_window_key_cb)(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
typedef uint32_t (*eb_decide_navigation_cb)(uint32_t, const char*);
typedef void (*eb_webview_event_cb)(uint32_t, const char*, const char*);
typedef void (*eb_webview_post_message_cb)(uint32_t, const char*);
typedef void (*eb_status_item_cb)(uint32_t, const char*);
typedef void (*eb_global_shortcut_cb)(const char*);
typedef void (*eb_url_open_cb)(const char*);
typedef void (*eb_app_reopen_cb)(void);
typedef void (*eb_quit_requested_cb)(void);

static void eb_window_close(uint32_t id) { electrobunWindowCloseHandler(id); }
static void eb_window_should_close(uint32_t id) { electrobunWindowShouldCloseHandler(id); }
static void eb_window_move(uint32_t id, double x, double y) { electrobunWindowMoveHandler(id, x, y); }
static void eb_window_resize(uint32_t id, double x, double y, double w, double h) { electrobunWindowResizeHandler(id, x, y, w, h); }
static void eb_window_focus(uint32_t id) { electrobunWindowFocusHandler(id); }
static void eb_window_blur(uint32_t id) { electrobunWindowBlurHandler(id); }
static void eb_window_key(uint32_t id, uint32_t key, uint32_t modifiers, uint32_t event_type, uint32_t characters) { electrobunWindowKeyHandler(id, key, modifiers, event_type, characters); }
static uint32_t eb_decide_navigation(uint32_t id, const char* url) { return electrobunDecideNavigationHandler(id, url); }
static void eb_webview_event(uint32_t id, const char* event_name, const char* detail) { electrobunWebviewEventHandler(id, event_name, detail); }
static void eb_webview_event_bridge(uint32_t id, const char* message) { electrobunWebviewEventBridgeHandler(id, message); }
static void eb_webview_host_bridge(uint32_t id, const char* message) { electrobunWebviewHostBridgeHandler(id, message); }
static void eb_webview_internal_bridge(uint32_t id, const char* message) { electrobunWebviewInternalBridgeHandler(id, message); }
static void eb_status_item(uint32_t id, const char* message) { electrobunStatusItemHandler(id, message); }
static void eb_global_shortcut(const char* accelerator) { electrobunGlobalShortcutHandler(accelerator); }
static void eb_url_open(const char* url) { electrobunURLOpenHandler(url); }
static void eb_app_reopen(void) { electrobunAppReopenHandler(); }
static void eb_quit_requested(void) { electrobunQuitRequestedHandler(); }

#ifdef _WIN32
static void* eb_dlopen(const char* path) { return (void*)LoadLibraryA(path); }
static void eb_dlclose(void* lib) { FreeLibrary((HMODULE)lib); }
static void* eb_dlsym(void* handle, const char* name) { return (void*)GetProcAddress((HMODULE)handle, name); }
static const char* eb_dlerror(void) {
	static char message[512];
	DWORD err = GetLastError();
	if (err == 0) return "unknown dynamic loader error";
	DWORD written = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, err, 0, message, sizeof(message), NULL);
	if (written == 0) return "unknown dynamic loader error";
	return message;
}
#else
static void* eb_dlopen(const char* path) { return dlopen(path, RTLD_NOW | RTLD_LOCAL); }
static void eb_dlclose(void* lib) { dlclose(lib); }
static void* eb_dlsym(void* handle, const char* name) { return dlsym(handle, name); }
static const char* eb_dlerror(void) { return dlerror(); }
#endif

typedef const char* (*eb_last_error_fn)(void);
static const char* eb_call_last_error(void* fn) { return ((eb_last_error_fn)fn)(); }

typedef int (*eb_run_main_thread_fn)(const char*, const char*, const char*, int);
static int eb_call_run_main_thread(void* fn, const char* identifier, const char* name, const char* channel, int argc) {
	return ((eb_run_main_thread_fn)fn)(identifier, name, channel, argc);
}

typedef bool (*eb_set_webview_host_transport_enabled_fn)(bool);
static bool eb_call_set_webview_host_transport_enabled(void* fn, bool enabled) {
    return ((eb_set_webview_host_transport_enabled_fn)fn)(enabled);
}

typedef bool (*eb_configure_webview_runtime_fn)(uint32_t, const char*, const char*);
static bool eb_call_configure_webview_runtime(void* fn, uint32_t rpc_port, const char* full_preload, const char* sandboxed_preload) {
	return ((eb_configure_webview_runtime_fn)fn)(rpc_port, full_preload, sandboxed_preload);
}

typedef uint32_t (*eb_get_window_style_fn)(bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool);
static uint32_t eb_call_get_window_style(void* fn, bool borderless, bool titled, bool closable, bool miniaturizable, bool resizable, bool unified_title_and_toolbar, bool full_screen, bool full_size_content_view, bool utility_window, bool doc_modal_window, bool nonactivating_panel, bool hud_window) {
	return ((eb_get_window_style_fn)fn)(borderless, titled, closable, miniaturizable, resizable, unified_title_and_toolbar, full_screen, full_size_content_view, utility_window, doc_modal_window, nonactivating_panel, hud_window);
}

typedef uint32_t (*eb_create_window_fn)(double, double, double, double, uint32_t, const char*, bool, const char*, bool, bool, bool, double, double, eb_window_close_cb, eb_window_move_cb, eb_window_resize_cb, eb_window_focus_cb, eb_window_blur_cb, eb_window_key_cb, eb_window_close_cb);
static uint32_t eb_call_create_window(void* fn, double x, double y, double width, double height, uint32_t style, const char* title_bar_style, bool transparent, const char* title, bool hidden, bool activate, bool centered, double traffic_x, double traffic_y, bool close_enabled, bool move_enabled, bool resize_enabled, bool focus_enabled, bool blur_enabled, bool key_enabled, bool should_close_enabled) {
	return ((eb_create_window_fn)fn)(x, y, width, height, style, title_bar_style, transparent, title, hidden, activate, centered, traffic_x, traffic_y, close_enabled ? eb_window_close : 0, move_enabled ? eb_window_move : 0, resize_enabled ? eb_window_resize : 0, focus_enabled ? eb_window_focus : 0, blur_enabled ? eb_window_blur : 0, key_enabled ? eb_window_key : 0, should_close_enabled ? eb_window_should_close : 0);
}

typedef uint32_t (*eb_create_webview_fn)(uint32_t, uint32_t, const char*, const char*, double, double, double, double, bool, const char*, eb_decide_navigation_cb, eb_webview_event_cb, eb_webview_post_message_cb, eb_webview_post_message_cb, eb_webview_post_message_cb, const char*, const char*, const char*, bool, bool, bool, bool);
static uint32_t eb_call_create_webview(void* fn, uint32_t window_id, uint32_t host_webview_id, const char* renderer, const char* url, double x, double y, double width, double height, bool auto_resize, const char* partition, bool decide_enabled, bool event_enabled, bool event_bridge_enabled, bool host_bridge_enabled, bool internal_bridge_enabled, const char* secret_key, const char* preload, const char* views_root, bool sandbox, bool start_transparent, bool start_passthrough, bool spell_check) {
	return ((eb_create_webview_fn)fn)(window_id, host_webview_id, renderer, url, x, y, width, height, auto_resize, partition, decide_enabled ? eb_decide_navigation : 0, event_enabled ? eb_webview_event : 0, event_bridge_enabled ? eb_webview_event_bridge : 0, host_bridge_enabled ? eb_webview_host_bridge : 0, internal_bridge_enabled ? eb_webview_internal_bridge : 0, secret_key, preload, views_root, sandbox, start_transparent, start_passthrough, spell_check);
}

typedef uint32_t (*eb_create_wgpu_view_fn)(uint32_t, double, double, double, double, bool, bool, bool);
static uint32_t eb_call_create_wgpu_view(void* fn, uint32_t window_id, double x, double y, double width, double height, bool transparent, bool passthrough, bool hidden) {
	return ((eb_create_wgpu_view_fn)fn)(window_id, x, y, width, height, transparent, passthrough, hidden);
}

typedef void (*eb_u32_fn)(uint32_t);
static void eb_call_u32(void* fn, uint32_t value) { ((eb_u32_fn)fn)(value); }

typedef bool (*eb_u32_bool_ret_fn)(uint32_t);
static bool eb_call_u32_bool_ret(void* fn, uint32_t value) { return ((eb_u32_bool_ret_fn)fn)(value); }

typedef void (*eb_u32_bool_fn)(uint32_t, bool);
static void eb_call_u32_bool(void* fn, uint32_t value, bool flag) { ((eb_u32_bool_fn)fn)(value, flag); }

typedef bool (*eb_u32_bool_bool_ret_fn)(uint32_t, bool);
static bool eb_call_u32_bool_bool_ret(void* fn, uint32_t value, bool flag) { return ((eb_u32_bool_bool_ret_fn)fn)(value, flag); }

typedef void (*eb_bool_fn)(bool);
static void eb_call_bool(void* fn, bool flag) { ((eb_bool_fn)fn)(flag); }

typedef void (*eb_bool_bool_fn)(bool, bool);
static void eb_call_bool_bool(void* fn, bool first, bool second) { ((eb_bool_bool_fn)fn)(first, second); }

typedef bool (*eb_bool_ret_fn)(void);
static bool eb_call_bool_ret(void* fn) { return ((eb_bool_ret_fn)fn)(); }

typedef void (*eb_u32_string_fn)(uint32_t, const char*);
static void eb_call_u32_string(void* fn, uint32_t value, const char* text) { ((eb_u32_string_fn)fn)(value, text); }

typedef void (*eb_u32_string_bool_bool_fn)(uint32_t, const char*, bool, bool);
static void eb_call_u32_string_bool_bool(void* fn, uint32_t value, const char* text, bool a, bool b) { ((eb_u32_string_bool_bool_fn)fn)(value, text, a, b); }

typedef void (*eb_u32_f64_f64_fn)(uint32_t, double, double);
static void eb_call_u32_f64_f64(void* fn, uint32_t value, double x, double y) { ((eb_u32_f64_f64_fn)fn)(value, x, y); }

typedef void (*eb_u32_f64_fn)(uint32_t, double);
static void eb_call_u32_f64(void* fn, uint32_t value, double number) { ((eb_u32_f64_fn)fn)(value, number); }

typedef double (*eb_u32_f64_ret_fn)(uint32_t);
static double eb_call_u32_f64_ret(void* fn, uint32_t value) { return ((eb_u32_f64_ret_fn)fn)(value); }

typedef void (*eb_u32_f64_f64_f64_f64_fn)(uint32_t, double, double, double, double);
static void eb_call_u32_f64_f64_f64_f64(void* fn, uint32_t value, double x, double y, double width, double height) { ((eb_u32_f64_f64_f64_f64_fn)fn)(value, x, y, width, height); }

typedef void (*eb_get_window_frame_fn)(uint32_t, double*, double*, double*, double*);
static void eb_call_get_window_frame(void* fn, uint32_t value, double* x, double* y, double* width, double* height) { ((eb_get_window_frame_fn)fn)(value, x, y, width, height); }

typedef void (*eb_get_window_point_fn)(uint32_t, double*, double*);
static void eb_call_get_window_point(void* fn, uint32_t value, double* x, double* y) { ((eb_get_window_point_fn)fn)(value, x, y); }

typedef void (*eb_resize_webview_fn)(uint32_t, double, double, double, double, const char*);
static void eb_call_resize_webview(void* fn, uint32_t value, double x, double y, double width, double height, const char* masks_json) { ((eb_resize_webview_fn)fn)(value, x, y, width, height, masks_json); }

typedef bool (*eb_send_host_message_fn)(uint32_t, const char*);
static bool eb_call_send_host_message(void* fn, uint32_t webview_id, const char* message_json) { return ((eb_send_host_message_fn)fn)(webview_id, message_json); }

typedef char* (*eb_pop_host_message_fn)(uint32_t*);
static char* eb_call_pop_host_message(void* fn, uint32_t* webview_id) { return ((eb_pop_host_message_fn)fn)(webview_id); }

typedef void (*eb_free_core_string_fn)(char*);
static void eb_call_free_core_string(void* fn, char* value) { ((eb_free_core_string_fn)fn)(value); }

typedef uint32_t (*eb_create_tray_fn)(const char*, const char*, bool, uint32_t, uint32_t, eb_status_item_cb);
static uint32_t eb_call_create_tray(void* fn, const char* title, const char* image, bool is_template, uint32_t width, uint32_t height, bool handler_enabled) {
	return ((eb_create_tray_fn)fn)(title, image, is_template, width, height, handler_enabled ? eb_status_item : 0);
}

typedef bool (*eb_show_tray_fn)(uint32_t);
static bool eb_call_show_tray(void* fn, uint32_t tray_id) { return ((eb_show_tray_fn)fn)(tray_id); }

typedef char* (*eb_string_ret_fn)(void);
static char* eb_call_string_ret(void* fn) { return ((eb_string_ret_fn)fn)(); }

typedef bool (*eb_capture_screen_region_fn)(double, double, uint32_t, uint32_t, uint8_t*, uint64_t);
static bool eb_call_capture_screen_region(void* fn, double x, double y, uint32_t width, uint32_t height, uint8_t* out_rgba, uint64_t out_len) {
	return ((eb_capture_screen_region_fn)fn)(x, y, width, height, out_rgba, out_len);
}

typedef const char* (*eb_u32_const_string_ret_fn)(uint32_t);
static const char* eb_call_u32_const_string_ret(void* fn, uint32_t value) { return ((eb_u32_const_string_ret_fn)fn)(value); }

typedef bool (*eb_string_bool_ret_fn)(const char*);
static bool eb_call_string_bool_ret(void* fn, const char* value) { return ((eb_string_bool_ret_fn)fn)(value); }

typedef void (*eb_string_fn)(const char*);
static void eb_call_string(void* fn, const char* value) { ((eb_string_fn)fn)(value); }

static uint32_t eb_call_list_windows(void* fn, uint32_t* ids, uint32_t capacity, uint32_t* count) {
    return ((uint32_t (*)(uint32_t*, uint32_t, uint32_t*))fn)(ids, capacity, count);
}
static size_t eb_call_copy_png(void* fn, uint8_t* dest, size_t capacity) {
    return ((size_t (*)(uint8_t*, size_t))fn)(dest, capacity);
}
static void eb_call_write_image(void* fn, const void* data, uint64_t size) {
    ((void (*)(const void*, uint64_t))fn)(data, size);
}
static int32_t eb_call_notification_capabilities(void* fn) { return ((int32_t (*)(void))fn)(); }
static bool eb_call_notification_handler(void* fn, bool enabled) {
    return ((bool (*)(eb_webview_post_message_cb))fn)(enabled ? electrobunNotificationHandler : NULL);
}

typedef void (*eb_notification_fn)(const char*, const char*, const char*, bool);
static void eb_call_notification(void* fn, const char* title, const char* body, const char* subtitle, bool silent) { ((eb_notification_fn)fn)(title, body, subtitle, silent); }

typedef void (*eb_menu_fn)(const char*, eb_status_item_cb);
static void eb_call_menu(void* fn, const char* menu_json, bool handler_enabled) { ((eb_menu_fn)fn)(menu_json, handler_enabled ? eb_status_item : 0); }

typedef char* (*eb_open_file_dialog_fn)(const char*, const char*, int, int, int);
static char* eb_call_open_file_dialog(void* fn, const char* starting_folder, const char* allowed_file_types, int can_choose_files, int can_choose_directory, int allows_multiple_selection) {
	return ((eb_open_file_dialog_fn)fn)(starting_folder, allowed_file_types, can_choose_files, can_choose_directory, allows_multiple_selection);
}

typedef int (*eb_show_message_box_fn)(const char*, const char*, const char*, const char*, const char*, int, int);
static int eb_call_show_message_box(void* fn, const char* box_type, const char* title, const char* message, const char* detail, const char* buttons, int default_id, int cancel_id) {
	return ((eb_show_message_box_fn)fn)(box_type, title, message, detail, buttons, default_id, cancel_id);
}

typedef void (*eb_set_global_shortcut_callback_fn)(eb_global_shortcut_cb);
static void eb_call_set_global_shortcut_callback(void* fn, bool enabled) { ((eb_set_global_shortcut_callback_fn)fn)(enabled ? eb_global_shortcut : 0); }

typedef bool (*eb_string_string_bool_ret_fn)(const char*, const char*);
static bool eb_call_string_string_bool_ret(void* fn, const char* a, const char* b) { return ((eb_string_string_bool_ret_fn)fn)(a, b); }

typedef char* (*eb_string_string_ret_fn)(const char*, const char*);
static char* eb_call_string_string_ret(void* fn, const char* a, const char* b) { return ((eb_string_string_ret_fn)fn)(a, b); }

typedef bool (*eb_string_string_string_bool_ret_fn)(const char*, const char*, const char*);
static bool eb_call_string_string_string_bool_ret(void* fn, const char* a, const char* b, const char* c) { return ((eb_string_string_string_bool_ret_fn)fn)(a, b, c); }

typedef void (*eb_string_string_fn)(const char*, const char*);
static void eb_call_string_string(void* fn, const char* a, const char* b) { ((eb_string_string_fn)fn)(a, b); }

typedef void (*eb_set_url_open_handler_fn)(eb_url_open_cb);
static void eb_call_set_url_open_handler(void* fn, bool enabled) { ((eb_set_url_open_handler_fn)fn)(enabled ? eb_url_open : 0); }

typedef void (*eb_set_app_reopen_handler_fn)(eb_app_reopen_cb);
static void eb_call_set_app_reopen_handler(void* fn, bool enabled) { ((eb_set_app_reopen_handler_fn)fn)(enabled ? eb_app_reopen : 0); }

typedef void (*eb_set_quit_requested_handler_fn)(eb_quit_requested_cb);
static void eb_call_set_quit_requested_handler(void* fn, bool enabled) { ((eb_set_quit_requested_handler_fn)fn)(enabled ? eb_quit_requested : 0); }

typedef void (*eb_void_fn)(void);
static void eb_call_void(void* fn) { ((eb_void_fn)fn)(); }

typedef void (*eb_int_fn)(int);
static void eb_call_int(void* fn, int value) { ((eb_int_fn)fn)(value); }

typedef void* (*eb_u32_ptr_ret_fn)(uint32_t);
static void* eb_call_u32_ptr_ret(void* fn, uint32_t value) { return ((eb_u32_ptr_ret_fn)fn)(value); }

typedef void* (*eb_ptr_ret_fn)(void*);
static void* eb_call_ptr_ret(void* fn, void* value) { return ((eb_ptr_ret_fn)fn)(value); }

typedef void* (*eb_ptr_ptr_ptr_ret_fn)(void*, void*);
static void* eb_call_ptr_ptr_ptr_ret(void* fn, void* a, void* b) { return ((eb_ptr_ptr_ptr_ret_fn)fn)(a, b); }

typedef void (*eb_ptr_ptr_ptr_fn)(void*, void*, void*);
static void eb_call_ptr_ptr_ptr(void* fn, void* a, void* b, void* c) { ((eb_ptr_ptr_ptr_fn)fn)(a, b, c); }

typedef void (*eb_ptr_ptr_fn)(void*, void*);
static void eb_call_ptr_ptr(void* fn, void* a, void* b) { ((eb_ptr_ptr_fn)fn)(a, b); }

static void eb_wgpu_release(void* fn, void* value) { ((void (*)(void*))fn)(value); }
static bool eb_wgpu_release_surface(void* fn, void* surface) { return ((bool (*)(void*))fn)(surface); }

typedef int (*eb_ptr_int_ret_fn)(void*);
static int eb_call_ptr_int_ret(void* fn, void* value) { return ((eb_ptr_int_ret_fn)fn)(value); }

// Dynamic GPU UI ABI. Only resolved when creating a GPUUI.
static uint32_t ui_create(void *fn) {
    return ((uint32_t (*)(void))fn)();
}
static uint32_t ui_create_headless(void *fn) {
    return ((uint32_t (*)(void))fn)();
}
static void ui_destroy(void *fn, uint32_t a0) {
    ((void (*)(uint32_t))fn)(a0);
}
static uint32_t ui_scope_create(void *fn, uint32_t a0, uint32_t a1) {
    return ((uint32_t (*)(uint32_t, uint32_t))fn)(a0, a1);
}
static uint32_t ui_scope_set_number(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3, double a4) {
    return ((uint32_t (*)(uint32_t, uint32_t, char*, size_t, double))fn)(a0, a1, a2, a3, a4);
}
static uint32_t ui_scope_set_bool(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3, bool a4) {
    return ((uint32_t (*)(uint32_t, uint32_t, char*, size_t, bool))fn)(a0, a1, a2, a3, a4);
}
static uint32_t ui_scope_set_string(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3, char* a4, size_t a5) {
    return ((uint32_t (*)(uint32_t, uint32_t, char*, size_t, char*, size_t))fn)(a0, a1, a2, a3, a4, a5);
}
static bool ui_scope_set_action(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3, uint32_t a4) {
    return ((bool (*)(uint32_t, uint32_t, char*, size_t, uint32_t))fn)(a0, a1, a2, a3, a4);
}
static uint32_t ui_poll_action(void *fn, uint32_t a0) {
    return ((uint32_t (*)(uint32_t))fn)(a0);
}
static uint32_t ui_template_compile(void *fn, uint32_t a0, char* a1, size_t a2) {
    return ((uint32_t (*)(uint32_t, char*, size_t))fn)(a0, a1, a2);
}
static uint32_t ui_template_mount(void *fn, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3, uint32_t a4) {
    return ((uint32_t (*)(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t))fn)(a0, a1, a2, a3, a4);
}
static size_t ui_add_stylesheet(void *fn, uint32_t a0, char* a1, size_t a2) {
    return ((size_t (*)(uint32_t, char*, size_t))fn)(a0, a1, a2);
}
static uint32_t ui_query_selector(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3) {
    return ((uint32_t (*)(uint32_t, uint32_t, char*, size_t))fn)(a0, a1, a2, a3);
}
static char* ui_get_value(void *fn, uint32_t a0, uint32_t a1, size_t* a2) {
    return ((char* (*)(uint32_t, uint32_t, size_t*))fn)(a0, a1, a2);
}
static void ui_set_value(void *fn, uint32_t a0, uint32_t a1, char* a2, size_t a3) {
    ((void (*)(uint32_t, uint32_t, char*, size_t))fn)(a0, a1, a2, a3);
}
static bool ui_get_rect(void *fn, uint32_t a0, uint32_t a1, float* a2) {
    return ((bool (*)(uint32_t, uint32_t, float*))fn)(a0, a1, a2);
}
static bool ui_attach_wgpu_view(void *fn, uint32_t a0, void* a1, char* a2) {
    return ((bool (*)(uint32_t, void*, char*))fn)(a0, a1, a2);
}
static void ui_detach_view(void *fn, uint32_t a0) {
    ((void (*)(uint32_t))fn)(a0);
}
static bool ui_update(void *fn, uint32_t a0, double a1) {
    return ((bool (*)(uint32_t, double))fn)(a0, a1);
}
static void ui_pointer(void *fn, uint32_t a0, uint8_t a1, float a2, float a3, uint8_t a4, uint8_t a5) {
    ((void (*)(uint32_t, uint8_t, float, float, uint8_t, uint8_t))fn)(a0, a1, a2, a3, a4, a5);
}
static void ui_resize(void *fn, uint32_t a0, float a1, float a2, float a3) {
    ((void (*)(uint32_t, float, float, float))fn)(a0, a1, a2, a3);
}
static void ui_request_frame(void *fn, uint32_t a0) {
    ((void (*)(uint32_t))fn)(a0);
}
static uint64_t ui_host_frames(void *fn, uint32_t a0) {
    return ((uint64_t (*)(uint32_t))fn)(a0);
}
*/
import "C"

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"unicode/utf8"
	"unsafe"
)

// The native event loop must run on the process's main OS thread: AppKit
// requires it on macOS, and on Linux Chromium's GLib message pump only drives
// the default main context there (off-main it creates a private context, so
// work queued for the UI thread never runs and window creation deadlocks).
// Package init runs on the main goroutine while it is on the main thread;
// locking here keeps main(), and so RunMainThread, on that thread.
func init() {
	runtime.LockOSThread()
}

type Renderer string

const (
	RendererNative Renderer = "native"
	RendererCEF    Renderer = "cef"
)

type AppInfo struct {
	Identifier string
	Name       string
	Channel    string
}

// IsPackaged returns true only for the canonical stable and canary release channels.
func (a AppInfo) IsPackaged() bool {
	return a.Channel == "stable" || a.Channel == "canary"
}

type Rect struct {
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

func NewRect(x, y, width, height float64) Rect {
	return Rect{X: x, Y: y, Width: width, Height: height}
}

type WindowStyle struct {
	Borderless             bool
	Titled                 bool
	Closable               bool
	Miniaturizable         bool
	Resizable              bool
	UnifiedTitleAndToolbar bool
	FullScreen             bool
	FullSizeContentView    bool
	UtilityWindow          bool
	DocModalWindow         bool
	NonactivatingPanel     bool
	HUDWindow              bool
}

func StandardWindowStyle() WindowStyle {
	return WindowStyle{
		Titled:         true,
		Closable:       true,
		Miniaturizable: true,
		Resizable:      true,
	}
}

type WindowCloseHandler func(uint32)
type WindowShouldCloseHandler func(uint32)
type WindowMoveHandler func(uint32, float64, float64)
type WindowResizeHandler func(uint32, float64, float64, float64, float64)
type WindowFocusHandler func(uint32)
type WindowBlurHandler func(uint32)
type WindowKeyHandler func(uint32, uint32, uint32, uint32, uint32)

type WindowCallbacks struct {
	Close       WindowCloseHandler
	ShouldClose WindowShouldCloseHandler
	Move        WindowMoveHandler
	Resize      WindowResizeHandler
	Focus       WindowFocusHandler
	Blur        WindowBlurHandler
	Key         WindowKeyHandler
}

type TrafficLightOffset struct {
	X float64
	Y float64
}

type WindowOptions struct {
	Title              string
	Frame              Rect
	Style              WindowStyle
	TitleBarStyle      string
	Transparent        bool
	Hidden             bool
	Activate           bool
	Centered           bool
	TrafficLightOffset TrafficLightOffset
	Callbacks          WindowCallbacks
}

func NewWindowOptions(title string, frame Rect) WindowOptions {
	return WindowOptions{
		Title:         title,
		Frame:         frame,
		Style:         StandardWindowStyle(),
		TitleBarStyle: "default",
		Activate:      true,
		Centered:      false,
	}
}

type DecideNavigationHandler func(uint32, string) uint32
type WebviewEventHandler func(uint32, string, string)
type WebviewPostMessageHandler func(uint32, string)

type WebviewCallbacks struct {
	DecideNavigation DecideNavigationHandler
	Event            WebviewEventHandler
	EventBridge      WebviewPostMessageHandler
	HostBridge       WebviewPostMessageHandler
	BunBridge        WebviewPostMessageHandler
	InternalBridge   WebviewPostMessageHandler
}

type AllowedProtocols struct {
	Views   bool
	AppData bool
}

type WebviewOptions struct {
	WindowID         uint32
	HostWebviewID    uint32
	Renderer         Renderer
	URL              string
	Frame            Rect
	AutoResize       bool
	Partition        string
	SecretKey        string
	Preload          string
	ViewsRoot        string
	AllowedProtocols AllowedProtocols
	Sandbox          bool
	StartTransparent bool
	StartPassthrough bool
	// Effective only for macOS native WKWebView. Other renderers report false.
	SpellCheck bool
	Callbacks  WebviewCallbacks
}

func NewWebviewOptions(windowID uint32, url string, frame Rect) WebviewOptions {
	return WebviewOptions{
		WindowID:         windowID,
		Renderer:         RendererNative,
		URL:              url,
		Frame:            frame,
		AutoResize:       true,
		AllowedProtocols: AllowedProtocols{Views: true},
	}
}

type WGPUViewOptions struct {
	WindowID         uint32
	Frame            Rect
	StartTransparent bool
	StartPassthrough bool
	Hidden           bool
}

func NewWGPUViewOptions(windowID uint32, frame Rect) WGPUViewOptions {
	return WGPUViewOptions{WindowID: windowID, Frame: frame}
}

type StatusItemHandler func(uint32, string)

type TrayOptions struct {
	Title      string
	Image      string
	IsTemplate bool
	Width      uint32
	Height     uint32
	Handler    StatusItemHandler
}

type NotificationOptions struct {
	Title    string
	Body     string
	Subtitle string
	Silent   bool
}

// DesktopNotification adds click metadata without changing positional
// NotificationOptions literals. ID must be 1–256 UTF-8 bytes; a nil
// ShowWhenFocused requests the default foreground presentation.
type DesktopNotification struct {
	ID              string          `json:"id"`
	Title           string          `json:"title"`
	Body            string          `json:"body"`
	Subtitle        string          `json:"subtitle"`
	Silent          bool            `json:"silent"`
	ShowWhenFocused *bool           `json:"showWhenFocused"`
	Data            json.RawMessage `json:"data,omitempty"`
}

type NotificationClick struct {
	ID               string          `json:"id"`
	ActionIdentifier string          `json:"actionIdentifier"`
	Data             json.RawMessage `json:"data,omitempty"`
}

type NotificationCapabilities struct {
	ClickEvents            bool
	ForegroundPresentation bool
}

type MessageBoxOptions struct {
	BoxType   string
	Title     string
	Message   string
	Detail    string
	Buttons   []string
	DefaultID int
	CancelID  int
}

type OpenFileDialogOptions struct {
	StartingFolder          string
	AllowedFileTypes        string
	CanChooseFiles          bool
	CanChooseDirectory      bool
	AllowsMultipleSelection bool
}

type Point struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
}

type Display struct {
	ID          int64   `json:"id"`
	Bounds      Rect    `json:"bounds"`
	WorkArea    Rect    `json:"workArea"`
	ScaleFactor float64 `json:"scaleFactor"`
	IsPrimary   bool    `json:"isPrimary"`
}

type Paths struct {
	Home      string
	AppData   string
	Config    string
	Cache     string
	Temp      string
	Logs      string
	Documents string
	Downloads string
	Desktop   string
	Pictures  string
	Music     string
	Videos    string
	UserData  string
	UserCache string
	UserLogs  string
}

type BundlePaths struct {
	ExeDir       string
	ResourcesDir string
}

type WgpuAdapterDevice struct {
	Adapter unsafe.Pointer
	Device  unsafe.Pointer
}

type WgpuNative struct {
	lib            unsafe.Pointer
	createInstance unsafe.Pointer
	deviceGetQueue unsafe.Pointer
}

type WgpuContext struct {
	View     unsafe.Pointer
	Instance unsafe.Pointer
	Surface  unsafe.Pointer
	Adapter  unsafe.Pointer
	Device   unsafe.Pointer
}

// Core is the native app handle. Use one live Core per app process; native
// updater state is shared by the process.
type Core struct {
	lib     unsafe.Pointer
	symbols map[string]unsafe.Pointer
	updater updaterClient
	images imageAPI
}

// LoadWgpuNative acquires one reference to the application's Dawn library.
// Keep the returned pointer until all users are finished and then call Close.
func LoadWgpuNative() (*WgpuNative, error) {
	bundlePaths, err := ResolveBundlePaths()
	if err != nil {
		return nil, err
	}
	return loadWgpuNativeAt(filepath.Join(bundlePaths.ExeDir, wgpuLibraryName()))
}

func loadWgpuNativeAt(libPath string) (*WgpuNative, error) {
	pathCString := C.CString(libPath)
	defer C.free(unsafe.Pointer(pathCString))

	lib := C.eb_dlopen(pathCString)
	if lib == nil {
		return nil, fmt.Errorf("failed to open %s: %s", libPath, cConstString(C.eb_dlerror()))
	}

	native := &WgpuNative{lib: lib}
	var ok bool
	native.createInstance, ok = native.Symbol("wgpuCreateInstance")
	if !ok {
		native.Close()
		return nil, errors.New("missing WGPU symbol wgpuCreateInstance")
	}
	native.deviceGetQueue, ok = native.Symbol("wgpuDeviceGetQueue")
	if !ok {
		native.Close()
		return nil, errors.New("missing WGPU symbol wgpuDeviceGetQueue")
	}
	return native, nil
}

// Close drops this load's reference. First stop rendering, release all queues,
// contexts and other handles, wait for pending callbacks and discard any
// retained symbols from this load. Do not copy the value or call Close
// concurrently with use. Repeated calls on the same pointer are harmless.
func (n *WgpuNative) Close() {
	if n == nil {
		return
	}
	lib := n.lib
	*n = WgpuNative{}
	if lib != nil {
		C.eb_dlclose(lib)
	}
}

func lookupLibrarySymbol(lib unsafe.Pointer, name string) unsafe.Pointer {
	nameCString := C.CString(name)
	defer C.free(unsafe.Pointer(nameCString))
	return C.eb_dlsym(lib, nameCString)
}

func (n *WgpuNative) Symbol(name string) (unsafe.Pointer, bool) {
	if n == nil || n.lib == nil {
		return nil, false
	}
	symbol := lookupLibrarySymbol(n.lib, name)
	return symbol, symbol != nil
}

func (n *WgpuNative) CreateInstance() (unsafe.Pointer, error) {
	if n == nil || n.createInstance == nil {
		return nil, errors.New("WGPU library is closed")
	}
	instance := C.eb_call_ptr_ret(n.createInstance, nil)
	if instance == nil {
		return nil, errors.New("failed to create WGPU instance")
	}
	return instance, nil
}

func (n *WgpuNative) DeviceGetQueue(device unsafe.Pointer) (unsafe.Pointer, error) {
	if n == nil || n.deviceGetQueue == nil {
		return nil, errors.New("WGPU library is closed")
	}
	queue := C.eb_call_ptr_ret(n.deviceGetQueue, device)
	if queue == nil {
		return nil, errors.New("failed to get WGPU queue")
	}
	return queue, nil
}

// ReleaseQueue drops one owned queue reference. Call once per successful
// GetQueue or DeviceGetQueue, even when repeated calls return the same pointer.
func (n *WgpuNative) ReleaseQueue(queue unsafe.Pointer) {
	n.release("wgpuQueueRelease", queue)
}

func (n *WgpuNative) release(name string, ptr unsafe.Pointer) {
	if ptr != nil {
		if fn, ok := n.Symbol(name); ok {
			C.eb_wgpu_release(fn, ptr)
		}
	}
}

// Release retires the instance, surface, adapter and device and clears ctx.
// Call on the single owning value after rendering has stopped and all frame,
// pipeline, buffer and queue handles have been released. Keep the native view,
// Core and Dawn library alive until this returns. Copies borrow the same
// handles and must never be released separately or used afterwards.
// Release is idempotent for this value. It never destroys the view.
func (ctx *WgpuContext) Release(core *Core, native *WgpuNative) {
	if ctx == nil {
		return
	}
	owned := *ctx
	*ctx = WgpuContext{}
	// Windows owns a surface-to-HWND map and an optional presentation bridge.
	// Retire both before releasing the device. Other wrappers defer to Dawn.
	if owned.Surface != nil {
		native.release("wgpuSurfaceUnconfigure", owned.Surface)
		fn := core.symbol("wgpuReleaseSurfaceForView")
		if fn == nil || !bool(C.eb_wgpu_release_surface(fn, owned.Surface)) {
			native.release("wgpuSurfaceRelease", owned.Surface)
		}
	}
	native.release("wgpuDeviceRelease", owned.Device)
	native.release("wgpuAdapterRelease", owned.Adapter)
	native.release("wgpuInstanceRelease", owned.Instance)
}

func CreateWgpuContextForView(core *Core, native *WgpuNative, view unsafe.Pointer) (WgpuContext, error) {
	instance, err := native.CreateInstance()
	if err != nil {
		return WgpuContext{}, err
	}
	ctx := WgpuContext{View: view, Instance: instance}
	ctx.Surface, err = core.WgpuCreateSurfaceForView(instance, view)
	if err != nil {
		ctx.Release(core, native)
		return WgpuContext{}, err
	}
	pair, err := core.wgpuAdapterDevice(instance, ctx.Surface)
	ctx.Adapter, ctx.Device = pair.Adapter, pair.Device
	if err != nil {
		ctx.Release(core, native)
		return WgpuContext{}, err
	}
	return ctx, nil
}

func CreateWgpuContextForWGPUView(core *Core, native *WgpuNative, viewID uint32) (WgpuContext, error) {
	view, err := core.GetWGPUViewPointer(viewID)
	if err != nil {
		return WgpuContext{}, err
	}
	return CreateWgpuContextForView(core, native, view)
}

// GetQueue returns an owned reference. Balance each call with native.ReleaseQueue.
func (ctx WgpuContext) GetQueue(native *WgpuNative) (unsafe.Pointer, error) {
	if ctx.Device == nil {
		return nil, errors.New("WGPU context has no live device")
	}
	return native.DeviceGetQueue(ctx.Device)
}

func LoadCore() (*Core, error) {
	bundlePaths, err := ResolveBundlePaths()
	if err != nil {
		return nil, err
	}
	return loadCoreFromBundle(bundlePaths)
}

func loadCoreFromBundle(bundlePaths BundlePaths) (*Core, error) {
	libPath := filepath.Join(bundlePaths.ExeDir, coreLibraryName())
	pathCString := C.CString(libPath)
	defer C.free(unsafe.Pointer(pathCString))
	lib := C.eb_dlopen(pathCString)
	if lib == nil {
		return nil, fmt.Errorf("failed to open %s: %s", libPath, cConstString(C.eb_dlerror()))
	}

	core := &Core{lib: lib, symbols: make(map[string]unsafe.Pointer)}
	core.updater.bundlePaths = bundlePaths
	for _, name := range requiredSymbols {
		nameCString := C.CString(name)
		symbol := C.eb_dlsym(lib, nameCString)
		C.free(unsafe.Pointer(nameCString))
		if symbol == nil {
			return nil, fmt.Errorf("missing core symbol %s", name)
		}
		core.symbols[name] = symbol
	}
	// Older Cores still load. Optional desktop operations report ErrUnsupported.
	for _, name := range []string{
		"electrobunSetFileDrop", "electrobunReadFileDrop", "electrobunDragFiles", "electrobunReadDragFiles", "electrobunReleaseDragFiles",
		"electrobunSaveAs", "electrobunReadSaveAs", "electrobunCancelSaveAs", "electrobunReleaseSaveAs",
		"electrobunGetLoginItem", "electrobunSetLoginItem", "electrobunRelaunchApproved",
		"electrobunSetLaunchWakeHandler", "electrobunReadLaunchEvent", "electrobunClaimInstance", "electrobunReleaseInstance",
		"electrobunSetWindowContentLimits", "electrobunSetWindowResizable", "electrobunSetWindowParent",
		"electrobunCopyDisplayJSON", "electrobunBestDisplay", "electrobunLogicalToPhysical",
		"electrobunPhysicalToLogical", "electrobunSetDisplayChangeHandler",
		"electrobunGetPowerState", "electrobunSetPowerEventHandler",
		"electrobunAcquireSleepInhibitor", "electrobunReleaseSleepInhibitor", "electrobunReleaseAllSleepInhibitors",
		"electrobunGetSystemAppearance", "electrobunSetSystemAppearanceChangeHandler",
		"electrobunSetWebviewLifecycleWakeHandler", "electrobunReadWebviewLifecycleEvent", "electrobunGetWebviewLifecycleState",
		"electrobunConfigureWebviewDownloads", "electrobunReadWebviewDownload", "electrobunControlWebviewDownload",
		"electrobunWebviewOutputCapabilities", "electrobunStartWebviewOutput", "electrobunReadWebviewOutput",
		"electrobunCancelWebviewOutput", "electrobunReleaseWebviewOutput",
		"electrobunGetWebviewOutputDocument", "electrobunStartWebviewOutputForDocument",
		"electrobunConfigureSessionNetwork", "electrobunReadSessionNetwork",
		"electrobunInstallWebviewResources", "electrobunReadWebviewResourceEvent", "electrobunBeginWebviewResourceResponse",
		"electrobunWriteWebviewResource", "electrobunCancelWebviewResource",
		"electrobunConfigureWebviewPolicy", "electrobunReadWebviewRequest", "electrobunReplyWebviewRequest",
		"electrobunListWindowIds", "getWindowContentSize", "webviewFocus", "wgpuReleaseSurfaceForView",
		"electrobunSetTrayTooltip", "electrobunSetTrayClickHandler", "electrobunSetTrayMenuTrigger",
		"electrobunPopupTrayMenu", "electrobunUpdateTrayMenu", "electrobunGetTrayBounds", "electrobunGetTrayPopupBounds",
		"setTrayImage", "setTrayMenu", "clipboardCopyPNG", "clipboardWriteImage",
		"electrobunWriteClipboard", "electrobunReadClipboard",
		"notificationCapabilities", "setNotificationHandler", "showNotificationWithOptions",
	} {
		nameCString := C.CString(name)
		core.symbols[name] = C.eb_dlsym(lib, nameCString)
		C.free(unsafe.Pointer(nameCString))
	}
	// Insights is optional so this SDK can still load an older native core.
	for _, name := range insightsSymbols {
		nameCString := C.CString(name)
		core.symbols[name] = C.eb_dlsym(lib, nameCString)
		C.free(unsafe.Pointer(nameCString))
	}
	for _, name := range []string{"installationConfigure", "getInstallationId"} {
		nameCString := C.CString(name)
		core.symbols[name] = C.eb_dlsym(lib, nameCString)
		C.free(unsafe.Pointer(nameCString))
	}
	// Resolve optional updater symbols without configuring it or checking for
	// updates. Older cores remain usable; updater methods report unavailable.
	for _, name := range updaterSymbols {
		nameCString := C.CString(name)
		core.symbols[name] = C.eb_dlsym(lib, nameCString)
		C.free(unsafe.Pointer(nameCString))
	}

	// Honour the app's runtime.exitOnLastWindowClosed setting, which the JS SDK
	// applies at startup too. The core only acts on it when a quit-requested
	// handler is registered, so install one as well.
	if err := core.SetExitOnLastWindowClosed(
		ExitOnLastWindowClosedFromBuildConfig(bundlePaths),
	); err != nil {
		return nil, err
	}
	if err := core.SetQuitRequestedHandler(nil); err != nil {
		return nil, err
	}
	if installation, ok := InstallationConfigFromBuildConfig(bundlePaths); ok {
		// Loading the shared identity is local and does not start Insights.
		_, _ = core.InstallationConfigure(installation)
		if config, ok := InsightsConfigFromBuildConfig(bundlePaths); ok {
			// Telemetry configuration failure must never prevent app startup.
			_, _ = core.InsightsConfigure(config)
		}
	}
	return core, nil
}

// InstallationConfigure loads the shared app/profile ID without starting
// Insights or enabling collection. Bundled apps are configured automatically.
func (c *Core) InstallationConfigure(config InstallationConfig) (bool, error) {
	symbol := c.symbol("installationConfigure")
	if symbol == nil {
		return false, nil
	}
	payload, err := json.Marshal(config)
	if err != nil {
		return false, err
	}
	value, freeValue, err := cString(string(payload), "Installation configuration")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_bool_ret(symbol, value)), nil
}

// InstallationID returns the persisted ID shared by managed updates and
// Insights, including when analytics is disabled. It is safe to display in an
// About or Help screen. An empty result means unavailable or unconfigured.
func (c *Core) InstallationID() string {
	symbol := c.symbol("getInstallationId")
	freeSymbol := c.symbol("freeCoreString")
	if symbol == nil || freeSymbol == nil {
		return ""
	}
	value := C.eb_call_string_ret(symbol)
	if value == nil {
		return ""
	}
	defer C.eb_call_free_core_string(freeSymbol, value)
	return C.GoString(value)
}

// InsightsConfig configures the shared native Insights client. APIURL defaults
// to the hosted service and is only needed for local development or staging.
// A nil Enabled value uses the native client's default (disabled).
type InsightsConfig struct {
	AppID           string `json:"appId"`
	APIURL          string `json:"apiUrl,omitempty"`
	Enabled         *bool  `json:"enabled,omitempty"`
	StoragePath     string `json:"storagePath"`
	Version         string `json:"version"`
	BuildHash       string `json:"buildHash"`
	Channel         string `json:"channel"`
	Distribution    string `json:"distribution,omitempty"`
	UpdateAuthority string `json:"updateAuthority,omitempty"`
	Platform        string `json:"platform,omitempty"`
	Arch            string `json:"arch,omitempty"`
}

// InsightsConfigFromBuildConfig resolves app metadata without starting the
// native client. Missing or malformed metadata leaves telemetry unconfigured.
// Every build channel requires insights.enabled to be explicitly true to collect.
func InsightsConfigFromBuildConfig(bundlePaths BundlePaths) (InsightsConfig, bool) {
	buildJSON, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "build.json"))
	if err != nil {
		return InsightsConfig{}, false
	}
	var build struct {
		Insights *struct {
			AppID   string          `json:"appId"`
			APIURL  json.RawMessage `json:"apiUrl"`
			Enabled *bool           `json:"enabled"`
		} `json:"insights"`
		UpdateAuthority string `json:"updateAuthority"`
		Distribution    string `json:"distribution"`
	}
	if json.Unmarshal(buildJSON, &build) != nil || build.Insights == nil ||
		build.Insights.AppID == "" {
		return InsightsConfig{}, false
	}
	apiURL := "https://api.electrobun.dev"
	if len(build.Insights.APIURL) > 0 {
		apiURL = ""
		if json.Unmarshal(build.Insights.APIURL, &apiURL) != nil || apiURL == "" {
			return InsightsConfig{}, false
		}
	}
	versionJSON, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "version.json"))
	if err != nil {
		return InsightsConfig{}, false
	}
	var version struct {
		Identifier      string `json:"identifier"`
		Name            string `json:"name"`
		Version         string `json:"version"`
		Hash            string `json:"hash"`
		Channel         string `json:"channel"`
		Distribution    string `json:"distribution"`
		UpdateAuthority string `json:"updateAuthority"`
	}
	if json.Unmarshal(versionJSON, &version) != nil || version.Identifier == "" {
		return InsightsConfig{}, false
	}
	if version.Channel == "" {
		version.Channel = "dev"
	}
	if version.Version == "" {
		version.Version = "0.0.0"
	}
	if version.Distribution == "" {
		version.Distribution = build.Distribution
	}
	if version.Distribution == "" {
		version.Distribution = "direct"
	}
	if version.UpdateAuthority == "" {
		version.UpdateAuthority = build.UpdateAuthority
	}
	if version.UpdateAuthority == "" {
		version.UpdateAuthority = "direct"
	}
	appInfo := AppInfo{Identifier: version.Identifier, Name: version.Name, Channel: version.Channel}
	paths, err := ResolvePaths(appInfo)
	if err != nil {
		return InsightsConfig{}, false
	}
	enabled := false
	if build.Insights.Enabled != nil {
		enabled = *build.Insights.Enabled
	}
	platform := runtime.GOOS
	if platform == "darwin" {
		platform = "macos"
	} else if platform == "windows" {
		platform = "win"
	}
	arch := runtime.GOARCH
	if arch == "amd64" {
		arch = "x64"
	}
	return InsightsConfig{
		AppID: build.Insights.AppID, APIURL: apiURL, Enabled: &enabled,
		StoragePath: filepath.Join(paths.UserData, "insights"),
		Version:     version.Version, BuildHash: version.Hash, Channel: version.Channel,
		Distribution: version.Distribution, UpdateAuthority: version.UpdateAuthority,
		Platform: platform, Arch: arch,
	}, true
}

var insightsSymbols = []string{
	"insightsConfigure", "insightsTrack", "insightsIdentify", "insightsReset",
	"insightsSetEnabled", "insightsGetInstallationId", "insightsFlush", "insightsShutdown",
}

// InsightsConfigure starts the native background client. False means the core
// lacks Insights or rejected configuration; neither result affects the app.
func (c *Core) InsightsConfigure(config InsightsConfig) (bool, error) {
	symbol := c.symbol("insightsConfigure")
	if symbol == nil {
		return false, nil
	}
	payload, err := json.Marshal(config)
	if err != nil {
		return false, err
	}
	value, freeValue, err := cString(string(payload), "Insights configuration")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_bool_ret(symbol, value)), nil
}

// InsightsTrack queues a custom event. A successful result means queued locally,
// not delivered. The native client handles bounded buffering and retries.
func (c *Core) InsightsTrack(name string, properties map[string]any) (bool, error) {
	symbol := c.symbol("insightsTrack")
	if symbol == nil {
		return false, nil
	}
	if properties == nil {
		properties = map[string]any{}
	}
	payload, err := json.Marshal(properties)
	if err != nil {
		return false, err
	}
	eventName, freeName, err := cString(name, "Insights event name")
	if err != nil {
		return false, err
	}
	defer freeName()
	value, freeValue, err := cString(string(payload), "Insights event properties")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_string_bool_ret(symbol, eventName, value)), nil
}

// InsightsIdentify associates future custom events with an app-defined opaque user ID.
// An empty ID clears the association without changing historical events.
// Neither operation changes the app session or its duration.
func (c *Core) InsightsIdentify(userID string) error {
	symbol := c.symbol("insightsIdentify")
	if symbol == nil {
		return nil
	}
	if userID == "" {
		C.eb_call_string(symbol, nil)
		return nil
	}
	value, freeValue, err := cString(userID, "Insights user ID")
	if err != nil {
		return err
	}
	defer freeValue()
	C.eb_call_string(symbol, value)
	return nil
}

// InsightsReset clears the user association for subsequent custom events.
func (c *Core) InsightsReset() {
	if symbol := c.symbol("insightsReset"); symbol != nil {
		C.eb_call_void(symbol)
	}
}

func (c *Core) InsightsSetEnabled(enabled bool) {
	if symbol := c.symbol("insightsSetEnabled"); symbol != nil {
		C.eb_call_bool(symbol, cbool(enabled))
	}
}

// InsightsInstallationID returns the random app/profile ID, or an empty string
// when Insights is unavailable or unconfigured. It is not a hardware identifier.
func (c *Core) InsightsInstallationID() string {
	symbol := c.symbol("insightsGetInstallationId")
	freeSymbol := c.symbol("freeCoreString")
	if symbol == nil || freeSymbol == nil {
		return ""
	}
	value := C.eb_call_string_ret(symbol)
	if value == nil {
		return ""
	}
	defer C.eb_call_free_core_string(freeSymbol, value)
	return C.GoString(value)
}

// InsightsFlush requests background delivery without waiting for the network.
func (c *Core) InsightsFlush() {
	if symbol := c.symbol("insightsFlush"); symbol != nil {
		C.eb_call_void(symbol)
	}
}

// InsightsShutdown cancels background work and persists the local queue.
func (c *Core) InsightsShutdown() {
	if symbol := c.symbol("insightsShutdown"); symbol != nil {
		C.eb_call_void(symbol)
	}
}

// ExitOnLastWindowClosedFromBuildConfig reads runtime.exitOnLastWindowClosed out
// of the bundled Resources/build.json, the same value the JS SDK reads through
// BuildConfig. Anything missing or malformed falls back to the documented
// default: quit when the last window closes.
func ExitOnLastWindowClosedFromBuildConfig(bundlePaths BundlePaths) bool {
	contents, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "build.json"))
	if err != nil {
		return true
	}

	var config struct {
		Runtime struct {
			ExitOnLastWindowClosed *bool `json:"exitOnLastWindowClosed"`
		} `json:"runtime"`
	}
	if json.Unmarshal(contents, &config) != nil {
		return true
	}
	if config.Runtime.ExitOnLastWindowClosed == nil {
		return true
	}
	return *config.Runtime.ExitOnLastWindowClosed
}

var requiredSymbols = []string{
	"electrobun_core_last_error",
	"electrobun_core_run_main_thread",
	"configureWebviewRuntime",
	"setWebviewHostTransportEnabled",
	"getWindowStyle",
	"createWindow",
	"createWebview",
	"setNextWebviewAllowedProtocols",
	"createWGPUView",
	"setWindowTitle",
	"minimizeWindow",
	"restoreWindow",
	"isWindowMinimized",
	"maximizeWindow",
	"unmaximizeWindow",
	"isWindowMaximized",
	"setWindowFullScreen",
	"isWindowFullScreen",
	"setWindowAlwaysOnTop",
	"isWindowAlwaysOnTop",
	"setWindowVisibleOnAllWorkspaces",
	"isWindowVisibleOnAllWorkspaces",
	"showWindow",
	"activateWindow",
	"hideWindow",
	"isWindowVisible",
	"setWindowButtonPosition",
	"getWindowButtonPosition",
	"setWindowPosition",
	"centerWindow",
	"setWindowSize",
	"setWindowFrame",
	"getWindowFrame",
	"closeWindow",
	"requestWindowClose",
	"resizeWebview",
	"loadURLInWebView",
	"loadHTMLInWebView",
	"webviewCanGoBack",
	"webviewCanGoForward",
	"webviewGoBack",
	"webviewGoForward",
	"webviewReload",
	"webviewRemove",
	"setWebviewHTMLContent",
	"webviewSetTransparent",
	"webviewSetPassthrough",
	"webviewSetHidden",
	"webviewSetSpellCheck",
	"setWebviewNavigationRules",
	"webviewFindInPage",
	"webviewStopFind",
	"webviewOpenDevTools",
	"webviewCloseDevTools",
	"webviewToggleDevTools",
	"webviewSetPageZoom",
	"webviewGetPageZoom",
	"sendInternalMessageToWebview",
	"setWGPUViewFrame",
	"resizeWGPUView",
	"setWGPUViewTransparent",
	"setWGPUViewPassthrough",
	"setWGPUViewHidden",
	"removeWGPUView",
	"getWGPUViewPointer",
	"getWGPUViewNativeHandle",
	"runWGPUViewTest",
	"toggleWGPUViewTestShader",
	"sendHostMessageToWebviewViaTransport",
	"popNextQueuedHostMessage",
	"freeCoreString",
	"evaluateJavaScriptWithNoCompletion",
	"createTray",
	"showTray",
	"hideTray",
	"setTrayTitle",
	"removeTray",
	"getTrayBounds",
	"setDockIconVisible",
	"isDockIconVisible",
	"getPrimaryDisplay",
	"getAllDisplays",
	"getCursorScreenPoint",
	"captureScreenRegion",
	"moveToTrash",
	"showItemInFolder",
	"openExternal",
	"openPath",
	"showNotification",
	"clipboardReadText",
	"clipboardWriteText",
	"clipboardClear",
	"clipboardAvailableFormats",
	"setApplicationMenu",
	"showContextMenu",
	"openFileDialog",
	"showMessageBox",
	"setGlobalShortcutCallback",
	"registerGlobalShortcut",
	"unregisterGlobalShortcut",
	"unregisterAllGlobalShortcuts",
	"isGlobalShortcutRegistered",
	"sessionGetCookies",
	"sessionSetCookie",
	"sessionRemoveCookie",
	"sessionClearCookies",
	"sessionClearStorageData",
	"setURLOpenHandler",
	"setAppReopenHandler",
	"setQuitRequestedHandler",
	"setExitOnLastWindowClosed",
	"stopEventLoop",
	"waitForShutdownComplete",
	"forceExit",
	"wgpuCreateSurfaceForView",
	"wgpuCreateAdapterDeviceMainThread",
	"wgpuSurfaceConfigureMainThread",
	"wgpuSurfaceGetCurrentTextureMainThread",
	"wgpuSurfacePresentMainThread",
}

func (c *Core) symbol(name string) unsafe.Pointer {
	return c.symbols[name]
}

// SetWebviewHostTransportEnabled sets the app-wide socket policy before WebViews start.
func (c *Core) SetWebviewHostTransportEnabled(enabled bool) error {
	defer pinCoreCall()()
	if !bool(C.eb_call_set_webview_host_transport_enabled(c.symbol("setWebviewHostTransportEnabled"), cbool(enabled))) {
		return errors.New(c.lastErrorPinned())
	}
	return nil
}

func (c *Core) ConfigureWebviewRuntimeFromExecutableDir(bundlePaths BundlePaths, rpcPort uint32) error {
	enabled, err := WebviewHostTransportEnabledFromBuildConfig(bundlePaths)
	if err != nil {
		return err
	}
	if err := c.SetWebviewHostTransportEnabled(enabled); err != nil {
		return err
	}
	fullPreload, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "preload-full.js"))
	if err != nil {
		return err
	}
	sandboxedPreload, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "preload-sandboxed.js"))
	if err != nil {
		return err
	}
	fullCString, freeFull, err := cString(string(fullPreload), "preload-full.js")
	if err != nil {
		return err
	}
	defer freeFull()
	sandboxedCString, freeSandboxed, err := cString(string(sandboxedPreload), "preload-sandboxed.js")
	if err != nil {
		return err
	}
	defer freeSandboxed()
	defer pinCoreCall()()
	ok := C.eb_call_configure_webview_runtime(
		c.symbol("configureWebviewRuntime"),
		C.uint32_t(rpcPort),
		fullCString,
		sandboxedCString,
	)
	if !bool(ok) {
		return errors.New(c.lastErrorPinned())
	}
	return nil
}

func (c *Core) CreateWindow(options WindowOptions) (uint32, error) {
	title, freeTitle, err := cString(options.Title, "window title")
	if err != nil {
		return 0, err
	}
	defer freeTitle()
	titleBarStyle, freeTitleBarStyle, err := cString(options.TitleBarStyle, "title bar style")
	if err != nil {
		return 0, err
	}
	defer freeTitleBarStyle()

	style := options.Style
	defer pinCoreCall()()
	styleMask := C.eb_call_get_window_style(
		c.symbol("getWindowStyle"),
		cbool(style.Borderless),
		cbool(style.Titled),
		cbool(style.Closable),
		cbool(style.Miniaturizable),
		cbool(style.Resizable),
		cbool(style.UnifiedTitleAndToolbar),
		cbool(style.FullScreen),
		cbool(style.FullSizeContentView),
		cbool(style.UtilityWindow),
		cbool(style.DocModalWindow),
		cbool(style.NonactivatingPanel),
		cbool(style.HUDWindow),
	)

	windowID := C.eb_call_create_window(
		c.symbol("createWindow"),
		C.double(options.Frame.X),
		C.double(options.Frame.Y),
		C.double(options.Frame.Width),
		C.double(options.Frame.Height),
		styleMask,
		titleBarStyle,
		cbool(options.Transparent),
		title,
		cbool(options.Hidden),
		cbool(options.Activate),
		cbool(options.Centered),
		C.double(options.TrafficLightOffset.X),
		C.double(options.TrafficLightOffset.Y),
		// Native window and view ownership ends on close, even without an app callback.
		cbool(options.Callbacks.Close != nil || c.symbol("electrobunSaveAs") != nil || c.hasFileDrag() || c.trackWebviews()),
		cbool(options.Callbacks.Move != nil),
		cbool(options.Callbacks.Resize != nil),
		cbool(options.Callbacks.Focus != nil),
		cbool(options.Callbacks.Blur != nil),
		cbool(options.Callbacks.Key != nil),
		cbool(options.Callbacks.ShouldClose != nil),
	)
	if windowID == 0 {
		return 0, errors.New(c.lastErrorPinned())
	}
	registerWindowCallbacks(uint32(windowID), options.Callbacks)
	return uint32(windowID), nil
}

func (c *Core) SetWindowTitle(windowID uint32, title string) error {
	titleCString, freeTitle, err := cString(title, "window title")
	if err != nil {
		return err
	}
	defer freeTitle()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("setWindowTitle"), C.uint32_t(windowID), titleCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) MinimizeWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("minimizeWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) RestoreWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("restoreWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowMinimized(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowMinimized"), C.uint32_t(windowID)))
}

func (c *Core) MaximizeWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("maximizeWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) UnmaximizeWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("unmaximizeWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowMaximized(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowMaximized"), C.uint32_t(windowID)))
}

func (c *Core) SetWindowFullScreen(windowID uint32, fullScreen bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWindowFullScreen"), C.uint32_t(windowID), cbool(fullScreen))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowFullScreen(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowFullScreen"), C.uint32_t(windowID)))
}

func (c *Core) SetWindowAlwaysOnTop(windowID uint32, alwaysOnTop bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWindowAlwaysOnTop"), C.uint32_t(windowID), cbool(alwaysOnTop))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowAlwaysOnTop(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowAlwaysOnTop"), C.uint32_t(windowID)))
}

func (c *Core) SetWindowVisibleOnAllWorkspaces(windowID uint32, visible bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWindowVisibleOnAllWorkspaces"), C.uint32_t(windowID), cbool(visible))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowVisibleOnAllWorkspaces(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowVisibleOnAllWorkspaces"), C.uint32_t(windowID)))
}

func (c *Core) ShowWindow(windowID uint32, activate bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("showWindow"), C.uint32_t(windowID), cbool(activate))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ActivateWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("activateWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) HideWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("hideWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsWindowVisible(windowID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("isWindowVisible"), C.uint32_t(windowID)))
}

func (c *Core) SetWindowButtonPosition(windowID uint32, x, y float64) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64_f64(c.symbol("setWindowButtonPosition"), C.uint32_t(windowID), C.double(x), C.double(y))
	return c.ensureLastCallSucceeded()
}

func (c *Core) GetWindowButtonPosition(windowID uint32) (Point, error) {
	var x, y C.double
	defer pinCoreCall()()
	C.eb_call_get_window_point(c.symbol("getWindowButtonPosition"), C.uint32_t(windowID), &x, &y)
	if err := c.ensureLastCallSucceeded(); err != nil {
		return Point{}, err
	}
	return Point{X: float64(x), Y: float64(y)}, nil
}

func (c *Core) SetWindowPosition(windowID uint32, x, y float64) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64_f64(c.symbol("setWindowPosition"), C.uint32_t(windowID), C.double(x), C.double(y))
	return c.ensureLastCallSucceeded()
}

func (c *Core) CenterWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("centerWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWindowSize(windowID uint32, width, height float64) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64_f64(c.symbol("setWindowSize"), C.uint32_t(windowID), C.double(width), C.double(height))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWindowFrame(windowID uint32, frame Rect) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64_f64_f64_f64(c.symbol("setWindowFrame"), C.uint32_t(windowID), C.double(frame.X), C.double(frame.Y), C.double(frame.Width), C.double(frame.Height))
	return c.ensureLastCallSucceeded()
}

func (c *Core) GetWindowFrame(windowID uint32) (Rect, error) {
	var x, y, width, height C.double
	defer pinCoreCall()()
	C.eb_call_get_window_frame(c.symbol("getWindowFrame"), C.uint32_t(windowID), &x, &y, &width, &height)
	if err := c.ensureLastCallSucceeded(); err != nil {
		return Rect{}, err
	}
	return NewRect(float64(x), float64(y), float64(width), float64(height)), nil
}

// GetWindowContentBounds returns window-local logical pixels, excluding decorations.
func (c *Core) GetWindowContentBounds(windowID uint32) (Rect, error) {
	fn := c.symbol("getWindowContentSize")
	if fn == nil {
		return Rect{}, errors.ErrUnsupported
	}
	var width, height C.double
	C.eb_call_get_window_point(fn, C.uint32_t(windowID), &width, &height)
	// This Core query leaves its outputs untouched if the window was closed.
	if !(width > 0 && height > 0) {
		return Rect{}, errors.New("window content bounds unavailable")
	}
	return NewRect(0, 0, float64(width), float64(height)), nil
}

// ListWindowIDs returns a sorted snapshot, including hidden windows.
// An ID is borrowed and may become invalid if the window closes.
func (c *Core) ListWindowIDs() ([]uint32, error) {
	fn := c.symbol("electrobunListWindowIds")
	if fn == nil {
		return nil, errors.ErrUnsupported
	}
	var ids []uint32
	var count C.uint32_t
	// A window can appear between sizing and filling. Bound retries and
	// allocations even if a mismatched Core reports an invalid size.
	for attempt := 0; attempt < 4; attempt++ {
		status := C.eb_call_list_windows(fn, (*C.uint32_t)(unsafe.Pointer(unsafe.SliceData(ids))), C.uint32_t(len(ids)), &count)
		if status == 0 && int(count) <= len(ids) {
			return ids[:count], nil
		}
		const bufferTooSmall = 7
		if status != bufferTooSmall || int(count) <= len(ids) || count > 1<<20 {
			return nil, fmt.Errorf("list windows: status %d, count %d", status, count)
		}
		ids = make([]uint32, count)
	}
	return nil, errors.New("window list kept growing")
}

func (c *Core) CloseWindow(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("closeWindow"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) RequestWindowClose(windowID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("requestWindowClose"), C.uint32_t(windowID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) CreateWebview(options WebviewOptions) (uint32, error) {
	renderer, freeRenderer, err := cString(string(options.Renderer), "renderer")
	if err != nil {
		return 0, err
	}
	defer freeRenderer()
	url, freeURL, err := cString(options.URL, "webview url")
	if err != nil {
		return 0, err
	}
	defer freeURL()
	partition, freePartition, err := cString(options.Partition, "partition")
	if err != nil {
		return 0, err
	}
	defer freePartition()
	secretKey, freeSecretKey, err := cString(options.SecretKey, "secret key")
	if err != nil {
		return 0, err
	}
	defer freeSecretKey()
	preload, freePreload, err := cString(options.Preload, "preload")
	if err != nil {
		return 0, err
	}
	defer freePreload()
	viewsRoot, freeViewsRoot, err := cString(options.ViewsRoot, "views root")
	if err != nil {
		return 0, err
	}
	defer freeViewsRoot()

	hostBridge := options.Callbacks.HostBridge
	if hostBridge == nil {
		hostBridge = options.Callbacks.BunBridge
	}
	defer pinCoreCall()()
	C.eb_call_bool_bool(
		c.symbol("setNextWebviewAllowedProtocols"),
		cbool(options.AllowedProtocols.Views),
		cbool(options.AllowedProtocols.AppData),
	)
	webviewID := C.eb_call_create_webview(
		c.symbol("createWebview"),
		C.uint32_t(options.WindowID),
		C.uint32_t(options.HostWebviewID),
		renderer,
		url,
		C.double(options.Frame.X),
		C.double(options.Frame.Y),
		C.double(options.Frame.Width),
		C.double(options.Frame.Height),
		cbool(options.AutoResize),
		partition,
		cbool(options.Callbacks.DecideNavigation != nil),
		cbool(options.Callbacks.Event != nil),
		cbool(options.Callbacks.EventBridge != nil),
		cbool(hostBridge != nil),
		cbool(options.Callbacks.InternalBridge != nil),
		secretKey,
		preload,
		viewsRoot,
		cbool(options.Sandbox),
		cbool(options.StartTransparent),
		cbool(options.StartPassthrough),
		cbool(options.SpellCheck),
	)
	if webviewID == 0 {
		return 0, errors.New(c.lastErrorPinned())
	}
	callbacks := options.Callbacks
	callbacks.HostBridge = hostBridge
	registerWebviewCallbacks(uint32(webviewID), options.WindowID, c.trackWebviews(), callbacks)
	return uint32(webviewID), nil
}

func (c *Core) ResizeWebview(webviewID uint32, frame Rect, masksJSON string) error {
	masks, freeMasks, err := cString(masksJSON, "resize masks json")
	if err != nil {
		return err
	}
	defer freeMasks()
	defer pinCoreCall()()
	C.eb_call_resize_webview(c.symbol("resizeWebview"), C.uint32_t(webviewID), C.double(frame.X), C.double(frame.Y), C.double(frame.Width), C.double(frame.Height), masks)
	return c.ensureLastCallSucceeded()
}

func (c *Core) LoadURLInWebview(webviewID uint32, url string) error {
	urlCString, freeURL, err := cString(url, "webview url")
	if err != nil {
		return err
	}
	defer freeURL()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("loadURLInWebView"), C.uint32_t(webviewID), urlCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) LoadHTMLInWebview(webviewID uint32, html string) error {
	htmlCString, freeHTML, err := cString(html, "webview html")
	if err != nil {
		return err
	}
	defer freeHTML()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("loadHTMLInWebView"), C.uint32_t(webviewID), htmlCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) FocusWebview(webviewID uint32) error {
	fn := c.symbol("webviewFocus")
	if fn == nil {
		return errors.ErrUnsupported
	}
	defer pinCoreCall()()
	C.eb_call_u32(fn, C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) CanWebviewGoBack(webviewID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("webviewCanGoBack"), C.uint32_t(webviewID)))
}

func (c *Core) CanWebviewGoForward(webviewID uint32) bool {
	return bool(C.eb_call_u32_bool_ret(c.symbol("webviewCanGoForward"), C.uint32_t(webviewID)))
}

func (c *Core) WebviewGoBack(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewGoBack"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) WebviewGoForward(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewGoForward"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ReloadWebview(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewReload"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) RemoveWebview(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewRemove"), C.uint32_t(webviewID))
	forgetWebviewCallbacks(webviewID)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewHTMLContent(webviewID uint32, html string) error {
	htmlCString, freeHTML, err := cString(html, "webview html")
	if err != nil {
		return err
	}
	defer freeHTML()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("setWebviewHTMLContent"), C.uint32_t(webviewID), htmlCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewTransparent(webviewID uint32, transparent bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("webviewSetTransparent"), C.uint32_t(webviewID), cbool(transparent))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewPassthrough(webviewID uint32, passthrough bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("webviewSetPassthrough"), C.uint32_t(webviewID), cbool(passthrough))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewHidden(webviewID uint32, hidden bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("webviewSetHidden"), C.uint32_t(webviewID), cbool(hidden))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewSpellCheck(webviewID uint32, enabled bool) (bool, error) {
	defer pinCoreCall()()
	supported := bool(C.eb_call_u32_bool_bool_ret(c.symbol("webviewSetSpellCheck"), C.uint32_t(webviewID), cbool(enabled)))
	if err := c.ensureLastCallSucceeded(); err != nil {
		return false, err
	}
	return supported, nil
}

func (c *Core) SetWebviewNavigationRules(webviewID uint32, rulesJSON string) error {
	rules, freeRules, err := cString(rulesJSON, "navigation rules json")
	if err != nil {
		return err
	}
	defer freeRules()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("setWebviewNavigationRules"), C.uint32_t(webviewID), rules)
	return c.ensureLastCallSucceeded()
}

func (c *Core) WebviewFindInPage(webviewID uint32, text string, forward, matchCase bool) error {
	textCString, freeText, err := cString(text, "find text")
	if err != nil {
		return err
	}
	defer freeText()
	defer pinCoreCall()()
	C.eb_call_u32_string_bool_bool(c.symbol("webviewFindInPage"), C.uint32_t(webviewID), textCString, cbool(forward), cbool(matchCase))
	return c.ensureLastCallSucceeded()
}

func (c *Core) WebviewStopFind(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewStopFind"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) OpenWebviewDevtools(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewOpenDevTools"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) CloseWebviewDevtools(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewCloseDevTools"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ToggleWebviewDevtools(webviewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("webviewToggleDevTools"), C.uint32_t(webviewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWebviewPageZoom(webviewID uint32, zoomLevel float64) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64(c.symbol("webviewSetPageZoom"), C.uint32_t(webviewID), C.double(zoomLevel))
	return c.ensureLastCallSucceeded()
}

func (c *Core) GetWebviewPageZoom(webviewID uint32) float64 {
	return float64(C.eb_call_u32_f64_ret(c.symbol("webviewGetPageZoom"), C.uint32_t(webviewID)))
}

func (c *Core) SendInternalMessageToWebviewJSON(webviewID uint32, messageJSON string) error {
	message, freeMessage, err := cString(messageJSON, "internal message")
	if err != nil {
		return err
	}
	defer freeMessage()
	defer pinCoreCall()()
	ok := C.eb_call_send_host_message(c.symbol("sendInternalMessageToWebview"), C.uint32_t(webviewID), message)
	if !bool(ok) {
		return errors.New(c.lastErrorPinned())
	}
	return nil
}

func (c *Core) CreateWGPUView(options WGPUViewOptions) (uint32, error) {
	defer pinCoreCall()()
	viewID := C.eb_call_create_wgpu_view(
		c.symbol("createWGPUView"),
		C.uint32_t(options.WindowID),
		C.double(options.Frame.X),
		C.double(options.Frame.Y),
		C.double(options.Frame.Width),
		C.double(options.Frame.Height),
		cbool(options.StartTransparent),
		cbool(options.StartPassthrough),
		cbool(options.Hidden),
	)
	if viewID == 0 {
		return 0, errors.New(c.lastErrorPinned())
	}
	if c.hasFileDrag() {
		trackFileView(uint32(viewID), options.WindowID)
	}
	return uint32(viewID), nil
}

func (c *Core) SetWGPUViewFrame(viewID uint32, frame Rect) error {
	defer pinCoreCall()()
	C.eb_call_u32_f64_f64_f64_f64(c.symbol("setWGPUViewFrame"), C.uint32_t(viewID), C.double(frame.X), C.double(frame.Y), C.double(frame.Width), C.double(frame.Height))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ResizeWGPUView(viewID uint32, frame Rect, masksJSON string) error {
	masks, freeMasks, err := cString(masksJSON, "resize masks json")
	if err != nil {
		return err
	}
	defer freeMasks()
	defer pinCoreCall()()
	C.eb_call_resize_webview(c.symbol("resizeWGPUView"), C.uint32_t(viewID), C.double(frame.X), C.double(frame.Y), C.double(frame.Width), C.double(frame.Height), masks)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWGPUViewTransparent(viewID uint32, transparent bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWGPUViewTransparent"), C.uint32_t(viewID), cbool(transparent))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWGPUViewPassthrough(viewID uint32, passthrough bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWGPUViewPassthrough"), C.uint32_t(viewID), cbool(passthrough))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetWGPUViewHidden(viewID uint32, hidden bool) error {
	defer pinCoreCall()()
	C.eb_call_u32_bool(c.symbol("setWGPUViewHidden"), C.uint32_t(viewID), cbool(hidden))
	return c.ensureLastCallSucceeded()
}

func (c *Core) RemoveWGPUView(viewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("removeWGPUView"), C.uint32_t(viewID))
	if err := c.ensureLastCallSucceeded(); err != nil {
		return err
	}
	removeFileView(viewID)
	return nil
}

func (c *Core) GetWGPUViewPointer(viewID uint32) (unsafe.Pointer, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_u32_ptr_ret(c.symbol("getWGPUViewPointer"), C.uint32_t(viewID))
	if ptr == nil {
		return nil, errors.New(c.lastErrorPinned())
	}
	return ptr, nil
}

func (c *Core) GetWGPUViewNativeHandle(viewID uint32) (unsafe.Pointer, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_u32_ptr_ret(c.symbol("getWGPUViewNativeHandle"), C.uint32_t(viewID))
	if ptr == nil {
		return nil, errors.New(c.lastErrorPinned())
	}
	return ptr, nil
}

func (c *Core) RunWGPUViewTest(viewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("runWGPUViewTest"), C.uint32_t(viewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ToggleWGPUViewTestShader(viewID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("toggleWGPUViewTestShader"), C.uint32_t(viewID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) EvaluateJavaScriptWithNoCompletion(webviewID uint32, script string) error {
	scriptCString, freeScript, err := cString(script, "javascript")
	if err != nil {
		return err
	}
	defer freeScript()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("evaluateJavaScriptWithNoCompletion"), C.uint32_t(webviewID), scriptCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SendHostMessageToWebviewJSON(webviewID uint32, messageJSON string) error {
	message, freeMessage, err := cString(messageJSON, "host message")
	if err != nil {
		return err
	}
	defer freeMessage()
	ok := C.eb_call_send_host_message(c.symbol("sendHostMessageToWebviewViaTransport"), C.uint32_t(webviewID), message)
	if !bool(ok) {
		return c.EvaluateJavaScriptWithNoCompletion(
			webviewID,
			fmt.Sprintf("window.__electrobun.receiveMessageFromHost(%s);", messageJSON),
		)
	}
	return nil
}

func (c *Core) PopNextQueuedHostMessageString() (uint32, string, bool) {
	var webviewID C.uint32_t
	ptr := C.eb_call_pop_host_message(c.symbol("popNextQueuedHostMessage"), &webviewID)
	if ptr == nil {
		return 0, "", false
	}
	message := C.GoString(ptr)
	C.eb_call_free_core_string(c.symbol("freeCoreString"), ptr)
	return uint32(webviewID), message, true
}

func (c *Core) CreateTray(options TrayOptions) (uint32, error) {
	title, freeTitle, err := cString(options.Title, "tray title")
	if err != nil {
		return 0, err
	}
	defer freeTitle()
	image, freeImage, err := cString(options.Image, "tray image")
	if err != nil {
		return 0, err
	}
	defer freeImage()
	setStatusItemHandler(options.Handler)
	defer pinCoreCall()()
	trayID := C.eb_call_create_tray(c.symbol("createTray"), title, image, cbool(options.IsTemplate), C.uint32_t(options.Width), C.uint32_t(options.Height), cbool(options.Handler != nil))
	if trayID == 0 {
		return 0, errors.New(c.lastErrorPinned())
	}
	return uint32(trayID), nil
}

func (c *Core) ShowTray(trayID uint32) error {
	defer pinCoreCall()()
	if !bool(C.eb_call_show_tray(c.symbol("showTray"), C.uint32_t(trayID))) {
		return errors.New(c.lastErrorPinned())
	}
	return nil
}

func (c *Core) HideTray(trayID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("hideTray"), C.uint32_t(trayID))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetTrayTitle(trayID uint32, title string) error {
	titleCString, freeTitle, err := cString(title, "tray title")
	if err != nil {
		return err
	}
	defer freeTitle()
	defer pinCoreCall()()
	C.eb_call_u32_string(c.symbol("setTrayTitle"), C.uint32_t(trayID), titleCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetTrayImage(trayID uint32, image string) error {
	return c.replaceTrayValue("setTrayImage", trayID, image)
}

// SetTrayMenuJSON replaces the items while retaining the existing tray callback.
func (c *Core) SetTrayMenuJSON(trayID uint32, menuJSON string) error {
	if !validTrayMenuJSON(menuJSON) {
		return errors.New("invalid tray menu")
	}
	return c.replaceTrayValue("setTrayMenu", trayID, menuJSON)
}

func validTrayMenuJSON(menuJSON string) bool {
	var menu any
	return json.Unmarshal([]byte(menuJSON), &menu) == nil && validTrayMenu(menu, 0)
}

// Mirror Spark's menu checks before passing JSON to native menu parsers.
func validTrayMenu(value any, depth int) bool {
	items, ok := value.([]any)
	if !ok || depth > 8 {
		return false
	}
	for _, item := range items {
		fields, ok := item.(map[string]any)
		if !ok {
			return false
		}
		for name, field := range fields {
			switch name {
			case "type", "role", "label", "action", "accelerator":
				_, ok = field.(string)
			case "enabled", "hidden", "checked":
				_, ok = field.(bool)
			case "submenu":
				ok = validTrayMenu(field, depth+1)
			}
			if !ok {
				return false
			}
		}
	}
	return true
}

func (c *Core) replaceTrayValue(name string, trayID uint32, value string) error {
	fn := c.symbol(name)
	if fn == nil {
		return errors.ErrUnsupported
	}
	text, free, err := cString(value, name)
	if err != nil {
		return err
	}
	defer free()
	defer pinCoreCall()()
	C.eb_call_u32_string(fn, C.uint32_t(trayID), text)
	return c.ensureLastCallSucceeded()
}

func (c *Core) RemoveTray(trayID uint32) error {
	defer pinCoreCall()()
	C.eb_call_u32(c.symbol("removeTray"), C.uint32_t(trayID))
	if err := c.ensureLastCallSucceeded(); err != nil {
		return err
	}
	setTrayClickCallback(trayID, nil)
	return nil
}

func (c *Core) GetTrayBounds(trayID uint32) (Rect, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_u32_const_string_ret(c.symbol("getTrayBounds"), C.uint32_t(trayID))
	if ptr == nil {
		return Rect{}, errors.New(c.lastErrorPinned())
	}
	return ParseRectJSON(C.GoString(ptr)), nil
}

func (c *Core) SetDockIconVisible(visible bool) error {
	defer pinCoreCall()()
	C.eb_call_bool(c.symbol("setDockIconVisible"), cbool(visible))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsDockIconVisible() bool {
	return bool(C.eb_call_bool_ret(c.symbol("isDockIconVisible")))
}

func legacyDisplayJSON(c *Core, get unsafe.Pointer) ([]byte, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_string_ret(get)
	if ptr == nil {
		return nil, errors.New(c.lastErrorPinned())
	}
	return []byte(C.GoString(ptr)), nil
}

func (c *Core) GetPrimaryDisplay() (Display, error) {
	data, err := c.displayJSON(true)
	if err != nil {
		return Display{}, err
	}
	var display Display
	if err := json.Unmarshal(data, &display); err != nil {
		return Display{}, err
	}
	return display, nil
}

func (c *Core) GetAllDisplays() ([]Display, error) {
	data, err := c.displayJSON(false)
	if err != nil {
		return nil, err
	}
	var displays []Display
	if err := json.Unmarshal(data, &displays); err != nil {
		return nil, err
	}
	return displays, nil
}

func (c *Core) GetCursorScreenPoint() (Point, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_string_ret(c.symbol("getCursorScreenPoint"))
	if ptr == nil {
		return Point{}, errors.New(c.lastErrorPinned())
	}
	jsonValue := C.GoString(ptr)
	var point Point
	if err := json.Unmarshal([]byte(jsonValue), &point); err != nil {
		return Point{}, err
	}
	return point, nil
}

// CaptureScreenRegion captures a logical screen rectangle as tightly packed,
// row-major RGBA pixels. Fractional origins are aligned down to the logical
// pixel grid. The returned slice is exactly rect.Width * rect.Height * 4 bytes.
func (c *Core) CaptureScreenRegion(rect Rect) ([]byte, error) {
	return captureScreenRegionWith(rect, func(
		originX, originY float64,
		width, height uint32,
		pixels []byte,
	) bool {
		return bool(C.eb_call_capture_screen_region(
			c.symbol("captureScreenRegion"),
			C.double(originX),
			C.double(originY),
			C.uint32_t(width),
			C.uint32_t(height),
			(*C.uint8_t)(unsafe.Pointer(&pixels[0])),
			C.uint64_t(len(pixels)),
		))
	})
}

func captureScreenRegionWith(
	rect Rect,
	capture func(float64, float64, uint32, uint32, []byte) bool,
) ([]byte, error) {
	originX, originY, width, height, byteLength, err := screenCaptureRegionArgs(rect)
	if err != nil {
		return nil, err
	}

	pixels, err := allocateScreenCaptureBuffer(byteLength)
	if err != nil {
		return nil, err
	}

	if !capture(originX, originY, width, height, pixels) {
		return nil, errors.New("failed to capture screen region")
	}
	return pixels, nil
}

func screenCaptureRegionArgs(rect Rect) (float64, float64, uint32, uint32, uint64, error) {
	if math.IsNaN(rect.X) || math.IsInf(rect.X, 0) ||
		math.IsNaN(rect.Y) || math.IsInf(rect.Y, 0) {
		return 0, 0, 0, 0, 0, errors.New("screen capture origin must be finite")
	}

	maxUint32 := float64(^uint32(0))
	if math.IsNaN(rect.Width) || math.IsInf(rect.Width, 0) ||
		math.IsNaN(rect.Height) || math.IsInf(rect.Height, 0) ||
		rect.Width <= 0 || rect.Height <= 0 ||
		math.Trunc(rect.Width) != rect.Width || math.Trunc(rect.Height) != rect.Height ||
		rect.Width > maxUint32 || rect.Height > maxUint32 {
		return 0, 0, 0, 0, 0, errors.New("screen capture dimensions must be positive uint32 integers")
	}

	width := uint32(rect.Width)
	height := uint32(rect.Height)
	pixelCount := uint64(width) * uint64(height)
	if pixelCount > ^uint64(0)/4 {
		return 0, 0, 0, 0, 0, errors.New("screen capture RGBA byte length overflows uint64")
	}
	byteLength := pixelCount * 4
	if byteLength > uint64(^uint(0)>>1) {
		return 0, 0, 0, 0, 0, errors.New("screen capture RGBA byte length exceeds Go's maximum slice length")
	}

	return math.Floor(rect.X), math.Floor(rect.Y), width, height, byteLength, nil
}

func allocateScreenCaptureBuffer(byteLength uint64) (pixels []byte, err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			pixels = nil
			err = fmt.Errorf("failed to allocate screen capture RGBA buffer: %v", recovered)
		}
	}()
	return make([]byte, int(byteLength)), nil
}

func (c *Core) MoveToTrash(path string) (bool, error) {
	pathCString, freePath, err := cString(path, "path")
	if err != nil {
		return false, err
	}
	defer freePath()
	return bool(C.eb_call_string_bool_ret(c.symbol("moveToTrash"), pathCString)), nil
}

func (c *Core) ShowItemInFolder(path string) error {
	pathCString, freePath, err := cString(path, "path")
	if err != nil {
		return err
	}
	defer freePath()
	defer pinCoreCall()()
	C.eb_call_string(c.symbol("showItemInFolder"), pathCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) OpenExternal(url string) (bool, error) {
	urlCString, freeURL, err := cString(url, "url")
	if err != nil {
		return false, err
	}
	defer freeURL()
	return bool(C.eb_call_string_bool_ret(c.symbol("openExternal"), urlCString)), nil
}

func (c *Core) OpenPath(path string) (bool, error) {
	pathCString, freePath, err := cString(path, "path")
	if err != nil {
		return false, err
	}
	defer freePath()
	return bool(C.eb_call_string_bool_ret(c.symbol("openPath"), pathCString)), nil
}

func (c *Core) ShowNotification(options NotificationOptions) error {
	title, freeTitle, err := cString(options.Title, "notification title")
	if err != nil {
		return err
	}
	defer freeTitle()
	body, freeBody, err := cString(options.Body, "notification body")
	if err != nil {
		return err
	}
	defer freeBody()
	subtitle, freeSubtitle, err := cString(options.Subtitle, "notification subtitle")
	if err != nil {
		return err
	}
	defer freeSubtitle()
	defer pinCoreCall()()
	C.eb_call_notification(c.symbol("showNotification"), title, body, subtitle, cbool(options.Silent))
	return c.ensureLastCallSucceeded()
}

// NotificationCapabilities reports wrapper support, not OS permission.
func (c *Core) NotificationCapabilities() NotificationCapabilities {
	probe := c.symbol("notificationCapabilities")
	if probe == nil || c.symbol("setNotificationHandler") == nil || c.symbol("showNotificationWithOptions") == nil {
		return NotificationCapabilities{}
	}
	flags := C.eb_call_notification_capabilities(probe)
	return NotificationCapabilities{ClickEvents: flags&1 != 0, ForegroundPresentation: flags&2 != 0}
}

// SetNotificationHandler replaces the app-wide click callback. Pass nil to
// unsubscribe. The callback may keep its data or replace itself.
func (c *Core) SetNotificationHandler(handler func(NotificationClick)) error {
	fn := c.symbol("setNotificationHandler")
	if fn == nil {
		return errors.ErrUnsupported
	}
	// A registration may dispatch synchronously onto the UI thread. Never
	// wait on that thread for another registration to complete.
	if !notificationRegistration.TryLock() {
		return errors.New("notification registration in progress")
	}
	defer notificationRegistration.Unlock()
	if !bool(C.eb_call_notification_handler(fn, cbool(handler != nil))) {
		return errors.ErrUnsupported
	}
	callbackMu.Lock()
	notificationHandler = handler
	callbackMu.Unlock()
	return nil
}

// ShowNotificationWithOptions reports acceptance, not OS delivery.
func (c *Core) ShowNotificationWithOptions(options DesktopNotification) error {
	fn := c.symbol("showNotificationWithOptions")
	if fn == nil {
		return errors.ErrUnsupported
	}
	if len(options.ID) == 0 || len(options.ID) > 256 {
		return errors.New("notification ID must contain 1 to 256 UTF-8 bytes")
	}
	for _, text := range []string{options.ID, options.Title, options.Body, options.Subtitle} {
		if !utf8.ValidString(text) || strings.ContainsRune(text, 0) {
			return errors.New("notification text must be UTF-8 without NUL")
		}
	}
	if options.ShowWhenFocused == nil {
		show := true
		options.ShowWhenFocused = &show
	}
	payload, err := json.Marshal(options)
	if err != nil {
		return err
	}
	if len(payload) > 64<<10 {
		return errors.New("notification exceeds 64 KiB")
	}
	message := C.CString(string(payload))
	defer C.free(unsafe.Pointer(message))
	if !bool(C.eb_call_string_bool_ret(fn, message)) {
		return errors.New("notification request rejected")
	}
	return nil
}

const maxClipboardPNG = 16 << 20

func validClipboardPNG(data []byte) bool {
	return len(data) <= maxClipboardPNG && bytes.HasPrefix(data, []byte("\x89PNG\r\n\x1a\n"))
}

// ClipboardReadPNG copies at most 16 MiB into Go-owned memory. The second
// result is false if there is no usable PNG or it changed during the copy.
func (c *Core) ClipboardReadPNG() ([]byte, bool, error) {
	fn := c.symbol("clipboardCopyPNG")
	if fn == nil {
		return nil, false, errors.ErrUnsupported
	}
	size := C.eb_call_copy_png(fn, nil, 0)
	if size < 8 || size > maxClipboardPNG {
		return nil, false, nil
	}
	data := make([]byte, size)
	n := C.eb_call_copy_png(fn, (*C.uint8_t)(&data[0]), size)
	if n != size || !validClipboardPNG(data) {
		return nil, false, nil
	}
	return data, true, nil
}

// ClipboardWritePNG validates the signature and size before submitting to Core.
func (c *Core) ClipboardWritePNG(data []byte) error {
	fn := c.symbol("clipboardWriteImage")
	if fn == nil {
		return errors.ErrUnsupported
	}
	if !validClipboardPNG(data) {
		return errors.New("clipboard requires PNG data up to 16 MiB")
	}
	C.eb_call_write_image(fn, unsafe.Pointer(&data[0]), C.uint64_t(len(data)))
	return nil
}

func (c *Core) ClipboardReadText() (string, bool, error) {
	ptr := C.eb_call_string_ret(c.symbol("clipboardReadText"))
	if ptr == nil {
		return "", false, nil
	}
	text := C.GoString(ptr)
	return text, true, nil
}

func (c *Core) ClipboardWriteText(text string) error {
	textCString, freeText, err := cString(text, "clipboard text")
	if err != nil {
		return err
	}
	defer freeText()
	defer pinCoreCall()()
	C.eb_call_string(c.symbol("clipboardWriteText"), textCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) ClipboardClear() error {
	defer pinCoreCall()()
	C.eb_call_void(c.symbol("clipboardClear"))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ClipboardAvailableFormatsCSV() (string, error) {
	ptr := C.eb_call_string_ret(c.symbol("clipboardAvailableFormats"))
	if ptr == nil {
		return "", nil
	}
	formats := C.GoString(ptr)
	return formats, nil
}

func (c *Core) SetApplicationMenuJSON(menuJSON string, handler StatusItemHandler) error {
	menu, freeMenu, err := cString(menuJSON, "application menu json")
	if err != nil {
		return err
	}
	defer freeMenu()
	setStatusItemHandler(handler)
	defer pinCoreCall()()
	C.eb_call_menu(c.symbol("setApplicationMenu"), menu, cbool(handler != nil))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ShowContextMenuJSON(menuJSON string, handler StatusItemHandler) error {
	menu, freeMenu, err := cString(menuJSON, "context menu json")
	if err != nil {
		return err
	}
	defer freeMenu()
	setStatusItemHandler(handler)
	defer pinCoreCall()()
	C.eb_call_menu(c.symbol("showContextMenu"), menu, cbool(handler != nil))
	return c.ensureLastCallSucceeded()
}

func (c *Core) OpenFileDialog(options OpenFileDialogOptions) (string, error) {
	// The low-level C ABI returns a JSON array of selected paths.
	startingFolder, freeStartingFolder, err := cString(options.StartingFolder, "starting folder")
	if err != nil {
		return "", err
	}
	defer freeStartingFolder()
	allowedFileTypes, freeAllowedFileTypes, err := cString(options.AllowedFileTypes, "allowed file types")
	if err != nil {
		return "", err
	}
	defer freeAllowedFileTypes()
	ptr := C.eb_call_open_file_dialog(
		c.symbol("openFileDialog"),
		startingFolder,
		allowedFileTypes,
		boolInt(options.CanChooseFiles),
		boolInt(options.CanChooseDirectory),
		boolInt(options.AllowsMultipleSelection),
	)
	if ptr == nil {
		return "", nil
	}
	value := C.GoString(ptr)
	return value, nil
}

func (c *Core) ShowMessageBox(options MessageBoxOptions) (int, error) {
	boxType, freeBoxType, err := cString(options.BoxType, "message box type")
	if err != nil {
		return 0, err
	}
	defer freeBoxType()
	title, freeTitle, err := cString(options.Title, "message box title")
	if err != nil {
		return 0, err
	}
	defer freeTitle()
	message, freeMessage, err := cString(options.Message, "message box message")
	if err != nil {
		return 0, err
	}
	defer freeMessage()
	detail, freeDetail, err := cString(options.Detail, "message box detail")
	if err != nil {
		return 0, err
	}
	defer freeDetail()
	buttons, freeButtons, err := cString(strings.Join(options.Buttons, ","), "message box buttons")
	if err != nil {
		return 0, err
	}
	defer freeButtons()
	defer pinCoreCall()()
	response := C.eb_call_show_message_box(c.symbol("showMessageBox"), boxType, title, message, detail, buttons, C.int(options.DefaultID), C.int(options.CancelID))
	if err := c.ensureLastCallSucceeded(); err != nil {
		return 0, err
	}
	return int(response), nil
}

func (c *Core) SetGlobalShortcutCallback(handler func(string)) error {
	setGlobalShortcutHandler(handler)
	defer pinCoreCall()()
	C.eb_call_set_global_shortcut_callback(c.symbol("setGlobalShortcutCallback"), cbool(handler != nil))
	return c.ensureLastCallSucceeded()
}

func (c *Core) RegisterGlobalShortcut(accelerator string) (bool, error) {
	value, freeValue, err := cString(accelerator, "accelerator")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_bool_ret(c.symbol("registerGlobalShortcut"), value)), nil
}

func (c *Core) UnregisterGlobalShortcut(accelerator string) (bool, error) {
	value, freeValue, err := cString(accelerator, "accelerator")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_bool_ret(c.symbol("unregisterGlobalShortcut"), value)), nil
}

func (c *Core) UnregisterAllGlobalShortcuts() error {
	defer pinCoreCall()()
	C.eb_call_void(c.symbol("unregisterAllGlobalShortcuts"))
	return c.ensureLastCallSucceeded()
}

func (c *Core) IsGlobalShortcutRegistered(accelerator string) (bool, error) {
	value, freeValue, err := cString(accelerator, "accelerator")
	if err != nil {
		return false, err
	}
	defer freeValue()
	return bool(C.eb_call_string_bool_ret(c.symbol("isGlobalShortcutRegistered"), value)), nil
}

func (c *Core) SessionGetCookies(partition, filterJSON string) (string, error) {
	partitionCString, freePartition, err := cString(partition, "session partition")
	if err != nil {
		return "", err
	}
	defer freePartition()
	filterCString, freeFilter, err := cString(filterJSON, "cookie filter json")
	if err != nil {
		return "", err
	}
	defer freeFilter()
	ptr := C.eb_call_string_string_ret(c.symbol("sessionGetCookies"), partitionCString, filterCString)
	if ptr == nil {
		return "[]", nil
	}
	value := C.GoString(ptr)
	return value, nil
}

func (c *Core) SessionSetCookie(partition, cookieJSON string) (bool, error) {
	partitionCString, freePartition, err := cString(partition, "session partition")
	if err != nil {
		return false, err
	}
	defer freePartition()
	cookieCString, freeCookie, err := cString(cookieJSON, "cookie json")
	if err != nil {
		return false, err
	}
	defer freeCookie()
	return bool(C.eb_call_string_string_bool_ret(c.symbol("sessionSetCookie"), partitionCString, cookieCString)), nil
}

func (c *Core) SessionRemoveCookie(partition, url, name string) (bool, error) {
	partitionCString, freePartition, err := cString(partition, "session partition")
	if err != nil {
		return false, err
	}
	defer freePartition()
	urlCString, freeURL, err := cString(url, "cookie url")
	if err != nil {
		return false, err
	}
	defer freeURL()
	nameCString, freeName, err := cString(name, "cookie name")
	if err != nil {
		return false, err
	}
	defer freeName()
	return bool(C.eb_call_string_string_string_bool_ret(c.symbol("sessionRemoveCookie"), partitionCString, urlCString, nameCString)), nil
}

func (c *Core) SessionClearCookies(partition string) error {
	partitionCString, freePartition, err := cString(partition, "session partition")
	if err != nil {
		return err
	}
	defer freePartition()
	defer pinCoreCall()()
	C.eb_call_string(c.symbol("sessionClearCookies"), partitionCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SessionClearStorageData(partition, storageTypesJSON string) error {
	partitionCString, freePartition, err := cString(partition, "session partition")
	if err != nil {
		return err
	}
	defer freePartition()
	storageCString, freeStorage, err := cString(storageTypesJSON, "storage types json")
	if err != nil {
		return err
	}
	defer freeStorage()
	defer pinCoreCall()()
	C.eb_call_string_string(c.symbol("sessionClearStorageData"), partitionCString, storageCString)
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetURLOpenHandler(handler func(string)) error {
	setURLOpenHandler(handler)
	defer pinCoreCall()()
	C.eb_call_set_url_open_handler(c.symbol("setURLOpenHandler"), cbool(handler != nil))
	return c.ensureLastCallSucceeded()
}

func (c *Core) SetAppReopenHandler(handler func()) error {
	setAppReopenHandler(handler)
	defer pinCoreCall()()
	C.eb_call_set_app_reopen_handler(c.symbol("setAppReopenHandler"), cbool(handler != nil))
	return c.ensureLastCallSucceeded()
}

// SetQuitRequestedHandler overrides the default quit behaviour. The core calls
// the quit-requested handler when the last window closes (see
// SetExitOnLastWindowClosed, on by default), when the app is asked to terminate
// (Cmd+Q), and on SIGINT/SIGTERM. Pass nil to restore the SDK default, which
// stops the event loop so RunMainThread returns and main unwinds normally.
func (c *Core) SetQuitRequestedHandler(handler func()) error {
	if handler == nil {
		handler = func() { _ = c.StopEventLoop() }
	}
	setQuitRequestedHandler(handler)
	defer pinCoreCall()()
	C.eb_call_set_quit_requested_handler(c.symbol("setQuitRequestedHandler"), cbool(true))
	return c.ensureLastCallSucceeded()
}

// SetExitOnLastWindowClosed controls whether closing the last window quits the
// app. Enabled by default.
func (c *Core) SetExitOnLastWindowClosed(enabled bool) error {
	defer pinCoreCall()()
	C.eb_call_bool(c.symbol("setExitOnLastWindowClosed"), cbool(enabled))
	return c.ensureLastCallSucceeded()
}

func (c *Core) StopEventLoop() error {
	// Native registration is UI-owned. Detach before stopping the loop.
	c.detachTrayClicks()
	c.shutdownPower()
	_ = c.SetSystemAppearanceChangeHandler(nil)
	_ = c.SetDisplayChangeHandler(nil)
	_ = c.SetWebviewLifecycleWakeHandler(nil)
	callbackMu.RLock()
	hasListener := notificationHandler != nil
	callbackMu.RUnlock()
	if hasListener {
		_ = c.SetNotificationHandler(nil)
	}
	defer pinCoreCall()()
	C.eb_call_void(c.symbol("stopEventLoop"))
	if err := c.ensureLastCallSucceeded(); err != nil {
		return err
	}
	invalidateSaveAs(0)
	invalidateWebviews(0)
	invalidateFileViews(0)
	return nil
}

func (c *Core) WaitForShutdownComplete(timeoutMS int) error {
	defer pinCoreCall()()
	C.eb_call_int(c.symbol("waitForShutdownComplete"), C.int(timeoutMS))
	return c.ensureLastCallSucceeded()
}

func (c *Core) ForceExit(code int) {
	C.eb_call_int(c.symbol("forceExit"), C.int(code))
	os.Exit(code)
}

func (c *Core) WgpuCreateSurfaceForView(instance, viewPtr unsafe.Pointer) (unsafe.Pointer, error) {
	defer pinCoreCall()()
	ptr := C.eb_call_ptr_ptr_ptr_ret(c.symbol("wgpuCreateSurfaceForView"), instance, viewPtr)
	if ptr == nil {
		return nil, errors.New(c.lastErrorPinned())
	}
	return ptr, nil
}

func (c *Core) WgpuCreateAdapterDeviceMainThread(instance, surface unsafe.Pointer) (WgpuAdapterDevice, error) {
	pair, err := c.wgpuAdapterDevice(instance, surface)
	if err == nil || pair == (WgpuAdapterDevice{}) {
		return pair, err
	}
	// The raw SDK call borrows the instance and surface. Only the returned
	// handles belong to this call. The context constructor already has Dawn.
	native, loadErr := LoadWgpuNative()
	if loadErr != nil {
		return WgpuAdapterDevice{}, errors.Join(err, loadErr)
	}
	defer native.Close()
	native.release("wgpuDeviceRelease", pair.Device)
	native.release("wgpuAdapterRelease", pair.Adapter)
	return WgpuAdapterDevice{}, err
}

// Even on error the caller must release any handles written by the wrapper.
func (c *Core) wgpuAdapterDevice(instance, surface unsafe.Pointer) (WgpuAdapterDevice, error) {
	buffer := C.calloc(2, C.size_t(unsafe.Sizeof(uintptr(0))))
	if buffer == nil {
		return WgpuAdapterDevice{}, errors.New("failed to allocate WGPU adapter/device buffer")
	}
	defer C.free(buffer)
	defer pinCoreCall()()
	C.eb_call_ptr_ptr_ptr(c.symbol("wgpuCreateAdapterDeviceMainThread"), instance, surface, buffer)
	values := (*[2]unsafe.Pointer)(buffer)
	adapterDevice := WgpuAdapterDevice{Adapter: values[0], Device: values[1]}
	if err := c.ensureLastCallSucceeded(); err != nil {
		return adapterDevice, err
	}
	if adapterDevice.Adapter == nil || adapterDevice.Device == nil {
		return adapterDevice, errors.New("missing WGPU adapter or device")
	}
	return adapterDevice, nil
}

func (c *Core) WgpuSurfaceConfigureMainThread(surface, config unsafe.Pointer) error {
	defer pinCoreCall()()
	C.eb_call_ptr_ptr(c.symbol("wgpuSurfaceConfigureMainThread"), surface, config)
	return c.ensureLastCallSucceeded()
}

func (c *Core) WgpuSurfaceGetCurrentTextureMainThread(surface, surfaceTexture unsafe.Pointer) error {
	defer pinCoreCall()()
	C.eb_call_ptr_ptr(c.symbol("wgpuSurfaceGetCurrentTextureMainThread"), surface, surfaceTexture)
	return c.ensureLastCallSucceeded()
}

func (c *Core) WgpuSurfacePresentMainThread(surface unsafe.Pointer) (int, error) {
	defer pinCoreCall()()
	status := C.eb_call_ptr_int_ret(c.symbol("wgpuSurfacePresentMainThread"), surface)
	if err := c.ensureLastCallSucceeded(); err != nil {
		return 0, err
	}
	return int(status), nil
}

// RunMainThread runs the native event loop until the app quits. Call it from
// main() (the main goroutine, which this package pins to the main OS thread).
func (c *Core) RunMainThread(appInfo AppInfo) error {
	defer c.InsightsShutdown()
	defer c.updaterShutdownIfConfigured()
	identifier, freeIdentifier, err := cString(appInfo.Identifier, "app identifier")
	if err != nil {
		return err
	}
	defer freeIdentifier()
	name, freeName, err := cString(appInfo.Name, "app name")
	if err != nil {
		return err
	}
	defer freeName()
	channel, freeChannel, err := cString(appInfo.Channel, "app channel")
	if err != nil {
		return err
	}
	defer freeChannel()
	defer pinCoreCall()()
	defer c.detachLaunchWake()
	defer invalidateSaveAs(0)
	defer invalidateWebviews(0)
	defer invalidateFileViews(0)
	defer c.SetDisplayChangeHandler(nil)
	defer c.detachTrayClicks()
	defer c.shutdownPower()
	defer c.SetSystemAppearanceChangeHandler(nil)
	defer c.SetWebviewLifecycleWakeHandler(nil)
	status := C.eb_call_run_main_thread(c.symbol("electrobun_core_run_main_thread"), identifier, name, channel, 0)
	if status != 0 {
		return errors.New(c.lastErrorPinned())
	}
	return nil
}

// Core's last error belongs to the calling OS thread. Keep the native call,
// error query and copy together even if cgo yields to another goroutine.
// Use defer pinCoreCall()() immediately before the checked native call.
// Nested locks preserve the initial main-thread pin.
func pinCoreCall() func() {
	runtime.LockOSThread()
	return runtime.UnlockOSThread
}

// LastError snapshots the current OS thread's error. Use the error returned
// by each SDK operation instead of querying from another goroutine.
func (c *Core) LastError() string {
	defer pinCoreCall()()
	return c.lastErrorPinned()
}

func (c *Core) lastErrorPinned() string {
	ptr := C.eb_call_last_error(c.symbol("electrobun_core_last_error"))
	return cConstString(ptr)
}

func (c *Core) ensureLastCallSucceeded() error {
	message := c.lastErrorPinned()
	if message == "" {
		return nil
	}
	return errors.New(message)
}

func ResolveBundlePaths() (BundlePaths, error) {
	exePath, err := os.Executable()
	if err != nil {
		return BundlePaths{}, fmt.Errorf("failed to resolve executable path: %w", err)
	}
	exeDir := filepath.Dir(exePath)
	return BundlePaths{
		ExeDir:       exeDir,
		ResourcesDir: filepath.Clean(filepath.Join(exeDir, "..", "Resources")),
	}, nil
}

func ResolveAppInfoFromBundle(bundlePaths BundlePaths) (AppInfo, error) {
	versionJSON, err := os.ReadFile(filepath.Join(bundlePaths.ResourcesDir, "version.json"))
	if err != nil {
		return AppInfo{}, err
	}
	return AppInfo{
		Identifier: JsonStringField(string(versionJSON), "identifier", "sh.blackboard.electrobun"),
		Name:       JsonStringField(string(versionJSON), "name", "Electrobun"),
		Channel:    JsonStringField(string(versionJSON), "channel", "dev"),
	}, nil
}

func ResolvePaths(appInfo AppInfo) (Paths, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return Paths{}, err
	}
	appData := appDataDir(home)
	config := configDir(home)
	cache := cacheDir(home)
	logs := logsDir(home)
	return Paths{
		Home:      home,
		AppData:   appData,
		Config:    config,
		Cache:     cache,
		Temp:      tempDir(),
		Logs:      logs,
		Documents: filepath.Join(home, "Documents"),
		Downloads: filepath.Join(home, "Downloads"),
		Desktop:   filepath.Join(home, "Desktop"),
		Pictures:  filepath.Join(home, "Pictures"),
		Music:     filepath.Join(home, "Music"),
		Videos:    filepath.Join(home, "Videos"),
		UserData:  appScopedDir(appData, appInfo),
		UserCache: appScopedDir(cache, appInfo),
		UserLogs:  appScopedDir(logs, appInfo),
	}, nil
}

func appScopedDir(base string, appInfo AppInfo) string {
	if appInfo.Identifier == "" || appInfo.Channel == "" {
		return base
	}
	return filepath.Join(base, appInfo.Identifier, effectiveInstallRootName(appInfo.Channel))
}

func AllowAllNavigation(_ uint32, _ string) uint32 {
	return 1
}

func NoopWebviewEvent(_ uint32, _, _ string) {}

func NoopWebviewPostMessage(_ uint32, _ string) {}

func JsonStringLiteral(value string) string {
	bytes, _ := json.Marshal(value)
	return string(bytes)
}

func JsonStringField(source, key, fallback string) string {
	var obj map[string]json.RawMessage
	if json.Unmarshal([]byte(source), &obj) != nil {
		return fallback
	}
	var value string
	if raw, ok := obj[key]; ok && json.Unmarshal(raw, &value) == nil {
		return value
	}
	return fallback
}

func JsonOptionalStringField(source, key string) (string, bool) {
	var obj map[string]json.RawMessage
	if json.Unmarshal([]byte(source), &obj) != nil {
		return "", false
	}
	var value string
	if raw, ok := obj[key]; ok && json.Unmarshal(raw, &value) == nil {
		return value, true
	}
	return "", false
}

func JsonNumberField(source, key string) (float64, bool) {
	var obj map[string]json.RawMessage
	if json.Unmarshal([]byte(source), &obj) != nil {
		return 0, false
	}
	var value float64
	if raw, ok := obj[key]; ok && json.Unmarshal(raw, &value) == nil {
		return value, true
	}
	return 0, false
}

func JsonBoolField(source, key string) (bool, bool) {
	var obj map[string]json.RawMessage
	if json.Unmarshal([]byte(source), &obj) != nil {
		return false, false
	}
	var value bool
	if raw, ok := obj[key]; ok && json.Unmarshal(raw, &value) == nil {
		return value, true
	}
	return false, false
}

func JsonObjectField(source, key string) (string, bool) {
	var obj map[string]json.RawMessage
	if json.Unmarshal([]byte(source), &obj) != nil {
		return "", false
	}
	if raw, ok := obj[key]; ok && len(raw) > 0 && raw[0] == '{' {
		return string(raw), true
	}
	return "", false
}

func ParseRectJSON(source string) Rect {
	var rect Rect
	_ = json.Unmarshal([]byte(source), &rect)
	return rect
}

func ParseDisplayJSON(source string) Display {
	var display Display
	_ = json.Unmarshal([]byte(source), &display)
	return display
}

func cString(value, label string) (*C.char, func(), error) {
	if strings.ContainsRune(value, '\x00') {
		return nil, nil, fmt.Errorf("%s contains an interior null byte", label)
	}
	ptr := C.CString(value)
	return ptr, func() { C.free(unsafe.Pointer(ptr)) }, nil
}

func cConstString(ptr *C.char) string {
	if ptr == nil {
		return ""
	}
	return C.GoString(ptr)
}

func cbool(value bool) C.bool {
	if value {
		return C.bool(true)
	}
	return C.bool(false)
}

func boolInt(value bool) C.int {
	if value {
		return 1
	}
	return 0
}

func coreLibraryName() string {
	switch runtime.GOOS {
	case "windows":
		return "ElectrobunCore.dll"
	case "darwin":
		return "libElectrobunCore.dylib"
	default:
		return "libElectrobunCore.so"
	}
}

func wgpuLibraryName() string {
	switch runtime.GOOS {
	case "windows":
		return "webgpu_dawn.dll"
	case "darwin":
		return "libwebgpu_dawn.dylib"
	default:
		return "libwebgpu_dawn.so"
	}
}

func tempDir() string {
	if runtime.GOOS == "windows" {
		if value := os.Getenv("TEMP"); value != "" {
			return value
		}
		if value := os.Getenv("TMP"); value != "" {
			return value
		}
		return `C:\Temp`
	}
	if value := os.Getenv("TMPDIR"); value != "" {
		return value
	}
	if value := os.Getenv("TMP"); value != "" {
		return value
	}
	return "/tmp"
}

func appDataDir(home string) string {
	switch runtime.GOOS {
	case "darwin":
		return filepath.Join(home, "Library", "Application Support")
	case "windows":
		if value := os.Getenv("LOCALAPPDATA"); value != "" {
			return value
		}
		return filepath.Join(home, "AppData", "Local")
	default:
		if value := os.Getenv("XDG_DATA_HOME"); value != "" {
			return value
		}
		return filepath.Join(home, ".local", "share")
	}
}

func configDir(home string) string {
	switch runtime.GOOS {
	case "darwin":
		return filepath.Join(home, "Library", "Application Support")
	case "windows":
		if value := os.Getenv("APPDATA"); value != "" {
			return value
		}
		return filepath.Join(home, "AppData", "Roaming")
	default:
		if value := os.Getenv("XDG_CONFIG_HOME"); value != "" {
			return value
		}
		return filepath.Join(home, ".config")
	}
}

func cacheDir(home string) string {
	switch runtime.GOOS {
	case "darwin":
		return filepath.Join(home, "Library", "Caches")
	case "windows":
		if value := os.Getenv("LOCALAPPDATA"); value != "" {
			return value
		}
		return filepath.Join(home, "AppData", "Local")
	default:
		if value := os.Getenv("XDG_CACHE_HOME"); value != "" {
			return value
		}
		return filepath.Join(home, ".cache")
	}
}

func logsDir(home string) string {
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Logs")
	}
	return cacheDir(home)
}

var gpuUISymbols = []string{
	"create",
	"create_headless",
	"destroy",
	"scope_create",
	"scope_set_number",
	"scope_set_bool",
	"scope_set_string",
	"scope_set_action",
	"poll_action",
	"template_compile",
	"template_mount",
	"add_stylesheet",
	"query_selector",
	"get_value",
	"set_value",
	"get_rect",
	"attach_wgpu_view",
	"detach_view",
	"update",
	"pointer",
	"resize",
	"request_frame",
	"host_frames",
}

// GPUUI owns a native UI document. Use it from one app goroutine. Define
// signals and handlers before Mount. Pump events on that goroutine with
// Dispatch and Close the document before removing its WGPU view.
type GPUUI struct {
	id, scope C.uint32_t
	f         map[string]unsafe.Pointer
	actions   []func()
	attached  bool
}

func NewGPUUI() (*GPUUI, error) {
	paths, err := ResolveBundlePaths()
	if err != nil {
		return nil, err
	}
	return openGPUUI(filepath.Join(paths.ExeDir, strings.Replace(coreLibraryName(), "ElectrobunCore", "ElectrobunUI", 1)), false)
}

var gpuUILock sync.Mutex
var gpuUILibs = map[string]map[string]unsafe.Pointer{}

func loadGPUUI(path string) (map[string]unsafe.Pointer, error) {
	gpuUILock.Lock()
	defer gpuUILock.Unlock()
	if api := gpuUILibs[path]; api != nil {
		return api, nil
	}
	p := C.CString(path)
	defer C.free(unsafe.Pointer(p))
	lib := C.eb_dlopen(p)
	if lib == nil {
		return nil, fmt.Errorf("GPU UI: %s: %s", path, cConstString(C.eb_dlerror()))
	}
	// The host library must stay resident while native callbacks can be queued.
	api := make(map[string]unsafe.Pointer)
	for _, key := range gpuUISymbols {
		name := C.CString("ebui_" + key)
		api[key] = C.eb_dlsym(lib, name)
		C.free(unsafe.Pointer(name))
		if api[key] == nil {
			return nil, fmt.Errorf("missing ebui_%s in %s", key, path)
		}
	}
	gpuUILibs[path] = api
	return api, nil
}

func openGPUUI(path string, headless bool) (*GPUUI, error) {
	api, err := loadGPUUI(path)
	if err != nil {
		return nil, err
	}
	u := &GPUUI{f: api}
	if headless {
		u.id = C.ui_create_headless(u.f["create_headless"])
	} else {
		u.id = C.ui_create(u.f["create"])
	}
	u.scope = C.ui_scope_create(u.f["scope_create"], u.id, 0)
	if u.scope == 0 {
		u.Close()
		return nil, errors.New("GPU UI initialization failed")
	}
	return u, nil
}
func (u *GPUUI) Close() {
	if u.id == 0 {
		return
	}
	if u.attached {
		C.ui_detach_view(u.f["detach_view"], u.id)
	}
	C.ui_destroy(u.f["destroy"], u.id)
	u.id = 0
	u.actions = nil
}
func (u *GPUUI) Attach(core *Core, viewID uint32) error {
	if u.attached || u.id == 0 {
		return errors.New("invalid GPU UI attachment")
	}
	view, err := core.GetWGPUViewPointer(viewID)
	if err != nil {
		return err
	}
	paths, err := ResolveBundlePaths()
	if err != nil {
		return err
	}
	p := C.CString(filepath.Join(paths.ExeDir, wgpuLibraryName()))
	defer C.free(unsafe.Pointer(p))
	if !bool(C.ui_attach_wgpu_view(u.f["attach_wgpu_view"], u.id, view, p)) {
		return errors.New("GPU UI attachment failed")
	}
	u.attached = true
	return nil
}
func uiBytes(s string) *C.char { return (*C.char)(unsafe.Pointer(unsafe.StringData(s))) }
func (u *GPUUI) SetNumber(name string, v float64) bool {
	return C.ui_scope_set_number(u.f["scope_set_number"], u.id, u.scope, uiBytes(name), C.size_t(len(name)), C.double(v)) != 0
}
func (u *GPUUI) SetBool(name string, v bool) bool {
	return C.ui_scope_set_bool(u.f["scope_set_bool"], u.id, u.scope, uiBytes(name), C.size_t(len(name)), C.bool(v)) != 0
}
func (u *GPUUI) SetText(name, v string) bool {
	return C.ui_scope_set_string(u.f["scope_set_string"], u.id, u.scope, uiBytes(name), C.size_t(len(name)), uiBytes(v), C.size_t(len(v))) != 0
}
func (u *GPUUI) On(name string, handler func()) bool {
	if handler == nil || !bool(C.ui_scope_set_action(u.f["scope_set_action"], u.id, u.scope, uiBytes(name), C.size_t(len(name)), C.uint32_t(len(u.actions)+1))) {
		return false
	}
	u.actions = append(u.actions, handler)
	return true
}
func (u *GPUUI) Dispatch() int {
	n := 0
	for ; n < 256; n++ {
		token := C.ui_poll_action(u.f["poll_action"], u.id)
		if token == 0 || int(token) > len(u.actions) {
			break
		}
		u.actions[token-1]()
	}
	return n
}
func (u *GPUUI) Mount(html, css string) error {
	if css != "" && C.ui_add_stylesheet(u.f["add_stylesheet"], u.id, uiBytes(css), C.size_t(len(css))) == 0 {
		return errors.New("GPU UI stylesheet failed")
	}
	tpl := C.ui_template_compile(u.f["template_compile"], u.id, uiBytes(html), C.size_t(len(html)))
	if tpl == 0 || C.ui_template_mount(u.f["template_mount"], u.id, tpl, u.scope, 0, 0) == 0 {
		return errors.New("GPU UI template failed")
	}
	return nil
}
func (u *GPUUI) node(selector string) C.uint32_t {
	return C.ui_query_selector(u.f["query_selector"], u.id, 0, uiBytes(selector), C.size_t(len(selector)))
}
func (u *GPUUI) Value(selector string) (string, bool) {
	node := u.node(selector)
	if node == 0 {
		return "", false
	}
	var n C.size_t
	p := C.ui_get_value(u.f["get_value"], u.id, node, &n)
	return C.GoStringN(p, C.int(n)), p != nil
}
func (u *GPUUI) SetValue(selector, v string) bool {
	node := u.node(selector)
	if node == 0 {
		return false
	}
	C.ui_set_value(u.f["set_value"], u.id, node, uiBytes(v), C.size_t(len(v)))
	return true
}
func (u *GPUUI) Bounds(selector string) (Rect, bool) {
	var rect [4]C.float
	node := u.node(selector)
	if node == 0 || !bool(C.ui_get_rect(u.f["get_rect"], u.id, node, &rect[0])) {
		return Rect{}, false
	}
	return NewRect(float64(rect[0]), float64(rect[1]), float64(rect[2]), float64(rect[3])), true
}

// PositionWebview aligns an existing OOPIF with a template slot after layout.
func (u *GPUUI) PositionWebview(core *Core, id uint32, selector, masksJSON string) error {
	rect, ok := u.Bounds(selector)
	if !ok {
		return errors.New("missing webview slot")
	}
	return core.ResizeWebview(id, rect, masksJSON)
}
func (u *GPUUI) Resize(w, h, scale float32) {
	C.ui_resize(u.f["resize"], u.id, C.float(w), C.float(h), C.float(scale))
}
func (u *GPUUI) Update(seconds float64) bool {
	return bool(C.ui_update(u.f["update"], u.id, C.double(seconds)))
}
func (u *GPUUI) Pointer(kind uint8, x, y float32) {
	C.ui_pointer(u.f["pointer"], u.id, C.uint8_t(kind), C.float(x), C.float(y), 0, 0)
}
func (u *GPUUI) Frames() uint64 { return uint64(C.ui_host_frames(u.f["host_frames"], u.id)) }

func (u *GPUUI) RequestFrame() { C.ui_request_frame(u.f["request_frame"], u.id) }
