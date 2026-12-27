// Only the trusted local desktop can request output. Core owns final file
// publication. The native Save As selection never becomes a storage grant.
const std = @import("std");
const eb = @import("electrobun");
const windows = @import("windows.zig");
const loop = @import("loop.zig");

pub const Source = struct { view: u32, window: u32, epoch: u64 };
const Callback = *const fn ([]const u8, i32, i32) void;
const Kind = eb.WebviewOutputKind;
const Settings = eb.WebviewPageSettings;

// Guest values are six little-endian doubles in points. Validate before
// opening a dialog, even for raw calls bypassing the AssemblyScript SDK.
fn page(bytes: []const u8) !?Settings {
    if (bytes.len == 0) return null;
    if (bytes.len != 48) return error.InvalidArgument;
    const p = std.mem.bytesToValue([6]f64, bytes[0..48]);
    const options = Settings{ .width = p[0], .height = p[1], .marginTop = p[2], .marginRight = p[3], .marginBottom = p[4], .marginLeft = p[5] };
    if (!options.valid()) return error.InvalidArgument;
    return options;
}

pub fn Output(comptime Host: type) type {
    return struct {
        const Job = struct {
            handle: i32 = 0,
            source: Source = undefined,
            kind: Kind = undefined,
            handler: []const u8 = "",
            callback: Callback = undefined,
            settings: ?Settings = null,
            document: u64 = 0,
            dialog: u64 = 0,
            output: u64 = 0,
            cancelled: bool = false,
        };
        var jobs: [4]Job = @splat(.{});
        var draining = false;
        var nested = false;
        var pending = std.atomic.Value(bool).init(false);
        var stopped = std.atomic.Value(bool).init(false);

        fn flags(view: u32) !i32 {
            const c = try Host.backend().webviewOutputCapabilities(view);
            var bits: i32 = 0;
            if (c.print) bits |= 1;
            if (c.pdf) bits |= 2;
            if (c.snapshot) bits |= 4;
            if (c.print_settings) bits |= 8;
            if (c.pdf_settings) bits |= 16;
            if (c.print_dialog_only) bits |= 32;
            return bits;
        }

        pub fn capabilities(id: i32) i32 {
            const source = Host.resolve(id, false) catch return 0;
            const caps = flags(source.view) catch return 0;
            if (caps & (2 | 4) != 0) {
                _ = Host.backend().getWebviewOutputDocument(source.view) catch return caps & ~@as(i32, 2 | 4 | 16);
            }
            return caps;
        }

        pub fn request(id: i32, op: i32, handler: []const u8, options: []const u8, callback: Callback) i32 {
            if (stopped.load(.acquire)) return -9;
            if (!loop.canPostFromWorker()) return -1;
            if (handler.len == 0) return -5;
            const kind: Kind = switch (op) {
                1 => .print,
                2 => .pdf,
                4 => .snapshot,
                else => return -5,
            };
            const settings = page(options) catch return -5;
            if (kind == .snapshot and settings != null) return -5;
            const source = Host.resolve(id, false) catch |err| return -windows.status(err);
            const caps = flags(source.view) catch |err| return -windows.status(err);
            if (caps & op == 0 or (settings != null and caps & (op << 3) == 0)) return -1;
            for (jobs) |job| if (job.handle == id) return -8;
            for (&jobs) |*job| {
                if (job.handle != 0) continue;
                // Capture native document identity while accepting the request.
                // A delayed lifecycle event can leave the observed epoch stale.
                const document = if (kind == .print) 0 else Host.backend().getWebviewOutputDocument(source.view) catch |err| return -windows.status(err);
                job.* = .{ .handle = id, .source = source, .kind = kind, .handler = handler, .settings = settings, .callback = callback, .document = document };
                if (!schedule()) {
                    job.* = .{};
                    return -8;
                }
                return 0;
            }
            return -8;
        }

        pub fn cancel(id: i32) i32 {
            if (id <= 0) return -6;
            for (&jobs) |*job| if (job.handle == id) {
                job.cancelled = true;
                return if (schedule()) 0 else -8;
            };
            return -6;
        }

        // Wakes can arrive inline, on worker threads or after token release.
        // They carry no authority. Only reads using the live owner's token do.
        fn wake(_: u64) callconv(.c) void {
            _ = schedule();
        }

        fn schedule() bool {
            if (stopped.load(.acquire)) return false;
            if (pending.swap(true, .acq_rel)) return true;
            if (@import("builtin").is_test) return true;
            if (loop.tryPost(0, null, drain)) return true;
            pending.store(false, .release);
            return false;
        }

        fn verify(job: *Job) !void {
            if (job.cancelled) return error.Cancelled;
            const current = Host.resolve(job.handle, true) catch return error.Cancelled;
            if (job.cancelled or !std.meta.eql(current, job.source)) return error.Cancelled;
        }

        fn advance(job: *Job) !bool {
            const core = Host.backend();
            const src = job.source;
            if (job.output == 0) {
                try verify(job);
                var small: [4096]u8 = undefined;
                var path: []u8 = &small;
                defer if (path.len > small.len) std.heap.c_allocator.free(path);
                var options = eb.WebviewOutputOptions{ .kind = job.kind, .settings = job.settings };
                if (job.kind != .print) {
                    if (job.dialog == 0) {
                        const pdf = job.kind == .pdf;
                        job.dialog = try core.saveAs(src.window, .{
                            .filename = if (pdf) "document.pdf" else "snapshot.png",
                            .extensions = if (pdf) "pdf" else "png",
                        }, wake);
                    }
                    var len: u32 = 0;
                    core.readSaveAs(src.window, job.dialog, path, &len) catch |err| switch (err) {
                        error.WouldBlock => return false,
                        error.BufferTooSmall => {
                            if (len <= small.len or len > eb.SaveAsOptions.max_path_bytes) return error.InvalidArgument;
                            path = try std.heap.c_allocator.alloc(u8, len);
                            try core.readSaveAs(src.window, job.dialog, path, &len);
                        },
                        else => return err,
                    };
                    try core.releaseSaveAs(src.window, job.dialog);
                    job.dialog = 0;
                    options.path = path[0..len];
                    // A modal dialog can pump navigation events. Drain Core
                    // again and compare the original epoch before exporting.
                    try verify(job);
                    // The renderer checks the original ticket atomically with
                    // starting output, even on same-URL document replacement.
                    job.output = try core.startWebviewOutputForDocument(src.view, job.document, options, wake);
                } else {
                    job.output = try core.startWebviewOutput(src.view, options, wake);
                }
            }
            if (job.cancelled) try core.cancelWebviewOutput(src.view, job.output);
            core.readWebviewOutput(src.view, job.output) catch |err| {
                if (err == error.WouldBlock) return false;
                return err;
            };
            return true;
        }

        fn cleanup(job: *Job) void {
            const core = Host.backend();
            if (job.dialog != 0) {
                core.cancelSaveAs(job.source.window, job.dialog) catch {};
                core.releaseSaveAs(job.source.window, job.dialog) catch {};
            }
            if (job.output != 0) core.releaseWebviewOutput(job.source.view, job.output) catch {};
            job.* = .{};
        }

        fn drain(_: ?*anyopaque) callconv(.c) void {
            pending.store(false, .release);
            if (stopped.load(.acquire)) return;
            // A dialog may pump a nested native run loop while its start
            // call is still returning the token. Never start that job twice.
            if (draining) {
                nested = true;
                return;
            }
            draining = true;
            defer {
                draining = false;
                if (nested) _ = schedule();
                nested = false;
            }
            for (&jobs) |*job| {
                if (job.handle == 0) continue;
                var status: i32 = 0;
                const done = advance(job) catch |err| blk: {
                    status = -windows.status(err);
                    break :blk true;
                };
                if (!done) continue;
                const finished = job.*;
                cleanup(job);
                finished.callback(finished.handler, finished.handle, status);
            }
        }

        pub fn shutdown() void {
            stopped.store(true, .release);
            for (&jobs) |*job| {
                if (job.handle == 0) continue;
                if (job.output != 0) Host.backend().cancelWebviewOutput(job.source.view, job.output) catch {};
                cleanup(job);
            }
        }
    };
}

test "output binds the private destination to one document and releases tokens once" {
    const t = std.testing;
    const Fake = struct {
        const Engine = Output(@This());
        var host: @This() = .{};
        var epoch: u64 = 8;
        var ticket: u64 = 0x8000000000000011;
        var supported = true;
        var guarded: usize = 0;
        var selected = false;
        var changed = false;
        var complete = false;
        var starts: usize = 0;
        var dialogs: usize = 0;
        var releases: usize = 0;
        var callbacks: usize = 0;
        var result: i32 = 999;
        const path = @as([4096]u8, @splat(97)) ++ ".pdf".*;
        fn backend() *@This() {
            return &host;
        }
        fn resolve(id: i32, _: bool) !Source {
            try t.expectEqual(7, id);
            return .{ .view = 400, .window = 900, .epoch = epoch };
        }
        fn webviewOutputCapabilities(_: *@This(), view: u32) !eb.WebviewOutputCapabilities {
            try t.expectEqual(400, view);
            return .{ .print = true, .pdf = true, .snapshot = false, .pdf_settings = true, .print_settings = false, .print_dialog_only = true };
        }
        fn getWebviewOutputDocument(_: *@This(), view: u32) !u64 {
            try t.expectEqual(400, view);
            if (!supported) return error.Unavailable;
            return ticket;
        }
        fn saveAs(_: *@This(), win: u32, opts: eb.SaveAsOptions, wake: eb.SaveAsWakeHandler) !u64 {
            try t.expectEqual(900, win);
            try t.expectEqualStrings("document.pdf", opts.filename);
            dialogs += 1;
            wake(41);
            Engine.drain(null);
            return 41;
        }
        fn readSaveAs(_: *@This(), win: u32, token: u64, buf: []u8, len: *u32) !void {
            try t.expect(win == 900 and token == 41);
            if (!selected) return error.WouldBlock;
            len.* = path.len;
            if (buf.len < path.len) return error.BufferTooSmall;
            @memcpy(buf[0..path.len], &path);
            if (changed) epoch += 1;
        }
        fn cancelSaveAs(_: *@This(), _: u32, _: u64) !void {}
        fn releaseSaveAs(_: *@This(), _: u32, _: u64) !void {
            dialogs -= 1;
        }
        fn startWebviewOutput(_: *@This(), view: u32, opts: eb.WebviewOutputOptions, _: eb.WebviewOutputWakeHandler) !u64 {
            try t.expect(view == 400 and dialogs == 0 and opts.kind == .print);
            try t.expect(opts.path == null and opts.settings == null);
            return error.WouldBlock;
        }
        fn startWebviewOutputForDocument(_: *@This(), view: u32, document: u64, opts: eb.WebviewOutputOptions, wake: eb.WebviewOutputWakeHandler) !u64 {
            try t.expect(view == 400 and dialogs == 0 and opts.kind == .pdf);
            guarded += 1;
            if (document != ticket) return error.Cancelled;
            try t.expectEqualStrings(&path, opts.path.?);
            try t.expectEqual(612, opts.settings.?.width);
            starts += 1;
            wake(55);
            return 55;
        }
        fn readWebviewOutput(_: *@This(), view: u32, token: u64) !void {
            try t.expect(view == 400 and token == 55);
            if (!complete) return error.WouldBlock;
        }
        fn cancelWebviewOutput(_: *@This(), _: u32, _: u64) !void {}
        fn releaseWebviewOutput(_: *@This(), _: u32, _: u64) !void {
            releases += 1;
        }
        fn callback(name: []const u8, id: i32, status: i32) void {
            std.debug.assert(id == 7 and std.mem.eql(u8, name, "done"));
            callbacks += 1;
            result = status;
        }
    };
    const engine = Fake.Engine;
    defer engine.shutdown();
    const settings = std.mem.asBytes(&[6]f64{ 612, 792, 36, 36, 36, 36 });
    Fake.supported = false;
    try t.expectEqual(33, engine.capabilities(7));
    try t.expectEqual(-1, engine.request(7, 2, "done", settings, Fake.callback));
    try t.expectEqual(0, Fake.dialogs);
    Fake.supported = true;
    try t.expectEqual(51, engine.capabilities(7));
    try t.expectEqual(-1, engine.request(7, 4, "done", &.{}, Fake.callback));
    try t.expectEqual(-1, engine.request(7, 1, "done", settings, Fake.callback));
    try t.expectEqual(-5, engine.request(7, 2, "done", &(@as([48]u8, @splat(0))), Fake.callback));
    try t.expectEqual(0, engine.request(7, 2, "done", settings, Fake.callback));
    try t.expectEqual(-8, engine.request(7, 2, "done", settings, Fake.callback));
    engine.drain(null);
    try t.expectEqual(1, Fake.dialogs);
    Fake.selected = true;
    Fake.changed = true;
    engine.drain(null);
    try t.expectEqual(-3, Fake.result);
    try t.expectEqual(0, Fake.dialogs);
    try t.expectEqual(0, Fake.starts);
    Fake.changed = false;
    try t.expectEqual(0, engine.request(7, 2, "done", settings, Fake.callback));
    engine.drain(null);
    try t.expectEqual(1, Fake.starts);
    try t.expectEqual(1, Fake.callbacks);
    Fake.complete = true;
    engine.wake(55);
    engine.drain(null);
    engine.wake(55);
    engine.drain(null);
    try t.expectEqual(1, Fake.releases);
    try t.expectEqual(2, Fake.callbacks);
    try t.expectEqual(0, Fake.result);
    Fake.supported = false;
    try t.expectEqual(0, engine.request(7, 1, "done", &.{}, Fake.callback));
    engine.drain(null);
    Fake.supported = true;
    try t.expectEqual(-8, Fake.result);
    try t.expectEqual(0, engine.request(7, 2, "done", settings, Fake.callback));
    try t.expectEqual(0, engine.cancel(7));
    engine.drain(null);
    try t.expectEqual(-3, Fake.result);
    try t.expectEqual(4, Fake.callbacks);
    try t.expectEqual(1, Fake.starts);

    // The native page changed after the prompt opened but the lifecycle
    // queue still reports the same epoch. Never retry an unguarded start.
    Fake.selected = false;
    try t.expectEqual(0, engine.request(7, 2, "done", settings, Fake.callback));
    engine.drain(null);
    try t.expectEqual(1, Fake.dialogs);
    Fake.ticket += 1;
    Fake.selected = true;
    engine.drain(null);
    try t.expectEqual(-3, Fake.result);
    try t.expectEqual(5, Fake.callbacks);
    try t.expectEqual(0, Fake.dialogs);
    try t.expectEqual(2, Fake.guarded);
    try t.expectEqual(1, Fake.starts);
    try t.expectEqual(1, Fake.releases);
}
