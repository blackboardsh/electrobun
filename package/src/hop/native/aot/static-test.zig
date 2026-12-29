//! Link the real component ABI into a relocatable iOS object and exercise
//! the same archive format with the component-vm fixture on macOS.
const std = @import("std");
const Vm = @import("component_vm.zig").Vm;
const t = std.testing;

export fn sparkStaticProbe() bool {
    const a = std.heap.c_allocator;
    const os = @import("builtin").os.tag;
    if (os == .ios or os == .maccatalyst) {
        if (Vm.initAot(a, "/guest.dylib")) |_| return false else |err| {
            if (err != error.DynamicLibraryUnsupported) return false;
        }
    }
    var vm = Vm.initStatic(a) catch return false;
    defer vm.deinit();
    _ = vm.call("__collect", &.{}) catch return false;
    return !Vm.canTryJit() and !vm.failed();
}

test "linked component isolates guest memory, pins, and traps" {
    try t.expect(sparkStaticProbe());
    const a = t.allocator;
    var first = try Vm.initStatic(a);
    defer first.deinit();
    var second = try Vm.initStatic(a);
    defer second.deinit();

    const value = "Spark 🍎";
    const ref = try first.lower(value);
    defer first.unpin(ref);
    _ = try first.call("store", &.{ref});
    try t.expectEqual(1, first.memoryStats().pinned_objects);
    try t.expectEqual(0, second.memoryStats().pinned_objects);
    try t.expectEqual(0, (try second.stringUtf16Le(try second.call("fetch", &.{}))).len);
    try t.expectError(error.GuestAborted, second.call("trap", &.{0}));
    try t.expectEqual(14, second.lastAbort().?.line);
    try t.expectError(error.GuestFailed, second.call("fetch", &.{}));
    const result = try first.lift(a, try first.call("fetch", &.{}));
    defer a.free(result);
    try t.expectEqualStrings(value, result);
}
