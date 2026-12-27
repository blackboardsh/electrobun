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

// The SDK requests the byte count (4), allocates guest memory, then copies
// the names (5). Keep at most one result on the guest event thread. Copy
// the path as well: guest allocations can move memory between the calls.
const Listing = struct {
    path: []const u8,
    names: []const u8,
};
var pending_listing: ?Listing = null;

pub fn discardListing() void {
    const snapshot = pending_listing orelse return;
    pending_listing = null;
    a.free(snapshot.path);
    a.free(snapshot.names);
}

pub fn configure(info: eb.AppInfo) void {
    discardListing();
    identity = info;
}
pub fn grant(path: []const u8, is_directory: bool) !void {
    discardListing();
    if (!std.fs.path.isAbsolute(path)) return error.InvalidFile;
    const entry = try grants.getOrPut(a, path);
    if (!entry.found_existing) {
        errdefer _ = grants.remove(path);
        entry.key_ptr.* = try a.dupe(u8, path);
        entry.value_ptr.* = is_directory;
    }
}

// A failed multi-selection must never grant a subset of the paths. Preserve
// earlier grants, including duplicates that appear in the same selection.
pub fn grantSelection(paths: []const []const u8, folders: bool) !void {
    var added: [256]u8 = undefined;
    if (paths.len > added.len) return error.TooManyFiles;
    var count: usize = 0;
    errdefer for (added[0..count]) |index| {
        const entry = grants.fetchRemove(paths[index]).?;
        a.free(entry.key);
    };
    for (paths, 0..) |path, i| {
        if (grants.contains(path)) continue;
        try grant(path, folders);
        added[count] = @intCast(i);
        count += 1;
    }
}

pub fn systemPath(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const paths = try eb.Paths.resolve(alloc, identity orelse return error.UnknownApp);
    inline for (@typeInfo(eb.Paths).@"struct".field_names) |field| {
        if (std.mem.eql(u8, name, field)) return @field(paths, field);
    }
    return error.UnknownFolder;
}

pub fn appRoot(alloc: std.mem.Allocator) ![]const u8 {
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

const Location = struct {
    root: []const u8,
    folder: []const u8,
    name: []const u8,
    external: bool,
};

// A picker grant matches an exact file or an exact folder prefix followed by
// a separator. Descendants are traversed one component at a time without links.
fn locate(alloc: std.mem.Allocator, path: []const u8, listing: bool) !Location {
    var root: ?[]const u8 = null;
    var relative = path;
    if (grants.get(path)) |folder| {
        if (listing != folder) return error.InvalidPath;
        if (!folder) return .{
            .root = std.fs.path.dirname(path) orelse return error.InvalidPath,
            .folder = "",
            .name = std.fs.path.basename(path),
            .external = true,
        };
        root = path;
        relative = "";
    } else if (std.fs.path.isAbsolute(path)) {
        // Even on Windows the portable separator after a selected path is '/'.
        var i = path.len;
        while (i > 0) {
            i -= 1;
            if (path[i] == '/' and (grants.get(path[0..i]) orelse false)) {
                root = path[0..i];
                relative = path[i + 1 ..];
                break;
            }
        }
        if (root == null) return error.Denied;
    }
    if (relative.len != 0 or !listing) {
        var parts = std.mem.splitScalar(u8, relative, '/');
        while (parts.next()) |part| if (!valid(part)) return error.InvalidPath;
    }
    return .{
        .root = root orelse try appRoot(alloc),
        .folder = if (listing) relative else std.fs.path.dirnamePosix(relative) orelse "",
        .name = if (listing) "" else std.fs.path.basenamePosix(relative),
        .external = root != null,
    };
}

fn parent(loc: Location, listing: bool, create: bool) !Dir {
    const io = eb.defaultIo();
    if (!loc.external and create) _ = try Dir.cwd().createDirPathStatus(io, loc.root, permissions);
    var dir = try Dir.openDirAbsolute(io, loc.root, .{ .follow_symlinks = false, .iterate = listing });
    errdefer dir.close(io);
    if (loc.folder.len != 0) {
        var parts = std.mem.splitScalar(u8, loc.folder, '/');
        while (parts.next()) |part| {
            if (create) dir.createDir(io, part, permissions) catch |e| switch (e) {
                error.PathAlreadyExists => {},
                else => return e,
            };
            const child = try dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = listing });
            dir.close(io);
            dir = child;
        }
    }
    return dir;
}

pub fn resolveShellFile(alloc: std.mem.Allocator, path: []const u8, trash: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const loc = try locate(arena.allocator(), path, false);
    if (trash and loc.external) return error.Denied;
    var dir = try parent(loc, false, false);
    defer dir.close(eb.defaultIo());
    const stat = try dir.statFile(eb.defaultIo(), loc.name, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidFile;
    return std.fs.path.join(alloc, &.{ loc.root, loc.folder, loc.name });
}

pub fn access(op: i32, path: []const u8, bytes: []u8) !i32 {
    // Any intervening file operation, including another size request,
    // supersedes the last snapshot. A malformed copy consumes it too.
    if (op != 5) discardListing();
    defer if (op == 5) discardListing();
    if (op < 0 or op > 5 or bytes.len > max_bytes) return error.InvalidRequest;
    const io = eb.defaultIo();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const listing = op >= 4;
    const loc = try locate(alloc, path, listing);
    if (op == 3 and loc.external) return error.Denied;
    const name = loc.name;
    var dir = try parent(loc, listing, op == 2);
    defer dir.close(io);
    if (listing) {
        // Always recheck the grant and open the directory without following
        // symlinks. Standalone copy calls still enumerate as before.
        if (op == 5) {
            if (pending_listing) |snapshot| {
                if (std.mem.eql(u8, snapshot.path, path)) {
                    if (bytes.len != snapshot.names.len) return error.Changed;
                    @memcpy(bytes, snapshot.names);
                    return @intCast(bytes.len);
                }
            }
        }
        var it = dir.iterate();
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(a);
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !valid(entry.name)) continue;
            if (result.items.len + entry.name.len + 1 > max_bytes) return error.TooLarge;
            if (result.items.len > 0) try result.append(a, '\n');
            try result.appendSlice(a, entry.name);
        }
        const size = result.items.len;
        if (op == 4) {
            const key = try a.dupe(u8, path);
            errdefer a.free(key);
            pending_listing = .{ .path = key, .names = try result.toOwnedSlice(a) };
        } else {
            if (result.items.len != bytes.len) return error.Changed;
            @memcpy(bytes, result.items);
        }
        return @intCast(size);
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

pub fn resetTestGrants() void {
    if (!@import("builtin").is_test) @compileError("test only");
    shutdown();
}

pub fn shutdown() void {
    identity = null;
    discardListing();
    var iter = grants.keyIterator();
    while (iter.next()) |key| a.free(key.*);
    grants.deinit(a);
    grants = .empty;
}

test "picker grants cover only selected files or descendants of an explicitly selected directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    defer resetTestGrants();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    const folder = try std.fs.path.join(alloc, &.{ root, "picked" });
    const sibling = try std.fs.path.join(alloc, &.{ root, "picked-other" });
    const leaf = try std.fs.path.join(alloc, &.{ root, "selected.txt" });
    try tmp.dir.createDir(t.io, "picked", .default_dir);
    try tmp.dir.createDir(t.io, "picked-other", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "selected.txt", .data = "text" });
    try t.expectError(error.Denied, access(0, leaf, &.{}));
    try grant(leaf, false);
    // Roll back only new grants, even when a failing selection has duplicates.
    try t.expectError(error.InvalidFile, grantSelection(&.{ leaf, sibling, sibling, "relative" }, false));
    try t.expect(!grants.contains(sibling));
    try t.expectEqual(4, try access(0, leaf, &.{}));
    try t.expectError(error.Denied, access(3, leaf, &.{}));
    try t.expectError(error.Denied, resolveShellFile(alloc, leaf, true));
    try t.expectEqualStrings(leaf, try resolveShellFile(alloc, leaf, false));
    try grant(folder, true);
    var bytes = [_]u8{ 1, 2, 3 };
    const nested = try std.mem.concat(alloc, u8, &.{ folder, "/dir/log.txt" });
    _ = try access(2, nested, &bytes);
    try t.expectEqual(3, try access(0, nested, &.{}));
    try t.expectEqual(7, try access(4, try std.mem.concat(alloc, u8, &.{ folder, "/dir" }), &.{}));
    try t.expectError(error.Denied, access(2, try std.mem.concat(alloc, u8, &.{ sibling, "/outside" }), &bytes));
    for ([_][]const u8{ "/../outside", "/dir/../../outside", "/dir\\..\\escape", "/dir//file", "/dir/." }) |suffix| {
        try t.expectError(error.InvalidPath, access(2, try std.mem.concat(alloc, u8, &.{ folder, suffix }), &bytes));
    }
    if (os != .windows) {
        try tmp.dir.symLink(t.io, "../picked-other", "picked/link", .{ .is_directory = true });
        if (access(2, try std.mem.concat(alloc, u8, &.{ folder, "/link/outside" }), &bytes)) |_| return error.EscapedDirectory else |_| {}
    }
}

test "resolving a standard folder does not grant access to its contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    configure(.{ .identifier = "dev.electrobun.spark.test", .name = "System", .channel = "dev" });
    defer identity = null;
    const name = try systemPath(arena.allocator(), "home");
    try std.testing.expect(std.fs.path.isAbsolute(name));
    try std.testing.expectError(error.Denied, access(4, name, &.{}));
    try std.testing.expectError(error.UnknownFolder, systemPath(arena.allocator(), "../"));
}

test "listFiles consumes one exact snapshot then sees subsequent filesystem changes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    defer resetTestGrants();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const child = try std.mem.concat(t.allocator, u8, &.{ root, "/child" });
    defer t.allocator.free(child);
    try tmp.dir.createDir(t.io, "child", .default_dir);
    try grant(root, true);
    var out: [3]u8 = undefined;
    try t.expectEqual(0, try access(4, root, &.{}));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one", .data = "" });
    try t.expectEqual(0, try access(5, root, &.{}));
    try t.expectEqual(3, try access(4, root, &.{}));
    try tmp.dir.deleteFile(t.io, "one");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two", .data = "" });
    try t.expectEqual(3, try access(5, root, &out));
    try t.expectEqualStrings("one", &out);
    try t.expect(pending_listing == null);
    try t.expectEqual(3, try access(5, root, &out));
    try t.expectEqualStrings("two", &out);

    _ = try access(4, root, &.{});
    try t.expectError(error.Changed, access(5, root, out[0..2]));
    try t.expect(pending_listing == null);
    _ = try access(4, root, &.{});
    try t.expectEqual(0, try access(5, child, &.{}));
    try t.expect(pending_listing == null);
    _ = try access(4, root, &.{});
    try t.expectEqual(0, try access(4, child, &.{}));
    try t.expectEqual(3, try access(5, root, &out));
    try t.expectEqualStrings("two", &out);
    _ = try access(4, root, &.{});
    try t.expectError(error.InvalidPath, access(3, root, &.{}));
    try t.expect(pending_listing == null);
    _ = try access(4, root, &.{});
    const removed = grants.fetchRemove(root).?;
    defer a.free(removed.key);
    try t.expectError(error.Denied, access(5, root, &out));
    try t.expect(pending_listing == null);
}
