// Local desktop views only. Core and file handles never enter Wasm. Access
// follows a registration, not the lifetime of the application or a path.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const storage = @import("storage.zig");
const picker = @import("picker_path.zig");
const status = @import("windows.zig").status;
const a = std.heap.c_allocator;
const String = []const u8;
const max_chunk = 256 * 1024;
const max_tasks = 4;

pub const Owner = struct { guest: i32, window: u32, view: u32 };

// Native outgoing paths require an independent app-private or picker grant.
// A drop ID never authorizes use as a shell, save or drag source.
fn outgoing(allocator: std.mem.Allocator, json: String) ![]const String {
    const paths = try std.json.parseFromSliceLeaky([]const String, allocator, json, .{});
    if (paths.len == 0 or paths.len > 64) return error.InvalidArgument;
    const result = try allocator.alloc(String, paths.len);
    var left: usize = 1 << 20;
    for (paths, result) |path, *dest| {
        if (path.len == 0 or path.len > eb.FileDrop.max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidArgument;
        dest.* = storage.resolveShellFile(allocator, path, false) catch return error.Denied;
        if (dest.len > left) return error.InvalidArgument;
        left -= dest.len;
    }
    return result;
}

pub fn Drag(comptime Host: type) type {
    return struct {
        const core = Host.backend;
        const Target = struct {
            owner: Owner = .{ .guest = -1, .window = 0, .view = 0 },
            handler: String = "",
            token: u64 = 0,
            completion: String = "",
            request: ?Request = null,
            starting: bool = false,

            fn live(self: Target) bool {
                const live_owner = Host.resolve(self.owner.guest) orelse return false;
                return std.meta.eql(live_owner, self.owner);
            }
            fn revoke(self: Target) void {
                // Core wakes on empty -> nonempty. A different view may already
                // have spent its wake while every shared file slot was occupied.
                // In-flight releases schedule from File.finish instead.
                var freed = false;
                for (&files) |*file| {
                    if (file.id == 0 or file.owner.view != self.owner.view) continue;
                    file.release();
                    if (file.worker == null) freed = true;
                }
                if (freed) schedule();
            }
            fn retire(self: *Target) void {
                self.revoke();
                if (self.request) |req| a.free(req.json);
                if (self.token != 0) core.releaseDragFiles(self.owner.view, self.token) catch {};
                self.* = .{};
            }
        };
        const Request = struct { handler: String, actions: eb.FileDragActions, json: String, source: bool };

        const File = struct {
            id: i32 = 0,
            owner: Owner = undefined,
            drop: eb.FileDrop = undefined,
            path: String = "",
            pinned: ?std.Io.File = null,
            size: u64 = 0,
            worker: ?std.Thread = null,
            opening: bool = false,
            handler: String = "",
            data: []u8 = &.{},
            offset: u64 = 0,
            result: i32 = 0,

            fn release(self: *File) void {
                self.id = 0;
                if (self.worker != null) return; // Finish will close it.
                if (self.pinned) |f| f.close(eb.defaultIo());
                a.free(self.path);
                a.free(self.data);
                self.* = .{};
            }
            fn submit(self: *File) !void {
                self.worker = try std.Thread.spawn(.{}, run, .{self});
                workers += 1;
            }
            fn run(self: *File) void {
                self.result = self.perform() catch |err| -status(err);
                if (@import("builtin").is_test) return;
                while (!stopped.load(.acquire)) {
                    if (loop.tryPost(0, self, finish)) return;
                    std.Io.sleep(eb.defaultIo(), .fromMilliseconds(16), .awake) catch return;
                }
            }
            fn perform(self: *File) !i32 {
                if (self.opening) {
                    self.pinned = try picker.openDropped(self.path);
                    self.size = try self.pinned.?.length(eb.defaultIo());
                    return 0;
                }
                return @intCast(try self.pinned.?.readPositionalAll(eb.defaultIo(), self.data, self.offset));
            }
            fn finish(ctx: ?*anyopaque) callconv(.c) void {
                if (stopped.load(.acquire)) return;
                const file: *File = @ptrCast(@alignCast(ctx.?));
                file.worker.?.join();
                file.worker = null;
                workers -= 1;
                defer schedule();
                if (file.id == 0 or !belongs(file, file.owner.guest)) return file.release();
                const name = file.handler;
                const guest = file.owner.guest;
                if (file.opening) {
                    file.opening = false;
                    if (file.result < 0) {
                        const code = file.result;
                        file.release();
                        _ = Host.dispatch(guest, name, guest, code);
                        return;
                    }
                    if (!Host.dispatch(guest, name, guest, file.id)) file.release();
                } else {
                    const buf = file.data;
                    file.data = &.{};
                    defer a.free(buf);
                    const prior = current;
                    current = .{ .id = file.id, .bytes = if (file.result > 0) buf[0..@intCast(file.result)] else "" };
                    defer current = prior;
                    if (!Host.dispatch(guest, name, file.id, file.result)) file.release();
                }
            }
        };

        var targets: [33]Target = @splat(.{});
        var files: [64]File = @splat(.{});
        var serial: i32 = 0;
        var workers: usize = 0;
        var current: struct { id: i32 = 0, bytes: String = "" } = .{};
        var posted = std.atomic.Value(bool).init(false);
        var stopped = std.atomic.Value(bool).init(false);

        fn belongs(file: *File, guest: i32) bool {
            if (file.id == 0 or file.owner.guest != guest) return false;
            const owner = Host.resolve(guest) orelse return false;
            return std.meta.eql(file.owner, owner);
        }

        // A wake is a hint. It may occur on a native worker or synchronously
        // inside start. All view and guest state is confined to the event loop.
        fn dropWake(_: u32) callconv(.c) void {
            schedule();
        }
        fn dragWake(_: u64) callconv(.c) void {
            schedule();
        }
        fn schedule() void {
            if (stopped.load(.acquire) or posted.swap(true, .acq_rel)) return;
            if (@import("builtin").is_test) return;
            if (!loop.tryPost(0, null, pump)) {
                const retry = std.Thread.spawn(.{}, retryPost, .{}) catch {
                    posted.store(false, .release);
                    return;
                };
                retry.detach();
            }
        }
        fn retryPost() void {
            while (!stopped.load(.acquire)) {
                std.Io.sleep(eb.defaultIo(), .fromMilliseconds(16), .awake) catch break;
                if (loop.tryPost(0, null, pump)) return;
            }
            posted.store(false, .release);
        }

        // Both native registration and outgoing drag start can run nested
        // event loops. Do not call them under the UI lock of an import.
        pub fn enqueue(op: i32, guest: i32, handler: String, json: String) i32 {
            if (stopped.load(.acquire)) return -9;
            if (handler.len == 0 or op < 0 or op > 7 or op == 4 or json.len > 2 << 20) return -5;
            if (!loop.canPostFromWorker()) return -1;
            const source = op >= 5;
            if (source and Host.currentGuest() != guest) return -2;
            const owner = Host.resolve(guest) orelse return -6;
            var empty: ?*Target = null;
            const target = for (&targets) |*item| {
                if (item.owner.view == owner.view) break item;
                if (item.owner.view == 0) empty = item;
            } else empty orelse return -8;
            if (target.starting or target.request != null or (source and target.token != 0)) return -8;
            const bytes = if (source) a.dupe(u8, json) catch return -4 else "";
            target.owner = owner;
            target.request = .{ .handler = handler, .actions = @fromBackingInt(@as(u32, @intCast(op & 3))), .source = source, .json = bytes };
            if (@import("builtin").is_test) return 0;
            if (!loop.tryPost(0, target, begin)) {
                a.free(bytes);
                target.request = null;
                return -8;
            }
            return 0;
        }

        fn begin(ctx: ?*anyopaque) callconv(.c) void {
            if (stopped.load(.acquire)) return;
            const target: *Target = @ptrCast(@alignCast(ctx.?));
            const req = target.request orelse return;
            target.request = null;
            defer a.free(req.json);
            if (!target.live()) return target.retire();
            const owner = target.owner;
            target.starting = true;
            const result = apply(target, req) catch |err| -status(err);
            if (target.owner.view != owner.view) return;
            if (!target.live()) return target.retire();
            target.starting = false;
            if (result != 0 or !req.source) _ = Host.dispatch(owner.guest, req.handler, owner.guest, result);
        }
        fn apply(target: *Target, req: Request) !i32 {
            const view = target.owner.view;
            if (req.source) {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const paths = try outgoing(arena.allocator(), req.json);
                const token = try core.dragFiles(view, paths, req.actions, dragWake);
                if (target.owner.view != view or !target.live()) {
                    core.releaseDragFiles(view, token) catch {};
                    return error.InvalidHandle;
                }
                target.token = token;
                target.completion = req.handler;
            } else {
                try core.setFileDrop(view, req.actions, if (req.actions == .none) null else dropWake);
                if (target.owner.view != view or !target.live()) return error.InvalidHandle;
                target.revoke();
                target.handler = if (req.actions == .none) "" else req.handler;
            }
            schedule();
            return 0;
        }
        fn pump(_: ?*anyopaque) callconv(.c) void {
            posted.store(false, .release);
            if (stopped.load(.acquire)) return;
            for (&targets) |*target| {
                if (target.owner.view == 0) continue;
                if (!target.live()) {
                    target.retire();
                    continue;
                }
                if (target.token != 0) completeDrag(target);
                if (target.handler.len != 0 and workers < max_tasks) nextDrop(target);
            }
        }
        fn completeDrag(target: *Target) void {
            const view = target.owner.view;
            const token = target.token;
            const action = core.readDragFiles(view, token) catch |err| {
                if (err == error.WouldBlock) return;
                return finishDrag(target, -status(err));
            };
            finishDrag(target, @intCast(@backingInt(action)));
        }
        fn finishDrag(target: *Target, result: i32) void {
            core.releaseDragFiles(target.owner.view, target.token) catch {};
            target.token = 0;
            const guest = target.owner.guest;
            _ = Host.dispatch(guest, target.completion, guest, result);
        }
        fn nextDrop(target: *Target) void {
            var free: ?*File = null;
            for (&files) |*file| {
                if (file.id == 0 and file.worker == null) free = file;
                if (file.id > 0 and file.opening and file.owner.view == target.owner.view) return;
            }
            const file = free orelse return;
            const owner = target.owner;
            var len: u32 = 0;
            _ = core.readFileDrop(owner.view, &.{}, &len) catch |err| {
                if (err != error.BufferTooSmall) return;
            };
            if (len == 0 or len > eb.FileDrop.max_path_bytes or serial == std.math.maxInt(i32)) return;
            const path = a.alloc(u8, len) catch return;
            const drop = core.readFileDrop(owner.view, path, &len) catch {
                a.free(path);
                return;
            };
            serial += 1;
            file.* = .{ .owner = owner, .id = serial, .opening = true, .path = path, .handler = target.handler, .drop = drop };
            file.submit() catch {
                file.release();
                _ = Host.dispatch(owner.guest, target.handler, owner.guest, -4);
                schedule();
            };
        }

        pub fn access(op: i32, id: i32, bytes: []u8, handler: String) i32 {
            if (id <= 0) return -6;
            const file = for (&files) |*f| {
                if (f.id == id and !f.opening) break f;
            } else return -6;
            if (!belongs(file, Host.currentGuest())) return -2;
            switch (op) {
                8 => {
                    if (bytes.len != 32) return -5;
                    const info = [4]f64{ file.drop.x, file.drop.y, @floatFromInt(@backingInt(file.drop.action)), @floatFromInt(file.size) };
                    @memcpy(bytes, std.mem.asBytes(&info));
                    return 0;
                },
                9 => return copy(std.fs.path.basename(file.path), bytes),
                10 => {
                    if (handler.len == 0 or bytes.len != 12) return -5;
                    if (file.worker != null or workers == max_tasks) return -8;
                    const offset = std.mem.readInt(u64, bytes[0..8], .little);
                    const count = std.mem.readInt(u32, bytes[8..12], .little);
                    if (count == 0 or count > max_chunk or offset > file.size) return -5;
                    file.offset = offset;
                    file.handler = handler;
                    file.data = a.alloc(u8, count) catch return -4;
                    file.submit() catch {
                        a.free(file.data);
                        file.data = &.{};
                        return -4;
                    };
                    return 0;
                },
                11 => return if (current.id == id) copy(current.bytes, bytes) else -6,
                12 => {
                    file.release();
                    schedule();
                    return 0;
                },
                else => return -5,
            }
        }
        fn copy(value: String, out: []u8) i32 {
            if (out.len != 0) {
                if (out.len < value.len) return -7;
                @memcpy(out[0..value.len], value);
            }
            return @intCast(value.len);
        }
        pub fn close(owner: u32) void {
            for (&targets) |*target| if (target.owner.window == owner and owner != 0) target.retire();
        }
        pub fn shutdown() void {
            stopped.store(true, .release);
            for (&targets) |*target| {
                if (target.owner.view == 0) continue;
                if (target.handler.len != 0) core.setFileDrop(target.owner.view, .none, null) catch {};
                target.retire();
            }
            for (&files) |*file| {
                if (file.worker) |thread| thread.join();
                file.worker = null;
                file.release();
            }
        }
    };
}

test "drop handles follow the receiving view and do not imply drag permission" {
    const t = std.testing;
    const Mock = struct {
        const backend = @This(){};
        var path: [:0]const u8 = "";
        var pending: bool = true;
        var active: i32 = 7;
        var view: u32 = 99;
        var result: i32 = -99;
        var data: [4]u8 = undefined;
        var released: usize = 0;
        fn resolve(id: i32) ?Owner {
            if (id == 8) return .{ .guest = id, .window = 89, .view = 100 };
            return if (id == 7) .{ .guest = id, .window = 88, .view = view } else null;
        }
        fn currentGuest() i32 {
            return active;
        }
        fn dispatch(owner: i32, handler: String, id: i32, value: i32) bool {
            std.debug.assert(owner == 7);
            result = value;
            if (std.mem.eql(u8, handler, "read")) {
                std.debug.assert(Drag(@This()).access(11, id, &data, "") == 4);
            }
            return true;
        }
        fn setFileDrop(_: @This(), v: u32, _: eb.FileDragActions, wake: ?eb.FileDropWakeHandler) !void {
            std.debug.assert(v == view);
            if (wake) |callback| callback(v);
        }
        fn readFileDrop(_: @This(), v: u32, bytes: []u8, len: *u32) !eb.FileDrop {
            std.debug.assert(v == view);
            if (!pending) return error.WouldBlock;
            len.* = @intCast(path.len);
            if (bytes.len == 0) return error.BufferTooSmall;
            @memcpy(bytes, path);
            pending = false;
            return .{ .x = 1.5, .y = 23, .action = .copy };
        }
        fn dragFiles(_: @This(), v: u32, paths: []const String, actions: eb.FileDragActions, wake: ?eb.DragFilesWakeHandler) !u64 {
            std.debug.assert(v == view and paths.len == 1 and std.mem.eql(u8, paths[0], path) and actions == .link);
            wake.?(123);
            return 123;
        }
        fn readDragFiles(_: @This(), v: u32, token: u64) !eb.FileDragAction {
            std.debug.assert(v == view and token == 123);
            return .link;
        }
        fn releaseDragFiles(_: @This(), _: u32, _: u64) !void {
            released += 1;
        }
    };
    const D = Drag(Mock);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "hello" });
    Mock.path = try tmp.dir.realPathFileAlloc(t.io, "a.txt", t.allocator);
    defer t.allocator.free(Mock.path);
    defer storage.resetTestGrants();
    defer D.shutdown();
    try t.expectEqual(0, D.enqueue(1, 7, "drop", ""));
    const target = &D.targets[D.targets.len - 1];
    D.begin(target);
    try t.expectEqual(0, Mock.result);
    D.pump(null);
    const file = &D.files[D.files.len - 1];
    D.File.finish(file);
    const id = Mock.result;
    try t.expect(id > 0);
    var buf: [12]u8 = @splat(0);
    try t.expectEqual(5, D.access(9, id, &buf, ""));
    try t.expectEqualStrings("a.txt", buf[0..5]);
    Mock.active = 0;
    try t.expectEqual(-2, D.access(12, id, &.{}, ""));
    try t.expectEqual(-2, D.enqueue(6, 7, "drag", "[]"));
    Mock.active = 7;
    Mock.view += 1;
    try t.expectEqual(-2, D.access(9, id, &buf, ""));
    Mock.view -= 1;
    const json = try std.json.Stringify.valueAlloc(t.allocator, [_]String{Mock.path}, .{});
    defer t.allocator.free(json);
    try t.expectEqual(0, D.enqueue(6, 7, "drag", json));
    D.begin(target);
    try t.expectEqual(-2, Mock.result);
    try storage.grant(Mock.path, false);
    try t.expectEqual(0, D.enqueue(6, 7, "drag", json));
    D.begin(target);
    D.pump(null);
    try t.expectEqual(2, Mock.result);
    try t.expectEqual(1, Mock.released);
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.rename("a.txt", tmp.dir, "moved.txt", t.io);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "other" });
    }
    buf = @splat(0);
    buf[0] = 1;
    buf[8] = 4;
    try t.expectEqual(0, D.access(10, id, &buf, "read"));
    try t.expectEqual(-8, D.access(10, id, &buf, "read"));
    D.File.finish(file);
    try t.expectEqualStrings("ello", &Mock.data);
    try t.expectEqual(-6, D.access(11, id, &buf, ""));
    try t.expectEqual(0, D.enqueue(1, 7, "new", ""));
    D.begin(target);
    try t.expectEqual(-6, D.access(9, id, &buf, ""));
    Mock.pending = true;
    D.pump(null);
    D.close(88);
    D.File.finish(file);
    try t.expectEqual(0, Mock.result);
    try t.expectEqual(null, file.pinned);

    // The previous close had an opening worker whose completion posted
    // another wake. This time a different window owns all 64 *idle* files.
    const other = Owner{ .guest = 8, .window = 89, .view = 100 };
    D.targets[0] = .{ .owner = other };
    for (&D.files, 0..) |*slot, i| slot.* = .{ .owner = other, .id = @intCast(i + 1) };
    D.serial = @intCast(D.files.len);
    try t.expectEqual(0, D.enqueue(1, 7, "drop", ""));
    D.begin(target);
    Mock.pending = true;
    D.dropWake(Mock.view);
    D.pump(null);
    try t.expect(Mock.pending and !D.posted.load(.acquire));
    D.close(other.window);
    try t.expect(D.posted.load(.acquire));
    D.pump(null);
    try t.expect(!Mock.pending);
    D.File.finish(file);
    try t.expect(Mock.result > D.files.len);
    try t.expectEqual(0, D.access(12, Mock.result, &.{}, ""));
}

test "file drops reject directories, relative paths and symlinks" {
    const t = std.testing;
    try t.expectError(error.Denied, picker.openDropped("a.txt"));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.expectError(error.Denied, picker.openDropped(root));
    if (@import("builtin").os.tag == .windows) return;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "private", .data = "secret" });
    try tmp.dir.symLink(t.io, "private", "dropped", .{});
    const link = try std.fs.path.join(t.allocator, &.{ root, "dropped" });
    defer t.allocator.free(link);
    try t.expectError(error.Denied, picker.openDropped(link));
}
