// Electrobun Odin SDK.
//
// A faithful port of package/src/sdks/zig/electrobun.zig. Dynamically loads the
// Electrobun native wrapper shared library (libElectrobunCore) at runtime and
// wraps its C ABI entry points.
//
// Naming follows the zig SDK (camelCase procs) so that porting a zig main to
// Odin is mechanical: zig `core.createWindow(options)` becomes
// `electrobun.createWindow(&core, options)`.
package electrobun

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

INSTALL_ROOT_NAME_ENVIRONMENT_VARIABLE :: "ELECTROBUN_INSTALL_ROOT_NAME"

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

Error :: enum {
	None,
	MissingCoreSymbol,
	LibraryLoadFailed,
	ElectrobunCoreFailure,
	InvalidExePath,
	InvalidRectJson,
	InvalidJson,
	InvalidRpcTransport,
	FileReadFailed,
	EnvVarNotFound,
	InvalidScreenCaptureRegion,
	AllocationFailed,
	UpdaterUnavailable,
	UpdaterRejected,
	UpdaterSchemaMismatch,
	InvalidPNG,
	InvalidNotification,
	InvalidTrayValue,
}

// Additive Core statuses (core/api.zig). These are distinct from legacy Error.
CoreStatus :: enum u32 {
	Ok              = 0,
	Unavailable     = 1,
	Denied          = 2,
	Cancelled       = 3,
	Failed          = 4,
	InvalidArgument = 5,
	InvalidHandle   = 6,
	BufferTooSmall  = 7,
	WouldBlock      = 8,
	Closed          = 9,
}

@(private = "file")
core_status :: proc(code: u32) -> CoreStatus {
	if code > u32(CoreStatus.Closed) { return .Failed }
	return CoreStatus(code)
}

// ---------------------------------------------------------------------------
// C ABI callback types (must match the zig SDK's callconv(.C) handler types)
// ---------------------------------------------------------------------------

WindowCloseHandler :: proc "c" (u32)
WindowShouldCloseHandler :: proc "c" (u32)
WindowMoveHandler :: proc "c" (u32, f64, f64)
WindowResizeHandler :: proc "c" (u32, f64, f64, f64, f64)
WindowFocusHandler :: proc "c" (u32)
WindowBlurHandler :: proc "c" (u32)
WindowKeyHandler :: proc "c" (u32, u32, u32, u32, u32)
DecideNavigationHandler :: proc "c" (u32, cstring) -> u32
WebviewRequestWakeHandler :: proc "c" (webview_id: u32)
WebviewLifecycleWakeHandler :: proc "c" (webview_id: u32)
WebviewEventHandler :: proc "c" (u32, cstring, cstring)
WebviewPostMessageHandler :: proc "c" (u32, cstring)
StatusItemHandler :: proc "c" (u32, cstring)
GlobalShortcutHandler :: proc "c" (cstring)
QuitRequestedHandler :: proc "c" ()
LaunchWakeHandler :: proc "c" ()
URLOpenHandler :: proc "c" (cstring)
AppReopenHandler :: proc "c" ()

// Quit-requested plumbing.
//
// The core invokes its quit-requested handler when the last window closes (see
// setExitOnLastWindowClosed, on by default), when the app is asked to terminate
// (Cmd+Q), and on SIGINT/SIGTERM. The JS SDK always registers a handler, which
// is why closing the last window quits a Bun app. Odin apps used to leave the
// handler unset, so the process kept running headless after the last window
// closed. `load` now installs the trampoline below so every Odin app gets the
// same default: stop the event loop, which lets runMainThread return and main
// unwind normally.
@(private = "file")
g_quit_requested_stop_event_loop: VoidFn

@(private = "file")
g_quit_requested_user_handler: QuitRequestedHandler

@(private = "file")
quit_requested_trampoline :: proc "c" () {
	if g_quit_requested_user_handler != nil {
		g_quit_requested_user_handler()
		return
	}
	if g_quit_requested_stop_event_loop != nil {
		g_quit_requested_stop_event_loop()
	}
}

// ---------------------------------------------------------------------------
// Public data types
// ---------------------------------------------------------------------------

Renderer :: enum {
	native,
	cef,
}

rendererName :: proc(renderer: Renderer) -> string {
	switch renderer {
	case .native:
		return "native"
	case .cef:
		return "cef"
	}
	return "native"
}

AppInfo :: struct {
	identifier: string,
	name:       string,
	channel:    string,
}

// Shared local identity for managed updates and Insights. Configuring identity
// does not start analytics collection or make network requests.
InstallationConfig :: struct {
	// Optional migration hint for an ID created by an older Insights build.
	appId:       string `json:"appId,omitempty"`,
	storagePath: string,
}

// Electrobun Insights runs in the native core. Configure it manually when a
// custom profile location is needed; packaged apps read build.json at load.
DEFAULT_INSIGHTS_API_URL :: "https://api.electrobun.dev"

InsightsConfig :: struct {
	appId:          string,
	// Empty uses Electrobun Insights. Override only for local or staging services.
	apiUrl:         string,
	// Collection is disabled unless explicitly enabled, on every build channel.
	enabled:        bool,
	storagePath:    string,
	version:        string,
	buildHash:      string,
	channel:        string,
	distribution:   string,
	updateAuthority: string,
	platform:       string,
	arch:           string,
}

OwnedAppInfo :: struct {
	identifier: string,
	name:       string,
	channel:    string,
}

ownedAppInfoDeinit :: proc(self: ^OwnedAppInfo, allocator: runtime.Allocator) {
	delete(self.identifier, allocator)
	delete(self.name, allocator)
	delete(self.channel, allocator)
}

borrowed :: proc(self: OwnedAppInfo) -> AppInfo {
	return {identifier = self.identifier, name = self.name, channel = self.channel}
}

// True only for the canonical stable and canary release channels.
appInfoIsPackaged :: proc(app_info: AppInfo) -> bool {
	return app_info.channel == "stable" || app_info.channel == "canary"
}

Rect :: struct {
	x:      f64,
	y:      f64,
	width:  f64,
	height: f64,
}

@(private = "file")
ScreenCaptureLayout :: struct {
	x:            f64,
	y:            f64,
	width:        u32,
	height:       u32,
	byte_len:     int,
	byte_len_u64: u64,
}

@(private = "file")
screen_capture_layout :: proc(rectangle: Rect) -> (layout: ScreenCaptureLayout, err: Error) {
	if math.is_nan(rectangle.x) || math.is_inf(rectangle.x) ||
	   math.is_nan(rectangle.y) || math.is_inf(rectangle.y) ||
	   math.is_nan(rectangle.width) || math.is_inf(rectangle.width) ||
	   math.is_nan(rectangle.height) || math.is_inf(rectangle.height) {
		return {}, .InvalidScreenCaptureRegion
	}

	max_dimension := f64(max(u32))
	if rectangle.width <= 0 || rectangle.height <= 0 ||
	   rectangle.width != math.floor(rectangle.width) ||
	   rectangle.height != math.floor(rectangle.height) ||
	   rectangle.width > max_dimension || rectangle.height > max_dimension {
		return {}, .InvalidScreenCaptureRegion
	}

	width := u32(rectangle.width)
	height := u32(rectangle.height)
	pixel_count := u64(width) * u64(height)
	if pixel_count > u64(max(int)) / 4 {
		return {}, .InvalidScreenCaptureRegion
	}
	byte_len_u64 := pixel_count * 4

	return ScreenCaptureLayout{
		x = math.floor(rectangle.x),
		y = math.floor(rectangle.y),
		width = width,
		height = height,
		byte_len = int(byte_len_u64),
		byte_len_u64 = byte_len_u64,
	}, .None
}

DEFAULT_RECT :: Rect{0, 0, 800, 600}

TrafficLightOffset :: struct {
	x: f64,
	y: f64,
}

WindowStyle :: struct {
	borderless:                bool,
	titled:                    bool,
	closable:                  bool,
	miniaturizable:            bool,
	resizable:                 bool,
	unified_title_and_toolbar: bool,
	full_screen:               bool,
	full_size_content_view:    bool,
	utility_window:            bool,
	doc_modal_window:          bool,
	nonactivating_panel:       bool,
	hud_window:                bool,
}

DEFAULT_WINDOW_STYLE :: WindowStyle {
	titled         = true,
	closable       = true,
	miniaturizable = true,
	resizable      = true,
}

WindowCallbacks :: struct {
	close:        WindowCloseHandler,
	should_close: WindowShouldCloseHandler,
	move:         WindowMoveHandler,
	resize:       WindowResizeHandler,
	focus:        WindowFocusHandler,
	blur:         WindowBlurHandler,
	key:          WindowKeyHandler,
}

WindowOptions :: struct {
	title:                string,
	frame:                Rect,
	style:                WindowStyle,
	title_bar_style:      string,
	transparent:          bool,
	hidden:               bool,
	activate:             bool,
	centered:             bool,
	traffic_light_offset: TrafficLightOffset,
	callbacks:            WindowCallbacks,
}

// Mirrors the zig SDK's WindowOptions default field values.
defaultWindowOptions :: proc(title: string) -> WindowOptions {
	return {
		title = title,
		frame = DEFAULT_RECT,
		style = DEFAULT_WINDOW_STYLE,
		title_bar_style = "default",
		activate = true,
		centered = false,
	}
}

WebviewCallbacks :: struct {
	decide_navigation: DecideNavigationHandler,
	event:             WebviewEventHandler,
	event_bridge:      WebviewPostMessageHandler,
	host_bridge:       WebviewPostMessageHandler,
	bun_bridge:        WebviewPostMessageHandler,
	internal_bridge:   WebviewPostMessageHandler,
}

AllowedProtocols :: struct {
	views:    bool,
	app_data: bool,
}

WebviewOptions :: struct {
	window_id:         u32,
	host_webview_id:   u32,
	renderer:          Renderer,
	url:               string,
	frame:             Rect,
	auto_resize:       bool,
	partition:         string,
	callbacks:         WebviewCallbacks,
	secret_key:        string,
	preload:           string,
	views_root:        string,
	allowed_protocols: AllowedProtocols,
	sandbox:           bool,
	start_transparent: bool,
	start_passthrough: bool,
	// Effective only for macOS native WKWebView. Other renderers report false.
	spell_check:       bool,
}

// Mirrors the zig SDK's WebviewOptions default field values.
defaultWebviewOptions :: proc(window_id: u32) -> WebviewOptions {
	return {
		window_id = window_id,
		renderer = .native,
		frame = DEFAULT_RECT,
		auto_resize = true,
		partition = "persist:default",
		allowed_protocols = {views = true},
		sandbox = true,
	}
}

WGPUViewOptions :: struct {
	window_id:         u32,
	frame:             Rect,
	auto_resize:       bool,
	start_transparent: bool,
	start_passthrough: bool,
}

defaultWGPUViewOptions :: proc(window_id: u32) -> WGPUViewOptions {
	return {window_id = window_id, frame = DEFAULT_RECT, auto_resize = true}
}

TrayOptions :: struct {
	title:       string,
	image:       string,
	is_template: bool,
	width:       u32,
	height:      u32,
}

defaultTrayOptions :: proc(image: string) -> TrayOptions {
	return {image = image, width = 18, height = 18}
}

Display :: struct {
	id:          i64,
	bounds:      Rect,
	workArea:    Rect,
	scaleFactor: f64,
	isPrimary:   bool,
}

Point :: struct {
	x: f64,
	y: f64,
}

NotificationOptions :: struct {
	title:    string,
	body:     string,
	subtitle: string,
	silent:   bool,
}

// Use defaultInteractiveNotificationOptions for foreground presentation. The click
// identifier is supplied by the app. Data is borrowed through submission.
InteractiveNotificationOptions :: struct {
	id:              string,
	title:           string,
	body:            string,
	subtitle:        string,
	silent:          bool,
	showWhenFocused: bool,
	data:            json.Value,
}

defaultInteractiveNotificationOptions :: proc(id, title: string) -> InteractiveNotificationOptions {
	return {id = id, title = title, showWhenFocused = true}
}

NotificationCapabilities :: struct {
	click_events:            bool,
	foreground_presentation: bool,
}

Cookie :: struct {
	name:           string,
	value:          string,
	domain:         Maybe(string),
	path:           Maybe(string),
	secure:         Maybe(bool),
	httpOnly:       Maybe(bool),
	sameSite:       Maybe(string),
	expirationDate: Maybe(f64),
}

CookieFilter :: struct {
	url:     Maybe(string),
	name:    Maybe(string),
	domain:  Maybe(string),
	path:    Maybe(string),
	secure:  Maybe(bool),
	session: Maybe(bool),
}

StorageType :: enum {
	cookies,
	localStorage,
	sessionStorage,
	indexedDB,
	webSQL,
	cache,
	all,
}

@(private = "file")
STORAGE_TYPE_NAMES :: [StorageType]string {
	.cookies        = "cookies",
	.localStorage   = "localStorage",
	.sessionStorage = "sessionStorage",
	.indexedDB      = "indexedDB",
	.webSQL         = "webSQL",
	.cache          = "cache",
	.all            = "all",
}

OpenFileDialogOptions :: struct {
	starting_folder:           string,
	allowed_file_types:        string,
	can_choose_files:          bool,
	can_choose_directory:      bool,
	allows_multiple_selection: bool,
}

defaultOpenFileDialogOptions :: proc() -> OpenFileDialogOptions {
	return {
		starting_folder = "~/",
		allowed_file_types = "*",
		can_choose_files = true,
		can_choose_directory = true,
		allows_multiple_selection = true,
	}
}

DEFAULT_MESSAGE_BOX_BUTTONS := []string{"OK"}

MessageBoxOptions :: struct {
	box_type:   string,
	title:      string,
	message:    string,
	detail:     string,
	buttons:    []string,
	default_id: c.int,
	cancel_id:  c.int,
}

defaultMessageBoxOptions :: proc() -> MessageBoxOptions {
	return {box_type = "info", buttons = DEFAULT_MESSAGE_BOX_BUTTONS, default_id = 0, cancel_id = -1}
}

Paths :: struct {
	home:      string,
	appData:   string,
	config:    string,
	cache:     string,
	temp:      string,
	logs:      string,
	documents: string,
	downloads: string,
	desktop:   string,
	pictures:  string,
	music:     string,
	videos:    string,
	userData:  string,
	userCache: string,
	userLogs:  string,
}

pathsDeinit :: proc(self: ^Paths, allocator: runtime.Allocator) {
	delete(self.home, allocator)
	delete(self.appData, allocator)
	delete(self.config, allocator)
	delete(self.cache, allocator)
	delete(self.temp, allocator)
	delete(self.logs, allocator)
	delete(self.documents, allocator)
	delete(self.downloads, allocator)
	delete(self.desktop, allocator)
	delete(self.pictures, allocator)
	delete(self.music, allocator)
	delete(self.videos, allocator)
	delete(self.userData, allocator)
	delete(self.userCache, allocator)
	delete(self.userLogs, allocator)
}

// Mirrors zig's Paths.resolve.
resolvePaths :: proc(allocator: runtime.Allocator, app_info: AppInfo) -> (paths: Paths, err: Error) {
	defer if err != .None {
		pathsDeinit(&paths, allocator)
	}

	paths.home = get_home_dir(allocator) or_return
	paths.appData = get_app_data_dir(allocator, paths.home)
	paths.config = get_config_dir(allocator, paths.home)
	paths.cache = get_cache_dir(allocator, paths.home)
	paths.temp = get_temp_dir(allocator, paths.home)
	paths.logs = get_logs_dir(allocator, paths.home)

	paths.documents = get_user_dir(allocator, paths.home, "Documents", "Documents", "XDG_DOCUMENTS_DIR", "Documents")
	paths.downloads = get_user_dir(allocator, paths.home, "Downloads", "Downloads", "XDG_DOWNLOAD_DIR", "Downloads")
	paths.desktop = get_user_dir(allocator, paths.home, "Desktop", "Desktop", "XDG_DESKTOP_DIR", "Desktop")
	paths.pictures = get_user_dir(allocator, paths.home, "Pictures", "Pictures", "XDG_PICTURES_DIR", "Pictures")
	paths.music = get_user_dir(allocator, paths.home, "Music", "Music", "XDG_MUSIC_DIR", "Music")
	paths.videos = get_user_dir(allocator, paths.home, "Movies", "Videos", "XDG_VIDEOS_DIR", "Videos")

	paths.userData = build_app_scoped_dir(allocator, paths.appData, app_info)
	paths.userCache = build_app_scoped_dir(allocator, paths.cache, app_info)
	paths.userLogs = build_app_scoped_dir(allocator, paths.logs, app_info)

	return paths, .None
}

// ---------------------------------------------------------------------------
// Bundle paths / app info
// ---------------------------------------------------------------------------

BundlePaths :: struct {
	exe_dir:       string,
	resources_dir: string,
}

bundlePathsDeinit :: proc(self: ^BundlePaths, allocator: runtime.Allocator) {
	delete(self.exe_dir, allocator)
	delete(self.resources_dir, allocator)
}

resolveBundlePaths :: proc(allocator := context.allocator) -> (bundle_paths: BundlePaths, err: Error) {
	exe_path, exe_err := os.get_executable_path(allocator)
	if exe_err != nil {
		return {}, .InvalidExePath
	}
	defer delete(exe_path, allocator)

	exe_dir_name := os.dir(exe_path)
	if len(exe_dir_name) == 0 {
		return {}, .InvalidExePath
	}

	bundle_paths.exe_dir = clone_string(exe_dir_name, allocator)
	bundle_paths.resources_dir = join_path(allocator, {exe_dir_name, "..", "Resources"})
	return bundle_paths, .None
}

resolveAppInfoFromBundle :: proc(
	allocator: runtime.Allocator,
	bundle_paths: ^BundlePaths,
) -> (
	app_info: OwnedAppInfo,
	err: Error,
) {
	version_json_path := join_path(allocator, {bundle_paths.resources_dir, "version.json"})
	defer delete(version_json_path, allocator)

	version_json, read_err := os.read_entire_file(version_json_path, allocator)
	if read_err != nil {
		return {}, .FileReadFailed
	}
	defer delete(version_json, allocator)

	value, parse_err := json.parse(version_json, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return {}, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	obj, is_object := value.(json.Object)
	if !is_object {
		return {}, .InvalidJson
	}

	identifier, identifier_ok := object_string(obj, "identifier")
	name, name_ok := object_string(obj, "name")
	channel, channel_ok := object_string(obj, "channel")
	if !identifier_ok || !name_ok || !channel_ok {
		return {}, .InvalidJson
	}

	app_info.identifier = clone_string(identifier, allocator)
	app_info.name = clone_string(name, allocator)
	app_info.channel = clone_string(channel, allocator)
	return app_info, .None
}

// Reads runtime.exitOnLastWindowClosed out of the bundled Resources/build.json,
// the same value the JS SDK reads through BuildConfig. Anything missing or
// malformed falls back to the documented default: quit when the last window
// closes.
exitOnLastWindowClosedFromBuildConfig :: proc(
	allocator: runtime.Allocator,
	bundle_paths: ^BundlePaths,
) -> bool {
	build_json_path := join_path(allocator, {bundle_paths.resources_dir, "build.json"})
	defer delete(build_json_path, allocator)

	build_json, read_err := os.read_entire_file(build_json_path, allocator)
	if read_err != nil {
		return true
	}
	defer delete(build_json, allocator)

	value, parse_err := json.parse(build_json, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return true
	}
	defer json.destroy_value(value, allocator)

	root, root_is_object := value.(json.Object)
	if !root_is_object {
		return true
	}
	runtime_value, has_runtime := root["runtime"]
	if !has_runtime {
		return true
	}
	runtime_object, runtime_is_object := runtime_value.(json.Object)
	if !runtime_is_object {
		return true
	}
	enabled_value, has_enabled := runtime_object["exitOnLastWindowClosed"]
	if !has_enabled {
		return true
	}
	enabled, is_bool := enabled_value.(json.Boolean)
	if !is_bool {
		return true
	}
	return bool(enabled)
}

// Missing metadata preserves the WebSocket default. Invalid explicit modes fail
// before runtime configuration can open a network listener.
webviewHostTransportEnabledFromBuildConfig :: proc(
    allocator: runtime.Allocator,
    paths: ^BundlePaths,
) -> (bool, Error) {
    path := join_path(allocator, {paths.resources_dir, "build.json"})
    defer delete(path, allocator)
    contents, read_err := os.read_entire_file(path, allocator)
    if read_err == .Not_Exist { return true, .None }
    if read_err != nil { return false, .FileReadFailed }
    defer delete(contents, allocator)
    return webviewHostTransportEnabledFromJson(string(contents), allocator)
}

webviewHostTransportEnabledFromJson :: proc(source: string, allocator := context.allocator) -> (bool, Error) {
    value, parse_err := json.parse_string(source, json.DEFAULT_SPECIFICATION, true, allocator)
    if parse_err != .None { return false, .InvalidRpcTransport }
    defer json.destroy_value(value, allocator)
    root, is_object := value.(json.Object)
    if !is_object { return false, .InvalidRpcTransport }
    runtime_value, has_runtime := root["runtime"]
    if !has_runtime { return true, .None }
    runtime_object, runtime_is_object := runtime_value.(json.Object)
    if !runtime_is_object { return false, .InvalidRpcTransport }
    mode_value, has_mode := runtime_object["rpcTransport"]
    if !has_mode { return true, .None }
    mode, is_string := mode_value.(json.String)
    if !is_string { return false, .InvalidRpcTransport }
    switch string(mode) {
    case "native": return false, .None
    case "websocket": return true, .None
    }
    return false, .InvalidRpcTransport
}

// ---------------------------------------------------------------------------
// Window registry
// ---------------------------------------------------------------------------

BrowserWindowRef :: struct {
	registry: ^WindowRegistry,
	id:       u32,
}

WindowRegistry :: struct {
	allocator: runtime.Allocator,
	core:      ^Core,
	ids:       map[u32]bool,
}

windowRegistryInit :: proc(allocator: runtime.Allocator, core: ^Core) -> WindowRegistry {
	return {allocator = allocator, core = core, ids = make(map[u32]bool, allocator)}
}

windowRegistryDeinit :: proc(self: ^WindowRegistry) {
	delete(self.ids)
}

createBrowserWindow :: proc(self: ^WindowRegistry, options: WindowOptions) -> (window: BrowserWindowRef, err: Error) {
	id := createWindow(self.core, options) or_return
	self.ids[id] = true
	return BrowserWindowRef{registry = self, id = id}, .None
}

getById :: proc(self: ^WindowRegistry, id: u32) -> (window: BrowserWindowRef, ok: bool) {
	if id not_in self.ids {
		return {}, false
	}
	return BrowserWindowRef{registry = self, id = id}, true
}

windowClose :: proc(self: BrowserWindowRef) -> Error {
	closeWindow(self.registry.core, self.id) or_return
	delete_key(&self.registry.ids, self.id)
	return .None
}

windowRequestClose :: proc(self: BrowserWindowRef) -> Error {
	return requestWindowClose(self.registry.core, self.id)
}

getFrame :: proc(self: BrowserWindowRef) -> (Rect, Error) {
	return getWindowFrame(self.registry.core, self.id)
}

getContentBounds :: proc(self: BrowserWindowRef) -> (Rect, Error) {
	return getWindowContentBounds(self.registry.core, self.id)
}

windowSetWindowButtonPosition :: proc(self: BrowserWindowRef, x: f64, y: f64) -> Error {
	return coreSetWindowButtonPosition(self.registry.core, self.id, x, y)
}

windowGetWindowButtonPosition :: proc(self: BrowserWindowRef) -> (Point, Error) {
	return coreGetWindowButtonPosition(self.registry.core, self.id)
}

// ---------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------

SessionPartition :: struct {
	core:      ^Core,
	partition: string,
}

// Mirrors zig's Session.fromPartition.
sessionFromPartition :: proc(core: ^Core, partition: string) -> SessionPartition {
	return {core = core, partition = partition}
}

// Mirrors zig's Session.defaultSession.
defaultSession :: proc(core: ^Core) -> SessionPartition {
	return sessionFromPartition(core, "persist:default")
}

getCookies :: proc(self: SessionPartition, filter: Maybe(CookieFilter) = nil) -> ([]Cookie, Error) {
	filter_value := filter.? or_else CookieFilter{}
	filter_json := marshal_cookie_filter(self.core.allocator, filter_value)
	defer delete(filter_json, self.core.allocator)
	return sessionGetCookies(self.core, self.partition, filter_json)
}

setCookie :: proc(self: SessionPartition, cookie: Cookie) -> bool {
	cookie_json := marshal_cookie(self.core.allocator, cookie)
	defer delete(cookie_json, self.core.allocator)
	return sessionSetCookie(self.core, self.partition, cookie_json)
}

removeCookie :: proc(self: SessionPartition, url: string, name: string) -> bool {
	return sessionRemoveCookie(self.core, self.partition, url, name)
}

clearCookies :: proc(self: SessionPartition) -> Error {
	return sessionClearCookies(self.core, self.partition)
}

clearStorageData :: proc(self: SessionPartition, storage_types: []StorageType) -> Error {
	if len(storage_types) == 0 {
		return sessionClearStorageData(self.core, self.partition, "[\"all\"]")
	}

	names := STORAGE_TYPE_NAMES
	b := strings.builder_make(self.core.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "[")
	for storage_type, index in storage_types {
		if index > 0 {
			strings.write_string(&b, ",")
		}
		write_json_string(&b, names[storage_type])
	}
	strings.write_string(&b, "]")
	return sessionClearStorageData(self.core, self.partition, strings.to_string(b))
}

// ---------------------------------------------------------------------------
// WGPU (dawn) native library
// ---------------------------------------------------------------------------

WgpuAdapterDevice :: struct {
	adapter: rawptr,
	device:  rawptr,
}

WgpuCreateInstanceFn :: proc "c" (rawptr) -> rawptr
WgpuDeviceGetQueueFn :: proc "c" (rawptr) -> rawptr

WgpuSymbols :: struct {
	__handle:           dynlib.Library,
	wgpuCreateInstance: WgpuCreateInstanceFn,
	wgpuDeviceGetQueue: WgpuDeviceGetQueueFn,
}

WgpuNative :: struct {
	symbols: WgpuSymbols,
}

when ODIN_OS == .Windows {
	@(private = "file")
	CORE_LIB_NAME :: "ElectrobunCore.dll"
	@(private = "file")
	WGPU_LIB_NAME :: "webgpu_dawn.dll"
} else when ODIN_OS == .Darwin {
	@(private = "file")
	CORE_LIB_NAME :: "libElectrobunCore.dylib"
	@(private = "file")
	WGPU_LIB_NAME :: "libwebgpu_dawn.dylib"
} else {
	@(private = "file")
	CORE_LIB_NAME :: "libElectrobunCore.so"
	@(private = "file")
	WGPU_LIB_NAME :: "libwebgpu_dawn.so"
}

// Mirrors zig's WgpuNative.load.
wgpuNativeLoad :: proc(allocator := context.allocator) -> (native: WgpuNative, err: Error) {
	bundle_paths := resolveBundlePaths(allocator) or_return
	defer bundlePathsDeinit(&bundle_paths, allocator)

	lib_path := join_path(allocator, {bundle_paths.exe_dir, WGPU_LIB_NAME})
	defer delete(lib_path, allocator)

	count, _ := dynlib.initialize_symbols(&native.symbols, lib_path)
	if count == -1 || native.symbols.__handle == nil {
		fmt.eprintf("[electrobun-odin] failed to load %s: %s\n", lib_path, dynlib.last_error())
		return {}, .LibraryLoadFailed
	}
	if name, missing := missing_symbol_name(&native.symbols); missing {
		fmt.eprintf("[electrobun-odin] missing wgpu symbol: %s\n", name)
		dynlib.unload_library(native.symbols.__handle)
		return {}, .MissingCoreSymbol
	}
	return native, .None
}

wgpuNativeClose :: proc(self: ^WgpuNative) {
	dynlib.unload_library(self.symbols.__handle)
	self.symbols.__handle = nil
}

createInstance :: proc(self: ^WgpuNative) -> rawptr {
	return self.symbols.wgpuCreateInstance(nil)
}

deviceGetQueue :: proc(self: ^WgpuNative, device: rawptr) -> rawptr {
	return self.symbols.wgpuDeviceGetQueue(device)
}

// Drop one reference per successful getQueue or deviceGetQueue, even
// when repeated calls return the same pointer.
releaseQueue :: proc(self: ^WgpuNative, queue: rawptr) {
	if queue == nil || self.symbols.__handle == nil { return }
	address, found := dynlib.symbol_address(self.symbols.__handle, "wgpuQueueRelease", context.allocator)
	if found {
		release := cast(proc "c" (rawptr))address
		release(queue)
	}
}

WgpuContext :: struct {
	view_ptr:     rawptr,
	instance_ptr: rawptr,
	surface_ptr:  rawptr,
	adapter_ptr:  rawptr,
	device_ptr:   rawptr,
}

@(private)
WgpuReleases :: struct {
	wgpuReleaseSurfaceForView: proc "c" (rawptr) -> bool,
	wgpuSurfaceUnconfigure:    proc "c" (rawptr),
	wgpuSurfaceRelease:        proc "c" (rawptr),
	wgpuDeviceRelease:         proc "c" (rawptr),
	wgpuAdapterRelease:        proc "c" (rawptr),
	wgpuInstanceRelease:       proc "c" (rawptr),
}

// Resolve cleanup only on failure or explicit retirement. Older cores
// may omit wgpuReleaseSurfaceForView and defer to Dawn.
@(private)
load_wgpu_releases :: proc(core: ^Core, native: ^WgpuNative) -> (api: WgpuReleases) {
	for field in reflect.struct_fields_zipped(WgpuReleases) {
		lib := native.symbols.__handle
		if field.name == "wgpuReleaseSurfaceForView" { lib = core.symbols.__handle }
		if lib == nil { continue }
		address, found := dynlib.symbol_address(lib, field.name, context.allocator)
		if found { (^rawptr)(uintptr(&api) + field.offset)^ = address }
	}
	return api
}

@(private)
release_wgpu_owned :: proc(ctx: ^WgpuContext, api: WgpuReleases) {
	owned := ctx^
	ctx^ = {}
	// Retire the Windows presentation bridge and HWND mapping before the device.
	if owned.surface_ptr != nil {
		if api.wgpuSurfaceUnconfigure != nil { api.wgpuSurfaceUnconfigure(owned.surface_ptr) }
		retired := api.wgpuReleaseSurfaceForView != nil && api.wgpuReleaseSurfaceForView(owned.surface_ptr)
		if !retired && api.wgpuSurfaceRelease != nil { api.wgpuSurfaceRelease(owned.surface_ptr) }
	}
	if owned.device_ptr != nil && api.wgpuDeviceRelease != nil { api.wgpuDeviceRelease(owned.device_ptr) }
	if owned.adapter_ptr != nil && api.wgpuAdapterRelease != nil { api.wgpuAdapterRelease(owned.adapter_ptr) }
	if owned.instance_ptr != nil && api.wgpuInstanceRelease != nil { api.wgpuInstanceRelease(owned.instance_ptr) }
}

createForView :: proc(core: ^Core, native: ^WgpuNative, view_ptr: rawptr) -> (ctx: WgpuContext, err: Error) {
	return create_for_view_with(core, native, view_ptr, load_wgpu_releases)
}

@(private)
create_for_view_with :: proc(
	core: ^Core,
	native: ^WgpuNative,
	view_ptr: rawptr,
	resolve: proc(^Core, ^WgpuNative) -> WgpuReleases,
) -> (ctx: WgpuContext, err: Error) {
	owned := WgpuContext{view_ptr = view_ptr, instance_ptr = createInstance(native)}
	if owned.instance_ptr == nil { return {}, .ElectrobunCoreFailure }
	transferred := false
	defer if !transferred { release_wgpu_owned(&owned, resolve(core, native)) }
	owned.surface_ptr = wgpuCreateSurfaceForView(core, owned.instance_ptr, view_ptr) or_return
	if owned.surface_ptr == nil { return {}, .ElectrobunCoreFailure }

	pair: [2]uintptr
	status := wgpuCreateAdapterDeviceMainThread(core, owned.instance_ptr, owned.surface_ptr, &pair)
	owned.adapter_ptr = rawptr(pair[0])
	owned.device_ptr = rawptr(pair[1])
	if status != .None { return {}, status }
	if owned.adapter_ptr == nil || owned.device_ptr == nil { return {}, .ElectrobunCoreFailure }
	transferred = true
	return owned, .None
}

createForWgpuView :: proc(core: ^Core, native: ^WgpuNative, wgpu_view_id: u32) -> (ctx: WgpuContext, err: Error) {
	view_ptr := getWGPUViewPointer(core, wgpu_view_id) or_return
	return createForView(core, native, view_ptr)
}

// Release once on the owning value and clear its handles. Keep the borrowed
// view, Core and Dawn alive until this returns. Stop rendering and release
// every frame, pipeline, buffer and queue reference first. Copies borrow
// these handles and must never be released separately or used afterwards.
wgpuContextRelease :: proc(self: ^WgpuContext, core: ^Core, native: ^WgpuNative) {
	if self == nil || self.instance_ptr == nil { return }
	release_wgpu_owned(self, load_wgpu_releases(core, native))
}

// Returns an owned reference. Balance each call with releaseQueue.
getQueue :: proc(self: WgpuContext, native: ^WgpuNative) -> rawptr {
	if self.device_ptr == nil { return nil }
	return deviceGetQueue(native, self.device_ptr)
}

// ---------------------------------------------------------------------------
// Core symbol table (field names are the exact C ABI symbol names)
// ---------------------------------------------------------------------------

LastErrorFn :: proc "c" () -> cstring
RunMainThreadFn :: proc "c" (cstring, cstring, cstring, c.int) -> c.int
SetWebviewHostTransportEnabledFn :: proc "c" (bool) -> bool
ConfigureWebviewRuntimeFn :: proc "c" (u32, cstring, cstring) -> bool
GetWindowStyleFn :: proc "c" (bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool) -> u32
CreateWindowFn :: proc "c" (f64, f64, f64, f64, u32, cstring, bool, cstring, bool, bool, bool, f64, f64, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler, WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler) -> u32
CreateWebviewFn :: proc "c" (u32, u32, cstring, cstring, f64, f64, f64, f64, bool, cstring, DecideNavigationHandler, WebviewEventHandler, WebviewPostMessageHandler, WebviewPostMessageHandler, WebviewPostMessageHandler, cstring, cstring, cstring, bool, bool, bool, bool) -> u32
SetNextWebviewAllowedProtocolsFn :: proc "c" (bool, bool)
CreateWGPUViewFn :: proc "c" (u32, f64, f64, f64, f64, bool, bool, bool) -> u32
SetWindowTitleFn :: proc "c" (u32, cstring)
WindowIdFn :: proc "c" (u32)
WindowIdBoolFn :: proc "c" (u32) -> bool
SetWindowBoolFn :: proc "c" (u32, bool)
SetWebviewSpellCheckFn :: proc "c" (u32, bool) -> bool
SetWindowXYFn :: proc "c" (u32, f64, f64)
GetWindowPointFn :: proc "c" (u32, ^f64, ^f64)
SetWindowFrameFn :: proc "c" (u32, f64, f64, f64, f64)
GetWindowFrameFn :: proc "c" (u32, ^f64, ^f64, ^f64, ^f64)
ResizeViewFn :: proc "c" (u32, f64, f64, f64, f64, cstring)
IdCstringFn :: proc "c" (u32, cstring)
UpdatePreloadScriptToWebViewFn :: proc "c" (u32, cstring, cstring, bool)
SendMessageToWebviewFn :: proc "c" (u32, cstring) -> bool
PopNextQueuedHostMessageFn :: proc "c" (^u32) -> cstring
FreeCoreStringFn :: proc "c" (cstring)
UpdaterRequestFn :: proc "c" (cstring) -> cstring
UpdaterEventsFn :: proc "c" (u64, u32) -> cstring
WebviewSetPageZoomFn :: proc "c" (u32, f64)
WebviewGetPageZoomFn :: proc "c" (u32) -> f64
WebviewFindInPageFn :: proc "c" (u32, cstring, bool, bool)
GetViewPointerFn :: proc "c" (u32) -> rawptr
CreateTrayFn :: proc "c" (cstring, cstring, bool, u32, u32, StatusItemHandler) -> u32
GetTrayBoundsFn :: proc "c" (u32) -> cstring
TrayTextFn :: proc "c" (u32, cstring) -> u32
SetTrayClickHandlerFn :: proc "c" (u32, StatusItemHandler) -> u32
SetTrayMenuTriggerFn :: proc "c" (u32, u32) -> u32
PopupTrayMenuFn :: proc "c" (u32, u32, f64, f64) -> u32
GetTrayScreenBoundsFn :: proc "c" (u32, ^Rect) -> u32
GetTrayPopupBoundsFn :: proc "c" (u32, f64, f64, f64, ^Rect) -> u32
SetBoolFn :: proc "c" (bool)
GetBoolFn :: proc "c" () -> bool
GetCstringFn :: proc "c" () -> cstring
CaptureScreenRegionFn :: proc "c" (f64, f64, u32, u32, rawptr, u64) -> bool
CstringToBoolFn :: proc "c" (cstring) -> bool
CstringVoidFn :: proc "c" (cstring)
SidecarStartFn :: proc "c" ([^]u8, u32, ^u64) -> u32
SidecarReadyFn :: proc "c" (u64, u32) -> u32
SidecarReadFn :: proc "c" (u64, u32, [^]u8, u32, ^u32) -> u32
SidecarWriteFn :: proc "c" (u64, [^]u8, u32, ^u32) -> u32
SidecarCommandFn :: proc "c" (u64) -> u32
SidecarWaitFn :: proc "c" (u64, u32, ^u32, ^u32) -> u32
SetWindowContentLimitsFn :: proc "c" (u32, f64, f64, f64, f64) -> u32
SetWindowResizableFn :: proc "c" (u32, bool) -> u32
SetWindowParentFn :: proc "c" (u32, u32, bool) -> u32
PowerEventHandler :: proc "c" (event: PowerEvent, available, flags, battery_percent: u32)
GetPowerStateFn :: proc "c" (^u32, ^u32, ^u32) -> u32
SetPowerEventHandlerFn :: proc "c" (PowerEventHandler) -> u32
AcquireSleepInhibitorFn :: proc "c" (u32, cstring, ^u64) -> u32
ReleaseSleepInhibitorFn :: proc "c" (u64) -> u32
ReleaseAllSleepInhibitorsFn :: proc "c" () -> u32
SystemAppearanceChangeHandler :: proc "c" (available, flags, accent_rgba: u32)
GetSystemAppearanceFn :: proc "c" (^u32, ^u32, ^u32) -> u32
SetSystemAppearanceChangeHandlerFn :: proc "c" (SystemAppearanceChangeHandler) -> u32
DisplayChangeHandler :: proc "c" ()
SetDisplayChangeHandlerFn :: proc "c" (DisplayChangeHandler) -> u32
CopyDisplayJSONFn :: proc "c" (u32, [^]u8, u32, ^u32) -> u32
BestDisplayFn :: proc "c" ([^]DisplayGeometry, u32, ^Rect, ^u32) -> u32
ConvertDisplayRectFn :: proc "c" (^DisplayGeometry, ^Rect, ^Rect) -> u32
ListWindowIdsFn :: proc "c" ([^]u32, u32, ^u32) -> u32
WriteClipboardFn :: proc "c" (cstring, cstring, [^]u8, u32, [^]cstring, u32) -> u32
ReadClipboardFn :: proc "c" (u32, [^]u8, u32, ^u32) -> u32
ClipboardCopyPNGFn :: proc "c" ([^]u8, uintptr) -> uintptr
ClipboardWriteImageFn :: proc "c" (rawptr, u64)
NotificationCapabilitiesFn :: proc "c" () -> i32
NotificationHandler :: proc "c" (u32, cstring)
SetNotificationHandlerFn :: proc "c" (NotificationHandler) -> bool
ShowNotificationFn :: proc "c" (cstring, cstring, cstring, bool)
VoidFn :: proc "c" ()
SetMenuFn :: proc "c" (cstring, StatusItemHandler)
FileDropWakeHandler :: proc "c" (view_id: u32)
DragFilesWakeHandler :: proc "c" (token: u64)
SetFileDropFn :: proc "c" (u32, u32, FileDropWakeHandler) -> u32
ReadFileDropFn :: proc "c" (u32, [^]u8, u32, ^u32, ^f64, ^f64, ^u32) -> u32
DragFilesFn :: proc "c" (u32, [^]cstring, u32, u32, DragFilesWakeHandler, ^u64) -> u32
ReadDragFilesFn :: proc "c" (u32, u64, ^u32) -> u32
ReleaseDragFilesFn :: proc "c" (u32, u64) -> u32
WebviewDownloadWakeHandler :: proc "c" (webview_id: u32)
ConfigureWebviewDownloadsFn :: proc "c" (u32, WebviewDownloadWakeHandler) -> u32
ControlWebviewDownloadFn :: proc "c" (u32, u32, u32, cstring) -> u32
WebviewOutputWakeHandler :: proc "c" (token: u64)
WebviewOutputCapabilitiesFn :: proc "c" (u32, ^u32) -> u32
GetWebviewOutputDocumentFn :: proc "c" (u32, ^u64) -> u32
StartWebviewOutputForDocumentFn :: proc "c" (u32, u64, u32, cstring, cstring, WebviewOutputWakeHandler, ^u64) -> u32
StartWebviewOutputFn :: proc "c" (u32, u32, cstring, cstring, WebviewOutputWakeHandler, ^u64) -> u32
WebviewOutputCommandFn :: proc "c" (u32, u64) -> u32
SaveAsWakeHandler :: proc "c" (token: u64)
SaveAsFn :: proc "c" (u32, cstring, cstring, cstring, SaveAsWakeHandler, ^u64) -> u32
ReadSaveAsFn :: proc "c" (u32, u64, [^]u8, u32, ^u32) -> u32
SaveAsCommandFn :: proc "c" (u32, u64) -> u32
OpenFileDialogFn :: proc "c" (cstring, cstring, c.int, c.int, c.int) -> cstring
ShowMessageBoxFn :: proc "c" (cstring, cstring, cstring, cstring, cstring, c.int, c.int) -> c.int
SetGlobalShortcutCallbackFn :: proc "c" (GlobalShortcutHandler)
SessionGetCookiesFn :: proc "c" (cstring, cstring) -> cstring
SessionSetCookieFn :: proc "c" (cstring, cstring) -> bool
InsightsTrackFn :: proc "c" (cstring, cstring) -> bool
SessionRemoveCookieFn :: proc "c" (cstring, cstring, cstring) -> bool
SetLaunchWakeHandlerFn :: proc "c" (LaunchWakeHandler) -> u32
SetWebviewLifecycleWakeHandlerFn :: proc "c" (WebviewLifecycleWakeHandler) -> u32
WebviewResourceWakeHandler :: WebviewRequestWakeHandler
BeginWebviewResourceResponseFn :: proc "c" (u32, u64, u32, cstring, u64, ^u64, ^u64) -> u32
WriteWebviewResourceFn :: proc "c" (u32, u64, [^]u8, u32) -> u32
CancelWebviewResourceFn :: proc "c" (u32, u64) -> u32
ConfigureSessionNetworkFn :: proc "c" (cstring, cstring) -> u32
ReadSessionNetworkFn :: proc "c" (cstring, [^]u8, u32, ^u32) -> u32
ConfigureWebviewPolicyFn :: proc "c" (u32, cstring, WebviewRequestWakeHandler) -> u32
ReplyWebviewRequestFn :: proc "c" (u32, u64, bool, cstring) -> u32
ReadWebviewLifecycleEventFn :: proc "c" (u32, [^]u8, u32, ^u32) -> u32
ReadLaunchEventFn :: proc "c" ([^]u8, u32, ^u32) -> u32
GetLoginItemFn :: proc "c" (^u32) -> u32
SetLoginItemFn :: proc "c" (bool, ^u32) -> u32
RelaunchApprovedFn :: proc "c" ([^]u8, u32) -> u32
ClaimInstanceFn :: proc "c" ([^]u8, u32, ^u32) -> u32
ReleaseInstanceFn :: proc "c" () -> u32
SetURLOpenHandlerFn :: proc "c" (URLOpenHandler)
SetAppReopenHandlerFn :: proc "c" (AppReopenHandler)
SetQuitRequestedHandlerFn :: proc "c" (QuitRequestedHandler)
IntVoidFn :: proc "c" (c.int)
QuitGracefullyFn :: proc "c" (c.int, c.int)
WgpuCreateSurfaceForViewFn :: proc "c" (rawptr, rawptr) -> rawptr
WgpuTwoPtrVoidFn :: proc "c" (rawptr, rawptr)
WgpuThreePtrVoidFn :: proc "c" (rawptr, rawptr, rawptr)
WgpuPresentFn :: proc "c" (rawptr) -> i32

Symbols :: struct {
	__handle:                               dynlib.Library,
	electrobun_core_last_error:             LastErrorFn,
	electrobun_core_run_main_thread:        RunMainThreadFn,
	configureWebviewRuntime:                ConfigureWebviewRuntimeFn,
	setWebviewHostTransportEnabled:         SetWebviewHostTransportEnabledFn,
	getWindowStyle:                         GetWindowStyleFn,
	createWindow:                           CreateWindowFn,
	createWebview:                          CreateWebviewFn,
	setNextWebviewAllowedProtocols:         SetNextWebviewAllowedProtocolsFn,
	createWGPUView:                         CreateWGPUViewFn,
	setWindowTitle:                         SetWindowTitleFn,
	minimizeWindow:                         WindowIdFn,
	restoreWindow:                          WindowIdFn,
	isWindowMinimized:                      WindowIdBoolFn,
	maximizeWindow:                         WindowIdFn,
	unmaximizeWindow:                       WindowIdFn,
	isWindowMaximized:                      WindowIdBoolFn,
	setWindowFullScreen:                    SetWindowBoolFn,
	isWindowFullScreen:                     WindowIdBoolFn,
	setWindowAlwaysOnTop:                   SetWindowBoolFn,
	isWindowAlwaysOnTop:                    WindowIdBoolFn,
	setWindowVisibleOnAllWorkspaces:        SetWindowBoolFn,
	isWindowVisibleOnAllWorkspaces:         WindowIdBoolFn,
	showWindow:                             SetWindowBoolFn,
	activateWindow:                         WindowIdFn,
	hideWindow:                             WindowIdFn,
	isWindowVisible:                        WindowIdBoolFn,
	setWindowButtonPosition:                SetWindowXYFn,
	getWindowButtonPosition:                GetWindowPointFn,
	setWindowPosition:                      SetWindowXYFn,
	centerWindow:                           WindowIdFn,
	setWindowSize:                          SetWindowXYFn,
	setWindowFrame:                         SetWindowFrameFn,
	electrobunSidecarStart:                 SidecarStartFn,
	electrobunSidecarReady:                 SidecarReadyFn,
	electrobunSidecarRead:                  SidecarReadFn,
	electrobunSidecarWrite:                 SidecarWriteFn,
	electrobunSidecarCloseInput:            SidecarCommandFn,
	electrobunSidecarWait:                  SidecarWaitFn,
	electrobunSidecarCancel:                SidecarCommandFn,
	electrobunSidecarRelease:               SidecarCommandFn,
	electrobunSetWindowContentLimits:        SetWindowContentLimitsFn,
	electrobunSetWindowResizable:            SetWindowResizableFn,
	electrobunSetWindowParent:               SetWindowParentFn,
	electrobunGetPowerState:                GetPowerStateFn,
	electrobunSetPowerEventHandler:          SetPowerEventHandlerFn,
	electrobunAcquireSleepInhibitor:        AcquireSleepInhibitorFn,
	electrobunReleaseSleepInhibitor:        ReleaseSleepInhibitorFn,
	electrobunReleaseAllSleepInhibitors:    ReleaseAllSleepInhibitorsFn,
	electrobunGetSystemAppearance:          GetSystemAppearanceFn,
	electrobunSetSystemAppearanceChangeHandler: SetSystemAppearanceChangeHandlerFn,
	electrobunSetDisplayChangeHandler:       SetDisplayChangeHandlerFn,
	electrobunCopyDisplayJSON:               CopyDisplayJSONFn,
	electrobunBestDisplay:                   BestDisplayFn,
	electrobunLogicalToPhysical:             ConvertDisplayRectFn,
	electrobunPhysicalToLogical:             ConvertDisplayRectFn,
	electrobunListWindowIds:                ListWindowIdsFn,
	getWindowContentSize:                   GetWindowPointFn,
	getWindowContentOrigin:                 GetWindowPointFn,
	getWindowFrame:                         GetWindowFrameFn,
	closeWindow:                            WindowIdFn,
	requestWindowClose:                     WindowIdFn,
	resizeWebview:                          ResizeViewFn,
	loadURLInWebView:                       IdCstringFn,
	loadHTMLInWebView:                      IdCstringFn,
	updatePreloadScriptToWebView:           UpdatePreloadScriptToWebViewFn,
	webviewCanGoBack:                       WindowIdBoolFn,
	webviewCanGoForward:                    WindowIdBoolFn,
	webviewGoBack:                          WindowIdFn,
	webviewGoForward:                       WindowIdFn,
	webviewFocus:                           WindowIdFn,
	webviewReload:                          WindowIdFn,
	webviewRemove:                          WindowIdFn,
	setWebviewHTMLContent:                  IdCstringFn,
	webviewSetTransparent:                  SetWindowBoolFn,
	webviewSetPassthrough:                  SetWindowBoolFn,
	webviewSetHidden:                       SetWindowBoolFn,
	webviewSetSpellCheck:                   SetWebviewSpellCheckFn,
	setWebviewNavigationRules:              IdCstringFn,
	webviewFindInPage:                      WebviewFindInPageFn,
	webviewStopFind:                        WindowIdFn,
	sendInternalMessageToWebview:           SendMessageToWebviewFn,
	sendHostMessageToWebviewViaTransport:   SendMessageToWebviewFn,
	popNextQueuedHostMessage:               PopNextQueuedHostMessageFn,
	freeCoreString:                         FreeCoreStringFn,
	updaterConfigure:                      CstringToBoolFn,
	updaterRequest:                        UpdaterRequestFn,
	updaterGetState:                       GetCstringFn,
	updaterGetEvents:                      UpdaterEventsFn,
	updaterShutdown:                       VoidFn,
	installationConfigure:                CstringToBoolFn,
	getInstallationId:                    GetCstringFn,
	insightsConfigure:                     CstringToBoolFn,
	insightsTrack:                         InsightsTrackFn,
	insightsIdentify:                      CstringVoidFn,
	insightsReset:                         VoidFn,
	insightsSetEnabled:                    SetBoolFn,
	insightsGetInstallationId:             GetCstringFn,
	insightsFlush:                         VoidFn,
	insightsShutdown:                      VoidFn,
	webviewOpenDevTools:                    WindowIdFn,
	webviewCloseDevTools:                   WindowIdFn,
	webviewToggleDevTools:                  WindowIdFn,
	webviewSetPageZoom:                     WebviewSetPageZoomFn,
	webviewGetPageZoom:                     WebviewGetPageZoomFn,
	setWGPUViewFrame:                       SetWindowFrameFn,
	resizeWGPUView:                         ResizeViewFn,
	setWGPUViewTransparent:                 SetWindowBoolFn,
	setWGPUViewPassthrough:                 SetWindowBoolFn,
	setWGPUViewHidden:                      SetWindowBoolFn,
	removeWGPUView:                         WindowIdFn,
	getWGPUViewPointer:                     GetViewPointerFn,
	getWGPUViewNativeHandle:                GetViewPointerFn,
	runWGPUViewTest:                        WindowIdFn,
	toggleWGPUViewTestShader:               WindowIdFn,
	evaluateJavaScriptWithNoCompletion:     IdCstringFn,
	createTray:                             CreateTrayFn,
	showTray:                               WindowIdBoolFn,
	hideTray:                               WindowIdFn,
	setTrayImage:                           IdCstringFn,
	setTrayMenu:                            IdCstringFn,
	setTrayTitle:                           IdCstringFn,
	removeTray:                             WindowIdFn,
	electrobunSetTrayTooltip:               TrayTextFn,
	electrobunUpdateTrayMenu:               TrayTextFn,
	electrobunSetTrayClickHandler:          SetTrayClickHandlerFn,
	electrobunSetTrayMenuTrigger:           SetTrayMenuTriggerFn,
	electrobunPopupTrayMenu:                PopupTrayMenuFn,
	electrobunGetTrayBounds:                GetTrayScreenBoundsFn,
	electrobunGetTrayPopupBounds:           GetTrayPopupBoundsFn,
	getTrayBounds:                          GetTrayBoundsFn,
	setDockIconVisible:                     SetBoolFn,
	isDockIconVisible:                      GetBoolFn,
	getPrimaryDisplay:                      GetCstringFn,
	getAllDisplays:                         GetCstringFn,
	getCursorScreenPoint:                   GetCstringFn,
	captureScreenRegion:                    CaptureScreenRegionFn,
	moveToTrash:                            CstringToBoolFn,
	showItemInFolder:                       CstringVoidFn,
	openExternal:                           CstringToBoolFn,
	openPath:                               CstringToBoolFn,
	notificationCapabilities:               NotificationCapabilitiesFn,
	setNotificationHandler:                 SetNotificationHandlerFn,
	showNotificationWithOptions:            CstringToBoolFn,
	electrobunWriteClipboard:               WriteClipboardFn,
	electrobunReadClipboard:                ReadClipboardFn,
	clipboardCopyPNG:                       ClipboardCopyPNGFn,
	clipboardWriteImage:                    ClipboardWriteImageFn,
	showNotification:                       ShowNotificationFn,
	clipboardReadText:                      GetCstringFn,
	clipboardWriteText:                     CstringVoidFn,
	clipboardClear:                         VoidFn,
	clipboardAvailableFormats:              GetCstringFn,
	setApplicationMenu:                     SetMenuFn,
	showContextMenu:                        SetMenuFn,
	electrobunSetFileDrop:                  SetFileDropFn,
	electrobunReadFileDrop:                 ReadFileDropFn,
	electrobunDragFiles:                    DragFilesFn,
	electrobunReadDragFiles:                ReadDragFilesFn,
	electrobunReleaseDragFiles:             ReleaseDragFilesFn,
	electrobunConfigureWebviewDownloads:    ConfigureWebviewDownloadsFn,
	electrobunReadWebviewDownload:          ReadWebviewLifecycleEventFn,
	electrobunControlWebviewDownload:       ControlWebviewDownloadFn,
	electrobunWebviewOutputCapabilities:    WebviewOutputCapabilitiesFn,
	electrobunGetWebviewOutputDocument:     GetWebviewOutputDocumentFn,
	electrobunStartWebviewOutputForDocument: StartWebviewOutputForDocumentFn,
	electrobunStartWebviewOutput:           StartWebviewOutputFn,
	electrobunReadWebviewOutput:            WebviewOutputCommandFn,
	electrobunCancelWebviewOutput:          WebviewOutputCommandFn,
	electrobunReleaseWebviewOutput:         WebviewOutputCommandFn,
	electrobunSaveAs:                       SaveAsFn,
	electrobunReadSaveAs:                   ReadSaveAsFn,
	electrobunCancelSaveAs:                 SaveAsCommandFn,
	electrobunReleaseSaveAs:                SaveAsCommandFn,
	openFileDialog:                         OpenFileDialogFn,
	showMessageBox:                         ShowMessageBoxFn,
	setGlobalShortcutCallback:              SetGlobalShortcutCallbackFn,
	registerGlobalShortcut:                 CstringToBoolFn,
	unregisterGlobalShortcut:               CstringToBoolFn,
	unregisterAllGlobalShortcuts:           VoidFn,
	isGlobalShortcutRegistered:             CstringToBoolFn,
	sessionGetCookies:                      SessionGetCookiesFn,
	sessionSetCookie:                       SessionSetCookieFn,
	sessionRemoveCookie:                    SessionRemoveCookieFn,
	sessionClearCookies:                    CstringVoidFn,
	electrobunConfigureSessionNetwork:      ConfigureSessionNetworkFn,
	electrobunReadSessionNetwork:           ReadSessionNetworkFn,
	sessionClearStorageData:                proc "c" (cstring, cstring),
	electrobunSetLaunchWakeHandler:         SetLaunchWakeHandlerFn,
	electrobunSetWebviewLifecycleWakeHandler: SetWebviewLifecycleWakeHandlerFn,
	electrobunInstallWebviewResources:      ConfigureWebviewPolicyFn,
	electrobunReadWebviewResourceEvent:     ReadWebviewLifecycleEventFn,
	electrobunBeginWebviewResourceResponse: BeginWebviewResourceResponseFn,
	electrobunWriteWebviewResource:         WriteWebviewResourceFn,
	electrobunCancelWebviewResource:        CancelWebviewResourceFn,
	electrobunConfigureWebviewPolicy:        ConfigureWebviewPolicyFn,
	electrobunReadWebviewRequest:           ReadWebviewLifecycleEventFn,
	electrobunReplyWebviewRequest:          ReplyWebviewRequestFn,
	electrobunReadWebviewLifecycleEvent:    ReadWebviewLifecycleEventFn,
	electrobunGetWebviewLifecycleState:     ReadWebviewLifecycleEventFn,
	electrobunReadLaunchEvent:              ReadLaunchEventFn,
	electrobunGetLoginItem:                  GetLoginItemFn,
	electrobunSetLoginItem:                  SetLoginItemFn,
	electrobunRelaunchApproved:              RelaunchApprovedFn,
	electrobunClaimInstance:                ClaimInstanceFn,
	electrobunReleaseInstance:              ReleaseInstanceFn,
	setURLOpenHandler:                      SetURLOpenHandlerFn,
	setAppReopenHandler:                    SetAppReopenHandlerFn,
	setQuitRequestedHandler:                SetQuitRequestedHandlerFn,
	setExitOnLastWindowClosed:              SetBoolFn,
	stopEventLoop:                          VoidFn,
	waitForShutdownComplete:                IntVoidFn,
	forceExit:                              IntVoidFn,
	quitGracefully:                         QuitGracefullyFn,
	wgpuCreateSurfaceForView:               WgpuCreateSurfaceForViewFn,
	wgpuCreateAdapterDeviceMainThread:      WgpuThreePtrVoidFn,
	wgpuSurfaceConfigureMainThread:         WgpuTwoPtrVoidFn,
	wgpuSurfaceGetCurrentTextureMainThread: WgpuTwoPtrVoidFn,
	wgpuSurfacePresentMainThread:           WgpuPresentFn,
}

// ---------------------------------------------------------------------------
// Core
// ---------------------------------------------------------------------------

Core :: struct {
	allocator: runtime.Allocator,
	symbols:   Symbols,
	display_registration: u64,
	appearance_registration: u64,
	power_registration: u64,
	sleep_inhibitor_owner: bool,
	launch_registration: u64,
	webview_lifecycle_registration: u64,
	instance_primary: bool,
	notification_registration: u64,
	updater_configured: bool,
}

// Mirrors zig's Core.load. Loads libElectrobunCore from the executable's
// directory and resolves every required symbol.
coreLoad :: proc(allocator := context.allocator) -> (core: Core, err: Error) {
	bundle_paths := resolveBundlePaths(allocator) or_return
	defer bundlePathsDeinit(&bundle_paths, allocator)

	lib_path := join_path(allocator, {bundle_paths.exe_dir, CORE_LIB_NAME})
	defer delete(lib_path, allocator)

	core.allocator = allocator
	count, _ := dynlib.initialize_symbols(&core.symbols, lib_path)
	if count == -1 || core.symbols.__handle == nil {
		fmt.eprintf("[electrobun-odin] failed to load %s: %s\n", lib_path, dynlib.last_error())
		return {}, .LibraryLoadFailed
	}
	if name, missing := missing_symbol_name(&core.symbols); missing {
		fmt.eprintf("[electrobun-odin] missing core symbol: %s\n", name)
		dynlib.unload_library(core.symbols.__handle)
		return {}, .MissingCoreSymbol
	}

	// Honour the app's runtime.exitOnLastWindowClosed setting, which the JS SDK
	// applies at startup too. The core only acts on it when a quit-requested
	// handler is registered, so install one as well.
	core.symbols.setExitOnLastWindowClosed(
		exitOnLastWindowClosedFromBuildConfig(allocator, &bundle_paths),
	)
	g_quit_requested_stop_event_loop = core.symbols.stopEventLoop
	g_quit_requested_user_handler = nil
	core.symbols.setQuitRequestedHandler(quit_requested_trampoline)
	installationConfigureFromBundle(&core, &bundle_paths)
	insightsConfigureFromBundle(&core, &bundle_paths)

	return core, .None
}

coreClose :: proc(self: ^Core) {
	if self.power_registration != 0 && self.power_registration == power_generation {
		setPowerEventHandler(self, nil)
	}
	if self.sleep_inhibitor_owner {
		self.symbols.electrobunReleaseAllSleepInhibitors()
		self.sleep_inhibitor_owner = false
	}
	if self.appearance_registration != 0 && self.appearance_registration == appearance_generation {
		setSystemAppearanceChangeHandler(self, nil)
	}
	if self.display_registration != 0 && self.display_registration == display_generation {
		setDisplayChangeHandler(self, nil)
	}
	if self.webview_lifecycle_registration != 0 && self.webview_lifecycle_registration == webview_lifecycle_generation {
		setWebviewLifecycleWakeHandler(self, nil)
	}
	if self.launch_registration != 0 && self.launch_registration == launch_generation {
		setLaunchWakeHandler(self, nil)
	}
	if self.instance_primary {
		self.symbols.electrobunReleaseInstance()
		self.instance_primary = false
	}
	release_notification_handler(self)
	// Join workers started through this application handle before unloading.
	// Normal applications use one Core handle; an unused secondary handle
	// must not shut down the process-wide updater.
	if self.updater_configured {
		updaterShutdown(self)
	}
	insightsShutdown(self)
	// Drop the core's pointer to our trampoline before unloading the library so
	// a late quit request can't jump into freed code.
	if self.symbols.setQuitRequestedHandler != nil {
		self.symbols.setQuitRequestedHandler(nil)
	}
	g_quit_requested_stop_event_loop = nil
	g_quit_requested_user_handler = nil
	dynlib.unload_library(self.symbols.__handle)
	self.symbols.__handle = nil
}

SidecarHandle :: distinct u64
SidecarStream :: enum u32 { Stdin = 0, Stdout = 1, Stderr = 2 }
SidecarExitKind :: enum u32 { None = 0, Exited = 1, Signal = 2, Stopped = 3, Unknown = 4 }
SidecarExit :: struct {
	kind: SidecarExitKind,
	code: u32,
}

SidecarOptions :: struct {
	name: string,
	args: []string          `json:"args,omitempty"`,
	env:  map[string]string `json:"env,omitempty"`,
}

// Require the entire lifecycle before starting a child. A partial or older
// Core must never leave the caller with a handle that cannot be released.
hasSidecarBindings :: proc(self: ^Core) -> bool {
	s := &self.symbols
	return s.electrobunSidecarStart != nil && s.electrobunSidecarRead != nil &&
	       s.electrobunSidecarWrite != nil && s.electrobunSidecarCloseInput != nil &&
	       s.electrobunSidecarWait != nil && s.electrobunSidecarCancel != nil &&
	       s.electrobunSidecarRelease != nil && s.electrobunSidecarReady != nil
}

@(private = "file")
SIDECAR_REQUEST_LIMIT :: 64 * 1024

@(private = "file")
valid_sidecar_string :: proc(s: string) -> bool {
	return len(s) <= SIDECAR_REQUEST_LIMIT && !strings.contains(s, "\x00") && utf8.valid_string(s)
}

// July's core:encoding/json takes options by pointer, December's by value.
// Keep writing into the caller's bounded buffer on both toolchains.
@(private = "file")
marshal_wire_json :: proc(builder: ^strings.Builder, value: any) -> json.Marshal_Error {
	Options :: intrinsics.type_proc_parameter_type(type_of(json.marshal_to_builder), 2)
	format := json.Marshal_Options{spec = .JSON}
	when intrinsics.type_is_pointer(Options) {
		return json.marshal_to_builder(builder, value, &format)
	} else {
		return json.marshal_to_builder(builder, value, format)
	}
}

// Worker only. Core resolves a declared helper name and enforces the manifest.
// The caller owns one handle on success and must release it exactly once.
startSidecar :: proc(self: ^Core, options: SidecarOptions) -> (SidecarHandle, CoreStatus) {
	if !hasSidecarBindings(self) { return 0, .Unavailable }
	if len(options.name) == 0 || !valid_sidecar_string(options.name) ||
	   len(options.args) > 1024 || len(options.env) > 256 {
		return 0, .InvalidArgument
	}
	for arg in options.args {
		if !valid_sidecar_string(arg) { return 0, .InvalidArgument }
	}
	for key, value in options.env {
		if !valid_sidecar_string(key) || !valid_sidecar_string(value) { return 0, .InvalidArgument }
	}
	// Use the calling worker's allocator. The application allocator may be
	// thread-confined. Bound the encoded request including all JSON escapes.
	storage, alloc_err := make([]u8, SIDECAR_REQUEST_LIMIT, context.allocator)
	if alloc_err != nil { return 0, .Failed }
	defer delete(storage)
	builder := strings.builder_from_bytes(storage)
	if marshal_wire_json(&builder, options) != nil { return 0, .InvalidArgument }

	id: u64
	status := core_status(self.symbols.electrobunSidecarStart(raw_data(storage), u32(len(builder.buf)), &id))
	if status != .Ok { return 0, status }
	if id == 0 { return 0, .Failed }
	return SidecarHandle(id), .Ok
}

@(private = "file")
sidecar_transfer :: proc(code, used: u32, size: int) -> (int, CoreStatus) {
	status := core_status(code)
	if status != .Ok { return 0, status }
	if used == 0 || used > u32(size) { return 0, .Failed }
	return int(used), .Ok
}

// Worker only. Sleep until a read or write can progress, or the stream ends.
// Readiness does not reserve bytes. Retry the nonblocking operation on Ok.
sidecarReady :: proc(self: ^Core, id: SidecarHandle, stream: SidecarStream) -> CoreStatus {
	if self.symbols.electrobunSidecarReady == nil { return .Unavailable }
	return core_status(self.symbols.electrobunSidecarReady(u64(id), u32(stream)))
}

// Nonblocking. Read stdout and stderr independently until each reports Closed,
// including after the process exits. WouldBlock means no bytes are ready yet.
sidecarRead :: proc(self: ^Core, id: SidecarHandle, output: SidecarStream, dst: []u8) -> (int, CoreStatus) {
	read := self.symbols.electrobunSidecarRead
	if read == nil { return 0, .Unavailable }
	if len(dst) == 0 || u64(len(dst)) > u64(max(u32)) || (output != .Stdout && output != .Stderr) {
		return 0, .InvalidArgument
	}
	used: u32
	code := read(u64(id), u32(output), raw_data(dst), u32(len(dst)), &used)
	return sidecar_transfer(code, used, len(dst))
}

// Nonblocking. Retain any unwritten suffix for a later call. Core never keeps
// the caller's buffer. A full input stream returns WouldBlock without spinning.
sidecarWrite :: proc(self: ^Core, id: SidecarHandle, data: []u8) -> (int, CoreStatus) {
	write := self.symbols.electrobunSidecarWrite
	if write == nil { return 0, .Unavailable }
	if len(data) == 0 || u64(len(data)) > u64(max(u32)) { return 0, .InvalidArgument }
	used: u32
	code := write(u64(id), raw_data(data), u32(len(data)), &used)
	return sidecar_transfer(code, used, len(data))
}

sidecarCloseInput :: proc(self: ^Core, id: SidecarHandle) -> CoreStatus {
	if self.symbols.electrobunSidecarCloseInput == nil { return .Unavailable }
	return core_status(self.symbols.electrobunSidecarCloseInput(u64(id)))
}

// Only a zero timeout is nonblocking. Positive timeouts are for workers.
// WouldBlock means the process has not exited within this timeout.
sidecarWait :: proc(self: ^Core, id: SidecarHandle, timeout_ms: u32) -> (SidecarExit, CoreStatus) {
	wait := self.symbols.electrobunSidecarWait
	if wait == nil { return {}, .Unavailable }
	kind, code: u32
	status := core_status(wait(u64(id), timeout_ms, &kind, &code))
	if status != .Ok { return {}, status }
	if kind < 1 || kind > 4 { return {}, .Failed }
	return {SidecarExitKind(kind), code}, .Ok
}

// Cancel discards buffered output. The caller still owns the handle.
sidecarCancel :: proc(self: ^Core, id: SidecarHandle) -> CoreStatus {
	if self.symbols.electrobunSidecarCancel == nil { return .Unavailable }
	return core_status(self.symbols.electrobunSidecarCancel(u64(id)))
}

// Worker only. Stops a running process and joins its workers.
sidecarRelease :: proc(self: ^Core, id: SidecarHandle) -> CoreStatus {
	if self.symbols.electrobunSidecarRelease == nil { return .Unavailable }
	return core_status(self.symbols.electrobunSidecarRelease(u64(id)))
}

// The native core owns update I/O, preparation, and helper handoff. These
// polling APIs never invoke application callbacks or stop the event loop.
// Returned strings/slices belong to their result: call the corresponding
// updater*Deinit (or deinit) once, including a rejected request's result.
UpdaterManagedInfo :: struct {
	appId: string,
	apiUrl: string,
	baseUrl: string,
}

UpdaterLocalInfo :: struct {
	version: string,
	hash: string,
	baseUrl: string,
	channel: string,
	name: string,
	displayName: string,
	identifier: string,
	managed: Maybe(UpdaterManagedInfo),
	updateAuthority: string,
	_storage: ^mem.Dynamic_Arena `json:"-"`,
	_allocator: runtime.Allocator `json:"-"`,
}

UpdaterUpdateInfo :: struct {
	version: string,
	hash: string,
	updateAvailable: bool,
	updateReady: bool,
	error: string,
}

UpdaterApproval :: struct {
	id: string,
	preparedHash: string,
}

UpdaterOperationState :: enum {
	Unknown, idle, queued, running, awaitingApproval, completed, failed, cancelled,
}

UpdaterOperationKind :: enum {
	Unknown, check, download, requestApply, reconcile,
}

// States retain queued/running/approval progress as well as terminal results. A completed operation alone does not authorize application
// teardown: quitReady becomes true only after the approved helper is armed.
UpdaterOperation :: struct {
	operationId: string,
	operation: UpdaterOperationKind,
	state: UpdaterOperationState,
	error: Maybe(string),
	updateInfo: Maybe(UpdaterUpdateInfo),
}

UpdaterState :: struct {
	schemaVersion: u32,
	revision: u64,
	operationId: Maybe(string),
	operation: Maybe(UpdaterOperationKind),
	operationState: UpdaterOperationState,
	localInfo: UpdaterLocalInfo,
	updateInfo: UpdaterUpdateInfo,
	approval: Maybe(UpdaterApproval),
	quitReady: bool,
	channelRoot: string,
	operations: []UpdaterOperation,
	_storage: ^mem.Dynamic_Arena `json:"-"`,
	_allocator: runtime.Allocator `json:"-"`,
}

UpdaterRequestResult :: struct {
	schemaVersion: u32,
	accepted: bool,
	operationId: Maybe(string),
	error: Maybe(string),
	_storage: ^mem.Dynamic_Arena `json:"-"`,
	_allocator: runtime.Allocator `json:"-"`,
}

UpdaterStatusDetails :: struct {
	fromHash: Maybe(string),
	toHash: Maybe(string),
	currentHash: Maybe(string),
	latestHash: Maybe(string),
	patchNumber: Maybe(u64),
	totalPatchesApplied: Maybe(u64),
	progress: Maybe(f64),
	bytesDownloaded: Maybe(u64),
	totalBytes: Maybe(u64),
	usedPatchPath: Maybe(bool),
	errorMessage: Maybe(string),
	url: Maybe(string),
	zstdPath: Maybe(string),
	exitCode: Maybe(i64),
}

UpdaterEvent :: struct {
	sequence: u64,
	operationId: Maybe(string),
	status: string,
	message: string,
	timestamp: i64,
	details: Maybe(UpdaterStatusDetails),
}

UpdaterEvents :: struct {
	schemaVersion: u32,
	entries: []UpdaterEvent,
	// Pass this cursor unchanged as after_sequence on the next poll.
	nextSequence: u64,
	oldestSequence: u64,
	overflow: bool,
	_storage: ^mem.Dynamic_Arena `json:"-"`,
	_allocator: runtime.Allocator `json:"-"`,
}

updaterStateDeinit :: proc(value: ^UpdaterState) { updater_release(value) }
updaterLocalInfoDeinit :: proc(value: ^UpdaterLocalInfo) { updater_release(value) }
updaterRequestResultDeinit :: proc(value: ^UpdaterRequestResult) { updater_release(value) }
updaterEventsDeinit :: proc(value: ^UpdaterEvents) { updater_release(value) }

@(private = "file")
updater_release :: proc(value: ^$T) {
	if value._storage != nil {
		mem.dynamic_arena_destroy(value._storage)
		free(value._storage, value._allocator)
	}
	value^ = {}
}

@(private = "file")
updater_available :: proc(self: ^Core) -> bool {
	return self.symbols.updaterConfigure != nil && self.symbols.updaterRequest != nil &&
	       self.symbols.updaterGetState != nil && self.symbols.updaterGetEvents != nil &&
	       self.symbols.updaterShutdown != nil && self.symbols.freeCoreString != nil
}

// Configure from resolved bundle paths only. Core reads metadata, derives its
// private paths, and shares the installation ID. This performs no update check.
// Explicit configuration is optional; the first updater call resolves paths.
updaterConfigure :: proc(self: ^Core, paths: BundlePaths) -> Error {
	if !updater_available(self) { return .UpdaterUnavailable }
	if len(paths.exe_dir) == 0 || len(paths.resources_dir) == 0 ||
	   strings.contains(paths.exe_dir, "\x00") || strings.contains(paths.resources_dir, "\x00") {
		return .InvalidExePath
	}
	config := struct {
		schemaVersion: u32,
		exeDir: string,
		resourcesDir: string,
	}{1, paths.exe_dir, paths.resources_dir}
	data, marshal_err := json.marshal(config, {}, self.allocator)
	if marshal_err != nil { return .InvalidJson }
	defer delete(data, self.allocator)
	config_z := dupe_cstring(self, string(data))
	if config_z == nil { return .AllocationFailed }
	defer delete(config_z, self.allocator)
	if !self.symbols.updaterConfigure(config_z) {
		return updater_core_error(self)
	}
	self.updater_configured = true
	return .None
}

@(private = "file")
updater_ensure_configured :: proc(self: ^Core) -> Error {
	if !updater_available(self) { return .UpdaterUnavailable }
	if self.updater_configured { return .None }
	paths := resolveBundlePaths(self.allocator) or_return
	defer bundlePathsDeinit(&paths, self.allocator)
	return updaterConfigure(self, paths)
}

@(private = "file")
updater_core_error :: proc(self: ^Core) -> Error {
	if self.symbols.electrobun_core_last_error != nil {
		return error_from_last_error(last_error_string(self))
	}
	return .ElectrobunCoreFailure
}

// Frees the native allocation on success, rejection, and malformed responses.
// An arena owns all decoded fields, including partial parses on failure.
@(private = "file")
updater_decode :: proc(self: ^Core, raw: cstring, value: ^$T) -> Error {
	if raw == nil { return updater_core_error(self) }
	defer self.symbols.freeCoreString(raw)
	storage := new(mem.Dynamic_Arena, self.allocator)
	if storage == nil { return .AllocationFailed }
	mem.dynamic_arena_init(storage, self.allocator, self.allocator, block_size = 4096)
	allocator := mem.dynamic_arena_allocator(storage)
	value._storage = storage
	value._allocator = self.allocator
	// Odin's typed JSON decoder accepts numeric enums and narrows integers.
	// Validate the wire header and enum strings before decoding typed fields.
	wire, wire_err := json.parse_string(string(raw), spec = .JSON, allocator = allocator)
	object, object_ok := wire.(json.Object)
	if wire_err != .None || !object_ok {
		updater_release(value)
		return .InvalidJson
	}
	version, version_ok := object["schemaVersion"].(json.Float)
	if !version_ok || version != 1 {
		updater_release(value)
		return .UpdaterSchemaMismatch
	}
	valid := true
	when T == UpdaterState {
		valid = updater_valid_wire_state(object)
	} else when T == UpdaterRequestResult {
		_, accepted_ok := object["accepted"].(json.Boolean)
		valid = accepted_ok && updater_wire_nullable_string(object["operationId"]) && updater_wire_nullable_string(object["error"])
	} else when T == UpdaterEvents {
		valid = updater_valid_wire_events(object)
	}
	if !valid {
		updater_release(value)
		return .InvalidJson
	}
	parse_err := json.unmarshal_string(string(raw), value, spec = .JSON, allocator = allocator)
	value._storage = storage
	value._allocator = self.allocator
	if parse_err != nil {
		updater_release(value)
		return .InvalidJson
	}
	if value.schemaVersion != 1 {
		updater_release(value)
		return .UpdaterSchemaMismatch
	}
	return .None
}

@(private = "file")
updater_wire_nullable_string :: proc(value: json.Value) -> bool {
	if _, null := value.(json.Null); null { return true }
	_, ok := value.(json.String)
	return ok
}

@(private = "file")
updater_wire_integer :: proc(value: json.Value, nonnegative := true) -> bool {
	number, ok := value.(json.Float)
	return ok && !math.is_nan(number) && !math.is_inf(number) && math.floor(number) == number && (!nonnegative || number >= 0)
}

@(private = "file")
updater_valid_wire_events :: proc(object: json.Object) -> bool {
	if !updater_wire_integer(object["nextSequence"]) || !updater_wire_integer(object["oldestSequence"]) { return false }
	if _, ok := object["overflow"].(json.Boolean); !ok { return false }
	entries, ok := object["entries"].(json.Array)
	if !ok { return false }
	for item in entries {
		entry, entry_ok := item.(json.Object)
		if !entry_ok || !updater_wire_integer(entry["sequence"]) || !updater_wire_integer(entry["timestamp"], false) { return false }
		if _, status_ok := entry["status"].(json.String); !status_ok { return false }
		if _, message_ok := entry["message"].(json.String); !message_ok { return false }
		if operation_id, present := entry["operationId"]; present && !updater_wire_nullable_string(operation_id) { return false }
	}
	return true
}

@(private = "file")
updater_wire_operation_state :: proc(value: json.Value) -> bool {
	name, ok := value.(json.String)
	if !ok { return false }
	switch string(name) {
	case "idle", "queued", "running", "awaitingApproval", "completed", "failed", "cancelled":
		return true
	}
	return false
}

@(private = "file")
updater_wire_operation :: proc(value: json.Value, nullable := false) -> bool {
	if _, null := value.(json.Null); null { return nullable }
	name, ok := value.(json.String)
	if !ok { return false }
	switch string(name) {
	case "check", "download", "requestApply", "reconcile": return true
	}
	return false
}

@(private = "file")
updater_valid_wire_state :: proc(object: json.Object) -> bool {
	if !updater_wire_operation_state(object["operationState"]) || !updater_wire_operation(object["operation"], true) {
		return false
	}
	if _, ok := object["quitReady"].(json.Boolean); !ok { return false }
	if !updater_wire_integer(object["revision"]) || !updater_wire_nullable_string(object["operationId"]) { return false }
	if _, ok := object["localInfo"].(json.Object); !ok { return false }
	if _, ok := object["updateInfo"].(json.Object); !ok { return false }
	operations, ok := object["operations"].(json.Array)
	if !ok { return false }
	for item in operations {
		operation, operation_ok := item.(json.Object)
		if !operation_ok || !updater_wire_operation_state(operation["state"]) || !updater_wire_operation(operation["operation"]) {
			return false
		}
	}
	return true
}

updaterGetState :: proc(self: ^Core) -> (state: UpdaterState, err: Error) {
	updater_ensure_configured(self) or_return
	updater_decode(self, self.symbols.updaterGetState(), &state) or_return
	switch state.operationState {
	case .idle, .queued, .running, .awaitingApproval, .completed, .failed, .cancelled:
	case .Unknown:
		updaterStateDeinit(&state)
		return {}, .InvalidJson
	}
	if state.operationState == .awaitingApproval && state.approval == nil {
		updaterStateDeinit(&state)
		return {}, .InvalidJson
	}
	if operation, present := state.operation.?; present && operation == .Unknown {
		updaterStateDeinit(&state)
		return {}, .InvalidJson
	}
	for operation in state.operations {
		if len(operation.operationId) == 0 || operation.operation == .Unknown || operation.state == .Unknown {
			updaterStateDeinit(&state)
			return {}, .InvalidJson
		}
	}
	return state, .None
}

updaterGetLocalInfo :: proc(self: ^Core) -> (info: UpdaterLocalInfo, err: Error) {
	state := updaterGetState(self) or_return
	info = state.localInfo
	info._storage = state._storage
	info._allocator = state._allocator
	return info, .None
}

// Poll the bounded event stream. overflow means older entries were discarded;
// use updaterGetState to recover the current and retained operation states.
updaterGetEvents :: proc(self: ^Core, after_sequence: u64 = 0, limit: u32 = 100) -> (events: UpdaterEvents, err: Error) {
	updater_ensure_configured(self) or_return
	updater_decode(self, self.symbols.updaterGetEvents(after_sequence, limit), &events) or_return
	return events, .None
}

@(private = "file")
UpdaterRequest :: struct {
	schemaVersion: u32,
	action: string,
	operationId: string `json:"operationId,omitempty"`,
	approvalId: string `json:"approvalId,omitempty"`,
	approved: Maybe(bool) `json:"approved,omitempty"`,
}

@(private = "file")
updater_request :: proc(self: ^Core, request: UpdaterRequest) -> (result: UpdaterRequestResult, err: Error) {
	updater_ensure_configured(self) or_return
	data, marshal_err := json.marshal(request, {}, self.allocator)
	if marshal_err != nil { return {}, .InvalidJson }
	defer delete(data, self.allocator)
	request_z := dupe_cstring(self, string(data))
	if request_z == nil { return {}, .AllocationFailed }
	defer delete(request_z, self.allocator)
	updater_decode(self, self.symbols.updaterRequest(request_z), &result) or_return
	if !result.accepted {
		if message, present := result.error.?; !present || len(message) == 0 {
			updaterRequestResultDeinit(&result)
			return {}, .InvalidJson
		}
		return result, .UpdaterRejected
	}
	if operation_id, present := result.operationId.?; !present || len(operation_id) == 0 || result.error != nil {
		updaterRequestResultDeinit(&result)
		return {}, .InvalidJson
	}
	return result, .None
}

updaterCheck :: proc(self: ^Core) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {schemaVersion = 1, action = "check"})
}

updaterDownload :: proc(self: ^Core) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {schemaVersion = 1, action = "download"})
}

// Queues preparation for apply. This never approves quitting or stops the app.
// Poll for approval, run the application's quit policy on its own thread, then
// submit that operation's exact approval token with updaterApproveApply.
updaterRequestApply :: proc(self: ^Core) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {schemaVersion = 1, action = "requestApply"})
}

// approved=false vetoes this apply attempt. After approved=true, wait for
// state.quitReady before normal teardown; request acceptance is insufficient.
updaterApproveApply :: proc(self: ^Core, operation_id, approval_id: string, approved: bool) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {
		schemaVersion = 1, action = "approveApply", operationId = operation_id,
		approvalId = approval_id, approved = approved,
	})
}

updaterCancel :: proc(self: ^Core, operation_id: string) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {schemaVersion = 1, action = "cancel", operationId = operation_id})
}

updaterReconcile :: proc(self: ^Core) -> (result: UpdaterRequestResult, err: Error) {
	return updater_request(self, {schemaVersion = 1, action = "reconcile"})
}

// Joins the worker. coreClose calls this before unloading libElectrobunCore.
updaterShutdown :: proc(self: ^Core) -> Error {
	if self.symbols.updaterShutdown == nil { return .UpdaterUnavailable }
	self.symbols.updaterShutdown()
	self.updater_configured = false
	return .None
}

// Loads or creates the core-owned app/profile ID without enabling Insights.
// Packaged apps configure this automatically, including apps without services.
installationConfigure :: proc(self: ^Core, config: InstallationConfig) -> bool {
	if self.symbols.installationConfigure == nil || len(config.storagePath) == 0 ||
	   strings.contains(config.appId, "\x00") || strings.contains(config.storagePath, "\x00") {
		return false
	}
	data, err := json.marshal(config, {}, self.allocator)
	if err != nil {
		return false
	}
	defer delete(data, self.allocator)
	config_z := dupe_cstring(self, string(data))
	defer delete(config_z, self.allocator)
	return self.symbols.installationConfigure(config_z)
}

// Returns the shared random app/profile ID even when Insights is disabled.
// The caller owns the returned string and frees it with self.allocator.
getInstallationId :: proc(self: ^Core) -> string {
	if self.symbols.getInstallationId == nil {
		return ""
	}
	value := self.symbols.getInstallationId()
	if value == nil {
		return ""
	}
	defer self.symbols.freeCoreString(value)
	return clone_string(string(value), self.allocator)
}

installationConfigureFromBundle :: proc(self: ^Core, bundle_paths: ^BundlePaths) {
	if self.symbols.installationConfigure == nil {
		return
	}
	build_path := join_path(self.allocator, {bundle_paths.resources_dir, "build.json"})
	defer delete(build_path, self.allocator)
	build_json, build_err := os.read_entire_file(build_path, self.allocator)
	if build_err != nil {
		return
	}
	defer delete(build_json, self.allocator)
	version_path := join_path(self.allocator, {bundle_paths.resources_dir, "version.json"})
	defer delete(version_path, self.allocator)
	version_json, version_err := os.read_entire_file(version_path, self.allocator)
	if version_err != nil {
		return
	}
	defer delete(version_json, self.allocator)
	app_info, app_err := resolveAppInfoFromBundle(self.allocator, bundle_paths)
	if app_err != .None {
		return
	}
	defer ownedAppInfoDeinit(&app_info, self.allocator)
	paths, paths_err := resolvePaths(self.allocator, borrowed(app_info))
	if paths_err != .None {
		return
	}
	defer pathsDeinit(&paths, self.allocator)
	// Keep the existing path so apps retain their previously generated ID.
	storage_path := join_path(self.allocator, {paths.userData, "insights"})
	defer delete(storage_path, self.allocator)
	installationConfigureFromJson(self, string(build_json), string(version_json), storage_path)
}

// Only app identity is read here. Collection settings and update authority do
// not affect whether an installation can identify itself for smoke testing.
installationConfigureFromJson :: proc(self: ^Core, build_json, version_json, storage_path: string) -> bool {
	build_value, build_err := json.parse_string(build_json, json.DEFAULT_SPECIFICATION, true, self.allocator)
	if build_err != .None {
		return false
	}
	defer json.destroy_value(build_value, self.allocator)
	build, build_ok := build_value.(json.Object)
	if !build_ok {
		return false
	}
	version_value, version_err := json.parse_string(version_json, json.DEFAULT_SPECIFICATION, true, self.allocator)
	if version_err != .None {
		return false
	}
	defer json.destroy_value(version_value, self.allocator)
	version, version_ok := version_value.(json.Object)
	if !version_ok {
		return false
	}
	app_id := ""
	sources := []json.Object{build, build, version}
	fields := []string{"insights", "managed", "managed"}
	for source, i in sources {
		settings_value, exists := source[fields[i]]
		if !exists {
			continue
		}
		if _, is_null := settings_value.(json.Null); is_null {
			continue
		}
		settings, settings_ok := settings_value.(json.Object)
		if !settings_ok {
			return false
		}
		candidate, candidate_ok := object_string(settings, "appId")
		if !candidate_ok || len(candidate) == 0 || (len(app_id) > 0 && candidate != app_id) {
			return false
		}
		app_id = candidate
	}
	return installationConfigure(self, InstallationConfig{appId = app_id, storagePath = storage_path})
}

// Returns false when configuration is invalid or an older core lacks Insights.
// Network work is performed asynchronously by the native core.
insightsConfigure :: proc(self: ^Core, config: InsightsConfig) -> bool {
	if self.symbols.insightsConfigure == nil {
		return false
	}
	normalized := config
	if len(normalized.apiUrl) == 0 {
		normalized.apiUrl = DEFAULT_INSIGHTS_API_URL
	}
	data, err := json.marshal(normalized, {}, self.allocator)
	if err != nil {
		return false
	}
	defer delete(data, self.allocator)
	config_z := dupe_cstring(self, string(data))
	defer delete(config_z, self.allocator)
	return self.symbols.insightsConfigure(config_z)
}

// properties_json must be a JSON object. Queue limits and validation live in
// the core so every backend has the same event behavior.
insightsTrack :: proc(self: ^Core, name: string, properties_json := "{}") -> bool {
	if self.symbols.insightsTrack == nil || strings.contains(name, "\x00") || strings.contains(properties_json, "\x00") {
		return false
	}
	name_z := dupe_cstring(self, name)
	defer delete(name_z, self.allocator)
	properties_z := dupe_cstring(self, properties_json)
	defer delete(properties_z, self.allocator)
	return self.symbols.insightsTrack(name_z, properties_z)
}

// Associates subsequent custom events with an app-provided opaque user ID. An empty
// string clears the association without rewriting previously queued events.
// Neither operation changes the app session or its duration.
insightsIdentify :: proc(self: ^Core, user_id: string) {
	if self.symbols.insightsIdentify == nil || strings.contains(user_id, "\x00") {
		return
	}
	if len(user_id) == 0 {
		self.symbols.insightsIdentify(nil)
		return
	}
	user_id_z := dupe_cstring(self, user_id)
	defer delete(user_id_z, self.allocator)
	self.symbols.insightsIdentify(user_id_z)
}

insightsReset :: proc(self: ^Core) {
	if self.symbols.insightsReset != nil {
		self.symbols.insightsReset()
	}
}

insightsSetEnabled :: proc(self: ^Core, enabled: bool) {
	if self.symbols.insightsSetEnabled != nil {
		self.symbols.insightsSetEnabled(enabled)
	}
}

// The caller owns the returned string and frees it with self.allocator.
insightsGetInstallationId :: proc(self: ^Core) -> string {
	if self.symbols.insightsGetInstallationId == nil {
		return ""
	}
	value := self.symbols.insightsGetInstallationId()
	if value == nil {
		return ""
	}
	defer self.symbols.freeCoreString(value)
	return clone_string(string(value), self.allocator)
}

insightsFlush :: proc(self: ^Core) {
	if self.symbols.insightsFlush != nil {
		self.symbols.insightsFlush()
	}
}

insightsShutdown :: proc(self: ^Core) {
	if self.symbols.insightsShutdown != nil {
		self.symbols.insightsShutdown()
	}
}

// Missing build metadata disables telemetry without affecting app startup.
insightsConfigureFromBundle :: proc(self: ^Core, bundle_paths: ^BundlePaths) {
	if self.symbols.insightsConfigure == nil {
		return
	}
	build_path := join_path(self.allocator, {bundle_paths.resources_dir, "build.json"})
	defer delete(build_path, self.allocator)
	build_json, build_err := os.read_entire_file(build_path, self.allocator)
	if build_err != nil {
		return
	}
	defer delete(build_json, self.allocator)
	version_path := join_path(self.allocator, {bundle_paths.resources_dir, "version.json"})
	defer delete(version_path, self.allocator)
	version_json, version_err := os.read_entire_file(version_path, self.allocator)
	if version_err != nil {
		return
	}
	defer delete(version_json, self.allocator)
	app_info, app_err := resolveAppInfoFromBundle(self.allocator, bundle_paths)
	if app_err != .None {
		return
	}
	defer ownedAppInfoDeinit(&app_info, self.allocator)
	paths, paths_err := resolvePaths(self.allocator, borrowed(app_info))
	if paths_err != .None {
		return
	}
	defer pathsDeinit(&paths, self.allocator)
	storage_path := join_path(self.allocator, {paths.userData, "insights"})
	defer delete(storage_path, self.allocator)
	if self.symbols.installationConfigure != nil && !installationConfigureFromJson(self, string(build_json), string(version_json), storage_path) {
		return
	}
	insightsConfigureFromJson(self, string(build_json), string(version_json), storage_path)
}

// Kept separate from bundle I/O so configuration behavior can be checked
// without loading a native library or making telemetry requests.
insightsConfigureFromJson :: proc(self: ^Core, build_json, version_json, storage_path: string) -> bool {
	build_value, build_err := json.parse_string(build_json, json.DEFAULT_SPECIFICATION, true, self.allocator)
	if build_err != .None {
		return false
	}
	defer json.destroy_value(build_value, self.allocator)
	build, build_ok := build_value.(json.Object)
	if !build_ok {
		return false
	}
	insights_value, has_insights := build["insights"]
	if !has_insights {
		return false
	}
	insights, insights_ok := insights_value.(json.Object)
	if !insights_ok {
		return false
	}
	app_id, app_ok := object_string(insights, "appId")
	if !app_ok || len(app_id) == 0 {
		return false
	}
	api_url := DEFAULT_INSIGHTS_API_URL
	if _, has_api_url := insights["apiUrl"]; has_api_url {
		override, api_ok := object_string(insights, "apiUrl")
		if !api_ok || len(override) == 0 {
			return false
		}
		api_url = override
	}
	version_value, version_err := json.parse_string(version_json, json.DEFAULT_SPECIFICATION, true, self.allocator)
	if version_err != .None {
		return false
	}
	defer json.destroy_value(version_value, self.allocator)
	version, version_ok := version_value.(json.Object)
	if !version_ok {
		return false
	}
	channel, has_channel := object_string(version, "channel")
	if !has_channel {
		channel = "dev"
	}
	enabled_value, explicit_enabled := insights["enabled"]
	enabled := false
	if explicit_enabled {
		enabled_bool, bool_ok := enabled_value.(json.Boolean)
		if !bool_ok {
			return false
		}
		enabled = bool(enabled_bool)
	}
	config := InsightsConfig{
		appId = app_id, apiUrl = api_url, enabled = enabled, storagePath = storage_path,
		version = "0.0.0", channel = channel, distribution = "direct", updateAuthority = "direct",
	}
	if v, ok := object_string(version, "version"); ok { config.version = v }
	if v, ok := object_string(version, "hash"); ok { config.buildHash = v }
	if v, ok := object_string(build, "distribution"); ok { config.distribution = v }
	if v, ok := object_string(build, "updateAuthority"); ok { config.updateAuthority = v }
	if v, ok := object_string(version, "distribution"); ok { config.distribution = v }
	if v, ok := object_string(version, "updateAuthority"); ok { config.updateAuthority = v }
	when ODIN_OS == .Darwin {
		config.platform = "macos"
	} else when ODIN_OS == .Windows {
		config.platform = "win"
	} else {
		config.platform = "linux"
	}
	when ODIN_ARCH == .arm64 {
		config.arch = "arm64"
	} else {
		config.arch = "x64"
	}
	return insightsConfigure(self, config)
}

// Configure the app-wide socket policy before loading any WebViews.
setWebviewHostTransportEnabled :: proc(self: ^Core, enabled: bool) -> Error {
    if !self.symbols.setWebviewHostTransportEnabled(enabled) {
        return error_from_last_error(last_error_string(self))
    }
    return .None
}

configureWebviewRuntimeFromExecutableDir :: proc(
	self: ^Core,
	bundle_paths: ^BundlePaths,
	rpc_port: u32,
) -> Error {
    enabled, transport_err := webviewHostTransportEnabledFromBuildConfig(self.allocator, bundle_paths)
    if transport_err != .None { return transport_err }
    if set_err := setWebviewHostTransportEnabled(self, enabled); set_err != .None { return set_err }

	full_path := join_path(self.allocator, {bundle_paths.resources_dir, "preload-full.js"})
	defer delete(full_path, self.allocator)
	sandboxed_path := join_path(self.allocator, {bundle_paths.resources_dir, "preload-sandboxed.js"})
	defer delete(sandboxed_path, self.allocator)

	full_preload, full_err := read_file_cstring(self, full_path)
	if full_err != .None {
		return full_err
	}
	defer delete(full_preload, self.allocator)
	sandboxed_preload, sandboxed_err := read_file_cstring(self, sandboxed_path)
	if sandboxed_err != .None {
		return sandboxed_err
	}
	defer delete(sandboxed_preload, self.allocator)

	if !self.symbols.configureWebviewRuntime(rpc_port, full_preload, sandboxed_preload) {
		return error_from_last_error(last_error_string(self))
	}
	return .None
}

defaultWindowStyle :: proc(self: ^Core) -> u32 {
	return self.symbols.getWindowStyle(
		false,
		true,
		true,
		true,
		true,
		false,
		false,
		false,
		false,
		false,
		false,
		false,
	)
}

createWindow :: proc(self: ^Core, options: WindowOptions) -> (window_id: u32, err: Error) {
	title_z := dupe_cstring(self, options.title)
	defer delete(title_z, self.allocator)
	title_bar_style_z := dupe_cstring(self, options.title_bar_style)
	defer delete(title_bar_style_z, self.allocator)

	style_mask := self.symbols.getWindowStyle(
		options.style.borderless,
		options.style.titled,
		options.style.closable,
		options.style.miniaturizable,
		options.style.resizable,
		options.style.unified_title_and_toolbar,
		options.style.full_screen,
		options.style.full_size_content_view,
		options.style.utility_window,
		options.style.doc_modal_window,
		options.style.nonactivating_panel,
		options.style.hud_window,
	)

	window_id = self.symbols.createWindow(
		options.frame.x,
		options.frame.y,
		options.frame.width,
		options.frame.height,
		style_mask,
		title_bar_style_z,
		options.transparent,
		title_z,
		options.hidden,
		options.activate,
		options.centered,
		options.traffic_light_offset.x,
		options.traffic_light_offset.y,
		options.callbacks.close,
		options.callbacks.move,
		options.callbacks.resize,
		options.callbacks.focus,
		options.callbacks.blur,
		options.callbacks.key,
		options.callbacks.should_close,
	)

	if window_id == 0 {
		return 0, error_from_last_error(last_error_string(self))
	}
	return window_id, .None
}

setWindowTitle :: proc(self: ^Core, window_id: u32, title: string) -> Error {
	title_z := dupe_cstring(self, title)
	defer delete(title_z, self.allocator)
	self.symbols.setWindowTitle(window_id, title_z)
	return ensure_last_call_succeeded(self)
}

minimizeWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.minimizeWindow(window_id)
	return ensure_last_call_succeeded(self)
}

restoreWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.restoreWindow(window_id)
	return ensure_last_call_succeeded(self)
}

isWindowMinimized :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowMinimized(window_id)
}

maximizeWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.maximizeWindow(window_id)
	return ensure_last_call_succeeded(self)
}

unmaximizeWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.unmaximizeWindow(window_id)
	return ensure_last_call_succeeded(self)
}

isWindowMaximized :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowMaximized(window_id)
}

setWindowFullScreen :: proc(self: ^Core, window_id: u32, full_screen: bool) -> Error {
	self.symbols.setWindowFullScreen(window_id, full_screen)
	return ensure_last_call_succeeded(self)
}

isWindowFullScreen :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowFullScreen(window_id)
}

setWindowAlwaysOnTop :: proc(self: ^Core, window_id: u32, always_on_top: bool) -> Error {
	self.symbols.setWindowAlwaysOnTop(window_id, always_on_top)
	return ensure_last_call_succeeded(self)
}

isWindowAlwaysOnTop :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowAlwaysOnTop(window_id)
}

setWindowVisibleOnAllWorkspaces :: proc(self: ^Core, window_id: u32, visible: bool) -> Error {
	self.symbols.setWindowVisibleOnAllWorkspaces(window_id, visible)
	return ensure_last_call_succeeded(self)
}

isWindowVisibleOnAllWorkspaces :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowVisibleOnAllWorkspaces(window_id)
}

showWindow :: proc(self: ^Core, window_id: u32, activate: bool) -> Error {
	self.symbols.showWindow(window_id, activate)
	return ensure_last_call_succeeded(self)
}

activateWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.activateWindow(window_id)
	return ensure_last_call_succeeded(self)
}

hideWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.hideWindow(window_id)
	return ensure_last_call_succeeded(self)
}

isWindowVisible :: proc(self: ^Core, window_id: u32) -> bool {
	return self.symbols.isWindowVisible(window_id)
}

coreSetWindowButtonPosition :: proc(self: ^Core, window_id: u32, x: f64, y: f64) -> Error {
	self.symbols.setWindowButtonPosition(window_id, x, y)
	return ensure_last_call_succeeded(self)
}

coreGetWindowButtonPosition :: proc(self: ^Core, window_id: u32) -> (position: Point, err: Error) {
	x, y: f64
	self.symbols.getWindowButtonPosition(window_id, &x, &y)
	ensure_last_call_succeeded(self) or_return
	return Point{x = x, y = y}, .None
}

setWindowPosition :: proc(self: ^Core, window_id: u32, x: f64, y: f64) -> Error {
	self.symbols.setWindowPosition(window_id, x, y)
	return ensure_last_call_succeeded(self)
}

centerWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.centerWindow(window_id)
	return ensure_last_call_succeeded(self)
}

setWindowSize :: proc(self: ^Core, window_id: u32, width: f64, height: f64) -> Error {
	self.symbols.setWindowSize(window_id, width, height)
	return ensure_last_call_succeeded(self)
}

setWindowFrame :: proc(self: ^Core, window_id: u32, frame: Rect) -> Error {
	self.symbols.setWindowFrame(window_id, frame.x, frame.y, frame.width, frame.height)
	return ensure_last_call_succeeded(self)
}

getWindowFrame :: proc(self: ^Core, window_id: u32) -> (frame: Rect, err: Error) {
	x, y, width, height: f64
	self.symbols.getWindowFrame(window_id, &x, &y, &width, &height)
	ensure_last_call_succeeded(self) or_return
	return Rect{x = x, y = y, width = width, height = height}, .None
}

// Return the client area in window-local logical coordinates.
getWindowContentBounds :: proc(self: ^Core, window_id: u32) -> (bounds: Rect, err: Error) {
	if self.symbols.getWindowContentSize == nil { return {}, .MissingCoreSymbol }
	self.symbols.getWindowContentSize(window_id, &bounds.width, &bounds.height)
	ensure_last_call_succeeded(self) or_return
	if !(bounds.width > 0 && bounds.height > 0) { return {}, .ElectrobunCoreFailure }
	return bounds, .None
}

// The content origin is a separate desktop-coordinate query.
getWindowContentOrigin :: proc(self: ^Core, window_id: u32) -> (origin: Point, err: Error) {
	if self.symbols.getWindowContentOrigin == nil { return {}, .MissingCoreSymbol }
	self.symbols.getWindowContentOrigin(window_id, &origin.x, &origin.y)
	ensure_last_call_succeeded(self) or_return
	return origin, .None
}

// Caller owns the slice and calls delete(ids, core.allocator). The sorted IDs
// are borrowed snapshots. Closing a window can invalidate its ID at any time.
listWindowIds :: proc(self: ^Core) -> ([]u32, Error) {
	list := self.symbols.electrobunListWindowIds
	if list == nil { return nil, .MissingCoreSymbol }
	BUFFER_TOO_SMALL :: 7
	count: u32
	status := list(nil, 0, &count)
	if status == 0 && count == 0 { return nil, .None }
	if status != BUFFER_TOO_SMALL { return nil, .ElectrobunCoreFailure }

	// Windows can open and close between calls. Bound retries and return an
	// exact allocation so the caller can free it with any Odin allocator.
	for _ in 0..<3 {
		if count == 0 || u64(count) > u64(max(int)) / size_of(u32) {
			return nil, .ElectrobunCoreFailure
		}
		ids, alloc_err := make([]u32, int(count), self.allocator)
		if alloc_err != nil { return nil, .AllocationFailed }
		status = list(raw_data(ids), count, &count)
		if status == 0 && count == u32(len(ids)) { return ids, .None }
		delete(ids, self.allocator)
		if status == 0 && count == 0 { return nil, .None }
		if status != 0 && status != BUFFER_TOO_SMALL { break }
	}
	return nil, .ElectrobunCoreFailure
}

// Limits are logical content units. Zero clears the corresponding constraint.
// Core validates finite values, min/max ordering and the live window ID.
setWindowContentLimits :: proc(self: ^Core, window_id: u32, min_width, min_height, max_width, max_height: f64) -> CoreStatus {
	set := self.symbols.electrobunSetWindowContentLimits
	if set == nil { return .Unavailable }
	return core_status(set(window_id, min_width, min_height, max_width, max_height))
}

setWindowResizable :: proc(self: ^Core, window_id: u32, enabled: bool) -> CoreStatus {
	set := self.symbols.electrobunSetWindowResizable
	if set == nil { return .Unavailable }
	return core_status(set(window_id, enabled))
}

// Parent 0 with modal=false detaches. Only one modal child may own a parent.
setWindowParent :: proc(self: ^Core, child, parent: u32, modal := false) -> CoreStatus {
	set := self.symbols.electrobunSetWindowParent
	if set == nil { return .Unavailable }
	return core_status(set(child, parent, modal))
}

closeWindow :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.closeWindow(window_id)
	return ensure_last_call_succeeded(self)
}

requestWindowClose :: proc(self: ^Core, window_id: u32) -> Error {
	self.symbols.requestWindowClose(window_id)
	return ensure_last_call_succeeded(self)
}

createWebview :: proc(self: ^Core, options: WebviewOptions) -> (webview_id: u32, err: Error) {
	renderer_z := dupe_cstring(self, rendererName(options.renderer))
	defer delete(renderer_z, self.allocator)
	url_z := dupe_cstring(self, options.url)
	defer delete(url_z, self.allocator)
	partition_z := dupe_cstring(self, options.partition)
	defer delete(partition_z, self.allocator)
	secret_key_z := dupe_cstring(self, options.secret_key)
	defer delete(secret_key_z, self.allocator)
	preload_z := dupe_cstring(self, options.preload)
	defer delete(preload_z, self.allocator)
	views_root_z := dupe_cstring(self, options.views_root)
	defer delete(views_root_z, self.allocator)

	host_bridge := options.callbacks.host_bridge
	if host_bridge == nil {
		host_bridge = options.callbacks.bun_bridge
	}

	self.symbols.setNextWebviewAllowedProtocols(
		options.allowed_protocols.views,
		options.allowed_protocols.app_data,
	)

	webview_id = self.symbols.createWebview(
		options.window_id,
		options.host_webview_id,
		renderer_z,
		url_z,
		options.frame.x,
		options.frame.y,
		options.frame.width,
		options.frame.height,
		options.auto_resize,
		partition_z,
		options.callbacks.decide_navigation,
		options.callbacks.event,
		options.callbacks.event_bridge,
		host_bridge,
		options.callbacks.internal_bridge,
		secret_key_z,
		preload_z,
		views_root_z,
		options.sandbox,
		options.start_transparent,
		options.start_passthrough,
		options.spell_check,
	)

	if webview_id == 0 {
		return 0, error_from_last_error(last_error_string(self))
	}
	return webview_id, .None
}

resizeWebview :: proc(self: ^Core, webview_id: u32, frame: Rect, masks_json: string) -> Error {
	masks_json_z := dupe_cstring(self, masks_json)
	defer delete(masks_json_z, self.allocator)
	self.symbols.resizeWebview(webview_id, frame.x, frame.y, frame.width, frame.height, masks_json_z)
	return ensure_last_call_succeeded(self)
}

loadURLInWebview :: proc(self: ^Core, webview_id: u32, url: string) -> Error {
	url_z := dupe_cstring(self, url)
	defer delete(url_z, self.allocator)
	self.symbols.loadURLInWebView(webview_id, url_z)
	return ensure_last_call_succeeded(self)
}

loadHTMLInWebview :: proc(self: ^Core, webview_id: u32, html: string) -> Error {
	html_z := dupe_cstring(self, html)
	defer delete(html_z, self.allocator)
	self.symbols.loadHTMLInWebView(webview_id, html_z)
	return ensure_last_call_succeeded(self)
}

updatePreloadScriptToWebview :: proc(
	self: ^Core,
	webview_id: u32,
	script_identifier: string,
	script: string,
	all_frames: bool,
) -> Error {
	script_identifier_z := dupe_cstring(self, script_identifier)
	defer delete(script_identifier_z, self.allocator)
	script_z := dupe_cstring(self, script)
	defer delete(script_z, self.allocator)
	self.symbols.updatePreloadScriptToWebView(webview_id, script_identifier_z, script_z, all_frames)
	return ensure_last_call_succeeded(self)
}

canWebviewGoBack :: proc(self: ^Core, webview_id: u32) -> bool {
	return self.symbols.webviewCanGoBack(webview_id)
}

canWebviewGoForward :: proc(self: ^Core, webview_id: u32) -> bool {
	return self.symbols.webviewCanGoForward(webview_id)
}

webviewGoBack :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewGoBack(webview_id)
	return ensure_last_call_succeeded(self)
}

webviewGoForward :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewGoForward(webview_id)
	return ensure_last_call_succeeded(self)
}

webviewFocus :: proc(self: ^Core, webview_id: u32) -> Error {
	if self.symbols.webviewFocus == nil { return .MissingCoreSymbol }
	self.symbols.webviewFocus(webview_id)
	return ensure_last_call_succeeded(self)
}

reloadWebview :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewReload(webview_id)
	return ensure_last_call_succeeded(self)
}

removeWebview :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewRemove(webview_id)
	return ensure_last_call_succeeded(self)
}

setWebviewHTMLContent :: proc(self: ^Core, webview_id: u32, html: string) -> Error {
	html_z := dupe_cstring(self, html)
	defer delete(html_z, self.allocator)
	self.symbols.setWebviewHTMLContent(webview_id, html_z)
	return ensure_last_call_succeeded(self)
}

setWebviewTransparent :: proc(self: ^Core, webview_id: u32, transparent: bool) -> Error {
	self.symbols.webviewSetTransparent(webview_id, transparent)
	return ensure_last_call_succeeded(self)
}

setWebviewPassthrough :: proc(self: ^Core, webview_id: u32, passthrough: bool) -> Error {
	self.symbols.webviewSetPassthrough(webview_id, passthrough)
	return ensure_last_call_succeeded(self)
}

setWebviewHidden :: proc(self: ^Core, webview_id: u32, hidden: bool) -> Error {
	self.symbols.webviewSetHidden(webview_id, hidden)
	return ensure_last_call_succeeded(self)
}

setWebviewSpellCheck :: proc(self: ^Core, webview_id: u32, enabled: bool) -> (supported: bool, err: Error) {
	supported = self.symbols.webviewSetSpellCheck(webview_id, enabled)
	if call_err := ensure_last_call_succeeded(self); call_err != .None {
		return false, call_err
	}
	return supported, .None
}

setWebviewNavigationRules :: proc(self: ^Core, webview_id: u32, rules_json: string) -> Error {
	rules_json_z := dupe_cstring(self, rules_json)
	defer delete(rules_json_z, self.allocator)
	self.symbols.setWebviewNavigationRules(webview_id, rules_json_z)
	return ensure_last_call_succeeded(self)
}

webviewFindInPage :: proc(self: ^Core, webview_id: u32, search_text: string, forward: bool, match_case: bool) -> Error {
	search_text_z := dupe_cstring(self, search_text)
	defer delete(search_text_z, self.allocator)
	self.symbols.webviewFindInPage(webview_id, search_text_z, forward, match_case)
	return ensure_last_call_succeeded(self)
}

webviewStopFind :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewStopFind(webview_id)
	return ensure_last_call_succeeded(self)
}

openWebviewDevTools :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewOpenDevTools(webview_id)
	return ensure_last_call_succeeded(self)
}

closeWebviewDevTools :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewCloseDevTools(webview_id)
	return ensure_last_call_succeeded(self)
}

toggleWebviewDevTools :: proc(self: ^Core, webview_id: u32) -> Error {
	self.symbols.webviewToggleDevTools(webview_id)
	return ensure_last_call_succeeded(self)
}

setWebviewPageZoom :: proc(self: ^Core, webview_id: u32, zoom_level: f64) -> Error {
	self.symbols.webviewSetPageZoom(webview_id, zoom_level)
	return ensure_last_call_succeeded(self)
}

getWebviewPageZoom :: proc(self: ^Core, webview_id: u32) -> f64 {
	return self.symbols.webviewGetPageZoom(webview_id)
}

createWGPUView :: proc(self: ^Core, options: WGPUViewOptions) -> (wgpu_view_id: u32, err: Error) {
	wgpu_view_id = self.symbols.createWGPUView(
		options.window_id,
		options.frame.x,
		options.frame.y,
		options.frame.width,
		options.frame.height,
		options.auto_resize,
		options.start_transparent,
		options.start_passthrough,
	)
	if wgpu_view_id == 0 {
		return 0, error_from_last_error(last_error_string(self))
	}
	return wgpu_view_id, .None
}

setWGPUViewFrame :: proc(self: ^Core, wgpu_view_id: u32, frame: Rect) -> Error {
	self.symbols.setWGPUViewFrame(wgpu_view_id, frame.x, frame.y, frame.width, frame.height)
	return ensure_last_call_succeeded(self)
}

resizeWGPUView :: proc(self: ^Core, wgpu_view_id: u32, frame: Rect, masks_json: string) -> Error {
	masks_json_z := dupe_cstring(self, masks_json)
	defer delete(masks_json_z, self.allocator)
	self.symbols.resizeWGPUView(wgpu_view_id, frame.x, frame.y, frame.width, frame.height, masks_json_z)
	return ensure_last_call_succeeded(self)
}

setWGPUViewTransparent :: proc(self: ^Core, wgpu_view_id: u32, transparent: bool) -> Error {
	self.symbols.setWGPUViewTransparent(wgpu_view_id, transparent)
	return ensure_last_call_succeeded(self)
}

setWGPUViewPassthrough :: proc(self: ^Core, wgpu_view_id: u32, passthrough: bool) -> Error {
	self.symbols.setWGPUViewPassthrough(wgpu_view_id, passthrough)
	return ensure_last_call_succeeded(self)
}

setWGPUViewHidden :: proc(self: ^Core, wgpu_view_id: u32, hidden: bool) -> Error {
	self.symbols.setWGPUViewHidden(wgpu_view_id, hidden)
	return ensure_last_call_succeeded(self)
}

removeWGPUView :: proc(self: ^Core, wgpu_view_id: u32) -> Error {
	self.symbols.removeWGPUView(wgpu_view_id)
	return ensure_last_call_succeeded(self)
}

getWGPUViewPointer :: proc(self: ^Core, wgpu_view_id: u32) -> (handle: rawptr, err: Error) {
	handle = self.symbols.getWGPUViewPointer(wgpu_view_id)
	ensure_last_call_succeeded(self) or_return
	return handle, .None
}

getWGPUViewNativeHandle :: proc(self: ^Core, wgpu_view_id: u32) -> (handle: rawptr, err: Error) {
	handle = self.symbols.getWGPUViewNativeHandle(wgpu_view_id)
	ensure_last_call_succeeded(self) or_return
	return handle, .None
}

runWGPUViewTest :: proc(self: ^Core, wgpu_view_id: u32) -> Error {
	self.symbols.runWGPUViewTest(wgpu_view_id)
	return ensure_last_call_succeeded(self)
}

toggleWGPUViewTestShader :: proc(self: ^Core, wgpu_view_id: u32) -> Error {
	self.symbols.toggleWGPUViewTestShader(wgpu_view_id)
	return ensure_last_call_succeeded(self)
}

evaluateJavaScriptWithNoCompletion :: proc(self: ^Core, webview_id: u32, js: string) -> Error {
	js_z := dupe_cstring(self, js)
	defer delete(js_z, self.allocator)
	self.symbols.evaluateJavaScriptWithNoCompletion(webview_id, js_z)
	return ensure_last_call_succeeded(self)
}

// `message` is JSON-encoded with core:encoding/json (mirrors zig's
// std.json.stringifyAlloc of an anytype message).
sendHostMessageToWebview :: proc(self: ^Core, webview_id: u32, message: any) -> Error {
	message_json_bytes, marshal_err := json.marshal(message, {}, self.allocator)
	if marshal_err != nil {
		return .InvalidJson
	}
	defer delete(message_json_bytes, self.allocator)
	message_json := string(message_json_bytes)

	message_json_z := dupe_cstring(self, message_json)
	defer delete(message_json_z, self.allocator)

	if self.symbols.sendHostMessageToWebviewViaTransport(webview_id, message_json_z) {
		return .None
	}

	js := fmt.aprintf(
		"window.__electrobun.receiveMessageFromHost(%s);",
		message_json,
		allocator = self.allocator,
	)
	defer delete(js, self.allocator)
	return evaluateJavaScriptWithNoCompletion(self, webview_id, js)
}

sendMessageToWebview :: proc(self: ^Core, webview_id: u32, message: any) -> Error {
	return sendHostMessageToWebview(self, webview_id, message)
}

// The returned cstring is owned by the native layer; release it with
// freeCoreString. Returns nil when the queue is empty.
popNextQueuedHostMessage :: proc(self: ^Core, out_webview_id: ^u32) -> cstring {
	return self.symbols.popNextQueuedHostMessage(out_webview_id)
}

freeCoreString :: proc(self: ^Core, value: cstring) {
	self.symbols.freeCoreString(value)
}

sendInternalMessageToWebview :: proc(self: ^Core, webview_id: u32, message: any) -> Error {
	message_json_bytes, marshal_err := json.marshal(message, {}, self.allocator)
	if marshal_err != nil {
		return .InvalidJson
	}
	defer delete(message_json_bytes, self.allocator)

	message_json_z := dupe_cstring(self, string(message_json_bytes))
	defer delete(message_json_z, self.allocator)

	if !self.symbols.sendInternalMessageToWebview(webview_id, message_json_z) {
		return error_from_last_error(last_error_string(self))
	}
	return .None
}

createTray :: proc(self: ^Core, options: TrayOptions) -> (tray_id: u32, err: Error) {
	return createTrayWithHandler(self, options, nil)
}

// The action string is borrowed for the duration of the callback.
createTrayWithHandler :: proc(self: ^Core, options: TrayOptions, handler: StatusItemHandler) -> (tray_id: u32, err: Error) {
	if strings.contains(options.image, "\x00") || strings.contains(options.title, "\x00") {
		return 0, .InvalidTrayValue
	}
	title_z := dupe_cstring(self, options.title)
	if title_z == nil { return 0, .AllocationFailed }
	defer delete(title_z, self.allocator)
	image_z := dupe_cstring(self, options.image)
	if image_z == nil { return 0, .AllocationFailed }
	defer delete(image_z, self.allocator)

	tray_id = self.symbols.createTray(title_z, image_z, options.is_template, options.width, options.height, handler)
	if tray_id == 0 {
		return 0, error_from_last_error(last_error_string(self))
	}
	return tray_id, .None
}

setApplicationMenuJson :: proc(self: ^Core, menu_json: string, handler: StatusItemHandler) -> Error {
	menu_json_z := dupe_cstring(self, menu_json)
	defer delete(menu_json_z, self.allocator)
	self.symbols.setApplicationMenu(menu_json_z, handler)
	return ensure_last_call_succeeded(self)
}

showContextMenuJson :: proc(self: ^Core, menu_json: string, handler: StatusItemHandler) -> Error {
	menu_json_z := dupe_cstring(self, menu_json)
	defer delete(menu_json_z, self.allocator)
	self.symbols.showContextMenu(menu_json_z, handler)
	return ensure_last_call_succeeded(self)
}

showTray :: proc(self: ^Core, tray_id: u32) -> Error {
	if !self.symbols.showTray(tray_id) {
		return error_from_last_error(last_error_string(self))
	}
	return .None
}

hideTray :: proc(self: ^Core, tray_id: u32) -> Error {
	self.symbols.hideTray(tray_id)
	return ensure_last_call_succeeded(self)
}

setTrayTitle :: proc(self: ^Core, tray_id: u32, title: string) -> Error {
	title_z := dupe_cstring(self, title)
	defer delete(title_z, self.allocator)
	self.symbols.setTrayTitle(tray_id, title_z)
	return ensure_last_call_succeeded(self)
}

setTrayImage :: proc(self: ^Core, tray_id: u32, image: string) -> Error {
	if self.symbols.setTrayImage == nil { return .MissingCoreSymbol }
	if strings.contains(image, "\x00") { return .InvalidTrayValue }
	image_z := dupe_cstring(self, image)
	if image_z == nil { return .AllocationFailed }
	defer delete(image_z, self.allocator)
	self.symbols.setTrayImage(tray_id, image_z)
	return ensure_last_call_succeeded(self)
}

setTrayMenuJson :: proc(self: ^Core, tray_id: u32, menu_json: string) -> Error {
	if self.symbols.setTrayMenu == nil { return .MissingCoreSymbol }
	if strings.contains(menu_json, "\x00") { return .InvalidTrayValue }
	menu_z := dupe_cstring(self, menu_json)
	if menu_z == nil { return .AllocationFailed }
	defer delete(menu_z, self.allocator)
	self.symbols.setTrayMenu(tray_id, menu_z)
	return ensure_last_call_succeeded(self)
}

TrayMenuTrigger :: enum u32 { PlatformDefault, Left, Right, LeftOrRight, Manual }
TrayMenuPosition :: enum u32 { Tray, Cursor, GlobalPoint }
TrayButton :: enum u32 { Unknown, Left, Right, Middle }
TrayModifier :: enum { Shift, Control, Alt, Meta }
TrayModifiers :: bit_set[TrayModifier; u32]
TrayClick :: struct {
	button: TrayButton,
	modifiers: TrayModifiers,
}

// Serialize tray mutations on the owner thread. An empty tooltip clears it.
setTrayTooltip :: proc(self: ^Core, tray_id: u32, text: string) -> CoreStatus {
	return tray_text(self, tray_id, self.symbols.electrobunSetTrayTooltip, text, 4096)
}

// Update the active menu using the same item array as setTrayMenuJson. On
// WouldBlock retry after tracking ends. A rejected update keeps the old menu.
updateTrayMenuJson :: proc(self: ^Core, tray_id: u32, menu_json: string) -> CoreStatus {
	return tray_text(self, tray_id, self.symbols.electrobunUpdateTrayMenu, menu_json, 1 << 20)
}

@(private = "file")
tray_text :: proc(self: ^Core, tray_id: u32, set: TrayTextFn, text: string, limit: int) -> CoreStatus {
	if set == nil { return .Unavailable }
	if tray_id == 0 { return .InvalidHandle }
	if !valid_launch_text(text, limit) { return .InvalidArgument }
	value, err := strings.clone_to_cstring(text, self.allocator)
	if err != nil { return .Failed }
	defer delete(value, self.allocator)
	return core_status(set(tray_id, value))
}

// Independent of the legacy tray action handler. The JSON payload is
// borrowed until callback return. Keep this C handler alive across hide
// and show until detached with nil or the tray is removed.
setTrayClickHandler :: proc(self: ^Core, tray_id: u32, handler: StatusItemHandler) -> CoreStatus {
	set := self.symbols.electrobunSetTrayClickHandler
	if set == nil { return .Unavailable }
	if tray_id == 0 { return .InvalidHandle }
	return core_status(set(tray_id, handler))
}

// Returns a value independent of the borrowed callback string.
decodeTrayClick :: proc "contextless" (payload: string) -> (click: TrayClick, status: CoreStatus) {
	context = runtime.default_context()
	Field :: enum { button, modifiers }
	fields: [Field]json.Token
	if !host_record_fields(payload, &fields) { return {}, .InvalidArgument }
	button, button_ok := host_record_integer(fields[.button])
	mask, mask_ok := host_record_integer(fields[.modifiers])
	if !button_ok || button < 0 || button > 3 || !mask_ok || mask < 0 || mask > 15 {
		return {}, .InvalidArgument
	}
	return {TrayButton(button), transmute(TrayModifiers)u32(mask)}, .Ok
}

setTrayMenuTrigger :: proc(self: ^Core, tray_id: u32, trigger: TrayMenuTrigger) -> CoreStatus {
	set := self.symbols.electrobunSetTrayMenuTrigger
	if set == nil { return .Unavailable }
	if tray_id == 0 { return .InvalidHandle }
	if trigger > .Manual { return .InvalidArgument }
	return core_status(set(tray_id, u32(trigger)))
}

// GlobalPoint uses top-left logical display coordinates, including negatives.
popupTrayMenu :: proc(self: ^Core, tray_id: u32, position: TrayMenuPosition = .Tray, point: Point = {}) -> CoreStatus {
	popup := self.symbols.electrobunPopupTrayMenu
	if popup == nil { return .Unavailable }
	if tray_id == 0 { return .InvalidHandle }
	if position > .GlobalPoint { return .InvalidArgument }
	if position != .GlobalPoint { return core_status(popup(tray_id, u32(position), 0, 0)) }
	if !(abs(point.x) <= max(f64) && abs(point.y) <= max(f64)) { return .InvalidArgument }
	return core_status(popup(tray_id, u32(position), point.x, point.y))
}

// Visible icon bounds in the display API's top-left logical coordinates.
// Legacy getTrayBounds retains its platform-specific behavior.
getTrayScreenBounds :: proc(self: ^Core, tray_id: u32) -> (bounds: Rect, status: CoreStatus) {
	get := self.symbols.electrobunGetTrayBounds
	if get == nil { return {}, .Unavailable }
	if tray_id == 0 { return {}, .InvalidHandle }
	status = core_status(get(tray_id, &bounds))
	if status != .Ok { return {}, status }
	return
}

// Core selects the display by tray overlap and fits the popup to its work area.
getTrayPopupBounds :: proc(self: ^Core, tray_id: u32, width, height: f64, gap: f64 = 0) -> (bounds: Rect, status: CoreStatus) {
	get := self.symbols.electrobunGetTrayPopupBounds
	if get == nil { return {}, .Unavailable }
	if tray_id == 0 { return {}, .InvalidHandle }
	if !(width > 0 && width <= max(f64) && height > 0 && height <= max(f64) && gap >= 0 && gap <= max(f64)) {
		return {}, .InvalidArgument
	}
	status = core_status(get(tray_id, width, height, gap, &bounds))
	if status != .Ok { return {}, status }
	return
}

getTrayBounds :: proc(self: ^Core, tray_id: u32) -> (Rect, Error) {
	bounds_json := self.symbols.getTrayBounds(tray_id)
	return parse_rect_json(self.allocator, string(bounds_json))
}

removeTray :: proc(self: ^Core, tray_id: u32) -> Error {
	self.symbols.removeTray(tray_id)
	return ensure_last_call_succeeded(self)
}

setDockIconVisible :: proc(self: ^Core, visible: bool) -> Error {
	self.symbols.setDockIconVisible(visible)
	return ensure_last_call_succeeded(self)
}

isDockIconVisible :: proc(self: ^Core) -> bool {
	return self.symbols.isDockIconVisible()
}

PowerEvent :: enum u32 { StateChanged, WillSleep, DidWake }
PowerState :: struct {
	on_external_power: Maybe(bool),
	battery_present: Maybe(bool),
	charging: Maybe(bool),
	battery_percent: Maybe(u32),
	locked: Maybe(bool),
	supports_sleep_events: bool,
}

// Decode the same fields from snapshots and native change notifications.
// An unavailable preference stays nil even when its corresponding flag is clear.
decodePowerState :: proc "contextless" (available, flags, percent: u32) -> (state: PowerState) {
	if available & 1 != 0 { state.on_external_power = flags & 1 != 0 }
	if available & 2 != 0 { state.battery_present = flags & 2 != 0 }
	if available & 4 != 0 { state.charging = flags & 4 != 0 }
	if available & 8 != 0 && percent <= 100 { state.battery_percent = percent }
	if available & 16 != 0 { state.locked = flags & 16 != 0 }
	state.supports_sleep_events = available & 32 != 0
	return
}

getPowerState :: proc(self: ^Core) -> (state: PowerState, status: CoreStatus) {
	get := self.symbols.electrobunGetPowerState
	if get == nil { return {}, .Unavailable }
	available, flags, percent: u32
	status = core_status(get(&available, &flags, &percent))
	if status != .Ok { return {}, status }
	if available & 63 == 0 { return {}, .Unavailable }
	if available & 8 != 0 && percent > 100 { return {}, .Failed }
	return decodePowerState(available, flags, percent), .Ok
}

@(private = "file")
power_generation: u64

// Register from the owner thread, then getPowerState for the initial sample.
// The permanent UI callback should enqueue its payload and return promptly.
// Pass nil to detach. Never initiate blocking shutdown inside the callback.
setPowerEventHandler :: proc(self: ^Core, handler: PowerEventHandler) -> CoreStatus {
	set := self.symbols.electrobunSetPowerEventHandler
	if set == nil { return .Unavailable }
	before := power_generation
	status := core_status(set(handler))
	if status == .Ok && before == power_generation {
		power_generation += 1
		self.power_registration = handler != nil ? power_generation : 0
	}
	return status
}

SleepInhibitorKind :: enum u32 { IdleSystem = 1, IdleSystemAndDisplay = 2 }
SleepInhibitor :: distinct u64

@(private = "file")
has_sleep_inhibitors :: proc(self: ^Core) -> bool {
	s := &self.symbols
	return s.electrobunAcquireSleepInhibitor != nil && s.electrobunReleaseSleepInhibitor != nil &&
	       s.electrobunReleaseAllSleepInhibitors != nil
}

// Serialize on one application owner. Prevent idle sleep only. Explicit user
// sleep and lock remain available. Defer releaseSleepInhibitor on success.
acquireSleepInhibitor :: proc(self: ^Core, kind: SleepInhibitorKind, reason: string) -> (token: SleepInhibitor, status: CoreStatus) {
	if !has_sleep_inhibitors(self) { return 0, .Unavailable }
	if (kind != .IdleSystem && kind != .IdleSystemAndDisplay) || reason == "" || !valid_launch_text(reason, 255) {
		return 0, .InvalidArgument
	}
	text: [256]u8
	copy(text[:], reason)
	raw: u64
	status = core_status(self.symbols.electrobunAcquireSleepInhibitor(u32(kind), cstring(&text[0]), &raw))
	if status != .Ok { return 0, status }
	if raw == 0 { return 0, .Failed }
	self.sleep_inhibitor_owner = true
	return SleepInhibitor(raw), .Ok
}

// Release consumes the token even when the platform reports an error.
releaseSleepInhibitor :: proc(self: ^Core, token: SleepInhibitor) -> CoreStatus {
	if !has_sleep_inhibitors(self) { return .Unavailable }
	if token == 0 { return .InvalidHandle }
	return core_status(self.symbols.electrobunReleaseSleepInhibitor(u64(token)))
}

SystemColorScheme :: enum { Light, Dark }

// System preferences are independent of application theme overrides. Each
// unavailable field stays nil, including unsupported accessibility settings.
SystemAppearance :: struct {
	color_scheme: Maybe(SystemColorScheme),
	accent_rgba: Maybe(u32), // Straight-alpha sRGB, 0xRRGGBBAA.
	high_contrast: Maybe(bool),
	reduced_motion: Maybe(bool),
}

// Also usable directly from the C handler. No allocator or thread context.
decodeSystemAppearance :: proc "contextless" (available, flags, accent_rgba: u32) -> (appearance: SystemAppearance) {
	if available & 1 != 0 {
		appearance.color_scheme = SystemColorScheme.Dark if flags & 1 != 0 else SystemColorScheme.Light
	}
	if available & 2 != 0 { appearance.accent_rgba = accent_rgba }
	if available & 4 != 0 { appearance.high_contrast = flags & 4 != 0 }
	if available & 8 != 0 { appearance.reduced_motion = flags & 8 != 0 }
	return
}

getSystemAppearance :: proc(self: ^Core) -> (appearance: SystemAppearance, status: CoreStatus) {
	get := self.symbols.electrobunGetSystemAppearance
	if get == nil { return {}, .Unavailable }
	available, flags, accent: u32
	status = core_status(get(&available, &flags, &accent))
	if status != .Ok { return {}, status }
	if available & 15 == 0 { return {}, .Unavailable }
	return decodeSystemAppearance(available, flags, accent), .Ok
}

@(private = "file")
appearance_generation: u64

// Register on the owner thread, then call getSystemAppearance for the
// initial snapshot. Only subsequent changes reach this process-wide C
// callback. Enqueue the payload on the native UI thread and return promptly.
// Keep the callback alive until detaching with nil or closing the owner.
setSystemAppearanceChangeHandler :: proc(self: ^Core, handler: SystemAppearanceChangeHandler) -> CoreStatus {
	set := self.symbols.electrobunSetSystemAppearanceChangeHandler
	if set == nil { return .Unavailable }
	before := appearance_generation
	status := core_status(set(handler))
	if status == .Ok && before == appearance_generation {
		appearance_generation += 1
		self.appearance_registration = handler != nil ? appearance_generation : 0
	}
	return status
}

@(private = "file")
display_generation: u64

// Register from the UI thread, then take the first snapshot. The callback
// only signals a change. Schedule a new snapshot and keep the callback alive
// until detached (nil) and any in-flight callback returns.
setDisplayChangeHandler :: proc(self: ^Core, handler: DisplayChangeHandler) -> CoreStatus {
	set := self.symbols.electrobunSetDisplayChangeHandler
	if set == nil { return .Unavailable }
	before := display_generation
	status := core_status(set(handler))
	if status == .Ok && before == display_generation {
		display_generation += 1
		self.display_registration = handler != nil ? display_generation : 0
	}
	return status
}

@(private = "file")
DISPLAY_JSON_LIMIT :: 1024 * 1024

// A nil destination probes the current length. Each call observes a fresh
// snapshot. On success, dst[:n] contains UTF-8 JSON without a terminator.
copyDisplayJSON :: proc(self: ^Core, primary_only: bool, dst: []u8) -> (n: int, status: CoreStatus) {
	read := self.symbols.electrobunCopyDisplayJSON
	if read == nil { return 0, .Unavailable }
	if u64(len(dst)) > u64(max(u32)) { return 0, .InvalidArgument }
	size: u32
	status = core_status(read(primary_only ? 1 : 0, raw_data(dst), u32(len(dst)), &size))
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size == 0 || size > DISPLAY_JSON_LIMIT || (status == .Ok) != (size <= u32(len(dst))) {
		return 0, .Failed
	}
	return int(size), status
}

@(private = "file")
DisplaySnapshot :: struct {
	text: string,
	owned: []u8,
}

@(private = "file")
display_snapshot :: proc(self: ^Core, primary_only: bool, scratch: []u8) -> (snapshot: DisplaySnapshot, err: Error) {
	buf := scratch
	owned: []u8
	for attempt in 0..<3 {
		n, status := copyDisplayJSON(self, primary_only, buf)
		if status == .Ok { return {text = string(buf[:n]), owned = owned}, .None }
		if owned != nil { delete(owned, self.allocator) }
		if status == .Unavailable {
			// The original ABI has no release hook. Only use it with a
			// previous Core or a wrapper without freeDisplayJSON.
			get := primary_only ? self.symbols.getPrimaryDisplay : self.symbols.getAllDisplays
			if get == nil { return {}, .MissingCoreSymbol }
			text := get()
			if text == nil { return {}, .ElectrobunCoreFailure }
			return {text = string(text)}, .None
		}
		if status != .BufferTooSmall || attempt == 2 { return {}, .ElectrobunCoreFailure }
		data, alloc_err := make([]u8, n, self.allocator)
		if alloc_err != nil { return {}, .AllocationFailed }
		owned, buf = data, data
	}
	return {}, .ElectrobunCoreFailure
}

getPrimaryDisplay :: proc(self: ^Core) -> (display: Display, err: Error) {
	scratch: [4096]u8
	snapshot := display_snapshot(self, true, scratch[:]) or_return
	defer if snapshot.owned != nil { delete(snapshot.owned, self.allocator) }
	return parse_display_json(self.allocator, snapshot.text)
}

// Caller owns the returned slice. Free with delete(displays, core.allocator).
getAllDisplays :: proc(self: ^Core) -> (displays: []Display, err: Error) {
	scratch: [4096]u8
	snapshot := display_snapshot(self, false, scratch[:]) or_return
	defer if snapshot.owned != nil { delete(snapshot.owned, self.allocator) }
	return parse_displays_json(self.allocator, snapshot.text)
}

// Core consumes six doubles per display and four per Rect. OS IDs and work
// areas are deliberately absent from this transient geometry representation.
DisplayGeometry :: struct {
	bounds: Rect,
	scaleFactor: f64,
	isPrimary: f64,
}
#assert(size_of(Rect) == 4 * size_of(f64))
#assert(size_of(DisplayGeometry) == 6 * size_of(f64))

@(private = "file")
display_geometry :: proc(display: Display) -> DisplayGeometry {
	return {display.bounds, display.scaleFactor, display.isPrimary ? 1 : 0}
}

// Index into this exact snapshot, chosen by overlap or nearest edge.
bestDisplay :: proc(self: ^Core, displays: []Display, logical: Rect) -> (index: int, status: CoreStatus) {
	best := self.symbols.electrobunBestDisplay
	if best == nil { return 0, .Unavailable }
	if u64(len(displays)) > u64(max(u32)) { return 0, .InvalidArgument }
	local: [8]DisplayGeometry
	records := local[:]
	if len(displays) > len(records) {
		data, alloc_err := make([]DisplayGeometry, len(displays), self.allocator)
		if alloc_err != nil { return 0, .Failed }
		records = data
	}
	defer if len(displays) > len(local) { delete(records, self.allocator) }
	for display, i in displays { records[i] = display_geometry(display) }
	result: u32
	rect := logical
	status = core_status(best(raw_data(records), u32(len(displays)), &rect, &result))
	if status != .Ok { return 0, status }
	if result >= u32(len(displays)) { return 0, .Failed }
	return int(result), .Ok
}

// Opt-in placement in global logical units. WindowState borrows the stable
// application label. Persist encoded bytes yourself, never a native handle.
// Restore before showing the window, then maximize if requested. Fall back
// to normal application defaults if decoding or display selection fails.
WindowState :: struct {
	label: string,
	normalBounds: Rect,
	maximized: bool,
}
WindowMode :: enum { Normal, Maximized, Minimized, Fullscreen }
WindowPlacement :: struct {
	frame: Rect,
	maximized: bool,
}

@(private = "file")
valid_placement_rect :: proc(r: Rect) -> bool {
	return r.width >= 1 && r.height >= 1 &&
	       abs(r.x + r.width) <= max(f64) && abs(r.y + r.height) <= max(f64)
}

initWindowState :: proc(label: string, normal: Rect) -> (state: WindowState, status: CoreStatus) {
	if len(label) == 0 || !valid_launch_text(label, 256) || !valid_placement_rect(normal) {
		return {}, .InvalidArgument
	}
	return {label, normal, false}, .Ok
}

// Feed actual mode with each frame. Never replace normal bounds with a
// maximized frame or erase the last maximize flag while minimized/fullscreen.
observeWindowState :: proc(state: ^WindowState, mode: WindowMode, frame: Rect) -> CoreStatus {
	switch mode {
	case .Normal:
		if !valid_placement_rect(frame) { return .InvalidArgument }
		state.normalBounds = frame
		state.maximized = false
	case .Maximized: state.maximized = true
	case .Minimized, .Fullscreen:
	}
	return .Ok
}

// Caller owns the returned bytes. Release with delete(data, allocator).
encodeWindowState :: proc(state: WindowState, allocator := context.allocator) -> (data: []u8, status: CoreStatus) {
	_, valid := initWindowState(state.label, state.normalBounds)
	if valid != .Ok { return nil, valid }
	Record :: struct {
		schemaVersion: u32,
		label: string,
		normalBounds: Rect,
		maximized: bool,
	}
	record := Record{1, state.label, state.normalBounds, state.maximized}
	encoded, err := json.marshal(record, {spec = .JSON}, allocator)
	if err != nil { return nil, .Failed }
	return encoded, .Ok
}

decodeWindowState :: proc(label: string, data: []u8, allocator := context.allocator) -> (state: WindowState, status: CoreStatus) {
	if !valid_launch_text(string(data), 4096) { return {}, .InvalidArgument }
	// Bound recursion before parsing unknown fields and reject trailing data.
	tokens := json.make_tokenizer(string(data), .JSON)
	depth := 0
	for {
		token, err := json.get_token(&tokens)
		if err != .None { return {}, .InvalidArgument }
		if depth == 0 && token.kind != .Open_Brace { return {}, .InvalidArgument }
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		if depth < 0 || depth > 64 { return {}, .InvalidArgument }
		if depth == 0 {
			end, end_err := json.get_token(&tokens)
			if end_err != .EOF || end.kind != .EOF { return {}, .InvalidArgument }
			break
		}
	}
	// Also free partially parsed fields on errors. No decoded pointer escapes.
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage, allocator, allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&storage)
	value, err := json.parse(data, .JSON, true, mem.dynamic_arena_allocator(&storage))
	if err != .None { return {}, .InvalidArgument }
	obj, ok := value.(json.Object)
	if !ok { return {}, .InvalidArgument }
	version, version_ok := obj["schemaVersion"].(json.Integer)
	saved, label_ok := object_string(obj, "label")
	maximized, mode_ok := obj["maximized"].(json.Boolean)
	normal, rect_ok := rect_from_value(obj["normalBounds"])
	if !version_ok || version != 1 || !label_ok || saved != label || !mode_ok || !rect_ok {
		return {}, .InvalidArgument
	}
	state, status = initWindowState(label, normal)
	if status == .Ok { state.maximized = maximized }
	return
}

fitWindowState :: proc(state: WindowState, area: Rect) -> (placement: WindowPlacement, status: CoreStatus) {
	r := state.normalBounds
	if !valid_placement_rect(r) || !valid_placement_rect(area) { return {}, .InvalidArgument }
	r.width = min(r.width, area.width)
	r.height = min(r.height, area.height)
	r.x = clamp(r.x, area.x, area.x + (area.width - r.width))
	r.y = clamp(r.y, area.y, area.y + (area.height - r.height))
	return {r, state.maximized}, .Ok
}

restoreWindowState :: proc(self: ^Core, state: WindowState, displays: []Display) -> (placement: WindowPlacement, status: CoreStatus) {
	if !valid_placement_rect(state.normalBounds) { return {}, .InvalidArgument }
	index, selected := bestDisplay(self, displays, state.normalBounds)
	if selected != .Ok { return {}, selected }
	return fitWindowState(state, displays[index].workArea)
}

// Global logical units to backing pixels relative to the display's origin.
logicalToPhysical :: proc(self: ^Core, display: Display, logical: Rect) -> (pixels: Rect, status: CoreStatus) {
	convert := self.symbols.electrobunLogicalToPhysical
	if convert == nil { return {}, .Unavailable }
	record, rect := display_geometry(display), logical
	status = core_status(convert(&record, &rect, &pixels))
	if status != .Ok { return {}, status }
	return pixels, .Ok
}

physicalToLogical :: proc(self: ^Core, display: Display, pixels: Rect) -> (logical: Rect, status: CoreStatus) {
	convert := self.symbols.electrobunPhysicalToLogical
	if convert == nil { return {}, .Unavailable }
	record, rect := display_geometry(display), pixels
	status = core_status(convert(&record, &rect, &logical))
	if status != .Ok { return {}, status }
	return logical, .Ok
}

getCursorScreenPoint :: proc(self: ^Core) -> (point: Point, err: Error) {
	json_text := self.symbols.getCursorScreenPoint()
	if json_text == nil {
		return {}, .ElectrobunCoreFailure
	}
	return parse_point_json(self.allocator, string(json_text))
}

// Captures a logical desktop rectangle as tightly packed, row-major RGBA
// pixels. Fractional origins are aligned down to the logical pixel grid.
// The returned slice uses core.allocator; the caller owns it and must call
// delete(pixels, core.allocator).
captureScreenRegion :: proc(self: ^Core, rectangle: Rect) -> (pixels: []u8, err: Error) {
	layout := screen_capture_layout(rectangle) or_return
	result, allocator_err := make([]u8, layout.byte_len, self.allocator)
	if allocator_err != nil {
		return nil, .AllocationFailed
	}

	if !self.symbols.captureScreenRegion(
		layout.x,
		layout.y,
		layout.width,
		layout.height,
		raw_data(result),
		layout.byte_len_u64,
	) {
		delete(result, self.allocator)
		return nil, .ElectrobunCoreFailure
	}
	return result, .None
}

moveToTrash :: proc(self: ^Core, path: string) -> bool {
	path_z := dupe_cstring(self, path)
	defer delete(path_z, self.allocator)
	return self.symbols.moveToTrash(path_z)
}

showItemInFolder :: proc(self: ^Core, path: string) -> Error {
	path_z := dupe_cstring(self, path)
	defer delete(path_z, self.allocator)
	self.symbols.showItemInFolder(path_z)
	return ensure_last_call_succeeded(self)
}

openExternal :: proc(self: ^Core, url: string) -> bool {
	url_z := dupe_cstring(self, url)
	defer delete(url_z, self.allocator)
	return self.symbols.openExternal(url_z)
}

openPath :: proc(self: ^Core, path: string) -> bool {
	path_z := dupe_cstring(self, path)
	defer delete(path_z, self.allocator)
	return self.symbols.openPath(path_z)
}

FILE_PATH_LIMIT :: 131072

@(private = "file")
valid_file_path :: proc(path: string) -> bool {
	return valid_launch_text(path, FILE_PATH_LIMIT) && filepath.is_abs(path)
}

@(private = "file")
file_path_result :: proc(status: CoreStatus, dst: []u8, size: u32) -> (int, CoreStatus) {
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size == 0 || size > FILE_PATH_LIMIT || (status == .Ok) != (int(size) <= len(dst)) {
		return 0, .Failed
	}
	if status == .Ok {
		path := string(dst[:size])
		if !valid_file_path(path) { return 0, .Failed }
	}
	return int(size), status
}

// CopyOrLink is an input mask only. A successful transfer reports Copy or Link.
FileDragAction :: enum u32 {
	None = 0,
	Copy = 1,
	Link = 2,
	CopyOrLink = 3,
}

FileDrop :: struct {
	position: Point, // Logical units from the view's top left.
	action: FileDragAction,
}

DragFilesHandle :: struct {
	view_id: u32,
	token: u64,
}

@(private = "file")
valid_file_action :: proc(action: u32) -> bool {
	return action == u32(FileDragAction.Copy) || action == u32(FileDragAction.Link)
}

// Use live WGPU view IDs, never window IDs. Explicit registration replaces
// GPU UI's drop handling. Pass .None and nil to detach. Replacing, detaching
// or destroying the view invalidates its unread drops and guest grants.
// Both wake callbacks must be permanent thread-safe dispatchers. Enqueue
// only, then revalidate on the owner thread. Wakes can run inline, arrive
// late, or be skipped at teardown. Never hold UI locks across either start.
setFileDrop :: proc(self: ^Core, view_id: u32, actions: FileDragAction, wake: FileDropWakeHandler = nil) -> CoreStatus {
	set := self.symbols.electrobunSetFileDrop
	if set == nil || (actions != .None && self.symbols.electrobunReadFileDrop == nil) { return .Unavailable }
	if view_id == 0 { return .InvalidHandle }
	if actions > .CopyOrLink || (actions == .None && wake != nil) { return .InvalidArgument }
	return core_status(set(view_id, u32(actions), wake))
}

// One reader per view. Drain until WouldBlock. On Ok, dst[:n] holds one
// consumed UTF-8 path. A nil or undersized buffer probes the required length
// without consuming the drop. Keep guest access local to this registration.
readFileDrop :: proc(self: ^Core, view_id: u32, dst: []u8) -> (n: int, drop: FileDrop, status: CoreStatus) {
	read := self.symbols.electrobunReadFileDrop
	if read == nil { return 0, {}, .Unavailable }
	if view_id == 0 { return 0, {}, .InvalidHandle }
	size, action: u32
	p: Point
	capacity := min(len(dst), FILE_PATH_LIMIT)
	code := read(view_id, raw_data(dst), u32(capacity), &size, &p.x, &p.y, &action)
	n, status = file_path_result(core_status(code), dst, size)
	if status != .Ok { return n, {}, status }
	if !valid_file_action(action) || !(abs(p.x) <= max(f64) && abs(p.y) <= max(f64)) {
		return 0, {}, .Failed
	}
	return n, {p, FileDragAction(action)}, .Ok
}

@(private = "file")
PackedFilePaths :: struct {
	local: [1024]u8,
	owned: []u8,
	ptrs: [64]cstring,
}

@(private = "file")
pack_file_paths :: proc(self: ^Core, paths: []string, packed: ^PackedFilePaths) -> CoreStatus {
	if len(paths) == 0 || len(paths) > len(packed.ptrs) { return .InvalidArgument }
	total := 0
	for path in paths {
		if !valid_file_path(path) { return .InvalidArgument }
		total += len(path)
		if total > 1024 * 1024 { return .InvalidArgument }
	}

	// Pack all NUL-terminated paths into one allocation, avoiding a separate
	// heap allocation per path and keeping small transfers entirely on stack.
	storage := packed.local[:]
	required := total + len(paths)
	if required > len(packed.local) {
		owned, err := make([]u8, required, self.allocator)
		if err != nil { return .Failed }
		packed.owned = owned
		storage = owned
	}
	offset := 0
	for path, i in paths {
		packed.ptrs[i] = cstring(&storage[offset])
		offset += copy(storage[offset:], path)
		storage[offset] = 0
		offset += 1
	}
	return .Ok
}

// Call during an active primary pointer gesture on the source WGPU view.
// Authorize guest-supplied paths independently. Core only borrows paths
// during start. The wake may precede the return of this function.
dragFiles :: proc(self: ^Core, view_id: u32, paths: []string, actions: FileDragAction = .Copy, wake: DragFilesWakeHandler = nil) -> (handle: DragFilesHandle, status: CoreStatus) {
	s := &self.symbols
	if s.electrobunDragFiles == nil || s.electrobunReadDragFiles == nil || s.electrobunReleaseDragFiles == nil {
		return {}, .Unavailable
	}
	if view_id == 0 { return {}, .InvalidHandle }
	if actions == .None || actions > .CopyOrLink {
		return {}, .InvalidArgument
	}
	packed: PackedFilePaths
	status = pack_file_paths(self, paths, &packed)
	if status != .Ok { return {}, status }
	defer if packed.owned != nil { delete(packed.owned, self.allocator) }
	token: u64
	status = core_status(s.electrobunDragFiles(view_id, raw_data(packed.ptrs[:]), u32(len(paths)), u32(actions), wake, &token))
	if status != .Ok { return {}, status }
	if token == 0 { return {}, .Failed }
	return {view_id, token}, .Ok
}

// Nonblocking and repeatable. WouldBlock means pending. Only Ok returns
// an accepted action. Release after every terminal outcome.
readDragFiles :: proc(self: ^Core, handle: DragFilesHandle) -> (accepted: FileDragAction, status: CoreStatus) {
	read := self.symbols.electrobunReadDragFiles
	if read == nil { return .None, .Unavailable }
	if handle.view_id == 0 || handle.token == 0 { return .None, .InvalidHandle }
	action: u32
	status = core_status(read(handle.view_id, handle.token, &action))
	if status != .Ok { return .None, status }
	if !valid_file_action(action) { return .None, .Failed }
	return FileDragAction(action), .Ok
}

// Early release abandons observation. The system drag may still complete.
releaseDragFiles :: proc(self: ^Core, handle: DragFilesHandle) -> CoreStatus {
	release := self.symbols.electrobunReleaseDragFiles
	if release == nil { return .Unavailable }
	if handle.view_id == 0 || handle.token == 0 { return .InvalidHandle }
	return core_status(release(handle.view_id, handle.token))
}

WEBVIEW_DOWNLOAD_LIMIT :: 256 * 1024
WebviewDownloadPhase :: enum u32 {
	Requested, Started, Progress, Completed, Cancelled, Failed, Paused,
}
WebviewDownloadAction :: enum u32 { Accept = 1, Cancel = 2, Pause = 3, Resume = 4 }
WebviewDownload :: struct {
	webview_id, download_id: u32,
	phase: WebviewDownloadPhase,
	can_pause, can_resume: bool,
	received_bytes: i64,
	total_bytes: i64, // -1 means unknown.
	url, filename, destination_path, error_message: string,
}

// Trusted host only. Install once before navigating. Keep the callback alive
// until the view is removed. A synchronous wake only schedules a drain.
// Do not use legacy downloads as a fallback for a guarded view.
configureWebviewDownloads :: proc(self: ^Core, webview_id: u32, wake: WebviewDownloadWakeHandler) -> CoreStatus {
	s := &self.symbols
	if s.electrobunConfigureWebviewDownloads == nil || s.electrobunReadWebviewDownload == nil ||
	   s.electrobunControlWebviewDownload == nil { return .Unavailable }
	if webview_id == 0 { return .InvalidHandle }
	if wake == nil { return .InvalidArgument }
	return core_status(s.electrobunConfigureWebviewDownloads(webview_id, wake))
}

// Drain one view until WouldBlock. Progress may coalesce. On BufferTooSmall
// n is the required capacity. On Ok strings borrow dst until its next use.
// Treat filename and URL as untrusted hints. Choose the destination in the
// host, then accept or cancel promptly. Pending requests expire after 30s.
readWebviewDownload :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (event: WebviewDownload, n: int, status: CoreStatus) {
	n, status = read_webview_record(self.symbols.electrobunReadWebviewDownload, webview_id, dst, WEBVIEW_DOWNLOAD_LIMIT)
	if status != .Ok { return {}, n, status }
	Field :: enum {
		webviewId, downloadId, phase, canPause, canResume, receivedBytes,
		totalBytes, url, filename, destinationPath, errorMessage,
	}
	fields: [Field]json.Token
	if !host_record_fields(string(dst[:n]), &fields) { return {}, 0, .Failed }
	for token, field in fields {
		switch field {
		case .webviewId, .downloadId:
			id, valid := host_record_integer(token)
			if !valid || id < 1 || id > i128(max(u32)) { return {}, 0, .Failed }
			if field == .webviewId { event.webview_id = u32(id) } else { event.download_id = u32(id) }
		case .receivedBytes, .totalBytes:
			size, valid := host_record_integer(token)
			if !valid || size < -1 || size > i128(max(i64)) { return {}, 0, .Failed }
			if field == .receivedBytes { event.received_bytes = i64(size) } else { event.total_bytes = i64(size) }
		case .canPause, .canResume:
			if token.kind != .True && token.kind != .False { return {}, 0, .Failed }
			if field == .canPause { event.can_pause = token.kind == .True } else { event.can_resume = token.kind == .True }
		case .phase:
			switch token.text {
			case `"requested"`: event.phase = .Requested
			case `"started"`: event.phase = .Started
			case `"progress"`: event.phase = .Progress
			case `"completed"`: event.phase = .Completed
			case `"cancelled"`: event.phase = .Cancelled
			case `"failed"`: event.phase = .Failed
			case `"paused"`: event.phase = .Paused
			case: return {}, 0, .Failed
			}
		case .url, .filename, .destinationPath, .errorMessage:
			value, valid := webview_string(dst[:n], token, self.allocator)
			if !valid { return {}, 0, .Failed }
			#partial switch field {
			case .url: event.url = value
			case .filename: event.filename = value
			case .destinationPath: event.destination_path = value
			case .errorMessage: event.error_message = value
			}
		}
	}
	if event.webview_id != webview_id || event.received_bytes < 0 { return {}, 0, .Failed }
	if (event.phase == .Started || event.phase == .Completed) && !valid_file_path(event.destination_path) {
		return {}, 0, .Failed
	}
	return
}

// Accept requires an absolute host path. All other actions omit it. Only
// request pause/resume when supported by the most recent event.
controlWebviewDownload :: proc(
	self: ^Core, webview_id, download_id: u32, action: WebviewDownloadAction, destination := "",
) -> CoreStatus {
	control := self.symbols.electrobunControlWebviewDownload
	if control == nil { return .Unavailable }
	if webview_id == 0 || download_id == 0 { return .InvalidHandle }
	if action == .Accept {
		if len(destination) > 16 * 1024 || !valid_file_path(destination) { return .InvalidArgument }
		path, err := strings.clone_to_cstring(destination, self.allocator)
		if err != nil { return .Failed }
		defer delete(path, self.allocator)
		return core_status(control(webview_id, download_id, u32(action), path))
	}
	if action < .Cancel || action > .Resume || destination != "" { return .InvalidArgument }
	return core_status(control(webview_id, download_id, u32(action), nil))
}

WebviewOutputKind :: enum u32 { PrintDialog = 1, PDF = 2, PNG = 4 }
WebviewOutputCapabilities :: struct {
	print_dialog, pdf, png: bool,
	print_settings, pdf_settings: bool,
	print_dialog_launch_only: bool, // Ok confirms UI launch only. Cancellation cannot dismiss it.
}
WebviewOutputHandle :: struct {
	webview_id: u32,
	token: u64,
}

// Page dimensions and margins are in points (72 per inch). Swap width and
// height for landscape. Omit settings entirely for the renderer's defaults.
WebviewPageSettings :: struct {
	width: f64,
	height: f64,
	margin_top: f64 `json:"marginTop"`,
	margin_right: f64 `json:"marginRight"`,
	margin_bottom: f64 `json:"marginBottom"`,
	margin_left: f64 `json:"marginLeft"`,
}

webviewOutputCapabilities :: proc(self: ^Core, webview_id: u32) -> (caps: WebviewOutputCapabilities, status: CoreStatus) {
	query := self.symbols.electrobunWebviewOutputCapabilities
	if query == nil { return {}, .Unavailable }
	if webview_id == 0 { return {}, .InvalidHandle }
	flags: u32
	status = core_status(query(webview_id, &flags))
	if status != .Ok { return {}, status }
	return {
		print_dialog = flags & 1 != 0, pdf = flags & 2 != 0, png = flags & 4 != 0,
		print_settings = flags & 8 != 0, pdf_settings = flags & 16 != 0,
		print_dialog_launch_only = flags & 32 != 0,
	}, .Ok
}

@(private = "file")
valid_page_axis :: proc(length, first, last: f64) -> bool {
	return length >= 36 && length <= 14400 && first >= 0 && last >= 0 && first + last <= length - 1
}

// Trusted host only. PrintDialog always opens a dialog and takes no path.
// PDF and PNG require an absolute new file in an existing directory. PNG
// captures the visible viewport. Only one live operation per view.
// The permanent wake can run before start returns. Only schedule a drain
// there. Read immediately after start and again on wakes until terminal.
startWebviewOutput :: proc(
	self: ^Core, webview_id: u32, kind: WebviewOutputKind, path := "",
	settings: Maybe(WebviewPageSettings) = nil, wake: WebviewOutputWakeHandler = nil,
) -> (handle: WebviewOutputHandle, status: CoreStatus) {
	if self.symbols.electrobunStartWebviewOutput == nil || !can_finish_webview_output(self) {
		return {}, .Unavailable
	}
	return begin_webview_output(self, webview_id, 0, kind, path, settings, wake)
}

@(private = "file")
can_finish_webview_output :: proc(self: ^Core) -> bool {
	s := &self.symbols
	return s.electrobunReadWebviewOutput != nil && s.electrobunCancelWebviewOutput != nil &&
	       s.electrobunReleaseWebviewOutput != nil
}

@(private = "file")
can_guard_webview_output :: proc(self: ^Core) -> bool {
	s := &self.symbols
	return s.electrobunGetWebviewOutputDocument != nil && s.electrobunStartWebviewOutputForDocument != nil &&
	       can_finish_webview_output(self)
}

// Capture the committed document before Save As or another async prompt.
// The opaque ticket needs no release. WouldBlock means the view is unstable.
getWebviewOutputDocument :: proc(self: ^Core, webview_id: u32) -> (document: u64, status: CoreStatus) {
	if !can_guard_webview_output(self) { return 0, .Unavailable }
	if webview_id == 0 { return 0, .InvalidHandle }
	status = core_status(self.symbols.electrobunGetWebviewOutputDocument(webview_id, &document))
	if status != .Ok { return 0, status }
	if document == 0 { return 0, .Failed }
	return document, .Ok
}

// Same lifetime as startWebviewOutput. Navigation, even a same-URL reload,
// invalidates the ticket. Never retry a cancelled operation without a ticket.
startWebviewOutputForDocument :: proc(
	self: ^Core, webview_id: u32, document: u64, kind: WebviewOutputKind, path := "",
	settings: Maybe(WebviewPageSettings) = nil, wake: WebviewOutputWakeHandler = nil,
) -> (handle: WebviewOutputHandle, status: CoreStatus) {
	if document == 0 { return {}, .InvalidArgument }
	if !can_guard_webview_output(self) { return {}, .Unavailable }
	return begin_webview_output(self, webview_id, document, kind, path, settings, wake)
}

@(private = "file")
begin_webview_output :: proc(
	self: ^Core, webview_id: u32, document: u64, kind: WebviewOutputKind, path: string,
	settings: Maybe(WebviewPageSettings), wake: WebviewOutputWakeHandler,
) -> (handle: WebviewOutputHandle, status: CoreStatus) {
	s := &self.symbols
	if webview_id == 0 { return {}, .InvalidHandle }
	if kind == .PrintDialog {
		if path != "" { return {}, .InvalidArgument }
	} else {
		if kind != .PDF && kind != .PNG { return {}, .InvalidArgument }
		suffix := ".pdf" if kind == .PDF else ".png"
		if !valid_file_path(path) || len(path) < 4 || !strings.equal_fold(path[len(path)-4:], suffix) {
			return {}, .InvalidArgument
		}
	}

	page: [512]u8
	options: cstring
	if p, custom := settings.?; custom {
		if kind == .PNG || !valid_page_axis(p.width, p.margin_left, p.margin_right) ||
		   !valid_page_axis(p.height, p.margin_top, p.margin_bottom) {
			return {}, .InvalidArgument
		}
		builder := strings.builder_from_bytes(page[:len(page)-1])
		if marshal_wire_json(&builder, p) != nil { return {}, .Failed }
		options = cstring(&page[0])
	}
	destination: cstring
	if kind != .PrintDialog {
		value, err := strings.clone_to_cstring(path, self.allocator)
		if err != nil { return {}, .Failed }
		destination = value
	}
	defer if destination != nil { delete(destination, self.allocator) }
	token: u64
	if document != 0 {
		status = core_status(s.electrobunStartWebviewOutputForDocument(webview_id, document, u32(kind), destination, options, wake, &token))
	} else {
		status = core_status(s.electrobunStartWebviewOutput(webview_id, u32(kind), destination, options, wake, &token))
	}
	if status != .Ok { return {}, status }
	if token == 0 { return {}, .Failed }
	return {webview_id, token}, .Ok
}

@(private = "file")
webview_output_command :: proc(command: WebviewOutputCommandFn, handle: WebviewOutputHandle) -> CoreStatus {
	if command == nil { return .Unavailable }
	if handle.webview_id == 0 || handle.token == 0 { return .InvalidHandle }
	return core_status(command(handle.webview_id, handle.token))
}

// Repeatable. WouldBlock indicates pending.
readWebviewOutput :: proc(self: ^Core, handle: WebviewOutputHandle) -> CoreStatus {
	return webview_output_command(self.symbols.electrobunReadWebviewOutput, handle)
}

// Best effort. Cancellation cannot retract completed output or submitted print.
cancelWebviewOutput :: proc(self: ^Core, handle: WebviewOutputHandle) -> CoreStatus {
	return webview_output_command(self.symbols.electrobunCancelWebviewOutput, handle)
}

// Release every terminal result and keep the wake alive until then.
releaseWebviewOutput :: proc(self: ^Core, handle: WebviewOutputHandle) -> CoreStatus {
	return webview_output_command(self.symbols.electrobunReleaseWebviewOutput, handle)
}

SaveAsOptions :: struct {
	folder: string, // Absolute starting folder or empty for the platform default.
	filename: string,
	extensions: []string, // Hints such as {"txt", "tar.gz"}, without leading dots.
}

SaveAsHandle :: struct {
	window_id: u32,
	token: u64,
}

SAVE_AS_PATH_LIMIT :: FILE_PATH_LIMIT

hasSaveAsBindings :: proc(self: ^Core) -> bool {
	s := &self.symbols
	return s.electrobunSaveAs != nil && s.electrobunReadSaveAs != nil &&
	       s.electrobunCancelSaveAs != nil && s.electrobunReleaseSaveAs != nil
}

// Start a window-owned native panel without waiting for user input. Only one
// panel per window, including unread results. An optional permanent C wake
// callback may run on any thread, even before saveAs returns. Only enqueue
// the token there, then read on the app thread. Without a callback, check
// readiness from existing events. A destroyed window may never signal.
saveAs :: proc(self: ^Core, window_id: u32, options: SaveAsOptions = {}, wake: SaveAsWakeHandler = nil) -> (handle: SaveAsHandle, status: CoreStatus) {
	if !hasSaveAsBindings(self) { return {}, .Unavailable }
	if window_id == 0 { return {}, .InvalidHandle }
	if !valid_launch_text(options.folder, SAVE_AS_PATH_LIMIT) ||
	   (len(options.folder) != 0 && !filepath.is_abs(options.folder)) ||
	   !valid_launch_text(options.filename, 255) || options.filename == "." || options.filename == ".." ||
	   len(options.extensions) > 32 {
		return {}, .InvalidArgument
	}
	for c in options.filename {
		if c < 32 || c == 127 || c == '/' || c == '\\' || c == ':' { return {}, .InvalidArgument }
	}

	// At most 32 x (63 bytes plus separator), including the final NUL.
	hints: [2048]u8
	used := 0
	for ext, i in options.extensions {
		if len(ext) == 0 || len(ext) > 63 { return {}, .InvalidArgument }
		if i != 0 { hints[used] = ','; used += 1 }
		dot := true
		for c in ext {
			switch c {
			case 'a'..='z', 'A'..='Z', '0'..='9', '+', '-', '_': dot = false
			case '.':
				if dot { return {}, .InvalidArgument }
				dot = true
			case: return {}, .InvalidArgument
			}
		}
		if dot { return {}, .InvalidArgument }
		used += copy(hints[used:], ext)
	}

	folder, alloc_err := strings.clone_to_cstring(options.folder, self.allocator)
	if alloc_err != nil { return {}, .Failed }
	defer delete(folder, self.allocator)
	name: [256]u8
	copy(name[:], options.filename)
	token: u64
	status = core_status(self.symbols.electrobunSaveAs(window_id, folder, cstring(&name[0]), cstring(&hints[0]), wake, &token))
	if status != .Ok { return {}, status }
	if token == 0 { return {}, .Failed }
	return {window_id, token}, .Ok
}

// Nonblocking and repeatable. Pass nil to query length. BufferTooSmall
// returns the required capacity. Only Ok grants a UTF-8 path in dst[:n]
// without a terminator. WouldBlock means pending. Cancelled is terminal.
readSaveAs :: proc(self: ^Core, handle: SaveAsHandle, dst: []u8) -> (n: int, status: CoreStatus) {
	read := self.symbols.electrobunReadSaveAs
	if read == nil { return 0, .Unavailable }
	if handle.window_id == 0 || handle.token == 0 { return 0, .InvalidHandle }
	size: u32
	capacity := min(len(dst), SAVE_AS_PATH_LIMIT)
	status = core_status(read(handle.window_id, handle.token, raw_data(dst), u32(capacity), &size))
	return file_path_result(status, dst, size)
}

// Cancellation is idempotent. A previously selected result wins the race.
cancelSaveAs :: proc(self: ^Core, handle: SaveAsHandle) -> CoreStatus {
	cancel := self.symbols.electrobunCancelSaveAs
	if cancel == nil { return .Unavailable }
	if handle.window_id == 0 || handle.token == 0 { return .InvalidHandle }
	return core_status(cancel(handle.window_id, handle.token))
}

// Release terminal results before coreClose. To abandon, cancel then release.
// Pending requests return WouldBlock. Window destruction invalidates handles.
releaseSaveAs :: proc(self: ^Core, handle: SaveAsHandle) -> CoreStatus {
	release := self.symbols.electrobunReleaseSaveAs
	if release == nil { return .Unavailable }
	if handle.window_id == 0 || handle.token == 0 { return .InvalidHandle }
	return core_status(release(handle.window_id, handle.token))
}

// Returns the raw JSON array payload used by the native C ABI.
// The returned string is allocated with core.allocator; free with delete().
openFileDialog :: proc(self: ^Core, options: OpenFileDialogOptions) -> string {
	starting_folder_z := dupe_cstring(self, options.starting_folder)
	defer delete(starting_folder_z, self.allocator)
	allowed_file_types_z := dupe_cstring(self, options.allowed_file_types)
	defer delete(allowed_file_types_z, self.allocator)

	result := self.symbols.openFileDialog(
		starting_folder_z,
		allowed_file_types_z,
		c.int(1) if options.can_choose_files else c.int(0),
		c.int(1) if options.can_choose_directory else c.int(0),
		c.int(1) if options.allows_multiple_selection else c.int(0),
	)
	if result == nil {
		return clone_string("", self.allocator)
	}
	return clone_string(string(result), self.allocator)
}

openFileDialogPaths :: proc(self: ^Core, options: OpenFileDialogOptions) -> (paths: []string, err: Error) {
	payload := openFileDialog(self, options)
	defer delete(payload, self.allocator)
	if len(payload) == 0 {
		return make([]string, 0, self.allocator), .None
	}
	return parse_dialog_paths_json(self.allocator, payload)
}

freeDialogPaths :: proc(self: ^Core, paths: []string) {
	for path in paths {
		delete(path, self.allocator)
	}
	delete(paths, self.allocator)
}

showMessageBox :: proc(self: ^Core, options: MessageBoxOptions) -> (response: c.int, err: Error) {
	box_type_z := dupe_cstring(self, options.box_type)
	defer delete(box_type_z, self.allocator)
	title_z := dupe_cstring(self, options.title)
	defer delete(title_z, self.allocator)
	message_z := dupe_cstring(self, options.message)
	defer delete(message_z, self.allocator)
	detail_z := dupe_cstring(self, options.detail)
	defer delete(detail_z, self.allocator)
	buttons_joined := strings.join(options.buttons, ",", self.allocator)
	defer delete(buttons_joined, self.allocator)
	buttons_z := dupe_cstring(self, buttons_joined)
	defer delete(buttons_z, self.allocator)

	response = self.symbols.showMessageBox(
		box_type_z,
		title_z,
		message_z,
		detail_z,
		buttons_z,
		options.default_id,
		options.cancel_id,
	)
	ensure_last_call_succeeded(self) or_return
	return response, .None
}

// These flags describe the native implementation, not OS permission.
notificationCapabilities :: proc(self: ^Core) -> NotificationCapabilities {
	if self.symbols.notificationCapabilities == nil { return {} }
	flags := self.symbols.notificationCapabilities()
	return {
		click_events = flags & 1 != 0 && self.symbols.setNotificationHandler != nil,
		foreground_presentation = flags & 2 != 0 && self.symbols.showNotificationWithOptions != nil,
	}
}

// Register and close on the application thread. The process has one listener.
// Track its registration so closing a superseded Core leaves the new one alone.
@(private = "file")
notification_generation: u64

// The second parameter is borrowed JSON {id, data?, actionIdentifier} valid
// until the C callback returns. The first parameter is reserved (always zero).
// Pass nil to detach. Already executing callbacks may finish after detachment.
setNotificationHandler :: proc(self: ^Core, handler: NotificationHandler) -> Error {
	if self.symbols.setNotificationHandler == nil { return .MissingCoreSymbol }
	if !self.symbols.setNotificationHandler(handler) { return .ElectrobunCoreFailure }
	notification_generation += 1
	self.notification_registration = handler != nil ? notification_generation : 0
	return .None
}

@(private = "file")
release_notification_handler :: proc(self: ^Core) {
	if self.notification_registration != 0 && self.notification_registration == notification_generation {
		setNotificationHandler(self, nil)
	}
}

@(private = "file")
valid_notification_data :: proc(value: json.Value, remaining: ^int, depth := 0) -> bool {
	// Bound nesting before marshalling, including caller-created cycles.
	if depth > 64 || remaining^ <= 0 { return false }
	remaining^ -= 1
	switch v in value {
	case json.Array:
		for child in v {
			if !valid_notification_data(child, remaining, depth + 1) { return false }
		}
	case json.Object:
		for _, child in v {
			if !valid_notification_data(child, remaining, depth + 1) { return false }
		}
	case json.Float: return !math.is_nan(v) && !math.is_inf(v)
	case json.String: return len(v) <= 64 * 1024
	case json.Integer, json.Boolean, json.Null, nil:
	}
	return true
}

showNotificationWithOptions :: proc(self: ^Core, options: InteractiveNotificationOptions) -> Error {
	if self.symbols.showNotificationWithOptions == nil { return .MissingCoreSymbol }
	MAX_BYTES :: 64 * 1024
	remaining := int(MAX_BYTES)
	if len(options.id) < 1 || len(options.id) > 256 ||
	   len(options.title) + len(options.body) + len(options.subtitle) > MAX_BYTES ||
	   !valid_notification_data(options.data, &remaining) {
		return .InvalidNotification
	}
	// Encode directly into the wire buffer, including room for the C terminator.
	storage, alloc_err := make([]byte, MAX_BYTES + 1, self.allocator)
	if alloc_err != nil { return .AllocationFailed }
	defer delete(storage, self.allocator)
	builder := strings.builder_from_bytes(storage[:MAX_BYTES])
	if marshal_wire_json(&builder, options) != nil { return .InvalidNotification }
	storage[len(builder.buf)] = 0
	if !self.symbols.showNotificationWithOptions(cstring(raw_data(storage))) { return .ElectrobunCoreFailure }
	return .None
}

// Trusted host only. The store identity comes from the packaged application.
// These synchronous operations belong on a worker. Join it before coreClose.
// Keep service statuses separate from CoreStatus and never log native errors.
SecretStatus :: enum u32 {
	Ok = 0,
	Unavailable = 1,
	Denied = 2,
	Cancelled = 3,
	Failed = 4,
	InvalidArgument = 5,
	WouldBlock = 8,
	NotFound = 10,
	Locked = 11,
}

SECRET_VALUE_LIMIT :: 2048

@(private)
SecretFn :: proc "c" (u32, [^]u8, u32, [^]u8, u32, ^u32) -> u32

@(private)
SecretOp :: enum u32 { Get = 1, Set = 2, Delete = 3 }

// Resolve only for a store operation. No mutable lazy cache shared by workers.
@(private = "file")
secret_symbol :: proc(self: ^Core) -> SecretFn {
	if self.symbols.__handle == nil { return nil }
	address, found := dynlib.symbol_address(self.symbols.__handle, "electrobunSecret", context.allocator)
	if !found { return nil }
	return SecretFn(address)
}

@(private)
secret_call :: proc(call: SecretFn, op: SecretOp, key: string, data: []u8) -> (n: int, status: SecretStatus) {
	if call == nil { return 0, .Unavailable }
	if len(key) == 0 || !valid_launch_text(key, 256) { return 0, .InvalidArgument }
	switch op {
	case .Get:
		if len(data) != SECRET_VALUE_LIMIT { return 0, .InvalidArgument }
	case .Set:
		if len(data) == 0 || len(data) > SECRET_VALUE_LIMIT { return 0, .InvalidArgument }
	case .Delete:
		if raw_data(data) != nil || len(data) != 0 { return 0, .InvalidArgument }
	}
	if len(data) > 0 {
		k, d := uintptr(raw_data(key)), uintptr(raw_data(data))
		if k < d + uintptr(len(data)) && d < k + uintptr(len(key)) { return 0, .InvalidArgument }
	}
	used: u32
	code := call(u32(op), raw_data(key), u32(len(key)), raw_data(data), u32(len(data)), &used)
	switch code {
	case 0:
		if op == .Get {
			if used == 0 || used > SECRET_VALUE_LIMIT { return 0, .Failed }
			return int(used), .Ok
		}
		if used != 0 { return 0, .Failed }
		return 0, .Ok
	case 1, 2, 3, 4, 5, 8, 10, 11:
		return 0, SecretStatus(code)
	case: return 0, .Failed
	}
}

@(private)
secret_get :: proc(call: SecretFn, key: string, allocator: runtime.Allocator) -> ([]u8, SecretStatus) {
	scratch: [SECRET_VALUE_LIMIT]u8
	defer mem.zero_explicit(&scratch, len(scratch))
	n, status := secret_call(call, .Get, key, scratch[:])
	if status != .Ok { return nil, status }
	value, err := make([]u8, n, allocator)
	if err != nil { return nil, .Failed }
	copy(value, scratch[:n])
	return value, .Ok
}

// Worker only. The returned binary bytes are owned by the caller. Wipe and
// release them with freeSecret using the same allocator immediately after use.
getSecret :: proc(self: ^Core, key: string, allocator := context.allocator) -> ([]u8, SecretStatus) {
	return secret_get(secret_symbol(self), key, allocator)
}

freeSecret :: proc(value: []u8, allocator := context.allocator) {
	if len(value) == 0 { return }
	mem.zero_explicit(raw_data(value), len(value))
	delete(value, allocator)
}

// Worker only. The input is borrowed. Wipe your own buffer after use.
setSecret :: proc(self: ^Core, key: string, value: []u8) -> SecretStatus {
	_, status := secret_call(secret_symbol(self), .Set, key, value)
	return status
}

// Worker only. NotFound distinguishes an absent key from a successful delete.
deleteSecret :: proc(self: ^Core, key: string) -> SecretStatus {
	_, status := secret_call(secret_symbol(self), .Delete, key, nil)
	return status
}

ImageBytesSink :: proc "c" (user: rawptr, bytes: [^]u8, size: u32) -> u32

// Trusted host only. Resolve once on first use. The table borrows Core and
// must not outlive it. Serialize calls with tray mutations. Perform expensive
// image operations off the UI thread. All handles are immutable and owned
// individually, including transformed variants. Defer imageRelease on success.
ImageAPI :: struct {
	electrobunImageCreate: proc "c" ([^]u8, u32, u32, u32, u32, ^u32) -> u32,
	electrobunImageDecode: proc "c" ([^]u8, u32, u32, u32, ^u32) -> u32,
	electrobunImageInfo: proc "c" (u32, [^]u32) -> u32,
	electrobunImageTransform: proc "c" (u32, u32, u32, u32, u32, u32, ^u32) -> u32,
	electrobunImageCopyTo: proc "c" (u32, u32, u32, rawptr, ImageBytesSink) -> u32,
	electrobunImageCopy: proc "c" (u32, u32, u32, [^]u8, u32, ^u32) -> u32,
	electrobunImageRelease: proc "c" (u32) -> u32,
	electrobunSetTrayNativeImage: proc "c" (u32, u32) -> u32,
	electrobunWriteClipboardImage: proc "c" (u32) -> u32,
}
ImageHandle :: distinct u32
ImageFormat :: enum u32 { RGBA = 1, PNG = 2, JPEG = 3 }
ImageInfo :: struct {
	width, height: u32, // Physical pixels.
	scale: u32, // Thousandths. 1000 means 1x.
}

loadImageAPI :: proc(self: ^Core) -> (api: ImageAPI, status: CoreStatus) {
	if self.symbols.__handle == nil { return {}, .Unavailable }
	for field in reflect.struct_fields_zipped(ImageAPI) {
		address, found := dynlib.symbol_address(self.symbols.__handle, field.name, context.allocator)
		if found { (^rawptr)(uintptr(&api) + field.offset)^ = address }
	}
	if api.electrobunImageRelease == nil { return {}, .Unavailable }
	return api, .Ok
}

@(private = "file")
valid_image_dimensions :: proc(w, h: u32) -> bool {
	return w > 0 && w <= 8192 && h > 0 && h <= 8192 && w*h <= 16777216
}

@(private = "file")
image_result :: proc(code, raw: u32) -> (ImageHandle, CoreStatus) {
	status := core_status(code)
	if status != .Ok { return 0, status }
	if raw == 0 { return 0, .Failed }
	return ImageHandle(raw), .Ok
}

// Tight, top-down, unpremultiplied RGBA8. The input is borrowed for this call.
imageCreate :: proc(api: ^ImageAPI, rgba: []u8, width, height: u32, scale: u32 = 1000) -> (ImageHandle, CoreStatus) {
	create := api.electrobunImageCreate
	if create == nil || api.electrobunImageRelease == nil { return 0, .Unavailable }
	if !valid_image_dimensions(width, height) || len(rgba) != int(width*height*4) ||
	   scale == 0 || scale > 16000 { return 0, .InvalidArgument }
	raw: u32
	code := create(raw_data(rgba), u32(len(rgba)), width, height, scale, &raw)
	return image_result(code, raw)
}

// PNG or JPEG. A positive max_edge requests a proportional thumbnail without enlargement.
imageDecode :: proc(api: ^ImageAPI, encoded: []u8, max_edge: u32 = 0, scale: u32 = 1000) -> (ImageHandle, CoreStatus) {
	decode := api.electrobunImageDecode
	if decode == nil || api.electrobunImageRelease == nil { return 0, .Unavailable }
	if len(encoded) == 0 || len(encoded) > 32 << 20 || max_edge > 8192 || scale == 0 || scale > 16000 {
		return 0, .InvalidArgument
	}
	raw: u32
	code := decode(raw_data(encoded), u32(len(encoded)), max_edge, scale, &raw)
	return image_result(code, raw)
}

imageInfo :: proc(api: ^ImageAPI, image: ImageHandle) -> (info: ImageInfo, status: CoreStatus) {
	get := api.electrobunImageInfo
	if get == nil { return {}, .Unavailable }
	if image == 0 { return {}, .InvalidHandle }
	data: [3]u32
	status = core_status(get(u32(image), raw_data(data[:])))
	if status != .Ok { return {}, status }
	if !valid_image_dimensions(data[0], data[1]) || data[2] == 0 || data[2] > 16000 { return {}, .Failed }
	return {data[0], data[1], data[2]}, .Ok
}

@(private = "file")
image_transform :: proc(api: ^ImageAPI, image: ImageHandle, op, x, y, w, h: u32) -> (ImageHandle, CoreStatus) {
	transform := api.electrobunImageTransform
	if transform == nil || api.electrobunImageRelease == nil { return 0, .Unavailable }
	if image == 0 { return 0, .InvalidHandle }
	if op == 3 {
		if w == 0 || w > 16000 { return 0, .InvalidArgument }
	} else if !valid_image_dimensions(w, h) || x > 8192-w || y > 8192-h {
		return 0, .InvalidArgument
	}
	raw: u32
	code := transform(u32(image), op, x, y, w, h, &raw)
	return image_result(code, raw)
}

imageResize :: proc(api: ^ImageAPI, image: ImageHandle, width, height: u32) -> (ImageHandle, CoreStatus) {
	return image_transform(api, image, 1, 0, 0, width, height)
}

imageCrop :: proc(api: ^ImageAPI, image: ImageHandle, x, y, width, height: u32) -> (ImageHandle, CoreStatus) {
	return image_transform(api, image, 2, x, y, width, height)
}

// Resample to preserve logical size at the new scale.
imageScaleVariant :: proc(api: ^ImageAPI, image: ImageHandle, scale: u32) -> (ImageHandle, CoreStatus) {
	return image_transform(api, image, 3, 0, 0, scale, 0)
}

// A nil buffer probes size. On BufferTooSmall retry with n bytes. On Ok
// dst[:n] contains the result. JPEG requires quality 1..100 and uses a white
// matte. RGBA and PNG require zero quality and preserve alpha.
imageCopy :: proc(api: ^ImageAPI, image: ImageHandle, format: ImageFormat, dst: []u8, quality: u32 = 0) -> (n: int, status: CoreStatus) {
	read := api.electrobunImageCopy
	if read == nil { return 0, .Unavailable }
	if image == 0 { return 0, .InvalidHandle }
	limit := image_copy_limit(format, quality)
	if limit == 0 { return 0, .InvalidArgument }
	capacity := min(len(dst), limit)
	size: u32
	status = core_status(read(u32(image), u32(format), quality, raw_data(dst), u32(capacity), &size))
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size == 0 || int(size) > limit || (format == .RGBA && size % 4 != 0) ||
	   (status == .Ok) != (int(size) <= capacity) { return 0, .Failed }
	return int(size), status
}

@(private = "file")
image_copy_limit :: proc(format: ImageFormat, quality: u32) -> int {
	switch format {
	case .RGBA: if quality == 0 { return 64 << 20 }
	case .PNG: if quality == 0 { return 32 << 20 }
	case .JPEG: if quality >= 1 && quality <= 100 { return 32 << 20 }
	}
	return 0
}

@(private = "file")
ImageCopyState :: struct {
	caller: runtime.Context,
	allocator: runtime.Allocator,
	limit: int,
	data: []u8,
	called, valid: bool,
}

// Core lends the bytes only for this synchronous call. Each invocation has
// its own state, so nested calls cannot replace another operation's buffer.
@(private = "file")
image_bytes_sink :: proc "c" (user: rawptr, bytes: [^]u8, size: u32) -> u32 {
	state := (^ImageCopyState)(user)
	if state == nil { return u32(CoreStatus.Failed) }
	state.valid = false
	if state.called { return u32(CoreStatus.Failed) }
	state.called = true
	if bytes == nil || size == 0 || size > u32(state.limit) { return u32(CoreStatus.Failed) }
	context = state.caller
	buffer, err := mem.alloc_bytes_non_zeroed(int(size), allocator=state.allocator)
	if err != nil || buffer == nil { return u32(CoreStatus.Failed) }
	copy(buffer, bytes[:size])
	state.data = buffer
	state.valid = true
	return u32(CoreStatus.Ok)
}

// Caller owns the returned bytes. Use delete(data, allocator). PNG and
// JPEG encode only once when Core supplies the synchronous sink. Raw RGBA
// and older libraries keep the caller-buffer path. No retries after a codec
// or sink error. Only a legacy short buffer can retry with a larger size.
imageCopyAlloc :: proc(api: ^ImageAPI, image: ImageHandle, format: ImageFormat, quality: u32 = 0, allocator := context.allocator) -> ([]u8, CoreStatus) {
	limit := image_copy_limit(format, quality)
	if limit == 0 { return nil, .InvalidArgument }
	if image == 0 { return nil, .InvalidHandle }
	if emit := api.electrobunImageCopyTo; emit != nil && format != .RGBA {
		state := ImageCopyState{caller=context, allocator=allocator, limit=limit}
		status := core_status(emit(u32(image), u32(format), quality, &state, image_bytes_sink))
		if status != .Ok || !state.valid {
			if state.data != nil { delete(state.data, allocator) }
			return nil, .Failed if status == .Ok else status
		}
		return state.data, .Ok
	}

	size, probe := imageCopy(api, image, format, nil, quality)
	if probe != .BufferTooSmall { return nil, probe }
	for _ in 0..<3 {
		buffer, err := mem.alloc_bytes_non_zeroed(size, allocator=allocator)
		if err != nil || buffer == nil { return nil, .Failed }
		n, read := imageCopy(api, image, format, buffer, quality)
		if read == .Ok && n == size { return buffer, .Ok }
		defer delete(buffer, allocator)
		if read == .BufferTooSmall { size = n; continue }
		if read != .Ok { return nil, read }
		// Preserve the correct allocation size for delete on a shorter encode.
		exact, alloc_err := mem.alloc_bytes_non_zeroed(n, allocator=allocator)
		if alloc_err != nil || exact == nil { return nil, .Failed }
		copy(exact, buffer[:n])
		return exact, .Ok
	}
	return nil, .WouldBlock
}

imageRelease :: proc(api: ^ImageAPI, image: ImageHandle) -> CoreStatus {
	if api.electrobunImageRelease == nil { return .Unavailable }
	if image == 0 { return .InvalidHandle }
	return core_status(api.electrobunImageRelease(u32(image)))
}

// On success the tray retains its own reference. Release the caller's handle as usual.
setTrayNativeImage :: proc(api: ^ImageAPI, tray_id: u32, image: ImageHandle) -> CoreStatus {
	if api.electrobunSetTrayNativeImage == nil { return .Unavailable }
	if image == 0 || tray_id == 0 { return .InvalidHandle }
	return core_status(api.electrobunSetTrayNativeImage(tray_id, u32(image)))
}

// Publish PNG only. For a multi-format write, copy PNG and use writeClipboard.
writeClipboardImage :: proc(api: ^ImageAPI, image: ImageHandle) -> CoreStatus {
	if api.electrobunWriteClipboardImage == nil { return .Unavailable }
	if image == 0 { return .InvalidHandle }
	return core_status(api.electrobunWriteClipboardImage(u32(image)))
}

// Trusted host access only. Select exactly one format per read. Files are
// returned as a UTF-8 JSON array of absolute paths, never read implicitly.
ClipboardFormat :: enum u32 { Text = 1, HTML = 2, PNG = 4, Files = 8 }
ClipboardContent :: struct {
	text: Maybe(string), // Empty string is explicit text, nil omits the format.
	html: Maybe(string), // Requires an explicit text fallback.
	png: []u8,
	files: []string,
}

@(private = "file")
clipboard_limit :: proc(format: ClipboardFormat) -> int {
	switch format {
	case .Text, .HTML: return 4 << 20
	case .PNG: return 32 << 20
	case .Files: return 6 << 20
	}
	return 0
}

// Submit one publication. Core validates PNG structure and pixel limits
// before publishing. Never replace an unsupported combination piecemeal.
writeClipboard :: proc(self: ^Core, content: ClipboardContent) -> CoreStatus {
	write := self.symbols.electrobunWriteClipboard
	if write == nil { return .Unavailable }
	text, has_text := content.text.?
	html, has_html := content.html.?
	if (!has_text && (has_html || (len(content.png) == 0 && len(content.files) == 0))) ||
	   !valid_launch_text(text, clipboard_limit(.Text)) || !valid_launch_text(html, clipboard_limit(.HTML)) ||
	   len(content.png) > clipboard_limit(.PNG) ||
	   (len(content.png) != 0 && !strings.has_prefix(string(content.png), PNG_SIGNATURE)) {
		return .InvalidArgument
	}
	paths: PackedFilePaths
	files: [^]cstring
	if len(content.files) != 0 {
		status := pack_file_paths(self, content.files, &paths)
		if status != .Ok { return status }
		files = raw_data(paths.ptrs[:])
	}
	defer if paths.owned != nil { delete(paths.owned, self.allocator) }
	text_z, html_z: cstring
	if has_text {
		value, err := strings.clone_to_cstring(text, self.allocator)
		if err != nil { return .Failed }
		text_z = value
	}
	defer if has_text { delete(text_z, self.allocator) }
	if has_html {
		value, err := strings.clone_to_cstring(html, self.allocator)
		if err != nil { return .Failed }
		html_z = value
	}
	defer if has_html { delete(html_z, self.allocator) }
	png: [^]u8
	if len(content.png) != 0 { png = raw_data(content.png) }
	return core_status(write(text_z, html_z, png, u32(len(content.png)), files, u32(len(content.files))))
}

// Pass nil to probe. BufferTooSmall reports the required size without
// changing dst. On Ok dst[:n] holds this call's snapshot with no terminator.
// Empty text is Ok, an absent format is Unavailable.
readClipboard :: proc(self: ^Core, format: ClipboardFormat, dst: []u8) -> (n: int, status: CoreStatus) {
	read := self.symbols.electrobunReadClipboard
	if read == nil { return 0, .Unavailable }
	limit := clipboard_limit(format)
	if limit == 0 { return 0, .InvalidArgument }
	capacity := min(len(dst), limit)
	size: u32
	status = core_status(read(u32(format), raw_data(dst), u32(capacity), &size))
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size > u32(limit) || (status == .Ok) != (int(size) <= capacity) { return 0, .Failed }
	if status == .Ok {
		data := string(dst[:size])
		if format == .PNG {
			if !strings.has_prefix(data, PNG_SIGNATURE) { return 0, .Failed }
		} else if !valid_launch_text(data, limit) || (format == .Files && size == 0) {
			return 0, .Failed
		}
	}
	return int(size), status
}

// Retry at most three copies if another application grows the clipboard.
// The caller owns nonempty bytes and releases them with delete(data, core.allocator).
readClipboardAlloc :: proc(self: ^Core, format: ClipboardFormat) -> (data: []u8, status: CoreStatus) {
	size, probe := readClipboard(self, format, nil)
	if probe != .BufferTooSmall { return nil, probe }
	for _ in 0..<3 {
		buffer, alloc_err := make([]u8, size, self.allocator)
		if alloc_err != nil { return nil, .Failed }
		n, read := readClipboard(self, format, buffer)
		if read == .Ok && n == len(buffer) { return buffer, .Ok }
		defer delete(buffer, self.allocator)
		if read == .BufferTooSmall { size = n; continue }
		if read != .Ok || n == 0 { return nil, read }
		// A smaller snapshot needs its exact allocation length for delete().
		exact, err := make([]u8, n, self.allocator)
		if err != nil { return nil, .Failed }
		copy(exact, buffer[:n])
		return exact, .Ok
	}
	return nil, .WouldBlock
}

CLIPBOARD_PNG_LIMIT :: 16 << 20
@(private = "file")
PNG_SIGNATURE :: "\x89PNG\r\n\x1a\n"

// No image returns (nil, .None). Caller owns non-nil bytes and must call
// delete(png, core.allocator). Core frees the native wrapper's allocation.
clipboardReadPNG :: proc(self: ^Core) -> ([]u8, Error) {
	read := self.symbols.clipboardCopyPNG
	if read == nil { return nil, .MissingCoreSymbol }
	size := read(nil, 0)
	if size == 0 { return nil, .None }
	if size < len(PNG_SIGNATURE) || size > CLIPBOARD_PNG_LIMIT { return nil, .InvalidPNG }
	png, alloc_err := make([]u8, int(size), self.allocator)
	if alloc_err != nil { return nil, .AllocationFailed }
	// Another application can replace the clipboard between these calls.
	if read(raw_data(png), size) != size || !strings.has_prefix(string(png), PNG_SIGNATURE) {
		delete(png, self.allocator)
		return nil, .InvalidPNG
	}
	return png, .None
}

// Accept PNG bytes only. The native void API confirms dispatch, not OS delivery.
clipboardWritePNG :: proc(self: ^Core, png: []u8) -> Error {
	if self.symbols.clipboardWriteImage == nil { return .MissingCoreSymbol }
	if len(png) > CLIPBOARD_PNG_LIMIT || !strings.has_prefix(string(png), PNG_SIGNATURE) {
		return .InvalidPNG
	}
	self.symbols.clipboardWriteImage(raw_data(png), u64(len(png)))
	return ensure_last_call_succeeded(self)
}

showNotification :: proc(self: ^Core, options: NotificationOptions) -> Error {
	title_z := dupe_cstring(self, options.title)
	defer delete(title_z, self.allocator)
	body_z := dupe_cstring(self, options.body)
	defer delete(body_z, self.allocator)
	subtitle_z := dupe_cstring(self, options.subtitle)
	defer delete(subtitle_z, self.allocator)

	self.symbols.showNotification(title_z, body_z, subtitle_z, options.silent)
	return ensure_last_call_succeeded(self)
}

setGlobalShortcutCallback :: proc(self: ^Core, callback: GlobalShortcutHandler) -> Error {
	self.symbols.setGlobalShortcutCallback(callback)
	return ensure_last_call_succeeded(self)
}

registerGlobalShortcut :: proc(self: ^Core, accelerator: string) -> bool {
	accelerator_z := dupe_cstring(self, accelerator)
	defer delete(accelerator_z, self.allocator)
	return self.symbols.registerGlobalShortcut(accelerator_z)
}

unregisterGlobalShortcut :: proc(self: ^Core, accelerator: string) -> bool {
	accelerator_z := dupe_cstring(self, accelerator)
	defer delete(accelerator_z, self.allocator)
	return self.symbols.unregisterGlobalShortcut(accelerator_z)
}

unregisterAllGlobalShortcuts :: proc(self: ^Core) -> Error {
	self.symbols.unregisterAllGlobalShortcuts()
	return ensure_last_call_succeeded(self)
}

isGlobalShortcutRegistered :: proc(self: ^Core, accelerator: string) -> bool {
	accelerator_z := dupe_cstring(self, accelerator)
	defer delete(accelerator_z, self.allocator)
	return self.symbols.isGlobalShortcutRegistered(accelerator_z)
}

// Returns (text, true) when the clipboard has text. The returned string is
// allocated with core.allocator; free with delete().
clipboardReadText :: proc(self: ^Core) -> (text: string, has_text: bool) {
	value := self.symbols.clipboardReadText()
	if value == nil {
		return "", false
	}
	return clone_string(string(value), self.allocator), true
}

clipboardWriteText :: proc(self: ^Core, text: string) -> Error {
	text_z := dupe_cstring(self, text)
	defer delete(text_z, self.allocator)
	self.symbols.clipboardWriteText(text_z)
	return ensure_last_call_succeeded(self)
}

clipboardClear :: proc(self: ^Core) -> Error {
	self.symbols.clipboardClear()
	return ensure_last_call_succeeded(self)
}

// The returned string is allocated with core.allocator; free with delete().
clipboardAvailableFormatsCsv :: proc(self: ^Core) -> string {
	formats := self.symbols.clipboardAvailableFormats()
	if formats == nil {
		return clone_string("", self.allocator)
	}
	return clone_string(string(formats), self.allocator)
}

// The returned slice (and its strings) are allocated with core.allocator.
sessionGetCookies :: proc(self: ^Core, partition: string, filter_json: string) -> (cookies: []Cookie, err: Error) {
	partition_z := dupe_cstring(self, partition)
	defer delete(partition_z, self.allocator)
	filter_json_z := dupe_cstring(self, filter_json)
	defer delete(filter_json_z, self.allocator)

	json_text := self.symbols.sessionGetCookies(partition_z, filter_json_z)
	if json_text == nil {
		return make([]Cookie, 0, self.allocator), .None
	}
	return parse_cookies_json(self.allocator, string(json_text))
}

sessionSetCookie :: proc(self: ^Core, partition: string, cookie_json: string) -> bool {
	partition_z := dupe_cstring(self, partition)
	defer delete(partition_z, self.allocator)
	cookie_json_z := dupe_cstring(self, cookie_json)
	defer delete(cookie_json_z, self.allocator)
	return self.symbols.sessionSetCookie(partition_z, cookie_json_z)
}

sessionRemoveCookie :: proc(self: ^Core, partition: string, url: string, name: string) -> bool {
	partition_z := dupe_cstring(self, partition)
	defer delete(partition_z, self.allocator)
	url_z := dupe_cstring(self, url)
	defer delete(url_z, self.allocator)
	name_z := dupe_cstring(self, name)
	defer delete(name_z, self.allocator)
	return self.symbols.sessionRemoveCookie(partition_z, url_z, name_z)
}

sessionClearCookies :: proc(self: ^Core, partition: string) -> Error {
	partition_z := dupe_cstring(self, partition)
	defer delete(partition_z, self.allocator)
	self.symbols.sessionClearCookies(partition_z)
	return ensure_last_call_succeeded(self)
}

SessionNetworkAction :: enum { observe, block, setHeader }
SessionNetworkRule :: struct {
	origin: string, // Exact canonical HTTP(S) origin.
	method: string `json:"method,omitempty"`, // Optional uppercase HTTP method.
	action: SessionNetworkAction,
	name: string `json:"name,omitempty"`,
	value: string `json:"value,omitempty"`,
}
SessionNetworkConfig :: struct {
	proxy: string `json:"proxy,omitempty"`, // http://host:port without credentials.
	rules: []SessionNetworkRule `json:"rules,omitempty"`,
}
SessionNetworkSnapshot :: struct {
	count: int,
	// First count entries in rule order. nil is unavailable, distinct from zero.
	matches: [64]Maybe(u64),
}

// Configure once before any session or view use. Supply a dedicated native
// partition such as persist:editor. Rules are ordered, first match wins.
// Core validates partition, proxy, exact origins and methods. Never retry
// with unfiltered networking when the requested combination is unsupported.
configureSessionNetwork :: proc(self: ^Core, partition: string, config: SessionNetworkConfig) -> CoreStatus {
	configure := self.symbols.electrobunConfigureSessionNetwork
	if configure == nil { return .Unavailable }
	if partition == "" || !valid_launch_text(partition, 56) || !valid_launch_text(config.proxy, 280) ||
	   len(config.rules) > 64 || (config.proxy == "" && len(config.rules) == 0) { return .InvalidArgument }
	for rule in config.rules {
		if rule.origin == "" || !valid_launch_text(rule.origin, 280) || !valid_launch_text(rule.method, 7) {
			return .InvalidArgument
		}
		if rule.action == .setHeader {
			if !strings.has_prefix(rule.origin, "https://") ||
			   (rule.name != "X-Electrobun-Client" && rule.name != "X-Electrobun-Channel") ||
			   rule.value == "" || !valid_launch_text(rule.value, 64) { return .InvalidArgument }
		} else if rule.action > .setHeader || rule.name != "" || rule.value != "" {
			return .InvalidArgument
		}
	}
	name: [57]u8
	copy(name[:], partition)
	data, err := json.marshal(config, {spec=.JSON, use_enum_names=true}, self.allocator)
	if err != nil { return .Failed }
	defer delete(data, self.allocator)
	if len(data) > 32768 { return .InvalidArgument }
	wire, alloc_err := strings.clone_to_cstring(string(data), self.allocator)
	if alloc_err != nil { return .Failed }
	defer delete(wire, self.allocator)
	return core_status(configure(cstring(&name[0]), wire))
}

// One bounded snapshot of cumulative counters. No URLs, request payloads,
// cookies or raw headers are exposed.
readSessionNetwork :: proc(self: ^Core, partition: string) -> (snapshot: SessionNetworkSnapshot, status: CoreStatus) {
	read := self.symbols.electrobunReadSessionNetwork
	if read == nil { return {}, .Unavailable }
	if partition == "" || !valid_launch_text(partition, 56) { return {}, .InvalidArgument }
	name: [57]u8
	copy(name[:], partition)
	data: [2048]u8
	size: u32
	status = core_status(read(cstring(&name[0]), raw_data(data[:]), len(data), &size))
	if status != .Ok { return {}, status }
	if size == 0 || size > len(data) || !valid_launch_text(string(data[:size]), len(data)) { return {}, .Failed }
	p := json.make_parser(data[:size], .JSON, true, mem.nil_allocator())
	if json.expect_token(&p, .Open_Brace) != .None || p.curr_token.text != `"matches"` ||
	   json.expect_token(&p, .String) != .None || json.expect_token(&p, .Colon) != .None ||
	   json.expect_token(&p, .Open_Bracket) != .None { return {}, .Failed }
	for p.curr_token.kind != .Close_Bracket {
		if snapshot.count >= len(snapshot.matches) { return {}, .Failed }
		if snapshot.count != 0 && json.expect_token(&p, .Comma) != .None { return {}, .Failed }
		if p.curr_token.kind != .Null {
			value, valid := host_record_integer(p.curr_token)
			if !valid || value < 0 || value > (1 << 53) - 1 { return {}, .Failed }
			snapshot.matches[snapshot.count] = u64(value)
		}
		snapshot.count += 1
		json.advance_token(&p)
	}
	if json.expect_token(&p, .Close_Bracket) != .None || json.expect_token(&p, .Close_Brace) != .None ||
	   p.curr_token.kind != .EOF { return {}, .Failed }
	return
}

sessionClearStorageData :: proc(self: ^Core, partition: string, storage_types_json: string) -> Error {
	partition_z := dupe_cstring(self, partition)
	defer delete(partition_z, self.allocator)
	storage_types_json_z := dupe_cstring(self, storage_types_json)
	defer delete(storage_types_json_z, self.allocator)
	self.symbols.sessionClearStorageData(partition_z, storage_types_json_z)
	return ensure_last_call_succeeded(self)
}

// An opt-in process claim. argv contains only application arguments, including
// a literal "--" when present. Omit cwd to use the original launcher directory.
InstanceOptions :: struct {
	identifier: string,
	channel:    string,
	profile:    string `json:"profile,omitempty"`,
	argv:       []string,
	cwd:        string `json:"cwd,omitempty"`,
}

@(private = "file")
LAUNCH_JSON_LIMIT :: 1024 * 1024

@(private = "file")
valid_launch_text :: proc(value: string, limit: int) -> bool {
	return len(value) <= limit && !strings.contains(value, "\x00") && utf8.valid_string(value)
}

LoginItemState :: enum u32 {
	Disabled,
	Enabled,
	RequiresApproval,
	NotFound,
}

// The state is meaningful only on Ok, or Denied with RequiresApproval.
@(private = "file")
login_item_result :: proc(code, state: u32) -> (LoginItemState, CoreStatus) {
	status := core_status(code)
	if status == .Denied && state == u32(LoginItemState.RequiresApproval) {
		return .RequiresApproval, status
	}
	if status != .Ok { return .Disabled, status }
	if state > u32(LoginItemState.NotFound) { return .Disabled, .Failed }
	return LoginItemState(state), .Ok
}

getLoginItem :: proc(self: ^Core) -> (state: LoginItemState, status: CoreStatus) {
	get := self.symbols.electrobunGetLoginItem
	if get == nil { return .Disabled, .Unavailable }
	raw := max(u32)
	code := get(&raw)
	return login_item_result(code, raw)
}

setLoginItem :: proc(self: ^Core, enabled: bool) -> (state: LoginItemState, status: CoreStatus) {
	set := self.symbols.electrobunSetLoginItem
	if set == nil { return .Disabled, .Unavailable }
	raw := max(u32)
	code := set(enabled, &raw)
	return login_item_result(code, raw)
}

// Supply the same application policy as for ordinary quit or updater approval.
// The void quit-requested trampoline can itself stop the loop, so cannot be
// used as a veto predicate. Keep Core open throughout the callback. Arguments
// exclude the executable. Core alone handles shutdown after a successful launch.
relaunch :: proc(self: ^Core, args: []string, before_quit: proc() -> bool) -> CoreStatus {
	launch := self.symbols.electrobunRelaunchApproved
	if launch == nil { return .Unavailable }
	if before_quit == nil || len(args) > 4096 { return .InvalidArgument }
	limit :: 64 * 1024
	remaining := limit
	for arg in args {
		if !valid_launch_text(arg, remaining) { return .InvalidArgument }
		remaining -= len(arg)
	}
	data, err := json.marshal(args, {spec = .JSON}, self.allocator)
	if err != nil { return .Failed }
	defer delete(data, self.allocator)
	if len(data) > limit { return .InvalidArgument }
	if !before_quit() { return .Cancelled }
	return core_status(launch(raw_data(data), u32(len(data))))
}

// Claim before creating windows. On Ok only, true means primary and false
// means a secondary launch was accepted. The caller chooses whether to exit.
// Core owns the listener until approved shutdown or coreClose.
claimInstance :: proc(self: ^Core, options: InstanceOptions) -> (primary: bool, status: CoreStatus) {
	claim := self.symbols.electrobunClaimInstance
	if claim == nil || self.symbols.electrobunReleaseInstance == nil { return false, .Unavailable }
	if len(options.identifier) == 0 || !valid_launch_text(options.identifier, 4096) ||
	   !valid_launch_text(options.channel, 4096) || !valid_launch_text(options.profile, 4096) ||
	   len(options.argv) > 4096 || !valid_launch_text(options.cwd, 256 * 1024) {
		return false, .InvalidArgument
	}
	remaining := 256 * 1024 - len(options.cwd)
	for arg in options.argv {
		if !valid_launch_text(arg, remaining) { return false, .InvalidArgument }
		remaining -= len(arg)
	}
	// Size for the actual arguments instead of reserving a full MiB on a
	// typical startup. Escaped JSON is checked before crossing the ABI.
	data, err := json.marshal(options, {spec = .JSON}, self.allocator)
	if err != nil { return false, .Failed }
	defer delete(data, self.allocator)
	if len(data) > LAUNCH_JSON_LIMIT { return false, .InvalidArgument }

	result: u32
	status = core_status(claim(raw_data(data), u32(len(data)), &result))
	if status != .Ok { return false, status }
	if result > 1 { return false, .Failed }
	if result == 1 { self.instance_primary = true }
	return result == 1, .Ok
}

@(private = "file")
launch_generation: u64

// Register on the application thread before draining. The process-wide C
// callback may run immediately or on a producer thread. Only schedule a drain
// there. Never wait for the application loop or close Core in this callback.
// Pass nil to detach and restore legacy URL handling.
setLaunchWakeHandler :: proc(self: ^Core, handler: LaunchWakeHandler) -> CoreStatus {
	set := self.symbols.electrobunSetLaunchWakeHandler
	if set == nil || (handler != nil && self.symbols.electrobunReadLaunchEvent == nil) {
		return .Unavailable
	}
	before := launch_generation
	status := core_status(set(handler))
	// A synchronous wake may already have detached or replaced the handler.
	if status == .Ok && before == launch_generation {
		launch_generation += 1
		self.launch_registration = handler != nil ? launch_generation : 0
	}
	return status
}

// Single reader. Drain until WouldBlock. On Ok, dst[:n] holds one UTF-8 JSON
// event without a terminator. On BufferTooSmall, n is the required size and
// the event remains queued. Pass nil for a probe.
readLaunchEvent :: proc(self: ^Core, dst: []u8) -> (n: int, status: CoreStatus) {
	read := self.symbols.electrobunReadLaunchEvent
	if read == nil { return 0, .Unavailable }
	if u64(len(dst)) > u64(max(u32)) { return 0, .InvalidArgument }
	size: u32
	status = core_status(read(raw_data(dst), u32(len(dst)), &size))
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size == 0 || size > LAUNCH_JSON_LIMIT || (status == .Ok) != (int(size) <= len(dst)) {
		return 0, .Failed
	}
	return int(size), status
}

WebviewResourceKind :: enum { Request, Writable, Cancelled }
WebviewResourceEvent :: struct {
	kind: WebviewResourceKind,
	request_id: u64,
	path, range: string, // Present only on Request. Borrow the caller's buffer.
}
WebviewResourceSpan :: struct { offset, length: u64 }
WEBVIEW_RESOURCE_EVENT_LIMIT :: 32768
WEBVIEW_RESOURCE_CHUNK_LIMIT :: 65536

// Match CefWebviewResources::reserved for the initial navigation only.
// The browser lets ".." pop an empty segment in "a//..". Only leading
// empties can be ignored because CEF compares the first nonempty segment.
@(private = "package")
reserved_resource_route :: proc(path: string) -> bool {
	route :: "__electrobun_resource"
	if strings.has_prefix(path, "/" + route + "/") { return true }
	rest := path
	if end := strings.index_any(rest, "?#"); end >= 0 { rest = rest[:end] }
	depth := 0
	reserved := false
	for len(rest) > 0 {
		end := strings.index_any(rest, "/\\")
		if end < 0 { end = len(rest) }
		part := rest[:end]
		rest = rest[min(end + 1, len(rest)):]
		if part == "" && depth == 0 { continue }
		scratch: []u8
		defer if scratch != nil { delete(scratch) }
		if strings.contains(part, "%") {
			buf, err := make([]u8, len(part))
			if err != nil { return true }
			scratch = buf
			n := 0
			for i := 0; i < len(part); i += 1 {
				b := part[i]
				if b == '%' {
					if i + 2 >= len(part) { return false }
					value, ok := hex.decode_sequence(part[i+1:i+3])
					if !ok { return false }
					b = value
					i += 2
				}
				buf[n] = b
				n += 1
			}
			part = string(buf[:n])
		}
		if part == "." { continue }
		if part == ".." {
			depth = max(0, depth - 1)
			continue
		}
		if depth == 0 {
			when ODIN_OS == .Windows || ODIN_OS == .Darwin {
				part = strings.trim_right(part, " .")
				reserved = len(part) == len(route) && strings.equal_fold(part, route)
			} else {
				reserved = part == route
			}
		}
		depth += 1
	}
	return depth > 0 && reserved
}

// Trusted host streaming at views://host/__electrobun_resource/ only.
// Select .cef and supply the usual secret_key and a sandboxed bundled URL.
// Only the first committed document is eligible. Create a new view after
// navigation (including reload), terminal failure or renderer loss. Core
// verifies the exact origin and native initiator. Never retry without guards.
// Keep wake alive until removeWebview. Only schedule a drain from wake.
createResourceWebview :: proc(self: ^Core, options: WebviewOptions, origin: string, wake: WebviewResourceWakeHandler) -> (webview_id: u32, status: CoreStatus) {
	s := &self.symbols
	if s.electrobunInstallWebviewResources == nil || s.electrobunReadWebviewResourceEvent == nil ||
	   s.electrobunBeginWebviewResourceResponse == nil || s.electrobunWriteWebviewResource == nil ||
	   s.electrobunCancelWebviewResource == nil { return 0, .Unavailable }
	if wake == nil || !options.allowed_protocols.views || !valid_launch_text(origin, 261) ||
	   !strings.has_prefix(origin, "views://") || len(origin) <= 8 ||
	   !strings.has_prefix(options.url, origin) || len(options.url) <= len(origin) || options.url[len(origin)] != '/' ||
	   reserved_resource_route(options.url[len(origin):]) {
		return 0, .InvalidArgument
	}
	value: [262]u8
	copy(value[:], origin)
	return create_guarded_webview(self, options, s.electrobunInstallWebviewResources, cstring(&value[0]), wake)
}

// Single consumer per view. Drain until WouldBlock. Never use the decoded
// relative path as filesystem authority. Map it to an allowed resource.
readWebviewResourceEvent :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (event: WebviewResourceEvent, n: int, status: CoreStatus) {
	n, status = read_webview_record(self.symbols.electrobunReadWebviewResourceEvent, webview_id, dst, WEBVIEW_RESOURCE_EVENT_LIMIT)
	if status != .Ok { return {}, n, status }
	Field :: enum { kind, requestId, path, range }
	fields: [Field]json.Token
	if !host_record_fields(string(dst[:n]), &fields, allow_missing=true) { return {}, 0, .Failed }
	id, valid := host_record_integer(fields[.requestId])
	if !valid || id <= 0 || id > WEBVIEW_REQUEST_MAX_ID { return {}, 0, .Failed }
	event.request_id = u64(id)
	switch fields[.kind].text {
	case `"request"`:
		event.kind = .Request
		path, path_ok := webview_string(dst[:n], fields[.path], self.allocator)
		range, range_ok := webview_string(dst[:n], fields[.range], self.allocator)
		if !path_ok || !range_ok || path == "" || len(path) > 4096 || len(range) > 64 { return {}, 0, .Failed }
		event.path, event.range = path, range
	case `"writable"`: event.kind = .Writable
	case `"cancelled"`: event.kind = .Cancelled
	case: return {}, 0, .Failed
	}
	if event.kind != .Request && (fields[.path].kind != .Invalid || fields[.range].kind != .Invalid) {
		return {}, 0, .Failed
	}
	return
}

// Begin once. Core applies range semantics and returns the exact bytes to
// produce. Zero length finishes immediately. Cancel if production fails.
beginWebviewResourceResponse :: proc(self: ^Core, webview_id: u32, request_id: u64, code: u32, mime: string, total: u64) -> (span: WebviewResourceSpan, status: CoreStatus) {
	begin := self.symbols.electrobunBeginWebviewResourceResponse
	if begin == nil { return {}, .Unavailable }
	if webview_id == 0 || request_id == 0 || request_id > WEBVIEW_REQUEST_MAX_ID { return {}, .InvalidHandle }
	if (code != 200 && (code < 400 || code > 599 || code == 416)) || total > WEBVIEW_REQUEST_MAX_ID ||
	   mime == "" || !valid_launch_text(mime, 127) { return {}, .InvalidArgument }
	value: [128]u8
	copy(value[:], mime)
	status = core_status(begin(webview_id, request_id, code, cstring(&value[0]), total, &span.offset, &span.length))
	if status != .Ok { return {}, status }
	if span.offset > total || span.length > total - span.offset { return {}, .Failed }
	return
}

// All-or-nothing. On WouldBlock keep this chunk and retry it on Writable.
writeWebviewResource :: proc(self: ^Core, webview_id: u32, request_id: u64, chunk: []u8) -> CoreStatus {
	write := self.symbols.electrobunWriteWebviewResource
	if write == nil { return .Unavailable }
	if webview_id == 0 || request_id == 0 || request_id > WEBVIEW_REQUEST_MAX_ID { return .InvalidHandle }
	if len(chunk) == 0 || len(chunk) > WEBVIEW_RESOURCE_CHUNK_LIMIT { return .InvalidArgument }
	return core_status(write(webview_id, request_id, raw_data(chunk), u32(len(chunk))))
}

cancelWebviewResource :: proc(self: ^Core, webview_id: u32, request_id: u64) -> CoreStatus {
	cancel := self.symbols.electrobunCancelWebviewResource
	if cancel == nil { return .Unavailable }
	if webview_id == 0 || request_id == 0 || request_id > WEBVIEW_REQUEST_MAX_ID { return .InvalidHandle }
	return core_status(cancel(webview_id, request_id))
}

WebviewGrant :: enum { camera, microphone, geolocation }
WebviewPolicy :: struct {
	origin: string, // Exact canonical HTTPS or views:// origin, without path.
	methods: []string,
	grants: []WebviewGrant,
}

WebviewRequest :: struct {
	webview_id: u32,
	request_id: u64,
	document_epoch: u64,
	origin: string,
	method: string,
	params_json: string,
}

WEBVIEW_REQUEST_LIMIT :: 65536
WEBVIEW_REPLY_LIMIT :: 32768
WEBVIEW_REQUEST_MAX_ID :: (1 << 53) - 1

// Opt in from the trusted host. Use defaultWebviewOptions and supply the
// usual 32-byte comma-separated secret_key required by createWebview. Core
// checks the exact origin and method names. A grant still requires OS and
// browser consent. A wake may run on a producer thread, so only schedule a
// drain by ID there. Call removeWebview before unloading the wake handler.
createPolicyWebview :: proc(self: ^Core, options: WebviewOptions, policy: WebviewPolicy, wake: WebviewRequestWakeHandler = nil) -> (webview_id: u32, status: CoreStatus) {
	configure := self.symbols.electrobunConfigureWebviewPolicy
	rpc := len(policy.methods) != 0
	if configure == nil || (rpc && (self.symbols.electrobunReadWebviewRequest == nil || self.symbols.electrobunReplyWebviewRequest == nil)) {
		return 0, .Unavailable
	}
	if !valid_launch_text(policy.origin, 280) ||
	   policy.origin == "" || len(policy.methods) > 64 || len(policy.grants) > 3 ||
	   (!rpc && len(policy.grants) == 0) || (rpc && wake == nil) {
		return 0, .InvalidArgument
	}
	for method in policy.methods {
		if method == "" || !valid_launch_text(method, 64) { return 0, .InvalidArgument }
	}
	data, err := json.marshal(policy, {spec = .JSON, use_enum_names = true}, self.allocator)
	if err != nil { return 0, .Failed }
	defer delete(data, self.allocator)
	if len(data) > 8192 { return 0, .InvalidArgument }
	cfg, alloc_err := strings.clone_to_cstring(string(data), self.allocator)
	if alloc_err != nil { return 0, .Failed }
	defer delete(cfg, self.allocator)

	return create_guarded_webview(self, options, configure, cfg, wake)
}

@(private = "file")
create_guarded_webview :: proc(self: ^Core, options: WebviewOptions, configure: ConfigureWebviewPolicyFn, cfg: cstring, wake: WebviewRequestWakeHandler) -> (webview_id: u32, status: CoreStatus) {
	cb := options.callbacks
	if !options.sandbox || options.allowed_protocols.app_data || options.host_webview_id != 0 || options.preload != "" ||
	   cb.event_bridge != nil || cb.host_bridge != nil || cb.bun_bridge != nil || cb.internal_bridge != nil {
		return 0, .Denied
	}
	if !valid_launch_text(options.secret_key, max(int)) || !valid_launch_text(options.url, max(int)) || !valid_launch_text(options.partition, max(int)) ||
	   !valid_launch_text(options.views_root, max(int)) {
		return 0, .InvalidArgument
	}
	empty := options
	empty.url = ""
	id, create_err := createWebview(self, empty)
	if create_err != .None || id == 0 { return 0, .Failed }
	status = core_status(configure(id, cfg, wake))
	if status == .Ok && options.url != "" && loadURLInWebview(self, id, options.url) != .None {
		status = .Failed
	}
	if status != .Ok {
		removeWebview(self, id)
		return 0, status
	}
	return id, .Ok
}

// Single consumer per view. Drain through WouldBlock. A nil or short dst
// probes without consuming. The returned strings, including the complete
// JSON value of params, borrow dst until reused. Validate application data
// before acting on a request. Reply once with its original ID.
readWebviewRequest :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (request: WebviewRequest, n: int, status: CoreStatus) {
	n, status = read_webview_record(self.symbols.electrobunReadWebviewRequest, webview_id, dst, WEBVIEW_REQUEST_LIMIT)
	if status != .Ok { return {}, n, status }
	Field :: enum { webviewId, requestId, documentEpoch, origin, method, params }
	fields: [Field]json.Token
	if !host_record_fields(string(dst[:n]), &fields) { return {}, 0, .Failed }
	for token, field in fields {
		switch field {
		case .webviewId, .requestId, .documentEpoch:
			v, ok := host_record_integer(token)
			if !ok || v <= 0 || v > WEBVIEW_REQUEST_MAX_ID { return {}, 0, .Failed }
			if field == .webviewId {
				if v != i128(webview_id) { return {}, 0, .Failed }
				request.webview_id = webview_id
			} else if field == .requestId {
				request.request_id = u64(v)
			} else {
				request.document_epoch = u64(v)
			}
		case .origin, .method:
			value, ok := webview_string(dst[:n], token, self.allocator)
			if !ok || value == "" { return {}, 0, .Failed }
			if field == .origin { request.origin = value } else { request.method = value }
		case .params: request.params_json = token.text
		}
	}
	return
}

// Core validates the JSON and checks that the originating document is
// still current. Never fall back to evaluating JavaScript on failure.
replyWebviewRequest :: proc(self: ^Core, webview_id: u32, request_id: u64, success: bool, result_json: string) -> CoreStatus {
	reply := self.symbols.electrobunReplyWebviewRequest
	if reply == nil { return .Unavailable }
	if webview_id == 0 || request_id == 0 { return .InvalidHandle }
	if request_id > WEBVIEW_REQUEST_MAX_ID || result_json == "" || !valid_launch_text(result_json, WEBVIEW_REPLY_LIMIT) { return .InvalidArgument }
	data, err := strings.clone_to_cstring(result_json, self.allocator)
	if err != nil { return .Failed }
	defer delete(data, self.allocator)
	return core_status(reply(webview_id, request_id, success, data))
}

WEBVIEW_LIFECYCLE_LIMIT :: 32768
WebviewLifecyclePhase :: enum u32 {
	Unknown = 0,
	Started = 1,
	Redirected = 2,
	Committed = 3,
	Finished = 4,
	Failed = 5,
	Blocked = 6,
	RendererGone = 7,
	Cancelled = 8,
	Destroyed = 9,
}
WebviewLifecycleEvent :: struct {
	webview_id: u32,
	sequence: u64, // A gap indicates queue overflow.
	navigation_id: u64,
	document_epoch: u64,
	phase: WebviewLifecyclePhase,
	url: string,
	code: i32,
	reason: string,
}

// Latest observed native main-document state. The committed URL excludes
// provisional loads and same-document changes. It can be empty.
WebviewLifecycleState :: struct {
	webview_id: u32,
	sequence: u64,
	navigation_id: u64, // Zero when there is no active navigation.
	document_epoch: u64,
	loading: bool,
	renderer_gone: bool,
	committed_url: string,
}

@(private = "file")
webview_lifecycle_generation: u64

// Install once on the application thread before creating views. A producer
// wake can be synchronous. Only schedule a drain by ID there, never wait or
// run UI. Drain again after create returns. Replacement and nil clear queues.
setWebviewLifecycleWakeHandler :: proc(self: ^Core, handler: WebviewLifecycleWakeHandler) -> CoreStatus {
	set := self.symbols.electrobunSetWebviewLifecycleWakeHandler
	if set == nil || (handler != nil && self.symbols.electrobunReadWebviewLifecycleEvent == nil) {
		return .Unavailable
	}
	before := webview_lifecycle_generation
	status := core_status(set(handler))
	if status == .Ok && before == webview_lifecycle_generation {
		webview_lifecycle_generation += 1
		self.webview_lifecycle_registration = handler != nil ? webview_lifecycle_generation : 0
	}
	return status
}

// Single reader per view. On Ok dst[:n] holds one native JSON event. A nil
// or short buffer probes without consuming. Overflow can evict the probed
// event, so prefer a reusable WEBVIEW_LIFECYCLE_LIMIT byte buffer.
readWebviewLifecycleJSON :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (n: int, status: CoreStatus) {
	return read_webview_record(self.symbols.electrobunReadWebviewLifecycleEvent, webview_id, dst, WEBVIEW_LIFECYCLE_LIMIT)
}

// A nil or short dst reports the required size. The snapshot can change
// between calls, so prefer a reusable WEBVIEW_LIFECYCLE_LIMIT byte buffer.
getWebviewLifecycleStateJSON :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (n: int, status: CoreStatus) {
	return read_webview_record(self.symbols.electrobunGetWebviewLifecycleState, webview_id, dst, WEBVIEW_LIFECYCLE_LIMIT)
}

@(private = "file")
read_webview_record :: proc(read: ReadWebviewLifecycleEventFn, webview_id: u32, dst: []u8, limit: int) -> (n: int, status: CoreStatus) {
	if read == nil { return 0, .Unavailable }
	if webview_id == 0 { return 0, .InvalidHandle }
	size: u32
	capacity := min(len(dst), limit)
	status = core_status(read(webview_id, raw_data(dst), u32(capacity), &size))
	if status != .Ok && status != .BufferTooSmall { return 0, status }
	if size == 0 || int(size) > limit || (status == .Ok) != (int(size) <= capacity) {
		return 0, .Failed
	}
	return int(size), status
}

// Drain until WouldBlock or InvalidHandle after Destroyed. RendererGone
// requires removing the view and recreating it with a fresh ID. Strings
// borrow dst until its next use. On BufferTooSmall n is the required size.
readWebviewLifecycleEvent :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (event: WebviewLifecycleEvent, n: int, status: CoreStatus) {
	n, status = readWebviewLifecycleJSON(self, webview_id, dst)
	if status != .Ok { return {}, n, status }
	ok: bool
	event, ok = decode_webview_lifecycle(dst[:n], self.allocator)
	if !ok || event.webview_id != webview_id { return {}, 0, .Failed }
	return event, n, .Ok
}

// Query after draining or a sequence gap without consuming any events.
// Returns Unavailable without a lifecycle subscription or on older cores,
// WouldBlock before tracking, and InvalidHandle after removal. The committed
// URL borrows dst until its next use. On BufferTooSmall n is the required size.
getWebviewLifecycleState :: proc(self: ^Core, webview_id: u32, dst: []u8) -> (state: WebviewLifecycleState, n: int, status: CoreStatus) {
	n, status = getWebviewLifecycleStateJSON(self, webview_id, dst)
	if status != .Ok { return {}, n, status }
	Field :: enum { webviewId, sequence, navigationId, documentEpoch, loading, rendererGone, committedURL }
	fields: [Field]json.Token
	if !host_record_fields(string(dst[:n]), &fields) { return {}, 0, .Failed }
	for token, field in fields {
		switch field {
		case .webviewId, .sequence, .navigationId, .documentEpoch:
			v, valid := host_record_integer(token)
			if !valid || v < 0 || v > i128(max(u64)) { return {}, 0, .Failed }
			#partial switch field {
			case .webviewId:
				if v != i128(webview_id) { return {}, 0, .Failed }
				state.webview_id = webview_id
			case .sequence: state.sequence = u64(v)
			case .navigationId: state.navigation_id = u64(v)
			case .documentEpoch: state.document_epoch = u64(v)
			}
		case .loading, .rendererGone:
			if token.kind != .True && token.kind != .False { return {}, 0, .Failed }
			if field == .loading { state.loading = token.kind == .True } else { state.renderer_gone = token.kind == .True }
		case .committedURL:
			url, valid := webview_string(dst[:n], token, self.allocator)
			if !valid { return {}, 0, .Failed }
			state.committed_url = url
		}
	}
	if state.sequence == 0 || state.loading != (state.navigation_id != 0) || (state.renderer_gone && state.loading) {
		return {}, 0, .Failed
	}
	return state, n, .Ok
}

// Borrow ordinary strings directly. Only escaped strings need a temporary
// decode before copying back into the original token's storage.
@(private = "file")
webview_string :: proc(data: []u8, token: json.Token, allocator: runtime.Allocator) -> (string, bool) {
	if token.kind != .String { return "", false }
	text := token.text[1:len(token.text)-1]
	if !strings.contains(text, "\\") { return text, true }
	decoded, err := json.unquote_string(token, .JSON, allocator)
	if err != .None { return "", false }
	defer delete(decoded, allocator)
	if !valid_launch_text(decoded, len(text)) { return "", false }
	buffer := data[token.offset:][:len(decoded)]
	copy(buffer, decoded)
	return string(buffer), true
}

@(private = "file")
host_record_integer :: proc(token: json.Token) -> (i128, bool) {
	if token.kind != .Integer || len(token.text) > 20 { return 0, false }
	return strconv.parse_i128(token.text, 10)
}

// Core emits fixed records. Tokenize only the envelope so guest params can
// be passed to a typed decoder without reserializing numbers or strings.
@(private = "file")
host_record_fields :: proc(data: string, fields: ^[$Field]json.Token, allow_missing := false) -> bool {
	// The reader already enforced the per-record size limit.
	if !valid_launch_text(data, max(int)) { return false }
	p := json.make_parser(data, .JSON, true, mem.nil_allocator())
	if json.expect_token(&p, .Open_Brace) != .None { return false }
	for i in 0..<len(fields^) {
		if allow_missing && p.curr_token.kind == .Close_Brace { break }
		if i != 0 && json.expect_token(&p, .Comma) != .None { return false }
		key := p.curr_token
		if json.expect_token(&p, .String) != .None || json.expect_token(&p, .Colon) != .None { return false }
		name := key.text[1:len(key.text)-1]
		field, known := reflect.enum_from_name(Field, name)
		if !known || fields[field].kind != .Invalid { return false }
		value := p.curr_token
		if name == "params" {
			// Core has already validated JSON and bounded nesting to 64.
			if !json.validate_value(&p) { return false }
			value.text = data[value.offset:p.prev_token.offset + len(p.prev_token.text)]
		} else {
			json.advance_token(&p)
		}
		fields[field] = value
	}
	return json.expect_token(&p, .Close_Brace) == .None && p.curr_token.kind == .EOF
}

// These flat Core records contain full-width unsigned counters. Avoid the
// generic JSON tree's signed i64 numbers and unchecked narrowing conversions.
@(private)
decode_webview_lifecycle :: proc(data: []u8, allocator: runtime.Allocator) -> (event: WebviewLifecycleEvent, ok: bool) {
	if len(data) > WEBVIEW_LIFECYCLE_LIMIT { return {}, false }
	Field :: enum { webviewId, sequence, navigationId, documentEpoch, phase, url, code, reason }
	fields: [Field]json.Token
	if !host_record_fields(string(data), &fields) { return {}, false }
	for token, field in fields {
		switch field {
		case .webviewId, .sequence, .navigationId, .documentEpoch, .code:
			v, valid := host_record_integer(token)
			if !valid { return {}, false }
			if field == .code {
				if v < i128(min(i32)) || v > i128(max(i32)) { return {}, false }
				event.code = i32(v)
				continue
			}
			if v < 0 || v > i128(max(u64)) { return {}, false }
			#partial switch field {
			case .webviewId:
				if v == 0 || v > i128(max(u32)) { return {}, false }
				event.webview_id = u32(v)
			case .sequence: event.sequence = u64(v)
			case .navigationId: event.navigation_id = u64(v)
			case .documentEpoch: event.document_epoch = u64(v)
			}
		case .phase:
			switch token.text {
			case `"started"`: event.phase = .Started
			case `"redirected"`: event.phase = .Redirected
			case `"committed"`: event.phase = .Committed
			case `"finished"`: event.phase = .Finished
			case `"failed"`: event.phase = .Failed
			case `"blocked"`: event.phase = .Blocked
			case `"renderer-gone"`: event.phase = .RendererGone
			case `"cancelled"`: event.phase = .Cancelled
			case `"destroyed"`: event.phase = .Destroyed
			case: return {}, false
			}
		case .url, .reason:
			value, valid := webview_string(data, token, allocator)
			if !valid { return {}, false }
			if field == .url { event.url = value } else { event.reason = value }
		}
	}
	if event.sequence == 0 || (event.navigation_id == 0 && event.phase != .RendererGone && event.phase != .Destroyed) {
		return {}, false
	}
	return event, true
}

setURLOpenHandler :: proc(self: ^Core, handler: URLOpenHandler) -> Error {
	self.symbols.setURLOpenHandler(handler)
	return ensure_last_call_succeeded(self)
}

setAppReopenHandler :: proc(self: ^Core, handler: AppReopenHandler) -> Error {
	self.symbols.setAppReopenHandler(handler)
	return ensure_last_call_succeeded(self)
}

// Override the default quit behaviour. Pass nil to restore the SDK default
// (stop the event loop so runMainThread returns).
setQuitRequestedHandler :: proc(self: ^Core, handler: QuitRequestedHandler) -> Error {
	g_quit_requested_user_handler = handler
	self.symbols.setQuitRequestedHandler(quit_requested_trampoline)
	return ensure_last_call_succeeded(self)
}

// When enabled (the default), closing the last window quits the app.
setExitOnLastWindowClosed :: proc(self: ^Core, enabled: bool) -> Error {
	self.symbols.setExitOnLastWindowClosed(enabled)
	return ensure_last_call_succeeded(self)
}

stopEventLoop :: proc(self: ^Core) -> Error {
	self.symbols.stopEventLoop()
	return ensure_last_call_succeeded(self)
}

waitForShutdownComplete :: proc(self: ^Core, timeout_ms: c.int) -> Error {
	self.symbols.waitForShutdownComplete(timeout_ms)
	return ensure_last_call_succeeded(self)
}

forceExit :: proc(self: ^Core, code: c.int) -> ! {
	self.symbols.forceExit(code)
	os.exit(int(code))
}

quitGracefully :: proc(self: ^Core, code: c.int) -> ! {
	// Core records the code before stopping the loop so the main thread, which
	// exits as soon as the loop returns, reports it too.
	self.symbols.quitGracefully(code, 5000)
	forceExit(self, code)
}

wgpuCreateSurfaceForView :: proc(self: ^Core, instance_ptr: rawptr, view_ptr: rawptr) -> (surface_ptr: rawptr, err: Error) {
	surface_ptr = self.symbols.wgpuCreateSurfaceForView(instance_ptr, view_ptr)
	ensure_last_call_succeeded(self) or_return
	return surface_ptr, .None
}

wgpuCreateAdapterDeviceMainThread :: proc(
	self: ^Core,
	instance_ptr: rawptr,
	surface_ptr: rawptr,
	out_adapter_device: rawptr,
) -> Error {
	self.symbols.wgpuCreateAdapterDeviceMainThread(instance_ptr, surface_ptr, out_adapter_device)
	return ensure_last_call_succeeded(self)
}

wgpuSurfaceConfigureMainThread :: proc(self: ^Core, surface_ptr: rawptr, config_ptr: rawptr) -> Error {
	self.symbols.wgpuSurfaceConfigureMainThread(surface_ptr, config_ptr)
	return ensure_last_call_succeeded(self)
}

wgpuSurfaceGetCurrentTextureMainThread :: proc(self: ^Core, surface_ptr: rawptr, surface_texture_ptr: rawptr) -> Error {
	self.symbols.wgpuSurfaceGetCurrentTextureMainThread(surface_ptr, surface_texture_ptr)
	return ensure_last_call_succeeded(self)
}

wgpuSurfacePresentMainThread :: proc(self: ^Core, surface_ptr: rawptr) -> (result: i32, err: Error) {
	result = self.symbols.wgpuSurfacePresentMainThread(surface_ptr)
	ensure_last_call_succeeded(self) or_return
	return result, .None
}

// Blocks running the native event loop until the app quits.
runMainThread :: proc(self: ^Core, app_info: AppInfo) -> Error {
	identifier_z := dupe_cstring(self, app_info.identifier)
	defer delete(identifier_z, self.allocator)
	name_z := dupe_cstring(self, app_info.name)
	defer delete(name_z, self.allocator)
	channel_z := dupe_cstring(self, app_info.channel)
	defer delete(channel_z, self.allocator)

	status := self.symbols.electrobun_core_run_main_thread(identifier_z, name_z, channel_z, 0)
	if status != 0 {
		return error_from_last_error(last_error_string(self))
	}
	return .None
}

// ---------------------------------------------------------------------------
// Convenience callbacks / process helpers
// ---------------------------------------------------------------------------

quit :: proc(code: int) -> ! {
	os.exit(code)
}

allowAllNavigation :: proc "c" (_: u32, _: cstring) -> u32 {
	return 1
}

noopWebviewEvent :: proc "c" (_: u32, _: cstring, _: cstring) {
}

noopWebviewPostMessage :: proc "c" (_: u32, _: cstring) {
}

// ---------------------------------------------------------------------------
// Overload groups / aliases mirroring the zig SDK's method names
// ---------------------------------------------------------------------------

// zig: Core.load
load :: coreLoad
// zig: Core.close / WgpuNative.close / BrowserWindowRef.close
close :: proc {
	coreClose,
	wgpuNativeClose,
	windowClose,
}
// zig: Core.setWindowButtonPosition / BrowserWindowRef.setWindowButtonPosition
setWindowButtonPosition :: proc {
	coreSetWindowButtonPosition,
	windowSetWindowButtonPosition,
}
getWindowButtonPosition :: proc {
	coreGetWindowButtonPosition,
	windowGetWindowButtonPosition,
}
// zig: OwnedAppInfo.deinit / Paths.deinit / WindowRegistry.deinit / BundlePaths.deinit
deinit :: proc {
	ownedAppInfoDeinit,
	pathsDeinit,
	windowRegistryDeinit,
	bundlePathsDeinit,
	updaterStateDeinit,
	updaterLocalInfoDeinit,
	updaterRequestResultDeinit,
	updaterEventsDeinit,
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

@(private = "file")
clone_string :: proc(value: string, allocator: runtime.Allocator) -> string {
	result, _ := strings.clone(value, allocator)
	return result
}

@(private = "file")
join_path :: proc(allocator: runtime.Allocator, parts: []string) -> string {
	result, _ := filepath.join(parts, allocator)
	return result
}

@(private = "file")
dupe_cstring :: proc(self: ^Core, value: string) -> cstring {
	result, _ := strings.clone_to_cstring(value, self.allocator)
	return result
}

@(private = "file")
last_error_string :: proc(self: ^Core) -> string {
	return string(self.symbols.electrobun_core_last_error())
}

@(private = "file")
ensure_last_call_succeeded :: proc(self: ^Core) -> Error {
	message := last_error_string(self)
	if len(message) != 0 {
		return error_from_last_error(message)
	}
	return .None
}

@(private = "file")
error_from_last_error :: proc(message: string) -> Error {
	if len(message) != 0 {
		fmt.eprintf("[electrobun-odin] core error: %s\n", message)
	}
	return .ElectrobunCoreFailure
}

@(private = "file")
missing_symbol_name :: proc(table: ^$T) -> (name: string, missing: bool) {
	for field in reflect.struct_fields_zipped(T) {
		if field.name == "__handle" || !reflect.is_procedure(field.type) || optional_core_symbol(field.name) {
			continue
		}
		field_ptr := rawptr(uintptr(table) + field.offset)
		if (^rawptr)(field_ptr)^ == nil {
			return field.name, true
		}
	}
	return "", false
}

@(private = "file")
optional_core_symbol :: proc(name: string) -> bool {
	switch name {
	case "electrobunSidecarStart", "electrobunSidecarReady", "electrobunSidecarRead", "electrobunSidecarWrite",
	     "electrobunSidecarCloseInput", "electrobunSidecarWait", "electrobunSidecarCancel",
	     "electrobunSidecarRelease":
		return true
	case "electrobunWriteClipboard", "electrobunReadClipboard":
		return true
	case "electrobunSetTrayTooltip", "electrobunSetTrayClickHandler", "electrobunSetTrayMenuTrigger",
	     "electrobunPopupTrayMenu", "electrobunUpdateTrayMenu", "electrobunGetTrayBounds", "electrobunGetTrayPopupBounds":
		return true
	case "electrobunGetPowerState", "electrobunSetPowerEventHandler", "electrobunAcquireSleepInhibitor",
	     "electrobunReleaseSleepInhibitor", "electrobunReleaseAllSleepInhibitors":
		return true
	case "electrobunGetSystemAppearance", "electrobunSetSystemAppearanceChangeHandler":
		return true
	case "electrobunSetWindowContentLimits", "electrobunSetWindowResizable", "electrobunSetWindowParent",
	     "electrobunSetDisplayChangeHandler", "electrobunCopyDisplayJSON", "electrobunBestDisplay",
	     "electrobunLogicalToPhysical", "electrobunPhysicalToLogical":
		return true
	case "electrobunListWindowIds", "getWindowContentSize", "getWindowContentOrigin", "webviewFocus",
	     "setTrayImage", "setTrayMenu", "notificationCapabilities", "setNotificationHandler",
	     "showNotificationWithOptions", "clipboardCopyPNG", "clipboardWriteImage":
		return true
	case "updaterConfigure", "updaterRequest", "updaterGetState", "updaterGetEvents", "updaterShutdown":
		return true
	case "electrobunSetFileDrop", "electrobunReadFileDrop", "electrobunDragFiles",
	     "electrobunReadDragFiles", "electrobunReleaseDragFiles":
		return true
	case "electrobunConfigureWebviewDownloads", "electrobunReadWebviewDownload", "electrobunControlWebviewDownload":
		return true
	case "electrobunWebviewOutputCapabilities", "electrobunStartWebviewOutput", "electrobunReadWebviewOutput",
	     "electrobunGetWebviewOutputDocument", "electrobunStartWebviewOutputForDocument",
	     "electrobunCancelWebviewOutput", "electrobunReleaseWebviewOutput":
		return true
	case "electrobunSaveAs", "electrobunReadSaveAs", "electrobunCancelSaveAs", "electrobunReleaseSaveAs":
		return true
	case "electrobunGetLoginItem", "electrobunSetLoginItem", "electrobunRelaunchApproved":
		return true
	case "electrobunConfigureSessionNetwork", "electrobunReadSessionNetwork":
		return true
	case "electrobunInstallWebviewResources", "electrobunReadWebviewResourceEvent",
	     "electrobunBeginWebviewResourceResponse", "electrobunWriteWebviewResource", "electrobunCancelWebviewResource":
		return true
	case "electrobunConfigureWebviewPolicy", "electrobunReadWebviewRequest", "electrobunReplyWebviewRequest":
		return true
	case "electrobunSetWebviewLifecycleWakeHandler", "electrobunReadWebviewLifecycleEvent", "electrobunGetWebviewLifecycleState":
		return true
	case "electrobunSetLaunchWakeHandler", "electrobunReadLaunchEvent",
	     "electrobunClaimInstance", "electrobunReleaseInstance":
		return true
	case "installationConfigure", "getInstallationId":
		return true
	case "insightsConfigure", "insightsTrack", "insightsIdentify", "insightsReset",
	     "insightsSetEnabled", "insightsGetInstallationId", "insightsFlush", "insightsShutdown":
		return true
	}
	return false
}

@(private = "file")
read_file_cstring :: proc(self: ^Core, path: string) -> (result: cstring, err: Error) {
	data, read_err := os.read_entire_file(path, self.allocator)
	if read_err != nil {
		return nil, .FileReadFailed
	}
	defer delete(data, self.allocator)
	result, _ = strings.clone_to_cstring(string(data), self.allocator)
	return result, .None
}

// --- JSON helpers ----------------------------------------------------------

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, value: string) {
	data, err := json.marshal(value, {}, context.temp_allocator)
	if err == nil {
		strings.write_string(b, string(data))
	} else {
		strings.write_string(b, "\"\"")
	}
}

@(private = "file")
write_opt_string_value :: proc(b: ^strings.Builder, value: Maybe(string)) {
	if v, ok := value.?; ok {
		write_json_string(b, v)
	} else {
		strings.write_string(b, "null")
	}
}

@(private = "file")
write_opt_bool_value :: proc(b: ^strings.Builder, value: Maybe(bool)) {
	if v, ok := value.?; ok {
		strings.write_string(b, "true" if v else "false")
	} else {
		strings.write_string(b, "null")
	}
}

@(private = "file")
write_opt_f64_value :: proc(b: ^strings.Builder, value: Maybe(f64)) {
	if v, ok := value.?; ok {
		strings.write_f64(b, v, 'g')
	} else {
		strings.write_string(b, "null")
	}
}

// Emits every field, using null for unset optionals (mirrors zig's
// std.json.stringify of the Cookie struct).
@(private = "file")
marshal_cookie :: proc(allocator: runtime.Allocator, cookie: Cookie) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\"name\":")
	write_json_string(&b, cookie.name)
	strings.write_string(&b, ",\"value\":")
	write_json_string(&b, cookie.value)
	strings.write_string(&b, ",\"domain\":")
	write_opt_string_value(&b, cookie.domain)
	strings.write_string(&b, ",\"path\":")
	write_opt_string_value(&b, cookie.path)
	strings.write_string(&b, ",\"secure\":")
	write_opt_bool_value(&b, cookie.secure)
	strings.write_string(&b, ",\"httpOnly\":")
	write_opt_bool_value(&b, cookie.httpOnly)
	strings.write_string(&b, ",\"sameSite\":")
	write_opt_string_value(&b, cookie.sameSite)
	strings.write_string(&b, ",\"expirationDate\":")
	write_opt_f64_value(&b, cookie.expirationDate)
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
marshal_cookie_filter :: proc(allocator: runtime.Allocator, filter: CookieFilter) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\"url\":")
	write_opt_string_value(&b, filter.url)
	strings.write_string(&b, ",\"name\":")
	write_opt_string_value(&b, filter.name)
	strings.write_string(&b, ",\"domain\":")
	write_opt_string_value(&b, filter.domain)
	strings.write_string(&b, ",\"path\":")
	write_opt_string_value(&b, filter.path)
	strings.write_string(&b, ",\"secure\":")
	write_opt_bool_value(&b, filter.secure)
	strings.write_string(&b, ",\"session\":")
	write_opt_bool_value(&b, filter.session)
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
number_from_value :: proc(value: json.Value) -> (result: f64, ok: bool) {
	#partial switch v in value {
	case json.Float:
		return f64(v), true
	case json.Integer:
		return f64(v), true
	}
	return 0, false
}

@(private = "file")
object_string :: proc(obj: json.Object, key: string) -> (result: string, ok: bool) {
	value, found := obj[key]
	if !found {
		return "", false
	}
	s, is_string := value.(json.String)
	if !is_string {
		return "", false
	}
	return s, true
}

@(private = "file")
object_number :: proc(obj: json.Object, key: string) -> (result: f64, ok: bool) {
	value, found := obj[key]
	if !found {
		return 0, false
	}
	return number_from_value(value)
}

@(private = "file")
object_bool :: proc(obj: json.Object, key: string) -> (result: bool, ok: bool) {
	value, found := obj[key]
	if !found {
		return false, false
	}
	v, is_bool := value.(json.Boolean)
	if !is_bool {
		return false, false
	}
	return v, true
}

@(private = "file")
rect_from_value :: proc(value: json.Value) -> (rect: Rect, ok: bool) {
	obj, is_object := value.(json.Object)
	if !is_object {
		return {}, false
	}
	x, x_ok := object_number(obj, "x")
	y, y_ok := object_number(obj, "y")
	width, width_ok := object_number(obj, "width")
	height, height_ok := object_number(obj, "height")
	if !x_ok || !y_ok || !width_ok || !height_ok {
		return {}, false
	}
	return Rect{x = x, y = y, width = width, height = height}, true
}

@(private = "file")
parse_rect_json :: proc(allocator: runtime.Allocator, text: string) -> (rect: Rect, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return {}, .InvalidRectJson
	}
	defer json.destroy_value(value, allocator)

	result, ok := rect_from_value(value)
	if !ok {
		return {}, .InvalidRectJson
	}
	return result, .None
}

@(private = "file")
display_from_value :: proc(value: json.Value) -> (display: Display, ok: bool) {
	obj, is_object := value.(json.Object)
	if !is_object {
		return {}, false
	}
	id, id_ok := object_number(obj, "id")
	if !id_ok {
		return {}, false
	}
	bounds, bounds_ok := rect_from_value(obj["bounds"])
	work_area, work_area_ok := rect_from_value(obj["workArea"])
	if !bounds_ok || !work_area_ok {
		return {}, false
	}
	scale_factor, _ := object_number(obj, "scaleFactor")
	is_primary, _ := object_bool(obj, "isPrimary")
	return Display{
			id = i64(id),
			bounds = bounds,
			workArea = work_area,
			scaleFactor = scale_factor,
			isPrimary = is_primary,
		},
		true
}

@(private = "file")
parse_display_json :: proc(allocator: runtime.Allocator, text: string) -> (display: Display, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return {}, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	result, ok := display_from_value(value)
	if !ok {
		return {}, .InvalidJson
	}
	return result, .None
}

@(private = "file")
parse_displays_json :: proc(allocator: runtime.Allocator, text: string) -> (displays: []Display, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return nil, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	arr, is_array := value.(json.Array)
	if !is_array {
		return nil, .InvalidJson
	}

	result := make([]Display, len(arr), allocator)
	for item, index in arr {
		display, ok := display_from_value(item)
		if !ok {
			delete(result, allocator)
			return nil, .InvalidJson
		}
		result[index] = display
	}
	return result, .None
}

@(private = "file")
parse_dialog_paths_json :: proc(allocator: runtime.Allocator, text: string) -> (paths: []string, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return nil, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	arr, is_array := value.(json.Array)
	if !is_array {
		return nil, .InvalidJson
	}

	result := make([]string, len(arr), allocator)
	for item, index in arr {
		path, is_string := item.(json.String)
		if !is_string {
			for previous_index := 0; previous_index < index; previous_index += 1 {
				delete(result[previous_index], allocator)
			}
			delete(result, allocator)
			return nil, .InvalidJson
		}
		result[index] = clone_string(string(path), allocator)
	}
	return result, .None
}

@(private = "file")
parse_point_json :: proc(allocator: runtime.Allocator, text: string) -> (point: Point, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return {}, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	obj, is_object := value.(json.Object)
	if !is_object {
		return {}, .InvalidJson
	}
	x, x_ok := object_number(obj, "x")
	y, y_ok := object_number(obj, "y")
	if !x_ok || !y_ok {
		return {}, .InvalidJson
	}
	return Point{x = x, y = y}, .None
}

@(private = "file")
cookie_from_object :: proc(allocator: runtime.Allocator, obj: json.Object) -> (cookie: Cookie) {
	if name, ok := object_string(obj, "name"); ok {
		cookie.name = clone_string(name, allocator)
	}
	if value, ok := object_string(obj, "value"); ok {
		cookie.value = clone_string(value, allocator)
	}
	if domain, ok := object_string(obj, "domain"); ok {
		cookie.domain = clone_string(domain, allocator)
	}
	if path, ok := object_string(obj, "path"); ok {
		cookie.path = clone_string(path, allocator)
	}
	if secure, ok := object_bool(obj, "secure"); ok {
		cookie.secure = secure
	}
	if http_only, ok := object_bool(obj, "httpOnly"); ok {
		cookie.httpOnly = http_only
	}
	if same_site, ok := object_string(obj, "sameSite"); ok {
		cookie.sameSite = clone_string(same_site, allocator)
	}
	if expiration_date, ok := object_number(obj, "expirationDate"); ok {
		cookie.expirationDate = expiration_date
	}
	return cookie
}

@(private = "file")
parse_cookies_json :: proc(allocator: runtime.Allocator, text: string) -> (cookies: []Cookie, err: Error) {
	value, parse_err := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if parse_err != .None {
		return nil, .InvalidJson
	}
	defer json.destroy_value(value, allocator)

	arr, is_array := value.(json.Array)
	if !is_array {
		return nil, .InvalidJson
	}

	result := make([]Cookie, len(arr), allocator)
	for item, index in arr {
		obj, is_object := item.(json.Object)
		if !is_object {
			continue
		}
		result[index] = cookie_from_object(allocator, obj)
	}
	return result, .None
}

// --- Paths helpers ---------------------------------------------------------

@(private = "file")
get_home_dir :: proc(allocator: runtime.Allocator) -> (home: string, err: Error) {
	when ODIN_OS == .Windows {
		if value, found := os.lookup_env("USERPROFILE", allocator); found {
			return value, .None
		}
	}
	if value, found := os.lookup_env("HOME", allocator); found {
		return value, .None
	}
	return "", .EnvVarNotFound
}

@(private = "file")
env_or_join :: proc(allocator: runtime.Allocator, env_name: string, fallback_parts: []string) -> string {
	if value, found := os.lookup_env(env_name, allocator); found {
		return value
	}
	return join_path(allocator, fallback_parts)
}

@(private = "file")
get_app_data_dir :: proc(allocator: runtime.Allocator, home: string) -> string {
	when ODIN_OS == .Darwin {
		return join_path(allocator, {home, "Library", "Application Support"})
	} else when ODIN_OS == .Windows {
		return env_or_join(allocator, "LOCALAPPDATA", {home, "AppData", "Local"})
	} else {
		return env_or_join(allocator, "XDG_DATA_HOME", {home, ".local", "share"})
	}
}

@(private = "file")
get_cache_dir :: proc(allocator: runtime.Allocator, home: string) -> string {
	when ODIN_OS == .Darwin {
		return join_path(allocator, {home, "Library", "Caches"})
	} else when ODIN_OS == .Windows {
		return env_or_join(allocator, "LOCALAPPDATA", {home, "AppData", "Local"})
	} else {
		return env_or_join(allocator, "XDG_CACHE_HOME", {home, ".cache"})
	}
}

@(private = "file")
get_logs_dir :: proc(allocator: runtime.Allocator, home: string) -> string {
	when ODIN_OS == .Darwin {
		return join_path(allocator, {home, "Library", "Logs"})
	} else when ODIN_OS == .Windows {
		return env_or_join(allocator, "LOCALAPPDATA", {home, "AppData", "Local"})
	} else {
		return env_or_join(allocator, "XDG_STATE_HOME", {home, ".local", "state"})
	}
}

@(private = "file")
get_config_dir :: proc(allocator: runtime.Allocator, home: string) -> string {
	when ODIN_OS == .Darwin {
		return join_path(allocator, {home, "Library", "Application Support"})
	} else when ODIN_OS == .Windows {
		return env_or_join(allocator, "APPDATA", {home, "AppData", "Roaming"})
	} else {
		return env_or_join(allocator, "XDG_CONFIG_HOME", {home, ".config"})
	}
}

@(private = "file")
get_temp_dir :: proc(allocator: runtime.Allocator, home: string) -> string {
	when ODIN_OS == .Windows {
		if value, found := os.lookup_env("TEMP", allocator); found {
			return value
		}
		if value, found := os.lookup_env("TMP", allocator); found {
			return value
		}
		return join_path(allocator, {home, "AppData", "Local", "Temp"})
	} else {
		if value, found := os.lookup_env("TMPDIR", allocator); found {
			return value
		}
		return clone_string("/tmp", allocator)
	}
}

@(private = "file")
get_user_dir :: proc(
	allocator: runtime.Allocator,
	home: string,
	mac_name: string,
	win_name: string,
	xdg_key: string,
	fallback_name: string,
) -> string {
	when ODIN_OS == .Darwin {
		return join_path(allocator, {home, mac_name})
	} else when ODIN_OS == .Windows {
		return join_path(allocator, {home, win_name})
	} else {
		return linux_xdg_user_dir(allocator, home, xdg_key, fallback_name)
	}
}

@(private = "file")
linux_xdg_user_dir :: proc(
	allocator: runtime.Allocator,
	home: string,
	key: string,
	fallback_name: string,
) -> string {
	config_path := join_path(allocator, {home, ".config", "user-dirs.dirs"})
	defer delete(config_path, allocator)

	fallback := join_path(allocator, {home, fallback_name})

	content, read_err := os.read_entire_file(config_path, allocator)
	if read_err != nil {
		return fallback
	}
	defer delete(content, allocator)

	iterator := string(content)
	for line in strings.split_lines_iterator(&iterator) {
		trimmed := strings.trim(line, " \t\r")
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}

		eq_index := strings.index_byte(trimmed, '=')
		if eq_index < 0 {
			continue
		}
		line_key := trimmed[:eq_index]
		if line_key != key {
			continue
		}

		value := strings.trim(trimmed[eq_index + 1:], " \t\r")
		if len(value) >= 2 && value[0] == '"' && value[len(value) - 1] == '"' {
			value = value[1:len(value) - 1]
		}

		replaced, was_allocation := strings.replace_all(value, "$HOME", home, allocator)
		if !was_allocation {
			replaced = clone_string(replaced, allocator)
		}
		delete(fallback, allocator)
		return replaced
	}

	return fallback
}

@(private = "file")
build_app_scoped_dir :: proc(allocator: runtime.Allocator, base: string, app_info: AppInfo) -> string {
	if len(app_info.identifier) == 0 || len(app_info.channel) == 0 {
		return clone_string(base, allocator)
	}
	install_root_name := effective_install_root_name(allocator, app_info.channel)
	defer delete(install_root_name, allocator)
	return join_path(allocator, {base, app_info.identifier, install_root_name})
}

@(private = "file")
is_safe_install_root_name :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 256 || value == "." || value == ".." {
		return false
	}
	for byte in value {
		if byte < 0x20 || byte == 0x7f || byte == '/' || byte == '\\' {
			return false
		}
	}
	when ODIN_OS == .Windows {
		if value[len(value) - 1] == ' ' || value[len(value) - 1] == '.' {
			return false
		}
		for invalid in "\"%*:<>?|" {
			if strings.index_byte(value, u8(invalid)) >= 0 {
				return false
			}
		}
	}
	return true
}

@(private = "file")
effective_install_root_name :: proc(allocator: runtime.Allocator, fallback: string) -> string {
	if candidate, found := os.lookup_env(INSTALL_ROOT_NAME_ENVIRONMENT_VARIABLE, allocator); found {
		if is_safe_install_root_name(candidate) {
			return candidate
		}
		delete(candidate, allocator)
	}
	return clone_string(fallback, allocator)
}

@(private = "file")
UISymbols :: struct {
	__handle: dynlib.Library,
	ebui_create: proc "c" () -> u32,
	ebui_create_headless: proc "c" () -> u32,
	ebui_destroy: proc "c" (a0: u32),
	ebui_scope_create: proc "c" (a0: u32, a1: u32) -> u32,
	ebui_scope_set_number: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint, a4: f64) -> u32,
	ebui_scope_set_bool: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint, a4: bool) -> u32,
	ebui_scope_set_string: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint, a4: [^]u8, a5: uint) -> u32,
	ebui_scope_set_action: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint, a4: u32) -> bool,
	ebui_poll_action: proc "c" (a0: u32) -> u32,
	ebui_template_compile: proc "c" (a0: u32, a1: [^]u8, a2: uint) -> u32,
	ebui_template_mount: proc "c" (a0: u32, a1: u32, a2: u32, a3: u32, a4: u32) -> u32,
	ebui_add_stylesheet: proc "c" (a0: u32, a1: [^]u8, a2: uint) -> uint,
	ebui_query_selector: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint) -> u32,
	ebui_get_value: proc "c" (a0: u32, a1: u32, a2: ^uint) -> [^]u8,
	ebui_set_value: proc "c" (a0: u32, a1: u32, a2: [^]u8, a3: uint),
	ebui_get_rect: proc "c" (a0: u32, a1: u32, a2: ^f32) -> bool,
	ebui_attach_wgpu_view: proc "c" (a0: u32, a1: rawptr, a2: cstring) -> bool,
	ebui_detach_view: proc "c" (a0: u32),
	ebui_update: proc "c" (a0: u32, a1: f64) -> bool,
	ebui_pointer: proc "c" (a0: u32, a1: u8, a2: f32, a3: f32, a4: u8, a5: u8),
	ebui_resize: proc "c" (a0: u32, a1: f32, a2: f32, a3: f32),
	ebui_request_frame: proc "c" (a0: u32),
	ebui_host_frames: proc "c" (a0: u32) -> u64,
}

// GPU UI uses the bundled native library. Register nonzero action tokens
// before mounting and poll them from the app loop. Close before removing view.
GPUUI :: struct {
	symbols: UISymbols,
	id, scope: u32,
	attached: bool,
}

gpuUILoad :: proc(allocator := context.allocator) -> (ui: GPUUI, err: Error) {
	paths := resolveBundlePaths(allocator) or_return
	defer bundlePathsDeinit(&paths, allocator)
	when ODIN_OS == .Windows {
		file :: "ElectrobunUI.dll"
	} else when ODIN_OS == .Darwin {
		file :: "libElectrobunUI.dylib"
	} else {
		file :: "libElectrobunUI.so"
	}
	path := join_path(allocator, {paths.exe_dir, file})
	defer delete(path, allocator)
	return gpuUIOpen(path, false)
}

@(private)
gpuUIOpen :: proc(path: string, headless: bool) -> (ui: GPUUI, err: Error) {
	count, _ := dynlib.initialize_symbols(&ui.symbols, path)
	if count == -1 || ui.symbols.__handle == nil {return {}, .LibraryLoadFailed}
	if _, missing := missing_symbol_name(&ui.symbols); missing {
		dynlib.unload_library(ui.symbols.__handle)
		return {}, .MissingCoreSymbol
	}
	ui.id = ui.symbols.ebui_create_headless() if headless else ui.symbols.ebui_create()
	ui.scope = ui.symbols.ebui_scope_create(ui.id, 0)
	if ui.scope == 0 {
		gpuUIClose(&ui)
		return {}, .ElectrobunCoreFailure
	}
	return ui, .None
}

gpuUIClose :: proc(ui: ^GPUUI) {
	if ui.symbols.__handle == nil {return}
	if ui.attached {ui.symbols.ebui_detach_view(ui.id)}
	ui.symbols.ebui_destroy(ui.id)
	// Keep callbacks queued on the native loop valid after detach.
	if !ui.attached {dynlib.unload_library(ui.symbols.__handle)}
	ui^ = {}
}

gpuUIAttach :: proc(ui: ^GPUUI, core: ^Core, view: u32, allocator := context.allocator) -> Error {
	if ui.attached || ui.id == 0 {return .ElectrobunCoreFailure}
	ptr := getWGPUViewPointer(core, view) or_return
	paths := resolveBundlePaths(allocator) or_return
	defer bundlePathsDeinit(&paths, allocator)
	path := join_path(allocator, {paths.exe_dir, WGPU_LIB_NAME})
	defer delete(path, allocator)
	dawn, alloc_err := strings.clone_to_cstring(path, allocator)
	if alloc_err != nil {return .AllocationFailed}
	defer delete(dawn, allocator)
	ui.attached = ui.symbols.ebui_attach_wgpu_view(ui.id, ptr, dawn)
	return .None if ui.attached else .ElectrobunCoreFailure
}

gpuUISetNumber :: proc(ui: ^GPUUI, name: string, v: f64) -> bool {
	return ui.symbols.ebui_scope_set_number(ui.id, ui.scope, raw_data(name), uint(len(name)), v) != 0
}
gpuUISetText :: proc(ui: ^GPUUI, name, v: string) -> bool {
	return ui.symbols.ebui_scope_set_string(ui.id, ui.scope, raw_data(name), uint(len(name)), raw_data(v), uint(len(v))) != 0
}
gpuUISetBool :: proc(ui: ^GPUUI, name: string, v: bool) -> bool {
	return ui.symbols.ebui_scope_set_bool(ui.id, ui.scope, raw_data(name), uint(len(name)), v) != 0
}
gpuUIOn :: proc(ui: ^GPUUI, name: string, token: u32) -> bool {
	return ui.symbols.ebui_scope_set_action(ui.id, ui.scope, raw_data(name), uint(len(name)), token)
}
gpuUIPollAction :: proc(ui: ^GPUUI) -> u32 {
	return ui.symbols.ebui_poll_action(ui.id)
}
gpuUIMount :: proc(ui: ^GPUUI, html, css: string) -> Error {
	s := &ui.symbols
	if css != "" && s.ebui_add_stylesheet(ui.id, raw_data(css), uint(len(css))) == 0 {return .ElectrobunCoreFailure}
	t := s.ebui_template_compile(ui.id, raw_data(html), uint(len(html)))
	if t == 0 || s.ebui_template_mount(ui.id, t, ui.scope, 0, 0) == 0 {return .ElectrobunCoreFailure}
	return .None
}

@(private)
gpuUINode :: proc(ui: ^GPUUI, selector: string) -> u32 {
	return ui.symbols.ebui_query_selector(ui.id, 0, raw_data(selector), uint(len(selector)))
}

// The caller owns the returned string.
gpuUIValue :: proc(ui: ^GPUUI, selector: string, allocator := context.allocator) -> (string, bool) {
	node := gpuUINode(ui, selector)
	if node == 0 {return "", false}
	size: uint
	ptr := ui.symbols.ebui_get_value(ui.id, node, &size)
	if ptr == nil {return "", false}
	result, err := strings.clone(string(ptr[:int(size)]), allocator)
	return result, err == nil
}
gpuUISetValue :: proc(ui: ^GPUUI, selector, value: string) -> bool {
	node := gpuUINode(ui, selector)
	if node == 0 {return false}
	ui.symbols.ebui_set_value(ui.id, node, raw_data(value), uint(len(value)))
	return true
}
gpuUIBounds :: proc(ui: ^GPUUI, selector: string) -> (Rect, bool) {
	node := gpuUINode(ui, selector)
	r: [4]f32
	if node == 0 || !ui.symbols.ebui_get_rect(ui.id, node, &r[0]) {return {}, false}
	return Rect{f64(r[0]), f64(r[1]), f64(r[2]), f64(r[3])}, true
}
gpuUIPositionWebview :: proc(ui: ^GPUUI, core: ^Core, id: u32, selector: string, masks := "[]") -> Error {
	frame, ok := gpuUIBounds(ui, selector)
	if !ok {return .ElectrobunCoreFailure}
	return resizeWebview(core, id, frame, masks)
}
gpuUIResize :: proc(ui: ^GPUUI, w, h, scale: f32) {ui.symbols.ebui_resize(ui.id, w, h, scale)}
gpuUIUpdate :: proc(ui: ^GPUUI, seconds: f64) -> bool {return ui.symbols.ebui_update(ui.id, seconds)}
gpuUIPointer :: proc(ui: ^GPUUI, kind: u8, x, y: f32) {ui.symbols.ebui_pointer(ui.id, kind, x, y, 0, 0)}
gpuUIFrames :: proc(ui: ^GPUUI) -> u64 {return ui.symbols.ebui_host_frames(ui.id)}
gpuUIRequestFrame :: proc(ui: ^GPUUI) {ui.symbols.ebui_request_frame(ui.id)}
