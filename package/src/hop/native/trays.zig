// Instance trays own only their callback registration. Core owns the menu,
// image, title and visibility, including recreation after hide/show.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const validMenu = @import("desktop.zig").validMenu;
const a = std.heap.c_allocator;

const status = @import("windows.zig").status;
const Slot = struct {
    id: u32,
    handler: []u8,
    detail: ?[]const u8 = null, // borrowed from the validated export table
    generation: u64 = 0,
};
const Registry = struct {
    entries: [16]?Slot = @splat(null),

    fn freeSlot(self: *Registry) ?*?Slot {
        for (&self.entries) |*item| if (item.* == null) return item;
        return null;
    }

    fn find(self: *Registry, id: u32) ?*?Slot {
        for (&self.entries) |*item| if (item.*) |entry| {
            if (entry.id == id) return item;
        };
        return null;
    }
};

fn validAsset(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.indexOfAny(u8, part, "\\:") != null) return false;
    }
    return std.ascii.endsWithIgnoreCase(name, ".png") or std.ascii.endsWithIgnoreCase(name, ".ico");
}

fn imagePath(root: []const u8, name: []const u8) ![:0]u8 {
    if (name.len == 0) {
        const icon = if (@import("builtin").os.tag == .windows) "icon.ico" else "icon.png";
        return std.fs.path.joinZ(a, &.{ root, icon });
    }
    if (!validAsset(name)) return error.InvalidIcon;
    const path = try std.fs.path.joinZ(a, &.{ root, "app", "assets", name });
    errdefer a.free(path);
    const io = eb.defaultIo();
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size == 0 or stat.size > 8 << 20) return error.InvalidIcon;
    return path;
}

pub fn Trays(comptime Caller: type, comptime Host: type) type {
    return struct {
        const core = Host.backend;
        var registry: Registry = .{};
        var active: ?*Click = null;
        const Click = struct { id: u32, action: []u8 };

        pub fn owns(handle: i32) bool {
            return handle > 0 and registry.find(@intCast(handle)) != null;
        }
        pub fn hasTrays() bool {
            for (registry.entries) |entry| if (entry != null) return true;
            return false;
        }
        fn receive(id: u32, ptr: [*:0]const u8) callconv(.c) void {
            // Windows can dispatch from another thread. Touch only copied
            // values here. Resolve ownership on the UI loop after returning.
            const event = a.create(Click) catch return;
            event.* = .{ .id = id, .action = a.dupe(u8, std.mem.span(ptr)) catch {
                a.destroy(event);
                return;
            } };
            loop.post(0, event, dispatch);
        }
        fn dispatch(ctx: ?*anyopaque) callconv(.c) void {
            const event: *Click = @ptrCast(@alignCast(ctx.?));
            defer a.destroy(event);
            defer a.free(event.action);
            const slot = registry.find(event.id) orelse return;
            if (slot.*.?.handler.len == 0) return;
            // The guest may remove this tray while its callback is running.
            const handler = a.dupe(u8, slot.*.?.handler) catch return;
            defer a.free(handler);
            active = event;
            defer active = null;
            Host.dispatch(handler, @intCast(event.id));
        }
        pub fn eventAction(c: *Caller, id: i32, ptr: i32, cap: i32) i32 {
            const event = active orelse return 0;
            if (id != event.id) return 0;
            if (cap == 0) return @intCast(event.action.len);
            const bytes = Host.output(c, ptr, cap) orelse return 0;
            if (event.action.len > bytes.len) return 0;
            @memcpy(bytes[0..event.action.len], event.action);
            return @intCast(event.action.len);
        }
        pub fn create(c: *Caller, title_ptr: i32, handler_ptr: i32, image_ptr: i32, template: i32, size: i32) i32 {
            if (size < 8 or size > 128) return 0;
            const slot = registry.freeSlot() orelse return 0;
            const title = Host.read(c, title_ptr) catch return 0;
            defer a.free(title);
            const title_z = a.dupeSentinel(u8, title, 0) catch return 0;
            defer a.free(title_z);
            const image = Host.read(c, image_ptr) catch return 0;
            defer a.free(image);
            const path = imagePath(Host.paths_ptr.resources_dir, image) catch return 0;
            defer a.free(path);
            const handler = Host.read(c, handler_ptr) catch return 0;
            const id = core.symbols.create_tray(title_z.ptr, path.ptr, template != 0, @intCast(size), @intCast(size), receive);
            if (id == 0 or id > std.math.maxInt(i32)) {
                if (id != 0) core.removeTray(id) catch {};
                a.free(handler);
                return 0;
            }
            slot.* = .{ .id = id, .handler = handler };
            return @intCast(id);
        }

        fn set(comptime symbol: [:0]const u8, id: u32, value: [:0]const u8) !void {
            const apply = core.lib.lookup(*const fn (u32, [*:0]const u8) callconv(.c) void, symbol) orelse return error.MissingTrayMethod;
            apply(id, value.ptr);
            if (core.symbols.last_error()[0] != 0) return error.TrayUpdateFailed;
        }
        pub fn action(c: *Caller, handle: i32, op: i32, ptr: i32) i32 {
            if (handle <= 0) return 0;
            const id: u32 = @intCast(handle);
            const slot = registry.find(id) orelse return 0;
            switch (op) {
                0 => {},
                1 => core.showTray(id) catch return 0,
                2 => core.hideTray(id) catch return 0,
                3, 5, 6 => {
                    const value = Host.read(c, ptr) catch return 0;
                    defer a.free(value);
                    if (op == 3) {
                        core.setTrayTitle(id, value) catch return 0;
                    } else if (op == 5) {
                        const path = imagePath(Host.paths_ptr.resources_dir, value) catch return 0;
                        defer a.free(path);
                        set("setTrayImage", id, path) catch return 0;
                    } else {
                        const parsed = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return 0;
                        defer parsed.deinit();
                        if (!validMenu(parsed.value, 0)) return 0;
                        const json = a.dupeSentinel(u8, value, 0) catch return 0;
                        defer a.free(json);
                        set("setTrayMenu", id, json) catch return 0;
                    }
                },
                4 => {
                    core.removeTray(id) catch return 0;
                    a.free(slot.*.?.handler);
                    slot.* = null;
                },
                else => return 0,
            }
            return 1;
        }
        // Only the desktop loop touches tray slots. The native callback may
        // run off-thread and its payload expires before the next loop turn.
        const Detail = struct { id: u32, generation: u64, flags: i32 };
        var revision = std.atomic.Value(u64).init(0);
        fn clicked(id: u32, ptr: [*:0]const u8) callconv(.c) void {
            const generation = revision.load(.acquire);
            const click = eb.TrayClick.parse(std.mem.span(ptr)) catch return;
            const detail = a.create(Detail) catch return;
            var flags: i32 = @intCast(@backingInt(click.button));
            if (click.shift) flags |= 4;
            if (click.control) flags |= 8;
            if (click.alt) flags |= 16;
            if (click.meta) flags |= 32;
            detail.* = .{ .id = id, .generation = generation, .flags = flags };
            if (!Host.post(0, detail, deliver)) a.destroy(detail);
        }

        fn deliver(ctx: ?*anyopaque) callconv(.c) void {
            const event: *Detail = @ptrCast(@alignCast(ctx.?));
            defer a.destroy(event);
            const slot = registry.find(event.id) orelse return;
            if (event.generation < slot.*.?.generation) return;
            const action_name = slot.*.?.detail orelse return;
            Host.pair(action_name, @intCast(event.id), event.flags);
        }

        pub fn control(c: *Caller, handle: i32, op: i32, ptr: i32, arg: i32) i32 {
            if (!Host.running.*) return -2;
            if (handle <= 0) return -6;
            const id: u32 = @intCast(handle);
            const slot = registry.find(id) orelse return -6;
            switch (op) {
                0, 1, 2 => {
                    const value = Host.read(c, ptr) catch return -5;
                    defer a.free(value);
                    switch (op) {
                        0 => core.setTrayTooltip(id, value) catch |err| return -status(err),
                        1 => {
                            const name = if (value.len == 0) null else Host.findPair(value) orelse return -5;
                            if (name != null and !loop.canPostFromWorker()) return -1;
                            core.setTrayClickHandler(id, if (name != null) clicked else null) catch |err| return -status(err);
                            slot.*.?.detail = name;
                            slot.*.?.generation = revision.fetchAdd(1, .acq_rel) + 1;
                        },
                        else => {
                            const parsed = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return -5;
                            defer parsed.deinit();
                            if (!validMenu(parsed.value, 0)) return -5;
                            core.updateTrayMenuJson(id, value) catch |err| return -status(err);
                        },
                    }
                },
                3 => {
                    if (arg < 0 or arg > 4) return -5;
                    core.setTrayMenuTrigger(id, @fromBackingInt(@intCast(@as(u32, @intCast(arg))))) catch |err| return -status(err);
                },
                4, 5, 6 => {
                    const position: eb.TrayMenuPosition = switch (op) {
                        4 => .tray,
                        5 => .cursor,
                        else => blk: {
                            const dest = Host.output(c, arg, 16) orelse return -5;
                            const coords = std.mem.bytesToValue([2]f64, dest[0..16]);
                            break :blk .{ .point = .{ .x = coords[0], .y = coords[1] } };
                        },
                    };
                    core.popupTrayMenu(id, position) catch |err| return -status(err);
                },
                7, 8 => {
                    const dest = Host.output(c, arg, 32) orelse return -5;
                    const bounds = if (op == 7) core.getTrayBoundsLogical(id) catch |err| return -status(err) else blk: {
                        const dims = std.mem.bytesToValue([3]f64, dest[0..24]);
                        break :blk core.getTrayPopupBounds(id, dims[0], dims[1], dims[2]) catch |err| return -status(err);
                    };
                    const result = [4]f64{ bounds.x, bounds.y, bounds.width, bounds.height };
                    @memcpy(dest, std.mem.asBytes(&result));
                },
                else => return -5,
            }
            return 0;
        }

        pub fn frame(c: *Caller, handle: i32, ptr: i32) i32 {
            if (!owns(handle)) return 0;
            const dest = Host.output(c, ptr, 32) orelse return 0;
            const bounds = core.getTrayBounds(@intCast(handle)) catch return 0;
            if (bounds.width <= 0 or bounds.height <= 0) return 0;
            const values = [4]f64{ bounds.x, bounds.y, bounds.width, bounds.height };
            @memcpy(dest, std.mem.asBytes(&values));
            return 1;
        }
    };
}

test "menu events target only their active tray and skip removed handles" {
    const Probe = struct {
        const Api = Trays(void, @This());
        var calls: u32 = 0;
        var buf: [32]u8 = undefined;
        pub fn output(_: *void, _: i32, cap: i32) ?[]u8 {
            return buf[0..@intCast(cap)];
        }
        pub fn dispatch(handler: []const u8, id: i32) void {
            var c: void = {};
            // Remove the current tray from inside its own callback.
            const slot = Api.registry.find(@intCast(id)).?;
            a.free(slot.*.?.handler);
            slot.* = null;
            const other: i32 = if (id == 1) 2 else 1;
            if (Api.eventAction(&c, other, 0, 0) != 0) return;
            if (Api.eventAction(&c, id, 0, 0) != 4 or Api.eventAction(&c, id, 0, 3) != 0) return;
            if (Api.eventAction(&c, id, 0, 4) != 4 or !std.mem.eql(u8, buf[0..4], "open")) return;
            if (std.mem.eql(u8, handler, if (id == 1) "one" else "two")) calls += 1;
        }
        fn emit(id: u32) !void {
            const click = try a.create(Api.Click);
            click.* = .{ .id = id, .action = try a.dupe(u8, "open") };
            Api.dispatch(click);
        }
    };
    var registry = &Probe.Api.registry;
    registry.freeSlot().?.* = .{ .id = 1, .handler = try a.dupe(u8, "one") };
    registry.freeSlot().?.* = .{ .id = 2, .handler = try a.dupe(u8, "two") };
    try Probe.emit(2);
    try Probe.emit(2);
    try std.testing.expectEqual(1, Probe.calls);
    try std.testing.expect(Probe.Api.hasTrays());
    try Probe.emit(1);
    try std.testing.expectEqual(2, Probe.calls);
    try std.testing.expect(!Probe.Api.hasTrays());
    try std.testing.expect(Probe.Api.active == null);
}

test "tray icons are packaged assets" {
    try std.testing.expect(validAsset("tray/cloud.png"));
    try std.testing.expect(validAsset("cloud.ICO"));
    for ([_][]const u8{ "../cloud.png", "icons/../cloud.png", "/cloud.png", "C:/cloud.ico", "icons\\a.png", "cloud.json", ".secret.png", "https://example.org/cloud.png" }) |bad| {
        try std.testing.expect(!validAsset(bad));
    }
}

test "tray controls isolate click subscribers, validate menus and preserve negative coordinates" {
    const t = std.testing;
    const Mock = struct {
        const Api = Trays(void, @This());
        const running = &enabled;
        var enabled = true;
        var backend = @This(){};
        var text: []const u8 = "clicked";
        var bytes: [33]u8 = undefined;
        var hook: ?eb.TrayClickHandler = null;
        var queued: ?*anyopaque = null;
        var clicks: u32 = 0;
        var updates: u32 = 0;
        fn post(_: u32, ctx: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
            queued = ctx;
            return true;
        }
        fn read(_: *void, _: i32) ![]u8 {
            return a.dupe(u8, text);
        }
        fn output(_: *void, _: i32, cap: i32) ?[]u8 {
            return bytes[1..][0..@intCast(cap)];
        }
        fn findPair(name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "clicked")) "clicked" else null;
        }
        fn pair(handler: []const u8, id: i32, flags: i32) void {
            t.expectEqualStrings("clicked", handler) catch unreachable;
            t.expectEqual(7, id) catch unreachable;
            t.expectEqual(2 | 4 | 32, flags) catch unreachable;
            clicks += 1;
        }
        fn setTrayClickHandler(_: @This(), id: u32, next: ?eb.TrayClickHandler) !void {
            try t.expectEqual(7, id);
            hook = next;
        }
        fn setTrayTooltip(_: @This(), _: u32, _: []const u8) !void {
            return error.Unavailable;
        }
        fn setTrayMenuTrigger(_: @This(), _: u32, trigger: eb.TrayMenuTrigger) !void {
            try t.expectEqual(.manual, trigger);
        }
        fn updateTrayMenuJson(_: @This(), _: u32, _: []const u8) !void {
            updates += 1;
        }
        fn popupTrayMenu(_: @This(), _: u32, position: eb.TrayMenuPosition) !void {
            try t.expectEqual(-200.5, position.point.x);
            try t.expectEqual(16, position.point.y);
        }
        fn getTrayBoundsLogical(_: @This(), _: u32) !eb.Rect {
            return error.Unavailable;
        }
        fn getTrayPopupBounds(_: @This(), _: u32, w: f64, h: f64, gap: f64) !eb.Rect {
            try t.expect(w == 80 and h == 30 and gap == 4);
            return .{ .x = -200.5, .y = 16, .width = w, .height = h };
        }
    };
    const api = Mock.Api;
    var c: void = {};
    api.registry.entries[0] = .{ .id = 7, .handler = &.{} };
    try t.expectEqual(-6, api.control(&c, 8, 1, 0, 0));
    try t.expectEqual(-1, api.control(&c, 7, 0, 0, 0));
    try t.expectEqual(0, api.control(&c, 7, 1, 0, 0));
    Mock.hook.?(7, "{}");
    try t.expect(Mock.queued == null);
    const click = "{\"button\":2,\"modifiers\":9}";
    Mock.hook.?(7, click);
    try t.expectEqual(0, Mock.clicks);
    api.deliver(Mock.queued);
    try t.expectEqual(1, Mock.clicks);
    Mock.hook.?(7, click);
    Mock.text = "";
    try t.expectEqual(0, api.control(&c, 7, 1, 0, 0));
    try t.expect(Mock.hook == null);
    Mock.text = "clicked";
    try t.expectEqual(0, api.control(&c, 7, 1, 0, 0));
    api.deliver(Mock.queued);
    try t.expectEqual(1, Mock.clicks);
    Mock.text = "[{\"label\":false}]";
    try t.expectEqual(-5, api.control(&c, 7, 2, 0, 0));
    Mock.text = "[{\"label\":\"OK\"}]";
    try t.expectEqual(0, api.control(&c, 7, 2, 0, 0));
    try t.expectEqual(1, Mock.updates);
    try t.expectEqual(-5, api.control(&c, 7, 3, 0, 5));
    try t.expectEqual(0, api.control(&c, 7, 3, 0, 4));
    try t.expectEqual(-1, api.control(&c, 7, 7, 0, 0));
    @memcpy(Mock.bytes[1..], std.mem.asBytes(&[4]f64{ 80, 30, 4, 0 }));
    try t.expectEqual(0, api.control(&c, 7, 8, 0, 0));
    try t.expectEqual(0, api.control(&c, 7, 6, 0, 0));
    Mock.hook.?(7, click);
    api.registry.entries[0] = null;
    api.deliver(Mock.queued);
    try t.expectEqual(1, Mock.clicks);
}
