// Desktop only. The app owns quit approval. Never re-enter a running guest
// or start a process while a guest handler holds the UI lock.
const std = @import("std");
const loop = @import("loop.zig");
const status = @import("windows.zig").status;
const a = std.heap.c_allocator;
const Args = []const []const u8;

// The default JSON decoder for []const u8 also accepts integer arrays.
// Read only string tokens and own each value across the asynchronous veto.
const LaunchArgs = struct {
    values: Args,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !LaunchArgs {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var items: std.ArrayList([]const u8) = .empty;
        while (true) switch (try source.nextAlloc(allocator, .alloc_always)) {
            .array_end => return .{ .values = items.items },
            .allocated_string => |arg| {
                if (items.items.len >= 4096 or std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidCharacter;
                try items.append(allocator, arg);
            },
            else => return error.UnexpectedToken,
        };
    }
};

pub fn Lifecycle(comptime Host: type) type {
    return struct {
        const Phase = enum { idle, queued, requesting, deferred, approved, cancelled };
        var phase: Phase = .idle;
        var asking = false;
        var pending: ?std.json.Parsed(LaunchArgs) = null;
        var completion: []const u8 = "";

        pub fn login(op: i32, out: []u8) i32 {
            if (out.len != 4 or op < 0 or op > 2) return -5;
            var denied = false;
            const state = if (op == 0) Host.backend.getLoginItem() catch |err| return -status(err) else blk: {
                const result = Host.backend.setLoginItem(op == 2) catch |err| return -status(err);
                denied = result.denied;
                break :blk result.state;
            };
            std.mem.writeInt(u32, out[0..4], @backingInt(state), .little);
            return if (denied) -2 else 0;
        }

        pub fn active() bool {
            return phase != .idle;
        }
        pub fn request(json: []const u8, callback: []const u8) i32 {
            if (active()) return -8;
            if (json.len > 65536) return -5;
            // Own all strings before returning. The guest can reuse, move or
            // release its Wasm memory while waiting for asynchronous approval.
            const parsed = std.json.parseFromSlice(LaunchArgs, a, json, .{ .allocate = .alloc_always }) catch return -5;
            var accepted = false;
            defer if (!accepted) parsed.deinit();
            if (!schedule()) return -8;
            pending = parsed;
            completion = callback; // Stable export name owned by the module.
            phase = .queued;
            accepted = true;
            return 0;
        }

        const Work = *const fn (?*anyopaque) callconv(.c) void;
        extern fn hopScheduleApproval(work: Work) bool;

        fn schedule() bool {
            if (@import("builtin").is_test) return Host.schedule(false, run);
            return loop.tryPost(0, null, run);
        }

        fn scheduleApproval() bool {
            if (schedule()) return true;
            if (@import("builtin").is_test) return Host.schedule(true, run);
            if (@import("builtin").os.tag == .windows) return hopScheduleApproval(run);
            return loop.tryPost(1, null, run);
        }
        pub fn deferApproval() i32 {
            if (phase != .requesting) return -6;
            phase = .deferred;
            return 0;
        }
        pub fn cancel() i32 {
            if (phase != .deferred) return -6;
            if (!asking and !schedule()) return -8;
            phase = .cancelled;
            return 0;
        }
        // True when an existing quit() is approving a relaunch. A handler
        // that simply returns without approving or deferring vetoes it.
        pub fn approveQuit() bool {
            switch (phase) {
                .requesting => phase = .approved,
                .deferred => {
                    if (!asking and !scheduleApproval()) {
                        // Even the reserved post failed at the OS level. Keep
                        // the decision cancellable and allow another quit().
                        std.log.err("Spark could not schedule relaunch approval", .{});
                        return true;
                    }
                    phase = .approved;
                },
                .approved => {},
                else => return false,
            }
            return true;
        }
        pub fn shutdown() void {
            if (pending) |p| p.deinit();
            pending = null;
            completion = "";
            phase = .idle;
        }
        fn approved() bool {
            return phase == .approved;
        }
        fn run(_: ?*anyopaque) callconv(.c) void {
            if (phase == .queued) {
                phase = .requesting;
                asking = true;
                const ok = Host.ask();
                asking = false;
                if (!ok) phase = .cancelled;
                if (phase == .deferred) return;
            }
            if (phase == .idle) return;
            var result: i32 = -3;
            if (approved()) {
                result = 0;
                Host.backend.relaunch(pending.?.value.values, approved) catch |err| {
                    result = -status(err);
                };
            }
            const name = completion;
            shutdown();
            // A successful handoff ends the process. Only report errors.
            if (result != 0) Host.dispatch(name, result);
        }
    };
}

test "relaunch owns arguments, respects approval and keeps failures and vetoes recoverable" {
    const t = std.testing;
    const Fake = struct {
        const Bridge = Lifecycle(@This());
        const State = enum(u32) { disabled, enabled, requires_approval };
        var backend = @This(){};
        var choice: enum { deny, allow, later, trapped } = .deny;
        var launches: u32 = 0;
        var full = false;
        var continuation: ?Bridge.Work = null;
        fn schedule(reserved: bool, work: Bridge.Work) bool {
            if (!reserved) return !full;
            std.debug.assert(continuation == null);
            continuation = work;
            return true;
        }
        var last: i32 = 0;
        fn getLoginItem(_: @This()) !State {
            return .disabled;
        }
        fn setLoginItem(_: @This(), enabled: bool) !struct { state: State, denied: bool } {
            if (!enabled) return error.Unavailable;
            return .{ .state = .requires_approval, .denied = true };
        }
        fn ask() bool {
            switch (choice) {
                .deny => {},
                .later => if (Bridge.deferApproval() != 0) unreachable,
                .allow, .trapped => if (!Bridge.approveQuit()) unreachable,
            }
            return choice != .trapped;
        }
        fn dispatch(name: []const u8, code: i32) void {
            if (Bridge.active() or !std.mem.eql(u8, name, "error")) unreachable;
            last = code;
        }
        fn relaunch(_: @This(), args: Args, approved: *const fn () bool) !void {
            try t.expect(approved());
            launches += 1;
            try t.expectEqual(3, args.len);
            try t.expectEqualStrings("雪", args[0]);
            try t.expectEqualStrings("", args[1]);
            try t.expectEqualStrings("--", args[2]);
            return error.Denied;
        }
    };
    const B = Lifecycle(Fake);
    defer B.shutdown();
    var out: [4]u8 = @splat(255);
    try t.expectEqual(0, B.login(0, &out));
    try t.expectEqual(0, std.mem.readInt(u32, &out, .little));
    try t.expectEqual(-1, B.login(1, &out));
    try t.expectEqual(-2, B.login(2, &out));
    try t.expectEqual(2, std.mem.readInt(u32, &out, .little));
    try t.expectEqual(-5, B.login(2, out[0..1]));
    try t.expectEqual(-5, B.request("[1]", "error"));
    try t.expectEqual(-5, B.request("[[65]]", "error"));
    try t.expectEqual(-5, B.request("[\"\\u0000\"]", "error"));
    try t.expectEqual(-5, B.request(&@as([65537]u8, @splat(32)), "error"));
    try t.expect(!B.approveQuit());
    try t.expectEqual(-6, B.cancel());
    for ([_]@TypeOf(Fake.choice){ .deny, .trapped }) |choice| {
        Fake.choice = choice;
        Fake.last = 0;
        try t.expectEqual(0, B.request("[]", "error"));
        try t.expectEqual(-8, B.request("[]", "error"));
        B.run(null);
        try t.expectEqual(-3, Fake.last);
        try t.expectEqual(0, Fake.launches);
    }
    Fake.choice = .later;
    try t.expectEqual(0, B.request("[]", "error"));
    B.run(null);
    try t.expect(B.active());
    try t.expectEqual(0, B.cancel());
    B.run(null);
    try t.expectEqual(-3, Fake.last);
    try t.expectEqual(0, Fake.launches);
    var json = "[\"雪\",\"\",\"--\"]".*;
    try t.expectEqual(0, B.request(&json, "error"));
    @memset(&json, 0);
    B.run(null);
    // A deferred quit has no return channel for backpressure. Enqueue
    // exactly one continuation without reentering the guest or asking again.
    Fake.full = true;
    try t.expect(B.approveQuit());
    try t.expect(B.approveQuit());
    try t.expect(Fake.continuation != null);
    try t.expectEqual(0, Fake.launches);
    Fake.full = false;
    Fake.continuation.?(null);
    try t.expectEqual(1, Fake.launches);
    try t.expectEqual(-2, Fake.last);
    Fake.choice = .allow;
    try t.expectEqual(0, B.request("[\"雪\",\"\",\"--\"]", "error"));
    B.run(null);
    try t.expectEqual(2, Fake.launches);
    try t.expect(!B.active());
}
