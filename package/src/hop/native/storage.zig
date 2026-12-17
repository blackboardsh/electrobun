// Private per-channel files. Only the native picker can grant external paths.
const std = @import("std");
const eb = @import("electrobun");
const os = @import("builtin").os.tag;
const a = std.heap.c_allocator;
const Dir = std.Io.Dir;
const max_bytes = 8 << 20;
const permissions: Dir.Permissions = if (os == .windows) .default_dir else .fromMode(0o700);
var identity: ?eb.AppInfo = null;
var grants: std.StringHashMapUnmanaged(bool) = .empty;

pub fn configure(info: eb.AppInfo) void {
    identity = info;
}
pub fn grant(path: []const u8, is_directory: bool) !void {
    if (!std.fs.path.isAbsolute(path) or is_directory) return error.InvalidFile;
    const entry = try grants.getOrPut(a, path);
    if (!entry.found_existing) {
        errdefer _ = grants.remove(path);
        entry.key_ptr.* = try a.dupe(u8, path);
        entry.value_ptr.* = true;
    }
}

fn appRoot(alloc: std.mem.Allocator) ![]const u8 {
    const info = identity orelse return error.UnknownApp;
    const env = eb.processEnviron();
    const base = switch (os) {
        .windows => try env.getAlloc(alloc, "LOCALAPPDATA"),
        .macos => try std.fs.path.join(alloc, &.{ try env.getAlloc(alloc, "HOME"), "Library", "Application Support" }),
        else => env.getAlloc(alloc, "XDG_DATA_HOME") catch try std.fs.path.join(alloc, &.{ try env.getAlloc(alloc, "HOME"), ".local", "share" }),
    };
    if (!std.fs.path.isAbsolute(base)) return error.MissingHome;
    const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ info.identifier, info.channel });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    return std.fs.path.join(alloc, &.{ base, "Electrobun", "Spark", &std.fmt.bytesToHex(digest, .lower) });
}

fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |c| if (c < 32 or std.mem.indexOfScalar(u8, "/:\\<>|?*\"", c) != null) return false;
    return std.unicode.utf8ValidateSlice(name);
}

pub fn access(op: i32, path: []const u8, bytes: []u8) !i32 {
    if (op < 0 or op > 5 or bytes.len > max_bytes) return error.InvalidRequest;
    const io = eb.defaultIo();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const external = grants.contains(path);
    if (external and op >= 3) return error.Denied;
    const listing = op >= 4;
    const name = if (external) std.fs.path.basename(path) else if (listing) "" else std.fs.path.basenamePosix(path);
    const folder = if (external) "" else if (listing) path else std.fs.path.dirnamePosix(path) orelse "";
    if (!external) {
        if (!listing and (!valid(name) or std.mem.endsWith(u8, path, "/"))) return error.InvalidFile;
        if (std.fs.path.isAbsolute(path) or std.mem.indexOf(u8, path, "//") != null or std.mem.startsWith(u8, path, "/") or std.mem.endsWith(u8, path, "/")) return error.InvalidPath;
    }
    const root = if (external) std.fs.path.dirname(path) orelse return error.InvalidPath else try appRoot(alloc);
    if (!external and op == 2) _ = try Dir.cwd().createDirPathStatus(io, root, permissions);
    var dir = try Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false, .iterate = listing });
    defer dir.close(io);
    if (folder.len != 0) {
        var parts = std.mem.splitScalar(u8, folder, '/');
        while (parts.next()) |part| {
            if (!valid(part)) return error.InvalidPath;
            if (op == 2) dir.createDir(io, part, permissions) catch |e| switch (e) {
                error.PathAlreadyExists => {},
                else => return e,
            };
            const child = try dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = listing });
            dir.close(io);
            dir = child;
        }
    }
    if (listing) {
        var it = dir.iterate();
        var result: std.ArrayList(u8) = .empty;
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !valid(entry.name)) continue;
            if (result.items.len + entry.name.len + 1 > max_bytes) return error.TooLarge;
            if (result.items.len > 0) try result.append(alloc, '\n');
            try result.appendSlice(alloc, entry.name);
        }
        if (op == 5) {
            if (result.items.len != bytes.len) return error.Changed;
            @memcpy(bytes, result.items);
        }
        return @intCast(result.items.len);
    }
    if (op == 3) {
        try dir.deleteFile(io, name);
        return 0;
    }
    if (op == 2) {
        var tmp = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = if (os == .windows) .default_file else .fromMode(0o600) });
        defer tmp.deinit(io);
        try tmp.file.writeStreamingAll(io, bytes);
        try tmp.replace(io);
        return 0;
    }
    const f = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer f.close(io);
    const size = try f.length(io);
    if (size > max_bytes) return error.TooLarge;
    if (op == 0) return @intCast(size);
    if (size != bytes.len) return error.Changed;
    return @intCast(try f.readPositionalAll(io, bytes, 0));
}
