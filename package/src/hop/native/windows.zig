// Native window IDs never cross the guest boundary. Commands run on the
// desktop queue to avoid reentering the guest while it holds the UI lock.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const Window = struct {
    id: i32 = -1,
    native: u32 = 0,
    handler: []const u8 = "",
};
const Message = struct {
    id: i32,
    op: i32,
    flags: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    text: []const u8 = "",
    x: i32 = 0,
    y: i32 = 0,
    event: i32 = 0,
    cleanup: u32 = 0,
};
const Callback = *const fn ([]const u8, i32, i32) void;
var core: *eb.Core = undefined;
var callback: Callback = undefined;
var detached: *const fn (u32) void = undefined;
var scene_blur: ?*const fn (i32) void = null;
var primary = Window{ .id = 0 };
var children: [32]Window = @splat(.{});
var serial: i32 = 0;
var queue: std.ArrayList(Message) = .empty;

pub fn init(host: *eb.Core, notify: Callback, cleanup: *const fn (u32) void, reset_input: ?*const fn (i32) void) void {
    core = host;
    callback = notify;
    detached = cleanup;
    scene_blur = reset_input;
}
pub fn attachPrimary(native: u32) void {
    primary.native = native;
    emit(&primary, 1);
}
pub fn hasOpenChildren() bool {
    for (children) |w| if (w.native != 0) return true;
    return false;
}
pub fn hasChildren() bool {
    for (children) |w| if (w.id > 0) return true;
    return false;
}
fn lookup(id: i32) ?*Window {
    if (id == 0) return &primary;
    if (id < 0) return null;
    for (&children) |*w| if (w.id == id) return w;
    return null;
}
pub fn resolve(id: i32) ?u32 {
    const w = lookup(id) orelse return null;
    return if (w.native == 0) null else w.native;
}
// Only BrowserWindow handles belonging to this guest qualify. Native IDs
// and unrelated windows created by the host must stay private. Slot reuse
// can put a newer child before an older one in the backing array.
pub fn listWindowIds(out: []u8) i32 {
    var ids: [children.len + 1]i32 = undefined;
    var n: usize = 0;
    if (primary.native != 0) {
        ids[0] = 0;
        n = 1;
    }
    for (children) |w| {
        if (w.id <= 0 or w.native == 0) continue;
        ids[n] = w.id;
        n += 1;
    }
    const bytes = std.mem.sliceAsBytes(ids[0..n]);
    if (bytes.len > out.len) return 0;
    std.mem.sort(i32, ids[0..n], {}, std.sort.asc(i32));
    @memcpy(out[0..bytes.len], bytes);
    // Reserve zero for an invalid buffer or a legacy host without this op.
    return @intCast(n + 1);
}

test "window list includes only live guest handles and sorts reused slots" {
    defer {
        primary = .{ .id = 0 };
        children = @splat(.{});
    }
    var ids: [4]i32 = @splat(-1);
    const out = std.mem.asBytes(&ids);
    try std.testing.expectEqual(1, listWindowIds(out));
    children[0] = .{ .id = 8, .native = 102 };
    children[1] = .{ .id = 5, .native = 101 };
    children[2] = .{ .id = 9 }; // Pending creation.
    try std.testing.expectEqual(0, listWindowIds(out[0..7]));
    try std.testing.expectEqual(-1, ids[0]);
    try std.testing.expectEqual(3, listWindowIds(out));
    try std.testing.expectEqualSlices(i32, &.{ 5, 8, -1, -1 }, &ids);
    attachPrimary(100);
    try std.testing.expectEqual(4, listWindowIds(out));
    try std.testing.expectEqualSlices(i32, &.{ 0, 5, 8, -1 }, &ids);
}

fn byNative(native: u32) ?*Window {
    if (native == 0) return null;
    if (primary.native == native) return &primary;
    for (&children) |*w| if (w.native == native) return w;
    return null;
}
fn post(m: Message) void {
    queue.append(a, m) catch @panic("Unable to enqueue window event");
    if (queue.items.len == 1) loop.post(0, null, dispatch);
}
fn dispatch(_: ?*anyopaque) callconv(.c) void {
    var batch = queue;
    queue = .empty;
    defer batch.deinit(a);
    for (batch.items) |m| {
        defer if (m.text.len > 0) a.free(m.text);
        if (m.cleanup != 0) detached(m.cleanup);
        if (m.event != 0) {
            if (m.text.len > 0 and (m.event == 2 or resolve(m.id) != null)) callback(m.text, m.id, m.event);
            continue;
        }
        if (m.op >= 25 and m.op <= 27) {
            const result = configure(core, m) catch |err| status(err);
            if (m.text.len != 0) callback(m.text, m.id, result);
            continue;
        }
        apply(m) catch |err| {
            std.log.warn("Spark window {d} operation {d}: {s}", .{ m.id, m.op, @errorName(err) });
            if (m.op == 0) if (lookup(m.id)) |w| release(w);
        };
    }
}
fn emit(w: *Window, event: i32) void {
    if (w.handler.len == 0) return;
    post(.{ .op = -1, .id = w.id, .event = event, .text = a.dupe(u8, w.handler) catch return });
}
fn release(w: *Window) void {
    post(.{ .op = -1, .id = w.id, .event = 2, .text = w.handler, .cleanup = w.native });
    w.* = .{};
}
fn closeRequested(native: u32) callconv(.c) void {
    const w = byNative(native) orelse return;
    if (w.handler.len == 0) {
        post(.{ .id = w.id, .op = 1 });
        return;
    }
    emit(w, 7);
}
fn closed(native: u32) callconv(.c) void {
    if (byNative(native)) |w| release(w);
}
fn focus(native: u32) callconv(.c) void {
    if (byNative(native)) |w| emit(w, 3);
}
fn blur(native: u32) callconv(.c) void {
    const w = byNative(native) orelse return;
    // Clear held controls before a later key-down can arrive. The guest's
    // blur handler remains queued and is optional even for a live scene.
    if (scene_blur) |reset| reset(w.id);
    emit(w, 4);
}
test "blur resets the live guest window even without a subscribed event handler" {
    const Mock = struct {
        var id: i32 = -1;
        fn reset(handle: i32) void {
            id = handle;
        }
    };
    const old = scene_blur;
    scene_blur = Mock.reset;
    defer {
        scene_blur = old;
        primary = .{ .id = 0 };
        children = @splat(.{});
    }
    primary.native = 100;
    children[0] = .{ .id = 8, .native = 102 };
    blur(100);
    try std.testing.expectEqual(0, Mock.id);
    blur(102);
    try std.testing.expectEqual(8, Mock.id);
    children[0] = .{ .id = 9, .native = 103 };
    blur(102);
    try std.testing.expectEqual(8, Mock.id);
    try std.testing.expectEqual(0, queue.items.len);
}

fn move(native: u32, _: f64, _: f64) callconv(.c) void {
    if (byNative(native)) |w| emit(w, 5);
}
fn resize(native: u32, _: f64, _: f64, _: f64, _: f64) callconv(.c) void {
    if (byNative(native)) |w| emit(w, 6);
}
pub const callbacks = eb.WindowCallbacks{ .close = closed, .focus = focus, .blur = blur, .move = move, .resize = resize };

fn apply(m: Message) !void {
    if (m.op == 0) {
        const w = lookup(m.id) orelse return;
        var handlers = callbacks;
        if (m.flags & 256 != 0) handlers.should_close = closeRequested;
        w.native = try core.createWindow(.{
            .title = m.text,
            .frame = .{ .width = @floatFromInt(m.x), .height = @floatFromInt(m.y) },
            .centered = true,
            .hidden = m.flags & 1 != 0,
            .activate = m.flags & 3 == 0,
            .transparent = m.flags & 4 != 0,
            .style = .{
                .resizable = m.flags & 8 == 0,
                .closable = m.flags & 16 == 0,
                .miniaturizable = m.flags & 32 == 0,
                .titled = m.flags & 64 == 0,
                .full_size_content_view = m.flags & 192 != 0,
            },
            .title_bar_style = if (m.flags & 64 != 0) "hidden" else if (m.flags & 128 != 0) "hiddenInset" else "default",
            .callbacks = handlers,
        });
        if (w.native == 0) return error.NoWindow;
        emit(w, 1);
        return;
    }
    const id = resolve(m.id) orelse return;
    switch (m.op) {
        1 => try core.closeWindow(id),
        2 => try core.showWindow(id, true),
        3 => try core.hideWindow(id),
        4 => try core.activateWindow(id),
        5 => try core.setWindowPosition(id, @floatFromInt(m.x), @floatFromInt(m.y)),
        6 => try core.setWindowSize(id, @floatFromInt(m.x), @floatFromInt(m.y)),
        7 => try core.maximizeWindow(id),
        8 => try core.minimizeWindow(id),
        9 => {
            if (core.isWindowFullScreen(id)) try core.setWindowFullScreen(id, false);
            if (core.isWindowMaximized(id)) try core.unmaximizeWindow(id);
            try core.restoreWindow(id);
            try core.showWindow(id, true);
        },
        10 => try core.setWindowFullScreen(id, m.x != 0),
        11 => try core.setWindowAlwaysOnTop(id, m.x != 0),
        12 => try core.setWindowTitle(id, m.text),
        13 => try core.centerWindow(id),
        17 => try core.requestWindowClose(id),
        18 => try core.setWindowFrame(id, .{ .x = @floatFromInt(m.x), .y = @floatFromInt(m.y), .width = @floatFromInt(m.width), .height = @floatFromInt(m.height) }),
        19 => try core.setWindowVisibleOnAllWorkspaces(id, m.x != 0),
        21 => try core.setWindowButtonPosition(id, @floatFromInt(m.x), @floatFromInt(m.y)),
        else => unreachable,
    }
}
// Window mutations may synchronously cause native events. Resolve each
// guest ID again on the desktop queue and never fall back to a raw OS ID.
fn configure(host: anytype, m: Message) !i32 {
    const id = resolve(m.id) orelse return error.InvalidHandle;
    switch (m.op) {
        25 => try host.setWindowContentLimits(id, @floatFromInt(m.x), @floatFromInt(m.y), @floatFromInt(m.width), @floatFromInt(m.height)),
        26 => try host.setWindowResizable(id, m.x != 0),
        27 => {
            const parent = if (m.x == -1) 0 else resolve(m.x) orelse return error.InvalidHandle;
            try host.setWindowParent(id, parent, m.y != 0);
        },
        else => return error.InvalidArgument,
    }
    return 0;
}

pub fn status(err: anyerror) i32 {
    return switch (err) {
        error.Unavailable, error.MissingCoreSymbol => 1,
        error.Denied => 2,
        error.Cancelled => 3,
        error.InvalidArgument => 5,
        error.InvalidHandle => 6,
        error.BufferTooSmall => 7,
        error.WouldBlock => 8,
        error.Closed => 9,
        else => 4,
    };
}

fn state(id: u32) i32 {
    var mask: i32 = 1;
    if (core.isWindowVisible(id)) mask |= 2;
    if (core.isWindowMinimized(id)) mask |= 4;
    if (core.isWindowMaximized(id)) mask |= 8;
    if (core.isWindowFullScreen(id)) mask |= 16;
    if (core.isWindowAlwaysOnTop(id)) mask |= 32;
    return mask;
}
pub fn command(op: i32, handle: i32, text: []const u8, x: i32, y: i32, out: ?[]u8) i32 {
    if ((op == 0 or op == 6) and (x < 64 or y < 64 or x > 8192 or y > 8192)) return if (op == 0) -1 else 0;
    // The enumerated-window API accepts only live guest windows. Do not
    // query all five native window flags just to verify membership.
    if (op == 32) {
        if (resolve(handle) == null or queue.items.len >= 1024) return 0;
        post(.{ .id = handle, .op = 4 });
        return 1;
    }
    if (op == 15) return state(resolve(handle) orelse return 0);
    if (op == 23) {
        const dest = out orelse return 0;
        const size = core.lib.lookup(*const fn (u32, *f64, *f64) callconv(.c) void, "getWindowContentSize") orelse return 0;
        var values = [4]f64{ 0, 0, 0, 0 };
        size(resolve(handle) orelse return 0, &values[2], &values[3]);
        if (values[2] <= 0 or values[3] <= 0) return 0;
        @memcpy(dest, std.mem.asBytes(&values));
        return 1;
    }
    if (op == 16) {
        const dest = out orelse return 0;
        const rect = core.getWindowFrame(resolve(handle) orelse return 0) catch return 0;
        const values = [4]f64{ rect.x, rect.y, rect.width, rect.height };
        @memcpy(dest, std.mem.asBytes(&values));
        return 1;
    }
    if (op >= 25 and op <= 27) {
        if (queue.items.len >= 1024 or lookup(handle) == null) return 0;
        var m = Message{ .op = op, .id = handle, .x = x, .y = y };
        if (op == 25) {
            const input = out orelse return 0;
            if (input.len != 16) return 0;
            const limits = std.mem.bytesToValue([4]i32, input);
            for (limits) |v| if (v < 0 or v > 1_000_000) return 0;
            const min_w, const min_h, const max_w, const max_h = limits;
            if ((max_w != 0 and min_w > max_w) or (max_h != 0 and min_h > max_h)) return 0;
            m.x = min_w;
            m.y = min_h;
            m.width = max_w;
            m.height = max_h;
        } else if (op == 26) {
            if (x != 0 and x != 1) return 0;
        } else {
            if (y != 0 and y != 1) return 0;
            if (x == handle or (if (x == -1) y != 0 else lookup(x) == null)) return 0;
        }
        if (text.len > 0) m.text = a.dupe(u8, text) catch return 0;
        post(m);
        return 1;
    }
    if (op >= 19 and @import("builtin").os.tag != .macos) return 0;
    if (op == 20) return @intFromBool(core.isWindowVisibleOnAllWorkspaces(resolve(handle) orelse return 0));
    if (op == 22) {
        const dest = out orelse return 0;
        const point = core.getWindowButtonPosition(resolve(handle) orelse return 0) catch return 0;
        const values = [2]f64{ point.x, point.y };
        @memcpy(dest, std.mem.asBytes(&values));
        return 1;
    }
    if (op < 0 or op > 21 or queue.items.len >= 1024) return if (op == 0) -1 else 0;
    if (op == 0) {
        if (handle < 0 or handle > 511 or handle & 192 == 192) return -1;
        for (&children) |*w| {
            if (w.id != -1) continue;
            if (serial == std.math.maxInt(i32)) return -1;
            serial += 1;
            w.id = serial;
            post(.{ .id = serial, .op = op, .flags = handle, .text = a.dupe(u8, text) catch {
                w.* = .{};
                return -1;
            }, .x = x, .y = y });
            return serial;
        }
        return -1;
    }
    const w = lookup(handle) orelse return 0;
    if (op == 18) {
        const comma = std.mem.indexOfScalar(u8, text, ',') orelse return 0;
        const width = std.fmt.parseInt(i32, text[0..comma], 10) catch return 0;
        const height = std.fmt.parseInt(i32, text[comma + 1 ..], 10) catch return 0;
        if (width < 64 or height < 64 or width > 8192 or height > 8192) return 0;
        post(.{ .id = handle, .op = op, .x = x, .y = y, .width = width, .height = height });
        return 1;
    }
    if (op == 14) {
        const handler = a.dupe(u8, text) catch return 0;
        a.free(w.handler);
        w.handler = handler;
        return 1;
    }
    post(.{ .id = handle, .op = op, .text = if (op == 12) a.dupe(u8, text) catch return 0 else "", .x = x, .y = y });
    return 1;
}

test "parent changes resolve only guest IDs and reject closed owners before dispatch" {
    const Fake = struct {
        owner: u32 = 42,
        fn setWindowParent(self: *@This(), child: u32, owner: u32, modal: bool) !void {
            try std.testing.expectEqual(105, child);
            try std.testing.expectEqual(owner != 0, modal);
            self.owner = owner;
        }
        fn setWindowContentLimits(_: *@This(), _: u32, _: f64, _: f64, _: f64, _: f64) !void {
            unreachable;
        }
        fn setWindowResizable(_: *@This(), _: u32, _: bool) !void {
            unreachable;
        }
    };
    var host = Fake{};
    primary.native = 100;
    children[0] = .{ .id = 5, .native = 105 };
    defer {
        primary.native = 0;
        children[0] = .{};
    }
    try std.testing.expectEqual(0, command(27, 5, "", 100, 1, null));
    try std.testing.expectEqual(0, command(27, 5, "", 5, 1, null));
    try std.testing.expectEqual(0, command(27, 5, "", -1, 1, null));
    try std.testing.expectEqual(0, command(32, 105, "", 0, 0, null));
    try std.testing.expectEqual(0, command(26, 105, "", 0, 0, null));
    var invalid = [4]i32{ 100, 10, 50, 0 };
    try std.testing.expectEqual(0, command(25, 5, "", 0, 0, std.mem.asBytes(&invalid)));
    const attach = Message{ .op = 27, .id = 5, .x = 0, .y = 1 };
    try std.testing.expectEqual(0, try configure(&host, attach));
    try std.testing.expectEqual(100, host.owner);
    primary.native = 0;
    try std.testing.expectError(error.InvalidHandle, configure(&host, attach));
    try std.testing.expectEqual(0, try configure(&host, .{ .op = 27, .id = 5, .x = -1 }));
    try std.testing.expectEqual(0, host.owner);
}

test "window restore can queue its frame but run out of room for maximize" {
    // Seed a nonempty queue so the first post does not need a platform loop.
    try std.testing.expectEqual(0, queue.items.len);
    defer {
        queue.deinit(a);
        queue = .empty;
    }
    try queue.append(a, .{ .id = 0, .op = 7 });
    for (1..1023) |_| try std.testing.expectEqual(1, command(7, 0, "", 0, 0, null));
    try std.testing.expectEqual(1, command(18, 0, "800,500", 0, 32, null));
    try std.testing.expectEqual(0, command(7, 0, "", 0, 0, null));
    try std.testing.expectEqual(1024, queue.items.len);
    try std.testing.expectEqual(18, queue.items[1023].op);
}
