//! Bind a trusted, statically linked Spark guest or a library from an installed
//! desktop bundle. Calls to a given instance must be serialized.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const windows = @import("builtin").os.tag == .windows;
const ios = @import("builtin").os.tag == .ios or @import("builtin").os.tag == .maccatalyst;

// Match desktop's lookup interface, resolving all five symbols at link time.
const StaticLibrary = struct {
    fn lookup(_: StaticLibrary, comptime T: type, comptime name: [:0]const u8) ?T {
        return @extern(T, .{ .name = name });
    }
};

// Zig's std.DynLib has no Windows loader. Limit dependent DLL search to
// the private library directory and System32, never the current directory.
const Library = if (ios) void else if (!windows) std.DynLib else struct {
    const win = std.os.windows;
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?win.FARPROC;
    extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) win.BOOL;
    handle: win.HMODULE,
    fn open(a: Allocator, path: []const u8) !@This() {
        const name = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
        defer a.free(name);
        return .{ .handle = LoadLibraryExW(name.ptr, null, 0x100 | 0x800) orelse return error.SparkLibraryLoadFailed };
    }
    fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.handle, name.ptr) orelse return null));
    }
    fn close(self: *@This()) void {
        _ = FreeLibrary(self.handle);
    }
};

const Entry = extern struct { module: [*:0]const u8, name: [*:0]const u8, signature: [*:0]const u8 };
const Entries = *const fn (c_int, *u32) callconv(.c) [*]const Entry;
const Invoke = *const fn (*Context, u32, ?[*]u8, usize, [*]const u64) callconv(.c) u64;
const Open = *const fn (*Context, Invoke) callconv(.c) ?*anyopaque;
const Close = *const fn (*anyopaque) callconv(.c) void;
const MemoryFn = *const fn (*anyopaque, *usize) callconv(.c) ?[*]u8;
const Call = *const fn (*anyopaque, u32, [*]const u64, usize, *u64) callconv(.c) c_int;
const Callback = *const fn (*Caller, [*]const u64) u64;
const Context = struct {
    bindings: []Callback,
    user: ?*anyopaque,
    fn invoke(ctx: *Context, index: u32, bytes: ?[*]u8, len: usize, words: [*]const u64) callconv(.c) u64 {
        var caller = Caller{ .bytes = if (bytes) |ptr| ptr[0..len] else null, .user = ctx.user };
        return ctx.bindings[index](&caller, words);
    }
};
const Memory = struct {
    bytes: []u8,
    pub fn slice(m: Memory) []u8 {
        return m.bytes;
    }
};
pub const Caller = struct {
    bytes: ?[]u8,
    user: ?*anyopaque,
    pub fn memory(c: Caller) ?Memory {
        return .{ .bytes = c.bytes orelse return null };
    }
    pub fn data(c: Caller, comptime T: type) *T {
        return @ptrCast(@alignCast(c.user.?));
    }
};

const Binding = struct { module: []const u8, name: []const u8, signature: []const u8 };
const List = struct {
    items: []Binding,
    // Lifetime belongs to Module, including names retained by native handlers.
    pub fn deinit(_: List) void {}
};

fn getEntries(a: Allocator, entries: Entries, incoming: bool) !List {
    var count: u32 = 0;
    const list = entries(@intFromBool(incoming), &count);
    const items = try a.alloc(Binding, count);
    for (list[0..count], items) |e, *item| item.* = .{
        .module = std.mem.span(e.module),
        .name = std.mem.span(e.name),
        .signature = std.mem.span(e.signature),
    };
    return .{ .items = items };
}

pub const Engine = struct {
    alloc: Allocator,
    pub fn init(a: Allocator, _: struct {}) !Engine {
        return .{ .alloc = a };
    }
    pub fn compile(e: *const Engine, path: []const u8) !Module {
        if (ios) return error.DynamicLibraryUnsupported;
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidLibraryPath;
        var lib = if (windows) try Library.open(e.alloc, path) else try Library.open(path);
        errdefer lib.close();
        var module = try e.bind(&lib);
        module.lib = lib;
        return module;
    }
    pub fn linked(e: *const Engine) !Module {
        return e.bind(StaticLibrary{});
    }
    fn bind(e: *const Engine, lib: anytype) !Module {
        const entries = lib.lookup(Entries, "spark_aot_v1_entries") orelse return error.InvalidSparkLibrary;
        const open = lib.lookup(Open, "spark_aot_v1_open") orelse return error.InvalidSparkLibrary;
        const close = lib.lookup(Close, "spark_aot_v1_close") orelse return error.InvalidSparkLibrary;
        const call = lib.lookup(Call, "spark_aot_v1_call") orelse return error.InvalidSparkLibrary;
        const read = lib.lookup(MemoryFn, "spark_aot_v1_memory") orelse return error.InvalidSparkLibrary;
        const incoming = try getEntries(e.alloc, entries, true);
        errdefer e.alloc.free(incoming.items);
        return .{ .alloc = e.alloc, .open = open, .close = close, .call = call, .read = read, .incoming = incoming, .outgoing = try getEntries(e.alloc, entries, false) };
    }
};
pub const Module = struct {
    alloc: Allocator,
    lib: ?Library = null,
    open: Open,
    close: Close,
    call: Call,
    read: MemoryFn,
    incoming: List,
    outgoing: List,
    pub fn imports(m: *const Module, _: Allocator) !List {
        return m.incoming;
    }
    pub fn exports(m: *const Module, _: Allocator) !List {
        return m.outgoing;
    }
    pub fn deinit(m: *Module) void {
        m.alloc.free(m.incoming.items);
        m.alloc.free(m.outgoing.items);
        if (!ios) {
            if (m.lib) |*lib| lib.close();
        }
        m.* = undefined;
    }
};

fn code(comptime T: type) u8 {
    return switch (T) {
        void => 'v',
        i32, u32 => 'i',
        f32 => 'f',
        f64 => 'd',
        i64, u64 => 'j',
        else => @compileError("unsupported Spark ABI type " ++ @typeName(T)),
    };
}
fn signature(comptime Fn: type, comptime skip: usize) []const u8 {
    const info = @typeInfo(Fn).@"fn";
    const result = comptime blk: {
        var s: [1 + info.param_types.len - skip]u8 = undefined;
        s[0] = code(info.return_type.?);
        for (info.param_types[skip..], 1..) |p, i| s[i] = code(p.?);
        break :blk s;
    };
    return &result;
}
fn pack(v: anytype) u64 {
    return if (@sizeOf(@TypeOf(v)) == 4) @as(u32, @bitCast(v)) else @bitCast(v);
}
fn unpack(comptime T: type, bits: u64) T {
    return if (@sizeOf(T) == 4) @bitCast(@as(u32, @truncate(bits))) else @bitCast(bits);
}

pub const Linker = struct {
    const Host = struct { module: []const u8, name: []const u8, signature: []const u8, callback: Callback };
    const Options = struct {
        engine: enum { interp, jit } = .interp,
        max_memory_pages: struct { limited: u32 } = .{ .limited = 4096 },
        fuel: struct { limited: u64 } = .{ .limited = 0 },
    };
    hosts: [256]Host = undefined,
    count: usize = 0,
    user: ?*anyopaque = null,
    pub fn init(_: *Engine) Linker {
        return .{};
    }
    pub fn defineFunc(l: *Linker, module: []const u8, name: []const u8, comptime Fn: type, comptime callback: Fn) !void {
        if (l.count == l.hosts.len) return error.TooManyHostFunctions;
        const adapter = struct {
            fn run(caller: *Caller, args: [*]const u64) u64 {
                const info = @typeInfo(Fn).@"fn";
                var values: std.meta.ArgsTuple(Fn) = undefined;
                values[0] = caller;
                inline for (info.param_types[1..], 1..) |p, index| values[index] = unpack(p.?, args[index - 1]);
                const result = @call(.auto, callback, values);
                return if (info.return_type.? == void) 0 else pack(result);
            }
        };
        l.hosts[l.count] = .{ .module = module, .name = name, .signature = signature(Fn, 1), .callback = adapter.run };
        l.count += 1;
    }
    pub fn instantiate(l: *Linker, m: *Module, options: Options) !Instance {
        if (options.engine == .jit) return error.JitUnsupported;
        const ctx = try m.alloc.create(Context);
        errdefer m.alloc.destroy(ctx);
        ctx.* = .{ .bindings = try m.alloc.alloc(Callback, m.incoming.items.len), .user = l.user };
        errdefer m.alloc.free(ctx.bindings);
        for (m.incoming.items, ctx.bindings) |imp, *slot| {
            for (l.hosts[0..l.count]) |h| {
                if (!eql(u8, h.name, imp.name) or !eql(u8, h.module, imp.module)) continue;
                if (!eql(u8, h.signature, imp.signature)) return error.ImportSignatureMismatch;
                slot.* = h.callback;
                break;
            } else return error.MissingHostFunction;
        }
        return .{ .module = m, .context = ctx, .handle = m.open(ctx, Context.invoke) orelse return error.GuestInit };
    }
};

pub const Instance = struct {
    module: *Module,
    context: *Context,
    handle: *anyopaque,
    failed: bool = false,
    pub fn deinit(g: *Instance) void {
        g.module.close(g.handle);
        g.module.alloc.free(g.context.bindings);
        g.module.alloc.destroy(g.context);
        g.* = undefined;
    }
    pub fn engine(_: *const Instance) enum { aot } {
        return .aot;
    }
    // Static trusted binaries are compiled with memory and stack bounds
    // checks. No instruction budget is enforced by this backend.
    pub fn setFuel(_: *Instance, _: u64) void {}
    pub fn memory(g: *const Instance) ?Memory {
        var len: usize = 0;
        const ptr = g.module.read(g.handle, &len) orelse return null;
        return .{ .bytes = ptr[0..len] };
    }
    fn lookup(g: *const Instance, name: []const u8) ?u32 {
        for (g.module.outgoing.items, 0..) |e, i| if (eql(u8, name, e.name)) return @intCast(i);
        return null;
    }
    pub fn exportFuncSig(g: *const Instance, name: []const u8) ?[]const u8 {
        return g.module.outgoing.items[g.lookup(name) orelse return null].signature;
    }
    fn invoke(g: *Instance, index: u32, args: []const u64) !u64 {
        if (g.failed) return error.GuestFailed;
        const sig = g.module.outgoing.items[index].signature;
        if (sig.len != args.len + 1) return error.ArgArityMismatch;
        var result: u64 = 0;
        switch (g.module.call(g.handle, index, args.ptr, args.len, &result)) {
            0 => return result,
            4 => return error.ReentrantGuestCall,
            1 => {
                g.failed = true;
                return error.GuestAborted;
            },
            else => {
                g.failed = true;
                return error.GuestTrapped;
            },
        }
    }
    pub fn call(g: *Instance, name: []const u8, args: []const u64) !u32 {
        const index = g.lookup(name) orelse return error.ExportNotFound;
        const sig = g.module.outgoing.items[index].signature;
        if (sig[0] != 'v' and sig[0] != 'i') return error.UnsupportedSignature;
        return @truncate(try g.invoke(index, args));
    }
    fn Typed(comptime Fn: type) type {
        return struct {
            g: *Instance,
            name: []const u8,
            pub fn call(self: @This(), args: std.meta.ArgsTuple(Fn)) !@typeInfo(Fn).@"fn".return_type.? {
                const index = self.g.lookup(self.name) orelse return error.ExportNotFound;
                const R = @typeInfo(Fn).@"fn".return_type.?;
                if (!eql(u8, self.g.module.outgoing.items[index].signature, signature(Fn, 0)))
                    return error.ExportSignatureMismatch;
                var words: [args.len]u64 = undefined;
                inline for (args, 0..) |arg, i| words[i] = pack(arg);
                const result = try self.g.invoke(index, &words);
                if (R != void) return unpack(R, result);
            }
        };
    }
    pub fn typedFunc(g: *Instance, comptime Fn: type, name: []const u8) Typed(Fn) {
        return .{ .g = g, .name = name };
    }
};
