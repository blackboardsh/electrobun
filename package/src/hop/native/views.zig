// Independently addressable system webviews. Native callbacks must never enter
// the guest synchronously during another guest call or while a UI lock is held.
const std = @import("std");
const eb = @import("electrobun");
const output = @import("view_output.zig");
const lifecycle = @import("view_lifecycle.zig");
const delivery = lifecycle.Delivery(drainLifecycle);
const windows = @import("windows.zig");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const Callback = *const fn ([]const u8, i32) void;
var core: *eb.Core = undefined;
var callback: Callback = undefined;

pub fn init(host: *eb.Core, notify: Callback) void {
    core = host;
    callback = notify;
}

const View = struct {
    handle: i32 = 0,
    owner: i32 = 0,
    parent: u32 = 0,
    native: u32 = 0,
    handler: []const u8 = "",
    lifecycle_handler: []const u8 = "",
    gone: bool = false,
    observed: bool = false,
    ready_epoch: u64 = 0,
    last_sequence: u64 = 0,
    token: [64]u8 = @splat(0),
    local: bool = false,
    partition: []const u8 = "",
    initial_rules: ?[:0]u8 = null,
    invalid_rules: bool = false,
    masks: []const u8 = "[]",

    fn allowsUrl(self: *const View, url: []const u8) bool {
        return validUrl(url) and self.local == std.mem.startsWith(u8, url, "views://");
    }

    fn cancelDeadlines(self: *View) void {
        if (self.handle == 0) return;
        var rearm = false;
        for (&deadlines) |*d| {
            if (d.view != self.handle) continue;
            rearm = true;
            d.view = 0;
        }
        if (rearm) rearmRpc();
    }
    fn invalidateOutput(self: *View) void {
        self.ready_epoch = 0;
        _ = outputs.cancel(self.handle);
    }

    fn release(self: *View) void {
        self.invalidateOutput();
        self.cancelDeadlines();
        a.free(self.handler);
        a.free(self.lifecycle_handler);
        a.free(self.partition);
        if (self.initial_rules) |rules| a.free(rules);
        if (self.masks.len > 2) a.free(self.masks);
        self.* = .{};
    }
};
var views: [32]View = @splat(.{});
var serial: i32 = 0;

fn lookup(id: i32) ?*View {
    if (id > 0) for (&views) |*v| {
        if (v.handle == id) return v;
    };
    return null;
}

pub const outputs = output.Output(struct {
    pub fn backend() *eb.Core {
        return core;
    }
    pub fn resolve(handle: i32, refresh: bool) !output.Source {
        const v = lookup(handle) orelse return error.InvalidHandle;
        if (!v.local) return error.Denied;
        if (!v.observed) return error.Unavailable;
        // Only refresh on a subsequent desktop turn, outside guest dispatch.
        if (refresh) readLifecycle(v);
        if (v.handle != handle or v.gone or v.native == 0 or windows.resolve(v.owner) != v.parent) return error.InvalidHandle;
        if (v.ready_epoch == 0) return error.WouldBlock;
        return .{ .window = v.parent, .view = v.native, .epoch = v.ready_epoch };
    }
});

pub fn removeForWindow(native_id: u32) void {
    if (native_id == 0) return;
    for (&views) |*v| if (v.parent == native_id) {
        finish(v);
    };
}

fn validUrl(url: []const u8) bool {
    if (std.mem.indexOfAny(u8, url, " \t\r\n\\") != null) return false;
    for (url) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null) return false;
    if (std.mem.startsWith(u8, url, "https://")) return true;
    if (!std.mem.startsWith(u8, url, "views://") or uri.port != null) return false;
    // Bundle paths have no encoded separators, absolute path or parent components.
    var parts = std.mem.splitScalar(u8, url[8..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.indexOfAny(u8, part, "%:") != null) return false;
    }
    return true;
}
fn localNavigation(_: u32, url: [*:0]const u8) callconv(.c) u32 {
    return @intFromBool(std.mem.startsWith(u8, std.mem.span(url), "views://") and validUrl(std.mem.span(url)));
}
fn remoteNavigation(_: u32, url: [*:0]const u8) callconv(.c) u32 {
    const text = std.mem.span(url);
    return @intFromBool(std.mem.startsWith(u8, text, "https://") and validUrl(text));
}

const guard = "if(window===window.top && window.location.protocol==='views:'){\n";
fn bootstrap(token: []const u8) ![]u8 {
    return std.mem.concat(a, u8, &.{
        guard,
        \\(() => {
        \\ const bridge = window.__electrobunEventBridge;
        \\ const post = (eventName, detail) => bridge.postMessage(JSON.stringify({
        \\    id:"webviewEvent", type:"message", payload:{id:window.__electrobunWebviewId,
        \\    eventName, detail, token:"
        ,
        token,
        \\"}}));
        ,
        @embedFile("rpc.js"),
        \\ Object.defineProperty(window,"Spark",{value:Object.freeze({rpc,measureWebview,postMessage(text){post("message",String(text))}})});
        \\ window.addEventListener("load",()=>post("dom-ready",location.href),{once:true});
        \\})();
        \\}
    });
}

// Native wrappers historically disagreed on escaped JSON patterns. Decode
// and canonicalize them once; reject patterns that must stay escaped.
fn canonicalRules(json: []const u8) ![:0]u8 {
    const parsed = try std.json.parseFromSlice([]const []const u8, a, json, .{});
    defer parsed.deinit();
    if (parsed.value.len > 128) return error.InvalidNavigationRules;
    for (parsed.value) |rule| {
        for (rule) |c| if (c < 0x20 or c == '\\' or c == '"') return error.InvalidNavigationRules;
    }
    const normalized = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(normalized);
    return a.dupeSentinel(u8, normalized, 0);
}

const Install = *const fn (u32, [*:0]const u8, eb.DecideNavigationHandler) callconv(.c) u32;

fn guardedLoad(host: anytype, install: ?Install, v: *View, options: eb.WebviewOptions, url: []const u8) !u32 {
    const bind = install orelse return error.NavigationGuardUnavailable;
    if (v.invalid_rules) return error.InvalidNavigationRules;
    const check: eb.DecideNavigationHandler = if (v.local) localNavigation else remoteNavigation;
    var sandbox = options;
    sandbox.url = "";
    sandbox.sandbox = true;
    sandbox.allowed_protocols = .{ .views = v.local };
    sandbox.callbacks = .{
        .decide_navigation = check,
        .event = onEvent,
        .event_bridge = if (v.local) onBridge else null,
    };
    if (!v.local) sandbox.preload = "";
    const id = try host.createWebview(sandbox);
    if (id == 0) return error.NoWebview;
    errdefer {
        host.removeWebview(id) catch {};
        // Core enqueues destroyed during removal. The failed view never
        // publishes its native ID, so the normal wake cannot drain it.
        // Discard only this ID and let the caller emit the creation error.
        if (v.observed) {
            while (host.readWebviewLifecycleEvent(id)) |record| {
                record.deinit();
            } else |_| {}
        }
    }
    const rules: [:0]const u8 = v.initial_rules orelse "[]";
    switch (bind(id, rules.ptr, check)) {
        0 => {},
        1 => return error.NavigationGuardUnavailable,
        else => return error.NavigationGuardDenied,
    }
    try host.loadURLInWebview(id, url);
    return id;
}

fn create(v: *View, url: []const u8, auto: bool) !void {
    const parent = windows.resolve(v.owner) orelse return error.MissingParent;
    v.parent = parent;
    const rect = try core.getWindowFrame(parent);
    try core.setWebviewHostTransportEnabled(false);
    if (!core.symbols.configure_webview_runtime(0, "", "")) return error.NoWebRuntime;
    // Only a bundled page has a Spark message bridge. The SDK separately
    // generates and clears its own per-view transport secret.
    if (v.local) {
        var bytes: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &bytes);
        try eb.defaultIo().randomSecure(&bytes);
        v.token = std.fmt.bytesToHex(bytes, .lower);
    }
    const preload = if (v.local) try bootstrap(&v.token) else "";
    defer a.free(preload);
    v.observed = delivery.enabled;
    const install = core.lib.lookup(Install, "electrobunSetWebviewNavigationGuard");
    v.native = try guardedLoad(core, install, v, .{
        .window_id = parent,
        .frame = .{ .x = 0, .y = 0, .width = rect.width, .height = rect.height },
        .auto_resize = auto,
        .partition = if (v.partition.len == 0) "persist:default" else v.partition,
        .preload = preload,
    }, url);
    if (v.initial_rules) |rules| a.free(rules);
    v.initial_rules = null;
    // A synchronous native callback can run before the ID has been assigned.
    if (delivery.enabled) delivery.wake(v.native);
}

var current_lifecycle: ?eb.WebviewLifecycleEvent = null;

fn deliverLifecycle(v: *View, record: eb.WebviewLifecycleEvent) void {
    if (record.webviewId != v.native or v.native == 0) return;
    if (v.local) {
        if (record.sequence != v.last_sequence +% 1) v.invalidateOutput();
        v.last_sequence = record.sequence;
        switch (record.phase) {
            .finished => {
                if (v.allowsUrl(record.url)) {
                    v.ready_epoch = record.documentEpoch;
                } else v.invalidateOutput();
            },
            .blocked => {}, // No change to the active document.
            else => v.invalidateOutput(),
        }
    }
    if (record.phase == .@"renderer-gone") {
        v.gone = true;
        v.cancelDeadlines();
    }
    const handle = v.handle;
    const handler = if (v.lifecycle_handler.len != 0) a.dupe(u8, v.lifecycle_handler) catch null else null;
    // Release before the terminal callback so the guest can reuse even the
    // last slot, with a new handle and a fresh bridge token.
    if (record.phase == .destroyed) v.release();
    const action = handler orelse return;
    defer a.free(action);
    current_lifecycle = record;
    current_id = handle;
    defer {
        current_id = 0;
        current_lifecycle = null;
    }
    callback(action, handle);
}

fn readLifecycle(v: *View) void {
    const id = v.native;
    const handle = v.handle;
    if (!v.observed or id == 0) return;
    while (v.handle == handle) {
        const parsed = core.readWebviewLifecycleEvent(id) catch |err| switch (err) {
            error.WouldBlock => return,
            else => {
                v.invalidateOutput();
                if (err == error.InvalidHandle) return;
                std.log.warn("Spark view lifecycle: {s}", .{@errorName(err)});
                return;
            },
        };
        defer parsed.deinit();
        deliverLifecycle(v, parsed.value);
    }
}

fn drainLifecycle(_: ?*anyopaque) callconv(.c) void {
    delivery.begin();
    for (&views) |*v| readLifecycle(v);
}

fn finish(v: *View) void {
    const handle = v.handle;
    // Core queues destroyed before remove returns. Drain before discarding
    // the mapping, even if the producer wake is still waiting in the loop.
    readLifecycle(v);
    if (v.handle == handle) v.release();
}

const Event = struct {
    native: u32,
    name: []u8,
    data: []u8,

    var in_flight = std.atomic.Value(u32).init(0);
    fn post(native: u32, name: []const u8, data: []const u8) !void {
        if (native == 0 or name.len > 128 or data.len > 65536) return;
        // Bound callback storage, including when a web page floods navigation
        // events while the application is busy in a long guest callback.
        if (in_flight.fetchAdd(1, .monotonic) >= 12) {
            _ = in_flight.fetchSub(1, .monotonic);
            return;
        }
        errdefer _ = in_flight.fetchSub(1, .monotonic);
        const ev = try a.create(Event);
        errdefer a.destroy(ev);
        ev.name = try a.dupe(u8, name);
        errdefer a.free(ev.name);
        ev.data = try a.dupe(u8, data);
        ev.native = native;
        loop.post(0, ev, dispatch);
    }

    fn dispatch(ptr: ?*anyopaque) callconv(.c) void {
        const ev: *Event = @ptrCast(@alignCast(ptr.?));
        defer _ = in_flight.fetchSub(1, .monotonic);
        defer a.destroy(ev);
        defer a.free(ev.name);
        defer a.free(ev.data);
        for (&views) |*v| {
            if (v.native != ev.native or v.gone) continue;
            if (ev.name.len != 0) {
                emit(v, ev.name, ev.data);
                return;
            }
            if (!v.local) return;
            const Envelope = struct { payload: struct { token: []const u8, eventName: []const u8, detail: []const u8 } };
            const parsed = std.json.parseFromSlice(Envelope, a, ev.data, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const payload = parsed.value.payload;
            if (!std.mem.eql(u8, payload.token, &v.token)) return;
            if (std.mem.eql(u8, payload.eventName, "rpc") or std.mem.eql(u8, payload.eventName, "message") or std.mem.eql(u8, payload.eventName, "dom-ready"))
                emit(v, payload.eventName, payload.detail);
            return;
        }
    }
};
// WKWebView and WebKitGTK report a URL string. WebView2 wraps the same
// value in a JSON object. Expose one format for history and address bars.
const Navigation = struct { url: []const u8 };
fn navigationURL(name: []const u8, data: []const u8) ?std.json.Parsed(Navigation) {
    if (!std.mem.startsWith(u8, data, "{")) return null;
    if (!std.mem.eql(u8, name, "did-commit-navigation") and !std.mem.eql(u8, name, "did-navigate")) return null;
    return std.json.parseFromSlice(Navigation, a, data, .{ .ignore_unknown_fields = true }) catch null;
}

test "navigation callbacks unpack WebView2 URL envelopes only on navigation" {
    const envelope =
        \\{"url":"views://mainview/detail.html","extra":true}
    ;
    for ([_][]const u8{ "did-navigate", "did-commit-navigation" }) |name| {
        const parsed = navigationURL(name, envelope) orelse return error.NoURL;
        defer parsed.deinit();
        try std.testing.expectEqualStrings("views://mainview/detail.html", parsed.value.url);
        try std.testing.expect(navigationURL(name, "https://example.org/") == null);
        try std.testing.expect(navigationURL(name, "{") == null);
    }
    try std.testing.expect(navigationURL("will-navigate", envelope) == null);
}

fn onEvent(native: u32, name: [*:0]const u8, data: [*:0]const u8) callconv(.c) void {
    const event_name = std.mem.span(name);
    if (event_name.len == 0 or std.mem.eql(u8, event_name, "rpc") or std.mem.eql(u8, event_name, "rpc-timeout") or std.mem.eql(u8, event_name, "message") or std.mem.eql(u8, event_name, "dom-ready")) return;
    const detail = std.mem.span(data);
    const nav = navigationURL(event_name, detail);
    defer if (nav) |parsed| parsed.deinit();
    Event.post(native, event_name, if (nav) |parsed| parsed.value.url else detail) catch {};
}
fn onBridge(native: u32, data: [*:0]const u8) callconv(.c) void {
    Event.post(native, "", std.mem.span(data)) catch {};
}
var current_id: i32 = 0;
var current_name: []const u8 = "";
var current_detail: []const u8 = "";
fn emit(v: *View, name: []const u8, detail: []const u8) void {
    if (v.handler.len == 0) return;
    const handler = a.dupe(u8, v.handler) catch return;
    defer a.free(handler);
    current_name = name;
    current_detail = detail;
    current_id = v.handle;
    defer current_id = 0;
    callback(handler, v.handle);
}

// Read once so the counters, flags and URL describe the same native state.
// Keep the native ID private and leave the callback and event queue untouched.
fn lifecycleState(id: i32, out: []u8) i32 {
    const header = 26;
    const v = lookup(id) orelse return 0;
    if (out.len < header or !v.observed or v.native == 0 or windows.resolve(v.owner) != v.parent) return 0;
    const parsed = core.getWebviewLifecycleState(v.native) catch return 0;
    defer parsed.deinit();
    const state = parsed.value;
    const url = if (v.allowsUrl(state.committedURL)) state.committedURL else "";
    if (url.len > out.len - header) return 0;
    std.mem.writeInt(u64, out[0..8], state.sequence, .little);
    std.mem.writeInt(u64, out[8..16], state.navigationId, .little);
    std.mem.writeInt(u64, out[16..24], state.documentEpoch, .little);
    out[24] = @intFromBool(state.loading);
    out[25] = @intFromBool(state.rendererGone);
    @memcpy(out[header..][0..url.len], url);
    return @intCast(header + url.len);
}

pub fn event(id: i32, field: i32, out: []u8) i32 {
    if (field == 7) return lifecycleState(id, out);
    if (id <= 0 or current_id != id) return 0;
    if (current_lifecycle) |record| return lifecycle.field(record, field, out);
    const text = switch (field) {
        0 => current_name,
        1 => current_detail,
        else => return 0,
    };
    if (text.len > out.len) return 0;
    @memcpy(out[0..text.len], text);
    return @intCast(text.len);
}

fn frame(text: []const u8) !eb.Rect {
    var parts = std.mem.splitScalar(u8, text, ',');
    var values: [4]f64 = undefined;
    for (&values) |*value| value.* = @floatFromInt(try std.fmt.parseInt(i32, parts.next() orelse return error.InvalidRect, 10));
    if (parts.next() != null or values[2] <= 0 or values[3] <= 0 or values[2] > 16384 or values[3] > 16384) return error.InvalidRect;
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}
const Cutout = struct { x: i32, y: i32, width: i32, height: i32 };
fn validMask(json: []const u8) bool {
    if (json.len > 4096) return false;
    const parsed = std.json.parseFromSlice([]const Cutout, a, json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value.len > 32) return false;
    for (parsed.value) |r| {
        if (@abs(r.x) > 32768 or @abs(r.y) > 32768 or
            r.width <= 0 or r.height <= 0 or r.width > 32768 or r.height > 32768) return false;
    }
    return true;
}

const Layout = struct { rect: eb.Rect, masks: []const u8 };
fn layout(text: []const u8) !Layout {
    const split = std.mem.indexOfScalar(u8, text, ';') orelse return error.InvalidLayout;
    const rect = try frame(text[0..split]);
    const masks = text[split + 1 ..];
    if (@abs(rect.x) > 32768 or @abs(rect.y) > 32768 or !validMask(masks)) return error.InvalidLayout;
    return .{ .rect = rect, .masks = masks };
}

const Action = struct {
    op: i32,
    handle: i32,
    arg: []u8,
    param: i32,

    fn apply(self: Action, v: *View) !void {
        if (self.op == 0) return create(v, self.arg, self.param == 0);
        const id = v.native;
        if (id == 0) return error.MissingWebview;
        if (v.gone and self.op != 6) return error.RendererGone;
        const flag = self.param != 0;
        switch (self.op) {
            1 => try core.resizeWebview(id, try frame(self.arg), v.masks),
            28, 29 => {
                // Preserve the current native frame, including any pending
                // setFrame or auto-resize. A frame query can race both.
                const change: Layout = if (self.op == 29) try layout(self.arg) else .{
                    .rect = .{ .x = 0, .y = 0, .width = -1, .height = -1 },
                    .masks = self.arg,
                };
                const masks = if (change.masks.len > 2) try a.dupe(u8, change.masks) else "[]";
                errdefer if (masks.len > 2) a.free(masks);
                try core.resizeWebview(id, change.rect, masks);
                if (v.masks.len > 2) a.free(v.masks);
                v.masks = masks;
            },
            2 => try core.loadURLInWebview(id, self.arg),
            30 => try core.webviewFocus(id),
            3 => try core.webviewGoBack(id),
            4 => try core.webviewGoForward(id),
            5 => try core.reloadWebview(id),
            6 => {
                try core.removeWebview(id);
                finish(v);
            },
            7 => try core.setWebviewHidden(id, flag),
            8 => try core.setWebviewTransparent(id, flag),
            9 => try core.setWebviewPassthrough(id, flag),
            10 => try core.setWebviewPageZoom(id, @as(f64, @floatFromInt(self.param)) / 1000.0),
            11 => try core.webviewFindInPage(id, self.arg, self.param & 1 != 0, self.param & 2 != 0),
            12 => try core.webviewStopFind(id),
            13 => switch (self.param) {
                0 => try core.closeWebviewDevTools(id),
                1 => try core.openWebviewDevTools(id),
                else => try core.toggleWebviewDevTools(id),
            },
            14 => if (!try core.setWebviewSpellCheck(id, flag)) return error.UnsupportedSpellCheck,
            19, 20, 22, 25, 26 => {
                if (!v.local) return error.LocalOnly;
                const js = if (self.op == 25) blk: {
                    const html = try std.json.Stringify.valueAlloc(a, self.arg, .{});
                    defer a.free(html);
                    break :blk try std.mem.concat(a, u8, &.{ guard, "document.documentElement.innerHTML=", html, ";}" });
                } else if (self.op == 20 or self.op == 26) blk: {
                    const message = try std.json.Stringify.valueAlloc(a, self.arg, .{});
                    defer a.free(message);
                    if (self.op == 26) break :blk try std.mem.concat(a, u8, &.{ guard, "window.__sparkDeliverRpc(", message, ");}" });
                    break :blk try std.mem.concat(a, u8, &.{ guard, "window.dispatchEvent(new MessageEvent('message',{data:", message, "}));}" });
                } else try std.mem.concat(a, u8, &.{ guard, self.arg, "\n}" });
                defer a.free(js);
                if (self.op == 22) try core.updatePreloadScriptToWebview(id, "spark-user", js, false) else try core.evaluateJavaScriptWithNoCompletion(id, js);
            },
            24 => try core.setWebviewNavigationRules(id, self.arg),
            else => return error.UnknownOperation,
        }
    }
};
var pending: std.ArrayList(Action) = .empty;
fn drain(_: ?*anyopaque) callconv(.c) void {
    // Defer work queued by callbacks until the next turn.
    var batch = pending;
    pending = .empty;
    defer batch.deinit(a);
    for (batch.items) |action| {
        defer a.free(action.arg);
        const v = lookup(action.handle) orelse continue;
        action.apply(v) catch |err| {
            emit(v, "error", @errorName(err));
            if (action.op == 0) v.release();
        };
    }
}
var partition: []const u8 = "";
pub fn command(op: i32, id: i32, arg: []const u8, param: i32) i32 {
    if (op == 23) {
        a.free(partition);
        partition = "";
        if (arg.len == 0 or arg.len > 128) return 0;
        for (arg) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._:", c) == null) return 0;
        partition = a.dupe(u8, arg) catch return 0;
        return 1;
    }
    const v = if (op == 0) blk: {
        const session = partition;
        partition = "";
        if (id >= 0 and validUrl(arg)) for (&views) |*slot| {
            if (slot.handle != 0) continue;
            serial = if (serial == std.math.maxInt(i32)) 1 else serial + 1;
            slot.* = .{ .owner = id, .handle = serial, .local = std.mem.startsWith(u8, arg, "views://"), .partition = session };
            break :blk slot;
        };
        a.free(session);
        return 0;
    } else lookup(id) orelse return 0;
    if (v.gone and op != 6 and op != 18 and op != 21 and op != 31) return 0;
    var normalized: ?[:0]u8 = null;
    defer if (normalized) |rules| a.free(rules);
    switch (op) {
        0, 3...9, 11...14, 30 => {},
        1 => {
            _ = frame(arg) catch return 0;
        },
        2 => if (!v.allowsUrl(arg)) return 0,
        10 => if (param < 250 or param > 5000) return 0,
        15 => return @intFromBool(v.native != 0 and core.canWebviewGoBack(v.native)),
        16 => return @intFromBool(v.native != 0 and core.canWebviewGoForward(v.native)),
        17 => return if (v.native == 0) 0 else @intFromFloat(core.getWebviewPageZoom(v.native) * 1000),
        18 => return 1,
        19, 20, 22, 25, 26 => if (!v.local) return 0,
        27 => return @intFromBool(v.local and rpcDeadline(id, arg, param)),

        28 => if (!validMask(arg)) return 0,
        29 => {
            _ = layout(arg) catch return 0;
        },
        24 => {
            const rules = canonicalRules(arg) catch {
                if (v.native == 0) v.invalid_rules = true;
                return 0;
            };
            // Construction is queued. Capture synchronous rule updates on the
            // pending view itself, before the first URL can be submitted.
            if (v.native == 0) {
                if (v.initial_rules) |old| a.free(old);
                v.initial_rules = rules;
                v.invalid_rules = false;
                return 1;
            }
            normalized = rules;
        },
        21, 31 => {
            if (op == 31 and arg.len != 0) {
                // Some wrappers install observers at view creation only.
                if (v.native != 0 and !v.observed) return 0;
                if (!delivery.subscribe(core)) return 0;
            }
            const handler = if (op == 31) &v.lifecycle_handler else &v.handler;
            const copy = a.dupe(u8, arg) catch return 0;
            a.free(handler.*);
            handler.* = copy;
            return 1;
        },
        else => return 0,
    }
    if (pending.items.len >= 128 or pending.items.len == pending.capacity and !reserve()) {
        if (op == 0) v.release();
        return 0;
    }
    const text = a.dupe(u8, normalized orelse arg) catch {
        if (op == 0) v.release();
        return 0;
    };
    pending.appendAssumeCapacity(.{ .op = op, .handle = v.handle, .arg = text, .param = param });
    if (pending.items.len == 1) loop.post(0, null, drain);
    return if (op == 0) v.handle else 1;
}
fn reserve() bool {
    pending.ensureUnusedCapacity(a, 1) catch return false;
    return true;
}
test "local views stay under bundled names" {
    try std.testing.expect(validUrl("views://mainview/index.html"));
    try std.testing.expect(validUrl("https://example.org/test"));
    for ([_][]const u8{ "views://../foo", "views://main/../../a", "views://main/%2e%2e/test", "views://main/a\\b", "file:///a", "javascript:alert(1)", "https://user@example.org" }) |url| try std.testing.expect(!validUrl(url));
}

test "BrowserView validates frame command fields" {
    const box = try frame("-7,12,640,480");
    try std.testing.expectEqual(@as(f64, -7), box.x);
    try std.testing.expectEqual(@as(f64, 480), box.height);
    for ([_][]const u8{ "1,2,3", "1,2,3,4,5", "1,2,0,32", "1,2,1,16385" }) |bad|
        try std.testing.expectError(error.InvalidRect, frame(bad));
}

test "view bridge rejects other pages, stale handles, unrecognized event names and mismatched credentials" {
    const Probe = struct {
        var hits: usize = 0;
        var rpc_hits: usize = 0;
        fn receive(handler: []const u8, id: i32) void {
            var buf: [64]u8 = undefined;
            if (id == 1 and event(1, 0, &buf) == 3 and std.mem.eql(u8, buf[0..3], "rpc")) rpc_hits += 1;
            if (id == 1 and std.mem.eql(u8, handler, "callback") and event(1, 0, &buf) == 7 and std.mem.eql(u8, buf[0..7], "message") and event(1, 1, &buf) == 5 and std.mem.eql(u8, buf[0..5], "hello")) hits += 1;
        }
        fn send(native: u32, msg: []const u8) !void {
            const ev = try a.create(Event);
            ev.* = .{ .native = native, .data = try a.dupe(u8, msg), .name = try a.dupe(u8, "") };
            _ = Event.in_flight.fetchAdd(1, .monotonic);
            Event.dispatch(ev);
        }
    };
    callback = Probe.receive;
    const token: [64]u8 = @splat(48);
    const message = "{\"payload\":{\"token\":\"" ++ token ++ "\",\"eventName\":\"message\",\"detail\":\"hello\"}}";
    views[0] = .{ .native = 42, .parent = 12, .handle = 1, .local = false, .handler = try a.dupe(u8, "callback"), .token = token };
    const rpc = "{\"payload\":{\"token\":\"" ++ token ++ "\",\"eventName\":\"rpc\",\"detail\":\"q1:example:b1\"}}";
    try Probe.send(42, message);
    try Probe.send(42, rpc);
    try std.testing.expectEqual(@as(i32, 0), command(26, 1, "q1:example:b1", 0));
    try std.testing.expectEqual(@as(i32, 0), command(27, 1, "1", 100));
    views[0].local = true;
    try Probe.send(43, message);
    try Probe.send(43, rpc);
    try Probe.send(42, "{\"payload\":{\"token\":\"unknown\",\"eventName\":\"rpc\",\"detail\":\"q1:example:b1\"}}");
    try std.testing.expectEqual(@as(usize, 0), Probe.rpc_hits);
    try Probe.send(42, rpc);
    try Probe.send(42, "{\"payload\":{\"token\":\"unknown\",\"eventName\":\"message\",\"detail\":\"hello\"}}");
    try Probe.send(42, "{\"payload\":{\"token\":\"" ++ token ++ "\",\"eventName\":\"quit\",\"detail\":\"hello\"}}");
    try std.testing.expectEqual(@as(usize, 0), Probe.hits);
    try Probe.send(42, message);
    removeForWindow(12);
    try Probe.send(42, rpc);
    try std.testing.expectEqual(@as(usize, 1), Probe.rpc_hits);
    try Probe.send(42, message);
    try std.testing.expectEqual(@as(usize, 1), Probe.hits);
    try std.testing.expectEqual(@as(u32, 0), Event.in_flight.load(.monotonic));
}

// One native timer serves all outstanding requests. Queueing individual
// OS timers here could exhaust the Windows dispatch pool.
const Deadline = struct { view: i32 = 0, request: i32 = 0, due: i64 = 0 };
var deadlines: [128]Deadline = @splat(.{});
const RpcAlarm = if (@import("builtin").is_test) TestAlarm else @import("timers.zig").Alarm(checkRpc);
var rpc_armed: ?i64 = null;
var rpc_dispatching = false;
var rpc_rearm_pending = false;

fn rpcNow() i64 {
    if (@import("builtin").is_test) return TestAlarm.time;
    return std.Io.Clock.awake.now(eb.defaultIo()).toMilliseconds();
}

fn rearmRpc() void {
    if (rpc_dispatching) return;
    var next: ?i64 = null;
    for (&deadlines) |*slot| {
        if (slot.view != 0 and (next == null or slot.due < next.?)) next = slot.due;
    }
    if (next == rpc_armed) return;
    rpc_armed = next;
    RpcAlarm.arm(if (next) |due| @intCast(@max(0, due - rpcNow())) else null);
}

// A reply can launch another request in the same guest call. Retire the
// slot immediately but share one alarm update across the turn. Until the
// update runs the old alarm is early at worst; inserts still preempt it.
fn deferRpcRearm() void {
    if (rpc_rearm_pending or rpc_dispatching) return;
    rpc_rearm_pending = if (@import("builtin").is_test) TestAlarm.post() else loop.tryPost(0, null, flushRpcRearm);
    if (!rpc_rearm_pending) rearmRpc();
}

fn flushRpcRearm(_: ?*anyopaque) callconv(.c) void {
    rpc_rearm_pending = false;
    rearmRpc();
}

fn rpcDeadline(id: i32, text: []const u8, delay: i32) bool {
    const request = std.fmt.parseInt(i32, text, 10) catch return false;
    if (request <= 0 or delay < 0 or delay > 60000) return false;
    var available: ?*Deadline = null;
    for (&deadlines) |*slot| {
        if (slot.view == id and slot.request == request) {
            if (delay != 0) return false;
            slot.view = 0;
            if (slot.due == rpc_armed) deferRpcRearm();
            return true;
        }
        if (slot.view == 0) available = slot;
    }
    if (delay == 0) return false;
    const slot = available orelse return false;
    slot.* = .{ .view = id, .request = request, .due = rpcNow() + delay };
    // A new earliest deadline needs neither another scan nor a second clock read.
    if (!rpc_dispatching and (rpc_armed == null or slot.due < rpc_armed.?)) {
        rpc_armed = slot.due;
        RpcAlarm.arm(@intCast(delay));
    }
    return true;
}

fn checkRpc() void {
    // Delivery may cancel other requests, replace a view or start a fresh
    // request with the same ID. Rearm once against the final live set.
    if (rpc_dispatching) return;
    rpc_dispatching = true;
    rpc_armed = null;
    defer {
        rpc_dispatching = false;
        rearmRpc();
    }
    // An already queued wake can outlive a cancellation or reschedule.
    const now = rpcNow();
    for (&deadlines) |*slot| {
        if (slot.view == 0 or slot.due > now) continue;
        const id = slot.view;
        slot.view = 0;
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{slot.request}) catch unreachable;
        if (lookup(id)) |v| emit(v, "rpc-timeout", text);
    }
}

test "BrowserView masks accept bounded negative offsets and reject malformed sizes" {
    try std.testing.expect(validMask("[]"));
    try std.testing.expect(validMask(
        \\[{"x":-4,"y":32,"width":48,"height":64}]
    ));
    for ([_][]const u8{
        "{}",
        "[1]",
        \\[{"x":0,"y":0,"width":-1,"height":40}]
        ,
        \\[{"x":32769,"y":1,"width":5,"height":2}]
        ,
        \\[{"x":0,"y":0,"width":1.25,"height":8}]
        ,
    }) |bad| try std.testing.expect(!validMask(bad));
}

test "bundled chrome must specify a valid slot and cutouts together" {
    const change = try layout("0,48,480,250;[]");
    try std.testing.expectEqual(48, change.rect.y);
    try std.testing.expectEqualStrings("[]", change.masks);
    for ([_][]const u8{ "1,2,3,4", "32769,0,1,1;[]", "1,2,3,4;[{}]", "1,2,3,4;[];[]" }) |bad|
        try std.testing.expectError(error.InvalidLayout, layout(bad));
}

test "lifecycle snapshot is non-consuming, bound to a live guest view and filtered by its original scheme" {
    const t = std.testing;
    const Probe = struct {
        var reads: usize = 0;
        var status: u32 = 0;
        var state = eb.WebviewLifecycleState{
            .webviewId = 4321,
            .sequence = 9007199254740995,
            .navigationId = 9007199254740993,
            .documentEpoch = 9007199254740991,
            .loading = true,
            .rendererGone = false,
            .committedURL = "https://example.org/café",
        };
        fn get(id: u32, out: [*]u8, capacity: u32, length: *u32) callconv(.c) u32 {
            std.debug.assert(id == 4321);
            reads += 1;
            if (status != 0) return status;
            var writer = std.Io.Writer.fixed(out[0..capacity]);
            std.json.Stringify.value(state, .{}, &writer) catch unreachable;
            length.* = @intCast(writer.buffered().len);
            return 0;
        }
        fn read(_: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            unreachable; // The snapshot must never poll the event queue.
        }
        fn receive(_: []const u8, id: i32) void {
            var buf: [64]u8 = undefined;
            t.expectEqual(26, event(id, 7, &buf)) catch unreachable;
            t.expectEqual(0, std.mem.readInt(u64, buf[8..16], .little)) catch unreachable;
            t.expectEqualSlices(u8, &.{ 0, 1 }, buf[24..26]) catch unreachable;
            const n = event(id, 0, &buf);
            t.expectEqualStrings("renderer-gone", buf[0..@intCast(n)]) catch unreachable;
        }
    };
    var host: eb.Core = undefined;
    host.allocator = t.allocator;
    host.webview_lifecycle_registered = true;
    host.symbols.read_webview_lifecycle_event = Probe.read;
    host.symbols.get_webview_lifecycle_state = null;
    init(&host, Probe.receive);
    windows.attachPrimary(55);
    defer windows.attachPrimary(0);
    const handle = 19;
    const view = &views[0];
    view.* = .{ .handle = handle, .parent = 55, .native = 4321, .observed = true };
    defer view.release();
    var buf: [64]u8 = @splat(0xab);
    try t.expectEqual(0, event(handle, 7, &buf)); // Older Core.
    host.symbols.get_webview_lifecycle_state = Probe.get;
    try t.expectEqual(0, event(4321, 7, &buf)); // Never accept a native ID.
    view.native = 0;
    try t.expectEqual(0, event(handle, 7, &buf)); // Queued creation.
    view.native = 4321;
    view.observed = false;
    try t.expectEqual(0, event(handle, 7, &buf));
    view.observed = true;
    windows.attachPrimary(56);
    try t.expectEqual(0, event(handle, 7, &buf));
    windows.attachPrimary(55);
    try t.expectEqual(0, Probe.reads);
    for ([_]u32{ 8, 6 }) |status| { // Not tracked yet, already removed.
        Probe.status = status;
        try t.expectEqual(0, event(handle, 7, &buf));
    }
    Probe.status = 0;
    try t.expectEqual(0, event(handle, 7, buf[0..26]));
    try t.expectEqual(0xab, buf[0]); // No partial writes.
    const n = event(handle, 7, &buf);
    try t.expect(n > 26);
    try t.expectEqual(Probe.state.sequence, std.mem.readInt(u64, buf[0..8], .little));
    try t.expectEqual(Probe.state.navigationId, std.mem.readInt(u64, buf[8..16], .little));
    try t.expectEqual(Probe.state.documentEpoch, std.mem.readInt(u64, buf[16..24], .little));
    try t.expectEqualSlices(u8, &.{ 1, 0 }, buf[24..26]);
    try t.expectEqualStrings(Probe.state.committedURL, buf[26..@intCast(n)]);
    try t.expectEqual(n, event(handle, 7, &buf));
    try t.expectEqual(0, view.last_sequence);
    try t.expectEqual(0, view.ready_epoch);
    for ([_][]const u8{ "https://user@example.org/", "file:///tmp/file", "views://app/index.html" }) |url| {
        Probe.state.committedURL = url;
        try t.expectEqual(26, event(handle, 7, &buf));
    }
    view.local = true;
    Probe.state.committedURL = "views://app/report.html";
    const local_len = event(handle, 7, &buf);
    try t.expect(local_len > 26);
    try t.expectEqualStrings(Probe.state.committedURL, buf[26..@intCast(local_len)]);
    Probe.state.committedURL = "https://example.org/";
    try t.expectEqual(26, event(handle, 7, &buf));
    Probe.state.committedURL = "";
    Probe.state.rendererGone = true;
    Probe.state.loading = false;
    Probe.state.navigationId = 0;
    view.lifecycle_handler = try a.dupe(u8, "lifecycle");
    var record = eb.WebviewLifecycleEvent{ .webviewId = 4321, .sequence = 1, .navigationId = 0, .documentEpoch = 0, .phase = .@"renderer-gone", .url = "", .code = 0, .reason = "" };
    const before = Probe.reads;
    deliverLifecycle(view, record);
    try t.expect(view.gone);
    try t.expectEqual(before + 1, Probe.reads);
    try t.expectEqual(1, command(31, handle, "", 0));
    record.phase = .destroyed;
    record.sequence += 1;
    deliverLifecycle(view, record);
    try t.expectEqual(0, event(handle, 7, &buf));
    view.* = .{ .handle = handle + 1, .parent = 55, .native = 4322, .observed = true };
    try t.expectEqual(0, event(handle, 7, &buf)); // Slot reused with a different handle.
}

test "authoritative view events expose only the matching guest handle and retire before recreation" {
    const Probe = struct {
        var subscribed: usize = 0;
        var index: usize = 0;
        var count: usize = 0;
        const phases = [_][]const u8{ "failed", "renderer-gone", "destroyed" };
        fn install(wake: ?eb.WebviewLifecycleWakeHandler) callconv(.c) u32 {
            if (wake != null) subscribed += 1;
            return 0;
        }
        fn read(id: u32, out: [*]u8, capacity: u32, length: *u32) callconv(.c) u32 {
            if (id != 4321 or index >= phases.len) return 8;
            const json = std.fmt.bufPrint(out[0..capacity],
                \\{{"webviewId":4321,"sequence":{d},"phase":"{s}","navigationId":15,"documentEpoch":2,"code":-12,"url":"https://example.org/","reason":"network"}}
            , .{ index + 1, phases[index] }) catch unreachable;
            index += 1;
            length.* = @intCast(json.len);
            return 0;
        }
        fn receive(handler: []const u8, id: i32) void {
            const t = std.testing;
            t.expectEqualStrings("authority", handler) catch unreachable;
            t.expectEqual(7, id) catch unreachable;
            var buf: [64]u8 = undefined;
            const expected = [_][]const u8{ phases[count], "https://example.org/", &.{@intCast(count + '1')}, "15", "2", "-12", "network" };
            for (expected, 0..) |value, field| {
                const n = event(id, @intCast(field), &buf);
                t.expectEqualStrings(value, buf[0..@intCast(n)]) catch unreachable;
            }
            t.expectEqual(0, event(4321, 0, &buf)) catch unreachable;
            t.expectEqual(0, event(id, 8, &buf)) catch unreachable;
            t.expectEqual(0, event(id, 1, buf[0..1])) catch unreachable;
            if (count == 1) {
                t.expectEqual(0, command(5, id, "", 0)) catch unreachable;
                t.expectEqual(1, command(18, id, "", 0)) catch unreachable;
            }
            if (count == 2) {
                t.expectEqual(0, command(18, id, "", 0)) catch unreachable;
                // Simulate a new guest view occupying the same slot in this callback.
                views[0] = .{ .native = 4322, .handle = 8, .parent = 56 };
            }
            count += 1;
        }
    };
    var host: eb.Core = undefined;
    host.allocator = std.testing.allocator;
    host.webview_lifecycle_registered = false;
    host.symbols.set_webview_lifecycle_wake_handler = null;
    host.symbols.read_webview_lifecycle_event = Probe.read;
    init(&host, Probe.receive);
    defer delivery.enabled = false;
    views[0] = .{ .handle = 7, .parent = 55 };
    defer views[0].release();
    const t = std.testing;
    try t.expectEqual(0, command(31, 7, "authority", 0));
    views[0].native = 4321;
    host.symbols.set_webview_lifecycle_wake_handler = Probe.install;
    try t.expectEqual(0, command(31, 7, "late", 0));
    views[0].native = 0;
    try t.expectEqual(1, command(21, 7, "legacy", 0));
    try t.expectEqual(1, command(31, 7, "authority", 0));
    views[0].native = 4321;
    views[0].observed = delivery.enabled;
    try t.expectEqual(1, command(31, 7, "", 0));
    try t.expectEqual(1, command(31, 7, "authority", 0));
    try t.expectEqual(1, Probe.subscribed);
    try t.expectEqualStrings("legacy", views[0].handler);
    for ([_]i32{ 19, 20, 22, 25, 26, 27 }) |op| try t.expectEqual(0, command(op, 7, "1", 100));
    removeForWindow(55);
    // A pending producer wake now sees only the replacement.
    drainLifecycle(null);
    try t.expectEqual(3, Probe.count);
    try t.expectEqual(1, command(18, 8, "", 0));
    var buf: [32]u8 = undefined;
    try t.expectEqual(0, event(7, 0, &buf));
}

test "guard installation precedes any target URL and cannot widen the original scheme" {
    const t = std.testing;
    const Mock = struct {
        created: usize = 0,
        loaded: usize = 0,
        removed: usize = 0,
        fail_load: bool = false,
        queued: usize = 0,
        drained: usize = 0,
        local: bool = false,
        var result: u32 = 0;
        var installed: bool = false;
        fn createWebview(self: *@This(), opts: eb.WebviewOptions) !u32 {
            try t.expect(opts.url.len == 0 and opts.sandbox);
            try t.expect(opts.allowed_protocols.views == self.local and !opts.allowed_protocols.app_data);
            try t.expect(opts.callbacks.internal_bridge == null and opts.callbacks.host_bridge == null);
            try t.expect((opts.callbacks.event_bridge != null) == self.local);
            try t.expect((opts.preload.len > 0) == self.local);
            installed = false;
            self.created += 1;
            return 123;
        }
        fn install(id: u32, rules: [*:0]const u8, check: eb.DecideNavigationHandler) callconv(.c) u32 {
            std.debug.assert(id == 123 and !installed);
            std.debug.assert(std.mem.eql(u8, std.mem.span(rules), "[\"^*\",\"https://example.org/*\"]"));
            std.debug.assert(check(id, "https://example.org/") != check(id, "views://main/index.html"));
            for ([_][*:0]const u8{ "http://example.org/", "https://user:pass@example.org", "https://", "https:///bad", "views://main/%2e%2e", "file:///tmp/test", "javascript:x", "data:text/plain,hi" }) |url|
                std.debug.assert(check(id, url) == 0);
            installed = true;
            return result;
        }
        fn loadURLInWebview(self: *@This(), id: u32, url: []const u8) !void {
            try t.expect(id == 123 and installed);
            try t.expectEqualStrings(if (self.local) "views://main/index.html" else "https://example.org/", url);
            if (self.fail_load) return error.TestLoadFailed;
            self.loaded += 1;
        }
        const Record = struct {
            drained: *usize,
            fn deinit(self: @This()) void {
                self.drained.* += 1;
            }
        };
        fn readWebviewLifecycleEvent(self: *@This(), id: u32) !Record {
            try t.expectEqual(123, id);
            if (self.queued == 0) return error.InvalidHandle;
            self.queued -= 1;
            return .{ .drained = &self.drained };
        }
        fn removeWebview(self: *@This(), id: u32) !void {
            try t.expectEqual(123, id);
            self.removed += 1;
            self.queued += 1; // destroyed
        }
    };
    var host = Mock{};
    const opts = eb.WebviewOptions{ .window_id = 1, .preload = "local only", .sandbox = false };
    views[0] = .{ .handle = 9 };
    const view = &views[0];
    defer view.release();
    const url = "https://example.org/";
    try t.expectEqual(0, command(24, 9, "[42]", 0));
    try t.expectError(error.InvalidNavigationRules, guardedLoad(&host, Mock.install, view, opts, url));
    try t.expectEqual(1, command(24, 9, "[\"*\"]", 0));
    try t.expectEqual(1, command(24, 9,
        \\[ "\u005e*", "https:\/\/example.org/*" ]
    , 0));
    try t.expectError(error.NavigationGuardUnavailable, guardedLoad(&host, null, view, opts, url));
    try t.expectEqual(0, host.created);
    view.observed = true;
    Mock.result = 1;
    try t.expectError(error.NavigationGuardUnavailable, guardedLoad(&host, Mock.install, view, opts, url));
    try t.expectEqual(1, host.removed);
    try t.expectEqual(0, host.loaded);
    try t.expectEqual(1, host.drained);
    Mock.result = 0;
    host.fail_load = true;
    host.queued = 1; // A synchronous native record before load failed.
    try t.expectError(error.TestLoadFailed, guardedLoad(&host, Mock.install, view, opts, url));
    try t.expectEqual(2, host.removed);
    try t.expectEqual(3, host.drained);
    try t.expectEqual(0, host.queued);
    host.fail_load = false;
    try t.expectEqual(123, try guardedLoad(&host, Mock.install, view, opts, url));
    for ([_]i32{ 19, 20, 22, 25, 26, 27 }) |op| try t.expectEqual(0, command(op, 9, "test", 0));
    try t.expectEqual(0, command(2, 9, "views://main/index.html", 0));
    view.local = true;
    host.local = true;
    try t.expectEqual(123, try guardedLoad(&host, Mock.install, view, opts, "views://main/index.html"));
    try t.expectEqual(0, command(2, 9, url, 0));
    try t.expectEqual(2, host.loaded);
}

test "only bundled views with observed completed navigation can request output" {
    const t = std.testing;
    const v = &views[0];
    v.* = .{ .handle = 7, .native = 42, .parent = 5 };
    defer v.release();
    const cb = struct {
        fn done(_: []const u8, _: i32, _: i32) void {
            unreachable;
        }
    }.done;
    try t.expectEqual(0, outputs.capabilities(7));
    try t.expectEqual(-2, outputs.request(7, 2, "done", &.{}, cb));
    v.local = true;
    try t.expectEqual(-1, outputs.request(7, 2, "done", &.{}, cb));
    var record = eb.WebviewLifecycleEvent{ .webviewId = 42, .sequence = 1, .navigationId = 1, .documentEpoch = 5, .phase = .finished, .url = "https://example.org/", .code = 0, .reason = "" };
    deliverLifecycle(v, record);
    try t.expectEqual(0, v.ready_epoch);
    record.url = "views://main/index.html";
    record.sequence += 1;
    deliverLifecycle(v, record);
    try t.expectEqual(5, v.ready_epoch);
    record.phase = .started;
    record.sequence += 1;
    deliverLifecycle(v, record);
    try t.expectEqual(0, v.ready_epoch);
}

const TestAlarm = struct {
    var time: i64 = 0;
    var due: ?i64 = null;
    var changes: usize = 0;
    var fired: usize = 0;
    var hits: usize = 0;
    var posts: usize = 0;
    var reject_post = false;

    fn setup() !void {
        std.debug.assert(due == null and rpc_armed == null and !rpc_rearm_pending);
        posts = 0;
        reject_post = false;
        time = 0;
        changes = 0;
        fired = 0;
        hits = 0;
        callback = receive;
        views[0] = .{ .handle = 1, .parent = 8, .native = 10, .local = true, .handler = try a.dupe(u8, "first") };
    }
    fn receive(_: []const u8, _: i32) void {
        hits += 1;
    }
    fn arm(ms: ?u32) void {
        changes += 1;
        due = if (ms) |delay| time + delay else null;
    }
    fn post() bool {
        posts += 1;
        return !reject_post;
    }
    fn flush() void {
        if (rpc_rearm_pending) flushRpcRearm(null);
    }
    fn fire(at: i64) void {
        time = at;
        due = null;
        fired += 1;
        checkRpc();
    }
    fn advance(end: i64) void {
        flush();
        while (due) |at| {
            if (at > end) break;
            fire(at);
        }
        time = end;
    }
};

test "RPC deadlines use one earliest alarm and withdraw it on the final reply" {
    const t = std.testing;
    try TestAlarm.setup();
    defer views[0].release();

    try t.expectEqual(1, command(27, 1, "1", 5000));
    try t.expectEqual(0, command(27, 1, "1", 10));
    try t.expectEqual(0, command(27, 1, "2", 60001));
    try t.expectEqual(1, command(27, 1, "2", 60000));
    try t.expectEqual(1, TestAlarm.changes);
    TestAlarm.advance(4999);
    try t.expectEqual(0, TestAlarm.fired);
    TestAlarm.advance(5000);
    try t.expectEqual(1, TestAlarm.hits);
    try t.expectEqual(1, TestAlarm.fired);
    try t.expectEqual(0, command(27, 1, "1", 0));
    try t.expectEqual(1, command(27, 1, "3", 1));
    try t.expectEqual(5001, TestAlarm.due.?);
    try t.expectEqual(1, command(27, 1, "3", 0));
    TestAlarm.flush();
    try t.expectEqual(60000, TestAlarm.due.?);
    TestAlarm.fire(5001); // A stale wake must rearm for the remaining deadline.
    try t.expectEqual(1, TestAlarm.hits);
    try t.expectEqual(60000, TestAlarm.due.?);
    try t.expectEqual(1, command(27, 1, "2", 0));
    for (0..100) |_| {
        try t.expectEqual(1, command(27, 1, "1", 5000));
        TestAlarm.advance(TestAlarm.time + 1);
        try t.expectEqual(1, command(27, 1, "1", 0));
    }
    TestAlarm.advance(60000);
    try t.expectEqual(2, TestAlarm.fired);
    try t.expect(TestAlarm.due == null);
}

test "RPC deadlines survive deletion of another view and stop on renderer loss" {
    const t = std.testing;
    try TestAlarm.setup();
    defer views[0].release();
    views[1] = .{ .handle = 2, .parent = 9, .native = 11, .local = true };
    defer views[1].release();
    try t.expectEqual(1, command(27, 1, "1", 25));
    try t.expectEqual(1, command(27, 2, "1", 25));
    try t.expectEqual(1, command(27, 2, "2", 100));
    removeForWindow(8);
    try t.expectEqual(1, TestAlarm.changes);
    try t.expectEqual(1, command(27, 2, "1", 0));
    TestAlarm.flush();
    try t.expectEqual(100, TestAlarm.due.?);
    deliverLifecycle(&views[1], .{ .webviewId = 11, .sequence = 1, .phase = .@"renderer-gone", .documentEpoch = 0, .navigationId = 0, .url = "", .reason = "", .code = 0 });
    try t.expect(TestAlarm.due == null);
    try t.expectEqual(0, command(27, 2, "2", 10));
    TestAlarm.advance(100);
    try t.expectEqual(0, TestAlarm.fired);
}

test "RPC deadlines tolerate reentrant cancellation, ID reuse and window removal" {
    const Probe = struct {
        fn receive(_: []const u8, id: i32) void {
            const t = std.testing;
            TestAlarm.hits += 1;
            var buf: [16]u8 = undefined;
            const n = event(id, 0, &buf);
            t.expectEqualStrings("rpc-timeout", buf[0..@intCast(n)]) catch unreachable;
            t.expectEqual(1, event(id, 1, &buf)) catch unreachable;
            if (TestAlarm.hits == 1) {
                const other = if (buf[0] == '1') "2" else "1";
                t.expectEqual(1, command(27, id, other, 0)) catch unreachable;
                t.expectEqual(1, command(27, id, buf[0..1], 10)) catch unreachable;
                checkRpc();
                t.expect(TestAlarm.due == null) catch unreachable;
            } else removeForWindow(8);
        }
    };
    const t = std.testing;
    try TestAlarm.setup();
    defer views[0].release();
    callback = Probe.receive;
    try t.expectEqual(1, command(27, 1, "1", 20));
    try t.expectEqual(1, command(27, 1, "2", 20));
    try t.expectEqual(1, command(27, 1, "3", 100));
    TestAlarm.advance(20);
    try t.expectEqual(1, TestAlarm.hits);
    try t.expectEqual(30, TestAlarm.due.?);
    TestAlarm.advance(100);
    try t.expectEqual(2, TestAlarm.hits);
    try t.expectEqual(2, TestAlarm.fired);
    try t.expect(lookup(1) == null and TestAlarm.due == null);
}

test "RPC deadlines coalesce a reply burst and preempt a queued update" {
    const t = std.testing;
    try TestAlarm.setup();
    defer views[0].release();
    for (0..256) |_| {
        try t.expectEqual(1, command(27, 1, "1", 5000));
        try t.expectEqual(1, command(27, 1, "1", 0));
        try t.expectEqual(0, command(27, 1, "1", 0));
    }
    try t.expectEqual(1, TestAlarm.posts);
    try t.expectEqual(1, TestAlarm.changes);
    TestAlarm.flush();
    try t.expectEqual(2, TestAlarm.changes);
    try t.expect(TestAlarm.due == null);

    try t.expectEqual(1, command(27, 1, "1", 50));
    try t.expectEqual(1, command(27, 1, "1", 0));
    try t.expectEqual(1, command(27, 1, "1", 100));
    try t.expectEqual(1, command(27, 1, "2", 5));
    try t.expectEqual(5, TestAlarm.due.?);
    // The alarm can win the race against the queued update.
    TestAlarm.fire(5);
    try t.expectEqual(1, TestAlarm.hits);
    TestAlarm.flush();
    try t.expectEqual(100, TestAlarm.due.?);
    TestAlarm.advance(100);
    try t.expectEqual(2, TestAlarm.hits);
    try t.expect(TestAlarm.due == null);
}

test "RPC deadlines ignore a canceled wake and fall back if the UI queue is full" {
    const t = std.testing;
    try TestAlarm.setup();
    defer views[0].release();
    try t.expectEqual(1, command(27, 1, "1", 10));
    try t.expectEqual(1, command(27, 1, "1", 0));
    try t.expectEqual(1, command(27, 1, "1", 100));
    TestAlarm.fire(10);
    TestAlarm.flush();
    try t.expectEqual(0, TestAlarm.hits);
    try t.expectEqual(100, TestAlarm.due.?);
    TestAlarm.reject_post = true;
    try t.expectEqual(1, command(27, 1, "1", 0));
    try t.expect(!rpc_rearm_pending and TestAlarm.due == null);
}
