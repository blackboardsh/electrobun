//! Trusted bundle metadata. No caller-provided path, shell or inherited environment.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const String = []const u8;
pub const Environment = struct { name: String, value: String };

const Entry = struct {
    runtime: enum { binary, zig, rust, go, odin, bun, cottontail, spark },
    executable: String,
    entrypoint: ?String = null,
    launch: struct { allowArgs: bool, env: []const String },
};
const Manifest = struct {
    schemaVersion: u32,
    target: String,
    sidecars: std.json.ArrayHashMap(Entry),
};

pub const target = switch (builtin.os.tag) {
    .macos => "macos",
    .windows => "win",
    .linux => "linux",
    else => "unsupported",
} ++ switch (builtin.cpu.arch) {
    .aarch64 => "-arm64",
    .x86_64 => "-x64",
    else => "-unsupported",
};

fn checkName(name: String) !void {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidName;
}

fn validatePath(path: String, prefix: String) !void {
    var it = std.mem.splitScalar(u8, path, '/');
    if (!std.mem.eql(u8, it.first(), prefix)) return error.InvalidPath;
    var part = it.next() orelse return error.InvalidPath;
    while (true) {
        if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidPath;
        for (part) |c| if (c < 32 or std.mem.indexOfScalar(u8, "<>:\"\\|?*", c) != null) return error.InvalidPath;
        part = it.next() orelse break;
    }
}

// Check every component beneath the trusted install root. The bundle is signed
// and read-only by contract; this is not a sandbox for mutable directories.
fn regularFile(root: Io.Dir, io: Io, path: String) !void {
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, pos, '/')) |sep| {
        if ((try root.statFile(io, path[0..sep], .{ .follow_symlinks = false })).kind != .directory) return error.InvalidPath;
        pos = sep + 1;
    }
    if ((try root.statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidPath;
}

fn checkEnvironment(entry: Entry, env: []const Environment) !void {
    for (entry.launch.env, 0..) |key, i| {
        if (key.len == 0 or std.ascii.isDigit(key[0])) return error.InvalidEnvironment;
        for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidEnvironment;
        for (entry.launch.env[0..i]) |other| if (std.ascii.eqlIgnoreCase(key, other)) return error.InvalidEnvironment;
    }
    for (env, 0..) |pair, i| {
        for (entry.launch.env) |key| {
            if (std.mem.eql(u8, key, pair.name)) break;
        } else return error.EnvironmentDenied;
        if (std.mem.indexOfScalar(u8, pair.value, 0) != null) return error.InvalidEnvironment;
        for (env[0..i]) |other| if (std.ascii.eqlIgnoreCase(pair.name, other.name)) return error.InvalidEnvironment;
    }
}

/// All parsing and launch buffers live for one spawn call only.
pub fn resolve(comptime check_only: bool, allocator: std.mem.Allocator, io: Io, resources: String, name: String, args: []const String, env: []const Environment) !(if (check_only) void else std.process.Child) {
    try checkName(name);
    if (!std.fs.path.isAbsolute(resources)) return error.InvalidPath;
    if (args.len > 1024 or env.len > 256) return error.LaunchTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fs.path.join(a, &.{ resources, "sidecars" });
    const dir = try Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    const filename = "sidecars.json";
    try regularFile(dir, io, filename);
    const bytes = try dir.readFileAlloc(io, filename, a, .limited(1024 * 1024));
    const manifest = try std.json.parseFromSliceLeaky(Manifest, a, bytes, .{});
    if (manifest.schemaVersion != 1 or !std.mem.eql(u8, manifest.target, target)) return error.IncompatibleManifest;
    const entry = manifest.sidecars.map.get(name) orelse return error.UndeclaredSidecar;
    if (args.len > 0 and !entry.launch.allowArgs) return error.ArgumentsDenied;
    try checkEnvironment(entry, env);
    const guest = switch (entry.runtime) {
        .bun, .cottontail, .spark => true,
        else => false,
    };
    if (guest != (entry.entrypoint != null)) return error.InvalidEntrypoint;
    try validatePath(entry.executable, if (guest) "_runtimes" else name);
    if (builtin.os.tag == .windows and !std.ascii.endsWithIgnoreCase(entry.executable, ".exe")) return error.InvalidPath;
    try regularFile(dir, io, entry.executable);
    const offset: usize = if (guest) 2 else 1;
    const argv = try a.alloc(String, args.len + offset);
    argv[0] = try std.fs.path.join(a, &.{ root, entry.executable });
    if (entry.entrypoint) |path| {
        try validatePath(path, name);
        try regularFile(dir, io, path);
        argv[1] = try std.fs.path.join(a, &.{ root, path });
    }
    for (args, offset..) |arg, i| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        argv[i] = arg;
    }
    if (check_only) return;
    var map = std.process.Environ.Map.init(a);
    for (env) |pair| try map.put(pair.name, pair.value);
    const cwd = try std.fs.path.join(a, &.{ root, name });
    if (builtin.os.tag == .windows) {
        const windows = @import("sidecar_windows.zig");
        // The Cottontail runtime needs SystemRoot during startup. Read it
        // from Windows without copying the host process environment.
        if (entry.runtime == .cottontail and !map.contains("SystemRoot")) {
            try map.put("SystemRoot", try windows.systemRoot(a));
        }
        return windows.spawn(a, argv, &map, cwd);
    }
    return @import("sidecar_posix.zig").spawn(a, argv, &map, cwd);
}

pub fn spawn(allocator: std.mem.Allocator, io: Io, resources: String, name: String, args: []const String, env: []const Environment) !std.process.Child {
    return resolve(false, allocator, io, resources, name, args, env);
}

test "manifest confines native binaries and guest entrypoints to a declared helper" {
    try validatePath("reader/assets/some 📘.txt", "reader");
    for ([_]String{ "reader", "reader/", "reader/./tool", "reader/../tool", "/tool", "other/tool", "reader//tool", "reader/C:tool", "reader/a\\b", "reader/a\x00b", "reader/a. /b" }) |path| {
        try std.testing.expectError(error.InvalidPath, validatePath(path, "reader"));
    }
}
