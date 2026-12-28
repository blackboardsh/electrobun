//! Worker-only storage for a trusted packaged desktop host. The namespace
//! separates installations, but is not an ACL against other same-user code.
const std = @import("std");
const installed = @import("updater_protocol.zig");
const platform = installed.native_platform;
const path = std.fs.path;
const eql = std.mem.eql;
const A = std.mem.Allocator;
const prefix = "Electrobun.v1.";
const Scope = [prefix.len + 64:0]u8;
const capacity = 2048;
const Sha = std.crypto.hash.sha2.Sha256;

pub const Native = *const fn (u32, [*:0]const u8, [*:0]const u8, ?[*]u8, u32, *u32) callconv(.c) u32;
pub const Service = struct { scope: Scope, call: Native };

fn scopeFor(identifier: []const u8, channel: []const u8) Scope {
    var hash = Sha.init(.{});
    hash.update(identifier);
    hash.update("\x00");
    hash.update(channel);
    return prefix.* ++ std.fmt.bytesToHex(hash.finalResult(), .lower) ++ [0:0]u8{};
}

fn field(doc: std.json.Value, key: []const u8) ![]const u8 {
    if (doc != .object) return error.InvalidIdentity;
    const v = doc.object.get(key) orelse return error.InvalidIdentity;
    if (v != .string) return error.InvalidIdentity;
    return v.string;
}

fn readMetadata(a: A, io: std.Io, root: []const u8, name: []const u8, limit: usize) !std.json.Value {
    const file = try path.join(a, &.{ root, name });
    const bytes = try installed.readBounded(a, io, root, file, limit);
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

// The executable supplies the physical bundle. No guest-supplied paths,
// updater configuration, installation overrides or profile names are used.
fn verify(a: A, io: std.Io, exe: []const u8, base: []const u8) !Scope {
    const bin = path.dirname(exe) orelse return error.InvalidIdentity;
    const app = path.dirname(bin) orelse return error.InvalidIdentity;
    const parent = path.dirname(app) orelse return error.InvalidIdentity;
    const mac = platform == .macos;
    if (!eql(u8, path.basename(bin), if (mac) "MacOS" else "bin") or
        !eql(u8, path.basename(app), if (mac) "Contents" else "app") or
        (mac and !std.mem.endsWith(u8, parent, ".app"))) return error.InvalidIdentity;
    const launcher = try path.join(a, &.{ bin, if (platform == .win) "launcher.exe" else "launcher" });
    (try installed.openManagedFile(a, io, bin, launcher)).close(io);
    const resources = try path.join(a, &.{ app, "Resources" });
    const meta = try readMetadata(a, io, resources, "version.json", installed.max_document_bytes);
    const info: installed.LocalInfo = .{
        .identifier = try field(meta, "identifier"),
        .channel = try field(meta, "channel"),
        .version = try field(meta, "version"),
        .hash = try field(meta, "hash"),
        .name = try field(meta, "name"),
        .displayName = field(meta, "displayName") catch null,
        .baseUrl = "",
    };
    if (eql(u8, info.channel, "dev")) return error.InvalidIdentity;
    const root = try installed.resolveInstalledChannelRootForPlatform(a, io, info, platform, exe, base);
    const record = try readMetadata(a, io, root, ".electrobun-uninstall.json", 64 * 1024);
    if (!eql(u8, try field(record, "identifier"), info.identifier) or
        !eql(u8, try field(record, "channel"), info.channel)) return error.InvalidIdentity;
    const schema = record.object.get("schema_version") orelse return error.InvalidIdentity;
    if (schema != .integer or (schema.integer != 1 and !(platform == .linux and schema.integer == 2))) return error.InvalidIdentity;
    const name = record.object.get("install_root_name") orelse std.json.Value.null;
    const expected = switch (name) {
        .null => info.channel,
        .string => name.string,
        else => return error.InvalidIdentity,
    };
    if (!eql(u8, path.basename(root), expected) or
        (mac and !eql(u8, try field(record, "app_bundle_path"), parent))) return error.InvalidIdentity;
    return scopeFor(info.identifier, info.channel);
}

pub fn currentScope(gpa: A, io: std.Io) !Scope {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try installed.inheritedEnvironment(a);
    const exe = try std.process.executablePathAlloc(io, a);
    return verify(a, io, exe, try installed.appDataRoot(a, &env, platform));
}

pub fn perform(op: u32, key: ?[*]const u8, key_len: u32, data: ?[*]u8, len: u32, used: ?*u32, ui: bool, resolve: *const fn () ?Service) u32 {
    if (op == 1 and data != null and len == capacity) std.crypto.secureZero(u8, data.?[0..capacity]);
    const out = used orelse return 5;
    out.* = 0;
    if (key == null or key_len == 0 or key_len > 256) return 5;
    const bytes = key.?[0..key_len];
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return 5;
    switch (op) {
        1 => if (data == null or len != capacity) return 5,
        2 => if (data == null or len == 0 or len > capacity) return 5,
        3 => if (data != null or len != 0) return 5,
        else => return 5,
    }
    if (ui) return 8;
    const service = resolve() orelse return 1;
    var digest: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &digest);
    Sha.hash(bytes, &digest, .{});
    var account: [64:0]u8 = std.fmt.bytesToHex(digest, .lower) ++ [0:0]u8{};
    defer std.crypto.secureZero(u8, &account);
    var scratch: [capacity]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &scratch);
    if (op == 2) @memcpy(scratch[0..len], data.?[0..len]);
    var count: u32 = 0;
    const status = service.call(op, &service.scope, &account, if (op == 3) null else &scratch, len, &count);
    switch (status) {
        0 => {},
        1, 2, 3, 5, 8, 11 => return status,
        10 => return if (op == 2) 4 else 10,
        else => return 4,
    }
    if (op == 1) {
        if (count == 0 or count > capacity) return 4;
        @memcpy(data.?[0..count], scratch[0..count]);
        out.* = count;
    }
    return 0;
}

const expect = std.testing.expect;
const Mock = struct {
    var status: u32 = 0;
    var length: u32 = 0;
    var value: [capacity]u8 = undefined;
    var account: [64]u8 = undefined;

    fn resolve() ?Service {
        return .{ .scope = scopeFor("org.example", "stable"), .call = call };
    }
    fn missing() ?Service {
        return null;
    }
    fn forbidden() ?Service {
        unreachable;
    }

    fn call(op: u32, service: [*:0]const u8, key: [*:0]const u8, data: ?[*]u8, len: u32, used: *u32) callconv(.c) u32 {
        std.debug.assert(eql(u8, std.mem.span(service), &scopeFor("org.example", "stable")));
        std.debug.assert(std.mem.span(key).len == 64);
        if (op == 2) {
            length = len;
            account = key[0..64].*;
            @memcpy(value[0..len], data.?[0..len]);
            @memset(data.?[0..len], 0);
            return status;
        }
        if (!eql(u8, &account, key[0..64])) return 10;
        if (op == 3) {
            std.debug.assert(data == null and len == 0);
            length = 0;
            return status;
        }
        @memcpy(data.?[0..capacity], &value);
        used.* = length;
        return status;
    }
};

test "secret binary roundtrip, isolated keys, defensive native result handling" {
    var used: u32 = 999;
    var data: [capacity]u8 = @splat(0xff);
    data[0] = 0;
    const expected = data;
    try expect(perform(2, "é", 2, &data, capacity, &used, false, Mock.resolve) == 0);
    try expect(used == 0 and eql(u8, &data, &expected));
    try expect(perform(1, "e", 1, &data, capacity, &used, false, Mock.resolve) == 10);
    const zero: [capacity]u8 = @splat(0);
    try expect(used == 0 and eql(u8, &data, &zero));
    try expect(perform(1, "é", 2, &data, capacity, &used, false, Mock.resolve) == 0);
    try expect(used == capacity and eql(u8, &data, &expected));
    for ([_]u32{ 1, 2, 3, 4, 5, 8, 10, 11, 99 }) |status| {
        Mock.status = status;
        try expect(perform(1, "é", 2, &data, capacity, &used, false, Mock.resolve) == if (status == 99) @as(u32, 4) else status);
        try expect(used == 0 and eql(u8, &data, &zero));
    }
    Mock.status = 0;
    Mock.length = capacity + 1;
    try expect(perform(1, "é", 2, &data, capacity, &used, false, Mock.resolve) == 4);
    try expect(perform(3, "é", 2, null, 0, &used, false, Mock.resolve) == 0);
    try expect(perform(1, "é", 2, &data, capacity, &used, false, Mock.resolve) == 4);
    try expect(used == 0 and eql(u8, &data, &zero));
}

test "secret invalid calls and UI calls never resolve service" {
    var used: u32 = 1;
    var data: [capacity]u8 = @splat(1);
    try expect(perform(1, "k", 1, &data, capacity, &used, true, Mock.forbidden) == 8);
    try expect(data[0] == 0 and used == 0);
    try expect(perform(1, "k", 1, &data, capacity, &used, false, Mock.missing) == 1);
    for ([_][]const u8{ "", "a\x00b", "\xff", &@as([257]u8, @splat('a')) }) |key| {
        try expect(perform(3, key.ptr, @intCast(key.len), null, 0, &used, false, Mock.forbidden) == 5);
    }
    try expect(perform(0, "k", 1, null, 0, &used, false, Mock.forbidden) == 5);
    try expect(perform(3, null, 1, null, 0, &used, false, Mock.forbidden) == 5);
    try expect(perform(3, "k", 1, &data, 0, &used, false, Mock.forbidden) == 5);
    try expect(perform(3, "k", 1, null, 0, null, false, Mock.forbidden) == 5);
    try expect(perform(2, "k", 1, &data, 0, &used, false, Mock.forbidden) == 5);
    try expect(perform(2, "k", 1, &data, capacity + 1, &used, false, Mock.forbidden) == 5);
    try expect(perform(1, "k", 1, &data, capacity - 1, &used, false, Mock.forbidden) == 5);
}

test "secret namespace requires installed package and matching channel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try path.join(a, &.{ base, "org.example", "stable" });
    const bundle = if (platform == .macos) try path.join(a, &.{ base, "Example.app" }) else try path.join(a, &.{ root, "app" });
    const app = if (platform == .macos) try path.join(a, &.{ bundle, "Contents" }) else bundle;
    const bin = try path.join(a, &.{ app, if (platform == .macos) "MacOS" else "bin" });
    const exe = try path.join(a, &.{ bin, if (platform == .win) "launcher.exe" else "launcher" });
    const resources = try path.join(a, &.{ app, "Resources" });
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ root, bin, resources }) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = exe, .data = "" });
    const version = try path.join(a, &.{ resources, "version.json" });
    try cwd.writeFile(io, .{ .sub_path = version, .data = try std.json.Stringify.valueAlloc(a, .{ .channel = "stable", .identifier = "org.example", .version = "1", .hash = "abc", .name = "Example" }, .{}) });
    const manifest = try path.join(a, &.{ root, ".electrobun-uninstall.json" });
    for ([_][]const u8{ "stable", "canary" }) |channel| {
        try cwd.writeFile(io, .{ .sub_path = manifest, .data = try std.json.Stringify.valueAlloc(a, .{ .schema_version = 1, .channel = channel, .identifier = "org.example", .app_bundle_path = bundle }, .{}) });
        if (eql(u8, channel, "stable")) {
            const scope = try verify(a, io, exe, base);
            try expect(eql(u8, &scope, &scopeFor("org.example", "stable")));
            try expect(!eql(u8, &scope, &scopeFor("org.example", "canary")));
            try expect(!eql(u8, &scope, &scopeFor("org.other", "stable")));
        } else try std.testing.expectError(error.InvalidIdentity, verify(a, io, exe, base));
    }
    try cwd.writeFile(io, .{ .sub_path = version, .data = "{\"identifier\":[65]}" });
    try std.testing.expectError(error.InvalidIdentity, verify(a, io, exe, base));
}
