//! Prebuilt, single-window Spark interpreter. The event thread owns all calls.
//! The C host supplies the same binding table and packed words it uses for AOT.
const std = @import("std");
const zw = @import("zwasm");
const Type = zw.ir.zir.ValType;
const Word = zw.runtime.Value;
const allocator = std.heap.c_allocator;
const fuel = 50_000_000;

const Entry = extern struct {
    module: [*:0]const u8,
    name: [*:0]const u8,
    signature: [*:0]const u8,
};
const HostCall = *const fn (?*anyopaque, u32, [*]u8, usize, [*]const u64) callconv(.c) u64;
const max_args = 8;
const Binding = struct {
    index: u32,
    params: [max_args]Type,
    result: [1]Type,

    fn install(self: *Binding, index: u32, entry: Entry) !void {
        const sig = std.mem.span(entry.signature);
        if (sig.len == 0 or sig.len > max_args + 1) return error.BadImportSignature;
        self.index = index;
        for (sig[1..], 0..) |code, i| self.params[i] = try scalar(code);
        const n: usize = @intFromBool(sig[0] != 'v');
        if (n != 0) self.result[0] = try scalar(sig[0]);
        // Linker checks each imported function's arity and types at instantiation.
        try linker.defineFuncRaw(std.mem.span(entry.module), std.mem.span(entry.name), self, self.params[0 .. sig.len - 1], self.result[0..n], invoke);
    }

    fn scalar(code: u8) !Type {
        return switch (code) {
            'i' => .i32,
            'f' => .f32,
            else => error.BadImportSignature,
        };
    }

    fn invoke(caller: *zw.Caller, params: []const Word, result: []Word) !void {
        const self = caller.data(Binding);
        // Never retain the view across calls. memory.grow can invalidate it.
        const memory = (caller.memory() orelse return error.HostTrap).slice();
        var args: [max_args]u64 = undefined;
        for (params, 0..) |p, i| args[i] = p.u32;
        const value = host(null, self.index, memory.ptr, memory.len, &args);
        if (result.len != 0) result[0] = .{ .bits128 = @as(u32, @truncate(value)) };
    }
};

// The linker borrows binding signatures, and the module parser borrows its
// input bytes. Keep both alive through destruction of the guest.
var state: enum { closed, busy, ready } = .closed;
var source: []u8 = undefined;
var engine: zw.Engine = undefined;
var module: zw.Module = undefined;
var linker: zw.Linker = undefined;
var guest: zw.Instance = undefined;
var bindings: [64]Binding = undefined;
var host: HostCall = undefined;
var animated = false;

fn checkExport(name: []const u8, params: []const Type) !void {
    const sig = guest.exportFuncSig(name) orelse return error.MissingExport;
    if (sig.results.len != 0 or sig.params.len != params.len) return error.BadExportSignature;
    for (sig.params, params) |actual, expected| if (!actual.eql(expected)) return error.BadExportSignature;
}

fn init(bytes: []const u8, imports: []const Entry, invoke: HostCall) !void {
    source = try allocator.dupe(u8, bytes);
    errdefer allocator.free(source);
    engine = try zw.Engine.init(allocator, .{});
    errdefer engine.deinit();
    module = try engine.compile(source);
    errdefer module.deinit();
    linker = zw.Linker.init(&engine);
    errdefer linker.deinit();
    host = invoke;
    for (imports, 0..) |entry, i| try bindings[i].install(@intCast(i), entry);
    guest = try linker.instantiate(&module, .{
        .engine = .interp,
        .fuel = .{ .limited = fuel },
        .max_memory_pages = .{ .limited = 256 },
        .max_table_elements = .{ .limited = 65536 },
    });
    errdefer guest.deinit();
    try checkExport("start", &.{});
    animated = guest.exportFuncSig("frame") != null;
    if (animated) try checkExport("frame", &.{ .f32, .f32, .f32, .f32, .i32 });
}

export fn compact_open(wasm: ?[*]const u8, len: usize, imports: ?[*]const Entry, count: u32, invoke: ?HostCall) bool {
    if (state != .closed or wasm == null or len == 0 or len > 16 * 1024 * 1024 or
        count > bindings.len or (count > 0 and imports == null) or invoke == null) return false;
    state = .busy;
    init(wasm.?[0..len], if (imports) |table| table[0..count] else &.{}, invoke.?) catch |err| {
        state = .closed;
        std.log.err("Spark compact interpreter: {s}", .{@errorName(err)});
        return false;
    };
    state = .ready;
    return true;
}

fn call(name: []const u8, args: []const u64) !void {
    guest.setFuel(fuel);
    if (args.len == 0) {
        try checkExport(name, &.{});
        return guest.invoke(name, &.{}, &.{});
    }
    if (!std.mem.eql(u8, name, "frame") or args.len != 5) return error.BadExportSignature;
    if (!animated) return;
    var values: [5]zw.Value = undefined;
    for (0..4) |i| values[i] = .{ .f32 = @truncate(args[i]) };
    values[4] = .{ .i32 = @bitCast(@as(u32, @truncate(args[4]))) };
    try guest.invoke(name, &values, &.{});
}

export fn compact_call(name: ?[*:0]const u8, args: ?[*]const u64, count: u32) bool {
    if (state != .ready or name == null or (count != 0 and (count != 5 or args == null))) return false;
    state = .busy;
    defer state = .ready;
    const export_name = std.mem.span(name.?);
    call(export_name, if (args) |argv| argv[0..count] else &.{}) catch |err| {
        std.log.err("Spark compact interpreter: {s}: {s}", .{ export_name, @errorName(err) });
        return false;
    };
    return true;
}

export fn compact_close() void {
    if (state != .ready) return;
    state = .busy;
    guest.deinit();
    linker.deinit();
    module.deinit();
    engine.deinit();
    allocator.free(source);
    state = .closed;
}

test "compact host shares packed words with AOT and reborrows memory after growth" {
    // (import "hop" "input" (func (param i32) (result i32))) (memory 1 2)
    // start checks input(-1)==42, grows memory, then drops input(8).
    const program = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x09\x02\x60\x01\x7f\x01\x7f\x60\x00\x00" ++
        "\x02\x0d\x01\x03hop\x05input\x00\x00" ++
        "\x03\x02\x01\x01\x05\x04\x01\x01\x01\x02" ++
        "\x07\x09\x01\x05start\x00\x01" ++
        "\x0a\x19\x01\x17\x00\x41\x7f\x10\x00\x41\x2a\x47\x04\x40\x00\x0b" ++
        "\x41\x01\x40\x00\x1a\x41\x08\x10\x00\x1a\x0b";
    const Sample = struct {
        var calls: u32 = 0;
        var ok = true;
        fn callback(ctx: ?*anyopaque, index: u32, data: [*]u8, len: usize, args: [*]const u64) callconv(.c) u64 {
            if (ctx != null or index != 1 or compact_call("start", null, 0)) ok = false;
            if (calls == 0) {
                if (len != 65536 or args[0] != 0xffffffff) ok = false;
                data[0] = 9;
            } else if (len != 131072 or args[0] != 8 or data[0] != 9) ok = false;
            calls += 1;
            return 42;
        }
    };
    const table = [_]Entry{
        .{ .module = "env", .name = "abort", .signature = "viiii" },
        .{ .module = "hop", .name = "input", .signature = "ii" },
    };
    try std.testing.expectError(error.UnknownImport, init(program, &.{}, Sample.callback));
    try std.testing.expectError(error.SignatureMismatch, init(program, &.{.{ .module = "hop", .name = "input", .signature = "if" }}, Sample.callback));
    try std.testing.expect(compact_open(program.ptr, program.len, &table, table.len, Sample.callback));
    defer compact_close();
    try std.testing.expect(!compact_open(program.ptr, program.len, &table, table.len, Sample.callback));
    try std.testing.expect(compact_call("start", null, 0));
    try std.testing.expect(Sample.ok and Sample.calls == 2);
    try std.testing.expect(!compact_call("frame", null, 5));
    try std.testing.expect(compact_call("frame", &.{ 0, 0, 0, 0, 0 }, 5));
    compact_close();
    try std.testing.expect(!compact_call("start", null, 0));
}

test "frame forwards float bits and signed button state unchanged" {
    // (import "hop" "sample" (func (param f32 i32)))
    // (func (export "frame") (param f32 f32 f32 f32 i32)
    //   local.get 1 local.get 4 call 0)
    const program = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x11\x03\x60\x02\x7d\x7f\x00\x60\x00\x00\x60\x05\x7d\x7d\x7d\x7d\x7f\x00" ++
        "\x02\x0e\x01\x03hop\x06sample\x00\x00" ++
        "\x03\x03\x02\x01\x02\x05\x03\x01\x00\x01" ++
        "\x07\x11\x02\x05start\x00\x01\x05frame\x00\x02" ++
        "\x0a\x0d\x02\x02\x00\x0b\x08\x00\x20\x01\x20\x04\x10\x00\x0b";
    const Sample = struct {
        var received = false;
        fn callback(_: ?*anyopaque, _: u32, _: [*]u8, _: usize, args: [*]const u64) callconv(.c) u64 {
            received = args[0] == 0xbf800000 and args[1] == 0xffffffff;
            return 0;
        }
    };
    const table = [_]Entry{.{ .module = "hop", .name = "sample", .signature = "vfi" }};
    try std.testing.expect(compact_open(program.ptr, program.len, &table, table.len, Sample.callback));
    defer compact_close();
    try std.testing.expect(compact_call("frame", &.{ 0, 0xbf800000, 0, 0, 0xffffffff }, 5));
    try std.testing.expect(Sample.received);
}
