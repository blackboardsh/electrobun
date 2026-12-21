//! A single-window Spark component VM. This is the host half of the
//! AssemblyScript --exportRuntime ABI. No WASI, JS engine or host services.
//! Serialize all calls per instance. Release each lower/pin with a matching unpin.
const std = @import("std");
const builtin = @import("builtin");
const zw = @import("zwasm");
const Allocator = std.mem.Allocator;

pub const Vm = struct {
    // Linker and host imports keep pointers to their owner. Keep their address
    // stable even when the returned Vm moves into a window or a collection.
    state: *State,

    // zwasm 2.12 caches the first calling thread's native stack limit on
    // Runtime (#695). A render thread and an input thread can take turns
    // owning a window. Keep the same recursion guard, but cache it per thread.
    threadlocal var interpreter_stack_limit: ?usize = null;

    const State = struct {
        engine: zw.Engine,
        linker: zw.Linker,
        guest: zw.Instance,
        pins: std.AutoHashMapUnmanaged(u32, u32) = .empty,
        aborted: ?Abort = null,
        failed: bool = false,
        jit_call: ?*const fn (*State, []const u8, []const u64) anyerror!u32 = null,
    };

    pub const Abort = struct {
        message: u32,
        file: u32,
        line: u32,
        column: u32,
    };

    // zwasm 2.12's Zig linker always selects the interpreter. Its native
    // embedder bridge can bind env.abort to the JIT with the same budgets.
    const c = zw.api.wasm;
    const api = zw.api.instance;
    // instantiateInternal receives the C import vector and a native resolver.
    // Only the interpreter uses the resolver, and goes through Linker below.
    const BindResult = @typeInfo(@typeInfo(@TypeOf(@as(api.BindingsBuilder, undefined).build)).pointer.child).@"fn".return_type.?;
    fn noInterp(_: *anyopaque, _: Allocator, _: []const u8, _: *api.Store) BindResult {
        return error.JitRequired;
    }

    fn jitAbort(ctx: ?*anyopaque, argv: ?*const c.ValVec, _: ?*c.ValVec) callconv(.c) ?*c.Trap {
        const s: *State = @ptrCast(@alignCast(ctx.?));
        const args = argv.?.data.?;
        s.aborted = .{ .message = @bitCast(args[0].of.i32), .file = @bitCast(args[1].of.i32), .line = @bitCast(args[2].of.i32), .column = @bitCast(args[3].of.i32) };
        var msg = "AssemblyScript abort".*;
        return c.wasm_trap_new(s.engine.c_store, &.{ .size = msg.len, .data = &msg });
    }

    fn instantiateJit(s: *State, module: *zw.Module, has_abort: bool) !zw.Instance {
        if (!has_abort) return module.instantiate(.{ .engine = .jit });
        // The API copies these value types and owns the callback until store teardown.
        var int: c.ValType = .{ .kind = @backingInt(c.ValKind.i32) };
        var params: [4]?*c.ValType = @splat(&int);
        const ft: c.FuncType = .{ .params = .{ .size = params.len, .data = &params }, .results = .{ .size = 0, .data = null } };
        const hf = c.wasm_func_new_with_env(module.c_store, &ft, jitAbort, s, null) orelse return error.OutOfMemory;
        defer c.wasm_func_delete(hf);
        const ext = c.wasm_func_as_extern(hf) orelse return error.OutOfMemory;
        const builder: api.BindingsBuilder = .{ .ctx = s, .build = noInterp, .imports = &.{ext} };
        const limits: api.InstantiateLimits = .{
            .fuel = zw.Module.default_fuel,
            .max_memory_pages = zw.Module.default_max_memory_pages,
            .max_table_elements = zw.Module.default_max_table_elements,
        };
        const handle = api.instantiateInternal(module.c_store, module.c_handle, builder, null, limits, .jit) orelse return error.InstantiateFailed;
        return .{ .handle = handle, .c_store = module.c_store };
    }

    fn callJit(s: *State, name: []const u8, args: []const u64) !u32 {
        const j: *zw.engine.runner.JitInstance = @ptrCast(@alignCast(s.guest.handle.jit orelse return error.JitUnavailable));
        // The facade reparses the entire export section 3x per invocation.
        const idx = for (s.guest.handle.exports_storage) |e| {
            if (e.kind == .func and std.mem.eql(u8, e.name, name)) break e.idx;
        } else return error.ExportNotFound;
        if (idx < j.compiled.num_imports) return error.UnsupportedSignature;
        const sig = j.funcSigByIdx(idx) orelse return error.ExportNotFound;
        if (sig.params.len != args.len) return error.ArgArityMismatch;
        if (sig.results.len > 1 or (sig.results.len == 1 and sig.results[0] != .i32)) return error.UnsupportedSignature;
        for (sig.params) |p| if (p != .i32) return error.UnsupportedSignature;
        s.guest.setFuel(zw.Module.default_fuel);
        if (args.len > 16) return error.UnsupportedSignature;
        errdefer s.failed = true;
        return invokeJit(j, idx, args, sig.results.len != 0) catch |err| {
            if (s.aborted != null) return error.GuestAborted;
            return err;
        };
    }

    // zwasm's generic host wrapper omits some signatures (including void
    // events and ten-integer geometry). Generate a typed entry per arity.
    // callEntrySafe preserves registers owned by the JIT and checks its trap.
    fn invokeJit(j: *zw.engine.runner.JitInstance, idx: u32, args: []const u64, has_result: bool) !u32 {
        const shared = zw.engine.codegen.shared;
        inline for (0..17) |n| {
            if (args.len == n) {
                const types: [n]type = @splat(u32);
                const params = [_]type{*const shared.jit_abi.JitRuntime} ++ types;
                var values: @Tuple(&types) = undefined;
                inline for (0..n) |i| values[i] = @truncate(args[i]);
                inline for (.{ u32, void }) |R| {
                    if (has_result == (R == u32)) {
                        const Fn = *const @Fn(&params, &@splat(.{}), R, .{ .@"callconv" = .c });
                        const f = j.compiled.module.entry(idx, Fn);
                        const result = try shared.entry.callEntrySafe(&j.owned.rt, R, f, values);
                        return if (R == void) 0 else result;
                    }
                }
            }
        }
        return error.UnsupportedSignature;
    }

    pub fn init(allocator: Allocator, wasm: []const u8) !Vm {
        return initBackend(allocator, wasm, false);
    }

    // zwasm 2.12 has no executable-memory backend for Windows ARM64.
    // On Linux its per-thread stack probe requires glibc for workers.
    const jit_target_supported = switch (builtin.os.tag) {
        .macos, .linux => (builtin.os.tag == .macos or builtin.abi.isGnu()) and
            (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64),
        .windows => builtin.cpu.arch == .x86_64,
        else => false,
    };

    /// Hardware and stack eligibility only. Executable memory can still be
    /// denied by OS policy when the application explicitly requests initJit.
    pub fn canTryJit() bool {
        if (!jit_target_supported) return false;
        if (builtin.cpu.arch == .x86_64) {
            // Check the running CPU, not a cross-compiled binary's baseline.
            // zwasm emits these instructions directly. LZCNT and TZCNT can
            // silently compute different results on older processors.
            const host = std.zig.system.resolveTargetQuery(.failing, .{
                .cpu_model = .native,
                .os_tag = builtin.os.tag,
                .abi = builtin.abi,
            }) catch return false;
            if (!host.cpu.hasAll(.x86, &.{ .ssse3, .sse4_1, .sse4_2, .popcnt, .bmi, .lzcnt })) return false;
        }
        if (builtin.os.tag == .windows) {
            // Windows reserves 1 MiB for stack unwinding in the JIT guard.
            const stack = zw.platform.stack_limit;
            const low = stack.computeStackLimit(stack.STACK_GUARD_HEADROOM);
            if (low == stack.disabled or @frameAddress() <= low) return false;
        }
        return true;
    }

    /// Optional desktop JIT for trusted local components with i32 exports.
    /// The application decides whether to retry with init when JIT is unavailable.
    pub fn initJit(allocator: Allocator, wasm: []const u8) !Vm {
        if (!jit_target_supported or !canTryJit()) return error.JitUnavailable;
        return initBackend(allocator, wasm, true);
    }

    fn initBackend(allocator: Allocator, wasm: []const u8, comptime jit: bool) !Vm {
        const s = try allocator.create(State);
        errdefer allocator.destroy(s);
        s.* = .{
            .engine = try zw.Engine.init(allocator, .{}),
            .linker = undefined,
            .guest = undefined,
        };
        errdefer s.engine.deinit();
        var module = try s.engine.compile(wasm);
        defer module.deinit();
        s.linker = zw.Linker.init(&s.engine);
        errdefer s.linker.deinit();
        var imports = try module.imports(allocator);
        defer imports.deinit();
        const has_abort = imports.items.len != 0;
        if (has_abort) {
            const it = imports.items[0];
            if (imports.items.len != 1 or it.kind != .func or
                !std.mem.eql(u8, it.module, "env") or !std.mem.eql(u8, it.name, "abort"))
                return error.UnexpectedImport;
        }
        if (jit) {
            s.jit_call = callJit;
        } else if (has_abort) {
            try s.linker.defineFuncCtx("env", "abort", s, @TypeOf(abortGuest), abortGuest);
        }
        s.guest = (if (jit)
            instantiateJit(s, &module, has_abort)
        else
            s.linker.instantiate(&module, .{ .engine = .interp })) catch |err| {
            if (s.aborted != null) return error.GuestAborted;
            return err;
        };
        errdefer s.guest.deinit();
        if (jit and s.guest.handle.jit == null) return error.JitUnavailable;
        if (s.guest.memory() == null) return error.NoGuestMemory;
        return .{ .state = s };
    }

    pub fn deinit(self: *Vm) void {
        const s = self.state;
        const allocator = s.engine.alloc;
        s.pins.deinit(allocator);
        s.guest.deinit();
        s.linker.deinit();
        s.engine.deinit();
        allocator.destroy(s);
        self.* = undefined;
    }

    fn abortGuest(caller: *zw.Caller, message: u32, file: u32, line: u32, column: u32) error{GuestAborted}!void {
        caller.data(State).aborted = .{ .message = message, .file = file, .line = line, .column = column };
        return error.GuestAborted;
    }

    /// The strings can still be lifted after a trap. No further guest code is
    /// run on that instance: its AssemblyScript shadow stack may be incomplete.
    pub fn lastAbort(self: *const Vm) ?Abort {
        return self.state.aborted;
    }

    /// A trapped component cannot service more requests, including a close
    /// prompt. The host can still inspect lastAbort and tear down the window.
    pub fn failed(self: *const Vm) bool {
        return self.state.failed;
    }

    /// Scalar arguments use the Wasm bit representation. A void result maps to
    /// zero. Reject incompatible signatures before invoking any guest code.
    pub fn call(self: *Vm, name: []const u8, args: []const u64) !u32 {
        const s = self.state;
        if (s.failed) return error.GuestFailed;
        if (s.jit_call) |run| return run(s, name, args);
        const sig = s.guest.exportFuncSig(name) orelse return error.ExportNotFound;
        if (sig.params.len != args.len) return error.ArgArityMismatch;
        var argv: [16]zw.Value = undefined;
        if (args.len > argv.len or sig.results.len > 1 or
            (sig.results.len == 1 and sig.results[0] != .i32)) return error.UnsupportedSignature;
        for (sig.params, args, 0..) |kind, arg, i| {
            argv[i] = switch (kind) {
                .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(arg))) },
                .i64 => .{ .i64 = @bitCast(arg) },
                .f32 => .{ .f32 = @truncate(arg) },
                .f64 => .{ .f64 = arg },
                else => return error.UnsupportedSignature,
            };
        }
        if (s.guest.handle.runtime) |rt| {
            const stack = zw.platform.stack_limit;
            if (interpreter_stack_limit == null) {
                interpreter_stack_limit = stack.computeStackLimit(stack.INTERP_STACK_HEADROOM);
            }
            rt.native_stack_limit = interpreter_stack_limit;
        }
        var result: [1]zw.Value = undefined;
        s.guest.setFuel(zw.Module.default_fuel);
        s.guest.invoke(name, argv[0..args.len], result[0..sig.results.len]) catch |err| {
            s.failed = true;
            if (s.aborted != null) return error.GuestAborted;
            return err;
        };
        if (sig.results.len == 0) return 0;
        return @bitCast(result[0].i32);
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
