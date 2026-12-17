// Core delivers borrowed UTF-8. Hold an owned copy until the event
// loop can invoke the guest and expose metadata only during that callback.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const mac = @import("builtin").os.tag == .macos;

const Options = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8 = "",
    subtitle: []const u8 = "",
    silent: bool = false,
    showWhenFocused: bool = true,
    data: ?std.json.Value = null,

    fn parse(allocator: std.mem.Allocator, json: []const u8) !Options {
        const value = try std.json.parseFromSliceLeaky(Options, allocator, json, .{ .ignore_unknown_fields = true });
        if (value.id.len == 0 or value.id.len > 256) return error.InvalidId;
        for ([_][]const u8{ value.title, value.body, value.subtitle }) |s| {
            if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidText;
        }
        return value;
    }
};

const Click = struct {
    id: []const u8,
    action: []const u8,
    data: []const u8,

    fn parse(allocator: std.mem.Allocator, json: []const u8) !Click {
        const obj = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        if (obj != .object) return error.InvalidResponse;
        const id = obj.object.get("id") orelse return error.MissingId;
        const action = obj.object.get("actionIdentifier") orelse return error.MissingAction;
        if (id != .string or action != .string) return error.InvalidResponse;
        return .{
            .id = id.string,
            .action = action.string,
            .data = if (obj.object.get("data")) |v| try std.json.Stringify.valueAlloc(allocator, v, .{}) else "",
        };
    }
};

pub fn Notifications(comptime Caller: type, comptime Host: type) type {
    return struct {
        const Register = *const fn (?eb.WebviewPostMessageHandler) callconv(.c) bool;
        const Submit = *const fn ([*:0]const u8) callconv(.c) bool;
        var handler: ?[]u8 = null;
        var current: ?Click = null;

        pub fn capabilities(_: *Caller) i32 {
            if (Host.backend.lib.lookup(Register, "setNotificationHandler") == null or
                Host.backend.lib.lookup(Submit, "showNotificationWithOptions") == null) return 0;
            const Probe = *const fn () callconv(.c) i32;
            if (Host.backend.lib.lookup(Probe, "notificationCapabilities")) |probe| return probe();
            // Older cores supported the full contract only on macOS.
            return if (mac) 3 else 0;
        }
        pub fn listen(c: *Caller, ptr: i32) i32 {
            if (capabilities(c) & 1 == 0) return 0;
            const register = Host.backend.lib.lookup(Register, "setNotificationHandler") orelse return 0;
            const name = Host.read(c, ptr) catch return 0;
            if (!register(if (name.len == 0) null else receive)) {
                a.free(name);
                return 0;
            }
            if (handler) |old| a.free(old);
            handler = if (name.len == 0) null else name;
            return 1;
        }
        fn receive(_: u32, payload: [*:0]const u8) callconv(.c) void {
            const bytes = std.mem.span(payload);
            // Allow for the action identifier added to the system metadata.
            if (bytes.len > 128 * 1024) return;
            const copy = a.dupeSentinel(u8, bytes, 0) catch return;
            loop.post(0, copy.ptr, deliver);
        }
        fn deliver(ctx: ?*anyopaque) callconv(.c) void {
            const bytes = std.mem.span(@as([*:0]u8, @ptrCast(ctx.?)));
            defer a.free(bytes);
            // A callback can replace or unsubscribe itself.
            const name = a.dupe(u8, handler orelse return) catch return;
            defer a.free(name);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            current = Click.parse(arena.allocator(), bytes) catch return;
            defer current = null;
            Host.dispatch(name);
        }
        pub fn read(c: *Caller, field: i32, ptr: i32, cap: i32) i32 {
            const click = current orelse return 0;
            const data = switch (field) {
                0 => click.id,
                1 => click.action,
                2 => click.data,
                else => return 0,
            };
            if (cap == 0) return @intCast(data.len);
            const out = Host.output(c, ptr, cap) orelse return 0;
            if (data.len > out.len) return 0;
            @memcpy(out[0..data.len], data);
            return @intCast(data.len);
        }
        pub fn show(c: *Caller, ptr: i32) i32 {
            const bytes = Host.read(c, ptr) catch return 0;
            defer a.free(bytes);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const opts = Options.parse(arena.allocator(), bytes) catch return 0;
            if (capabilities(c) != 0) {
                const submit = Host.backend.lib.lookup(Submit, "showNotificationWithOptions") orelse return 0;
                const json = arena.allocator().dupeSentinel(u8, bytes, 0) catch return 0;
                return @intFromBool(submit(json.ptr));
            }
            Host.backend.showNotification(.{ .title = opts.title, .body = opts.body, .subtitle = opts.subtitle, .silent = opts.silent }) catch return 0;
            return 1;
        }
    };
}

test "Spark notification options preserve platform controls and validate IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opts = try Options.parse(alloc,
        \\{"title":"Library","id":"catalog","silent":true,"showWhenFocused":false,"data":{"index":2}}
    );
    try std.testing.expect(opts.silent and !opts.showWhenFocused);
    try std.testing.expectError(error.InvalidId, Options.parse(alloc,
        \\{"title":"Test","id":""}
    ));
    const long_id: [257]u8 = @splat('a');
    try std.testing.expectError(error.InvalidId, Options.parse(alloc, "{\"title\":\"Test\",\"id\":\"" ++ long_id ++ "\"}"));
}

test "Spark notification click preserves JSON, including absent versus null data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const click = try Click.parse(alloc,
        \\{"id":"import","actionIdentifier":"default","data":{"name":"東京","items":[1,true]}}
    );
    try std.testing.expectEqualStrings("import", click.id);
    try std.testing.expectEqualStrings("default", click.action);
    try std.testing.expectEqualStrings(
        \\{"name":"東京","items":[1,true]}
    , click.data);
    try std.testing.expectEqualStrings("", (try Click.parse(alloc,
        \\{"id":"a","actionIdentifier":"default"}
    )).data);
    try std.testing.expectEqualStrings("null", (try Click.parse(alloc,
        \\{"id":"a","actionIdentifier":"default","data":null}
    )).data);
    try std.testing.expectError(error.MissingAction, Click.parse(alloc,
        \\{"id":"a"}
    ));
}

test "click dispatch scopes data and permits unsubscribe during a callback" {
    const Probe = struct {
        const Api = Notifications(void, @This());
        var hits: usize = 0;
        var buf: [16]u8 = undefined;
        pub fn output(_: *void, _: i32, cap: i32) ?[]u8 {
            return buf[0..@intCast(cap)];
        }
        pub fn dispatch(name: []const u8) void {
            a.free(Api.handler.?);
            Api.handler = null;
            var c: void = {};
            if (std.mem.eql(u8, name, "show") and Api.read(&c, 0, 0, 0) == 7 and Api.read(&c, 0, 0, 4) == 0 and Api.read(&c, 0, 0, 7) == 7 and std.mem.eql(u8, buf[0..7], "preview")) hits += 1;
        }
    };
    Probe.Api.handler = try a.dupe(u8, "show");
    const bytes = try a.dupeSentinel(u8,
        \\{"id":"preview","actionIdentifier":"default"}
    , 0);
    Probe.Api.deliver(bytes.ptr);
    try std.testing.expectEqual(1, Probe.hits);
    try std.testing.expect(Probe.Api.current == null);
}

test "platforms without click support still submit basic notifications" {
    const Probe = struct {
        const EmptyLibrary = struct {
            fn lookup(_: @This(), comptime T: type, _: [:0]const u8) ?T {
                return null;
            }
        };
        fn output(_: *void, _: i32, _: i32) ?[]u8 {
            unreachable;
        }
        fn dispatch(_: []const u8) void {
            unreachable;
        }
        lib: EmptyLibrary = .{},
        const backend = @This(){};
        var hits: usize = 0;
        fn read(_: *void, _: i32) ![]u8 {
            return a.dupe(u8,
                \\{"id":"job","title":"Library","body":"Ready","subtitle":"Catalog","silent":true,"data":null}
            );
        }
        fn showNotification(_: @This(), opts: eb.NotificationOptions) !void {
            if (opts.silent and std.mem.eql(u8, opts.body, "Ready") and std.mem.eql(u8, opts.subtitle, "Catalog")) hits += 1;
        }
    };
    const Api = Notifications(void, Probe);
    var c: void = {};
    try std.testing.expectEqual(0, Api.capabilities(&c));
    try std.testing.expectEqual(0, Api.listen(&c, 0));
    try std.testing.expectEqual(1, Api.show(&c, 0));
    try std.testing.expectEqual(1, Probe.hits);
}
