const std = @import("std");
const operation_wake = @import("operation_wake.zig");
const api = @import("api.zig");
const relaunch = @import("relaunch.zig");
const launch = @import("launch.zig");
const builtin = @import("builtin");
const synchronization = @import("synchronization.zig");
const insights = @import("insights.zig");
const installation_identity = @import("installation_identity.zig");
const updater = @import("updater.zig");
const updater_protocol = @import("updater_protocol.zig");
const ownership = @import("window_ownership.zig");
const navigation_rules = @import("navigation_rules.zig");

const allocator = std.heap.c_allocator;
const install_root_name_environment_variable = "ELECTROBUN_INSTALL_ROOT_NAME";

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

fn installRootNameOverride() ?[:0]u8 {
    return installRootNameOverrideWithAllocator(allocator);
}

fn installRootNameOverrideWithAllocator(gpa: std.mem.Allocator) ?[:0]u8 {
    // The launcher-owned root remains unchanged during startup. JSC can add
    // and remove unrelated variables concurrently, so never retain a counted
    // slice of the live POSIX environ array while copying it into a map.
    const value = if (builtin.os.tag == .windows)
        (std.process.Environ{ .block = .global }).getAlloc(gpa, install_root_name_environment_variable) catch return null
    else
        gpa.dupe(u8, std.mem.span(std.c.getenv(install_root_name_environment_variable) orelse return null)) catch return null;
    defer gpa.free(value);
    if (!isSafeInstallRootName(value)) return null;
    return gpa.dupeSentinel(u8, value, 0) catch null;
}

// Lazily-initialized event-loop-free Io implementation. The library keeps its
// C-ABI surface unchanged, so `std.Io` is not threaded through call sites.
var io_state: struct {
    status: std.atomic.Value(u8) = .init(0), // 0 = uninitialized, 1 = initializing, 2 = ready
    threaded: std.Io.Threaded = undefined,
} = .{};

fn coreIo() std.Io {
    while (true) {
        switch (io_state.status.load(.acquire)) {
            2 => return io_state.threaded.io(),
            0 => {
                if (io_state.status.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
                    io_state.threaded = std.Io.Threaded.init(allocator, .{});
                    io_state.status.store(2, .release);
                    return io_state.threaded.io();
                }
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

fn allocPrintZ(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error![:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, fmt, args, 0);
}

// std.DynLib no longer supports Windows, so provide a LoadLibrary-backed
// equivalent with the same open/close/lookup surface there.
const CoreDynLib = if (builtin.os.tag == .windows) struct {
    const win = std.os.windows;

    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn FreeLibrary(hModule: win.HMODULE) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetProcAddress(hModule: win.HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?win.FARPROC;

    module: win.HMODULE,

    pub fn open(path: []const u8) !@This() {
        const path_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(path_w);
        const module = LoadLibraryW(path_w.ptr) orelse return error.FileNotFound;
        return .{ .module = module };
    }

    pub fn close(self: *@This()) void {
        _ = FreeLibrary(self.module);
    }

    pub fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
        const address = GetProcAddress(self.module, name.ptr) orelse return null;
        return @ptrCast(@alignCast(address));
    }
} else std.DynLib;

const StartEventLoopFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) void;
const ForceExitFn = *const fn (c_int) callconv(.c) void;
const WindowPtr = ?*anyopaque;
const WebviewPtr = ?*anyopaque;
const WgpuViewPtr = ?*anyopaque;
const TrayPtr = ?*anyopaque;
const WindowCloseHandler = *const fn (u32) callconv(.c) void;
const WindowShouldCloseHandler = *const fn (u32) callconv(.c) void;
const WindowMoveHandler = *const fn (u32, f64, f64) callconv(.c) void;
const WindowResizeHandler = *const fn (u32, f64, f64, f64, f64) callconv(.c) void;
const WindowFocusHandler = *const fn (u32) callconv(.c) void;
const WindowBlurHandler = *const fn (u32) callconv(.c) void;
const WindowKeyHandler = *const fn (u32, u32, u32, u32, u32) callconv(.c) void;
const DecideNavigationHandler = *const fn (u32, [*:0]const u8) callconv(.c) u32;
const WebviewEventHandler = *const fn (u32, [*:0]const u8, [*:0]const u8) callconv(.c) void;
const WebviewPostMessageHandler = *const fn (u32, [*:0]const u8) callconv(.c) void;
const StatusItemHandler = *const fn (u32, [*:0]const u8) callconv(.c) void;
const GlobalShortcutHandler = *const fn ([*:0]const u8) callconv(.c) void;
const QuitRequestedHandler = *const fn () callconv(.c) void;
const URLOpenHandler = *const fn ([*:0]const u8) callconv(.c) void;
const AppReopenHandler = *const fn () callconv(.c) void;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const WebviewSecretKey = [Aes256Gcm.key_length]u8;
const websocket_magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const websocket_payload_limit: usize = 32 * 1024 * 1024;
const websocket_backpressure_limit: usize = 64 * 1024 * 1024;
const websocket_protocol_prefix = "electrobun-rpc.";
const WebviewSocketToken = [64]u8;
const websocket_port_range_start: u16 = 50000;
const websocket_port_range_end: u16 = 65535;
// Amortize runtime FFI and string decoding without allowing an unbounded batch.
const host_message_batch_count_limit: usize = 256;
const host_message_batch_raw_byte_limit: usize = 1024 * 1024;
// A null pointer with length zero means the queue is empty. This sentinel lets
// polling runtimes distinguish an actual error without decoding last_error on
// every idle tick.
const host_message_batch_error_length: u32 = std.math.maxInt(u32);

const tray_ops = @import("tray.zig");
const TrayState = struct {
    options: tray_ops.Options = .{},
    native_image: ?*native_image.Image = null,
    title: [:0]u8,
    image: [:0]u8,
    menu_config: ?[:0]u8,
    is_template: bool,
    width: u32,
    height: u32,
    handler: ?StatusItemHandler,
    ptr: TrayPtr,
    visible: bool,
};

const WindowState = struct {
    ptr: WindowPtr,
    rolling_back: bool = false,
    links: ownership.Links = .{},
    transparent: bool,
    close_handler: ?WindowCloseHandler,
    should_close_handler: ?WindowShouldCloseHandler,
    move_handler: ?WindowMoveHandler,
    resize_handler: ?WindowResizeHandler,
    focus_handler: ?WindowFocusHandler,
    blur_handler: ?WindowBlurHandler,
    key_handler: ?WindowKeyHandler,
};

const WebviewRendererKind = enum {
    native,
    cef,
};

const PendingHostMessage = @import("host_message.zig");

const PendingHostTransportSend = struct {
    webview_id: u32,
    socket_handle: std.posix.socket_t,
    opcode: u8,
    payload: []u8,
};

const WebviewState = struct {
    sandbox: bool = false,
    policy_eligible: bool = false,
    has_custom_preload: bool = false,
    installing_policy: bool = false,
    guarded: bool = false,
    downloads: ?*downloads.Queue = null,
    policy: ?*policy.Policy = null,
    ptr: WebviewPtr,
    window_id: u32,
    host_webview_id: ?u32,
    renderer: WebviewRendererKind,
    webview_event_handler: ?WebviewEventHandler,
    event_bridge_handler: ?WebviewPostMessageHandler,
    internal_bridge_handler: ?WebviewPostMessageHandler,
    secret_key: WebviewSecretKey,
    socket_token: WebviewSocketToken,
    socket_handle: ?std.posix.socket_t,
    transport_ready: bool,
    plaintext_transport: bool,
};

const WgpuViewState = struct {
    ptr: WgpuViewPtr,
    window_id: u32,
    drag: ?*file_drag.View = null,

    fn ensureDrag(self: *WgpuViewState) !*file_drag.View {
        if (self.drag) |drag| return drag;
        const drag = try allocator.create(file_drag.View);
        drag.* = .{};
        self.drag = drag;
        return drag;
    }
};

const WebviewRuntimeState = struct {
    rpc_port: u32 = 0,
    host_transport_enabled: bool = true,
    preload_script: ?[:0]u8 = null,
    preload_script_sandboxed: ?[:0]u8 = null,
    configured: bool = false,
};

const HostTransportState = struct {
    started: bool = false,
    port: u32 = 0,
};

// Zig's Windows AFD listener does not expose SO_EXCLUSIVEADDRUSE before bind,
// so create only the listening socket through Winsock and hand its overlapped
// handle back to the existing std.Io accept loop.
const windows_host_transport_listener = if (builtin.os.tag == .windows) struct {
    const win = std.os.windows;
    const winsock = win.ws2_32;

    const ListenError = error{
        WinsockInitializationFailed,
        SocketCreationFailed,
        ExclusiveAddressUseFailed,
        AddressInUse,
        SocketBindFailed,
        SocketListenFailed,
    };

    const invalid_socket = std.math.maxInt(usize);
    const socket_error: c_int = -1;
    const so_exclusive_addr_use: c_int = -5; // ~SO_REUSEADDR
    const wsa_eacces: c_int = 10013;
    const wsa_eaddrinuse: c_int = 10048;
    const wsa_flag_overlapped: win.DWORD = 0x01;
    const wsa_flag_no_handle_inherit: win.DWORD = 0x80;

    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSASocketW(
        address_family: c_int,
        socket_type: c_int,
        protocol: c_int,
        protocol_info: ?*anyopaque,
        group: u32,
        flags: win.DWORD,
    ) callconv(.winapi) usize;
    extern "ws2_32" fn setsockopt(
        socket: usize,
        level: c_int,
        option_name: c_int,
        option_value: [*]const u8,
        option_length: c_int,
    ) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(
        socket: usize,
        address: *const winsock.sockaddr,
        address_length: c_int,
    ) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(socket: usize, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(socket: usize) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;

    // startHostTransportServer serializes initialization with host_transport_mutex.
    // Keep Winsock initialized for the core library's process lifetime.
    var initialized = false;

    fn ensureInitialized() ListenError!void {
        if (initialized) return;
        var data: [512]u8 align(@alignOf(usize)) = undefined;
        if (WSAStartup(0x0202, @ptrCast(&data)) != 0) {
            return error.WinsockInitializationFailed;
        }
        initialized = true;
    }

    fn open(address: std.Io.net.IpAddress) ListenError!std.Io.net.Server {
        try ensureInitialized();

        const socket = WSASocketW(
            winsock.AF.INET,
            winsock.SOCK.STREAM,
            winsock.IPPROTO.TCP,
            null,
            0,
            wsa_flag_overlapped | wsa_flag_no_handle_inherit,
        );
        if (socket == invalid_socket) return error.SocketCreationFailed;
        errdefer _ = closesocket(socket);

        var exclusive: c_int = 1;
        if (setsockopt(
            socket,
            winsock.SOL.SOCKET,
            so_exclusive_addr_use,
            @ptrCast(&exclusive),
            @sizeOf(c_int),
        ) == socket_error) return error.ExclusiveAddressUseFailed;

        const ip4 = switch (address) {
            .ip4 => |value| value,
            else => return error.SocketBindFailed,
        };
        var socket_address: winsock.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        };
        if (bind(
            socket,
            @ptrCast(&socket_address),
            @sizeOf(winsock.sockaddr.in),
        ) == socket_error) {
            return switch (WSAGetLastError()) {
                wsa_eacces, wsa_eaddrinuse => error.AddressInUse,
                else => error.SocketBindFailed,
            };
        }
        if (listen(socket, std.Io.net.default_kernel_backlog) == socket_error) {
            return switch (WSAGetLastError()) {
                wsa_eaddrinuse => error.AddressInUse,
                else => error.SocketListenFailed,
            };
        }

        return .{
            .socket = .{
                .handle = @ptrFromInt(socket),
                .address = address,
            },
            .options = .{ .mode = .stream, .protocol = .tcp },
        };
    }

    fn close(server: *std.Io.net.Server) void {
        _ = closesocket(@intFromPtr(server.socket.handle));
        server.* = undefined;
    }
} else struct {};

const HostTransportListenError = if (builtin.os.tag == .windows)
    windows_host_transport_listener.ListenError
else
    std.Io.net.IpAddress.ListenError;

const DefaultWebviewCallbacks = struct {
    navigation_callback: ?DecideNavigationHandler = null,
    webview_event_handler: ?WebviewEventHandler = null,
    event_bridge_handler: ?WebviewPostMessageHandler = null,
};

// Both readiness mechanisms and the queue share pending_host_messages_mutex.
const HostMessageWakeupState = struct {
    handler: ?operation_wake.Plain = null,
    notified: bool = false,
    closed: bool = false,
    active: ?operation_wake.Plain = null,
    dispatch_thread: ?std.Thread.Id = null,
    changed: synchronization.Condition = .init,

    pipe_requested: bool = false,
    initialized: bool = false,
    read_fd: ?std.posix.fd_t = null,
    write_fd: ?std.posix.fd_t = null,
    signaled: bool = false,
};

const HostTransportDebugState = struct {
    connections: u64 = 0,
    frames_read: u64 = 0,
    frames_dispatched: u64 = 0,
    decrypt_ok: u64 = 0,
    decrypt_errors: u64 = 0,
    enqueued: u64 = 0,
    wakeup_signals: u64 = 0,
    wakeup_write_errors: u64 = 0,
    socket_write_queued: u64 = 0,
    socket_write_frames: u64 = 0,
    socket_write_errors: u64 = 0,
    socket_write_stale: u64 = 0,
};

const NativeWrapperState = struct {
    lib: CoreDynLib,
    path: []u8,
    start_event_loop: StartEventLoopFn,
    force_exit: ForceExitFn,
};

// A borrowed FFI error must survive unrelated calls on other OS threads.
// Inline storage also avoids leaking the final message when a thread exits.
threadlocal var last_error: [2048]u8 = @splat(0);
var native_wrapper_loaded = std.atomic.Value(bool).init(false);
var native_wrapper_state: NativeWrapperState = undefined;
var next_tray_id: u32 = 1;
var next_window_id: u32 = 1;
var next_webview_id: u32 = 1;
var next_wgpu_view_id: u32 = 1;
var tray_registry = std.AutoHashMap(u32, TrayState).init(allocator);
var window_registry = std.AutoHashMap(u32, WindowState).init(allocator);
var window_registry_mutex: synchronization.Mutex = .init;
var window_parent_change = false; // Protected by window_registry_mutex.
var webview_registry = std.AutoHashMap(u32, WebviewState).init(allocator);
var webview_registry_mutex: synchronization.Mutex = .init;
var wgpu_view_registry = std.AutoHashMap(u32, WgpuViewState).init(allocator);
var wgpu_view_registry_mutex: synchronization.Mutex = .init;
var pending_host_messages: std.ArrayList(PendingHostMessage) = .empty;
var pending_host_messages_head: usize = 0;
var pending_host_messages_mutex: synchronization.Mutex = .init;
var pending_host_transport_sends: std.ArrayList(PendingHostTransportSend) = .empty;
var pending_host_transport_sends_head: usize = 0;
// Includes the worker's in-flight write until its payload is released.
var pending_host_transport_send_bytes: usize = 0;
var pending_host_transport_sends_mutex: synchronization.Mutex = .init;
var pending_host_transport_sends_condition: synchronization.Condition = .init;
var pending_host_transport_send_worker_started = false;
var host_transport_socket_write_mutex: synchronization.Mutex = .init;
var webview_runtime_state = WebviewRuntimeState{};
var webview_runtime_config_mutex: synchronization.Mutex = .init;
var host_transport_state = HostTransportState{};
var host_transport_mutex: synchronization.Mutex = .init;
var host_transport_debug_state = HostTransportDebugState{};
var host_transport_debug_mutex: synchronization.Mutex = .init;
var default_webview_callbacks = DefaultWebviewCallbacks{};
var managed_quit_requested_handler: ?QuitRequestedHandler = null;
var exit_on_last_window_closed: bool = true;
var host_message_wakeup_state = HostMessageWakeupState{};
var runtime_callbacks_async = false;
var pending_runtime_callback_payloads = std.AutoHashMap(usize, [:0]u8).init(allocator);
var pending_runtime_callback_payloads_mutex: synchronization.Mutex = .init;
var notification_handler: ?WebviewPostMessageHandler = null;
var notification_handler_mutex: synchronization.Mutex = .init;

const empty_rect_json: [*:0]const u8 = "{\"x\":0,\"y\":0,\"width\":0,\"height\":0}";

fn setNonblocking(fd: std.posix.fd_t) void {
    if (builtin.os.tag == .windows) return;

    const flags_bits = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags_bits < 0) return;
    var flags: std.c.O = @bitCast(@as(u32, @bitCast(flags_bits)));
    flags.NONBLOCK = true;
    _ = std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @bitCast(@as(u32, @bitCast(flags)))));
}

fn rearmHostMessageWakeupLocked() void {
    host_message_wakeup_state.notified = false;
    if (!host_message_wakeup_state.signaled) return;
    host_message_wakeup_state.signaled = false;
    if (builtin.os.tag == .windows) return;

    const read_fd = host_message_wakeup_state.read_fd orelse return;
    var buffer: [64]u8 = undefined;
    while (true) {
        const read_count = std.c.read(read_fd, &buffer, buffer.len);
        if (read_count <= 0 or @as(usize, @intCast(read_count)) < buffer.len) {
            break;
        }
    }
}

fn incrementHostTransportDebug(comptime field: []const u8) void {
    host_transport_debug_mutex.lockUncancelable(coreIo());
    defer host_transport_debug_mutex.unlock(coreIo());
    @field(host_transport_debug_state, field) += 1;
}

fn clearLastError() void {
    last_error[0] = 0;
}

fn setLastError(comptime fmt: []const u8, args: anytype) void {
    _ = std.fmt.bufPrintSentinel(&last_error, fmt, args, 0) catch {
        const fallback = "Electrobun Core error (message too long)";
        @memcpy(last_error[0 .. fallback.len + 1], fallback[0 .. fallback.len + 1]);
    };
}

fn dupeZ(input: [*:0]const u8) ![:0]u8 {
    return allocator.dupeSentinel(u8, std.mem.span(input), 0);
}

fn replaceOwnedZ(target: *[:0]u8, input: [*:0]const u8) bool {
    const next = dupeZ(input) catch |err| {
        setLastError("Failed to allocate string: {s}", .{@errorName(err)});
        return false;
    };

    allocator.free(target.*);
    target.* = next;
    return true;
}

fn replaceOptionalOwnedZ(target: *?[:0]u8, input: [*:0]const u8) bool {
    const next = dupeZ(input) catch |err| {
        setLastError("Failed to allocate string: {s}", .{@errorName(err)});
        return false;
    };

    if (target.*) |current| {
        allocator.free(current);
    }
    target.* = next;
    return true;
}

fn freeTrayState(state: *TrayState) void {
    if (state.native_image) |image| images.drop(image);
    allocator.free(state.title);
    if (state.options.tooltip) |text| allocator.free(text);
    allocator.free(state.image);
    if (state.menu_config) |menu_config| {
        allocator.free(menu_config);
    }
}

export fn electrobun_core_last_error() [*:0]const u8 {
    return @ptrCast(&last_error);
}

fn parseWebviewRenderer(renderer: [*:0]const u8) WebviewRendererKind {
    if (std.mem.eql(u8, std.mem.span(renderer), "cef")) {
        return .cef;
    }
    return .native;
}

fn rememberDefaultWebviewCallbacks(
    navigation_callback: ?DecideNavigationHandler,
    webview_event_handler: ?WebviewEventHandler,
    event_bridge_handler: ?WebviewPostMessageHandler,
) void {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    if (navigation_callback) |handler| {
        default_webview_callbacks.navigation_callback = handler;
    }
    if (webview_event_handler) |handler| {
        default_webview_callbacks.webview_event_handler = handler;
    }
    if (event_bridge_handler) |handler| {
        default_webview_callbacks.event_bridge_handler = handler;
    }
}

// Adapt only the final native call. A missing app callback must stay absent
// in the registry and must never replace a managed child view's defaults.
const NativeWebviewCallbacks = struct {
    navigation: DecideNavigationHandler,
    event: ?WebviewEventHandler,
    event_bridge: WebviewPostMessageHandler = eventBridgeCoreTrampoline,

    fn init(os: std.Target.Os.Tag, navigation: ?DecideNavigationHandler, event: ?WebviewEventHandler) NativeWebviewCallbacks {
        return .{
            .navigation = navigation orelse allowNavigation,
            // WKWebView invokes navigation events unconditionally, even
            // when it was selected as the fallback for a CEF request.
            // Other wrappers test for a listener before intercepting Ctrl-click.
            .event = if (os == .macos and event == null) ignoreEvent else event,
        };
    }

    fn allowNavigation(_: u32, _: [*:0]const u8) callconv(.c) u32 {
        // The wrapper continues to enforce its own navigation rules.
        return 1;
    }

    fn ignoreEvent(_: u32, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {}
};

fn ensureHostMessageWakeupInitializedLocked() bool {
    if (builtin.os.tag == .windows) {
        return false;
    }

    if (host_message_wakeup_state.initialized) {
        return true;
    }

    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return false;
    setNonblocking(fds[0]);
    setNonblocking(fds[1]);
    host_message_wakeup_state.read_fd = fds[0];
    host_message_wakeup_state.write_fd = fds[1];
    host_message_wakeup_state.initialized = true;
    host_message_wakeup_state.signaled = false;
    return true;
}

fn signalHostMessagePipeLocked() void {
    if (builtin.os.tag == .windows) return;
    if (host_message_wakeup_state.signaled or !ensureHostMessageWakeupInitializedLocked()) return;

    const byte: [1]u8 = .{1};
    const write_fd = host_message_wakeup_state.write_fd orelse return;
    if (std.c.write(write_fd, &byte, byte.len) != byte.len) {
        incrementHostTransportDebug("wakeup_write_errors");
        return;
    }
    incrementHostTransportDebug("wakeup_signals");
    host_message_wakeup_state.signaled = true;
}

// Enter and return locked. A callback may synchronously drain, enqueue or
// detach. The outer dispatch picks up any new edge without calling recursively.
fn dispatchHostMessageWakeLocked(io: std.Io) void {
    const wake = &host_message_wakeup_state;
    if (wake.active != null) return;
    while (!wake.notified and pending_host_messages_head < pending_host_messages.items.len) {
        const callback = wake.handler orelse return;
        wake.notified = true;
        wake.active = callback;
        wake.dispatch_thread = std.Thread.getCurrentId();
        pending_host_messages_mutex.unlock(io);
        callback();
        pending_host_messages_mutex.lockUncancelable(io);
        wake.active = null;
        wake.dispatch_thread = null;
        wake.changed.broadcast(io);
    }
}

// The runtime owns the callback and any work it queues after returning.
// Only shutdown (null owner) may detach another worker's handler.
fn updateHostMessageWake(handler: ?operation_wake.Plain, enabled: bool) api.Status {
    const io = coreIo();
    pending_host_messages_mutex.lockUncancelable(io);
    defer pending_host_messages_mutex.unlock(io);
    const wake = &host_message_wakeup_state;
    if (handler == null) wake.closed = true;
    if (enabled) {
        if (wake.closed) return .closed;
        if (wake.handler != handler) wake.notified = false;
        wake.handler = handler;
    } else if (handler == null or wake.handler == handler) {
        wake.handler = null;
        wake.notified = false;
    }

    // A replaced owner may still be executing. Its unregister must join that
    // call, but must neither wait for nor disturb the new owner's dispatch.
    while (wake.active) |active| {
        if (wake.dispatch_thread == std.Thread.getCurrentId()) break;
        if (enabled and active == handler) break;
        if (!enabled and handler != null and active != handler) break;
        wake.changed.waitUncancelable(io, &pending_host_messages_mutex);
    }
    if (enabled) dispatchHostMessageWakeLocked(io);
    return .ok;
}

export fn setHostMessageWakeHandler(handler: operation_wake.Plain, enabled: bool) api.Status {
    return updateHostMessageWake(handler, enabled);
}

fn shutdownHostMessageWake() void {
    _ = updateHostMessageWake(null, false);
}

fn enqueuePendingHostMessage(entry: PendingHostMessage) void {
    const io = coreIo();
    pending_host_messages_mutex.lockUncancelable(io);
    defer pending_host_messages_mutex.unlock(io);

    pending_host_messages.append(allocator, entry) catch {
        allocator.free(entry.message);
        return;
    };
    incrementHostTransportDebug("enqueued");

    if (host_message_wakeup_state.handler == null or host_message_wakeup_state.pipe_requested)
        signalHostMessagePipeLocked();
    dispatchHostMessageWakeLocked(io);
}

fn hostBridgeQueueTrampoline(webview_id: u32, message: [*:0]const u8) callconv(.c) void {
    enqueuePendingHostMessage(PendingHostMessage.copy(allocator, webview_id, std.mem.span(message)) catch return);
}

fn compactPendingHostMessagesLocked() void {
    if (pending_host_messages_head == 0) {
        return;
    }

    const len = pending_host_messages.items.len;
    if (pending_host_messages_head >= len) {
        pending_host_messages.clearRetainingCapacity();
        pending_host_messages_head = 0;
        return;
    }

    if (pending_host_messages_head < 1024 and pending_host_messages_head * 2 < len) {
        return;
    }

    const remaining = len - pending_host_messages_head;
    std.mem.copyForwards(
        PendingHostMessage,
        pending_host_messages.items[0..remaining],
        pending_host_messages.items[pending_host_messages_head..len],
    );
    pending_host_messages.shrinkRetainingCapacity(remaining);
    pending_host_messages_head = 0;
}

fn prepareRuntimeCallbackPayload(message: []const u8, asynchronous: bool) ?[:0]u8 {
    const owned_message = allocator.dupeSentinel(u8, message, 0) catch return null;
    if (!asynchronous) return owned_message;

    pending_runtime_callback_payloads_mutex.lockUncancelable(coreIo());
    pending_runtime_callback_payloads.put(
        @intFromPtr(owned_message.ptr),
        owned_message,
    ) catch {
        pending_runtime_callback_payloads_mutex.unlock(coreIo());
        allocator.free(owned_message);
        return null;
    };
    pending_runtime_callback_payloads_mutex.unlock(coreIo());
    return owned_message;
}

fn dispatchRuntimePostMessage(
    handler: WebviewPostMessageHandler,
    webview_id: u32,
    message: []const u8,
) void {
    const asynchronous = runtime_callbacks_async;
    const owned_message = prepareRuntimeCallbackPayload(message, asynchronous) orelse return;
    defer if (!asynchronous) allocator.free(owned_message);
    handler(webview_id, owned_message.ptr);
}

export fn setRuntimeCallbacksAsync(enabled: bool) void {
    runtime_callbacks_async = enabled;
}

export fn releaseRuntimeCallbackPayload(payload: ?[*:0]const u8) bool {
    const payload_ptr = payload orelse return false;

    pending_runtime_callback_payloads_mutex.lockUncancelable(coreIo());
    const removed = pending_runtime_callback_payloads.fetchRemove(@intFromPtr(payload_ptr));
    pending_runtime_callback_payloads_mutex.unlock(coreIo());

    if (removed) |entry| {
        allocator.free(entry.value);
        return true;
    }
    return false;
}

fn clearPendingRuntimeCallbackPayloads() void {
    pending_runtime_callback_payloads_mutex.lockUncancelable(coreIo());
    defer pending_runtime_callback_payloads_mutex.unlock(coreIo());

    var iterator = pending_runtime_callback_payloads.valueIterator();
    while (iterator.next()) |payload| {
        allocator.free(payload.*);
    }
    pending_runtime_callback_payloads.clearRetainingCapacity();
}

export fn popNextQueuedHostMessage(out_webview_id: *u32) ?[*:0]u8 {
    clearLastError();

    pending_host_messages_mutex.lockUncancelable(coreIo());
    defer pending_host_messages_mutex.unlock(coreIo());

    if (pending_host_messages_head >= pending_host_messages.items.len) {
        return null;
    }

    const entry = pending_host_messages.items[pending_host_messages_head];
    pending_host_messages_head += 1;
    if (pending_host_messages_head == pending_host_messages.items.len) rearmHostMessageWakeupLocked();
    compactPendingHostMessagesLocked();
    out_webview_id.* = entry.webviewId;
    return entry.message.ptr;
}

export fn popQueuedHostMessageBatch(max_count: u32, out_length: *u32) ?[*:0]u8 {
    clearLastError();
    out_length.* = 0;

    if (max_count == 0) {
        return null;
    }

    pending_host_messages_mutex.lockUncancelable(coreIo());
    defer pending_host_messages_mutex.unlock(coreIo());

    const available = pending_host_messages.items.len - pending_host_messages_head;
    if (available == 0) {
        return null;
    }

    const count_limit = @min(
        @min(@as(usize, max_count), host_message_batch_count_limit),
        available,
    );
    var count: usize = 0;
    var raw_bytes: usize = 0;
    while (count < count_limit) : (count += 1) {
        const message_len = pending_host_messages.items[pending_host_messages_head + count].message.len;
        // Preserve the existing large-message behavior: the byte limit bounds
        // aggregate work after the first entry, while one entry always makes
        // progress even when it exceeds that limit on its own.
        if (count > 0 and message_len > host_message_batch_raw_byte_limit - @min(raw_bytes, host_message_batch_raw_byte_limit)) {
            break;
        }
        raw_bytes += message_len;
    }

    const entries = pending_host_messages.items[pending_host_messages_head..][0..count];
    const batch_json = PendingHostMessage.encodeBatch(allocator, entries, raw_bytes) catch |err| {
        out_length.* = host_message_batch_error_length;
        setLastError("Failed to serialize queued host message batch: {s}", .{@errorName(err)});
        return null;
    };
    if (batch_json.len >= host_message_batch_error_length) {
        allocator.free(batch_json);
        out_length.* = host_message_batch_error_length;
        setLastError("Queued host message batch exceeds the ABI length limit", .{});
        return null;
    }

    for (entries) |entry| {
        allocator.free(entry.message);
    }
    pending_host_messages_head += count;
    if (pending_host_messages_head == pending_host_messages.items.len) rearmHostMessageWakeupLocked();
    compactPendingHostMessagesLocked();

    out_length.* = @intCast(batch_json.len);
    return batch_json.ptr;
}

const HostQueueFixture = struct {
    wake: HostMessageWakeupState,
    debug: HostTransportDebugState,

    fn init() !HostQueueFixture {
        try std.testing.expectEqual(0, pending_host_messages.items.len);
        const previous: HostQueueFixture = .{ .wake = host_message_wakeup_state, .debug = host_transport_debug_state };
        host_message_wakeup_state = .{};
        return previous;
    }

    fn deinit(self: HostQueueFixture) void {
        if (builtin.os.tag != .windows) {
            if (host_message_wakeup_state.read_fd) |fd| {
                _ = std.c.close(fd);
            }
            if (host_message_wakeup_state.write_fd) |fd| {
                _ = std.c.close(fd);
            }
        }
        host_message_wakeup_state = self.wake;
        host_transport_debug_state = self.debug;
        for (pending_host_messages.items[pending_host_messages_head..]) |entry| allocator.free(entry.message);
        pending_host_messages.clearAndFree(allocator);
        pending_host_messages_head = 0;
    }
};

test "host wake coalesces bursts, handles replacement and rearms after either final read" {
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    const Probe = struct {
        var first: usize = 0;
        var second: usize = 0;
        fn wake() callconv(.c) void {
            first += 1;
        }
        fn replacement() callconv(.c) void {
            second += 1;
        }
    };
    hostBridgeQueueTrampoline(1, "queued");
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    hostBridgeQueueTrampoline(1, "second");
    var len: u32 = 0;
    try t.expect(popQueuedHostMessageBatch(0, &len) == null);
    freeCoreString(popQueuedHostMessageBatch(1, &len) orelse return error.EmptyBatch);
    hostBridgeQueueTrampoline(1, "third");
    try t.expectEqual(1, Probe.first);
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.replacement, true));
    try t.expectEqual(1, Probe.second);
    freeCoreString(popQueuedHostMessageBatch(2, &len) orelse return error.EmptyBatch);
    hostBridgeQueueTrampoline(1, "fourth");
    try t.expectEqual(2, Probe.second);
    var id: u32 = undefined;
    freeCoreString(popNextQueuedHostMessage(&id) orelse return error.EmptyQueue);
    hostBridgeQueueTrampoline(1, "fifth");
    try t.expectEqual(3, Probe.second);
    shutdownHostMessageWake();
    freeCoreString(popNextQueuedHostMessage(&id) orelse return error.EmptyQueue);
    hostBridgeQueueTrampoline(1, "after stop");
    try t.expectEqual(api.Status.closed, setHostMessageWakeHandler(Probe.wake, true));
    try t.expectEqual(1, Probe.first);
    try t.expectEqual(3, Probe.second);
}

test "host wake stale worker detach preserves the replacement and its pending notification" {
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    const Probe = struct {
        var previous_calls: usize = 0;
        var current_calls: usize = 0;
        fn previous() callconv(.c) void {
            previous_calls += 1;
        }
        fn current() callconv(.c) void {
            current_calls += 1;
        }
    };
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.previous, true));
    hostBridgeQueueTrampoline(1, "pending");
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.current, true));
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.previous, false));
    hostBridgeQueueTrampoline(1, "same burst");
    try t.expectEqual(1, Probe.current_calls);
    var len: u32 = 0;
    freeCoreString(popQueuedHostMessageBatch(2, &len) orelse return error.EmptyBatch);
    hostBridgeQueueTrampoline(1, "next burst");
    try t.expectEqual(1, Probe.previous_calls);
    try t.expectEqual(2, Probe.current_calls);
}

test "host wake dispatches a reentrant edge without recursion and allows self-detach" {
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    const Probe = struct {
        var calls: usize = 0;
        var inside = false;
        var recursive = false;
        var detached: api.Status = .failed;
        fn wake() callconv(.c) void {
            if (inside) recursive = true;
            inside = true;
            defer inside = false;
            calls += 1;
            var id: u32 = undefined;
            freeCoreString(popNextQueuedHostMessage(&id));
            if (calls == 1) {
                hostBridgeQueueTrampoline(2, "during dispatch");
            } else {
                detached = setHostMessageWakeHandler(wake, false);
            }
        }
    };
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    hostBridgeQueueTrampoline(1, "first");
    try t.expectEqual(api.Status.ok, Probe.detached);
    try t.expect(!Probe.recursive);
    hostBridgeQueueTrampoline(3, "detached");
    try t.expectEqual(2, Probe.calls);
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    try t.expectEqual(3, Probe.calls);
}

test "host wake unregister joins a foreign native dispatch" {
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    const Probe = struct {
        var entered = std.atomic.Value(bool).init(false);
        var exited = std.atomic.Value(bool).init(false);
        fn wake() callconv(.c) void {
            const io = coreIo();
            entered.store(true, .release);
            while (true) {
                pending_host_messages_mutex.lockUncancelable(io);
                const detached = host_message_wakeup_state.handler == null;
                pending_host_messages_mutex.unlock(io);
                if (detached) break;
                std.atomic.spinLoopHint();
            }
            exited.store(true, .release);
        }
        fn produce() void {
            hostBridgeQueueTrampoline(1, "from worker");
        }
    };
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    const producer = try std.Thread.spawn(.{}, Probe.produce, .{});
    defer producer.join();
    while (!Probe.entered.load(.acquire)) std.atomic.spinLoopHint();
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, false));
    try t.expect(Probe.exited.load(.acquire));
}

test "host wake keeps callback-only bursts pipe-free and preserves late descriptor readiness" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    const Probe = struct {
        var calls: usize = 0;
        fn wake() callconv(.c) void {
            calls += 1;
        }
    };
    try t.expectEqual(api.Status.ok, setHostMessageWakeHandler(Probe.wake, true));
    hostBridgeQueueTrampoline(1, "queued");
    try t.expect(!host_message_wakeup_state.initialized);
    const fd = duplicateHostMessageWakeupReadFD();
    try t.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var bytes: [2]u8 = undefined;
    try t.expectEqual(1, std.c.read(fd, &bytes, bytes.len));
    var id: u32 = undefined;
    freeCoreString(popNextQueuedHostMessage(&id) orelse return error.EmptyQueue);
    hostBridgeQueueTrampoline(1, "rearmed");
    hostBridgeQueueTrampoline(1, "same burst");
    try t.expectEqual(1, std.c.read(fd, &bytes, bytes.len));
    try t.expectEqual(2, Probe.calls);
}

test "host queue keeps ownership and FIFO across cancelled, batch and single FFI reads" {
    const t = std.testing;
    const fixture = try HostQueueFixture.init();
    defer fixture.deinit();
    host_message_wakeup_state.initialized = true; // No OS pipe in this test.
    const context: WebviewTransportContext = .{
        .secret_key = @splat(0),
        .socket_handle = null,
        .transport_ready = false,
        .plaintext_transport = true,
    };
    var frame = "first\x00tail".*;
    enqueueHostTransportPlaintext(7, context, .{ .borrowed = &frame });
    @memset(&frame, '?');
    enqueueHostTransportPlaintext(9, context, .{ .owned = try allocator.dupeSentinel(u8, "second", 0) });
    hostBridgeQueueTrampoline(8, "final");
    var len: u32 = 1;
    try t.expect(popQueuedHostMessageBatch(0, &len) == null);
    try t.expectEqual(0, len);
    const batch = popQueuedHostMessageBatch(2, &len) orelse return error.EmptyBatch;
    defer freeCoreString(batch);
    try t.expectEqualStrings(
        \\[{"webviewId":7,"message":"first"},{"webviewId":9,"message":"second"}]
    , batch[0..len]);
    try t.expectEqual(0, batch[len]);
    var id: u32 = 0;
    const last = popNextQueuedHostMessage(&id) orelse return error.EmptyQueue;
    defer freeCoreString(last);
    try t.expectEqual(8, id);
    try t.expectEqualStrings("final", std.mem.span(last));
    try t.expect(popQueuedHostMessageBatch(1, &len) == null);
    try t.expectEqual(0, len);
}

export fn freeCoreString(value: ?[*:0]u8) void {
    if (value) |ptr_value| {
        const slice = std.mem.sliceTo(ptr_value, 0);
        allocator.free(@constCast(slice));
    }
}

// Every SDK uses the same worker and protocol. The dedicated Io pool is joined
// before unloading Core; no runtime callbacks run on its worker threads.
var updater_mutex: synchronization.Mutex = .init;
var updater_engine: ?*updater.Engine = null;
var updater_io: ?*std.Io.Threaded = null;

fn configureUpdaterInstallation(config: *updater_protocol.Config) bool {
    if (config.local.managed == null) return true;
    // Hosting identifiers can be URL components with spaces; the canonical
    // identity is scoped to local storage, independent of any cloud app name.
    if (!configureInstallation(.{ .storagePath = config.storage_path })) return false;
    installation_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer installation_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    config.installation_id = installation_id;
    return config.installation_id != null;
}

export fn updaterConfigure(json: [*:0]const u8) bool {
    clearLastError();
    updater_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer updater_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (std.mem.span(json).len > 16 * 1024) {
        setLastError("Updater configuration is too large", .{});
        return false;
    }
    var config = updater_protocol.loadConfig(allocator, coreIo(), std.mem.span(json)) catch |err| {
        setLastError("Invalid updater configuration: {s}", .{@errorName(err)});
        return false;
    };
    if (updater_engine) |engine| {
        defer config.deinit();
        const matches = std.mem.eql(u8, engine.config.exe_dir, config.exe_dir) and
            std.mem.eql(u8, engine.config.resources_dir, config.resources_dir) and
            std.mem.eql(u8, engine.config.channel_root, config.channel_root) and
            std.mem.eql(u8, engine.config.local.identifier, config.local.identifier) and
            std.mem.eql(u8, engine.config.local.channel, config.local.channel) and
            std.mem.eql(u8, engine.config.local.hash, config.local.hash);
        if (!matches) setLastError("Updater is already configured for another installation", .{});
        return matches;
    }
    if (config.local.managed != null) {
        // No cloud app ID is needed to load the canonical local identity. This
        // also handles standalone Updater imports before Insights SDK setup.
        if (!configureUpdaterInstallation(&config)) {
            config.deinit();
            setLastError("Failed to configure shared updater installation identity", .{});
            return false;
        }
    }
    const threaded = allocator.create(std.Io.Threaded) catch {
        config.deinit();
        setLastError("Failed to allocate updater worker", .{});
        return false;
    };
    threaded.* = std.Io.Threaded.init(allocator, .{});
    const engine = allocator.create(updater.Engine) catch {
        config.deinit();
        threaded.deinit();
        allocator.destroy(threaded);
        return false;
    };
    engine.* = updater.Engine.init(allocator, threaded.io(), config) catch |err| {
        config.deinit();
        allocator.destroy(engine);
        threaded.deinit();
        allocator.destroy(threaded);
        setLastError("Failed to initialize updater: {s}", .{@errorName(err)});
        return false;
    };
    engine.start() catch |err| {
        engine.deinit();
        allocator.destroy(engine);
        threaded.deinit();
        allocator.destroy(threaded);
        setLastError("Failed to start updater: {s}", .{@errorName(err)});
        return false;
    };
    updater_io = threaded;
    updater_engine = engine;
    return true;
}

fn ownedUpdaterString(json: []u8) ?[*:0]u8 {
    defer allocator.free(json);
    return (allocator.dupeSentinel(u8, json, 0) catch {
        setLastError("Failed to allocate updater response", .{});
        return null;
    }).ptr;
}

export fn updaterRequest(json: [*:0]const u8) ?[*:0]u8 {
    clearLastError();
    updater_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer updater_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const engine = updater_engine orelse {
        setLastError("Updater is not configured", .{});
        return null;
    };
    const response = engine.requestJson(std.mem.span(json)) catch |err| {
        setLastError("Failed to request updater operation: {s}", .{@errorName(err)});
        return null;
    };
    return ownedUpdaterString(response);
}

export fn updaterGetState() ?[*:0]u8 {
    clearLastError();
    updater_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer updater_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const engine = updater_engine orelse {
        setLastError("Updater is not configured", .{});
        return null;
    };
    return ownedUpdaterString(engine.stateJson() catch |err| {
        setLastError("Failed to read updater state: {s}", .{@errorName(err)});
        return null;
    });
}

export fn updaterGetEvents(after_sequence: u64, limit: u32) ?[*:0]u8 {
    clearLastError();
    updater_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer updater_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const engine = updater_engine orelse {
        setLastError("Updater is not configured", .{});
        return null;
    };
    return ownedUpdaterString(engine.eventsJson(after_sequence, limit) catch |err| {
        setLastError("Failed to read updater events: {s}", .{@errorName(err)});
        return null;
    });
}

export fn updaterShutdown() void {
    updater_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer updater_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (updater_engine) |engine| {
        engine.deinit();
        allocator.destroy(engine);
        updater_engine = null;
    }
    if (updater_io) |threaded| {
        threaded.deinit();
        allocator.destroy(threaded);
        updater_io = null;
    }
}

test "managed updater initializes canonical installation identity before Insights or SDK bootstrap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    installation_id = null;
    installation_scope = null;
    defer {
        installation_id = null;
        installation_scope = null;
    }
    var config: updater_protocol.Config = .{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .local = .{ .identifier = "dev.electrobun.managed-updater", .version = "1", .hash = "old", .channel = "canary", .name = "ManagedApp", .baseUrl = "" },
        .exe_dir = path,
        .resources_dir = path,
        .channel_root = path,
        .app_bundle_path = path,
        .storage_path = path,
        .base_url = "https://api.electrobun.dev",
    };
    defer config.deinit();
    try std.testing.expect(configureUpdaterInstallation(&config));
    try std.testing.expect(installation_id == null);
    config.local.managed = .{ .appId = "Managed App + Beta" };
    try std.testing.expect(configureUpdaterInstallation(&config));
    try std.testing.expect(installation_identity.validId(&config.installation_id.?));
    try std.testing.expect(insights_reporter == null);
    const same = try installation_identity.loadOrCreate(std.testing.allocator, std.testing.io, .{ .storagePath = path });
    try std.testing.expectEqualStrings(&same, &config.installation_id.?);
    const exposed = getInstallationId().?;
    defer freeCoreString(exposed);
    try std.testing.expectEqualStrings(&same, std.mem.span(exposed));
}

// The app installation exists independently of collection. Managed updates can
// load it without configuring Insights, starting a session, or creating a queue.
var installation_mutex: synchronization.Mutex = .init;
var installation_id: ?[32]u8 = null;
var installation_scope: ?[32]u8 = null;

fn configureInstallation(options: installation_identity.Options) bool {
    installation_identity.validate(options) catch return false;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(options.storagePath);
    var scope: [32]u8 = undefined;
    hash.final(&scope);
    installation_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer installation_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (installation_scope) |existing| return std.mem.eql(u8, &existing, &scope);
    const id = installation_identity.loadOrCreate(allocator, coreIo(), options) catch return false;
    installation_id = id;
    installation_scope = scope;
    return true;
}

export fn installationConfigure(json: [*:0]const u8) bool {
    const options = std.json.parseFromSlice(installation_identity.Options, allocator, std.mem.span(json), .{ .ignore_unknown_fields = true }) catch return false;
    defer options.deinit();
    return configureInstallation(options.value);
}

/// Caller releases the returned copy with freeCoreString.
export fn getInstallationId() ?[*:0]u8 {
    installation_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer installation_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const id = installation_id orelse return null;
    return (allocator.dupeSentinel(u8, &id, 0) catch return null).ptr;
}

test "shared installation ABI works without Insights and survives reporter shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(path);
    installation_id = null;
    installation_scope = null;
    defer {
        insightsShutdown();
        installation_id = null;
        installation_scope = null;
    }
    try std.testing.expect(getInstallationId() == null);
    try std.testing.expect(configureInstallation(.{ .storagePath = path }));
    try std.testing.expect(insights_reporter == null);
    try std.testing.expect(insightsGetInstallationId() == null);
    const local = getInstallationId().?;
    defer freeCoreString(local);
    try std.testing.expect(installation_identity.validId(std.mem.span(local)));
    const json = try std.json.Stringify.valueAlloc(a, insights.Options{
        .appId = "managed-app",
        .storagePath = path,
        .version = "1.0.0",
        .buildHash = "abc123",
        .channel = "stable",
        .enabled = false,
    }, .{});
    defer a.free(json);
    const json_z = try a.dupeSentinel(u8, json, 0);
    defer a.free(json_z);
    try std.testing.expect(insightsConfigure(json_z.ptr));
    const reporter_id = insightsGetInstallationId().?;
    defer freeCoreString(reporter_id);
    try std.testing.expectEqualStrings(std.mem.span(local), std.mem.span(reporter_id));
    try std.testing.expect(!insights_reporter.?.enabled);
    try std.testing.expect(!insights_reporter.?.session_active);
    insightsShutdown();
    const after = getInstallationId().?;
    defer freeCoreString(after);
    try std.testing.expectEqualStrings(std.mem.span(local), std.mem.span(after));
    try std.testing.expect(insightsGetInstallationId() == null);
}

// One independent reporter per application process. SDK shutdown joins its
// worker before unloading the core library. No update API is involved.
var insights_mutex: synchronization.Mutex = .init;
var insights_reporter: ?*insights.Reporter = null;
var insights_io: ?*std.Io.Threaded = null;

export fn insightsConfigure(json: [*:0]const u8) bool {
    const options = std.json.parseFromSlice(insights.Options, allocator, std.mem.span(json), .{ .ignore_unknown_fields = true }) catch return false;
    defer options.deinit();
    if (!configureInstallation(.{ .appId = options.value.appId, .storagePath = options.value.storagePath })) return false;
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    // Repeated SDK setup must not rotate an active session.
    if (insights_reporter != null) return true;
    const threaded = allocator.create(std.Io.Threaded) catch return false;
    threaded.* = std.Io.Threaded.init(allocator, .{});
    const reporter = allocator.create(insights.Reporter) catch {
        threaded.deinit();
        allocator.destroy(threaded);
        return false;
    };
    reporter.* = insights.Reporter.init(allocator, threaded.io(), options.value) catch {
        allocator.destroy(reporter);
        threaded.deinit();
        allocator.destroy(threaded);
        return false;
    };
    reporter.start() catch {
        reporter.deinit();
        allocator.destroy(reporter);
        threaded.deinit();
        allocator.destroy(threaded);
        return false;
    };
    insights_io = threaded;
    insights_reporter = reporter;
    return true;
}

export fn insightsTrack(name: [*:0]const u8, properties_json: [*:0]const u8) bool {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const reporter = insights_reporter orelse return false;
    reporter.track(std.mem.span(name), std.mem.span(properties_json)) catch return false;
    return true;
}

export fn insightsIdentify(user_id: ?[*:0]const u8) void {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (insights_reporter) |reporter| reporter.identify(if (user_id) |id| std.mem.span(id) else null) catch {};
}

export fn insightsReset() void {
    insightsIdentify(null);
}

export fn insightsSetEnabled(enabled: bool) void {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (insights_reporter) |reporter| reporter.setEnabled(enabled);
}

export fn insightsGetInstallationId() ?[*:0]u8 {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    const reporter = insights_reporter orelse return null;
    return (reporter.installationId(allocator) catch return null).ptr;
}

export fn insightsFlush() void {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (insights_reporter) |reporter| reporter.flush();
}

export fn insightsShutdown() void {
    insights_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer insights_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    if (insights_reporter) |reporter| {
        reporter.deinit();
        allocator.destroy(reporter);
        insights_reporter = null;
    }
    // Telemetry is the only user of this pool. Joining it matters for native
    // SDKs that unload the dynamic library immediately after shutdown.
    if (insights_io) |threaded| {
        threaded.deinit();
        allocator.destroy(threaded);
        insights_io = null;
    }
}

export fn getHostTransportDebugJSON() ?[*:0]u8 {
    clearLastError();

    host_transport_debug_mutex.lockUncancelable(coreIo());
    const debug = host_transport_debug_state;
    host_transport_debug_mutex.unlock(coreIo());

    pending_host_messages_mutex.lockUncancelable(coreIo());
    const pending_count = pending_host_messages.items.len - pending_host_messages_head;
    const wakeup_initialized = host_message_wakeup_state.initialized;
    const wakeup_signaled = host_message_wakeup_state.signaled;
    pending_host_messages_mutex.unlock(coreIo());

    pending_host_transport_sends_mutex.lockUncancelable(coreIo());
    const pending_socket_write_count = pending_host_transport_sends.items.len - pending_host_transport_sends_head;
    const socket_write_worker_started = pending_host_transport_send_worker_started;
    pending_host_transport_sends_mutex.unlock(coreIo());

    host_transport_mutex.lockUncancelable(coreIo());
    const socket_listener_started = host_transport_state.started;
    const socket_port = host_transport_state.port;
    host_transport_mutex.unlock(coreIo());

    const json = std.json.Stringify.valueAlloc(allocator, .{
        .socketListenerStarted = socket_listener_started,
        .socketPort = socket_port,
        .connections = debug.connections,
        .framesRead = debug.frames_read,
        .framesDispatched = debug.frames_dispatched,
        .decryptOk = debug.decrypt_ok,
        .decryptErrors = debug.decrypt_errors,
        .enqueued = debug.enqueued,
        .pendingHostMessages = pending_count,
        .wakeupInitialized = wakeup_initialized,
        .wakeupSignaled = wakeup_signaled,
        .wakeupSignals = debug.wakeup_signals,
        .wakeupWriteErrors = debug.wakeup_write_errors,
        .socketWriteQueued = debug.socket_write_queued,
        .pendingSocketWrites = pending_socket_write_count,
        .socketWriteWorkerStarted = socket_write_worker_started,
        .socketWriteFrames = debug.socket_write_frames,
        .socketWriteErrors = debug.socket_write_errors,
        .socketWriteStale = debug.socket_write_stale,
    }, .{}) catch |err| {
        setLastError("Failed to build host transport debug JSON: {s}", .{@errorName(err)});
        return null;
    };
    defer allocator.free(json);
    return allocator.dupeSentinel(u8, json, 0) catch |err| {
        setLastError("Failed to allocate host transport debug JSON: {s}", .{@errorName(err)});
        return null;
    };
}

export fn getHostMessageWakeupReadFD() c_int {
    clearLastError();
    if (builtin.os.tag == .windows) return -1;
    const io = coreIo();
    pending_host_messages_mutex.lockUncancelable(io);
    defer pending_host_messages_mutex.unlock(io);
    if (!ensureHostMessageWakeupInitializedLocked()) return -1;
    host_message_wakeup_state.pipe_requested = true;
    // A descriptor consumer may attach after a callback-only burst began.
    if (pending_host_messages_head < pending_host_messages.items.len) signalHostMessagePipeLocked();
    return @intCast(host_message_wakeup_state.read_fd orelse return -1);
}

// The runtime stream owns this duplicate. It may close it on error or EOF
// without invalidating the descriptor used to drain the core's wakeup pipe.
export fn duplicateHostMessageWakeupReadFD() c_int {
    if (builtin.os.tag == .windows) return -1;
    const fd = getHostMessageWakeupReadFD();
    if (fd < 0) return -1;
    return std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
}

fn ensureWebviewRuntimeConfigured() bool {
    if (!webview_runtime_state.configured) {
        setLastError("Webview runtime is not configured", .{});
        return false;
    }

    if (webview_runtime_state.preload_script == null or webview_runtime_state.preload_script_sandboxed == null) {
        setLastError("Webview runtime preload scripts are not configured", .{});
        return false;
    }

    return true;
}

fn parseWebviewSecretKey(secret_key: [*:0]const u8) ?WebviewSecretKey {
    const input = std.mem.trim(u8, std.mem.span(secret_key), " \t\r\n");
    var parsed: WebviewSecretKey = @splat(0);
    var iterator = std.mem.splitScalar(u8, input, ',');
    var index: usize = 0;

    while (iterator.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len == 0) {
            continue;
        }
        if (index >= parsed.len) {
            setLastError("Webview secret key must contain exactly {d} bytes", .{Aes256Gcm.key_length});
            return null;
        }
        parsed[index] = std.fmt.parseInt(u8, trimmed, 10) catch |err| {
            setLastError("Failed to parse webview secret key byte: {s}", .{@errorName(err)});
            return null;
        };
        index += 1;
    }

    if (index != parsed.len) {
        setLastError("Webview secret key must contain exactly {d} bytes", .{Aes256Gcm.key_length});
        return null;
    }

    return parsed;
}

fn streamFromSocketHandle(handle: std.posix.socket_t) std.Io.net.Stream {
    return .{ .socket = .{ .handle = handle, .address = undefined } };
}

fn shutdownSocketHandle(handle: std.posix.socket_t) void {
    streamFromSocketHandle(handle).shutdown(coreIo(), .both) catch {};
}

fn clearWebviewSocketHandleIfCurrent(webview_id: u32, handle: std.posix.socket_t) void {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());

    const state = webview_registry.getPtr(webview_id) orelse return;
    if (state.socket_handle != null and state.socket_handle.? == handle) {
        state.socket_handle = null;
        state.transport_ready = false;
    }
}

fn closeAndClearWebviewSocketHandle(webview_id: u32) void {
    var handle_to_close: ?std.posix.socket_t = null;

    webview_registry_mutex.lockUncancelable(coreIo());
    if (webview_registry.getPtr(webview_id)) |state| {
        handle_to_close = state.socket_handle;
        state.socket_handle = null;
        state.transport_ready = false;
    }
    webview_registry_mutex.unlock(coreIo());

    if (handle_to_close) |handle| {
        shutdownSocketHandle(handle);
    }
}

const WebviewSocketClaim = enum { accepted, unauthorized, busy };

fn attachWebviewSocketHandle(webview_id: u32, handle: std.posix.socket_t, protocol: []const u8) WebviewSocketClaim {
    if (!std.mem.startsWith(u8, protocol, websocket_protocol_prefix) or
        protocol.len != websocket_protocol_prefix.len + @sizeOf(WebviewSocketToken)) return .unauthorized;
    const token: WebviewSocketToken = protocol[websocket_protocol_prefix.len..][0..64].*;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const state = webview_registry.getPtr(webview_id) orelse return .unauthorized;
    if (state.sandbox or !std.crypto.timing_safe.eql(WebviewSocketToken, token, state.socket_token)) return .unauthorized;
    // Claim under the same lock as authentication, before sending HTTP 101.
    // A second connection must never evict the live, authenticated transport.
    if (state.socket_handle != null) return .busy;
    state.socket_handle = handle;
    state.transport_ready = false;
    return .accepted;
}

const WebviewTransportContext = struct {
    secret_key: WebviewSecretKey,
    socket_handle: ?std.posix.socket_t,
    transport_ready: bool,
    plaintext_transport: bool,
};

fn lookupWebviewTransportContext(webview_id: u32) ?WebviewTransportContext {
    const state = lookupWebviewState(webview_id) orelse return null;
    return .{
        .secret_key = state.secret_key,
        .socket_handle = state.socket_handle,
        .transport_ready = state.transport_ready,
        .plaintext_transport = state.plaintext_transport,
    };
}

fn markWebviewTransportReady(webview_id: u32, handle: std.posix.socket_t) void {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());

    const state = webview_registry.getPtr(webview_id) orelse return;
    if (state.socket_handle != null and state.socket_handle.? == handle) {
        state.transport_ready = true;
    }
}

fn isCurrentWebviewSocketHandle(webview_id: u32, handle: std.posix.socket_t) bool {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());

    const state = webview_registry.getPtr(webview_id) orelse return false;
    return state.socket_handle != null and state.socket_handle.? == handle;
}

fn decodeBase64Alloc(input: []const u8) ![]u8 {
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(input);
    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, input);
    return decoded;
}

fn parseRequestHeaderValue(headers: []const u8, header_name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();

    while (lines.next()) |line| {
        if (line.len == 0) {
            break;
        }
        const separator_index = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..separator_index];
        if (!std.ascii.eqlIgnoreCase(name, header_name)) {
            continue;
        }
        return std.mem.trim(u8, line[separator_index + 1 ..], " \t");
    }

    return null;
}

fn parseWebviewIdFromTarget(target: []const u8) ?u32 {
    const query_index = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    const path = target[0..query_index];
    if (!std.mem.eql(u8, path, "/socket")) {
        return null;
    }

    const query = target[query_index + 1 ..];
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const separator_index = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const name = pair[0..separator_index];
        if (!std.mem.eql(u8, name, "webviewId")) {
            continue;
        }
        const value = pair[separator_index + 1 ..];
        return std.fmt.parseInt(u32, value, 10) catch null;
    }

    return null;
}

fn writeSimpleHttpResponse(out: *std.Io.Writer, status: []const u8, body: []const u8) !void {
    try out.print(
        "HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status, body.len, body },
    );
    try out.flush();
}

fn writeWebSocketHandshake(out: *std.Io.Writer, websocket_key: []const u8, protocol: []const u8) !void {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(websocket_key);
    sha1.update(websocket_magic);

    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha1.final(&digest);

    var accept_buffer: [std.base64.standard.Encoder.calcSize(digest.len)]u8 = undefined;
    const accept_value = std.base64.standard.Encoder.encode(&accept_buffer, &digest);

    try out.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\nSec-WebSocket-Protocol: {s}\r\n\r\n",
        .{ accept_value, protocol },
    );
    try out.flush();
}

const WebSocketFrame = struct {
    opcode: u8,
    payload: []u8,
};

const WebSocketFrameFragment = struct {
    fin: bool,
    opcode: u8,
    payload: []u8,
};

fn readWebSocketFrameFragment(reader: *std.Io.Reader) !WebSocketFrameFragment {
    var header: [2]u8 = undefined;
    reader.readSliceAll(&header) catch |err| switch (err) {
        error.EndOfStream => return error.ConnectionClosed,
        else => return err,
    };

    const fin = (header[0] & 0x80) != 0;
    const opcode = header[0] & 0x0F;
    const masked = (header[1] & 0x80) != 0;
    var payload_len: usize = header[1] & 0x7F;

    if (!masked) {
        return error.InvalidWebSocketFrame;
    }
    if (!fin and opcode >= 0x8) {
        return error.InvalidWebSocketFrame;
    }

    if (payload_len == 126) {
        var extended: [2]u8 = undefined;
        try reader.readSliceAll(&extended);
        payload_len = (@as(usize, extended[0]) << 8) | @as(usize, extended[1]);
    } else if (payload_len == 127) {
        var extended: [8]u8 = undefined;
        try reader.readSliceAll(&extended);
        var parsed_len: u64 = 0;
        for (extended) |byte| {
            parsed_len = (parsed_len << 8) | @as(u64, byte);
        }
        payload_len = std.math.cast(usize, parsed_len) orelse return error.WebSocketFrameTooLarge;
    }

    if (payload_len > websocket_payload_limit) {
        return error.WebSocketFrameTooLarge;
    }

    var mask: [4]u8 = undefined;
    try reader.readSliceAll(&mask);

    const payload = try allocator.alloc(u8, payload_len);
    errdefer allocator.free(payload);
    try reader.readSliceAll(payload);

    for (payload, 0..) |*byte, index| {
        byte.* ^= mask[index % mask.len];
    }

    return .{
        .fin = fin,
        .opcode = opcode,
        .payload = payload,
    };
}

fn readWebSocketFrame(reader: *std.Io.Reader) !WebSocketFrame {
    const first = try readWebSocketFrameFragment(reader);

    if (first.fin or first.opcode >= 0x8) {
        return .{
            .opcode = first.opcode,
            .payload = first.payload,
        };
    }

    if (first.opcode == 0x0) {
        allocator.free(first.payload);
        return error.InvalidWebSocketFrame;
    }

    // Chromium may fragment large client sends; reassemble continuation frames before dispatch.
    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(allocator);

    payload.appendSlice(allocator, first.payload) catch |err| {
        allocator.free(first.payload);
        return err;
    };
    allocator.free(first.payload);

    while (true) {
        const next = try readWebSocketFrameFragment(reader);
        defer allocator.free(next.payload);

        if (next.opcode >= 0x8) {
            continue;
        }
        if (next.opcode != 0x0) {
            return error.InvalidWebSocketFrame;
        }
        if (payload.items.len + next.payload.len > websocket_payload_limit) {
            return error.WebSocketFrameTooLarge;
        }

        try payload.appendSlice(allocator, next.payload);

        if (next.fin) {
            break;
        }
    }

    return .{
        .opcode = first.opcode,
        .payload = try payload.toOwnedSlice(allocator),
    };
}

fn writeWebSocketFrame(stream: std.Io.net.Stream, opcode: u8, payload: []const u8) !void {
    var header: [10]u8 = undefined;
    var header_len: usize = 0;

    header[header_len] = 0x80 | (opcode & 0x0F);
    header_len += 1;

    if (payload.len <= 125) {
        header[header_len] = @intCast(payload.len);
        header_len += 1;
    } else if (payload.len <= std.math.maxInt(u16)) {
        header[header_len] = 126;
        header_len += 1;
        header[header_len] = @intCast((payload.len >> 8) & 0xFF);
        header[header_len + 1] = @intCast(payload.len & 0xFF);
        header_len += 2;
    } else {
        header[header_len] = 127;
        header_len += 1;
        var shift: u6 = 56;
        while (true) {
            header[header_len] = @intCast((@as(u64, @intCast(payload.len)) >> shift) & 0xFF);
            header_len += 1;
            if (shift == 0) {
                break;
            }
            shift -= 8;
        }
    }

    var write_buffer: [1024]u8 = undefined;
    var stream_writer = stream.writer(coreIo(), &write_buffer);
    const out = &stream_writer.interface;
    try out.writeAll(header[0..header_len]);
    if (payload.len > 0) {
        try out.writeAll(payload);
    }
    try out.flush();
}

fn writeWebSocketFrameSerialized(stream: std.Io.net.Stream, opcode: u8, payload: []const u8) !void {
    host_transport_socket_write_mutex.lockUncancelable(coreIo());
    defer host_transport_socket_write_mutex.unlock(coreIo());
    try writeWebSocketFrame(stream, opcode, payload);
}

fn compactPendingHostTransportSendsLocked() void {
    if (pending_host_transport_sends_head == 0) {
        return;
    }

    const len = pending_host_transport_sends.items.len;
    if (pending_host_transport_sends_head >= len) {
        pending_host_transport_sends.clearRetainingCapacity();
        pending_host_transport_sends_head = 0;
        return;
    }

    if (pending_host_transport_sends_head < 1024 and pending_host_transport_sends_head * 2 < len) {
        return;
    }

    const remaining = len - pending_host_transport_sends_head;
    std.mem.copyForwards(
        PendingHostTransportSend,
        pending_host_transport_sends.items[0..remaining],
        pending_host_transport_sends.items[pending_host_transport_sends_head..len],
    );
    pending_host_transport_sends.shrinkRetainingCapacity(remaining);
    pending_host_transport_sends_head = 0;
}

fn hostTransportSendWorker() void {
    while (true) {
        pending_host_transport_sends_mutex.lockUncancelable(coreIo());
        while (pending_host_transport_sends_head >= pending_host_transport_sends.items.len) {
            compactPendingHostTransportSendsLocked();
            pending_host_transport_sends_condition.waitUncancelable(coreIo(), &pending_host_transport_sends_mutex);
        }
        const entry = pending_host_transport_sends.items[pending_host_transport_sends_head];
        pending_host_transport_sends_head += 1;
        compactPendingHostTransportSendsLocked();
        pending_host_transport_sends_mutex.unlock(coreIo());

        defer {
            allocator.free(entry.payload);
            pending_host_transport_sends_mutex.lockUncancelable(coreIo());
            pending_host_transport_send_bytes -= entry.payload.len;
            pending_host_transport_sends_mutex.unlock(coreIo());
        }

        if (!isCurrentWebviewSocketHandle(entry.webview_id, entry.socket_handle)) {
            incrementHostTransportDebug("socket_write_stale");
            continue;
        }

        const stream = streamFromSocketHandle(entry.socket_handle);
        writeWebSocketFrameSerialized(stream, entry.opcode, entry.payload) catch {
            incrementHostTransportDebug("socket_write_errors");
            clearWebviewSocketHandleIfCurrent(entry.webview_id, entry.socket_handle);
            continue;
        };
        incrementHostTransportDebug("socket_write_frames");
    }
}

fn ensureHostTransportSendWorkerStarted() bool {
    pending_host_transport_sends_mutex.lockUncancelable(coreIo());
    defer pending_host_transport_sends_mutex.unlock(coreIo());

    if (pending_host_transport_send_worker_started) {
        return true;
    }

    const thread = std.Thread.spawn(.{}, hostTransportSendWorker, .{}) catch |err| {
        setLastError("Failed to start host transport send worker: {s}", .{@errorName(err)});
        return false;
    };
    thread.detach();
    pending_host_transport_send_worker_started = true;
    return true;
}

fn enqueueHostTransportSend(webview_id: u32, socket_handle: std.posix.socket_t, opcode: u8, payload: []u8) bool {
    if (payload.len > websocket_payload_limit) {
        allocator.free(payload);
        return false; // The caller delivers the unchanged message through the native bridge.
    }
    if (!ensureHostTransportSendWorkerStarted()) {
        allocator.free(payload);
        return false;
    }

    pending_host_transport_sends_mutex.lockUncancelable(coreIo());
    defer pending_host_transport_sends_mutex.unlock(coreIo());

    if (payload.len > websocket_backpressure_limit - pending_host_transport_send_bytes) {
        allocator.free(payload);
        return false;
    }
    pending_host_transport_sends.append(allocator, .{
        .webview_id = webview_id,
        .socket_handle = socket_handle,
        .opcode = opcode,
        .payload = payload,
    }) catch |err| {
        allocator.free(payload);
        setLastError("Failed to queue host transport send: {s}", .{@errorName(err)});
        return false;
    };
    pending_host_transport_send_bytes += payload.len;
    incrementHostTransportDebug("socket_write_queued");
    pending_host_transport_sends_condition.signal(coreIo());
    return true;
}

fn encryptHostTransportPacket(message_json: []const u8, secret_key: WebviewSecretKey) ![]u8 {
    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    coreIo().random(&nonce);

    const ciphertext = try allocator.alloc(u8, message_json.len);
    defer allocator.free(ciphertext);

    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    Aes256Gcm.encrypt(ciphertext, &tag, message_json, "", nonce, secret_key);

    return PendingHostMessage.encodePacket(allocator, ciphertext, &nonce, &tag);
}

fn decryptHostTransportPacket(message_json: []const u8, secret_key: WebviewSecretKey) ![:0]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, message_json, .{});
    defer parsed.deinit();

    if (parsed.value != .object) {
        return error.InvalidTransportPacket;
    }

    const encrypted_data_value = parsed.value.object.get("encryptedData") orelse return error.InvalidTransportPacket;
    const iv_value = parsed.value.object.get("iv") orelse return error.InvalidTransportPacket;
    const tag_value = parsed.value.object.get("tag") orelse return error.InvalidTransportPacket;

    if (encrypted_data_value != .string or iv_value != .string or tag_value != .string) {
        return error.InvalidTransportPacket;
    }

    const encrypted_data = try decodeBase64Alloc(encrypted_data_value.string);
    defer allocator.free(encrypted_data);
    const nonce_bytes = try decodeBase64Alloc(iv_value.string);
    defer allocator.free(nonce_bytes);
    const tag_bytes = try decodeBase64Alloc(tag_value.string);
    defer allocator.free(tag_bytes);

    if (nonce_bytes.len != Aes256Gcm.nonce_length or tag_bytes.len != Aes256Gcm.tag_length) {
        return error.InvalidTransportPacket;
    }

    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    @memcpy(nonce[0..], nonce_bytes);

    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    @memcpy(tag[0..], tag_bytes);

    const plaintext = try allocator.allocSentinel(u8, encrypted_data.len, 0);
    errdefer allocator.free(plaintext);
    try Aes256Gcm.decrypt(plaintext, encrypted_data, tag, "", nonce, secret_key);
    return plaintext;
}

fn isPlaintextHostTransportPacket(message_json: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, message_json, .{}) catch return false;
    defer parsed.deinit();

    if (parsed.value != .object) return false;
    const type_value = parsed.value.object.get("type") orelse return false;
    if (type_value != .string) return false;

    return std.mem.eql(u8, type_value.string, "message") or
        std.mem.eql(u8, type_value.string, "request") or
        std.mem.eql(u8, type_value.string, "response");
}

fn enqueueHostTransportPlaintext(webview_id: u32, context: WebviewTransportContext, plaintext: PendingHostMessage.Plaintext) void {
    if (context.socket_handle) |socket_handle| {
        markWebviewTransportReady(webview_id, socket_handle);
    }

    const entry = PendingHostMessage.init(allocator, webview_id, plaintext) catch return;
    enqueuePendingHostMessage(entry);
}

fn dispatchHostTransportMessage(webview_id: u32, encrypted_packet: []const u8) void {
    incrementHostTransportDebug("frames_dispatched");
    const context = lookupWebviewTransportContext(webview_id) orelse return;

    const plaintext = decryptHostTransportPacket(encrypted_packet, context.secret_key) catch {
        if (context.plaintext_transport and isPlaintextHostTransportPacket(encrypted_packet)) {
            enqueueHostTransportPlaintext(webview_id, context, .{ .borrowed = encrypted_packet });
            return;
        }
        incrementHostTransportDebug("decrypt_errors");
        return;
    };
    incrementHostTransportDebug("decrypt_ok");
    enqueueHostTransportPlaintext(webview_id, context, .{ .owned = plaintext });
}

fn handleHostTransportConnection(stream: std.Io.net.Stream) void {
    const io = coreIo();
    incrementHostTransportDebug("connections");
    defer stream.close(io);

    var read_buffer: [16 * 1024]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);
    const in = &stream_reader.interface;
    const out = &stream_writer.interface;
    var server = std.http.Server.init(in, out);
    const request = server.receiveHead() catch return;

    const websocket_key = parseRequestHeaderValue(request.head_buffer, "Sec-WebSocket-Key") orelse {
        writeSimpleHttpResponse(out, "400 Bad Request", "Missing Sec-WebSocket-Key") catch {};
        return;
    };
    const webview_id = parseWebviewIdFromTarget(request.head.target) orelse {
        writeSimpleHttpResponse(out, "400 Bad Request", "Missing webviewId") catch {};
        return;
    };

    const protocol = parseRequestHeaderValue(request.head_buffer, "Sec-WebSocket-Protocol") orelse "";
    switch (attachWebviewSocketHandle(webview_id, stream.socket.handle, protocol)) {
        .unauthorized => {
            writeSimpleHttpResponse(out, "403 Forbidden", "Unauthorized transport") catch {};
            return;
        },
        .busy => {
            writeSimpleHttpResponse(out, "409 Conflict", "Transport already connected") catch {};
            return;
        },
        .accepted => {},
    }
    defer clearWebviewSocketHandleIfCurrent(webview_id, stream.socket.handle);
    writeWebSocketHandshake(out, websocket_key, protocol) catch return;

    // Any bytes the client sent after the HTTP head remain buffered in `in`,
    // so WebSocket frames are read from the same reader.
    while (true) {
        const frame = readWebSocketFrame(in) catch |err| switch (err) {
            error.ConnectionClosed => break,
            else => break,
        };
        incrementHostTransportDebug("frames_read");
        defer allocator.free(frame.payload);
        if (!isCurrentWebviewSocketHandle(webview_id, stream.socket.handle)) break;

        switch (frame.opcode) {
            0x1 => dispatchHostTransportMessage(webview_id, frame.payload),
            0x8 => {
                writeWebSocketFrameSerialized(stream, 0x8, "") catch {};
                break;
            },
            0x9 => writeWebSocketFrameSerialized(stream, 0xA, frame.payload) catch break,
            else => {},
        }
    }
}

fn listenHostTransport(address: std.Io.net.IpAddress) HostTransportListenError!std.Io.net.Server {
    if (builtin.os.tag == .windows) {
        return windows_host_transport_listener.open(address);
    }
    return address.listen(coreIo(), .{ .reuse_address = false });
}

fn closeHostTransportServer(server: *std.Io.net.Server) void {
    if (builtin.os.tag == .windows) {
        windows_host_transport_listener.close(server);
    } else {
        server.deinit(coreIo());
    }
}

fn hostTransportAcceptLoop(server: std.Io.net.Server) void {
    const io = coreIo();
    var listener = server;
    defer closeHostTransportServer(&listener);
    while (true) {
        const connection_stream = listener.accept(io) catch break;
        const thread = std.Thread.spawn(.{}, handleHostTransportConnection, .{connection_stream}) catch {
            connection_stream.close(io);
            continue;
        };
        thread.detach();
    }

    host_transport_mutex.lockUncancelable(coreIo());
    host_transport_state.started = false;
    host_transport_state.port = 0;
    host_transport_mutex.unlock(coreIo());
}

fn startHostTransportServer(requested_port: u32) bool {
    host_transport_mutex.lockUncancelable(coreIo());
    defer host_transport_mutex.unlock(coreIo());

    if (host_transport_state.started) {
        webview_runtime_state.rpc_port = host_transport_state.port;
        return true;
    }

    var current_port: u16 = if (requested_port == 0)
        websocket_port_range_start
    else
        std.math.cast(u16, requested_port) orelse {
            setLastError("Requested websocket port is out of range: {d}", .{requested_port});
            return false;
        };
    const port_limit: u16 = if (requested_port == 0)
        websocket_port_range_end
    else
        current_port;

    while (true) {
        const address = std.Io.net.IpAddress.parse("127.0.0.1", current_port) catch |err| {
            setLastError("Failed to parse websocket listen address: {s}", .{@errorName(err)});
            return false;
        };

        // Each process owns its webview IDs and encryption keys. Zig's
        // Unix keeps address reuse disabled. Windows additionally sets
        // SO_EXCLUSIVEADDRUSE before bind because reuse_address=false alone
        // does not request exclusive ownership in Zig's current AFD path.
        var server = listenHostTransport(address) catch |err| switch (err) {
            error.AddressInUse => {
                if (current_port == port_limit) {
                    break;
                }
                current_port += 1;
                continue;
            },
            else => {
                setLastError("Failed to start websocket server: {s}", .{@errorName(err)});
                return false;
            },
        };

        // The loop always binds a concrete port, so the bound port is known.
        const actual_port = current_port;
        const thread = std.Thread.spawn(.{}, hostTransportAcceptLoop, .{server}) catch |err| {
            closeHostTransportServer(&server);
            setLastError("Failed to spawn websocket server thread: {s}", .{@errorName(err)});
            return false;
        };
        thread.detach();

        host_transport_state.started = true;
        host_transport_state.port = actual_port;
        webview_runtime_state.rpc_port = actual_port;
        return true;
    }

    setLastError("Unable to find an available websocket port", .{});
    return false;
}

fn buildElectrobunPreload(
    webview_id: u32,
    window_id: u32,
    secret_key: [*:0]const u8,
    sandbox: bool,
) ?[:0]u8 {
    if (!ensureWebviewRuntimeConfigured()) {
        return null;
    }

    if (sandbox) {
        const sandboxed_preload_script = webview_runtime_state.preload_script_sandboxed.?;
        return allocPrintZ(
            allocator,
            \\window.__electrobunPlatform = "{s}";
            \\window.__electrobunWebviewId = {d};
            \\window.__electrobunWindowId = {d};
            \\window.__electrobunEventBridge = window.__electrobunEventBridge || window.webkit?.messageHandlers?.eventBridge || window.eventBridge || window.chrome?.webview?.hostObjects?.eventBridge;
            \\window.__electrobunInternalBridge = window.__electrobunInternalBridge || window.webkit?.messageHandlers?.internalBridge || window.internalBridge || window.chrome?.webview?.hostObjects?.internalBridge;
            \\{s}
        ,
            .{ @tagName(builtin.os.tag), webview_id, window_id, sandboxed_preload_script },
        ) catch |err| {
            setLastError("Failed to build sandboxed preload script: {s}", .{@errorName(err)});
            return null;
        };
    }

    const preload_script = webview_runtime_state.preload_script.?;
    const state = lookupWebviewState(webview_id) orelse return null;
    return allocPrintZ(
        allocator,
        \\window.__electrobunPlatform = "{s}";
        \\window.__electrobunWebviewId = {d};
        \\window.__electrobunWindowId = {d};
        \\window.__electrobunHostSocketPort = {d};
        \\window.__electrobunRpcSocketPort = {d};
        \\window.__electrobunHostSocketToken = "{s}";
        \\window.__electrobunSecretKeyBytes = [{s}];
        \\window.__electrobunEventBridge = window.__electrobunEventBridge || window.webkit?.messageHandlers?.eventBridge || window.eventBridge || window.chrome?.webview?.hostObjects?.eventBridge;
        \\window.__electrobunInternalBridge = window.__electrobunInternalBridge || window.webkit?.messageHandlers?.internalBridge || window.internalBridge || window.chrome?.webview?.hostObjects?.internalBridge;
        \\window.__electrobunHostBridge = window.__electrobunHostBridge || window.__electrobunBunBridge || window.webkit?.messageHandlers?.hostBridge || window.webkit?.messageHandlers?.bunBridge || window.hostBridge || window.bunBridge || window.chrome?.webview?.hostObjects?.hostBridge || window.chrome?.webview?.hostObjects?.bunBridge;
        \\window.__electrobunBunBridge = window.__electrobunBunBridge || window.webkit?.messageHandlers?.bunBridge || window.bunBridge || window.chrome?.webview?.hostObjects?.bunBridge;
        \\{s}
    ,
        .{
            @tagName(builtin.os.tag),
            webview_id,
            window_id,
            webview_runtime_state.rpc_port,
            webview_runtime_state.rpc_port,
            state.socket_token,
            std.mem.span(secret_key),
            preload_script,
        },
    ) catch |err| {
        setLastError("Failed to build preload script: {s}", .{@errorName(err)});
        return null;
    };
}

/// Select the optional WebSocket transport before configuring the runtime.
/// Native IPC is always available. A process cannot change this choice after
/// initialization: disabling an already-started listener would leave live
/// connections and accept threads behind.
export fn setWebviewHostTransportEnabled(enabled: bool) bool {
    clearLastError();
    webview_runtime_config_mutex.lockUncancelable(coreIo());
    defer webview_runtime_config_mutex.unlock(coreIo());
    if (webview_runtime_state.configured and webview_runtime_state.host_transport_enabled != enabled) {
        setLastError("Webview RPC transport cannot change after runtime initialization", .{});
        return false;
    }
    webview_runtime_state.host_transport_enabled = enabled;
    return true;
}

export fn configureWebviewRuntime(
    rpc_port: u32,
    preload_script: [*:0]const u8,
    preload_script_sandboxed: [*:0]const u8,
) bool {
    clearLastError();
    webview_runtime_config_mutex.lockUncancelable(coreIo());
    defer webview_runtime_config_mutex.unlock(coreIo());

    webview_runtime_state.rpc_port = 0;

    if (!replaceOptionalOwnedZ(&webview_runtime_state.preload_script, preload_script)) {
        return false;
    }

    if (!replaceOptionalOwnedZ(
        &webview_runtime_state.preload_script_sandboxed,
        preload_script_sandboxed,
    )) {
        return false;
    }

    if (webview_runtime_state.host_transport_enabled and !startHostTransportServer(rpc_port)) {
        return false;
    }

    webview_runtime_state.configured = true;
    return true;
}

fn nativeWrapperFileName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "libNativeWrapper.dll",
        .macos => "libNativeWrapper.dylib",
        else => "libNativeWrapper.so",
    };
}

fn resolveNativeWrapperPath() ![]u8 {
    const exe_path = try std.process.executablePathAlloc(coreIo(), allocator);
    defer allocator.free(exe_path);

    const exe_dir = std.fs.path.dirname(exe_path) orelse return error.InvalidExePath;
    return std.fs.path.join(allocator, &.{ exe_dir, nativeWrapperFileName() });
}

fn ensureNativeWrapperLoaded() bool {
    if (native_wrapper_loaded.load(.acquire)) {
        return true;
    }

    const native_wrapper_path = resolveNativeWrapperPath() catch |err| {
        setLastError("Failed to resolve native wrapper path: {s}", .{@errorName(err)});
        return false;
    };

    var native_wrapper = CoreDynLib.open(native_wrapper_path) catch |err| {
        setLastError("Failed to open native wrapper at {s}: {s}", .{
            native_wrapper_path,
            @errorName(err),
        });
        allocator.free(native_wrapper_path);
        return false;
    };

    const start_event_loop = native_wrapper.lookup(
        StartEventLoopFn,
        "startEventLoop",
    ) orelse {
        setLastError("Native wrapper is missing startEventLoop", .{});
        native_wrapper.close();
        allocator.free(native_wrapper_path);
        return false;
    };

    const force_exit = native_wrapper.lookup(
        ForceExitFn,
        "forceExit",
    ) orelse {
        setLastError("Native wrapper is missing forceExit", .{});
        native_wrapper.close();
        allocator.free(native_wrapper_path);
        return false;
    };

    native_wrapper_state = .{
        .lib = native_wrapper,
        .path = native_wrapper_path,
        .start_event_loop = start_event_loop,
        .force_exit = force_exit,
    };
    native_wrapper_loaded.store(true, .release);
    return true;
}

fn lookupNativeSymbol(comptime T: type, comptime name: [:0]const u8) ?T {
    if (!ensureNativeWrapperLoaded()) {
        return null;
    }

    return native_wrapper_state.lib.lookup(T, name) orelse {
        setLastError("Native wrapper is missing {s}", .{name});
        return null;
    };
}

// Platform-specific wrapper capabilities are optional so adding one does not
// expand the common NativeWrapper ABI required from every operating system.
fn lookupOptionalNativeSymbol(comptime T: type, comptime name: [:0]const u8) ?T {
    if (!ensureNativeWrapperLoaded()) {
        return null;
    }
    return native_wrapper_state.lib.lookup(T, name);
}

const secrets = @import("secrets.zig");

fn resolveSecretService() ?secrets.Service {
    // Workers may use the published process-lifetime wrapper, never initialize
    // the UI library concurrently or mutate Core's shared error state.
    if (!native_wrapper_loaded.load(.acquire)) return null;
    const call = native_wrapper_state.lib.lookup(secrets.Native, "electrobunNativeSecret") orelse return null;
    return .{ .scope = secrets.currentScope(allocator, coreIo()) catch return null, .call = call };
}

export fn electrobunSecret(op: u32, key: ?[*]const u8, key_len: u32, data: ?[*]u8, data_len: u32, used: ?*u32) u32 {
    return secrets.perform(op, key, key_len, data, data_len, used, in_native_event_loop, resolveSecretService);
}

test "secret ABI rejects native loop calls before accessing any store" {
    const previous = in_native_event_loop;
    in_native_event_loop = true;
    defer in_native_event_loop = previous;
    var used: u32 = 1;
    var data: [2048]u8 = @splat(1);
    try std.testing.expectEqual(@as(u32, 8), electrobunSecret(1, "key", 3, &data, data.len, &used));
    try std.testing.expect(used == 0 and data[0] == 0);
}

fn createNativeTrayForState(tray_id: u32, state: *TrayState) bool {
    const CreateNativeTrayFn = *const fn (
        u32,
        [*:0]const u8,
        [*:0]const u8,
        bool,
        u32,
        u32,
        ?StatusItemHandler,
    ) callconv(.c) TrayPtr;
    const SetNativeTrayMenuFn = *const fn (TrayPtr, [*:0]const u8) callconv(.c) void;

    const create_native_tray = lookupNativeSymbol(CreateNativeTrayFn, "createTray") orelse return false;
    if (!configureRuntimeMenuCallbacks()) return false;
    const tray_ptr = create_native_tray(
        tray_id,
        state.title.ptr,
        if (state.native_image != null) "" else state.image.ptr,
        state.is_template,
        state.width,
        state.height,
        state.handler,
    );

    if (tray_ptr == null) {
        setLastError("Failed to create tray", .{});
        return false;
    }

    state.ptr = tray_ptr;
    state.visible = true;

    if (state.native_image) |image| {
        const call = imageSymbol(native_image.Tray, "electrobunNativeSetTrayImage");
        if (call == null or image.apply(tray_ptr.?, state.is_template, call.?) != .ok) {
            hideNativeTray(state);
            setLastError("Failed to restore tray image", .{});
            return false;
        }
    }

    const restored = state.options.restore(tray_ptr, state.menu_config, lookupOptionalNativeSymbol);
    if (restored != .ok) {
        hideNativeTray(state);
        setLastError("Failed to restore tray options: {s}", .{@tagName(restored)});
        return false;
    }
    if (!state.options.live_menu) {
        if (state.menu_config) |menu_config| {
            const set_native_tray_menu = lookupNativeSymbol(SetNativeTrayMenuFn, "setTrayMenu") orelse {
                hideNativeTray(state);
                return false;
            };
            set_native_tray_menu(tray_ptr, menu_config.ptr);
        }
    }

    return true;
}

fn hideNativeTray(state: *TrayState) void {
    const RemoveNativeTrayFn = *const fn (TrayPtr) callconv(.c) void;

    if (state.ptr) |tray_ptr| {
        const remove_native_tray = lookupNativeSymbol(RemoveNativeTrayFn, "removeTray") orelse {
            state.ptr = null;
            state.visible = false;
            return;
        };
        remove_native_tray(tray_ptr);
    }

    state.ptr = null;
    state.visible = false;
}

fn lookupWindowState(window_id: u32) ?WindowState {
    window_registry_mutex.lockUncancelable(coreIo());
    defer window_registry_mutex.unlock(coreIo());
    const state = window_registry.get(window_id) orelse return null;
    return if (state.rolling_back) null else state;
}

fn requireWindowPtr(window_id: u32) WindowPtr {
    const window_ptr = getWindowPointer(window_id);
    if (window_ptr == null) {
        setLastError("Window {d} not found", .{window_id});
    }
    return window_ptr;
}

fn lookupWebviewState(webview_id: u32) ?WebviewState {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    return webview_registry.get(webview_id);
}

fn lookupWebviewPtr(webview_id: u32) WebviewPtr {
    const state = lookupWebviewState(webview_id) orelse return null;
    return state.ptr;
}

fn lookupWebviewHostId(webview_id: u32) ?u32 {
    const state = lookupWebviewState(webview_id) orelse return null;
    return state.host_webview_id;
}

fn requireWebviewPtr(webview_id: u32) WebviewPtr {
    const webview_ptr = lookupWebviewPtr(webview_id);
    if (webview_ptr == null) {
        setLastError("Webview {d} not found", .{webview_id});
    }
    return webview_ptr;
}

fn lookupWgpuViewState(wgpu_view_id: u32) ?WgpuViewState {
    wgpu_view_registry_mutex.lockUncancelable(coreIo());
    defer wgpu_view_registry_mutex.unlock(coreIo());
    return wgpu_view_registry.get(wgpu_view_id);
}

fn lookupWgpuViewPtr(wgpu_view_id: u32) WgpuViewPtr {
    const state = lookupWgpuViewState(wgpu_view_id) orelse return null;
    return state.ptr;
}

fn requireWgpuViewPtr(wgpu_view_id: u32) WgpuViewPtr {
    const wgpu_view_ptr = lookupWgpuViewPtr(wgpu_view_id);
    if (wgpu_view_ptr == null) {
        setLastError("WGPUView {d} not found", .{wgpu_view_id});
    }
    return wgpu_view_ptr;
}

fn hasOpenWindows() bool {
    window_registry_mutex.lockUncancelable(coreIo());
    defer window_registry_mutex.unlock(coreIo());
    // A reserved ID still counts during creation. A rejected constructor
    // awaiting an asynchronous native close must not keep other windows alive.
    var windows = window_registry.valueIterator();
    while (windows.next()) |window| if (!window.rolling_back) return true;
    return false;
}

fn collectWebviewIdsForWindow(window_id: u32, list: *std.ArrayList(u32)) void {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());

    var iterator = webview_registry.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.window_id == window_id) {
            list.append(allocator, entry.key_ptr.*) catch return;
        }
    }
}

fn collectWgpuViewIdsForWindow(window_id: u32, list: *std.ArrayList(u32)) void {
    wgpu_view_registry_mutex.lockUncancelable(coreIo());
    defer wgpu_view_registry_mutex.unlock(coreIo());

    var iterator = wgpu_view_registry.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.window_id == window_id) {
            list.append(allocator, entry.key_ptr.*) catch return;
        }
    }
}

fn loadManagedHTMLForWebview(webview_id: u32, html: [*:0]const u8) void {
    const state = lookupWebviewState(webview_id) orelse return;

    if (state.renderer == .cef) {
        if (!storeWebviewHTML(webview_id, html)) return;
        loadURLInWebView(webview_id, "views://internal/index.html");
        return;
    }

    loadHTMLInWebView(webview_id, html);
}

fn allocateOwnedJavascriptString(
    comptime fmt: []const u8,
    args: anytype,
) ?[:0]u8 {
    return allocPrintZ(allocator, fmt, args) catch |err| {
        setLastError("Failed to allocate javascript string: {s}", .{@errorName(err)});
        return null;
    };
}

fn quoteJavascriptString(value: [*:0]const u8) ?[]u8 {
    return std.json.Stringify.valueAlloc(allocator, std.mem.span(value), .{}) catch |err| {
        setLastError("Failed to encode javascript string: {s}", .{@errorName(err)});
        return null;
    };
}

fn buildHostWebviewEventJavascript(
    webview_id: u32,
    event_name: [*:0]const u8,
    detail: [*:0]const u8,
) ?[:0]u8 {
    const encoded_event_name = quoteJavascriptString(event_name) orelse return null;
    defer allocator.free(encoded_event_name);

    const encoded_detail = quoteJavascriptString(detail) orelse return null;
    defer allocator.free(encoded_detail);

    const event_name_slice = std.mem.span(event_name);
    if (std.mem.eql(u8, event_name_slice, "new-window-open") or std.mem.eql(u8, event_name_slice, "host-message")) {
        return allocateOwnedJavascriptString(
            "document.querySelector('#electrobun-webview-{d}').emit({s}, (() => {{ try {{ return JSON.parse({s}); }} catch {{ return {s}; }} }})());",
            .{ webview_id, encoded_event_name, encoded_detail, encoded_detail },
        );
    }

    return allocateOwnedJavascriptString(
        "document.querySelector('#electrobun-webview-{d}').emit({s}, {s});",
        .{ webview_id, encoded_event_name, encoded_detail },
    );
}

fn buildInternalMessageJavascript(message_json: [*:0]const u8) ?[:0]u8 {
    return allocateOwnedJavascriptString(
        "window.__electrobun.receiveInternalMessageFromHost({s});",
        .{std.mem.span(message_json)},
    );
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |string_value| string_value,
        .number_string => |string_value| string_value,
        else => null,
    };
}

fn jsonBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |bool_value| bool_value,
        else => null,
    };
}

fn jsonU32(value: std.json.Value) ?u32 {
    return switch (value) {
        .integer => |integer_value| blk: {
            if (integer_value < 0 or integer_value > std.math.maxInt(u32)) break :blk null;
            break :blk @intCast(integer_value);
        },
        .float => |float_value| blk: {
            if (!std.math.isFinite(float_value)) break :blk null;
            if (@floor(float_value) != float_value) break :blk null;
            if (float_value < 0 or float_value > std.math.maxInt(u32)) break :blk null;
            break :blk @intFromFloat(float_value);
        },
        .number_string => |string_value| std.fmt.parseInt(u32, string_value, 10) catch null,
        else => null,
    };
}

fn jsonF64(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |integer_value| @floatFromInt(integer_value),
        .float => |float_value| float_value,
        .number_string => |string_value| std.fmt.parseFloat(f64, string_value) catch null,
        else => null,
    };
}

const WindowMoveGesture = struct {
    mouse_down_timestamp: f64,
    click_count: u32,
};

fn parseWindowMoveGesture(payload: std.json.ObjectMap) ?WindowMoveGesture {
    const timestamp = jsonF64(payload.get("mouseDownTimestamp") orelse return null) orelse return null;
    const click_count = jsonU32(payload.get("clickCount") orelse return null) orelse return null;
    if (!std.math.isFinite(timestamp) or timestamp <= 0 or click_count == 0) return null;
    return .{ .mouse_down_timestamp = timestamp, .click_count = click_count };
}

test "window drag metadata requires a finite timestamp and positive integral click count" {
    var payload: std.json.ObjectMap = .empty;
    defer payload.deinit(std.testing.allocator);
    try std.testing.expect(parseWindowMoveGesture(payload) == null);
    try payload.put(std.testing.allocator, "mouseDownTimestamp", .{ .float = 1_790_000_000_000.25 });
    try payload.put(std.testing.allocator, "clickCount", .{ .integer = 2 });
    const gesture = parseWindowMoveGesture(payload).?;
    try std.testing.expectEqual(@as(f64, 1_790_000_000_000.25), gesture.mouse_down_timestamp);
    try std.testing.expectEqual(@as(u32, 2), gesture.click_count);
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64) }) |timestamp| {
        try payload.put(std.testing.allocator, "mouseDownTimestamp", .{ .float = timestamp });
        try std.testing.expect(parseWindowMoveGesture(payload) == null);
    }
    try payload.put(std.testing.allocator, "mouseDownTimestamp", .{ .float = 1_790_000_000_000.25 });
    for ([_]f64{ 0, -1, 1.5, 4_294_967_296, std.math.inf(f64), std.math.nan(f64) }) |click_count| {
        try payload.put(std.testing.allocator, "clickCount", .{ .float = click_count });
        try std.testing.expect(parseWindowMoveGesture(payload) == null);
    }
}

fn duplicateSentinelString(value: []const u8) ?[:0]u8 {
    return allocator.dupeSentinel(u8, value, 0) catch null;
}

const InternalRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

fn parseInternalRect(value: std.json.Value) ?InternalRect {
    if (value != .object) {
        return null;
    }

    const object = value.object;
    const x = jsonF64(object.get("x") orelse return null) orelse return null;
    const y = jsonF64(object.get("y") orelse return null) orelse return null;
    const width = jsonF64(object.get("width") orelse return null) orelse return null;
    const height = jsonF64(object.get("height") orelse return null) orelse return null;
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn sendInternalBridgeResponse(
    host_webview_id: u32,
    request_id: []const u8,
    success: bool,
    payload: anytype,
) void {
    const encoded_id = std.json.Stringify.valueAlloc(allocator, request_id, .{}) catch return;
    defer allocator.free(encoded_id);

    const payload_json = std.json.Stringify.valueAlloc(allocator, payload, .{}) catch return;
    defer allocator.free(payload_json);

    const response_json = allocPrintZ(
        allocator,
        "{{\"type\":\"response\",\"id\":{s},\"success\":{s},\"payload\":{s}}}",
        .{ encoded_id, if (success) "true" else "false", payload_json },
    ) catch return;
    defer allocator.free(response_json);

    _ = sendInternalMessageToWebview(host_webview_id, response_json.ptr);
}

// These transitions belong to the native window's keyboard responder.
// Reserve them on both JavaScript event paths, including C string names.
fn acceptsPageEventName(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, 0) == null and
        !std.mem.eql(u8, name, "webview-focus") and !std.mem.eql(u8, name, "webview-blur");
}

fn dispatchStoredWebviewEvent(source_webview_id: u32, payload: std.json.Value) void {
    if (payload != .object) {
        return;
    }

    const state = lookupWebviewState(source_webview_id) orelse return;
    const handler = state.webview_event_handler orelse return;
    const payload_object = payload.object;
    const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
    if (webview_id != source_webview_id) return;
    const event_name = jsonString(payload_object.get("eventName") orelse return) orelse return;
    if (!acceptsPageEventName(event_name)) return;
    const detail = jsonString(payload_object.get("detail") orelse return) orelse return;

    const event_name_z = allocator.dupeSentinel(u8, event_name, 0) catch return;
    defer allocator.free(event_name_z);
    const detail_z = allocator.dupeSentinel(u8, detail, 0) catch return;
    defer allocator.free(detail_z);

    handler(webview_id, event_name_z.ptr, detail_z.ptr);
}

fn createManagedWebviewFromInternalRequest(params: std.json.Value) ?u32 {
    if (params != .object) {
        return null;
    }

    webview_registry_mutex.lockUncancelable(coreIo());
    const callbacks = default_webview_callbacks;
    webview_registry_mutex.unlock(coreIo());
    if (callbacks.webview_event_handler == null or callbacks.event_bridge_handler == null) {
        return null;
    }

    const params_object = params.object;
    const host_webview_id = jsonU32(params_object.get("hostWebviewId") orelse return null) orelse return null;
    const window_id = jsonU32(params_object.get("windowId") orelse return null) orelse return null;
    const renderer = jsonString(params_object.get("renderer") orelse return null) orelse return null;
    const partition = jsonString(params_object.get("partition") orelse return null) orelse "persist:default";
    const frame = parseInternalRect(params_object.get("frame") orelse return null) orelse return null;
    const sandbox = jsonBool(params_object.get("sandbox") orelse .{ .bool = false }) orelse false;
    const transparent = jsonBool(params_object.get("transparent") orelse .{ .bool = false }) orelse false;
    const passthrough = jsonBool(params_object.get("passthrough") orelse .{ .bool = false }) orelse false;
    const spell_check = jsonBool(params_object.get("spellCheck") orelse .{ .bool = false }) orelse false;
    const url_value = params_object.get("url");
    const html_value = params_object.get("html");
    const preload_value = params_object.get("preload");
    const navigation_rules_value = params_object.get("navigationRules");

    var secret_key: WebviewSecretKey = undefined;
    coreIo().random(&secret_key);

    var secret_key_buffer: std.ArrayList(u8) = .empty;
    defer secret_key_buffer.deinit(allocator);
    for (secret_key, 0..) |byte, index| {
        if (index > 0) {
            secret_key_buffer.append(allocator, ',') catch return null;
        }
        secret_key_buffer.print(allocator, "{d}", .{byte}) catch return null;
    }
    secret_key_buffer.append(allocator, 0) catch return null;
    const secret_key_z = secret_key_buffer.toOwnedSliceSentinel(allocator, 0) catch return null;
    defer allocator.free(secret_key_z);

    const url = if (url_value) |value| jsonString(value) orelse "" else "";
    const preload = if (preload_value) |value| jsonString(value) orelse "" else "";
    const renderer_z = duplicateSentinelString(renderer) orelse return null;
    defer allocator.free(renderer_z);
    const partition_z = duplicateSentinelString(partition) orelse return null;
    defer allocator.free(partition_z);
    const preload_z = duplicateSentinelString(preload) orelse return null;
    defer allocator.free(preload_z);

    const rules_json = navigation_rules.serialize(allocator, navigation_rules_value) catch return null;
    defer if (rules_json) |allocated| allocator.free(allocated);

    // A restricted view must start empty. Native initialization can begin a
    // navigation before returning, so install its policy before loading URL/HTML.
    const has_html = html_value != null and html_value.? != .null;
    const url_z = duplicateSentinelString(if (has_html or rules_json != null) "" else url) orelse return null;
    defer allocator.free(url_z);

    // Managed children do not inherit an interrupted SDK caller's next grant.
    const pending = WebviewProtocols.take();
    defer next_webview_protocols = pending;
    const webview_id = createWebview(
        window_id,
        host_webview_id,
        renderer_z.ptr,
        url_z.ptr,
        frame.x,
        frame.y,
        frame.width,
        frame.height,
        false,
        partition_z.ptr,
        callbacks.navigation_callback,
        callbacks.webview_event_handler,
        callbacks.event_bridge_handler,
        null,
        null,
        secret_key_z.ptr,
        preload_z.ptr,
        "",
        sandbox,
        transparent,
        passthrough,
        spell_check,
    );

    if (webview_id == 0) {
        return null;
    }

    if (rules_json) |allocated| {
        const rules_json_z = duplicateSentinelString(allocated) orelse {
            webviewRemove(webview_id);
            return null;
        };
        defer allocator.free(rules_json_z);
        setWebviewNavigationRules(webview_id, rules_json_z.ptr);
    }

    if (html_value) |value| {
        const html = jsonString(value) orelse "";
        if (html.len > 0) {
            const html_z = duplicateSentinelString(html) orelse return webview_id;
            defer allocator.free(html_z);
            loadManagedHTMLForWebview(webview_id, html_z.ptr);
        }
    }

    if (rules_json != null and !has_html and url.len > 0) {
        const initial_url_z = duplicateSentinelString(url) orelse return webview_id;
        defer allocator.free(initial_url_z);
        loadURLInWebView(webview_id, initial_url_z.ptr);
    }

    return webview_id;
}

fn createManagedWgpuViewFromInternalRequest(params: std.json.Value) ?u32 {
    if (params != .object) {
        return null;
    }

    const params_object = params.object;
    const window_id = jsonU32(params_object.get("windowId") orelse return null) orelse return null;
    const frame = parseInternalRect(params_object.get("frame") orelse return null) orelse return null;
    const transparent = jsonBool(params_object.get("transparent") orelse .{ .bool = false }) orelse false;
    const passthrough = jsonBool(params_object.get("passthrough") orelse .{ .bool = false }) orelse false;

    const wgpu_view_id = createWGPUView(
        window_id,
        frame.x,
        frame.y,
        frame.width,
        frame.height,
        false,
        transparent,
        passthrough,
    );
    if (wgpu_view_id == 0) {
        return null;
    }
    return wgpu_view_id;
}

fn handleInternalRequest(request_object: std.json.ObjectMap) void {
    const method = jsonString(request_object.get("method") orelse return) orelse return;
    const request_id = jsonString(request_object.get("id") orelse return) orelse return;
    const host_webview_id = jsonU32(request_object.get("hostWebviewId") orelse return) orelse return;
    const params = request_object.get("params") orelse .null;

    if (std.mem.eql(u8, method, "webviewTagInit")) {
        const webview_id = createManagedWebviewFromInternalRequest(params) orelse {
            sendInternalBridgeResponse(host_webview_id, request_id, false, "Failed to create webview tag");
            return;
        };
        sendInternalBridgeResponse(host_webview_id, request_id, true, webview_id);
        return;
    }

    if (std.mem.eql(u8, method, "wgpuTagInit")) {
        const wgpu_view_id = createManagedWgpuViewFromInternalRequest(params) orelse {
            sendInternalBridgeResponse(host_webview_id, request_id, false, "Failed to create WGPU view");
            return;
        };
        sendInternalBridgeResponse(host_webview_id, request_id, true, wgpu_view_id);
        return;
    }

    if (std.mem.eql(u8, method, "webviewTagCanGoBack")) {
        if (params != .object) return;
        const webview_id = jsonU32(params.object.get("id") orelse return) orelse return;
        sendInternalBridgeResponse(host_webview_id, request_id, true, webviewCanGoBack(webview_id));
        return;
    }

    if (std.mem.eql(u8, method, "webviewTagCanGoForward")) {
        if (params != .object) return;
        const webview_id = jsonU32(params.object.get("id") orelse return) orelse return;
        sendInternalBridgeResponse(host_webview_id, request_id, true, webviewCanGoForward(webview_id));
        return;
    }

    if (std.mem.eql(u8, method, "webviewTagSetSpellCheck")) {
        if (params != .object) return;
        const webview_id = jsonU32(params.object.get("id") orelse return) orelse return;
        const enabled = jsonBool(params.object.get("enabled") orelse return) orelse return;
        sendInternalBridgeResponse(
            host_webview_id,
            request_id,
            true,
            webviewSetSpellCheck(webview_id, enabled),
        );
        return;
    }

    if (std.mem.eql(u8, method, "restoreWindowFocusAfterExternalDrop")) {
        if (params != .object) return;
        const window_id = jsonU32(params.object.get("windowId") orelse return) orelse return;
        activateWindow(window_id);
        sendInternalBridgeResponse(host_webview_id, request_id, true, true);
        return;
    }

    sendInternalBridgeResponse(host_webview_id, request_id, false, "Unknown internal request");
}

fn handleInternalMessage(source_webview_id: u32, message_id: []const u8, payload: std.json.Value) void {
    if (std.mem.eql(u8, message_id, "webviewEvent")) {
        dispatchStoredWebviewEvent(source_webview_id, payload);
        return;
    }

    if (payload != .object) {
        return;
    }

    const payload_object = payload.object;

    if (std.mem.eql(u8, message_id, "webviewTagResize")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const frame = parseInternalRect(payload_object.get("frame") orelse return) orelse return;
        const masks = if (payload_object.get("masks")) |value| jsonString(value) orelse "[]" else "[]";
        const masks_z = duplicateSentinelString(masks) orelse return;
        defer allocator.free(masks_z);
        resizeWebview(webview_id, frame.x, frame.y, frame.width, frame.height, masks_z.ptr);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagResize")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const frame = parseInternalRect(payload_object.get("frame") orelse return) orelse return;
        const masks = if (payload_object.get("masks")) |value| jsonString(value) orelse "[]" else "[]";
        const masks_z = duplicateSentinelString(masks) orelse return;
        defer allocator.free(masks_z);
        resizeWGPUView(wgpu_view_id, frame.x, frame.y, frame.width, frame.height, masks_z.ptr);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagUpdateSrc")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const url = jsonString(payload_object.get("url") orelse return) orelse return;
        const url_z = duplicateSentinelString(url) orelse return;
        defer allocator.free(url_z);
        loadURLInWebView(webview_id, url_z.ptr);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagUpdateHtml")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const html = jsonString(payload_object.get("html") orelse return) orelse return;
        const html_z = duplicateSentinelString(html) orelse return;
        defer allocator.free(html_z);
        loadManagedHTMLForWebview(webview_id, html_z.ptr);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagUpdatePreload")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const preload = jsonString(payload_object.get("preload") orelse return) orelse return;
        const preload_z = duplicateSentinelString(preload) orelse return;
        defer allocator.free(preload_z);
        updatePreloadScriptToWebView(webview_id, "electrobun_custom_preload_script", preload_z.ptr, true);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagGoBack")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewGoBack(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagGoForward")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewGoForward(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagReload")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewReload(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagRemove")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewRemove(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "startWindowMove")) {
        const window_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        if (builtin.os.tag == .macos) {
            if (parseWindowMoveGesture(payload_object)) |gesture| {
                clearLastError();
                const StartWindowMoveWithEventFn = *const fn (WindowPtr, f64, u32) callconv(.c) void;
                const window = requireWindowPtr(window_id) orelse return;
                if (lookupOptionalNativeSymbol(StartWindowMoveWithEventFn, "startWindowMoveWithEvent")) |start_with_event| {
                    start_with_event(window, gesture.mouse_down_timestamp, gesture.click_count);
                    return;
                }
            }
        }
        beginWindowMove(window_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "stopWindowMove")) {
        endWindowMove();
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagSetTransparent")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const transparent = jsonBool(payload_object.get("transparent") orelse return) orelse return;
        webviewSetTransparent(webview_id, transparent);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagSetTransparent")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const transparent = jsonBool(payload_object.get("transparent") orelse return) orelse return;
        setWGPUViewTransparent(wgpu_view_id, transparent);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagSetPassthrough")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const passthrough = jsonBool(payload_object.get("enablePassthrough") orelse return) orelse return;
        webviewSetPassthrough(webview_id, passthrough);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagSetPassthrough")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const passthrough = jsonBool(payload_object.get("passthrough") orelse return) orelse return;
        setWGPUViewPassthrough(wgpu_view_id, passthrough);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagSetHidden")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const hidden = jsonBool(payload_object.get("hidden") orelse return) orelse return;
        webviewSetHidden(webview_id, hidden);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagSetHidden")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const hidden = jsonBool(payload_object.get("hidden") orelse return) orelse return;
        setWGPUViewHidden(wgpu_view_id, hidden);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagRemove")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        removeWGPUView(wgpu_view_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "wgpuTagRunTest")) {
        const wgpu_view_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        runWGPUViewTest(wgpu_view_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagSetNavigationRules")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const rules_value = payload_object.get("rules") orelse return;
        const rules_json = std.json.Stringify.valueAlloc(allocator, rules_value, .{}) catch return;
        defer allocator.free(rules_json);
        const rules_json_z = duplicateSentinelString(rules_json) orelse return;
        defer allocator.free(rules_json_z);
        setWebviewNavigationRules(webview_id, rules_json_z.ptr);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagFindInPage")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const search_text = jsonString(payload_object.get("searchText") orelse return) orelse return;
        const forward = jsonBool(payload_object.get("forward") orelse return) orelse return;
        const match_case = jsonBool(payload_object.get("matchCase") orelse return) orelse return;
        const search_text_z = duplicateSentinelString(search_text) orelse return;
        defer allocator.free(search_text_z);
        webviewFindInPage(webview_id, search_text_z.ptr, forward, match_case);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagStopFind")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewStopFind(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagOpenDevTools")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewOpenDevTools(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagCloseDevTools")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewCloseDevTools(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagToggleDevTools")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        webviewToggleDevTools(webview_id);
        return;
    }

    if (std.mem.eql(u8, message_id, "webviewTagExecuteJavascript")) {
        const webview_id = jsonU32(payload_object.get("id") orelse return) orelse return;
        const js = jsonString(payload_object.get("js") orelse return) orelse return;
        const js_z = duplicateSentinelString(js) orelse return;
        defer allocator.free(js_z);
        evaluateJavaScriptWithNoCompletion(webview_id, js_z.ptr);
        return;
    }
}

fn handleInternalBridgePacket(source_webview_id: u32, packet: std.json.Value) void {
    if (packet != .object) {
        return;
    }

    const object = packet.object;
    const packet_type = jsonString(object.get("type") orelse return) orelse return;

    if (std.mem.eql(u8, packet_type, "request")) {
        handleInternalRequest(object);
        return;
    }

    if (std.mem.eql(u8, packet_type, "message")) {
        const message_id = jsonString(object.get("id") orelse return) orelse return;
        const payload = object.get("payload") orelse .null;
        handleInternalMessage(source_webview_id, message_id, payload);
    }
}

fn processInternalBridgeBatch(source_webview_id: u32, message_json: []const u8) void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, message_json, .{}) catch return;
    defer parsed.deinit();

    if (parsed.value == .array) {
        for (parsed.value.array.items) |item| {
            const item_json = jsonString(item) orelse continue;
            var nested = std.json.parseFromSlice(std.json.Value, allocator, item_json, .{}) catch continue;
            defer nested.deinit();
            handleInternalBridgePacket(source_webview_id, nested.value);
        }
        return;
    }

    handleInternalBridgePacket(source_webview_id, parsed.value);
}

fn internalBridgeCoreTrampoline(webview_id: u32, message: [*:0]const u8) callconv(.c) void {
    const state = lookupWebviewState(webview_id) orelse return;
    const message_slice = std.mem.span(message);
    if (state.internal_bridge_handler) |handler| {
        dispatchRuntimePostMessage(handler, webview_id, message_slice);
        return;
    }
    processInternalBridgeBatch(webview_id, message_slice);
}

fn isValidEventBridgeMessage(source_webview_id: u32, message: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, message, .{}) catch return false;
    defer parsed.deinit();

    if (parsed.value != .object) return false;
    const object = parsed.value.object;
    const message_id = jsonString(object.get("id") orelse return false) orelse return false;
    if (!std.mem.eql(u8, message_id, "webviewEvent")) return false;
    const message_type = jsonString(object.get("type") orelse return false) orelse return false;
    if (!std.mem.eql(u8, message_type, "message")) return false;

    const payload = object.get("payload") orelse return false;
    if (payload != .object) return false;
    const payload_object = payload.object;
    const claimed_webview_id = jsonU32(payload_object.get("id") orelse return false) orelse return false;
    if (claimed_webview_id != source_webview_id) return false;
    const event_name = jsonString(payload_object.get("eventName") orelse return false) orelse return false;
    if (!acceptsPageEventName(event_name)) return false;
    if (jsonString(payload_object.get("detail") orelse return false) == null) return false;
    return true;
}

fn eventBridgeCoreTrampoline(webview_id: u32, message: [*:0]const u8) callconv(.c) void {
    // CEF can send events even without an app listener. Always give the
    // wrapper this entry point and discard unobserved messages here.
    const state = lookupWebviewState(webview_id) orelse return;
    const handler = state.event_bridge_handler orelse return;
    const message_slice = std.mem.span(message);
    if (!isValidEventBridgeMessage(webview_id, message_slice)) return;
    dispatchRuntimePostMessage(handler, webview_id, message_slice);
}

fn windowCloseTrampoline(window_id: u32) callconv(.c) void {
    var child_webview_ids: std.ArrayList(u32) = .empty;
    defer child_webview_ids.deinit(allocator);
    var child_wgpu_view_ids: std.ArrayList(u32) = .empty;
    defer child_wgpu_view_ids.deinit(allocator);

    window_registry_mutex.lockUncancelable(coreIo());
    const removed = window_registry.fetchRemove(window_id) orelse {
        window_registry_mutex.unlock(coreIo());
        return; // A duplicate close cannot trigger an additional quit.
    };
    ownership.closed(&window_registry, window_id, removed.value.links);
    const dismiss_save_dialog = save_dialogs.remove(window_id);
    window_registry_mutex.unlock(coreIo());
    if (dismiss_save_dialog) |dismiss| dismiss.run();

    // Dispatch the close notification before removing remaining children.
    // Threadsafe runtime callbacks may deliver it asynchronously: native UI
    // attachments retire in the wrapper's view-removal hook, independently of
    // when the app processes its close event.
    if (!removed.value.rolling_back) {
        if (removed.value.close_handler) |handler| handler(window_id);
    }

    collectWebviewIdsForWindow(window_id, &child_webview_ids);
    for (child_webview_ids.items) |webview_id| {
        webviewRemove(webview_id);
    }

    collectWgpuViewIdsForWindow(window_id, &child_wgpu_view_ids);
    for (child_wgpu_view_ids.items) |wgpu_view_id| {
        removeWGPUView(wgpu_view_id);
    }

    if (!removed.value.rolling_back and exit_on_last_window_closed and !hasOpenWindows()) {
        if (managed_quit_requested_handler) |handler| {
            handler();
        }
    }
}

fn windowMoveTrampoline(window_id: u32, x: f64, y: f64) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.move_handler) |handler| {
        handler(window_id, x, y);
    }
}

fn windowResizeTrampoline(window_id: u32, x: f64, y: f64, width: f64, height: f64) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.resize_handler) |handler| {
        handler(window_id, x, y, width, height);
    }
}

fn windowFocusTrampoline(window_id: u32) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.focus_handler) |handler| {
        handler(window_id);
    }
}

fn windowBlurTrampoline(window_id: u32) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.blur_handler) |handler| {
        handler(window_id);
    }
}

fn windowKeyTrampoline(window_id: u32, key_code: u32, modifiers: u32, is_down: u32, is_repeat: u32) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.key_handler) |handler| {
        handler(window_id, key_code, modifiers, is_down, is_repeat);
    }
}

fn windowShouldCloseTrampoline(window_id: u32) callconv(.c) void {
    const state = lookupWindowState(window_id) orelse return;
    if (state.should_close_handler) |handler| {
        handler(window_id);
    }
}

fn managedQuitRequestedTrampoline() callconv(.c) void {
    if (managed_quit_requested_handler) |handler| {
        handler();
    }
}

// quitGracefully stops the event loop from another thread, which returns
// start_event_loop on the main thread. Record the requested code first so
// that thread exits with it instead of racing the quit caller with the
// run-main-thread default (usually 0).
const no_pending_exit_code: i64 = std.math.minInt(i64);
var pending_graceful_exit_code = std.atomic.Value(i64).init(no_pending_exit_code);

threadlocal var in_native_event_loop = false;

fn preserveRelaunchCode(code: c_int) c_int {
    return if (relaunch_phase.load(.acquire) == .committed) relaunch.exit_code else code;
}

fn mainThreadExitCode(default_code: c_int) c_int {
    const pending = pending_graceful_exit_code.load(.acquire);
    return preserveRelaunchCode(if (pending == no_pending_exit_code) default_code else @intCast(pending));
}

export fn electrobun_core_run_main_thread(
    identifier: [*:0]const u8,
    name: [*:0]const u8,
    channel: [*:0]const u8,
    exit_code: c_int,
) c_int {
    clearLastError();

    if (!ensureNativeWrapperLoaded()) {
        return 1;
    }

    const install_root_name = installRootNameOverride();
    defer if (install_root_name) |value| allocator.free(value);
    in_native_event_loop = true;
    native_wrapper_state.start_event_loop(
        identifier,
        name,
        if (install_root_name) |value| value.ptr else channel,
    );
    in_native_event_loop = false;
    shutdownHostMessageWake();
    shutdownPower();
    shutdownFileDrags();
    shutdownSaveAs();
    shutdownWebviewOutputs();
    shutdownWebviewEvents();
    shutdownLaunchEvents();
    _ = electrobunSidecarShutdown(500);
    updaterShutdown();
    insightsShutdown();
    native_wrapper_state.force_exit(mainThreadExitCode(exit_code));
    return 0;
}

test "main thread exits with a pending graceful quit code" {
    defer pending_graceful_exit_code.store(no_pending_exit_code, .release);
    try std.testing.expectEqual(@as(c_int, 0), mainThreadExitCode(0));
    pending_graceful_exit_code.store(1, .release);
    try std.testing.expectEqual(@as(c_int, 1), mainThreadExitCode(0));
    pending_graceful_exit_code.store(0, .release);
    try std.testing.expectEqual(@as(c_int, 0), mainThreadExitCode(7));
}

test "native profile root override accepts only a safe root leaf" {
    try std.testing.expect(isSafeInstallRootName("stable"));
    try std.testing.expect(isSafeInstallRootName("Legacy App"));
    const invalid = [_][]const u8{ "", ".", "..", "nested/root", "nested\\root", "line\nbreak" };
    for (invalid) |value| try std.testing.expect(!isSafeInstallRootName(value));
    if (builtin.os.tag == .windows) {
        try std.testing.expect(!isSafeInstallRootName("bad:name"));
        try std.testing.expect(!isSafeInstallRootName("trailing."));
    }
}

test "native profile root lookup survives unrelated environment removal while allocating" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const root_key = install_root_name_environment_variable;
    const removed_key = "ELECTROBUN_CORE_TEST_ENVIRONMENT_TAIL";
    const original_root = if (std.c.getenv(root_key)) |value|
        try std.testing.allocator.dupeSentinel(u8, std.mem.span(value), 0)
    else
        null;
    defer {
        if (original_root) |value| {
            _ = c.setenv(root_key, value.ptr, 1);
            std.testing.allocator.free(value);
        } else _ = c.unsetenv(root_key);
    }
    try std.testing.expect(std.c.getenv(removed_key) == null);
    try std.testing.expectEqual(@as(c_int, 0), c.setenv(root_key, "Legacy App", 1));
    try std.testing.expectEqual(@as(c_int, 0), c.setenv(removed_key, "remove-during-copy", 1));
    defer _ = c.unsetenv(removed_key);

    const RemovingAllocator = struct {
        removed: bool = false,
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.removed) {
                if (c.unsetenv(removed_key) != 0) return null;
                self.removed = true;
            }
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
            return std.testing.allocator.rawResize(memory, alignment, len, ra);
        }
        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(memory, alignment, len, ra);
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(memory, alignment, ra);
        }
    };
    var removing: RemovingAllocator = .{};
    const gpa: std.mem.Allocator = .{
        .ptr = &removing,
        .vtable = &.{ .alloc = RemovingAllocator.alloc, .resize = RemovingAllocator.resize, .remap = RemovingAllocator.remap, .free = RemovingAllocator.free },
    };
    // Remove the trailing entry at exactly the point the old implementation
    // began copying its borrowed, fixed-length environ slice. That leaves a
    // null inside the old slice, deterministically reproducing the startup race.
    const root = installRootNameOverrideWithAllocator(gpa) orelse return error.MissingInstallRoot;
    defer gpa.free(root);
    try std.testing.expect(removing.removed);
    try std.testing.expectEqualStrings("Legacy App", root);
    try std.testing.expectEqual(@as(c_int, 0), c.setenv(root_key, "changed", 1));
    try std.testing.expectEqualStrings("Legacy App", root); // The returned value is owned.
    try std.testing.expectEqual(@as(c_int, 0), c.setenv(root_key, "../unsafe", 1));
    try std.testing.expect(installRootNameOverrideWithAllocator(gpa) == null);
    try std.testing.expectEqual(@as(c_int, 0), c.unsetenv(root_key));
    try std.testing.expect(installRootNameOverrideWithAllocator(gpa) == null);
}

export fn runNativeEventLoopTick(timeout_ms: c_int) void {
    clearLastError();
    const RunNativeEventLoopTickFn = *const fn (c_int) callconv(.c) void;
    const run_native_event_loop_tick = lookupNativeSymbol(RunNativeEventLoopTickFn, "runNativeEventLoopTick") orelse return;
    run_native_event_loop_tick(timeout_ms);
}

export fn getWindowStyle(
    borderless: bool,
    titled: bool,
    closable: bool,
    miniaturizable: bool,
    resizable: bool,
    unified_title_and_toolbar: bool,
    full_screen: bool,
    full_size_content_view: bool,
    utility_window: bool,
    doc_modal_window: bool,
    nonactivating_panel: bool,
    hud_window: bool,
) u32 {
    clearLastError();
    const GetWindowStyleFn = *const fn (
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
    ) callconv(.c) u32;

    const get_window_style = lookupNativeSymbol(GetWindowStyleFn, "getWindowStyle") orelse return 0;
    return get_window_style(
        borderless,
        titled,
        closable,
        miniaturizable,
        resizable,
        unified_title_and_toolbar,
        full_screen,
        full_size_content_view,
        utility_window,
        doc_modal_window,
        nonactivating_panel,
        hud_window,
    );
}

export fn createWindow(
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    style_mask: u32,
    title_bar_style: [*:0]const u8,
    transparent: bool,
    title: [*:0]const u8,
    hidden: bool,
    activate: bool,
    centered: bool,
    traffic_light_offset_x: f64,
    traffic_light_offset_y: f64,
    close_handler: ?WindowCloseHandler,
    move_handler: ?WindowMoveHandler,
    resize_handler: ?WindowResizeHandler,
    focus_handler: ?WindowFocusHandler,
    blur_handler: ?WindowBlurHandler,
    key_handler: ?WindowKeyHandler,
    should_close_handler: ?WindowShouldCloseHandler,
) u32 {
    clearLastError();

    const CreateWindowFn = *const fn (
        u32,
        f64,
        f64,
        f64,
        f64,
        u32,
        [*:0]const u8,
        bool,
        f64,
        f64,
        ?WindowCloseHandler,
        ?WindowMoveHandler,
        ?WindowResizeHandler,
        ?WindowFocusHandler,
        ?WindowBlurHandler,
        ?WindowKeyHandler,
        ?WindowShouldCloseHandler,
    ) callconv(.c) WindowPtr;
    const SetWindowTitleFn = *const fn (WindowPtr, [*:0]const u8) callconv(.c) void;
    const CenterWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const ShowWindowFn = *const fn (WindowPtr, bool) callconv(.c) void;

    const create_window = lookupNativeSymbol(
        CreateWindowFn,
        "createWindowWithFrameAndStyleFromWorker",
    ) orelse return 0;
    const set_window_title = lookupNativeSymbol(SetWindowTitleFn, "setWindowTitle") orelse return 0;
    const center_window = lookupNativeSymbol(CenterWindowFn, "centerWindow") orelse return 0;
    const show_window = lookupNativeSymbol(ShowWindowFn, "showWindow") orelse return 0;

    window_registry_mutex.lockUncancelable(coreIo());
    const start_id = next_window_id;
    var window_id = next_window_id;

    while (window_id == 0 or window_registry.contains(window_id)) {
        window_id +%= 1;
        if (window_id == 0) {
            window_id = 1;
        }
        if (window_id == start_id) {
            window_registry_mutex.unlock(coreIo());
            setLastError("Failed to allocate window id", .{});
            return 0;
        }
    }

    next_window_id = window_id +% 1;
    if (next_window_id == 0) {
        next_window_id = 1;
    }

    window_registry.put(window_id, .{
        .ptr = null,
        .transparent = transparent,
        .close_handler = close_handler,
        .should_close_handler = should_close_handler,
        .move_handler = move_handler,
        .resize_handler = resize_handler,
        .focus_handler = focus_handler,
        .blur_handler = blur_handler,
        .key_handler = key_handler,
    }) catch |err| {
        window_registry_mutex.unlock(coreIo());
        setLastError("Failed to store window state: {s}", .{@errorName(err)});
        return 0;
    };
    window_registry_mutex.unlock(coreIo());

    const window_ptr = create_window(
        window_id,
        x,
        y,
        width,
        height,
        style_mask,
        title_bar_style,
        transparent,
        traffic_light_offset_x,
        traffic_light_offset_y,
        windowCloseTrampoline,
        windowMoveTrampoline,
        windowResizeTrampoline,
        windowFocusTrampoline,
        windowBlurTrampoline,
        windowKeyTrampoline,
        if (should_close_handler != null) windowShouldCloseTrampoline else null,
    );

    if (window_ptr == null) {
        window_registry_mutex.lockUncancelable(coreIo());
        _ = window_registry.remove(window_id);
        window_registry_mutex.unlock(coreIo());
        setLastError("Failed to create window", .{});
        return 0;
    }

    window_registry_mutex.lockUncancelable(coreIo());
    const state = window_registry.getPtr(window_id) orelse {
        window_registry_mutex.unlock(coreIo());
        setLastError("Window {d} disappeared during creation", .{window_id});
        return 0;
    };
    state.ptr = window_ptr;
    window_registry_mutex.unlock(coreIo());

    set_window_title(window_ptr, title);
    if (centered) {
        center_window(window_ptr);
    }
    if (!hidden) {
        show_window(window_ptr, activate);
    }

    return window_id;
}

/// Snapshot Core-managed windows into caller-owned storage. Never expose
/// reserved IDs while createWindow is still waiting for a native pointer.
export fn electrobunListWindowIds(ids: ?[*]u32, capacity: u32, out_count: ?*u32) api.Status {
    const count = out_count orelse return .invalid_argument;
    if (capacity != 0 and ids == null) return .invalid_argument;
    var n: u32 = 0;

    {
        window_registry_mutex.lockUncancelable(coreIo());
        defer window_registry_mutex.unlock(coreIo());
        // Only a potentially undersized buffer needs a separate count pass.
        if (window_registry.count() > capacity) {
            var values = window_registry.valueIterator();
            while (values.next()) |window| {
                if (window.ptr != null) n += 1;
            }
            if (n > capacity) {
                count.* = n;
                return .buffer_too_small;
            }
            n = 0;
        }
        var it = window_registry.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.ptr == null) continue;
            ids.?[n] = entry.key_ptr.*;
            n += 1;
        }
    }
    count.* = n;
    if (n > 1) std.sort.heap(u32, ids.?[0..n], {}, std.sort.asc(u32));
    return .ok;
}

test "window list ABI returns complete ordered snapshots and excludes closed or pending windows" {
    const list: *const fn (?[*]u32, u32, ?*u32) callconv(.c) api.Status = &electrobunListWindowIds;
    const previous = window_registry;
    window_registry = .init(std.testing.allocator);
    defer {
        window_registry.deinit();
        window_registry = previous;
    }
    var count: u32 = 99;
    try std.testing.expectEqual(0, @backingInt(list(null, 0, &count)));
    try std.testing.expectEqual(0, count);
    try std.testing.expectEqual(5, @backingInt(list(null, 1, &count)));
    try std.testing.expectEqual(5, @backingInt(list(null, 0, null)));

    var token: u8 = 0;
    const live = WindowState{
        .ptr = &token,
        .transparent = false,
        .close_handler = null,
        .should_close_handler = null,
        .move_handler = null,
        .resize_handler = null,
        .focus_handler = null,
        .blur_handler = null,
        .key_handler = null,
    };
    try window_registry.put(41, live);
    try window_registry.put(3, live);
    var pending = live;
    pending.ptr = null;
    try window_registry.put(5, pending);
    try std.testing.expectEqual(7, @backingInt(list(null, 0, &count)));
    try std.testing.expectEqual(2, count);
    var ids = [_]u32{ 77, 88, 99 };
    try std.testing.expectEqual(7, @backingInt(list(&ids, 1, &count)));
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqualSlices(u32, &.{ 77, 88, 99 }, &ids);
    try std.testing.expectEqual(0, @backingInt(list(&ids, 2, &count)));
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqualSlices(u32, &.{ 3, 41, 99 }, &ids);

    windowCloseTrampoline(3);
    window_registry.getPtr(5).?.ptr = &token;
    try std.testing.expectEqual(0, @backingInt(list(&ids, ids.len, &count)));
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqualSlices(u32, &.{ 5, 41, 99 }, &ids);
}

// Both checked window operations and boolean probes start here. Clear the
// previous call's error even when a probe returns false for a closed window.
export fn getWindowPointer(window_id: u32) WindowPtr {
    clearLastError();
    const state = lookupWindowState(window_id) orelse return null;
    return state.ptr;
}

test "checked window calls and optional probes do not inherit earlier handle errors" {
    const previous = window_registry;
    window_registry = .init(std.testing.allocator);
    defer {
        window_registry.deinit();
        window_registry = previous;
        clearLastError();
    }
    var token: u8 = 0;
    var state = std.mem.zeroes(WindowState);
    state.ptr = &token;
    try window_registry.put(42, state);

    minimizeWindow(9);
    try std.testing.expectEqualStrings("Window 9 not found", std.mem.span(electrobun_core_last_error()));
    try std.testing.expectEqual(state.ptr, requireWindowPtr(42));
    try std.testing.expectEqualStrings("", std.mem.span(electrobun_core_last_error()));

    webviewFocus(0);
    try std.testing.expectEqualStrings("Webview 0 not found", std.mem.span(electrobun_core_last_error()));
    try std.testing.expect(!isWindowVisible(9));
    try std.testing.expectEqualStrings("", std.mem.span(electrobun_core_last_error()));

    _ = getWGPUViewNativeHandle(0);
    try std.testing.expectEqualStrings("WGPUView 0 not found", std.mem.span(electrobun_core_last_error()));
    setWindowTitle(7, "missing");
    try std.testing.expectEqualStrings("Window 7 not found", std.mem.span(electrobun_core_last_error()));
}

const NativeContentLimits = *const fn (WindowPtr, u32, f64, f64, f64, f64) callconv(.c) u32;
const NativeResizable = *const fn (WindowPtr, u32, bool) callconv(.c) u32;
const NativeParent = *const fn (WindowPtr, u32, WindowPtr, u32, bool) callconv(.c) u32;

fn windowStatus(code: u32) api.Status {
    return std.enums.fromInt(api.Status, code) orelse .failed;
}

export fn electrobunSetWindowContentLimits(id: u32, min_w: f64, min_h: f64, max_w: f64, max_h: f64) api.Status {
    for ([_]f64{ min_w, min_h, max_w, max_h }) |v| {
        if (!std.math.isFinite(v) or v < 0 or v > 1_000_000) return .invalid_argument;
    }
    if ((max_w != 0 and min_w > max_w) or (max_h != 0 and min_h > max_h)) return .invalid_argument;
    const ptr = getWindowPointer(id) orelse return .invalid_handle;
    const set = lookupOptionalNativeSymbol(NativeContentLimits, "electrobunNativeSetWindowContentLimits") orelse return .unavailable;
    return windowStatus(set(ptr, id, min_w, min_h, max_w, max_h));
}

export fn electrobunSetWindowResizable(id: u32, enabled: bool) api.Status {
    const ptr = getWindowPointer(id) orelse return .invalid_handle;
    const set = lookupOptionalNativeSymbol(NativeResizable, "electrobunNativeSetWindowResizable") orelse return .unavailable;
    return windowStatus(set(ptr, id, enabled));
}

export fn electrobunSetWindowParent(child: u32, parent: u32, modal: bool) api.Status {
    return setWindowParent(child, parent, modal, lookupOptionalNativeSymbol);
}

fn setWindowParent(child: u32, parent: u32, modal: bool, comptime lookup: anytype) api.Status {
    const io = coreIo();
    const child_ptr, const parent_ptr = blk: {
        window_registry_mutex.lockUncancelable(io);
        defer window_registry_mutex.unlock(io);
        if (window_parent_change) return .would_block;
        const state = window_registry.getPtr(child) orelse return .invalid_handle;
        const ptr = state.ptr orelse return .invalid_handle;
        const valid = ownership.validate(&window_registry, child, parent, modal);
        if (valid != .ok) return valid;
        const owner = if (parent == 0) null else window_registry.getPtr(parent).?.ptr;
        window_parent_change = true;
        break :blk .{ ptr, owner };
    };

    // UI dispatch may synchronously trigger focus, close or SDK callbacks.
    // Never wait on the UI thread under a lock. During dispatch only closes
    // can remove edges, so a valid new edge cannot acquire a cycle.
    const status: api.Status = if (lookup(NativeParent, "electrobunNativeSetWindowParent")) |set|
        windowStatus(set(child_ptr, child, parent_ptr, parent, modal))
    else
        .unavailable;

    window_registry_mutex.lockUncancelable(io);
    defer window_registry_mutex.unlock(io);
    defer window_parent_change = false;
    if (status != .ok) return status;
    const current = window_registry.getPtr(child) orelse return .invalid_handle;
    if (current.ptr != child_ptr) return .invalid_handle;
    if (parent != 0) {
        const owner = window_registry.getPtr(parent);
        if (owner == null or owner.?.ptr != parent_ptr) {
            // The native reparent succeeded but the new owner closed before
            // dispatch returned. Its surviving children are now independent.
            ownership.attach(&window_registry, child, 0, false);
            return .invalid_handle;
        }
    }
    ownership.attach(&window_registry, child, parent, modal);
    return .ok;
}

test "window controls reject invalid dimensions and stale or pending handles before native dispatch" {
    const previous = window_registry;
    window_registry = .init(std.testing.allocator);
    defer {
        window_registry.deinit();
        window_registry = previous;
    }
    try window_registry.put(3, std.mem.zeroes(WindowState));
    for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64), 1_000_001 }) |invalid| {
        try std.testing.expectEqual(.invalid_argument, electrobunSetWindowContentLimits(3, invalid, 1, 0, 0));
        try std.testing.expectEqual(.invalid_argument, electrobunSetWindowContentLimits(3, 0, 0, 0, invalid));
    }
    try std.testing.expectEqual(.invalid_argument, electrobunSetWindowContentLimits(3, 8, 0, 7, 0));
    try std.testing.expectEqual(.invalid_argument, electrobunSetWindowContentLimits(3, 0, 8, 0, 7));
    for ([_]u32{ 0, 3, 42 }) |id| {
        try std.testing.expectEqual(.invalid_handle, electrobunSetWindowContentLimits(id, 3.5, 10, 3.5, 0));
        try std.testing.expectEqual(.invalid_handle, electrobunSetWindowResizable(id, false));
        try std.testing.expectEqual(.invalid_handle, electrobunSetWindowParent(id, 0, false));
    }
    try std.testing.expectEqual(.failed, windowStatus(1234));
}

test "window ownership commits only successful transitions across reentrant native closes" {
    const Mock = struct {
        var calls: usize = 0;
        var response: u32 = 0;
        var closing: u32 = 0;
        fn lookup(comptime T: type, comptime _: [:0]const u8) ?T {
            return apply;
        }
        fn missing(comptime T: type, comptime _: [:0]const u8) ?T {
            return null;
        }
        fn apply(child: WindowPtr, id: u32, parent: WindowPtr, owner: u32, modal: bool) callconv(.c) u32 {
            calls += 1;
            std.debug.assert(getWindowPointer(id) == child);
            std.debug.assert(getWindowPointer(owner) == parent);
            std.debug.assert(modal);
            std.debug.assert(electrobunSetWindowParent(id, 0, false) == .would_block);
            if (closing != 0) windowCloseTrampoline(closing);
            return response;
        }
    };
    const t = std.testing;
    const previous = window_registry;
    window_registry = .init(t.allocator);
    defer {
        window_registry.deinit();
        window_registry = previous;
    }
    var tokens = [_]u8{ 0, 0, 0 };
    for (&tokens, 1..) |*token, id| {
        var state = std.mem.zeroes(WindowState);
        state.ptr = token;
        try window_registry.put(@intCast(id), state);
    }
    try t.expectEqual(.unavailable, setWindowParent(2, 1, true, Mock.missing));
    try t.expectEqual(.ok, setWindowParent(2, 1, true, Mock.lookup));
    try t.expectEqual(.invalid_argument, setWindowParent(1, 2, false, Mock.lookup));
    try t.expectEqual(.would_block, setWindowParent(3, 1, true, Mock.lookup));
    try t.expectEqual(1, Mock.calls);
    Mock.response = @backingInt(api.Status.denied);
    try t.expectEqual(.denied, setWindowParent(2, 3, true, Mock.lookup));
    try t.expectEqual(1, window_registry.get(2).?.links.parent);
    try t.expectEqual(2, window_registry.get(1).?.links.modal_child);
    Mock.response = 0;
    Mock.closing = 3;
    try t.expectEqual(.invalid_handle, setWindowParent(2, 3, true, Mock.lookup));
    try t.expectEqual(0, window_registry.get(2).?.links.parent);
    try t.expectEqual(ownership.Links{}, window_registry.get(1).?.links);
    Mock.closing = 0;
    try t.expectEqual(.ok, setWindowParent(2, 1, true, Mock.lookup));
    Mock.closing = 2;
    try t.expectEqual(.invalid_handle, setWindowParent(2, 1, true, Mock.lookup));
    try t.expectEqual(ownership.Links{}, window_registry.get(1).?.links);
    try t.expect(!window_parent_change);
}

export fn setWindowTitle(window_id: u32, title: [*:0]const u8) void {
    const SetWindowTitleFn = *const fn (WindowPtr, [*:0]const u8) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_title = lookupNativeSymbol(SetWindowTitleFn, "setWindowTitle") orelse return;
    set_window_title(window, title);
}

export fn minimizeWindow(window_id: u32) void {
    const MinimizeWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const minimize_window = lookupNativeSymbol(MinimizeWindowFn, "minimizeWindow") orelse return;
    minimize_window(window);
}

export fn restoreWindow(window_id: u32) void {
    const RestoreWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const restore_window = lookupNativeSymbol(RestoreWindowFn, "restoreWindow") orelse return;
    restore_window(window);
}

export fn isWindowMinimized(window_id: u32) bool {
    const IsWindowMinimizedFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_minimized = lookupNativeSymbol(IsWindowMinimizedFn, "isWindowMinimized") orelse return false;
    return is_window_minimized(window);
}

export fn maximizeWindow(window_id: u32) void {
    const MaximizeWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const maximize_window = lookupNativeSymbol(MaximizeWindowFn, "maximizeWindow") orelse return;
    maximize_window(window);
}

export fn unmaximizeWindow(window_id: u32) void {
    const UnmaximizeWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const unmaximize_window = lookupNativeSymbol(UnmaximizeWindowFn, "unmaximizeWindow") orelse return;
    unmaximize_window(window);
}

export fn isWindowMaximized(window_id: u32) bool {
    const IsWindowMaximizedFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_maximized = lookupNativeSymbol(IsWindowMaximizedFn, "isWindowMaximized") orelse return false;
    return is_window_maximized(window);
}

export fn setWindowFullScreen(window_id: u32, full_screen: bool) void {
    const SetWindowFullScreenFn = *const fn (WindowPtr, bool) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_full_screen = lookupNativeSymbol(SetWindowFullScreenFn, "setWindowFullScreen") orelse return;
    set_window_full_screen(window, full_screen);
}

export fn isWindowFullScreen(window_id: u32) bool {
    const IsWindowFullScreenFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_full_screen = lookupNativeSymbol(IsWindowFullScreenFn, "isWindowFullScreen") orelse return false;
    return is_window_full_screen(window);
}

export fn setWindowAlwaysOnTop(window_id: u32, always_on_top: bool) void {
    const SetWindowAlwaysOnTopFn = *const fn (WindowPtr, bool) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_always_on_top = lookupNativeSymbol(SetWindowAlwaysOnTopFn, "setWindowAlwaysOnTop") orelse return;
    set_window_always_on_top(window, always_on_top);
}

export fn isWindowAlwaysOnTop(window_id: u32) bool {
    const IsWindowAlwaysOnTopFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_always_on_top = lookupNativeSymbol(IsWindowAlwaysOnTopFn, "isWindowAlwaysOnTop") orelse return false;
    return is_window_always_on_top(window);
}

export fn setWindowVisibleOnAllWorkspaces(window_id: u32, visible_on_all_workspaces: bool) void {
    const SetWindowVisibleOnAllWorkspacesFn = *const fn (WindowPtr, bool) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_visible_on_all_workspaces = lookupNativeSymbol(
        SetWindowVisibleOnAllWorkspacesFn,
        "setWindowVisibleOnAllWorkspaces",
    ) orelse return;
    set_window_visible_on_all_workspaces(window, visible_on_all_workspaces);
}

export fn isWindowVisibleOnAllWorkspaces(window_id: u32) bool {
    const IsWindowVisibleOnAllWorkspacesFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_visible_on_all_workspaces = lookupNativeSymbol(
        IsWindowVisibleOnAllWorkspacesFn,
        "isWindowVisibleOnAllWorkspaces",
    ) orelse return false;
    return is_window_visible_on_all_workspaces(window);
}

export fn setWindowButtonPosition(window_id: u32, x: f64, y: f64) void {
    const SetWindowButtonPositionFn = *const fn (WindowPtr, f64, f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_button_position = lookupNativeSymbol(
        SetWindowButtonPositionFn,
        "setWindowButtonPosition",
    ) orelse return;
    set_window_button_position(window, x, y);
}

export fn getWindowButtonPosition(window_id: u32, x: *f64, y: *f64) void {
    x.* = 0;
    y.* = 0;
    const GetWindowButtonPositionFn = *const fn (WindowPtr, *f64, *f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const get_window_button_position = lookupNativeSymbol(
        GetWindowButtonPositionFn,
        "getWindowButtonPosition",
    ) orelse return;
    get_window_button_position(window, x, y);
}

export fn showWindow(window_id: u32, activate: bool) void {
    const ShowWindowFn = *const fn (WindowPtr, bool) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const show_window = lookupNativeSymbol(ShowWindowFn, "showWindow") orelse return;
    show_window(window, activate);
}

export fn activateWindow(window_id: u32) void {
    const ActivateWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const activate_window = lookupNativeSymbol(ActivateWindowFn, "activateWindow") orelse return;
    activate_window(window);
}

export fn hideWindow(window_id: u32) void {
    const HideWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const hide_window = lookupNativeSymbol(HideWindowFn, "hideWindow") orelse return;
    hide_window(window);
}

export fn isWindowVisible(window_id: u32) bool {
    const IsWindowVisibleFn = *const fn (WindowPtr) callconv(.c) bool;
    const window = getWindowPointer(window_id) orelse return false;
    const is_window_visible = lookupNativeSymbol(IsWindowVisibleFn, "isWindowVisible") orelse return false;
    return is_window_visible(window);
}

const CloseWindowFn = *const fn (WindowPtr) callconv(.c) void;

// Internal host cleanup for a BrowserWindow whose initial view failed.
// Windows posts WM_CLOSE, so keep the disposition on the reserved ID until
// its close callback runs. Never change the process-wide last-window policy.
export fn electrobunRollbackWindow(window_id: u32) void {
    const close_window = lookupNativeSymbol(CloseWindowFn, "closeWindow") orelse return;
    rollbackWindow(window_id, close_window);
}

fn rollbackWindow(window_id: u32, close_window: CloseWindowFn) void {
    const window = blk: {
        window_registry_mutex.lockUncancelable(coreIo());
        defer window_registry_mutex.unlock(coreIo());
        const state = window_registry.getPtr(window_id) orelse return;
        const ptr = state.ptr orelse return;
        state.rolling_back = true;
        state.ptr = null; // Hide from list and handle operations immediately.
        break :blk ptr;
    };
    close_window(window);
}

test "failed window rollback cleans up without closing or quitting a replacement" {
    const t = std.testing;
    const Mock = struct {
        var forced: u32 = 0;
        var should_close: u32 = 0;
        var closes: u32 = 0;
        var quits: u32 = 0;

        fn force(ptr: WindowPtr) callconv(.c) void {
            forced += 1;
            // One synchronous close, then model Windows posting WM_CLOSE.
            if (@intFromPtr(ptr) == 1) windowCloseTrampoline(1);
        }

        fn ask(_: u32) callconv(.c) void {
            should_close += 1;
        }

        fn closed(_: u32) callconv(.c) void {
            closes += 1;
        }

        fn quit() callconv(.c) void {
            quits += 1;
        }
    };
    const windows = window_registry;
    const views = webview_registry;
    const exit = exit_on_last_window_closed;
    const quit = managed_quit_requested_handler;
    window_registry = .init(t.allocator);
    webview_registry = .init(t.allocator);
    managed_quit_requested_handler = Mock.quit;
    setExitOnLastWindowClosed(true);
    defer {
        window_registry.deinit();
        webview_registry.deinit();
        window_registry = windows;
        webview_registry = views;
        exit_on_last_window_closed = exit;
        managed_quit_requested_handler = quit;
    }

    var state = std.mem.zeroes(WindowState);
    state.close_handler = Mock.closed;
    state.should_close_handler = Mock.ask;
    state.ptr = @ptrFromInt(1);
    try window_registry.put(1, state);
    var child = std.mem.zeroes(WebviewState);
    child.window_id = 1;
    try webview_registry.put(10, child);
    rollbackWindow(1, Mock.force);
    windowCloseTrampoline(1);
    try t.expect(!window_registry.contains(1) and !webview_registry.contains(10));
    try t.expectEqual(0, Mock.closes);
    try t.expectEqual(0, Mock.quits);

    state.ptr = @ptrFromInt(2);
    try window_registry.put(2, state);
    rollbackWindow(2, Mock.force);
    rollbackWindow(2, Mock.force);
    try t.expectEqual(2, Mock.forced);
    windowShouldCloseTrampoline(2);
    try t.expectEqual(0, Mock.should_close);
    try t.expect(getWindowPointer(2) == null);
    var count: u32 = 99;
    try t.expectEqual(.ok, electrobunListWindowIds(null, 0, &count));
    try t.expectEqual(0, count);

    // A replacement may already exist when the deferred callback arrives.
    try window_registry.put(3, state);
    windowCloseTrampoline(2);
    try t.expect(getWindowPointer(3) != null);
    try t.expectEqual(0, Mock.closes);
    try t.expectEqual(0, Mock.quits);
    windowShouldCloseTrampoline(3);
    try t.expectEqual(1, Mock.should_close);
    try t.expectEqual(0, Mock.closes);

    // A different pending rollback must not hide the real last close.
    try window_registry.put(4, state);
    rollbackWindow(4, Mock.force);
    windowCloseTrampoline(3);
    windowCloseTrampoline(4);
    windowCloseTrampoline(2);
    try t.expectEqual(1, Mock.closes);
    try t.expectEqual(1, Mock.quits);
    setExitOnLastWindowClosed(false);
    try window_registry.put(5, state);
    windowCloseTrampoline(5);
    try t.expectEqual(2, Mock.closes);
    try t.expectEqual(1, Mock.quits);
}

export fn closeWindow(window_id: u32) void {
    const window = requireWindowPtr(window_id) orelse return;
    const close_window = lookupNativeSymbol(CloseWindowFn, "closeWindow") orelse return;
    close_window(window);
}

export fn requestWindowClose(window_id: u32) void {
    const RequestWindowCloseFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const request_window_close = lookupNativeSymbol(
        RequestWindowCloseFn,
        "requestWindowClose",
    ) orelse return;
    request_window_close(window);
}

export fn setWindowPosition(window_id: u32, x: f64, y: f64) void {
    const SetWindowPositionFn = *const fn (WindowPtr, f64, f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_position = lookupNativeSymbol(SetWindowPositionFn, "setWindowPosition") orelse return;
    set_window_position(window, x, y);
}

export fn centerWindow(window_id: u32) void {
    const CenterWindowFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const center_window = lookupNativeSymbol(CenterWindowFn, "centerWindow") orelse return;
    center_window(window);
}

export fn setWindowSize(window_id: u32, width: f64, height: f64) void {
    const SetWindowSizeFn = *const fn (WindowPtr, f64, f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_size = lookupNativeSymbol(SetWindowSizeFn, "setWindowSize") orelse return;
    set_window_size(window, width, height);
}

export fn setWindowFrame(window_id: u32, x: f64, y: f64, width: f64, height: f64) void {
    const SetWindowFrameFn = *const fn (WindowPtr, f64, f64, f64, f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const set_window_frame = lookupNativeSymbol(SetWindowFrameFn, "setWindowFrame") orelse return;
    set_window_frame(window, x, y, width, height);
}

export fn getWindowFrame(
    window_id: u32,
    x: *f64,
    y: *f64,
    width: *f64,
    height: *f64,
) void {
    const GetWindowFrameFn = *const fn (WindowPtr, *f64, *f64, *f64, *f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const get_window_frame = lookupNativeSymbol(GetWindowFrameFn, "getWindowFrame") orelse return;
    get_window_frame(window, x, y, width, height);
}

export fn getWindowContentSize(window_id: u32, width: *f64, height: *f64) void {
    const GetWindowContentSizeFn = *const fn (WindowPtr, *f64, *f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const size = lookupNativeSymbol(GetWindowContentSizeFn, "getWindowContentSize") orelse return;
    size(window, width, height);
}

export fn getWindowContentOrigin(window_id: u32, x: *f64, y: *f64) void {
    const GetWindowContentOriginFn = *const fn (WindowPtr, *f64, *f64) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const get_window_content_origin = lookupOptionalNativeSymbol(
        GetWindowContentOriginFn,
        "getWindowContentOrigin",
    );
    if (get_window_content_origin) |get_origin| {
        get_origin(window, x, y);
        return;
    }

    // Wrappers without a distinct content-origin query fall back to their
    // existing frame coordinates. Linux and Windows expose the native client
    // origin because their public frame includes window-manager decorations.
    var width: f64 = 0;
    var height: f64 = 0;
    getWindowFrame(window_id, x, y, &width, &height);
}

export fn beginWindowMove(window_id: u32) void {
    clearLastError();
    const StartWindowMoveFn = *const fn (WindowPtr) callconv(.c) void;
    const window = requireWindowPtr(window_id) orelse return;
    const start_window_move = lookupNativeSymbol(StartWindowMoveFn, "startWindowMove") orelse return;
    start_window_move(window);
}

export fn endWindowMove() void {
    clearLastError();
    const StopWindowMoveFn = *const fn () callconv(.c) void;
    const stop_window_move = lookupNativeSymbol(StopWindowMoveFn, "stopWindowMove") orelse return;
    stop_window_move();
}

export fn createWebview(
    window_id: u32,
    host_webview_id: u32,
    renderer: [*:0]const u8,
    url: [*:0]const u8,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    auto_resize: bool,
    partition_identifier: [*:0]const u8,
    navigation_callback: ?DecideNavigationHandler,
    webview_event_handler: ?WebviewEventHandler,
    event_bridge_handler: ?WebviewPostMessageHandler,
    _host_bridge_handler: ?WebviewPostMessageHandler,
    _internal_bridge_handler: ?WebviewPostMessageHandler,
    secret_key: [*:0]const u8,
    custom_preload_script: [*:0]const u8,
    views_root: [*:0]const u8,
    sandbox: bool,
    start_transparent: bool,
    start_passthrough: bool,
    spell_check: bool,
) u32 {
    clearLastError();
    // Consume even if validation fails before the wrapper is reached.
    const protocols = WebviewProtocols.take();
    _ = _host_bridge_handler;
    rememberDefaultWebviewCallbacks(
        navigation_callback,
        webview_event_handler,
        event_bridge_handler,
    );

    const SetNextWebviewFlagsFn = *const fn (bool, bool) callconv(.c) void;
    const InitWebviewFn = *const fn (
        u32,
        WindowPtr,
        [*:0]const u8,
        [*:0]const u8,
        f64,
        f64,
        f64,
        f64,
        bool,
        [*:0]const u8,
        ?DecideNavigationHandler,
        ?WebviewEventHandler,
        ?WebviewPostMessageHandler,
        ?WebviewPostMessageHandler,
        ?WebviewPostMessageHandler,
        [*:0]const u8,
        [*:0]const u8,
        [*:0]const u8,
        bool,
        bool,
    ) callconv(.c) WebviewPtr;

    const window_state = lookupWindowState(window_id) orelse {
        setLastError("Window {d} not found", .{window_id});
        return 0;
    };
    const window = window_state.ptr orelse {
        setLastError("Window {d} not found", .{window_id});
        return 0;
    };
    const set_next_webview_flags = lookupNativeSymbol(SetNextWebviewFlagsFn, "setNextWebviewFlags") orelse return 0;
    const init_webview = lookupNativeSymbol(InitWebviewFn, "initWebview") orelse return 0;
    const set_protocols = protocols.resolve(lookupOptionalNativeSymbol) orelse return 0;
    const parsed_secret_key = parseWebviewSecretKey(secret_key) orelse return 0;
    if (!network_registry.use(coreIo(), partition_identifier, parseWebviewRenderer(renderer) == .cef)) {
        setLastError("Profile network configuration is pending or unsupported by this renderer", .{});
        return 0;
    }
    var socket_token_bytes: [32]u8 = undefined;
    coreIo().random(&socket_token_bytes);
    const socket_token = std.fmt.bytesToHex(socket_token_bytes, .lower);

    webview_registry_mutex.lockUncancelable(coreIo());
    const start_id = next_webview_id;
    var webview_id = next_webview_id;

    while (webview_id == 0 or webview_registry.contains(webview_id)) {
        webview_id +%= 1;
        if (webview_id == 0) {
            webview_id = 1;
        }
        if (webview_id == start_id) {
            webview_registry_mutex.unlock(coreIo());
            setLastError("Failed to allocate webview id", .{});
            return 0;
        }
    }

    next_webview_id = webview_id +% 1;
    if (next_webview_id == 0) {
        next_webview_id = 1;
    }

    webview_registry.put(webview_id, .{
        .sandbox = sandbox,
        .policy_eligible = sandbox and url[0] == 0,
        .has_custom_preload = custom_preload_script[0] != 0,
        .ptr = null,
        .window_id = window_id,
        .host_webview_id = if (host_webview_id == 0) null else host_webview_id,
        .renderer = parseWebviewRenderer(renderer),
        .webview_event_handler = webview_event_handler,
        .event_bridge_handler = event_bridge_handler,
        .internal_bridge_handler = _internal_bridge_handler,
        .secret_key = parsed_secret_key,
        .socket_token = socket_token,
        .socket_handle = null,
        .transport_ready = false,
        .plaintext_transport = false,
    }) catch |err| {
        webview_registry_mutex.unlock(coreIo());
        setLastError("Failed to store webview state: {s}", .{@errorName(err)});
        return 0;
    };
    webview_registry_mutex.unlock(coreIo());

    const electrobun_preload_script = buildElectrobunPreload(
        webview_id,
        window_id,
        secret_key,
        sandbox,
    ) orelse {
        webview_registry_mutex.lockUncancelable(coreIo());
        _ = webview_registry.remove(webview_id);
        if (webview_wake != null) webview_events.discard(webview_id);
        webview_registry_mutex.unlock(coreIo());
        return 0;
    };
    defer allocator.free(electrobun_preload_script);

    const callbacks = NativeWebviewCallbacks.init(builtin.os.tag, navigation_callback, webview_event_handler);
    set_next_webview_flags(start_transparent, start_passthrough);
    set_protocols(protocols.views, protocols.app_data);
    const webview_ptr = init_webview(
        webview_id,
        window,
        renderer,
        url,
        x,
        y,
        width,
        height,
        auto_resize,
        partition_identifier,
        callbacks.navigation,
        callbacks.event,
        callbacks.event_bridge,
        if (sandbox) ignorePrivilegedBridge else hostBridgeQueueTrampoline,
        if (sandbox) ignorePrivilegedBridge else internalBridgeCoreTrampoline,
        electrobun_preload_script.ptr,
        custom_preload_script,
        views_root,
        window_state.transparent,
        sandbox,
    );

    if (webview_ptr == null) {
        webview_registry_mutex.lockUncancelable(coreIo());
        _ = webview_registry.remove(webview_id);
        if (webview_wake != null) webview_events.discard(webview_id);
        webview_registry_mutex.unlock(coreIo());
        setLastError("Failed to create webview", .{});
        return 0;
    }

    webview_registry_mutex.lockUncancelable(coreIo());
    const state = webview_registry.getPtr(webview_id) orelse {
        webview_registry_mutex.unlock(coreIo());
        setLastError("Webview {d} disappeared during creation", .{webview_id});
        return 0;
    };
    state.ptr = webview_ptr;
    webview_registry_mutex.unlock(coreIo());

    // `false` preserves the renderer/platform default. An explicit runtime
    // setter can still be used to disable spell checking after enabling it.
    if (spell_check) {
        _ = webviewSetSpellCheck(webview_id, true);
    }

    return webview_id;
}

const WebviewProtocols = struct {
    views: bool = true,
    app_data: bool = false,

    const Setter = *const fn (bool, bool) callconv(.c) void;

    fn take() WebviewProtocols {
        const protocols = next_webview_protocols;
        next_webview_protocols = .{};
        return protocols;
    }

    fn legacyDefaults(_: bool, _: bool) callconv(.c) void {}

    fn resolve(self: WebviewProtocols, comptime lookup: anytype) ?Setter {
        if (lookup(Setter, "setNextWebviewAllowedProtocols")) |setter| return setter;
        if (self.views and !self.app_data) return legacyDefaults;
        setLastError("Native wrapper cannot apply WebView protocol permissions", .{});
        return null;
    }
};

threadlocal var next_webview_protocols: WebviewProtocols = .{};

export fn setNextWebviewAllowedProtocols(allow_views: bool, allow_app_data: bool) void {
    clearLastError();
    next_webview_protocols = .{ .views = allow_views, .app_data = allow_app_data };
}

test "WebView protocol grants are thread-local, consumed on failure and fail closed on old wrappers" {
    const Probe = struct {
        var received: WebviewProtocols = .{};

        fn set(views: bool, app_data: bool) callconv(.c) void {
            received = .{ .views = views, .app_data = app_data };
        }

        fn available(comptime T: type, comptime _: [:0]const u8) ?T {
            return set;
        }

        fn absent(comptime T: type, comptime _: [:0]const u8) ?T {
            return null;
        }

        fn worker() void {
            setNextWebviewAllowedProtocols(true, true);
            const trusted = WebviewProtocols.take();
            const apply = trusted.resolve(available).?;
            apply(trusted.views, trusted.app_data);
        }
    };
    defer clearLastError();
    defer next_webview_protocols = .{};
    const defaults = WebviewProtocols{};
    setNextWebviewAllowedProtocols(false, false);
    const thread = try std.Thread.spawn(.{}, Probe.worker, .{});
    thread.join();
    try std.testing.expectEqual(WebviewProtocols{ .app_data = true }, Probe.received);
    const restricted = WebviewProtocols.take();
    try std.testing.expectEqual(WebviewProtocols{ .views = false }, restricted);
    try std.testing.expect(restricted.resolve(Probe.absent) == null);
    try std.testing.expect(Probe.received.resolve(Probe.absent) == null);
    try std.testing.expect(defaults.resolve(Probe.absent) != null);

    setNextWebviewAllowedProtocols(true, true);
    try std.testing.expectEqual(0, createWebview(
        0, 0, "cef", "", 0, 0, 100, 100, false, "persist:fixture",
        null, null, null, null, null, "", "", "", true, false, false, false,
    ));
    try std.testing.expectEqual(defaults, WebviewProtocols.take());
}

export fn getWebviewPointer(webview_id: u32) WebviewPtr {
    clearLastError();
    return lookupWebviewPtr(webview_id);
}

export fn resizeWebview(
    webview_id: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    masks_json: [*:0]const u8,
) void {
    clearLastError();
    const ResizeWebviewFn = *const fn (WebviewPtr, f64, f64, f64, f64, [*:0]const u8) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const resize_webview = lookupNativeSymbol(ResizeWebviewFn, "resizeWebview") orelse return;
    resize_webview(webview, x, y, width, height, masks_json);
}

export fn loadURLInWebView(webview_id: u32, url: [*:0]const u8) void {
    clearLastError();
    const LoadURLInWebViewFn = *const fn (WebviewPtr, [*:0]const u8) callconv(.c) void;
    const webview = requireNavigationTarget(webview_id) orelse return;
    const load_url_in_webview = lookupNativeSymbol(LoadURLInWebViewFn, "loadURLInWebView") orelse return;
    load_url_in_webview(webview, url);
}

export fn loadHTMLInWebView(webview_id: u32, html: [*:0]const u8) void {
    clearLastError();
    const LoadHTMLInWebViewFn = *const fn (WebviewPtr, [*:0]const u8) callconv(.c) void;
    const webview = requireNavigationTarget(webview_id) orelse return;
    const load_html_in_webview = lookupNativeSymbol(LoadHTMLInWebViewFn, "loadHTMLInWebView") orelse return;
    load_html_in_webview(webview, html);
}

export fn updatePreloadScriptToWebView(
    webview_id: u32,
    script_identifier: [*:0]const u8,
    script: [*:0]const u8,
    all_frames: bool,
) void {
    clearLastError();
    const UpdatePreloadScriptToWebViewFn = *const fn (WebviewPtr, [*:0]const u8, [*:0]const u8, bool) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const update_preload_script_to_webview = lookupNativeSymbol(
        UpdatePreloadScriptToWebViewFn,
        "updatePreloadScriptToWebView",
    ) orelse return;
    update_preload_script_to_webview(webview, script_identifier, script, all_frames);
}

export fn webviewCanGoBack(webview_id: u32) bool {
    clearLastError();
    const WebviewCanGoBackFn = *const fn (WebviewPtr) callconv(.c) bool;
    const webview = lookupWebviewPtr(webview_id) orelse return false;
    const webview_can_go_back = lookupNativeSymbol(WebviewCanGoBackFn, "webviewCanGoBack") orelse return false;
    return webview_can_go_back(webview);
}

export fn webviewCanGoForward(webview_id: u32) bool {
    clearLastError();
    const WebviewCanGoForwardFn = *const fn (WebviewPtr) callconv(.c) bool;
    const webview = lookupWebviewPtr(webview_id) orelse return false;
    const webview_can_go_forward = lookupNativeSymbol(WebviewCanGoForwardFn, "webviewCanGoForward") orelse return false;
    return webview_can_go_forward(webview);
}

export fn webviewFocus(webview_id: u32) void {
    clearLastError();
    const FocusFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const focus = lookupNativeSymbol(FocusFn, "webviewFocus") orelse return;
    focus(webview);
}

export fn webviewGoBack(webview_id: u32) void {
    clearLastError();
    const WebviewGoBackFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireNavigationTarget(webview_id) orelse return;
    const webview_go_back = lookupNativeSymbol(WebviewGoBackFn, "webviewGoBack") orelse return;
    webview_go_back(webview);
}

export fn webviewGoForward(webview_id: u32) void {
    clearLastError();
    const WebviewGoForwardFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireNavigationTarget(webview_id) orelse return;
    const webview_go_forward = lookupNativeSymbol(WebviewGoForwardFn, "webviewGoForward") orelse return;
    webview_go_forward(webview);
}

export fn webviewReload(webview_id: u32) void {
    clearLastError();
    const WebviewReloadFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireNavigationTarget(webview_id) orelse return;
    const webview_reload = lookupNativeSymbol(WebviewReloadFn, "webviewReload") orelse return;
    webview_reload(webview);
}

const resources = @import("webview_resources.zig");
var webview_resources: resources.Registry = .{ .allocator = allocator };

// Calls originate on renderer and runtime threads. Hold the registry mutex
// only for state changes; serialize wakes and tolerate a drain inside a wake.
fn dispatchResourceWakes() void {
    if (webview_resources.dispatch_thread != null) return;
    while (webview_resources.nextNotice()) |notice| {
        webview_resources.dispatch_thread = std.Thread.getCurrentId();
        webview_resources.dispatch_view = switch (notice) {
            .host => |n| n.view,
            .native => 0,
        };
        webview_registry_mutex.unlock(coreIo());
        notice.run();
        webview_registry_mutex.lockUncancelable(coreIo());
        webview_resources.dispatch_thread = null;
        webview_resources.dispatch_view = 0;
        webview_dispatch_complete.broadcast(coreIo());
    }
}

fn removeResourceScope(id: u32) void {
    webview_resources.remove(id);
    detachUnusedWebviewEvents();
    while (webview_resources.dispatch_view == id and webview_resources.dispatch_thread != std.Thread.getCurrentId())
        webview_dispatch_complete.waitUncancelable(coreIo(), &webview_registry_mutex);
}

export fn electrobunInstallWebviewResources(id: u32, origin: ?[*:0]const u8, wake: ?lifecycle.Wake) api.Status {
    return installWebviewResources(id, origin, wake, lookupOptionalNativeSymbol);
}

fn installWebviewResources(id: u32, origin: ?[*:0]const u8, wake: ?lifecycle.Wake, comptime lookup: anytype) api.Status {
    const target = policy.bounded(origin, 280) orelse return .invalid_argument;
    if (wake == null or !std.mem.startsWith(u8, target, "views://") or !policy.validOrigin(target)) return .invalid_argument;
    if (std.mem.eql(u8, target, "views://internal")) return .denied;
    const install = lookup(resources.Install, "electrobunNativeInstallWebviewResources") orelse return .unavailable;
    const attach = lookup(lifecycle.Setter, "setWebviewLifecycleHandler") orelse return .unavailable;
    {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        if (webview_resources.closed) return .closed;
        const view = webview_registry.getPtr(id) orelse return .invalid_handle;
        if (!view.sandbox or !view.policy_eligible or view.has_custom_preload or view.policy != null) return .denied;
        if (view.renderer != .cef) return .unavailable;
        view.policy_eligible = false;
        view.installing_policy = true;
    }
    const result = windowStatus(install(id, origin.?, nativeResourceOpen, nativeResourceRead, nativeResourceClose));
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return .invalid_handle;
    if (!view.installing_policy) return .denied;
    view.installing_policy = false;
    if (result != .ok) return result;
    const status = webview_resources.add(id, target, wake.?);
    if (status != .ok) return status;
    if (webview_event_setter == null) {
        webview_event_setter = attach;
        attach(nativeWebviewLifecycle);
    }
    return .ok;
}

fn nativeResourceOpen(id: u32, origin: ?[*:0]const u8, trusted: bool, url: ?[*:0]const u8, range: ?[*:0]const u8, ready: ?resources.Ready, out: ?*u64) callconv(.c) api.Status {
    const token = out orelse return .invalid_argument;
    token.* = 0;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const status = webview_resources.open(id, origin, trusted, url, range, ready orelse return .invalid_argument, token);
    if (status == .ok) dispatchResourceWakes();
    return status;
}

fn nativeResourceRead(token: u64, headers: ?*resources.Headers, dst: ?[*]u8, cap: u32, out: ?*u32) callconv(.c) api.Status {
    const length = out orelse return .invalid_argument;
    length.* = 0;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const stream = webview_resources.find(token) orelse return .invalid_handle;
    const status = stream.read(headers, dst, cap, length);
    if (stream.notify_host) dispatchResourceWakes();
    return status;
}

fn nativeResourceClose(token: u64) callconv(.c) void {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    webview_resources.close(token);
    dispatchResourceWakes();
}

export fn electrobunReadWebviewResourceEvent(id: u32, dst: ?[*]u8, cap: u32, out: ?*u32) api.Status {
    const length = out orelse return .invalid_argument;
    length.* = 0;
    if (dst == null and cap != 0) return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    return webview_resources.event(id, dst, cap, length);
}

export fn electrobunBeginWebviewResourceResponse(id: u32, token: u64, code: u32, mime: ?[*:0]const u8, total: u64, offset: ?*u64, length: ?*u64) api.Status {
    const off = offset orelse return .invalid_argument;
    const len = length orelse return .invalid_argument;
    if (off == len) return .invalid_argument;
    off.* = 0;
    len.* = 0;
    const content = policy.bounded(mime, 127) orelse return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const stream = webview_resources.owned(id, token) orelse return .invalid_handle;
    const status = stream.begin(code, content, total, off, len);
    if (stream.notify_native) dispatchResourceWakes();
    return status;
}

export fn electrobunWriteWebviewResource(id: u32, token: u64, bytes: ?[*]const u8, length: u32) api.Status {
    if (bytes == null or length == 0 or length > resources.max_chunk) return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const stream = webview_resources.owned(id, token) orelse return .invalid_handle;
    const status = stream.write(allocator, bytes.?[0..length]);
    if (stream.notify_native) dispatchResourceWakes();
    return status;
}

export fn electrobunCancelWebviewResource(id: u32, token: u64) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const stream = webview_resources.owned(id, token) orelse return .invalid_handle;
    webview_resources.abort(stream, false);
    dispatchResourceWakes();
    return .ok;
}

test "resource ABI requires fresh CEF view, wakes without locks and cancels on reload independently of observers" {
    const t = std.testing;
    const Native = struct {
        const origin = "views://fixture";
        const doc = origin ++ "/index.html";
        const url = origin ++ "/__electrobun_resource/media";
        var sink: ?lifecycle.Native = null;
        var open: resources.Open = undefined;
        var read: resources.Read = undefined;
        var close: resources.Close = undefined;
        var host_wakes: usize = 0;
        var native_wakes: usize = 0;
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "setWebviewLifecycleHandler")) return attach;
            if (comptime std.mem.eql(u8, name, "electrobunNativeInstallWebviewResources")) return install;
            return null;
        }
        fn install(id: u32, target: [*:0]const u8, start: resources.Open, pull: resources.Read, finish: resources.Close) callconv(.c) u32 {
            if (lookupWebviewState(id) == null or !std.mem.eql(u8, std.mem.span(target), origin)) return 6;
            open = start;
            read = pull;
            close = finish;
            return 0;
        }
        fn attach(next: ?lifecycle.Native) callconv(.c) void {
            sink = next;
        }
        fn ready(_: u64) callconv(.c) void {
            std.debug.assert(lookupWebviewState(74) != null);
            native_wakes += 1;
        }
        fn wake(view: u32) callconv(.c) void {
            std.debug.assert(lookupWebviewState(view) != null);
            host_wakes += 1;
        }
    };
    var state = std.mem.zeroes(WebviewState);
    state.policy_eligible = true;
    try webview_registry.put(74, state);
    defer webviewRemove(74);
    try t.expectEqual(api.Status.denied, installWebviewResources(74, Native.origin, Native.wake, Native.lookup));
    webview_registry.getPtr(74).?.sandbox = true;
    try t.expectEqual(api.Status.unavailable, installWebviewResources(74, Native.origin, Native.wake, Native.lookup));
    webview_registry.getPtr(74).?.renderer = .cef;
    try t.expectEqual(api.Status.invalid_argument, installWebviewResources(74, "https://app.test", Native.wake, Native.lookup));
    webview_registry.getPtr(74).?.has_custom_preload = true;
    try t.expectEqual(api.Status.denied, installWebviewResources(74, Native.origin, Native.wake, Native.lookup));
    webview_registry.getPtr(74).?.has_custom_preload = false;
    try t.expectEqual(api.Status.ok, installWebviewResources(74, Native.origin, Native.wake, Native.lookup));
    try t.expectEqual(api.Status.denied, installWebviewResources(74, Native.origin, Native.wake, Native.lookup));
    Native.sink.?(74, 1, Native.doc, 0, null);
    Native.sink.?(74, 3, Native.doc, 0, null);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Native.wake, Native.attach));
    try t.expectEqual(api.Status.ok, electrobunSetWebviewLifecycleWakeHandler(null));
    try t.expect(Native.sink != null);
    var id: u64 = 0;
    try t.expectEqual(api.Status.ok, Native.open(74, Native.origin, true, Native.url, "bytes=2-5", Native.ready, &id));
    try t.expectEqual(1, Native.host_wakes);
    var h: resources.Headers = undefined;
    var out: [512]u8 = undefined;
    var n: u32 = 0;
    try t.expectEqual(api.Status.would_block, Native.read(id, &h, null, 0, &n));
    try t.expectEqual(api.Status.ok, electrobunReadWebviewResourceEvent(74, &out, out.len, &n));
    var offset: u64 = 0;
    var length: u64 = 0;
    try t.expectEqual(api.Status.invalid_handle, electrobunBeginWebviewResourceResponse(75, id, 200, "text/plain", 8, &offset, &length));
    try t.expectEqual(api.Status.ok, electrobunBeginWebviewResourceResponse(74, id, 200, "text/plain", 8, &offset, &length));
    try t.expectEqual(1, Native.native_wakes);
    try t.expectEqual(2, offset);
    try t.expectEqual(4, length);
    try t.expectEqual(api.Status.ok, Native.read(id, &h, null, 0, &n));
    try t.expectEqual(206, h.status);
    try t.expectEqualStrings("text/plain", std.mem.sliceTo(&h.mime, 0));
    try t.expectEqual(api.Status.would_block, Native.read(id, null, &out, out.len, &n));
    try t.expectEqual(api.Status.ok, electrobunWriteWebviewResource(74, id, "CDEF", 4));
    try t.expectEqual(2, Native.native_wakes);
    try t.expectEqual(api.Status.ok, Native.read(id, null, &out, out.len, &n));
    try t.expectEqualStrings("CDEF", out[0..n]);
    try t.expectEqual(api.Status.ok, Native.read(id, null, &out, out.len, &n));
    try t.expectEqual(0, n);
    Native.close(id);
    try t.expectEqual(api.Status.invalid_handle, electrobunCancelWebviewResource(74, id));
    try t.expectEqual(api.Status.ok, Native.open(74, Native.origin, true, Native.url, null, Native.ready, &id));
    try t.expectEqual(api.Status.ok, electrobunReadWebviewResourceEvent(74, &out, out.len, &n));
    Native.sink.?(74, 1, Native.doc, 0, null);
    Native.sink.?(74, 3, Native.doc, 0, null);
    try t.expectEqual(api.Status.cancelled, Native.read(id, &h, null, 0, &n));
    Native.close(id);
    try t.expectEqual(api.Status.ok, electrobunReadWebviewResourceEvent(74, &out, out.len, &n));
    try t.expectEqual(api.Status.closed, electrobunReadWebviewResourceEvent(74, &out, out.len, &n));
    try t.expectEqual(api.Status.denied, Native.open(74, Native.origin, true, Native.url, null, Native.ready, &id));
    webviewRemove(74);
    try t.expect(Native.sink == null);
}

const policy = @import("webview_policy.zig");
var policy_count: usize = 0;
var policy_request_serial: u64 = 0;

fn currentPolicy(id: u32) ?*policy.Policy {
    const state = webview_registry.getPtr(id) orelse return null;
    return state.policy;
}

fn nativePolicyDocument(id: u32, origin: ?[*:0]const u8, main: bool) callconv(.c) u64 {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const p = currentPolicy(id) orelse return 0;
    return p.current(origin, main);
}

fn nativePolicyGrant(id: u32, epoch: u64, origin: ?[*:0]const u8, main: bool, name: ?[*:0]const u8) callconv(.c) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const p = currentPolicy(id) orelse return .denied;
    return p.grant(epoch, origin, main, name);
}

fn nativePolicyRequest(id: u32, epoch: u64, origin: ?[*:0]const u8, main: bool, native_id: u64, method: ?[*:0]const u8, params: ?[*:0]const u8) callconv(.c) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const p = currentPolicy(id) orelse return .denied;
    const wake = p.wake orelse return .denied;
    const status = p.enqueue(id, epoch, origin, main, native_id, method, params, &policy_request_serial);
    if (status != .ok or p.waking != null) return status;
    p.waking = std.Thread.getCurrentId();
    while (p.notify) {
        p.notify = false;
        webview_registry_mutex.unlock(coreIo());
        wake(id);
        webview_registry_mutex.lockUncancelable(coreIo());
    }
    p.waking = null;
    if (p.destroy_after_wake) p.destroy();
    webview_dispatch_complete.broadcast(coreIo());
    return .ok;
}

// Caller holds the registry lock and has removed this policy from lookup.
fn releaseWebviewPolicy(p: *policy.Policy) void {
    p.transition(.destroyed, null);
    policy_count -= 1;
    detachUnusedWebviewEvents();
    if (p.waking == std.Thread.getCurrentId()) {
        p.destroy_after_wake = true;
        return;
    }
    while (p.waking != null)
        webview_dispatch_complete.waitUncancelable(coreIo(), &webview_registry_mutex);
    p.destroy();
}

const downloads = @import("webview_downloads.zig");

export fn electrobunConfigureWebviewDownloads(id: u32, wake: ?downloads.Wake) api.Status {
    return configureWebviewDownloads(id, wake, lookupOptionalNativeSymbol);
}

fn configureWebviewDownloads(id: u32, wake: ?downloads.Wake, comptime lookup: anytype) api.Status {
    const handler = wake orelse return .invalid_argument;
    const install = lookup(downloads.Install, "installWebviewDownloads") orelse return .unavailable;
    const control = lookup(downloads.Control, "controlWebviewDownload") orelse return .unavailable;
    const q = allocator.create(downloads.Queue) catch return .failed;
    q.* = .{ .allocator = allocator, .wake = handler, .control = control };
    {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const view = webview_registry.getPtr(id) orelse {
            q.destroy();
            return .invalid_handle;
        };
        if (view.ptr == null) {
            q.destroy();
            return .invalid_handle;
        }
        if (view.guarded or view.installing_policy or view.policy != null or view.downloads != null) {
            q.destroy();
            return .denied;
        }
        view.downloads = q;
    }
    // A wrapper may dispatch to the UI thread. Reject callbacks until
    // installation succeeds, including after a concurrent view removal.
    const status = install(id, nativeDownloadEvent);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return .invalid_handle;
    if (view.downloads != q) return .invalid_handle;
    if (status == .ok) q.installed = true else {
        view.downloads = null;
        q.destroy();
    }
    return status;
}

fn currentDownloads(id: u32) ?*downloads.Queue {
    const view = webview_registry.getPtr(id) orelse return null;
    const q = view.downloads orelse return null;
    return if (q.installed) q else null;
}

fn nativeDownloadEvent(id: u32, download: u32, phase: u32, caps: u32, received: i64, total: i64, url: ?[*:0]const u8, name: ?[*:0]const u8, destination: ?[*:0]const u8, message: ?[*:0]const u8) callconv(.c) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const q = currentDownloads(id) orelse return .denied;
    const status = q.push(id, download, phase, caps, received, total, url, name, destination, message);
    if (status != .ok or q.waking != null or !q.notify) return status;
    q.waking = std.Thread.getCurrentId();
    while (q.notify) {
        q.notify = false;
        webview_registry_mutex.unlock(coreIo());
        q.wake(id);
        webview_registry_mutex.lockUncancelable(coreIo());
    }
    q.waking = null;
    if (q.destroy_after_wake) q.destroy();
    webview_dispatch_complete.broadcast(coreIo());
    return .ok;
}

// Called after detaching the queue under the registry lock. Native
// webviewRemove owns engine cancellation and cleanup of partial files.
fn releaseWebviewDownloads(q: *downloads.Queue) void {
    q.notify = false;
    if (q.waking == std.Thread.getCurrentId()) {
        q.destroy_after_wake = true;
        return;
    }
    while (q.waking != null) webview_dispatch_complete.waitUncancelable(coreIo(), &webview_registry_mutex);
    q.destroy();
}

export fn electrobunReadWebviewDownload(id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (capacity != 0 and dst == null) return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const q = currentDownloads(id) orelse return .invalid_handle;
    return q.read(dst, capacity, length);
}

export fn electrobunControlWebviewDownload(id: u32, download: u32, action: u32, destination: ?[*:0]const u8) api.Status {
    const control = blk: {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const q = currentDownloads(id) orelse return .invalid_handle;
        const status = q.begin(download, action, destination);
        if (status != .ok) return status;
        break :blk q.control;
    };
    const result = control(id, download, action, destination);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    if (currentDownloads(id)) |q| q.end(download, action, result);
    return result;
}

test "WebView downloads reject guarded and stale requests and allow reentrant removal" {
    const t = std.testing;
    const Mock = struct {
        var sink: downloads.Observer = undefined;
        var wakes: usize = 0;
        var nested: api.Status = .failed;
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "installWebviewDownloads")) return install;
            if (comptime std.mem.eql(u8, name, "controlWebviewDownload")) return control;
            return null;
        }
        fn install(id: u32, observer: downloads.Observer) callconv(.c) api.Status {
            sink = observer;
            if (id == 74) return .unavailable;
            return .ok;
        }
        fn control(id: u32, download: u32, action: u32, _: ?[*:0]const u8) callconv(.c) api.Status {
            if (action != 2) return .failed;
            return sink(id, download, 4, 0, 0, -1, null, null, null, null);
        }
        fn wake(id: u32) callconv(.c) void {
            wakes += 1;
            if (wakes == 1) {
                var dst: [1024]u8 = undefined;
                var n: u32 = 0;
                if (electrobunReadWebviewDownload(id, &dst, dst.len, &n) != .ok) return;
                nested = electrobunControlWebviewDownload(id, 1, 2, null);
            } else remove(id);
        }
        fn remove(id: u32) void {
            if (webview_registry.getPtr(id)) |view| view.ptr = null;
            webviewRemove(id);
        }
    };
    defer {
        for (71..75) |id| Mock.remove(@intCast(id));
        shutdownWebviewEvents();
    }
    var state = std.mem.zeroes(WebviewState);
    state.ptr = @ptrFromInt(123);
    for (71..75) |id| try webview_registry.put(@intCast(id), state);
    webview_registry.getPtr(73).?.ptr = null;
    try t.expectEqual(api.Status.invalid_handle, configureWebviewDownloads(73, Mock.wake, Mock.lookup));
    webview_registry.getPtr(73).?.ptr = state.ptr;
    webview_registry.getPtr(72).?.guarded = true;
    try t.expectEqual(api.Status.denied, configureWebviewDownloads(72, Mock.wake, Mock.lookup));
    try t.expectEqual(api.Status.unavailable, configureWebviewDownloads(74, Mock.wake, Mock.lookup));
    try t.expect(webview_registry.getPtr(74).?.downloads == null);
    try t.expectEqual(api.Status.ok, configureWebviewDownloads(71, Mock.wake, Mock.lookup));
    try t.expectEqual(api.Status.denied, configureWebviewDownloads(71, Mock.wake, Mock.lookup));
    try t.expectEqual(api.Status.denied, Mock.sink(73, 1, 0, 0, 0, -1, null, null, null, null));
    try t.expectEqual(api.Status.ok, Mock.sink(71, 1, 0, 0, 0, -1, null, null, null, null));
    try t.expectEqual(api.Status.ok, Mock.nested);
    try t.expectEqual(@as(usize, 2), Mock.wakes);
    try t.expectEqual(api.Status.denied, Mock.sink(71, 2, 0, 0, 0, -1, null, null, null, null));
    try t.expectEqual(api.Status.ok, configureWebviewDownloads(73, Mock.wake, Mock.lookup));
    shutdownWebviewEvents();
    try t.expectEqual(api.Status.denied, Mock.sink(73, 2, 0, 0, 0, -1, null, null, null, null));
}

fn shutdownWebviewEvents() void {
    _ = electrobunSetWebviewLifecycleWakeHandler(null);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    while (true) {
        var views = webview_registry.valueIterator();
        while (views.next()) |view| {
            const q = view.downloads orelse continue;
            view.downloads = null;
            releaseWebviewDownloads(q);
            break;
        } else break;
    }
    webview_resources.closed = true;
    while (webview_resources.scopes.count() != 0) {
        var ids = webview_resources.scopes.keyIterator();
        removeResourceScope(ids.next().?.*);
    }
    while (policy_count != 0) {
        var views = webview_registry.valueIterator();
        while (views.next()) |view| {
            const p = view.policy orelse continue;
            view.policy = null;
            releaseWebviewPolicy(p);
            // release may have dropped the lock while joining a wake.
            break;
        } else break;
    }
}

export fn electrobunConfigureWebviewPolicy(id: u32, json: ?[*:0]const u8, wake: ?lifecycle.Wake) api.Status {
    return configureWebviewPolicy(id, json, wake, lookupOptionalNativeSymbol);
}

fn configureWebviewPolicy(id: u32, json: ?[*:0]const u8, wake: ?lifecycle.Wake, comptime lookup: anytype) api.Status {
    const raw = policy.bounded(json, 8192) orelse return .invalid_argument;
    const p = policy.Policy.create(allocator, raw, wake) catch |err| return if (err == error.OutOfMemory) .failed else .invalid_argument;
    var owned = true;
    defer if (owned) p.destroy();
    const install = lookup(policy.Install, "installWebviewPolicy") orelse return .unavailable;
    const attach = lookup(lifecycle.Setter, "setWebviewLifecycleHandler") orelse return .unavailable;
    if (p.flags & 1 != 0) p.reply = lookup(policy.Reply, "replyWebviewRequest") orelse return .unavailable;

    {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const view = webview_registry.getPtr(id) orelse return .invalid_handle;
        if (!view.sandbox or !view.policy_eligible or view.policy != null or view.downloads != null) return .denied;
        view.policy_eligible = false;
        view.installing_policy = true;
    }
    // UI-thread dispatch must not run under the registry lock. Until the
    // wrapper has acknowledged installation all policy callbacks deny.
    const result = install(id, p.origin.ptr, p.flags, nativePolicyDocument, nativePolicyGrant, nativePolicyRequest);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return .invalid_handle;
    if (!view.installing_policy) return .denied;
    view.installing_policy = false;
    if (result != .ok) return result;
    if (webview_event_setter == null) {
        webview_event_setter = attach;
        attach(nativeWebviewLifecycle);
    }
    view.guarded = true;
    view.policy = p;
    policy_count += 1;
    owned = false;
    return .ok;
}

export fn electrobunReadWebviewRequest(id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (id == 0 or (dst == null and capacity != 0)) return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return .invalid_handle;
    const p = view.policy orelse return .denied;
    return p.read(dst, capacity, length);
}

export fn electrobunReplyWebviewRequest(id: u32, request_id: u64, success: bool, result: ?[*:0]const u8) api.Status {
    const json = policy.bounded(result, 32768) orelse return .invalid_argument;
    if (request_id == 0 or !policy.validJSON(allocator, json)) return .invalid_argument;
    const delivery, const reply = blk: {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const view = webview_registry.getPtr(id) orelse return .invalid_handle;
        const p = view.policy orelse return .denied;
        break :blk .{ p.take(request_id) orelse return .denied, p.reply orelse return .unavailable };
    };
    // The wrapper rechecks its native document at actual delivery. No
    // unscoped evaluateJavaScript fallback can safely satisfy this ABI.
    return reply(id, delivery.epoch, delivery.native, success, result.?);
}

test "strict WebView policies survive observer detach and reject stale, mixed-view and replayed work" {
    const t = std.testing;
    const Native = struct {
        const origin = "https://app.test";
        const json =
            \\{"origin":"https://app.test","methods":["getTheme"],"grants":["camera"]}
        ;
        var callback: ?lifecycle.Native = null;
        var current: policy.Current = undefined;
        var grant: policy.Grant = undefined;
        var request: policy.Request = undefined;
        var replies: usize = 0;
        var removing = false;

        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "installWebviewPolicy")) return install;
            if (comptime std.mem.eql(u8, name, "setWebviewLifecycleHandler")) return attach;
            if (comptime std.mem.eql(u8, name, "replyWebviewRequest")) return reply;
            return null;
        }

        fn attach(next: ?lifecycle.Native) callconv(.c) void {
            callback = next;
        }
        fn install(id: u32, target: [*:0]const u8, flags: u32, doc: policy.Current, allow: policy.Grant, enqueue: policy.Request) callconv(.c) api.Status {
            if (id == 52) return .unavailable;
            if (flags != 3 or !std.mem.eql(u8, std.mem.span(target), origin)) return .failed;
            current = doc;
            grant = allow;
            request = enqueue;
            return .ok;
        }
        fn reply(id: u32, epoch: u64, native: u64, success: bool, json_result: [*:0]const u8) callconv(.c) api.Status {
            if (id != 50 or epoch != 2 or native != 17 or !success or !std.mem.eql(u8, std.mem.span(json_result), "42")) return .denied;
            replies += 1;
            return .ok;
        }
        fn wake(id: u32) callconv(.c) void {
            if (removing) webviewRemove(id);
        }
        fn open(id: u32) u64 {
            callback.?(id, 1, origin, 0, null);
            callback.?(id, 3, origin, 0, null);
            return current(id, origin, true);
        }
    };
    defer {
        for (50..54) |id| webviewRemove(@intCast(id));
        shutdownWebviewEvents();
        webview_resources.closed = false;
    }
    var state = std.mem.zeroes(WebviewState);
    state.sandbox = true;
    state.policy_eligible = true;
    for (50..53) |id| try webview_registry.put(@intCast(id), state);
    state.sandbox = false;
    try webview_registry.put(53, state);
    try t.expectEqual(api.Status.denied, configureWebviewPolicy(53, Native.json, Native.wake, Native.lookup));
    try t.expectEqual(api.Status.unavailable, configureWebviewPolicy(52, Native.json, Native.wake, Native.lookup));
    try t.expectEqual(api.Status.ok, configureWebviewPolicy(50, Native.json, Native.wake, Native.lookup));
    try t.expectEqual(api.Status.denied, configureWebviewPolicy(50, Native.json, Native.wake, Native.lookup));
    try t.expectEqual(api.Status.ok, configureWebviewPolicy(51, Native.json, Native.wake, Native.lookup));
    const first = Native.open(50);
    _ = Native.open(51);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Native.wake, Native.attach));
    try t.expectEqual(api.Status.ok, electrobunSetWebviewLifecycleWakeHandler(null));
    try t.expect(Native.callback != null);
    try t.expectEqual(api.Status.ok, Native.grant(50, first, Native.origin, true, "camera"));
    try t.expectEqual(api.Status.ok, Native.request(50, first, Native.origin, true, 15, "getTheme", "null"));
    const old = policy_request_serial;
    var buf: [1024]u8 = undefined;
    var len: u32 = 0;
    try t.expectEqual(api.Status.ok, electrobunReadWebviewRequest(50, &buf, buf.len, &len));
    try t.expectEqual(api.Status.denied, electrobunReplyWebviewRequest(51, old, true, "42"));
    try t.expectEqual(api.Status.ok, Native.request(50, first, Native.origin, true, 16, "getTheme", "null"));
    const next = Native.open(50);
    try t.expect(next > first);
    try t.expectEqual(api.Status.denied, Native.grant(50, first, Native.origin, true, "camera"));
    try t.expectEqual(api.Status.denied, Native.request(50, first, Native.origin, true, 17, "getTheme", "null"));
    try t.expectEqual(api.Status.would_block, electrobunReadWebviewRequest(50, &buf, buf.len, &len));
    try t.expectEqual(api.Status.denied, electrobunReplyWebviewRequest(50, old, true, "42"));
    try t.expectEqual(api.Status.ok, Native.request(50, next, Native.origin, true, 17, "getTheme", "null"));
    const valid = policy_request_serial;
    try t.expectEqual(api.Status.ok, electrobunReadWebviewRequest(50, &buf, buf.len, &len));
    try t.expectEqual(api.Status.invalid_argument, electrobunReplyWebviewRequest(50, valid, true, "!"));
    try t.expectEqual(api.Status.ok, electrobunReplyWebviewRequest(50, valid, true, "42"));
    try t.expectEqual(api.Status.denied, electrobunReplyWebviewRequest(50, valid, true, "42"));
    try t.expectEqual(1, Native.replies);
    Native.removing = true;
    try t.expectEqual(api.Status.ok, Native.request(50, next, Native.origin, true, 18, "getTheme", "null"));
    try t.expectEqual(api.Status.invalid_handle, electrobunReadWebviewRequest(50, &buf, buf.len, &len));
    try t.expectEqual(api.Status.denied, Native.grant(50, next, Native.origin, true, "camera"));
    webviewRemove(51);
    try t.expect(Native.callback == null);
}

fn requireNavigationTarget(id: u32) WebviewPtr {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    if (webview_registry.getPtr(id)) |view| {
        view.policy_eligible = false;
        if (view.installing_policy) {
            setLastError("Webview {d} policy installation in progress", .{id});
            return null;
        }
        if (view.ptr) |ptr| return ptr;
    }
    setLastError("Webview {d} not found", .{id});
    return null;
}

fn ignorePrivilegedBridge(_: u32, _: [*:0]const u8) callconv(.c) void {}

const lifecycle = @import("webview_lifecycle.zig");

// Protected by webview_registry_mutex. Native registration is an atomic
// pointer store, never a callback. SDK wake handlers run outside the lock.
var webview_events: lifecycle.Stream = .{ .allocator = allocator };
var webview_event_setter: ?lifecycle.Setter = null;
var webview_wake: ?lifecycle.Wake = null;
var webview_dispatch_thread: ?std.Thread.Id = null;
var webview_dispatch_complete: synchronization.Condition = .init;

fn dispatchWebviewWakes() void {
    if (webview_dispatch_thread != null) return;
    webview_dispatch_thread = std.Thread.getCurrentId();
    defer {
        webview_dispatch_thread = null;
        webview_dispatch_complete.broadcast(coreIo());
    }
    while (webview_wake) |wake| {
        const id = webview_events.nextWake() orelse break;
        webview_registry_mutex.unlock(coreIo());
        wake(id);
        webview_registry_mutex.lockUncancelable(coreIo());
    }
}

fn nativeWebviewLifecycle(id: u32, phase: u32, url: ?[*:0]const u8, code: i32, reason: ?[*:0]const u8) callconv(.c) void {
    if (phase < 1 or phase > 8) return;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return;
    const event: lifecycle.Phase = @fromBackingInt(@intCast(phase));
    if (view.policy) |p| p.transition(event, url);
    if (webview_resources.scopes.count() != 0) webview_resources.transition(id, event, url);
    var dismiss: ?view_output.Dismiss = null;
    if (webview_outputs.count != 0) switch (event) {
        .started, .committed, .failed, .cancelled, .@"renderer-gone" => {
            if (webview_outputs.byView(id)) |job| dismiss = cancelWebviewOutputLocked(job);
        },
        else => {},
    };
    if (webview_wake != null) {
        webview_events.record(id, event, url, code, reason);
        dispatchWebviewWakes();
    }
    if (webview_resources.scopes.count() != 0) dispatchResourceWakes();
    if (dismiss) |d| {
        webview_registry_mutex.unlock(coreIo());
        dismissWebviewOutput(d);
        webview_registry_mutex.lockUncancelable(coreIo());
    }
}

export fn electrobunSetWebviewLifecycleWakeHandler(handler: ?lifecycle.Wake) api.Status {
    const setter = if (handler != null)
        lookupOptionalNativeSymbol(lifecycle.Setter, "setWebviewLifecycleHandler") orelse return .unavailable
    else
        null;
    return setWebviewLifecycleConsumer(handler, setter);
}

fn setWebviewLifecycleConsumer(handler: ?lifecycle.Wake, setter: ?lifecycle.Setter) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    if (webview_wake != handler) {
        webview_events.clear();
        webview_wake = handler;
        if (policy_count == 0 and webview_outputs.count == 0 and webview_resources.scopes.count() == 0) {
            if (webview_event_setter) |detach| detach(null);
            webview_event_setter = setter;
            if (setter) |attach| attach(nativeWebviewLifecycle);
        }
    }
    // Never return from detach with an SDK callback still executing on
    // another thread. Detach from inside a wake is safe and non-blocking.
    while (webview_dispatch_thread != null and webview_dispatch_thread != std.Thread.getCurrentId())
        webview_dispatch_complete.waitUncancelable(coreIo(), &webview_registry_mutex);
    return .ok;
}

export fn electrobunReadWebviewLifecycleEvent(id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    return readWebviewLifecycle(.event, id, dst, capacity, out_length);
}

export fn electrobunGetWebviewLifecycleState(id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    return readWebviewLifecycle(.state, id, dst, capacity, out_length);
}

fn readWebviewLifecycle(comptime source: enum { event, state }, id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (id == 0 or (capacity != 0 and dst == null)) return .invalid_argument;
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    if (webview_wake == null) return .unavailable;
    const live = webview_registry.contains(id);
    return switch (source) {
        .event => webview_events.read(id, live, dst, capacity, length),
        .state => webview_events.snapshot(id, live, dst, capacity, length),
    };
}

test "WebView lifecycle native ingress supports nested delivery, removal and callback detach" {
    const t = std.testing;
    const Mock = struct {
        var sink: ?lifecycle.Native = null;
        var depth: usize = 0;
        var wakes: usize = 0;
        var ok = true;
        fn bind(next: ?lifecycle.Native) callconv(.c) void {
            sink = next;
        }
        fn wake(id: u32) callconv(.c) void {
            depth += 1;
            defer depth -= 1;
            wakes += 1;
            if (depth != 1 or id != 45) ok = false;
            if (wakes == 1) sink.?(id, 3, "views://test", 0, null);
            var probe_length: u32 = 0;
            if (wakes == 2 and electrobunGetWebviewLifecycleState(id, null, 0, &probe_length) != .buffer_too_small) ok = false;
            if (wakes == 4 and electrobunGetWebviewLifecycleState(id, null, 0, &probe_length) != .invalid_handle) ok = false;
            if (wakes == 4 and electrobunSetWebviewLifecycleWakeHandler(null) != .ok) ok = false;
        }
    };
    try webview_registry.put(45, std.mem.zeroes(WebviewState));
    defer _ = webview_registry.remove(45);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Mock.wake, Mock.bind));
    defer _ = electrobunSetWebviewLifecycleWakeHandler(null);
    const sink = Mock.sink.?;
    sink(46, 1, null, 0, null);
    sink(45, 9, null, 0, null);
    try t.expectEqual(0, Mock.wakes);
    sink(45, 1, "views://test", 0, null);
    try t.expectEqual(2, Mock.wakes);
    var bytes: [lifecycle.max_json]u8 = undefined;
    var len: u32 = 0;
    for (0..2) |_| try t.expectEqual(api.Status.ok, electrobunReadWebviewLifecycleEvent(45, &bytes, bytes.len, &len));
    try t.expectEqual(api.Status.would_block, electrobunReadWebviewLifecycleEvent(45, null, 0, &len));
    sink(45, 4, "views://test", 200, null);
    webviewRemove(45);
    try t.expectEqual(4, Mock.wakes);
    try t.expect(Mock.ok and Mock.sink == null);
    try t.expectEqual(api.Status.unavailable, electrobunReadWebviewLifecycleEvent(45, &bytes, bytes.len, &len));
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Mock.wake, Mock.bind));
    sink(45, 1, "views://stale", 0, null);
    try t.expectEqual(4, Mock.wakes);
    try t.expectEqual(api.Status.invalid_handle, electrobunReadWebviewLifecycleEvent(45, &bytes, bytes.len, &len));
}

test "WebView lifecycle state is scoped to a live view and the installed wake handler" {
    const t = std.testing;
    const Mock = struct {
        var sink: ?lifecycle.Native = null;
        var wakes: usize = 0;
        fn bind(next: ?lifecycle.Native) callconv(.c) void {
            sink = next;
        }
        fn wake(_: u32) callconv(.c) void {
            wakes += 1;
        }
        fn replacement(_: u32) callconv(.c) void {}
    };
    var counter = t.FailingAllocator.init(t.allocator, .{});
    const saved = webview_events;
    const was_closed = webview_resources.closed;
    webview_events = .{ .allocator = counter.allocator() };
    defer {
        _ = electrobunSetWebviewLifecycleWakeHandler(null);
        webview_events = saved;
        webview_resources.closed = was_closed;
    }
    try webview_registry.put(47, std.mem.zeroes(WebviewState));
    defer _ = webview_registry.remove(47);
    var len: u32 = 1;
    const get = electrobunGetWebviewLifecycleState;
    try t.expectEqual(api.Status.invalid_argument, get(0, null, 0, &len));
    try t.expectEqual(0, len);
    try t.expectEqual(api.Status.invalid_argument, get(47, null, 1, &len));
    try t.expectEqual(api.Status.invalid_argument, get(47, null, 0, null));
    // Policy or resource consumers can keep native ingress attached by themselves.
    nativeWebviewLifecycle(47, 1, null, 0, null);
    nativeWebviewLifecycle(47, 3, "views://unobserved", 0, null);
    try t.expectEqual(api.Status.unavailable, get(47, null, 0, &len));
    try t.expectEqual(0, counter.allocations);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Mock.wake, Mock.bind));
    try t.expectEqual(api.Status.invalid_handle, get(48, null, 0, &len));
    try t.expectEqual(api.Status.would_block, get(47, null, 0, &len));
    const sink = Mock.sink.?;
    sink(47, 4, "views://unobserved", 200, null);
    try t.expectEqual(api.Status.would_block, get(47, null, 0, &len));
    sink(47, 1, null, 0, null);
    sink(47, 3, "views://observed", 0, null);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Mock.wake, Mock.bind));
    var buf: [lifecycle.max_json]u8 = @splat(0xaa);
    try t.expectEqual(api.Status.buffer_too_small, get(47, null, 0, &len));
    const required = len;
    try t.expect(required > 0 and required < buf.len);
    try t.expectEqual(api.Status.buffer_too_small, get(47, &buf, required - 1, &len));
    try t.expectEqual(required, len);
    try t.expect(std.mem.allEqual(u8, &buf, 0xaa));
    try t.expectEqual(api.Status.ok, get(47, &buf, required, &len));
    try t.expectEqual(required, len);
    try t.expectEqual(0xaa, buf[len]);
    try t.expect(std.mem.indexOf(u8, buf[0..len], "views://observed") != null);
    try t.expectEqual(2, Mock.wakes);
    try t.expectEqual(api.Status.ok, setWebviewLifecycleConsumer(Mock.replacement, Mock.bind));
    try t.expectEqual(counter.allocated_bytes, counter.freed_bytes);
    try t.expectEqual(api.Status.would_block, get(47, null, 0, &len));
    try t.expectEqual(0, len);
    try t.expectEqual(api.Status.would_block, electrobunReadWebviewLifecycleEvent(47, null, 0, &len));
    sink(47, 1, null, 0, null);
    sink(47, 3, "views://second", 0, null);
    sink(47, 4, null, 200, null);
    for (0..3) |_| try t.expectEqual(api.Status.ok, electrobunReadWebviewLifecycleEvent(47, &buf, buf.len, &len));
    try t.expectEqual(api.Status.ok, get(47, &buf, buf.len, &len));
    webviewRemove(47);
    try t.expectEqual(api.Status.invalid_handle, get(47, null, 0, &len));
    try t.expectEqual(0, len);
    try t.expectEqual(api.Status.ok, electrobunReadWebviewLifecycleEvent(47, &buf, buf.len, &len));
    try t.expect(std.mem.indexOf(u8, buf[0..len], "destroyed") != null);
    try webview_registry.put(47, std.mem.zeroes(WebviewState));
    try t.expectEqual(api.Status.would_block, get(47, null, 0, &len));
    sink(47, 1, null, 0, null);
    sink(47, 3, "views://shutdown", 0, null);
    shutdownWebviewEvents();
    try t.expect(Mock.sink == null);
    try t.expectEqual(api.Status.unavailable, get(47, null, 0, &len));
    try t.expectEqual(counter.allocated_bytes, counter.freed_bytes);
}

export fn webviewRemove(webview_id: u32) void {
    clearLastError();
    const WebviewRemoveFn = *const fn (WebviewPtr) callconv(.c) void;

    webview_registry_mutex.lockUncancelable(coreIo());
    const removed = webview_registry.fetchRemove(webview_id);
    if (removed) |entry| if (entry.value.downloads) |q| releaseWebviewDownloads(q);
    if (webview_resources.scopes.contains(webview_id)) removeResourceScope(webview_id);
    const output_cancel = if (webview_outputs.byView(webview_id)) |job| removeWebviewOutputLocked(job.token) else null;
    if (removed) |entry| if (entry.value.policy) |p| releaseWebviewPolicy(p);
    if (removed != null and webview_wake != null) {
        webview_events.record(webview_id, .destroyed, null, 0, null);
        dispatchWebviewWakes();
    }
    webview_registry_mutex.unlock(coreIo());

    if (output_cancel) |d| d.run();
    const webview = if (removed) |entry| entry.value.ptr else null;
    const socket_handle = if (removed) |entry| entry.value.socket_handle else null;
    if (socket_handle) |handle| {
        // On Windows the connection thread owns a blocking read on this
        // socket. Shutting it down from the UI thread can wedge inside
        // Winsock while the peer WebView2 controller is still alive. Closing
        // the controller below closes the browser endpoint; the connection
        // thread then returns from its read loop and closes its own socket.
        if (builtin.os.tag != .windows) {
            shutdownSocketHandle(handle);
        }
    }
    if (webview == null) {
        return;
    }

    const webview_remove = lookupNativeSymbol(WebviewRemoveFn, "webviewRemove") orelse return;
    webview_remove(webview);
}

const SetWebviewHTMLContentFn = *const fn (u32, [*:0]const u8) callconv(.c) void;

fn storeLiveWebviewHTML(id: u32, html: [*:0]const u8, write: SetWebviewHTMLContentFn) bool {
    // Raw wrappers support preloading by ID. Serialize this synchronous,
    // callback-free write with fetchRemove so a late write cannot become a
    // preload after teardown. Keep symbol lookup and navigation outside.
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id);
    if (view == null or view.?.ptr == null) {
        setLastError("Webview {d} not found", .{id});
        return false;
    }
    write(id, html);
    return true;
}

fn storeWebviewHTML(id: u32, html: [*:0]const u8) bool {
    const write = lookupNativeSymbol(SetWebviewHTMLContentFn, "setWebviewHTMLContent") orelse return false;
    return storeLiveWebviewHTML(id, html, write);
}

export fn setWebviewHTMLContent(webview_id: u32, html: [*:0]const u8) void {
    clearLastError();
    _ = storeWebviewHTML(webview_id, html);
}

test "WebView HTML writes require a live view through publication and stop at removal" {
    const t = std.testing;
    const Mock = struct {
        var writes: usize = 0;
        var serialized = true;
        fn write(_: u32, _: [*:0]const u8) callconv(.c) void {
            writes += 1;
            if (comptime @hasDecl(synchronization.Mutex, "tryLock")) {
                if (webview_registry_mutex.tryLock()) {
                    serialized = false;
                    webview_registry_mutex.unlock(coreIo());
                }
            }
        }
    };
    defer clearLastError();
    try webview_registry.put(46, std.mem.zeroes(WebviewState));
    defer _ = webview_registry.remove(46);
    try t.expect(!storeLiveWebviewHTML(46, "pending", Mock.write));
    var native_view: u8 = 0;
    webview_registry.getPtr(46).?.ptr = &native_view;
    try t.expect(storeLiveWebviewHTML(46, "live", Mock.write));
    try t.expect(Mock.serialized);
    // Suppress native teardown of the mock pointer.
    webview_registry.getPtr(46).?.ptr = null;
    webviewRemove(46);
    try t.expect(!storeLiveWebviewHTML(46, "late", Mock.write));
    try t.expectEqual(1, Mock.writes);
}

export fn webviewSetTransparent(webview_id: u32, transparent: bool) void {
    clearLastError();
    const WebviewSetTransparentFn = *const fn (WebviewPtr, bool) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_set_transparent = lookupNativeSymbol(WebviewSetTransparentFn, "webviewSetTransparent") orelse return;
    webview_set_transparent(webview, transparent);
}

export fn webviewSetPassthrough(webview_id: u32, passthrough: bool) void {
    clearLastError();
    const WebviewSetPassthroughFn = *const fn (WebviewPtr, bool) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_set_passthrough = lookupNativeSymbol(WebviewSetPassthroughFn, "webviewSetPassthrough") orelse return;
    webview_set_passthrough(webview, passthrough);
}

export fn webviewSetHidden(webview_id: u32, hidden: bool) void {
    clearLastError();
    const WebviewSetHiddenFn = *const fn (WebviewPtr, bool) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_set_hidden = lookupNativeSymbol(WebviewSetHiddenFn, "webviewSetHidden") orelse return;
    webview_set_hidden(webview, hidden);
}

export fn webviewSetSpellCheck(webview_id: u32, enabled: bool) bool {
    clearLastError();
    const WebviewSetSpellCheckFn = *const fn (WebviewPtr, bool) callconv(.c) bool;
    const webview = requireWebviewPtr(webview_id) orelse return false;
    const webview_set_spell_check = lookupNativeSymbol(
        WebviewSetSpellCheckFn,
        "webviewSetSpellCheck",
    ) orelse return false;
    return webview_set_spell_check(webview, enabled);
}

// Optional restricted-view contract. The native renderer owns the immutable
// decision callback for the view's lifetime. Host callbacks are pure and
// callable on any thread. Later rule updates may only narrow the boundary.
const NavigationGuardInstall = *const fn (WebviewPtr, [*:0]const u8, DecideNavigationHandler) callconv(.c) u32;

export fn electrobunSetWebviewNavigationGuard(id: u32, rules_json: ?[*:0]const u8, guard: ?DecideNavigationHandler) api.Status {
    const install = lookupOptionalNativeSymbol(NavigationGuardInstall, "installWebviewNavigationGuard");
    return installNavigationGuard(id, rules_json, guard, install);
}

fn installNavigationGuard(id: u32, rules_json: ?[*:0]const u8, guard: ?DecideNavigationHandler, install: ?NavigationGuardInstall) api.Status {
    const bind = install orelse return .unavailable;
    const check = guard orelse return .invalid_argument;
    const raw = policy.bounded(rules_json, 16384) orelse return .invalid_argument;
    // Serialized-rule parsers in older wrappers disagree about escapes.
    // The Spark host decodes and normalizes the array before this call.
    if (std.mem.indexOfScalar(u8, raw, '\\') != null) return .invalid_argument;
    const parsed = std.json.parseFromSlice([]const []const u8, allocator, raw, .{}) catch return .invalid_argument;
    defer parsed.deinit();
    if (parsed.value.len > 128) return .invalid_argument;

    const ptr = blk: {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const view = webview_registry.getPtr(id) orelse return .invalid_handle;
        if (!view.sandbox or !view.policy_eligible or view.policy != null or view.downloads != null) return .denied;
        const ptr = view.ptr orelse return .invalid_handle;
        view.policy_eligible = false;
        view.installing_policy = true;
        break :blk ptr;
    };
    // The caller owns this new, empty view on its UI thread. Do not hold
    // the registry lock across native callbacks or UI dispatch.
    const result = bind(ptr, rules_json.?, check);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const view = webview_registry.getPtr(id) orelse return .invalid_handle;
    if (view.ptr != ptr or !view.installing_policy) return .invalid_handle;
    view.installing_policy = false;
    view.guarded = result == 0;
    return std.enums.fromInt(api.Status, result) orelse .failed;
}

test "navigation guard consumes an empty sandbox once and blocks loading during install" {
    const t = std.testing;
    const Mock = struct {
        var calls: usize = 0;
        fn bind(ptr: WebviewPtr, json: [*:0]const u8, check: DecideNavigationHandler) callconv(.c) u32 {
            std.debug.assert(@intFromPtr(ptr) == 123 and check(52, json) == 1);
            std.debug.assert(requireNavigationTarget(52) == null);
            calls += 1;
            return 0;
        }
        fn decide(_: u32, text: [*:0]const u8) callconv(.c) u32 {
            return @intFromBool(std.mem.eql(u8, std.mem.span(text), "[\"^*\"]"));
        }
    };
    var state = std.mem.zeroes(WebviewState);
    state.ptr = @ptrFromInt(123);
    state.policy_eligible = true;
    try webview_registry.put(52, state);
    defer _ = webview_registry.remove(52);
    defer clearLastError();
    try t.expectEqual(api.Status.unavailable, installNavigationGuard(52, "[]", Mock.decide, null));
    try t.expectEqual(api.Status.denied, installNavigationGuard(52, "[]", Mock.decide, Mock.bind));
    webview_registry.getPtr(52).?.sandbox = true;
    try t.expectEqual(api.Status.invalid_argument, installNavigationGuard(52, "[12]", Mock.decide, Mock.bind));
    try t.expectEqual(api.Status.invalid_argument, installNavigationGuard(52, "[]", null, Mock.bind));
    try t.expectEqual(api.Status.ok, installNavigationGuard(52, "[\"^*\"]", Mock.decide, Mock.bind));
    try t.expectEqual(api.Status.denied, installNavigationGuard(52, "[]", Mock.decide, Mock.bind));
    try t.expectEqual(123, @intFromPtr(requireNavigationTarget(52)));
    try t.expectEqual(1, Mock.calls);
}

export fn setWebviewNavigationRules(webview_id: u32, rules_json: [*:0]const u8) void {
    clearLastError();
    const SetWebviewNavigationRulesFn = *const fn (WebviewPtr, [*:0]const u8) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const set_webview_navigation_rules = lookupNativeSymbol(
        SetWebviewNavigationRulesFn,
        "setWebviewNavigationRules",
    ) orelse return;
    set_webview_navigation_rules(webview, rules_json);
}

export fn webviewFindInPage(
    webview_id: u32,
    search_text: [*:0]const u8,
    forward: bool,
    match_case: bool,
) void {
    clearLastError();
    const WebviewFindInPageFn = *const fn (WebviewPtr, [*:0]const u8, bool, bool) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_find_in_page = lookupNativeSymbol(WebviewFindInPageFn, "webviewFindInPage") orelse return;
    webview_find_in_page(webview, search_text, forward, match_case);
}

export fn webviewStopFind(webview_id: u32) void {
    clearLastError();
    const WebviewStopFindFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_stop_find = lookupNativeSymbol(WebviewStopFindFn, "webviewStopFind") orelse return;
    webview_stop_find(webview);
}

export fn evaluateJavaScriptWithNoCompletion(webview_id: u32, js: [*:0]const u8) void {
    clearLastError();
    const EvaluateJavaScriptWithNoCompletionFn = *const fn (WebviewPtr, [*:0]const u8) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const evaluate_javascript_with_no_completion = lookupNativeSymbol(
        EvaluateJavaScriptWithNoCompletionFn,
        "evaluateJavaScriptWithNoCompletion",
    ) orelse return;
    evaluate_javascript_with_no_completion(webview, js);
}

export fn dispatchHostWebviewEvent(
    webview_id: u32,
    event_name: [*:0]const u8,
    detail: [*:0]const u8,
) bool {
    clearLastError();

    const host_webview_id = lookupWebviewHostId(webview_id) orelse return false;
    const js = buildHostWebviewEventJavascript(webview_id, event_name, detail) orelse return false;
    defer allocator.free(js);

    evaluateJavaScriptWithNoCompletion(host_webview_id, js.ptr);
    return true;
}

export fn clearWebviewHostTransport(webview_id: u32) void {
    clearLastError();
    closeAndClearWebviewSocketHandle(webview_id);
}

export fn setWebviewPlaintextHostTransport(webview_id: u32, enabled: bool) void {
    clearLastError();
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());

    const state = webview_registry.getPtr(webview_id) orelse {
        setLastError("Webview {d} not found", .{webview_id});
        return;
    };
    state.plaintext_transport = enabled;
}

export fn sendHostMessageToWebviewViaTransport(webview_id: u32, message_json: [*:0]const u8) bool {
    clearLastError();

    if (builtin.os.tag == .windows) {
        return false;
    }
    if (std.mem.span(message_json).len > websocket_payload_limit) return false;

    const context = lookupWebviewTransportContext(webview_id) orelse return false;
    if (!context.transport_ready) {
        return false;
    }
    const socket_handle = context.socket_handle orelse return false;

    if (context.plaintext_transport) {
        const plaintext_packet = allocator.dupe(u8, std.mem.span(message_json)) catch |err| {
            setLastError("Failed to allocate host transport packet: {s}", .{@errorName(err)});
            return false;
        };
        return enqueueHostTransportSend(webview_id, socket_handle, 0x1, plaintext_packet);
    }

    const encrypted_packet = encryptHostTransportPacket(std.mem.span(message_json), context.secret_key) catch |err| {
        setLastError("Failed to encrypt host transport packet: {s}", .{@errorName(err)});
        return false;
    };

    return enqueueHostTransportSend(webview_id, socket_handle, 0x1, encrypted_packet);
}

export fn sendPreEncryptedHostMessageToWebviewViaTransport(
    webview_id: u32,
    encrypted_packet_json: [*:0]const u8,
) bool {
    clearLastError();

    if (builtin.os.tag != .linux) {
        return false;
    }
    if (std.mem.span(encrypted_packet_json).len > websocket_payload_limit) return false;

    const context = lookupWebviewTransportContext(webview_id) orelse return false;
    if (!context.transport_ready) {
        return false;
    }
    const socket_handle = context.socket_handle orelse return false;
    const encrypted_packet = allocator.dupe(u8, std.mem.span(encrypted_packet_json)) catch |err| {
        setLastError("Failed to allocate pre-encrypted host transport packet: {s}", .{@errorName(err)});
        return false;
    };

    return enqueueHostTransportSend(webview_id, socket_handle, 0x1, encrypted_packet);
}

export fn sendInternalMessageToWebview(webview_id: u32, message_json: [*:0]const u8) bool {
    clearLastError();

    const js = buildInternalMessageJavascript(message_json) orelse return false;
    defer allocator.free(js);

    evaluateJavaScriptWithNoCompletion(webview_id, js.ptr);
    return true;
}

export fn webviewOpenDevTools(webview_id: u32) void {
    clearLastError();
    const WebviewOpenDevToolsFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_open_devtools = lookupNativeSymbol(WebviewOpenDevToolsFn, "webviewOpenDevTools") orelse return;
    webview_open_devtools(webview);
}

export fn webviewCloseDevTools(webview_id: u32) void {
    clearLastError();
    const WebviewCloseDevToolsFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_close_devtools = lookupNativeSymbol(WebviewCloseDevToolsFn, "webviewCloseDevTools") orelse return;
    webview_close_devtools(webview);
}

export fn webviewToggleDevTools(webview_id: u32) void {
    clearLastError();
    const WebviewToggleDevToolsFn = *const fn (WebviewPtr) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_toggle_devtools = lookupNativeSymbol(WebviewToggleDevToolsFn, "webviewToggleDevTools") orelse return;
    webview_toggle_devtools(webview);
}

export fn webviewSetPageZoom(webview_id: u32, zoom_level: f64) void {
    clearLastError();
    const WebviewSetPageZoomFn = *const fn (WebviewPtr, f64) callconv(.c) void;
    const webview = requireWebviewPtr(webview_id) orelse return;
    const webview_set_page_zoom = lookupNativeSymbol(WebviewSetPageZoomFn, "webviewSetPageZoom") orelse return;
    webview_set_page_zoom(webview, zoom_level);
}

export fn webviewGetPageZoom(webview_id: u32) f64 {
    clearLastError();
    const WebviewGetPageZoomFn = *const fn (WebviewPtr) callconv(.c) f64;
    const webview = lookupWebviewPtr(webview_id) orelse return 1.0;
    const webview_get_page_zoom = lookupNativeSymbol(WebviewGetPageZoomFn, "webviewGetPageZoom") orelse return 1.0;
    return webview_get_page_zoom(webview);
}

export fn createWGPUView(
    window_id: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    auto_resize: bool,
    start_transparent: bool,
    start_passthrough: bool,
) u32 {
    clearLastError();

    const InitWGPUViewFn = *const fn (
        u32,
        WindowPtr,
        f64,
        f64,
        f64,
        f64,
        bool,
        bool,
        bool,
    ) callconv(.c) WgpuViewPtr;

    const window = requireWindowPtr(window_id) orelse return 0;
    const init_wgpu_view = lookupNativeSymbol(InitWGPUViewFn, "initWGPUView") orelse return 0;

    wgpu_view_registry_mutex.lockUncancelable(coreIo());
    const start_id = next_wgpu_view_id;
    var wgpu_view_id = next_wgpu_view_id;

    while (wgpu_view_id == 0 or wgpu_view_registry.contains(wgpu_view_id)) {
        wgpu_view_id +%= 1;
        if (wgpu_view_id == 0) {
            wgpu_view_id = 1;
        }
        if (wgpu_view_id == start_id) {
            wgpu_view_registry_mutex.unlock(coreIo());
            setLastError("Failed to allocate WGPUView id", .{});
            return 0;
        }
    }

    next_wgpu_view_id = wgpu_view_id +% 1;
    if (next_wgpu_view_id == 0) {
        next_wgpu_view_id = 1;
    }

    wgpu_view_registry.put(wgpu_view_id, .{
        .ptr = null,
        .window_id = window_id,
    }) catch |err| {
        wgpu_view_registry_mutex.unlock(coreIo());
        setLastError("Failed to store WGPUView state: {s}", .{@errorName(err)});
        return 0;
    };
    wgpu_view_registry_mutex.unlock(coreIo());

    const wgpu_view_ptr = init_wgpu_view(
        wgpu_view_id,
        window,
        x,
        y,
        width,
        height,
        auto_resize,
        start_transparent,
        start_passthrough,
    );

    if (wgpu_view_ptr == null) {
        wgpu_view_registry_mutex.lockUncancelable(coreIo());
        _ = wgpu_view_registry.remove(wgpu_view_id);
        wgpu_view_registry_mutex.unlock(coreIo());
        setLastError("Failed to create WGPUView", .{});
        return 0;
    }

    wgpu_view_registry_mutex.lockUncancelable(coreIo());
    const state = wgpu_view_registry.getPtr(wgpu_view_id) orelse {
        wgpu_view_registry_mutex.unlock(coreIo());
        setLastError("WGPUView {d} disappeared during creation", .{wgpu_view_id});
        return 0;
    };
    state.ptr = wgpu_view_ptr;
    wgpu_view_registry_mutex.unlock(coreIo());

    return wgpu_view_id;
}

export fn getWGPUViewPointer(wgpu_view_id: u32) WgpuViewPtr {
    clearLastError();
    return lookupWgpuViewPtr(wgpu_view_id);
}

export fn setWGPUViewFrame(
    wgpu_view_id: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
) void {
    clearLastError();
    const SetWGPUViewFrameFn = *const fn (WgpuViewPtr, f64, f64, f64, f64) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const set_wgpu_view_frame = lookupNativeSymbol(SetWGPUViewFrameFn, "wgpuViewSetFrame") orelse return;
    set_wgpu_view_frame(wgpu_view, x, y, width, height);
}

export fn resizeWGPUView(
    wgpu_view_id: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    masks_json: [*:0]const u8,
) void {
    clearLastError();
    const ResizeWGPUViewFn = *const fn (WgpuViewPtr, f64, f64, f64, f64, [*:0]const u8) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const resize_wgpu_view = lookupNativeSymbol(ResizeWGPUViewFn, "resizeWebview") orelse return;
    resize_wgpu_view(wgpu_view, x, y, width, height, masks_json);
}

export fn setWGPUViewTransparent(wgpu_view_id: u32, transparent: bool) void {
    clearLastError();
    const SetWGPUViewTransparentFn = *const fn (WgpuViewPtr, bool) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const set_wgpu_view_transparent = lookupNativeSymbol(
        SetWGPUViewTransparentFn,
        "wgpuViewSetTransparent",
    ) orelse return;
    set_wgpu_view_transparent(wgpu_view, transparent);
}

export fn setWGPUViewPassthrough(wgpu_view_id: u32, passthrough: bool) void {
    clearLastError();
    const SetWGPUViewPassthroughFn = *const fn (WgpuViewPtr, bool) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const set_wgpu_view_passthrough = lookupNativeSymbol(
        SetWGPUViewPassthroughFn,
        "wgpuViewSetPassthrough",
    ) orelse return;
    set_wgpu_view_passthrough(wgpu_view, passthrough);
}

export fn setWGPUViewHidden(wgpu_view_id: u32, hidden: bool) void {
    clearLastError();
    const SetWGPUViewHiddenFn = *const fn (WgpuViewPtr, bool) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const set_wgpu_view_hidden = lookupNativeSymbol(SetWGPUViewHiddenFn, "wgpuViewSetHidden") orelse return;
    set_wgpu_view_hidden(wgpu_view, hidden);
}

export fn removeWGPUView(wgpu_view_id: u32) void {
    clearLastError();
    const RemoveWGPUViewFn = *const fn (WgpuViewPtr) callconv(.c) void;

    wgpu_view_registry_mutex.lockUncancelable(coreIo());
    const removed = wgpu_view_registry.fetchRemove(wgpu_view_id);
    wgpu_view_registry_mutex.unlock(coreIo());

    if (removed) |entry| {
        if (entry.value.drag) |drag| drag.destroy();
    }
    const wgpu_view = if (removed) |entry| entry.value.ptr else null;
    if (wgpu_view == null) {
        return;
    }

    const remove_wgpu_view = lookupNativeSymbol(RemoveWGPUViewFn, "wgpuViewRemove") orelse return;
    remove_wgpu_view(wgpu_view);
}

const file_drag = @import("file_drag.zig");
var file_drags_closed = false;
// Tokens encode their view id for O(1) completion routing. Never recycle a
// generation, including on rejected starts or when a view id is reused.
var file_drag_generation: u32 = 0x44000000;

fn nextDragToken(id: u32) ?u64 {
    if (file_drag_generation == 0x50000000) return null;
    defer file_drag_generation += 1;
    return (@as(u64, file_drag_generation) << 32) | id;
}

fn dragState(id: u32) ?*file_drag.View {
    const state = wgpu_view_registry.getPtr(id) orelse return null;
    return state.drag;
}

fn shutdownFileDrags() void {
    const io = coreIo();
    wgpu_view_registry_mutex.lockUncancelable(io);
    defer wgpu_view_registry_mutex.unlock(io);
    file_drags_closed = true;
    var views = wgpu_view_registry.valueIterator();
    while (views.next()) |view| {
        if (view.drag) |drag| drag.destroy();
        view.drag = null;
    }
}

export fn electrobunSetFileDrop(id: u32, actions: u32, wake: ?file_drag.DropWake) api.Status {
    return setFileDrop(id, actions, wake, lookupOptionalNativeSymbol);
}

fn setFileDrop(id: u32, actions: u32, wake: ?file_drag.DropWake, comptime lookup: anytype) api.Status {
    if (actions > 3 or (actions == 0 and wake != null)) return .invalid_argument;
    const install = lookup(file_drag.Install, "electrobunNativeSetFileDrop") orelse return .unavailable;
    const io = coreIo();
    const ptr, const generation, const replacement = blk: {
        wgpu_view_registry_mutex.lockUncancelable(io);
        defer wgpu_view_registry_mutex.unlock(io);
        if (file_drags_closed) return .closed;
        const view = wgpu_view_registry.getPtr(id) orelse return .invalid_handle;
        const ptr = view.ptr orelse return .invalid_handle;
        if (view.drag == null and actions == 0) return .ok;
        const drag = view.ensureDrag() catch return .failed;
        if (drag.installing != 0) return .would_block;
        if (actions == 0 and drag.target == null) return .ok;
        const generation = nextDragToken(id) orelse return .failed;
        const target = if (actions == 0) null else allocator.create(file_drag.Drop) catch return .failed;
        if (target) |drop| drop.* = .{ .generation = generation, .actions = actions, .wake = wake };
        drag.installing = generation;
        break :blk .{ ptr, generation, target };
    };
    const result = windowStatus(install(ptr, id, if (replacement == null) 0 else generation, if (replacement == null) null else deliverFileDrop));
    var discard = replacement;
    defer if (discard) |target| target.destroy();
    wgpu_view_registry_mutex.lockUncancelable(io);
    defer wgpu_view_registry_mutex.unlock(io);
    const drag = dragState(id) orelse return .invalid_handle;
    if (drag.installing != generation) return .invalid_handle;
    drag.installing = 0;
    if (result == .ok) {
        discard = drag.target;
        drag.target = replacement;
    }
    return result;
}

fn deliverFileDrop(id: u32, generation: u64, x: f64, y: f64, offered: u32, path: ?[*:0]const u8) callconv(.c) u32 {
    const io = coreIo();
    const action, const notify = blk: {
        wgpu_view_registry_mutex.lockUncancelable(io);
        defer wgpu_view_registry_mutex.unlock(io);
        const drag = dragState(id) orelse return 0;
        const target = drag.target orelse return 0;
        if (drag.installing != 0 or target.generation != generation) return 0;
        const accepted = target.accept(x, y, offered, path);
        if (accepted == 0 or path == null or target.count > 1) return accepted;
        break :blk .{ accepted, target.wake };
    };
    if (notify) |dispatch| dispatch(id);
    return action;
}

export fn electrobunReadFileDrop(id: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32, out_x: ?*f64, out_y: ?*f64, out_action: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    const action = out_action orelse return .invalid_argument;
    action.* = 0;
    const x = out_x orelse return .invalid_argument;
    const y = out_y orelse return .invalid_argument;
    if (dst == null and capacity != 0) return .invalid_argument;
    const io = coreIo();
    wgpu_view_registry_mutex.lockUncancelable(io);
    defer wgpu_view_registry_mutex.unlock(io);
    const drag = dragState(id) orelse return .invalid_handle;
    const target = drag.target orelse return .invalid_handle;
    return target.read(dst, capacity, length, x, y, action);
}

export fn electrobunDragFiles(id: u32, paths: ?file_drag.PathList, count: u32, actions: u32, wake: ?operation_wake.Token, out: ?*u64) api.Status {
    return startDragFiles(id, paths, count, actions, if (wake) |call| .{ .token = call } else null, out, lookupOptionalNativeSymbol);
}

export fn electrobunDragFilesWithWake(id: u32, paths: ?file_drag.PathList, count: u32, actions: u32, wake: ?operation_wake.Plain, out: ?*u64) api.Status {
    return startDragFiles(id, paths, count, actions, if (wake) |call| .{ .plain = call } else null, out, lookupOptionalNativeSymbol);
}

fn startDragFiles(id: u32, paths: ?file_drag.PathList, count: u32, actions: u32, wake: ?file_drag.DragWake, out: ?*u64, comptime lookup: anytype) api.Status {
    const handle = out orelse return .invalid_argument;
    handle.* = 0;
    const files = paths orelse return .invalid_argument;
    if (actions == 0 or actions > 3 or !file_drag.valid(files, count)) return .invalid_argument;
    const start = lookup(file_drag.Start, "electrobunNativeDragFiles") orelse return .unavailable;
    const io = coreIo();
    const ptr, const token = blk: {
        wgpu_view_registry_mutex.lockUncancelable(io);
        defer wgpu_view_registry_mutex.unlock(io);
        if (file_drags_closed) return .closed;
        const view = wgpu_view_registry.getPtr(id) orelse return .invalid_handle;
        const ptr = view.ptr orelse return .invalid_handle;
        const drag = view.ensureDrag() catch return .failed;
        if (drag.source != null) return .would_block;
        const token = nextDragToken(id) orelse return .failed;
        drag.source = .{ .token = token, .actions = actions, .wake = wake };
        break :blk .{ ptr, token };
    };
    const result = windowStatus(start(ptr, id, files, count, actions, token, dragFilesDone));
    const notify = blk: {
        wgpu_view_registry_mutex.lockUncancelable(io);
        defer wgpu_view_registry_mutex.unlock(io);
        const drag = dragState(id) orelse return .invalid_handle;
        const source = drag.find(token) orelse return .invalid_handle;
        if (result != .ok) {
            drag.source = null;
            return result;
        }
        handle.* = token;
        source.published = true;
        break :blk if (source.status != .would_block) wake else null;
    };
    if (notify) |dispatch| dispatch.dispatch(token);
    return .ok;
}

fn dragFilesDone(token: u64, status: u32, action: u32) callconv(.c) void {
    const io = coreIo();
    const notify = blk: {
        wgpu_view_registry_mutex.lockUncancelable(io);
        defer wgpu_view_registry_mutex.unlock(io);
        const drag = dragState(@truncate(token)) orelse return;
        const source = drag.find(token) orelse return;
        break :blk source.finish(status, action);
    };
    if (notify) |dispatch| dispatch.dispatch(token);
}

export fn electrobunReadDragFiles(id: u32, token: u64, out_action: ?*u32) api.Status {
    const action = out_action orelse return .invalid_argument;
    action.* = 0;
    const io = coreIo();
    wgpu_view_registry_mutex.lockUncancelable(io);
    defer wgpu_view_registry_mutex.unlock(io);
    const drag = dragState(id) orelse return .invalid_handle;
    const source = drag.find(token) orelse return .invalid_handle;
    if (!source.published) return .invalid_handle;
    action.* = source.action;
    return source.status;
}

export fn electrobunReleaseDragFiles(id: u32, token: u64) api.Status {
    const io = coreIo();
    wgpu_view_registry_mutex.lockUncancelable(io);
    defer wgpu_view_registry_mutex.unlock(io);
    const drag = dragState(id) orelse return .invalid_handle;
    const source = drag.find(token) orelse return .invalid_handle;
    if (!source.published) return .invalid_handle;
    drag.source = null;
    return .ok;
}

test "file drag routes only live views, copies payloads, and preserves failed registrations" {
    const Mock = struct {
        const path = if (builtin.os.tag == .windows) "C:\\résumé.txt" else "/résumé.txt";
        const files = [_]?[*:0]const u8{path};
        var generation: u64 = 0;
        var drop_wakes: usize = 0;
        var drag_wakes: usize = 0;
        var result: u32 = 0;
        var complete_inline = false;
        var token: u64 = 0;
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "electrobunNativeSetFileDrop")) return install;
            if (comptime std.mem.eql(u8, name, "electrobunNativeDragFiles")) return start;
            return null;
        }
        fn install(ptr: WgpuViewPtr, id: u32, next: u64, callback: ?file_drag.Deliver) callconv(.c) u32 {
            std.debug.assert(ptr == lookupWgpuViewPtr(id));
            std.debug.assert((next == 0) == (callback == null));
            if (result == 0) generation = next;
            return result;
        }
        fn start(ptr: WgpuViewPtr, id: u32, _: file_drag.PathList, _: u32, _: u32, handle: u64, done: file_drag.Done) callconv(.c) u32 {
            std.debug.assert(ptr == lookupWgpuViewPtr(id));
            if (complete_inline) done(handle, 0, 1);
            return result;
        }
        fn dropWake(id: u32) callconv(.c) void {
            std.debug.assert(lookupWgpuViewPtr(id) != null);
            drop_wakes += 1;
        }
        fn dragWake(handle: u64) callconv(.c) void {
            var action: u32 = 0;
            std.debug.assert(token == handle);
            std.debug.assert(electrobunReadDragFiles(1, handle, &action) != .would_block);
            drag_wakes += 1;
        }
        fn begin() api.Status {
            return startDragFiles(1, &files, 1, 1, .{ .token = dragWake }, &token, lookup);
        }
    };
    const t = std.testing;
    const previous = wgpu_view_registry;
    wgpu_view_registry = .init(t.allocator);
    defer {
        shutdownFileDrags();
        file_drags_closed = false;
        wgpu_view_registry.deinit();
        wgpu_view_registry = previous;
    }
    var byte: u8 = 0;
    try wgpu_view_registry.put(1, .{ .ptr = &byte, .window_id = 2 });
    try t.expectEqual(.invalid_handle, setFileDrop(2, 1, null, Mock.lookup));
    try t.expectEqual(.invalid_argument, setFileDrop(1, 4, null, Mock.lookup));
    try t.expectEqual(.ok, setFileDrop(1, 3, Mock.dropWake, Mock.lookup));
    const first = Mock.generation;
    try t.expectEqual(1, deliverFileDrop(1, first, 1, 2, 3, null));
    try t.expectEqual(0, deliverFileDrop(1, first, 1, 2, 4, null));
    try t.expectEqual(0, deliverFileDrop(1, first, std.math.nan(f64), 2, 1, null));
    try t.expectEqual(0, deliverFileDrop(1, first, 1, 2, 1, "relative"));
    try t.expectEqual(0, Mock.drop_wakes);
    var file = Mock.path.*;
    try t.expectEqual(2, deliverFileDrop(1, first, 1.5, 2.75, 2, &file));
    @memset(&file, 'x');
    for (1..64) |_| try t.expectEqual(1, deliverFileDrop(1, first, 1, 2, 1, Mock.path));
    try t.expectEqual(0, deliverFileDrop(1, first, 1, 2, 1, Mock.path));
    try t.expectEqual(1, Mock.drop_wakes);
    var x: f64 = 0;
    var y: f64 = 0;
    var length: u32 = 0;
    var action: u32 = 0;
    var buf: [Mock.path.len]u8 = undefined;
    try t.expectEqual(.buffer_too_small, electrobunReadFileDrop(1, null, 0, &length, &x, &y, &action));
    try t.expectEqual(buf.len, length);
    try t.expectEqual(.ok, electrobunReadFileDrop(1, &buf, buf.len, &length, &x, &y, &action));
    try t.expectEqualStrings(Mock.path, &buf);
    try t.expect(x == 1.5 and y == 2.75 and action == 2);
    Mock.result = 4;
    try t.expectEqual(.failed, setFileDrop(1, 1, null, Mock.lookup));
    try t.expectEqual(2, deliverFileDrop(1, first, 1, 2, 2, Mock.path));
    Mock.result = 0;
    try t.expectEqual(.ok, setFileDrop(1, 1, null, Mock.lookup));
    try t.expectEqual(.would_block, electrobunReadFileDrop(1, null, 0, &length, &x, &y, &action));
    try t.expectEqual(0, deliverFileDrop(1, first, 1, 2, 1, Mock.path));
    try t.expectEqual(.ok, setFileDrop(1, 0, null, Mock.lookup));
    try t.expectEqual(.invalid_handle, electrobunReadFileDrop(1, null, 0, &length, &x, &y, &action));

    try t.expectEqual(.invalid_argument, startDragFiles(1, &Mock.files, 65, 1, null, &Mock.token, Mock.lookup));
    try t.expectEqual(.invalid_argument, startDragFiles(1, &.{null}, 1, 1, null, &Mock.token, Mock.lookup));
    const Plain = struct {
        var count: u32 = 0;
        fn ready() callconv(.c) void {
            count += 1;
        }
    };
    Mock.complete_inline = true;
    try t.expectEqual(.ok, startDragFiles(1, &Mock.files, 1, 1, .{ .plain = Plain.ready }, &Mock.token, Mock.lookup));
    try t.expectEqual(1, Plain.count);
    try t.expectEqual(.ok, electrobunReleaseDragFiles(1, Mock.token));
    Mock.complete_inline = false;
    Mock.result = 2;
    try t.expectEqual(.denied, Mock.begin());
    try t.expectEqual(0, Mock.token);
    Mock.result = 0;
    Mock.complete_inline = true;
    try t.expectEqual(.ok, Mock.begin());
    try t.expectEqual(1, Mock.drag_wakes);
    try t.expectEqual(.ok, electrobunReadDragFiles(1, Mock.token, &action));
    try t.expectEqual(1, action);
    try t.expectEqual(.invalid_handle, electrobunReleaseDragFiles(2, Mock.token));
    try t.expectEqual(.ok, electrobunReleaseDragFiles(1, Mock.token));
    Mock.complete_inline = false;
    try t.expectEqual(.ok, Mock.begin());
    const stale = Mock.token;
    try t.expectEqual(.would_block, electrobunReadDragFiles(1, stale, &action));
    try t.expectEqual(.ok, electrobunReleaseDragFiles(1, stale));
    try t.expectEqual(.ok, Mock.begin());
    dragFilesDone(stale, 0, 1);
    dragFilesDone(Mock.token, 3, 0);
    dragFilesDone(Mock.token, 0, 1);
    try t.expectEqual(.cancelled, electrobunReadDragFiles(1, Mock.token, &action));
    try t.expectEqual(0, action);
    try t.expectEqual(2, Mock.drag_wakes);
    try t.expectEqual(.ok, electrobunReleaseDragFiles(1, Mock.token));
    try t.expectEqual(.ok, Mock.begin());
    dragFilesDone(Mock.token, 0, 2);
    try t.expectEqual(.failed, electrobunReadDragFiles(1, Mock.token, &action));
    try t.expectEqual(.ok, electrobunReleaseDragFiles(1, Mock.token));
    try t.expectEqual(.ok, Mock.begin());
    try t.expectEqual(.ok, setFileDrop(1, 1, Mock.dropWake, Mock.lookup));
    wgpu_view_registry.getPtr(1).?.ptr = null; // avoid native library in the test
    removeWGPUView(1);
    dragFilesDone(Mock.token, 0, 1);
    try t.expectEqual(3, Mock.drag_wakes);
    try t.expectEqual(0, deliverFileDrop(1, Mock.generation, 1, 2, 1, Mock.path));
    try t.expectEqual(.invalid_handle, electrobunReadDragFiles(1, Mock.token, &action));
}

export fn getWGPUViewNativeHandle(wgpu_view_id: u32) WgpuViewPtr {
    clearLastError();
    const GetWGPUViewNativeHandleFn = *const fn (WgpuViewPtr) callconv(.c) WgpuViewPtr;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return null;
    const get_wgpu_view_native_handle = lookupNativeSymbol(
        GetWGPUViewNativeHandleFn,
        "wgpuViewGetNativeHandle",
    ) orelse return null;
    return get_wgpu_view_native_handle(wgpu_view);
}

export fn runWGPUViewTest(wgpu_view_id: u32) void {
    clearLastError();
    const RunWGPUViewTestFn = *const fn (WgpuViewPtr) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const run_wgpu_view_test = lookupNativeSymbol(RunWGPUViewTestFn, "wgpuRunGPUTest") orelse return;
    run_wgpu_view_test(wgpu_view);
}

export fn toggleWGPUViewTestShader(wgpu_view_id: u32) void {
    clearLastError();
    const ToggleWGPUViewTestShaderFn = *const fn (WgpuViewPtr) callconv(.c) void;
    const wgpu_view = requireWgpuViewPtr(wgpu_view_id) orelse return;
    const toggle_wgpu_view_test_shader = lookupNativeSymbol(
        ToggleWGPUViewTestShaderFn,
        "wgpuToggleGPUTestShader",
    ) orelse return;
    toggle_wgpu_view_test_shader(wgpu_view);
}

export fn createTray(
    title: [*:0]const u8,
    image: [*:0]const u8,
    is_template: bool,
    width: u32,
    height: u32,
    tray_item_handler: ?StatusItemHandler,
) u32 {
    clearLastError();

    const owned_title = dupeZ(title) catch |err| {
        setLastError("Failed to allocate tray title: {s}", .{@errorName(err)});
        return 0;
    };

    const owned_image = dupeZ(image) catch |err| {
        allocator.free(owned_title);
        setLastError("Failed to allocate tray image: {s}", .{@errorName(err)});
        return 0;
    };

    const tray_id = next_tray_id;
    next_tray_id += 1;

    tray_registry.put(tray_id, .{
        .title = owned_title,
        .image = owned_image,
        .menu_config = null,
        .is_template = is_template,
        .width = width,
        .height = height,
        .handler = tray_item_handler,
        .ptr = null,
        .visible = false,
    }) catch |err| {
        allocator.free(owned_title);
        allocator.free(owned_image);
        setLastError("Failed to store tray state: {s}", .{@errorName(err)});
        return 0;
    };

    const state = tray_registry.getPtr(tray_id).?;
    if (!createNativeTrayForState(tray_id, state)) {
        var removed = tray_registry.fetchRemove(tray_id).?;
        freeTrayState(&removed.value);
        return 0;
    }

    return tray_id;
}

export fn showTray(tray_id: u32) bool {
    clearLastError();

    const state = tray_registry.getPtr(tray_id) orelse {
        setLastError("Tray {d} not found", .{tray_id});
        return false;
    };

    if (state.visible and state.ptr != null) {
        return true;
    }

    return createNativeTrayForState(tray_id, state);
}

export fn hideTray(tray_id: u32) void {
    clearLastError();

    const state = tray_registry.getPtr(tray_id) orelse return;
    hideNativeTray(state);
}

export fn setTrayTitle(tray_id: u32, title: [*:0]const u8) void {
    clearLastError();

    const SetNativeTrayTitleFn = *const fn (TrayPtr, [*:0]const u8) callconv(.c) void;
    const state = tray_registry.getPtr(tray_id) orelse {
        setLastError("Tray {d} not found", .{tray_id});
        return;
    };
    if (!replaceOwnedZ(&state.title, title)) {
        return;
    }

    if (state.ptr) |tray_ptr| {
        const set_native_tray_title = lookupNativeSymbol(SetNativeTrayTitleFn, "setTrayTitle") orelse return;
        set_native_tray_title(tray_ptr, state.title.ptr);
    }
}

export fn setTrayImage(tray_id: u32, image: [*:0]const u8) void {
    clearLastError();

    const SetNativeTrayImageFn = *const fn (TrayPtr, [*:0]const u8) callconv(.c) void;
    const state = tray_registry.getPtr(tray_id) orelse {
        setLastError("Tray {d} not found", .{tray_id});
        return;
    };
    if (!replaceOwnedZ(&state.image, image)) {
        return;
    }
    if (state.native_image) |previous| {
        state.native_image = null;
        images.drop(previous);
    }

    if (state.ptr) |tray_ptr| {
        const set_native_tray_image = lookupNativeSymbol(SetNativeTrayImageFn, "setTrayImage") orelse return;
        set_native_tray_image(tray_ptr, state.image.ptr);
    }
}

// Native menu builders interpret these fields as typed values, including
// in submenus. Validate before replacing the live menu or its cached JSON.
fn validTrayItems(value: std.json.Value, depth: u8) bool {
    if (depth > 32 or value != .array) return false;
    for (value.array.items) |item| {
        if (item != .object) return false;
        const fields = item.object;
        if (fields.get("submenu")) |sub| if (!validTrayItems(sub, depth + 1)) return false;
        for ([_][]const u8{ "type", "label", "action", "accelerator", "role", "tooltip" }) |key| {
            if (fields.get(key)) |v| if (v != .string) return false;
        }
        for ([_][]const u8{ "enabled", "checked", "hidden" }) |key| {
            if (fields.get(key)) |v| if (v != .bool) return false;
        }
        if (fields.get("modifierMask")) |v| if (v != .integer or v.integer < 0) return false;
    }
    return true;
}

export fn setTrayMenu(tray_id: u32, menu_config: [*:0]const u8) void {
    clearLastError();

    const SetNativeTrayMenuFn = *const fn (TrayPtr, [*:0]const u8) callconv(.c) void;
    const state = tray_registry.getPtr(tray_id) orelse {
        setLastError("Tray {d} not found", .{tray_id});
        return;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, std.mem.span(menu_config), .{}) catch {
        setLastError("Invalid tray menu JSON", .{});
        return;
    };
    defer parsed.deinit();
    if (!validTrayItems(parsed.value, 0)) {
        setLastError("Invalid tray menu items", .{});
        return;
    }
    if (!replaceOptionalOwnedZ(&state.menu_config, menu_config)) {
        return;
    }
    state.options.live_menu = false;

    if (state.ptr) |tray_ptr| {
        const set_native_tray_menu = lookupNativeSymbol(SetNativeTrayMenuFn, "setTrayMenu") orelse return;
        set_native_tray_menu(tray_ptr, state.menu_config.?.ptr);
    }
}

export fn electrobunSetTrayTooltip(id: u32, text: ?[*:0]const u8) api.Status {
    const bytes = std.mem.span(text orelse return .invalid_argument);
    if (bytes.len > 4096 or !std.unicode.utf8ValidateSlice(bytes)) return .invalid_argument;
    if (builtin.os.tag == .windows and (std.unicode.calcUtf16LeLen(bytes) catch return .invalid_argument) > 127) return .invalid_argument;
    const state = tray_registry.getPtr(id) orelse return .invalid_handle;
    const set = lookupOptionalNativeSymbol(tray_ops.TextSetter, "electrobunSetTrayTooltip") orelse return .unavailable;
    return tray_ops.replace(allocator, &state.options.tooltip, state.ptr, set, bytes);
}

export fn electrobunSetTrayClickHandler(id: u32, handler: ?StatusItemHandler) api.Status {
    const state = tray_registry.getPtr(id) orelse return .invalid_handle;
    const set = lookupOptionalNativeSymbol(tray_ops.ClickSetter, "electrobunSetTrayClickHandler") orelse return .unavailable;
    if (state.ptr) |ptr| {
        const result = tray_ops.status(set(ptr, handler));
        if (result != .ok) return result;
    }
    state.options.click = handler;
    return .ok;
}

export fn electrobunSetTrayMenuTrigger(id: u32, trigger: u32) api.Status {
    if (trigger > 4) return .invalid_argument;
    const state = tray_registry.getPtr(id) orelse return .invalid_handle;
    const set = lookupOptionalNativeSymbol(tray_ops.TriggerSetter, "electrobunSetTrayMenuTrigger") orelse return .unavailable;
    if (state.ptr) |ptr| {
        const result = tray_ops.status(set(ptr, trigger));
        if (result != .ok) return result;
    }
    state.options.trigger = trigger;
    return .ok;
}

export fn electrobunUpdateTrayMenu(id: u32, json: ?[*:0]const u8) api.Status {
    const state = tray_registry.getPtr(id) orelse return .invalid_handle;
    const bytes = std.mem.span(json orelse return .invalid_argument);
    if (bytes.len > 1 << 20) return .invalid_argument;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err|
        return if (err == error.OutOfMemory) .failed else .invalid_argument;
    defer parsed.deinit();
    if (!validTrayItems(parsed.value, 0)) return .invalid_argument;
    const set = lookupOptionalNativeSymbol(tray_ops.TextSetter, "electrobunUpdateTrayMenu") orelse return .unavailable;
    const result = tray_ops.replace(allocator, &state.menu_config, state.ptr, set, bytes);
    if (result == .ok) state.options.live_menu = true;
    return result;
}

export fn electrobunPopupTrayMenu(id: u32, position: u32, x: f64, y: f64) api.Status {
    if (position > 2) return .invalid_argument;
    if (position == 2 and (!std.math.isFinite(x) or !std.math.isFinite(y) or
        @abs(x) > std.math.maxInt(i32) or @abs(y) > std.math.maxInt(i32))) return .invalid_argument;
    const state = tray_registry.get(id) orelse return .invalid_handle;
    if (state.menu_config == null or state.ptr == null) return .unavailable;
    const popup = lookupOptionalNativeSymbol(tray_ops.Popup, "electrobunPopupTrayMenu") orelse return .unavailable;
    // Menu actions can remove or replace this tray before the call returns.
    return tray_ops.status(popup(state.ptr, position, if (position == 2) x else 0, if (position == 2) y else 0));
}

export fn electrobunGetTrayBounds(id: u32, out: ?*display_geometry.Rect) api.Status {
    const rect = out orelse return .invalid_argument;
    const state = tray_registry.get(id) orelse return .invalid_handle;
    const ptr = state.ptr orelse return .unavailable;
    const get = lookupOptionalNativeSymbol(tray_ops.Bounds, "electrobunGetTrayBounds") orelse return .unavailable;
    return tray_ops.readBounds(get, ptr, rect);
}

export fn electrobunGetTrayPopupBounds(id: u32, width: f64, height: f64, gap: f64, out: ?*display_geometry.Rect) api.Status {
    const rect = out orelse return .invalid_argument;
    if (!(width > 0 and height > 0 and gap >= 0) or
        !std.math.isFinite(width) or !std.math.isFinite(height) or !std.math.isFinite(gap)) return .invalid_argument;
    var icon: display_geometry.Rect = undefined;
    const result = electrobunGetTrayBounds(id, &icon);
    if (result != .ok) return result;
    const release = lookupOptionalNativeSymbol(DisplayRelease, "freeDisplayJSON") orelse return .unavailable;
    const get = lookupOptionalNativeSymbol(DisplayGetter, "getAllDisplays") orelse return .unavailable;
    const json = get() orelse return .failed;
    defer release(json);
    return tray_ops.anchor(allocator, std.mem.span(json), icon, width, height, gap, rect);
}

export fn removeTray(tray_id: u32) void {
    clearLastError();

    var removed = tray_registry.fetchRemove(tray_id) orelse return;
    hideNativeTray(&removed.value);
    freeTrayState(&removed.value);
}

export fn getTrayBounds(tray_id: u32) [*:0]const u8 {
    clearLastError();

    const GetNativeTrayBoundsFn = *const fn (TrayPtr) callconv(.c) ?[*:0]const u8;
    const state = tray_registry.getPtr(tray_id) orelse return empty_rect_json;
    const tray_ptr = state.ptr orelse return empty_rect_json;

    const get_native_tray_bounds = lookupNativeSymbol(GetNativeTrayBoundsFn, "getTrayBounds") orelse {
        return empty_rect_json;
    };
    return get_native_tray_bounds(tray_ptr) orelse empty_rect_json;
}

export fn setApplicationMenu(menu_config: [*:0]const u8, application_menu_handler: ?StatusItemHandler) void {
    const SetApplicationMenuFn = *const fn ([*:0]const u8, ?StatusItemHandler) callconv(.c) void;
    const set_application_menu = lookupNativeSymbol(
        SetApplicationMenuFn,
        "setApplicationMenu",
    ) orelse return;
    if (!configureRuntimeMenuCallbacks()) return;
    set_application_menu(menu_config, application_menu_handler);
}

export fn showContextMenu(menu_config: [*:0]const u8, context_menu_handler: ?StatusItemHandler) void {
    const ShowContextMenuFn = *const fn ([*:0]const u8, ?StatusItemHandler) callconv(.c) void;
    const show_context_menu = lookupNativeSymbol(
        ShowContextMenuFn,
        "showContextMenu",
    ) orelse return;
    if (!configureRuntimeMenuCallbacks()) return;
    show_context_menu(menu_config, context_menu_handler);
}

export fn moveToTrash(path: [*:0]const u8) bool {
    const MoveToTrashFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const move_to_trash = lookupNativeSymbol(MoveToTrashFn, "moveToTrash") orelse return false;
    return move_to_trash(path);
}

export fn showItemInFolder(path: [*:0]const u8) void {
    const ShowItemInFolderFn = *const fn ([*:0]const u8) callconv(.c) void;
    const show_item_in_folder = lookupNativeSymbol(ShowItemInFolderFn, "showItemInFolder") orelse return;
    show_item_in_folder(path);
}

export fn openExternal(url: [*:0]const u8) bool {
    const OpenExternalFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const open_external = lookupNativeSymbol(OpenExternalFn, "openExternal") orelse return false;
    return open_external(url);
}

export fn openPath(path: [*:0]const u8) bool {
    const OpenPathFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const open_path = lookupNativeSymbol(OpenPathFn, "openPath") orelse return false;
    return open_path(path);
}

export fn showNotification(
    title: [*:0]const u8,
    body: [*:0]const u8,
    subtitle: [*:0]const u8,
    silent: bool,
) void {
    clearLastError();
    const ShowNotificationFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, bool) callconv(.c) void;
    const show_notification = lookupNativeSymbol(ShowNotificationFn, "showNotification") orelse return;
    show_notification(title, body, subtitle, silent);
}

// Notification payloads follow the same owned-string contract as asynchronous
// webview callbacks. Native delegates may return before a runtime executes JS.
fn nativeNotificationTrampoline(json: [*:0]const u8) callconv(.c) void {
    notification_handler_mutex.lockUncancelable(coreIo());
    const handler = notification_handler;
    notification_handler_mutex.unlock(coreIo());
    if (handler) |callback| dispatchRuntimePostMessage(callback, 0, std.mem.span(json));
}

// Probe the actual wrapper without registering a handler or prompting the user.
// Core forwards these optional symbols even when a legacy wrapper lacks them.
export fn notificationCapabilities() i32 {
    clearLastError();
    const NativeHandler = *const fn ([*:0]const u8) callconv(.c) void;
    const SetHandlerFn = *const fn (?NativeHandler) callconv(.c) void;
    const ShowFn = *const fn ([*:0]const u8) callconv(.c) bool;
    if (lookupOptionalNativeSymbol(SetHandlerFn, "setNotificationHandler") == null or
        lookupOptionalNativeSymbol(ShowFn, "showNotificationWithOptions") == null) return 0;
    return 3;
}

export fn setNotificationHandler(handler: ?WebviewPostMessageHandler) bool {
    clearLastError();
    const NativeHandler = *const fn ([*:0]const u8) callconv(.c) void;
    const SetHandlerFn = *const fn (?NativeHandler) callconv(.c) void;
    const set_handler = lookupOptionalNativeSymbol(SetHandlerFn, "setNotificationHandler") orelse return false;
    notification_handler_mutex.lockUncancelable(coreIo());
    notification_handler = handler;
    notification_handler_mutex.unlock(coreIo());
    set_handler(if (handler != null) nativeNotificationTrampoline else null);
    return true;
}

export fn showNotificationWithOptions(json: [*:0]const u8) bool {
    clearLastError();
    const ShowFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const show = lookupOptionalNativeSymbol(ShowFn, "showNotificationWithOptions") orelse return false;
    return show(json);
}

const MenuCallbackDispatcher = *const fn (?StatusItemHandler, u32, [*:0]const u8) callconv(.c) void;

fn runtimeMenuCallbackDispatcher(handler: ?StatusItemHandler, id: u32, action: [*:0]const u8) callconv(.c) void {
    if (handler) |callback| dispatchRuntimePostMessage(callback, id, std.mem.span(action));
}

fn configureRuntimeMenuCallbacks() bool {
    const SetDispatcherFn = *const fn (?MenuCallbackDispatcher) callconv(.c) void;
    const set_dispatcher = lookupOptionalNativeSymbol(SetDispatcherFn, "setMenuCallbackDispatcher") orelse {
        // Older wrappers can still serve synchronous native SDKs. Refuse to
        // enqueue borrowed strings for asynchronous runtimes without the hook.
        if (runtime_callbacks_async) setLastError("Native wrapper does not support owned menu callbacks", .{});
        return !runtime_callbacks_async;
    };
    set_dispatcher(runtimeMenuCallbackDispatcher);
    return true;
}

/// Dock integration is optional on non-macOS wrappers. The Core ABI remains
/// portable so SDKs can load normally and return unsupported without errors.
export fn setDockMenu(menu_config: [*:0]const u8, handler: ?StatusItemHandler) bool {
    if (builtin.os.tag != .macos) return false;
    const SetDockMenuFn = *const fn ([*:0]const u8, ?StatusItemHandler) callconv(.c) bool;
    const set_dock_menu = lookupOptionalNativeSymbol(SetDockMenuFn, "setDockMenu") orelse return false;
    if (!configureRuntimeMenuCallbacks()) return false;
    return set_dock_menu(menu_config, handler);
}

export fn setDockBadge(label: [*:0]const u8) bool {
    if (builtin.os.tag != .macos) return false;
    const SetDockBadgeFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const set_dock_badge = lookupOptionalNativeSymbol(SetDockBadgeFn, "setDockBadge") orelse return false;
    return set_dock_badge(label);
}

export fn setDockProgress(progress: f64) bool {
    if (builtin.os.tag != .macos) return false;
    const SetDockProgressFn = *const fn (f64) callconv(.c) bool;
    const set_dock_progress = lookupOptionalNativeSymbol(SetDockProgressFn, "setDockProgress") orelse return false;
    return set_dock_progress(progress);
}

export fn setDockIconVisible(visible: bool) void {
    const SetDockIconVisibleFn = *const fn (bool) callconv(.c) void;
    const set_dock_icon_visible = lookupNativeSymbol(SetDockIconVisibleFn, "setDockIconVisible") orelse return;
    set_dock_icon_visible(visible);
}

export fn isDockIconVisible() bool {
    const IsDockIconVisibleFn = *const fn () callconv(.c) bool;
    const is_dock_icon_visible = lookupNativeSymbol(IsDockIconVisibleFn, "isDockIconVisible") orelse return false;
    return is_dock_icon_visible();
}

const view_output = @import("webview_output.zig");
var webview_outputs: view_output.Registry = .{};

fn detachUnusedWebviewEvents() void {
    if (webview_outputs.count == 0 and policy_count == 0 and webview_resources.scopes.count() == 0 and webview_wake == null) {
        if (webview_event_setter) |detach| detach(null);
        webview_event_setter = null;
    }
}

export fn electrobunWebviewOutputCapabilities(id: u32, out: ?*u32) api.Status {
    const flags = out orelse return .invalid_argument;
    flags.* = 0;
    if (lookupWebviewState(id) == null) return .invalid_handle;
    const backend = view_output.Backend.load(lookupOptionalNativeSymbol) orelse return .unavailable;
    return outputCapabilities(backend, id, flags);
}

fn outputCapabilities(backend: view_output.Backend, id: u32, flags: *u32) api.Status {
    var supported: u32 = 0;
    const status = windowStatus(backend.query(id, &supported));
    if (status != .ok) return status;
    flags.* = supported & 63;
    return .ok;
}

export fn electrobunStartWebviewOutput(id: u32, kind: u32, path: ?[*:0]const u8, settings: ?[*:0]const u8, wake: ?operation_wake.Token, out: ?*u64) api.Status {
    return startWebviewOutput(id, null, kind, path orelse "", settings orelse "", if (wake) |cb| .{ .token = cb } else null, out, lookupOptionalNativeSymbol);
}

export fn electrobunStartWebviewOutputWithWake(id: u32, kind: u32, path: ?[*:0]const u8, settings: ?[*:0]const u8, wake: ?operation_wake.Plain, out: ?*u64) api.Status {
    return startWebviewOutput(id, null, kind, path orelse "", settings orelse "", if (wake) |cb| .{ .plain = cb } else null, out, lookupOptionalNativeSymbol);
}

export fn electrobunGetWebviewOutputDocument(id: u32, out: ?*u64) api.Status {
    return getWebviewOutputDocument(id, out, lookupOptionalNativeSymbol);
}

fn getWebviewOutputDocument(id: u32, out: ?*u64, comptime lookup: anytype) api.Status {
    const document = out orelse return .invalid_argument;
    document.* = 0;
    if (lookupWebviewState(id) == null) return .invalid_handle;
    _ = view_output.Backend.load(lookup) orelse return .unavailable;
    const backend = view_output.DocumentBackend.load(lookup) orelse return .unavailable;
    var captured: u64 = 0;
    const status = windowStatus(backend.capture(id, &captured));
    if (status != .ok) return status;
    if (captured == 0) return .failed;
    if (lookupWebviewState(id) == null) return .invalid_handle;
    document.* = captured;
    return .ok;
}

export fn electrobunStartWebviewOutputForDocument(id: u32, document: u64, kind: u32, path: ?[*:0]const u8, settings: ?[*:0]const u8, wake: ?operation_wake.Token, out: ?*u64) api.Status {
    return startWebviewOutput(id, document, kind, path orelse "", settings orelse "", if (wake) |cb| .{ .token = cb } else null, out, lookupOptionalNativeSymbol);
}

export fn electrobunStartWebviewOutputForDocumentWithWake(id: u32, document: u64, kind: u32, path: ?[*:0]const u8, settings: ?[*:0]const u8, wake: ?operation_wake.Plain, out: ?*u64) api.Status {
    return startWebviewOutput(id, document, kind, path orelse "", settings orelse "", if (wake) |cb| .{ .plain = cb } else null, out, lookupOptionalNativeSymbol);
}

fn startWebviewOutput(id: u32, document: ?u64, raw: u32, path: [*:0]const u8, json: [*:0]const u8, wake: ?view_output.Wake, out: ?*u64, comptime lookup: anytype) api.Status {
    const handle = out orelse return .invalid_argument;
    handle.* = 0;
    if (document == 0) return .invalid_argument;
    const kind = std.enums.fromInt(view_output.Kind, raw) orelse return .invalid_argument;
    const paths = @import("file_paths.zig");
    const name = paths.bounded(path, paths.max_path) orelse return .invalid_argument;
    if (!view_output.validPath(kind, name)) return .invalid_argument;
    const settings = view_output.Settings.parse(json) catch return .invalid_argument;
    if (settings != null and kind == .snapshot) return .invalid_argument;
    if (lookupWebviewState(id) == null) return .invalid_handle;
    const backend = view_output.Backend.load(lookup) orelse return .unavailable;
    const guarded = if (document != null) view_output.DocumentBackend.load(lookup) orelse return .unavailable else null;
    var flags: u32 = 0;
    const status = outputCapabilities(backend, id, &flags);
    if (status != .ok) return status;
    if (flags & raw == 0 or (settings != null and flags & (raw << 3) == 0)) return .unavailable;

    const io = coreIo();
    var target = if (kind != .print) view_output.Target.open(io, name) catch |err| return view_output.fileStatus(err) else null;
    defer if (target) |dest| dest.close(io);
    const token = blk: {
        webview_registry_mutex.lockUncancelable(io);
        defer webview_registry_mutex.unlock(io);
        if (webview_outputs.closed) return .closed;
        if (!webview_registry.contains(id)) return .invalid_handle;
        const token = webview_outputs.reserve(id, kind, target, backend.cancel, wake) orelse return .would_block;
        target = null;
        if (webview_event_setter == null) {
            webview_event_setter = backend.lifecycle;
            backend.lifecycle(nativeWebviewLifecycle);
        }
        break :blk token;
    };
    const page = if (settings) |*value| value else null;
    const accepted = windowStatus(if (guarded) |native|
        native.start(id, document.?, raw, page, token, webviewOutputDone)
    else
        backend.start(id, raw, page, token, webviewOutputDone));
    webview_registry_mutex.lockUncancelable(io);
    const entry = webview_outputs.find(token) orelse {
        webview_registry_mutex.unlock(io);
        if (accepted == .ok) backend.cancel(token);
        return .invalid_handle;
    };
    if (accepted != .ok) {
        _ = webview_outputs.remove(io, token);
        detachUnusedWebviewEvents();
        webview_registry_mutex.unlock(io);
        return accepted;
    }
    handle.* = token;
    entry.published = true;
    const result = entry.status;
    const should_cancel = result == .cancelled and !entry.finishing;
    webview_registry_mutex.unlock(io);
    if (should_cancel) backend.cancel(token);
    if (result != .would_block) notifyWebviewOutput(token);
    return .ok;
}

fn notifyWebviewOutput(token: u64) void {
    const io = coreIo();
    webview_registry_mutex.lockUncancelable(io);
    defer webview_registry_mutex.unlock(io);
    const entry = webview_outputs.find(token) orelse return;
    if (!entry.published) return;
    const wake = entry.wake orelse return;
    entry.wake = null;
    entry.waking = std.Thread.getCurrentId();
    webview_registry_mutex.unlock(io);
    wake.dispatch(token);
    webview_registry_mutex.lockUncancelable(io);
    if (webview_outputs.find(token)) |live| live.waking = null;
    webview_dispatch_complete.broadcast(io);
}

fn webviewOutputDone(token: u64, code: u32, bytes: ?[*]const u8, len: u32) callconv(.c) void {
    const io = coreIo();
    var status = switch (windowStatus(code)) {
        .ok, .unavailable, .denied, .cancelled, .closed => |result| result,
        else => api.Status.failed,
    };
    const kind, const target = blk: {
        webview_registry_mutex.lockUncancelable(io);
        defer webview_registry_mutex.unlock(io);
        const entry = webview_outputs.find(token) orelse return;
        if (entry.status != .would_block or entry.finishing) return;
        entry.finishing = true;
        const dest = entry.target;
        entry.target = null;
        break :blk .{ entry.kind, dest };
    };
    defer if (target) |dest| dest.close(io);
    var file: ?std.Io.File.Atomic = null;
    defer if (file) |*staged| staged.deinit(io);
    if (status == .ok) {
        if (target) |dest| {
            file = dest.stage(io, kind, bytes, len) catch |err| blk: {
                status = view_output.fileStatus(err);
                break :blk null;
            };
        } else if (bytes != null or len != 0) status = .failed;
    }
    publishWebviewOutput(token, status, if (file) |*staged| staged else null);
}

fn publishWebviewOutput(token: u64, result: api.Status, file: ?*std.Io.File.Atomic) void {
    const io = coreIo();
    {
        webview_registry_mutex.lockUncancelable(io);
        defer webview_registry_mutex.unlock(io);
        const entry = webview_outputs.find(token) orelse return;
        if (entry.status != .would_block) return;
        // Only the final no-replace operation races cancellation. Validation
        // and all payload writes run outside the registry mutex.
        entry.status = result;
        if (file) |staged| staged.link(io) catch |err| {
            entry.status = view_output.fileStatus(err);
        };
    }
    notifyWebviewOutput(token);
}

export fn electrobunReadWebviewOutput(id: u32, token: u64) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const entry = webview_outputs.owned(id, token) orelse return .invalid_handle;
    return entry.status;
}

fn cancelWebviewOutputLocked(entry: *view_output.Entry) ?view_output.Dismiss {
    if (entry.status != .would_block) return null;
    entry.status = .cancelled;
    entry.clear(coreIo());
    return if (entry.published) entry.dismiss() else null;
}

fn dismissWebviewOutput(dismiss: view_output.Dismiss) void {
    dismiss.run();
    notifyWebviewOutput(dismiss.token);
}

export fn electrobunCancelWebviewOutput(id: u32, token: u64) api.Status {
    const dismiss = blk: {
        webview_registry_mutex.lockUncancelable(coreIo());
        defer webview_registry_mutex.unlock(coreIo());
        const entry = webview_outputs.owned(id, token) orelse return .invalid_handle;
        break :blk cancelWebviewOutputLocked(entry);
    };
    if (dismiss) |d| dismissWebviewOutput(d);
    return .ok;
}

fn removeWebviewOutputLocked(token: u64) ?view_output.Dismiss {
    const io = coreIo();
    while (webview_outputs.find(token)) |entry| {
        if (entry.waking == null or entry.waking == std.Thread.getCurrentId()) break;
        webview_dispatch_complete.waitUncancelable(io, &webview_registry_mutex);
    }
    const dismiss = webview_outputs.remove(io, token);
    detachUnusedWebviewEvents();
    return dismiss;
}

export fn electrobunReleaseWebviewOutput(id: u32, token: u64) api.Status {
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    const entry = webview_outputs.owned(id, token) orelse return .invalid_handle;
    if (entry.status == .would_block) return .would_block;
    _ = removeWebviewOutputLocked(token);
    return .ok;
}

fn shutdownWebviewOutputs() void {
    var pending: [view_output.limit]view_output.Dismiss = undefined;
    var count: usize = 0;
    webview_registry_mutex.lockUncancelable(coreIo());
    webview_outputs.closed = true;
    for (&webview_outputs.entries) |*slot| {
        const entry = slot.* orelse continue;
        if (removeWebviewOutputLocked(entry.token)) |d| {
            pending[count] = d;
            count += 1;
        }
    }
    webview_registry_mutex.unlock(coreIo());
    for (pending[0..count]) |d| d.run();
}

test "WebView output publishes only live documents into new private files and disarms callbacks" {
    const t = std.testing;
    const Mock = struct {
        const pdf = "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n";
        var sink: ?lifecycle.Native = null;
        var flags: u32 = 7;
        var inline_done = false;
        var wakes: usize = 0;
        var cancels: usize = 0;
        var starts: usize = 0;
        var document: u64 = 0xf123456789ab1234;
        var loading = false;
        var change_on_dispatch = false;
        var legacy_only = true;
        fn capture(_: u32, out: *u64) callconv(.c) u32 {
            if (loading) return 8;
            out.* = document;
            return 0;
        }
        fn guarded(id: u32, expected: u64, kind: u32, settings: ?*const view_output.Settings, token: u64, done: view_output.Done) callconv(.c) u32 {
            if (change_on_dispatch) document += 1;
            if (loading or expected != document) return 3;
            return start(id, kind, settings, token, done);
        }
        fn delayed(expected: u64, path: [*:0]const u8, token: *u64) api.Status {
            return startWebviewOutput(63, expected, 2, path, "", .{ .token = wake }, token, lookup);
        }
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "electrobunNativeGetWebviewOutputDocument")) return capture;
            if (comptime std.mem.eql(u8, name, "electrobunNativeStartWebviewOutputForDocument")) return if (legacy_only) null else guarded;
            if (comptime std.mem.eql(u8, name, "electrobunNativeWebviewOutputCapabilities")) return query;
            if (comptime std.mem.eql(u8, name, "electrobunNativeStartWebviewOutput")) return start;
            if (comptime std.mem.eql(u8, name, "electrobunNativeCancelWebviewOutput")) return cancel;
            if (comptime std.mem.eql(u8, name, "setWebviewLifecycleHandler")) return attach;
            return null;
        }
        fn query(id: u32, out: *u32) callconv(.c) u32 {
            if (lookupWebviewState(id) == null) return 6;
            out.* = flags;
            return 0;
        }
        fn attach(next: ?lifecycle.Native) callconv(.c) void {
            sink = next;
        }
        fn start(id: u32, kind: u32, _: ?*const view_output.Settings, token: u64, done: view_output.Done) callconv(.c) u32 {
            if (lookupWebviewState(id) == null) return 6;
            starts += 1;
            if (inline_done) {
                if (kind == 1) done(token, 0, null, 0) else done(token, 0, pdf, pdf.len);
            }
            return 0;
        }
        fn cancel(token: u64) callconv(.c) void {
            cancels += 1;
            webviewOutputDone(token, 3, null, 0);
        }
        fn wake(token: u64) callconv(.c) void {
            std.debug.assert(electrobunReadWebviewOutput(63, token) != .would_block);
            wakes += 1;
        }
        fn begin(path: [*:0]const u8, token: *u64) api.Status {
            return startWebviewOutput(63, null, 2, path, "", .{ .token = wake }, token, lookup);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.joinZ(t.allocator, &.{ root, "résumé.pdf" });
    defer t.allocator.free(path);
    var token: u64 = 0;
    try webview_registry.put(63, std.mem.zeroes(WebviewState));
    defer {
        webviewRemove(63);
        shutdownWebviewOutputs();
        webview_outputs = .{};
    }
    const page =
        \\{"width":612,"height":792,"marginTop":0,"marginRight":0,"marginBottom":0,"marginLeft":0}
    ;
    try t.expectEqual(api.Status.unavailable, startWebviewOutput(63, null, 2, path, page, null, &token, Mock.lookup));
    try t.expectEqual(api.Status.invalid_argument, startWebviewOutput(63, null, 1, path, "", null, &token, Mock.lookup));
    try t.expectEqual(0, Mock.starts);
    Mock.inline_done = true;
    try t.expectEqual(api.Status.ok, startWebviewOutput(63, null, 1, "", "", .{ .token = Mock.wake }, &token, Mock.lookup));
    try t.expectEqual(1, Mock.wakes);
    try t.expectEqual(api.Status.ok, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    Mock.inline_done = false;
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    var other: u64 = 0;
    try t.expectEqual(api.Status.would_block, Mock.begin(path, &other));
    try t.expectEqual(api.Status.invalid_handle, electrobunCancelWebviewOutput(64, token));
    try t.expectEqual(api.Status.would_block, electrobunReleaseWebviewOutput(63, token));
    Mock.sink.?(63, 6, "https://denied", 0, null);
    try t.expectEqual(api.Status.would_block, electrobunReadWebviewOutput(63, token));
    Mock.sink.?(63, 1, "https://app.test", 0, null);
    try t.expectEqual(api.Status.cancelled, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunCancelWebviewOutput(63, token));
    try t.expectEqual(1, Mock.cancels);
    try t.expectEqual(2, Mock.wakes);
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    webviewOutputDone(token, 0, Mock.pdf, Mock.pdf.len);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "résumé.pdf", .{}));
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    webviewOutputDone(token, 0, "corrupt", 7);
    try t.expectEqual(api.Status.failed, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    try tmp.dir.writeFile(io, .{ .sub_path = "résumé.pdf", .data = "other process" });
    webviewOutputDone(token, 0, Mock.pdf, Mock.pdf.len);
    try t.expectEqual(api.Status.denied, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    try t.expectEqual(api.Status.denied, Mock.begin(path, &token));
    const previous = try tmp.dir.readFileAlloc(io, "résumé.pdf", t.allocator, .limited(512));
    defer t.allocator.free(previous);
    try t.expectEqualStrings("other process", previous);
    try tmp.dir.deleteFile(io, "résumé.pdf");
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    webviewOutputDone(token, 0, Mock.pdf, Mock.pdf.len);
    webviewOutputDone(token, 3, null, 0);
    try t.expectEqual(api.Status.ok, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    const result = try tmp.dir.readFileAlloc(io, "résumé.pdf", t.allocator, .limited(512));
    defer t.allocator.free(result);
    try t.expectEqualStrings(Mock.pdf, result);
    try t.expectEqual(5, Mock.wakes);
    try tmp.dir.deleteFile(io, "résumé.pdf");
    // Simulate cancellation while the renderer worker is writing: the file
    // has been staged but no public destination was created.
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    {
        const job = webview_outputs.find(token).?;
        job.finishing = true;
        const dest = job.target.?;
        job.target = null;
        defer dest.close(coreIo());
        var staged = try dest.stage(coreIo(), .pdf, Mock.pdf, Mock.pdf.len);
        defer staged.deinit(coreIo());
        try t.expectEqual(api.Status.ok, electrobunCancelWebviewOutput(63, token));
        publishWebviewOutput(token, .ok, &staged);
        try t.expectEqual(api.Status.cancelled, electrobunReadWebviewOutput(63, token));
        try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "résumé.pdf", .{}));
    try t.expectEqual(api.Status.ok, Mock.begin(path, &token));
    webviewRemove(63);
    webviewOutputDone(token, 0, Mock.pdf, Mock.pdf.len);
    try t.expectEqual(api.Status.invalid_handle, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(3, Mock.cancels);
    try t.expectEqual(6, Mock.wakes);
    try t.expect(Mock.sink == null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "résumé.pdf", .{}));

    // Capture before the modal prompt. A missing guarded start must never
    // downgrade to an unguarded start, even if the native capture exists.
    var ticket: u64 = 1;
    try t.expectEqual(api.Status.invalid_handle, getWebviewOutputDocument(63, &ticket, Mock.lookup));
    try t.expectEqual(0, ticket);
    try webview_registry.put(63, std.mem.zeroes(WebviewState));
    const previous_starts = Mock.starts;
    try t.expectEqual(api.Status.unavailable, getWebviewOutputDocument(63, &ticket, Mock.lookup));
    try t.expectEqual(api.Status.unavailable, Mock.delayed(1, path, &token));
    try t.expectEqual(api.Status.invalid_argument, Mock.delayed(0, path, &token));
    Mock.legacy_only = false;
    Mock.loading = true;
    try t.expectEqual(api.Status.would_block, getWebviewOutputDocument(63, &ticket, Mock.lookup));
    try t.expectEqual(0, ticket);
    Mock.loading = false;
    try t.expectEqual(api.Status.ok, getWebviewOutputDocument(63, &ticket, Mock.lookup));
    try t.expectEqual(Mock.document, ticket);
    // Same URL reload, after Core has dispatched the request to the UI.
    Mock.change_on_dispatch = true;
    try t.expectEqual(api.Status.cancelled, Mock.delayed(ticket, path, &token));
    Mock.change_on_dispatch = false;
    try t.expectEqual(api.Status.cancelled, Mock.delayed(ticket, path, &token));
    try t.expectEqual(0, token);
    try t.expectEqual(previous_starts, Mock.starts);
    try t.expectEqual(6, Mock.wakes);
    try t.expect(Mock.sink == null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "résumé.pdf", .{}));
    Mock.inline_done = true;
    try t.expectEqual(api.Status.ok, getWebviewOutputDocument(63, &ticket, Mock.lookup));
    try t.expectEqual(api.Status.ok, Mock.delayed(ticket, path, &token));
    try t.expectEqual(7, Mock.wakes);
    try t.expectEqual(api.Status.ok, electrobunReadWebviewOutput(63, token));
    try t.expectEqual(api.Status.ok, electrobunReleaseWebviewOutput(63, token));
}

const save_as = @import("save_as.zig");
var save_dialogs: save_as.Registry = .{};

export fn electrobunSaveAs(owner: u32, folder: ?[*:0]const u8, filename: ?[*:0]const u8, extensions: ?[*:0]const u8, wake: ?operation_wake.Token, out: ?*u64) api.Status {
    return startSaveAs(owner, folder orelse "", filename orelse "", extensions orelse "", if (wake) |call| .{ .token = call } else null, out, lookupOptionalNativeSymbol);
}

export fn electrobunSaveAsWithWake(owner: u32, folder: ?[*:0]const u8, filename: ?[*:0]const u8, extensions: ?[*:0]const u8, wake: ?operation_wake.Plain, out: ?*u64) api.Status {
    return startSaveAs(owner, folder orelse "", filename orelse "", extensions orelse "", if (wake) |call| .{ .plain = call } else null, out, lookupOptionalNativeSymbol);
}

fn startSaveAs(owner: u32, folder: [*:0]const u8, filename: [*:0]const u8, extensions: [*:0]const u8, wake: ?save_as.Wake, out: ?*u64, comptime lookup: anytype) api.Status {
    const handle = out orelse return .invalid_argument;
    handle.* = 0;
    if (!save_as.valid(folder, filename, extensions)) return .invalid_argument;
    if (owner == 0) return .invalid_handle;
    const start = lookup(save_as.Start, "electrobunNativeSaveAs") orelse return .unavailable;
    const cancel = lookup(save_as.Cancel, "electrobunNativeCancelSaveAs") orelse return .unavailable;
    const io = coreIo();
    const window, const token = blk: {
        window_registry_mutex.lockUncancelable(io);
        defer window_registry_mutex.unlock(io);
        if (save_dialogs.closed) return .closed;
        const state = window_registry.get(owner) orelse return .invalid_handle;
        const ptr = state.ptr orelse return .invalid_handle;
        const id = save_dialogs.reserve(owner, cancel, wake) orelse return .would_block;
        break :blk .{ ptr, id };
    };

    // Native code may complete inline or close the owner before returning.
    const result = windowStatus(start(window, owner, folder, filename, extensions, token, saveAsDone));
    window_registry_mutex.lockUncancelable(io);
    const entry = save_dialogs.find(token) orelse {
        window_registry_mutex.unlock(io);
        if (result == .ok) cancel(token);
        return .invalid_handle;
    };
    if (result != .ok) {
        _ = save_dialogs.remove(owner);
        window_registry_mutex.unlock(io);
        return result;
    }
    handle.* = token;
    entry.published = true;
    const notify = if (entry.status != .would_block) wake else null;
    window_registry_mutex.unlock(io);
    if (notify) |dispatch| dispatch.dispatch(token);
    return .ok;
}

fn saveAsDone(token: u64, code: u32, path: ?[*:0]const u8) callconv(.c) void {
    const io = coreIo();
    window_registry_mutex.lockUncancelable(io);
    const notify = if (save_dialogs.find(token)) |entry| entry.complete(code, path) else null;
    window_registry_mutex.unlock(io);
    if (notify) |dispatch| dispatch.dispatch(token);
}

export fn electrobunReadSaveAs(owner: u32, token: u64, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (dst == null and capacity != 0) return .invalid_argument;
    const io = coreIo();
    window_registry_mutex.lockUncancelable(io);
    defer window_registry_mutex.unlock(io);
    const entry = save_dialogs.owned(owner, token) orelse return .invalid_handle;
    return entry.read(dst, capacity, length);
}

export fn electrobunCancelSaveAs(owner: u32, token: u64) api.Status {
    const io = coreIo();
    const dismiss, const notify = blk: {
        window_registry_mutex.lockUncancelable(io);
        defer window_registry_mutex.unlock(io);
        const entry = save_dialogs.owned(owner, token) orelse return .invalid_handle;
        if (entry.status != .would_block) return .ok;
        entry.status = .cancelled;
        break :blk .{ entry.dismiss(), entry.wake };
    };
    dismiss.run();
    if (notify) |dispatch| dispatch.dispatch(token);
    return .ok;
}

export fn electrobunReleaseSaveAs(owner: u32, token: u64) api.Status {
    const io = coreIo();
    window_registry_mutex.lockUncancelable(io);
    defer window_registry_mutex.unlock(io);
    const entry = save_dialogs.owned(owner, token) orelse return .invalid_handle;
    if (entry.status == .would_block) return .would_block;
    _ = save_dialogs.remove(owner);
    return .ok;
}

fn shutdownSaveAs() void {
    const io = coreIo();
    var pending: [save_as.limit]save_as.Dismiss = undefined;
    var count: usize = 0;
    window_registry_mutex.lockUncancelable(io);
    save_dialogs.closed = true;
    for (&save_dialogs.entries) |*slot| {
        const entry = slot.* orelse continue;
        if (save_dialogs.remove(entry.owner)) |dismiss| {
            pending[count] = dismiss;
            count += 1;
        }
    }
    window_registry_mutex.unlock(io);
    for (pending[0..count]) |dismiss| dismiss.run();
}

test "Save As publishes once, owns results and dismisses on teardown" {
    const Mock = struct {
        const path = if (builtin.os.tag == .windows) "C:\\folder\\résumé.txt" else "/folder/résumé.txt";
        var token: u64 = 0;
        var notifications: usize = 0;
        var dismissals: usize = 0;
        var response: u32 = 0;
        var complete_inline = false;
        var close_inline = false;
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "electrobunNativeSaveAs")) return start;
            if (comptime std.mem.eql(u8, name, "electrobunNativeCancelSaveAs")) return cancel;
            return null;
        }
        fn start(ptr: WindowPtr, id: u32, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, handle: u64, done: save_as.Done) callconv(.c) u32 {
            std.debug.assert(getWindowPointer(id) == ptr);
            if (complete_inline) {
                var bytes = path.*;
                done(handle, 0, &bytes);
                @memset(&bytes, 'x');
            }
            if (close_inline) windowCloseTrampoline(id);
            return response;
        }
        fn cancel(handle: u64) callconv(.c) void {
            dismissals += 1;
            saveAsDone(handle, 0, path); // reentrant late completion
        }
        fn wake(handle: u64) callconv(.c) void {
            std.debug.assert(handle == token);
            var len: u32 = 0;
            std.debug.assert(electrobunReadSaveAs(1, handle, null, 0, &len) != .would_block);
            notifications += 1;
        }
        fn request() api.Status {
            return startSaveAs(1, "", "name.txt", "txt", .{ .token = wake }, &token, lookup);
        }
    };
    const t = std.testing;
    const previous = window_registry;
    window_registry = .init(t.allocator);
    defer {
        shutdownSaveAs();
        save_dialogs = .{};
        window_registry.deinit();
        window_registry = previous;
    }
    var id: u8 = 0;
    var state = std.mem.zeroes(WindowState);
    state.ptr = &id;
    try t.expectEqual(.invalid_handle, Mock.request());
    try window_registry.put(1, state);
    Mock.response = 8;
    try t.expectEqual(.would_block, Mock.request());
    try t.expectEqual(0, Mock.token);
    Mock.response = 0;
    Mock.complete_inline = true;
    try t.expectEqual(.ok, Mock.request());
    try t.expectEqual(1, Mock.notifications);
    const first = Mock.token;
    var len: u32 = 42;
    try t.expectEqual(.invalid_handle, electrobunReadSaveAs(2, first, null, 0, &len));
    try t.expectEqual(0, len);
    try t.expectEqual(.invalid_handle, electrobunCancelSaveAs(2, first));
    try t.expectEqual(.invalid_handle, electrobunReleaseSaveAs(2, first));
    try t.expectEqual(.ok, electrobunCancelSaveAs(1, first));
    try t.expectEqual(.buffer_too_small, electrobunReadSaveAs(1, first, null, 0, &len));
    try t.expectEqual(Mock.path.len, len);
    var buffer: [Mock.path.len]u8 = undefined;
    try t.expectEqual(.ok, electrobunReadSaveAs(1, first, &buffer, buffer.len, &len));
    try t.expectEqualStrings(Mock.path, &buffer);
    try t.expectEqual(.ok, electrobunReleaseSaveAs(1, first));
    try t.expectEqual(.invalid_handle, electrobunReleaseSaveAs(1, first));
    Mock.complete_inline = false;
    try t.expectEqual(.ok, Mock.request());
    const second = Mock.token;
    try t.expect(first != second);
    var other: u64 = 1;
    try t.expectEqual(.would_block, startSaveAs(1, "", "", "", null, &other, Mock.lookup));
    try t.expectEqual(0, other);
    saveAsDone(first, 3, null);
    try t.expectEqual(.would_block, electrobunReadSaveAs(1, second, null, 0, &len));
    try t.expectEqual(.would_block, electrobunReleaseSaveAs(1, second));
    try t.expectEqual(.ok, electrobunCancelSaveAs(1, second));
    try t.expectEqual(.ok, electrobunCancelSaveAs(1, second));
    try t.expectEqual(.cancelled, electrobunReadSaveAs(1, second, null, 0, &len));
    try t.expectEqual(.ok, electrobunReleaseSaveAs(1, second));
    try t.expectEqual(2, Mock.notifications);
    try t.expectEqual(1, Mock.dismissals);
    try t.expectEqual(.ok, Mock.request());
    saveAsDone(Mock.token, 0, "relative");
    try t.expectEqual(.failed, electrobunReadSaveAs(1, Mock.token, null, 0, &len));
    try t.expectEqual(.ok, electrobunReleaseSaveAs(1, Mock.token));
    try t.expectEqual(.ok, Mock.request());
    windowCloseTrampoline(1);
    try t.expectEqual(.invalid_handle, electrobunReadSaveAs(1, Mock.token, null, 0, &len));
    try t.expectEqual(2, Mock.dismissals);
    try window_registry.put(1, state);
    Mock.close_inline = true;
    try t.expectEqual(.invalid_handle, Mock.request());
    try t.expectEqual(0, Mock.token);
    try t.expectEqual(3, Mock.dismissals);
    try window_registry.put(1, state);
    Mock.close_inline = false;
    const Plain = struct {
        var count: u32 = 0;
        fn ready() callconv(.c) void {
            count += 1;
        }
    };
    try t.expectEqual(.ok, startSaveAs(1, "", "name.txt", "txt", .{ .plain = Plain.ready }, &Mock.token, Mock.lookup));
    try t.expectEqual(.ok, electrobunCancelSaveAs(1, Mock.token));
    try t.expectEqual(1, Plain.count);
    try t.expectEqual(.ok, electrobunReleaseSaveAs(1, Mock.token));
    const Race = struct {
        fn finish(handle: u64) void {
            saveAsDone(handle, 0, Mock.path);
        }
    };
    for (0..32) |_| {
        const before = Mock.notifications;
        try t.expectEqual(.ok, Mock.request());
        const worker = try std.Thread.spawn(.{}, Race.finish, .{Mock.token});
        const cancelled = electrobunCancelSaveAs(1, Mock.token);
        worker.join();
        try t.expectEqual(.ok, cancelled);
        try t.expectEqual(before + 1, Mock.notifications);
        const status = electrobunReadSaveAs(1, Mock.token, &buffer, buffer.len, &len);
        try t.expect(status == .ok or status == .cancelled);
        try t.expectEqual(.ok, electrobunReleaseSaveAs(1, Mock.token));
    }
    const before_shutdown = Mock.dismissals;
    try t.expectEqual(.ok, Mock.request());
    shutdownSaveAs();
    try t.expectEqual(before_shutdown + 1, Mock.dismissals);
    try t.expectEqual(35, Mock.notifications);
    try t.expectEqual(.closed, Mock.request());
}

export fn openFileDialog(
    starting_folder: [*:0]const u8,
    allowed_file_types: [*:0]const u8,
    can_choose_files: c_int,
    can_choose_directories: c_int,
    allows_multiple_selection: c_int,
) ?[*:0]const u8 {
    // The native wrapper returns a JSON array so path contents remain lossless.
    const OpenFileDialogFn = *const fn ([*:0]const u8, [*:0]const u8, c_int, c_int, c_int) callconv(.c) ?[*:0]const u8;
    const open_file_dialog = lookupNativeSymbol(OpenFileDialogFn, "openFileDialog") orelse return null;
    return open_file_dialog(
        starting_folder,
        allowed_file_types,
        can_choose_files,
        can_choose_directories,
        allows_multiple_selection,
    );
}

export fn showMessageBox(
    box_type: [*:0]const u8,
    title: [*:0]const u8,
    message: [*:0]const u8,
    detail: [*:0]const u8,
    buttons: [*:0]const u8,
    default_id: c_int,
    cancel_id: c_int,
) c_int {
    const ShowMessageBoxFn = *const fn (
        [*:0]const u8,
        [*:0]const u8,
        [*:0]const u8,
        [*:0]const u8,
        [*:0]const u8,
        c_int,
        c_int,
    ) callconv(.c) c_int;
    const show_message_box = lookupNativeSymbol(ShowMessageBoxFn, "showMessageBox") orelse return -1;
    return show_message_box(box_type, title, message, detail, buttons, default_id, cancel_id);
}

const native_image = @import("native_image.zig");
var images: native_image.Store = .{ .gpa = allocator, .io = coreIo };

// Codec calls may come from workers. Only use the wrapper already published
// by the desktop host, never initialize platform UI machinery on a worker.
fn imageSymbol(comptime T: type, comptime name: [:0]const u8) ?T {
    if (!native_wrapper_loaded.load(.acquire)) return null;
    return native_wrapper_state.lib.lookup(T, name);
}

export fn electrobunImageCreate(rgba: ?[*]const u8, len: u32, w: u32, h: u32, scale: u32, out: ?*u32) api.Status {
    return images.create(rgba, len, w, h, scale, out);
}

export fn electrobunImageDecode(data: ?[*]const u8, len: u32, edge: u32, scale: u32, out: ?*u32) api.Status {
    return images.decode(data, len, edge, scale, out, imageSymbol(native_image.Decode, "electrobunNativeImageDecode"));
}

export fn electrobunImageInfo(id: u32, out: ?*[3]u32) api.Status {
    return images.info(id, out);
}

export fn electrobunImageTransform(id: u32, op: u32, x: u32, y: u32, w: u32, h: u32, out: ?*u32) api.Status {
    return images.transform(id, op, x, y, w, h, out);
}

export fn electrobunImageCopy(id: u32, format: u32, quality: u32, dst: ?[*]u8, capacity: u32, used: ?*u32) api.Status {
    const encode = if (format == 1) null else imageSymbol(native_image.Encode, "electrobunNativeImageEncode");
    return images.copy(id, format, quality, dst, capacity, used, encode);
}

export fn electrobunImageCopyTo(id: u32, format: u32, quality: u32, context: ?*anyopaque, sink: ?native_image.Sink) api.Status {
    const encode = if (format == 1) null else imageSymbol(native_image.Encode, "electrobunNativeImageEncode");
    return images.copyTo(id, format, quality, context, sink, encode);
}

export fn electrobunImageRelease(id: u32) api.Status {
    return images.release(id);
}

export fn electrobunWriteClipboardImage(id: u32) api.Status {
    return images.writeClipboard(id, imageSymbol(native_image.Encode, "electrobunNativeImageEncode"), imageSymbol);
}

export fn electrobunSetTrayNativeImage(tray_id: u32, id: u32) api.Status {
    const tray = tray_registry.getPtr(tray_id) orelse return .invalid_handle;
    return setTrayNativeImage(tray, id, imageSymbol(native_image.Tray, "electrobunNativeSetTrayImage"));
}

fn setTrayNativeImage(state: *TrayState, id: u32, native: ?native_image.Tray) api.Status {
    const image = images.pin(id) orelse return .invalid_handle;
    const status: api.Status = if (native) |call|
        if (state.ptr) |ptr| image.apply(ptr, state.is_template, call) else .ok
    else
        .unavailable;
    if (status != .ok) {
        images.drop(image);
        return status;
    }
    if (state.native_image) |previous| images.drop(previous);
    state.native_image = image;
    return .ok;
}

const clipboard = @import("clipboard.zig");

export fn electrobunWriteClipboard(text: ?[*:0]const u8, html: ?[*:0]const u8, png: ?[*]const u8, png_length: u32, files: ?file_drag.PathList, file_count: u32) api.Status {
    return clipboard.write(text, html, png, png_length, files, file_count, lookupOptionalNativeSymbol);
}

export fn electrobunReadClipboard(format: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    return clipboard.read(allocator, format, dst, capacity, out_length, lookupOptionalNativeSymbol);
}

export fn clipboardReadText() ?[*:0]const u8 {
    clearLastError();
    const ClipboardReadTextFn = *const fn () callconv(.c) ?[*:0]const u8;
    const clipboard_read_text = lookupNativeSymbol(ClipboardReadTextFn, "clipboardReadText") orelse return null;
    return clipboard_read_text();
}

export fn clipboardWriteText(text: [*:0]const u8) void {
    clearLastError();
    const ClipboardWriteTextFn = *const fn ([*:0]const u8) callconv(.c) void;
    const clipboard_write_text = lookupNativeSymbol(ClipboardWriteTextFn, "clipboardWriteText") orelse return;
    clipboard_write_text(text);
}

export fn clipboardReadImage(out_size: *u64) ?*const anyopaque {
    clearLastError();
    const ClipboardReadImageFn = *const fn (*u64) callconv(.c) ?*const anyopaque;
    const clipboard_read_image = lookupNativeSymbol(ClipboardReadImageFn, "clipboardReadImage") orelse return null;
    return clipboard_read_image(out_size);
}

// The wrapper that allocated clipboardReadImage's result must release it.
// Cleanup deliberately preserves the caller's pending operation error.
export fn clipboardFreeImage(data: ?*const anyopaque) void {
    const ptr = data orelse return;
    const release = lookupOptionalNativeSymbol(*const fn (*const anyopaque) callconv(.c) void, "clipboardFreeImage") orelse return;
    release(ptr);
}

// Keep ownership within the allocating wrapper, including Windows static CRT builds.
export fn clipboardCopyPNG(dest: ?[*]u8, capacity: usize) usize {
    clearLastError();
    const release = lookupOptionalNativeSymbol(*const fn (*const anyopaque) callconv(.c) void, "clipboardFreeImage") orelse return 0;
    var size: u64 = 0;
    const ptr = clipboardReadImage(&size) orelse return 0;
    defer release(ptr);
    if (size < 8 or size > 16 << 20) return 0;
    const bytes = @as([*]const u8, @ptrCast(ptr))[0..@as(usize, @intCast(size))];
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return 0;
    if (dest) |out| {
        if (capacity < bytes.len) return 0;
        @memcpy(out[0..bytes.len], bytes);
    }
    return bytes.len;
}

export fn clipboardWriteImage(data: ?*const anyopaque, size: u64) void {
    clearLastError();
    const ClipboardWriteImageFn = *const fn (?*const anyopaque, u64) callconv(.c) void;
    const clipboard_write_image = lookupNativeSymbol(ClipboardWriteImageFn, "clipboardWriteImage") orelse return;
    clipboard_write_image(data, size);
}

export fn clipboardClear() void {
    clearLastError();
    const ClipboardClearFn = *const fn () callconv(.c) void;
    const clipboard_clear = lookupNativeSymbol(ClipboardClearFn, "clipboardClear") orelse return;
    clipboard_clear();
}

export fn clipboardAvailableFormats() ?[*:0]const u8 {
    clearLastError();
    const ClipboardAvailableFormatsFn = *const fn () callconv(.c) ?[*:0]const u8;
    const clipboard_available_formats = lookupNativeSymbol(
        ClipboardAvailableFormatsFn,
        "clipboardAvailableFormats",
    ) orelse return null;
    return clipboard_available_formats();
}

const power = @import("power.zig");
var sleep_inhibitors: power.Inhibitors = .{};

export fn electrobunGetPowerState(available: ?*u32, flags: ?*u32, percent: ?*u32) api.Status {
    if (available == null or flags == null or percent == null) return .invalid_argument;
    const get = lookupOptionalNativeSymbol(power.Getter, "getPowerState");
    return power.get(get, available.?, flags.?, percent.?);
}

export fn electrobunSetPowerEventHandler(handler: ?power.Handler) api.Status {
    if (handler == null and !power.active()) return .ok;
    const set = lookupOptionalNativeSymbol(power.Setter, "setPowerEventHandler") orelse return .unavailable;
    return power.set(set, handler);
}

export fn electrobunAcquireSleepInhibitor(kind: u32, reason: ?[*:0]const u8, out_token: ?*u64) api.Status {
    return acquireSleepInhibitor(&sleep_inhibitors, kind, reason, out_token, lookupOptionalNativeSymbol);
}

fn acquireSleepInhibitor(registry: *power.Inhibitors, kind: u32, reason: ?[*:0]const u8, out_token: ?*u64, comptime lookup: anytype) api.Status {
    const out = out_token orelse return .invalid_argument;
    out.* = 0;
    const text = reason orelse return .invalid_argument;
    if (!power.validRequest(kind, text)) return .invalid_argument;
    const end = lookup(power.Release, "releaseSleepInhibitor") orelse return .unavailable;
    const begin = lookup(power.Acquire, "acquireSleepInhibitor") orelse return .unavailable;
    return registry.acquire(coreIo(), begin, end, kind, text, out);
}

export fn electrobunReleaseSleepInhibitor(token: u64) api.Status {
    return sleep_inhibitors.release(coreIo(), token);
}

export fn electrobunReleaseAllSleepInhibitors() api.Status {
    return sleep_inhibitors.releaseAll(coreIo(), false);
}

fn shutdownPower() void {
    _ = electrobunSetPowerEventHandler(null);
    _ = sleep_inhibitors.releaseAll(coreIo(), true);
}

test "power state and inhibitor requests require valid inputs and a release path" {
    const Mock = struct {
        var has_release = false;
        var started: usize = 0;
        var ended: u64 = 0;
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "acquireSleepInhibitor")) return begin;
            if (comptime std.mem.eql(u8, name, "releaseSleepInhibitor")) return if (has_release) end else null;
            return null;
        }
        fn begin(_: u32, _: [*:0]const u8, out: *u64) callconv(.c) u32 {
            started += 1;
            out.* = 123;
            return 0;
        }
        fn end(handle: u64) callconv(.c) u32 {
            ended = handle;
            return 0;
        }
    };
    var registry: power.Inhibitors = .{};
    var field: u32 = 0;
    try std.testing.expectEqual(.invalid_argument, electrobunGetPowerState(&field, null, &field));
    try std.testing.expectEqual(.ok, electrobunSetPowerEventHandler(null));
    var token: u64 = 1;
    try std.testing.expectEqual(.invalid_argument, acquireSleepInhibitor(&registry, 1, "ok", null, Mock.lookup));
    try std.testing.expectEqual(.invalid_argument, acquireSleepInhibitor(&registry, 3, "unknown", &token, Mock.lookup));
    const long: [256:0]u8 = @splat('a');
    for ([_]?[*:0]const u8{ null, "", "\xff", &long }) |reason| {
        try std.testing.expectEqual(.invalid_argument, acquireSleepInhibitor(&registry, 2, reason, &token, Mock.lookup));
        try std.testing.expectEqual(0, token);
    }
    try std.testing.expectEqual(.unavailable, acquireSleepInhibitor(&registry, 1, "ok", &token, Mock.lookup));
    try std.testing.expectEqual(0, Mock.started);
    Mock.has_release = true;
    try std.testing.expectEqual(.ok, acquireSleepInhibitor(&registry, 1, "ok", &token, Mock.lookup));
    try std.testing.expectEqual(.ok, registry.release(coreIo(), token));
    try std.testing.expectEqual(123, Mock.ended);
}

const appearance = @import("system_appearance.zig");

export fn electrobunGetSystemAppearance(available: ?*u32, flags: ?*u32, accent: ?*u32) api.Status {
    if (available == null or flags == null or accent == null) return .invalid_argument;
    const get = lookupOptionalNativeSymbol(appearance.Getter, "getSystemAppearance");
    return appearance.get(get, available.?, flags.?, accent.?);
}

export fn electrobunSetSystemAppearanceChangeHandler(handler: ?appearance.Handler) api.Status {
    if (handler == null and !appearance.active()) return .ok;
    const set = lookupOptionalNativeSymbol(appearance.Setter, "setSystemAppearanceChangeHandler") orelse return .unavailable;
    return appearance.set(set, handler);
}

test "system appearance rejects missing outputs and no-op detach needs no native runtime" {
    var out: u32 = 0;
    try std.testing.expectEqual(.invalid_argument, electrobunGetSystemAppearance(null, &out, &out));
    try std.testing.expectEqual(.invalid_argument, electrobunGetSystemAppearance(&out, null, &out));
    try std.testing.expectEqual(.invalid_argument, electrobunGetSystemAppearance(&out, &out, null));
    try std.testing.expectEqual(.ok, electrobunSetSystemAppearanceChangeHandler(null));
}

const display_geometry = @import("display_geometry.zig");
const DisplayWake = *const fn () callconv(.c) void;
const DisplaySetter = *const fn (?DisplayWake) callconv(.c) u32;
const DisplayGetter = *const fn () callconv(.c) ?[*:0]const u8;
const DisplayRelease = *const fn ([*:0]const u8) callconv(.c) void;

// The native UI thread serializes replacement, dispatch and detach. Don't
// hold a Core lock across synchronous UI dispatch or callback re-entry.
var display_setter: std.atomic.Value(?DisplaySetter) = .init(null);

export fn electrobunSetDisplayChangeHandler(handler: ?DisplayWake) api.Status {
    const set = display_setter.load(.acquire) orelse blk: {
        if (handler == null) return .ok;
        const setter = lookupOptionalNativeSymbol(DisplaySetter, "setDisplayChangeHandler") orelse return .unavailable;
        display_setter.store(setter, .release);
        break :blk setter;
    };
    return switch (set(handler)) {
        0 => .ok,
        1 => .unavailable,
        9 => .closed,
        else => .failed,
    };
}

fn copyDisplayJSON(get: DisplayGetter, release: DisplayRelease, dst: []u8, length: *u32) api.Status {
    const text = get() orelse return .failed;
    defer release(text);
    const bytes = std.mem.span(text);
    if (bytes.len == 0 or bytes.len > 1 << 20) return .failed;
    length.* = @intCast(bytes.len);
    if (dst.len < bytes.len) return .buffer_too_small;
    @memcpy(dst[0..bytes.len], bytes);
    return .ok;
}

/// Each call takes its own snapshot. A display change can increase the length
/// between a probe and a retry. Release via the allocating library on all paths.
export fn electrobunCopyDisplayJSON(primary_only: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (primary_only > 1 or (dst == null and capacity != 0)) return .invalid_argument;
    const release = lookupOptionalNativeSymbol(DisplayRelease, "freeDisplayJSON") orelse return .unavailable;
    const get = (if (primary_only == 1)
        lookupOptionalNativeSymbol(DisplayGetter, "getPrimaryDisplay")
    else
        lookupOptionalNativeSymbol(DisplayGetter, "getAllDisplays")) orelse return .unavailable;
    return copyDisplayJSON(get, release, if (dst) |buf| buf[0..capacity] else &.{}, length);
}

export fn electrobunBestDisplay(
    displays: ?[*]const display_geometry.Display,
    count: u32,
    logical: ?*const display_geometry.Rect,
    out_index: ?*u32,
) api.Status {
    const index = out_index orelse return .invalid_argument;
    const rect = logical orelse return .invalid_argument;
    if (!rect.valid()) return .invalid_argument;
    if (count == 0) return .unavailable;
    const items = displays orelse return .invalid_argument;
    const best = display_geometry.bestDisplay(items[0..count], rect.*) orelse return .invalid_argument;
    index.* = @intCast(best);
    return .ok;
}

export fn electrobunLogicalToPhysical(
    display: ?*const display_geometry.Display,
    logical: ?*const display_geometry.Rect,
    pixels: ?*display_geometry.Rect,
) api.Status {
    const output = pixels orelse return .invalid_argument;
    if (display == null or logical == null) return .invalid_argument;
    output.* = display_geometry.logicalToPhysical(display.?.*, logical.?.*) orelse return .invalid_argument;
    return .ok;
}

export fn electrobunPhysicalToLogical(
    display: ?*const display_geometry.Display,
    pixels: ?*const display_geometry.Rect,
    logical: ?*display_geometry.Rect,
) api.Status {
    const output = logical orelse return .invalid_argument;
    if (display == null or pixels == null) return .invalid_argument;
    output.* = display_geometry.physicalToLogical(display.?.*, pixels.?.*) orelse return .invalid_argument;
    return .ok;
}

test "display callback detach is reentrant, optional and maps unknown statuses to failure" {
    const Native = struct {
        var callback: ?DisplayWake = null;
        var status: u32 = 0;
        fn set(handler: ?DisplayWake) callconv(.c) u32 {
            if (status == 0) callback = handler;
            return status;
        }
        fn detach() callconv(.c) void {
            _ = electrobunSetDisplayChangeHandler(null);
        }
    };
    const old = display_setter.swap(null, .acq_rel);
    defer display_setter.store(old, .release);
    try std.testing.expectEqual(.ok, electrobunSetDisplayChangeHandler(null));
    display_setter.store(Native.set, .release);
    try std.testing.expectEqual(.ok, electrobunSetDisplayChangeHandler(Native.detach));
    Native.callback.?();
    try std.testing.expect(Native.callback == null);
    Native.status = 1;
    try std.testing.expectEqual(.unavailable, electrobunSetDisplayChangeHandler(Native.detach));
    Native.status = 9;
    try std.testing.expectEqual(.closed, electrobunSetDisplayChangeHandler(Native.detach));
    Native.status = 42;
    try std.testing.expectEqual(.failed, electrobunSetDisplayChangeHandler(Native.detach));
}

test "display snapshots release native memory on probe, short buffer, copy and failure" {
    const Native = struct {
        var value: ?[*:0]const u8 = "[]";
        var releases: u32 = 0;
        fn get() callconv(.c) ?[*:0]const u8 {
            return value;
        }
        fn release(ptr: [*:0]const u8) callconv(.c) void {
            std.debug.assert(ptr == value.?);
            releases += 1;
        }
    };
    var dst: [16]u8 = @splat(0xff);
    var len: u32 = 0;
    try std.testing.expectEqual(.invalid_argument, electrobunCopyDisplayJSON(0, null, 1, &len));
    try std.testing.expectEqual(.invalid_argument, electrobunCopyDisplayJSON(2, null, 0, &len));
    try std.testing.expectEqual(.invalid_argument, electrobunCopyDisplayJSON(1, null, 0, null));
    try std.testing.expectEqual(.buffer_too_small, copyDisplayJSON(Native.get, Native.release, &.{}, &len));
    try std.testing.expectEqual(2, len);
    Native.value = "[{\"id\":0}]";
    try std.testing.expectEqual(.buffer_too_small, copyDisplayJSON(Native.get, Native.release, dst[0..len], &len));
    try std.testing.expectEqual(0xff, dst[0]);
    try std.testing.expectEqual(.ok, copyDisplayJSON(Native.get, Native.release, &dst, &len));
    try std.testing.expectEqualStrings("[{\"id\":0}]", dst[0..len]);
    try std.testing.expectEqual(0xff, dst[len]);
    Native.value = "";
    try std.testing.expectEqual(.failed, copyDisplayJSON(Native.get, Native.release, &dst, &len));
    Native.value = null;
    try std.testing.expectEqual(.failed, copyDisplayJSON(Native.get, Native.release, &dst, &len));
    try std.testing.expectEqual(4, Native.releases);
}

test "display geometry ABI accepts packed doubles and preserves input on error" {
    const t = std.testing;
    const Rect = display_geometry.Rect;
    const monitors = [_]f64{ 0, 0, 1280, 800, 1, 1, -1920, -500, 1920, 1080, 1.5, 0 };
    const bounds = [_]f64{ -1900, -480, 20, 30 };
    const input: *const Rect = @ptrCast(&bounds);
    const display: *const display_geometry.Display = @ptrCast(&monitors[6]);
    var index: u32 = 99;
    try t.expectEqual(.unavailable, electrobunBestDisplay(null, 0, input, &index));
    try t.expectEqual(.invalid_argument, electrobunBestDisplay(null, 1, input, &index));
    try t.expectEqual(99, index);
    try t.expectEqual(.ok, electrobunBestDisplay(@ptrCast(&monitors), 2, input, &index));
    try t.expectEqual(1, index);
    var output: Rect = undefined;
    try t.expectEqual(.ok, electrobunLogicalToPhysical(display, input, &output));
    try t.expectEqual(Rect{ .x = 30, .y = 30, .width = 30, .height = 45 }, output);
    try t.expectEqual(.ok, electrobunPhysicalToLogical(display, &output, &output));
    try t.expectEqual(input.*, output);
    try t.expectEqual(.invalid_argument, electrobunLogicalToPhysical(null, input, &output));
    try t.expectEqual(.invalid_argument, electrobunPhysicalToLogical(display, null, &output));
    try t.expectEqual(input.*, output);
}

export fn getPrimaryDisplay() ?[*:0]const u8 {
    clearLastError();
    const GetPrimaryDisplayFn = *const fn () callconv(.c) ?[*:0]const u8;
    const get_primary_display = lookupNativeSymbol(GetPrimaryDisplayFn, "getPrimaryDisplay") orelse return null;
    return get_primary_display();
}

export fn getAllDisplays() ?[*:0]const u8 {
    clearLastError();
    const GetAllDisplaysFn = *const fn () callconv(.c) ?[*:0]const u8;
    const get_all_displays = lookupNativeSymbol(GetAllDisplaysFn, "getAllDisplays") orelse return null;
    return get_all_displays();
}

export fn getCursorScreenPoint() ?[*:0]const u8 {
    clearLastError();
    const GetCursorScreenPointFn = *const fn () callconv(.c) ?[*:0]const u8;
    const get_cursor_screen_point = lookupNativeSymbol(
        GetCursorScreenPointFn,
        "getCursorScreenPoint",
    ) orelse return null;
    return get_cursor_screen_point();
}

export fn captureScreenRegion(
    x: f64,
    y: f64,
    width: u32,
    height: u32,
    out_rgba: ?[*]u8,
    out_len: u64,
) bool {
    const CaptureScreenRegionFn = *const fn (
        f64,
        f64,
        u32,
        u32,
        ?[*]u8,
        u64,
    ) callconv(.c) bool;
    const capture_screen_region = lookupNativeSymbol(
        CaptureScreenRegionFn,
        "captureScreenRegion",
    ) orelse return false;
    return capture_screen_region(x, y, width, height, out_rgba, out_len);
}

export fn getMouseButtons() u64 {
    const GetMouseButtonsFn = *const fn () callconv(.c) u64;
    const get_mouse_buttons = lookupNativeSymbol(GetMouseButtonsFn, "getMouseButtons") orelse return 0;
    return get_mouse_buttons();
}

var global_shortcut_handler = std.atomic.Value(?GlobalShortcutHandler).init(null);

fn globalShortcutTrampoline(accelerator: [*:0]const u8) callconv(.c) void {
    const handler = global_shortcut_handler.load(.acquire) orelse return;
    // A threadsafe JS callback queues only the pointer. Retain its bytes until
    // the runtime acknowledges consumption, even if the native menu/shortcut
    // is removed or its callback's stack has already unwound.
    const asynchronous = runtime_callbacks_async;
    const owned = prepareRuntimeCallbackPayload(std.mem.span(accelerator), asynchronous) orelse return;
    defer if (!asynchronous) allocator.free(owned);
    handler(owned.ptr);
}

export fn setGlobalShortcutCallback(callback: ?GlobalShortcutHandler) void {
    clearLastError();
    const SetGlobalShortcutCallbackFn = *const fn (?GlobalShortcutHandler) callconv(.c) void;
    const set_global_shortcut_callback = lookupNativeSymbol(
        SetGlobalShortcutCallbackFn,
        "setGlobalShortcutCallback",
    ) orelse return;
    global_shortcut_handler.store(callback, .release);
    set_global_shortcut_callback(if (callback != null) globalShortcutTrampoline else null);
}

export fn registerGlobalShortcut(accelerator: [*:0]const u8) bool {
    clearLastError();
    const RegisterGlobalShortcutFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const register_global_shortcut = lookupNativeSymbol(
        RegisterGlobalShortcutFn,
        "registerGlobalShortcut",
    ) orelse return false;
    return register_global_shortcut(accelerator);
}

export fn unregisterGlobalShortcut(accelerator: [*:0]const u8) bool {
    clearLastError();
    const UnregisterGlobalShortcutFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const unregister_global_shortcut = lookupNativeSymbol(
        UnregisterGlobalShortcutFn,
        "unregisterGlobalShortcut",
    ) orelse return false;
    return unregister_global_shortcut(accelerator);
}

export fn unregisterAllGlobalShortcuts() void {
    clearLastError();
    const UnregisterAllGlobalShortcutsFn = *const fn () callconv(.c) void;
    const unregister_all_global_shortcuts = lookupNativeSymbol(
        UnregisterAllGlobalShortcutsFn,
        "unregisterAllGlobalShortcuts",
    ) orelse return;
    unregister_all_global_shortcuts();
}

export fn isGlobalShortcutRegistered(accelerator: [*:0]const u8) bool {
    clearLastError();
    const IsGlobalShortcutRegisteredFn = *const fn ([*:0]const u8) callconv(.c) bool;
    const is_global_shortcut_registered = lookupNativeSymbol(
        IsGlobalShortcutRegisteredFn,
        "isGlobalShortcutRegistered",
    ) orelse return false;
    return is_global_shortcut_registered(accelerator);
}

const session_network = @import("session_network.zig");
var network_registry: session_network.Registry = .{};

export fn electrobunConfigureSessionNetwork(partition: ?[*:0]const u8, config: ?[*:0]const u8) api.Status {
    const install = lookupOptionalNativeSymbol(session_network.Install, "installSessionNetwork");
    return network_registry.configure(coreIo(), allocator, partition, config, install);
}

export fn electrobunReadSessionNetwork(partition: ?[*:0]const u8, dst: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    return network_registry.read(coreIo(), partition, dst, capacity, out_length);
}

export fn sessionGetCookies(
    partition_identifier: [*:0]const u8,
    filter_json: [*:0]const u8,
) ?[*:0]const u8 {
    clearLastError();
    if (!network_registry.use(coreIo(), partition_identifier, false)) return null;
    const SessionGetCookiesFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?[*:0]const u8;
    const session_get_cookies = lookupNativeSymbol(SessionGetCookiesFn, "sessionGetCookies") orelse return null;
    return session_get_cookies(partition_identifier, filter_json);
}

export fn sessionSetCookie(
    partition_identifier: [*:0]const u8,
    cookie_json: [*:0]const u8,
) bool {
    clearLastError();
    if (!network_registry.use(coreIo(), partition_identifier, false)) return false;
    const SessionSetCookieFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const session_set_cookie = lookupNativeSymbol(SessionSetCookieFn, "sessionSetCookie") orelse return false;
    return session_set_cookie(partition_identifier, cookie_json);
}

export fn sessionRemoveCookie(
    partition_identifier: [*:0]const u8,
    url: [*:0]const u8,
    cookie_name: [*:0]const u8,
) bool {
    clearLastError();
    if (!network_registry.use(coreIo(), partition_identifier, false)) return false;
    const SessionRemoveCookieFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) bool;
    const session_remove_cookie = lookupNativeSymbol(SessionRemoveCookieFn, "sessionRemoveCookie") orelse return false;
    return session_remove_cookie(partition_identifier, url, cookie_name);
}

export fn sessionClearCookies(partition_identifier: [*:0]const u8) void {
    clearLastError();
    if (!network_registry.use(coreIo(), partition_identifier, false)) return;
    const SessionClearCookiesFn = *const fn ([*:0]const u8) callconv(.c) void;
    const session_clear_cookies = lookupNativeSymbol(
        SessionClearCookiesFn,
        "sessionClearCookies",
    ) orelse return;
    session_clear_cookies(partition_identifier);
}

export fn sessionClearStorageData(
    partition_identifier: [*:0]const u8,
    storage_types_json: [*:0]const u8,
) void {
    clearLastError();
    if (!network_registry.use(coreIo(), partition_identifier, false)) return;
    const SessionClearStorageDataFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) void;
    const session_clear_storage_data = lookupNativeSymbol(
        SessionClearStorageDataFn,
        "sessionClearStorageData",
    ) orelse return;
    session_clear_storage_data(partition_identifier, storage_types_json);
}

const instances = @import("single_instance.zig");
const InstanceOwner = struct {
    mutex: synchronization.Mutex = .init,
    primary: ?*instances.Instance = null,
    terminal: bool = false,

    fn claim(self: *InstanceOwner, json: []const u8, primary: *u32) api.Status {
        primary.* = 0;
        if (json.len == 0 or json.len > launch.max_event) return .invalid_argument;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return .invalid_argument;
        if (value != .object) return .invalid_argument;
        const identifier = value.object.get("identifier") orelse return .invalid_argument;
        const channel = value.object.get("channel") orelse return .invalid_argument;
        const profile = value.object.get("profile") orelse std.json.Value{ .string = "" };
        const argv = value.object.get("argv") orelse return .invalid_argument;
        if (identifier != .string or channel != .string or profile != .string or argv != .array or argv.array.items.len > 4096)
            return .invalid_argument;
        const args = a.alloc([]const u8, argv.array.items.len) catch return .failed;
        for (argv.array.items, args) |arg, *out| {
            if (arg != .string) return .invalid_argument;
            out.* = arg.string;
        }
        const cwd = if (value.object.get("cwd")) |path| blk: {
            if (path != .string) return .invalid_argument;
            break :blk path.string;
        } else originalLaunchDirectory(a) catch return .failed;
        if (!std.fs.path.isAbsolute(cwd)) return .invalid_argument;

        self.mutex.lockUncancelable(coreIo());
        defer self.mutex.unlock(coreIo());
        if (self.terminal) return .closed;
        if (self.primary != null) return .invalid_argument;
        const instance = allocator.create(instances.Instance) catch return .failed;
        defer if (self.primary == null) allocator.destroy(instance);
        const forwarded = instance.electWithInitial(allocator, coreIo(), .{
            .identifier = identifier.string,
            .channel = channel.string,
            .profile = profile.string,
        }, args, cwd, receiveInstance, isAssociation(args) and args.len > 2) catch |err| return switch (err) {
            error.InvalidIdentity, error.InvalidArguments => .invalid_argument,
            else => .failed,
        };
        if (forwarded) |status| return status;
        self.primary = instance;
        primary.* = 1;
        return .ok;
    }

    fn stop(self: *InstanceOwner, terminal: bool) api.Status {
        // Never join the calling listener. Its wake callback must post
        // shutdown to the app thread, just like primary event handling.
        if (in_instance_callback) return .would_block;
        self.mutex.lockUncancelable(coreIo());
        defer self.mutex.unlock(coreIo());
        if (terminal) self.terminal = true;
        if (self.primary) |instance| {
            instance.stop();
            allocator.destroy(instance);
            self.primary = null;
        }
        return .ok;
    }
};

const launch_cwd_key = "ELECTROBUN_LAUNCH_CWD";
fn originalLaunchDirectory(a: std.mem.Allocator) ![]const u8 {
    if (builtin.os.tag == .windows) {
        if ((std.process.Environ{ .block = .global }).getAlloc(a, launch_cwd_key)) |path| return path else |_| {}
    } else if (std.c.getenv(launch_cwd_key)) |path| {
        return a.dupe(u8, std.mem.span(path));
    }
    return std.process.currentPathAlloc(coreIo(), a);
}

var instance_owner: InstanceOwner = .{};
threadlocal var in_instance_callback = false;
fn isAssociation(argv: []const []const u8) bool {
    return (builtin.os.tag == .windows or builtin.os.tag == .linux) and launch.marked(argv);
}

fn receiveInstance(argv: []const []const u8, cwd: []const u8) api.Status {
    in_instance_callback = true;
    defer in_instance_callback = false;
    if (isAssociation(argv) and argv.len > 2)
        return launch_events.associations(coreIo(), argv[2..], builtin.os.tag == .windows);
    return enqueueSecondInstance(if (isAssociation(argv)) &.{} else argv, cwd);
}

export fn electrobunClaimInstance(data: ?[*]const u8, len: u32, primary: ?*u32) api.Status {
    const out = primary orelse return .invalid_argument;
    out.* = 0;
    if (data == null or len > launch.max_event) return .invalid_argument;
    if (in_instance_callback) return .would_block;
    return instance_owner.claim(data.?[0..len], out);
}

export fn electrobunReleaseInstance() api.Status {
    return instance_owner.stop(false);
}

test "instance claims reject malformed inputs before opening a listener" {
    var role: u32 = 42;
    for ([_][]const u8{
        "null",                                                       "{}",                                                                       "{\"identifier\":[],\"channel\":\"dev\",\"argv\":[]}",
        "{\"identifier\":\"app\",\"channel\":\"dev\",\"argv\":[42]}", "{\"identifier\":\"app\",\"channel\":\"dev\",\"argv\":[],\"cwd\":\"../\"}",
    }) |bad| {
        try std.testing.expectEqual(.invalid_argument, electrobunClaimInstance(bad.ptr, @intCast(bad.len), &role));
        try std.testing.expectEqual(0, role);
    }
    try std.testing.expectEqual(.invalid_argument, electrobunClaimInstance(null, 1, &role));
    try std.testing.expectEqual(.ok, electrobunReleaseInstance());
}

var launch_events: launch.Queue = .{ .allocator = allocator };
var launch_bridge_mutex: synchronization.Mutex = .init;
var launch_bridge: enum { idle, attached, closed } = .idle;
const NativeURLSetter = *const fn (?URLOpenHandler) callconv(.c) void;

fn enqueueLaunchURL(url: []const u8) api.Status {
    return launch_events.openURL(coreIo(), url);
}

fn enqueueSecondInstance(argv: []const []const u8, cwd: []const u8) api.Status {
    return launch_events.secondInstance(coreIo(), argv, cwd);
}

fn nativeLaunchURL(url: [*:0]const u8) callconv(.c) void {
    // AppKit has no backpressure channel. Never log URLs or OAuth payloads.
    _ = enqueueLaunchURL(std.mem.span(url));
}

fn installLaunchBridge() api.Status {
    // Windows and Linux use the launcher's association arguments. Their
    // legacy native URL setters are stubs. AppKit buffers until registration.
    if (builtin.os.tag != .macos) return .ok;
    launch_bridge_mutex.lockUncancelable(coreIo());
    defer launch_bridge_mutex.unlock(coreIo());
    switch (launch_bridge) {
        .closed => return .closed,
        .attached => return .ok,
        .idle => {},
    }
    const set = lookupNativeSymbol(NativeURLSetter, "setURLOpenHandler") orelse return .unavailable;
    // Install before registering either consumer. The first native setter
    // can synchronously deliver cold opens, which only append to our FIFO.
    set(nativeLaunchURL);
    launch_bridge = .attached;
    return .ok;
}

fn shutdownLaunchEvents() void {
    _ = instance_owner.stop(true);
    launch_events.close(coreIo());
    if (builtin.os.tag == .macos) {
        launch_bridge_mutex.lockUncancelable(coreIo());
        const attached = launch_bridge == .attached;
        launch_bridge = .closed;
        launch_bridge_mutex.unlock(coreIo());
        if (attached) {
            if (lookupOptionalNativeSymbol(NativeURLSetter, "setURLOpenHandler")) |set| set(null);
        }
    }
}

export fn electrobunSetLaunchWakeHandler(handler: ?launch.Wake) api.Status {
    if (handler != null) {
        const status = installLaunchBridge();
        if (status != .ok) return status;
    }
    return launch_events.setWake(coreIo(), handler);
}

export fn electrobunReadLaunchEvent(bytes: ?[*]u8, capacity: u32, out_length: ?*u32) api.Status {
    const len = out_length orelse return .invalid_argument;
    if (bytes == null and capacity != 0) return .invalid_argument;
    return launch_events.read(coreIo(), if (bytes) |data| data[0..capacity] else &.{}, len);
}

export fn setURLOpenHandler(handler: ?URLOpenHandler) void {
    clearLastError();
    if (handler != null and installLaunchBridge() != .ok) {
        setLastError("URL delivery unavailable", .{});
        return;
    }
    if (launch_events.setLegacy(coreIo(), handler) != .ok)
        setLastError("Launch queue closed", .{});
}

export fn setAppReopenHandler(handler: ?AppReopenHandler) void {
    clearLastError();
    const SetAppReopenHandlerFn = *const fn (?AppReopenHandler) callconv(.c) void;
    const set_app_reopen_handler = lookupNativeSymbol(
        SetAppReopenHandlerFn,
        "setAppReopenHandler",
    ) orelse return;
    set_app_reopen_handler(handler);
}

export fn setQuitRequestedHandler(handler: ?QuitRequestedHandler) void {
    clearLastError();
    managed_quit_requested_handler = handler;
    const SetQuitRequestedHandlerFn = *const fn (?QuitRequestedHandler) callconv(.c) void;
    const set_quit_requested_handler = lookupNativeSymbol(
        SetQuitRequestedHandlerFn,
        "setQuitRequestedHandler",
    ) orelse return;
    set_quit_requested_handler(if (handler != null) managedQuitRequestedTrampoline else null);
}

export fn setExitOnLastWindowClosed(enabled: bool) void {
    clearLastError();
    exit_on_last_window_closed = enabled;
}

// The package builder stages this library beside the executable only when
// helpers are declared. Keep its code and all workers out of ordinary apps.
// Publish the complete immutable table once. Never unload under an FFI call.
const SidecarMethods = struct {
    Start: *const @TypeOf(electrobunSidecarStart),
    Read: *const @TypeOf(electrobunSidecarRead),
    Ready: *const @TypeOf(electrobunSidecarReady),
    Write: *const @TypeOf(electrobunSidecarWrite),
    CloseInput: *const @TypeOf(electrobunSidecarCloseInput),
    Wait: *const @TypeOf(electrobunSidecarWait),
    Cancel: *const @TypeOf(electrobunSidecarCancel),
    Release: *const @TypeOf(electrobunSidecarRelease),
    Shutdown: *const @TypeOf(electrobunSidecarShutdown),
};

const SidecarLoader = struct {
    mutex: synchronization.Mutex = .init,
    closed: bool = false,
    methods: SidecarMethods = undefined,
    started: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),

    fn get(self: *@This()) ?*const SidecarMethods {
        return if (self.ready.load(.acquire)) &self.methods else null;
    }

    fn load(self: *@This()) api.Status {
        self.mutex.lockUncancelable(coreIo());
        defer self.mutex.unlock(coreIo());
        if (self.closed) return .closed;
        if (self.get() != null) return .ok;

        const name = switch (builtin.os.tag) {
            .windows => "ElectrobunSidecars.dll",
            .macos => "libElectrobunSidecars.dylib",
            else => "libElectrobunSidecars.so",
        };
        const exe = std.process.executablePathAlloc(coreIo(), allocator) catch return .failed;
        defer allocator.free(exe);
        const dir = std.fs.path.dirname(exe) orelse return .failed;
        const path = std.fs.path.join(allocator, &.{ dir, name }) catch return .failed;
        defer allocator.free(path);
        var lib = CoreDynLib.open(path) catch return .unavailable;
        const info = @typeInfo(SidecarMethods).@"struct";
        inline for (info.field_names, info.field_types) |field, T| {
            @field(self.methods, field) = lib.lookup(T, "electrobunSidecar" ++ field) orelse {
                lib.close();
                return .unavailable;
            };
        }
        self.ready.store(true, .release);
        return .ok;
    }

    fn shutdown(self: *@This(), grace_ms: u32) api.Status {
        // Serialize with first launch and other exits. A racing force_exit
        // must not terminate this process halfway through child cleanup.
        self.mutex.lockUncancelable(coreIo());
        defer self.mutex.unlock(coreIo());
        if (self.closed) return .ok;
        self.closed = true;
        const methods = self.get() orelse return .ok;
        return methods.Shutdown(grace_ms);
    }
};

var sidecar_loader: SidecarLoader = .{};

export fn electrobunSidecarStart(request: ?[*]const u8, len: u32, id: ?*u64) api.Status {
    const out = id orelse return .invalid_argument;
    out.* = 0;
    if (request == null or len == 0 or len > 65536) return .invalid_argument;
    const status = sidecar_loader.load();
    if (status != .ok) return status;
    const result = sidecar_loader.methods.Start(request, len, out);
    if (result == .ok) sidecar_loader.started.store(true, .release);
    return result;
}

export fn electrobunSidecarReady(id: u64, stream: u32) api.Status {
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Ready(id, stream);
}

export fn electrobunSidecarRead(id: u64, output: u32, dst: ?[*]u8, len: u32, used: ?*u32) api.Status {
    const count = used orelse return .invalid_argument;
    count.* = 0;
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Read(id, output, dst, len, count);
}

export fn electrobunSidecarWrite(id: u64, src: ?[*]const u8, len: u32, used: ?*u32) api.Status {
    const count = used orelse return .invalid_argument;
    count.* = 0;
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Write(id, src, len, count);
}

export fn electrobunSidecarWait(id: u64, timeout_ms: u32, kind: ?*u32, code: ?*u32) api.Status {
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Wait(id, timeout_ms, kind, code);
}

export fn electrobunSidecarCloseInput(id: u64) api.Status {
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.CloseInput(id);
}

export fn electrobunSidecarCancel(id: u64) api.Status {
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Cancel(id);
}

export fn electrobunSidecarRelease(id: u64) api.Status {
    const methods = sidecar_loader.get() orelse return .invalid_handle;
    return methods.Release(id);
}

export fn electrobunSidecarShutdown(grace_ms: u32) api.Status {
    return sidecar_loader.shutdown(@min(grace_ms, 5000));
}

test "sidecar shutdown is terminal and never loads a helper library" {
    var loader: SidecarLoader = .{};
    try std.testing.expectEqual(api.Status.ok, loader.shutdown(5000));
    try std.testing.expectEqual(api.Status.ok, loader.shutdown(0));
    try std.testing.expectEqual(api.Status.closed, loader.load());
    try std.testing.expect(loader.get() == null);
}

const RelaunchPhase = enum(u8) { idle, publishing, committed };
var relaunch_phase: std.atomic.Value(RelaunchPhase) = .init(.idle);
const RelaunchStop = *const fn () callconv(.c) void;

/// Only the trusted main process may call this, after its normal quit veto
/// checks. Failure does not begin teardown. Success takes the ordinary exit path.
export fn electrobunRelaunchApproved(json: ?[*]const u8, len: u32) api.Status {
    if (json == null or len == 0 or len > relaunch.max_bytes) return .invalid_argument;
    if (relaunch_phase.cmpxchgStrong(.idle, .publishing, .acq_rel, .acquire) != null) return .would_block;
    defer _ = relaunch_phase.cmpxchgStrong(.publishing, .idle, .release, .monotonic);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ticket = if (builtin.os.tag == .windows)
        (std.process.Environ{ .block = .global }).getAlloc(a, relaunch.key) catch return .unavailable
    else
        std.mem.span(std.c.getenv(relaunch.key) orelse return .unavailable);
    if (!ensureNativeWrapperLoaded()) return .unavailable;
    const stop = if (in_native_event_loop)
        lookupNativeSymbol(RelaunchStop, "stopEventLoop") orelse return .unavailable
    else
        null;
    relaunch.publish(a, coreIo(), ticket, json.?[0..len]) catch |err| return switch (err) {
        error.InvalidTicket, error.NoMailbox => .unavailable,
        error.OutOfMemory => .failed,
        else => .invalid_argument,
    };
    if (stop != null) {
        shutdownHostMessageWake();
        shutdownPower();
        _ = setNotificationHandler(null);
        _ = electrobunSetSystemAppearanceChangeHandler(null);
        _ = electrobunSetDisplayChangeHandler(null);
    }
    return commitRelaunch(stop);
}

fn commitRelaunch(stop: ?RelaunchStop) api.Status {
    relaunch_phase.store(.committed, .release);
    if (stop) |stop_loop| {
        // A desktop callback (notably Spark) must unwind so the loop can
        // execute its queued stop. run_main_thread owns teardown and exit.
        stop_loop();
        return .ok;
    }
    quitGracefully(relaunch.exit_code, 5000);
    return .failed;
}

test "desktop relaunch returns to the event loop with the reserved code and rejects reentry" {
    const Loop = struct {
        var code: c_int = 0;
        var nested: api.Status = .ok;
        fn stop() callconv(.c) void {
            code = mainThreadExitCode(0);
            nested = electrobunRelaunchApproved("[]", 2);
        }
    };
    defer relaunch_phase.store(.idle, .release);
    defer pending_graceful_exit_code.store(no_pending_exit_code, .release);
    try std.testing.expectEqual(api.Status.ok, commitRelaunch(Loop.stop));
    try std.testing.expectEqual(@as(c_int, relaunch.exit_code), Loop.code);
    try std.testing.expectEqual(api.Status.would_block, Loop.nested);
    pending_graceful_exit_code.store(1, .release);
    try std.testing.expectEqual(@as(c_int, relaunch.exit_code), mainThreadExitCode(0));
    try std.testing.expectEqual(@as(c_int, relaunch.exit_code), preserveRelaunchCode(3));
}

export fn quitGracefully(code: c_int, timeout_ms: c_int) void {
    shutdownHostMessageWake();
    shutdownPower();
    shutdownFileDrags();
    shutdownSaveAs();
    shutdownWebviewOutputs();
    shutdownWebviewEvents();
    shutdownLaunchEvents();
    _ = electrobunSidecarShutdown(@intCast(std.math.clamp(timeout_ms, 0, 500)));
    updaterShutdown();
    insightsShutdown();
    clearLastError();
    pending_graceful_exit_code.store(code, .release);
    // Detach while the UI loop is still running; native registration is UI-owned.
    _ = setNotificationHandler(null);
    _ = electrobunSetSystemAppearanceChangeHandler(null);
    _ = electrobunSetDisplayChangeHandler(null);

    const StopEventLoopFn = *const fn () callconv(.c) void;
    const WaitForShutdownCompleteFn = *const fn (c_int) callconv(.c) void;

    if (lookupNativeSymbol(StopEventLoopFn, "stopEventLoop")) |stop_event_loop| {
        stop_event_loop();
    }

    if (lookupNativeSymbol(WaitForShutdownCompleteFn, "waitForShutdownComplete")) |wait_for_shutdown_complete| {
        wait_for_shutdown_complete(timeout_ms);
    }

    clearPendingRuntimeCallbackPayloads();

    if (ensureNativeWrapperLoaded()) {
        native_wrapper_state.force_exit(preserveRelaunchCode(code));
    }
}

export fn stopEventLoop() void {
    shutdownHostMessageWake();
    shutdownPower();
    shutdownFileDrags();
    shutdownSaveAs();
    _ = electrobunSetSystemAppearanceChangeHandler(null);
    _ = electrobunSetDisplayChangeHandler(null);
    clearLastError();
    const StopEventLoopFn = *const fn () callconv(.c) void;
    const stop_event_loop = lookupNativeSymbol(StopEventLoopFn, "stopEventLoop") orelse return;
    stop_event_loop();
}

export fn waitForShutdownComplete(timeout_ms: c_int) void {
    clearLastError();
    const WaitForShutdownCompleteFn = *const fn (c_int) callconv(.c) void;
    const wait_for_shutdown_complete = lookupNativeSymbol(
        WaitForShutdownCompleteFn,
        "waitForShutdownComplete",
    ) orelse return;
    wait_for_shutdown_complete(timeout_ms);
}

// The caller is already committed to forced process exit. A stuck event
// loop can block UI-owned cancellation forever, so finish supervision
// before dispatching any UI work. Keep ordinary teardown for apps that
// have never successfully launched a helper.
fn forceExitAfterSidecars(loader: *SidecarLoader, code: c_int, exit: ?ForceExitFn) bool {
    _ = loader.shutdown(0);
    if (!loader.started.load(.acquire)) return false;
    const terminate = exit orelse return false;
    terminate(preserveRelaunchCode(code));
    return true;
}

test "forced exit joins sidecars before native termination and skips UI waits only after launch" {
    const t = std.testing;
    const Mock = struct {
        var grace: ?u32 = null;
        var calls: usize = 0;
        var code: ?c_int = null;
        fn shutdown(ms: u32) callconv(.c) api.Status {
            calls += 1;
            grace = ms;
            return .ok;
        }
        fn terminate(value: c_int) callconv(.c) void {
            if (grace != null) code = value;
        }
    };
    var absent: SidecarLoader = .{};
    try t.expect(!forceExitAfterSidecars(&absent, 7, Mock.terminate));
    try t.expectEqual(api.Status.closed, absent.load());
    try t.expect(Mock.code == null and Mock.grace == null);

    var active: SidecarLoader = .{};
    active.methods.Shutdown = Mock.shutdown;
    active.ready.store(true, .release);
    active.started.store(true, .release);
    try t.expect(forceExitAfterSidecars(&active, 7, Mock.terminate));
    try t.expectEqual(@as(?u32, 0), Mock.grace);
    try t.expectEqual(@as(?c_int, 7), Mock.code);
    try t.expectEqual(api.Status.ok, active.shutdown(500));
    try t.expectEqual(@as(usize, 1), Mock.calls);
}

export fn forceExit(code: c_int) void {
    const exit = if (native_wrapper_loaded.load(.acquire)) native_wrapper_state.force_exit else null;
    if (forceExitAfterSidecars(&sidecar_loader, code, exit)) return;
    shutdownHostMessageWake();
    shutdownPower();
    shutdownFileDrags();
    shutdownSaveAs();
    shutdownWebviewOutputs();
    shutdownWebviewEvents();
    shutdownLaunchEvents();
    updaterShutdown();
    insightsShutdown();
    clearLastError();
    if (!ensureNativeWrapperLoaded()) {
        return;
    }
    native_wrapper_state.force_exit(preserveRelaunchCode(code));
}

export fn wgpuCreateSurfaceForView(instance: ?*anyopaque, view_ptr: ?*anyopaque) ?*anyopaque {
    clearLastError();
    const WgpuCreateSurfaceForViewFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const wgpu_create_surface_for_view = lookupNativeSymbol(
        WgpuCreateSurfaceForViewFn,
        "wgpuCreateSurfaceForView",
    ) orelse return null;
    return wgpu_create_surface_for_view(instance, view_ptr);
}

export fn wgpuReleaseSurfaceForView(surface_ptr: ?*anyopaque) bool {
    clearLastError();
    const WgpuReleaseSurfaceForViewFn = *const fn (?*anyopaque) callconv(.c) void;
    const wgpu_release_surface_for_view = lookupOptionalNativeSymbol(
        WgpuReleaseSurfaceForViewFn,
        "wgpuReleaseSurfaceForView",
    ) orelse return false;
    wgpu_release_surface_for_view(surface_ptr);
    return true;
}

export fn wgpuCreateAdapterDeviceMainThread(
    instance_ptr: ?*anyopaque,
    surface_ptr: ?*anyopaque,
    out_adapter_device: ?*anyopaque,
) void {
    clearLastError();
    const WgpuCreateAdapterDeviceMainThreadFn = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void;
    const wgpu_create_adapter_device_main_thread = lookupNativeSymbol(
        WgpuCreateAdapterDeviceMainThreadFn,
        "wgpuCreateAdapterDeviceMainThread",
    ) orelse return;
    wgpu_create_adapter_device_main_thread(instance_ptr, surface_ptr, out_adapter_device);
}

export fn wgpuSurfaceConfigureMainThread(surface_ptr: ?*anyopaque, config_ptr: ?*anyopaque) void {
    clearLastError();
    const WgpuSurfaceConfigureMainThreadFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;
    const wgpu_surface_configure_main_thread = lookupNativeSymbol(
        WgpuSurfaceConfigureMainThreadFn,
        "wgpuSurfaceConfigureMainThread",
    ) orelse return;
    wgpu_surface_configure_main_thread(surface_ptr, config_ptr);
}

export fn wgpuSurfaceCapabilitiesFreeMembersShim(capabilities_ptr: ?*anyopaque) void {
    clearLastError();
    const WgpuSurfaceCapabilitiesFreeMembersShimFn = *const fn (?*anyopaque) callconv(.c) void;
    const wgpu_surface_capabilities_free_members = lookupNativeSymbol(
        WgpuSurfaceCapabilitiesFreeMembersShimFn,
        "wgpuSurfaceCapabilitiesFreeMembersShim",
    ) orelse return;
    wgpu_surface_capabilities_free_members(capabilities_ptr);
}

export fn wgpuSurfaceGetCurrentTextureMainThread(surface_ptr: ?*anyopaque, surface_texture_ptr: ?*anyopaque) void {
    clearLastError();
    const WgpuSurfaceGetCurrentTextureMainThreadFn = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;
    const wgpu_surface_get_current_texture_main_thread = lookupNativeSymbol(
        WgpuSurfaceGetCurrentTextureMainThreadFn,
        "wgpuSurfaceGetCurrentTextureMainThread",
    ) orelse return;
    wgpu_surface_get_current_texture_main_thread(surface_ptr, surface_texture_ptr);
}

export fn wgpuSurfacePresentMainThread(surface_ptr: ?*anyopaque) i32 {
    clearLastError();
    const WgpuSurfacePresentMainThreadFn = *const fn (?*anyopaque) callconv(.c) i32;
    const wgpu_surface_present_main_thread = lookupNativeSymbol(
        WgpuSurfacePresentMainThreadFn,
        "wgpuSurfacePresentMainThread",
    ) orelse return -1;
    return wgpu_surface_present_main_thread(surface_ptr);
}

test "native webview callbacks tolerate omitted listeners without changing application policy" {
    const Probe = struct {
        var event_count: usize = 0;

        fn deny(_: u32, _: [*:0]const u8) callconv(.c) u32 {
            return 0;
        }

        fn event(_: u32, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
            event_count += 1;
        }
    };
    inline for (.{ .macos, .linux, .windows }) |os| {
        const omitted = NativeWebviewCallbacks.init(os, null, null);
        try std.testing.expectEqual(1, omitted.navigation(7, "about:blank"));
        if (os == .macos) {
            const event = omitted.event orelse return error.MissingNativeEventCallback;
            event(7, "will-navigate", "{}");
            event(7, "did-navigate", "about:blank");
        } else try std.testing.expect(omitted.event == null);
        omitted.event_bridge(0, "no listener");

        const partial = NativeWebviewCallbacks.init(os, Probe.deny, null);
        try std.testing.expectEqual(0, partial.navigation(7, "about:blank"));
        try std.testing.expectEqual(omitted.event, partial.event);
        const explicit = NativeWebviewCallbacks.init(os, null, Probe.event);
        try std.testing.expectEqual(@as(?WebviewEventHandler, Probe.event), explicit.event);
        Probe.event_count = 0;
        explicit.event.?(7, "did-navigate", "about:blank");
        try std.testing.expectEqual(1, Probe.event_count);
    }
}

test "event bridge requires the native sender identity" {
    try std.testing.expect(isValidEventBridgeMessage(
        17,
        "{\"id\":\"webviewEvent\",\"type\":\"message\",\"payload\":{\"id\":17,\"eventName\":\"host-message\",\"detail\":\"{\\\"message\\\":\\\"hello\\\"}\"}}",
    ));
    try std.testing.expect(!isValidEventBridgeMessage(
        17,
        "{\"id\":\"webviewEvent\",\"type\":\"message\",\"payload\":{\"id\":99,\"eventName\":\"host-message\",\"detail\":\"spoofed\"}}",
    ));
    try std.testing.expect(!isValidEventBridgeMessage(
        17,
        "{\"id\":\"webviewEvent\",\"type\":\"message\",\"payload\":{\"id\":17,\"eventName\":42,\"detail\":\"invalid\"}}",
    ));
}

test "native keyboard focus transitions are reserved on the page event bridge" {
    try std.testing.expect(acceptsPageEventName("host-message"));
    for ([_][]const u8{ "webview-focus", "webview-blur", "name\x00suffix" }) |name| {
        try std.testing.expect(!acceptsPageEventName(name));
        const message = try std.json.Stringify.valueAlloc(std.testing.allocator, .{
            .id = "webviewEvent",
            .type = "message",
            .payload = .{ .id = 17, .eventName = name, .detail = "" },
        }, .{});
        defer std.testing.allocator.free(message);
        try std.testing.expect(!isValidEventBridgeMessage(17, message));
    }
}

test "host webview JSON events encode detail as data" {
    const js = buildHostWebviewEventJavascript(
        7,
        "host-message",
        "null); globalThis.pwned = \"yes\"; //",
    ) orelse return error.OutOfMemory;
    defer allocator.free(js);

    try std.testing.expect(std.mem.indexOf(
        u8,
        js,
        "JSON.parse(\"null); globalThis.pwned = \\\"yes\\\"; //\")",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        js,
        "catch { return \"null); globalThis.pwned = \\\"yes\\\"; //\"; }",
    ) != null);
}

var captured_runtime_callback_payload: ?[*:0]const u8 = null;

fn captureRuntimeCallbackPayload(_: u32, payload: [*:0]const u8) callconv(.c) void {
    captured_runtime_callback_payload = payload;
}

test "notification callback owns metadata until runtime releases it" {
    clearPendingRuntimeCallbackPayloads();
    const previous_mode = runtime_callbacks_async;
    runtime_callbacks_async = true;
    notification_handler = captureRuntimeCallbackPayload;
    defer {
        notification_handler = null;
        captured_runtime_callback_payload = null;
        runtime_callbacks_async = previous_mode;
        clearPendingRuntimeCallbackPayloads();
    }
    var source = "{\"id\":\"report\",\"data\":{\"job\":384}}".*;
    const expected = source;
    nativeNotificationTrampoline(&source);
    @memset(source[0..source.len], 'x');
    const payload = captured_runtime_callback_payload orelse return error.MissingNotificationPayload;
    try std.testing.expectEqualStrings(&expected, std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expect(!releaseRuntimeCallbackPayload(payload));
}

test "menu callback owns action bytes across menu removal and delayed consumption" {
    clearPendingRuntimeCallbackPayloads();
    const previous_mode = runtime_callbacks_async;
    runtime_callbacks_async = true;
    defer {
        runtime_callbacks_async = previous_mode;
        clearPendingRuntimeCallbackPayloads();
        captured_runtime_callback_payload = null;
    }
    var source = "open-document|dock-payload-392".*;
    runtimeMenuCallbackDispatcher(captureRuntimeCallbackPayload, 0, &source);
    // The native target and its NSString may disappear before Bun drains its
    // threadsafe callback queue, including after setMenu(null).
    @memset(source[0..source.len], 'x');
    const payload = captured_runtime_callback_payload orelse return error.MissingDockPayload;
    try std.testing.expectEqualStrings("open-document|dock-payload-392", std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expect(!releaseRuntimeCallbackPayload(payload));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
    captured_runtime_callback_payload = null;
    runtimeMenuCallbackDispatcher(null, 0, "ignored after detach");
    try std.testing.expect(captured_runtime_callback_payload == null);
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "menu callback mode switches preserve the in-flight payload ownership" {
    const Capture = struct {
        fn switchToSync(_: u32, payload: [*:0]const u8) callconv(.c) void {
            captured_runtime_callback_payload = payload;
            setRuntimeCallbacksAsync(false);
        }
        var synchronous_received = false;
        fn switchToAsync(id: u32, payload: [*:0]const u8) callconv(.c) void {
            synchronous_received = id == 392 and std.mem.eql(u8, std.mem.span(payload), "sync Dock command");
            setRuntimeCallbacksAsync(true);
        }
    };
    clearPendingRuntimeCallbackPayloads();
    const previous_mode = runtime_callbacks_async;
    defer {
        runtime_callbacks_async = previous_mode;
        clearPendingRuntimeCallbackPayloads();
        captured_runtime_callback_payload = null;
    }
    runtime_callbacks_async = true;
    runtimeMenuCallbackDispatcher(Capture.switchToSync, 0, "async Dock command");
    const payload = captured_runtime_callback_payload orelse return error.MissingDockPayload;
    try std.testing.expect(!runtime_callbacks_async);
    try std.testing.expectEqualStrings("async Dock command", std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());

    Capture.synchronous_received = false;
    runtimeMenuCallbackDispatcher(Capture.switchToAsync, 392, "sync Dock command");
    try std.testing.expect(Capture.synchronous_received);
    try std.testing.expect(runtime_callbacks_async);
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "menu dispatcher retains the original handler for every queued owner" {
    const Capture = struct {
        var original: ?[*:0]const u8 = null;
        var replacement: ?[*:0]const u8 = null;
        var original_id: u32 = 0;
        var replacement_id: u32 = 0;
        fn first(id: u32, payload: [*:0]const u8) callconv(.c) void {
            original_id = id;
            original = payload;
        }
        fn second(id: u32, payload: [*:0]const u8) callconv(.c) void {
            replacement_id = id;
            replacement = payload;
        }
    };
    clearPendingRuntimeCallbackPayloads();
    const previous_mode = runtime_callbacks_async;
    runtime_callbacks_async = true;
    defer {
        runtime_callbacks_async = previous_mode;
        clearPendingRuntimeCallbackPayloads();
        Capture.original = null;
        Capture.replacement = null;
    }
    // An open old popup can finish after its owner installs another menu.
    // Delivery must use that popup's retained handler, not the latest handler.
    var old_action = "old popup selection".*;
    var new_action = "new menu selection".*;
    runtimeMenuCallbackDispatcher(Capture.second, 22, &new_action);
    runtimeMenuCallbackDispatcher(Capture.first, 11, &old_action);
    @memset(old_action[0..old_action.len], 'x');
    @memset(new_action[0..new_action.len], 'x');
    const original = Capture.original orelse return error.MissingOriginalMenuPayload;
    const replacement = Capture.replacement orelse return error.MissingReplacementMenuPayload;
    try std.testing.expectEqual(11, Capture.original_id);
    try std.testing.expectEqual(22, Capture.replacement_id);
    try std.testing.expectEqualStrings("old popup selection", std.mem.span(original));
    try std.testing.expectEqualStrings("new menu selection", std.mem.span(replacement));
    try std.testing.expect(releaseRuntimeCallbackPayload(original));
    try std.testing.expect(releaseRuntimeCallbackPayload(replacement));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "asynchronous runtime bridge payloads require explicit release" {
    clearPendingRuntimeCallbackPayloads();
    runtime_callbacks_async = true;
    defer {
        runtime_callbacks_async = false;
        clearPendingRuntimeCallbackPayloads();
        captured_runtime_callback_payload = null;
    }

    dispatchRuntimePostMessage(captureRuntimeCallbackPayload, 7, "owned payload");
    const payload = captured_runtime_callback_payload orelse return error.MissingPayload;

    try std.testing.expectEqualStrings("owned payload", std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expect(!releaseRuntimeCallbackPayload(payload));
}

fn captureShortcutPayload(payload: [*:0]const u8) callconv(.c) void {
    captured_runtime_callback_payload = payload;
}

test "global shortcut callback owns bytes until delayed runtime consumption" {
    clearPendingRuntimeCallbackPayloads();
    runtime_callbacks_async = true;
    global_shortcut_handler.store(captureShortcutPayload, .release);
    defer {
        runtime_callbacks_async = false;
        global_shortcut_handler.store(null, .release);
        clearPendingRuntimeCallbackPayloads();
        captured_runtime_callback_payload = null;
    }
    var native_buffer = "Control+Option+Shift+F18".*;
    globalShortcutTrampoline(&native_buffer);
    // Simulate native callback return/unregister before Bun services its queue.
    @memset(native_buffer[0..native_buffer.len], 'x');
    global_shortcut_handler.store(null, .release);
    const payload = captured_runtime_callback_payload orelse return error.MissingPayload;
    try std.testing.expectEqualStrings("Control+Option+Shift+F18", std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expect(!releaseRuntimeCallbackPayload(payload));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "callback mode changes do not change ownership of an in-flight payload" {
    const Capture = struct {
        fn switchToSync(_: u32, payload: [*:0]const u8) callconv(.c) void {
            captured_runtime_callback_payload = payload;
            setRuntimeCallbacksAsync(false);
        }
    };
    clearPendingRuntimeCallbackPayloads();
    runtime_callbacks_async = true;
    defer {
        runtime_callbacks_async = false;
        clearPendingRuntimeCallbackPayloads();
        captured_runtime_callback_payload = null;
    }
    dispatchRuntimePostMessage(Capture.switchToSync, 0, "ownership survives mode switch");
    const payload = captured_runtime_callback_payload orelse return error.MissingPayload;
    try std.testing.expectEqualStrings("ownership survives mode switch", std.mem.span(payload));
    try std.testing.expect(releaseRuntimeCallbackPayload(payload));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "contended host queue preserves every producer's message order" {
    const Producer = struct {
        const count = 10_000;
        fn run(id: u32) void {
            for (0..count) |sequence| {
                var buffer: [32]u8 = undefined;
                const message = std.fmt.bufPrintSentinel(&buffer, "{d}", .{sequence}, 0) catch unreachable;
                hostBridgeQueueTrampoline(id, message.ptr);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads, 0..) |*thread, id| {
        thread.* = try std.Thread.spawn(.{}, Producer.run, .{@as(u32, @intCast(id))});
        started += 1;
    }
    var received: [4]usize = @splat(0);
    var total: usize = 0;
    while (total < threads.len * Producer.count) {
        var id: u32 = undefined;
        if (popNextQueuedHostMessage(&id)) |message| {
            defer freeCoreString(message);
            try std.testing.expect(id < received.len);
            const sequence = try std.fmt.parseInt(usize, std.mem.span(message), 10);
            try std.testing.expectEqual(received[id], sequence);
            received[id] += 1;
            total += 1;
        } else {
            std.atomic.spinLoopHint();
        }
    }
    for (received) |count| try std.testing.expectEqual(Producer.count, count);
    var id: u32 = undefined;
    try std.testing.expect(popNextQueuedHostMessage(&id) == null);
}

test "contended asynchronous callbacks release their owned payloads" {
    const Callbacks = struct {
        var received: std.atomic.Value(usize) = .init(0);
        var failed: std.atomic.Value(bool) = .init(false);
        fn consume(id: u32, payload: [*:0]const u8) callconv(.c) void {
            if (id != 7 or !std.mem.eql(u8, std.mem.span(payload), "owned concurrent payload")) {
                failed.store(true, .monotonic);
            }
            if (!releaseRuntimeCallbackPayload(payload)) failed.store(true, .monotonic);
            _ = received.fetchAdd(1, .monotonic);
        }
        fn produce() void {
            for (0..10_000) |_| dispatchRuntimePostMessage(consume, 7, "owned concurrent payload");
        }
    };
    clearPendingRuntimeCallbackPayloads();
    runtime_callbacks_async = true;
    defer {
        runtime_callbacks_async = false;
        clearPendingRuntimeCallbackPayloads();
    }
    Callbacks.received.store(0, .monotonic);
    Callbacks.failed.store(false, .monotonic);
    {
        var threads: [4]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Callbacks.produce, .{});
            started += 1;
        }
    }
    try std.testing.expect(!Callbacks.failed.load(.monotonic));
    try std.testing.expectEqual(40_000, Callbacks.received.load(.monotonic));
    try std.testing.expectEqual(0, pending_runtime_callback_payloads.count());
}

test "FFI errors are borrowed on the calling thread only" {
    defer clearLastError();
    setLastError("caller {d}", .{42});
    const borrowed = electrobun_core_last_error();
    const Worker = struct {
        fn run() void {
            std.debug.assert(electrobun_core_last_error()[0] == 0);
            setLastError("worker", .{});
            clearLastError();
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    try std.testing.expectEqualStrings("caller 42", std.mem.span(borrowed));
    try std.testing.expectEqualStrings("caller 42", std.mem.span(electrobun_core_last_error()));
    const oversized: [4096]u8 = @splat('x');
    setLastError("{s}", .{&oversized});
    try std.testing.expectEqualStrings("Electrobun Core error (message too long)", std.mem.span(electrobun_core_last_error()));
    clearLastError();
    try std.testing.expectEqualStrings("", std.mem.span(electrobun_core_last_error()));
}

test "native image tray ownership survives public release, failed replacement and hidden tray updates" {
    const t = std.testing;
    const Fake = struct {
        fn set(_: *anyopaque, data: [*]const u8, w: u32, h: u32, scale: u32, template: u32) callconv(.c) u32 {
            if (w != 1 or h != 1 or scale != 2000 or template != 1 or data[0] != 7) return 4;
            return 0;
        }
    };
    const previous = tray_registry;
    tray_registry = .init(t.allocator);
    defer {
        tray_registry.deinit();
        tray_registry = previous;
    }
    const initial = images.live;
    try tray_registry.put(99, .{
        .title = try dupeZ("Test"),
        .image = try dupeZ(""),
        .menu_config = null,
        .visible = false,
        .ptr = null,
        .handler = null,
        .is_template = true,
        .width = 0,
        .height = 0,
    });
    defer removeTray(99);
    const state = tray_registry.getPtr(99).?;
    var first: u32 = 0;
    var second: u32 = 0;
    try t.expectEqual(api.Status.ok, electrobunImageCreate(&.{ 7, 0, 0, 255 }, 4, 1, 1, 2000, &first));
    try t.expectEqual(api.Status.ok, electrobunImageCreate(&.{ 9, 0, 0, 255 }, 4, 1, 1, 2000, &second));
    try t.expectEqual(api.Status.invalid_handle, electrobunSetTrayNativeImage(999, first));
    try t.expectEqual(api.Status.unavailable, setTrayNativeImage(state, first, null));
    try t.expectEqual(api.Status.ok, setTrayNativeImage(state, first, Fake.set));
    try t.expectEqual(api.Status.ok, electrobunImageRelease(first));
    try t.expectEqual(api.Status.invalid_handle, setTrayNativeImage(state, first, Fake.set));
    {
        state.ptr = state;
        defer state.ptr = null;
        try t.expectEqual(api.Status.failed, setTrayNativeImage(state, second, Fake.set));
        try t.expectEqual(api.Status.ok, state.native_image.?.apply(state.ptr.?, true, Fake.set));
    }
    try t.expectEqual(api.Status.ok, electrobunImageRelease(second));
    try t.expectEqual(initial + 4, images.live);
    setTrayImage(99, "restore.png");
    try t.expectEqual(initial, images.live);
    try t.expect(state.native_image == null);
}

test "tray replacement rejects stale IDs and preserves a valid menu after bad input" {
    defer clearLastError();
    const previous = tray_registry;
    tray_registry = .init(std.testing.allocator);
    defer {
        tray_registry.deinit();
        tray_registry = previous;
    }
    setTrayImage(1, "missing.png");
    try std.testing.expectEqualStrings("Tray 1 not found", std.mem.span(electrobun_core_last_error()));
    setTrayMenu(1, "[]");
    try std.testing.expectEqualStrings("Tray 1 not found", std.mem.span(electrobun_core_last_error()));
    try tray_registry.put(1, .{
        .title = try dupeZ("Test"),
        .image = try dupeZ(""),
        .menu_config = null,
        .visible = false,
        .ptr = null,
        .handler = null,
        .is_template = false,
        .width = 0,
        .height = 0,
    });
    defer removeTray(1);
    const good = "[{\"label\":\"Open\",\"submenu\":[]}]";
    setTrayMenu(1, good);
    try std.testing.expectEqualStrings("", std.mem.span(electrobun_core_last_error()));
    for ([_][*:0]const u8{ "{", "{}", "[1]", "[{\"submenu\":[1]}]", "[{\"tooltip\":1}]", "[{\"modifierMask\":false}]" }) |bad| {
        setTrayMenu(1, bad);
        try std.testing.expect(electrobun_core_last_error()[0] != 0);
        try std.testing.expectEqualStrings(good, tray_registry.get(1).?.menu_config.?);
    }
}

test "tray extensions reject stale handles and invalid input without changing hidden menus" {
    const t = std.testing;
    const id = 197;
    const before = display_geometry.Rect{ .x = 2, .y = 3, .width = 4, .height = 5 };
    var bounds = before;
    try t.expectEqual(.invalid_handle, electrobunSetTrayClickHandler(id, null));
    try t.expectEqual(.invalid_handle, electrobunSetTrayMenuTrigger(id, 3));
    try t.expectEqual(.invalid_handle, electrobunSetTrayTooltip(id, ""));
    try t.expectEqual(.invalid_handle, electrobunGetTrayBounds(id, &bounds));
    try t.expectEqual(.invalid_handle, electrobunGetTrayPopupBounds(id, 1, 2, 0, &bounds));
    const previous = tray_registry;
    tray_registry = .init(t.allocator);
    defer {
        tray_registry.deinit();
        tray_registry = previous;
    }
    try tray_registry.put(id, .{
        .title = try dupeZ("T"),
        .image = try dupeZ(""),
        .menu_config = try dupeZ("[]"),
        .is_template = false,
        .width = 16,
        .height = 16,
        .visible = false,
        .ptr = null,
        .handler = null,
    });
    defer removeTray(id);
    try t.expectEqual(.invalid_argument, electrobunSetTrayMenuTrigger(id, 5));
    try t.expectEqual(.invalid_argument, electrobunSetTrayTooltip(id, null));
    try t.expectEqual(.invalid_argument, electrobunSetTrayTooltip(id, "\xff"));
    const oversized: [4097:0]u8 = @splat(97);
    try t.expectEqual(.invalid_argument, electrobunSetTrayTooltip(id, &oversized));
    try t.expectEqual(.invalid_argument, electrobunPopupTrayMenu(id, 3, 0, 0));
    try t.expectEqual(.invalid_argument, electrobunPopupTrayMenu(id, 2, std.math.nan(f64), 0));
    try t.expectEqual(.unavailable, electrobunPopupTrayMenu(id, 2, -500, -100));
    try t.expectEqual(.invalid_argument, electrobunGetTrayBounds(id, null));
    try t.expectEqual(.unavailable, electrobunGetTrayBounds(id, &bounds));
    try t.expectEqual(.invalid_argument, electrobunGetTrayPopupBounds(id, 0, 2, 1, &bounds));
    try t.expectEqual(.invalid_argument, electrobunGetTrayPopupBounds(id, 1, 2, std.math.inf(f64), &bounds));
    try t.expectEqual(.unavailable, electrobunGetTrayPopupBounds(id, 1, 2, 3, &bounds));
    try t.expectEqual(before, bounds);
    try t.expectEqual(.invalid_argument, electrobunUpdateTrayMenu(id, "[{\"submenu\":[{\"label\":1}]}]"));
    try t.expectEqualStrings("[]", tray_registry.get(id).?.menu_config.?);
}

test "launch ABI validates storage and consumes exactly one complete payload" {
    defer {
        launch_events.close(coreIo());
        launch_events = .{ .allocator = allocator };
    }
    try std.testing.expectEqual(.ok, enqueueSecondInstance(&.{ "one", "two" }, "/tmp"));
    var n: u32 = 0;
    try std.testing.expectEqual(.invalid_argument, electrobunReadLaunchEvent(null, 0, null));
    try std.testing.expectEqual(.invalid_argument, electrobunReadLaunchEvent(null, 1, &n));
    try std.testing.expectEqual(.buffer_too_small, electrobunReadLaunchEvent(null, 0, &n));
    const bytes = try std.testing.allocator.alloc(u8, n);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(.ok, electrobunReadLaunchEvent(bytes.ptr, n, &n));
    try std.testing.expectEqualStrings("{\"kind\":\"second-instance\",\"argv\":[\"one\",\"two\"],\"cwd\":\"/tmp\"}", bytes);
    try std.testing.expectEqual(.would_block, electrobunReadLaunchEvent(null, 0, &n));
}

test "instance claims forward once and release permits a new primary" {
    const t = std.testing;
    var nonce: [16]u8 = undefined;
    try t.io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const cwd = if (builtin.os.tag == .windows) "C:\\Launch 雪" else "/Launch 雪";
    const args = [_][]const u8{ "--", "", "same", "same" };
    const request = try std.json.Stringify.valueAlloc(t.allocator, .{
        .identifier = @as([]const u8, &name),
        .channel = "dev",
        .argv = args,
        .cwd = cwd,
    }, .{});
    defer t.allocator.free(request);
    defer {
        launch_events.close(coreIo());
        launch_events = .{ .allocator = allocator };
    }
    var first: InstanceOwner = .{};
    var second: InstanceOwner = .{};
    defer _ = first.stop(true);
    defer _ = second.stop(true);
    var role: u32 = 42;
    try t.expectEqual(.ok, first.claim(request, &role));
    try t.expectEqual(1, role);
    try t.expectEqual(.invalid_argument, first.claim(request, &role));
    try t.expectEqual(.ok, second.claim(request, &role));
    try t.expectEqual(0, role);
    var bytes: [512]u8 = undefined;
    var n: u32 = 0;
    try t.expectEqual(.ok, electrobunReadLaunchEvent(&bytes, bytes.len, &n));
    const expected = try std.json.Stringify.valueAlloc(t.allocator, .{ .kind = "second-instance", .argv = args, .cwd = cwd }, .{});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, bytes[0..n]);
    try t.expectEqual(.would_block, electrobunReadLaunchEvent(null, 0, &n));
    try t.expectEqual(.ok, first.stop(false));
    try t.expectEqual(.ok, second.claim(request, &role));
    try t.expectEqual(1, role);
}

comptime {
    if (builtin.is_test) _ = @import("streams.zig");
}

fn loginItem(request: ?bool, out: ?*u32) api.Status {
    const state = out orelse return .invalid_argument;
    state.* = 3;
    if (builtin.os.tag == .macos) {
        const Get = *const fn (*u32) callconv(.c) u32;
        const Set = *const fn (bool, *u32) callconv(.c) u32;
        const code = if (request) |enable| blk: {
            const set = lookupNativeSymbol(Set, "electrobunNativeSetLoginItem") orelse return .unavailable;
            break :blk set(enable, state);
        } else blk: {
            const get = lookupNativeSymbol(Get, "electrobunNativeGetLoginItem") orelse return .unavailable;
            break :blk get(state);
        };
        if (state.* > 3) {
            state.* = 3;
            return .failed;
        }
        return std.enums.fromInt(api.Status, code) orelse .failed;
    }
    const login = if (builtin.os.tag == .windows) @import("login_windows.zig") else @import("login_linux.zig");
    return if (request) |enabled| login.set(coreIo(), enabled, state) else login.get(coreIo(), state);
}

export fn electrobunGetLoginItem(state: ?*u32) api.Status {
    return loginItem(null, state);
}

export fn electrobunSetLoginItem(enabled: bool, state: ?*u32) api.Status {
    return loginItem(enabled, state);
}

test "login item ABI requires caller storage even for a change request" {
    try std.testing.expectEqual(.invalid_argument, electrobunGetLoginItem(null));
    try std.testing.expectEqual(.invalid_argument, electrobunSetLoginItem(true, null));
    _ = @import("login_linux.zig");
    _ = @import("login_windows.zig");
}
