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
        const s = try a.create(State);
        errdefer a.destroy(s);
        s.* = .{ .engine = try zw.Engine.init(a, .{}), .module = undefined, .guest = undefined };
        s.module = try s.engine.compile(path);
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
        // calcUtf16LeLen assumes a complete code point after each lead byte.
        // A host string can end in a truncated UTF-8 sequence.
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        const units = try std.unicode.calcUtf16LeLen(text);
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
        if (ptr < 8 or ptr % 2 != 0) return error.BadGuestString;
        const header = try self.bytes(ptr - 8, 8);
        if (std.mem.readInt(u32, header[0..4], .little) != 2) return error.BadGuestString;
        const length = std.mem.readInt(u32, header[4..8], .little);
        if (length % 2 != 0) return error.BadGuestString;
        const src: []align(2) const u8 = @alignCast(try self.bytes(ptr, length));
        return std.mem.bytesAsSlice(u16, src);
    }

    /// Return owned UTF-8.
    pub fn lift(self: *Vm, allocator: Allocator, ptr: u32) ![]u8 {
        return std.unicode.utf16LeToUtf8Alloc(allocator, try self.stringUtf16Le(ptr));
    }
};
