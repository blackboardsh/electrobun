const std = @import("std");
const builtin = @import("builtin");

pub const install_root_name_environment_variable = "ELECTROBUN_INSTALL_ROOT_NAME";

// Zig's std.DynLib does not support Windows. Keep the SDK's loader
// surface consistent there by using the equivalent Win32 APIs directly.
const WindowsDynamicLibrary = struct {
    const win = std.os.windows;

    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn FreeLibrary(hModule: win.HMODULE) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetProcAddress(hModule: win.HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?win.FARPROC;

    module: win.HMODULE,

    fn open(allocator: std.mem.Allocator, path: []const u8) !WindowsDynamicLibrary {
        const path_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(path_w);
        const module = LoadLibraryW(path_w.ptr) orelse return error.FileNotFound;
        return .{ .module = module };
    }

    fn close(self: *WindowsDynamicLibrary) void {
        _ = FreeLibrary(self.module);
    }

    pub fn lookup(self: *WindowsDynamicLibrary, comptime T: type, name: [:0]const u8) ?T {
        const address = GetProcAddress(self.module, name.ptr) orelse return null;
        return @ptrCast(@alignCast(address));
    }
};

const DynamicLibrary = if (builtin.os.tag == .windows) WindowsDynamicLibrary else std.DynLib;

fn openDynamicLibrary(allocator: std.mem.Allocator, path: []const u8) !DynamicLibrary {
    if (builtin.os.tag == .windows) {
        return DynamicLibrary.open(allocator, path);
    }
    return DynamicLibrary.open(path);
}

// The SDK owns a lazily-initialized event-loop-free Io implementation so its
// allocator-based public API keeps working without threading `std.Io` through
// every call site. Apps with their own `Io` can keep using it side by side.
var io_state: struct {
    status: std.atomic.Value(u8) = .init(0), // 0 = uninitialized, 1 = initializing, 2 = ready
    threaded: std.Io.Threaded = undefined,
} = .{};

/// The `std.Io` instance backing the SDK's filesystem and process helpers.
pub fn defaultIo() std.Io {
    while (true) {
        switch (io_state.status.load(.acquire)) {
            2 => return io_state.threaded.io(),
            0 => {
                if (io_state.status.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
                    io_state.threaded = std.Io.Threaded.init(std.heap.page_allocator, .{
                        .environ = processEnviron(),
                    });
                    io_state.status.store(2, .release);
                    return io_state.threaded.io();
                }
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

/// The calling process's environment variables.
pub fn processEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => blk: {
            const c_environ = std.c.environ;
            var count: usize = 0;
            while (c_environ[count] != null) : (count += 1) {}
            break :blk .{ .block = .{ .slice = @ptrCast(c_environ[0..count :null]) } };
        },
    };
}

fn getEnvVarOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    const env = processEnviron();
    if (builtin.os.tag == .windows) return env.getAlloc(allocator, key);
    const value = posixPathVariable(env.block.view().slice, key) orelse return error.EnvironmentVariableMissing;
    return allocator.dupe(u8, value);
}

// Environ.getAlloc constructs a map of every variable for each lookup.
// Preserve its last-entry-wins semantics without allocating unrelated values.
fn posixPathVariable(entries: []const [*:0]const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.reverseIterator(entries);
    while (it.next()) |entry| {
        const name = std.mem.sliceTo(entry, '=');
        if (entry[name.len] == '=' and std.mem.eql(u8, name, key))
            return std.mem.span(entry + name.len + 1);
    }
    return null;
}

test "POSIX path variables preserve exact names, empty values and the last duplicate" {
    const entries = [_][*:0]const u8{ "HOME=/old", "HOME=/data=a", "HOME_DIR=/other", "home=lower", "HOME", "TMPDIR=" };
    try std.testing.expectEqualStrings("/data=a", posixPathVariable(&entries, "HOME").?);
    try std.testing.expectEqualStrings("", posixPathVariable(&entries, "TMPDIR").?);
    try std.testing.expect(posixPathVariable(&entries, "XDG_DATA_HOME") == null);
}

fn isSafeInstallRootName(value: []const u8) bool {
    if (value.len == 0 or value.len > 256 or
        std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '/' or byte == '\\') return false;
    }
    if (builtin.os.tag == .windows) {
        if (value[value.len - 1] == ' ' or value[value.len - 1] == '.') return false;
        if (std.mem.indexOfAny(u8, value, "\"%*:<>?|") != null) return false;
    }
    return true;
}

fn effectiveInstallRootNameOwned(allocator: std.mem.Allocator, fallback: []const u8) ![]u8 {
    const candidate = getEnvVarOwned(allocator, install_root_name_environment_variable) catch
        return allocator.dupe(u8, fallback);
    if (isSafeInstallRootName(candidate)) return candidate;
    allocator.free(candidate);
    return allocator.dupe(u8, fallback);
}

pub const WindowCloseHandler = *const fn (u32) callconv(.c) void;
pub const WindowShouldCloseHandler = *const fn (u32) callconv(.c) void;
pub const WindowMoveHandler = *const fn (u32, f64, f64) callconv(.c) void;
pub const WindowResizeHandler = *const fn (u32, f64, f64, f64, f64) callconv(.c) void;
pub const WindowFocusHandler = *const fn (u32) callconv(.c) void;
pub const WindowBlurHandler = *const fn (u32) callconv(.c) void;
pub const WindowKeyHandler = *const fn (u32, u32, u32, u32, u32) callconv(.c) void;
pub const DecideNavigationHandler = *const fn (u32, [*:0]const u8) callconv(.c) u32;
pub const WebviewLifecycleWakeHandler = *const fn (webview_id: u32) callconv(.c) void;
pub const WebviewLifecyclePhase = enum(u32) {
    started = 1,
    redirected = 2,
    committed = 3,
    finished = 4,
    failed = 5,
    blocked = 6,
    @"renderer-gone" = 7,
    cancelled = 8,
    destroyed = 9,
};

/// Authoritative main-document events from Core, independent of page messages.
/// Gaps in sequence mean older events were dropped. On renderer-gone, remove
/// the view and recreate with a fresh ID. A destroyed event ends its queue.
pub const WebviewLifecycleEvent = struct {
    webviewId: u32,
    sequence: u64,
    navigationId: u64,
    documentEpoch: u64,
    phase: WebviewLifecyclePhase,
    url: []const u8,
    code: i32,
    reason: []const u8,

    const max_bytes = 32768;
};

/// Latest observed native main-document state. The committed URL excludes
/// provisional loads and same-document changes. It can be empty.
pub const WebviewLifecycleState = struct {
    webviewId: u32,
    sequence: u64,
    navigationId: u64, // Zero when there is no active navigation.
    documentEpoch: u64,
    loading: bool,
    rendererGone: bool,
    committedURL: []const u8,

    const max_bytes = WebviewLifecycleEvent.max_bytes;
};

pub const WebviewEventHandler = *const fn (u32, [*:0]const u8, [*:0]const u8) callconv(.c) void;
pub const WebviewPostMessageHandler = *const fn (u32, [*:0]const u8) callconv(.c) void;
pub const StatusItemHandler = *const fn (u32, [*:0]const u8) callconv(.c) void;
pub const GlobalShortcutHandler = *const fn ([*:0]const u8) callconv(.c) void;
pub const QuitRequestedHandler = *const fn () callconv(.c) void;
pub const LaunchWakeHandler = *const fn () callconv(.c) void;
pub const URLOpenHandler = *const fn ([*:0]const u8) callconv(.c) void;
pub const AppReopenHandler = *const fn () callconv(.c) void;

// Quit-requested plumbing.
//
// The core invokes its quit-requested handler when the last window closes (see
// `setExitOnLastWindowClosed`, on by default), when the app is asked to
// terminate (Cmd+Q), and on SIGINT/SIGTERM. The JS SDK always registers a
// handler, which is why closing the last window quits a Bun app. Zig apps used
// to leave the handler unset, so the process kept running headless after the
// last window closed. `Core.load` now installs the trampoline below so every
// Zig app gets the same default: stop the event loop, which lets
// `runMainThread` return and `main` unwind normally.
var quit_requested_stop_event_loop: ?*const fn () callconv(.c) void = null;
var quit_requested_user_handler: ?QuitRequestedHandler = null;

fn quitRequestedTrampoline() callconv(.c) void {
    if (quit_requested_user_handler) |handler| {
        handler();
        return;
    }
    if (quit_requested_stop_event_loop) |stop_event_loop| {
        stop_event_loop();
    }
}

pub const Renderer = enum {
    native,
    cef,
};

pub const LoginItemState = enum(u32) {
    disabled = 0,
    enabled = 1,
    requires_approval = 2,
    not_found = 3,

    fn decode(value: u32) !LoginItemState {
        if (value > 3) return error.ElectrobunCoreFailure;
        return @fromBackingInt(@intCast(value));
    }
};

pub const LoginItemResult = struct {
    state: LoginItemState,
    /// The OS requires user approval before this change can take effect.
    denied: bool,
};

fn validText(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text);
}

pub const InstanceOptions = struct {
    identifier: []const u8,
    channel: []const u8,
    profile: ?[]const u8 = null,
    /// Application arguments only. Keep empty strings, duplicates and "--".
    argv: []const []const u8,
    /// Omit to use the original launcher working directory.
    cwd: ?[]const u8 = null,

    fn validate(options: InstanceOptions) !void {
        if (options.identifier.len == 0) return error.InvalidArgument;
        for ([_][]const u8{ options.identifier, options.channel, options.profile orelse "" }) |text| {
            if (text.len > 4096 or !validText(text)) return error.InvalidArgument;
        }
        const cwd = options.cwd orelse "";
        const limit = 256 * 1024;
        if (cwd.len > limit or !validText(cwd)) return error.InvalidArgument;
        try validateArgs(options.argv, limit - cwd.len);
    }

    fn validateArgs(args: []const []const u8, limit: usize) !void {
        if (args.len > 4096) return error.InvalidArgument;
        var remaining = limit;
        for (args) |arg| {
            if (arg.len > remaining or !validText(arg)) return error.InvalidArgument;
            remaining -= arg.len;
        }
    }
};

fn checkCoreStatus(status: u32) !void {
    return switch (status) {
        0 => {},
        1 => error.Unavailable,
        2 => error.Denied,
        3 => error.Cancelled,
        5 => error.InvalidArgument,
        6 => error.InvalidHandle,
        7 => error.BufferTooSmall,
        8 => error.WouldBlock,
        9 => error.Closed,
        else => error.ElectrobunCoreFailure,
    };
}

pub const AppInfo = struct {
    identifier: []const u8,
    name: []const u8,
    channel: []const u8,

    /// True only for the canonical stable and canary release channels.
    pub fn isPackaged(self: AppInfo) bool {
        return std.mem.eql(u8, self.channel, "stable") or
            std.mem.eql(u8, self.channel, "canary");
    }
};

test "AppInfo packaged mode reflects build channel" {
    const base = AppInfo{ .identifier = "dev.example", .name = "Example", .channel = "" };

    try std.testing.expect(!base.isPackaged());
    try std.testing.expect(!(AppInfo{ .identifier = base.identifier, .name = base.name, .channel = "dev" }).isPackaged());
    try std.testing.expect((AppInfo{ .identifier = base.identifier, .name = base.name, .channel = "canary" }).isPackaged());
    try std.testing.expect((AppInfo{ .identifier = base.identifier, .name = base.name, .channel = "stable" }).isPackaged());
    try std.testing.expect(!(AppInfo{ .identifier = base.identifier, .name = base.name, .channel = "production" }).isPackaged());
}

pub const OwnedAppInfo = struct {
    identifier: []u8,
    name: []u8,
    channel: []u8,

    pub fn deinit(self: *const OwnedAppInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.identifier);
        allocator.free(self.name);
        allocator.free(self.channel);
    }

    pub fn borrowed(self: *const OwnedAppInfo) AppInfo {
        return .{
            .identifier = self.identifier,
            .name = self.name,
            .channel = self.channel,
        };
    }
};

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 800,
    height: f64 = 600,
};

const ScreenCaptureLayout = struct {
    x: f64,
    y: f64,
    width: u32,
    height: u32,
    byte_len: usize,
    byte_len_u64: u64,
};

fn screenCaptureLayout(rectangle: Rect) !ScreenCaptureLayout {
    if (!std.math.isFinite(rectangle.x) or
        !std.math.isFinite(rectangle.y) or
        !std.math.isFinite(rectangle.width) or
        !std.math.isFinite(rectangle.height))
    {
        return error.InvalidScreenCaptureRegion;
    }

    const max_dimension: f64 = @floatFromInt(std.math.maxInt(u32));
    if (rectangle.width <= 0 or
        rectangle.height <= 0 or
        rectangle.width != @floor(rectangle.width) or
        rectangle.height != @floor(rectangle.height) or
        rectangle.width > max_dimension or
        rectangle.height > max_dimension)
    {
        return error.InvalidScreenCaptureRegion;
    }

    const width: u32 = @intFromFloat(rectangle.width);
    const height: u32 = @intFromFloat(rectangle.height);
    const pixel_count = @as(u64, width) * @as(u64, height);
    if (pixel_count > std.math.maxInt(u64) / 4) {
        return error.InvalidScreenCaptureRegion;
    }
    const byte_len_u64 = pixel_count * 4;
    if (byte_len_u64 > std.math.maxInt(usize)) {
        return error.InvalidScreenCaptureRegion;
    }

    return .{
        .x = @floor(rectangle.x),
        .y = @floor(rectangle.y),
        .width = width,
        .height = height,
        .byte_len = @intCast(byte_len_u64),
        .byte_len_u64 = byte_len_u64,
    };
}

pub const TrafficLightOffset = struct {
    x: f64 = 0,
    y: f64 = 0,
};

pub const WindowStyle = struct {
    borderless: bool = false,
    titled: bool = true,
    closable: bool = true,
    miniaturizable: bool = true,
    resizable: bool = true,
    unified_title_and_toolbar: bool = false,
    full_screen: bool = false,
    full_size_content_view: bool = false,
    utility_window: bool = false,
    doc_modal_window: bool = false,
    nonactivating_panel: bool = false,
    hud_window: bool = false,
};

pub const WindowCallbacks = struct {
    close: ?WindowCloseHandler = null,
    should_close: ?WindowShouldCloseHandler = null,
    move: ?WindowMoveHandler = null,
    resize: ?WindowResizeHandler = null,
    focus: ?WindowFocusHandler = null,
    blur: ?WindowBlurHandler = null,
    key: ?WindowKeyHandler = null,
};

pub const WindowOptions = struct {
    title: []const u8,
    frame: Rect,
    style: WindowStyle = .{},
    title_bar_style: []const u8 = "default",
    transparent: bool = false,
    hidden: bool = false,
    activate: bool = true,
    centered: bool = false,
    traffic_light_offset: TrafficLightOffset = .{},
    callbacks: WindowCallbacks = .{},
};

pub const WebviewCallbacks = struct {
    decide_navigation: ?DecideNavigationHandler = null,
    event: ?WebviewEventHandler = null,
    event_bridge: ?WebviewPostMessageHandler = null,
    host_bridge: ?WebviewPostMessageHandler = null,
    bun_bridge: ?WebviewPostMessageHandler = null,
    internal_bridge: ?WebviewPostMessageHandler = null,
};

pub const AllowedProtocols = struct {
    views: bool = true,
    app_data: bool = false,
};

/// Generate a fresh webview key in the core's comma-separated decimal format.
/// The result borrows out. Wipe the buffer after use with std.crypto.secureZero.
/// Most callers can simply omit WebviewOptions.secret_key.
pub fn generateWebviewSecretKey(out: *[128]u8) ![:0]u8 {
    return generateWebviewSecretKeyWithIo(defaultIo(), out);
}

fn generateWebviewSecretKeyWithIo(io: std.Io, out: *[128]u8) ![:0]u8 {
    // 32 bytes × 3 digits, 31 commas and a terminating NUL fit in 128 bytes.
    std.crypto.secureZero(u8, out);
    var bytes: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    try io.randomSecure(&bytes);
    var len: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (i != 0) {
            out[len] = ',';
            len += 1;
        }
        len += std.fmt.printInt(out[len..], byte, 10, .lower, .{});
    }
    return out[0..len :0];
}

pub const WebviewOptions = struct {
    window_id: u32,
    host_webview_id: u32 = 0,
    renderer: Renderer = .native,
    url: []const u8 = "",
    frame: Rect = .{},
    auto_resize: bool = true,
    partition: []const u8 = "persist:default",
    callbacks: WebviewCallbacks = .{},
    /// Empty generates a fresh key per view, including sandboxed views.
    /// Explicit keys must contain 32 comma-separated decimal bytes.
    secret_key: []const u8 = "",
    preload: []const u8 = "",
    views_root: []const u8 = "",
    allowed_protocols: AllowedProtocols = .{},
    sandbox: bool = true,
    start_transparent: bool = false,
    start_passthrough: bool = false,
    /// Effective only for macOS native WKWebView. Other renderers return false
    /// from setWebviewSpellCheck and leave their behavior unchanged.
    spell_check: bool = false,
};

pub const WebviewResourceWakeHandler = *const fn (webview_id: u32) callconv(.c) void;

/// Local documents only. No custom preloads, bridge callbacks or app data.
pub const ResourceWebviewOptions = struct {
    window_id: u32,
    origin: []const u8,
    url: []const u8,
    wake: WebviewResourceWakeHandler,
    renderer: Renderer = .native,
    frame: Rect = .{},
    auto_resize: bool = true,
    partition: []const u8 = "persist:default",
    views_root: []const u8 = "",
    start_transparent: bool = false,
    start_passthrough: bool = false,
    spell_check: bool = false,
};

// Match CefWebviewResources::reserved for the initial navigation only.
// The browser lets ".." pop an empty segment in "a//..". Only leading
// empties can be ignored because CEF compares the first nonempty segment.
fn reservedResourceRoute(allocator: std.mem.Allocator, path: []const u8) !bool {
    const route = "__electrobun_resource";
    if (std.mem.startsWith(u8, path, "/" ++ route ++ "/")) return true;
    const end = std.mem.findAny(u8, path, "?#") orelse path.len;
    var segments = std.mem.splitAny(u8, path[0..end], "/\\");
    var depth: usize = 0;
    var reserved = false;
    while (segments.next()) |raw| {
        if (raw.len == 0 and depth == 0) continue;
        const scratch = if (std.mem.indexOfScalar(u8, raw, '%') != null) try allocator.dupe(u8, raw) else null;
        defer if (scratch) |buf| allocator.free(buf);
        const part = if (scratch) |buf| std.Uri.percentDecodeInPlace(buf) else raw;
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            depth -|= 1;
            continue;
        }
        if (depth == 0) {
            reserved = switch (builtin.os.tag) {
                .windows, .macos => std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, part, " ."), route),
                else => std.mem.eql(u8, part, route),
            };
        }
        depth += 1;
    }
    return depth != 0 and reserved;
}

pub const WebviewResourceEvent = struct {
    kind: enum { request, writable, cancelled },
    requestId: u64,
    /// A relative resource identifier, never a filesystem grant.
    path: []const u8 = "",
    range: []const u8 = "",

    const max_bytes = 32768;
    const max_id = (1 << 53) - 1;
};

pub const WebviewResourceRange = struct { offset: u64, length: u64 };

pub const WebviewDownloadWakeHandler = *const fn (webview_id: u32) callconv(.c) void;
pub const WebviewDownloadAction = enum(u32) { accept = 1, cancel = 2, pause = 3, @"resume" = 4 };
pub const WebviewDownloadPhase = enum { requested, started, progress, completed, cancelled, failed, paused };

/// Treat the suggested filename and source URL as untrusted metadata.
/// Only the trusted host may choose an absolute destination.
pub const WebviewDownload = struct {
    webviewId: u32,
    downloadId: u32,
    phase: WebviewDownloadPhase,
    canPause: bool,
    canResume: bool,
    receivedBytes: i64,
    /// -1 when the server has not supplied a total.
    totalBytes: i64,
    url: []const u8,
    filename: []const u8,
    destinationPath: []const u8,
    errorMessage: []const u8,

    const max_bytes = 256 << 10;
    const max_path_bytes = 16 << 10;
};

pub const WebviewOutputWakeHandler = *const fn (token: u64) callconv(.c) void;
pub const WebviewOutputKind = enum(u32) { print = 1, pdf = 2, snapshot = 4 };
pub const WebviewOutputCapabilities = struct {
    print: bool,
    pdf: bool,
    snapshot: bool,
    print_settings: bool,
    pdf_settings: bool,
    /// Print success reports opening the dialog only, without submission status.
    print_dialog_only: bool,
};

/// Dimensions and margins in points (72 per inch). Swap dimensions for landscape.
pub const WebviewPageSettings = struct {
    width: f64,
    height: f64,
    marginTop: f64,
    marginRight: f64,
    marginBottom: f64,
    marginLeft: f64,

    pub fn valid(self: WebviewPageSettings) bool {
        for ([_]f64{ self.width, self.height }) |size| {
            if (!std.math.isFinite(size) or size < 36 or size > 14400) return false;
        }
        for ([_]f64{ self.marginTop, self.marginRight, self.marginBottom, self.marginLeft }) |margin| {
            if (!std.math.isFinite(margin) or margin < 0) return false;
        }
        return self.marginLeft + self.marginRight <= self.width - 1 and self.marginTop + self.marginBottom <= self.height - 1;
    }
};

pub const WebviewOutputOptions = struct {
    kind: WebviewOutputKind,
    /// Absolute host path for PDF or viewport PNG. Existing files are never replaced.
    path: ?[]const u8 = null,
    settings: ?WebviewPageSettings = null,
};

pub const WebviewPolicy = struct {
    pub const Grant = enum { camera, microphone, geolocation };

    /// Exact lowercase HTTPS or views:// origin, without a trailing slash.
    origin: []const u8,
    methods: []const []const u8 = &.{},
    grants: []const Grant = &.{},
};

/// A separate options type keeps custom preloads, legacy bridge callbacks
/// and app-data protocol access out of the strict creation path.
pub const PolicyWebviewOptions = struct {
    window_id: u32,
    policy: WebviewPolicy,
    wake: ?WebviewRequestWakeHandler = null,
    url: []const u8 = "",
    renderer: Renderer = .native,
    frame: Rect = .{},
    auto_resize: bool = true,
    partition: []const u8 = "persist:default",
    views_root: []const u8 = "",
    start_transparent: bool = false,
    start_passthrough: bool = false,
    spell_check: bool = false,
};

pub const WebviewRequestWakeHandler = *const fn (webview_id: u32) callconv(.c) void;
pub const WebviewRequest = struct {
    webviewId: u32,
    requestId: u64,
    documentEpoch: u64,
    origin: []const u8,
    method: []const u8,
    params: std.json.Value,

    const max_bytes = 65536;
    const max_id = (1 << 53) - 1;
};

pub const WGPUViewOptions = struct {
    window_id: u32,
    frame: Rect = .{},
    auto_resize: bool = true,
    start_transparent: bool = false,
    start_passthrough: bool = false,
};

pub const TrayMenuTrigger = enum(u32) { platform_default = 0, left = 1, right = 2, either = 3, manual = 4 };
pub const TrayMenuPosition = union(enum) { tray, cursor, point: Point };
pub const TrayClickHandler = *const fn (tray_id: u32, json: [*:0]const u8) callconv(.c) void;

pub const TrayClick = struct {
    pub const Button = enum(u32) { unknown = 0, left = 1, right = 2, middle = 3 };

    button: Button,
    shift: bool,
    control: bool,
    alt: bool,
    meta: bool,

    /// Decode the borrowed callback payload into an independent value.
    pub fn parse(json: []const u8) !TrayClick {
        var storage: [1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const Wire = struct { button: u32, modifiers: u32 };
        const raw = std.json.parseFromSliceLeaky(Wire, fixed.allocator(), json, .{ .ignore_unknown_fields = true }) catch return error.InvalidArgument;
        return .{
            .button = std.enums.fromInt(Button, raw.button) orelse .unknown,
            .shift = raw.modifiers & 1 != 0,
            .control = raw.modifiers & 2 != 0,
            .alt = raw.modifiers & 4 != 0,
            .meta = raw.modifiers & 8 != 0,
        };
    }
};

pub const TrayOptions = struct {
    title: []const u8 = "",
    image: []const u8,
    is_template: bool = false,
    width: u32 = 18,
    height: u32 = 18,
    /// The action string is borrowed for the duration of the call.
    handler: ?StatusItemHandler = null,
};

/// Unknown values stay null, including battery level on desktops.
pub const PowerState = struct {
    external_power: ?bool,
    battery_present: ?bool,
    charging: ?bool,
    battery_percent: ?u8,
    locked: ?bool,
    sleep_notifications: bool,

    fn decode(available: u32, flags: u32, percent: u32) !PowerState {
        if (available & 8 != 0 and percent > 100) return error.ElectrobunCoreFailure;
        return .{
            .external_power = if (available & 1 != 0) flags & 1 != 0 else null,
            .battery_present = if (available & 2 != 0) flags & 2 != 0 else null,
            .charging = if (available & 4 != 0) flags & 4 != 0 else null,
            .battery_percent = if (available & 8 != 0) @intCast(percent) else null,
            .locked = if (available & 16 != 0) flags & 16 != 0 else null,
            .sleep_notifications = available & 32 != 0,
        };
    }
};

pub const PowerEvent = enum(u32) { state_changed = 0, will_sleep = 1, did_wake = 2 };
pub const PowerEventHandler = *const fn (PowerEvent, PowerState) void;
pub const SleepInhibitorKind = enum(u32) {
    system = 1,
    /// Prevent both display and system idle sleep.
    display = 2,
};

const PowerCallback = *const fn (u32, u32, u32, u32) callconv(.c) void;
var power_handler: std.atomic.Value(?PowerEventHandler) = .init(null);

fn powerChanged(event: u32, available: u32, flags: u32, percent: u32) callconv(.c) void {
    const notify = power_handler.load(.acquire) orelse return;
    const kind = std.enums.fromInt(PowerEvent, event) orelse return;
    notify(kind, PowerState.decode(available, flags, percent) catch return);
}

/// System preferences independent of an app's theme override. A null field
/// means the platform has no information about that individual preference.
pub const SystemAppearance = struct {
    pub const ColorScheme = enum { light, dark };

    color_scheme: ?ColorScheme,
    /// Straight-alpha sRGB in 0xRRGGBBAA order.
    accent_rgba: ?u32,
    high_contrast: ?bool,
    reduced_motion: ?bool,

    fn decode(available: u32, flags: u32, accent: u32) SystemAppearance {
        return .{
            .color_scheme = if (available & 1 == 0) null else if (flags & 1 != 0) .dark else .light,
            .accent_rgba = if (available & 2 == 0) null else accent,
            .high_contrast = if (available & 4 == 0) null else flags & 4 != 0,
            .reduced_motion = if (available & 8 == 0) null else flags & 8 != 0,
        };
    }
};

pub const SystemAppearanceChangeHandler = *const fn (SystemAppearance) void;
const AppearanceCallback = *const fn (u32, u32, u32) callconv(.c) void;
var appearance_handler: std.atomic.Value(?SystemAppearanceChangeHandler) = .init(null);

fn appearanceChanged(available: u32, flags: u32, accent: u32) callconv(.c) void {
    const notify = appearance_handler.load(.acquire) orelse return;
    notify(SystemAppearance.decode(available, flags, accent));
}

pub const DisplayChangeHandler = *const fn () callconv(.c) void;

// Wire snapshots are tightly packed doubles, independent of Zig struct layout.
const DisplayGeometry = [6]f64;
const DisplayRect = [4]f64;

fn toGeometry(display: Display) DisplayGeometry {
    const b = display.bounds;
    return .{ b.x, b.y, b.width, b.height, display.scaleFactor, if (display.isPrimary) 1 else 0 };
}

fn toDisplayRect(rect: Rect) DisplayRect {
    return .{ rect.x, rect.y, rect.width, rect.height };
}

pub const Display = struct {
    id: i64,
    bounds: Rect,
    workArea: Rect,
    scaleFactor: f64,
    isPrimary: bool,
};

pub const Point = struct {
    x: f64,
    y: f64,
};

/// Explicit ID for routing notification clicks. Data is serialized on submission.
pub const InteractiveNotificationOptions = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8 = "",
    subtitle: []const u8 = "",
    silent: bool = false,
    showWhenFocused: bool = true,
    data: ?std.json.Value = null,
};

pub const NotificationCapabilities = struct {
    click_events: bool = false,
    foreground_presentation: bool = false,
};

pub const NotificationHandler = *const fn (u32, [*:0]const u8) callconv(.c) void;

/// Immutable host image. Serialize operations on the owning Core and use a
/// worker for expensive conversions. Copies refer to the same handle. Release
/// each created image exactly once before closing or moving Core.
pub const NativeImage = struct {
    owner: *Core,
    id: u32,

    pub const Info = struct {
        width: u32,
        height: u32,
        /// Thousandths of a scale factor, so 1000 means 1x.
        scale: u32 = 1000,

        fn valid(self: Info) bool {
            return validSize(self.width, self.height) and validScale(self.scale);
        }
    };
    pub const DecodeOptions = struct {
        /// Zero preserves full resolution. Thumbnails do not enlarge images.
        max_edge: u32 = 0,
        scale: u32 = 1000,
    };
    /// JPEG takes quality 1..100 and flattens transparency over white.
    pub const Format = union(enum) { rgba, png, jpeg: u8 };

    const max_encoded = 32 << 20;
    const Api = struct {
        const Create = *const fn ([*]const u8, u32, u32, u32, u32, *u32) callconv(.c) u32;
        const Decode = *const fn ([*]const u8, u32, u32, u32, *u32) callconv(.c) u32;
        const Inspect = *const fn (u32, *[3]u32) callconv(.c) u32;
        const Transform = *const fn (u32, u32, u32, u32, u32, u32, *u32) callconv(.c) u32;
        const Sink = *const fn (*anyopaque, ?[*]const u8, u32) callconv(.c) u32;
        const CopyTo = *const fn (u32, u32, u32, *anyopaque, Sink) callconv(.c) u32;
        const Copy = *const fn (u32, u32, u32, ?[*]u8, u32, *u32) callconv(.c) u32;
        const Action = *const fn (u32) callconv(.c) u32;
        const Tray = *const fn (u32, u32) callconv(.c) u32;

        release: Action,
        create: ?Create = null,
        decode: ?Decode = null,
        inspect: ?Inspect = null,
        transform: ?Transform = null,
        copy: ?Copy = null,
        copy_to: ?CopyTo = null,
        tray: ?Tray = null,
        clipboard: ?Action = null,

        fn load(lib: *DynamicLibrary) !Api {
            return .{
                .release = lib.lookup(Action, "electrobunImageRelease") orelse return error.Unavailable,
                .create = lib.lookup(Create, "electrobunImageCreate"),
                .decode = lib.lookup(Decode, "electrobunImageDecode"),
                .inspect = lib.lookup(Inspect, "electrobunImageInfo"),
                .transform = lib.lookup(Transform, "electrobunImageTransform"),
                .copy = lib.lookup(Copy, "electrobunImageCopy"),
                .copy_to = lib.lookup(CopyTo, "electrobunImageCopyTo"),
                .tray = lib.lookup(Tray, "electrobunSetTrayNativeImage"),
                .clipboard = lib.lookup(Action, "electrobunWriteClipboardImage"),
            };
        }
    };

    fn validSize(width: u32, height: u32) bool {
        return width > 0 and height > 0 and width <= 8192 and height <= 8192 and width * height <= 16777216;
    }

    fn validScale(scale: u32) bool {
        return scale > 0 and scale <= 16000;
    }

    fn init(owner: *Core, id: u32) !NativeImage {
        if (id == 0) return error.ElectrobunCoreFailure;
        return .{ .owner = owner, .id = id };
    }

    pub fn info(self: NativeImage) !Info {
        const inspect = self.owner.image_api.?.inspect orelse return error.Unavailable;
        var fields: [3]u32 = @splat(0);
        try checkCoreStatus(inspect(self.id, &fields));
        const result: Info = .{ .width = fields[0], .height = fields[1], .scale = fields[2] };
        if (!result.valid()) return error.ElectrobunCoreFailure;
        return result;
    }

    fn transform(self: NativeImage, op: u32, x: u32, y: u32, w: u32, h: u32) !NativeImage {
        const run = self.owner.image_api.?.transform orelse return error.Unavailable;
        var id: u32 = 0;
        try checkCoreStatus(run(self.id, op, x, y, w, h, &id));
        return init(self.owner, id);
    }

    pub fn resize(self: NativeImage, width: u32, height: u32) !NativeImage {
        if (!validSize(width, height)) return error.InvalidArgument;
        return self.transform(1, 0, 0, width, height);
    }

    pub fn crop(self: NativeImage, x: u32, y: u32, width: u32, height: u32) !NativeImage {
        if (!validSize(width, height) or x > 8192 - width or y > 8192 - height) return error.InvalidArgument;
        return self.transform(2, x, y, width, height);
    }

    pub fn scaleVariant(self: NativeImage, scale: u32) !NativeImage {
        if (!validScale(scale)) return error.InvalidArgument;
        return self.transform(3, 0, 0, scale, 0);
    }

    const CopyResult = struct {
        allocator: std.mem.Allocator,
        raw: bool,
        bytes: []u8 = &.{},
        invalid: bool = false,
        oom: bool = false,

        fn receive(ctx: *anyopaque, data: ?[*]const u8, len: u32) callconv(.c) u32 {
            const self: *CopyResult = @ptrCast(@alignCast(ctx));
            const duplicate = self.invalid or self.bytes.len != 0;
            self.invalid = true;
            if (duplicate or data == null or len == 0) return 4;
            if (self.raw) {
                if (len > 64 << 20 or len % 4 != 0) return 4;
            } else if (len > max_encoded) return 4;
            self.bytes = self.allocator.dupe(u8, data.?[0..len]) catch {
                self.oom = true;
                return 4;
            };
            self.invalid = false;
            return 0;
        }
    };

    /// Caller frees returned bytes with the owning Core allocator.
    pub fn copy(self: NativeImage, format: Format) ![]u8 {
        const kind: u32 = switch (format) {
            .rgba => 1,
            .png => 2,
            .jpeg => 3,
        };
        const quality: u32 = if (format == .jpeg) format.jpeg else 0;
        if (kind == 3 and (quality == 0 or quality > 100)) return error.InvalidArgument;
        const allocator = self.owner.allocator;
        if (self.owner.image_api.?.copy_to) |send| {
            var result: CopyResult = .{ .allocator = allocator, .raw = kind == 1 };
            errdefer allocator.free(result.bytes);
            const status = send(self.id, kind, quality, &result, CopyResult.receive);
            if (result.oom) return error.OutOfMemory;
            try checkCoreStatus(status);
            if (result.invalid or result.bytes.len == 0) return error.ElectrobunCoreFailure;
            return result.bytes;
        }
        // Legacy Core requires a sizing call. Never retry a failed sink.
        const run = self.owner.image_api.?.copy orelse return error.Unavailable;
        const limit: u32 = if (kind == 1) 64 << 20 else max_encoded;
        var bytes: []u8 = &.{};
        errdefer allocator.free(bytes);
        for (0..3) |attempt| {
            var used: u32 = 0;
            const status = run(self.id, kind, quality, if (bytes.len == 0) null else bytes.ptr, @intCast(bytes.len), &used);
            if (status == 7) {
                if (used <= bytes.len or used > limit) return error.ElectrobunCoreFailure;
                if (attempt == 2) return error.BufferTooSmall;
                allocator.free(bytes);
                bytes = &.{};
                bytes = try allocator.alloc(u8, used);
                continue;
            }
            try checkCoreStatus(status);
            if (used == 0 or used > bytes.len or (kind == 1 and used % 4 != 0)) return error.ElectrobunCoreFailure;
            if (used == bytes.len) return bytes;
            return try allocator.realloc(bytes, used);
        }
        unreachable;
    }

    pub fn release(self: NativeImage) !void {
        try checkCoreStatus(self.owner.image_api.?.release(self.id));
    }
};

pub const ClipboardFormat = enum(u32) {
    text = 1,
    html = 2,
    png = 4,
    files = 8,

    pub fn maxBytes(self: ClipboardFormat) u32 {
        return switch (self) {
            .text, .html => 4 << 20,
            .png => 32 << 20,
            .files => 6 << 20,
        };
    }
};

/// Null omits a format. Empty text is distinct from omission. HTML requires
/// an explicit plain text fallback. File paths never grant guest access.
pub const ClipboardContent = struct {
    text: ?[]const u8 = null,
    html: ?[]const u8 = null,
    png: ?[]const u8 = null,
    files: ?[]const []const u8 = null,
};

const max_png_bytes = 16 << 20;
const png_signature = "\x89PNG\r\n\x1a\n";

pub const NotificationOptions = struct {
    title: []const u8,
    body: []const u8 = "",
    subtitle: []const u8 = "",
    silent: bool = false,
};

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    secure: ?bool = null,
    httpOnly: ?bool = null,
    sameSite: ?[]const u8 = null,
    expirationDate: ?f64 = null,
};

pub const CookieFilter = struct {
    url: ?[]const u8 = null,
    name: ?[]const u8 = null,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    secure: ?bool = null,
    session: ?bool = null,
};

pub const StorageType = enum {
    cookies,
    localStorage,
    sessionStorage,
    indexedDB,
    webSQL,
    cache,
    all,
};

const max_file_path_bytes = 131072;

fn validAbsolutePath(path: []const u8) bool {
    return path.len > 0 and path.len <= max_file_path_bytes and validText(path) and std.fs.path.isAbsolute(path);
}

fn filePathBytes(paths: []const []const u8) !usize {
    if (paths.len == 0 or paths.len > 64) return error.InvalidArgument;
    var total: usize = 0;
    for (paths) |path| {
        if (path.len > (1 << 20) - total or !validAbsolutePath(path)) return error.InvalidArgument;
        total += path.len;
    }
    return total;
}

fn encodeFilePaths(allocator: std.mem.Allocator, paths: []const []const u8, pointers: *[64][*:0]const u8) ![]u8 {
    const total = try filePathBytes(paths);
    // A single allocation backs all NUL-terminated strings for the call.
    const storage = try allocator.alloc(u8, total + paths.len);
    var offset: usize = 0;
    for (paths, 0..) |path, i| {
        const end = offset + path.len;
        @memcpy(storage[offset..end], path);
        storage[end] = 0;
        pointers[i] = storage[offset..end :0].ptr;
        offset = end + 1;
    }
    return storage;
}

fn finishPathRead(status: u32, buffer: []u8, len: u32, out_length: *u32) !void {
    if (status == 7) {
        if (len <= buffer.len or len > max_file_path_bytes) return error.ElectrobunCoreFailure;
        out_length.* = len;
    }
    try checkCoreStatus(status);
    if (len > buffer.len or !validAbsolutePath(buffer[0..len])) return error.ElectrobunCoreFailure;
    out_length.* = len;
}

pub const FileDropWakeHandler = *const fn (view_id: u32) callconv(.c) void;
pub const DragFilesWakeHandler = *const fn (token: u64) callconv(.c) void;
pub const FileDragActions = enum(u32) { none = 0, copy = 1, link = 2, copy_or_link = 3 };
pub const FileDragAction = enum(u32) {
    copy = 1,
    link = 2,

    fn decode(raw: u32) !FileDragAction {
        return switch (raw) {
            1 => .copy,
            2 => .link,
            else => error.ElectrobunCoreFailure,
        };
    }
};

/// Logical coordinates relative to the receiving WGPU view's top left.
pub const FileDrop = struct {
    x: f64,
    y: f64,
    action: FileDragAction,

    pub const max_path_bytes = max_file_path_bytes;
};

pub const SaveAsWakeHandler = *const fn (token: u64) callconv(.c) void;

pub const SaveAsOptions = struct {
    /// Absolute starting folder or empty for the system default.
    folder: []const u8 = "",
    /// Suggested filename without a directory.
    filename: []const u8 = "",
    /// Comma-separated hints such as "txt,md,tar.gz".
    extensions: []const u8 = "",

    pub const max_path_bytes = max_file_path_bytes;
};

pub const OpenFileDialogOptions = struct {
    starting_folder: []const u8 = "~/",
    allowed_file_types: []const u8 = "*",
    can_choose_files: bool = true,
    can_choose_directory: bool = true,
    allows_multiple_selection: bool = true,
};

pub const MessageBoxOptions = struct {
    box_type: []const u8 = "info",
    title: []const u8 = "",
    message: []const u8 = "",
    detail: []const u8 = "",
    buttons: []const []const u8 = &.{"OK"},
    default_id: c_int = 0,
    cancel_id: c_int = -1,
};

pub const Paths = struct {
    home: []u8,
    appData: []u8,
    config: []u8,
    cache: []u8,
    temp: []u8,
    logs: []u8,
    documents: []u8,
    downloads: []u8,
    desktop: []u8,
    pictures: []u8,
    music: []u8,
    videos: []u8,
    userData: []u8,
    userCache: []u8,
    userLogs: []u8,

    pub fn deinit(self: *const Paths, allocator: std.mem.Allocator) void {
        allocator.free(self.home);
        allocator.free(self.appData);
        allocator.free(self.config);
        allocator.free(self.cache);
        allocator.free(self.temp);
        allocator.free(self.logs);
        allocator.free(self.documents);
        allocator.free(self.downloads);
        allocator.free(self.desktop);
        allocator.free(self.pictures);
        allocator.free(self.music);
        allocator.free(self.videos);
        allocator.free(self.userData);
        allocator.free(self.userCache);
        allocator.free(self.userLogs);
    }

    pub fn resolve(allocator: std.mem.Allocator, app_info: AppInfo) !Paths {
        const home = try getHomeDirOwned(allocator);
        errdefer allocator.free(home);

        const app_data = try getAppDataDirOwned(allocator, home);
        errdefer allocator.free(app_data);
        const config = try getConfigDirOwned(allocator, home);
        errdefer allocator.free(config);
        const cache = try getCacheDirOwned(allocator, home);
        errdefer allocator.free(cache);
        const temp = try getTempDirOwned(allocator, home);
        errdefer allocator.free(temp);
        const logs = try getLogsDirOwned(allocator, home);
        errdefer allocator.free(logs);

        const documents = try getUserDirOwned(allocator, home, "Documents", "Documents", "XDG_DOCUMENTS_DIR", "Documents");
        errdefer allocator.free(documents);
        const downloads = try getUserDirOwned(allocator, home, "Downloads", "Downloads", "XDG_DOWNLOAD_DIR", "Downloads");
        errdefer allocator.free(downloads);
        const desktop = try getUserDirOwned(allocator, home, "Desktop", "Desktop", "XDG_DESKTOP_DIR", "Desktop");
        errdefer allocator.free(desktop);
        const pictures = try getUserDirOwned(allocator, home, "Pictures", "Pictures", "XDG_PICTURES_DIR", "Pictures");
        errdefer allocator.free(pictures);
        const music = try getUserDirOwned(allocator, home, "Music", "Music", "XDG_MUSIC_DIR", "Music");
        errdefer allocator.free(music);
        const videos = try getUserDirOwned(allocator, home, "Movies", "Videos", "XDG_VIDEOS_DIR", "Videos");
        errdefer allocator.free(videos);

        const user_data = try buildAppScopedDir(allocator, app_data, app_info);
        errdefer allocator.free(user_data);
        const user_cache = try buildAppScopedDir(allocator, cache, app_info);
        errdefer allocator.free(user_cache);
        const user_logs = try buildAppScopedDir(allocator, logs, app_info);
        errdefer allocator.free(user_logs);

        return .{
            .home = home,
            .appData = app_data,
            .config = config,
            .cache = cache,
            .temp = temp,
            .logs = logs,
            .documents = documents,
            .downloads = downloads,
            .desktop = desktop,
            .pictures = pictures,
            .music = music,
            .videos = videos,
            .userData = user_data,
            .userCache = user_cache,
            .userLogs = user_logs,
        };
    }
};

pub const BrowserWindowRef = struct {
    registry: *WindowRegistry,
    id: u32,

    pub fn close(self: BrowserWindowRef) !void {
        try self.registry.core.closeWindow(self.id);
        _ = self.registry.ids.remove(self.id);
    }

    pub fn requestClose(self: BrowserWindowRef) !void {
        try self.registry.core.requestWindowClose(self.id);
    }

    pub fn getFrame(self: BrowserWindowRef) !Rect {
        return try self.registry.core.getWindowFrame(self.id);
    }

    pub fn center(self: BrowserWindowRef) !void {
        try self.registry.core.centerWindow(self.id);
    }

    pub fn setContentLimits(self: BrowserWindowRef, min_w: f64, min_h: f64, max_w: f64, max_h: f64) !void {
        try self.registry.core.setWindowContentLimits(self.id, min_w, min_h, max_w, max_h);
    }

    pub fn setResizable(self: BrowserWindowRef, enabled: bool) !void {
        try self.registry.core.setWindowResizable(self.id, enabled);
    }

    pub fn setParent(self: BrowserWindowRef, parent: ?BrowserWindowRef, modal: bool) !void {
        if (parent) |p| {
            if (self.registry.core != p.registry.core) return error.InvalidHandle;
        }
        try self.registry.core.setWindowParent(self.id, if (parent) |p| p.id else 0, modal);
    }

    pub fn setWindowButtonPosition(self: BrowserWindowRef, x: f64, y: f64) !void {
        try self.registry.core.setWindowButtonPosition(self.id, x, y);
    }

    pub fn getWindowButtonPosition(self: BrowserWindowRef) !Point {
        return try self.registry.core.getWindowButtonPosition(self.id);
    }
};

pub const SessionNetworkRule = struct {
    origin: []const u8,
    method: ?enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS } = null,
    action: enum { observe, block, setHeader },
    name: ?enum { @"X-Electrobun-Client", @"X-Electrobun-Channel" } = null,
    /// Non-secret identifiers only. Required for setHeader over HTTPS.
    value: ?[]const u8 = null,
};

pub const SessionNetworkOptions = struct {
    /// An explicit http://host:port only, without credentials.
    proxy: ?[]const u8 = null,
    /// Ordered by priority. Only the first match applies.
    rules: []const SessionNetworkRule = &.{},
};

pub const SessionNetworkStats = struct {
    /// Cumulative matches per rule. Null means the engine cannot count hits.
    matches: []const ?u64,
};

fn networkPartition(partition: []const u8, buffer: *[57]u8) ![*:0]const u8 {
    const name = if (std.mem.startsWith(u8, partition, "persist:")) partition[8..] else partition;
    if (name.len == 0 or name.len > 48 or !std.ascii.isLower(name[0])) return error.InvalidArgument;
    for (name) |ch| {
        if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') return error.InvalidArgument;
    }
    for ([_][]const u8{ "default", "system", "private" }) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return error.InvalidArgument;
    }
    @memcpy(buffer[0..partition.len], partition);
    buffer[partition.len] = 0;
    return buffer[0..partition.len :0].ptr;
}

pub const SessionPartition = struct {
    core: *Core,
    partition: []const u8,

    pub fn configureNetwork(self: SessionPartition, options: SessionNetworkOptions) !void {
        return self.core.configureSessionNetwork(self.partition, options);
    }

    pub fn readNetwork(self: SessionPartition) !std.json.Parsed(SessionNetworkStats) {
        return self.core.readSessionNetwork(self.partition);
    }

    pub fn getCookies(self: SessionPartition, filter: ?CookieFilter) ![]Cookie {
        const filter_json = try std.json.Stringify.valueAlloc(self.core.allocator, filter orelse CookieFilter{}, .{});
        defer self.core.allocator.free(filter_json);
        return self.core.sessionGetCookies(self.partition, filter_json);
    }

    pub fn setCookie(self: SessionPartition, cookie: Cookie) !bool {
        const cookie_json = try std.json.Stringify.valueAlloc(self.core.allocator, cookie, .{});
        defer self.core.allocator.free(cookie_json);
        return self.core.sessionSetCookie(self.partition, cookie_json);
    }

    pub fn removeCookie(self: SessionPartition, url: []const u8, name: []const u8) !bool {
        return self.core.sessionRemoveCookie(self.partition, url, name);
    }

    pub fn clearCookies(self: SessionPartition) !void {
        try self.core.sessionClearCookies(self.partition);
    }

    pub fn clearStorageData(self: SessionPartition, storage_types: []const StorageType) !void {
        if (storage_types.len == 0) {
            try self.core.sessionClearStorageData(self.partition, "[\"all\"]");
            return;
        }

        const names = try self.core.allocator.alloc([]const u8, storage_types.len);
        defer self.core.allocator.free(names);
        for (storage_types, 0..) |storage_type, index| {
            names[index] = @tagName(storage_type);
        }

        const storage_types_json = try std.json.Stringify.valueAlloc(self.core.allocator, names, .{});
        defer self.core.allocator.free(storage_types_json);
        try self.core.sessionClearStorageData(self.partition, storage_types_json);
    }
};

pub const Session = struct {
    pub fn fromPartition(core: *Core, partition: []const u8) SessionPartition {
        return .{
            .core = core,
            .partition = partition,
        };
    }

    pub fn defaultSession(core: *Core) SessionPartition {
        return fromPartition(core, "persist:default");
    }
};

pub const WgpuAdapterDevice = struct {
    adapter: ?*anyopaque,
    device: ?*anyopaque,
};

/// File name of the bundled Dawn (WebGPU) library, next to the executable.
pub const wgpu_library_name = switch (builtin.os.tag) {
    .windows => "webgpu_dawn.dll",
    .macos => "libwebgpu_dawn.dylib",
    else => "libwebgpu_dawn.so",
};

pub const WgpuNative = struct {
    lib: DynamicLibrary,
    symbols: Symbols,

    const CreateInstanceFn = *const fn (?*const anyopaque) callconv(.c) ?*anyopaque;
    const DeviceGetQueueFn = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

    const Symbols = struct {
        create_instance: CreateInstanceFn,
        device_get_queue: DeviceGetQueueFn,
    };

    pub fn load(allocator: std.mem.Allocator) !WgpuNative {
        const bundle_paths = try resolveBundlePaths(allocator);
        defer bundle_paths.deinit(allocator);

        const lib_path = try std.fs.path.join(allocator, &.{ bundle_paths.exe_dir, wgpu_library_name });
        defer allocator.free(lib_path);

        var lib = try openDynamicLibrary(allocator, lib_path);
        errdefer lib.close();
        return .{
            .lib = lib,
            .symbols = .{
                .create_instance = lib.lookup(CreateInstanceFn, "wgpuCreateInstance") orelse return error.MissingCoreSymbol,
                .device_get_queue = lib.lookup(DeviceGetQueueFn, "wgpuDeviceGetQueue") orelse return error.MissingCoreSymbol,
            },
        };
    }

    pub fn close(self: *WgpuNative) void {
        self.lib.close();
    }

    pub fn lookup(self: *WgpuNative, comptime T: type, name: [:0]const u8) ?T {
        return self.lib.lookup(T, name);
    }

    pub fn createInstance(self: *WgpuNative) ?*anyopaque {
        return self.symbols.create_instance(null);
    }

    pub fn deviceGetQueue(self: *WgpuNative, device: ?*anyopaque) ?*anyopaque {
        return self.symbols.device_get_queue(device);
    }

    /// Drop one reference per successful getQueue or deviceGetQueue, even
    /// when repeated calls return the same pointer.
    pub fn releaseQueue(self: *WgpuNative, queue: ?*anyopaque) void {
        if (queue == null) return;
        const Release = *const fn (?*anyopaque) callconv(.c) void;
        if (self.lookup(Release, "wgpuQueueRelease")) |call| call(queue);
    }
};

pub const WgpuContext = struct {
    view_ptr: ?*anyopaque,
    instance_ptr: ?*anyopaque,
    surface_ptr: ?*anyopaque,
    adapter_ptr: ?*anyopaque,
    device_ptr: ?*anyopaque,

    // Keep cleanup optional for older cores and off the success path.
    const Releases = struct {
        const Drop = *const fn (?*anyopaque) callconv(.c) void;
        const DropSurface = *const fn (?*anyopaque) callconv(.c) bool;
        view_surface: ?DropSurface,
        unconfigure: ?Drop,
        surface: ?Drop,
        device: ?Drop,
        adapter: ?Drop,
        instance: ?Drop,

        fn load(core: *Core, native: *WgpuNative) Releases {
            return .{
                .view_surface = core.lib.lookup(DropSurface, "wgpuReleaseSurfaceForView"),
                .unconfigure = native.lookup(Drop, "wgpuSurfaceUnconfigure"),
                .surface = native.lookup(Drop, "wgpuSurfaceRelease"),
                .device = native.lookup(Drop, "wgpuDeviceRelease"),
                .adapter = native.lookup(Drop, "wgpuAdapterRelease"),
                .instance = native.lookup(Drop, "wgpuInstanceRelease"),
            };
        }

        fn drop(fn_ptr: ?Drop, handle: ?*anyopaque) void {
            if (handle != null) {
                if (fn_ptr) |call| call(handle);
            }
        }

        fn run(self: Releases, ctx: *WgpuContext) void {
            const owned = ctx.*;
            ctx.* = std.mem.zeroes(WgpuContext);
            // Windows must retire the HWND mapping and presentation bridge
            // before the device goes away. Other wrappers defer to Dawn.
            if (owned.surface_ptr) |surface| {
                drop(self.unconfigure, surface);
                if (self.view_surface == null or !self.view_surface.?(surface))
                    drop(self.surface, surface);
            }
            drop(self.device, owned.device_ptr);
            drop(self.adapter, owned.adapter_ptr);
            drop(self.instance, owned.instance_ptr);
        }
    };

    pub fn createForView(core: *Core, native: *WgpuNative, view_ptr: ?*anyopaque) !WgpuContext {
        return createForViewWith(core, native, view_ptr, Releases.load);
    }

    fn createForViewWith(
        core: *Core,
        native: *WgpuNative,
        view_ptr: ?*anyopaque,
        comptime resolve: fn (*Core, *WgpuNative) Releases,
    ) !WgpuContext {
        var ctx = std.mem.zeroes(WgpuContext);
        ctx.view_ptr = view_ptr;
        ctx.instance_ptr = native.createInstance() orelse return error.ElectrobunCoreFailure;
        errdefer resolve(core, native).run(&ctx);
        ctx.surface_ptr = try core.wgpuCreateSurfaceForView(ctx.instance_ptr, view_ptr) orelse
            return error.ElectrobunCoreFailure;

        var adapter_device = [2]usize{ 0, 0 };
        const result = core.wgpuCreateAdapterDeviceMainThread(
            ctx.instance_ptr,
            ctx.surface_ptr,
            @ptrCast(&adapter_device),
        );
        ctx.adapter_ptr = @ptrFromInt(adapter_device[0]);
        ctx.device_ptr = @ptrFromInt(adapter_device[1]);
        try result;
        if (ctx.adapter_ptr == null or ctx.device_ptr == null) return error.ElectrobunCoreFailure;
        return ctx;
    }

    pub fn createForWgpuView(core: *Core, native: *WgpuNative, wgpu_view_id: u32) !WgpuContext {
        const view_ptr = try core.getWGPUViewPointer(wgpu_view_id);
        return createForView(core, native, view_ptr);
    }

    /// Releases the owned handles once and clears this value. Keep the borrowed
    /// view, Core and Dawn alive until this returns. Stop rendering and release
    /// every frame, pipeline, buffer and queue reference first. Copies borrow
    /// these handles and must never be released separately or used afterwards.
    pub fn release(self: *WgpuContext, core: *Core, native: *WgpuNative) void {
        if (self.instance_ptr != null) Releases.load(core, native).run(self);
    }

    /// Returns an owned reference. Balance each call with native.releaseQueue.
    pub fn getQueue(self: WgpuContext, native: *WgpuNative) ?*anyopaque {
        if (self.device_ptr == null) return null;
        return native.deviceGetQueue(self.device_ptr);
    }
};

pub const WindowRegistry = struct {
    allocator: std.mem.Allocator,
    core: *Core,
    ids: std.AutoHashMap(u32, void),

    pub fn init(allocator: std.mem.Allocator, core: *Core) WindowRegistry {
        return .{
            .allocator = allocator,
            .core = core,
            .ids = std.AutoHashMap(u32, void).init(allocator),
        };
    }

    pub fn deinit(self: *WindowRegistry) void {
        self.ids.deinit();
    }

    pub fn createBrowserWindow(self: *WindowRegistry, options: WindowOptions) !BrowserWindowRef {
        const id = try self.core.createWindow(options);
        try self.ids.put(id, {});
        return .{
            .registry = self,
            .id = id,
        };
    }

    pub fn getById(self: *WindowRegistry, id: u32) ?BrowserWindowRef {
        if (!self.ids.contains(id)) {
            return null;
        }
        return .{
            .registry = self,
            .id = id,
        };
    }
};

pub const BundlePaths = struct {
    exe_dir: []u8,
    resources_dir: []u8,

    pub fn deinit(self: *const BundlePaths, allocator: std.mem.Allocator) void {
        allocator.free(self.exe_dir);
        allocator.free(self.resources_dir);
    }
};

pub fn resolveBundlePaths(allocator: std.mem.Allocator) !BundlePaths {
    const exe_path = try std.process.executablePathAlloc(defaultIo(), allocator);
    defer allocator.free(exe_path);

    const exe_dir_name = std.fs.path.dirname(exe_path) orelse return error.InvalidExePath;
    const exe_dir = try allocator.dupe(u8, exe_dir_name);
    errdefer allocator.free(exe_dir);
    const resources_dir = try std.fs.path.join(allocator, &.{ exe_dir_name, "..", "Resources" });

    return .{
        .exe_dir = exe_dir,
        .resources_dir = resources_dir,
    };
}

pub fn resolveAppInfoFromBundle(allocator: std.mem.Allocator, bundle_paths: *const BundlePaths) !OwnedAppInfo {
    const version_json_path = try std.fs.path.join(allocator, &.{ bundle_paths.resources_dir, "version.json" });
    defer allocator.free(version_json_path);

    const version_json = try readFileAlloc(allocator, version_json_path);
    defer allocator.free(version_json);

    const parsed = try parseBundleIdentity(allocator, version_json);
    defer parsed.deinit();
    const identifier = try allocator.dupe(u8, parsed.value.identifier);
    errdefer allocator.free(identifier);
    const name = try allocator.dupe(u8, parsed.value.name);
    errdefer allocator.free(name);
    return .{
        .identifier = identifier,
        .name = name,
        .channel = try allocator.dupe(u8, parsed.value.channel),
    };
}

fn parseBundleIdentity(allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(AppInfo) {
    return std.json.parseFromSlice(AppInfo, allocator, json, .{ .ignore_unknown_fields = true });
}

test "bundle identity reads escaped names and requires the channel from the same metadata" {
    const a = std.testing.allocator;
    const parsed = try parseBundleIdentity(a,
        \\{"identifier":"app.example","name":"Tea \u0026 toast","channel":"canary","version":"1"}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Tea & toast", parsed.value.name);
    try std.testing.expect(parsed.value.isPackaged());
    try std.testing.expectError(error.MissingField, parseBundleIdentity(a,
        \\{"identifier":"app.example","name":"Foo"}
    ));
}

/// Reads `runtime.exitOnLastWindowClosed` out of the bundled
/// Resources/build.json, the same value the JS SDK reads through BuildConfig.
/// Anything missing or malformed falls back to the documented default: quit
/// when the last window closes.
pub fn exitOnLastWindowClosedFromBuildConfig(
    allocator: std.mem.Allocator,
    bundle_paths: *const BundlePaths,
) bool {
    const build_json_path = std.fs.path.join(
        allocator,
        &.{ bundle_paths.resources_dir, "build.json" },
    ) catch return true;
    defer allocator.free(build_json_path);

    const build_json = readFileAlloc(allocator, build_json_path) catch return true;
    defer allocator.free(build_json);

    return exitOnLastWindowClosedFromJson(allocator, build_json);
}

pub fn exitOnLastWindowClosedFromJson(allocator: std.mem.Allocator, build_json: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, build_json, .{}) catch return true;
    defer parsed.deinit();

    if (parsed.value != .object) return true;
    const runtime_value = parsed.value.object.get("runtime") orelse return true;
    if (runtime_value != .object) return true;
    const enabled = runtime_value.object.get("exitOnLastWindowClosed") orelse return true;
    return switch (enabled) {
        .bool => |value| value,
        else => true,
    };
}

/// Selects the app-wide WebView RPC transport before the runtime starts.
/// Missing configuration preserves the WebSocket default. An invalid explicit
/// value fails rather than unexpectedly opening a network listener.
pub fn webviewHostTransportEnabledFromBuildConfig(
    allocator: std.mem.Allocator,
    bundle_paths: *const BundlePaths,
) !bool {
    const path = try std.fs.path.join(allocator, &.{ bundle_paths.resources_dir, "build.json" });
    defer allocator.free(path);
    const contents = readFileAlloc(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer allocator.free(contents);
    return webviewHostTransportEnabledFromJson(allocator, contents);
}

pub fn webviewHostTransportEnabledFromJson(allocator: std.mem.Allocator, source: []const u8) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch return error.InvalidRpcTransport;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRpcTransport;
    const runtime = parsed.value.object.get("runtime") orelse return true;
    if (runtime != .object) return error.InvalidRpcTransport;
    const value = runtime.object.get("rpcTransport") orelse return true;
    if (value != .string) return error.InvalidRpcTransport;
    if (std.mem.eql(u8, value.string, "native")) return false;
    if (std.mem.eql(u8, value.string, "websocket")) return true;
    return error.InvalidRpcTransport;
}

/// Shared installation identity, independent of analytics collection. Keep the
/// existing Insights storage directory so enabling hosting preserves old IDs.
pub const InstallationConfig = struct {
    /// Optional cloud app ID used to migrate an existing Insights identity.
    appId: ?[]const u8 = null,
    storagePath: []const u8,
};

fn installationConfigurationJson(
    allocator: std.mem.Allocator,
    build_json: []const u8,
    version_json: []const u8,
    storage_path: []const u8,
) !?[]u8 {
    const Settings = struct { appId: []const u8 };
    const Build = struct { insights: ?Settings = null, managed: ?Settings = null };
    const Version = struct { managed: ?Settings = null };
    const build = try std.json.parseFromSlice(Build, allocator, build_json, .{ .ignore_unknown_fields = true });
    defer build.deinit();
    const version = try std.json.parseFromSlice(Version, allocator, version_json, .{ .ignore_unknown_fields = true });
    defer version.deinit();
    var app_id: ?[]const u8 = null;
    for ([_]?Settings{ build.value.insights, build.value.managed, version.value.managed }) |settings| {
        if (settings) |value| {
            if (value.appId.len == 0) return error.InvalidInstallationConfiguration;
            if (app_id) |existing| {
                if (!std.mem.eql(u8, existing, value.appId)) return error.InstallationAppMismatch;
            } else app_id = value.appId;
        }
    }
    return try std.json.Stringify.valueAlloc(allocator, InstallationConfig{
        .appId = app_id,
        .storagePath = storage_path,
    }, .{ .emit_null_optional_fields = false });
}

/// Configuration for the shared native Electrobun Insights client. Normal apps
/// receive this automatically from their bundled build.json and version.json.
pub const InsightsConfig = struct {
    appId: []const u8,
    /// Optional override for local development or staging.
    apiUrl: []const u8 = "https://api.electrobun.dev",
    storagePath: []const u8,
    /// Initial collection preference; false unless explicitly enabled.
    enabled: bool = false,
    version: []const u8 = "0.0.0",
    buildHash: []const u8 = "",
    channel: []const u8 = "dev",
    distribution: []const u8 = "direct",
    updateAuthority: []const u8 = "direct",
    platform: []const u8 = switch (builtin.os.tag) {
        .macos => "macos",
        .windows => "win",
        else => "linux",
    },
    arch: []const u8 = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => @tagName(builtin.cpu.arch),
    },
};

fn insightsConfigurationJson(
    allocator: std.mem.Allocator,
    build_json: []const u8,
    version_json: []const u8,
    storage_path: []const u8,
) !?[]u8 {
    const Settings = struct {
        appId: []const u8,
        apiUrl: []const u8 = "https://api.electrobun.dev",
        enabled: ?bool = null,
    };
    const Build = struct {
        insights: ?Settings = null,
        updateAuthority: ?[]const u8 = null,
        distribution: ?[]const u8 = null,
    };
    const Version = struct {
        version: []const u8 = "0.0.0",
        hash: []const u8 = "",
        channel: []const u8 = "dev",
        updateAuthority: ?[]const u8 = null,
        distribution: ?[]const u8 = null,
    };
    const build = try std.json.parseFromSlice(Build, allocator, build_json, .{ .ignore_unknown_fields = true });
    defer build.deinit();
    const settings = build.value.insights orelse return null;
    if (settings.appId.len == 0 or settings.apiUrl.len == 0) return null;
    const version = try std.json.parseFromSlice(Version, allocator, version_json, .{ .ignore_unknown_fields = true });
    defer version.deinit();
    return try std.json.Stringify.valueAlloc(allocator, InsightsConfig{
        .appId = settings.appId,
        .apiUrl = settings.apiUrl,
        .storagePath = storage_path,
        .enabled = settings.enabled orelse false,
        .version = version.value.version,
        .buildHash = version.value.hash,
        .channel = version.value.channel,
        .distribution = version.value.distribution orelse build.value.distribution orelse "direct",
        .updateAuthority = version.value.updateAuthority orelse build.value.updateAuthority orelse "direct",
    }, .{});
}

/// The native updater reads all app identity, release policy, installation ID,
/// and writable roots from the bundle. Configuration performs no update request.
pub const UpdaterConfig = struct {
    exeDir: []const u8,
    resourcesDir: []const u8,
};

pub const UpdaterOperationState = enum {
    idle,
    queued,
    running,
    awaitingApproval,
    completed,
    failed,
    cancelled,
};

pub const UpdaterManagedInfo = struct {
    appId: []const u8,
    apiUrl: ?[]const u8 = null,
    baseUrl: ?[]const u8 = null,
};

pub const UpdaterLocalInfo = struct {
    version: []const u8,
    hash: []const u8,
    baseUrl: []const u8,
    channel: []const u8,
    name: []const u8,
    displayName: ?[]const u8 = null,
    identifier: []const u8,
    managed: ?UpdaterManagedInfo = null,
    updateAuthority: ?[]const u8 = null,
};

pub const UpdaterUpdateInfo = struct {
    version: []const u8,
    hash: []const u8,
    updateAvailable: bool,
    updateReady: bool,
    @"error": []const u8,
};

/// Acceptance means queued/recorded, not that the requested operation succeeded.
/// Inspect accepted/error, retain operationId, then poll state or events.
pub const UpdaterRequestResult = struct {
    schemaVersion: u32,
    accepted: bool,
    operationId: ?[]const u8,
    @"error": ?[]const u8,
};

pub const UpdaterApproval = struct {
    id: []const u8,
    preparedHash: []const u8,
};

pub const UpdaterOperation = struct {
    operationId: []const u8,
    /// Kept as a string so newer core operation names remain inspectable.
    operation: []const u8,
    state: UpdaterOperationState,
    @"error": ?[]const u8,
    updateInfo: ?UpdaterUpdateInfo,
};

pub const UpdaterState = struct {
    schemaVersion: u32,
    revision: u64,
    operationId: ?[]const u8,
    operation: ?[]const u8,
    operationState: UpdaterOperationState,
    localInfo: UpdaterLocalInfo,
    updateInfo: UpdaterUpdateInfo,
    approval: ?UpdaterApproval,
    /// True only after helper handoff. The SDK never quits the app for you.
    quitReady: bool,
    channelRoot: []const u8,
    operations: []const UpdaterOperation,
};

pub const UpdaterEventDetails = struct {
    fromHash: ?[]const u8 = null,
    toHash: ?[]const u8 = null,
    currentHash: ?[]const u8 = null,
    latestHash: ?[]const u8 = null,
    patchNumber: ?u64 = null,
    totalPatchesApplied: ?u64 = null,
    progress: ?f64 = null,
    bytesDownloaded: ?u64 = null,
    totalBytes: ?u64 = null,
    usedPatchPath: ?bool = null,
    errorMessage: ?[]const u8 = null,
    url: ?[]const u8 = null,
    zstdPath: ?[]const u8 = null,
    exitCode: ?i64 = null,
};

pub const UpdaterEvent = struct {
    sequence: u64,
    operationId: ?[]const u8 = null,
    /// Status strings intentionally tolerate additions in newer core releases.
    status: []const u8,
    message: []const u8,
    timestamp: i64,
    details: ?UpdaterEventDetails = null,
};

pub const UpdaterEvents = struct {
    schemaVersion: u32,
    entries: []const UpdaterEvent,
    /// Pass this cursor as after_sequence in the next poll.
    nextSequence: u64,
    oldestSequence: u64,
    /// Older entries were evicted. Read state to recover operation outcomes.
    overflow: bool,
};

fn parseUpdaterJson(comptime T: type, allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(T) {
    // Input is a temporary core-owned/copy buffer; every returned string must
    // outlive it, including nested operation, approval, and event fields.
    const parsed = try std.json.parseFromSlice(T, allocator, json, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer parsed.deinit();
    if (parsed.value.schemaVersion != 1) return error.UnsupportedUpdaterSchema;
    return parsed;
}

/// Inputs are borrowed until startSidecar returns. Only manifest-approved
/// arguments and environment keys are permitted. Never pass a command path.
pub const SidecarOptions = struct {
    name: []const u8,
    args: []const []const u8 = &.{},
    env: std.json.ArrayHashMap([]const u8) = .{},

    fn validate(text: []const u8) !void {
        if (!validText(text)) return error.InvalidArgument;
    }

    fn encode(options: SidecarOptions, buffer: []u8) ![]const u8 {
        if (options.name.len == 0 or options.args.len > 1024 or options.env.map.count() > 256) return error.InvalidArgument;
        try validate(options.name);
        for (options.args) |arg| try validate(arg);
        for (options.env.map.keys(), options.env.map.values()) |key, value| {
            try validate(key);
            try validate(value);
        }
        var writer = std.Io.Writer.fixed(buffer);
        std.json.Stringify.value(options, .{}, &writer) catch return error.InvalidArgument;
        return writer.buffered();
    }
};

/// An opaque instance borrowed from the owning Core. Copies refer to the
/// same helper. Release exactly once on a worker before unloading Core.
pub const Sidecar = struct {
    id: u64,
    api: Api,

    pub const Stream = enum(u32) { stdin = 0, stdout = 1, stderr = 2 };
    pub const Output = enum(u32) { stdout = 1, stderr = 2 };
    pub const Termination = union(enum) {
        exited: u32,
        signal: u32,
        stopped: u32,
        unknown: u32,
    };

    // Resolve only when requested and never launch without the cleanup path.
    const Api = struct {
        start: *const fn ([*]const u8, u32, *u64) callconv(.c) u32,
        ready: *const fn (u64, u32) callconv(.c) u32,
        read: *const fn (u64, u32, [*]u8, u32, *u32) callconv(.c) u32,
        write: *const fn (u64, [*]const u8, u32, *u32) callconv(.c) u32,
        close_input: *const fn (u64) callconv(.c) u32,
        wait: *const fn (u64, u32, *u32, *u32) callconv(.c) u32,
        cancel: *const fn (u64) callconv(.c) u32,
        release: *const fn (u64) callconv(.c) u32,

        fn load(lib: *DynamicLibrary) !Api {
            return .{
                .start = lib.lookup(@FieldType(Api, "start"), "electrobunSidecarStart") orelse return error.Unavailable,
                .ready = lib.lookup(@FieldType(Api, "ready"), "electrobunSidecarReady") orelse return error.Unavailable,
                .read = lib.lookup(@FieldType(Api, "read"), "electrobunSidecarRead") orelse return error.Unavailable,
                .write = lib.lookup(@FieldType(Api, "write"), "electrobunSidecarWrite") orelse return error.Unavailable,
                .close_input = lib.lookup(@FieldType(Api, "close_input"), "electrobunSidecarCloseInput") orelse return error.Unavailable,
                .wait = lib.lookup(@FieldType(Api, "wait"), "electrobunSidecarWait") orelse return error.Unavailable,
                .cancel = lib.lookup(@FieldType(Api, "cancel"), "electrobunSidecarCancel") orelse return error.Unavailable,
                .release = lib.lookup(@FieldType(Api, "release"), "electrobunSidecarRelease") orelse return error.Unavailable,
            };
        }
    };

    fn check(status: u32) !void {
        return switch (status) {
            0 => {},
            1 => error.Unavailable,
            2 => error.Denied,
            3 => error.Cancelled,
            5 => error.InvalidArgument,
            6 => error.InvalidHandle,
            7 => error.BufferTooSmall,
            8 => error.WouldBlock,
            9 => error.Closed,
            else => error.ElectrobunCoreFailure,
        };
    }

    fn start(api: Api, allocator: std.mem.Allocator, options: SidecarOptions) !Sidecar {
        const buffer = try allocator.alloc(u8, 64 * 1024);
        defer allocator.free(buffer);
        const request = try options.encode(buffer);
        var id: u64 = 0;
        try check(api.start(request.ptr, @intCast(request.len), &id));
        if (id == 0) return error.ElectrobunCoreFailure;
        return .{ .id = id, .api = api };
    }

    fn transferLength(len: usize) !u32 {
        if (len == 0 or len > std.math.maxInt(u32)) return error.InvalidArgument;
        return @intCast(len);
    }

    /// Worker only. Wait for writable stdin or readable stdout/stderr.
    /// Readiness does not reserve space. Retry the operation after waking.
    pub fn ready(self: Sidecar, stream: Stream) !void {
        try check(self.api.ready(self.id, @backingInt(stream)));
    }

    /// Nonblocking. Drain both outputs until error.Closed, even after exit.
    /// On error.WouldBlock, wait with ready on a worker before retrying.
    pub fn read(self: Sidecar, output: Output, dst: []u8) !usize {
        var used: u32 = 0;
        try check(self.api.read(self.id, @backingInt(output), dst.ptr, try transferLength(dst.len), &used));
        if (used == 0 or used > dst.len) return error.ElectrobunCoreFailure;
        return used;
    }

    /// Nonblocking. Retain any unwritten suffix on a short write and the
    /// entire input on error.WouldBlock. No input pointer is retained.
    pub fn write(self: Sidecar, bytes: []const u8) !usize {
        var used: u32 = 0;
        try check(self.api.write(self.id, bytes.ptr, try transferLength(bytes.len), &used));
        if (used == 0 or used > bytes.len) return error.ElectrobunCoreFailure;
        return used;
    }

    /// Signal end of input after already accepted bytes have drained.
    pub fn closeInput(self: Sidecar) !void {
        try check(self.api.close_input(self.id));
    }

    /// Zero checks immediately. Positive waits belong on a worker. A timeout
    /// returns error.WouldBlock. Keep draining output during long operations.
    pub fn wait(self: Sidecar, timeout_ms: u32) !Termination {
        var kind: u32 = 0;
        var code: u32 = 0;
        try check(self.api.wait(self.id, timeout_ms, &kind, &code));
        return switch (kind) {
            1 => .{ .exited = code },
            2 => .{ .signal = code },
            3 => .{ .stopped = code },
            4 => .{ .unknown = code },
            else => error.ElectrobunCoreFailure,
        };
    }

    /// Force termination and discard buffered data. Still call release.
    pub fn cancel(self: Sidecar) !void {
        try check(self.api.cancel(self.id));
    }

    /// Worker only. Stops any remaining child and invalidates all copies.
    pub fn release(self: Sidecar) !void {
        try check(self.api.release(self.id));
    }
};

// This service has its own status namespace. Never read the legacy error
// string, which could contain sensitive OS diagnostic text.
const Secret = struct {
    const Operation = enum(u32) { get = 1, set = 2, delete = 3 };
    const Call = *const fn (u32, [*]const u8, u32, ?[*]u8, u32, *u32) callconv(.c) u32;
    const Buffer = [2048]u8;

    fn invoke(symbol: ?Call, op: Operation, key: []const u8, bytes: ?[]u8) !u32 {
        const call = symbol orelse return error.Unavailable;
        if (key.len == 0 or key.len > 256 or !validText(key)) return error.InvalidArgument;
        if (op == .set and (bytes.?.len == 0 or bytes.?.len > 2048)) return error.InvalidArgument;

        // Key and value may be slices of the same allocation. Keep the ABI
        // pointers disjoint without duplicating the caller's secret.
        var account: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &account);
        @memcpy(account[0..key.len], key);
        var used: u32 = 0;
        const code = call(@backingInt(op), &account, @intCast(key.len), if (bytes) |b| b.ptr else null, if (bytes) |b| @intCast(b.len) else 0, &used);
        if (code != 0 or op != .get) {
            if (used != 0) return error.ElectrobunCoreFailure;
        } else if (used == 0 or used > 2048) return error.ElectrobunCoreFailure;
        return switch (code) {
            0 => used,
            1 => error.Unavailable,
            2 => error.Denied,
            3 => error.Cancelled,
            5 => error.InvalidArgument,
            8 => error.WouldBlock,
            10 => if (op == .set) error.ElectrobunCoreFailure else error.NotFound,
            11 => error.Locked,
            else => error.ElectrobunCoreFailure,
        };
    }

    fn read(symbol: ?Call, key: []const u8, scratch: *Buffer, allocator: std.mem.Allocator) ![]u8 {
        defer std.crypto.secureZero(u8, scratch);
        const len = try invoke(symbol, .get, key, scratch);
        return allocator.dupe(u8, scratch[0..len]);
    }
};

pub const Core = struct {
    allocator: std.mem.Allocator,
    lib: DynamicLibrary,
    symbols: Symbols,
    image_api: ?NativeImage.Api = null,
    // The updater is process-global. Only a handle that configured it owns
    // automatic teardown; a handle whose configuration never succeeded must
    // not stop another one. Normal apps use one Core handle per process.
    updater_configured: bool = false,
    notification_handler_registered: bool = false,
    power_registered: bool = false,
    used_inhibitors: std.atomic.Value(bool) = .init(false),
    appearance_registered: bool = false,
    display_change_registered: bool = false,
    webview_lifecycle_registered: bool = false,
    launch_wake_registered: bool = false,
    instance_primary: bool = false,

    const LastErrorFn = *const fn () callconv(.c) [*:0]const u8;
    const RunMainThreadFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int;
    const SetWebviewHostTransportEnabledFn = *const fn (bool) callconv(.c) bool;
    const ConfigureWebviewRuntimeFn = *const fn (u32, [*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const GetWindowStyleFn = *const fn (bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool, bool) callconv(.c) u32;
    const CreateWindowFn = *const fn (f64, f64, f64, f64, u32, [*:0]const u8, bool, [*:0]const u8, bool, bool, bool, f64, f64, ?WindowCloseHandler, ?WindowMoveHandler, ?WindowResizeHandler, ?WindowFocusHandler, ?WindowBlurHandler, ?WindowKeyHandler, ?WindowShouldCloseHandler) callconv(.c) u32;
    const CreateWebviewFn = *const fn (u32, u32, [*:0]const u8, [*:0]const u8, f64, f64, f64, f64, bool, [*:0]const u8, ?DecideNavigationHandler, ?WebviewEventHandler, ?WebviewPostMessageHandler, ?WebviewPostMessageHandler, ?WebviewPostMessageHandler, [*:0]const u8, [*:0]const u8, [*:0]const u8, bool, bool, bool, bool) callconv(.c) u32;
    const SetNextWebviewAllowedProtocolsFn = *const fn (bool, bool) callconv(.c) void;
    const CreateWGPUViewFn = *const fn (u32, f64, f64, f64, f64, bool, bool, bool) callconv(.c) u32;
    const SetWindowTitleFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const MinimizeWindowFn = *const fn (u32) callconv(.c) void;
    const RestoreWindowFn = *const fn (u32) callconv(.c) void;
    const IsWindowMinimizedFn = *const fn (u32) callconv(.c) bool;
    const MaximizeWindowFn = *const fn (u32) callconv(.c) void;
    const UnmaximizeWindowFn = *const fn (u32) callconv(.c) void;
    const IsWindowMaximizedFn = *const fn (u32) callconv(.c) bool;
    const SetWindowFullScreenFn = *const fn (u32, bool) callconv(.c) void;
    const IsWindowFullScreenFn = *const fn (u32) callconv(.c) bool;
    const SetWindowAlwaysOnTopFn = *const fn (u32, bool) callconv(.c) void;
    const IsWindowAlwaysOnTopFn = *const fn (u32) callconv(.c) bool;
    const SetWindowVisibleOnAllWorkspacesFn = *const fn (u32, bool) callconv(.c) void;
    const IsWindowVisibleOnAllWorkspacesFn = *const fn (u32) callconv(.c) bool;
    const ShowWindowFn = *const fn (u32, bool) callconv(.c) void;
    const ActivateWindowFn = *const fn (u32) callconv(.c) void;
    const HideWindowFn = *const fn (u32) callconv(.c) void;
    const IsWindowVisibleFn = *const fn (u32) callconv(.c) bool;
    const SetWindowButtonPositionFn = *const fn (u32, f64, f64) callconv(.c) void;
    const GetWindowButtonPositionFn = *const fn (u32, *f64, *f64) callconv(.c) void;
    const CenterWindowFn = *const fn (u32) callconv(.c) void;
    const SetWindowPositionFn = *const fn (u32, f64, f64) callconv(.c) void;
    const SetWindowSizeFn = *const fn (u32, f64, f64) callconv(.c) void;
    const SetWindowFrameFn = *const fn (u32, f64, f64, f64, f64) callconv(.c) void;
    const GetWindowFrameFn = *const fn (u32, *f64, *f64, *f64, *f64) callconv(.c) void;
    const CloseWindowFn = *const fn (u32) callconv(.c) void;
    const RequestWindowCloseFn = *const fn (u32) callconv(.c) void;
    const ResizeWebviewFn = *const fn (u32, f64, f64, f64, f64, [*:0]const u8) callconv(.c) void;
    const LoadURLInWebViewFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const LoadHTMLInWebViewFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const UpdatePreloadScriptToWebViewFn = *const fn (u32, [*:0]const u8, [*:0]const u8, bool) callconv(.c) void;
    const WebviewCanGoBackFn = *const fn (u32) callconv(.c) bool;
    const WebviewCanGoForwardFn = *const fn (u32) callconv(.c) bool;
    const WebviewGoBackFn = *const fn (u32) callconv(.c) void;
    const WebviewGoForwardFn = *const fn (u32) callconv(.c) void;
    const WebviewReloadFn = *const fn (u32) callconv(.c) void;
    const WebviewRemoveFn = *const fn (u32) callconv(.c) void;
    const SetWebviewHTMLContentFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const WebviewSetTransparentFn = *const fn (u32, bool) callconv(.c) void;
    const WebviewSetPassthroughFn = *const fn (u32, bool) callconv(.c) void;
    const WebviewSetHiddenFn = *const fn (u32, bool) callconv(.c) void;
    const WebviewSetSpellCheckFn = *const fn (u32, bool) callconv(.c) bool;
    const SetWebviewNavigationRulesFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const WebviewFindInPageFn = *const fn (u32, [*:0]const u8, bool, bool) callconv(.c) void;
    const WebviewStopFindFn = *const fn (u32) callconv(.c) void;
    const SendInternalMessageToWebviewFn = *const fn (u32, [*:0]const u8) callconv(.c) bool;
    const SendHostMessageToWebviewViaTransportFn = *const fn (u32, [*:0]const u8) callconv(.c) bool;
    const PopNextQueuedHostMessageFn = *const fn (*u32) callconv(.c) ?[*:0]u8;
    const FreeCoreStringFn = *const fn (?[*:0]u8) callconv(.c) void;
    const InstallationConfigureFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const GetInstallationIdFn = *const fn () callconv(.c) ?[*:0]u8;
    const InsightsConfigureFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const InsightsTrackFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const InsightsIdentifyFn = *const fn (?[*:0]const u8) callconv(.c) void;
    const InsightsVoidFn = *const fn () callconv(.c) void;
    const InsightsSetEnabledFn = *const fn (bool) callconv(.c) void;
    const InsightsGetInstallationIdFn = *const fn () callconv(.c) ?[*:0]u8;
    const UpdaterConfigureFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const UpdaterRequestFn = *const fn ([*:0]const u8) callconv(.c) ?[*:0]u8;
    const UpdaterGetStateFn = *const fn () callconv(.c) ?[*:0]u8;
    const UpdaterGetEventsFn = *const fn (u64, u32) callconv(.c) ?[*:0]u8;
    const UpdaterShutdownFn = *const fn () callconv(.c) void;
    const WebviewOpenDevToolsFn = *const fn (u32) callconv(.c) void;
    const WebviewCloseDevToolsFn = *const fn (u32) callconv(.c) void;
    const WebviewToggleDevToolsFn = *const fn (u32) callconv(.c) void;
    const WebviewSetPageZoomFn = *const fn (u32, f64) callconv(.c) void;
    const WebviewGetPageZoomFn = *const fn (u32) callconv(.c) f64;
    const SetWGPUViewFrameFn = *const fn (u32, f64, f64, f64, f64) callconv(.c) void;
    const ResizeWGPUViewFn = *const fn (u32, f64, f64, f64, f64, [*:0]const u8) callconv(.c) void;
    const SetWGPUViewTransparentFn = *const fn (u32, bool) callconv(.c) void;
    const SetWGPUViewPassthroughFn = *const fn (u32, bool) callconv(.c) void;
    const SetWGPUViewHiddenFn = *const fn (u32, bool) callconv(.c) void;
    const RemoveWGPUViewFn = *const fn (u32) callconv(.c) void;
    const GetWGPUViewPointerFn = *const fn (u32) callconv(.c) ?*anyopaque;
    const GetWGPUViewNativeHandleFn = *const fn (u32) callconv(.c) ?*anyopaque;
    const RunWGPUViewTestFn = *const fn (u32) callconv(.c) void;
    const ToggleWGPUViewTestShaderFn = *const fn (u32) callconv(.c) void;
    const EvaluateJavaScriptWithNoCompletionFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const CreateTrayFn = *const fn ([*:0]const u8, [*:0]const u8, bool, u32, u32, ?*const fn (u32, [*:0]const u8) callconv(.c) void) callconv(.c) u32;
    const ShowTrayFn = *const fn (u32) callconv(.c) bool;
    const HideTrayFn = *const fn (u32) callconv(.c) void;
    const TrayTextFn = *const fn (u32, [*:0]const u8) callconv(.c) u32;
    const SetTrayClickHandlerFn = *const fn (u32, ?TrayClickHandler) callconv(.c) u32;
    const SetTrayMenuTriggerFn = *const fn (u32, u32) callconv(.c) u32;
    const PopupTrayMenuFn = *const fn (u32, u32, f64, f64) callconv(.c) u32;
    const GetTrayBoundsLogicalFn = *const fn (u32, *DisplayRect) callconv(.c) u32;
    const GetTrayPopupBoundsFn = *const fn (u32, f64, f64, f64, *DisplayRect) callconv(.c) u32;
    const SetTrayTitleFn = *const fn (u32, [*:0]const u8) callconv(.c) void;
    const RemoveTrayFn = *const fn (u32) callconv(.c) void;
    const GetTrayBoundsFn = *const fn (u32) callconv(.c) [*:0]const u8;
    const SetDockIconVisibleFn = *const fn (bool) callconv(.c) void;
    const IsDockIconVisibleFn = *const fn () callconv(.c) bool;
    const SetWindowContentLimitsFn = *const fn (u32, f64, f64, f64, f64) callconv(.c) u32;
    const SetWindowResizableFn = *const fn (u32, bool) callconv(.c) u32;
    const MoveViewFn = *const fn (bool, u32, u32, u32) callconv(.c) u32;
    const SetWindowParentFn = *const fn (u32, u32, bool) callconv(.c) u32;
    const SetPowerEventHandlerFn = *const fn (?PowerCallback) callconv(.c) u32;
    const AcquireSleepInhibitorFn = *const fn (u32, [*:0]const u8, *u64) callconv(.c) u32;
    const ReleaseSleepInhibitorFn = *const fn (u64) callconv(.c) u32;
    const ReleaseAllSleepInhibitorsFn = *const fn () callconv(.c) u32;
    const GetSystemStateFn = *const fn (*u32, *u32, *u32) callconv(.c) u32;
    const SetSystemAppearanceChangeHandlerFn = *const fn (?AppearanceCallback) callconv(.c) u32;
    const SetDisplayChangeHandlerFn = *const fn (?DisplayChangeHandler) callconv(.c) u32;
    const CopyDisplayJsonFn = *const fn (u32, [*]u8, u32, *u32) callconv(.c) u32;
    const BestDisplayFn = *const fn ([*]const DisplayGeometry, u32, *const DisplayRect, *u32) callconv(.c) u32;
    const ConvertDisplayFn = *const fn (*const DisplayGeometry, *const DisplayRect, *DisplayRect) callconv(.c) u32;
    const GetPrimaryDisplayFn = *const fn () callconv(.c) ?[*:0]const u8;
    const GetAllDisplaysFn = *const fn () callconv(.c) ?[*:0]const u8;
    const GetCursorScreenPointFn = *const fn () callconv(.c) ?[*:0]const u8;
    const CaptureScreenRegionFn = *const fn (f64, f64, u32, u32, [*]u8, u64) callconv(.c) bool;
    const MoveToTrashFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const ShowItemInFolderFn = *const fn ([*:0]const u8) callconv(.c) void;
    const OpenExternalFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const OpenPathFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const ListWindowIdsFn = *const fn (?[*]u32, u32, *u32) callconv(.c) u32;
    const GetWindowContentSizeFn = *const fn (u32, *f64, *f64) callconv(.c) void;
    const NotificationCapabilitiesFn = *const fn () callconv(.c) i32;
    const SetNotificationHandlerFn = *const fn (?NotificationHandler) callconv(.c) bool;
    const ShowNotificationWithOptionsFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const WriteClipboardFn = *const fn (?[*:0]const u8, ?[*:0]const u8, ?[*]const u8, u32, ?[*]const [*:0]const u8, u32) callconv(.c) u32;
    const ReadClipboardFn = *const fn (u32, ?[*]u8, u32, *u32) callconv(.c) u32;
    const ClipboardCopyPNGFn = *const fn (?[*]u8, usize) callconv(.c) usize;
    const ClipboardWriteImageFn = *const fn (?*const anyopaque, u64) callconv(.c) void;
    const ShowNotificationFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, bool) callconv(.c) void;
    const ClipboardReadTextFn = *const fn () callconv(.c) ?[*:0]const u8;
    const ClipboardWriteTextFn = *const fn ([*:0]const u8) callconv(.c) void;
    const ClipboardClearFn = *const fn () callconv(.c) void;
    const ClipboardAvailableFormatsFn = *const fn () callconv(.c) ?[*:0]const u8;
    const SetApplicationMenuFn = *const fn ([*:0]const u8, ?StatusItemHandler) callconv(.c) void;
    const ShowContextMenuFn = *const fn ([*:0]const u8, ?StatusItemHandler) callconv(.c) void;
    const SetFileDropFn = *const fn (u32, u32, ?FileDropWakeHandler) callconv(.c) u32;
    const ReadFileDropFn = *const fn (u32, ?[*]u8, u32, *u32, *f64, *f64, *u32) callconv(.c) u32;
    const DragFilesFn = *const fn (u32, [*]const [*:0]const u8, u32, u32, ?DragFilesWakeHandler, *u64) callconv(.c) u32;
    const ReadDragFilesFn = *const fn (u32, u64, *u32) callconv(.c) u32;
    const ReleaseDragFilesFn = *const fn (u32, u64) callconv(.c) u32;
    const SaveAsFn = *const fn (u32, [*:0]const u8, [*:0]const u8, [*:0]const u8, ?SaveAsWakeHandler, *u64) callconv(.c) u32;
    const ReadSaveAsFn = *const fn (u32, u64, ?[*]u8, u32, *u32) callconv(.c) u32;
    const SaveAsActionFn = *const fn (u32, u64) callconv(.c) u32;
    const OpenFileDialogFn = *const fn ([*:0]const u8, [*:0]const u8, c_int, c_int, c_int) callconv(.c) ?[*:0]const u8;
    const ShowMessageBoxFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, c_int, c_int) callconv(.c) c_int;
    const SetGlobalShortcutCallbackFn = *const fn (?GlobalShortcutHandler) callconv(.c) void;
    const RegisterGlobalShortcutFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const UnregisterGlobalShortcutFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const UnregisterAllGlobalShortcutsFn = *const fn () callconv(.c) void;
    const IsGlobalShortcutRegisteredFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const ConfigureSessionNetworkFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) u32;
    const ReadSessionNetworkFn = *const fn ([*:0]const u8, [*]u8, u32, *u32) callconv(.c) u32;
    const SessionGetCookiesFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?[*:0]const u8;
    const SessionSetCookieFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const SessionRemoveCookieFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const SessionClearCookiesFn = *const fn ([*:0]const u8) callconv(.c) void;
    const SessionClearStorageDataFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) void;
    const ReleaseInstanceFn = *const fn () callconv(.c) u32;
    const ClaimInstanceFn = *const fn ([*]const u8, u32, *u32) callconv(.c) u32;
    const SetWebviewLifecycleWakeHandlerFn = *const fn (?WebviewLifecycleWakeHandler) callconv(.c) u32;
    const InstallWebviewResourcesFn = *const fn (u32, [*:0]const u8, WebviewResourceWakeHandler) callconv(.c) u32;
    const BeginWebviewResourceFn = *const fn (u32, u64, u32, [*:0]const u8, u64, *u64, *u64) callconv(.c) u32;
    const WriteWebviewResourceFn = *const fn (u32, u64, [*]const u8, u32) callconv(.c) u32;
    const CancelWebviewResourceFn = *const fn (u32, u64) callconv(.c) u32;
    const ConfigureWebviewDownloadsFn = *const fn (u32, WebviewDownloadWakeHandler) callconv(.c) u32;
    const ControlWebviewDownloadFn = *const fn (u32, u32, u32, ?[*:0]const u8) callconv(.c) u32;
    const WebviewOutputCapabilitiesFn = *const fn (u32, *u32) callconv(.c) u32;
    const GetWebviewOutputDocumentFn = *const fn (u32, *u64) callconv(.c) u32;
    const StartWebviewOutputForDocumentFn = *const fn (u32, u64, u32, ?[*:0]const u8, ?[*:0]const u8, ?WebviewOutputWakeHandler, *u64) callconv(.c) u32;
    const StartWebviewOutputFn = *const fn (u32, u32, ?[*:0]const u8, ?[*:0]const u8, ?WebviewOutputWakeHandler, *u64) callconv(.c) u32;
    const WebviewOutputActionFn = *const fn (u32, u64) callconv(.c) u32;
    const ConfigureWebviewPolicyFn = *const fn (u32, [*:0]const u8, ?WebviewRequestWakeHandler) callconv(.c) u32;
    const ReplyWebviewRequestFn = *const fn (u32, u64, bool, [*:0]const u8) callconv(.c) u32;
    const ReadWebviewPayloadFn = *const fn (u32, [*]u8, u32, *u32) callconv(.c) u32;
    const SetLaunchWakeHandlerFn = *const fn (?LaunchWakeHandler) callconv(.c) u32;
    const ReadLaunchEventFn = *const fn (?[*]u8, u32, *u32) callconv(.c) u32;
    const SetURLOpenHandlerFn = *const fn (?URLOpenHandler) callconv(.c) void;
    const SetAppReopenHandlerFn = *const fn (?AppReopenHandler) callconv(.c) void;
    const GetLoginItemFn = *const fn (*u32) callconv(.c) u32;
    const SetLoginItemFn = *const fn (bool, *u32) callconv(.c) u32;
    const RelaunchApprovedFn = *const fn ([*]const u8, u32) callconv(.c) u32;
    const SetQuitRequestedHandlerFn = *const fn (?QuitRequestedHandler) callconv(.c) void;
    const SetExitOnLastWindowClosedFn = *const fn (bool) callconv(.c) void;
    const StopEventLoopFn = *const fn () callconv(.c) void;
    const WaitForShutdownCompleteFn = *const fn (c_int) callconv(.c) void;
    const ForceExitFn = *const fn (c_int) callconv(.c) void;
    const QuitGracefullyFn = *const fn (c_int, c_int) callconv(.c) void;
    const WgpuCreateSurfaceForViewFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const WgpuCreateAdapterDeviceMainThreadFn = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void;
    const WgpuSurfaceConfigureMainThreadFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;
    const WgpuSurfaceGetCurrentTextureMainThreadFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;
    const WgpuSurfacePresentMainThreadFn = *const fn (?*anyopaque) callconv(.c) i32;

    const Symbols = struct {
        last_error: LastErrorFn,
        run_main_thread: RunMainThreadFn,
        configure_webview_runtime: ConfigureWebviewRuntimeFn,
        set_webview_host_transport_enabled: SetWebviewHostTransportEnabledFn,
        get_window_style: GetWindowStyleFn,
        create_window: CreateWindowFn,
        create_webview: CreateWebviewFn,
        set_next_webview_allowed_protocols: SetNextWebviewAllowedProtocolsFn,
        create_wgpu_view: CreateWGPUViewFn,
        set_window_title: SetWindowTitleFn,
        minimize_window: MinimizeWindowFn,
        restore_window: RestoreWindowFn,
        is_window_minimized: IsWindowMinimizedFn,
        maximize_window: MaximizeWindowFn,
        unmaximize_window: UnmaximizeWindowFn,
        is_window_maximized: IsWindowMaximizedFn,
        set_window_full_screen: SetWindowFullScreenFn,
        is_window_full_screen: IsWindowFullScreenFn,
        set_window_always_on_top: SetWindowAlwaysOnTopFn,
        is_window_always_on_top: IsWindowAlwaysOnTopFn,
        set_window_visible_on_all_workspaces: SetWindowVisibleOnAllWorkspacesFn,
        is_window_visible_on_all_workspaces: IsWindowVisibleOnAllWorkspacesFn,
        show_window: ShowWindowFn,
        activate_window: ActivateWindowFn,
        hide_window: HideWindowFn,
        is_window_visible: IsWindowVisibleFn,
        set_window_button_position: SetWindowButtonPositionFn,
        get_window_button_position: GetWindowButtonPositionFn,
        center_window: CenterWindowFn,
        set_window_position: SetWindowPositionFn,
        set_window_size: SetWindowSizeFn,
        set_window_frame: SetWindowFrameFn,
        get_window_frame: GetWindowFrameFn,
        close_window: CloseWindowFn,
        request_window_close: RequestWindowCloseFn,
        resize_webview: ResizeWebviewFn,
        load_url_in_webview: LoadURLInWebViewFn,
        load_html_in_webview: LoadHTMLInWebViewFn,
        update_preload_script_to_webview: UpdatePreloadScriptToWebViewFn,
        webview_can_go_back: WebviewCanGoBackFn,
        webview_can_go_forward: WebviewCanGoForwardFn,
        webview_go_back: WebviewGoBackFn,
        webview_go_forward: WebviewGoForwardFn,
        webview_reload: WebviewReloadFn,
        webview_remove: WebviewRemoveFn,
        set_webview_html_content: SetWebviewHTMLContentFn,
        webview_set_transparent: WebviewSetTransparentFn,
        webview_set_passthrough: WebviewSetPassthroughFn,
        webview_set_hidden: WebviewSetHiddenFn,
        webview_set_spell_check: WebviewSetSpellCheckFn,
        set_webview_navigation_rules: SetWebviewNavigationRulesFn,
        webview_find_in_page: WebviewFindInPageFn,
        webview_stop_find: WebviewStopFindFn,
        send_internal_message_to_webview: SendInternalMessageToWebviewFn,
        send_host_message_to_webview_via_transport: SendHostMessageToWebviewViaTransportFn,
        pop_next_queued_host_message: PopNextQueuedHostMessageFn,
        free_core_string: FreeCoreStringFn,
        installation_configure: ?InstallationConfigureFn = null,
        get_installation_id: ?GetInstallationIdFn = null,
        insights_configure: ?InsightsConfigureFn = null,
        insights_track: ?InsightsTrackFn = null,
        insights_identify: ?InsightsIdentifyFn = null,
        insights_reset: ?InsightsVoidFn = null,
        insights_set_enabled: ?InsightsSetEnabledFn = null,
        insights_get_installation_id: ?InsightsGetInstallationIdFn = null,
        insights_flush: ?InsightsVoidFn = null,
        insights_shutdown: ?InsightsVoidFn = null,
        updater_configure: ?UpdaterConfigureFn = null,
        updater_request: ?UpdaterRequestFn = null,
        updater_get_state: ?UpdaterGetStateFn = null,
        updater_get_events: ?UpdaterGetEventsFn = null,
        updater_shutdown: ?UpdaterShutdownFn = null,
        webview_open_devtools: WebviewOpenDevToolsFn,
        webview_close_devtools: WebviewCloseDevToolsFn,
        webview_toggle_devtools: WebviewToggleDevToolsFn,
        webview_set_page_zoom: WebviewSetPageZoomFn,
        webview_get_page_zoom: WebviewGetPageZoomFn,
        set_wgpu_view_frame: SetWGPUViewFrameFn,
        resize_wgpu_view: ResizeWGPUViewFn,
        set_wgpu_view_transparent: SetWGPUViewTransparentFn,
        set_wgpu_view_passthrough: SetWGPUViewPassthroughFn,
        set_wgpu_view_hidden: SetWGPUViewHiddenFn,
        remove_wgpu_view: RemoveWGPUViewFn,
        get_wgpu_view_pointer: GetWGPUViewPointerFn,
        get_wgpu_view_native_handle: GetWGPUViewNativeHandleFn,
        run_wgpu_view_test: RunWGPUViewTestFn,
        toggle_wgpu_view_test_shader: ToggleWGPUViewTestShaderFn,
        evaluate_javascript_with_no_completion: EvaluateJavaScriptWithNoCompletionFn,
        create_tray: CreateTrayFn,
        show_tray: ShowTrayFn,
        hide_tray: HideTrayFn,
        set_tray_tooltip: ?TrayTextFn,
        set_tray_click_handler: ?SetTrayClickHandlerFn,
        set_tray_menu_trigger: ?SetTrayMenuTriggerFn,
        popup_tray_menu: ?PopupTrayMenuFn,
        update_tray_menu: ?TrayTextFn,
        get_tray_bounds_logical: ?GetTrayBoundsLogicalFn,
        get_tray_popup_bounds: ?GetTrayPopupBoundsFn,
        set_tray_title: SetTrayTitleFn,
        remove_tray: RemoveTrayFn,
        get_tray_bounds: GetTrayBoundsFn,
        set_dock_icon_visible: SetDockIconVisibleFn,
        is_dock_icon_visible: IsDockIconVisibleFn,
        set_window_content_limits: ?SetWindowContentLimitsFn,
        set_window_resizable: ?SetWindowResizableFn,
        move_view: ?MoveViewFn,
        set_window_parent: ?SetWindowParentFn,
        get_power_state: ?GetSystemStateFn,
        set_power_event_handler: ?SetPowerEventHandlerFn,
        acquire_sleep_inhibitor: ?AcquireSleepInhibitorFn,
        release_sleep_inhibitor: ?ReleaseSleepInhibitorFn,
        release_all_sleep_inhibitors: ?ReleaseAllSleepInhibitorsFn,
        get_system_appearance: ?GetSystemStateFn,
        set_system_appearance_change_handler: ?SetSystemAppearanceChangeHandlerFn,
        set_display_change_handler: ?SetDisplayChangeHandlerFn,
        copy_display_json: ?CopyDisplayJsonFn,
        best_display: ?BestDisplayFn,
        logical_to_physical: ?ConvertDisplayFn,
        physical_to_logical: ?ConvertDisplayFn,
        get_primary_display: GetPrimaryDisplayFn,
        get_all_displays: GetAllDisplaysFn,
        get_cursor_screen_point: GetCursorScreenPointFn,
        capture_screen_region: CaptureScreenRegionFn,
        move_to_trash: MoveToTrashFn,
        show_item_in_folder: ShowItemInFolderFn,
        open_external: OpenExternalFn,
        open_path: OpenPathFn,
        list_window_ids: ?ListWindowIdsFn,
        get_window_content_size: ?GetWindowContentSizeFn,
        set_tray_image: ?SetTrayTitleFn,
        set_tray_menu: ?SetTrayTitleFn,
        notification_capabilities: ?NotificationCapabilitiesFn,
        set_notification_handler: ?SetNotificationHandlerFn,
        show_notification_with_options: ?ShowNotificationWithOptionsFn,
        write_clipboard: ?WriteClipboardFn,
        read_clipboard: ?ReadClipboardFn,
        clipboard_copy_png: ?ClipboardCopyPNGFn,
        clipboard_write_image: ?ClipboardWriteImageFn,
        show_notification: ShowNotificationFn,
        clipboard_read_text: ClipboardReadTextFn,
        clipboard_write_text: ClipboardWriteTextFn,
        clipboard_clear: ClipboardClearFn,
        clipboard_available_formats: ClipboardAvailableFormatsFn,
        set_application_menu: SetApplicationMenuFn,
        show_context_menu: ShowContextMenuFn,
        set_file_drop: ?SetFileDropFn,
        read_file_drop: ?ReadFileDropFn,
        drag_files: ?DragFilesFn,
        read_drag_files: ?ReadDragFilesFn,
        release_drag_files: ?ReleaseDragFilesFn,
        save_as: ?SaveAsFn,
        read_save_as: ?ReadSaveAsFn,
        cancel_save_as: ?SaveAsActionFn,
        release_save_as: ?SaveAsActionFn,
        open_file_dialog: OpenFileDialogFn,
        show_message_box: ShowMessageBoxFn,
        set_global_shortcut_callback: SetGlobalShortcutCallbackFn,
        register_global_shortcut: RegisterGlobalShortcutFn,
        unregister_global_shortcut: UnregisterGlobalShortcutFn,
        unregister_all_global_shortcuts: UnregisterAllGlobalShortcutsFn,
        is_global_shortcut_registered: IsGlobalShortcutRegisteredFn,
        configure_session_network: ?ConfigureSessionNetworkFn,
        read_session_network: ?ReadSessionNetworkFn,
        session_get_cookies: SessionGetCookiesFn,
        session_set_cookie: SessionSetCookieFn,
        session_remove_cookie: SessionRemoveCookieFn,
        session_clear_cookies: SessionClearCookiesFn,
        session_clear_storage_data: SessionClearStorageDataFn,
        release_instance: ?ReleaseInstanceFn,
        claim_instance: ?ClaimInstanceFn,
        set_webview_lifecycle_wake_handler: ?SetWebviewLifecycleWakeHandlerFn,
        install_webview_resources: ?InstallWebviewResourcesFn,
        read_webview_resource_event: ?ReadWebviewPayloadFn,
        begin_webview_resource_response: ?BeginWebviewResourceFn,
        write_webview_resource: ?WriteWebviewResourceFn,
        cancel_webview_resource: ?CancelWebviewResourceFn,
        configure_webview_downloads: ?ConfigureWebviewDownloadsFn,
        read_webview_download: ?ReadWebviewPayloadFn,
        control_webview_download: ?ControlWebviewDownloadFn,
        webview_output_capabilities: ?WebviewOutputCapabilitiesFn,
        get_webview_output_document: ?GetWebviewOutputDocumentFn,
        start_webview_output_for_document: ?StartWebviewOutputForDocumentFn,
        start_webview_output: ?StartWebviewOutputFn,
        read_webview_output: ?WebviewOutputActionFn,
        cancel_webview_output: ?WebviewOutputActionFn,
        release_webview_output: ?WebviewOutputActionFn,
        configure_webview_policy: ?ConfigureWebviewPolicyFn,
        read_webview_request: ?ReadWebviewPayloadFn,
        reply_webview_request: ?ReplyWebviewRequestFn,
        read_webview_lifecycle_event: ?ReadWebviewPayloadFn,
        get_webview_lifecycle_state: ?ReadWebviewPayloadFn,
        set_launch_wake_handler: ?SetLaunchWakeHandlerFn,
        read_launch_event: ?ReadLaunchEventFn,
        set_url_open_handler: SetURLOpenHandlerFn,
        set_app_reopen_handler: SetAppReopenHandlerFn,
        get_login_item: ?GetLoginItemFn,
        set_login_item: ?SetLoginItemFn,
        relaunch_approved: ?RelaunchApprovedFn,
        set_quit_requested_handler: SetQuitRequestedHandlerFn,
        set_exit_on_last_window_closed: SetExitOnLastWindowClosedFn,
        stop_event_loop: StopEventLoopFn,
        wait_for_shutdown_complete: WaitForShutdownCompleteFn,
        force_exit: ForceExitFn,
        quit_gracefully: QuitGracefullyFn,
        wgpu_create_surface_for_view: WgpuCreateSurfaceForViewFn,
        wgpu_create_adapter_device_main_thread: WgpuCreateAdapterDeviceMainThreadFn,
        wgpu_surface_configure_main_thread: WgpuSurfaceConfigureMainThreadFn,
        wgpu_surface_get_current_texture_main_thread: WgpuSurfaceGetCurrentTextureMainThreadFn,
        wgpu_surface_present_main_thread: WgpuSurfacePresentMainThreadFn,
    };

    pub fn load(allocator: std.mem.Allocator) !Core {
        const bundle_paths = try resolveBundlePaths(allocator);
        defer bundle_paths.deinit(allocator);

        const lib_name = switch (builtin.os.tag) {
            .windows => "ElectrobunCore.dll",
            .macos => "libElectrobunCore.dylib",
            else => "libElectrobunCore.so",
        };
        const lib_path = try std.fs.path.join(allocator, &.{ bundle_paths.exe_dir, lib_name });
        defer allocator.free(lib_path);

        var lib = try openDynamicLibrary(allocator, lib_path);
        errdefer lib.close();

        var core: Core = .{
            .allocator = allocator,
            .lib = lib,
            .symbols = .{
                .last_error = lib.lookup(LastErrorFn, "electrobun_core_last_error") orelse return error.MissingCoreSymbol,
                .run_main_thread = lib.lookup(RunMainThreadFn, "electrobun_core_run_main_thread") orelse return error.MissingCoreSymbol,
                .configure_webview_runtime = lib.lookup(ConfigureWebviewRuntimeFn, "configureWebviewRuntime") orelse return error.MissingCoreSymbol,
                .set_webview_host_transport_enabled = lib.lookup(SetWebviewHostTransportEnabledFn, "setWebviewHostTransportEnabled") orelse return error.MissingCoreSymbol,
                .get_window_style = lib.lookup(GetWindowStyleFn, "getWindowStyle") orelse return error.MissingCoreSymbol,
                .create_window = lib.lookup(CreateWindowFn, "createWindow") orelse return error.MissingCoreSymbol,
                .create_webview = lib.lookup(CreateWebviewFn, "createWebview") orelse return error.MissingCoreSymbol,
                .set_next_webview_allowed_protocols = lib.lookup(SetNextWebviewAllowedProtocolsFn, "setNextWebviewAllowedProtocols") orelse return error.MissingCoreSymbol,
                .create_wgpu_view = lib.lookup(CreateWGPUViewFn, "createWGPUView") orelse return error.MissingCoreSymbol,
                .set_window_title = lib.lookup(SetWindowTitleFn, "setWindowTitle") orelse return error.MissingCoreSymbol,
                .minimize_window = lib.lookup(MinimizeWindowFn, "minimizeWindow") orelse return error.MissingCoreSymbol,
                .restore_window = lib.lookup(RestoreWindowFn, "restoreWindow") orelse return error.MissingCoreSymbol,
                .is_window_minimized = lib.lookup(IsWindowMinimizedFn, "isWindowMinimized") orelse return error.MissingCoreSymbol,
                .maximize_window = lib.lookup(MaximizeWindowFn, "maximizeWindow") orelse return error.MissingCoreSymbol,
                .unmaximize_window = lib.lookup(UnmaximizeWindowFn, "unmaximizeWindow") orelse return error.MissingCoreSymbol,
                .is_window_maximized = lib.lookup(IsWindowMaximizedFn, "isWindowMaximized") orelse return error.MissingCoreSymbol,
                .set_window_full_screen = lib.lookup(SetWindowFullScreenFn, "setWindowFullScreen") orelse return error.MissingCoreSymbol,
                .is_window_full_screen = lib.lookup(IsWindowFullScreenFn, "isWindowFullScreen") orelse return error.MissingCoreSymbol,
                .set_window_always_on_top = lib.lookup(SetWindowAlwaysOnTopFn, "setWindowAlwaysOnTop") orelse return error.MissingCoreSymbol,
                .is_window_always_on_top = lib.lookup(IsWindowAlwaysOnTopFn, "isWindowAlwaysOnTop") orelse return error.MissingCoreSymbol,
                .set_window_visible_on_all_workspaces = lib.lookup(SetWindowVisibleOnAllWorkspacesFn, "setWindowVisibleOnAllWorkspaces") orelse return error.MissingCoreSymbol,
                .is_window_visible_on_all_workspaces = lib.lookup(IsWindowVisibleOnAllWorkspacesFn, "isWindowVisibleOnAllWorkspaces") orelse return error.MissingCoreSymbol,
                .show_window = lib.lookup(ShowWindowFn, "showWindow") orelse return error.MissingCoreSymbol,
                .activate_window = lib.lookup(ActivateWindowFn, "activateWindow") orelse return error.MissingCoreSymbol,
                .hide_window = lib.lookup(HideWindowFn, "hideWindow") orelse return error.MissingCoreSymbol,
                .is_window_visible = lib.lookup(IsWindowVisibleFn, "isWindowVisible") orelse return error.MissingCoreSymbol,
                .set_window_button_position = lib.lookup(SetWindowButtonPositionFn, "setWindowButtonPosition") orelse return error.MissingCoreSymbol,
                .get_window_button_position = lib.lookup(GetWindowButtonPositionFn, "getWindowButtonPosition") orelse return error.MissingCoreSymbol,
                .center_window = lib.lookup(CenterWindowFn, "centerWindow") orelse return error.MissingCoreSymbol,
                .set_window_position = lib.lookup(SetWindowPositionFn, "setWindowPosition") orelse return error.MissingCoreSymbol,
                .set_window_size = lib.lookup(SetWindowSizeFn, "setWindowSize") orelse return error.MissingCoreSymbol,
                .set_window_frame = lib.lookup(SetWindowFrameFn, "setWindowFrame") orelse return error.MissingCoreSymbol,
                .get_window_frame = lib.lookup(GetWindowFrameFn, "getWindowFrame") orelse return error.MissingCoreSymbol,
                .close_window = lib.lookup(CloseWindowFn, "closeWindow") orelse return error.MissingCoreSymbol,
                .request_window_close = lib.lookup(RequestWindowCloseFn, "requestWindowClose") orelse return error.MissingCoreSymbol,
                .resize_webview = lib.lookup(ResizeWebviewFn, "resizeWebview") orelse return error.MissingCoreSymbol,
                .load_url_in_webview = lib.lookup(LoadURLInWebViewFn, "loadURLInWebView") orelse return error.MissingCoreSymbol,
                .load_html_in_webview = lib.lookup(LoadHTMLInWebViewFn, "loadHTMLInWebView") orelse return error.MissingCoreSymbol,
                .update_preload_script_to_webview = lib.lookup(UpdatePreloadScriptToWebViewFn, "updatePreloadScriptToWebView") orelse return error.MissingCoreSymbol,
                .webview_can_go_back = lib.lookup(WebviewCanGoBackFn, "webviewCanGoBack") orelse return error.MissingCoreSymbol,
                .webview_can_go_forward = lib.lookup(WebviewCanGoForwardFn, "webviewCanGoForward") orelse return error.MissingCoreSymbol,
                .webview_go_back = lib.lookup(WebviewGoBackFn, "webviewGoBack") orelse return error.MissingCoreSymbol,
                .webview_go_forward = lib.lookup(WebviewGoForwardFn, "webviewGoForward") orelse return error.MissingCoreSymbol,
                .webview_reload = lib.lookup(WebviewReloadFn, "webviewReload") orelse return error.MissingCoreSymbol,
                .webview_remove = lib.lookup(WebviewRemoveFn, "webviewRemove") orelse return error.MissingCoreSymbol,
                .set_webview_html_content = lib.lookup(SetWebviewHTMLContentFn, "setWebviewHTMLContent") orelse return error.MissingCoreSymbol,
                .webview_set_transparent = lib.lookup(WebviewSetTransparentFn, "webviewSetTransparent") orelse return error.MissingCoreSymbol,
                .webview_set_passthrough = lib.lookup(WebviewSetPassthroughFn, "webviewSetPassthrough") orelse return error.MissingCoreSymbol,
                .webview_set_hidden = lib.lookup(WebviewSetHiddenFn, "webviewSetHidden") orelse return error.MissingCoreSymbol,
                .webview_set_spell_check = lib.lookup(WebviewSetSpellCheckFn, "webviewSetSpellCheck") orelse return error.MissingCoreSymbol,
                .set_webview_navigation_rules = lib.lookup(SetWebviewNavigationRulesFn, "setWebviewNavigationRules") orelse return error.MissingCoreSymbol,
                .webview_find_in_page = lib.lookup(WebviewFindInPageFn, "webviewFindInPage") orelse return error.MissingCoreSymbol,
                .webview_stop_find = lib.lookup(WebviewStopFindFn, "webviewStopFind") orelse return error.MissingCoreSymbol,
                .send_internal_message_to_webview = lib.lookup(SendInternalMessageToWebviewFn, "sendInternalMessageToWebview") orelse return error.MissingCoreSymbol,
                .send_host_message_to_webview_via_transport = lib.lookup(SendHostMessageToWebviewViaTransportFn, "sendHostMessageToWebviewViaTransport") orelse return error.MissingCoreSymbol,
                .pop_next_queued_host_message = lib.lookup(PopNextQueuedHostMessageFn, "popNextQueuedHostMessage") orelse return error.MissingCoreSymbol,
                .free_core_string = lib.lookup(FreeCoreStringFn, "freeCoreString") orelse return error.MissingCoreSymbol,
                .installation_configure = lib.lookup(InstallationConfigureFn, "installationConfigure"),
                .get_installation_id = lib.lookup(GetInstallationIdFn, "getInstallationId"),
                .insights_configure = lib.lookup(InsightsConfigureFn, "insightsConfigure"),
                .insights_track = lib.lookup(InsightsTrackFn, "insightsTrack"),
                .insights_identify = lib.lookup(InsightsIdentifyFn, "insightsIdentify"),
                .insights_reset = lib.lookup(InsightsVoidFn, "insightsReset"),
                .insights_set_enabled = lib.lookup(InsightsSetEnabledFn, "insightsSetEnabled"),
                .insights_get_installation_id = lib.lookup(InsightsGetInstallationIdFn, "insightsGetInstallationId"),
                .insights_flush = lib.lookup(InsightsVoidFn, "insightsFlush"),
                .insights_shutdown = lib.lookup(InsightsVoidFn, "insightsShutdown"),
                .updater_configure = lib.lookup(UpdaterConfigureFn, "updaterConfigure"),
                .updater_request = lib.lookup(UpdaterRequestFn, "updaterRequest"),
                .updater_get_state = lib.lookup(UpdaterGetStateFn, "updaterGetState"),
                .updater_get_events = lib.lookup(UpdaterGetEventsFn, "updaterGetEvents"),
                .updater_shutdown = lib.lookup(UpdaterShutdownFn, "updaterShutdown"),
                .webview_open_devtools = lib.lookup(WebviewOpenDevToolsFn, "webviewOpenDevTools") orelse return error.MissingCoreSymbol,
                .webview_close_devtools = lib.lookup(WebviewCloseDevToolsFn, "webviewCloseDevTools") orelse return error.MissingCoreSymbol,
                .webview_toggle_devtools = lib.lookup(WebviewToggleDevToolsFn, "webviewToggleDevTools") orelse return error.MissingCoreSymbol,
                .webview_set_page_zoom = lib.lookup(WebviewSetPageZoomFn, "webviewSetPageZoom") orelse return error.MissingCoreSymbol,
                .webview_get_page_zoom = lib.lookup(WebviewGetPageZoomFn, "webviewGetPageZoom") orelse return error.MissingCoreSymbol,
                .set_wgpu_view_frame = lib.lookup(SetWGPUViewFrameFn, "setWGPUViewFrame") orelse return error.MissingCoreSymbol,
                .resize_wgpu_view = lib.lookup(ResizeWGPUViewFn, "resizeWGPUView") orelse return error.MissingCoreSymbol,
                .set_wgpu_view_transparent = lib.lookup(SetWGPUViewTransparentFn, "setWGPUViewTransparent") orelse return error.MissingCoreSymbol,
                .set_wgpu_view_passthrough = lib.lookup(SetWGPUViewPassthroughFn, "setWGPUViewPassthrough") orelse return error.MissingCoreSymbol,
                .set_wgpu_view_hidden = lib.lookup(SetWGPUViewHiddenFn, "setWGPUViewHidden") orelse return error.MissingCoreSymbol,
                .remove_wgpu_view = lib.lookup(RemoveWGPUViewFn, "removeWGPUView") orelse return error.MissingCoreSymbol,
                .get_wgpu_view_pointer = lib.lookup(GetWGPUViewPointerFn, "getWGPUViewPointer") orelse return error.MissingCoreSymbol,
                .get_wgpu_view_native_handle = lib.lookup(GetWGPUViewNativeHandleFn, "getWGPUViewNativeHandle") orelse return error.MissingCoreSymbol,
                .run_wgpu_view_test = lib.lookup(RunWGPUViewTestFn, "runWGPUViewTest") orelse return error.MissingCoreSymbol,
                .toggle_wgpu_view_test_shader = lib.lookup(ToggleWGPUViewTestShaderFn, "toggleWGPUViewTestShader") orelse return error.MissingCoreSymbol,
                .evaluate_javascript_with_no_completion = lib.lookup(EvaluateJavaScriptWithNoCompletionFn, "evaluateJavaScriptWithNoCompletion") orelse return error.MissingCoreSymbol,
                .create_tray = lib.lookup(CreateTrayFn, "createTray") orelse return error.MissingCoreSymbol,
                .show_tray = lib.lookup(ShowTrayFn, "showTray") orelse return error.MissingCoreSymbol,
                .hide_tray = lib.lookup(HideTrayFn, "hideTray") orelse return error.MissingCoreSymbol,
                .set_tray_tooltip = lib.lookup(TrayTextFn, "electrobunSetTrayTooltip"),
                .set_tray_click_handler = lib.lookup(SetTrayClickHandlerFn, "electrobunSetTrayClickHandler"),
                .set_tray_menu_trigger = lib.lookup(SetTrayMenuTriggerFn, "electrobunSetTrayMenuTrigger"),
                .popup_tray_menu = lib.lookup(PopupTrayMenuFn, "electrobunPopupTrayMenu"),
                .update_tray_menu = lib.lookup(TrayTextFn, "electrobunUpdateTrayMenu"),
                .get_tray_bounds_logical = lib.lookup(GetTrayBoundsLogicalFn, "electrobunGetTrayBounds"),
                .get_tray_popup_bounds = lib.lookup(GetTrayPopupBoundsFn, "electrobunGetTrayPopupBounds"),
                .set_tray_title = lib.lookup(SetTrayTitleFn, "setTrayTitle") orelse return error.MissingCoreSymbol,
                .remove_tray = lib.lookup(RemoveTrayFn, "removeTray") orelse return error.MissingCoreSymbol,
                .get_tray_bounds = lib.lookup(GetTrayBoundsFn, "getTrayBounds") orelse return error.MissingCoreSymbol,
                .set_dock_icon_visible = lib.lookup(SetDockIconVisibleFn, "setDockIconVisible") orelse return error.MissingCoreSymbol,
                .is_dock_icon_visible = lib.lookup(IsDockIconVisibleFn, "isDockIconVisible") orelse return error.MissingCoreSymbol,
                .set_window_content_limits = lib.lookup(SetWindowContentLimitsFn, "electrobunSetWindowContentLimits"),
                .set_window_resizable = lib.lookup(SetWindowResizableFn, "electrobunSetWindowResizable"),
                .move_view = lib.lookup(MoveViewFn, "electrobunMoveView"),
                .set_window_parent = lib.lookup(SetWindowParentFn, "electrobunSetWindowParent"),
                .get_power_state = lib.lookup(GetSystemStateFn, "electrobunGetPowerState"),
                .set_power_event_handler = lib.lookup(SetPowerEventHandlerFn, "electrobunSetPowerEventHandler"),
                .acquire_sleep_inhibitor = lib.lookup(AcquireSleepInhibitorFn, "electrobunAcquireSleepInhibitor"),
                .release_sleep_inhibitor = lib.lookup(ReleaseSleepInhibitorFn, "electrobunReleaseSleepInhibitor"),
                .release_all_sleep_inhibitors = lib.lookup(ReleaseAllSleepInhibitorsFn, "electrobunReleaseAllSleepInhibitors"),
                .get_system_appearance = lib.lookup(GetSystemStateFn, "electrobunGetSystemAppearance"),
                .set_system_appearance_change_handler = lib.lookup(SetSystemAppearanceChangeHandlerFn, "electrobunSetSystemAppearanceChangeHandler"),
                .set_display_change_handler = lib.lookup(SetDisplayChangeHandlerFn, "electrobunSetDisplayChangeHandler"),
                .copy_display_json = lib.lookup(CopyDisplayJsonFn, "electrobunCopyDisplayJSON"),
                .best_display = lib.lookup(BestDisplayFn, "electrobunBestDisplay"),
                .logical_to_physical = lib.lookup(ConvertDisplayFn, "electrobunLogicalToPhysical"),
                .physical_to_logical = lib.lookup(ConvertDisplayFn, "electrobunPhysicalToLogical"),
                .get_primary_display = lib.lookup(GetPrimaryDisplayFn, "getPrimaryDisplay") orelse return error.MissingCoreSymbol,
                .get_all_displays = lib.lookup(GetAllDisplaysFn, "getAllDisplays") orelse return error.MissingCoreSymbol,
                .get_cursor_screen_point = lib.lookup(GetCursorScreenPointFn, "getCursorScreenPoint") orelse return error.MissingCoreSymbol,
                .capture_screen_region = lib.lookup(CaptureScreenRegionFn, "captureScreenRegion") orelse return error.MissingCoreSymbol,
                .move_to_trash = lib.lookup(MoveToTrashFn, "moveToTrash") orelse return error.MissingCoreSymbol,
                .show_item_in_folder = lib.lookup(ShowItemInFolderFn, "showItemInFolder") orelse return error.MissingCoreSymbol,
                .open_external = lib.lookup(OpenExternalFn, "openExternal") orelse return error.MissingCoreSymbol,
                .open_path = lib.lookup(OpenPathFn, "openPath") orelse return error.MissingCoreSymbol,
                .list_window_ids = lib.lookup(ListWindowIdsFn, "electrobunListWindowIds"),
                .get_window_content_size = lib.lookup(GetWindowContentSizeFn, "getWindowContentSize"),
                .set_tray_image = lib.lookup(SetTrayTitleFn, "setTrayImage"),
                .set_tray_menu = lib.lookup(SetTrayTitleFn, "setTrayMenu"),
                .notification_capabilities = lib.lookup(NotificationCapabilitiesFn, "notificationCapabilities"),
                .set_notification_handler = lib.lookup(SetNotificationHandlerFn, "setNotificationHandler"),
                .show_notification_with_options = lib.lookup(ShowNotificationWithOptionsFn, "showNotificationWithOptions"),
                .write_clipboard = lib.lookup(WriteClipboardFn, "electrobunWriteClipboard"),
                .read_clipboard = lib.lookup(ReadClipboardFn, "electrobunReadClipboard"),
                .clipboard_copy_png = lib.lookup(ClipboardCopyPNGFn, "clipboardCopyPNG"),
                .clipboard_write_image = lib.lookup(ClipboardWriteImageFn, "clipboardWriteImage"),
                .show_notification = lib.lookup(ShowNotificationFn, "showNotification") orelse return error.MissingCoreSymbol,
                .clipboard_read_text = lib.lookup(ClipboardReadTextFn, "clipboardReadText") orelse return error.MissingCoreSymbol,
                .clipboard_write_text = lib.lookup(ClipboardWriteTextFn, "clipboardWriteText") orelse return error.MissingCoreSymbol,
                .clipboard_clear = lib.lookup(ClipboardClearFn, "clipboardClear") orelse return error.MissingCoreSymbol,
                .clipboard_available_formats = lib.lookup(ClipboardAvailableFormatsFn, "clipboardAvailableFormats") orelse return error.MissingCoreSymbol,
                .set_application_menu = lib.lookup(SetApplicationMenuFn, "setApplicationMenu") orelse return error.MissingCoreSymbol,
                .show_context_menu = lib.lookup(ShowContextMenuFn, "showContextMenu") orelse return error.MissingCoreSymbol,
                .set_file_drop = lib.lookup(SetFileDropFn, "electrobunSetFileDrop"),
                .read_file_drop = lib.lookup(ReadFileDropFn, "electrobunReadFileDrop"),
                .drag_files = lib.lookup(DragFilesFn, "electrobunDragFiles"),
                .read_drag_files = lib.lookup(ReadDragFilesFn, "electrobunReadDragFiles"),
                .release_drag_files = lib.lookup(ReleaseDragFilesFn, "electrobunReleaseDragFiles"),
                .save_as = lib.lookup(SaveAsFn, "electrobunSaveAs"),
                .read_save_as = lib.lookup(ReadSaveAsFn, "electrobunReadSaveAs"),
                .cancel_save_as = lib.lookup(SaveAsActionFn, "electrobunCancelSaveAs"),
                .release_save_as = lib.lookup(SaveAsActionFn, "electrobunReleaseSaveAs"),
                .open_file_dialog = lib.lookup(OpenFileDialogFn, "openFileDialog") orelse return error.MissingCoreSymbol,
                .show_message_box = lib.lookup(ShowMessageBoxFn, "showMessageBox") orelse return error.MissingCoreSymbol,
                .set_global_shortcut_callback = lib.lookup(SetGlobalShortcutCallbackFn, "setGlobalShortcutCallback") orelse return error.MissingCoreSymbol,
                .register_global_shortcut = lib.lookup(RegisterGlobalShortcutFn, "registerGlobalShortcut") orelse return error.MissingCoreSymbol,
                .unregister_global_shortcut = lib.lookup(UnregisterGlobalShortcutFn, "unregisterGlobalShortcut") orelse return error.MissingCoreSymbol,
                .unregister_all_global_shortcuts = lib.lookup(UnregisterAllGlobalShortcutsFn, "unregisterAllGlobalShortcuts") orelse return error.MissingCoreSymbol,
                .is_global_shortcut_registered = lib.lookup(IsGlobalShortcutRegisteredFn, "isGlobalShortcutRegistered") orelse return error.MissingCoreSymbol,
                .configure_session_network = lib.lookup(ConfigureSessionNetworkFn, "electrobunConfigureSessionNetwork"),
                .read_session_network = lib.lookup(ReadSessionNetworkFn, "electrobunReadSessionNetwork"),
                .session_get_cookies = lib.lookup(SessionGetCookiesFn, "sessionGetCookies") orelse return error.MissingCoreSymbol,
                .session_set_cookie = lib.lookup(SessionSetCookieFn, "sessionSetCookie") orelse return error.MissingCoreSymbol,
                .session_remove_cookie = lib.lookup(SessionRemoveCookieFn, "sessionRemoveCookie") orelse return error.MissingCoreSymbol,
                .session_clear_cookies = lib.lookup(SessionClearCookiesFn, "sessionClearCookies") orelse return error.MissingCoreSymbol,
                .session_clear_storage_data = lib.lookup(SessionClearStorageDataFn, "sessionClearStorageData") orelse return error.MissingCoreSymbol,
                .release_instance = lib.lookup(ReleaseInstanceFn, "electrobunReleaseInstance"),
                .claim_instance = lib.lookup(ClaimInstanceFn, "electrobunClaimInstance"),
                .set_webview_lifecycle_wake_handler = lib.lookup(SetWebviewLifecycleWakeHandlerFn, "electrobunSetWebviewLifecycleWakeHandler"),
                .install_webview_resources = lib.lookup(InstallWebviewResourcesFn, "electrobunInstallWebviewResources"),
                .read_webview_resource_event = lib.lookup(ReadWebviewPayloadFn, "electrobunReadWebviewResourceEvent"),
                .begin_webview_resource_response = lib.lookup(BeginWebviewResourceFn, "electrobunBeginWebviewResourceResponse"),
                .write_webview_resource = lib.lookup(WriteWebviewResourceFn, "electrobunWriteWebviewResource"),
                .cancel_webview_resource = lib.lookup(CancelWebviewResourceFn, "electrobunCancelWebviewResource"),
                .configure_webview_downloads = lib.lookup(ConfigureWebviewDownloadsFn, "electrobunConfigureWebviewDownloads"),
                .read_webview_download = lib.lookup(ReadWebviewPayloadFn, "electrobunReadWebviewDownload"),
                .control_webview_download = lib.lookup(ControlWebviewDownloadFn, "electrobunControlWebviewDownload"),
                .webview_output_capabilities = lib.lookup(WebviewOutputCapabilitiesFn, "electrobunWebviewOutputCapabilities"),
                .get_webview_output_document = lib.lookup(GetWebviewOutputDocumentFn, "electrobunGetWebviewOutputDocument"),
                .start_webview_output_for_document = lib.lookup(StartWebviewOutputForDocumentFn, "electrobunStartWebviewOutputForDocument"),
                .start_webview_output = lib.lookup(StartWebviewOutputFn, "electrobunStartWebviewOutput"),
                .read_webview_output = lib.lookup(WebviewOutputActionFn, "electrobunReadWebviewOutput"),
                .cancel_webview_output = lib.lookup(WebviewOutputActionFn, "electrobunCancelWebviewOutput"),
                .release_webview_output = lib.lookup(WebviewOutputActionFn, "electrobunReleaseWebviewOutput"),
                .configure_webview_policy = lib.lookup(ConfigureWebviewPolicyFn, "electrobunConfigureWebviewPolicy"),
                .read_webview_request = lib.lookup(ReadWebviewPayloadFn, "electrobunReadWebviewRequest"),
                .reply_webview_request = lib.lookup(ReplyWebviewRequestFn, "electrobunReplyWebviewRequest"),
                .read_webview_lifecycle_event = lib.lookup(ReadWebviewPayloadFn, "electrobunReadWebviewLifecycleEvent"),
                .get_webview_lifecycle_state = lib.lookup(ReadWebviewPayloadFn, "electrobunGetWebviewLifecycleState"),
                .set_launch_wake_handler = lib.lookup(SetLaunchWakeHandlerFn, "electrobunSetLaunchWakeHandler"),
                .read_launch_event = lib.lookup(ReadLaunchEventFn, "electrobunReadLaunchEvent"),
                .set_url_open_handler = lib.lookup(SetURLOpenHandlerFn, "setURLOpenHandler") orelse return error.MissingCoreSymbol,
                .set_app_reopen_handler = lib.lookup(SetAppReopenHandlerFn, "setAppReopenHandler") orelse return error.MissingCoreSymbol,
                .get_login_item = lib.lookup(GetLoginItemFn, "electrobunGetLoginItem"),
                .set_login_item = lib.lookup(SetLoginItemFn, "electrobunSetLoginItem"),
                .relaunch_approved = lib.lookup(RelaunchApprovedFn, "electrobunRelaunchApproved"),
                .set_quit_requested_handler = lib.lookup(SetQuitRequestedHandlerFn, "setQuitRequestedHandler") orelse return error.MissingCoreSymbol,
                .set_exit_on_last_window_closed = lib.lookup(SetExitOnLastWindowClosedFn, "setExitOnLastWindowClosed") orelse return error.MissingCoreSymbol,
                .stop_event_loop = lib.lookup(StopEventLoopFn, "stopEventLoop") orelse return error.MissingCoreSymbol,
                .wait_for_shutdown_complete = lib.lookup(WaitForShutdownCompleteFn, "waitForShutdownComplete") orelse return error.MissingCoreSymbol,
                .force_exit = lib.lookup(ForceExitFn, "forceExit") orelse return error.MissingCoreSymbol,
                .quit_gracefully = lib.lookup(QuitGracefullyFn, "quitGracefully") orelse return error.MissingCoreSymbol,
                .wgpu_create_surface_for_view = lib.lookup(WgpuCreateSurfaceForViewFn, "wgpuCreateSurfaceForView") orelse return error.MissingCoreSymbol,
                .wgpu_create_adapter_device_main_thread = lib.lookup(WgpuCreateAdapterDeviceMainThreadFn, "wgpuCreateAdapterDeviceMainThread") orelse return error.MissingCoreSymbol,
                .wgpu_surface_configure_main_thread = lib.lookup(WgpuSurfaceConfigureMainThreadFn, "wgpuSurfaceConfigureMainThread") orelse return error.MissingCoreSymbol,
                .wgpu_surface_get_current_texture_main_thread = lib.lookup(WgpuSurfaceGetCurrentTextureMainThreadFn, "wgpuSurfaceGetCurrentTextureMainThread") orelse return error.MissingCoreSymbol,
                .wgpu_surface_present_main_thread = lib.lookup(WgpuSurfacePresentMainThreadFn, "wgpuSurfacePresentMainThread") orelse return error.MissingCoreSymbol,
            },
        };

        // Honour the app's `runtime.exitOnLastWindowClosed` setting, which the
        // JS SDK applies at startup too. The core only acts on it when a
        // quit-requested handler is registered, so install one as well.
        core.symbols.set_exit_on_last_window_closed(
            exitOnLastWindowClosedFromBuildConfig(allocator, &bundle_paths),
        );
        quit_requested_stop_event_loop = core.symbols.stop_event_loop;
        quit_requested_user_handler = null;
        core.symbols.set_quit_requested_handler(quitRequestedTrampoline);

        // Identity performs local work even for hosting-only apps. Insights is
        // configured separately and remains off unless explicitly enabled.
        // Neither service configuration changes whether the app can start.
        core.configureCloudServicesFromBundle(&bundle_paths) catch {};
        // Local metadata only: startup never checks, downloads, or applies.
        // Updater failures do not prevent the application's normal startup.
        core.updaterConfigure(.{ .exeDir = bundle_paths.exe_dir, .resourcesDir = bundle_paths.resources_dir }) catch {};

        return core;
    }

    /// Trusted desktop worker only. One synchronous OS-store read. The
    /// caller owns the returned binary bytes and must wipe them with
    /// freeSecret before closing Core. Missing entries return error.NotFound.
    pub fn getSecret(self: *Core, key: []const u8) ![]u8 {
        var scratch: Secret.Buffer = undefined;
        return Secret.read(self.lib.lookup(Secret.Call, "electrobunSecret"), key, &scratch, self.allocator);
    }

    /// Trusted desktop worker only. Borrow a 1–2048 byte binary secret for
    /// this synchronous call. The caller remains responsible for wiping it.
    pub fn setSecret(self: *Core, key: []const u8, value: []const u8) !void {
        _ = try Secret.invoke(self.lib.lookup(Secret.Call, "electrobunSecret"), .set, key, @constCast(value));
    }

    /// Trusted desktop worker only. Delete from this app's OS store.
    pub fn deleteSecret(self: *Core, key: []const u8) !void {
        _ = try Secret.invoke(self.lib.lookup(Secret.Call, "electrobunSecret"), .delete, key, null);
    }

    /// Wipe and free the original, unsliced bytes returned by getSecret.
    pub fn freeSecret(self: *Core, bytes: []u8) void {
        std.crypto.secureZero(u8, bytes);
        self.allocator.free(bytes);
    }

    /// Worker only. Launch a declared helper by name without a shell.
    /// Older libraries report error.Unavailable before any launch occurs.
    pub fn startSidecar(self: *Core, options: SidecarOptions) !Sidecar {
        return Sidecar.start(try Sidecar.Api.load(&self.lib), self.allocator, options);
    }

    pub fn close(self: *Core) void {
        self.closePower();
        if (self.instance_primary) self.releaseInstance() catch {};
        if (self.appearance_registered) self.setSystemAppearanceChangeHandler(null) catch {};
        if (self.display_change_registered) self.setDisplayChangeHandler(null) catch {};
        if (self.webview_lifecycle_registered) self.setWebviewLifecycleWakeHandler(null) catch {};
        if (self.launch_wake_registered) self.setLaunchWakeHandler(null) catch {};
        if (self.notification_handler_registered) _ = self.setNotificationHandler(null);
        self.shutdownConfiguredUpdater();
        self.insightsShutdown();
        // Drop the core's pointer to our trampoline before unloading the
        // library so a late quit request can't jump into freed code.
        self.symbols.set_quit_requested_handler(null);
        quit_requested_stop_event_loop = null;
        quit_requested_user_handler = null;
        self.lib.close();
    }

    fn lastError(self: *Core) []const u8 {
        return std.mem.span(self.symbols.last_error());
    }

    fn dupeZ(self: *Core, value: []const u8) ![:0]u8 {
        return try self.allocator.dupeSentinel(u8, value, 0);
    }

    /// Configure the app-wide socket policy before loading any WebViews.
    pub fn setWebviewHostTransportEnabled(self: *Core, enabled: bool) !void {
        if (!self.symbols.set_webview_host_transport_enabled(enabled)) {
            return errorFromLastError(self.lastError());
        }
    }

    pub fn configureWebviewRuntimeFromExecutableDir(self: *Core, bundle_paths: *const BundlePaths, rpc_port: u32) !void {
        const socket_enabled = try webviewHostTransportEnabledFromBuildConfig(self.allocator, bundle_paths);
        try self.setWebviewHostTransportEnabled(socket_enabled);
        const full_path = try std.fs.path.join(self.allocator, &.{ bundle_paths.resources_dir, "preload-full.js" });
        defer self.allocator.free(full_path);
        const sandboxed_path = try std.fs.path.join(self.allocator, &.{ bundle_paths.resources_dir, "preload-sandboxed.js" });
        defer self.allocator.free(sandboxed_path);

        const full_preload = try readFileZ(self.allocator, full_path);
        defer self.allocator.free(full_preload);
        const sandboxed_preload = try readFileZ(self.allocator, sandboxed_path);
        defer self.allocator.free(sandboxed_preload);

        if (!self.symbols.configure_webview_runtime(rpc_port, full_preload.ptr, sandboxed_preload.ptr)) {
            return errorFromLastError(self.lastError());
        }
    }

    pub fn defaultWindowStyle(self: *Core) u32 {
        return self.symbols.get_window_style(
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
        );
    }

    pub fn createWindow(self: *Core, options: WindowOptions) !u32 {
        const title_z = try self.dupeZ(options.title);
        defer self.allocator.free(title_z);
        const title_bar_style_z = try self.dupeZ(options.title_bar_style);
        defer self.allocator.free(title_bar_style_z);

        const style_mask = self.symbols.get_window_style(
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
        );

        const window_id = self.symbols.create_window(
            options.frame.x,
            options.frame.y,
            options.frame.width,
            options.frame.height,
            style_mask,
            title_bar_style_z.ptr,
            options.transparent,
            title_z.ptr,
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
        );

        if (window_id == 0) {
            return errorFromLastError(self.lastError());
        }

        return window_id;
    }

    pub fn setWindowTitle(self: *Core, window_id: u32, title: []const u8) !void {
        const title_z = try self.dupeZ(title);
        defer self.allocator.free(title_z);
        self.symbols.set_window_title(window_id, title_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn minimizeWindow(self: *Core, window_id: u32) !void {
        self.symbols.minimize_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn restoreWindow(self: *Core, window_id: u32) !void {
        self.symbols.restore_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowMinimized(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_minimized(window_id);
    }

    pub fn maximizeWindow(self: *Core, window_id: u32) !void {
        self.symbols.maximize_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn unmaximizeWindow(self: *Core, window_id: u32) !void {
        self.symbols.unmaximize_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowMaximized(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_maximized(window_id);
    }

    pub fn setWindowFullScreen(self: *Core, window_id: u32, full_screen: bool) !void {
        self.symbols.set_window_full_screen(window_id, full_screen);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowFullScreen(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_full_screen(window_id);
    }

    pub fn setWindowAlwaysOnTop(self: *Core, window_id: u32, always_on_top: bool) !void {
        self.symbols.set_window_always_on_top(window_id, always_on_top);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowAlwaysOnTop(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_always_on_top(window_id);
    }

    pub fn setWindowVisibleOnAllWorkspaces(self: *Core, window_id: u32, visible: bool) !void {
        self.symbols.set_window_visible_on_all_workspaces(window_id, visible);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowVisibleOnAllWorkspaces(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_visible_on_all_workspaces(window_id);
    }

    pub fn showWindow(self: *Core, window_id: u32, activate: bool) !void {
        self.symbols.show_window(window_id, activate);
        try self.ensureLastCallSucceeded();
    }

    pub fn activateWindow(self: *Core, window_id: u32) !void {
        self.symbols.activate_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn hideWindow(self: *Core, window_id: u32) !void {
        self.symbols.hide_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn isWindowVisible(self: *Core, window_id: u32) bool {
        return self.symbols.is_window_visible(window_id);
    }

    pub fn setWindowButtonPosition(self: *Core, window_id: u32, x: f64, y: f64) !void {
        self.symbols.set_window_button_position(window_id, x, y);
        try self.ensureLastCallSucceeded();
    }

    pub fn getWindowButtonPosition(self: *Core, window_id: u32) !Point {
        var x: f64 = 0;
        var y: f64 = 0;
        self.symbols.get_window_button_position(window_id, &x, &y);
        try self.ensureLastCallSucceeded();
        return .{ .x = x, .y = y };
    }

    pub fn centerWindow(self: *Core, window_id: u32) !void {
        self.symbols.center_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWindowPosition(self: *Core, window_id: u32, x: f64, y: f64) !void {
        self.symbols.set_window_position(window_id, x, y);
        try self.ensureLastCallSucceeded();
    }

    /// Set content bounds in logical units. A zero clears that constraint.
    pub fn setWindowContentLimits(self: *Core, id: u32, min_w: f64, min_h: f64, max_w: f64, max_h: f64) !void {
        const set = self.symbols.set_window_content_limits orelse return error.Unavailable;
        try checkCoreStatus(set(id, min_w, min_h, max_w, max_h));
    }

    pub fn setWindowResizable(self: *Core, id: u32, enabled: bool) !void {
        const set = self.symbols.set_window_resizable orelse return error.Unavailable;
        try checkCoreStatus(set(id, enabled));
    }

    /// Detach with parent = 0 and modal = false.
    pub fn setWindowParent(self: *Core, child: u32, parent: u32, modal: bool) !void {
        const set = self.symbols.set_window_parent orelse return error.Unavailable;
        try checkCoreStatus(set(child, parent, modal));
    }

    pub fn setWindowSize(self: *Core, window_id: u32, width: f64, height: f64) !void {
        self.symbols.set_window_size(window_id, width, height);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWindowFrame(self: *Core, window_id: u32, frame: Rect) !void {
        self.symbols.set_window_frame(
            window_id,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
        );
        try self.ensureLastCallSucceeded();
    }

    /// Caller frees the snapshot with Core.allocator. IDs are borrowed and may
    /// become invalid as soon as the corresponding window closes.
    pub fn listWindowIds(self: *Core) ![]u32 {
        const list = self.symbols.list_window_ids orelse return error.MissingCoreSymbol;
        var ids: []u32 = &.{};
        errdefer self.allocator.free(ids);
        // Bound retries if the live window set keeps growing between calls.
        for (0..4) |_| {
            var count: u32 = 0;
            switch (list(if (ids.len == 0) null else ids.ptr, @intCast(ids.len), &count)) {
                0 => {
                    if (count > ids.len) return error.ElectrobunCoreFailure;
                    if (count == ids.len) return ids;
                    return try self.allocator.realloc(ids, count);
                },
                7 => {
                    if (count <= ids.len) return error.ElectrobunCoreFailure;
                    ids = try self.allocator.realloc(ids, count);
                },
                else => return error.ElectrobunCoreFailure,
            }
        }
        return error.WindowListChanged;
    }

    /// Window-local bounds in logical pixels, excluding window decorations.
    pub fn getWindowContentBounds(self: *Core, window_id: u32) !Rect {
        const size = self.symbols.get_window_content_size orelse return error.MissingCoreSymbol;
        var rect: Rect = .{ .width = 0, .height = 0 };
        size(window_id, &rect.width, &rect.height);
        if (!(rect.width > 0 and rect.height > 0)) return error.ContentBoundsUnavailable;
        return rect;
    }

    pub fn getWindowFrame(self: *Core, window_id: u32) !Rect {
        var x: f64 = 0;
        var y: f64 = 0;
        var width: f64 = 0;
        var height: f64 = 0;

        self.symbols.get_window_frame(window_id, &x, &y, &width, &height);
        try self.ensureLastCallSucceeded();

        return .{
            .x = x,
            .y = y,
            .width = width,
            .height = height,
        };
    }

    pub fn closeWindow(self: *Core, window_id: u32) !void {
        self.symbols.close_window(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn requestWindowClose(self: *Core, window_id: u32) !void {
        self.symbols.request_window_close(window_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn createWebview(self: *Core, options: WebviewOptions) !u32 {
        const renderer_z = try self.dupeZ(@tagName(options.renderer));
        defer self.allocator.free(renderer_z);
        const url_z = try self.dupeZ(options.url);
        defer self.allocator.free(url_z);
        const partition_z = try self.dupeZ(options.partition);
        defer self.allocator.free(partition_z);
        var generated: [128]u8 = undefined;
        const secret_key_z = if (options.secret_key.len == 0)
            try generateWebviewSecretKey(&generated)
        else
            try self.dupeZ(options.secret_key);
        defer if (options.secret_key.len == 0) {
            std.crypto.secureZero(u8, &generated);
        } else {
            std.crypto.secureZero(u8, secret_key_z);
            self.allocator.free(secret_key_z);
        };
        const preload_z = try self.dupeZ(options.preload);
        defer self.allocator.free(preload_z);
        const views_root_z = try self.dupeZ(options.views_root);
        defer self.allocator.free(views_root_z);

        self.symbols.set_next_webview_allowed_protocols(
            options.allowed_protocols.views,
            options.allowed_protocols.app_data,
        );

        const webview_id = self.symbols.create_webview(
            options.window_id,
            options.host_webview_id,
            renderer_z.ptr,
            url_z.ptr,
            options.frame.x,
            options.frame.y,
            options.frame.width,
            options.frame.height,
            options.auto_resize,
            partition_z.ptr,
            options.callbacks.decide_navigation,
            options.callbacks.event,
            options.callbacks.event_bridge,
            options.callbacks.host_bridge orelse options.callbacks.bun_bridge,
            options.callbacks.internal_bridge,
            secret_key_z.ptr,
            preload_z.ptr,
            views_root_z.ptr,
            options.sandbox,
            options.start_transparent,
            options.start_passthrough,
            options.spell_check,
        );

        if (webview_id == 0) {
            return errorFromLastError(self.lastError());
        }

        return webview_id;
    }

    /// Opt into deferred downloads before navigating. Keep the callback alive
    /// until view removal. It may run on another thread and should only schedule
    /// a drain. If this fails, do not navigate assuming downloads are guarded.
    pub fn configureWebviewDownloads(self: *Core, webview_id: u32, wake: WebviewDownloadWakeHandler) !void {
        const configure = self.symbols.configure_webview_downloads orelse return error.Unavailable;
        if (self.symbols.read_webview_download == null or self.symbols.control_webview_download == null) return error.Unavailable;
        try checkCoreStatus(configure(webview_id, wake));
    }

    /// One reader per view. Drain to error.WouldBlock after each wake.
    /// Intermediate progress may coalesce. Call deinit() on each owned result.
    pub fn readWebviewDownload(self: *Core, webview_id: u32) !std.json.Parsed(WebviewDownload) {
        const read = self.symbols.read_webview_download orelse return error.Unavailable;
        const parsed = try self.readWebviewPayload(WebviewDownload, read, webview_id);
        errdefer parsed.deinit();
        const event = parsed.value;
        if (event.downloadId == 0 or event.receivedBytes < 0 or event.totalBytes < -1) return error.ElectrobunCoreFailure;
        switch (event.phase) {
            .requested => if (event.destinationPath.len != 0) return error.ElectrobunCoreFailure,
            .started, .completed => if (!validAbsolutePath(event.destinationPath)) return error.ElectrobunCoreFailure,
            else => {},
        }
        return parsed;
    }

    /// Accept a request with an absolute, unused host destination, or pass
    /// null for cancel, pause and resume. Only request advertised transitions.
    pub fn controlWebviewDownload(self: *Core, webview_id: u32, download_id: u32, action: WebviewDownloadAction, destination: ?[]const u8) !void {
        const control = self.symbols.control_webview_download orelse return error.Unavailable;
        if (download_id == 0 or (action == .accept) != (destination != null)) return error.InvalidArgument;
        const path = if (destination) |value| blk: {
            if (value.len > WebviewDownload.max_path_bytes or !validAbsolutePath(value)) return error.InvalidArgument;
            break :blk try self.dupeZ(value);
        } else null;
        defer if (path) |bytes| self.allocator.free(bytes);
        try checkCoreStatus(control(webview_id, download_id, @backingInt(action), if (path) |bytes| bytes.ptr else null));
    }

    /// Renderer-specific capabilities. A print operation opens the system
    /// dialog. A snapshot captures the WebView viewport only.
    pub fn webviewOutputCapabilities(self: *Core, webview_id: u32) !WebviewOutputCapabilities {
        const query = self.symbols.webview_output_capabilities orelse return error.Unavailable;
        var flags: u32 = 0;
        try checkCoreStatus(query(webview_id, &flags));
        return .{
            .print = flags & 1 != 0,
            .pdf = flags & 2 != 0,
            .snapshot = flags & 4 != 0,
            .print_settings = flags & 8 != 0,
            .pdf_settings = flags & 16 != 0,
            .print_dialog_only = flags & 32 != 0,
        };
    }

    /// Trusted host only. Start one operation per view. Keep wake alive
    /// through release. It can run inline or on another thread and should
    /// only schedule a read. Read immediately after starting and on wakes.
    pub fn startWebviewOutput(self: *Core, webview_id: u32, options: WebviewOutputOptions, wake: ?WebviewOutputWakeHandler) !u64 {
        if (self.symbols.start_webview_output == null or !self.canFinishWebviewOutput()) return error.Unavailable;
        return self.beginWebviewOutput(webview_id, null, options, wake);
    }

    fn canFinishWebviewOutput(self: *Core) bool {
        return self.symbols.read_webview_output != null and self.symbols.cancel_webview_output != null and self.symbols.release_webview_output != null;
    }

    fn canGuardWebviewOutput(self: *Core) bool {
        return self.symbols.get_webview_output_document != null and self.symbols.start_webview_output_for_document != null and self.canFinishWebviewOutput();
    }

    /// Capture the renderer's opaque document identity before prompting for
    /// a destination. Navigation invalidates it. No release is required.
    pub fn getWebviewOutputDocument(self: *Core, webview_id: u32) !u64 {
        if (!self.canGuardWebviewOutput()) return error.Unavailable;
        var document: u64 = 0;
        try checkCoreStatus(self.symbols.get_webview_output_document.?(webview_id, &document));
        if (document == 0) return error.ElectrobunCoreFailure;
        return document;
    }

    /// Same operation lifetime as startWebviewOutput. A stale document returns
    /// error.Cancelled before dispatch. Never retry without the document.
    pub fn startWebviewOutputForDocument(self: *Core, webview_id: u32, document: u64, options: WebviewOutputOptions, wake: ?WebviewOutputWakeHandler) !u64 {
        if (document == 0) return error.InvalidArgument;
        if (!self.canGuardWebviewOutput()) return error.Unavailable;
        return self.beginWebviewOutput(webview_id, document, options, wake);
    }

    fn beginWebviewOutput(self: *Core, webview_id: u32, document: ?u64, options: WebviewOutputOptions, wake: ?WebviewOutputWakeHandler) !u64 {
        const path = options.path orelse "";
        switch (options.kind) {
            .print => if (path.len != 0) return error.InvalidArgument,
            .pdf, .snapshot => {
                const ext: []const u8 = if (options.kind == .pdf) ".pdf" else ".png";
                if (!validAbsolutePath(path) or !std.ascii.endsWithIgnoreCase(path, ext)) return error.InvalidArgument;
            },
        }
        var buffer: [513]u8 = undefined;
        const json: ?[*:0]const u8 = if (options.settings) |settings| blk: {
            if (options.kind == .snapshot or !settings.valid()) return error.InvalidArgument;
            var writer = std.Io.Writer.fixed(buffer[0..512]);
            std.json.Stringify.value(settings, .{}, &writer) catch return error.InvalidArgument;
            buffer[writer.end] = 0;
            break :blk buffer[0..writer.end :0].ptr;
        } else null;
        const destination = if (path.len != 0) try self.dupeZ(path) else null;
        defer if (destination) |value| self.allocator.free(value);
        var token: u64 = 0;
        const ptr = if (destination) |value| value.ptr else null;
        const kind = @backingInt(options.kind);
        try checkCoreStatus(if (document) |ticket|
            self.symbols.start_webview_output_for_document.?(webview_id, ticket, kind, ptr, json, wake, &token)
        else
            self.symbols.start_webview_output.?(webview_id, kind, ptr, json, wake, &token));
        if (token == 0) return error.ElectrobunCoreFailure;
        return token;
    }

    /// Non-consuming. error.WouldBlock means pending. View removal invalidates
    /// the token and may not wake the consumer.
    pub fn readWebviewOutput(self: *Core, webview_id: u32, token: u64) !void {
        const read = self.symbols.read_webview_output orelse return error.Unavailable;
        try checkCoreStatus(read(webview_id, token));
    }

    /// Best effort. A completed export or submitted print cannot be recalled.
    pub fn cancelWebviewOutput(self: *Core, webview_id: u32, token: u64) !void {
        const cancel = self.symbols.cancel_webview_output orelse return error.Unavailable;
        try checkCoreStatus(cancel(webview_id, token));
    }

    /// Release after any terminal result, including cancellation.
    pub fn releaseWebviewOutput(self: *Core, webview_id: u32, token: u64) !void {
        const release = self.symbols.release_webview_output orelse return error.Unavailable;
        try checkCoreStatus(release(webview_id, token));
    }

    fn createEmptySandbox(self: *Core, options: anytype, views: bool) !u32 {
        if (!validText(options.url) or !validText(options.partition) or !validText(options.views_root)) return error.InvalidArgument;
        return self.createWebview(.{
            .window_id = options.window_id,
            .renderer = options.renderer,
            .url = "",
            .sandbox = true,
            .allowed_protocols = .{ .views = views },
            .frame = options.frame,
            .auto_resize = options.auto_resize,
            .partition = options.partition,
            .views_root = options.views_root,
            .start_transparent = options.start_transparent,
            .start_passthrough = options.start_passthrough,
            .spell_check = options.spell_check,
        });
    }

    /// Install the reserved /__electrobun_resource/ route before loading the
    /// bundled page. Unsupported engines fail closed. Keep wake alive through
    /// view removal and only schedule a drain from the producer thread.
    pub fn createResourceWebview(self: *Core, options: ResourceWebviewOptions) !u32 {
        const install = self.symbols.install_webview_resources orelse return error.Unavailable;
        if (self.symbols.read_webview_resource_event == null or self.symbols.begin_webview_resource_response == null or
            self.symbols.write_webview_resource == null or self.symbols.cancel_webview_resource == null) return error.Unavailable;
        const origin = options.origin;
        if (origin.len <= 8 or origin.len > 261 or !std.mem.startsWith(u8, origin, "views://") or !validText(origin) or
            !std.mem.startsWith(u8, options.url, origin) or options.url.len <= origin.len or options.url[origin.len] != '/' or
            try reservedResourceRoute(self.allocator, options.url[origin.len..])) return error.InvalidArgument;
        const origin_z = try self.dupeZ(origin);
        defer self.allocator.free(origin_z);
        const id = try self.createEmptySandbox(options, true);
        errdefer self.symbols.webview_remove(id);
        try checkCoreStatus(install(id, origin_z.ptr, options.wake));
        try self.loadURLInWebview(id, options.url);
        return id;
    }

    /// Drain until error.WouldBlock. Call deinit() on each owned event.
    pub fn readWebviewResourceEvent(self: *Core, webview_id: u32) !std.json.Parsed(WebviewResourceEvent) {
        const read = self.symbols.read_webview_resource_event orelse return error.Unavailable;
        const parsed = try self.readWebviewPayload(WebviewResourceEvent, read, webview_id);
        errdefer parsed.deinit();
        const event = parsed.value;
        if (event.requestId == 0 or event.requestId > WebviewResourceEvent.max_id or
            event.path.len > 4096 or event.range.len > 64 or !validText(event.path) or !validText(event.range) or
            (event.kind == .request and event.path.len == 0)) return error.ElectrobunCoreFailure;
        return parsed;
    }

    /// Supply the complete representation size. Send exactly the range
    /// returned by Core. A zero length completes the response immediately.
    pub fn beginWebviewResourceResponse(self: *Core, webview_id: u32, request_id: u64, status: u32, mime: []const u8, total: u64) !WebviewResourceRange {
        const begin = self.symbols.begin_webview_resource_response orelse return error.Unavailable;
        if (request_id == 0 or request_id > WebviewResourceEvent.max_id or total > WebviewResourceEvent.max_id or
            (status != 200 and (status < 400 or status > 599 or status == 416)) or
            mime.len == 0 or mime.len > 127 or !validText(mime)) return error.InvalidArgument;
        var buffer: [128]u8 = undefined;
        @memcpy(buffer[0..mime.len], mime);
        buffer[mime.len] = 0;
        var offset: u64 = 0;
        var length: u64 = 0;
        try checkCoreStatus(begin(webview_id, request_id, status, buffer[0..mime.len :0].ptr, total, &offset, &length));
        if (offset > total or length > total - offset) return error.ElectrobunCoreFailure;
        return .{ .offset = offset, .length = length };
    }

    /// Each write consumes the entire chunk or none of it. On error.WouldBlock
    /// retry the same bytes after writable. Cancel if the producer fails.
    pub fn writeWebviewResource(self: *Core, webview_id: u32, request_id: u64, bytes: []const u8) !void {
        const write = self.symbols.write_webview_resource orelse return error.Unavailable;
        if (bytes.len == 0 or bytes.len > 65536) return error.InvalidArgument;
        try checkCoreStatus(write(webview_id, request_id, bytes.ptr, @intCast(bytes.len)));
    }

    pub fn cancelWebviewResource(self: *Core, webview_id: u32, request_id: u64) !void {
        const cancel = self.symbols.cancel_webview_resource orelse return error.Unavailable;
        try checkCoreStatus(cancel(webview_id, request_id));
    }

    /// Create an empty sandbox, install the native policy, then navigate.
    /// A missing capability fails closed. Never retry as a privileged view.
    /// The wake must only schedule a drain and remain live until removeWebview.
    /// On renderer loss, discard pending requests and recreate the view.
    pub fn createPolicyWebview(self: *Core, options: PolicyWebviewOptions) !u32 {
        const configure = self.symbols.configure_webview_policy orelse return error.Unavailable;
        const policy = options.policy;
        if (policy.methods.len != 0) {
            if (options.wake == null) return error.InvalidArgument;
            if (self.symbols.read_webview_request == null or self.symbols.reply_webview_request == null) return error.Unavailable;
        } else if (policy.grants.len == 0) return error.InvalidArgument;
        if (policy.methods.len > 64 or policy.grants.len > 3 or policy.origin.len == 0 or
            policy.origin.len > 280 or !validText(policy.origin)) return error.InvalidArgument;
        for (policy.methods) |method| {
            if (method.len == 0 or method.len > 64 or !validText(method)) return error.InvalidArgument;
        }
        // Core validates canonical origins, method names and uniqueness before
        // installing anything. Serialize into a bounded NUL-terminated buffer.
        var data: [8193]u8 = undefined;
        var writer = std.Io.Writer.fixed(data[0..8192]);
        std.json.Stringify.value(policy, .{}, &writer) catch return error.InvalidArgument;
        data[writer.end] = 0;
        const id = try self.createEmptySandbox(options, std.mem.startsWith(u8, policy.origin, "views://"));
        errdefer self.symbols.webview_remove(id);
        try checkCoreStatus(configure(id, data[0..writer.end :0].ptr, options.wake));
        if (options.url.len != 0) try self.loadURLInWebview(id, options.url);
        return id;
    }

    /// Drain on the owning thread until error.WouldBlock. The parsed result
    /// owns its strings and params. Call deinit() after processing it.
    pub fn readWebviewRequest(self: *Core, webview_id: u32) !std.json.Parsed(WebviewRequest) {
        const read = self.symbols.read_webview_request orelse return error.Unavailable;
        const parsed = try self.readWebviewPayload(WebviewRequest, read, webview_id);
        errdefer parsed.deinit();
        const req = parsed.value;
        if (req.requestId == 0 or req.requestId > WebviewRequest.max_id or
            req.documentEpoch == 0 or req.documentEpoch > WebviewRequest.max_id or
            req.origin.len == 0 or req.method.len == 0 or req.method.len > 64) return error.ElectrobunCoreFailure;
        return parsed;
    }

    /// Reply once with a JSON value. Navigation invalidates the receipt.
    pub fn replyWebviewRequest(self: *Core, webview_id: u32, request_id: u64, success: bool, result_json: []const u8) !void {
        const reply = self.symbols.reply_webview_request orelse return error.Unavailable;
        if (request_id == 0 or request_id > WebviewRequest.max_id or result_json.len == 0 or
            result_json.len > 32768 or !validText(result_json)) return error.InvalidArgument;
        const result = try self.dupeZ(result_json);
        defer self.allocator.free(result);
        try checkCoreStatus(reply(webview_id, request_id, success, result.ptr));
    }

    /// Pass zero for an independent page or a live host in the destination
    /// window for a child view. The caller owns any host-side routing maps.
    pub fn moveWebviewToWindow(self: *Core, id: u32, window_id: u32, host_webview_id: u32) !void {
        const move = self.symbols.move_view orelse return error.Unavailable;
        try checkCoreStatus(move(false, id, window_id, host_webview_id));
    }

    pub fn moveWGPUViewToWindow(self: *Core, id: u32, window_id: u32) !void {
        const move = self.symbols.move_view orelse return error.Unavailable;
        try checkCoreStatus(move(true, id, window_id, 0));
    }

    pub fn resizeWebview(self: *Core, webview_id: u32, frame: Rect, masks_json: []const u8) !void {
        const masks_json_z = try self.dupeZ(masks_json);
        defer self.allocator.free(masks_json_z);

        self.symbols.resize_webview(
            webview_id,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
            masks_json_z.ptr,
        );
        try self.ensureLastCallSucceeded();
    }

    pub fn loadURLInWebview(self: *Core, webview_id: u32, url: []const u8) !void {
        const url_z = try self.dupeZ(url);
        defer self.allocator.free(url_z);
        self.symbols.load_url_in_webview(webview_id, url_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn loadHTMLInWebview(self: *Core, webview_id: u32, html: []const u8) !void {
        const html_z = try self.dupeZ(html);
        defer self.allocator.free(html_z);
        self.symbols.load_html_in_webview(webview_id, html_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn updatePreloadScriptToWebview(self: *Core, webview_id: u32, script_identifier: []const u8, script: []const u8, all_frames: bool) !void {
        const script_identifier_z = try self.dupeZ(script_identifier);
        defer self.allocator.free(script_identifier_z);
        const script_z = try self.dupeZ(script);
        defer self.allocator.free(script_z);

        self.symbols.update_preload_script_to_webview(
            webview_id,
            script_identifier_z.ptr,
            script_z.ptr,
            all_frames,
        );
        try self.ensureLastCallSucceeded();
    }

    pub fn canWebviewGoBack(self: *Core, webview_id: u32) bool {
        return self.symbols.webview_can_go_back(webview_id);
    }

    pub fn canWebviewGoForward(self: *Core, webview_id: u32) bool {
        return self.symbols.webview_can_go_forward(webview_id);
    }

    pub fn webviewFocus(self: *Core, webview_id: u32) !void {
        const focus = self.lib.lookup(WebviewGoBackFn, "webviewFocus") orelse return error.MissingCoreSymbol;
        focus(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn webviewGoBack(self: *Core, webview_id: u32) !void {
        self.symbols.webview_go_back(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn webviewGoForward(self: *Core, webview_id: u32) !void {
        self.symbols.webview_go_forward(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn reloadWebview(self: *Core, webview_id: u32) !void {
        self.symbols.webview_reload(webview_id);
        try self.ensureLastCallSucceeded();
    }

    /// Opt in once before creating views. Serialize changes on the owning Core.
    /// A wake runs on the producer thread. Only schedule a drain there and
    /// also drain after view creation. Pass null to unsubscribe. Older cores
    /// return error.Unavailable without falling back to page events.
    pub fn setWebviewLifecycleWakeHandler(self: *Core, handler: ?WebviewLifecycleWakeHandler) !void {
        const set = self.symbols.set_webview_lifecycle_wake_handler orelse return error.Unavailable;
        if (handler != null and self.symbols.read_webview_lifecycle_event == null) return error.Unavailable;
        const previous = self.webview_lifecycle_registered;
        self.webview_lifecycle_registered = handler != null;
        errdefer self.webview_lifecycle_registered = previous;
        try checkCoreStatus(set(handler));
    }

    /// Use one reader per view, draining until error.WouldBlock or
    /// error.InvalidHandle after destruction. Each result owns its strings.
    /// Call deinit() on the parsed result when done.
    pub fn readWebviewLifecycleEvent(self: *Core, webview_id: u32) !std.json.Parsed(WebviewLifecycleEvent) {
        const read = self.symbols.read_webview_lifecycle_event orelse return error.Unavailable;
        return self.readWebviewPayload(WebviewLifecycleEvent, read, webview_id);
    }

    /// Query after draining or a sequence gap without consuming any events.
    /// Returns error.Unavailable without a lifecycle subscription or on older
    /// cores, error.WouldBlock before tracking, and error.InvalidHandle after
    /// removal. Call deinit() on the result to release its owned URL.
    pub fn getWebviewLifecycleState(self: *Core, webview_id: u32) !std.json.Parsed(WebviewLifecycleState) {
        const get = self.symbols.get_webview_lifecycle_state orelse return error.Unavailable;
        const parsed = try self.readWebviewPayload(WebviewLifecycleState, get, webview_id);
        errdefer parsed.deinit();
        const state = parsed.value;
        if (state.sequence == 0 or state.loading != (state.navigationId != 0) or
            (state.rendererGone and state.loading)) return error.ElectrobunCoreFailure;
        return parsed;
    }

    fn readWebviewPayload(self: *Core, comptime Payload: type, read: ReadWebviewPayloadFn, webview_id: u32) !std.json.Parsed(Payload) {
        var small: [2048]u8 = undefined;
        var buffer: []u8 = &small;
        defer if (buffer.len > small.len) self.allocator.free(buffer);
        var len: u32 = 0;
        var status = read(webview_id, buffer.ptr, @intCast(buffer.len), &len);
        if (status == 7) {
            if (len <= small.len or len > Payload.max_bytes) return error.ElectrobunCoreFailure;
            // A snapshot or queue head can change between reads. Cover the
            // largest payload in one retry, with no allocation on empty reads.
            buffer = try self.allocator.alloc(u8, Payload.max_bytes);
            len = 0;
            status = read(webview_id, buffer.ptr, @intCast(buffer.len), &len);
            if (status == 7) return error.ElectrobunCoreFailure;
        }
        try checkCoreStatus(status);
        if (len == 0 or len > buffer.len) return error.ElectrobunCoreFailure;
        const parsed = try std.json.parseFromSlice(Payload, self.allocator, buffer[0..len], .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        errdefer parsed.deinit();
        if (@hasField(Payload, "webviewId") and parsed.value.webviewId != webview_id) return error.ElectrobunCoreFailure;
        return parsed;
    }

    pub fn removeWebview(self: *Core, webview_id: u32) !void {
        self.symbols.webview_remove(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewHTMLContent(self: *Core, webview_id: u32, html: []const u8) !void {
        const html_z = try self.dupeZ(html);
        defer self.allocator.free(html_z);
        self.symbols.set_webview_html_content(webview_id, html_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewTransparent(self: *Core, webview_id: u32, transparent: bool) !void {
        self.symbols.webview_set_transparent(webview_id, transparent);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewPassthrough(self: *Core, webview_id: u32, passthrough: bool) !void {
        self.symbols.webview_set_passthrough(webview_id, passthrough);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewHidden(self: *Core, webview_id: u32, hidden: bool) !void {
        self.symbols.webview_set_hidden(webview_id, hidden);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewSpellCheck(self: *Core, webview_id: u32, enabled: bool) !bool {
        const supported = self.symbols.webview_set_spell_check(webview_id, enabled);
        try self.ensureLastCallSucceeded();
        return supported;
    }

    pub fn setWebviewNavigationRules(self: *Core, webview_id: u32, rules_json: []const u8) !void {
        const rules_json_z = try self.dupeZ(rules_json);
        defer self.allocator.free(rules_json_z);
        self.symbols.set_webview_navigation_rules(webview_id, rules_json_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn webviewFindInPage(self: *Core, webview_id: u32, search_text: []const u8, forward: bool, match_case: bool) !void {
        const search_text_z = try self.dupeZ(search_text);
        defer self.allocator.free(search_text_z);
        self.symbols.webview_find_in_page(webview_id, search_text_z.ptr, forward, match_case);
        try self.ensureLastCallSucceeded();
    }

    pub fn webviewStopFind(self: *Core, webview_id: u32) !void {
        self.symbols.webview_stop_find(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn openWebviewDevTools(self: *Core, webview_id: u32) !void {
        self.symbols.webview_open_devtools(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn closeWebviewDevTools(self: *Core, webview_id: u32) !void {
        self.symbols.webview_close_devtools(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn toggleWebviewDevTools(self: *Core, webview_id: u32) !void {
        self.symbols.webview_toggle_devtools(webview_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWebviewPageZoom(self: *Core, webview_id: u32, zoom_level: f64) !void {
        self.symbols.webview_set_page_zoom(webview_id, zoom_level);
        try self.ensureLastCallSucceeded();
    }

    pub fn getWebviewPageZoom(self: *Core, webview_id: u32) f64 {
        return self.symbols.webview_get_page_zoom(webview_id);
    }

    pub fn createWGPUView(self: *Core, options: WGPUViewOptions) !u32 {
        const wgpu_view_id = self.symbols.create_wgpu_view(
            options.window_id,
            options.frame.x,
            options.frame.y,
            options.frame.width,
            options.frame.height,
            options.auto_resize,
            options.start_transparent,
            options.start_passthrough,
        );

        if (wgpu_view_id == 0) {
            return errorFromLastError(self.lastError());
        }

        return wgpu_view_id;
    }

    pub fn setWGPUViewFrame(self: *Core, wgpu_view_id: u32, frame: Rect) !void {
        self.symbols.set_wgpu_view_frame(
            wgpu_view_id,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
        );
        try self.ensureLastCallSucceeded();
    }

    pub fn resizeWGPUView(self: *Core, wgpu_view_id: u32, frame: Rect, masks_json: []const u8) !void {
        const masks_json_z = try self.dupeZ(masks_json);
        defer self.allocator.free(masks_json_z);

        self.symbols.resize_wgpu_view(
            wgpu_view_id,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
            masks_json_z.ptr,
        );
        try self.ensureLastCallSucceeded();
    }

    pub fn setWGPUViewTransparent(self: *Core, wgpu_view_id: u32, transparent: bool) !void {
        self.symbols.set_wgpu_view_transparent(wgpu_view_id, transparent);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWGPUViewPassthrough(self: *Core, wgpu_view_id: u32, passthrough: bool) !void {
        self.symbols.set_wgpu_view_passthrough(wgpu_view_id, passthrough);
        try self.ensureLastCallSucceeded();
    }

    pub fn setWGPUViewHidden(self: *Core, wgpu_view_id: u32, hidden: bool) !void {
        self.symbols.set_wgpu_view_hidden(wgpu_view_id, hidden);
        try self.ensureLastCallSucceeded();
    }

    pub fn removeWGPUView(self: *Core, wgpu_view_id: u32) !void {
        self.symbols.remove_wgpu_view(wgpu_view_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn getWGPUViewPointer(self: *Core, wgpu_view_id: u32) !?*anyopaque {
        const handle = self.symbols.get_wgpu_view_pointer(wgpu_view_id);
        try self.ensureLastCallSucceeded();
        return handle;
    }

    pub fn getWGPUViewNativeHandle(self: *Core, wgpu_view_id: u32) !?*anyopaque {
        const handle = self.symbols.get_wgpu_view_native_handle(wgpu_view_id);
        try self.ensureLastCallSucceeded();
        return handle;
    }

    pub fn runWGPUViewTest(self: *Core, wgpu_view_id: u32) !void {
        self.symbols.run_wgpu_view_test(wgpu_view_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn toggleWGPUViewTestShader(self: *Core, wgpu_view_id: u32) !void {
        self.symbols.toggle_wgpu_view_test_shader(wgpu_view_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn evaluateJavaScriptWithNoCompletion(self: *Core, webview_id: u32, js: []const u8) !void {
        const js_z = try self.dupeZ(js);
        defer self.allocator.free(js_z);

        self.symbols.evaluate_javascript_with_no_completion(webview_id, js_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn sendHostMessageToWebview(self: *Core, webview_id: u32, message: anytype) !void {
        const message_json = try std.json.Stringify.valueAlloc(self.allocator, message, .{});
        defer self.allocator.free(message_json);
        const message_json_z = try self.dupeZ(message_json);
        defer self.allocator.free(message_json_z);

        if (self.symbols.send_host_message_to_webview_via_transport(webview_id, message_json_z.ptr)) {
            return;
        }

        const js = try std.fmt.allocPrint(
            self.allocator,
            "window.__electrobun.receiveMessageFromHost({s});",
            .{message_json},
        );
        defer self.allocator.free(js);

        try self.evaluateJavaScriptWithNoCompletion(webview_id, js);
    }

    pub fn sendMessageToWebview(self: *Core, webview_id: u32, message: anytype) !void {
        try self.sendHostMessageToWebview(webview_id, message);
    }

    pub fn popNextQueuedHostMessage(self: *Core, out_webview_id: *u32) ?[*:0]u8 {
        return self.symbols.pop_next_queued_host_message(out_webview_id);
    }

    pub fn freeCoreString(self: *Core, value: ?[*:0]u8) void {
        self.symbols.free_core_string(value);
    }

    fn configureCloudServicesFromBundle(self: *Core, bundle_paths: *const BundlePaths) !void {
        if (self.symbols.installation_configure == null and self.symbols.insights_configure == null) return;
        const build_path = try std.fs.path.join(self.allocator, &.{ bundle_paths.resources_dir, "build.json" });
        defer self.allocator.free(build_path);
        const build_json = try readFileAlloc(self.allocator, build_path);
        defer self.allocator.free(build_json);
        const version_path = try std.fs.path.join(self.allocator, &.{ bundle_paths.resources_dir, "version.json" });
        defer self.allocator.free(version_path);
        const version_json = try readFileAlloc(self.allocator, version_path);
        defer self.allocator.free(version_json);
        const identity = try parseBundleIdentity(self.allocator, version_json);
        defer identity.deinit();
        const user_data = try resolveUserDataOwned(self.allocator, identity.value);
        defer self.allocator.free(user_data);
        const storage_path = try std.fs.path.join(self.allocator, &.{ user_data, "insights" });
        defer self.allocator.free(storage_path);
        if (try installationConfigurationJson(self.allocator, build_json, version_json, storage_path)) |configuration| {
            defer self.allocator.free(configuration);
            if (self.symbols.installation_configure != null and !try self.installationConfigureJson(configuration)) return error.InvalidInstallationConfiguration;
        }
        const configuration = (try insightsConfigurationJson(self.allocator, build_json, version_json, storage_path)) orelse return;
        defer self.allocator.free(configuration);
        _ = try self.insightsConfigureJson(configuration);
    }

    /// Loads the core-owned local installation identity without starting Insights.
    /// Bundled apps configure this automatically, including apps without hosting
    /// or Insights. appId is only a migration hint for a prior Insights identity.
    pub fn installationConfigure(self: *Core, config: InstallationConfig) !bool {
        if (self.symbols.installation_configure == null) return false;
        const json = try std.json.Stringify.valueAlloc(self.allocator, config, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(json);
        return self.installationConfigureJson(json);
    }

    pub fn installationConfigureJson(self: *Core, config_json: []const u8) !bool {
        const configure = self.symbols.installation_configure orelse return false;
        if (std.mem.indexOfScalar(u8, config_json, 0) != null) return false;
        const json_z = try self.dupeZ(config_json);
        defer self.allocator.free(json_z);
        return configure(json_z.ptr);
    }

    /// Returns the shared app-install ID without enabling analytics collection.
    /// The caller owns the copy and frees it with this core's allocator.
    /// Null means this core lacks identity support or no identity was configured.
    pub fn getInstallationId(self: *Core) !?[]u8 {
        const get_id = self.symbols.get_installation_id orelse return null;
        const id = get_id() orelse return null;
        defer self.freeCoreString(id);
        return try self.allocator.dupe(u8, std.mem.span(id));
    }

    /// Starts the native Insights worker; performs no network request here.
    /// Returns false when this core does not support Insights or rejects config.
    pub fn insightsConfigure(self: *Core, config: InsightsConfig) !bool {
        if (self.symbols.insights_configure == null) return false;
        const json = try std.json.Stringify.valueAlloc(self.allocator, config, .{});
        defer self.allocator.free(json);
        return self.insightsConfigureJson(json);
    }

    pub fn insightsConfigureJson(self: *Core, config_json: []const u8) !bool {
        const configure = self.symbols.insights_configure orelse return false;
        if (std.mem.indexOfScalar(u8, config_json, 0) != null) return false;
        const json_z = try self.dupeZ(config_json);
        defer self.allocator.free(json_z);
        return configure(json_z.ptr);
    }

    /// Adds a custom event to the bounded native queue. Use .{} for no properties.
    /// A true result means queued locally, not delivered to the server.
    pub fn insightsTrack(self: *Core, name: []const u8, properties: anytype) !bool {
        if (self.symbols.insights_track == null) return false;
        const json = try std.json.Stringify.valueAlloc(self.allocator, properties, .{});
        defer self.allocator.free(json);
        return self.insightsTrackJson(name, json);
    }

    pub fn insightsTrackJson(self: *Core, name: []const u8, properties_json: []const u8) !bool {
        const track = self.symbols.insights_track orelse return false;
        if (std.mem.indexOfScalar(u8, name, 0) != null or std.mem.indexOfScalar(u8, properties_json, 0) != null) return false;
        const name_z = try self.dupeZ(name);
        defer self.allocator.free(name_z);
        const properties_z = try self.dupeZ(properties_json);
        defer self.allocator.free(properties_z);
        return track(name_z.ptr, properties_z.ptr);
    }

    /// Associates only future custom events with an opaque application user ID.
    /// Passing null clears that association without rewriting queued events.
    /// Neither operation changes the app session or its duration.
    pub fn insightsIdentify(self: *Core, user_id: ?[]const u8) !void {
        const identify = self.symbols.insights_identify orelse return;
        const value = user_id orelse {
            identify(null);
            return;
        };
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidUserId;
        const value_z = try self.dupeZ(value);
        defer self.allocator.free(value_z);
        identify(value_z.ptr);
    }

    /// Clears the user association; the random installation ID is preserved.
    pub fn insightsReset(self: *Core) void {
        if (self.symbols.insights_reset) |reset| reset();
    }

    pub fn insightsSetEnabled(self: *Core, enabled: bool) void {
        if (self.symbols.insights_set_enabled) |set_enabled| set_enabled(enabled);
    }

    /// The caller owns the returned copy and frees it with this core's allocator.
    pub fn insightsGetInstallationId(self: *Core) !?[]u8 {
        const get_id = self.symbols.insights_get_installation_id orelse return null;
        const id = get_id() orelse return null;
        defer self.freeCoreString(id);
        return try self.allocator.dupe(u8, std.mem.span(id));
    }

    /// Requests a background retry without waiting for network availability.
    pub fn insightsFlush(self: *Core) void {
        if (self.symbols.insights_flush) |flush| flush();
    }

    /// Stops the worker and persists pending events before native-library unload.
    pub fn insightsShutdown(self: *Core) void {
        if (self.symbols.insights_shutdown) |shutdown| shutdown();
    }

    /// Whether the complete native updater ABI is present. Older cores remain
    /// usable; updater calls return UpdaterUnavailable instead of falling back.
    pub fn updaterAvailable(self: *const Core) bool {
        return self.symbols.updater_configure != null and
            self.symbols.updater_request != null and
            self.symbols.updater_get_state != null and
            self.symbols.updater_get_events != null and
            self.symbols.updater_shutdown != null;
    }

    pub fn updaterConfigure(self: *Core, config: UpdaterConfig) !void {
        if (!self.updaterAvailable()) return error.UpdaterUnavailable;
        if (std.mem.indexOfScalar(u8, config.exeDir, 0) != null or
            std.mem.indexOfScalar(u8, config.resourcesDir, 0) != null) return error.InvalidUpdaterConfiguration;
        const json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .schemaVersion = @as(u32, 1),
            .exeDir = config.exeDir,
            .resourcesDir = config.resourcesDir,
        }, .{});
        defer self.allocator.free(json);
        const json_z = try self.dupeZ(json);
        defer self.allocator.free(json_z);
        if (!self.symbols.updater_configure.?(json_z.ptr)) return error.InvalidUpdaterConfiguration;
        self.updater_configured = true;
    }

    /// Raw JSON results are copies owned by core.allocator. Typed methods below
    /// return std.json.Parsed(T); call deinit() after consuming each result.
    pub fn updaterRequestJson(self: *Core, request_json: []const u8) ![]u8 {
        if (!self.updaterAvailable()) return error.UpdaterUnavailable;
        if (std.mem.indexOfScalar(u8, request_json, 0) != null) return error.InvalidUpdaterRequest;
        const request_z = try self.dupeZ(request_json);
        defer self.allocator.free(request_z);
        return self.copyUpdaterJson(self.symbols.updater_request.?(request_z.ptr));
    }

    pub fn updaterGetStateJson(self: *Core) ![]u8 {
        if (!self.updaterAvailable()) return error.UpdaterUnavailable;
        return self.copyUpdaterJson(self.symbols.updater_get_state.?());
    }

    pub fn updaterGetEventsJson(self: *Core, after_sequence: u64, limit: u32) ![]u8 {
        if (!self.updaterAvailable()) return error.UpdaterUnavailable;
        return self.copyUpdaterJson(self.symbols.updater_get_events.?(after_sequence, limit));
    }

    fn copyUpdaterJson(self: *Core, response: ?[*:0]u8) ![]u8 {
        const json = response orelse return error.UpdaterResponseUnavailable;
        defer self.freeCoreString(json);
        return self.allocator.dupe(u8, std.mem.span(json));
    }

    fn updaterRequest(self: *Core, request: anytype) !std.json.Parsed(UpdaterRequestResult) {
        const json = try std.json.Stringify.valueAlloc(self.allocator, request, .{});
        defer self.allocator.free(json);
        const response = try self.updaterRequestJson(json);
        defer self.allocator.free(response);
        return parseUpdaterJson(UpdaterRequestResult, self.allocator, response);
    }

    /// Queue a network check. This call does not wait for the request to finish.
    pub fn updaterCheck(self: *Core) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{ .schemaVersion = @as(u32, 1), .action = "check" });
    }

    /// Queue download/preparation in the core worker; safe to call from UI code.
    pub fn updaterDownload(self: *Core) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{ .schemaVersion = @as(u32, 1), .action = "download" });
    }

    /// Request apply preparation. Poll for awaitingApproval, save/validate app
    /// state, then explicitly approve or veto the returned operation/approval.
    /// This does not create an update helper or invoke a quit handler.
    pub fn updaterRequestApply(self: *Core) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{ .schemaVersion = @as(u32, 1), .action = "requestApply" });
    }

    /// Approval acceptance is not permission to exit. Wait for the matching
    /// state's quitReady flag, then initiate the app's ordinary quit workflow.
    /// Passing approved=false vetoes this apply without starting a helper.
    pub fn updaterApproveApply(self: *Core, operation_id: []const u8, approval_id: []const u8, approved: bool) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{
            .schemaVersion = @as(u32, 1),
            .action = "approveApply",
            .operationId = operation_id,
            .approvalId = approval_id,
            .approved = approved,
        });
    }

    pub fn updaterReconcile(self: *Core) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{ .schemaVersion = @as(u32, 1), .action = "reconcile" });
    }

    pub fn updaterCancel(self: *Core, operation_id: []const u8) !std.json.Parsed(UpdaterRequestResult) {
        return self.updaterRequest(.{ .schemaVersion = @as(u32, 1), .action = "cancel", .operationId = operation_id });
    }

    /// Snapshot includes local bundle metadata, update readiness, approval, and
    /// recent operation outcomes. Polling never invokes runtime callbacks.
    pub fn updaterGetState(self: *Core) !std.json.Parsed(UpdaterState) {
        const json = try self.updaterGetStateJson();
        defer self.allocator.free(json);
        return parseUpdaterJson(UpdaterState, self.allocator, json);
    }

    /// Poll on the application's own thread. An empty entries slice is normal.
    /// On overflow, read updaterGetState() to recover recent operation results.
    pub fn updaterGetEvents(self: *Core, after_sequence: u64, limit: u32) !std.json.Parsed(UpdaterEvents) {
        const json = try self.updaterGetEventsJson(after_sequence, limit);
        defer self.allocator.free(json);
        return parseUpdaterJson(UpdaterEvents, self.allocator, json);
    }

    /// Stops and joins native updater work before library unload. A helper that
    /// already completed handoff remains responsible for the approved update.
    /// Explicit shutdown is always available, including on an unused handle.
    pub fn updaterShutdown(self: *Core) void {
        if (self.symbols.updater_shutdown) |shutdown| shutdown();
        self.updater_configured = false;
    }

    fn shutdownConfiguredUpdater(self: *Core) void {
        if (self.updater_configured) self.updaterShutdown();
    }

    pub fn sendInternalMessageToWebview(self: *Core, webview_id: u32, message: anytype) !void {
        const message_json = try std.json.Stringify.valueAlloc(self.allocator, message, .{});
        defer self.allocator.free(message_json);
        const message_json_z = try self.dupeZ(message_json);
        defer self.allocator.free(message_json_z);

        if (!self.symbols.send_internal_message_to_webview(webview_id, message_json_z.ptr)) {
            return errorFromLastError(self.lastError());
        }
    }

    pub fn createTray(self: *Core, options: TrayOptions) !u32 {
        const title_z = try self.dupeZ(options.title);
        defer self.allocator.free(title_z);
        const image_z = try self.dupeZ(options.image);
        defer self.allocator.free(image_z);

        const tray_id = self.symbols.create_tray(
            title_z.ptr,
            image_z.ptr,
            options.is_template,
            options.width,
            options.height,
            options.handler,
        );
        if (tray_id == 0) {
            return errorFromLastError(self.lastError());
        }
        return tray_id;
    }

    pub fn setApplicationMenuJson(self: *Core, menu_json: []const u8, handler: ?StatusItemHandler) !void {
        const menu_json_z = try self.dupeZ(menu_json);
        defer self.allocator.free(menu_json_z);
        self.symbols.set_application_menu(menu_json_z.ptr, handler);
        try self.ensureLastCallSucceeded();
    }

    pub fn showContextMenuJson(self: *Core, menu_json: []const u8, handler: ?StatusItemHandler) !void {
        const menu_json_z = try self.dupeZ(menu_json);
        defer self.allocator.free(menu_json_z);
        self.symbols.show_context_menu(menu_json_z.ptr, handler);
        try self.ensureLastCallSucceeded();
    }

    pub fn showTray(self: *Core, tray_id: u32) !void {
        if (!self.symbols.show_tray(tray_id)) {
            return errorFromLastError(self.lastError());
        }
    }

    pub fn hideTray(self: *Core, tray_id: u32) !void {
        self.symbols.hide_tray(tray_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn setTrayTitle(self: *Core, tray_id: u32, title: []const u8) !void {
        const title_z = try self.dupeZ(title);
        defer self.allocator.free(title_z);
        self.symbols.set_tray_title(tray_id, title_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn setTrayImage(self: *Core, tray_id: u32, image: []const u8) !void {
        const set = self.symbols.set_tray_image orelse return error.MissingCoreSymbol;
        const image_z = try self.dupeZ(image);
        defer self.allocator.free(image_z);
        set(tray_id, image_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn setTrayMenuJson(self: *Core, tray_id: u32, menu_json: []const u8) !void {
        const set = self.symbols.set_tray_menu orelse return error.MissingCoreSymbol;
        const menu_z = try self.dupeZ(menu_json);
        defer self.allocator.free(menu_z);
        set(tray_id, menu_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    /// Serialize tray changes on the owner thread. An empty tooltip clears it.
    pub fn setTrayTooltip(self: *Core, tray_id: u32, text: []const u8) !void {
        const set = self.symbols.set_tray_tooltip orelse return error.Unavailable;
        if (text.len > 4096 or !validText(text)) return error.InvalidArgument;
        const value = try self.dupeZ(text);
        defer self.allocator.free(value);
        try checkCoreStatus(set(tray_id, value.ptr));
    }

    /// Additional activation details, independent of the existing action
    /// handler. JSON is borrowed only for the callback. Use TrayClick.parse
    /// before queuing the event. Pass null to detach or remove the tray.
    pub fn setTrayClickHandler(self: *Core, tray_id: u32, handler: ?TrayClickHandler) !void {
        const set = self.symbols.set_tray_click_handler orelse return error.Unavailable;
        try checkCoreStatus(set(tray_id, handler));
    }

    pub fn setTrayMenuTrigger(self: *Core, tray_id: u32, trigger: TrayMenuTrigger) !void {
        const set = self.symbols.set_tray_menu_trigger orelse return error.Unavailable;
        try checkCoreStatus(set(tray_id, @backingInt(trigger)));
    }

    /// Open the cached menu. Explicit points use global logical coordinates
    /// from the top left, including displays with negative origins.
    pub fn popupTrayMenu(self: *Core, tray_id: u32, position: TrayMenuPosition) !void {
        const popup = self.symbols.popup_tray_menu orelse return error.Unavailable;
        const code = switch (position) {
            .tray => popup(tray_id, 0, 0, 0),
            .cursor => popup(tray_id, 1, 0, 0),
            .point => |p| blk: {
                if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return error.InvalidArgument;
                break :blk popup(tray_id, 2, p.x, p.y);
            },
        };
        try checkCoreStatus(code);
    }

    /// Replace a live menu. A rejected update preserves the existing menu.
    pub fn updateTrayMenuJson(self: *Core, tray_id: u32, menu_json: []const u8) !void {
        const update = self.symbols.update_tray_menu orelse return error.Unavailable;
        if (menu_json.len > 1 << 20 or !validText(menu_json)) return error.InvalidArgument;
        const value = try self.dupeZ(menu_json);
        defer self.allocator.free(value);
        try checkCoreStatus(update(tray_id, value.ptr));
    }

    /// Fresh visible icon bounds in top-left logical display coordinates.
    pub fn getTrayBoundsLogical(self: *Core, tray_id: u32) !Rect {
        const get = self.symbols.get_tray_bounds_logical orelse return error.Unavailable;
        var bounds: DisplayRect = @splat(0);
        try checkCoreStatus(get(tray_id, &bounds));
        return trayRect(bounds);
    }

    /// Anchor a separate popup window to the tray, clamped to the work area.
    pub fn getTrayPopupBounds(self: *Core, tray_id: u32, width: f64, height: f64, gap: f64) !Rect {
        const get = self.symbols.get_tray_popup_bounds orelse return error.Unavailable;
        if (!std.math.isFinite(width) or !std.math.isFinite(height) or !std.math.isFinite(gap) or
            width <= 0 or height <= 0 or gap < 0) return error.InvalidArgument;
        var bounds: DisplayRect = @splat(0);
        try checkCoreStatus(get(tray_id, width, height, gap, &bounds));
        return trayRect(bounds);
    }

    fn trayRect(bounds: DisplayRect) !Rect {
        for (bounds) |value| if (!std.math.isFinite(value)) return error.ElectrobunCoreFailure;
        if (bounds[2] <= 0 or bounds[3] <= 0) return error.ElectrobunCoreFailure;
        return .{ .x = bounds[0], .y = bounds[1], .width = bounds[2], .height = bounds[3] };
    }

    pub fn getTrayBounds(self: *Core, tray_id: u32) !Rect {
        const bounds_json = self.symbols.get_tray_bounds(tray_id);
        return try parseRectJson(self.allocator, std.mem.span(bounds_json));
    }

    pub fn removeTray(self: *Core, tray_id: u32) !void {
        self.symbols.remove_tray(tray_id);
        try self.ensureLastCallSucceeded();
    }

    pub fn setDockIconVisible(self: *Core, visible: bool) !void {
        self.symbols.set_dock_icon_visible(visible);
        try self.ensureLastCallSucceeded();
    }

    pub fn isDockIconVisible(self: *Core) bool {
        return self.symbols.is_dock_icon_visible();
    }

    pub fn getPrimaryDisplay(self: *Core) !Display {
        return self.displaySnapshot(true);
    }

    /// Caller owns the returned slice and frees it with the Core allocator.
    pub fn getAllDisplays(self: *Core) ![]Display {
        return self.displaySnapshot(false);
    }

    fn displaySnapshot(self: *Core, comptime primary: bool) !(if (primary) Display else []Display) {
        var local: [4096]u8 = undefined;
        var buffer: []u8 = &local;
        var owned: ?[]u8 = null;
        defer if (owned) |bytes| self.allocator.free(bytes);
        const json: []const u8 = bytes: {
            if (self.symbols.copy_display_json) |copy| {
                for (0..4) |attempt| {
                    var len: u32 = 0;
                    const status = copy(@intFromBool(primary), buffer.ptr, @intCast(buffer.len), &len);
                    if (status == 1) break;
                    if (status != 7) {
                        try checkCoreStatus(status);
                        if (len == 0 or len > buffer.len) return error.ElectrobunCoreFailure;
                        break :bytes buffer[0..len];
                    }
                    if (len <= buffer.len or len > 1 << 20) return error.ElectrobunCoreFailure;
                    if (attempt == 3) return error.BufferTooSmall;
                    owned = if (owned) |old| try self.allocator.realloc(old, len) else try self.allocator.alloc(u8, len);
                    buffer = owned.?;
                }
            }
            // Older Core or wrappers lack an allocator-matched release entry point.
            const get = if (primary) self.symbols.get_primary_display else self.symbols.get_all_displays;
            break :bytes std.mem.span(get() orelse return error.ElectrobunCoreFailure);
        };
        if (primary) return parseJsonOwned(self.allocator, Display, json);
        return parseJsonSliceOwned(self.allocator, Display, json);
    }

    /// Return the index in this snapshot, preserving display IDs and work areas.
    pub fn bestDisplay(self: *Core, displays: []const Display, logical: Rect) !usize {
        const best = self.symbols.best_display orelse return error.Unavailable;
        if (displays.len == 0) return error.Unavailable;
        if (displays.len > std.math.maxInt(u32)) return error.InvalidArgument;
        var local: [8]DisplayGeometry = undefined;
        const items = if (displays.len <= local.len) local[0..displays.len] else try self.allocator.alloc(DisplayGeometry, displays.len);
        defer if (displays.len > local.len) self.allocator.free(items);
        for (displays, items) |display, *dst| dst.* = toGeometry(display);
        var index: u32 = 0;
        try checkCoreStatus(best(items.ptr, @intCast(items.len), &toDisplayRect(logical), &index));
        if (index >= items.len) return error.ElectrobunCoreFailure;
        return index;
    }

    fn convertDisplay(convert: ?ConvertDisplayFn, display: Display, rect: Rect) !Rect {
        const run = convert orelse return error.Unavailable;
        var out: DisplayRect = undefined;
        try checkCoreStatus(run(&toGeometry(display), &toDisplayRect(rect), &out));
        return .{ .x = out[0], .y = out[1], .width = out[2], .height = out[3] };
    }

    /// Convert global logical coordinates to display-local backing pixels.
    pub fn logicalToPhysical(self: *Core, display: Display, logical: Rect) !Rect {
        return convertDisplay(self.symbols.logical_to_physical, display, logical);
    }

    pub fn physicalToLogical(self: *Core, display: Display, pixels: Rect) !Rect {
        return convertDisplay(self.symbols.physical_to_logical, display, pixels);
    }

    /// Snapshot without an observer. Unknown fields are null.
    pub fn getPowerState(self: *Core) !PowerState {
        const get = self.symbols.get_power_state orelse return error.Unavailable;
        var available: u32 = 0;
        var flags: u32 = 0;
        var percent: u32 = 0;
        try checkCoreStatus(get(&available, &flags, &percent));
        if (available == 0) return error.Unavailable;
        return PowerState.decode(available, flags, percent);
    }

    /// Serialize registration on the owning Core. Register before reading the
    /// initial snapshot. Enqueue events only on the UI thread. Null detaches.
    pub fn setPowerEventHandler(self: *Core, handler: ?PowerEventHandler) !void {
        const set = self.symbols.set_power_event_handler orelse return error.Unavailable;
        if (handler != null and self.symbols.get_power_state == null) return error.Unavailable;
        if (self.power_registered and handler != null) {
            power_handler.store(handler, .release);
            return;
        }
        if (handler == null) {
            try checkCoreStatus(set(null));
            power_handler.store(null, .release);
            self.power_registered = false;
            return;
        }
        const previous = power_handler.swap(handler, .acq_rel);
        errdefer power_handler.store(previous, .release);
        try checkCoreStatus(set(powerChanged));
        self.power_registered = true;
    }

    /// Inhibit idle sleep only. Release each token at scope exit. This never
    /// overrides explicit sleep or lock requests from the user.
    pub fn acquireSleepInhibitor(self: *Core, kind: SleepInhibitorKind, reason: []const u8) !u64 {
        const acquire = self.symbols.acquire_sleep_inhibitor orelse return error.Unavailable;
        if (self.symbols.release_sleep_inhibitor == null or self.symbols.release_all_sleep_inhibitors == null) return error.Unavailable;
        if (reason.len == 0 or reason.len > 255 or !validText(reason)) return error.InvalidArgument;
        var buffer: [256]u8 = undefined;
        @memcpy(buffer[0..reason.len], reason);
        buffer[reason.len] = 0;
        var token: u64 = 0;
        try checkCoreStatus(acquire(@backingInt(kind), buffer[0..reason.len :0].ptr, &token));
        if (token == 0) return error.ElectrobunCoreFailure;
        self.used_inhibitors.store(true, .release);
        return token;
    }

    /// Release once. Core consumes the token even on a native release error.
    pub fn releaseSleepInhibitor(self: *Core, token: u64) !void {
        const release = self.symbols.release_sleep_inhibitor orelse return error.Unavailable;
        try checkCoreStatus(release(token));
    }

    fn closePower(self: *Core) void {
        if (self.power_registered) self.setPowerEventHandler(null) catch {};
        if (self.used_inhibitors.swap(false, .acq_rel)) {
            if (self.symbols.release_all_sleep_inhibitors) |release_all| _ = release_all();
        }
    }

    /// Read once without installing an observer.
    pub fn getSystemAppearance(self: *Core) !SystemAppearance {
        const get = self.symbols.get_system_appearance orelse return error.Unavailable;
        var available: u32 = 0;
        var flags: u32 = 0;
        var accent: u32 = 0;
        try checkCoreStatus(get(&available, &flags, &accent));
        return SystemAppearance.decode(available, flags, accent);
    }

    /// Register one process-wide handler, then read the initial snapshot.
    /// The handler receives subsequent changes on the native UI thread.
    /// Enqueue the value, serialize changes on the owner, pass null to detach.
    pub fn setSystemAppearanceChangeHandler(self: *Core, handler: ?SystemAppearanceChangeHandler) !void {
        const set = self.symbols.set_system_appearance_change_handler orelse return error.Unavailable;
        if (handler != null and self.symbols.get_system_appearance == null) return error.Unavailable;
        const previous = self.appearance_registered;
        const old = appearance_handler.swap(handler, .acq_rel);
        self.appearance_registered = handler != null;
        errdefer {
            self.appearance_registered = previous;
            appearance_handler.store(old, .release);
        }
        try checkCoreStatus(set(if (handler != null) appearanceChanged else null));
    }

    /// One process-wide callback. Schedule a snapshot refresh on the app loop.
    /// Serialize registration on the owning Core and pass null to detach.
    pub fn setDisplayChangeHandler(self: *Core, handler: ?DisplayChangeHandler) !void {
        const set = self.symbols.set_display_change_handler orelse return error.Unavailable;
        const previous = self.display_change_registered;
        self.display_change_registered = handler != null;
        errdefer self.display_change_registered = previous;
        try checkCoreStatus(set(handler));
    }

    pub fn getCursorScreenPoint(self: *Core) !Point {
        const json = self.symbols.get_cursor_screen_point() orelse return error.ElectrobunCoreFailure;
        return try parseJsonOwned(self.allocator, Point, std.mem.span(json));
    }

    /// Captures a logical desktop rectangle as tightly packed, row-major RGBA
    /// pixels. Fractional origins are aligned down to the logical pixel grid.
    /// The returned slice uses `self.allocator`; the caller owns and must free it.
    pub fn captureScreenRegion(self: *Core, rectangle: Rect) ![]u8 {
        const layout = try screenCaptureLayout(rectangle);
        const pixels = try self.allocator.alloc(u8, layout.byte_len);
        errdefer self.allocator.free(pixels);

        if (!self.symbols.capture_screen_region(
            layout.x,
            layout.y,
            layout.width,
            layout.height,
            pixels.ptr,
            layout.byte_len_u64,
        )) {
            return error.ElectrobunCoreFailure;
        }
        return pixels;
    }

    pub fn moveToTrash(self: *Core, path: []const u8) !bool {
        const path_z = try self.dupeZ(path);
        defer self.allocator.free(path_z);
        return self.symbols.move_to_trash(path_z.ptr);
    }

    pub fn showItemInFolder(self: *Core, path: []const u8) !void {
        const path_z = try self.dupeZ(path);
        defer self.allocator.free(path_z);
        self.symbols.show_item_in_folder(path_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn openExternal(self: *Core, url: []const u8) !bool {
        const url_z = try self.dupeZ(url);
        defer self.allocator.free(url_z);
        return self.symbols.open_external(url_z.ptr);
    }

    pub fn openPath(self: *Core, path: []const u8) !bool {
        const path_z = try self.dupeZ(path);
        defer self.allocator.free(path_z);
        return self.symbols.open_path(path_z.ptr);
    }

    /// Register a live WGPU view (not a window). Pass .none and null to detach.
    /// Replacing, detaching or destroying the view clears unread drops. Revoke
    /// guest access to these files at the same time. Never hold UI locks here.
    /// Wakes may run inline or on any thread. Use a permanent dispatcher that
    /// just queues the ID and revalidate the registration before draining.
    pub fn setFileDrop(self: *Core, view_id: u32, actions: FileDragActions, wake: ?FileDropWakeHandler) !void {
        const set = self.symbols.set_file_drop orelse return error.Unavailable;
        if (self.symbols.read_file_drop == null) return error.Unavailable;
        if (actions == .none and wake != null) return error.InvalidArgument;
        try checkCoreStatus(set(view_id, @backingInt(actions), wake));
    }

    /// One reader per view. Drain until error.WouldBlock. Only a successful
    /// read consumes the next absolute UTF-8 path (no NUL). Empty and short
    /// buffers return error.BufferTooSmall with the required byte count.
    pub fn readFileDrop(self: *Core, view_id: u32, buffer: []u8, out_length: *u32) !FileDrop {
        out_length.* = 0;
        const read = self.symbols.read_file_drop orelse return error.Unavailable;
        const capacity: u32 = @intCast(@min(buffer.len, max_file_path_bytes));
        var len: u32 = 0;
        var x: f64 = 0;
        var y: f64 = 0;
        var action: u32 = 0;
        const status = read(view_id, if (capacity == 0) null else buffer.ptr, capacity, &len, &x, &y, &action);
        try finishPathRead(status, buffer, len, out_length);
        errdefer out_length.* = 0;
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.ElectrobunCoreFailure;
        return .{ .x = x, .y = y, .action = try FileDragAction.decode(action) };
    }

    /// Start during a primary pointer gesture on this WGPU view. Authorize
    /// guest paths independently before calling. Never hold UI locks here.
    /// A permanent wake dispatcher may run before return on any thread. Queue
    /// only the token and revalidate on the owner thread before reading.
    pub fn dragFiles(self: *Core, view_id: u32, paths: []const []const u8, actions: FileDragActions, wake: ?DragFilesWakeHandler) !u64 {
        const start = self.symbols.drag_files orelse return error.Unavailable;
        if (self.symbols.read_drag_files == null or self.symbols.release_drag_files == null) return error.Unavailable;
        if (actions == .none) return error.InvalidArgument;
        var pointers: [64][*:0]const u8 = undefined;
        const storage = try encodeFilePaths(self.allocator, paths, &pointers);
        defer self.allocator.free(storage);
        var token: u64 = 0;
        try checkCoreStatus(start(view_id, &pointers, @intCast(paths.len), @backingInt(actions), wake, &token));
        if (token == 0) return error.ElectrobunCoreFailure;
        return token;
    }

    /// Repeatable. Pending returns error.WouldBlock. Teardown may invalidate
    /// the token without a wake. Release once after the terminal result.
    pub fn readDragFiles(self: *Core, view_id: u32, token: u64) !FileDragAction {
        const read = self.symbols.read_drag_files orelse return error.Unavailable;
        var action: u32 = 0;
        try checkCoreStatus(read(view_id, token, &action));
        return FileDragAction.decode(action);
    }

    /// Releasing early abandons observation but may not cancel the OS drag.
    pub fn releaseDragFiles(self: *Core, view_id: u32, token: u64) !void {
        const release = self.symbols.release_drag_files orelse return error.Unavailable;
        try checkCoreStatus(release(view_id, token));
    }

    /// Start one asynchronous dialog per live window. Options are copied.
    /// A non-null wake must be a permanent dispatcher that only queues tokens.
    /// It may run on any thread before saveAs returns. Window teardown can
    /// invalidate the token without a wake. Cancel then release if abandoned.
    pub fn saveAs(self: *Core, window_id: u32, options: SaveAsOptions, wake: ?SaveAsWakeHandler) !u64 {
        const start = self.symbols.save_as orelse return error.Unavailable;
        if (self.symbols.read_save_as == null or self.symbols.cancel_save_as == null or self.symbols.release_save_as == null) return error.Unavailable;
        if (window_id == 0 or options.folder.len > SaveAsOptions.max_path_bytes or
            options.filename.len > 255 or options.extensions.len > 2047 or
            !validText(options.folder) or !validText(options.filename) or !validText(options.extensions)) return error.InvalidArgument;
        const folder = try self.dupeZ(options.folder);
        defer self.allocator.free(folder);
        const filename = try self.dupeZ(options.filename);
        defer self.allocator.free(filename);
        const extensions = try self.dupeZ(options.extensions);
        defer self.allocator.free(extensions);
        var token: u64 = 0;
        try checkCoreStatus(start(window_id, folder.ptr, filename.ptr, extensions.ptr, wake, &token));
        if (token == 0) return error.ElectrobunCoreFailure;
        return token;
    }

    /// Read a repeatable absolute UTF-8 path without a NUL terminator.
    /// While pending, error.WouldBlock means wait for a wake. Once ready,
    /// an empty or short buffer returns error.BufferTooSmall and the size.
    pub fn readSaveAs(self: *Core, window_id: u32, token: u64, buffer: []u8, out_length: *u32) !void {
        out_length.* = 0;
        const read = self.symbols.read_save_as orelse return error.Unavailable;
        const capacity: u32 = @intCast(@min(buffer.len, SaveAsOptions.max_path_bytes));
        var len: u32 = 0;
        const status = read(window_id, token, if (capacity == 0) null else buffer.ptr, capacity, &len);
        try finishPathRead(status, buffer, len, out_length);
    }

    /// The first terminal outcome wins, including a prior selection.
    pub fn cancelSaveAs(self: *Core, window_id: u32, token: u64) !void {
        const cancel = self.symbols.cancel_save_as orelse return error.Unavailable;
        try checkCoreStatus(cancel(window_id, token));
    }

    /// Release after a terminal read (including cancellation) or cancel.
    /// Pending dialogs return error.WouldBlock.
    pub fn releaseSaveAs(self: *Core, window_id: u32, token: u64) !void {
        const release = self.symbols.release_save_as orelse return error.Unavailable;
        try checkCoreStatus(release(window_id, token));
    }

    pub fn openFileDialog(self: *Core, options: OpenFileDialogOptions) ![]u8 {
        const starting_folder_z = try self.dupeZ(options.starting_folder);
        defer self.allocator.free(starting_folder_z);
        const allowed_file_types_z = try self.dupeZ(options.allowed_file_types);
        defer self.allocator.free(allowed_file_types_z);

        const result = self.symbols.open_file_dialog(
            starting_folder_z.ptr,
            allowed_file_types_z.ptr,
            if (options.can_choose_files) 1 else 0,
            if (options.can_choose_directory) 1 else 0,
            if (options.allows_multiple_selection) 1 else 0,
        ) orelse return try self.allocator.dupe(u8, "");
        return try self.allocator.dupe(u8, std.mem.span(result));
    }

    pub fn openFileDialogPaths(self: *Core, options: OpenFileDialogOptions) ![][]u8 {
        const payload = try self.openFileDialog(options);
        defer self.allocator.free(payload);
        return parseDialogPathsJson(self.allocator, payload);
    }

    pub fn freeDialogPaths(self: *Core, paths: [][]u8) void {
        releaseDialogPaths(self.allocator, paths);
    }

    pub fn showMessageBox(self: *Core, options: MessageBoxOptions) !c_int {
        const box_type_z = try self.dupeZ(options.box_type);
        defer self.allocator.free(box_type_z);
        const title_z = try self.dupeZ(options.title);
        defer self.allocator.free(title_z);
        const message_z = try self.dupeZ(options.message);
        defer self.allocator.free(message_z);
        const detail_z = try self.dupeZ(options.detail);
        defer self.allocator.free(detail_z);
        const buttons_joined = try std.mem.join(self.allocator, ",", options.buttons);
        defer self.allocator.free(buttons_joined);
        const buttons_z = try self.dupeZ(buttons_joined);
        defer self.allocator.free(buttons_z);

        const response = self.symbols.show_message_box(
            box_type_z.ptr,
            title_z.ptr,
            message_z.ptr,
            detail_z.ptr,
            buttons_z.ptr,
            options.default_id,
            options.cancel_id,
        );
        try self.ensureLastCallSucceeded();
        return response;
    }

    /// Wrapper support only. This never requests OS permission.
    pub fn notificationCapabilities(self: *Core) NotificationCapabilities {
        const probe = self.symbols.notification_capabilities orelse return .{};
        const bits = probe();
        return .{ .click_events = bits & 1 != 0, .foreground_presentation = bits & 2 != 0 };
    }

    /// One process-wide handler, managed through the app's main Core handle.
    /// Payload (runtime ID 0, click JSON) is borrowed until the handler returns.
    /// Pass null to stop future dispatches. In-flight calls may finish.
    pub fn setNotificationHandler(self: *Core, handler: ?NotificationHandler) bool {
        const set = self.symbols.set_notification_handler orelse return false;
        if (!set(handler)) return false;
        self.notification_handler_registered = handler != null;
        return true;
    }

    /// Returns whether the native wrapper accepted the request, independent of
    /// actual presentation. Use showNotification for older Core releases.
    pub fn showNotificationWithOptions(self: *Core, options: InteractiveNotificationOptions) !bool {
        const show = self.symbols.show_notification_with_options orelse return false;
        if (options.id.len == 0 or options.id.len > 256) return error.InvalidNotificationId;
        // Enforce the wire limit during serialization, including escaped text.
        const storage = try self.allocator.alloc(u8, 64 * 1024 + 1);
        defer self.allocator.free(storage);
        var json = std.Io.Writer.fixed(storage[0 .. storage.len - 1]);
        std.json.Stringify.value(options, .{ .emit_null_optional_fields = false }, &json) catch return error.NotificationTooLarge;
        storage[json.end] = 0;
        return show(storage[0..json.end :0]);
    }

    pub fn showNotification(self: *Core, options: NotificationOptions) !void {
        const title_z = try self.dupeZ(options.title);
        defer self.allocator.free(title_z);
        const body_z = try self.dupeZ(options.body);
        defer self.allocator.free(body_z);
        const subtitle_z = try self.dupeZ(options.subtitle);
        defer self.allocator.free(subtitle_z);

        self.symbols.show_notification(title_z.ptr, body_z.ptr, subtitle_z.ptr, options.silent);
        try self.ensureLastCallSucceeded();
    }

    pub fn setGlobalShortcutCallback(self: *Core, callback: ?GlobalShortcutHandler) !void {
        self.symbols.set_global_shortcut_callback(callback);
        try self.ensureLastCallSucceeded();
    }

    pub fn registerGlobalShortcut(self: *Core, accelerator: []const u8) !bool {
        const accelerator_z = try self.dupeZ(accelerator);
        defer self.allocator.free(accelerator_z);
        return self.symbols.register_global_shortcut(accelerator_z.ptr);
    }

    pub fn unregisterGlobalShortcut(self: *Core, accelerator: []const u8) !bool {
        const accelerator_z = try self.dupeZ(accelerator);
        defer self.allocator.free(accelerator_z);
        return self.symbols.unregister_global_shortcut(accelerator_z.ptr);
    }

    pub fn unregisterAllGlobalShortcuts(self: *Core) !void {
        self.symbols.unregister_all_global_shortcuts();
        try self.ensureLastCallSucceeded();
    }

    pub fn isGlobalShortcutRegistered(self: *Core, accelerator: []const u8) !bool {
        const accelerator_z = try self.dupeZ(accelerator);
        defer self.allocator.free(accelerator_z);
        return self.symbols.is_global_shortcut_registered(accelerator_z.ptr);
    }

    fn imageApi(self: *Core) !*const NativeImage.Api {
        if (self.image_api == null) self.image_api = try NativeImage.Api.load(&self.lib);
        return &self.image_api.?;
    }

    /// Borrow tightly packed, top-down straight RGBA8 pixels for this call.
    pub fn createImage(self: *Core, rgba: []const u8, info: NativeImage.Info) !NativeImage {
        if (!info.valid() or rgba.len != info.width * info.height * 4) return error.InvalidArgument;
        const create = (try self.imageApi()).create orelse return error.Unavailable;
        var id: u32 = 0;
        try checkCoreStatus(create(rgba.ptr, @intCast(rgba.len), info.width, info.height, info.scale, &id));
        return NativeImage.init(self, id);
    }

    /// Decode PNG or JPEG bytes supplied by the host.
    pub fn decodeImage(self: *Core, encoded: []const u8, options: NativeImage.DecodeOptions) !NativeImage {
        if (encoded.len == 0 or encoded.len > NativeImage.max_encoded or options.max_edge > 8192 or
            !NativeImage.validScale(options.scale)) return error.InvalidArgument;
        const decode = (try self.imageApi()).decode orelse return error.Unavailable;
        var id: u32 = 0;
        try checkCoreStatus(decode(encoded.ptr, @intCast(encoded.len), options.max_edge, options.scale, &id));
        return NativeImage.init(self, id);
    }

    /// The tray retains the image on success. Release the caller's handle normally.
    pub fn setTrayNativeImage(self: *Core, tray_id: u32, image: NativeImage) !void {
        if (image.owner != self) return error.InvalidHandle;
        const set = (try self.imageApi()).tray orelse return error.Unavailable;
        try checkCoreStatus(set(tray_id, image.id));
    }

    pub fn writeClipboardImage(self: *Core, image: NativeImage) !void {
        if (image.owner != self) return error.InvalidHandle;
        const write = (try self.imageApi()).clipboard orelse return error.Unavailable;
        try checkCoreStatus(write(image.id));
    }

    /// Trusted hosts only. Publish every supplied format in one native call.
    /// Unsupported combinations fail without sequential fallback writes.
    pub fn writeClipboard(self: *Core, content: ClipboardContent) !void {
        const write = self.symbols.write_clipboard orelse return error.Unavailable;
        if (content.html != null and content.text == null) return error.InvalidArgument;
        if (content.text == null and content.png == null and content.files == null) return error.InvalidArgument;
        for ([_]?[]const u8{ content.text, content.html }) |value| {
            if (value) |text| {
                if (text.len > ClipboardFormat.text.maxBytes() or !validText(text)) return error.InvalidArgument;
            }
        }
        // Core performs full structural PNG and dimension validation.
        if (content.png) |png| {
            if (png.len > ClipboardFormat.png.maxBytes() or !std.mem.startsWith(u8, png, png_signature)) return error.InvalidArgument;
        }

        var pointers: [64][*:0]const u8 = undefined;
        const storage = if (content.files) |paths| try encodeFilePaths(self.allocator, paths, &pointers) else null;
        defer if (storage) |bytes| self.allocator.free(bytes);
        const text = if (content.text) |value| try self.dupeZ(value) else null;
        defer if (text) |value| self.allocator.free(value);
        const html = if (content.html) |value| try self.dupeZ(value) else null;
        defer if (html) |value| self.allocator.free(value);
        try checkCoreStatus(write(
            if (text) |value| value.ptr else null,
            if (html) |value| value.ptr else null,
            if (content.png) |png| png.ptr else null,
            if (content.png) |png| @intCast(png.len) else 0,
            if (storage != null) &pointers else null,
            if (content.files) |paths| @intCast(paths.len) else 0,
        ));
    }

    /// Read only the selected format. Caller frees the exact returned slice
    /// with Core.allocator. Files are a UTF-8 JSON array; see readClipboardFiles.
    pub fn readClipboard(self: *Core, format: ClipboardFormat) ![]u8 {
        const read = self.symbols.read_clipboard orelse return error.Unavailable;
        var bytes: []u8 = &.{};
        errdefer self.allocator.free(bytes);
        // The system clipboard may grow, shrink or disappear between calls.
        for (0..3) |attempt| {
            var len: u32 = 0;
            const status = read(@backingInt(format), if (bytes.len == 0) null else bytes.ptr, @intCast(bytes.len), &len);
            if (status == 7) {
                if (len <= bytes.len or len > format.maxBytes()) return error.ElectrobunCoreFailure;
                if (attempt == 2) return error.ClipboardChanged;
                self.allocator.free(bytes);
                bytes = &.{};
                bytes = try self.allocator.alloc(u8, len);
                continue;
            }
            try checkCoreStatus(status);
            if (len > bytes.len) return error.ElectrobunCoreFailure;
            switch (format) {
                .text, .html => if (!validText(bytes[0..len])) return error.ElectrobunCoreFailure,
                .png => if (!std.mem.startsWith(u8, bytes[0..len], png_signature)) return error.ElectrobunCoreFailure,
                .files => if (len == 0) return error.ElectrobunCoreFailure,
            }
            if (len == bytes.len) return bytes;
            return try self.allocator.realloc(bytes, len);
        }
        unreachable;
    }

    /// Explicit file-list read. Release with releaseDialogPaths(Core.allocator, paths).
    pub fn readClipboardFiles(self: *Core) ![][]u8 {
        const bytes = try self.readClipboard(.files);
        defer self.allocator.free(bytes);
        const paths = try parseDialogPathsJson(self.allocator, bytes);
        errdefer releaseDialogPaths(self.allocator, paths);
        _ = filePathBytes(paths) catch return error.ElectrobunCoreFailure;
        return paths;
    }

    /// Caller frees returned bytes with Core.allocator. A null result means
    /// no bounded PNG is available. No native clipboard pointer escapes Core.
    pub fn clipboardReadPNG(self: *Core) !?[]u8 {
        const copy = self.symbols.clipboard_copy_png orelse return error.MissingCoreSymbol;
        const len = copy(null, 0);
        if (len == 0) return null;
        if (len < png_signature.len or len > max_png_bytes) return error.InvalidClipboardPNG;
        const bytes = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(bytes);
        // Another app may change the clipboard between the query and copy.
        if (copy(bytes.ptr, len) != len) return error.ClipboardChanged;
        return bytes;
    }

    pub fn clipboardWritePNG(self: *Core, png: []const u8) !void {
        const write = self.symbols.clipboard_write_image orelse return error.MissingCoreSymbol;
        if (png.len > max_png_bytes or !std.mem.startsWith(u8, png, png_signature)) return error.InvalidClipboardPNG;
        write(png.ptr, png.len);
        try self.ensureLastCallSucceeded();
    }

    pub fn clipboardReadText(self: *Core) !?[]u8 {
        const text = self.symbols.clipboard_read_text() orelse return null;
        return try self.allocator.dupe(u8, std.mem.span(text));
    }

    pub fn clipboardWriteText(self: *Core, text: []const u8) !void {
        const text_z = try self.dupeZ(text);
        defer self.allocator.free(text_z);
        self.symbols.clipboard_write_text(text_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn clipboardClear(self: *Core) !void {
        self.symbols.clipboard_clear();
        try self.ensureLastCallSucceeded();
    }

    pub fn clipboardAvailableFormatsCsv(self: *Core) ![]u8 {
        const formats = self.symbols.clipboard_available_formats() orelse return try self.allocator.dupe(u8, "");
        return try self.allocator.dupe(u8, std.mem.span(formats));
    }

    /// Configure a named native profile before its first use. Immutable for
    /// the process lifetime. On failure, do not retry using an unguarded view.
    pub fn configureSessionNetwork(self: *Core, partition: []const u8, options: SessionNetworkOptions) !void {
        const configure = self.symbols.configure_session_network orelse return error.Unavailable;
        var key: [57]u8 = undefined;
        const partition_z = try networkPartition(partition, &key);
        if (options.rules.len > 64 or (options.proxy == null and options.rules.len == 0)) return error.InvalidArgument;
        if (options.proxy) |proxy| {
            if (!std.mem.startsWith(u8, proxy, "http://") or std.mem.indexOfScalar(u8, proxy, '@') != null or !validText(proxy)) return error.InvalidArgument;
        }
        for (options.rules) |rule| {
            if (!validText(rule.origin)) return error.InvalidArgument;
            if (rule.action == .setHeader) {
                const value = rule.value orelse return error.InvalidArgument;
                if (rule.name == null or !std.mem.startsWith(u8, rule.origin, "https://") or
                    value.len == 0 or value.len > 64 or !validText(value)) return error.InvalidArgument;
            } else if (rule.name != null or rule.value != null) return error.InvalidArgument;
        }
        // Core enforces canonical origins and the native profile's capabilities.
        const buffer = try self.allocator.alloc(u8, 32769);
        defer self.allocator.free(buffer);
        var writer = std.Io.Writer.fixed(buffer[0..32768]);
        const rules: ?[]const SessionNetworkRule = if (options.rules.len == 0) null else options.rules;
        std.json.Stringify.value(.{ .proxy = options.proxy, .rules = rules }, .{ .emit_null_optional_fields = false }, &writer) catch return error.InvalidArgument;
        buffer[writer.end] = 0;
        try checkCoreStatus(configure(partition_z, buffer[0..writer.end :0].ptr));
    }

    /// Call deinit() on the owned snapshot. No request URLs or headers are exposed.
    pub fn readSessionNetwork(self: *Core, partition: []const u8) !std.json.Parsed(SessionNetworkStats) {
        const read = self.symbols.read_session_network orelse return error.Unavailable;
        var key: [57]u8 = undefined;
        var bytes: [2048]u8 = undefined;
        var len: u32 = 0;
        try checkCoreStatus(read(try networkPartition(partition, &key), &bytes, bytes.len, &len));
        if (len == 0 or len > bytes.len) return error.ElectrobunCoreFailure;
        const parsed = try std.json.parseFromSlice(SessionNetworkStats, self.allocator, bytes[0..len], .{});
        errdefer parsed.deinit();
        if (parsed.value.matches.len > 64) return error.ElectrobunCoreFailure;
        for (parsed.value.matches) |count| {
            if (count != null and count.? > (1 << 53) - 1) return error.ElectrobunCoreFailure;
        }
        return parsed;
    }

    pub fn sessionGetCookies(self: *Core, partition: []const u8, filter_json: []const u8) ![]Cookie {
        const partition_z = try self.dupeZ(partition);
        defer self.allocator.free(partition_z);
        const filter_json_z = try self.dupeZ(filter_json);
        defer self.allocator.free(filter_json_z);
        const json = self.symbols.session_get_cookies(partition_z.ptr, filter_json_z.ptr) orelse return try self.allocator.alloc(Cookie, 0);
        const parsed = try std.json.parseFromSlice([]Cookie, self.allocator, std.mem.span(json), .{});
        return parsed.value;
    }

    pub fn sessionSetCookie(self: *Core, partition: []const u8, cookie_json: []const u8) !bool {
        const partition_z = try self.dupeZ(partition);
        defer self.allocator.free(partition_z);
        const cookie_json_z = try self.dupeZ(cookie_json);
        defer self.allocator.free(cookie_json_z);
        return self.symbols.session_set_cookie(partition_z.ptr, cookie_json_z.ptr);
    }

    pub fn sessionRemoveCookie(self: *Core, partition: []const u8, url: []const u8, name: []const u8) !bool {
        const partition_z = try self.dupeZ(partition);
        defer self.allocator.free(partition_z);
        const url_z = try self.dupeZ(url);
        defer self.allocator.free(url_z);
        const name_z = try self.dupeZ(name);
        defer self.allocator.free(name_z);
        return self.symbols.session_remove_cookie(partition_z.ptr, url_z.ptr, name_z.ptr);
    }

    pub fn sessionClearCookies(self: *Core, partition: []const u8) !void {
        const partition_z = try self.dupeZ(partition);
        defer self.allocator.free(partition_z);
        self.symbols.session_clear_cookies(partition_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn sessionClearStorageData(self: *Core, partition: []const u8, storage_types_json: []const u8) !void {
        const partition_z = try self.dupeZ(partition);
        defer self.allocator.free(partition_z);
        const storage_types_json_z = try self.dupeZ(storage_types_json);
        defer self.allocator.free(storage_types_json_z);
        self.symbols.session_clear_storage_data(partition_z.ptr, storage_types_json_z.ptr);
        try self.ensureLastCallSucceeded();
    }

    /// Opt into a single instance per identifier, channel and profile.
    /// Returns true for the primary or false after successful forwarding.
    /// The application decides whether to exit. No launch data is logged.
    pub fn claimInstance(self: *Core, options: InstanceOptions) !bool {
        const claim = self.symbols.claim_instance orelse return error.Unavailable;
        if (self.symbols.release_instance == null or self.symbols.set_launch_wake_handler == null or self.symbols.read_launch_event == null) return error.Unavailable;
        try options.validate();
        var json: std.Io.Writer.Allocating = .init(self.allocator);
        defer json.deinit();
        std.json.Stringify.value(options, .{ .emit_null_optional_fields = false }, &json.writer) catch return error.OutOfMemory;
        if (json.written().len > 1 << 20) return error.InvalidArgument;
        var primary: u32 = 0;
        try checkCoreStatus(claim(json.written().ptr, @intCast(json.written().len), &primary));
        if (primary > 1) return error.ElectrobunCoreFailure;
        if (primary == 1) self.instance_primary = true;
        return primary == 1;
    }

    /// Releases only this handle's claim. Never call from a wake callback.
    /// Core.close performs this step automatically for the primary instance.
    pub fn releaseInstance(self: *Core) !void {
        if (!self.instance_primary) return;
        const release = self.symbols.release_instance orelse return error.Unavailable;
        try checkCoreStatus(release());
        self.instance_primary = false;
    }

    /// Register before reading. The callback may run immediately or on a
    /// producer thread. Only schedule an application-loop drain in it.
    /// While registered the queue takes precedence over setURLOpenHandler.
    /// Pass null to detach. Serialize registrations on the owning Core.
    pub fn setLaunchWakeHandler(self: *Core, handler: ?LaunchWakeHandler) !void {
        const set = self.symbols.set_launch_wake_handler orelse return error.Unavailable;
        if (handler != null and self.symbols.read_launch_event == null) return error.Unavailable;
        const previous = self.launch_wake_registered;
        // An immediate callback can detach itself before registration returns.
        self.launch_wake_registered = handler != null;
        errdefer self.launch_wake_registered = previous;
        try checkCoreStatus(set(handler));
    }

    /// Read one UTF-8 JSON event into caller storage without a terminator.
    /// A short (including empty) buffer returns error.BufferTooSmall with
    /// out_length set to the required size, leaving the event queued.
    /// Use one reader and drain every wake until error.WouldBlock.
    pub fn readLaunchEvent(self: *Core, buffer: []u8, out_length: *u32) !void {
        out_length.* = 0;
        const read = self.symbols.read_launch_event orelse return error.Unavailable;
        const capacity: u32 = @intCast(@min(buffer.len, std.math.maxInt(u32)));
        var len: u32 = 0;
        const status = read(if (capacity == 0) null else buffer.ptr, capacity, &len);
        if (status == 7) out_length.* = len;
        try checkCoreStatus(status);
        if (len == 0 or len > capacity) return error.ElectrobunCoreFailure;
        out_length.* = len;
    }

    pub fn setURLOpenHandler(self: *Core, handler: ?URLOpenHandler) !void {
        self.symbols.set_url_open_handler(handler);
        try self.ensureLastCallSucceeded();
    }

    pub fn setAppReopenHandler(self: *Core, handler: ?AppReopenHandler) !void {
        self.symbols.set_app_reopen_handler(handler);
        try self.ensureLastCallSucceeded();
    }

    pub fn getLoginItem(self: *Core) !LoginItemState {
        const get = self.symbols.get_login_item orelse return error.Unavailable;
        var state: u32 = std.math.maxInt(u32);
        try checkCoreStatus(get(&state));
        return LoginItemState.decode(state);
    }

    /// A denial requiring user approval returns both the denial and state.
    /// Other denials without a usable state return error.Denied.
    pub fn setLoginItem(self: *Core, enabled: bool) !LoginItemResult {
        const set = self.symbols.set_login_item orelse return error.Unavailable;
        var state: u32 = std.math.maxInt(u32);
        const status = set(enabled, &state);
        if (status == 2 and state == @backingInt(LoginItemState.requires_approval)) {
            return .{ .state = .requires_approval, .denied = true };
        }
        try checkCoreStatus(status);
        return .{ .state = try LoginItemState.decode(state), .denied = false };
    }

    /// Pass application arguments only and the same approval function used by
    /// your quit handler. The void quit handler itself may exit, so approve
    /// must only decide whether to proceed. A veto returns error.Cancelled.
    /// Core quits on success. Keep the app running on error.
    pub fn relaunch(self: *Core, args: []const []const u8, approve: *const fn () bool) !void {
        const run = self.symbols.relaunch_approved orelse return error.Unavailable;
        const limit = 64 * 1024;
        try InstanceOptions.validateArgs(args, limit);
        const buffer = try self.allocator.alloc(u8, limit);
        defer self.allocator.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        std.json.Stringify.value(args, .{}, &writer) catch return error.InvalidArgument;
        if (!approve()) return error.Cancelled;
        try checkCoreStatus(run(buffer.ptr, @intCast(writer.end)));
    }

    /// Override the default quit behaviour. Pass `null` to restore the SDK
    /// default (stop the event loop so `runMainThread` returns).
    pub fn setQuitRequestedHandler(self: *Core, handler: ?QuitRequestedHandler) !void {
        quit_requested_user_handler = handler;
        self.symbols.set_quit_requested_handler(quitRequestedTrampoline);
        try self.ensureLastCallSucceeded();
    }

    /// When enabled (the default), closing the last window quits the app.
    pub fn setExitOnLastWindowClosed(self: *Core, enabled: bool) !void {
        self.symbols.set_exit_on_last_window_closed(enabled);
        try self.ensureLastCallSucceeded();
    }

    pub fn stopEventLoop(self: *Core) !void {
        self.symbols.stop_event_loop();
        try self.ensureLastCallSucceeded();
    }

    pub fn waitForShutdownComplete(self: *Core, timeout_ms: c_int) !void {
        self.symbols.wait_for_shutdown_complete(timeout_ms);
        try self.ensureLastCallSucceeded();
    }

    pub fn forceExit(self: *Core, code: c_int) noreturn {
        self.symbols.force_exit(code);
        std.process.exit(@intCast(code));
    }

    pub fn quitGracefully(self: *Core, code: c_int) noreturn {
        // Core records the code before stopping the loop so the main thread,
        // which exits as soon as the loop returns, reports it too.
        self.symbols.quit_gracefully(code, 5000);
        self.forceExit(code);
    }

    pub fn wgpuCreateSurfaceForView(self: *Core, instance_ptr: ?*anyopaque, view_ptr: ?*anyopaque) !?*anyopaque {
        const surface_ptr = self.symbols.wgpu_create_surface_for_view(instance_ptr, view_ptr);
        try self.ensureLastCallSucceeded();
        return surface_ptr;
    }

    pub fn wgpuCreateAdapterDeviceMainThread(
        self: *Core,
        instance_ptr: ?*anyopaque,
        surface_ptr: ?*anyopaque,
        out_adapter_device: ?*anyopaque,
    ) !void {
        self.symbols.wgpu_create_adapter_device_main_thread(instance_ptr, surface_ptr, out_adapter_device);
        try self.ensureLastCallSucceeded();
    }

    pub fn wgpuSurfaceConfigureMainThread(self: *Core, surface_ptr: ?*anyopaque, config_ptr: ?*anyopaque) !void {
        self.symbols.wgpu_surface_configure_main_thread(surface_ptr, config_ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn wgpuSurfaceGetCurrentTextureMainThread(self: *Core, surface_ptr: ?*anyopaque, surface_texture_ptr: ?*anyopaque) !void {
        self.symbols.wgpu_surface_get_current_texture_main_thread(surface_ptr, surface_texture_ptr);
        try self.ensureLastCallSucceeded();
    }

    pub fn wgpuSurfacePresentMainThread(self: *Core, surface_ptr: ?*anyopaque) !i32 {
        const result = self.symbols.wgpu_surface_present_main_thread(surface_ptr);
        try self.ensureLastCallSucceeded();
        return result;
    }

    pub fn runMainThread(self: *Core, app_info: AppInfo) !void {
        const identifier_z = try self.dupeZ(app_info.identifier);
        defer self.allocator.free(identifier_z);
        const name_z = try self.dupeZ(app_info.name);
        defer self.allocator.free(name_z);
        const channel_z = try self.dupeZ(app_info.channel);
        defer self.allocator.free(channel_z);

        const status = self.symbols.run_main_thread(
            identifier_z.ptr,
            name_z.ptr,
            channel_z.ptr,
            0,
        );

        if (status != 0) {
            return errorFromLastError(self.lastError());
        }
    }

    fn ensureLastCallSucceeded(self: *Core) !void {
        const message = self.lastError();
        if (message.len != 0) {
            return errorFromLastError(message);
        }
    }
};

pub fn quit(code: u8) noreturn {
    std.process.exit(code);
}

fn getHomeDirOwned(allocator: std.mem.Allocator) ![]u8 {
    return switch (builtin.os.tag) {
        .windows => getEnvVarOwned(allocator, "USERPROFILE") catch
            getEnvVarOwned(allocator, "HOME"),
        else => getEnvVarOwned(allocator, "HOME"),
    };
}

fn getAppDataDirOwned(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(allocator, &.{ home, "Library", "Application Support" }),
        .windows => envOrJoin(allocator, "LOCALAPPDATA", &.{ home, "AppData", "Local" }),
        else => envOrJoin(allocator, "XDG_DATA_HOME", &.{ home, ".local", "share" }),
    };
}

// Bundle startup only needs Paths.userData. Use the same directory and
// install-root rules without resolving unrelated folders or reading XDG files.
fn resolveUserDataOwned(allocator: std.mem.Allocator, app_info: AppInfo) ![]u8 {
    const home = try getHomeDirOwned(allocator);
    defer allocator.free(home);
    const app_data = try getAppDataDirOwned(allocator, home);
    defer allocator.free(app_data);
    return buildAppScopedDir(allocator, app_data, app_info);
}

fn getCacheDirOwned(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(allocator, &.{ home, "Library", "Caches" }),
        .windows => envOrJoin(allocator, "LOCALAPPDATA", &.{ home, "AppData", "Local" }),
        else => envOrJoin(allocator, "XDG_CACHE_HOME", &.{ home, ".cache" }),
    };
}

fn getLogsDirOwned(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(allocator, &.{ home, "Library", "Logs" }),
        .windows => envOrJoin(allocator, "LOCALAPPDATA", &.{ home, "AppData", "Local" }),
        else => envOrJoin(allocator, "XDG_STATE_HOME", &.{ home, ".local", "state" }),
    };
}

fn getConfigDirOwned(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(allocator, &.{ home, "Library", "Application Support" }),
        .windows => envOrJoin(allocator, "APPDATA", &.{ home, "AppData", "Roaming" }),
        else => envOrJoin(allocator, "XDG_CONFIG_HOME", &.{ home, ".config" }),
    };
}

fn getTempDirOwned(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .windows => blk: {
            break :blk getEnvVarOwned(allocator, "TEMP") catch
                getEnvVarOwned(allocator, "TMP") catch
                std.fs.path.join(allocator, &.{ home, "AppData", "Local", "Temp" });
        },
        else => getEnvVarOwned(allocator, "TMPDIR") catch allocator.dupe(u8, "/tmp"),
    };
}

fn getUserDirOwned(
    allocator: std.mem.Allocator,
    home: []const u8,
    mac_name: []const u8,
    win_name: []const u8,
    xdg_key: []const u8,
    fallback_name: []const u8,
) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(allocator, &.{ home, mac_name }),
        .windows => std.fs.path.join(allocator, &.{ home, win_name }),
        else => linuxXdgUserDirOwned(allocator, home, xdg_key, fallback_name),
    };
}

fn envOrJoin(allocator: std.mem.Allocator, env_name: []const u8, fallback_parts: []const []const u8) ![]u8 {
    return getEnvVarOwned(allocator, env_name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => std.fs.path.join(allocator, fallback_parts),
        else => err,
    };
}

fn linuxXdgUserDirOwned(
    allocator: std.mem.Allocator,
    home: []const u8,
    key: []const u8,
    fallback_name: []const u8,
) ![]u8 {
    const config_path = try std.fs.path.join(allocator, &.{ home, ".config", "user-dirs.dirs" });
    defer allocator.free(config_path);

    const fallback = try std.fs.path.join(allocator, &.{ home, fallback_name });
    errdefer allocator.free(fallback);

    const content = std.Io.Dir.cwd().readFileAlloc(defaultIo(), config_path, allocator, .limited(64 * 1024)) catch return fallback;
    defer allocator.free(content);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const eq_index = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const line_key = trimmed[0..eq_index];
        if (!std.mem.eql(u8, line_key, key)) continue;

        var value = trimmed[eq_index + 1 ..];
        value = std.mem.trim(u8, value, " \t\r");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
            value = value[1 .. value.len - 1];
        }

        const replaced = try std.mem.replaceOwned(u8, allocator, value, "$HOME", home);
        allocator.free(fallback);
        return replaced;
    }

    return fallback;
}

fn buildAppScopedDir(allocator: std.mem.Allocator, base: []const u8, app_info: AppInfo) ![]u8 {
    if (app_info.identifier.len == 0 or app_info.channel.len == 0) {
        return allocator.dupe(u8, base);
    }
    const install_root_name = try effectiveInstallRootNameOwned(allocator, app_info.channel);
    defer allocator.free(install_root_name);
    return std.fs.path.join(allocator, &.{ base, app_info.identifier, install_root_name });
}

test "bundle startup resolves the same userData with fewer allocations than all native paths" {
    const t = std.testing;
    for ([_]AppInfo{
        .{ .identifier = "dev.example", .name = "Example", .channel = "stable" },
        .{ .identifier = "dev.example", .name = "Example", .channel = "dev" },
        .{ .identifier = "dev.example", .name = "Example", .channel = "" },
        .{ .identifier = "", .name = "Example", .channel = "canary" },
    }) |info| {
        var full = t.FailingAllocator.init(t.allocator, .{});
        var startup = t.FailingAllocator.init(t.allocator, .{});
        const paths = Paths.resolve(full.allocator(), info) catch |err| switch (err) {
            error.EnvironmentVariableMissing => return t.expectError(err, resolveUserDataOwned(startup.allocator(), info)),
            else => return err,
        };
        defer paths.deinit(full.allocator());
        const user_data = try resolveUserDataOwned(startup.allocator(), info);
        defer startup.allocator().free(user_data);
        try t.expectEqualStrings(paths.userData, user_data);
        try t.expect(startup.allocations < full.allocations);
    }
}

test "native paths validate the launcher install root override" {
    try std.testing.expect(isSafeInstallRootName("stable"));
    try std.testing.expect(isSafeInstallRootName("Legacy App"));
    const invalid = [_][]const u8{ "", ".", "..", "nested/root", "nested\\root", "line\nbreak" };
    for (invalid) |value| try std.testing.expect(!isSafeInstallRootName(value));
}

fn readFileZ(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const content = try readFileAlloc(allocator, path);
    defer allocator.free(content);
    return try allocator.dupeSentinel(u8, content, 0);
}

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return try std.Io.Dir.cwd().readFileAlloc(defaultIo(), path, allocator, .limited(1024 * 1024));
}

fn parseRectJson(allocator: std.mem.Allocator, json: []const u8) !Rect {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidRectJson;

    const x = parsed.value.object.get("x") orelse return error.InvalidRectJson;
    const y = parsed.value.object.get("y") orelse return error.InvalidRectJson;
    const width = parsed.value.object.get("width") orelse return error.InvalidRectJson;
    const height = parsed.value.object.get("height") orelse return error.InvalidRectJson;

    return .{
        .x = jsonValueToF64(x) orelse return error.InvalidRectJson,
        .y = jsonValueToF64(y) orelse return error.InvalidRectJson,
        .width = jsonValueToF64(width) orelse return error.InvalidRectJson,
        .height = jsonValueToF64(height) orelse return error.InvalidRectJson,
    };
}

fn parseJsonOwned(allocator: std.mem.Allocator, comptime T: type, json: []const u8) !T {
    var parsed = try std.json.parseFromSlice(T, allocator, json, .{});
    defer parsed.deinit();
    return parsed.value;
}

fn parseJsonSliceOwned(allocator: std.mem.Allocator, comptime T: type, json: []const u8) ![]T {
    var parsed = try std.json.parseFromSlice([]T, allocator, json, .{});
    defer parsed.deinit();
    return try allocator.dupe(T, parsed.value);
}

pub fn parseDialogPathsJson(allocator: std.mem.Allocator, payload: []const u8) ![][]u8 {
    if (payload.len == 0) {
        return allocator.alloc([]u8, 0);
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidDialogPathsJson;

    const values = parsed.value.array.items;
    const paths = try allocator.alloc([]u8, values.len);
    var initialized: usize = 0;
    errdefer {
        for (paths[0..initialized]) |path| allocator.free(path);
        allocator.free(paths);
    }

    for (values, 0..) |value, index| {
        if (value != .string) return error.InvalidDialogPathsJson;
        paths[index] = try allocator.dupe(u8, value.string);
        initialized += 1;
    }
    return paths;
}

pub fn releaseDialogPaths(allocator: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

fn jsonValueToF64(value: std.json.Value) ?f64 {
    return switch (value) {
        .float => |float_value| float_value,
        .integer => |int_value| @floatFromInt(int_value),
        else => null,
    };
}

fn errorFromLastError(message: []const u8) anyerror {
    if (message.len == 0) {
        return error.ElectrobunCoreFailure;
    }
    std.debug.print("[electrobun-zig] core error: {s}\n", .{message});
    return error.ElectrobunCoreFailure;
}

pub fn allowAllNavigation(_: u32, _: [*:0]const u8) callconv(.c) u32 {
    return 1;
}

pub fn noopWebviewEvent(_: u32, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {}

pub fn noopWebviewPostMessage(_: u32, _: [*:0]const u8) callconv(.c) void {}

test "WGPU context rolls back exactly the handles it acquired" {
    const Probe = struct {
        var mode: usize = 0;
        var requested = false;
        var trace: [12]u8 = undefined;
        var len: usize = 0;

        fn lastError() callconv(.c) [*:0]const u8 {
            return if (mode == 4 and requested) "request failed" else "";
        }
        fn instance(_: ?*const anyopaque) callconv(.c) ?*anyopaque {
            return if (mode == 0) null else @ptrFromInt(1);
        }
        fn surface(i: ?*anyopaque, view: ?*anyopaque) callconv(.c) ?*anyopaque {
            return if (mode == 1 or @intFromPtr(i) != 1 or @intFromPtr(view) != 5) null else @ptrFromInt(2);
        }
        fn pair(_: ?*anyopaque, s: ?*anyopaque, out: ?*anyopaque) callconv(.c) void {
            std.debug.assert(@intFromPtr(s) == 2);
            requested = true;
            const handles: *[2]usize = @ptrCast(@alignCast(out.?));
            handles.* = .{ if (mode == 3) 0 else 3, if (mode == 2) 0 else 4 };
        }
        fn note(tag: u8, handle: ?*anyopaque, expected: usize) void {
            trace[len] = if (@intFromPtr(handle) == expected) tag else '!';
            len += 1;
        }
        fn viewSurface(ptr: ?*anyopaque) callconv(.c) bool {
            if (mode == 2) return false;
            note('W', ptr, 2);
            return true;
        }
        fn dropSurface(ptr: ?*anyopaque) callconv(.c) void {
            note('S', ptr, 2);
        }
        fn unconfigure(ptr: ?*anyopaque) callconv(.c) void {
            note('U', ptr, 2);
        }
        fn dropDevice(ptr: ?*anyopaque) callconv(.c) void {
            note('D', ptr, 4);
        }
        fn dropAdapter(ptr: ?*anyopaque) callconv(.c) void {
            note('A', ptr, 3);
        }
        fn dropInstance(ptr: ?*anyopaque) callconv(.c) void {
            note('I', ptr, 1);
        }
        fn releases(_: *Core, _: *WgpuNative) WgpuContext.Releases {
            return .{
                .view_surface = viewSurface,
                .unconfigure = unconfigure,
                .surface = dropSurface,
                .device = dropDevice,
                .adapter = dropAdapter,
                .instance = dropInstance,
            };
        }
    };
    var core: Core = undefined;
    core.symbols.last_error = Probe.lastError;
    core.symbols.wgpu_create_surface_for_view = Probe.surface;
    core.symbols.wgpu_create_adapter_device_main_thread = Probe.pair;
    var native: WgpuNative = undefined;
    native.symbols.create_instance = Probe.instance;
    const expected = [_][]const u8{ "", "I", "USAI", "UWDI", "UWDAI" };
    for (expected, 0..) |trace, mode| {
        Probe.mode = mode;
        Probe.requested = false;
        Probe.len = 0;
        try std.testing.expectError(error.ElectrobunCoreFailure, WgpuContext.createForViewWith(&core, &native, @ptrFromInt(5), Probe.releases));
        try std.testing.expectEqualStrings(trace, Probe.trace[0..Probe.len]);
    }
    Probe.mode = expected.len;
    Probe.len = 0;
    var ctx = try WgpuContext.createForViewWith(&core, &native, @ptrFromInt(5), Probe.releases);
    try std.testing.expect(@intFromPtr(ctx.view_ptr) == 5 and @intFromPtr(ctx.device_ptr) == 4);
    try std.testing.expect(Probe.len == 0);
    Probe.releases(&core, &native).run(&ctx);
    ctx.release(&core, &native);
    try std.testing.expectEqualStrings("UWDAI", Probe.trace[0..Probe.len]);
    try std.testing.expectEqual(std.mem.zeroes(WgpuContext), ctx);
    try std.testing.expect(ctx.getQueue(&native) == null);
}

test "dialog path JSON preserves commas and escaped characters" {
    const allocator = std.testing.allocator;
    const paths = try parseDialogPathsJson(
        allocator,
        "[\"/tmp/report,final.txt\",\"C:\\\\Temp\\\\quoted\\\"file.txt\",\"line\\nbreak\"]",
    );
    defer releaseDialogPaths(allocator, paths);

    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("/tmp/report,final.txt", paths[0]);
    try std.testing.expectEqualStrings("C:\\Temp\\quoted\"file.txt", paths[1]);
    try std.testing.expectEqualStrings("line\nbreak", paths[2]);
}

test "screen capture layout floors origins and computes RGBA size" {
    const layout = try screenCaptureLayout(.{
        .x = 12.75,
        .y = -3.125,
        .width = 2,
        .height = 3,
    });

    try std.testing.expectEqual(@as(f64, 12), layout.x);
    try std.testing.expectEqual(@as(f64, -4), layout.y);
    try std.testing.expectEqual(@as(u32, 2), layout.width);
    try std.testing.expectEqual(@as(u32, 3), layout.height);
    try std.testing.expectEqual(@as(usize, 24), layout.byte_len);
    try std.testing.expectEqual(@as(u64, 24), layout.byte_len_u64);
}

test "screen capture layout rejects invalid and overflowing dimensions" {
    try std.testing.expectError(
        error.InvalidScreenCaptureRegion,
        screenCaptureLayout(.{ .width = 0, .height = 1 }),
    );
    try std.testing.expectError(
        error.InvalidScreenCaptureRegion,
        screenCaptureLayout(.{ .width = 1.5, .height = 1 }),
    );
    try std.testing.expectError(
        error.InvalidScreenCaptureRegion,
        screenCaptureLayout(.{ .width = 4294967296, .height = 1 }),
    );
    try std.testing.expectError(
        error.InvalidScreenCaptureRegion,
        screenCaptureLayout(.{ .width = 4294967295, .height = 4294967295 }),
    );
    try std.testing.expectError(
        error.InvalidScreenCaptureRegion,
        screenCaptureLayout(.{ .x = std.math.inf(f64), .width = 1, .height = 1 }),
    );
}

test "build config controls quitting on last window close" {
    const allocator = std.testing.allocator;

    // Documented default when the app says nothing.
    try std.testing.expect(exitOnLastWindowClosedFromJson(allocator, "{}"));
    try std.testing.expect(exitOnLastWindowClosedFromJson(
        allocator,
        "{\"runtime\":{\"other\":1}}",
    ));
    try std.testing.expect(exitOnLastWindowClosedFromJson(
        allocator,
        "{\"runtime\":{\"exitOnLastWindowClosed\":true}}",
    ));

    // Tray-style apps opt out and must keep running with no windows.
    try std.testing.expect(!exitOnLastWindowClosedFromJson(
        allocator,
        "{\"runtime\":{\"exitOnLastWindowClosed\":false}}",
    ));

    // Malformed or unexpected shapes fall back to the default.
    try std.testing.expect(exitOnLastWindowClosedFromJson(allocator, "not json"));
    try std.testing.expect(exitOnLastWindowClosedFromJson(
        allocator,
        "{\"runtime\":{\"exitOnLastWindowClosed\":\"false\"}}",
    ));
}

test "shared installation configuration supports hosting without Insights" {
    const allocator = std.testing.allocator;
    const local_configuration = (try installationConfigurationJson(allocator, "{}", "{}", "/profile/insights")).?;
    defer allocator.free(local_configuration);
    try std.testing.expectEqualStrings("{\"storagePath\":\"/profile/insights\"}", local_configuration);
    const cases = [_]struct { build: []const u8, version: []const u8 }{
        .{ .build = "{}", .version = "{\"managed\":{\"appId\":\"app_1\"}}" },
        .{ .build = "{\"insights\":{\"appId\":\"app_1\",\"enabled\":false}}", .version = "{}" },
        .{ .build = "{\"insights\":{\"appId\":\"app_1\"}}", .version = "{\"managed\":{\"appId\":\"app_1\"}}" },
        .{ .build = "{\"managed\":{\"appId\":\"app_1\"}}", .version = "{}" },
    };
    for (cases) |case| {
        const configuration = (try installationConfigurationJson(allocator, case.build, case.version, "/profile/insights")).?;
        defer allocator.free(configuration);
        const parsed = try std.json.parseFromSlice(InstallationConfig, allocator, configuration, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("app_1", parsed.value.appId.?);
        try std.testing.expectEqualStrings("/profile/insights", parsed.value.storagePath);
    }
    try std.testing.expectError(error.InstallationAppMismatch, installationConfigurationJson(allocator, "{\"insights\":{\"appId\":\"app_1\"}}", "{\"managed\":{\"appId\":\"another_app\"}}", "/profile/insights"));
    try std.testing.expectError(error.InstallationAppMismatch, installationConfigurationJson(allocator, "{\"managed\":{\"appId\":\"app_1\"}}", "{\"managed\":{\"appId\":\"another_app\"}}", "/profile/insights"));
    try std.testing.expectError(error.InvalidInstallationConfiguration, installationConfigurationJson(allocator, "{}", "{\"managed\":{\"appId\":\"\"}}", "/profile/insights"));
}

test "shared identity bindings preserve ownership without invoking Insights" {
    const Native = struct {
        var configured = false;
        var free_count: usize = 0;
        var installation_id: [32:0]u8 = "1234567890abcdef1234567890abcdef".*;

        fn configure(json: [*:0]const u8) callconv(.c) bool {
            configured = std.mem.eql(u8, std.mem.span(json), "{\"appId\":\"app_1\",\"storagePath\":\"/profile/insights\"}") or
                std.mem.eql(u8, std.mem.span(json), "{\"storagePath\":\"/profile/insights\"}");
            return configured;
        }

        fn getId() callconv(.c) ?[*:0]u8 {
            return if (configured) &installation_id else null;
        }

        fn free(value: ?[*:0]u8) callconv(.c) void {
            if (value == &installation_id) free_count += 1;
        }
    };
    Native.configured = false;
    Native.free_count = 0;
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.installation_configure = Native.configure;
    core.symbols.get_installation_id = Native.getId;
    core.symbols.free_core_string = Native.free;
    try std.testing.expectEqual(@as(?[]u8, null), try core.getInstallationId());
    try std.testing.expect(try core.installationConfigure(.{ .storagePath = "/profile/insights" }));
    try std.testing.expect(try core.installationConfigure(.{ .appId = "app_1", .storagePath = "/profile/insights" }));
    const id = (try core.getInstallationId()).?;
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("1234567890abcdef1234567890abcdef", id);
    try std.testing.expectEqual(@as(usize, 1), Native.free_count);
    try std.testing.expect(!try core.installationConfigureJson("{}\x00ignored"));
    core.symbols.installation_configure = null;
    core.symbols.get_installation_id = null;
    try std.testing.expect(!try core.installationConfigure(.{ .appId = "app_1", .storagePath = "/profile/insights" }));
    try std.testing.expectEqual(@as(?[]u8, null), try core.getInstallationId());
}

test "Insights configuration is optional and every channel requires explicit enablement" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try insightsConfigurationJson(allocator, "{}", "{}", "/profile/insights"));
    const cases = [_]struct { settings: []const u8, channel: []const u8, enabled: bool }{
        .{ .settings = "", .channel = "dev", .enabled = false },
        .{ .settings = ",\"enabled\":true", .channel = "dev", .enabled = true },
        .{ .settings = ",\"enabled\":false", .channel = "dev", .enabled = false },
        .{ .settings = "", .channel = "canary", .enabled = false },
        .{ .settings = ",\"enabled\":true", .channel = "canary", .enabled = true },
        .{ .settings = ",\"enabled\":false", .channel = "canary", .enabled = false },
        .{ .settings = "", .channel = "stable", .enabled = false },
        .{ .settings = ",\"enabled\":true", .channel = "stable", .enabled = true },
        .{ .settings = ",\"enabled\":false", .channel = "stable", .enabled = false },
    };
    for (cases) |case| {
        const build_json = try std.fmt.allocPrint(allocator, "{{\"insights\":{{\"appId\":\"app_1\",\"apiUrl\":\"https://cloud.example\"{s}}}}}", .{case.settings});
        defer allocator.free(build_json);
        const version_json = try std.fmt.allocPrint(allocator, "{{\"channel\":\"{s}\"}}", .{case.channel});
        defer allocator.free(version_json);
        const payload = (try insightsConfigurationJson(allocator, build_json, version_json, "/profile/insights")).?;
        defer allocator.free(payload);
        const parsed = try std.json.parseFromSlice(InsightsConfig, allocator, payload, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.enabled, parsed.value.enabled);
        try std.testing.expectEqualStrings(case.channel, parsed.value.channel);
    }
}

test "Insights retains build identity and is independent of update authority" {
    const allocator = std.testing.allocator;
    const payload = (try insightsConfigurationJson(
        allocator,
        "{\"insights\":{\"appId\":\"app_1\",\"apiUrl\":\"https://cloud.example/v1/electrobun\",\"enabled\":true},\"updateAuthority\":\"direct\"}",
        "{\"version\":\"1.2.3\",\"hash\":\"build-456\",\"channel\":\"stable\",\"updateAuthority\":\"external\",\"distribution\":\"app-store\"}",
        "/Users/example/Profile with spaces/insights",
    )).?;
    defer allocator.free(payload);
    const parsed = try std.json.parseFromSlice(InsightsConfig, allocator, payload, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.enabled);
    try std.testing.expectEqualStrings("1.2.3", parsed.value.version);
    try std.testing.expectEqualStrings("build-456", parsed.value.buildHash);
    try std.testing.expectEqualStrings("external", parsed.value.updateAuthority);
    try std.testing.expectEqualStrings("app-store", parsed.value.distribution);
    try std.testing.expectEqualStrings("/Users/example/Profile with spaces/insights", parsed.value.storagePath);
}

test "Insights preserves the bundled managed custom origin without enabling collection" {
    const allocator = std.testing.allocator;
    // Hutch resolves the shared managed domain into insights.apiUrl. Keep the
    // native ingestion origin intact while consuming the ordinary build data.
    const payload = (try insightsConfigurationJson(
        allocator,
        "{\"insights\":{\"appId\":\"app_1\",\"apiUrl\":\"https://updates.example.test\"},\"managed\":{\"appId\":\"app_1\",\"baseUrl\":\"https://updates.example.test\"}}",
        "{\"version\":\"1.5.0\",\"hash\":\"custom-build\",\"channel\":\"stable\",\"managed\":{\"appId\":\"app_1\",\"baseUrl\":\"https://updates.example.test\"}}",
        "/profile/insights",
    )).?;
    defer allocator.free(payload);
    const parsed = try std.json.parseFromSlice(InsightsConfig, allocator, payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("https://updates.example.test", parsed.value.apiUrl);
    try std.testing.expectEqualStrings("app_1", parsed.value.appId);
    try std.testing.expectEqualStrings("1.5.0", parsed.value.version);
    try std.testing.expectEqualStrings("custom-build", parsed.value.buildHash);
    try std.testing.expectEqualStrings("stable", parsed.value.channel);
    try std.testing.expect(!parsed.value.enabled);
}

test "Insights configuration uses the hosted service without an API URL" {
    const allocator = std.testing.allocator;
    const payload = (try insightsConfigurationJson(
        allocator,
        "{\"insights\":{\"appId\":\"app_1\"}}",
        "{\"version\":\"1.0.0\",\"hash\":\"build-1\",\"channel\":\"stable\"}",
        "/profile/insights",
    )).?;
    defer allocator.free(payload);
    const parsed = try std.json.parseFromSlice(InsightsConfig, allocator, payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("https://api.electrobun.dev", parsed.value.apiUrl);
    try std.testing.expectEqualStrings("app_1", parsed.value.appId);
    try std.testing.expect(!parsed.value.enabled);
    const direct: InsightsConfig = .{ .appId = "app_1", .storagePath = "/profile/insights" };
    try std.testing.expectEqualStrings(parsed.value.apiUrl, direct.apiUrl);
    try std.testing.expect(!direct.enabled);
}

test "Insights calls safely decline when loading a core without Insights" {
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.installation_configure = null;
    core.symbols.get_installation_id = null;
    core.symbols.insights_configure = null;
    core.symbols.insights_track = null;
    core.symbols.insights_identify = null;
    core.symbols.insights_reset = null;
    core.symbols.insights_set_enabled = null;
    core.symbols.insights_get_installation_id = null;
    core.symbols.insights_flush = null;
    core.symbols.insights_shutdown = null;
    var empty: [0]u8 = .{};
    const bundle_paths = BundlePaths{ .exe_dir = &empty, .resources_dir = &empty };
    try core.configureCloudServicesFromBundle(&bundle_paths);
    try std.testing.expect(!try core.insightsConfigure(.{ .appId = "app", .apiUrl = "https://cloud.example", .storagePath = "/profile/insights" }));
    try std.testing.expect(!try core.insightsTrack("event", .{}));
    try core.insightsIdentify("opaque-user");
    core.insightsReset();
    core.insightsSetEnabled(true);
    try std.testing.expectEqual(@as(?[]u8, null), try core.insightsGetInstallationId());
    core.insightsFlush();
    core.insightsShutdown();
}

test "Insights bindings preserve native arguments and string ownership" {
    const Native = struct {
        var event_received = false;
        var user_cleared = false;
        var free_count: usize = 0;
        var installation_id: [12:0]u8 = "installation".*;

        fn track(name: [*:0]const u8, properties: [*:0]const u8) callconv(.c) bool {
            event_received = std.mem.eql(u8, std.mem.span(name), "document_open") and
                std.mem.eql(u8, std.mem.span(properties), "{\"kind\":\"note\"}");
            return event_received;
        }

        fn identify(user_id: ?[*:0]const u8) callconv(.c) void {
            user_cleared = user_id == null;
        }

        fn getId() callconv(.c) ?[*:0]u8 {
            return &installation_id;
        }

        fn free(value: ?[*:0]u8) callconv(.c) void {
            if (value == &installation_id) free_count += 1;
        }
    };
    Native.event_received = false;
    Native.user_cleared = false;
    Native.free_count = 0;
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.insights_track = Native.track;
    core.symbols.insights_identify = Native.identify;
    core.symbols.insights_get_installation_id = Native.getId;
    core.symbols.free_core_string = Native.free;
    try std.testing.expect(try core.insightsTrack("document_open", .{ .kind = "note" }));
    try std.testing.expect(Native.event_received);
    try std.testing.expect(!try core.insightsTrack("document\x00ignored", .{}));
    try core.insightsIdentify(null);
    try std.testing.expect(Native.user_cleared);
    const id = (try core.insightsGetInstallationId()).?;
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("installation", id);
    try std.testing.expectEqual(@as(usize, 1), Native.free_count);
}

const UpdaterBindingTestNative = struct {
    var response: [16384:0]u8 = undefined;
    var request: [2048]u8 = undefined;
    var request_len: usize = 0;
    var native_calls: usize = 0;
    var free_count: usize = 0;
    var shutdown_count: usize = 0;
    var quit_count: usize = 0;
    var configured: bool = true;
    var return_null: bool = false;
    var after: u64 = 0;
    var limit: u32 = 0;

    const accepted = "{\"schemaVersion\":1,\"accepted\":true,\"operationId\":\"0123456789abcdef0123456789abcdef\",\"error\":null}";
    const state =
        \\{"schemaVersion":1,"revision":7,"operationId":"0123456789abcdef0123456789abcdef","operation":"requestApply","operationState":"awaitingApproval",
        \\ "localInfo":{"version":"1.0.0","hash":"old","baseUrl":"https://updates.example","channel":"stable","name":"Example","identifier":"dev.example"},
        \\ "updateInfo":{"version":"1.0.1","hash":"new","updateAvailable":true,"updateReady":true,"error":""},
        \\ "approval":{"id":"fedcba9876543210fedcba9876543210","preparedHash":"new"},"quitReady":false,"channelRoot":"/profile/stable",
        \\ "operations":[{"operationId":"previous","operation":"download","state":"completed","error":null,"updateInfo":null}],"futureField":true}
    ;

    fn reset() Core {
        native_calls = 0;
        free_count = 0;
        shutdown_count = 0;
        quit_count = 0;
        request_len = 0;
        configured = true;
        return_null = false;
        after = 0;
        limit = 0;
        setResponse(accepted);
        var core: Core = undefined;
        core.allocator = std.testing.allocator;
        core.updater_configured = false;
        core.symbols.updater_configure = configure;
        core.symbols.updater_request = send;
        core.symbols.updater_get_state = getState;
        core.symbols.updater_get_events = getEvents;
        core.symbols.updater_shutdown = shutdown;
        core.symbols.free_core_string = free;
        core.symbols.stop_event_loop = noteQuit;
        core.symbols.quit_gracefully = quitGracefully;
        return core;
    }

    fn setResponse(json: []const u8) void {
        @memcpy(response[0..json.len], json);
        response[json.len] = 0;
    }

    fn capture(json: [*:0]const u8) void {
        const value = std.mem.span(json);
        request_len = value.len;
        @memcpy(request[0..request_len], value);
        native_calls += 1;
    }

    fn configure(json: [*:0]const u8) callconv(.c) bool {
        capture(json);
        return configured;
    }

    fn send(json: [*:0]const u8) callconv(.c) ?[*:0]u8 {
        capture(json);
        return if (return_null) null else &response;
    }

    fn getState() callconv(.c) ?[*:0]u8 {
        native_calls += 1;
        return if (return_null) null else &response;
    }

    fn getEvents(after_sequence: u64, requested_limit: u32) callconv(.c) ?[*:0]u8 {
        after = after_sequence;
        limit = requested_limit;
        return getState();
    }

    fn free(value: ?[*:0]u8) callconv(.c) void {
        if (value == &response) {
            free_count += 1;
            // Returned Zig strings must survive native memory being reclaimed.
            @memset(response[0..response.len], '!');
        }
    }

    fn shutdown() callconv(.c) void {
        shutdown_count += 1;
    }

    fn noteQuit() callconv(.c) void {
        quit_count += 1;
    }

    fn quitGracefully(_: c_int, _: c_int) callconv(.c) void {
        noteQuit();
    }
};

test "updater requires the complete ABI and never silently falls back" {
    const Native = UpdaterBindingTestNative;
    var core = Native.reset();
    try std.testing.expect(core.updaterAvailable());
    inline for (.{ "updater_configure", "updater_request", "updater_get_state", "updater_get_events", "updater_shutdown" }) |field| {
        core = Native.reset();
        @field(core.symbols, field) = null;
        try std.testing.expect(!core.updaterAvailable());
        try std.testing.expectError(error.UpdaterUnavailable, core.updaterConfigure(.{ .exeDir = "/app", .resourcesDir = "/app/resources" }));
        try std.testing.expectError(error.UpdaterUnavailable, core.updaterCheck());
        try std.testing.expectError(error.UpdaterUnavailable, core.updaterGetState());
        try std.testing.expectError(error.UpdaterUnavailable, core.updaterGetEvents(0, 64));
        try std.testing.expectEqual(@as(usize, 0), Native.native_calls);
    }
    core.symbols.updater_shutdown = null;
    core.updaterShutdown();
    try std.testing.expectEqual(@as(usize, 0), Native.shutdown_count);
}

test "updater configuration sends only bundle paths and does no work or quit" {
    const Native = UpdaterBindingTestNative;
    var core = Native.reset();
    try core.updaterConfigure(.{ .exeDir = "/app/bin", .resourcesDir = "/app/resources" });
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, Native.request[0..Native.request_len], .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed.value.object.count());
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schemaVersion").?.integer);
    try std.testing.expectEqualStrings("/app/bin", parsed.value.object.get("exeDir").?.string);
    try std.testing.expectEqualStrings("/app/resources", parsed.value.object.get("resourcesDir").?.string);
    try std.testing.expectEqual(@as(usize, 1), Native.native_calls);
    try std.testing.expectEqual(@as(usize, 0), Native.quit_count);
    Native.configured = false;
    try std.testing.expectError(error.InvalidUpdaterConfiguration, core.updaterConfigure(.{ .exeDir = "/app", .resourcesDir = "/app/resources" }));
    const calls = Native.native_calls;
    try std.testing.expectError(error.InvalidUpdaterConfiguration, core.updaterConfigure(.{ .exeDir = "/app\x00ignored", .resourcesDir = "/app/resources" }));
    try std.testing.expectError(error.InvalidUpdaterRequest, core.updaterRequestJson("{}\x00ignored"));
    try std.testing.expectEqual(calls, Native.native_calls);
}

test "updater automatic teardown belongs only to a successfully configured handle" {
    const Native = UpdaterBindingTestNative;
    var owner = Native.reset();
    try owner.updaterConfigure(.{ .exeDir = "/app/bin", .resourcesDir = "/app/resources" });
    try std.testing.expect(owner.updater_configured);
    var unused = Native.reset();
    unused.shutdownConfiguredUpdater();
    try std.testing.expectEqual(@as(usize, 0), Native.shutdown_count);
    Native.configured = false;
    try std.testing.expectError(error.InvalidUpdaterConfiguration, unused.updaterConfigure(.{ .exeDir = "/wrong", .resourcesDir = "/wrong" }));
    unused.shutdownConfiguredUpdater();
    try std.testing.expectEqual(@as(usize, 0), Native.shutdown_count);
    // A rejected reconfiguration does not discard ownership of the existing
    // successful configuration on the app's owning handle.
    try std.testing.expectError(error.InvalidUpdaterConfiguration, owner.updaterConfigure(.{ .exeDir = "/wrong", .resourcesDir = "/wrong" }));
    owner.shutdownConfiguredUpdater();
    try std.testing.expectEqual(@as(usize, 1), Native.shutdown_count);
    try std.testing.expect(!owner.updater_configured);
    owner.shutdownConfiguredUpdater();
    try std.testing.expectEqual(@as(usize, 1), Native.shutdown_count);
    unused.updaterShutdown();
    try std.testing.expectEqual(@as(usize, 2), Native.shutdown_count);
}

test "updater queue methods preserve actions, identity, veto, and owned results" {
    const Native = UpdaterBindingTestNative;
    var core = Native.reset();
    inline for (.{ .{ "updaterCheck", "check" }, .{ "updaterDownload", "download" }, .{ "updaterRequestApply", "requestApply" }, .{ "updaterReconcile", "reconcile" } }) |pair| {
        Native.setResponse(Native.accepted);
        const result = try @field(Core, pair[0])(&core);
        defer result.deinit();
        try std.testing.expect(result.value.accepted);
        try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", result.value.operationId.?);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, Native.request[0..Native.request_len], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(pair[1], parsed.value.object.get("action").?.string);
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schemaVersion").?.integer);
    }
    for ([_]bool{ false, true }) |approved| {
        Native.setResponse(Native.accepted);
        const result = try core.updaterApproveApply("operation-123", "approval-456", approved);
        defer result.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, Native.request[0..Native.request_len], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("approveApply", parsed.value.object.get("action").?.string);
        try std.testing.expectEqualStrings("operation-123", parsed.value.object.get("operationId").?.string);
        try std.testing.expectEqualStrings("approval-456", parsed.value.object.get("approvalId").?.string);
        try std.testing.expectEqual(approved, parsed.value.object.get("approved").?.bool);
    }
    Native.setResponse("{\"schemaVersion\":1,\"accepted\":false,\"operationId\":null,\"error\":\"OperationNotFound\"}");
    const cancelled = try core.updaterCancel("stale-operation");
    defer cancelled.deinit();
    try std.testing.expect(!cancelled.value.accepted);
    try std.testing.expectEqualStrings("OperationNotFound", cancelled.value.@"error".?);
    try std.testing.expect(std.mem.indexOf(u8, Native.request[0..Native.request_len], "stale-operation") != null);
    try std.testing.expectEqual(@as(usize, 7), Native.free_count);
    try std.testing.expectEqual(@as(usize, 0), Native.quit_count);
}

test "updater snapshots and progress retain strings and never trigger quit" {
    const Native = UpdaterBindingTestNative;
    var core = Native.reset();
    Native.setResponse(Native.state);
    const state = try core.updaterGetState();
    defer state.deinit();
    try std.testing.expectEqual(UpdaterOperationState.awaitingApproval, state.value.operationState);
    try std.testing.expectEqualStrings("fedcba9876543210fedcba9876543210", state.value.approval.?.id);
    try std.testing.expectEqualStrings("stable", state.value.localInfo.channel);
    try std.testing.expectEqual(UpdaterOperationState.completed, state.value.operations[0].state);
    const ready_json = try std.mem.replaceOwned(u8, std.testing.allocator, Native.state, "\"quitReady\":false", "\"quitReady\":true");
    defer std.testing.allocator.free(ready_json);
    Native.setResponse(ready_json);
    const ready = try core.updaterGetState();
    defer ready.deinit();
    try std.testing.expect(ready.value.quitReady);
    Native.setResponse("{\"schemaVersion\":1,\"entries\":[{\"sequence\":9007199254740993,\"operationId\":\"op\",\"status\":\"download-progress\",\"message\":\"Receiving bytes\",\"timestamp\":17,\"details\":{\"progress\":37.5,\"bytesDownloaded\":375,\"totalBytes\":1000}},{\"sequence\":9007199254740994,\"operationId\":null,\"status\":\"future-status\",\"message\":\"New status\",\"timestamp\":18}],\"nextSequence\":9007199254740994,\"oldestSequence\":3,\"overflow\":true}");
    const events = try core.updaterGetEvents(9007199254740992, 12);
    defer events.deinit();
    try std.testing.expectEqual(@as(u64, 9007199254740992), Native.after);
    try std.testing.expectEqual(@as(u32, 12), Native.limit);
    try std.testing.expectEqual(@as(u64, 9007199254740994), events.value.nextSequence);
    try std.testing.expect(events.value.overflow);
    try std.testing.expectEqual(@as(f64, 37.5), events.value.entries[0].details.?.progress.?);
    try std.testing.expectEqualStrings("Receiving bytes", events.value.entries[0].message);
    try std.testing.expectEqualStrings("future-status", events.value.entries[1].status);
    Native.setResponse("{\"schemaVersion\":1,\"entries\":[{\"sequence\":7,\"status\":\"idle\",\"message\":\"Ready\",\"timestamp\":19}],\"nextSequence\":7,\"oldestSequence\":1,\"overflow\":false}");
    const global = try core.updaterGetEvents(6, 64);
    defer global.deinit();
    try std.testing.expect(global.value.entries[0].operationId == null);
    Native.setResponse("{\"schemaVersion\":1,\"entries\":[],\"nextSequence\":7,\"oldestSequence\":1,\"overflow\":false}");
    const empty = try core.updaterGetEvents(7, 64);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.value.entries.len);
    try std.testing.expectEqual(@as(usize, 0), Native.quit_count);
    core.updaterShutdown();
    try std.testing.expectEqual(@as(usize, 1), Native.shutdown_count);
}

test "updater native strings are freed on copy failure, parse failure, and unsupported schema" {
    const Native = UpdaterBindingTestNative;
    var core = Native.reset();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    core.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, core.updaterGetStateJson());
    try std.testing.expectEqual(@as(usize, 1), Native.free_count);
    core = Native.reset();
    Native.setResponse(Native.state);
    failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    core.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, core.updaterGetState());
    try std.testing.expectEqual(@as(usize, 1), Native.free_count);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    core = Native.reset();
    Native.setResponse("{\"schemaVersion\":2,\"entries\":[],\"nextSequence\":0,\"oldestSequence\":0,\"overflow\":false}");
    try std.testing.expectError(error.UnsupportedUpdaterSchema, core.updaterGetEvents(0, 1));
    try std.testing.expectEqual(@as(usize, 1), Native.free_count);
    Native.setResponse("{\"schemaVersion\":1}");
    try std.testing.expectError(error.MissingField, core.updaterGetState());
    try std.testing.expectEqual(@as(usize, 2), Native.free_count);
    const partial_approval = try std.mem.replaceOwned(u8, std.testing.allocator, Native.state, ",\"preparedHash\":\"new\"", "");
    defer std.testing.allocator.free(partial_approval);
    Native.setResponse(partial_approval);
    try std.testing.expectError(error.MissingField, core.updaterGetState());
    try std.testing.expectEqual(@as(usize, 3), Native.free_count);
    Native.return_null = true;
    try std.testing.expectError(error.UpdaterResponseUnavailable, core.updaterGetState());
    try std.testing.expectEqual(@as(usize, 3), Native.free_count);
}

test "webview key generation fits the maximum encoding and fails closed without entropy" {
    const Source = struct {
        fn maximum(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            if (bytes.len != 32) return error.EntropyUnavailable;
            @memset(bytes, 255);
        }
        fn fail(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            bytes[0] = 42;
            return error.EntropyUnavailable;
        }
    };
    var vtable = std.testing.io.vtable.*;
    const io: std.Io = .{ .vtable = &vtable, .userdata = std.testing.io.userdata };
    var out: [128]u8 = undefined;
    defer std.crypto.secureZero(u8, &out);
    vtable.randomSecure = Source.maximum;
    const key = try generateWebviewSecretKeyWithIo(io, &out);
    try std.testing.expectEqual(127, key.len);
    try std.testing.expectEqual(0, out[127]);
    var parts = std.mem.splitScalar(u8, key, ',');
    for (0..32) |_| try std.testing.expectEqualStrings("255", parts.next().?);
    try std.testing.expect(parts.next() == null);

    vtable.randomSecure = Source.fail;
    try std.testing.expectError(error.EntropyUnavailable, generateWebviewSecretKeyWithIo(io, &out));
    try std.testing.expect(std.mem.allEqual(u8, &out, 0));
}

test "webview creation generates per-view keys and preserves explicit keys and core errors" {
    const Probe = struct {
        var captured: [128]u8 = undefined;
        var len: usize = 0;
        var sandboxed: bool = false;

        fn protocols(_: bool, _: bool) callconv(.c) void {}
        fn lastError() callconv(.c) [*:0]const u8 {
            return "";
        }
        fn create(
            _: u32,
            _: u32,
            _: [*:0]const u8,
            _: [*:0]const u8,
            _: f64,
            _: f64,
            _: f64,
            _: f64,
            _: bool,
            _: [*:0]const u8,
            _: ?DecideNavigationHandler,
            _: ?WebviewEventHandler,
            _: ?WebviewPostMessageHandler,
            _: ?WebviewPostMessageHandler,
            _: ?WebviewPostMessageHandler,
            key: [*:0]const u8,
            _: [*:0]const u8,
            _: [*:0]const u8,
            sandbox: bool,
            _: bool,
            _: bool,
            _: bool,
        ) callconv(.c) u32 {
            sandboxed = sandbox;
            const encoded = std.mem.span(key);
            if (encoded.len > captured.len) return 0;
            len = encoded.len;
            @memcpy(captured[0..len], encoded);
            return if (std.mem.eql(u8, encoded, "1,2")) 0 else 7;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.set_next_webview_allowed_protocols = Probe.protocols;
    core.symbols.create_webview = Probe.create;
    core.symbols.last_error = Probe.lastError;
    defer std.crypto.secureZero(u8, &Probe.captured);
    var previous: [128]u8 = undefined;
    defer std.crypto.secureZero(u8, &previous);
    var previous_len: usize = 0;
    var options: WebviewOptions = .{ .window_id = 1 };
    for ([_]bool{ true, true, false }) |sandbox| {
        if (!sandbox) options.sandbox = false;
        try std.testing.expectEqual(7, try core.createWebview(options));
        try std.testing.expectEqual(sandbox, Probe.sandboxed);
        const key = Probe.captured[0..Probe.len];
        var parts = std.mem.splitScalar(u8, key, ',');
        for (0..32) |_| _ = try std.fmt.parseInt(u8, parts.next() orelse return error.MissingKeyByte, 10);
        try std.testing.expect(parts.next() == null);
        try std.testing.expect(!std.mem.eql(u8, key, previous[0..previous_len]));
        @memcpy(previous[0..key.len], key);
        previous_len = key.len;
    }
    const supplied = " 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31 ";
    try std.testing.expectEqual(7, try core.createWebview(.{ .window_id = 1, .secret_key = supplied }));
    try std.testing.expectEqualStrings(supplied, Probe.captured[0..Probe.len]);
    try std.testing.expectError(error.ElectrobunCoreFailure, core.createWebview(.{ .window_id = 1, .secret_key = "1,2" }));
    try std.testing.expectEqualStrings("1,2", Probe.captured[0..Probe.len]);
}

test "RPC transport config defaults to WebSocket and rejects invalid explicit modes" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "{}", "{\"runtime\":{}}", "{\"runtime\":{\"rpcTransport\":\"websocket\"}}", "{\"other\":{\"rpcTransport\":\"native\"}}" }) |source| {
        try std.testing.expect(try webviewHostTransportEnabledFromJson(allocator, source));
    }
    try std.testing.expect(!try webviewHostTransportEnabledFromJson(allocator, "{\"runtime\":{\"rpcTransport\":\"native\"}}"));
    for ([_][]const u8{ "not json", "[]", "{\"runtime\":null}", "{\"runtime\":{\"rpcTransport\":null}}", "{\"runtime\":{\"rpcTransport\":false}}", "{\"runtime\":{\"rpcTransport\":\"Native\"}}", "{\"runtime\":{\"rpcTransport\":\"\"}}" }) |source| {
        try std.testing.expectError(error.InvalidRpcTransport, webviewHostTransportEnabledFromJson(allocator, source));
    }
}

test "RPC transport config is applied before native runtime configuration" {
    const Probe = struct {
        var selected: ?bool = null;
        var configured: usize = 0;
        fn select(enabled: bool) callconv(.c) bool {
            selected = enabled;
            return true;
        }
        fn configure(port: u32, full: [*:0]const u8, sandboxed: [*:0]const u8) callconv(.c) bool {
            if (selected == null or port != 0 or !std.mem.eql(u8, std.mem.span(full), "full") or !std.mem.eql(u8, std.mem.span(sandboxed), "sandboxed")) return false;
            configured += 1;
            return true;
        }
        fn lastError() callconv(.c) [*:0]const u8 {
            return "fixture failure";
        }
    };
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const paths = BundlePaths{ .exe_dir = path, .resources_dir = path };
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "preload-full.js", .data = "full" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "preload-sandboxed.js", .data = "sandboxed" });
    var core: Core = undefined;
    core.allocator = allocator;
    core.symbols.set_webview_host_transport_enabled = Probe.select;
    core.symbols.configure_webview_runtime = Probe.configure;
    core.symbols.last_error = Probe.lastError;
    Probe.selected = null;
    Probe.configured = 0;
    try core.configureWebviewRuntimeFromExecutableDir(&paths, 0);
    try std.testing.expectEqual(true, Probe.selected.?);
    try std.testing.expectEqual(1, Probe.configured);
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "build.json", .data = "{\"runtime\":{\"rpcTransport\":\"native\"}}" });
    try core.configureWebviewRuntimeFromExecutableDir(&paths, 0);
    try std.testing.expectEqual(false, Probe.selected.?);
    try std.testing.expectEqual(2, Probe.configured);
    Probe.selected = null;
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "build.json", .data = "{\"runtime\":{\"rpcTransport\":\"invalid\"}}" });
    try std.testing.expectError(error.InvalidRpcTransport, core.configureWebviewRuntimeFromExecutableDir(&paths, 0));
    try std.testing.expectEqual(null, Probe.selected);
    try std.testing.expectEqual(2, Probe.configured);
}

test "window snapshots tolerate growth and shrinkage and content bounds are local" {
    const Native = struct {
        var stage: usize = 0;
        fn list(ids: ?[*]u32, capacity: u32, count: *u32) callconv(.c) u32 {
            defer stage += 1;
            if (stage < 2) {
                if (capacity != stage) return 4;
                count.* = capacity + 1;
                return 7;
            }
            if (stage == 2) {
                if (capacity != 2) return 4;
                ids.?[0] = 23;
                count.* = 1;
            } else count.* = 0;
            return 0;
        }
        fn size(id: u32, width: *f64, height: *f64) callconv(.c) void {
            if (id != 23) return;
            width.* = 739.5;
            height.* = 401;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.list_window_ids = null;
    try std.testing.expectError(error.MissingCoreSymbol, core.listWindowIds());
    core.symbols.list_window_ids = Native.list;
    core.symbols.get_window_content_size = Native.size;
    const ids = try core.listWindowIds();
    defer core.allocator.free(ids);
    try std.testing.expectEqualSlices(u32, &.{23}, ids);
    try std.testing.expectEqual(Rect{ .width = 739.5, .height = 401 }, try core.getWindowContentBounds(ids[0]));
    try std.testing.expectError(error.ContentBoundsUnavailable, core.getWindowContentBounds(99));
    const empty = try core.listWindowIds();
    defer core.allocator.free(empty);
    try std.testing.expectEqual(0, empty.len);
}

test "PNG clipboard copies into caller storage and releases interrupted reads" {
    const Native = struct {
        const png = png_signature ++ "\x00\x01";
        var len: usize = png.len;
        var wrote = false;
        var changed = false;
        fn copy(dest: ?[*]u8, capacity: usize) callconv(.c) usize {
            if (dest) |out| {
                if (changed or capacity != png.len) return 0;
                @memcpy(out[0..png.len], png);
            }
            return len;
        }
        fn write(ptr: ?*const anyopaque, size: u64) callconv(.c) void {
            wrote = size == png.len and std.mem.eql(u8, png, @as([*]const u8, @ptrCast(ptr.?))[0..png.len]);
        }
        fn ok() callconv(.c) [*:0]const u8 {
            return "";
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.last_error = Native.ok;
    core.symbols.clipboard_copy_png = Native.copy;
    core.symbols.clipboard_write_image = Native.write;
    const read = (try core.clipboardReadPNG()).?;
    defer core.allocator.free(read);
    try std.testing.expectEqualSlices(u8, Native.png, read);
    try std.testing.expectError(error.InvalidClipboardPNG, core.clipboardWritePNG("plain text"));
    try std.testing.expect(!Native.wrote);
    try core.clipboardWritePNG(read);
    try std.testing.expect(Native.wrote);
    Native.changed = true;
    try std.testing.expectError(error.ClipboardChanged, core.clipboardReadPNG());
    Native.len = max_png_bytes + 1;
    try std.testing.expectError(error.InvalidClipboardPNG, core.clipboardReadPNG());
    Native.len = 0;
    try std.testing.expect(try core.clipboardReadPNG() == null);
}

test "notification submission preserves data and explicit handler lifetime" {
    const Native = struct {
        var handler: ?NotificationHandler = null;
        var clicked = false;
        var request: [1024]u8 = undefined;
        var len: usize = 0;
        fn bits() callconv(.c) i32 {
            return 1;
        }
        fn set(h: ?NotificationHandler) callconv(.c) bool {
            handler = h;
            return true;
        }
        fn submit(payload: [*:0]const u8) callconv(.c) bool {
            const json = std.mem.span(payload);
            if (json.len > request.len) return false;
            len = json.len;
            @memcpy(request[0..len], json);
            return true;
        }
        fn click(id: u32, payload: [*:0]const u8) callconv(.c) void {
            clicked = id == 0 and std.mem.eql(u8, std.mem.span(payload), "{\"id\":\"abc\"}");
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.notification_capabilities = null;
    core.symbols.set_notification_handler = null;
    core.symbols.show_notification_with_options = null;
    const options: InteractiveNotificationOptions = .{ .id = "abc", .title = "quote \"", .showWhenFocused = false, .data = .{ .string = "data" } };
    try std.testing.expectEqual(NotificationCapabilities{}, core.notificationCapabilities());
    try std.testing.expect(!core.setNotificationHandler(Native.click));
    try std.testing.expect(!try core.showNotificationWithOptions(options));
    core.symbols.notification_capabilities = Native.bits;
    core.symbols.set_notification_handler = Native.set;
    core.symbols.show_notification_with_options = Native.submit;
    try std.testing.expectEqual(NotificationCapabilities{ .click_events = true }, core.notificationCapabilities());
    try std.testing.expect(core.setNotificationHandler(Native.click));
    try std.testing.expect(core.notification_handler_registered);
    try std.testing.expect(try core.showNotificationWithOptions(options));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, Native.request[0..Native.len], .{});
    defer parsed.deinit();
    const json = parsed.value.object;
    try std.testing.expectEqualStrings("abc", json.get("id").?.string);
    try std.testing.expectEqualStrings(options.title, json.get("title").?.string);
    try std.testing.expect(!json.get("showWhenFocused").?.bool);
    try std.testing.expectEqualStrings("data", json.get("data").?.string);
    Native.handler.?(0, "{\"id\":\"abc\"}");
    try std.testing.expect(Native.clicked);
    try std.testing.expect(core.setNotificationHandler(null));
    try std.testing.expect(!core.notification_handler_registered and Native.handler == null);
    try std.testing.expectError(error.InvalidNotificationId, core.showNotificationWithOptions(.{ .id = "", .title = "test" }));
    try std.testing.expectError(error.NotificationTooLarge, core.showNotificationWithOptions(.{ .id = "abc", .title = &@as([65536]u8, @splat(120)) }));
}

test "tray creation wires action callbacks and replacement uses the same ID" {
    const Native = struct {
        var actions: usize = 0;
        var image_set = false;
        var menu_set = false;
        fn action(id: u32, text: [*:0]const u8) callconv(.c) void {
            if (id == 4 and std.mem.eql(u8, std.mem.span(text), "open")) actions += 1;
        }
        fn create(_: [*:0]const u8, _: [*:0]const u8, _: bool, _: u32, _: u32, handler: ?StatusItemHandler) callconv(.c) u32 {
            if (handler) |h| h(4, "open");
            return 4;
        }
        fn image(id: u32, path: [*:0]const u8) callconv(.c) void {
            image_set = id == 4 and std.mem.eql(u8, std.mem.span(path), "替换 icon.png");
        }
        fn menu(id: u32, json: [*:0]const u8) callconv(.c) void {
            menu_set = id == 4 and std.mem.eql(u8, std.mem.span(json), "[]");
        }
        fn ok() callconv(.c) [*:0]const u8 {
            return "";
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.last_error = Native.ok;
    core.symbols.create_tray = Native.create;
    core.symbols.set_tray_menu = Native.menu;
    core.symbols.set_tray_image = Native.image;
    const id = try core.createTray(.{ .image = "icon.png", .handler = Native.action });
    try core.setTrayImage(id, "替换 icon.png");
    try core.setTrayMenuJson(id, "[]");
    try std.testing.expect(Native.actions == 1 and Native.menu_set and Native.image_set);
}

test "webview navigation targets the requested view and preserves history order" {
    const Native = struct {
        var stage: u8 = 0;
        fn load(id: u32, url: [*:0]const u8) callconv(.c) void {
            if (id == 19 and std.mem.eql(u8, std.mem.span(url), "views://main/page")) stage = 1;
        }
        fn canBack(id: u32) callconv(.c) bool {
            return id == 19 and stage == 1;
        }
        fn canForward(id: u32) callconv(.c) bool {
            return id == 19 and stage == 2;
        }
        fn back(id: u32) callconv(.c) void {
            if (canBack(id)) stage = 2;
        }
        fn forward(id: u32) callconv(.c) void {
            if (canForward(id)) stage = 3;
        }
        fn reload(id: u32) callconv(.c) void {
            if (id == 19 and stage == 3) stage = 4;
        }
        fn ok() callconv(.c) [*:0]const u8 {
            return "";
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.last_error = Native.ok;
    core.symbols.load_url_in_webview = Native.load;
    core.symbols.webview_can_go_back = Native.canBack;
    core.symbols.webview_can_go_forward = Native.canForward;
    core.symbols.webview_go_back = Native.back;
    core.symbols.webview_go_forward = Native.forward;
    core.symbols.webview_reload = Native.reload;
    try core.loadURLInWebview(19, "views://main/page");
    try std.testing.expect(core.canWebviewGoBack(19));
    try std.testing.expect(!core.canWebviewGoForward(19));
    try core.webviewGoBack(19);
    try std.testing.expect(core.canWebviewGoForward(19));
    try core.webviewGoForward(19);
    try core.reloadWebview(19);
    try std.testing.expectEqual(4, Native.stage);
}

test "webview lifecycle is opt-in and registration failures preserve the previous handler" {
    const Native = struct {
        var status: u32 = 0;
        var queued: u32 = 0;
        fn wake(view: u32) callconv(.c) void {
            queued = view;
        }
        fn set(handler: ?WebviewLifecycleWakeHandler) callconv(.c) u32 {
            if (status == 0) {
                if (handler) |dispatch| dispatch(42);
            }
            return status;
        }
        fn read(_: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            return 8;
        }
    };
    var core: Core = undefined;
    core.webview_lifecycle_registered = false;
    core.symbols.set_webview_lifecycle_wake_handler = null;
    core.symbols.read_webview_lifecycle_event = null;
    try std.testing.expectError(error.Unavailable, core.setWebviewLifecycleWakeHandler(Native.wake));
    try std.testing.expectError(error.Unavailable, core.readWebviewLifecycleEvent(42));
    core.symbols.set_webview_lifecycle_wake_handler = Native.set;
    try std.testing.expectError(error.Unavailable, core.setWebviewLifecycleWakeHandler(Native.wake));
    try std.testing.expectEqual(0, Native.queued);
    core.symbols.read_webview_lifecycle_event = Native.read;
    Native.status = 1;
    try std.testing.expectError(error.Unavailable, core.setWebviewLifecycleWakeHandler(Native.wake));
    try std.testing.expect(!core.webview_lifecycle_registered);
    Native.status = 0;
    try core.setWebviewLifecycleWakeHandler(Native.wake);
    try std.testing.expect(core.webview_lifecycle_registered);
    try std.testing.expectEqual(42, Native.queued);
    try std.testing.expectError(error.WouldBlock, core.readWebviewLifecycleEvent(42));
    Native.status = 9;
    try std.testing.expectError(error.Closed, core.setWebviewLifecycleWakeHandler(null));
    try std.testing.expect(core.webview_lifecycle_registered);
    Native.status = 0;
    try core.setWebviewLifecycleWakeHandler(null);
    try std.testing.expect(!core.webview_lifecycle_registered);
}

test "webview lifecycle retries a changed queue head, owns event strings and validates identity" {
    const Native = struct {
        const gone =
            \\{"webviewId":42,"sequence":12,"navigationId":9007199254740993,"documentEpoch":7,"phase":"renderer-gone","url":"https://example.org/🐇","code":-3,"reason":"crashed","newField":true}
        ;
        const destroyed =
            \\{"webviewId":42,"sequence":13,"navigationId":0,"documentEpoch":7,"phase":"destroyed","url":"","code":0,"reason":""}
        ;
        var calls: usize = 0;
        fn read(view: u32, bytes: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            if (view == 43) {
                len.* = WebviewLifecycleEvent.max_bytes + 1;
                return 7;
            }
            if (view == 44) {
                len.* = destroyed.len;
                @memcpy(bytes[0..destroyed.len], destroyed);
                return 0;
            }
            if (view != 42 or calls >= 3) return 6;
            calls += 1;
            if (calls == 1) {
                len.* = 2100;
                return 7;
            }
            const data: []const u8 = if (calls == 2) gone else destroyed;
            // Simulate replacement with a larger head after overflow.
            const size = if (calls == 2) WebviewLifecycleEvent.max_bytes else data.len;
            if (capacity < size) return 7;
            @memcpy(bytes[0..data.len], data);
            @memset(bytes[data.len..size], ' ');
            len.* = @intCast(size);
            return 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.read_webview_lifecycle_event = Native.read;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.readWebviewLifecycleEvent(43));
    try std.testing.expectError(error.ElectrobunCoreFailure, core.readWebviewLifecycleEvent(44));
    const gone = try core.readWebviewLifecycleEvent(42);
    defer gone.deinit();
    const destroyed = try core.readWebviewLifecycleEvent(42);
    defer destroyed.deinit();
    try std.testing.expectEqual(WebviewLifecyclePhase.destroyed, destroyed.value.phase);
    try std.testing.expectError(error.InvalidHandle, core.readWebviewLifecycleEvent(42));
    try std.testing.expectEqual(WebviewLifecyclePhase.@"renderer-gone", gone.value.phase);
    try std.testing.expectEqual(12, gone.value.sequence);
    try std.testing.expectEqual(9007199254740993, gone.value.navigationId);
    try std.testing.expectEqual(7, gone.value.documentEpoch);
    try std.testing.expectEqual(-3, gone.value.code);
    try std.testing.expectEqualStrings("crashed", gone.value.reason);
    try std.testing.expectEqualStrings("https://example.org/🐇", gone.value.url);
}

test "webview lifecycle state recovers an owned snapshot without draining or subscribing" {
    const Native = struct {
        const active =
            \\{"webviewId":42,"sequence":18446744073709551615,"navigationId":9007199254740993,"documentEpoch":7,"loading":true,"rendererGone":false,"committedURL":"https://example.org/雪","extra":1}
        ;
        const gone =
            \\{"webviewId":42,"sequence":90,"navigationId":0,"documentEpoch":7,"loading":false,"rendererGone":true,"committedURL":""}
        ;
        const invalid =
            \\{"webviewId":42,"sequence":90,"navigationId":0,"documentEpoch":7,"loading":true,"rendererGone":false,"committedURL":""}
        ;
        var payload: []const u8 = "";
        var drains: usize = 0;
        var observing = false;
        fn wake(_: u32) callconv(.c) void {}
        fn set(handler: ?WebviewLifecycleWakeHandler) callconv(.c) u32 {
            observing = handler != null;
            return 0;
        }
        fn read(_: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            drains += 1;
            return 8;
        }
        fn get(id: u32, dst: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            if (!observing) return 1;
            if (id == 43) return 6;
            if (id == 44) {
                len.* = WebviewLifecycleState.max_bytes + 1;
                return 7;
            }
            if (payload.len == 0) return 8;
            const size = if (payload.len == active.len) WebviewLifecycleState.max_bytes else payload.len;
            len.* = @intCast(size);
            if (capacity < size) return 7;
            @memcpy(dst[0..payload.len], payload);
            @memset(dst[payload.len..size], ' ');
            return 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.webview_lifecycle_registered = false;
    core.symbols.set_webview_lifecycle_wake_handler = Native.set;
    core.symbols.read_webview_lifecycle_event = Native.read;
    core.symbols.get_webview_lifecycle_state = null;
    try core.setWebviewLifecycleWakeHandler(Native.wake);
    try std.testing.expectError(error.Unavailable, core.getWebviewLifecycleState(42));
    try core.setWebviewLifecycleWakeHandler(null);
    core.symbols.get_webview_lifecycle_state = Native.get;
    try std.testing.expectError(error.Unavailable, core.getWebviewLifecycleState(42));
    try std.testing.expect(!Native.observing);
    try core.setWebviewLifecycleWakeHandler(Native.wake);
    defer core.setWebviewLifecycleWakeHandler(null) catch unreachable;
    try std.testing.expectError(error.WouldBlock, core.getWebviewLifecycleState(42));
    try std.testing.expectError(error.InvalidHandle, core.getWebviewLifecycleState(43));
    try std.testing.expectError(error.ElectrobunCoreFailure, core.getWebviewLifecycleState(44));
    Native.payload = Native.active;
    const active = try core.getWebviewLifecycleState(42);
    defer active.deinit();
    try std.testing.expectEqual(0, Native.drains);
    try std.testing.expectError(error.WouldBlock, core.readWebviewLifecycleEvent(42));
    const repeated = try core.getWebviewLifecycleState(42);
    defer repeated.deinit();
    try std.testing.expectEqual(1, Native.drains);
    try std.testing.expectEqual(std.math.maxInt(u64), active.value.sequence);
    try std.testing.expectEqual(active.value.sequence, repeated.value.sequence);
    try std.testing.expectEqual(9007199254740993, active.value.navigationId);
    try std.testing.expectEqual(7, active.value.documentEpoch);
    try std.testing.expect(active.value.loading and !active.value.rendererGone);
    Native.payload = Native.gone;
    const gone = try core.getWebviewLifecycleState(42);
    defer gone.deinit();
    try std.testing.expect(gone.value.rendererGone and !gone.value.loading and gone.value.navigationId == 0);
    try std.testing.expectEqualStrings("", gone.value.committedURL);
    try std.testing.expectEqualStrings("https://example.org/雪", active.value.committedURL);
    try std.testing.expectError(error.ElectrobunCoreFailure, core.getWebviewLifecycleState(45));
    Native.payload = Native.invalid;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.getWebviewLifecycleState(42));
}

test "launch wake can detach immediately and reads do not consume short buffers" {
    const Native = struct {
        const event = "{\"kind\":\"url\",\"url\":\"app://site/a%20b\"}";
        var core: *Core = undefined;
        var calls: usize = 0;
        var left: usize = 2;
        var attached = false;
        var fail = false;
        fn set(handler: ?LaunchWakeHandler) callconv(.c) u32 {
            if (fail) return 9;
            attached = handler != null;
            if (handler) |wake| wake();
            return 0;
        }
        fn detach() callconv(.c) void {
            calls += 1;
            core.setLaunchWakeHandler(null) catch unreachable;
        }
        fn read(dst: ?[*]u8, cap: u32, len: *u32) callconv(.c) u32 {
            if (left == 0) return 8;
            if (cap == 0 and dst != null) return 5;
            len.* = event.len;
            if (cap < event.len) return 7;
            @memcpy(dst.?[0..event.len], event);
            left -= 1;
            return 0;
        }
    };
    var core: Core = undefined;
    Native.core = &core;
    core.launch_wake_registered = false;
    core.symbols.set_launch_wake_handler = Native.set;
    core.symbols.read_launch_event = null;
    var len: u32 = 42;
    try std.testing.expectError(error.Unavailable, core.setLaunchWakeHandler(Native.detach));
    try std.testing.expectError(error.Unavailable, core.readLaunchEvent(&.{}, &len));
    try std.testing.expectEqual(0, len);
    core.symbols.read_launch_event = Native.read;
    try core.setLaunchWakeHandler(Native.detach);
    try std.testing.expectEqual(1, Native.calls);
    try std.testing.expect(!Native.attached and !core.launch_wake_registered);
    Native.fail = true;
    try std.testing.expectError(error.Closed, core.setLaunchWakeHandler(Native.detach));
    try std.testing.expect(!core.launch_wake_registered);

    var dst: [Native.event.len + 1]u8 = @splat(0x7f);
    try std.testing.expectError(error.BufferTooSmall, core.readLaunchEvent(&.{}, &len));
    try std.testing.expectEqual(Native.event.len, len);
    try std.testing.expectError(error.BufferTooSmall, core.readLaunchEvent(dst[0..2], &len));
    try std.testing.expectEqual(Native.event.len, len);
    for (0..2) |_| {
        try core.readLaunchEvent(&dst, &len);
        try std.testing.expectEqualStrings(Native.event, dst[0..len]);
        try std.testing.expectEqual(0x7f, dst[len]);
    }
    try std.testing.expectError(error.WouldBlock, core.readLaunchEvent(&dst, &len));
    try std.testing.expectEqual(0, len);
}

test "single-instance forwarding preserves argv, distinguishes errors and releases only the primary" {
    const Native = struct {
        var request: [2048]u8 = undefined;
        var request_len: u32 = 0;
        var result: u32 = 8;
        var primary: u32 = 1;
        var releases: usize = 0;
        fn claim(bytes: [*]const u8, len: u32, out: *u32) callconv(.c) u32 {
            if (len > request.len) return 4;
            @memcpy(request[0..len], bytes[0..len]);
            request_len = len;
            out.* = primary;
            return result;
        }
        fn release() callconv(.c) u32 {
            releases += 1;
            return 0;
        }
        fn wake(_: ?LaunchWakeHandler) callconv(.c) u32 {
            return 0;
        }
        fn read(_: ?[*]u8, _: u32, _: *u32) callconv(.c) u32 {
            return 8;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.instance_primary = false;
    core.symbols.set_launch_wake_handler = Native.wake;
    core.symbols.read_launch_event = Native.read;
    core.symbols.claim_instance = Native.claim;
    core.symbols.release_instance = null;
    var options: InstanceOptions = .{
        .identifier = "dev.example.reader",
        .channel = "stable",
        .argv = &.{ "--", "雪 a", "", "雪 a" },
    };
    try std.testing.expectError(error.Unavailable, core.claimInstance(options));
    try std.testing.expectEqual(0, Native.request_len);
    core.symbols.release_instance = Native.release;
    try std.testing.expectError(error.WouldBlock, core.claimInstance(options));
    try core.releaseInstance();
    try std.testing.expectEqual(0, Native.releases);
    Native.result = 0;
    Native.primary = 0;
    try std.testing.expect(!try core.claimInstance(options));
    try core.releaseInstance();
    try std.testing.expectEqual(0, Native.releases);
    const parsed = try std.json.parseFromSlice(std.json.Value, core.allocator, Native.request[0..Native.request_len], .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(!object.contains("cwd") and !object.contains("profile"));
    for (options.argv, object.get("argv").?.array.items) |arg, value| try std.testing.expectEqualStrings(arg, value.string);
    Native.primary = 1;
    options.profile = "work";
    options.cwd = "/tmp/文件";
    try std.testing.expect(try core.claimInstance(options));
    const explicit = try std.json.parseFromSlice(InstanceOptions, core.allocator, Native.request[0..Native.request_len], .{});
    defer explicit.deinit();
    try std.testing.expectEqualStrings(options.profile.?, explicit.value.profile.?);
    try std.testing.expectEqualStrings(options.cwd.?, explicit.value.cwd.?);
    try core.releaseInstance();
    try core.releaseInstance();
    try std.testing.expectEqual(1, Native.releases);
    options.argv = &.{"a\x00b"};
    try std.testing.expectError(error.InvalidArgument, core.claimInstance(options));
    options.argv = &.{"\xff"};
    try std.testing.expectError(error.InvalidArgument, core.claimInstance(options));
    const control = try core.allocator.alloc(u8, 200 * 1024);
    defer core.allocator.free(control);
    @memset(control, 1);
    options.argv = &.{control};
    try std.testing.expectError(error.InvalidArgument, core.claimInstance(options));
}

test "sidecar requests preserve Unicode and reject malformed or oversized payloads" {
    var options: SidecarOptions = .{ .name = "reader", .args = &.{ "a b", "雪", "$USER", "\"quote\"" } };
    defer options.env.deinit(std.testing.allocator);
    try options.env.map.put(std.testing.allocator, "LANG", "fr_CA");
    var buf: [256]u8 = undefined;
    const encoded = try options.encode(&buf);
    const json = try std.json.parseFromSlice(SidecarOptions, std.testing.allocator, encoded, .{});
    defer json.deinit();
    try std.testing.expectEqualStrings("reader", json.value.name);
    try std.testing.expectEqualStrings("fr_CA", json.value.env.map.get("LANG").?);
    for (options.args, json.value.args) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expectError(error.InvalidArgument, options.encode(buf[0..32]));
    options.args = &.{"\xff"};
    try std.testing.expectError(error.InvalidArgument, options.encode(&buf));
    options.args = &.{"nul\x00suffix"};
    try std.testing.expectError(error.InvalidArgument, options.encode(&buf));
}

test "sidecar handles preserve backpressure, output routing, exit status and release" {
    const Native = struct {
        const handle: u64 = 0x8000_0000_0000_0001;
        var input_open = true;
        var cancelled = false;
        var released = false;
        var read_calls: usize = 0;
        var write_calls: usize = 0;
        var wait_kind: u32 = 1;
        fn start(_: [*]const u8, _: u32, id: *u64) callconv(.c) u32 {
            id.* = handle;
            return 0;
        }
        fn ready(id: u64, stream: u32) callconv(.c) u32 {
            if (id != handle or released) return 6;
            if (cancelled) return 3;
            if (stream == 0 and !input_open) return 9;
            return 0;
        }
        fn read(id: u64, output: u32, dst: [*]u8, _: u32, used: *u32) callconv(.c) u32 {
            if (id != handle or released) return 6;
            read_calls += 1;
            if (read_calls == 1) return 8;
            dst[0] = @intCast(output);
            used.* = 1;
            return 0;
        }
        fn write(id: u64, src: [*]const u8, len: u32, used: *u32) callconv(.c) u32 {
            if (id != handle or released) return 6;
            write_calls += 1;
            if (!input_open) return 9;
            if (write_calls == 1) return 8;
            if (len != 3 or src[0] != 0 or src[1] != 255) return 5;
            used.* = 2;
            return 0;
        }
        fn closeInput(id: u64) callconv(.c) u32 {
            if (id != handle or released) return 6;
            input_open = false;
            return 0;
        }
        fn wait(id: u64, timeout: u32, kind: *u32, code: *u32) callconv(.c) u32 {
            if (id != handle or released) return 6;
            if (timeout != 1234) return 8;
            kind.* = wait_kind;
            code.* = 17;
            return 0;
        }
        fn cancel(id: u64) callconv(.c) u32 {
            if (id != handle or released) return 6;
            cancelled = true;
            return 0;
        }
        fn release(id: u64) callconv(.c) u32 {
            if (id != handle or released) return 6;
            released = true;
            return 0;
        }
    };
    const sidecar = try Sidecar.start(.{
        .start = Native.start,
        .ready = Native.ready,
        .read = Native.read,
        .write = Native.write,
        .close_input = Native.closeInput,
        .wait = Native.wait,
        .cancel = Native.cancel,
        .release = Native.release,
    }, std.testing.allocator, .{ .name = "worker" });
    try std.testing.expectEqual(Native.handle, sidecar.id);
    try std.testing.expectError(error.InvalidArgument, sidecar.write(""));
    try std.testing.expectError(error.WouldBlock, sidecar.write("\x00\xffx"));
    try std.testing.expectEqual(1, Native.write_calls);
    try sidecar.ready(.stdin);
    try std.testing.expectEqual(2, try sidecar.write("\x00\xffx"));
    try sidecar.closeInput();
    try std.testing.expectError(error.Closed, sidecar.ready(.stdin));
    var buf: [2]u8 = undefined;
    try std.testing.expectError(error.WouldBlock, sidecar.read(.stdout, &buf));
    try std.testing.expectEqual(1, Native.read_calls);
    try sidecar.ready(.stdout);
    try std.testing.expectEqual(1, try sidecar.read(.stdout, &buf));
    try std.testing.expectEqual(1, buf[0]);
    try std.testing.expectEqual(1, try sidecar.read(.stderr, &buf));
    try std.testing.expectEqual(2, buf[0]);
    try std.testing.expectError(error.WouldBlock, sidecar.wait(0));
    try std.testing.expectEqual(17, (try sidecar.wait(1234)).exited);
    Native.wait_kind = 2;
    try std.testing.expectEqual(17, (try sidecar.wait(1234)).signal);
    Native.wait_kind = 3;
    try std.testing.expectEqual(17, (try sidecar.wait(1234)).stopped);
    Native.wait_kind = 4;
    try std.testing.expectEqual(17, (try sidecar.wait(1234)).unknown);
    try sidecar.cancel();
    try std.testing.expectError(error.Cancelled, sidecar.ready(.stderr));
    try sidecar.release();
    try std.testing.expectError(error.InvalidHandle, sidecar.wait(0));
    try std.testing.expectError(error.InvalidHandle, sidecar.release());
    try std.testing.expectError(error.Unavailable, Sidecar.check(1));
    try std.testing.expectError(error.Denied, Sidecar.check(2));
    try std.testing.expectError(error.BufferTooSmall, Sidecar.check(7));
    try std.testing.expectError(error.ElectrobunCoreFailure, Sidecar.check(999));
}

test "window controls forward logical sizes, detach and modal contention" {
    const Native = struct {
        fn limits(id: u32, a: f64, b: f64, c: f64, d: f64) callconv(.c) u32 {
            return if (id == 5 and a == 140.5 and b == 80 and c == 0 and d == 960) 0 else 5;
        }
        fn resizable(id: u32, on: bool) callconv(.c) u32 {
            return if (id == 5 and !on) 0 else 6;
        }
        fn parent(id: u32, owner: u32, modal: bool) callconv(.c) u32 {
            if (id != 5) return 6;
            if (owner == 7 and modal) return 8;
            return if (owner == 0 and !modal) 0 else 5;
        }
    };
    var core: Core = undefined;
    core.symbols.set_window_resizable = null;
    try std.testing.expectError(error.Unavailable, core.setWindowResizable(5, false));
    core.symbols.set_window_resizable = Native.resizable;
    core.symbols.set_window_content_limits = Native.limits;
    core.symbols.set_window_parent = Native.parent;
    var registry = WindowRegistry.init(std.testing.allocator, &core);
    defer registry.deinit();
    const child = BrowserWindowRef{ .registry = &registry, .id = 5 };
    const parent = BrowserWindowRef{ .registry = &registry, .id = 7 };
    try child.setContentLimits(140.5, 80, 0, 960);
    try child.setResizable(false);
    try std.testing.expectError(error.InvalidHandle, parent.setResizable(false));
    try std.testing.expectError(error.WouldBlock, child.setParent(parent, true));
    try child.setParent(null, false);
}

test "display snapshots retry growth, retain legacy compatibility and fail closed on errors" {
    const Native = struct {
        const payload =
            \\{"id":9,"bounds":{"x":-420,"y":0,"width":420,"height":300},"workArea":{"x":-420,"y":10,"width":420,"height":290},"scaleFactor":1.5,"isPrimary":true}
        ;
        var status: u32 = 0;
        var attempts: usize = 0;
        fn copy(primary: u32, dst: [*]u8, len: u32, used: *u32) callconv(.c) u32 {
            if (status != 0) return status;
            if (primary == 0) return 4;
            attempts += 1;
            if (attempts < 3) {
                used.* = len + 1;
                return 7;
            }
            used.* = payload.len;
            @memcpy(dst[0..payload.len], payload);
            return 0;
        }
        fn legacy() callconv(.c) ?[*:0]const u8 {
            return "[" ++ payload ++ "]";
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.copy_display_json = Native.copy;
    core.symbols.get_all_displays = Native.legacy;
    const primary = try core.getPrimaryDisplay();
    try std.testing.expectEqual(3, Native.attempts);
    try std.testing.expectEqual(1.5, primary.scaleFactor);
    try std.testing.expectError(error.ElectrobunCoreFailure, core.getAllDisplays());
    Native.status = 1;
    const all = try core.getAllDisplays();
    defer core.allocator.free(all);
    try std.testing.expectEqualSlices(Display, &.{primary}, all);
}

test "display geometry preserves mixed scales, negative origins and snapshot indices" {
    const Native = struct {
        fn best(items: [*]const DisplayGeometry, n: u32, rect: *const DisplayRect, index: *u32) callconv(.c) u32 {
            if (n != 9 or items[8][0] != -420 or items[8][4] != 1.5 or items[8][5] != 1 or rect[0] != -400) return 5;
            index.* = 8;
            return 0;
        }
        fn pixels(display: *const DisplayGeometry, rect: *const DisplayRect, out: *DisplayRect) callconv(.c) u32 {
            out.* = .{ (rect[0] - display[0]) * display[4], rect[1], rect[2], rect[3] };
            return 0;
        }
        fn logical(display: *const DisplayGeometry, rect: *const DisplayRect, out: *DisplayRect) callconv(.c) u32 {
            out.* = .{ rect[0] / display[4] + display[0], rect[1], rect[2], rect[3] };
            return 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.best_display = Native.best;
    core.symbols.logical_to_physical = Native.pixels;
    core.symbols.physical_to_logical = Native.logical;
    const display = Display{ .id = 9, .bounds = .{ .x = -420 }, .workArea = .{}, .scaleFactor = 1.5, .isPrimary = true };
    const displays: [9]Display = @splat(display);
    const logical = Rect{ .x = -400, .width = 10.5, .height = 17 };
    try std.testing.expectEqual(8, try core.bestDisplay(&displays, logical));
    const pixels = try core.logicalToPhysical(display, logical);
    try std.testing.expectEqual(30, pixels.x);
    try std.testing.expectEqual(logical, try core.physicalToLogical(display, pixels));
}

test "system appearance keeps unknown fields distinct from false and restores failed changes" {
    const Native = struct {
        var status: u32 = 0;
        var callback: ?AppearanceCallback = null;
        var received: ?SystemAppearance = null;
        fn get(available: *u32, flags: *u32, accent: *u32) callconv(.c) u32 {
            available.* = 5;
            flags.* = 8;
            accent.* = 0xffffffff;
            return status;
        }
        fn set(next: ?AppearanceCallback) callconv(.c) u32 {
            if (status == 0) callback = next;
            return status;
        }
        fn receive(value: SystemAppearance) void {
            received = value;
        }
    };
    var core: Core = undefined;
    core.appearance_registered = false;
    core.symbols.get_system_appearance = null;
    core.symbols.set_system_appearance_change_handler = null;
    try std.testing.expectError(error.Unavailable, core.getSystemAppearance());
    try std.testing.expectError(error.Unavailable, core.setSystemAppearanceChangeHandler(Native.receive));
    core.symbols.set_system_appearance_change_handler = Native.set;
    try std.testing.expectError(error.Unavailable, core.setSystemAppearanceChangeHandler(Native.receive));
    core.symbols.get_system_appearance = Native.get;
    const snapshot = try core.getSystemAppearance();
    try std.testing.expect(snapshot.color_scheme == .light and snapshot.accent_rgba == null);
    try std.testing.expect(snapshot.high_contrast == false and snapshot.reduced_motion == null);
    try std.testing.expect(!core.appearance_registered and Native.callback == null);
    Native.status = 9;
    try std.testing.expectError(error.Closed, core.getSystemAppearance());
    try std.testing.expectError(error.Closed, core.setSystemAppearanceChangeHandler(Native.receive));
    try std.testing.expect(!core.appearance_registered and appearance_handler.load(.acquire) == null);
    Native.status = 0;
    try core.setSystemAppearanceChangeHandler(Native.receive);
    try std.testing.expect(core.appearance_registered and Native.received == null);
    Native.status = 4;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.setSystemAppearanceChangeHandler(null));
    try std.testing.expect(core.appearance_registered);
    Native.callback.?(11, 9, 0x89abcdef);
    const value = Native.received.?;
    try std.testing.expect(value.color_scheme == .dark and value.accent_rgba == 0x89abcdef);
    try std.testing.expect(value.high_contrast == null and value.reduced_motion == true);
    Native.status = 0;
    try core.setSystemAppearanceChangeHandler(null);
    try std.testing.expect(!core.appearance_registered and Native.callback == null and appearance_handler.load(.acquire) == null);
}

test "display change handler may detach during a wake and failed registrations roll back" {
    const Native = struct {
        var core: *Core = undefined;
        var attached = false;
        fn set(handler: ?DisplayChangeHandler) callconv(.c) u32 {
            attached = handler != null;
            if (handler) |wake| wake();
            return 0;
        }
        fn reject(_: ?DisplayChangeHandler) callconv(.c) u32 {
            return 9;
        }
        fn detach() callconv(.c) void {
            core.setDisplayChangeHandler(null) catch unreachable;
        }
    };
    var core: Core = undefined;
    core.display_change_registered = false;
    Native.core = &core;
    core.symbols.set_display_change_handler = Native.reject;
    try std.testing.expectError(error.Closed, core.setDisplayChangeHandler(Native.detach));
    try std.testing.expect(!core.display_change_registered);
    core.symbols.set_display_change_handler = Native.set;
    try core.setDisplayChangeHandler(Native.detach);
    try std.testing.expect(!Native.attached and !core.display_change_registered);
}

test "login items distinguish user approval from other denials and tolerate older Core" {
    const Native = struct {
        var status: u32 = 0;
        var state: u32 = 0;

        fn get(out: *u32) callconv(.c) u32 {
            out.* = state;
            return status;
        }

        fn set(enabled: bool, out: *u32) callconv(.c) u32 {
            if (status == 0) state = @intFromBool(enabled);
            return get(out);
        }
    };
    var core: Core = undefined;
    core.symbols.get_login_item = null;
    core.symbols.set_login_item = null;
    try std.testing.expectError(error.Unavailable, core.getLoginItem());
    try std.testing.expectError(error.Unavailable, core.setLoginItem(true));
    core.symbols.get_login_item = Native.get;
    core.symbols.set_login_item = Native.set;
    try std.testing.expectEqual(LoginItemState.disabled, try core.getLoginItem());
    const enabled = try core.setLoginItem(true);
    try std.testing.expect(!enabled.denied and enabled.state == .enabled);
    try std.testing.expectEqual(LoginItemState.disabled, (try core.setLoginItem(false)).state);
    Native.state = 3;
    try std.testing.expectEqual(LoginItemState.not_found, try core.getLoginItem());
    Native.state = 4;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.getLoginItem());
    Native.status = 2;
    try std.testing.expectError(error.Denied, core.setLoginItem(true));
    Native.state = 2;
    const pending = try core.setLoginItem(true);
    try std.testing.expect(pending.denied and pending.state == .requires_approval);
    try std.testing.expectError(error.Denied, core.getLoginItem());
}

test "relaunch validates before approval and calls Core only after approval" {
    const Native = struct {
        var approved: bool = false;
        var approvals: usize = 0;
        var calls: usize = 0;
        fn approve() bool {
            approvals += 1;
            return approved;
        }
        fn run(data: [*]const u8, len: u32) callconv(.c) u32 {
            calls += 1;
            if (!approved or approvals != calls + 1) return 4;
            if (!std.mem.eql(u8, data[0..len], "[\"\",\"--x\",\"--x\",\"--\",\"🐇\",\"a\\\"b\"]")) return 5;
            return if (calls == 1) 2 else 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.relaunch_approved = null;
    const args = &[_][]const u8{ "", "--x", "--x", "--", "🐇", "a\"b" };
    try std.testing.expectError(error.Unavailable, core.relaunch(args, Native.approve));
    core.symbols.relaunch_approved = Native.run;
    try std.testing.expectError(error.InvalidArgument, core.relaunch(&.{"a\x00b"}, Native.approve));
    try std.testing.expectError(error.InvalidArgument, core.relaunch(&.{"\xff"}, Native.approve));
    const many: [4097][]const u8 = @splat("");
    try std.testing.expectError(error.InvalidArgument, core.relaunch(&many, Native.approve));
    const escaped: [32768]u8 = @splat('"');
    try std.testing.expectError(error.InvalidArgument, core.relaunch(&.{&escaped}, Native.approve));
    try std.testing.expectEqual(0, Native.approvals);
    try std.testing.expectError(error.Cancelled, core.relaunch(args, Native.approve));
    try std.testing.expectEqual(0, Native.calls);
    Native.approved = true;
    try std.testing.expectError(error.Denied, core.relaunch(args, Native.approve));
    try core.relaunch(args, Native.approve);
    try std.testing.expectEqual(2, Native.calls);
}

test "Save As handles early wakes, repeated reads and cancellation without blocking" {
    const Native = struct {
        const path = if (builtin.os.tag == .windows) "C:\\docs\\🐇.md" else "/docs/🐇.md";
        const id: u64 = 0x100000001;
        var queued: u64 = 0;
        var status: u32 = 6;
        var starts: usize = 0;
        fn wake(token: u64) callconv(.c) void {
            queued = token;
        }
        fn start(window: u32, folder: [*:0]const u8, name: [*:0]const u8, extensions: [*:0]const u8, cb: ?SaveAsWakeHandler, out: *u64) callconv(.c) u32 {
            starts += 1;
            if (window != 42 or folder[0] != 0 or !std.mem.eql(u8, std.mem.span(name), "🐇.md") or
                !std.mem.eql(u8, std.mem.span(extensions), "txt,md,tar.gz")) return 5;
            if (status != 6) return 8;
            out.* = id;
            status = if (cb == null) 8 else 0;
            if (cb) |dispatch| dispatch(out.*);
            return 0;
        }
        fn read(window: u32, token: u64, bytes: ?[*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            if (window != 42 or token != id) return 6;
            if (status != 0) return status;
            if ((bytes == null) != (capacity == 0)) return 5;
            len.* = path.len;
            if (capacity < path.len) return 7;
            @memcpy(bytes.?[0..path.len], path);
            return 0;
        }
        fn cancel(window: u32, token: u64) callconv(.c) u32 {
            if (window != 42 or token != id or status == 6) return 6;
            if (status == 8) status = 3;
            return 0;
        }
        fn release(window: u32, token: u64) callconv(.c) u32 {
            if (window != 42 or token != id or status == 6) return 6;
            if (status == 8) return 8;
            status = 6;
            return 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.save_as = null;
    try std.testing.expectError(error.Unavailable, core.saveAs(42, .{}, null));
    core.symbols.save_as = Native.start;
    core.symbols.read_save_as = Native.read;
    core.symbols.cancel_save_as = Native.cancel;
    core.symbols.release_save_as = null;
    try std.testing.expectError(error.Unavailable, core.saveAs(42, .{}, null));
    core.symbols.release_save_as = Native.release;
    try std.testing.expectError(error.InvalidArgument, core.saveAs(42, .{ .filename = "a\x00b" }, null));
    try std.testing.expectError(error.InvalidArgument, core.saveAs(42, .{ .folder = "\xff" }, null));
    try std.testing.expectError(error.InvalidArgument, core.saveAs(42, .{ .extensions = "txt\x00" }, null));
    try std.testing.expectEqual(0, Native.starts);
    const options: SaveAsOptions = .{ .filename = "🐇.md", .extensions = "txt,md,tar.gz" };
    const token = try core.saveAs(42, options, Native.wake);
    try std.testing.expectEqual(Native.id, token);
    try std.testing.expectEqual(token, Native.queued);
    try std.testing.expectError(error.WouldBlock, core.saveAs(42, options, null));
    try core.cancelSaveAs(42, token);
    var len: u32 = undefined;
    var buf: [Native.path.len]u8 = undefined;
    try std.testing.expectError(error.InvalidHandle, core.readSaveAs(43, token, &buf, &len));
    try std.testing.expectEqual(0, len);
    try std.testing.expectError(error.BufferTooSmall, core.readSaveAs(42, token, &.{}, &len));
    try std.testing.expectEqual(Native.path.len, len);
    try std.testing.expectError(error.BufferTooSmall, core.readSaveAs(42, token, buf[0..2], &len));
    for (0..2) |_| {
        try core.readSaveAs(42, token, &buf, &len);
        try std.testing.expectEqualStrings(Native.path, buf[0..len]);
    }
    try core.releaseSaveAs(42, token);
    try std.testing.expectError(error.InvalidHandle, core.readSaveAs(42, token, &buf, &len));
    const pending = try core.saveAs(42, options, null);
    try std.testing.expectError(error.WouldBlock, core.readSaveAs(42, pending, &buf, &len));
    try std.testing.expectError(error.WouldBlock, core.releaseSaveAs(42, pending));
    try core.cancelSaveAs(42, pending);
    try core.cancelSaveAs(42, pending);
    try std.testing.expectError(error.Cancelled, core.readSaveAs(42, pending, &buf, &len));
    try core.releaseSaveAs(42, pending);
}

test "Save As refuses malformed or oversized Core results" {
    const Native = struct {
        fn read(_: u32, token: u64, bytes: ?[*]u8, _: u32, len: *u32) callconv(.c) u32 {
            len.* = 2;
            switch (token) {
                1 => {
                    len.* = SaveAsOptions.max_path_bytes + 1;
                    return 7;
                },
                2 => len.* = 3,
                3 => @memcpy(bytes.?[0..2], "./"),
                4 => @memcpy(bytes.?[0..2], "/\x00"),
                else => @memcpy(bytes.?[0..2], "/\xff"),
            }
            return 0;
        }
    };
    var core: Core = undefined;
    core.symbols.read_save_as = Native.read;
    var buf: [2]u8 = undefined;
    for (1..6) |token| {
        var len: u32 = 99;
        try std.testing.expectError(error.ElectrobunCoreFailure, core.readSaveAs(1, token, &buf, &len));
        try std.testing.expectEqual(0, len);
    }
}

test "file drops use view-scoped wakes, consume on success and reject malformed metadata" {
    const Native = struct {
        const path = if (builtin.os.tag == .windows) "C:\\docs\\🐇.md" else "/docs/🐇.md";
        var registered = false;
        var queued: u32 = 0;
        var pending = true;
        var action: u32 = 2;
        var x: f64 = 12.5;

        fn wake(view: u32) callconv(.c) void {
            queued = view;
        }
        fn set(view: u32, mask: u32, callback: ?FileDropWakeHandler) callconv(.c) u32 {
            if (view != 17 or (mask != 3 and mask != 0)) return 5;
            registered = mask != 0;
            if (callback) |dispatch| dispatch(view);
            return 0;
        }
        fn read(view: u32, bytes: ?[*]u8, cap: u32, len: *u32, out_x: *f64, out_y: *f64, out_action: *u32) callconv(.c) u32 {
            if (!registered or view != 17) return 6;
            if (!pending) return 8;
            if ((cap == 0) != (bytes == null)) return 5;
            len.* = path.len;
            if (cap < path.len) return 7;
            @memcpy(bytes.?[0..path.len], path);
            out_x.* = x;
            out_y.* = -2.25;
            out_action.* = action;
            pending = false;
            return 0;
        }
    };
    var core: Core = undefined;
    core.symbols.set_file_drop = Native.set;
    core.symbols.read_file_drop = null;
    try std.testing.expectError(error.Unavailable, core.setFileDrop(17, .copy_or_link, Native.wake));
    core.symbols.read_file_drop = Native.read;
    try std.testing.expectError(error.InvalidArgument, core.setFileDrop(17, .none, Native.wake));
    try core.setFileDrop(17, .copy_or_link, Native.wake);
    try std.testing.expectEqual(17, Native.queued);
    var len: u32 = 0;
    var buf: [Native.path.len]u8 = undefined;
    try std.testing.expectError(error.InvalidHandle, core.readFileDrop(18, &buf, &len));
    try std.testing.expectError(error.BufferTooSmall, core.readFileDrop(17, &.{}, &len));
    try std.testing.expectEqual(buf.len, len);
    try std.testing.expectError(error.BufferTooSmall, core.readFileDrop(17, buf[0..1], &len));
    const event = try core.readFileDrop(17, &buf, &len);
    try std.testing.expectEqualStrings(Native.path, buf[0..len]);
    try std.testing.expect(event.action == .link and event.x == 12.5 and event.y == -2.25);
    try std.testing.expectError(error.WouldBlock, core.readFileDrop(17, &buf, &len));
    Native.pending = true;
    Native.action = 3;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.readFileDrop(17, &buf, &len));
    try std.testing.expectEqual(0, len);
    Native.pending = true;
    Native.action = 1;
    Native.x = std.math.nan(f64);
    try std.testing.expectError(error.ElectrobunCoreFailure, core.readFileDrop(17, &buf, &len));
    try std.testing.expectEqual(0, len);
    try core.setFileDrop(17, .none, null);
    try std.testing.expectError(error.InvalidHandle, core.readFileDrop(17, &buf, &len));
}

test "outgoing drag validates the batch before dispatch and supports release while pending" {
    const Native = struct {
        const paths = if (builtin.os.tag == .windows) [_][]const u8{ "C:\\first file", "C:\\🐇" } else [_][]const u8{ "/first file", "/🐇" };
        const id: u64 = 0x100000005;
        var queued: u64 = 0;
        var status: u32 = 6;
        var starts: usize = 0;
        var action: u32 = 1;
        fn wake(token: u64) callconv(.c) void {
            queued = token;
        }
        fn start(view: u32, files: [*]const [*:0]const u8, count: u32, mask: u32, callback: ?DragFilesWakeHandler, token: *u64) callconv(.c) u32 {
            starts += 1;
            if (view != 27 or count != paths.len or mask != 1) return 5;
            for (paths, 0..) |path, i| {
                if (!std.mem.eql(u8, std.mem.span(files[i]), path)) return 5;
            }
            if (status == 2) return 2;
            token.* = id;
            status = if (callback == null) 8 else 0;
            if (callback) |dispatch| dispatch(id);
            return 0;
        }
        fn read(view: u32, token: u64, out: *u32) callconv(.c) u32 {
            if (view != 27 or token != id) return 6;
            if (status == 0) out.* = action;
            return status;
        }
        fn release(view: u32, token: u64) callconv(.c) u32 {
            if (view != 27 or token != id or status == 6) return 6;
            status = 6;
            return 0;
        }
    };
    var core: Core = undefined;
    core.allocator = std.testing.allocator;
    core.symbols.drag_files = Native.start;
    core.symbols.read_drag_files = Native.read;
    core.symbols.release_drag_files = null;
    try std.testing.expectError(error.Unavailable, core.dragFiles(27, &Native.paths, .copy, null));
    core.symbols.release_drag_files = Native.release;
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &Native.paths, .none, null));
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &.{}, .copy, null));
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &.{"relative"}, .copy, null));
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &.{"/a\x00b"}, .copy, null));
    const many: [65][]const u8 = @splat(Native.paths[0]);
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &many, .copy, null));
    const large = try std.testing.allocator.alloc(u8, FileDrop.max_path_bytes + 1);
    defer std.testing.allocator.free(large);
    @memset(large, 'a');
    @memcpy(large[0..Native.paths[0].len], Native.paths[0]);
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &.{large}, .copy, null));
    const batch: [9][]const u8 = @splat(large[0..FileDrop.max_path_bytes]);
    try std.testing.expectError(error.InvalidArgument, core.dragFiles(27, &batch, .copy, null));
    try std.testing.expectEqual(0, Native.starts);
    Native.status = 2;
    try std.testing.expectError(error.Denied, core.dragFiles(27, &Native.paths, .copy, Native.wake));
    try std.testing.expectEqual(0, Native.queued);
    Native.status = 6;
    const token = try core.dragFiles(27, &Native.paths, .copy, Native.wake);
    try std.testing.expectEqual(Native.id, token);
    try std.testing.expectEqual(token, Native.queued);
    try std.testing.expectError(error.InvalidHandle, core.readDragFiles(28, token));
    for (0..2) |_| try std.testing.expectEqual(FileDragAction.copy, try core.readDragFiles(27, token));
    Native.action = 3;
    try std.testing.expectError(error.ElectrobunCoreFailure, core.readDragFiles(27, token));
    try core.releaseDragFiles(27, token);
    try std.testing.expectError(error.InvalidHandle, core.readDragFiles(27, token));
    const pending = try core.dragFiles(27, &Native.paths, .copy, null);
    try std.testing.expectError(error.WouldBlock, core.readDragFiles(27, pending));
    try core.releaseDragFiles(27, pending);
    try std.testing.expectError(error.InvalidHandle, core.releaseDragFiles(27, pending));
    const cancelled = try core.dragFiles(27, &Native.paths, .copy, null);
    Native.status = 3;
    try std.testing.expectError(error.Cancelled, core.readDragFiles(27, cancelled));
    try core.releaseDragFiles(27, cancelled);
}

test "strict webview policy installs before navigation and removes on failure without fallback" {
    const Native = struct {
        var created: u32 = 0;
        var installed: u32 = 0;
        var loaded: u32 = 0;
        var removed: u32 = 0;
        var status: u32 = 0;
        var fail_load = false;
        fn protocols(views: bool, app: bool) callconv(.c) void {
            std.debug.assert(!views and !app);
        }
        fn create(_: u32, _: u32, _: [*:0]const u8, url: [*:0]const u8, _: f64, _: f64, _: f64, _: f64, _: bool, _: [*:0]const u8, _: ?DecideNavigationHandler, event: ?WebviewEventHandler, public: ?WebviewPostMessageHandler, host: ?WebviewPostMessageHandler, internal: ?WebviewPostMessageHandler, key: [*:0]const u8, preload: [*:0]const u8, _: [*:0]const u8, sandbox: bool, _: bool, _: bool, _: bool) callconv(.c) u32 {
            std.debug.assert(sandbox and url[0] == 0 and preload[0] == 0 and key[0] != 0);
            std.debug.assert(event == null and public == null and host == null and internal == null);
            created += 1;
            return created;
        }
        fn configure(id: u32, json: [*:0]const u8, handler: ?WebviewRequestWakeHandler) callconv(.c) u32 {
            std.debug.assert(id == created);
            if (handler) |dispatch| {
                std.debug.assert(dispatch == wake);
                std.debug.assert(std.mem.eql(u8, std.mem.span(json),
                    \\{"origin":"https://app.example","methods":["getTheme"],"grants":["camera"]}
                ));
            } else std.debug.assert(std.mem.eql(u8, std.mem.span(json),
                \\{"origin":"https://app.example","methods":[],"grants":["camera"]}
            ));
            installed = id;
            return status;
        }
        fn load(id: u32, url: [*:0]const u8) callconv(.c) void {
            std.debug.assert(id == installed and status == 0);
            std.debug.assert(std.mem.eql(u8, std.mem.span(url), "https://app.example/home"));
            loaded += 1;
        }
        fn remove(id: u32) callconv(.c) void {
            std.debug.assert(id == created);
            removed += 1;
        }
        fn lastError() callconv(.c) [*:0]const u8 {
            return if (fail_load) "load failed" else "";
        }
        fn wake(_: u32) callconv(.c) void {}
        fn read(_: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            return 8;
        }
        fn reply(_: u32, _: u64, _: bool, _: [*:0]const u8) callconv(.c) u32 {
            return 6;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.configure_webview_policy = null;
    core.symbols.read_webview_request = null;
    core.symbols.reply_webview_request = null;
    core.symbols.set_next_webview_allowed_protocols = Native.protocols;
    core.symbols.create_webview = Native.create;
    core.symbols.load_url_in_webview = Native.load;
    core.symbols.webview_remove = Native.remove;
    core.symbols.last_error = Native.lastError;
    const options: PolicyWebviewOptions = .{
        .window_id = 42,
        .url = "https://app.example/home",
        .policy = .{ .origin = "https://app.example", .grants = &.{.camera} },
    };
    try t.expectError(error.Unavailable, core.createPolicyWebview(options));
    core.symbols.configure_webview_policy = Native.configure;
    var rpc = options;
    rpc.policy.methods = &.{"getTheme"};
    try t.expectError(error.InvalidArgument, core.createPolicyWebview(rpc));
    rpc.wake = Native.wake;
    try t.expectError(error.Unavailable, core.createPolicyWebview(rpc));
    rpc.url = "https://app.example\x00bad";
    rpc.policy.methods = &.{};
    try t.expectError(error.InvalidArgument, core.createPolicyWebview(rpc));
    try t.expectEqual(0, Native.created);
    Native.status = 1;
    try t.expectError(error.Unavailable, core.createPolicyWebview(options));
    try t.expectEqual(1, Native.removed);
    try t.expectEqual(0, Native.loaded);
    Native.status = 0;
    Native.fail_load = true;
    try t.expectError(error.ElectrobunCoreFailure, core.createPolicyWebview(options));
    try t.expectEqual(2, Native.removed);
    Native.fail_load = false;
    try t.expectEqual(3, try core.createPolicyWebview(options));
    try t.expectEqual(2, Native.loaded);
    try t.expectEqual(2, Native.removed);
    try core.removeWebview(3);
    core.symbols.read_webview_request = Native.read;
    core.symbols.reply_webview_request = Native.reply;
    rpc.url = "";
    rpc.policy.methods = &.{"getTheme"};
    try t.expectEqual(4, try core.createPolicyWebview(rpc));
    try t.expectEqual(2, Native.loaded);
    try core.removeWebview(4);
}

test "strict webview policy requests own nested data and preserve receipt identity" {
    const Native = struct {
        var replied = false;
        fn read(id: u32, dst: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            const body =
                \\{"webviewId":15,"requestId":9007199254740991,"documentEpoch":17,"origin":"views://app","method":"getTheme","params":{"name":"dark"}}
            ;
            if (id == 0) return 8;
            len.* = 65536;
            if (capacity < len.*) return 7;
            @memcpy(dst[0..body.len], body);
            @memset(dst[body.len..len.*], ' ');
            return 0;
        }
        fn reply(id: u32, request: u64, ok: bool, result: [*:0]const u8) callconv(.c) u32 {
            std.debug.assert(id == 15 and request == 9007199254740991 and ok);
            std.debug.assert(std.mem.eql(u8, std.mem.span(result), "true"));
            if (replied) return 6;
            replied = true;
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.read_webview_request = Native.read;
    core.symbols.reply_webview_request = Native.reply;
    try t.expectError(error.WouldBlock, core.readWebviewRequest(0));
    try t.expectError(error.ElectrobunCoreFailure, core.readWebviewRequest(14));
    const parsed = try core.readWebviewRequest(15);
    defer parsed.deinit();
    const req = parsed.value;
    try t.expectEqualStrings("dark", req.params.object.get("name").?.string);
    try t.expectEqualStrings("getTheme", req.method);
    try t.expectEqual(17, req.documentEpoch);
    try t.expectError(error.InvalidArgument, core.replyWebviewRequest(15, req.requestId, true, "true\x00false"));
    try core.replyWebviewRequest(15, req.requestId, true, "true");
    try t.expectError(error.InvalidHandle, core.replyWebviewRequest(15, req.requestId, true, "true"));
}

test "multi-format clipboard publishes once and releases file lists on allocation failures" {
    const Native = struct {
        const path = if (builtin.os.tag == .windows) "C:/docs/ñ,1" else "/docs/ñ,1";
        const json = "[\"" ++ path ++ "\"]";
        const png = png_signature ++ "\x00\x01"; // opaque transport fixture
        var calls: usize = 0;
        var status: u32 = 0;

        fn write(text: ?[*:0]const u8, html: ?[*:0]const u8, image: ?[*]const u8, len: u32, files: ?[*]const [*:0]const u8, count: u32) callconv(.c) u32 {
            calls += 1;
            if (html == null) {
                std.debug.assert(text.?[0] == 0 and image == null and len == 0 and files == null and count == 0);
                return 0;
            }
            std.debug.assert(text.?[0] == 0 and std.mem.eql(u8, std.mem.span(html.?), "<br>"));
            std.debug.assert(std.mem.eql(u8, image.?[0..len], png));
            std.debug.assert(count == 1 and std.mem.eql(u8, std.mem.span(files.?[0]), path));
            return status;
        }

        fn read(format: u32, dst: ?[*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            std.debug.assert(format == 8);
            len.* = json.len;
            if (capacity < json.len) return 7;
            @memcpy(dst.?[0..json.len], json);
            return 0;
        }

        fn exercise(a: std.mem.Allocator) !void {
            var core: Core = undefined;
            core.allocator = a;
            core.symbols.write_clipboard = write;
            core.symbols.read_clipboard = read;
            calls = 0;
            try core.writeClipboard(.{ .text = "", .html = "<br>", .png = png, .files = &.{path} });
            try std.testing.expectEqual(1, calls);
            const paths = try core.readClipboardFiles();
            defer releaseDialogPaths(a, paths);
            try std.testing.expectEqual(1, paths.len);
            try std.testing.expectEqualStrings(path, paths[0]);
        }
    };
    const t = std.testing;
    try t.checkAllAllocationFailures(t.allocator, Native.exercise, .{});
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.write_clipboard = null;
    core.symbols.read_clipboard = null;
    try t.expectError(error.Unavailable, core.writeClipboard(.{ .text = "" }));
    try t.expectError(error.Unavailable, core.readClipboard(.text));
    core.symbols.write_clipboard = Native.write;
    Native.calls = 0;
    for ([_]ClipboardContent{
        .{},                .{ .html = "<br>" },          .{ .text = "a\x00b" }, .{ .text = "", .html = "\xff" },
        .{ .files = &.{} }, .{ .files = &.{"relative"} }, .{ .png = "abc" },
    }) |invalid| try t.expectError(error.InvalidArgument, core.writeClipboard(invalid));
    try t.expectEqual(0, Native.calls);
    try core.writeClipboard(.{ .text = "" });
    try t.expectEqual(1, Native.calls);
    Native.calls = 0;
    Native.status = 2;
    try t.expectError(error.Denied, core.writeClipboard(.{ .text = "", .html = "<br>", .png = Native.png, .files = &.{Native.path} }));
    try t.expectEqual(1, Native.calls);
}

test "multi-format clipboard bounds retries, handles shrinking snapshots and rejects corrupt results" {
    const Native = struct {
        var mode: enum { grow, empty, changed, unavailable, oversized, malformed, files } = .grow;
        var calls: usize = 0;
        fn read(format: u32, dst: ?[*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            calls += 1;
            std.debug.assert((capacity == 0) == (dst == null));
            switch (mode) {
                .grow => {
                    std.debug.assert(format == 2);
                    len.* = switch (capacity) {
                        0 => 1,
                        1 => 32,
                        else => 4,
                    };
                    if (capacity < len.*) return 7;
                    @memcpy(dst.?[0..4], "<br>");
                    return 0;
                },
                .empty => {
                    std.debug.assert(format == 1);
                    len.* = 0;
                    return 0;
                },
                .changed => {
                    len.* = capacity + 1;
                    return 7;
                },
                .unavailable => {
                    len.* = 10;
                    return if (capacity == 0) 7 else 1;
                },
                .oversized => {
                    len.* = ClipboardFormat.png.maxBytes() + 1;
                    return 7;
                },
                .malformed => {
                    len.* = 2;
                    return if (capacity == 0) 7 else 0;
                },
                .files => {
                    const invalid = "[\"relative\"]";
                    len.* = invalid.len;
                    if (capacity == 0) return 7;
                    @memcpy(dst.?[0..invalid.len], invalid);
                    return 0;
                },
            }
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.read_clipboard = Native.read;
    const html = try core.readClipboard(.html);
    defer t.allocator.free(html);
    try t.expectEqualStrings("<br>", html);
    try t.expectEqual(3, Native.calls);
    Native.mode = .empty;
    const empty = try core.readClipboard(.text);
    defer t.allocator.free(empty);
    try t.expectEqual(0, empty.len);
    Native.calls = 0;
    Native.mode = .changed;
    try t.expectError(error.ClipboardChanged, core.readClipboard(.png));
    try t.expectEqual(3, Native.calls);
    Native.mode = .unavailable;
    try t.expectError(error.Unavailable, core.readClipboard(.html));
    Native.mode = .oversized;
    try t.expectError(error.ElectrobunCoreFailure, core.readClipboard(.png));
    Native.mode = .malformed;
    try t.expectError(error.ElectrobunCoreFailure, core.readClipboard(.png));
    Native.mode = .files;
    try t.expectError(error.ElectrobunCoreFailure, core.readClipboardFiles());
}

test "secret reads are single-shot and wipe every scratch byte even when allocation fails" {
    const Stub = struct {
        var calls: usize = 0;
        var length: u32 = 3;
        var code: u32 = 0;
        fn call(op: u32, key: [*]const u8, key_len: u32, dst: ?[*]u8, capacity: u32, used: *u32) callconv(.c) u32 {
            std.debug.assert(op == 1 and capacity == 2048 and used.* == 0);
            std.debug.assert(std.mem.eql(u8, key[0..key_len], "fixture"));
            calls += 1;
            @memset(dst.?[0..capacity], 0xad);
            dst.?[1] = 0;
            used.* = length;
            return code;
        }
    };
    const t = std.testing;
    var scratch: Secret.Buffer = undefined;
    var core: Core = undefined;
    core.allocator = t.allocator;
    const bytes = try Secret.read(Stub.call, "fixture", &scratch, t.allocator);
    defer core.freeSecret(bytes);
    try t.expectEqual(1, Stub.calls);
    try t.expect(std.mem.eql(u8, bytes, &.{ 0xad, 0, 0xad }));
    try t.expect(std.mem.allEqual(u8, &scratch, 0));

    Stub.length = 2048;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, Secret.read(Stub.call, "fixture", &scratch, failing.allocator()));
    try t.expect(std.mem.allEqual(u8, &scratch, 0));
    for ([_]u32{ 0, 2049 }) |len| {
        Stub.length = len;
        try t.expectError(error.ElectrobunCoreFailure, Secret.read(Stub.call, "fixture", &scratch, t.allocator));
        try t.expect(std.mem.allEqual(u8, &scratch, 0));
    }
    Stub.length = 0;
    const codes = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 999 };
    const errors = [_]anyerror{ error.Unavailable, error.Denied, error.Cancelled, error.ElectrobunCoreFailure, error.InvalidArgument, error.ElectrobunCoreFailure, error.ElectrobunCoreFailure, error.WouldBlock, error.ElectrobunCoreFailure, error.NotFound, error.Locked, error.ElectrobunCoreFailure };
    for (codes, errors) |code, expected| {
        Stub.code = code;
        try t.expectError(expected, Secret.read(Stub.call, "fixture", &scratch, t.allocator));
        try t.expect(std.mem.allEqual(u8, &scratch, 0));
    }
    try t.expectEqual(4 + codes.len, Stub.calls);
    try t.expectError(error.Unavailable, Secret.read(null, "fixture", &scratch, t.allocator));
}

test "secret writes borrow disjoint binary buffers and deletion sends no data" {
    const Stub = struct {
        var calls: usize = 0;
        fn call(op: u32, key: [*]const u8, key_len: u32, data: ?[*]u8, len: u32, used: *u32) callconv(.c) u32 {
            calls += 1;
            std.debug.assert(used.* == 0 and std.mem.eql(u8, key[0..key_len], "ñ"));
            if (op == 2) {
                std.debug.assert(@intFromPtr(key) != @intFromPtr(data.?));
                std.debug.assert(std.mem.eql(u8, data.?[0..len], "ñ\x00\xff"));
                return 0;
            }
            std.debug.assert(op == 3 and data == null and len == 0);
            return 10;
        }
    };
    const t = std.testing;
    var value = "ñ\x00\xff".*;
    var too_long: [2049]u8 = @splat('x');
    for ([_][]const u8{ "", "a\x00b", "\xff", too_long[0..257] }) |key|
        try t.expectError(error.InvalidArgument, Secret.invoke(Stub.call, .set, key, &value));
    try t.expectError(error.InvalidArgument, Secret.invoke(Stub.call, .set, "ñ", &.{}));
    try t.expectError(error.InvalidArgument, Secret.invoke(Stub.call, .set, "ñ", &too_long));
    try t.expectEqual(0, Stub.calls);
    try t.expectEqual(0, try Secret.invoke(Stub.call, .set, value[0..2], &value));
    try t.expectError(error.NotFound, Secret.invoke(Stub.call, .delete, "ñ", null));
    try t.expectEqual(2, Stub.calls);
}

test "webview output validates destinations and page settings before asynchronous dispatch" {
    const Stub = struct {
        const pdf = if (builtin.os.tag == .windows) "C:/docs/🐇.PDF" else "/docs/🐇.PDF";
        const png = if (builtin.os.tag == .windows) "C:/docs/a.png" else "/docs/a.png";
        const handle = 0xfedcba9876543210;
        const page: WebviewPageSettings = .{ .width = 612, .height = 792, .marginTop = 18, .marginRight = 20, .marginBottom = 22, .marginLeft = 24 };
        var starts: usize = 0;
        var wakes: usize = 0;
        var state: u32 = 8;
        fn query(id: u32, flags: *u32) callconv(.c) u32 {
            if (id != 7) return 6;
            flags.* = 1 | 2 | 16 | 32;
            return 0;
        }
        fn wake(token: u64) callconv(.c) void {
            std.debug.assert(token == handle);
            wakes += 1;
        }
        var current: u64 = 0xfedcba9876543211;
        fn capture(id: u32, out: *u64) callconv(.c) u32 {
            if (id != 7) return 8;
            out.* = current;
            return 0;
        }
        fn guarded(id: u32, ticket: u64, kind: u32, path: ?[*:0]const u8, json: ?[*:0]const u8, callback: ?WebviewOutputWakeHandler, token: *u64) callconv(.c) u32 {
            if (ticket != current) return 3;
            return start(id, kind, path, json, callback, token);
        }
        fn start(id: u32, kind: u32, path: ?[*:0]const u8, json: ?[*:0]const u8, callback: ?WebviewOutputWakeHandler, token: *u64) callconv(.c) u32 {
            std.debug.assert(id == 7);
            starts += 1;
            switch (kind) {
                1 => {
                    std.debug.assert(path == null and json == null);
                    return 2;
                },
                2 => {
                    std.debug.assert(std.mem.eql(u8, pdf, std.mem.span(path.?)));
                    const settings = std.json.parseFromSlice(WebviewPageSettings, std.testing.allocator, std.mem.span(json.?), .{}) catch unreachable;
                    defer settings.deinit();
                    std.debug.assert(std.meta.eql(page, settings.value));
                },
                4 => {
                    std.debug.assert(std.mem.eql(u8, png, std.mem.span(path.?)) and json == null);
                    return 1;
                },
                else => unreachable,
            }
            token.* = handle;
            callback.?(handle);
            return 0;
        }
        fn read(id: u32, token: u64) callconv(.c) u32 {
            return if (id == 7 and token == handle) state else 6;
        }
        fn cancel(id: u32, token: u64) callconv(.c) u32 {
            std.debug.assert(id == 7 and token == handle);
            state = 3;
            return 0;
        }
        fn release(id: u32, token: u64) callconv(.c) u32 {
            std.debug.assert(id == 7 and token == handle);
            if (state == 8) return 8;
            state = 6;
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.webview_output_capabilities = null;
    try t.expectError(error.Unavailable, core.webviewOutputCapabilities(7));
    core.symbols.webview_output_capabilities = Stub.query;
    const caps = try core.webviewOutputCapabilities(7);
    try t.expect(caps.print and caps.pdf and caps.print_dialog_only and caps.pdf_settings and !caps.print_settings and !caps.snapshot);
    try t.expectError(error.InvalidHandle, core.webviewOutputCapabilities(8));
    core.symbols.start_webview_output = Stub.start;
    core.symbols.read_webview_output = Stub.read;
    core.symbols.cancel_webview_output = Stub.cancel;
    core.symbols.release_webview_output = null;
    const options: WebviewOutputOptions = .{ .kind = .pdf, .path = Stub.pdf, .settings = Stub.page };
    try t.expectError(error.Unavailable, core.startWebviewOutput(7, options, null));
    core.symbols.release_webview_output = Stub.release;
    for ([_]WebviewOutputOptions{
        .{ .kind = .pdf },                                               .{ .kind = .pdf, .path = "relative.pdf" },
        .{ .kind = .print, .path = Stub.pdf },                           .{ .kind = .snapshot, .path = Stub.pdf },
        .{ .kind = .snapshot, .path = Stub.png, .settings = Stub.page }, .{ .kind = .pdf, .path = Stub.pdf ++ "\x00.pdf" },
    }) |invalid| try t.expectError(error.InvalidArgument, core.startWebviewOutput(7, invalid, null));
    for ([_]f64{ -1, 588, std.math.nan(f64), std.math.inf(f64) }) |margin| {
        var invalid = options;
        invalid.settings.?.marginRight = margin;
        try t.expectError(error.InvalidArgument, core.startWebviewOutput(7, invalid, null));
    }
    try t.expectEqual(0, Stub.starts);
    try t.expectError(error.Denied, core.startWebviewOutput(7, .{ .kind = .print }, null));
    try t.expectError(error.Unavailable, core.startWebviewOutput(7, .{ .kind = .snapshot, .path = Stub.png }, null));
    const token = try core.startWebviewOutput(7, options, Stub.wake);
    try t.expectEqual(Stub.handle, token);
    try t.expectEqual(1, Stub.wakes);
    try t.expectError(error.WouldBlock, core.readWebviewOutput(7, token));
    try t.expectError(error.WouldBlock, core.releaseWebviewOutput(7, token));
    try core.cancelWebviewOutput(7, token);
    try t.expectError(error.Cancelled, core.readWebviewOutput(7, token));
    try core.releaseWebviewOutput(7, token);
    try t.expectError(error.InvalidHandle, core.readWebviewOutput(7, token));

    core.symbols.get_webview_output_document = Stub.capture;
    core.symbols.start_webview_output_for_document = null;
    try t.expectError(error.Unavailable, core.getWebviewOutputDocument(7));
    try t.expectError(error.Unavailable, core.startWebviewOutputForDocument(7, 1, options, Stub.wake));
    core.symbols.start_webview_output_for_document = Stub.guarded;
    core.symbols.get_webview_output_document = null;
    try t.expectError(error.Unavailable, core.startWebviewOutputForDocument(7, 1, options, Stub.wake));
    core.symbols.get_webview_output_document = Stub.capture;
    try t.expectError(error.WouldBlock, core.getWebviewOutputDocument(8));
    try t.expectError(error.InvalidArgument, core.startWebviewOutputForDocument(7, 0, options, Stub.wake));
    const document = try core.getWebviewOutputDocument(7);
    try t.expectEqual(Stub.current, document);
    Stub.current += 1;
    try t.expectError(error.Cancelled, core.startWebviewOutputForDocument(7, document, options, Stub.wake));
    try t.expectEqual(1, Stub.wakes);
    const next = try core.getWebviewOutputDocument(7);
    try t.expectError(error.InvalidArgument, core.startWebviewOutputForDocument(7, next, .{ .kind = .pdf }, Stub.wake));
    Stub.state = 0;
    const guarded = try core.startWebviewOutputForDocument(7, next, options, Stub.wake);
    try t.expectEqual(2, Stub.wakes);
    try core.readWebviewOutput(7, guarded);
    try core.releaseWebviewOutput(7, guarded);
    Stub.current = 0;
    try t.expectError(error.ElectrobunCoreFailure, core.getWebviewOutputDocument(7));
}

test "webview download opt-in requires the complete API and only accepts explicit host paths" {
    const Stub = struct {
        const path = if (builtin.os.tag == .windows) "C:/docs/report.bin" else "/docs/report.bin";
        var wakes: usize = 0;
        var calls: usize = 0;
        fn wake(view: u32) callconv(.c) void {
            std.debug.assert(view == 17);
            wakes += 1;
        }
        fn configure(view: u32, handler: WebviewDownloadWakeHandler) callconv(.c) u32 {
            handler(view);
            return 0;
        }
        fn control(view: u32, id: u32, action: u32, destination: ?[*:0]const u8) callconv(.c) u32 {
            std.debug.assert(view == 17 and id == 25);
            calls += 1;
            if (action == 1) {
                std.debug.assert(std.mem.eql(u8, std.mem.span(destination.?), path));
                return 2;
            }
            std.debug.assert(destination == null);
            return switch (action) {
                2 => 0,
                3 => 1,
                4 => 9,
                else => unreachable,
            };
        }
        fn read(_: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            return 8;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.configure_webview_downloads = null;
    core.symbols.read_webview_download = Stub.read;
    core.symbols.control_webview_download = null;
    try t.expectError(error.Unavailable, core.configureWebviewDownloads(17, Stub.wake));
    core.symbols.configure_webview_downloads = Stub.configure;
    try t.expectError(error.Unavailable, core.configureWebviewDownloads(17, Stub.wake));
    try t.expectEqual(0, Stub.wakes);
    core.symbols.control_webview_download = Stub.control;
    try core.configureWebviewDownloads(17, Stub.wake);
    try t.expectEqual(1, Stub.wakes);
    try t.expectError(error.WouldBlock, core.readWebviewDownload(17));
    for ([_]?[]const u8{ null, "", "../path", Stub.path ++ "\x00ignored" }) |invalid|
        try t.expectError(error.InvalidArgument, core.controlWebviewDownload(17, 25, .accept, invalid));
    try t.expectError(error.InvalidArgument, core.controlWebviewDownload(17, 0, .cancel, null));
    try t.expectError(error.InvalidArgument, core.controlWebviewDownload(17, 25, .cancel, Stub.path));
    try t.expectEqual(0, Stub.calls);
    try t.expectError(error.Denied, core.controlWebviewDownload(17, 25, .accept, Stub.path));
    try t.expectError(error.Unavailable, core.controlWebviewDownload(17, 25, .pause, null));
    try t.expectError(error.Closed, core.controlWebviewDownload(17, 25, .@"resume", null));
    try core.controlWebviewDownload(17, 25, .cancel, null);
    try t.expectEqual(4, Stub.calls);
}

test "webview download events own large payloads and validate view and destination" {
    const Stub = struct {
        const path = if (builtin.os.tag == .windows) "C:/docs/report.bin" else "/docs/report.bin";
        var phase: WebviewDownloadPhase = .requested;
        var destination: []const u8 = "";
        fn read(_: u32, dst: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            len.* = WebviewDownload.max_bytes;
            if (capacity < len.*) return 7;
            var writer = std.Io.Writer.fixed(dst[0..capacity]);
            std.json.Stringify.value(.{
                .webviewId = 17,
                .downloadId = 25,
                .phase = phase,
                .canPause = false,
                .canResume = phase == .paused,
                .receivedBytes = @as(i64, 9_007_199_254_740_993),
                .totalBytes = -1,
                .url = "",
                .filename = "../unsafe",
                .destinationPath = destination,
                .errorMessage = "",
            }, .{}, &writer) catch unreachable;
            @memset(dst[writer.end..capacity], ' ');
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.read_webview_download = Stub.read;
    try t.expectError(error.ElectrobunCoreFailure, core.readWebviewDownload(18));
    const request = try core.readWebviewDownload(17);
    defer request.deinit();
    Stub.phase = .paused;
    const paused = try core.readWebviewDownload(17);
    defer paused.deinit();
    try t.expect(paused.value.canResume);
    try t.expectEqual(-1, paused.value.totalBytes);
    try t.expectEqual(9_007_199_254_740_993, paused.value.receivedBytes);
    Stub.phase = .completed;
    try t.expectError(error.ElectrobunCoreFailure, core.readWebviewDownload(17));
    Stub.destination = Stub.path;
    const completed = try core.readWebviewDownload(17);
    defer completed.deinit();
    try t.expectEqualStrings(Stub.path, completed.value.destinationPath);
    try t.expectEqualStrings("../unsafe", request.value.filename);
}

test "power snapshots preserve unknown fields and owned observers detach on teardown" {
    const Stub = struct {
        var callback: ?PowerCallback = null;
        var status: u32 = 0;
        var event: ?PowerEvent = null;
        var snapshot: PowerState = undefined;
        var percent: u32 = 0;
        fn get(available: *u32, flags: *u32, level: *u32) callconv(.c) u32 {
            available.* = 1 | 8 | 16 | 32;
            flags.* = 16;
            level.* = percent;
            return 0;
        }
        fn install(handler: ?PowerCallback) callconv(.c) u32 {
            if (status == 0) callback = handler;
            return status;
        }
        fn receive(kind: PowerEvent, state: PowerState) void {
            event = kind;
            snapshot = state;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.power_registered = false;
    core.used_inhibitors = .init(false);
    core.symbols.get_power_state = null;
    core.symbols.set_power_event_handler = Stub.install;
    defer power_handler.store(null, .release);
    try t.expectError(error.Unavailable, core.setPowerEventHandler(Stub.receive));
    core.symbols.get_power_state = Stub.get;
    Stub.status = 9;
    try t.expectError(error.Closed, core.setPowerEventHandler(Stub.receive));
    try t.expect(!core.power_registered and power_handler.load(.acquire) == null);
    Stub.status = 0;
    try core.setPowerEventHandler(Stub.receive);
    try t.expect(Stub.event == null);
    const state = try core.getPowerState();
    try t.expect(state.external_power == false and state.battery_percent == 0 and state.locked == true);
    try t.expect(state.battery_present == null and state.charging == null and state.sleep_notifications);
    Stub.percent = 101;
    try t.expectError(error.ElectrobunCoreFailure, core.getPowerState());
    Stub.callback.?(1, 0, 0, 0);
    try t.expect(Stub.event == .will_sleep and Stub.snapshot.battery_percent == null);
    Stub.status = 4;
    try t.expectError(error.ElectrobunCoreFailure, core.setPowerEventHandler(null));
    Stub.callback.?(2, 2 | 4 | 8, 2, 90);
    try t.expect(Stub.event == .did_wake and Stub.snapshot.battery_present == true and Stub.snapshot.charging == false);
    try t.expect(Stub.snapshot.battery_percent == 90 and Stub.snapshot.locked == null);
    Stub.status = 0;
    core.closePower();
    try t.expect(!core.power_registered and Stub.callback == null and power_handler.load(.acquire) == null);
}

test "idle sleep tokens require cleanup support and preserve 64 bits" {
    const Stub = struct {
        const handle = 0xfedcba9876543210;
        var acquired = false;
        var cleanups: usize = 0;
        fn acquire(kind: u32, reason: [*:0]const u8, token: *u64) callconv(.c) u32 {
            if (kind == 1) return 2;
            std.debug.assert(kind == 2 and std.mem.eql(u8, std.mem.span(reason), "Présentation"));
            token.* = handle;
            acquired = true;
            return 0;
        }
        fn release(token: u64) callconv(.c) u32 {
            if (!acquired or token != handle) return 6;
            acquired = false;
            return 0;
        }
        fn releaseAll() callconv(.c) u32 {
            acquired = false;
            cleanups += 1;
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.power_registered = false;
    core.used_inhibitors = .init(false);
    core.symbols.acquire_sleep_inhibitor = Stub.acquire;
    core.symbols.release_sleep_inhibitor = Stub.release;
    core.symbols.release_all_sleep_inhibitors = null;
    try t.expectError(error.Unavailable, core.acquireSleepInhibitor(.display, "Présentation"));
    core.symbols.release_all_sleep_inhibitors = Stub.releaseAll;
    for ([_][]const u8{ "", "a\x00b", "\xff", &@as([256]u8, @splat('a')) }) |invalid|
        try t.expectError(error.InvalidArgument, core.acquireSleepInhibitor(.display, invalid));
    try t.expectError(error.Denied, core.acquireSleepInhibitor(.system, "work"));
    core.closePower();
    try t.expectEqual(0, Stub.cleanups);
    const token = try core.acquireSleepInhibitor(.display, "Présentation");
    try t.expectEqual(Stub.handle, token);
    try core.releaseSleepInhibitor(token);
    try t.expectError(error.InvalidHandle, core.releaseSleepInhibitor(token));
    _ = try core.acquireSleepInhibitor(.display, "Présentation");
    core.closePower();
    core.closePower();
    try t.expect(!Stub.acquired);
    try t.expectEqual(1, Stub.cleanups);
}

test "optional tray controls preserve legacy behavior and decode borrowed clicks" {
    const Stub = struct {
        var listener: ?TrayClickHandler = null;
        var click: ?TrayClick = null;
        var cleared = false;
        var trigger: u32 = 0;
        fn tooltip(id: u32, text: [*:0]const u8) callconv(.c) u32 {
            if (id != 8) return 6;
            cleared = text[0] == 0;
            return 0;
        }
        fn update(id: u32, json: [*:0]const u8) callconv(.c) u32 {
            std.debug.assert(id == 8 and std.mem.eql(u8, std.mem.span(json), "[]"));
            return 8;
        }
        fn install(id: u32, handler: ?TrayClickHandler) callconv(.c) u32 {
            std.debug.assert(id == 8);
            listener = handler;
            return 0;
        }
        fn receive(id: u32, json: [*:0]const u8) callconv(.c) void {
            std.debug.assert(id == 8);
            click = TrayClick.parse(std.mem.span(json)) catch unreachable;
        }
        fn setTrigger(id: u32, mode: u32) callconv(.c) u32 {
            std.debug.assert(id == 8);
            trigger = mode;
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.set_tray_tooltip = Stub.tooltip;
    core.symbols.update_tray_menu = null;
    core.symbols.set_tray_click_handler = Stub.install;
    core.symbols.set_tray_menu_trigger = Stub.setTrigger;
    try t.expectError(error.Unavailable, core.updateTrayMenuJson(8, "[]"));
    core.symbols.update_tray_menu = Stub.update;
    try t.expectError(error.WouldBlock, core.updateTrayMenuJson(8, "[]"));
    try t.expectError(error.InvalidArgument, core.updateTrayMenuJson(8, "[]\x00ignored"));
    try t.expectError(error.InvalidHandle, core.setTrayTooltip(10, "status"));
    try t.expectError(error.InvalidArgument, core.setTrayTooltip(8, &@as([4097]u8, @splat('t'))));
    try t.expectError(error.InvalidArgument, core.setTrayTooltip(8, "bad\x00tip"));
    try core.setTrayTooltip(8, "");
    try t.expect(Stub.cleared);
    try core.setTrayMenuTrigger(8, .manual);
    try t.expectEqual(4, Stub.trigger);
    try core.setTrayClickHandler(8, Stub.receive);
    var payload = "{\"button\":2,\"modifiers\":13}".*;
    Stub.listener.?(8, &payload);
    @memset(&payload, 'x');
    const click = Stub.click.?;
    try t.expect(click.button == .right and click.shift and !click.control and click.alt and click.meta);
    try core.setTrayClickHandler(8, null);
    try t.expect(Stub.listener == null);
    try t.expectError(error.InvalidArgument, TrayClick.parse("not JSON"));
}

test "tray popup modes preserve negative logical coordinates and unavailable bounds" {
    const Stub = struct {
        var mode: u32 = 99;
        fn popup(_: u32, position: u32, x: f64, y: f64) callconv(.c) u32 {
            if (position == 2) {
                std.debug.assert(x == -15.5 and y == -30.25);
            } else std.debug.assert(x == 0 and y == 0);
            mode = position;
            return 0;
        }
        fn bounds(id: u32, out: *DisplayRect) callconv(.c) u32 {
            if (id != 8) return 1;
            out.* = .{ -500, 35, 18, 18 };
            return 0;
        }
        fn anchor(id: u32, w: f64, h: f64, gap: f64, out: *DisplayRect) callconv(.c) u32 {
            std.debug.assert(id == 8 and w == 800 and h == 300 and gap == 2.5);
            out.* = .{ -640, 55.5, 640, 300 };
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.symbols.popup_tray_menu = Stub.popup;
    core.symbols.get_tray_bounds_logical = Stub.bounds;
    core.symbols.get_tray_popup_bounds = Stub.anchor;
    try core.popupTrayMenu(8, .tray);
    try t.expectEqual(0, Stub.mode);
    try core.popupTrayMenu(8, .cursor);
    try t.expectEqual(1, Stub.mode);
    try core.popupTrayMenu(8, .{ .point = .{ .x = -15.5, .y = -30.25 } });
    try t.expectEqual(2, Stub.mode);
    try t.expectError(error.InvalidArgument, core.popupTrayMenu(8, .{ .point = .{ .x = std.math.nan(f64), .y = 0 } }));
    try t.expectError(error.Unavailable, core.getTrayBoundsLogical(9));
    try t.expectEqual(-500, (try core.getTrayBoundsLogical(8)).x);
    try t.expectError(error.InvalidArgument, core.getTrayPopupBounds(8, 800, 300, -1));
    try t.expectError(error.InvalidArgument, core.getTrayPopupBounds(8, 0, 300, 2));
    const rect = try core.getTrayPopupBounds(8, 800, 300, 2.5);
    try t.expect(rect.x == -640 and rect.y == 55.5 and rect.width == 640 and rect.height == 300);
}

test "webview resources match CEF reserved routes" {
    var lines = std.mem.tokenizeAny(u8, @embedFile("resource-routes.txt"), "\r\n");
    while (lines.next()) |line| {
        const i = std.mem.indexOfScalar(u8, line, ' ').?;
        const mode = line[0..i];
        const blocked = std.mem.eql(u8, mode, "block") or
            (std.mem.eql(u8, mode, "fold") and (builtin.os.tag == .windows or builtin.os.tag == .macos));
        try std.testing.expectEqual(blocked, try reservedResourceRoute(std.testing.allocator, line[i + 1 ..]));
    }
    try std.testing.expect(!try reservedResourceRoute(std.testing.allocator, "/"));
    try std.testing.expect(try reservedResourceRoute(std.testing.allocator, "/.\\__electrobun_resource"));
}

test "webview resources install on a blank sandbox and retry only after writable" {
    const Stub = struct {
        const request = WebviewResourceEvent.max_id;
        var installed = false;
        var removed = false;
        var loaded = false;
        var writes: usize = 0;
        var reads: usize = 0;
        fn protocols(views: bool, app: bool) callconv(.c) void {
            std.debug.assert(views and !app);
        }
        fn create(_: u32, _: u32, _: [*:0]const u8, url: [*:0]const u8, _: f64, _: f64, _: f64, _: f64, _: bool, _: [*:0]const u8, _: ?DecideNavigationHandler, _: ?WebviewEventHandler, _: ?WebviewPostMessageHandler, _: ?WebviewPostMessageHandler, _: ?WebviewPostMessageHandler, _: [*:0]const u8, preload: [*:0]const u8, _: [*:0]const u8, sandbox: bool, _: bool, _: bool, _: bool) callconv(.c) u32 {
            std.debug.assert(sandbox and url[0] == 0 and preload[0] == 0);
            return 11;
        }
        fn wake(_: u32) callconv(.c) void {}
        fn install(id: u32, origin: [*:0]const u8, handler: WebviewResourceWakeHandler) callconv(.c) u32 {
            std.debug.assert(id == 11 and handler == wake and std.mem.eql(u8, std.mem.span(origin), "views://app"));
            if (!removed) return 1;
            installed = true;
            return 0;
        }
        fn load(_: u32, _: [*:0]const u8) callconv(.c) void {
            std.debug.assert(installed);
            loaded = true;
        }
        fn remove(_: u32) callconv(.c) void {
            removed = true;
        }
        fn lastError() callconv(.c) [*:0]const u8 {
            return "";
        }
        fn read(_: u32, out: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            defer reads += 1;
            const json: []const u8 = switch (reads) {
                0 =>
                \\{"kind":"request","requestId":9007199254740991,"path":"blob","range":"bytes=2-4"}
                ,
                1 =>
                \\{"kind":"writable","requestId":9007199254740991}
                ,
                else => return 8,
            };
            std.debug.assert(capacity >= json.len);
            @memcpy(out[0..json.len], json);
            len.* = @intCast(json.len);
            return 0;
        }
        fn begin(id: u32, req: u64, code: u32, mime: [*:0]const u8, total: u64, offset: *u64, length: *u64) callconv(.c) u32 {
            std.debug.assert(id == 11 and req == request and code == 200 and total == 5 and std.mem.eql(u8, std.mem.span(mime), "text/plain"));
            offset.* = 2;
            length.* = 3;
            return 0;
        }
        fn write(id: u32, req: u64, bytes: [*]const u8, len: u32) callconv(.c) u32 {
            std.debug.assert(id == 11 and req == request and std.mem.eql(u8, bytes[0..len], "cde"));
            writes += 1;
            return if (writes == 1) 8 else 0;
        }
        fn cancel(_: u32, _: u64) callconv(.c) u32 {
            return 9;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.set_next_webview_allowed_protocols = Stub.protocols;
    core.symbols.create_webview = Stub.create;
    core.symbols.load_url_in_webview = Stub.load;
    core.symbols.webview_remove = Stub.remove;
    core.symbols.last_error = Stub.lastError;
    core.symbols.install_webview_resources = Stub.install;
    core.symbols.read_webview_resource_event = Stub.read;
    core.symbols.begin_webview_resource_response = Stub.begin;
    core.symbols.write_webview_resource = Stub.write;
    core.symbols.cancel_webview_resource = null;
    var options: ResourceWebviewOptions = .{ .window_id = 1, .origin = "views://app", .url = "views://app/index.html", .wake = Stub.wake };
    try t.expectError(error.Unavailable, core.createResourceWebview(options));
    try t.expect(!Stub.removed);
    core.symbols.cancel_webview_resource = Stub.cancel;
    try t.expectError(error.Unavailable, core.createResourceWebview(options));
    try t.expect(Stub.removed and !Stub.loaded);
    const id = try core.createResourceWebview(options);
    try t.expect(Stub.loaded);
    for ([_][]const u8{ "views://app.other/home", "https://app/home", "views://app/__electrobun_resource/a" }) |url| {
        options.url = url;
        try t.expectError(error.InvalidArgument, core.createResourceWebview(options));
    }
    const event = try core.readWebviewResourceEvent(id);
    defer event.deinit();
    const request = event.value.requestId;
    try t.expectError(error.InvalidArgument, core.beginWebviewResourceResponse(id, request, 416, "text/plain", 5));
    const span = try core.beginWebviewResourceResponse(id, request, 200, "text/plain", 5);
    const bytes = "abcde"[span.offset..][0..span.length];
    try t.expectError(error.InvalidArgument, core.writeWebviewResource(id, request, ""));
    try t.expectError(error.WouldBlock, core.writeWebviewResource(id, request, bytes));
    const ready = try core.readWebviewResourceEvent(id);
    defer ready.deinit();
    try t.expect(ready.value.kind == .writable and ready.value.requestId == request);
    try t.expectEqualStrings("blob", event.value.path);
    try core.writeWebviewResource(id, request, bytes);
    try t.expectError(error.WouldBlock, core.readWebviewResourceEvent(id));
    try t.expectError(error.Closed, core.cancelWebviewResource(id, request));
}

test "session network omits absent fields and preserves nullable counters without making requests" {
    const Stub = struct {
        var calls: usize = 0;
        fn configure(partition: [*:0]const u8, json: [*:0]const u8) callconv(.c) u32 {
            std.debug.assert(std.mem.eql(u8, std.mem.span(partition), "persist:work-1"));
            calls += 1;
            const expected: []const u8 = switch (calls) {
                1 =>
                \\{"rules":[{"origin":"https://app.test","action":"block"},{"origin":"https://api.test","method":"GET","action":"setHeader","name":"X-Electrobun-Client","value":"desktop"}]}
                ,
                2 =>
                \\{"proxy":"http://proxy.test:8080"}
                ,
                else => unreachable,
            };
            std.debug.assert(std.mem.eql(u8, expected, std.mem.span(json)));
            return if (calls == 1) 1 else 0;
        }
        fn read(partition: [*:0]const u8, dst: [*]u8, capacity: u32, len: *u32) callconv(.c) u32 {
            const data =
                \\{"matches":[null,0,9007199254740991]}
            ;
            std.debug.assert(std.mem.eql(u8, std.mem.span(partition), "persist:work-1"));
            std.debug.assert(capacity >= data.len);
            @memcpy(dst[0..data.len], data);
            len.* = data.len;
            return 0;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.symbols.configure_session_network = null;
    core.symbols.read_session_network = null;
    const session = Session.fromPartition(&core, "persist:work-1");
    const options: SessionNetworkOptions = .{ .proxy = "http://proxy.test:8080" };
    try t.expectError(error.Unavailable, session.configureNetwork(options));
    try t.expectError(error.Unavailable, session.readNetwork());
    core.symbols.configure_session_network = Stub.configure;
    core.symbols.read_session_network = Stub.read;
    for ([_][]const u8{ "", "persist:default", "system", "private", "1alpha", "mixedCase", "bad\x00value" }) |name|
        try t.expectError(error.InvalidArgument, core.configureSessionNetwork(name, options));
    try t.expectError(error.InvalidArgument, session.configureNetwork(.{}));
    try t.expectError(error.InvalidArgument, session.configureNetwork(.{ .proxy = "http://user@proxy.test:8080" }));
    try t.expectError(error.InvalidArgument, session.configureNetwork(.{ .rules = &.{.{ .origin = "http://app.test", .action = .setHeader, .name = .@"X-Electrobun-Client", .value = "desktop" }} }));
    try t.expectEqual(0, Stub.calls);
    try t.expectError(error.Unavailable, session.configureNetwork(.{ .rules = &.{
        .{ .origin = "https://app.test", .action = .block },
        .{ .origin = "https://api.test", .method = .GET, .action = .setHeader, .name = .@"X-Electrobun-Client", .value = "desktop" },
    } }));
    try session.configureNetwork(options);
    const stats = try session.readNetwork();
    defer stats.deinit();
    try t.expectEqualSlices(?u64, &.{ null, 0, 9007199254740991 }, stats.value.matches);
}

test "native image handles validate sizes, preserve ownership and balance transforms" {
    const Stub = struct {
        var live: u32 = 0;
        var tray_id: u32 = 0;
        fn make(out: *u32, id: u32) u32 {
            live |= @as(u32, 1) << @intCast(id);
            out.* = id;
            return 0;
        }
        fn create(bytes: [*]const u8, len: u32, w: u32, h: u32, scale: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(w == 2 and h == 1 and scale == 1000 and len == 8 and bytes[3] == 32);
            return make(out, 1);
        }
        fn decode(_: [*]const u8, len: u32, edge: u32, scale: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(len == 3 and edge == 256 and scale == 2000);
            return make(out, 2);
        }
        fn inspect(id: u32, out: *[3]u32) callconv(.c) u32 {
            if (id != 1 or live & 2 == 0) return 6;
            out.* = .{ 2, 1, 1000 };
            return 0;
        }
        fn transform(id: u32, op: u32, x: u32, y: u32, w: u32, h: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(id == 1 and y == 0);
            switch (op) {
                1 => std.debug.assert(x == 0 and w == 4 and h == 2),
                2 => std.debug.assert(x == 1 and w == 1 and h == 1),
                3 => std.debug.assert(x == 0 and w == 1500 and h == 0),
                else => unreachable,
            }
            return make(out, op + 2);
        }
        fn release(id: u32) callconv(.c) u32 {
            const bit = @as(u32, 1) << @intCast(id);
            if (live & bit == 0) return 6;
            live &= ~bit;
            return 0;
        }
        fn tray(target: u32, id: u32) callconv(.c) u32 {
            std.debug.assert(id == 1);
            tray_id = target;
            return 0;
        }
        fn clipboard(id: u32) callconv(.c) u32 {
            std.debug.assert(id == 1);
            return 1;
        }
    };
    const t = std.testing;
    var core: Core = undefined;
    core.image_api = .{ .create = Stub.create, .inspect = Stub.inspect, .transform = Stub.transform, .release = Stub.release };
    const pixels = [_]u8{ 255, 0, 0, 32, 0, 0, 255, 255 };
    try t.expectError(error.InvalidArgument, core.createImage(&pixels, .{ .width = 8192, .height = 8192 }));
    try t.expectError(error.InvalidArgument, core.createImage(&pixels, .{ .width = 1, .height = 1 }));
    try t.expectError(error.Unavailable, core.decodeImage("png", .{}));
    const image = try core.createImage(&pixels, .{ .width = 2, .height = 1 });
    const meta = try image.info();
    try t.expect(meta.width == 2 and meta.height == 1 and meta.scale == 1000);
    try t.expectError(error.InvalidArgument, image.crop(0xffffffff, 0, 1, 1));
    try t.expectError(error.InvalidArgument, image.resize(0, 2));
    try t.expectError(error.InvalidArgument, image.scaleVariant(16001));
    try (try image.crop(1, 0, 1, 1)).release();
    try (try image.resize(4, 2)).release();
    try (try image.scaleVariant(1500)).release();
    try t.expectError(error.Unavailable, core.setTrayNativeImage(3, image));
    var other: Core = undefined;
    try t.expectError(error.InvalidHandle, other.writeClipboardImage(image));
    core.image_api.?.decode = Stub.decode;
    core.image_api.?.tray = Stub.tray;
    core.image_api.?.clipboard = Stub.clipboard;
    try (try core.decodeImage("png", .{ .max_edge = 256, .scale = 2000 })).release();
    try core.setTrayNativeImage(3, image);
    try t.expectError(error.Unavailable, core.writeClipboardImage(image));
    try image.release();
    try t.expectEqual(3, Stub.tray_id);
    try t.expectEqual(0, Stub.live);
    try t.expectError(error.InvalidHandle, image.release());
    try t.expectError(error.InvalidHandle, image.info());
}

test "native image copies bound output and release buffers across retries and failures" {
    const Stub = struct {
        var failure: u32 = 0;
        fn release(_: u32) callconv(.c) u32 {
            return 0;
        }
        fn copy(id: u32, format: u32, quality: u32, dst: ?[*]u8, capacity: u32, used: *u32) callconv(.c) u32 {
            std.debug.assert(id == 1 and (dst == null) == (capacity == 0));
            std.debug.assert(if (format == 3) quality == 90 else quality == 0);
            if (failure == 7) {
                used.* = NativeImage.max_encoded + 1;
                return 7;
            }
            if (capacity > 0 and failure != 0) return failure;
            used.* = switch (capacity) {
                0 => 2,
                2 => 8,
                else => 4,
            };
            if (capacity < used.*) return 7;
            @memcpy(dst.?[0..4], "data");
            return 0;
        }
        fn exercise(allocator: std.mem.Allocator) !void {
            var core: Core = undefined;
            core.allocator = allocator;
            core.image_api = .{ .copy = copy, .release = release };
            const image = try NativeImage.init(&core, 1);
            const bytes = try image.copy(.{ .jpeg = 90 });
            defer allocator.free(bytes);
            try std.testing.expectEqualStrings("data", bytes);
        }
    };
    const t = std.testing;
    try t.checkAllAllocationFailures(t.allocator, Stub.exercise, .{});
    var core: Core = undefined;
    core.allocator = t.allocator;
    core.image_api = .{ .copy = Stub.copy, .release = Stub.release };
    const image = try NativeImage.init(&core, 1);
    try t.expectError(error.InvalidArgument, image.copy(.{ .jpeg = 101 }));
    Stub.failure = 7;
    try t.expectError(error.ElectrobunCoreFailure, image.copy(.png));
    Stub.failure = 4;
    try t.expectError(error.ElectrobunCoreFailure, image.copy(.rgba));
}

test "native image sink copies exactly once, freeing partial output on failures" {
    const Stub = struct {
        var mode: enum { good, missing, duplicate, oversized, after, unavailable } = .good;
        var calls: usize = 0;
        fn release(_: u32) callconv(.c) u32 {
            return 0;
        }
        fn old(_: u32, _: u32, _: u32, _: ?[*]u8, _: u32, _: *u32) callconv(.c) u32 {
            @panic("must not re-encode after sink failure");
        }
        fn send(id: u32, kind: u32, quality: u32, context: *anyopaque, sink: NativeImage.Api.Sink) callconv(.c) u32 {
            std.debug.assert(id == 42 and (if (kind == 3) quality == 90 else quality == 0));
            calls += 1;
            var bytes = "data".*;
            if (mode == .missing) return 0;
            if (mode == .unavailable) return 1;
            if (mode == .oversized) return sink(context, &bytes, NativeImage.max_encoded + 1);
            const status = sink(context, &bytes, bytes.len);
            @memset(&bytes, 0);
            if (mode == .duplicate) _ = sink(context, &bytes, bytes.len);
            return if (mode == .after) 4 else status;
        }
        fn exercise(allocator: std.mem.Allocator) !void {
            var core: Core = undefined;
            core.allocator = allocator;
            core.image_api = .{ .copy = old, .copy_to = send, .release = release };
            const image = try NativeImage.init(&core, 42);
            for ([_]NativeImage.Format{ .png, .{ .jpeg = 90 }, .rgba }) |format| {
                const before = calls;
                const bytes = try image.copy(format);
                defer allocator.free(bytes);
                try std.testing.expectEqual(before + 1, calls);
                try std.testing.expectEqualStrings("data", bytes);
            }
        }
    };
    const t = std.testing;
    try t.checkAllAllocationFailures(t.allocator, Stub.exercise, .{});
    inline for (.{ .missing, .duplicate, .oversized, .after }) |mode| {
        Stub.mode = mode;
        try t.expectError(error.ElectrobunCoreFailure, Stub.exercise(t.allocator));
    }
    Stub.mode = .unavailable;
    try t.expectError(error.Unavailable, Stub.exercise(t.allocator));
}
