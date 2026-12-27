//! Standalone interpreter for declared Spark helpers. No desktop, Core, WASI
//! or implicit host service imports. Blocking stream I/O runs in this child.
const std = @import("std");
const zw = @import("zwasm");
const File = std.Io.File;
const max_transfer = 64 * 1024;

const Context = struct {
    io: std.Io,
    args: []const [:0]const u8,
};

fn buffer(c: *zw.Caller, ptr: i32, len: i32) ?[]u8 {
    if (ptr < 0 or len < 0 or len > max_transfer) return null;
    const memory = (c.memory() orelse return null).slice();
    const start: usize = @intCast(ptr);
    const size: usize = @intCast(len);
    if (start > memory.len or size > memory.len - start) return null;
    return memory[start..][0..size];
}

fn readStdin(c: *zw.Caller, ptr: i32, len: i32) i32 {
    const bytes = buffer(c, ptr, len) orelse return -1;
    if (bytes.len == 0) return 0;
    const n = File.stdin().readStreaming(c.data(Context).io, &.{bytes}) catch |err|
        return if (err == error.EndOfStream) 0 else -1;
    return @intCast(n);
}

fn write(c: *zw.Caller, ptr: i32, len: i32, file: File) i32 {
    const bytes = buffer(c, ptr, len) orelse return -1;
    file.writeStreamingAll(c.data(Context).io, bytes) catch return -1;
    return len;
}

fn writeStdout(c: *zw.Caller, ptr: i32, len: i32) i32 {
    return write(c, ptr, len, File.stdout());
}

fn writeStderr(c: *zw.Caller, ptr: i32, len: i32) i32 {
    return write(c, ptr, len, File.stderr());
}

fn argCount(c: *zw.Caller) i32 {
    return @intCast(c.data(Context).args.len);
}

fn readArg(c: *zw.Caller, index: i32, ptr: i32, capacity: i32) i32 {
    const args = c.data(Context).args;
    if (index < 0 or index >= args.len) return -1;
    const arg = args[@intCast(index)];
    if (arg.len > max_transfer) return -1;
    if (capacity != 0) {
        const bytes = buffer(c, ptr, capacity) orelse return -1;
        if (arg.len > bytes.len) return -1;
        @memcpy(bytes[0..arg.len], arg);
    }
    return @intCast(arg.len);
}

fn abortGuest(_: *zw.Caller, _: i32, _: i32, _: i32, _: i32) error{GuestAborted}!void {
    return error.GuestAborted;
}

fn run(init: std.process.Init) !u8 {
    const allocator = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 1026) return error.InvalidArguments;
    var ctx = Context{ .io = init.io, .args = args[2..] };
    const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(16 << 20));
    defer allocator.free(wasm);
    var engine = try zw.Engine.init(allocator, .{});
    defer engine.deinit();
    var module = try engine.compile(wasm);
    defer module.deinit();
    var linker = zw.Linker.init(&engine);
    defer linker.deinit();
    inline for (.{ "readStdin", "writeStdout", "writeStderr", "argCount", "readArg" }) |name| {
        const callback = @field(@This(), name);
        try linker.defineFuncCtx("hop", name, &ctx, @TypeOf(callback), callback);
    }
    try linker.defineFunc("env", "abort", @TypeOf(abortGuest), abortGuest);
    var guest = try linker.instantiate(&module, .{
        .engine = .interp,
        .fuel = .{ .limited = zw.Module.default_fuel },
        .max_memory_pages = .{ .limited = 256 },
        .max_table_elements = .{ .limited = 65536 },
    });
    defer guest.deinit();
    const status = try guest.typedFunc(fn () i32, "run").call(.{});
    return std.math.cast(u8, status) orelse error.InvalidExitCode;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("spark-worker: {s}", .{@errorName(err)});
        return 1;
    };
}
