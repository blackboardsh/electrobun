// Private to the host. This never grants a path to the general file APIs.
const std = @import("std");
const eb = @import("electrobun");

pub fn openParent(path: []const u8) !struct { dir: std.Io.Dir, name: []const u8 } {
    const io = eb.defaultIo();
    if (!std.fs.path.isAbsolute(path)) return error.Denied;
    var parts = std.fs.path.componentIterator(path);
    const root = parts.root() orelse return error.Denied;
    if (@import("builtin").os.tag == .windows and (root.len != 3 or root[1] != ':')) return error.Unavailable;
    var dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var part = parts.next() orelse return error.Denied;
    while (true) {
        const name = part.name;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.indexOfScalar(u8, name, 0) != null) return error.Denied;
        if (@import("builtin").os.tag == .windows and
            (std.mem.indexOfScalar(u8, name, ':') != null or
                name[name.len - 1] == ' ' or name[name.len - 1] == '.')) return error.Denied;
        const next = parts.next() orelse break;
        const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
        part = next;
    }
    return .{ .dir = dir, .name = part.name };
}

pub fn openDropped(path: []const u8) !std.Io.File {
    const io = eb.defaultIo();
    const parent = try openParent(path);
    defer parent.dir.close(io);
    const info = try parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false });
    if (info.kind != .file) return error.Denied;
    // A FIFO substituted after stat must not block a worker or shutdown.
    const f: std.Io.File = if (@import("builtin").os.tag == .windows)
        try parent.dir.openFile(io, parent.name, .{ .allow_directory = false, .follow_symlinks = false })
    else blk: {
        const name = try std.heap.c_allocator.dupeSentinel(u8, parent.name, 0);
        defer std.heap.c_allocator.free(name);
        const fd = std.c.openat(parent.dir.handle, name, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true, .NOCTTY = true });
        if (fd < 0) return error.Denied;
        break :blk .{ .handle = fd, .flags = .{ .nonblocking = true } };
    };
    errdefer f.close(io);
    const pinned = try f.stat(io);
    if (pinned.kind != .file or pinned.inode != info.inode) return error.Denied;
    return f;
}
