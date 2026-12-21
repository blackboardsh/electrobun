//! Zig test root with the same zwasm module and libc as component_vm.zig.
//! The small AssemblyScript guest is checked in so these tests run offline.
//! To regenerate it, run the following from fixture/component-vm with asc 0.28.21.
//!     asc fixture.ts --exportRuntime -Oz -o fixture.wasm
const std = @import("std");
const Vm = @import("component_vm.zig").Vm;
const t = std.testing;
const a = t.allocator;
const guest = @embedFile("fixture/component-vm/fixture.wasm");

test "binding is limited to env.abort" {
    const other = try a.dupe(u8, guest);
    defer a.free(other);
    const at = std.mem.find(u8, other, "\x03env\x05abort") orelse return error.FixtureMissingImport;
    other[at + 1] = 'x';
    try t.expectError(error.UnexpectedImport, Vm.init(a, other));
    if (Vm.canTryJit()) try t.expectError(error.UnexpectedImport, Vm.initJit(a, other));
}

test "component ABI on the interpreter" {
    var vm = try Vm.init(a, guest);
    defer vm.deinit();
    try checkGuest(&vm);
}

test "component ABI on the native JIT" {
    if (!Vm.canTryJit()) {
        try t.expectError(error.JitUnavailable, Vm.initJit(a, guest));
        return error.SkipZigTest;
    }
    var vm = try Vm.initJit(a, guest);
    defer vm.deinit();
    try checkGuest(&vm);
}

fn checkGuest(vm: *Vm) !void {
    try t.expectError(error.ExportNotFound, vm.call("unknown", &.{}));
    try t.expectError(error.ArgArityMismatch, vm.call("store", &.{}));
    try t.expectError(error.GuestOutOfBounds, vm.bytes(1, std.math.maxInt(usize)));
    try t.expectError(error.GuestOutOfBounds, vm.bytes(std.math.maxInt(u32), 2));
    try t.expectError(error.BadGuestString, vm.lift(a, 2));
    try t.expectError(error.InvalidUtf8, vm.lower("\xe2\x80"));
    try t.expect(!vm.failed());
    try t.expectEqual(0, try vm.pin(0));
    vm.unpin(0);

    // Duplicate references and collection while the underlying memory grows.
    const text = "A\x00🐰é";
    const ref = try vm.lower(text);
    defer vm.unpin(ref);
    const alias = try vm.pin(ref);
    try t.expectEqual(ref, alias);
    vm.unpin(alias);
    const long = try a.alloc(u8, 256 * 1024);
    defer a.free(long);
    @memset(long, 'Z');
    const grown = try vm.lower(long);
    try t.expectEqual(0, try vm.call("store", &.{grown}));
    vm.unpin(grown);
    _ = try vm.call("__collect", &.{});
    const value = try vm.lift(a, ref);
    defer a.free(value);
    try t.expectEqualStrings(text, value);
    const fetched = try vm.lift(a, try vm.call("fetch", &.{}));
    defer a.free(fetched);
    try t.expectEqualStrings(long, fetched);

    // Geometry spills past the argument registers on AAPCS64, SysV and Win64.
    _ = try vm.call("geometry", &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 0xffffffff });
    const coords = try vm.lift(a, try vm.call("fetch", &.{}));
    defer a.free(coords);
    try t.expectEqualStrings("0.1.2.3.4.5.6.7.8.-1", coords);

    try t.expectError(error.GuestAborted, vm.call("trap", &.{ref}));
    try t.expect(vm.failed());
    const failure = vm.lastAbort() orelse return error.MissingAbort;
    try t.expectEqual(ref, failure.message);
    try t.expectEqual(14, failure.line);
    try t.expectEqual(15, failure.column);
    const file = try vm.lift(a, failure.file);
    defer a.free(file);
    try t.expectEqualStrings("☑", file);
    try t.expectError(error.GuestFailed, vm.call("fetch", &.{}));
}

test "serialized VM handoff preserves each thread's native stack guard" {
    const Handoff = struct {
        vm: *Vm,
        result: anyerror!void = error.MissingWorkerResult,

        fn exercise(self: *@This()) !void {
            const stack = @import("zwasm").platform.stack_limit;
            const expected = stack.computeStackLimit(stack.INTERP_STACK_HEADROOM);
            _ = try self.vm.call("__collect", &.{});
            try t.expectEqual(expected, self.vm.state.guest.handle.runtime.?.native_stack_limit.?);
        }

        fn worker(self: *@This()) void {
            self.result = self.exercise();
        }
    };
    var vm = try Vm.init(a, guest);
    defer vm.deinit();
    var transfer = Handoff{ .vm = &vm };
    try transfer.exercise();
    const thread = try std.Thread.spawn(.{}, Handoff.worker, .{&transfer});
    thread.join();
    try transfer.result;
    try transfer.exercise();
}
