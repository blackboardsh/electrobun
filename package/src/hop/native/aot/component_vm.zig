//! Native Spark component VM. Use the signed, compiled library in the
//! app bundle only. Never load a library supplied by a project or a remix.
//! One instance per window. Serialize all calls per instance.
const std = @import("std");
const zw = @import("guest.zig");
const Allocator = std.mem.Allocator;

pub const Vm = struct {
    const State = struct {
        engine: zw.Engine,
        module: zw.Module,
        guest: zw.Instance,
        pins: std.AutoHashMapUnmanaged(u32, u32) = .empty,
        aborted: ?Abort = null,
        failed: bool = false,
    };
    state: *State,
    pub const Abort = struct { message: u32, file: u32, line: u32, column: u32 };

    pub fn initJit(_: Allocator, _: []const u8) !Vm {
        return error.JitUnsupported;
    }
    pub fn canTryJit() bool {
        return false;
    }
    pub fn init(a: Allocator, path: []const u8) !Vm {
        return initAot(a, path);
    }
    pub fn initAot(a: Allocator, path: []const u8) !Vm {
        return create(a, false, path);
    }
    /// The component is compiled into the application. Each VM still owns
    /// independent guest state and linear memory.
    pub fn initStatic(a: Allocator) !Vm {
        return create(a, true, "");
    }
    fn create(a: Allocator, comptime linked: bool, path: []const u8) !Vm {
        const s = try a.create(State);
        errdefer a.destroy(s);
        s.* = .{ .engine = try zw.Engine.init(a, .{}), .module = undefined, .guest = undefined };
        s.module = if (linked) try s.engine.linked() else try s.engine.compile(path);
        errdefer s.module.deinit();
        var linker = zw.Linker.init(&s.engine);
        linker.user = s;
        try linker.defineFunc("env", "abort", @TypeOf(abortGuest), abortGuest);
        s.guest = try linker.instantiate(&s.module, .{});
        return .{ .state = s };
    }
    pub fn deinit(self: *Vm) void {
        const s = self.state;
        const a = s.engine.alloc;
        s.pins.deinit(a);
        s.guest.deinit();
        s.module.deinit();
        a.destroy(s);
        self.* = undefined;
    }
    fn abortGuest(caller: *zw.Caller, message: u32, file: u32, line: u32, column: u32) void {
        caller.data(State).aborted = .{ .message = message, .file = file, .line = line, .column = column };
    }
    pub fn lastAbort(self: *const Vm) ?Abort {
        return self.state.aborted;
    }
    pub fn failed(self: *const Vm) bool {
        return self.state.failed;
    }
    pub fn call(self: *Vm, name: []const u8, args: []const u64) !u32 {
        const s = self.state;
        if (s.failed) return error.GuestFailed;
        return s.guest.call(name, args) catch |err| {
            if (s.guest.failed) s.failed = true;
            return err;
        };
    }
    pub const MemoryStats = struct { linear_bytes: usize, pinned_objects: usize };

    /// Sample under the same lock as other VM calls. Linear memory is
    /// addressable capacity, not resident RAM. Count distinct host pins,
    /// even when several clients hold references to one guest object.
    pub fn memoryStats(self: *const Vm) MemoryStats {
        const s = self.state;
        return .{
            .linear_bytes = if (s.guest.memory()) |m| m.slice().len else 0,
            .pinned_objects = s.pins.count(),
        };
    }

    /// Borrowed only until the next guest call, including pin/unpin/lower.
    pub fn bytes(self: *Vm, offset: u32, length: usize) ![]u8 {
        const mem = (self.state.guest.memory() orelse return error.NoGuestMemory).slice();
        if (offset > mem.len or length > mem.len - offset) return error.GuestOutOfBounds;
        return mem[offset..][0..length];
    }

    /// AssemblyScript rejects a second __pin of the same object, even when
    /// independent native effects legitimately retain it at the same time.
    pub fn pin(self: *Vm, ptr: u32) !u32 {
        if (ptr == 0) return 0;
        const s = self.state;
        if (s.failed) return error.GuestFailed;
        const r = try s.pins.getOrPut(s.engine.alloc, ptr);
        if (r.found_existing) {
            r.value_ptr.* = try std.math.add(u32, r.value_ptr.*, 1);
        } else {
            errdefer _ = s.pins.remove(ptr);
            if (try self.call("__pin", &.{ptr}) != ptr) return error.BadGuestPin;
            r.value_ptr.* = 1;
        }
        return ptr;
    }

    pub fn unpin(self: *Vm, ptr: u32) void {
        if (ptr == 0) return;
        const s = self.state;
        const count = s.pins.getPtr(ptr) orelse return;
        count.* -= 1;
        if (count.* != 0) return;
        _ = s.pins.remove(ptr);
        _ = self.call("__unpin", &.{ptr}) catch {
            s.failed = true;
        };
    }

    /// Allocate a pinned AssemblyScript string (runtime id 2, UTF-16LE).
    /// Input is host memory and must not alias the guest.
    pub fn lower(self: *Vm, text: []const u8) !u32 {
        const units = try utf16Units(text);
        if (units > std.math.maxInt(u32) / 2) return error.StringTooLong;
        const length = units * 2;
        const ptr = try self.call("__new", &.{ length, 2 });
        if (ptr == 0 or ptr % 2 != 0) return error.BadGuestString;
        const dst: []align(2) u8 = @alignCast(try self.bytes(ptr, length));
        _ = try std.unicode.utf8ToUtf16Le(std.mem.bytesAsSlice(u16, dst), text);
        return self.pin(ptr);
    }

    /// Borrow a checked AssemblyScript string as UTF-16LE code units. The
    /// view expires on the next guest call, including pin/unpin/lower.
    pub fn stringUtf16Le(self: *Vm, ptr: u32) ![]const u16 {
        if (ptr == 0) return &.{};
        // No guest calls between reading the header and borrowing the body.
        const mem = (self.state.guest.memory() orelse return error.NoGuestMemory).slice();
        return readString(mem, ptr);
    }

    fn readString(mem: []const u8, ptr: u32) ![]const u16 {
        if (ptr < 8 or ptr % 2 != 0) return error.BadGuestString;
        if (ptr > mem.len) return error.GuestOutOfBounds;
        const header = mem[ptr - 8 .. ptr];
        if (std.mem.readInt(u32, header[0..4], .little) != 2) return error.BadGuestString;
        const length = std.mem.readInt(u32, header[4..8], .little);
        if (length % 2 != 0) return error.BadGuestString;
        if (length > mem.len - ptr) return error.GuestOutOfBounds;
        const src: []align(2) const u8 = @alignCast(mem[ptr..][0..length]);
        return std.mem.bytesAsSlice(u16, src);
    }

    /// Return owned UTF-8.
    pub fn lift(self: *Vm, allocator: Allocator, ptr: u32) ![]u8 {
        return std.unicode.utf16LeToUtf8Alloc(allocator, try self.stringUtf16Le(ptr));
    }
};

// After validating, count one unit for each leading byte and a second
// for four-byte code points. This avoids decoding to scalar values both
// when sizing the buffer and again when writing it.
fn utf16Units(text: []const u8) !usize {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    var units: usize = 0;
    for (text) |b| {
        units += @intFromBool(b & 0xc0 != 0x80);
        units += @intFromBool(b >= 0xf0);
    }
    return units;
}

test "AOT UTF-16 sizing validates UTF-8 and counts surrogate pairs" {
    for ([_][]const u8{ "", "a", "alphabetical", "x\x00y", "é", "こんにちは", "a😀é中𐐷" }) |text| {
        try std.testing.expectEqual(try std.unicode.calcUtf16LeLen(text), try utf16Units(text));
    }
    for ([_][]const u8{ "\x80", "\xc0\x80", "x\xf0\x9f", "\xed\xa0\x80", "\xf4\x90\x80\x80" }) |text| {
        try std.testing.expectError(error.InvalidUtf8, utf16Units(text));
    }
}

test "AOT borrowed strings validate runtime header and body against one memory view" {
    const t = std.testing;
    var bytes: [12]u8 align(2) = .{ 2, 0, 0, 0, 4, 0, 0, 0, 'a', 0, 'b', 0 };
    try t.expectEqualSlices(u16, &.{ 'a', 'b' }, try Vm.readString(&bytes, 8));
    try t.expectError(error.GuestOutOfBounds, Vm.readString(bytes[0..10], 8));
    try t.expectError(error.GuestOutOfBounds, Vm.readString(&bytes, 14));
    try t.expectError(error.BadGuestString, Vm.readString(&bytes, 6));
    try t.expectError(error.BadGuestString, Vm.readString(&bytes, 9));
    bytes[4] = 3;
    try t.expectError(error.BadGuestString, Vm.readString(&bytes, 8));
    bytes[4] = 0;
    try t.expectEqual(0, (try Vm.readString(bytes[0..8], 8)).len);
    bytes[0] = 1;
    try t.expectError(error.BadGuestString, Vm.readString(&bytes, 8));
}
