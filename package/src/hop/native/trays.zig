// Instance trays own only their callback registration. Core owns the menu,
// image, title and visibility, including recreation after hide/show.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const validMenu = @import("desktop.zig").validMenu;
const a = std.heap.c_allocator;

const Slot = struct { id: u32, handler: []u8 };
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
        pub fn frame(c: *Caller, handle: i32, ptr: i32) i32 {
            if (handle <= 0 or registry.find(@intCast(handle)) == null) return 0;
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
