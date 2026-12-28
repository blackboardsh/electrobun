//! From package/src/ui-core, compile with the same Zig and mode per revision:
//! zig build-exe src/font_index_bench.zig -lc -O ReleaseSmall -femit-bin=font-index
//! ./font-index [samples] [font-directory]  (default 12, platform directories)
//! Compare the same directory in ABBA order, keeping the fingerprint fixed.
//! Each sample uses a fresh portable backend. Sample 0 is reported separately
//! from warm repetitions by its index. No attempt is made to flush OS caches.
//! Timings exclude logging, inventory checks and teardown. CSV on stderr.
const std = @import("std");
const portable = @import("text/portable.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const samples = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 12;
    if (samples == 0 or samples > 10000 or args.len > 3) return error.InvalidArguments;
    const opts: portable.Options = if (args.len > 2)
        .{ .system_fonts = false, .extra_dirs = &.{args[2]} }
    else
        .{};
    const clock = std.Io.Clock.awake;
    std.debug.print("sample,faces,fingerprint,scan_ns,first_resolve_including_scan_ns\n", .{});
    for (0..samples) |sample| {
        const backend = try portable.PortableBackend.create(std.heap.c_allocator, opts);
        defer backend.deinit();
        const loader: *portable.PortableBackend = @ptrCast(@alignCast(backend.ptr));
        const start = clock.now(init.io);
        loader.scanSystem();
        const indexed = clock.now(init.io);
        const id = backend.resolve(.{ .families = &.{"system-ui"}, .size = 16 });
        const end = clock.now(init.io);
        const selected = loader.instances.items[id].face orelse return error.NoUsableFont;
        if (loader.sys.items.len == 0) return error.NoIndexedFonts;
        // Include enumeration order and actual family selection, without
        // printing private font names or local directory paths.
        var hash = std.hash.Wyhash.init(0);
        for (loader.sys.items) |entry| {
            hash.update(entry.path);
            hash.update(std.mem.asBytes(&entry.index));
            hash.update(entry.family);
            hash.update(std.mem.asBytes(&entry.weight));
            hash.update(std.mem.asBytes(&entry.italic));
            hash.update(&.{@intFromBool(entry.face == selected)});
        }
        std.debug.print("{d},{d},{x},{d},{d}\n", .{
            sample,                                  loader.sys.items.len,                hash.final(),
            indexed.nanoseconds - start.nanoseconds, end.nanoseconds - start.nanoseconds,
        });
    }
}

// Allow isolated loader tests without linking the desktop or GPU backends.
test {
    _ = portable;
}
