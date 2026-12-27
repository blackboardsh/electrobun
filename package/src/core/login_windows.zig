//! Per-user login for installed desktop apps. Only an explicit enable writes
//! Run. Windows' separate Startup Apps preference is always read-only.
const std = @import("std");
const api = @import("api.zig");

const base = "Software\\Microsoft\\Windows\\CurrentVersion\\";
const run = base ++ "Run";
const approval = base ++ "Explorer\\StartupApproved\\Run";
const reg_sz = 1;
const reg_binary = 3;
const wide = std.unicode.wtf8ToWtf16LeAllocZ;
const A = std.mem.Allocator;
var mutex: std.Io.Mutex = .init;

pub fn get(io: std.Io, state: *u32) api.Status {
    return apply(io, null, null, state);
}

pub fn set(io: std.Io, enabled: bool, state: *u32) api.Status {
    return apply(io, null, enabled, state);
}

/// Called before removing the install record and the application files.
pub fn uninstall(io: std.Io, app_dir: []const u8) api.Status {
    var state: u32 = undefined;
    return apply(io, app_dir, false, &state);
}

fn apply(io: std.Io, app: ?[]const u8, request: ?bool, state: *u32) api.Status {
    state.* = 3;
    if (@import("builtin").os.tag != .windows) return .unavailable;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    return installed(arena.allocator(), io, app, request, state) catch |err| return status(err);
}

fn status(err: anyerror) api.Status {
    return switch (err) {
        error.NotInstalled, error.FileNotFound, error.NotDir, error.NameTooLong => .unavailable,
        error.Conflict, error.AccessDenied, error.PermissionDenied => .denied,
        else => .failed,
    };
}

fn installed(a: A, io: std.Io, app: ?[]const u8, request: ?bool, state: *u32) !api.Status {
    const dir = app orelse blk: {
        const bin = try std.process.executableDirPathAlloc(io, a);
        if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(bin), "bin")) return error.NotInstalled;
        break :blk std.fs.path.dirname(bin) orelse return error.NotInstalled;
    };
    if (!std.fs.path.isAbsolute(dir)) return error.NotInstalled;
    const launcher = try std.fmt.allocPrint(a, "{s}\\bin\\launcher.exe", .{dir});
    const physical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, launcher, a);
    if (!std.ascii.eqlIgnoreCase(launcher, physical) or
        (try std.Io.Dir.cwd().statFile(io, launcher, .{ .follow_symlinks = false })).kind != .file)
        return error.NotInstalled;
    const path = try std.fs.path.join(a, &.{ dir, "Resources", "version.json" });
    const json = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024));
    return configure(a, Registry{ .a = a }, dir, json, request, state);
}

fn component(value: []const u8) bool {
    if (value.len == 0 or value[value.len - 1] == '.' or value[value.len - 1] == ' ') return false;
    for (value) |byte| switch (byte) {
        0...31, '"', '%', '*', '/', ':', '<', '>', '?', '\\', '|' => return false,
        else => {},
    };
    return true;
}

// All allocations live in the per-operation arena. Match the extractor's
// InstallLocation, including installations with a customized channel leaf.
fn configure(a: A, registry: anytype, dir: []const u8, json: []const u8, request: ?bool, state: *u32) !api.Status {
    state.* = 3;
    const meta = try std.json.parseFromSliceLeaky(struct {
        identifier: []const u8,
        channel: []const u8,
    }, a, json, .{ .ignore_unknown_fields = true });
    if (!component(meta.identifier) or !(std.mem.eql(u8, meta.channel, "stable") or
        std.mem.eql(u8, meta.channel, "canary"))) return error.NotInstalled;
    if (dir.len < 3 or !std.ascii.isAlphabetic(dir[0]) or !std.mem.eql(u8, dir[1..3], ":\\") or
        !std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(dir), "app")) return error.NotInstalled;
    var parts = std.mem.splitScalar(u8, dir[3..], '\\');
    while (parts.next()) |part| if (!component(part)) return error.NotInstalled;
    const root = std.fs.path.dirnameWindows(dir) orelse return error.NotInstalled;
    const parent = std.fs.path.dirnameWindows(root) orelse return error.NotInstalled;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(parent), meta.identifier)) return error.NotInstalled;
    const id = try std.fmt.allocPrint(a, "{s}.{s}", .{ meta.identifier, meta.channel });
    const key = try std.fmt.allocPrint(a, base ++ "Uninstall\\{s}", .{id});
    const name = try std.fmt.allocPrint(a, "Electrobun.{s}", .{id});
    const command = try wide(a, try std.fmt.allocPrint(a, "\"{s}\\bin\\launcher.exe\"", .{dir}));
    // https://learn.microsoft.com/windows/win32/setupapi/run-and-runonce-registry-keys
    if (command.len > 260) return error.NameTooLong;
    var buffer: [522]u8 = undefined;
    const location = try registry.read(key, "InstallLocation", reg_sz, &buffer) orelse return error.NotInstalled;
    if (!std.mem.eql(u8, location, bytes(try wide(a, dir)))) return error.NotInstalled;
    const current = try registry.read(run, name, reg_sz, &buffer);
    if (current) |value| if (!std.mem.eql(u8, value, bytes(command))) return error.Conflict;
    state.* = 0;
    if (request == false) {
        if (current != null) try registry.write(name, null);
        return .ok;
    }
    if (current == null and request == null) return .ok;
    // Explorer's format is undocumented. Recognize the known 12-byte
    // StartupApproved records and refuse to override unknown policies.
    if (try registry.read(approval, name, reg_binary, &buffer)) |record| {
        if (record.len != 12) return error.Conflict;
        switch (std.mem.readInt(u32, record[0..4], .little)) {
            2, 6 => {},
            3, 7 => return if (request == true) .denied else .ok,
            else => return error.Conflict,
        }
    }
    if (current == null) try registry.write(name, bytes(command));
    state.* = 1;
    return .ok;
}

fn bytes(value: [:0]const u16) []const u8 {
    return std.mem.sliceAsBytes(value[0 .. value.len + 1]);
}

const Registry = struct {
    a: A,
    const Key = *opaque {};
    const hkcu: Key = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2147483647))));
    const W = [*:0]const u16;
    extern "advapi32" fn RegOpenKeyExW(Key, W, u32, u32, *Key) callconv(.winapi) i32;
    extern "advapi32" fn RegCloseKey(Key) callconv(.winapi) i32;
    extern "advapi32" fn RegQueryValueExW(Key, W, ?*u32, *u32, [*]u8, *u32) callconv(.winapi) i32;
    extern "advapi32" fn RegSetKeyValueW(Key, W, W, u32, *const anyopaque, u32) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyValueW(Key, W, W) callconv(.winapi) i32;

    fn check(code: i32) !void {
        return switch (code) {
            0 => {},
            5 => error.AccessDenied,
            234 => error.Conflict, // ERROR_MORE_DATA
            else => error.RegistryFailure,
        };
    }

    fn read(self: Registry, path: []const u8, name: []const u8, kind: u32, buffer: []u8) !?[]const u8 {
        var key: Key = undefined;
        const opened = RegOpenKeyExW(hkcu, try wide(self.a, path), 0, 1, &key);
        if (opened == 2) return null;
        try check(opened);
        defer _ = RegCloseKey(key);
        var size: u32 = @intCast(buffer.len);
        var actual: u32 = 0;
        const code = RegQueryValueExW(key, try wide(self.a, name), null, &actual, buffer.ptr, &size);
        if (code == 2) return null;
        try check(code);
        if (kind != actual) return error.Conflict;
        return buffer[0..size];
    }

    fn write(self: Registry, name: []const u8, data: ?[]const u8) !void {
        const path = std.unicode.wtf8ToWtf16LeStringLiteral(run);
        const field = try wide(self.a, name);
        if (data) |value| {
            try check(RegSetKeyValueW(hkcu, path, field, reg_sz, value.ptr, @intCast(value.len)));
        } else {
            const code = RegDeleteKeyValueW(hkcu, path, field);
            if (code != 2) try check(code);
        }
    }
};

test {
    std.testing.refAllDecls(@This());
}

const Fixture = struct {
    const app = "C:\\Users\\Tést User\\AppData\\Local\\org.example.app\\Custom Channel\\app";
    const identity = "{\"identifier\":\"org.example.app\",\"channel\":\"stable\"}";
    const name_expected = "Electrobun.org.example.app.stable";
    const literal = std.unicode.wtf8ToWtf16LeStringLiteral;
    location: ?[]const u8 = bytes(literal(app)),
    entry: ?[]const u8 = null,
    preference: ?[]const u8 = null,
    writes: usize = 0,
    locked: bool = false,
    state: u32 = 3,
    storage: [522]u8 = undefined,

    fn read(self: *Fixture, path: []const u8, name: []const u8, kind: u32, buffer: []u8) !?[]const u8 {
        const value = if (std.mem.eql(u8, path, base ++ "Uninstall\\org.example.app.stable")) blk: {
            try std.testing.expectEqualStrings("InstallLocation", name);
            try std.testing.expectEqual(reg_sz, kind);
            break :blk self.location;
        } else blk: {
            try std.testing.expectEqualStrings(name_expected, name);
            if (std.mem.eql(u8, path, approval)) {
                try std.testing.expectEqual(reg_binary, kind);
                break :blk self.preference;
            }
            try std.testing.expectEqualStrings(run, path);
            try std.testing.expectEqual(reg_sz, kind);
            break :blk self.entry;
        };
        const data = value orelse return null;
        if (data.len > buffer.len) return error.Conflict;
        @memcpy(buffer[0..data.len], data);
        return buffer[0..data.len];
    }

    fn write(self: *Fixture, name: []const u8, data: ?[]const u8) !void {
        try std.testing.expectEqualStrings(name_expected, name);
        if (self.locked) return error.AccessDenied;
        self.writes += 1;
        if (data) |value| {
            @memcpy(self.storage[0..value.len], value);
            self.entry = self.storage[0..value.len];
        } else self.entry = null;
    }

    fn invoke(self: *Fixture, request: ?bool) !api.Status {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        return configure(arena.allocator(), self, app, identity, request, &self.state) catch |err| switch (err) {
            error.Conflict, error.AccessDenied, error.NotInstalled => status(err),
            else => return err,
        };
    }
};

test "login uses the quoted Unicode installed launcher and changes Run only when needed" {
    var f = Fixture{};
    try std.testing.expectEqual(api.Status.ok, try f.invoke(null));
    try std.testing.expectEqual(0, f.state);
    try std.testing.expectEqual(0, f.writes);
    try std.testing.expectEqual(api.Status.ok, try f.invoke(true));
    try std.testing.expectEqualSlices(u8, bytes(Fixture.literal("\"" ++ Fixture.app ++ "\\bin\\launcher.exe\"")), f.entry.?);
    try std.testing.expectEqual(api.Status.ok, try f.invoke(true));
    try std.testing.expectEqual(api.Status.ok, try f.invoke(null));
    try std.testing.expectEqual(1, f.state);
    try std.testing.expectEqual(1, f.writes);
    try std.testing.expectEqual(api.Status.ok, try f.invoke(false));
    try std.testing.expectEqual(api.Status.ok, try f.invoke(false));
    try std.testing.expectEqual(0, f.state);
    try std.testing.expectEqual(2, f.writes);
    try std.testing.expect(f.entry == null);
}

test "login cannot override a user's disabled preference, even after removing Run" {
    var record: [12]u8 = @splat(0);
    var f = Fixture{ .preference = &record };
    record[0] = 2;
    try std.testing.expectEqual(api.Status.ok, try f.invoke(true));
    for ([_]u8{ 3, 7 }) |disabled| {
        record[0] = disabled;
        try std.testing.expectEqual(api.Status.ok, try f.invoke(null));
        try std.testing.expectEqual(0, f.state);
        try std.testing.expectEqual(api.Status.denied, try f.invoke(true));
        try std.testing.expectEqual(1, f.writes);
    }
    try std.testing.expectEqual(api.Status.ok, try f.invoke(false));
    try std.testing.expectEqual(api.Status.denied, try f.invoke(true));
    record[0] = 255;
    try std.testing.expectEqual(api.Status.denied, try f.invoke(true));
    f.preference = record[0..4];
    try std.testing.expectEqual(api.Status.denied, try f.invoke(true));
    try std.testing.expectEqual(2, f.writes);
}

test "login preserves conflicting commands and reports missing install or denied access" {
    var f = Fixture{ .location = null };
    try std.testing.expectEqual(api.Status.unavailable, try f.invoke(true));
    f.location = bytes(Fixture.literal("C:\\Other"));
    try std.testing.expectEqual(api.Status.unavailable, try f.invoke(true));
    try std.testing.expectEqual(3, f.state);
    f.location = bytes(Fixture.literal(Fixture.app));
    f.locked = true;
    try std.testing.expectEqual(api.Status.denied, try f.invoke(true));
    f.locked = false;
    const foreign = bytes(Fixture.literal("\"" ++ Fixture.app ++ "\\bin\\launcher.exe\" --other"));
    f.entry = foreign;
    for ([_]?bool{ null, false, true }) |request| {
        try std.testing.expectEqual(api.Status.denied, try f.invoke(request));
        try std.testing.expectEqualSlices(u8, foreign, f.entry.?);
    }
    try std.testing.expectEqual(0, f.writes);
}

test "login rejects development channels, path confusion and oversized commands" {
    var f = Fixture{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.NotInstalled, configure(a, &f, Fixture.app, "{\"identifier\":\"org.example.app\",\"channel\":\"dev\"}", true, &f.state));
    try std.testing.expectError(error.NotInstalled, configure(a, &f, "C:\\org.example.app\\..\\app", Fixture.identity, true, &f.state));
    try std.testing.expectError(error.NameTooLong, configure(a, &f, "C:\\" ++ @as([230]u8, @splat(97)) ++ "\\org.example.app\\stable\\app", Fixture.identity, true, &f.state));
    try std.testing.expectEqual(0, f.writes);
}
