//! Portable fallback costs for one UI document at a time. The quick discovery
//! probe is independent. From package/src/ui-core on Linux or Windows:
//! zig build-exe src/font_fallback_bench.zig -lc -O ReleaseSmall -femit-bin=fallback
//! ./fallback 100 [font-directory] 2> fallback.csv
//! Use the same OS font set and compare complete runs in ABBA order. Each
//! workload starts from a fresh backend. Repeated text layout resolves and
//! shapes on that same backend, excluding rasterization and GPU work.
//! Durations are totals over iterations. Only the final run's glyphs are
//! hashed. Mapping counts and virtual spans count unique live mappings.
//! reused_faces and reused_bytes count additional sibling references and
//! their spans, including heap-backed copies. RSS is separate. Process
//! counters are snapshots outside the timed regions, or -1 if unavailable.
const std = @import("std");
const builtin = @import("builtin");
const portable = @import("text/portable.zig");
const font = @import("text/font.zig");
const clock = std.Io.Clock.awake;
const alloc = std.heap.c_allocator;

const Process = struct {
    handles: i64 = -1,
    rss: i64 = -1,

    fn snapshot(io: std.Io) Process {
        switch (builtin.os.tag) {
            .windows => return windows.snapshot(),
            .linux => return .{
                .handles = linuxDescriptors(io) catch -1,
                .rss = linuxResident(io) catch -1,
            },
            else => return .{},
        }
    }

    fn linuxDescriptors(io: std.Io) !i64 {
        var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var count: i64 = -1; // Exclude the directory itself.
        while (try it.next(io)) |_| count += 1;
        return count;
    }

    fn linuxResident(io: std.Io) !i64 {
        var buf: [8192]u8 = undefined;
        const status = try std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buf);
        var lines = std.mem.tokenizeScalar(u8, status, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "VmRSS:")) continue;
            var fields = std.mem.tokenizeAny(u8, line[6..], " \t");
            return (try std.fmt.parseInt(i64, fields.next() orelse return -1, 10)) * 1024;
        }
        return -1;
    }

    const windows = struct {
        const w = std.os.windows;
        const Memory = extern struct {
            size: u32,
            faults: u32,
            peak: usize,
            resident: usize,
            other: [6]usize,
        };
        extern "kernel32" fn GetProcessHandleCount(w.HANDLE, *u32) callconv(.winapi) i32;
        extern "kernel32" fn K32GetProcessMemoryInfo(w.HANDLE, *Memory, u32) callconv(.winapi) i32;

        fn snapshot() Process {
            const process = w.GetCurrentProcess();
            var count: u32 = 0;
            var memory: Memory = undefined;
            memory.size = @sizeOf(Memory);
            return .{
                .handles = if (GetProcessHandleCount(process, &count) != 0) count else -1,
                .rss = if (K32GetProcessMemoryInfo(process, &memory, @sizeOf(Memory)) != 0) @intCast(memory.resident) else -1,
            };
        }
    };
};

const Storage = struct {
    mappings: usize = 0,
    bytes: u64 = 0,
    fallback_bytes: u64 = 0,
    reused_faces: usize = 0,
    reused_bytes: u64 = 0,

    fn record(s: *Storage, mm: std.Io.File.MemoryMap, refs: usize) void {
        if (mm.section != null) {
            s.mappings += 1;
            s.bytes += mm.memory.len;
        } else s.fallback_bytes += mm.memory.len;
        s.reused_faces += refs - 1;
        s.reused_bytes += @as(u64, mm.memory.len) * (refs - 1);
    }
};

fn report(io: std.Io, workload: []const u8, phase: []const u8, iterations: usize, elapsed: i128, loader: ?*portable.PortableBackend, glyphs: []const font.Glyph) void {
    const proc = Process.snapshot(io);
    var files: usize = 0;
    var storage: Storage = .{};
    var failed: usize = 0;
    var missing: usize = 0;
    var hash = std.hash.Wyhash.init(0);
    if (loader) |s| {
        for (s.sys.items) |entry| if (entry.failed) {
            failed += 1;
        };
        for (s.faces.items) |face| {
            if (comptime @hasField(@TypeOf(face.*), "file")) {
                if (face.file != null) files += 1;
            }
            switch (face.backing) {
                .mapped => |mm| storage.record(mm, 1),
                else => {},
            }
        }
        if (comptime @hasField(@TypeOf(s.*), "collections")) {
            for (s.collections.items) |entry| {
                if (entry) |c| storage.record(c.mapping, c.refs);
            }
        }
        for (glyphs) |g| {
            if (g.id == 0) missing += 1;
            if (s.instances.items[g.font].face) |fi| hash.update(s.faces.items[fi].family);
            inline for (.{ "id", "font", "advance", "cluster", "x_offset", "y_offset" }) |field|
                hash.update(std.mem.asBytes(&@field(g, field)));
        }
    }
    std.debug.print("{s},{s},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{x},{d},{d}\n", .{
        workload,                               phase,                                    iterations,             elapsed,
        if (loader) |s| s.sys.items.len else 0, if (loader) |s| s.faces.items.len else 0, failed,                 files,
        storage.mappings,                       storage.bytes,                            storage.fallback_bytes, proc.handles,
        proc.rss,                               glyphs.len,                               missing,                hash.final(),
        storage.reused_faces,                   storage.reused_bytes,
    });
}

fn workloadProbe(io: std.Io, opts: portable.Options, repeats: usize, workload: []const u8, text: []const u8) !void {
    report(io, workload, "before", 0, 0, null, &.{});
    {
        const backend = try portable.PortableBackend.create(alloc, opts);
        defer backend.deinit();
        const s: *portable.PortableBackend = @ptrCast(@alignCast(backend.ptr));
        const spec: font.FontSpec = .{ .families = &.{"system-ui"}, .size = 16 };
        const start = clock.now(io);
        const id = backend.resolve(spec);
        const end = clock.now(io);
        if (s.instances.items[id].face == null) return error.NoUsableFont;
        report(io, workload, "resolve", 1, end.nanoseconds - start.nanoseconds, s, &.{});
        var glyphs: std.ArrayList(font.Glyph) = .empty;
        defer glyphs.deinit(alloc);
        for ([_]usize{ 1, repeats }, 0..) |n, phase| {
            const begin = clock.now(io);
            for (0..n) |_| {
                glyphs.clearRetainingCapacity();
                try backend.shape(backend.resolve(spec), text, &glyphs, alloc);
            }
            const elapsed = clock.now(io).nanoseconds - begin.nanoseconds;
            if (glyphs.items.len == 0) return error.NoGlyphs;
            report(io, workload, if (phase == 0) "first" else "repeat", n, elapsed, s, glyphs.items);
        }
    }
    report(io, workload, "after", 0, 0, null, &.{});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const repeats = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 100;
    if (repeats == 0 or repeats > 10000 or args.len > 3) return error.InvalidArguments;
    const opts: portable.Options = if (args.len > 2)
        .{ .system_fonts = false, .extra_dirs = &.{args[2]} }
    else
        .{};
    std.debug.print("workload,phase,iterations,elapsed_ns,indexed,faces,failed,files,mappings,mapped_bytes,heap_fallback_bytes,handles,rss_bytes,glyphs,missing,fingerprint,reused_faces,reused_bytes\n", .{});
    try workloadProbe(init.io, opts, repeats, "mixed", "Font Ω Ж العربية हिन्दी 日本語 漢字 한국어 😀");
    try workloadProbe(init.io, opts, repeats, "missing", "\u{10ffff}");
}
