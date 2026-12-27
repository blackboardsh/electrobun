//! Opt-in per-install XDG autostart. Reads and disabling never create files.
//! Ownership is an exact content match. Preserve desktop settings overrides,
//! including Hidden=true and X-GNOME-Autostart-enabled=false.
const std = @import("std");
const Status = @import("api.zig").Status;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const String = []const u8;
const path = std.fs.path;
const eql = std.mem.eql;
const Action = enum { query, enable, disable };

pub fn get(io: Io, state: *u32) Status {
    return run(io, null, .query, state);
}

pub fn set(io: Io, enabled: bool, state: *u32) Status {
    return run(io, null, if (enabled) .enable else .disable, state);
}

/// Called from the Linux uninstaller after verifying the install scope.
/// No launcher or version metadata needs to survive this cleanup.
pub fn uninstall(io: Io, app_dir: String) Status {
    var state: u32 = undefined;
    return run(io, app_dir, .disable, &state);
}

fn run(io: Io, removal: ?String, action: Action, state: *u32) Status {
    state.* = 3;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = removal orelse installedApp(a, io) catch |err| return mapError(err);
    const config = configHome(a, environment("XDG_CONFIG_HOME"), environment("HOME")) catch |err| return mapError(err);
    return apply(a, io, config, app, action, state) catch |err| mapError(err);
}

fn mapError(err: anyerror) Status {
    return switch (err) {
        error.NotInstalled, error.FileNotFound, error.NoConfigHome, error.InvalidPath => .unavailable,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.SymLinkLoop, error.NotDir, error.PathAlreadyExists => .denied,
        else => .failed,
    };
}

fn environment(comptime key: [:0]const u8) ?String {
    return std.mem.span(std.c.getenv(key) orelse return null);
}

fn configHome(a: Allocator, config: ?String, home: ?String) !String {
    if (config) |value| if (path.isAbsolute(value)) return a.dupe(u8, value);
    const base = home orelse return error.NoConfigHome;
    if (!path.isAbsolute(base)) return error.NoConfigHome;
    return path.join(a, &.{ base, ".config" });
}

fn safe(value: String) bool {
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |ch| if (std.ascii.isControl(ch)) return false;
    return true;
}

// Walk through directory handles to reject symlinked parents as well as
// symlinks at the final file. Creation is only requested on opt-in.
fn directory(io: Io, absolute: String, create: bool) !Io.Dir {
    if (absolute.len <= 1 or absolute[0] != '/' or !safe(absolute)) return error.InvalidPath;
    var current = try Io.Dir.openDirAbsolute(io, "/", .{});
    errdefer current.close(io);
    var parts = std.mem.tokenizeScalar(u8, absolute, '/');
    while (parts.next()) |part| {
        if (eql(u8, part, ".") or eql(u8, part, "..")) return error.InvalidPath;
        const next = current.openDir(io, part, .{ .follow_symlinks = false }) catch |err| blk: {
            if (err != error.FileNotFound or !create) return err;
            current.createDir(io, part, .fromMode(0o700)) catch |mkdir_err| {
                if (mkdir_err != error.PathAlreadyExists) return mkdir_err;
            };
            break :blk try current.openDir(io, part, .{ .follow_symlinks = false });
        };
        current.close(io);
        current = next;
    }
    return current;
}

fn regularFile(a: Allocator, io: Io, dir: Io.Dir, name: String, limit: usize) !String {
    const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.size > limit) return error.AccessDenied;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const current = try file.stat(io);
    if (current.kind != .file or current.inode != stat.inode or current.size != stat.size) return error.AccessDenied;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.AccessDenied;
    return bytes;
}

fn installedApp(a: Allocator, io: Io) !String {
    const exe = try std.process.executablePathAlloc(io, a);
    const bin = path.dirname(exe) orelse return error.NotInstalled;
    if (!eql(u8, path.basename(bin), "bin")) return error.NotInstalled;
    const app = path.dirname(bin) orelse return error.NotInstalled;
    try verifyInstallation(a, io, app);
    return app;
}

const Layout = struct {
    root: String,
    identifier: String,
    install_name: String,

    fn from(app: String) !Layout {
        if (!path.isAbsolute(app) or !safe(app) or !eql(u8, path.basename(app), "app")) return error.NotInstalled;
        const root = path.dirname(app) orelse return error.NotInstalled;
        const parent = path.dirname(root) orelse return error.NotInstalled;
        return .{ .root = root, .identifier = path.basename(parent), .install_name = path.basename(root) };
    }
};

fn verifyInstallation(a: Allocator, io: Io, app: String) !void {
    const layout = try Layout.from(app);
    const root = try directory(io, layout.root, false);
    defer root.close(io);
    const flags: Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    const bundle = try root.openDir(io, "app", flags);
    defer bundle.close(io);
    const bin = try bundle.openDir(io, "bin", flags);
    defer bin.close(io);
    const launcher = try bin.statFile(io, "launcher", .{ .follow_symlinks = false });
    if (launcher.kind != .file or launcher.permissions.toMode() & 0o111 == 0) return error.NotInstalled;

    try bin.access(io, "launcher", .{ .execute = true });
    const resources = try bundle.openDir(io, "Resources", flags);
    defer resources.close(io);
    const version = try regularFile(a, io, resources, "version.json", 1024 * 1024);
    const manifest = try regularFile(a, io, root, ".electrobun-uninstall.json", 64 * 1024);
    const Identity = struct { identifier: String, channel: String };
    const Install = struct { identifier: String, channel: String, schema_version: u32, install_root_name: ?String = null };
    const meta = std.json.parseFromSliceLeaky(Identity, a, version, .{ .ignore_unknown_fields = true }) catch return error.NotInstalled;
    const install = std.json.parseFromSliceLeaky(Install, a, manifest, .{ .ignore_unknown_fields = true }) catch return error.NotInstalled;
    if ((install.schema_version != 1 and install.schema_version != 2) or
        meta.channel.len == 0 or eql(u8, meta.channel, "dev") or
        !eql(u8, meta.channel, install.channel) or !eql(u8, meta.identifier, install.identifier) or
        !eql(u8, layout.identifier, meta.identifier) or
        !eql(u8, layout.install_name, install.install_root_name orelse install.channel)) return error.NotInstalled;
}

// https://specifications.freedesktop.org/desktop-entry/latest/exec-variables.html
// Desktop Entry values are unescaped once before the Exec argument parser.
// Quote the absolute path as a single argument and escape literal field codes.
fn quotedExec(a: Allocator, launcher: String) !String {
    if (!safe(launcher) or std.mem.indexOfScalar(u8, launcher, '=') != null) return error.InvalidPath;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (launcher) |ch| switch (ch) {
        '\\' => try out.appendSlice(a, "\\\\\\\\"),
        '%' => try out.appendSlice(a, "%%"),
        '"', '$', '`' => {
            try out.appendSlice(a, "\\\\");
            try out.append(a, ch);
        },
        else => try out.append(a, ch),
    };
    try out.append(a, '"');
    return out.items;
}

const Entry = struct {
    name: String,
    bytes: String,

    fn init(a: Allocator, app: String) !Entry {
        const layout = try Layout.from(app);
        const launcher = try path.join(a, &.{ app, "bin", "launcher" });
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(launcher, &hash, .{});
        const name = try std.fmt.allocPrint(a, "electrobun-login-{s}.desktop", .{std.fmt.bytesToHex(hash, .lower)});
        // Keep the label stable across app renames so uninstall can recreate
        // the ownership check even after the version metadata is gone.
        const label = try std.fmt.allocPrint(a, "{s} ({s})", .{ layout.identifier, layout.install_name });
        const bytes = try std.fmt.allocPrint(
            a,
            "[Desktop Entry]\nType=Application\nName={s}\nExec={s}\nX-Electrobun-Login=1\n",
            .{ try std.mem.replaceOwned(u8, a, label, "\\", "\\\\"), try quotedExec(a, launcher) },
        );
        return .{ .name = name, .bytes = bytes };
    }
};

fn apply(a: Allocator, io: Io, config: String, app: String, action: Action, state: *u32) !Status {
    const entry = try Entry.init(a, app);
    state.* = 0;
    if (config.len <= 1) return error.InvalidPath;
    const autostart = try path.join(a, &.{ config, "autostart" });
    const dir = directory(io, autostart, action == .enable) catch |err| {
        if (err == error.FileNotFound and action != .enable) return .ok;
        return err;
    };
    defer dir.close(io);
    const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
        if (err != error.FileNotFound) return err;
        if (action != .enable) return .ok;
        // Atomic no-replace publish. Never follow or replace a competing
        // desktop file, even if it appeared after our initial check.
        var file = try dir.createFileAtomic(io, entry.name, .{ .permissions = .fromMode(0o600) });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, entry.bytes);
        try file.link(io);
        state.* = 1;
        return .ok;
    };
    if (stat.kind != .file or stat.size != entry.bytes.len or stat.nlink != 1) return .denied;
    const existing = try regularFile(a, io, dir, entry.name, entry.bytes.len);
    if (!eql(u8, existing, entry.bytes)) return .denied;
    state.* = 1;
    if (action == .disable) {
        const current = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (current.kind != .file or current.inode != stat.inode or current.ctime.nanoseconds != stat.ctime.nanoseconds) return .denied;
        try dir.deleteFile(io, entry.name);
        state.* = 0;
    }
    return .ok;
}

test "XDG resolution and Exec escaping are independent of the host environment" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("/custom", try configHome(a, "/custom", null));
    try t.expectEqualStrings("/home/test/.config", try configHome(a, "relative", "/home/test"));
    try t.expectError(error.NoConfigHome, configHome(a, null, null));
    try t.expectError(error.InvalidPath, quotedExec(a, "/tmp/a\nExec=other"));
    try t.expectEqualStrings("\"/a %%%%/\\\\$\\\\\"\\\\\\\\\"", try quotedExec(a, "/a %%/$\"\\"));
}

test "owned autostart item under an isolated configuration root" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try tmp.dir.realPathFileAlloc(io, ".", a);
    const app = try path.join(a, &.{ config, "Workspace 50% 📘", "test.app", "stable", "app" });
    const entry = try Entry.init(a, app);
    var state: u32 = 3;
    try t.expectEqual(Status.ok, try apply(a, io, config, app, .query, &state));
    try t.expectEqual(@as(u32, 0), state);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "autostart", .{}));
    for ([_]Action{ .enable, .query, .enable }) |action| {
        try t.expectEqual(Status.ok, try apply(a, io, config, app, action, &state));
        try t.expectEqual(@as(u32, 1), state);
    }
    const login = try tmp.dir.openDir(io, "autostart", .{});
    defer login.close(io);
    const content = try regularFile(a, io, login, entry.name, 10000);
    try t.expect(std.mem.indexOf(u8, content, "Workspace 50%% 📘/test.app/stable/app/bin/launcher\"") != null);
    for ([_]Action{ .disable, .query, .disable }) |action| {
        try t.expectEqual(Status.ok, try apply(a, io, config, app, action, &state));
        try t.expectEqual(@as(u32, 0), state);
    }
    const disabled = try std.mem.concat(a, u8, &.{ entry.bytes, "Hidden=true\n" });
    const gnome_disabled = try std.mem.concat(a, u8, &.{ entry.bytes, "X-GNOME-Autostart-enabled=false\n" });
    for ([_]String{ disabled, gnome_disabled, "[Desktop Entry]\nType=Application\nExec=unrelated\n" }) |external| {
        try login.writeFile(io, .{ .sub_path = entry.name, .data = external });
        for ([_]Action{ .query, .enable, .disable }) |action| {
            try t.expectEqual(Status.denied, try apply(a, io, config, app, action, &state));
            try t.expectEqual(@as(u32, 0), state);
        }
        try t.expectEqualStrings(external, try regularFile(a, io, login, entry.name, 10000));
    }
    try login.deleteFile(io, entry.name);
    try login.symLink(io, "other.desktop", entry.name, .{});
    try t.expectEqual(Status.denied, try apply(a, io, config, app, .enable, &state));
    try t.expectEqual(Status.denied, try apply(a, io, config, app, .disable, &state));
    try t.expectEqual(Io.File.Kind.sym_link, (try login.statFile(io, entry.name, .{ .follow_symlinks = false })).kind);
}

test "login targets only an installed launcher with matching identity" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const app = try path.join(a, &.{ root, "test.app", "stable", "app" });
    try tmp.dir.createDirPath(io, "test.app/stable/app/bin");
    try tmp.dir.createDirPath(io, "test.app/stable/app/Resources");
    const launcher = "test.app/stable/app/bin/launcher";
    const metadata = "test.app/stable/app/Resources/version.json";
    const manifest = "test.app/stable/.electrobun-uninstall.json";
    try tmp.dir.writeFile(io, .{ .sub_path = launcher, .data = "fixture only", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = metadata, .data = "{\"identifier\":\"test.app\",\"channel\":\"stable\"}" });
    try t.expectError(error.FileNotFound, verifyInstallation(a, io, app));
    try tmp.dir.writeFile(io, .{ .sub_path = manifest, .data = "{\"schema_version\":2,\"identifier\":\"test.app\",\"channel\":\"stable\",\"install_root_name\":\"stable\"}" });
    try verifyInstallation(a, io, app);
    try tmp.dir.writeFile(io, .{ .sub_path = metadata, .data = "{\"identifier\":\"other.app\",\"channel\":\"stable\"}" });
    try t.expectError(error.NotInstalled, verifyInstallation(a, io, app));
    try tmp.dir.deleteFile(io, launcher);
    try tmp.dir.symLink(io, "main", launcher, .{});
    try t.expectError(error.NotInstalled, verifyInstallation(a, io, app));
}
