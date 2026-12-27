// Local Spark only. A Save As selection is a single-use write capability,
// never an ambient grant in storage.zig. Neither native paths nor Core tokens
// cross the Wasm boundary. All filesystem work runs off the desktop thread.
const std = @import("std");
const eb = @import("electrobun");
const windows = @import("windows.zig");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const limit = 4;
const chunk_limit = 256 * 1024;
const idle = std.math.minInt(i32);
const ready = 1;

const Destination = struct {
    dir: std.Io.Dir,
    staged: std.Io.File.Atomic,

    // The OS reports only a path. We cannot verify parent identity before
    // this first open on the worker. Pin each directory component without
    // following redirects once the path is available. Publish
    // exclusively even if a competing writer appears after this check.
    // A path alone cannot authorize safe replacement of a pre-existing
    // object. Decline rather than truncate or replace a substituted file.
    fn open(path: []const u8) !Destination {
        const io = eb.defaultIo();
        if (!std.fs.path.isAbsolute(path)) return error.Denied;
        var parts = std.fs.path.componentIterator(path);
        const root = parts.root() orelse return error.Denied;
        if (@import("builtin").os.tag == .windows and (root.len != 3 or root[1] != ':')) return error.Unavailable;
        var dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        var part = parts.next() orelse return error.Denied;
        while (true) {
            const name = part.name;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
                std.mem.indexOfScalar(u8, name, 0) != null) return error.Denied;
            if (@import("builtin").os.tag == .windows and
                (std.mem.indexOfScalar(u8, name, ':') != null or
                    name[name.len - 1] == ' ' or name[name.len - 1] == '.')) return error.Denied;
            const next = parts.next() orelse break;
            const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
            dir.close(io);
            dir = child;
            part = next;
        }
        if (dir.statFile(io, part.name, .{ .follow_symlinks = false })) |_| return error.Unavailable else |err| {
            if (err != error.FileNotFound) return err;
        }
        return .{ .dir = dir, .staged = try dir.createFileAtomic(io, part.name, .{
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        }) };
    }
    fn close(dest: *Destination) void {
        dest.staged.deinit(eb.defaultIo());
        dest.dir.close(eb.defaultIo());
    }
    fn commit(dest: *Destination) !void {
        const io = eb.defaultIo();
        try dest.staged.file.sync(io);
        try dest.staged.link(io);
    }
};

const Callback = *const fn ([]const u8, i32, i32) void;
var slots: [limit]Slot = @splat(.{});
// Permanent wake targets permit inline completion before saveAs returns,
// or a late wake after teardown. Wakes alone never authorize a write.
var events: [limit]std.Io.Event = @splat(.unset);
var stopped = std.atomic.Value(bool).init(false);
var serial: i32 = 0;

fn wakeFor(index: usize) eb.SaveAsWakeHandler {
    inline for (0..limit) |i| {
        if (index == i) return struct {
            fn wake(_: u64) callconv(.c) void {
                events[i].set(eb.defaultIo());
            }
        }.wake;
    }
    unreachable;
}

fn failure(err: anyerror) i32 {
    return switch (err) {
        error.PathAlreadyExists, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop, error.ReadOnlyFileSystem => -2,
        error.OperationUnsupported => -1,
        else => -windows.status(err),
    };
}

const Slot = struct {
    id: i32 = 0,
    index: usize = 0,
    owner: u32 = 0,
    guest: i32 = 0,
    action: []const u8 = "",
    callback: Callback = undefined,
    core: *eb.Core = undefined,
    options: ?std.json.Parsed(eb.SaveAsOptions) = null,
    token: u64 = 0,
    worker: ?std.Thread = null,
    event: *std.Io.Event = undefined,
    can_write: bool = false,
    finishing: bool = false,
    cancelled: std.atomic.Value(bool) = .init(false),
    result: std.atomic.Value(i32) = .init(idle),
    // Zero denotes no outstanding command; -1 commits. The UI writes a
    // single bounded buffer only after the worker has acknowledged it.
    length: std.atomic.Value(i32) = .init(0),
    bytes: []u8 = &.{},

    fn begin(ctx: ?*anyopaque) callconv(.c) void {
        if (stopped.load(.acquire)) return;
        const slot: *Slot = @ptrCast(@alignCast(ctx.?));
        if (slot.cancelled.load(.acquire) or windows.resolve(slot.guest) != slot.owner)
            return slot.retire(-3);
        slot.token = slot.core.saveAs(slot.owner, slot.options.?.value, wakeFor(slot.index)) catch |err| return slot.retire(failure(err));
        slot.options.?.deinit();
        slot.options = null;
        slot.worker = std.Thread.spawn(.{}, run, .{slot}) catch return slot.retire(-4);
    }

    fn run(slot: *Slot) void {
        slot.stream() catch |err| return slot.notify(failure(err));
        slot.notify(0);
    }

    fn stream(slot: *Slot) !void {
        const io = eb.defaultIo();
        const path = try a.alloc(u8, eb.SaveAsOptions.max_path_bytes);
        defer a.free(path);
        var len: u32 = 0;
        while (true) {
            slot.event.waitUncancelable(io);
            slot.event.reset();
            if (slot.cancelled.load(.acquire)) return error.Cancelled;
            slot.core.readSaveAs(slot.owner, slot.token, path, &len) catch |err| {
                if (err == error.WouldBlock) continue;
                return err;
            };
            break;
        }
        return slot.streamSelected(path[0..len]);
    }
    fn streamSelected(slot: *Slot, path: []const u8) !void {
        const io = eb.defaultIo();
        var dest = try Destination.open(path);
        defer dest.close();
        slot.notify(ready);
        while (true) {
            slot.event.waitUncancelable(io);
            slot.event.reset();
            if (slot.cancelled.load(.acquire)) return error.Cancelled;
            const count = slot.length.swap(0, .acq_rel);
            if (count == 0) continue;
            if (count == -1) return dest.commit();
            try dest.staged.file.writeStreamingAll(io, slot.bytes[0..@intCast(count)]);
            slot.notify(ready);
        }
    }

    fn notify(slot: *Slot, code: i32) void {
        // Cancellation may finish while the ready notice is queued.
        if (slot.result.swap(code, .acq_rel) != idle) return;
        if (@import("builtin").is_test) return;
        while (!stopped.load(.acquire)) {
            if (loop.tryPost(0, slot, deliver)) return;
            std.Io.sleep(eb.defaultIo(), .fromMilliseconds(16), .awake) catch return;
        }
    }

    fn deliver(ctx: ?*anyopaque) callconv(.c) void {
        if (stopped.load(.acquire)) return;
        const slot: *Slot = @ptrCast(@alignCast(ctx.?));
        const code = slot.result.swap(idle, .acq_rel);
        if (code != ready) return slot.retire(code);
        if (slot.cancelled.load(.acquire)) return;
        if (windows.resolve(slot.guest) != slot.owner) return slot.cancel();
        slot.can_write = true;
        slot.callback(slot.action, slot.id, ready);
    }

    fn cancel(slot: *Slot) void {
        slot.can_write = false;
        if (slot.finishing) return;
        slot.cancelled.store(true, .release);
        slot.event.set(eb.defaultIo());
    }
    fn retire(slot: *Slot, code: i32) void {
        if (slot.worker) |thread| thread.join();
        if (slot.token != 0) {
            slot.core.cancelSaveAs(slot.owner, slot.token) catch {};
            slot.core.releaseSaveAs(slot.owner, slot.token) catch {};
        }
        if (slot.options) |*opts| opts.deinit();
        a.free(slot.bytes);
        const callback = slot.callback;
        const id = slot.id;
        const action = slot.action;
        slot.* = .{};
        if (!stopped.load(.acquire)) callback(action, id, code);
    }
};

pub fn start(core: *eb.Core, callback: Callback, guest: i32, json: []const u8, action: []const u8) i32 {
    if (stopped.load(.acquire)) return -9;
    if (!loop.canPostFromWorker()) return -1;
    const owner = windows.resolve(guest) orelse return -6;
    if (json.len > 256 * 1024 or action.len == 0) return -5;
    for (&slots) |*slot| if (slot.owner == owner) return -8;
    if (serial == std.math.maxInt(i32)) return -4;
    for (&slots, 0..) |*slot, i| {
        if (slot.id != 0) continue;
        const options = std.json.parseFromSlice(eb.SaveAsOptions, a, json, .{ .allocate = .alloc_always }) catch return -5;
        serial += 1;
        slot.* = .{ .id = serial, .index = i, .owner = owner, .guest = guest, .options = options, .event = &events[i], .action = action, .callback = callback, .core = core };
        if (!loop.tryPost(0, slot, Slot.begin)) {
            options.deinit();
            slot.* = .{};
            return -8;
        }
        return serial;
    }
    return -8;
}

pub fn command(op: i32, id: i32, bytes: []const u8) i32 {
    if (id <= 0) return -6;
    for (&slots) |*slot| {
        if (slot.id != id) continue;
        if (slot.finishing or slot.cancelled.load(.acquire)) return -9;
        if (op == 3) {
            slot.cancel();
            return 0;
        }
        if (!slot.can_write) return -8;
        if (windows.resolve(slot.guest) != slot.owner) return -6;
        if (op == 1) {
            if (bytes.len == 0 or bytes.len > chunk_limit) return -5;
            if (slot.bytes.len < bytes.len) slot.bytes = a.realloc(slot.bytes, bytes.len) catch return -4;
            @memcpy(slot.bytes[0..bytes.len], bytes);
        } else if (op == 2) {
            slot.finishing = true;
        } else return -5;
        slot.can_write = false;
        slot.length.store(if (op == 1) @intCast(bytes.len) else -1, .release);
        slot.event.set(eb.defaultIo());
        return 0;
    }
    return -6;
}

pub fn closeWindow(owner: u32) void {
    if (owner == 0) return;
    for (&slots) |*slot| if (slot.owner == owner) slot.cancel();
}
pub fn shutdown() void {
    stopped.store(true, .release);
    for (&slots) |*slot| {
        if (slot.id == 0) continue;
        slot.cancel();
        slot.retire(-3);
    }
}

test "existing and concurrently created files retain all bytes; cancelled output stays unpublished" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "report 雪.md" });
    defer t.allocator.free(path);
    const io = eb.defaultIo();
    {
        var dest = try Destination.open(path);
        defer dest.close();
        try dest.staged.file.writeStreamingAll(io, "unfinished");
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "report 雪.md", .{}));
    var dest = try Destination.open(path);
    defer dest.close();
    try dest.staged.file.writeStreamingAll(io, "later");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "report 雪.md", .data = "untouched" });
    try t.expectError(error.PathAlreadyExists, dest.commit());
    try t.expectError(error.Unavailable, Destination.open(path));
    const bytes = try tmp.dir.readFileAlloc(t.io, "report 雪.md", t.allocator, .limited(256));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("untouched", bytes);
}

test "a swapped parent directory cannot redirect the save" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "selected", .default_dir);
    try tmp.dir.createDir(t.io, "other", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "selected", "file.txt" });
    defer t.allocator.free(path);
    var dest = try Destination.open(path);
    defer dest.close();
    try tmp.dir.rename("selected", tmp.dir, "original", t.io);
    try tmp.dir.symLink(t.io, "other", "selected", .{ .is_directory = true });
    try dest.staged.file.writeStreamingAll(eb.defaultIo(), "pinned");
    try dest.commit();
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "other/file.txt", .{}));
    try t.expectEqual(6, (try tmp.dir.statFile(t.io, "original/file.txt", .{})).size);
    if (Destination.open(path)) |value| {
        var unexpected = value;
        defer unexpected.close();
        return error.SymlinkAccepted;
    } else |_| {}
}

test "stream applies backpressure, accepts many chunks and releases on owner close" {
    const t = std.testing;
    const Helper = struct {
        fn copy(slot: *Slot, path: []const u8) void {
            slot.streamSelected(path) catch |err| return slot.notify(failure(err));
            slot.notify(0);
        }
        fn wait(slot: *Slot) !i32 {
            for (0..5000) |_| {
                const result = slot.result.swap(idle, .acq_rel);
                if (result != idle) return result;
                try std.Io.sleep(eb.defaultIo(), .fromMilliseconds(1), .awake);
            }
            return error.TimedOut;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    windows.attachPrimary(100);
    defer windows.attachPrimary(0);
    const data = try t.allocator.alloc(u8, chunk_limit + 1);
    defer t.allocator.free(data);
    for ([_]bool{ true, false }) |cancel| {
        const name = if (cancel) "cancel" else "published";
        const path = try std.fs.path.join(t.allocator, &.{ root, name });
        defer t.allocator.free(path);
        const slot = &slots[0];
        slot.* = .{ .id = 42, .owner = 100, .guest = 0, .event = &events[0] };
        const worker = try std.Thread.spawn(.{}, Helper.copy, .{ slot, path });
        defer {
            slot.cancel();
            worker.join();
            a.free(slot.bytes);
            slot.* = .{};
        }
        try t.expectEqual(-6, command(1, 100, data));
        try t.expectEqual(-8, command(1, 42, data));
        try t.expectEqual(ready, try Helper.wait(slot));
        slot.can_write = true;
        try t.expectEqual(-5, command(1, 42, data));
        for (0..33) |i| {
            @memset(data, @intCast(i));
            try t.expectEqual(0, command(1, 42, data[0..chunk_limit]));
            @memset(data, 255);
            try t.expectEqual(-8, command(2, 42, &.{}));
            try t.expectEqual(ready, try Helper.wait(slot));
            slot.can_write = true;
        }
        try t.expectEqual(chunk_limit, slot.bytes.len);
        if (cancel) {
            closeWindow(100);
            try t.expectEqual(-3, try Helper.wait(slot));
            try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, name, .{}));
        } else {
            try t.expectEqual(0, command(2, 42, &.{}));
            try t.expectEqual(-9, command(3, 42, &.{}));
            try t.expectEqual(0, try Helper.wait(slot));
            const f = try tmp.dir.openFile(t.io, name, .{});
            defer f.close(t.io);
            try t.expectEqual(33 * chunk_limit, try f.length(t.io));
            for (0..33) |i| {
                try t.expectEqual(chunk_limit, try f.readPositionalAll(t.io, data[0..chunk_limit], i * chunk_limit));
                for (data[0..chunk_limit]) |byte| if (byte != i) return error.IncorrectBytes;
            }
        }
    }
}

test "an inline Core wake can deliver cancellation before start returns; guest only receives its own ID" {
    const t = std.testing;
    const Mock = struct {
        var code: i32 = idle;
        var released = false;
        fn startDialog(owner: u32, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, wake: ?eb.SaveAsWakeHandler, token: *u64) callconv(.c) u32 {
            if (owner != 110) unreachable;
            token.* = 0x53410000000000ff;
            wake.?(token.*);
            return 0;
        }
        fn read(owner: u32, token: u64, _: ?[*]u8, _: u32, _: *u32) callconv(.c) u32 {
            if (owner != 110 or token != 0x53410000000000ff) unreachable;
            return 3;
        }
        fn cancel(_: u32, _: u64) callconv(.c) u32 {
            return 0;
        }
        fn release(_: u32, _: u64) callconv(.c) u32 {
            released = true;
            return 0;
        }
        fn notify(action: []const u8, id: i32, result: i32) void {
            if (!released or id != 47 or !std.mem.eql(u8, action, "saved")) unreachable;
            code = result;
        }
    };
    var core: eb.Core = undefined;
    core.allocator = t.allocator;
    core.symbols.save_as = Mock.startDialog;
    core.symbols.read_save_as = Mock.read;
    core.symbols.cancel_save_as = Mock.cancel;
    core.symbols.release_save_as = Mock.release;
    windows.attachPrimary(110);
    defer windows.attachPrimary(0);
    const slot = &slots[1];
    events[1].reset();
    slot.* = .{
        .index = 1,
        .id = 47,
        .owner = 110,
        .guest = 0,
        .core = &core,
        .options = try std.json.parseFromSlice(eb.SaveAsOptions, t.allocator, "{}", .{}),
        .event = &events[1],
        .callback = Mock.notify,
        .action = "saved",
    };
    try t.expectEqual(-6, start(&core, Mock.notify, 110, "{}", "saved"));
    try t.expectEqual(-8, start(&core, Mock.notify, 0, "{}", "saved"));
    Slot.begin(slot);
    defer if (slot.worker != null) {
        slot.cancel();
        slot.retire(-3);
    };
    for (0..2000) |_| {
        if (slot.result.load(.acquire) != idle) break;
        try std.Io.sleep(eb.defaultIo(), .fromMilliseconds(1), .awake);
    } else return error.TimedOut;
    Slot.deliver(slot);
    try t.expectEqual(-3, Mock.code);
    try t.expectEqual(-6, command(2, 47, &.{}));
}
