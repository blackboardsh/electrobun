//! Prepares archive-free updates while leaving the running app untouched.
//! Exact archive recipes reconstruct one immutable old tar on disk, falling
//! back to RAM when snapshot storage is insufficient. TRDIFF10
//! output and full-download fallback stream directly into a private sibling
//! stage; only a validated stage and its recipe are published for activation.
const std = @import("std");
const builtin = @import("builtin");
const archive = @import("archive_recipe.zig");
const patch = @import("stream_patch.zig");
const http = @import("prepare_update_http.zig");
const snapshot_space = @import("update_snapshot_space.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const max_archive_bytes = 16 * 1024 * 1024 * 1024;
const prepared_name = ".electrobun-prepared-update.json";
const prepare_lock_name = ".electrobun-prepare.lock";
const snapshot_prefix = ".baseline-";
const snapshot_suffix = ".partial";
const snapshot_headroom = 64 * 1024 * 1024;
const SpaceProbe = *const fn (Io, Io.Dir) error{Canceled}!?snapshot_space.VolumeSpace;
const test_installation_id = "abcdef0123456789abcdef0123456789";

fn sha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub const Request = struct {
    schema_version: u32,
    transaction_id: []const u8,
    identifier: []const u8,
    channel: []const u8,
    platform: []const u8,
    arch: []const u8,
    version: []const u8,
    hash: []const u8,
    base_hash: []const u8,
    base_url: []const u8,
    feed_name: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    /// Managed config derives one stable artifact folder without changing installed identity.
    download_base_url: ?[]const u8 = null,
    /// Shared core installation identity, used only for managed routing.
    installation_id: ?[]const u8 = null,
    artifact_file: []const u8,
    channel_root: []const u8,
    app_bundle_path: []const u8,
    tar_sha256: ?[]const u8 = null,
    tar_size: ?u64 = null,

    fn downloadBaseUrl(self: Request) []const u8 {
        return self.download_base_url orelse self.base_url;
    }
};

pub const Prepared = struct {
    schema_version: u32 = 2,
    identifier: []const u8,
    channel: []const u8,
    platform: []const u8,
    arch: []const u8,
    version: []const u8,
    hash: []const u8,
    staging_path: []const u8,
    recipe_path: []const u8,
    recipe_sha256: []const u8,
    artifact_file: []const u8,
};

const ManagedIdentity = struct {
    appId: []const u8,
    apiUrl: []const u8 = "https://api.electrobun.dev",
    /// A verified custom hostname serves ordinary filenames at its root.
    baseUrl: ?[]const u8 = null,
};

const Identity = struct {
    identifier: []const u8,
    channel: []const u8,
    version: []const u8,
    hash: []const u8,
    name: ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    baseUrl: ?[]const u8 = null,
    feedName: []const u8 = "",
    updateProxy: ?[]const u8 = null,
    managed: ?ManagedIdentity = null,
};

fn validManagedName(value: []const u8) bool {
    if (value.len == 0 or value.len > 240 or !std.ascii.isAlphanumeric(value[0]) or
        std.mem.indexOf(u8, value, "..") != null or value[value.len - 1] == ' ' or value[value.len - 1] == '.') return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._+ -", c) == null) return false;
    return true;
}

fn encodedManagedName(a: A, value: []const u8) ![]u8 {
    if (!validManagedName(value)) return error.InvalidManagedUpdateIdentity;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    const digits = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) try result.append(a, c) else try result.appendSlice(a, &.{ '%', digits[c >> 4], digits[c & 15] });
    }
    return result.toOwnedSlice(a);
}

fn uriComponentBytes(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |value| value,
    };
}

/// A locally supplied request cannot expand the installed app's update authority.
fn validateManagedDownload(a: A, identity: Identity, download_url: []const u8) !void {
    const managed = identity.managed orelse return error.InvalidManagedUpdateIdentity;
    const app_id = try encodedManagedName(a, managed.appId);
    defer a.free(app_id);
    const authority_url = managed.baseUrl orelse managed.apiUrl;
    _ = try http.checkedUri(authority_url);
    _ = try http.checkedUri(download_url);
    const api = try std.Uri.parse(authority_url);
    const download = try std.Uri.parse(download_url);
    if (api.query != null or download.query != null) return error.InvalidUpdateUrl;
    const api_path = std.mem.trimEnd(u8, uriComponentBytes(api.path), "/");
    if (managed.baseUrl != null) {
        const custom_path = uriComponentBytes(api.path);
        if (custom_path.len != 0 and !std.mem.eql(u8, custom_path, "/")) return error.InvalidManagedUpdateIdentity;
        if (std.mem.eql(u8, api.scheme, "https") and api.port != null and api.port.? != 443) return error.InvalidManagedUpdateIdentity;
    } else if (api_path.len != 0 and !std.mem.eql(u8, api_path, "/v1/electrobun")) return error.InvalidManagedUpdateIdentity;
    const api_port = api.port orelse @as(u16, if (std.mem.eql(u8, api.scheme, "https")) 443 else 80);
    const download_port = download.port orelse @as(u16, if (std.mem.eql(u8, download.scheme, "https")) 443 else 80);
    if (!std.ascii.eqlIgnoreCase(api.scheme, download.scheme) or
        !std.ascii.eqlIgnoreCase(uriComponentBytes(api.host.?), uriComponentBytes(download.host.?)) or api_port != download_port) return error.InvalidManagedUpdateIdentity;
    const path = std.mem.trimEnd(u8, uriComponentBytes(download.path), "/");
    if (managed.baseUrl != null) {
        const custom_path = uriComponentBytes(download.path);
        if (custom_path.len != 0 and !std.mem.eql(u8, custom_path, "/")) return error.InvalidManagedUpdateIdentity;
        return;
    }
    const expected_path = try std.fmt.allocPrint(a, "/v1/electrobun/apps/{s}/updates", .{app_id});
    defer a.free(expected_path);
    if (!std.mem.eql(u8, path, expected_path)) return error.InvalidManagedUpdateIdentity;
}

fn nativePlatform() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "macos",
        .windows => "win",
        .linux => "linux",
        else => @compileError("Unsupported update platform"),
    };
}
fn nativeArch() []const u8 {
    return switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => @compileError("Unsupported update architecture"),
    };
}
fn permissions(mode: u32) Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(@intCast(mode));
}
fn validComponent(value: []const u8) bool {
    archive.validatePath(value) catch return false;
    if (std.mem.indexOfScalar(u8, value, '/') != null) return false;
    // Request identities and artifact names use a portable namespace even
    // though application payload files may use native-only valid names.
    if (value[value.len - 1] == '.' or value[value.len - 1] == ' ') return false;
    for (value) |c| if (std.mem.indexOfScalar(u8, "\\:*?\"<>|", c) != null) return false;
    const stem = value[0 .. std.mem.indexOfScalar(u8, value, '.') orelse value.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |reserved| if (std.ascii.eqlIgnoreCase(stem, reserved)) return false;
    if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt")) and stem[3] >= '1' and stem[3] <= '9') return false;
    return true;
}
fn validHash(value: []const u8) bool {
    if (value.len == 0 or value.len > 13) return false;
    for (value) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'z')) return false;
    return true;
}
fn validVersion(value: []const u8) bool {
    if (value.len == 0 or value.len > 256 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn equalPath(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}
fn requireCanonical(a: A, path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidUpdatePath;
    const resolved = try std.fs.path.resolve(a, &.{path});
    defer a.free(resolved);
    if (!equalPath(resolved, path)) return error.InvalidUpdatePath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidUpdatePath;
}
fn requireAbsent(io: Io, parent: Io.Dir, name: []const u8) !void {
    _ = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.UpdateStageAlreadyExists;
}
fn requireReplaceableFile(io: Io, parent: Io.Dir, name: []const u8) !void {
    const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidUpdatePath;
}

/// The inode remains in place across runs. Unlinking an advisory lock would
/// permit another process to lock a new inode while the first still owns it.
/// Closing the handle (including process death) releases the operating-system
/// lock, so an interrupted helper cannot leave a permanently busy channel.
fn acquirePrepareLock(io: Io, channel: Io.Dir) !Io.File {
    const file = channel.createFile(io, prepare_lock_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = permissions(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => try channel.openFile(io, prepare_lock_name, .{
            .mode = .read_write,
            .follow_symlinks = false,
            .allow_directory = false,
        }),
        else => return err,
    };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidUpdateLock;
    if (!try file.tryLock(io, .exclusive)) return error.UpdatePreparationBusy;
    if (builtin.os.tag != .windows) try file.setPermissions(io, permissions(0o600));
    return file;
}

/// Called only with this channel's exclusive prepare lock. An incomplete
/// private stage cannot belong to another live helper while the lock is held.
/// Published `.prepared-<hash>` directories have a separate recipe/record
/// validation path and are intentionally not included in this namespace.
fn pruneInterruptedStages(a: A, io: Io, app_parent: Io.Dir, app_name: []const u8) !void {
    const prefix = try std.fmt.allocPrint(a, "{s}.prepare-", .{app_name});
    defer a.free(prefix);
    var directory = try app_parent.openDir(io, ".", .{ .iterate = true });
    defer directory.close(io);
    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |name| a.free(name);
        candidates.deinit(a);
    }
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix) or entry.name.len != prefix.len + 32) continue;
        var valid = true;
        for (entry.name[prefix.len..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) {
            valid = false;
            break;
        };
        if (!valid) continue;
        const stat = try directory.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.InvalidInterruptedUpdateStage;
        const copy = try a.dupe(u8, entry.name);
        errdefer a.free(copy);
        try candidates.append(a, copy);
    }
    for (candidates.items) |name| {
        // Check again immediately before deletion. deleteTree itself does not
        // traverse symlinks, including links inside an interrupted stage.
        if ((try directory.statFile(io, name, .{ .follow_symlinks = false })).kind != .directory)
            return error.InvalidInterruptedUpdateStage;
        try directory.deleteTree(io, name);
    }
}
fn readFile(a: A, io: Io, directory: Io.Dir, name: []const u8, limit: usize) ![]u8 {
    const file = try archive.openRegularFile(io, directory, name);
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > limit) return error.UpdateDocumentTooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(a, .limited(limit));
}

fn isSnapshotName(name: []const u8) bool {
    if (name.len != snapshot_prefix.len + 32 + snapshot_suffix.len or
        !std.mem.startsWith(u8, name, snapshot_prefix) or !std.mem.endsWith(u8, name, snapshot_suffix)) return false;
    for (name[snapshot_prefix.len..][0..32]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn isPatchPartialName(name: []const u8) bool {
    const prefix = ".patch-";
    if (!std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, snapshot_suffix) or
        name.len < prefix.len + 32 + 1 + 1 + snapshot_suffix.len) return false;
    for (name[prefix.len..][0..32]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    if (name[prefix.len + 32] != '-') return false;
    const index = name[prefix.len + 33 .. name.len - snapshot_suffix.len];
    if (index.len > 2 or (index.len > 1 and index[0] == '0')) return false;
    for (index) |c| if (!std.ascii.isDigit(c)) return false;
    return (std.fmt.parseInt(u8, index, 10) catch return false) < 64;
}

/// The prepare lock proves that no other helper owns a snapshot in this
/// channel. Reclaim only exact private names, without following links.
fn pruneInterruptedArtifacts(a: A, io: Io, extraction: Io.Dir) !void {
    var directory = try extraction.openDir(io, ".", .{ .iterate = true });
    defer directory.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| a.free(name);
        names.deinit(a);
    }
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (!isSnapshotName(entry.name) and !isPatchPartialName(entry.name)) continue;
        if ((try directory.statFile(io, entry.name, .{ .follow_symlinks = false })).kind != .file)
            return error.InvalidInterruptedUpdateArtifact;
        const name = try a.dupe(u8, entry.name);
        errdefer a.free(name);
        try names.append(a, name);
    }
    for (names.items) |name| {
        if ((try directory.statFile(io, name, .{ .follow_symlinks = false })).kind != .file)
            return error.InvalidInterruptedUpdateArtifact;
        try directory.deleteFile(io, name);
    }
}
fn readIdentity(a: A, io: Io, root: Io.Dir) !std.json.Parsed(Identity) {
    const bytes = try readFile(a, io, root, if (builtin.os.tag == .macos) "Contents/Resources/version.json" else "Resources/version.json", 1024 * 1024);
    defer a.free(bytes);
    return std.json.parseFromSlice(Identity, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}
fn identifierRoot(a: A, env: *const std.process.Environ.Map, identifier: []const u8) ![]u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("LOCALAPPDATA")) |base| return std.fs.path.resolve(a, &.{ base, identifier });
        const home = env.get("USERPROFILE") orelse return error.MissingUpdateHome;
        return std.fs.path.resolve(a, &.{ home, "AppData", "Local", identifier });
    }
    const home = env.get("HOME") orelse return error.MissingUpdateHome;
    if (builtin.os.tag == .macos) return std.fs.path.resolve(a, &.{ home, "Library", "Application Support", identifier });
    if (env.get("XDG_DATA_HOME")) |base| if (std.fs.path.isAbsolute(base)) return std.fs.path.resolve(a, &.{ base, identifier });
    return std.fs.path.resolve(a, &.{ home, ".local", "share", identifier });
}

fn validateRequest(a: A, io: Io, env: *const std.process.Environ.Map, request_path: []const u8, request: Request) !void {
    if (request.schema_version != 1 or request.transaction_id.len != 32 or !validComponent(request.identifier) or
        !validVersion(request.version) or !validHash(request.hash) or !validHash(request.base_hash) or
        !std.mem.eql(u8, request.platform, nativePlatform()) or !std.mem.eql(u8, request.arch, nativeArch())) return error.InvalidPrepareRequest;
    for (request.transaction_id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidPrepareRequest;
    if (!std.mem.eql(u8, request.channel, "stable") and !std.mem.eql(u8, request.channel, "canary") and !std.mem.eql(u8, request.channel, "dev")) return error.InvalidPrepareRequest;
    if (!validComponent(request.artifact_file) or !std.mem.endsWith(u8, request.artifact_file, ".tar.zst")) return error.InvalidPrepareRequest;
    const feed = request.feed_name orelse "";
    if (feed.len > 32) return error.InvalidReleaseFeedName;
    for (feed) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidReleaseFeedName;
    const prefix = try std.fmt.allocPrint(a, "{s}-{s}-{s}{s}{s}-", .{ request.channel, request.platform, request.arch, if (feed.len == 0) "" else "-feed_", feed });
    defer a.free(prefix);
    if (!std.mem.startsWith(u8, request.artifact_file, prefix)) return error.InvalidPrepareRequest;
    if (request.tar_sha256) |digest| if (!archive.isDigest(digest)) return error.InvalidPrepareRequest;
    if (request.tar_size) |size| if (size < 1024 or size > max_archive_bytes or size % 512 != 0) return error.InvalidPrepareRequest;
    if ((request.tar_sha256 == null) != (request.tar_size == null)) return error.InvalidPrepareRequest;
    const base_uri = try http.updateUri(request.base_url, request.download_base_url == null);
    if (base_uri.query != null) return error.InvalidUpdateUrl;
    const download_uri = try http.updateUri(request.downloadBaseUrl(), request.download_base_url == null);
    if (download_uri.query != null) return error.InvalidUpdateUrl;
    try requireCanonical(a, request_path);
    try requireCanonical(a, request.channel_root);
    try requireCanonical(a, request.app_bundle_path);
    const expected_identifier = try identifierRoot(a, env, request.identifier);
    defer a.free(expected_identifier);
    if (!equalPath(std.fs.path.dirname(request.channel_root) orelse return error.InvalidUpdatePath, expected_identifier)) return error.InvalidUpdatePath;
    const expected_name = try std.fmt.allocPrint(a, ".electrobun-prepare-{s}.json", .{request.transaction_id});
    defer a.free(expected_name);
    if (!equalPath(std.fs.path.dirname(request_path) orelse return error.InvalidUpdatePath, request.channel_root) or !std.mem.eql(u8, std.fs.path.basename(request_path), expected_name)) return error.InvalidUpdatePath;
    var identifier_directory = try Io.Dir.openDirAbsolute(io, expected_identifier, .{ .follow_symlinks = false });
    defer identifier_directory.close(io);
    var root = try identifier_directory.openDir(io, std.fs.path.basename(request.channel_root), .{ .follow_symlinks = false });
    defer root.close(io);
    const document = try archive.openRegularFile(io, root, expected_name);
    document.close(io);
    var app = try Io.Dir.openDirAbsolute(io, request.app_bundle_path, .{ .follow_symlinks = false });
    defer app.close(io);
    var identity = try readIdentity(a, io, app);
    defer identity.deinit();
    if (!std.mem.eql(u8, identity.value.identifier, request.identifier) or !std.mem.eql(u8, identity.value.channel, request.channel) or !std.mem.eql(u8, identity.value.hash, request.base_hash) or
        !std.mem.eql(u8, std.mem.trimEnd(u8, identity.value.baseUrl orelse return error.InvalidUpdateIdentity, "/"), std.mem.trimEnd(u8, request.base_url, "/"))) return error.InvalidUpdateIdentity;
    if (!std.mem.eql(u8, identity.value.updateProxy orelse "", request.proxy orelse "")) return error.InvalidUpdateIdentity;
    if (!std.mem.eql(u8, identity.value.feedName, feed)) return error.InvalidUpdateIdentity;
    if (request.download_base_url) |download_url| {
        try validateManagedDownload(a, identity.value, download_url);
        const id = request.installation_id orelse return error.InvalidInstallationId;
        if (!http.validInstallationId(id)) return error.InvalidInstallationId;
    } else if (request.installation_id != null or identity.value.managed != null) return error.InvalidManagedUpdateIdentity;
    const root_name = std.fs.path.basename(request.channel_root);
    var root_matches = std.mem.eql(u8, root_name, request.channel);
    if (identity.value.name) |name| root_matches = root_matches or (validComponent(name) and std.mem.eql(u8, root_name, name));
    if (identity.value.displayName) |display| {
        const legacy_name = if (std.mem.eql(u8, request.channel, "stable")) try a.dupe(u8, display) else try std.fmt.allocPrint(a, "{s}-{s}", .{ display, request.channel });
        defer a.free(legacy_name);
        root_matches = root_matches or (validComponent(legacy_name) and std.mem.eql(u8, root_name, legacy_name));
    }
    if (!root_matches) return error.InvalidUpdatePath;
    if (builtin.os.tag != .macos) {
        const expected_app = try std.fs.path.join(a, &.{ request.channel_root, "app" });
        defer a.free(expected_app);
        if (!equalPath(expected_app, request.app_bundle_path)) return error.InvalidUpdatePath;
    }
}

fn atomicJson(io: Io, directory: Io.Dir, name: []const u8, value: anytype) !void {
    try requireReplaceableFile(io, directory, name);
    var atomic = try directory.createFileAtomic(io, name, .{ .replace = true, .permissions = permissions(0o600) });
    defer atomic.deinit(io);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try std.json.Stringify.value(value, .{}, &writer.interface);
    try writer.interface.flush();
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn artifactUrl(a: A, base: []const u8, file: []const u8, transaction: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, std.mem.trimEnd(u8, base, "/"));
    try result.append(a, '/');
    const digits = "0123456789ABCDEF";
    for (file) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) try result.append(a, c) else try result.appendSlice(a, &.{ '%', digits[c >> 4], digits[c & 15] });
    }
    try result.appendSlice(a, "?cache=");
    try result.appendSlice(a, transaction);
    return result.toOwnedSlice(a);
}

const Snapshot = struct {
    allocator: A,
    io: Io,
    directory: Io.Dir,
    name: []const u8,
    size: u64,
    storage: union(enum) { disk: patch.FileSource, memory: patch.MemorySource },

    // PatchReader retains this address until deinit; call only after the
    // returned Snapshot has reached its stable place in the patch loop.
    fn source(self: *Snapshot) patch.Source {
        return switch (self.storage) {
            .disk => |*file| file.source(self.size),
            .memory => |*memory| memory.source(),
        };
    }

    fn deinit(self: *Snapshot) void {
        switch (self.storage) {
            .disk => |file| {
                file.file.close(self.io);
                self.directory.deleteFile(self.io, self.name) catch |err|
                    std.debug.print("Could not remove private update snapshot: {s}\n", .{@errorName(err)});
            },
            .memory => |memory| self.allocator.free(memory.bytes),
        }
        self.* = undefined;
    }
};

const Engine = struct {
    allocator: A,
    io: Io,
    request: Request,
    extraction: Io.Dir,
    app_parent: Io.Dir,
    temporary_name: []const u8,
    temporary_path: []const u8,
    staging_name: []const u8,
    staging_path: []const u8,
    snapshot_name: []const u8,
    stage_owned: bool = false,
    download_timeout_ms: u32 = 600_000,
    space_probe: SpaceProbe = snapshot_space.query,

    fn clearStage(self: *Engine) !void {
        if (!self.stage_owned) return;
        const stat = try self.app_parent.statFile(self.io, self.temporary_name, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.InvalidUpdateStage;
        try self.app_parent.deleteTree(self.io, self.temporary_name);
        self.stage_owned = false;
    }
    fn createStage(self: *Engine) !Io.Dir {
        try self.app_parent.createDir(self.io, self.temporary_name, permissions(0o700));
        self.stage_owned = true;
        return self.app_parent.openDir(self.io, self.temporary_name, .{ .follow_symlinks = false });
    }
    fn recipeName(self: *Engine, hash: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}.recipe.json", .{hash});
    }
    fn baseline(self: *Engine) !archive.Owned {
        const name = try self.recipeName(self.request.base_hash);
        defer self.allocator.free(name);
        if (readFile(self.allocator, self.io, self.extraction, name, archive.max_recipe_bytes)) |bytes| {
            defer self.allocator.free(bytes);
            return archive.parse(self.allocator, bytes);
        } else |err| if (err != error.FileNotFound) return err;
        const old_name = try std.fmt.allocPrint(self.allocator, "{s}.tar", .{self.request.base_hash});
        defer self.allocator.free(old_name);
        const old = try archive.openRegularFile(self.io, self.extraction, old_name);
        defer old.close(self.io);
        return archive.index(self.allocator, self.io, old);
    }
    fn snapshot(self: *Engine, record: archive.Recipe, root_path: []const u8, next_size: u64) !Snapshot {
        if (record.archive_size > max_archive_bytes or next_size > max_archive_bytes) return error.UpdateArchiveTooLarge;
        if (!try self.preferMemory(record.archive_size, next_size)) {
            return self.diskSnapshot(record, root_path) catch |err| switch (err) {
                error.NoSpaceLeft, error.DiskQuota => self.memorySnapshot(record, root_path),
                else => return err,
            };
        }
        return self.memorySnapshot(record, root_path);
    }
    fn preferMemory(self: *Engine, size: u64, next_size: u64) !bool {
        const available = try self.space_probe(self.io, self.extraction) orelse return false;
        const destination = try self.space_probe(self.io, self.app_parent);
        const distinct_volumes = available.volume_id != null and destination != null and
            destination.?.volume_id != null and available.volume_id.? != destination.?.volume_id.?;
        // The patch is already downloaded, so the probe includes its actual
        // occupancy. Unknown volume identities conservatively share a budget.
        // This is advisory: concurrent writes and filesystem overhead can still
        // exhaust space, and actual snapshot ENOSPC has its own RAM fallback.
        const reserve: u64 = if (distinct_volumes) 0 else @max(size, next_size) + snapshot_headroom;
        return available.available_bytes < size + reserve;
    }
    fn memorySnapshot(self: *Engine, record: archive.Recipe, root_path: []const u8) !Snapshot {
        const size = std.math.cast(usize, record.archive_size) orelse return error.UpdateArchiveTooLarge;
        const bytes = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(bytes);
        var output: Io.Writer = .fixed(bytes);
        var root = try Io.Dir.openDirAbsolute(self.io, root_path, .{ .follow_symlinks = false });
        defer root.close(self.io);
        try archive.reconstruct(self.allocator, self.io, record, root, &output);
        if (output.end != size) return error.ArchiveSizeMismatch;
        return .{ .allocator = self.allocator, .io = self.io, .directory = self.extraction, .name = self.snapshot_name, .size = record.archive_size, .storage = .{ .memory = .{ .bytes = bytes } } };
    }
    fn diskSnapshot(self: *Engine, record: archive.Recipe, root_path: []const u8) !Snapshot {
        const file = try self.extraction.createFile(self.io, self.snapshot_name, .{
            .read = true,
            .exclusive = true,
            .permissions = permissions(0o600),
        });
        self.writeDiskSnapshot(file, record, root_path) catch |err| {
            // Windows requires closing before unlink. Remove all partial data
            // before a space error can retry the exact reconstruction in RAM.
            file.close(self.io);
            try self.extraction.deleteFile(self.io, self.snapshot_name);
            return err;
        };
        return .{ .allocator = self.allocator, .io = self.io, .directory = self.extraction, .name = self.snapshot_name, .size = record.archive_size, .storage = .{ .disk = .{ .io = self.io, .file = file } } };
    }
    fn writeDiskSnapshot(self: *Engine, file: Io.File, record: archive.Recipe, root_path: []const u8) !void {
        var root = try Io.Dir.openDirAbsolute(self.io, root_path, .{ .follow_symlinks = false });
        defer root.close(self.io);
        var buffer: [64 * 1024]u8 = undefined;
        var output = file.writerStreaming(self.io, &buffer);
        archive.reconstruct(self.allocator, self.io, record, root, &output.interface) catch |err|
            return if (err == error.WriteFailed) output.err orelse err else err;
        output.interface.flush() catch |err| return output.err orelse err;
        try file.sync(self.io);
        if ((try file.stat(self.io)).size != record.archive_size) return error.ArchiveSizeMismatch;
    }
    fn migrateBaseline(self: *Engine, record: archive.Recipe) !void {
        const name = try self.recipeName(self.request.base_hash);
        defer self.allocator.free(name);
        try atomicJson(self.io, self.extraction, name, record);
        const old_name = try std.fmt.allocPrint(self.allocator, "{s}.tar", .{self.request.base_hash});
        defer self.allocator.free(old_name);
        try requireReplaceableFile(self.io, self.extraction, old_name);
        self.extraction.deleteFile(self.io, old_name) catch |err| if (err != error.FileNotFound) return err;
    }
    fn stageIdentity(self: *Engine, record: archive.Recipe) !std.json.Parsed(Identity) {
        return self.stageIdentityAt(record, self.temporary_name, .identity);
    }
    fn stageIdentityAt(self: *Engine, record: archive.Recipe, stage_name: []const u8, verify: enum { identity, layout, full }) !std.json.Parsed(Identity) {
        var stage = try self.app_parent.openDir(self.io, stage_name, .{ .follow_symlinks = false, .iterate = true });
        defer stage.close(self.io);
        var iterator = stage.iterate();
        const only = try iterator.next(self.io) orelse return error.InvalidUpdateStage;
        if (only.kind != .directory or !std.mem.eql(u8, only.name, record.root) or try iterator.next(self.io) != null) return error.InvalidUpdateStage;
        var root = try stage.openDir(self.io, record.root, .{ .follow_symlinks = false, .iterate = verify != .identity });
        defer root.close(self.io);
        switch (verify) {
            .identity => {},
            .layout => try archive.verifyExtractedLayout(self.allocator, self.io, record, root),
            .full => try archive.verifyTree(self.allocator, self.io, record, root),
        }
        var identity = try readIdentity(self.allocator, self.io, root);
        errdefer identity.deinit();
        if (!std.mem.eql(u8, identity.value.feedName, self.request.feed_name orelse "") or !std.mem.eql(u8, identity.value.identifier, self.request.identifier) or !std.mem.eql(u8, identity.value.channel, self.request.channel) or !validHash(identity.value.hash) or !validVersion(identity.value.version)) return error.InvalidUpdateIdentity;
        const launcher = try archive.openRegularFile(self.io, root, if (builtin.os.tag == .macos) "Contents/MacOS/launcher" else if (builtin.os.tag == .windows) "bin/launcher.exe" else "bin/launcher");
        launcher.close(self.io);
        return identity;
    }
    fn prepared(self: *Engine, a: A) !Prepared {
        const recipe_name = try std.fmt.allocPrint(a, "{s}.recipe.json", .{self.request.hash});
        const file = try archive.openRegularFile(self.io, self.extraction, recipe_name);
        defer file.close(self.io);
        const recipe_size = (try file.stat(self.io)).size;
        if (recipe_size > archive.max_recipe_bytes) return error.RecipeTooLarge;
        const digest = try archive.hashFile(self.io, file, recipe_size);
        return .{
            .identifier = self.request.identifier,
            .channel = self.request.channel,
            .platform = self.request.platform,
            .arch = self.request.arch,
            .version = self.request.version,
            .hash = self.request.hash,
            .staging_path = self.staging_path,
            .recipe_path = try std.fs.path.join(a, &.{ self.request.channel_root, "self-extraction", recipe_name }),
            .recipe_sha256 = try a.dupe(u8, &digest),
            .artifact_file = self.request.artifact_file,
        };
    }
    fn reuseOrphan(self: *Engine) !bool {
        const stat = self.app_parent.statFile(self.io, self.staging_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if (stat.kind != .directory) return error.InvalidOrphanedUpdateStage;
        const name = try self.recipeName(self.request.hash);
        defer self.allocator.free(name);
        const bytes = try readFile(self.allocator, self.io, self.extraction, name, archive.max_recipe_bytes);
        defer self.allocator.free(bytes);
        if (readFile(self.allocator, self.io, self.extraction, prepared_name, 64 * 1024)) |prepared_bytes| {
            defer self.allocator.free(prepared_bytes);
            const schema = try std.json.parseFromSlice(struct { schema_version: u32 }, self.allocator, prepared_bytes, .{ .ignore_unknown_fields = true });
            defer schema.deinit();
            if (schema.value.schema_version == 2) {
                const saved = try std.json.parseFromSlice(Prepared, self.allocator, prepared_bytes, .{});
                defer saved.deinit();
                if (std.mem.eql(u8, saved.value.hash, self.request.hash)) {
                    if (!archive.isDigest(saved.value.recipe_sha256)) return error.InvalidPreparedUpdate;
                    const digest = sha256(bytes);
                    if (!std.mem.eql(u8, &digest, saved.value.recipe_sha256)) return error.PreparedRecipeHashMismatch;
                }
            }
        } else |err| if (err != error.FileNotFound) return err;
        var record = try archive.parse(self.allocator, bytes);
        defer record.deinit();
        var identity = try self.stageIdentityAt(record.value, self.staging_name, .full);
        defer identity.deinit();
        try self.validateFinal(record.value, identity.value);
        return true;
    }
    fn pruneSupersededStage(self: *Engine) !void {
        const a = self.allocator;
        const bytes = readFile(a, self.io, self.extraction, prepared_name, 64 * 1024) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer a.free(bytes);
        // Legacy prepared archives are pruned only after replacement is ready.
        var document = std.json.parseFromSlice(Prepared, a, bytes, .{}) catch return;
        defer document.deinit();
        const old = document.value;
        if (old.schema_version != 2 or !validHash(old.hash) or std.mem.eql(u8, old.hash, self.request.base_hash) or std.mem.eql(u8, old.hash, self.request.hash)) return;
        if (!std.mem.eql(u8, old.identifier, self.request.identifier) or !std.mem.eql(u8, old.channel, self.request.channel) or !std.mem.eql(u8, old.platform, self.request.platform) or !std.mem.eql(u8, old.arch, self.request.arch)) return error.InvalidPreparedUpdate;
        const stage_name = try std.fmt.allocPrint(a, "{s}.prepared-{s}", .{ std.fs.path.basename(self.request.app_bundle_path), old.hash });
        defer a.free(stage_name);
        const expected_stage = try std.fs.path.join(a, &.{ std.fs.path.dirname(self.request.app_bundle_path).?, stage_name });
        defer a.free(expected_stage);
        const recipe_name = try self.recipeName(old.hash);
        defer a.free(recipe_name);
        const expected_recipe = try std.fs.path.join(a, &.{ self.request.channel_root, "self-extraction", recipe_name });
        defer a.free(expected_recipe);
        if (!equalPath(old.staging_path, expected_stage) or !equalPath(old.recipe_path, expected_recipe)) return error.InvalidPreparedUpdate;
        const recipe_bytes = try readFile(a, self.io, self.extraction, recipe_name, archive.max_recipe_bytes);
        defer a.free(recipe_bytes);
        if (!archive.isDigest(old.recipe_sha256)) return error.InvalidPreparedUpdate;
        const digest = sha256(recipe_bytes);
        if (!std.mem.eql(u8, &digest, old.recipe_sha256)) return error.PreparedRecipeHashMismatch;
        var recipe = try archive.parse(a, recipe_bytes);
        defer recipe.deinit();
        _ = self.app_parent.statFile(self.io, stage_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                // A failed apply removes its private stage even when it keeps
                // the prepared record. Retire only this validated pointer;
                // missing files inside a surviving stage still fail below.
                // Remove the pointer first so interruption cannot leave it
                // referencing a recipe that this cleanup already deleted.
                try self.extraction.deleteFile(self.io, prepared_name);
                try self.extraction.deleteFile(self.io, recipe_name);
                return;
            },
            else => return err,
        };
        var identity = try self.stageIdentityAt(recipe.value, stage_name, .full);
        defer identity.deinit();
        if (!std.mem.eql(u8, identity.value.hash, old.hash) or !std.mem.eql(u8, identity.value.version, old.version)) return error.InvalidPreparedUpdate;
        try self.app_parent.deleteTree(self.io, stage_name);
        try self.extraction.deleteFile(self.io, prepared_name);
        try self.extraction.deleteFile(self.io, recipe_name);
    }
    fn pruneObsoleteArchives(self: *Engine) !void {
        var directory = try self.extraction.openDir(self.io, ".", .{ .iterate = true });
        defer directory.close(self.io);
        var iterator = directory.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".tar")) continue;
            const hash = entry.name[0 .. entry.name.len - 4];
            if (!validHash(hash) or std.mem.eql(u8, hash, self.request.base_hash)) continue;
            try directory.deleteFile(self.io, entry.name);
        }
    }
    fn validateFinal(self: *Engine, record: archive.Recipe, identity: Identity) !void {
        if (!std.mem.eql(u8, identity.hash, self.request.hash) or !std.mem.eql(u8, identity.version, self.request.version)) return error.InvalidUpdateIdentity;
        if (self.request.tar_size) |size| if (size != record.archive_size) return error.ArchiveSizeMismatch;
        if (self.request.tar_sha256) |digest| if (!std.mem.eql(u8, digest, record.archive_sha256)) return error.ArchiveHashMismatch;
    }
    fn patchChain(self: *Engine) !archive.Owned {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Probe for a baseline cheaply. A missing or invalid patch should
        // never require indexing the entire legacy archive.
        const recipe_name = try self.recipeName(self.request.base_hash);
        defer self.allocator.free(recipe_name);
        self.extraction.access(self.io, recipe_name, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            try self.extraction.access(self.io, try std.fmt.allocPrint(a, "{s}.tar", .{self.request.base_hash}), .{});
        };
        var current: ?archive.Owned = null;
        defer if (current) |*record| record.deinit();
        var hash = self.request.base_hash;
        var source_path = self.request.app_bundle_path;
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        defer visited.deinit(a);
        for (0..64) |index| {
            try self.io.checkCancel();
            if (visited.contains(hash)) return error.UpdatePatchCycle;
            try visited.put(a, hash, {});
            const patch_name = try std.fmt.allocPrint(a, ".patch-{s}-{d}.partial", .{ self.request.transaction_id, index });
            const patch_file = try self.extraction.createFile(self.io, patch_name, .{ .read = true, .exclusive = true, .permissions = permissions(0o600) });
            defer self.extraction.deleteFile(self.io, patch_name) catch {};
            defer patch_file.close(self.io);
            const remote_name = try std.fmt.allocPrint(a, "{s}-{s}-{s}{s}{s}-{s}.patch", .{ self.request.channel, self.request.platform, self.request.arch, if (self.request.feed_name == null) "" else "-feed_", self.request.feed_name orelse "", hash });
            const url = try artifactUrl(a, self.request.downloadBaseUrl(), remote_name, self.request.transaction_id);
            try http.download(self.allocator, self.io, url, patch_file, .{ .installation_id = self.request.installation_id, .timeout_ms = self.download_timeout_ms, .proxy = self.request.proxy, .configured_http = self.request.download_base_url == null, .progress = .patch });
            // Network stalls never retain a full baseline in memory. Space
            // selection also accounts for this downloaded patch's actual size.
            const next_size = try patch.outputSize(self.io, patch_file);
            if (next_size > max_archive_bytes) return error.UpdateArchiveTooLarge;
            if (index == 0) current = try self.baseline();
            var old_tar = try self.snapshot(current.?.value, source_path, next_size);
            defer old_tar.deinit();
            if (index == 0) try self.migrateBaseline(current.?.value);
            // The immutable snapshot now owns all source bytes, including for
            // intermediate hops whose extracted stage is about to be removed.
            try self.clearStage();
            var reader: patch.PatchReader = undefined;
            try reader.init(self.allocator, self.io, patch_file, old_tar.source());
            defer reader.deinit();
            if (reader.expectedSize() > max_archive_bytes) return error.UpdateArchiveTooLarge;
            var stage = try self.createStage();
            var next = blk: {
                defer stage.close(self.io);
                break :blk archive.extractReader(self.allocator, self.io, &reader.interface, reader.expectedSize(), stage) catch |err| return reader.err orelse err;
            };
            errdefer next.deinit();
            if (!reader.finished) return error.IncompleteUpdatePatch;
            var identity = try self.stageIdentity(next.value);
            defer identity.deinit();
            if (std.mem.eql(u8, identity.value.hash, self.request.hash)) {
                try self.validateFinal(next.value, identity.value);
                return next;
            }
            hash = try a.dupe(u8, identity.value.hash);
            source_path = try std.fs.path.join(a, &.{ self.temporary_path, next.value.root });
            current.?.deinit();
            current = next;
        }
        return error.UpdatePatchChainTooLong;
    }
    fn fullDownload(self: *Engine) !archive.Owned {
        try self.clearStage();
        var stage = try self.createStage();
        defer stage.close(self.io);
        const Context = struct {
            engine: *Engine,
            stage: Io.Dir,
            result: ?archive.Owned = null,
            fn consume(pointer: *anyopaque, compressed: *Io.Reader) !void {
                const context: *@This() = @ptrCast(@alignCast(pointer));
                const a = context.engine.allocator;
                const zstd = std.compress.zstd;
                const window = try a.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                defer a.free(window);
                var decoder: zstd.Decompress = .init(compressed, window, .{ .verify_checksum = false });
                var limit_buffer: [4096]u8 = undefined;
                var limited = decoder.reader.limited(.limited64(max_archive_bytes + 1), &limit_buffer);
                context.result = archive.extractReader(a, context.engine.io, &limited.interface, context.engine.request.tar_size, context.stage) catch |err| return decoder.err orelse err;
                if (context.result.?.value.archive_size > max_archive_bytes) return error.UpdateArchiveTooLarge;
            }
        };
        var context: Context = .{ .engine = self, .stage = stage };
        errdefer if (context.result) |*record| record.deinit();
        const url = try artifactUrl(self.allocator, self.request.downloadBaseUrl(), self.request.artifact_file, self.request.transaction_id);
        defer self.allocator.free(url);
        try http.fetch(self.allocator, self.io, url, &context, Context.consume, .{ .installation_id = self.request.installation_id, .timeout_ms = self.download_timeout_ms, .proxy = self.request.proxy, .configured_http = self.request.download_base_url == null, .progress = .full });
        var identity = try self.stageIdentity(context.result.?.value);
        defer identity.deinit();
        try self.validateFinal(context.result.?.value, identity.value);
        return context.result.?;
    }
};

pub fn run(allocator: A, io: Io, environ_map: *const std.process.Environ.Map, request_path: []const u8) !void {
    return runWithDownloadTimeout(allocator, io, environ_map, request_path, 600_000);
}

// A private parameter keeps short regression deadlines out of the on-disk
// request protocol and the application environment.
fn runWithDownloadTimeout(allocator: A, io: Io, environ_map: *const std.process.Environ.Map, request_path: []const u8, timeout_ms: u32) !void {
    return runConfigured(allocator, io, environ_map, request_path, timeout_ms, snapshot_space.query);
}

fn runConfigured(allocator: A, io: Io, environ_map: *const std.process.Environ.Map, request_path: []const u8, timeout_ms: u32, space_probe: SpaceProbe) !void {
    try requireCanonical(allocator, request_path);
    var request_parent = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(request_path) orelse return error.InvalidUpdatePath, .{ .follow_symlinks = false });
    defer request_parent.close(io);
    const contents = try readFile(allocator, io, request_parent, std.fs.path.basename(request_path), 64 * 1024);
    defer allocator.free(contents);
    var document = try std.json.parseFromSlice(Request, allocator, contents, .{});
    defer document.deinit();
    const request = document.value;
    try validateRequest(allocator, io, environ_map, request_path, request);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try Io.Dir.openDirAbsolute(io, request.channel_root, .{ .follow_symlinks = false });
    defer root.close(io);
    const prepare_lock = try acquirePrepareLock(io, root);
    defer prepare_lock.close(io);
    root.createDir(io, "self-extraction", permissions(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    var extraction = try root.openDir(io, "self-extraction", .{ .follow_symlinks = false });
    defer extraction.close(io);
    try pruneInterruptedArtifacts(allocator, io, extraction);
    const app_parent_path = std.fs.path.dirname(request.app_bundle_path) orelse return error.InvalidUpdatePath;
    var parent = try Io.Dir.openDirAbsolute(io, app_parent_path, .{ .follow_symlinks = false });
    defer parent.close(io);
    const app_name = std.fs.path.basename(request.app_bundle_path);
    try pruneInterruptedStages(allocator, io, parent, app_name);
    const temporary_name = try std.fmt.allocPrint(a, "{s}.prepare-{s}", .{ app_name, request.transaction_id });
    const staging_name = try std.fmt.allocPrint(a, "{s}.prepared-{s}", .{ app_name, request.hash });
    try requireAbsent(io, parent, temporary_name);
    var engine: Engine = .{
        .allocator = allocator,
        .io = io,
        .request = request,
        .extraction = extraction,
        .app_parent = parent,
        .temporary_name = temporary_name,
        .temporary_path = try std.fs.path.join(a, &.{ app_parent_path, temporary_name }),
        .staging_name = staging_name,
        .staging_path = try std.fs.path.join(a, &.{ app_parent_path, staging_name }),
        .snapshot_name = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ snapshot_prefix, request.transaction_id, snapshot_suffix }),
        .download_timeout_ms = timeout_ms,
        .space_probe = space_probe,
    };
    defer engine.clearStage() catch {};
    try engine.pruneSupersededStage();
    if (try engine.reuseOrphan()) {
        try atomicJson(io, extraction, prepared_name, try engine.prepared(a));
        engine.pruneObsoleteArchives() catch |err| std.debug.print("Could not remove obsolete update archives: {s}\n", .{@errorName(err)});
        return;
    }
    var record = engine.patchChain() catch |err| blk: {
        if (err == error.Canceled) return err;
        std.debug.print("Delta preparation unavailable ({s}); streaming the full update.\n", .{@errorName(err)});
        break :blk try engine.fullDownload();
    };
    defer record.deinit();
    var final_identity = try engine.stageIdentityAt(record.value, temporary_name, .layout);
    defer final_identity.deinit();
    try engine.validateFinal(record.value, final_identity.value);
    const recipe_name = try std.fmt.allocPrint(a, "{s}.recipe.json", .{request.hash});
    try atomicJson(io, extraction, recipe_name, record.value);
    try parent.renamePreserve(temporary_name, parent, staging_name, io);
    engine.stage_owned = false;
    var published = false;
    defer if (!published) parent.deleteTree(io, staging_name) catch {};
    try atomicJson(io, extraction, prepared_name, try engine.prepared(a));
    published = true;
    engine.pruneObsoleteArchives() catch |err| std.debug.print("Could not remove obsolete update archives: {s}\n", .{@errorName(err)});
}

test "prepare update URL encoding preserves artifact as one segment" {
    const a = std.testing.allocator;
    const url = try artifactUrl(a, "https://example.test/releases/", "stable-macos-arm64-My App.tar.zst", "abc");
    defer a.free(url);
    try std.testing.expectEqualStrings("https://example.test/releases/stable-macos-arm64-My%20App.tar.zst?cache=abc", url);
}

test "prepare update paths reject traversal and noncanonical absolutes" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidUpdatePath, requireCanonical(a, "relative/request.json"));
    if (builtin.os.tag != .windows) try std.testing.expectError(error.InvalidUpdatePath, requireCanonical(a, "/tmp/../tmp/request.json"));
    for ([_][]const u8{ "../escape", "/absolute", "CON", "file.", "foo/bar", "bad\\name" }) |name| try std.testing.expect(!validComponent(name));
}

test "prepare update refuses a missing request before creating state" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const request_path = try std.fs.path.join(a, &.{ root, "missing.json" });
    defer a.free(request_path);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try std.testing.expectError(error.FileNotFound, run(a, io, &env, request_path));
}

fn testTarEntry(writer: *Io.Writer, name: []const u8, kind: u8, data: []const u8) !void {
    return testTarEntryWithPrefix(writer, name, "", kind, data);
}

fn testTarEntryWithPrefix(writer: *Io.Writer, name: []const u8, prefix: []const u8, kind: u8, data: []const u8) !void {
    if (name.len > 100 or prefix.len > 155) return error.TestPathTooLong;
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    @memcpy(header[100..108], "0000755\x00");
    @memcpy(header[108..116], "0000000\x00");
    @memcpy(header[116..124], "0000000\x00");
    _ = try std.fmt.bufPrint(header[124..135], "{o:0>11}", .{data.len});
    @memcpy(header[136..148], "00000000000\x00");
    @memset(header[148..156], ' ');
    header[156] = kind;
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    @memcpy(header[345..][0..prefix.len], prefix);
    var checksum: u32 = 0;
    for (header) |byte| checksum += byte;
    _ = try std.fmt.bufPrint(header[148..154], "{o:0>6}", .{checksum});
    header[154] = 0;
    header[155] = ' ';
    try writer.writeAll(&header);
    try writer.writeAll(data);
    try writer.splatByteAll(0, (512 - data.len % 512) % 512);
}

fn testTar(a: A, root: []const u8, identity: Identity) ![]u8 {
    return testTarWithMetadataPrefix(a, root, identity, false);
}

fn testTarWithMetadataPrefix(a: A, root: []const u8, identity: Identity, metadata_prefix: bool) ![]u8 {
    var writer: Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    try testTarEntry(&writer.writer, root, '5', "");
    const resources = if (builtin.os.tag == .macos) "Contents/Resources" else "Resources";
    const binary = if (builtin.os.tag == .macos) "Contents/MacOS" else "bin";
    if (builtin.os.tag == .macos) try testTarEntry(&writer.writer, try std.fmt.allocPrint(a, "{s}/Contents", .{root}), '5', "");
    try testTarEntry(&writer.writer, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, resources }), '5', "");
    try testTarEntry(&writer.writer, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, binary }), '5', "");
    const json = try std.json.Stringify.valueAlloc(a, identity, .{});
    if (metadata_prefix) {
        try testTarEntryWithPrefix(&writer.writer, "version.json", try std.fmt.allocPrint(a, "{s}/{s}", .{ root, resources }), '0', json);
    } else {
        try testTarEntry(&writer.writer, try std.fmt.allocPrint(a, "{s}/{s}/version.json", .{ root, resources }), '0', json);
    }
    try testTarEntry(&writer.writer, try std.fmt.allocPrint(a, "{s}/{s}/launcher{s}", .{ root, binary, if (builtin.os.tag == .windows) ".exe" else "" }), '0', "launcher fixture bytes");
    try writer.writer.splatByteAll(0, 1024);
    return writer.toOwnedSlice();
}

fn testZstd(a: A, bytes: []const u8) ![]u8 {
    var writer: Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    try writer.writer.writeAll("\x28\xb5\x2f\xfd\x00\x38");
    var position: usize = 0;
    while (true) {
        const count = @min(bytes.len - position, std.compress.zstd.block_size_max);
        const last: u24 = @intFromBool(position + count == bytes.len);
        try writer.writer.writeInt(u24, @as(u24, @intCast(count)) << 3 | last, .little);
        try writer.writer.writeAll(bytes[position..][0..count]);
        position += count;
        if (last != 0) break;
    }
    return writer.toOwnedSlice();
}

fn testLiteralPatch(a: A, target_tar: []const u8) ![]u8 {
    var control: [24]u8 = @splat(0);
    std.mem.writeInt(u64, control[8..16], target_tar.len, .little);
    const control_frame = try testZstd(a, &control);
    const diff_frame = try testZstd(a, "");
    const extra_frame = try testZstd(a, target_tar);
    var header: [32]u8 = @splat(0);
    @memcpy(header[0..8], "TRDIFF10");
    std.mem.writeInt(u64, header[8..16], control_frame.len, .little);
    std.mem.writeInt(u64, header[16..24], diff_frame.len, .little);
    std.mem.writeInt(u64, header[24..32], target_tar.len, .little);
    return std.mem.concat(a, u8, &.{ &header, control_frame, diff_frame, extra_frame });
}

/// Both records read real old bytes; the first seeks backwards before the
/// second. A literal-only patch would never exercise a disk snapshot reader.
fn testDiffPatch(a: A, old: []const u8, target: []const u8) ![]u8 {
    const split = @min(@as(usize, 512), target.len);
    var control: [48]u8 = @splat(0);
    std.mem.writeInt(u64, control[0..8], split, .little);
    std.mem.writeInt(u64, control[16..24], split, .little);
    control[23] |= 0x80;
    std.mem.writeInt(u64, control[24..32], target.len - split, .little);
    const differences = try a.alloc(u8, target.len);
    defer a.free(differences);
    for (target, 0..) |byte, index| {
        const old_index = if (index < split) index else index - split;
        differences[index] = byte -% (if (old_index < old.len) old[old_index] else @as(u8, 0));
    }
    const control_frame = try testZstd(a, &control);
    const diff_frame = try testZstd(a, differences);
    const extra_frame = try testZstd(a, "");
    var header: [32]u8 = @splat(0);
    @memcpy(header[0..8], "TRDIFF10");
    std.mem.writeInt(u64, header[8..16], control_frame.len, .little);
    std.mem.writeInt(u64, header[16..24], diff_frame.len, .little);
    std.mem.writeInt(u64, header[24..32], target.len, .little);
    return std.mem.concat(a, u8, &.{ &header, control_frame, diff_frame, extra_frame });
}

const TestServer = struct {
    listener: Io.net.Server,
    responses: []const Response = &.{},
    closed: bool = false,
    installation_id: ?[]const u8 = null,
    const Response = struct { path: []const u8, body: []const u8, code: u16 = 200, stall_until_disconnect: bool = false };

    fn init() !TestServer {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(std.testing.io, .{}) };
    }
    fn deinit(self: *TestServer) void {
        if (!self.closed) self.listener.deinit(std.testing.io);
        self.closed = true;
    }
    fn baseUrl(self: *TestServer, a: A) ![]u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
    }
    fn serve(self: *TestServer) !void {
        const io = std.testing.io;
        for (self.responses) |response| {
            const connection = try self.listener.accept(io);
            defer connection.close(io);
            var buffer: [4096]u8 = undefined;
            var reader = connection.reader(io, &buffer);
            const line = try reader.interface.takeDelimiterInclusive('\n');
            var parts = std.mem.splitScalar(u8, line, ' ');
            try std.testing.expectEqualStrings("GET", parts.next().?);
            const target = parts.next().?;
            const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
            try std.testing.expectEqualStrings(response.path, path);
            var id_seen = false;
            while (true) {
                const header = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, header, "\r\n")) break;
                const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(header[0..colon], "X-Electrobun-Installation-Id")) continue;
                try std.testing.expect(!id_seen);
                id_seen = true;
                try std.testing.expectEqualStrings(self.installation_id orelse return error.UnexpectedInstallationHeader, std.mem.trim(u8, header[colon + 1 ..], " \r\n"));
            }
            try std.testing.expectEqual(self.installation_id != null, id_seen);
            if (response.stall_until_disconnect) {
                // The next request is accepted only after the timed-out
                // transfer has really closed its connection.
                if (reader.interface.takeByte()) |_| return error.UnexpectedRequestBody else |err| switch (err) {
                    error.EndOfStream => {},
                    error.ReadFailed => switch (reader.err.?) {
                        error.ConnectionResetByPeer => {},
                        else => return reader.err.?,
                    },
                }
                continue;
            }
            var output_buffer: [4096]u8 = undefined;
            var writer = connection.writer(io, &output_buffer);
            try writer.interface.print("HTTP/1.1 {d} Response\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ response.code, response.body.len });
            try writer.interface.writeAll(response.body);
            try writer.interface.flush();
        }
    }

    fn serveAndClose(self: *TestServer) !void {
        // An unexpected extra request must fail on the closed listener, rather
        // than wait indefinitely after this fixture's response budget is used.
        defer self.deinit();
        try self.serve();
    }
};

const TestFixture = struct {
    arena: *std.heap.ArenaAllocator,
    temporary: std.testing.TmpDir,
    environment: std.process.Environ.Map,
    request: Request,
    request_path: []const u8,
    old_tar: []const u8,
    new_tar: []const u8,
    stage_path: []const u8,
    extraction_path: []const u8,
    root_name: []const u8,

    fn init(base_url: []const u8) !TestFixture {
        return initWithManaged(base_url, null);
    }

    fn initWithManaged(base_url: []const u8, managed: ?ManagedIdentity) !TestFixture {
        const io = std.testing.io;
        // The environment and nested recipe allocators retain this address.
        // Keep one arena owner while constructing and returning the fixture;
        // copying its state before later allocations can orphan grown buffers.
        const arena = try std.testing.allocator.create(std.heap.ArenaAllocator);
        errdefer std.testing.allocator.destroy(arena);
        arena.* = .init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var temporary = std.testing.tmpDir(.{});
        errdefer temporary.cleanup();
        const home = try temporary.dir.realPathFileAlloc(io, ".", a);
        var env: std.process.Environ.Map = .init(a);
        try env.put("HOME", home);
        try env.put("USERPROFILE", home);
        const data_root = try std.fs.path.join(a, &.{ home, "data" });
        try env.put("XDG_DATA_HOME", data_root);
        try env.put("LOCALAPPDATA", data_root);
        const identifier = "dev.example.prepare";
        const channel_root = try std.fs.path.join(a, &.{ try identifierRoot(a, &env, identifier), "stable" });
        const extraction_path = try std.fs.path.join(a, &.{ channel_root, "self-extraction" });
        try Io.Dir.cwd().createDirPath(io, extraction_path);
        const parent_path = if (builtin.os.tag == .macos) try std.fs.path.join(a, &.{ home, "Installed" }) else channel_root;
        try Io.Dir.cwd().createDirPath(io, parent_path);
        const root_name = if (builtin.os.tag == .macos) "Test.app" else "app";
        const installed_path = try std.fs.path.join(a, &.{ parent_path, root_name });
        const old_tar = try testTar(a, root_name, .{ .identifier = identifier, .channel = "stable", .version = "1.0.0", .hash = "base123", .name = "Test", .displayName = "Test", .baseUrl = base_url, .managed = managed });
        const new_tar = try testTar(a, root_name, .{ .identifier = identifier, .channel = "stable", .version = "2.0.0", .hash = "next123", .name = "Test", .displayName = "Test", .baseUrl = base_url, .managed = managed });
        var parent = try Io.Dir.openDirAbsolute(io, parent_path, .{});
        defer parent.close(io);
        var source: Io.Reader = .fixed(old_tar);
        var initial_recipe = try archive.extractReader(a, io, &source, old_tar.len, parent);
        defer initial_recipe.deinit();
        var next_source: Io.Reader = .fixed(new_tar);
        var next_recipe = try archive.indexReader(a, &next_source, new_tar.len, null);
        defer next_recipe.deinit();
        var extraction = try Io.Dir.openDirAbsolute(io, extraction_path, .{});
        defer extraction.close(io);
        try extraction.writeFile(io, .{ .sub_path = "base123.tar", .data = old_tar });
        const transaction = "0123456789abcdef0123456789abcdef";
        const request: Request = .{
            .schema_version = 1,
            .transaction_id = transaction,
            .identifier = identifier,
            .channel = "stable",
            .platform = nativePlatform(),
            .arch = nativeArch(),
            .version = "2.0.0",
            .hash = "next123",
            .base_hash = "base123",
            .base_url = try a.dupe(u8, base_url),
            .installation_id = if (managed != null) test_installation_id else null,
            .artifact_file = try std.fmt.allocPrint(a, "stable-{s}-{s}-Test.tar.zst", .{ nativePlatform(), nativeArch() }),
            .channel_root = channel_root,
            .app_bundle_path = installed_path,
            .tar_size = new_tar.len,
            .tar_sha256 = try a.dupe(u8, next_recipe.value.archive_sha256),
        };
        var fixture: TestFixture = .{
            .arena = arena,
            .temporary = temporary,
            .environment = env,
            .request = request,
            .request_path = try std.fs.path.join(a, &.{ channel_root, try std.fmt.allocPrint(a, ".electrobun-prepare-{s}.json", .{transaction}) }),
            .old_tar = old_tar,
            .new_tar = new_tar,
            .stage_path = try std.fmt.allocPrint(a, "{s}.prepared-next123", .{installed_path}),
            .extraction_path = extraction_path,
            .root_name = root_name,
        };
        try fixture.writeRequest();
        return fixture;
    }
    fn deinit(self: *TestFixture) void {
        self.temporary.cleanup();
        self.arena.deinit();
        std.testing.allocator.destroy(self.arena);
    }
    fn writeRequest(self: *TestFixture) !void {
        const a = self.arena.allocator();
        const json = try std.json.Stringify.valueAlloc(a, self.request, .{});
        try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = self.request_path, .data = json });
    }
    fn addPayload(self: *TestFixture, size: usize) !void {
        const a = self.arena.allocator();
        const bytes = try a.alloc(u8, size);
        @memset(bytes, 0x79);
        var entry: Io.Writer.Allocating = .init(a);
        defer entry.deinit();
        try testTarEntry(&entry.writer, try std.fmt.allocPrint(a, "{s}/payload", .{self.root_name}), '0', bytes);
        const trailer: [1024]u8 = @splat(0);
        self.old_tar = try std.mem.concat(a, u8, &.{ self.old_tar[0 .. self.old_tar.len - 1024], entry.written(), &trailer });
        self.new_tar = try std.mem.concat(a, u8, &.{ self.new_tar[0 .. self.new_tar.len - 1024], entry.written(), &trailer });
        try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ self.request.app_bundle_path, "payload" }), .data = bytes });
        try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ self.extraction_path, "base123.tar" }), .data = self.old_tar });
        self.request.tar_size = self.new_tar.len;
        self.request.tar_sha256 = try a.dupe(u8, &sha256(self.new_tar));
        try self.writeRequest();
    }
    fn expectPrepared(self: *TestFixture) !void {
        const a = self.arena.allocator();
        const io = std.testing.io;
        var extraction = try Io.Dir.openDirAbsolute(io, self.extraction_path, .{});
        defer extraction.close(io);
        const json = try readFile(a, io, extraction, prepared_name, 64 * 1024);
        const prepared = try std.json.parseFromSlice(Prepared, a, json, .{});
        try std.testing.expectEqual(@as(u32, 2), prepared.value.schema_version);
        try std.testing.expectEqualStrings(self.stage_path, prepared.value.staging_path);
        try std.testing.expectEqualStrings(self.request.hash, prepared.value.hash);
        try std.testing.expectEqualStrings(self.request.version, prepared.value.version);
        const recipe_bytes = try readFile(a, io, extraction, try std.fmt.allocPrint(a, "{s}.recipe.json", .{self.request.hash}), archive.max_recipe_bytes);
        try std.testing.expectEqualStrings(&sha256(recipe_bytes), prepared.value.recipe_sha256);
        var record = try archive.parse(a, recipe_bytes);
        defer record.deinit();
        try std.testing.expectEqualStrings(&sha256(self.new_tar), record.value.archive_sha256);
        var root = try Io.Dir.openDirAbsolute(io, try std.fs.path.join(a, &.{ self.stage_path, self.root_name }), .{});
        defer root.close(io);
        var output: Io.Writer.Allocating = .init(a);
        try archive.reconstruct(a, io, record.value, root, &output.writer);
        try std.testing.expectEqualSlices(u8, self.new_tar, output.written());
        var installed = try Io.Dir.openDirAbsolute(io, self.request.app_bundle_path, .{});
        defer installed.close(io);
        var identity = try readIdentity(a, io, installed);
        defer identity.deinit();
        try std.testing.expectEqualStrings("base123", identity.value.hash);
        try std.testing.expectError(error.FileNotFound, extraction.access(io, try std.fmt.allocPrint(a, "{s}.tar", .{self.request.hash}), .{}));
    }

    fn expectNoIntermediateArtifacts(self: *TestFixture, baseline: enum { recipe, legacy_tar }) !void {
        const a = self.arena.allocator();
        const io = std.testing.io;
        const app_name = std.fs.path.basename(self.request.app_bundle_path);
        const temporary_prefix = try std.fmt.allocPrint(a, "{s}.prepare-", .{app_name});
        const prepared_prefix = try std.fmt.allocPrint(a, "{s}.prepared-", .{app_name});
        var parent = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(self.request.app_bundle_path).?, .{ .iterate = true });
        defer parent.close(io);
        var siblings = parent.iterate();
        while (try siblings.next(io)) |entry| {
            try std.testing.expect(!std.mem.startsWith(u8, entry.name, temporary_prefix));
            if (std.mem.startsWith(u8, entry.name, prepared_prefix)) {
                try std.testing.expectEqualStrings(std.fs.path.basename(self.stage_path), entry.name);
            }
        }
        var extraction = try Io.Dir.openDirAbsolute(io, self.extraction_path, .{ .iterate = true });
        defer extraction.close(io);
        const baseline_name = try std.fmt.allocPrint(a, "{s}{s}", .{ self.request.base_hash, if (baseline == .recipe) ".recipe.json" else ".tar" });
        const final_recipe = try std.fmt.allocPrint(a, "{s}.recipe.json", .{self.request.hash});
        var artifacts = extraction.iterate();
        var count: usize = 0;
        while (try artifacts.next(io)) |entry| {
            try std.testing.expectEqual(.file, entry.kind);
            try std.testing.expect(std.mem.eql(u8, entry.name, prepared_name) or
                std.mem.eql(u8, entry.name, baseline_name) or
                std.mem.eql(u8, entry.name, final_recipe));
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 3), count);
        if (baseline == .legacy_tar) try std.testing.expectEqualSlices(u8, self.old_tar, try readFile(a, io, extraction, baseline_name, self.old_tar.len));
    }
};

test "native preparation migrates legacy tar, streams patch, and recovers published orphan without network" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const abandoned = try std.fmt.allocPrint(arena, "{s}.prepare-ffffffffffffffffffffffffffffffff", .{fixture.request.app_bundle_path});
    const same_transaction = try std.fmt.allocPrint(arena, "{s}.prepare-{s}", .{ fixture.request.app_bundle_path, fixture.request.transaction_id });
    const unrelated = try std.fmt.allocPrint(arena, "{s}.prepare-user-backup", .{fixture.request.app_bundle_path});
    for ([_][]const u8{ abandoned, same_transaction, unrelated }) |path| {
        try Io.Dir.cwd().createDirPath(io, path);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ path, "partial" }), .data = "interrupted extraction" });
    }
    const patch_bytes = try testLiteralPatch(arena, fixture.new_tar);
    server.responses = &.{.{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = patch_bytes }};
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    server.deinit();
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, abandoned, .{}));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, same_transaction, .{}));
    try Io.Dir.cwd().access(io, unrelated, .{});
    try fixture.expectPrepared();
    var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
    defer extraction.close(io);
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "base123.tar", .{}));
    try extraction.access(io, "base123.recipe.json", .{});
    // Simulate a crash after the complete stage/recipe publish but before the
    // prepared pointer is committed. Recovery must work with the server gone.
    try extraction.deleteFile(io, prepared_name);
    try run(a, io, &fixture.environment, fixture.request_path);
    try fixture.expectPrepared();
    const recipe_bytes = try readFile(arena, io, extraction, "next123.recipe.json", archive.max_recipe_bytes);
    try extraction.writeFile(io, .{ .sub_path = "next123.recipe.json", .data = try std.mem.concat(arena, u8, &.{ recipe_bytes, "\n" }) });
    try std.testing.expectError(error.PreparedRecipeHashMismatch, run(a, io, &fixture.environment, fixture.request_path));
}

test "native preparation falls back from missing patch and rejects wrong full archive digest" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |wrong_digest| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        if (wrong_digest) {
            fixture.request.tar_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
            try fixture.writeRequest();
        }
        // Indexing this before probing the patch would fail before the
        // expected first request and skip straight to the full bundle.
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ fixture.extraction_path, "base123.tar" }), .data = "invalid legacy archive" });
        const compressed = try testZstd(arena, fixture.new_tar);
        server.responses = &.{
            .{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = "missing", .code = 404 },
            .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = compressed },
        };
        var serving = try io.concurrent(TestServer.serve, .{&server});
        defer serving.cancel(io) catch {};
        if (wrong_digest) {
            try std.testing.expectError(error.ArchiveHashMismatch, run(a, io, &fixture.environment, fixture.request_path));
            try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, fixture.stage_path, .{}));
        } else {
            try run(a, io, &fixture.environment, fixture.request_path);
            try fixture.expectPrepared();
        }
        try serving.await(io);
    }
}

test "native preparation closes a stalled patch transfer then verifies the full fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const compressed = try testZstd(arena, fixture.new_tar);
    server.responses = &.{
        .{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = "", .stall_until_disconnect = true },
        .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = compressed },
    };
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    const started = Io.Clock.Timestamp.now(io, .awake);
    try runWithDownloadTimeout(a, io, &fixture.environment, fixture.request_path, 5_000);
    const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed >= 4_500);
    try std.testing.expect(elapsed < 20_000);
    try serving.await(io);
    try fixture.expectPrepared();
    try fixture.expectNoIntermediateArtifacts(.legacy_tar);
}

test "managed preparation uses one flat patch and full-download folder while retaining installed authority" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.initWithManaged("https://updates.example.test/canonical", .{ .appId = "app_test", .apiUrl = base });
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    fixture.request.download_base_url = try std.fmt.allocPrint(arena, "{s}/v1/electrobun/apps/app_test/updates", .{base});
    server.installation_id = test_installation_id;
    try fixture.writeRequest();
    const compressed = try testZstd(arena, fixture.new_tar);
    server.responses = &.{
        .{ .path = try std.fmt.allocPrint(arena, "/v1/electrobun/apps/app_test/updates/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = "missing", .code = 404 },
        .{ .path = try std.fmt.allocPrint(arena, "/v1/electrobun/apps/app_test/updates/{s}", .{fixture.request.artifact_file}), .body = compressed },
    };
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    // A download override must never weaken canonical identity validation.
    fixture.request.base_url = base;
    try fixture.writeRequest();
    try std.testing.expectError(error.InvalidUpdateIdentity, run(a, io, &fixture.environment, fixture.request_path));
}

test "managed download authority is bound to the installed app flat folder" {
    const a = std.testing.allocator;
    const identity: Identity = .{
        .identifier = "dev.example",
        .channel = "stable",
        .version = "1.0",
        .hash = "abc123",
        .managed = .{ .appId = "app_test", .apiUrl = "https://updates.example.test/v1/electrobun/" },
    };
    try validateManagedDownload(a, identity, "https://updates.example.test/v1/electrobun/apps/app_test/updates/");
    for ([_][]const u8{
        "http://updates.example.test/v1/electrobun/apps/app_test/updates",
        "http://127.0.0.1/v1/electrobun/apps/app_test/updates",
        "https://other.example.test/v1/electrobun/apps/app_test/updates",
        "https://updates.example.test:8443/v1/electrobun/apps/app_test/updates",
        "https://updates.example.test/v1/electrobun/apps/other/updates",
        "https://updates.example.test/v1/electrobun/apps/app_test/updates/../updates",
        "https://updates.example.test/v1/electrobun/apps/app_test%2Fother/updates",
        "https://updates.example.test/v1/electrobun/apps/app_test/releases/test/artifacts",
        "https://updates.example.test/v1/electrobun/apps/app_test/updates?candidate=1",
        "https://updates.example.test/v1/electrobun/apps/app_test/updates#fragment",
    }) |url| {
        if (validateManagedDownload(a, identity, url)) |_| return error.TestUnexpectedResult else |_| {}
    }
    var local = identity;
    local.managed = .{ .appId = "app_test", .apiUrl = "http://127.0.0.1:1234" };
    try validateManagedDownload(a, local, "http://127.0.0.1:1234/v1/electrobun/apps/app_test/updates");
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, validateManagedDownload(a, local, "http://127.0.0.1:1235/v1/electrobun/apps/app_test/updates"));
    var fixture = try TestFixture.init("https://updates.example.test/canonical");
    defer fixture.deinit();
    fixture.request.download_base_url = "https://updates.example.test/v1/electrobun/apps/app_test/updates";
    try fixture.writeRequest();
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, run(a, std.testing.io, &fixture.environment, fixture.request_path));
}

test "managed identity without an endpoint is bound to the shared hosted service" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Identity, a,
        \\{"identifier":"dev.example","channel":"stable","version":"1.0","hash":"abc123","managed":{"appId":"app_test"}}
    , .{});
    defer parsed.deinit();
    try validateManagedDownload(a, parsed.value, "https://api.electrobun.dev/v1/electrobun/apps/app_test/updates");
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, validateManagedDownload(a, parsed.value, "https://other.example/v1/electrobun/apps/app_test/updates"));
}

test "managed custom origin is the installed download authority without an API path" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Identity, a,
        \\{"identifier":"dev.example","channel":"stable","version":"1.0","hash":"abc123","managed":{"appId":"app_test","apiUrl":"https://api.electrobun.dev","baseUrl":"https://updates.customer.test/"}}
    , .{});
    defer parsed.deinit();
    for ([_][]const u8{ "https://updates.customer.test", "https://updates.customer.test/", "https://updates.customer.test:443/" }) |url| {
        try validateManagedDownload(a, parsed.value, url);
    }
    for ([_][]const u8{
        "https://api.electrobun.dev/v1/electrobun/apps/app_test/updates",
        "https://updates.customer.test/v1/electrobun/apps/app_test/updates",
        "https://updates.customer.test/updates",
        "https://updates.customer.test//",
        "https://updates.customer.test/../",
        "https://updates.customer.test/%2e%2e/",
        "https://other.customer.test",
        "https://updates.customer.test:8443",
        "https://user:password@updates.customer.test",
        "https://updates.customer.test?app=other",
        "https://updates.customer.test#fragment",
        "http://updates.customer.test",
    }) |url| {
        if (validateManagedDownload(a, parsed.value, url)) |_| return error.TestUnexpectedResult else |_| {}
    }
    var local = parsed.value;
    local.managed.?.baseUrl = "http://127.0.0.1:1234/";
    try validateManagedDownload(a, local, "http://127.0.0.1:1234");
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, validateManagedDownload(a, local, "http://127.0.0.1:1235"));
}

test "managed custom origin rejects invalid installed configuration and app IDs" {
    const a = std.testing.allocator;
    var identity: Identity = .{
        .identifier = "dev.example",
        .channel = "stable",
        .version = "1.0",
        .hash = "abc123",
        .managed = .{ .appId = "app_test", .baseUrl = "https://updates.customer.test" },
    };
    for ([_][]const u8{ "", "https://updates.customer.test/files", "https://updates.customer.test//", "https://updates.customer.test:8443", "https://updates.customer.test?app=other", "https://updates.customer.test#fragment", "https://user@updates.customer.test", "http://updates.customer.test" }) |origin| {
        identity.managed.?.baseUrl = origin;
        if (validateManagedDownload(a, identity, "https://updates.customer.test")) |_| return error.TestUnexpectedResult else |_| {}
    }
    identity.managed.?.baseUrl = "https://updates.customer.test:443/";
    try validateManagedDownload(a, identity, "https://updates.customer.test");
    identity.managed.?.baseUrl = "https://updates.customer.test:8443";
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, validateManagedDownload(a, identity, "https://updates.customer.test:8443"));
    identity.managed.?.baseUrl = "https://updates.customer.test";
    for ([_][]const u8{ "", "../other", "app/other", "app%2fother" }) |id| {
        identity.managed.?.appId = id;
        try std.testing.expectError(error.InvalidManagedUpdateIdentity, validateManagedDownload(a, identity, "https://updates.customer.test"));
    }
}

test "managed preparation requires a valid shared installation ID and static preparation rejects it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var managed = try TestFixture.initWithManaged("https://updates.example.test/canonical", .{ .appId = "app_test", .apiUrl = "https://updates.example.test" });
    defer managed.deinit();
    managed.request.download_base_url = "https://updates.example.test/v1/electrobun/apps/app_test/updates";
    for ([_]?[]const u8{ null, "", "short", "ABCDEF0123456789abcdef0123456789", "abcdef0123456789abcdef0123456789\r\n" }) |id| {
        managed.request.installation_id = id;
        try managed.writeRequest();
        try std.testing.expectError(error.InvalidInstallationId, run(a, io, &managed.environment, managed.request_path));
    }
    var self_hosted = try TestFixture.init("https://updates.example.test/static");
    defer self_hosted.deinit();
    self_hosted.request.installation_id = test_installation_id;
    try self_hosted.writeRequest();
    try std.testing.expectError(error.InvalidManagedUpdateIdentity, run(a, io, &self_hosted.environment, self_hosted.request_path));
}

test "native prepare rejects a symlink request and unmatched integrity metadata" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init("https://example.test/releases");
    defer fixture.deinit();
    fixture.request.tar_size = null;
    try fixture.writeRequest();
    try std.testing.expectError(error.InvalidPrepareRequest, run(a, io, &fixture.environment, fixture.request_path));
    if (builtin.os.tag != .windows) {
        const real = try std.fmt.allocPrint(fixture.arena.allocator(), "{s}.real", .{fixture.request_path});
        try Io.Dir.cwd().rename(fixture.request_path, Io.Dir.cwd(), real, io);
        try Io.Dir.cwd().symLink(io, real, fixture.request_path, .{});
        if (run(a, io, &fixture.environment, fixture.request_path)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "delta preparation adds a sidecar only to the staged application" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();

    const resources = if (builtin.os.tag == .macos) "Contents/Resources" else "Resources";
    const executable = if (builtin.os.tag == .windows) "reader/tool.exe" else "reader/tool";
    const manifest = try std.json.Stringify.valueAlloc(arena, .{
        .schemaVersion = 1,
        .target = try std.fmt.allocPrint(arena, "{s}-{s}", .{ nativePlatform(), nativeArch() }),
        .sidecars = .{ .reader = .{ .runtime = "binary", .executable = executable, .launch = .{ .allowArgs = false, .env = &[_][]const u8{} } } },
    }, .{});
    const path = try std.fmt.allocPrint(arena, "{s}/{s}/sidecars", .{ fixture.root_name, resources });
    var extra: Io.Writer.Allocating = .init(arena);
    try testTarEntry(&extra.writer, path, '5', "");
    try testTarEntry(&extra.writer, try std.fmt.allocPrint(arena, "{s}/reader", .{path}), '5', "");
    try testTarEntry(&extra.writer, try std.fmt.allocPrint(arena, "{s}/sidecars.json", .{path}), '0', manifest);
    try testTarEntry(&extra.writer, try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, executable }), '0', "helper bytes");
    try extra.writer.splatByteAll(0, 1024);
    fixture.new_tar = try std.mem.concat(arena, u8, &.{ fixture.new_tar[0 .. fixture.new_tar.len - 1024], extra.written() });
    fixture.request.tar_size = fixture.new_tar.len;
    fixture.request.tar_sha256 = try arena.dupe(u8, &sha256(fixture.new_tar));
    try fixture.writeRequest();

    server.responses = &.{.{
        .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }),
        .body = try testDiffPatch(arena, fixture.old_tar, fixture.new_tar),
    }};
    var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    const installed = try std.fs.path.join(arena, &.{ fixture.request.app_bundle_path, resources, "sidecars" });
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, installed, .{}));
    var staged = try Io.Dir.openDirAbsolute(io, try std.fs.path.join(arena, &.{ fixture.stage_path, path }), .{});
    defer staged.close(io);
    try std.testing.expectEqualStrings(manifest, try readFile(arena, io, staged, "sidecars.json", 4096));
    try std.testing.expectEqualStrings("helper bytes", try readFile(arena, io, staged, executable, 32));
}

test "native preparation follows patches through an intermediate staged app" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const middle = try testTar(arena, fixture.root_name, .{ .identifier = fixture.request.identifier, .channel = "stable", .version = "1.5.0", .hash = "middle123", .baseUrl = base });
    server.responses = &.{
        .{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = try testLiteralPatch(arena, middle) },
        .{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-middle123.patch", .{ nativePlatform(), nativeArch() }), .body = try testLiteralPatch(arena, fixture.new_tar) },
    };
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try std.fmt.allocPrint(arena, "{s}.prepare-{s}", .{ fixture.request.app_bundle_path, fixture.request.transaction_id }), .{}));
}

test "native preparation identifies version metadata split across USTAR name and prefix" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |full_fallback| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        fixture.new_tar = try testTarWithMetadataPrefix(arena, fixture.root_name, .{
            .identifier = fixture.request.identifier,
            .channel = fixture.request.channel,
            .version = fixture.request.version,
            .hash = fixture.request.hash,
            .baseUrl = base,
        }, true);
        fixture.request.tar_size = fixture.new_tar.len;
        fixture.request.tar_sha256 = try arena.dupe(u8, &sha256(fixture.new_tar));
        try fixture.writeRequest();
        const patch_path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() });
        server.responses = if (full_fallback) &.{
            .{ .path = patch_path, .body = "missing", .code = 404 },
            .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = try testZstd(arena, fixture.new_tar) },
        } else &.{
            .{ .path = patch_path, .body = try testLiteralPatch(arena, fixture.new_tar) },
        };
        var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
        defer serving.cancel(io) catch {};
        try run(a, io, &fixture.environment, fixture.request_path);
        try serving.await(io);
        try fixture.expectPrepared();
        try fixture.expectNoIntermediateArtifacts(if (full_fallback) .legacy_tar else .recipe);
    }
}

test "native preparation follows four patch hops and publishes only the exact final archive" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const hashes = [_][]const u8{ "base123", "middle1", "middle2", "middle3", "next123" };
    var responses: [4]TestServer.Response = undefined;
    for (&responses, 0..) |*response, index| {
        const target = if (index == responses.len - 1) fixture.new_tar else try testTar(arena, fixture.root_name, .{
            .identifier = fixture.request.identifier,
            .channel = fixture.request.channel,
            .version = try std.fmt.allocPrint(arena, "1.{d}.0", .{index + 1}),
            .hash = hashes[index + 1],
            .baseUrl = base,
        });
        response.* = .{
            .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-{s}.patch", .{ nativePlatform(), nativeArch(), hashes[index] }),
            .body = try testLiteralPatch(arena, target),
        };
    }
    server.responses = &responses;
    var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    try fixture.expectNoIntermediateArtifacts(.recipe);
}

test "native preparation falls back to the final full archive when a second or later patch is missing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]usize{ 1, 3 }) |missing_index| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        var responses: [5]TestServer.Response = undefined;
        var hash: []const u8 = fixture.request.base_hash;
        for (responses[0..missing_index], 0..) |*response, index| {
            const next_hash = try std.fmt.allocPrint(arena, "middle{d}", .{index + 1});
            const target = try testTar(arena, fixture.root_name, .{
                .identifier = fixture.request.identifier,
                .channel = fixture.request.channel,
                .version = try std.fmt.allocPrint(arena, "1.{d}.0", .{index + 1}),
                .hash = next_hash,
                .baseUrl = base,
            });
            response.* = .{
                .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-{s}.patch", .{ nativePlatform(), nativeArch(), hash }),
                .body = try testLiteralPatch(arena, target),
            };
            hash = next_hash;
        }
        responses[missing_index] = .{
            .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-{s}.patch", .{ nativePlatform(), nativeArch(), hash }),
            .body = "missing",
            .code = 404,
        };
        responses[missing_index + 1] = .{
            .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}),
            .body = try testZstd(arena, fixture.new_tar),
        };
        server.responses = responses[0 .. missing_index + 2];
        var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
        defer serving.cancel(io) catch {};
        try run(a, io, &fixture.environment, fixture.request_path);
        try serving.await(io);
        try fixture.expectPrepared();
        try fixture.expectNoIntermediateArtifacts(.recipe);
    }
}

test "native preparation bounds self and two-hash patch cycles before full fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |self_cycle| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        const first = if (self_cycle) fixture.old_tar else try testTar(arena, fixture.root_name, .{
            .identifier = fixture.request.identifier,
            .channel = fixture.request.channel,
            .version = "1.5.0",
            .hash = "middle123",
            .baseUrl = base,
        });
        var responses: [3]TestServer.Response = undefined;
        responses[0] = .{
            .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }),
            .body = try testLiteralPatch(arena, first),
        };
        if (!self_cycle) responses[1] = .{
            .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-middle123.patch", .{ nativePlatform(), nativeArch() }),
            .body = try testLiteralPatch(arena, fixture.old_tar),
        };
        const count: usize = if (self_cycle) 2 else 3;
        responses[count - 1] = .{
            .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}),
            .body = try testZstd(arena, fixture.new_tar),
        };
        // The next request must be the full archive, never another patch for
        // an already visited hash. The fixture closes after this exact budget.
        server.responses = responses[0..count];
        var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
        defer serving.cancel(io) catch {};
        try run(a, io, &fixture.environment, fixture.request_path);
        try serving.await(io);
        try fixture.expectPrepared();
        try fixture.expectNoIntermediateArtifacts(.recipe);
    }
}

test "flat-folder contract preserves two-step hash patch chains for self-hosted managed and custom-origin apps" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Hosting = enum { self_hosted, managed, custom };
    for ([_]Hosting{ .self_hosted, .managed, .custom }) |hosting| {
        const managed = hosting != .self_hosted;
        for ([_]bool{ false, true }) |integrity| {
            var server = try TestServer.init();
            defer server.deinit();
            const origin = try server.baseUrl(a);
            defer a.free(origin);
            const folder = switch (hosting) {
                .managed => "/v1/electrobun/apps/app_test/updates",
                .custom => "",
                .self_hosted => "/existing-bucket/app-files",
            };
            const base = try std.fmt.allocPrint(a, "{s}{s}/", .{ origin, folder });
            defer a.free(base);
            const managed_identity: ?ManagedIdentity = switch (hosting) {
                .managed => .{ .appId = "app_test", .apiUrl = origin },
                .custom => .{ .appId = "app_test", .baseUrl = origin },
                .self_hosted => null,
            };
            var fixture = try TestFixture.initWithManaged(base, managed_identity);
            defer fixture.deinit();
            const arena = fixture.arena.allocator();
            if (managed) {
                fixture.request.download_base_url = base;
                server.installation_id = test_installation_id;
            }
            if (!integrity) {
                fixture.request.tar_sha256 = null;
                fixture.request.tar_size = null;
            }
            try fixture.writeRequest();
            const middle = try testTar(arena, fixture.root_name, .{
                .identifier = fixture.request.identifier,
                .channel = "stable",
                .version = "1.5.0",
                .hash = "middle123",
                .baseUrl = base,
                .managed = managed_identity,
            });
            // Only these ordinary flat filenames exist. The same base is used
            // before and after reading the next hash from the patched payload;
            // neither release IDs nor a managed response envelope are involved.
            server.responses = &.{
                .{ .path = try std.fmt.allocPrint(arena, "{s}/stable-{s}-{s}-base123.patch", .{ folder, nativePlatform(), nativeArch() }), .body = try testLiteralPatch(arena, middle) },
                .{ .path = try std.fmt.allocPrint(arena, "{s}/stable-{s}-{s}-middle123.patch", .{ folder, nativePlatform(), nativeArch() }), .body = try testLiteralPatch(arena, fixture.new_tar) },
            };
            var serving = try io.concurrent(TestServer.serve, .{&server});
            defer serving.cancel(io) catch {};
            try run(a, io, &fixture.environment, fixture.request_path);
            try serving.await(io);
            try fixture.expectPrepared();
        }
    }
}

test "flat-folder contract preserves missing-patch full fallback with optional archive integrity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Hosting = enum { self_hosted, managed, custom };
    for ([_]Hosting{ .self_hosted, .managed, .custom }) |hosting| {
        const managed = hosting != .self_hosted;
        for ([_]bool{ false, true }) |integrity| {
            var server = try TestServer.init();
            defer server.deinit();
            const origin = try server.baseUrl(a);
            defer a.free(origin);
            const folder = switch (hosting) {
                .managed => "/v1/electrobun/apps/app_test/updates",
                .custom => "",
                .self_hosted => "/existing-bucket/app-files",
            };
            const base = try std.fmt.allocPrint(a, "{s}{s}/", .{ origin, folder });
            defer a.free(base);
            var fixture = try TestFixture.initWithManaged(base, switch (hosting) {
                .managed => .{ .appId = "app_test", .apiUrl = origin },
                .custom => .{ .appId = "app_test", .baseUrl = origin },
                .self_hosted => null,
            });
            defer fixture.deinit();
            const arena = fixture.arena.allocator();
            if (managed) {
                fixture.request.download_base_url = base;
                server.installation_id = test_installation_id;
            }
            if (!integrity) {
                fixture.request.tar_sha256 = null;
                fixture.request.tar_size = null;
            }
            try fixture.writeRequest();
            server.responses = &.{
                .{ .path = try std.fmt.allocPrint(arena, "{s}/stable-{s}-{s}-base123.patch", .{ folder, nativePlatform(), nativeArch() }), .body = "missing", .code = 404 },
                .{ .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, fixture.request.artifact_file }), .body = try testZstd(arena, fixture.new_tar) },
            };
            var serving = try io.concurrent(TestServer.serve, .{&server});
            defer serving.cancel(io) catch {};
            try run(a, io, &fixture.environment, fixture.request_path);
            try serving.await(io);
            try fixture.expectPrepared();
        }
    }
}

fn testSupersededStageReplacement(remove_failed_stage: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const remote = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() });
    const old_stage_path = fixture.stage_path;
    {
        server.responses = &.{.{ .path = remote, .body = try testLiteralPatch(arena, fixture.new_tar) }};
        var serving = try io.concurrent(TestServer.serve, .{&server});
        defer serving.cancel(io) catch {};
        try run(a, io, &fixture.environment, fixture.request_path);
        try serving.await(io);
    }
    if (remove_failed_stage) {
        // Apply removes its stage on swap failure, while older managers leave
        // the valid prepared record and recipe pointing to that missing tree.
        try Io.Dir.cwd().deleteTree(io, old_stage_path);
    }
    fixture.request.hash = "last123";
    fixture.request.version = "3.0.0";
    fixture.new_tar = try testTar(arena, fixture.root_name, .{ .identifier = fixture.request.identifier, .channel = "stable", .version = "3.0.0", .hash = "last123", .baseUrl = base });
    var source: Io.Reader = .fixed(fixture.new_tar);
    var record = try archive.indexReader(arena, &source, fixture.new_tar.len, null);
    defer record.deinit();
    fixture.request.tar_size = fixture.new_tar.len;
    fixture.request.tar_sha256 = record.value.archive_sha256;
    fixture.stage_path = try std.fmt.allocPrint(arena, "{s}.prepared-last123", .{fixture.request.app_bundle_path});
    try fixture.writeRequest();
    var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
    defer extraction.close(io);
    try extraction.writeFile(io, .{ .sub_path = "obsolete123.tar", .data = "obsolete tar" });
    server.responses = if (remove_failed_stage) &.{
        .{ .path = remote, .body = "missing", .code = 404 },
        .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = try testZstd(arena, fixture.new_tar) },
    } else &.{.{ .path = remote, .body = try testLiteralPatch(arena, fixture.new_tar) }};
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, old_stage_path, .{}));
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "next123.recipe.json", .{}));
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "obsolete123.tar", .{}));
}

test "native preparation replaces superseded staged payload and prunes obsolete tars" {
    try testSupersededStageReplacement(false);
}

test "native preparation recovers superseded state after failed apply removes its stage" {
    try testSupersededStageReplacement(true);
}

test "superseded stage recovery preserves invalid pointers and incomplete surviving stages" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Damage = enum { identity, stage_path, recipe_path, recipe_digest, recipe_contents, inner_bundle, inner_file };
    for (std.meta.tags(Damage)) |damage| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        server.responses = &.{.{
            .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }),
            .body = try testLiteralPatch(arena, fixture.new_tar),
        }};
        {
            var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
            defer serving.cancel(io) catch {};
            try run(a, io, &fixture.environment, fixture.request_path);
            try serving.await(io);
        }
        var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
        defer extraction.close(io);
        const prepared_bytes = try readFile(arena, io, extraction, prepared_name, 64 * 1024);
        var prepared_record = try std.json.parseFromSlice(Prepared, arena, prepared_bytes, .{});
        defer prepared_record.deinit();
        const old = &prepared_record.value;
        const bundle_path = try std.fs.path.join(arena, &.{ fixture.stage_path, fixture.root_name });
        if (damage != .inner_bundle and damage != .inner_file) try Io.Dir.cwd().deleteTree(io, fixture.stage_path);
        const expected_error: anyerror = switch (damage) {
            .identity => blk: {
                old.identifier = "dev.example.other";
                break :blk error.InvalidPreparedUpdate;
            },
            .stage_path => blk: {
                old.staging_path = fixture.request.app_bundle_path;
                break :blk error.InvalidPreparedUpdate;
            },
            .recipe_path => blk: {
                old.recipe_path = try std.fs.path.join(arena, &.{ fixture.extraction_path, "base123.recipe.json" });
                break :blk error.InvalidPreparedUpdate;
            },
            .recipe_digest => blk: {
                old.recipe_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
                break :blk error.PreparedRecipeHashMismatch;
            },
            .recipe_contents => blk: {
                const bytes = try readFile(arena, io, extraction, "next123.recipe.json", archive.max_recipe_bytes);
                var recipe = try archive.parse(arena, bytes);
                defer recipe.deinit();
                recipe.value.schema_version = 999;
                const invalid = try std.json.Stringify.valueAlloc(arena, recipe.value, .{});
                try extraction.writeFile(io, .{ .sub_path = "next123.recipe.json", .data = invalid });
                old.recipe_sha256 = try arena.dupe(u8, &sha256(invalid));
                break :blk error.InvalidRecipe;
            },
            .inner_bundle => blk: {
                try Io.Dir.cwd().deleteTree(io, bundle_path);
                break :blk error.InvalidUpdateStage;
            },
            .inner_file => blk: {
                const launcher = try std.fs.path.join(arena, &.{ bundle_path, if (builtin.os.tag == .macos) "Contents/MacOS/launcher" else if (builtin.os.tag == .windows) "bin/launcher.exe" else "bin/launcher" });
                try Io.Dir.cwd().deleteFile(io, launcher);
                break :blk error.FileNotFound;
            },
        };
        const modified_prepared = try std.json.Stringify.valueAlloc(arena, old.*, .{});
        try extraction.writeFile(io, .{ .sub_path = prepared_name, .data = modified_prepared });
        const saved_recipe = try readFile(arena, io, extraction, "next123.recipe.json", archive.max_recipe_bytes);
        fixture.request.hash = "last123";
        fixture.request.version = "3.0.0";
        try fixture.writeRequest();
        try std.testing.expectError(expected_error, run(a, io, &fixture.environment, fixture.request_path));
        try std.testing.expectEqualStrings(modified_prepared, try readFile(arena, io, extraction, prepared_name, 64 * 1024));
        try std.testing.expectEqualStrings(saved_recipe, try readFile(arena, io, extraction, "next123.recipe.json", archive.max_recipe_bytes));
        if (damage == .inner_bundle or damage == .inner_file) try Io.Dir.cwd().access(io, fixture.stage_path, .{});
        var installed = try Io.Dir.openDirAbsolute(io, fixture.request.app_bundle_path, .{});
        defer installed.close(io);
        var identity = try readIdentity(arena, io, installed);
        defer identity.deinit();
        try std.testing.expectEqualStrings("base123", identity.value.hash);
    }
}

test "expanded bundles without an extraction baseline prepare a full update and record its recipe" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
    defer extraction.close(io);
    try extraction.deleteFile(io, "base123.tar");
    // A directly shipped app has neither a saved archive nor a recipe. The
    // server intentionally accepts only the full archive, never a patch URL.
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "base123.recipe.json", .{}));
    server.responses = &.{.{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = try testZstd(arena, fixture.new_tar) }};
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    try extraction.access(io, "next123.recipe.json", .{});
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "base123.tar", .{}));
}

test "modified installed files force full download without deleting an unverified baseline" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const launcher_path = try std.fs.path.join(arena, &.{ fixture.request.app_bundle_path, if (builtin.os.tag == .macos) "Contents/MacOS/launcher" else if (builtin.os.tag == .windows) "bin/launcher.exe" else "bin/launcher" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = launcher_path, .data = "modified launcher" });
    server.responses = &.{
        .{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = try testLiteralPatch(arena, fixture.new_tar) },
        .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = try testZstd(arena, fixture.new_tar) },
    };
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try serving.await(io);
    try fixture.expectPrepared();
    var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
    defer extraction.close(io);
    try fixture.expectNoIntermediateArtifacts(.legacy_tar);
    const installed = try Io.Dir.cwd().readFileAlloc(io, launcher_path, arena, .limited(1024));
    try std.testing.expectEqualStrings("modified launcher", installed);
}

test "prepare lock rejects a competing helper before reclaiming its active stage" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init("https://example.test/releases");
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var channel = try Io.Dir.openDirAbsolute(io, fixture.request.channel_root, .{});
    defer channel.close(io);
    const active = try std.fmt.allocPrint(arena, "{s}.prepare-ffffffffffffffffffffffffffffffff", .{fixture.request.app_bundle_path});
    try Io.Dir.cwd().createDirPath(io, active);
    const marker = try std.fs.path.join(arena, &.{ active, "active-marker" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "owned by live helper" });
    {
        const owner = try acquirePrepareLock(io, channel);
        defer owner.close(io);
        try std.testing.expectError(error.UpdatePreparationBusy, run(a, io, &fixture.environment, fixture.request_path));
        try Io.Dir.cwd().access(io, marker, .{});
    }
    // A closed/dead owner's OS lock is immediately reusable. Reclaiming only
    // happens after that exclusive lock has actually been obtained.
    const successor = try acquirePrepareLock(io, channel);
    defer successor.close(io);
    var parent = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(fixture.request.app_bundle_path).?, .{});
    defer parent.close(io);
    try pruneInterruptedStages(a, io, parent, std.fs.path.basename(fixture.request.app_bundle_path));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, active, .{}));
    try channel.access(io, prepare_lock_name, .{});
}

test "interrupted stage and lock symlinks never redirect cleanup or lock acquisition" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init("https://example.test/releases");
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const outsider = try std.fs.path.join(arena, &.{ fixture.request.channel_root, "unrelated" });
    try Io.Dir.cwd().createDirPath(io, outsider);
    const marker = try std.fs.path.join(arena, &.{ outsider, "keep" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "preserve" });
    const staged_link = try std.fmt.allocPrint(arena, "{s}.prepare-ffffffffffffffffffffffffffffffff", .{fixture.request.app_bundle_path});
    try Io.Dir.cwd().symLink(io, outsider, staged_link, .{ .is_directory = true });
    try std.testing.expectError(error.InvalidInterruptedUpdateStage, run(a, io, &fixture.environment, fixture.request_path));
    try Io.Dir.cwd().access(io, marker, .{});
    try Io.Dir.cwd().deleteFile(io, staged_link);
    var channel = try Io.Dir.openDirAbsolute(io, fixture.request.channel_root, .{});
    defer channel.close(io);
    try channel.deleteFile(io, prepare_lock_name);
    try channel.symLink(io, marker, prepare_lock_name, .{});
    if (run(a, io, &fixture.environment, fixture.request_path)) |_| return error.TestUnexpectedResult else |_| {}
    const bytes = try Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(1024));
    try std.testing.expectEqualStrings("preserve", bytes);
}

test "native preparation cleans its partial stage after ENOSPC and preserves unowned siblings" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const temporary_path = try std.fmt.allocPrint(arena, "{s}.prepare-{s}", .{ fixture.request.app_bundle_path, fixture.request.transaction_id });
    const unowned_names = [_][]const u8{ ".prepare-user-backup", ".prepared-kept123" };
    for (unowned_names) |suffix| {
        const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ fixture.request.app_bundle_path, suffix });
        try Io.Dir.cwd().createDirPath(io, path);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ path, "keep" }), .data = "unowned sibling" });
    }

    // Fail an actual staged launcher write after version.json has been
    // extracted. All filesystem, network, locking and cleanup operations use
    // the real testing Io; both delta and full extraction encounter ENOSPC.
    const FullStage = struct {
        var faults: usize = 0;
        fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const original: Io = .{ .userdata = userdata, .vtable = std.testing.io.vtable };
            if (operation == .file_write_streaming) {
                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                // The Windows HTTP worker also writes a request to a pipe.
                // Only inject disk failures into the staged launcher; handles
                // without a filesystem path retain their real I/O behavior.
                const length = operation.file_write_streaming.file.realPath(original, &path_buffer) catch
                    return original.operate(operation);
                const path = path_buffer[0..length];
                const launcher = if (builtin.os.tag == .windows) "launcher.exe" else "launcher";
                if (std.mem.indexOf(u8, path, ".prepare-0123456789abcdef0123456789abcdef") != null and
                    std.mem.eql(u8, std.fs.path.basename(path), launcher))
                {
                    faults += 1;
                    return .{ .file_write_streaming = error.NoSpaceLeft };
                }
            }
            return original.operate(operation);
        }
    };
    FullStage.faults = 0;
    var full_stage_vtable = io.vtable.*;
    full_stage_vtable.operate = FullStage.operate;
    const full_stage_io: Io = .{ .userdata = io.userdata, .vtable = &full_stage_vtable };
    const patch_path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() });
    const patch_bytes = try testLiteralPatch(arena, fixture.new_tar);
    server.responses = &.{
        .{ .path = patch_path, .body = patch_bytes },
        .{ .path = try std.fmt.allocPrint(arena, "/{s}", .{fixture.request.artifact_file}), .body = try testZstd(arena, fixture.new_tar) },
    };
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try std.testing.expectError(error.NoSpaceLeft, run(a, full_stage_io, &fixture.environment, fixture.request_path));
    try std.testing.expectEqual(@as(usize, 2), FullStage.faults);
    try serving.await(io);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, temporary_path, .{}));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, fixture.stage_path, .{}));
    var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{ .iterate = true });
    defer extraction.close(io);
    try std.testing.expectError(error.FileNotFound, extraction.access(io, prepared_name, .{}));
    try std.testing.expectError(error.FileNotFound, extraction.access(io, "next123.recipe.json", .{}));
    var iterator = extraction.iterate();
    while (try iterator.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".patch-"));
        try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".partial"));
    }
    for (unowned_names) |suffix| {
        const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ fixture.request.app_bundle_path, suffix });
        const marker = try std.fs.path.join(arena, &.{ path, "keep" });
        const contents = try Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(1024));
        try std.testing.expectEqualStrings("unowned sibling", contents);
    }

    // The failed transaction releases its lock and leaves a usable installed
    // baseline: retrying with available space publishes the exact target tar.
    server.responses = &.{.{ .path = patch_path, .body = patch_bytes }};
    var retry_serving = try io.concurrent(TestServer.serve, .{&server});
    defer retry_serving.cancel(io) catch {};
    try run(a, io, &fixture.environment, fixture.request_path);
    try retry_serving.await(io);
    try fixture.expectPrepared();
}

// Fault only the new private snapshot's actual filesystem calls. Every other
// operation, including HTTP, installed-file verification and cleanup, is real.
const TestSnapshotIo = struct {
    const Fault = enum { none, create, partial_write, flush, sync, quota, denied, input_output, canceled };
    var fault: Fault = .none;
    var creates: usize = 0;
    var written: usize = 0;
    var reads: usize = 0;
    var faults: usize = 0;

    fn reset(value: Fault) void {
        fault = value;
        creates = 0;
        written = 0;
        reads = 0;
        faults = 0;
    }
    fn isSnapshot(file: Io.File) bool {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = file.realPath(std.testing.io, &buffer) catch return false;
        return isSnapshotName(std.fs.path.basename(buffer[0..size]));
    }
    fn create(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
        if (isSnapshotName(path)) {
            creates += 1;
            if (fault == .create) {
                faults += 1;
                return error.NoSpaceLeft;
            }
        }
        return std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
    }
    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const original: Io = .{ .userdata = userdata, .vtable = std.testing.io.vtable };
        if (operation == .file_write_streaming and isSnapshot(operation.file_write_streaming.file)) {
            if (fault == .flush or (fault == .partial_write and written > 0) or fault == .quota or
                fault == .denied or fault == .input_output or fault == .canceled)
            {
                faults += 1;
                if (fault == .canceled) return error.Canceled;
                return .{ .file_write_streaming = switch (fault) {
                    .quota => error.DiskQuota,
                    .denied => error.AccessDenied,
                    .input_output => error.InputOutput,
                    else => error.NoSpaceLeft,
                } };
            }
            const result = try original.operate(operation);
            if (result.file_write_streaming) |count| {
                written += count;
            } else |_| {}
            return result;
        }
        return original.operate(operation);
    }
    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        if (fault == .sync and isSnapshot(file)) {
            faults += 1;
            return error.NoSpaceLeft;
        }
        return std.testing.io.vtable.fileSync(userdata, file);
    }
    fn read(userdata: ?*anyopaque, file: Io.File, buffers: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
        if (isSnapshot(file)) reads += 1;
        return std.testing.io.vtable.fileReadPositional(userdata, file, buffers, offset);
    }
    fn vtable() Io.VTable {
        var result = std.testing.io.vtable.*;
        result.dirCreateFile = create;
        result.operate = operate;
        result.fileSync = sync;
        result.fileReadPositional = read;
        return result;
    }
    fn plenty(_: Io, _: Io.Dir) error{Canceled}!?snapshot_space.VolumeSpace {
        return .{ .available_bytes = 64 * 1024 * 1024 * 1024, .volume_id = 1 };
    }
};

test "disk baseline preparation reads real backward-seek deltas within a smaller memory budget" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var server = try TestServer.init();
    defer server.deinit();
    const base = try server.baseUrl(a);
    defer a.free(base);
    var fixture = try TestFixture.init(base);
    defer fixture.deinit();
    try fixture.addPayload(4 * 1024 * 1024);
    const arena = fixture.arena.allocator();
    server.responses = &.{.{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = try testDiffPatch(arena, fixture.old_tar, fixture.new_tar) }};
    var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
    defer serving.cancel(io) catch {};
    TestSnapshotIo.reset(.none);
    var vtable = TestSnapshotIo.vtable();
    const tracked: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const budget = try a.alloc(u8, 2 * 1024 * 1024);
    defer a.free(budget);
    var fixed: std.heap.FixedBufferAllocator = .init(budget);
    try runConfigured(fixed.allocator(), tracked, &fixture.environment, fixture.request_path, 600_000, TestSnapshotIo.plenty);
    try serving.await(io);
    try std.testing.expectEqual(@as(usize, 1), TestSnapshotIo.creates);
    try std.testing.expectEqual(fixture.old_tar.len, TestSnapshotIo.written);
    try std.testing.expect(TestSnapshotIo.reads > 1);
    try fixture.expectPrepared();
    try fixture.expectNoIntermediateArtifacts(.recipe);
}

test "snapshot create partial-write flush sync and quota exhaustion retry verified delta in RAM" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]TestSnapshotIo.Fault{ .create, .partial_write, .flush, .sync, .quota }) |fault| {
        var server = try TestServer.init();
        defer server.deinit();
        const base = try server.baseUrl(a);
        defer a.free(base);
        var fixture = try TestFixture.init(base);
        defer fixture.deinit();
        if (fault == .partial_write) try fixture.addPayload(256 * 1024);
        const arena = fixture.arena.allocator();
        server.responses = &.{.{ .path = try std.fmt.allocPrint(arena, "/stable-{s}-{s}-base123.patch", .{ nativePlatform(), nativeArch() }), .body = try testDiffPatch(arena, fixture.old_tar, fixture.new_tar) }};
        var serving = try io.concurrent(TestServer.serveAndClose, .{&server});
        defer serving.cancel(io) catch {};
        TestSnapshotIo.reset(fault);
        var vtable = TestSnapshotIo.vtable();
        const fault_io: Io = .{ .userdata = io.userdata, .vtable = &vtable };
        try runConfigured(a, fault_io, &fixture.environment, fixture.request_path, 600_000, TestSnapshotIo.plenty);
        try serving.await(io);
        try std.testing.expectEqual(@as(usize, 1), TestSnapshotIo.faults);
        try std.testing.expectEqual(@as(usize, 0), TestSnapshotIo.reads);
        if (fault == .partial_write) try std.testing.expect(TestSnapshotIo.written > 0 and TestSnapshotIo.written < fixture.old_tar.len);
        if (fault == .sync) try std.testing.expectEqual(fixture.old_tar.len, TestSnapshotIo.written);
        try fixture.expectPrepared();
        try fixture.expectNoIntermediateArtifacts(.recipe);
    }
}

fn testSnapshotEngine(fixture: *TestFixture, io: Io, extraction: Io.Dir, parent: Io.Dir) Engine {
    return .{ .allocator = std.testing.allocator, .io = io, .request = fixture.request, .extraction = extraction, .app_parent = parent, .temporary_name = "unused", .temporary_path = "unused", .staging_name = "unused", .staging_path = "unused", .snapshot_name = ".baseline-0123456789abcdef0123456789abcdef.partial", .space_probe = TestSnapshotIo.plenty };
}

test "snapshot fallback preserves non-space errors cancellation and baseline hash verification" {
    const io = std.testing.io;
    for ([_]TestSnapshotIo.Fault{ .denied, .input_output, .canceled, .create }) |fault| {
        var fixture = try TestFixture.init("https://example.test/releases");
        defer fixture.deinit();
        var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
        defer extraction.close(io);
        var parent = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(fixture.request.app_bundle_path).?, .{});
        defer parent.close(io);
        TestSnapshotIo.reset(fault);
        var vtable = TestSnapshotIo.vtable();
        const fault_io: Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var engine = testSnapshotEngine(&fixture, fault_io, extraction, parent);
        var recipe = try engine.baseline();
        defer recipe.deinit();
        if (fault == .create) {
            // ENOSPC must not make RAM reconstruction trust modified source bytes.
            const launcher = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.request.app_bundle_path, if (builtin.os.tag == .macos) "Contents/MacOS/launcher" else if (builtin.os.tag == .windows) "bin/launcher.exe" else "bin/launcher" });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = launcher, .data = "Launcher fixture bytes" });
        }
        const expected = switch (fault) {
            .denied => error.AccessDenied,
            .input_output => error.InputOutput,
            .canceled => error.Canceled,
            else => error.FileHashMismatch,
        };
        try std.testing.expectError(expected, engine.snapshot(recipe.value, fixture.request.app_bundle_path, engine.request.tar_size.?));
        try std.testing.expectError(error.FileNotFound, extraction.access(io, engine.snapshot_name, .{}));
        try std.testing.expectEqualSlices(u8, fixture.old_tar, try readFile(fixture.arena.allocator(), io, extraction, "base123.tar", fixture.old_tar.len));
        try std.testing.expectError(error.FileNotFound, extraction.access(io, "base123.recipe.json", .{}));
    }
}

test "snapshot capacity reserves target stage only on shared or unknown volumes" {
    const io = std.testing.io;
    const Scenario = enum { low_shared, low_distinct, unknown_space, unknown_volume, low_target };
    const Probe = struct {
        var scenario: Scenario = .low_shared;
        var calls: usize = 0;
        var base_size: u64 = 0;
        fn query(_: Io, _: Io.Dir) error{Canceled}!?snapshot_space.VolumeSpace {
            calls += 1;
            if (scenario == .unknown_space) return null;
            return .{ .available_bytes = if (scenario == .low_target) base_size * 2 + snapshot_headroom else base_size + 1, .volume_id = if (scenario == .unknown_volume) null else if (scenario == .low_distinct and calls % 2 == 0) 2 else 1 };
        }
    };
    for ([_]Scenario{ .low_shared, .low_distinct, .unknown_space, .unknown_volume, .low_target }) |scenario| {
        var fixture = try TestFixture.init("https://example.test/releases");
        defer fixture.deinit();
        var extraction = try Io.Dir.openDirAbsolute(io, fixture.extraction_path, .{});
        defer extraction.close(io);
        var parent = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(fixture.request.app_bundle_path).?, .{});
        defer parent.close(io);
        var engine = testSnapshotEngine(&fixture, io, extraction, parent);
        engine.space_probe = Probe.query;
        var recipe = try engine.baseline();
        defer recipe.deinit();
        Probe.scenario = scenario;
        Probe.calls = 0;
        Probe.base_size = recipe.value.archive_size;
        if (scenario == .low_target) engine.request.tar_size = recipe.value.archive_size * 4;
        var snapshot = try engine.snapshot(recipe.value, fixture.request.app_bundle_path, engine.request.tar_size.?);
        defer snapshot.deinit();
        try std.testing.expectEqual(scenario == .low_distinct or scenario == .unknown_space, snapshot.storage == .disk);
        var buffer: [512]u8 = undefined;
        const source = snapshot.source();
        try source.read_at(source.context, 0, &buffer);
        try std.testing.expectEqualSlices(u8, fixture.old_tar[0..512], &buffer);
    }
}

test "interrupted snapshot and patch cleanup owns only exact regular-file names" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const owned = [_][]const u8{ ".baseline-0123456789abcdef0123456789abcdef.partial", ".patch-0123456789abcdef0123456789abcdef-0.partial", ".patch-ffffffffffffffffffffffffffffffff-63.partial" };
    const unowned = [_][]const u8{ ".baseline-user.partial", ".patch-0123456789abcdef0123456789abcdef-64.partial", ".patch-0123456789abcdef0123456789abcdef-01.partial", ".patch-0123456789abcdef0123456789abcdef-.partial", prepare_lock_name };
    for (owned) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "interrupted" });
    for (unowned) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "keep" });
    try pruneInterruptedArtifacts(a, io, tmp.dir);
    for (owned) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, name, .{}));
    for (unowned) |name| {
        const bytes = try tmp.dir.readFileAlloc(io, name, a, .limited(16));
        defer a.free(bytes);
        try std.testing.expectEqualStrings("keep", bytes);
    }
    try tmp.dir.createDir(io, owned[0], .default_dir);
    try std.testing.expectError(error.InvalidInterruptedUpdateArtifact, pruneInterruptedArtifacts(a, io, tmp.dir));
    try tmp.dir.deleteDir(io, owned[0]);
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, unowned[0], owned[0], .{});
        try std.testing.expectError(error.InvalidInterruptedUpdateArtifact, pruneInterruptedArtifacts(a, io, tmp.dir));
        const bytes = try tmp.dir.readFileAlloc(io, unowned[0], a, .limited(16));
        defer a.free(bytes);
        try std.testing.expectEqualStrings("keep", bytes);
    }
}
