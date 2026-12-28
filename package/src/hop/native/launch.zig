//! Desktop launch delivery is opt-in. Only wake crosses threads. The
//! listener, guest memory and Core queue reader stay on the desktop loop.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const Wake = *const fn () callconv(.c) void;
const Set = *const fn (?Wake) callconv(.c) u32;
const Read = *const fn (?[*]u8, u32, *u32) callconv(.c) u32;
const Claim = *const fn ([*]const u8, u32, *u32) callconv(.c) u32;
const Release = *const fn () callconv(.c) u32;
const max_bytes = 1 << 20;

fn status(code: u32) i32 {
    return if (code <= 9) -@as(i32, @intCast(code)) else -4;
}

pub fn Launch(comptime Caller: type, comptime Host: type, comptime Desktop: type) type {
    return struct {
        var info: ?eb.AppInfo = null;
        var argv: []const [:0]const u8 = &.{};
        var release: ?Release = null;
        pub var forwarded = false;
        // Borrow a stable export name, independent of replace/detach in a callback.
        var handler: ?[]const u8 = null;
        var set: ?Set = null;
        var read: ?Read = null;
        var current: []const u8 = "";
        var posted = std.atomic.Value(bool).init(false);
        var stopped = std.atomic.Value(bool).init(false);

        pub fn configure(app: eb.AppInfo, args: []const [:0]const u8) void {
            info = app;
            argv = args;
        }

        fn deferOpen() callconv(.c) void {}

        pub fn claim(c: *Caller, p: i32) i32 {
            const app = info orelse return -9;
            // A primary receives secondary launches on a listener thread.
            // Timer-only dispatch cannot deliver those wakes to the guest.
            if (!loop.canPostFromWorker()) return -1;
            const call = Host.backend.lib.lookup(Claim, "electrobunClaimInstance") orelse return -1;
            const drop = Host.backend.lib.lookup(Release, "electrobunReleaseInstance") orelse return -1;
            const profile = Host.read(c, p) catch return -5;
            defer a.free(profile);
            if (argv.len > 4096 or profile.len > 4096) return -5;
            var remaining: usize = 256 * 1024;
            for (argv) |arg| {
                if (arg.len > remaining or !std.unicode.utf8ValidateSlice(arg)) return -5;
                remaining -= arg.len;
            }
            const json = std.json.Stringify.valueAlloc(a, .{
                .identifier = app.identifier,
                .channel = app.channel,
                .profile = if (profile.len == 0) null else profile,
                .argv = argv,
            }, .{ .emit_null_optional_fields = false }) catch return -4;
            defer a.free(json);
            if (json.len > max_bytes) return -5;
            // Install Core's persistent AppKit bridge before forwarding can
            // start. A transient wake flushes cold opens into the FIFO, but
            // consumes nothing. Detach immediately so legacy onOpenURL apps
            // keep receiving opens even if they never call onLaunch. A later
            // onLaunch subscription gets a fresh wake for pending entries.
            if (@import("builtin").os.tag == .macos and handler == null) {
                if (Host.backend.lib.lookup(Set, "electrobunSetLaunchWakeHandler")) |attach| {
                    const attached = status(attach(deferOpen));
                    if (attached != 0) return attached;
                    const detached = status(attach(null));
                    if (detached != 0) return detached;
                }
            }
            var primary: u32 = 0;
            const result = status(call(json.ptr, @intCast(json.len), &primary));
            if (result != 0) return result;
            if (primary > 1) return -4;
            forwarded = primary == 0;
            if (!forwarded) release = drop;
            return @intCast(primary);
        }

        pub fn releaseInstance(_: *Caller) i32 {
            if (info == null) return -9;
            const drop = release orelse {
                if (Host.backend.lib.lookup(Release, "electrobunReleaseInstance") == null) return -1;
                return -6;
            };
            const result = status(drop());
            if (result == 0) release = null;
            return result;
        }

        pub fn listen(c: *Caller, p: i32) i32 {
            if (info == null) return -9;
            const attach = Host.backend.lib.lookup(Set, "electrobunSetLaunchWakeHandler") orelse return -1;
            const next = Host.backend.lib.lookup(Read, "electrobunReadLaunchEvent") orelse return -1;
            const name = Host.read(c, p) catch return -5;
            defer a.free(name);
            const action: ?[]const u8 = if (name.len == 0) null else for (Host.handlers.items) |item| {
                if (std.mem.eql(u8, name, item.*)) break item.*;
            } else return -5;
            if (action) |item| {
                if (!Host.validLaunchHandler(item)) return -5;
                if (!loop.canPostFromWorker()) return -1;
            }
            // Core can wake synchronously. The event loop dispatches later.
            if ((action != null) != (handler != null)) {
                const result = status(attach(if (action != null) wake else null));
                if (result != 0) return result;
            }
            handler = action;
            set = attach;
            read = next;
            return 0;
        }

        pub fn payload(c: *Caller, ptr: i32, capacity: i32) i32 {
            if (capacity != 0) {
                const out = Host.output(c, ptr, capacity) orelse return 0;
                if (current.len > out.len) return 0;
                @memcpy(out[0..current.len], current);
            }
            return @intCast(current.len);
        }

        fn wake() callconv(.c) void {
            if (stopped.load(.acquire) or posted.swap(true, .acq_rel)) return;
            if (@import("builtin").is_test) return;
            if (!loop.tryPost(0, null, drain)) {
                // A full Windows dispatch queue cannot accept a timer from
                // a producer thread. Retry only rejected posts, off-thread.
                const thread = std.Thread.spawn(.{}, retry, .{}) catch {
                    posted.store(false, .release);
                    return;
                };
                thread.detach();
            }
        }

        fn retry() void {
            while (!stopped.load(.acquire)) {
                std.Io.sleep(eb.defaultIo(), .fromMilliseconds(16), .awake) catch return;
                if (!stopped.load(.acquire) and loop.tryPost(0, null, drain)) return;
            }
        }

        fn drain(_: ?*anyopaque) callconv(.c) void {
            posted.store(false, .release);
            if (stopped.load(.acquire)) return;
            const next = read orelse return;
            // Yield during sustained arrivals so launches do not starve input.
            var local: [2048]u8 = undefined;
            var count: usize = 0;
            while (handler) |action| {
                if (count == 16) return wake();
                count += 1;
                var len: u32 = 0;
                var result = next(&local, local.len, &len);
                var bytes: []u8 = &local;
                if (result == 7) {
                    if (len <= local.len or len > max_bytes) return;
                    bytes = a.alloc(u8, len) catch return;
                    result = next(bytes.ptr, len, &len);
                }
                defer if (bytes.ptr != local[0..].ptr) a.free(bytes);
                if (result != 0 or len == 0 or len > bytes.len) return;
                Desktop.launchURL(bytes[0..len]);
                const previous = current;
                current = bytes[0..len];
                defer current = previous;
                Host.dispatch(action, null);
            }
        }

        pub fn shutdown() void {
            stopped.store(true, .release);
            info = null;
            Desktop.shutdownURL();
            if (handler != null) _ = set.?(null);
            handler = null;
            if (release) |drop| _ = drop();
            release = null;
        }
    };
}

test "listener drains cold opens once, stops on detach and resumes for warm launches" {
    const Mock = struct {
        const Self = @This();
        const Caller = struct { name: []const u8, bytes: [4096]u8 = undefined };
        const Bridge = Launch(Caller, Self, Desktop);
        const Desktop = @import("desktop.zig").Desktop(Caller, Self);
        const action: []const u8 = "opened";
        const handlers = struct {
            const items: []const *const []const u8 = &.{&action};
        };
        pub const backend = struct {
            const lib = struct {
                fn lookup(comptime T: type, comptime name: []const u8) ?T {
                    if (!available) return null;
                    return @field(Self, name);
                }
            };
            pub fn setURLOpenHandler(_: ?eb.URLOpenHandler) !void {}
        };
        var available = false;
        var claimed = false;
        var releases: usize = 0;
        var registered: ?Wake = null;
        var consumed: usize = 0;
        var deliveries: usize = 0;
        var urls: usize = 0;
        var caller = Caller{ .name = "opened" };
        var temporary: Caller = undefined;
        fn input(name: []const u8) *Caller {
            temporary.name = name;
            return &temporary;
        }
        const items = [_][]const u8{
            "{\"kind\":\"url\",\"url\":\"sample://auth?r=%2F\"}",
            "{\"kind\":\"file\",\"url\":\"file:///tmp/space%20name\"}",
            "{\"kind\":\"second-instance\",\"argv\":[\"" ++ @as([3000]u8, @splat(120)) ++ "\"],\"cwd\":\"/tmp\"}",
        };
        fn electrobunSetLaunchWakeHandler(w: ?Wake) callconv(.c) u32 {
            registered = w;
            if (w) |wake| wake();
            return 0;
        }
        fn electrobunReadLaunchEvent(out: ?[*]u8, n: u32, len: *u32) callconv(.c) u32 {
            if (consumed == items.len) return 8;
            const event = items[consumed];
            len.* = @intCast(event.len);
            if (event.len > n) return 7;
            @memcpy(out.?[0..event.len], event);
            consumed += 1;
            return 0;
        }
        fn electrobunClaimInstance(p: [*]const u8, len: u32, primary: *u32) callconv(.c) u32 {
            const expected =
                \\{"identifier":"sample.app","channel":"beta","profile":"作者","argv":["--","a file","","🐇"]}
            ;
            const forwarded =
                \\{"identifier":"sample.app","channel":"beta","argv":["--","a file","","🐇"]}
            ;
            if (std.mem.eql(u8, forwarded, p[0..len])) {
                primary.* = 0;
                return 0;
            }
            std.debug.assert(std.mem.eql(u8, expected, p[0..len]));
            primary.* = 1;
            return if (claimed) 0 else 2;
        }
        fn electrobunReleaseInstance() callconv(.c) u32 {
            releases += 1;
            return 0;
        }
        pub fn read(c: *Caller, _: i32) ![]u8 {
            return a.dupe(u8, c.name);
        }
        pub fn output(c: *Caller, _: i32, n: i32) ?[]u8 {
            return c.bytes[0..@intCast(n)];
        }
        pub fn validLaunchHandler(_: []const u8) bool {
            return true;
        }
        pub fn invalid() void {
            unreachable;
        }
        pub fn dispatch(name: []const u8, _: ?i32) void {
            if (std.mem.eql(u8, name, "legacy")) {
                const n = Desktop.openedURL(&caller, 0, 4096);
                const expected = if (urls == 0) "sample://auth?r=%2F" else "file:///tmp/space%20name";
                std.debug.assert(std.mem.eql(u8, caller.bytes[0..@intCast(n)], expected));
                urls += 1;
                return;
            }
            const n = Bridge.payload(&caller, 0, 0);
            std.debug.assert(Bridge.payload(&caller, 0, n) == n);
            std.debug.assert(std.mem.eql(u8, items[deliveries], caller.bytes[0..@intCast(n)]));
            deliveries += 1;
            if (deliveries == 1) std.debug.assert(Bridge.listen(input(""), 0) == 0);
        }
    };
    const expect = std.testing.expectEqual;
    const Bridge = Mock.Bridge;
    const c = &Mock.caller;
    Bridge.configure(.{ .identifier = "sample.app", .channel = "beta", .name = "Test" }, &.{ "--", "a file", "", "🐇" });
    try expect(-1, Bridge.listen(c, 0));
    try expect(-1, Bridge.claim(c, 0));
    try expect(-1, Bridge.releaseInstance(c));
    Mock.available = true;
    // Core symbols exist but the platform accepts only owner-thread timers.
    loop.test_worker_posts = false;
    try expect(-1, Bridge.claim(Mock.input(""), 0));
    try expect(-1, Bridge.listen(c, 0));
    try std.testing.expect(Mock.registered == null and !Bridge.posted.load(.acquire));
    try expect(0, Bridge.listen(Mock.input(""), 0));
    loop.test_worker_posts = true;
    try expect(0, Bridge.claim(Mock.input(""), 0));
    try std.testing.expect(Bridge.forwarded and Bridge.release == null);
    try expect(-5, Bridge.listen(Mock.input("missing"), 0));
    try expect(-2, Bridge.claim(Mock.input("作者"), 0));
    try std.testing.expect(Bridge.release == null);
    Mock.claimed = true;
    try expect(1, Bridge.claim(Mock.input("作者"), 0));
    Mock.Desktop.onOpenURL(Mock.input("legacy"), 0);
    try expect(0, Bridge.releaseInstance(c));
    try expect(-6, Bridge.releaseInstance(c));
    try expect(1, Bridge.claim(Mock.input("作者"), 0));
    try expect(0, Bridge.listen(c, 0));
    try expect(0, Mock.consumed);
    try std.testing.expect(Bridge.posted.load(.acquire));
    Bridge.drain(null);
    try expect(1, Mock.consumed);
    try std.testing.expect(Mock.registered == null);
    try expect(0, Bridge.payload(c, 0, 0));
    try expect(0, Bridge.listen(c, 0));
    Mock.registered.?();
    Bridge.drain(null);
    try expect(3, Mock.deliveries);
    try expect(2, Mock.urls);
    Mock.Desktop.onOpenURL(Mock.input(""), 0);
    Bridge.shutdown();
    Bridge.shutdown();
    try expect(2, Mock.releases);
    try std.testing.expect(Mock.registered == null);
}

test "cold AppKit open precedes forwarding even when Spark subscribes after claiming" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Mock = struct {
        const Self = @This();
        const Caller = struct { name: []const u8 = "" };
        const Bridge = Launch(Caller, Self, Self);
        const action: []const u8 = "receive";
        const handlers = struct {
            const items: []const *const []const u8 = &.{&action};
        };
        const backend = struct {
            const lib = struct {
                fn lookup(comptime T: type, comptime name: []const u8) ?T {
                    return @field(Self, name);
                }
            };
        };
        var installed = false;
        var registered: ?Wake = null;
        var fifo: [2]u8 = undefined;
        var count: usize = 0;
        var consumed: usize = 0;
        var delivered: usize = 0;
        var caller: Caller = .{};
        fn electrobunSetLaunchWakeHandler(w: ?Wake) callconv(.c) u32 {
            // Core installs the AppKit bridge once, even across wake detaches.
            if (w != null and !installed) {
                installed = true;
                fifo[count] = 'C';
                count += 1;
            }
            registered = w;
            if (w) |signal| if (count > consumed) signal();
            return 0;
        }
        fn electrobunClaimInstance(_: [*]const u8, _: u32, primary: *u32) callconv(.c) u32 {
            primary.* = 1;
            // Simulate a secondary delivering while the primary starts.
            if (count < fifo.len) {
                fifo[count] = 'F';
                count += 1;
            }
            return 0;
        }
        fn electrobunReadLaunchEvent(out: ?[*]u8, _: u32, len: *u32) callconv(.c) u32 {
            if (consumed == count) return 8;
            len.* = 1;
            out.?[0] = fifo[consumed];
            consumed += 1;
            return 0;
        }
        fn electrobunReleaseInstance() callconv(.c) u32 {
            return 0;
        }
        fn read(c: *Caller, _: i32) ![]u8 {
            return a.dupe(u8, c.name);
        }
        fn validLaunchHandler(_: []const u8) bool {
            return true;
        }
        fn launchURL(_: []const u8) void {}
        fn shutdownURL() void {}
        fn dispatch(_: []const u8, _: ?i32) void {
            std.debug.assert(Bridge.current[0] == fifo[delivered]);
            delivered += 1;
        }
    };
    const B = Mock.Bridge;
    const t = std.testing;
    B.configure(.{ .identifier = "app", .channel = "dev", .name = "Test" }, &.{});
    defer B.shutdown();
    try t.expectEqual(1, B.claim(&Mock.caller, 0));
    // A legacy-only app must have access to the unclaimed URLs at this point.
    try t.expect(Mock.registered == null);
    try t.expectEqual(0, Mock.consumed);
    Mock.caller.name = Mock.action;
    try t.expectEqual(0, B.listen(&Mock.caller, 0));
    try t.expect(B.posted.load(.acquire));
    B.drain(null);
    try t.expectEqualStrings("CF", &Mock.fifo);
    try t.expectEqual(2, Mock.delivered);
    const active = Mock.registered.?;
    Mock.caller.name = "";
    try t.expectEqual(0, B.releaseInstance(&Mock.caller));
    try t.expectEqual(1, B.claim(&Mock.caller, 0));
    try t.expect(Mock.registered == active);
}
