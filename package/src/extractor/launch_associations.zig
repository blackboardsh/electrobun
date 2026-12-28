//! Optional metadata shared by the Windows and Linux installers. Nothing
//! from this resource is a command, an executable path or a registry path.
const std = @import("std");

pub const FileAssociation = struct {
    name: []const u8,
    ext: []const []const u8 = &.{},
    mimeTypes: []const []const u8 = &.{},
    role: []const u8 = "Viewer",
    rank: []const u8 = "Default",

    pub fn enabled(self: @This()) bool {
        return !std.mem.eql(u8, self.role, "None") and !std.mem.eql(u8, self.rank, "None");
    }
};

pub const Config = struct {
    schemaVersion: u32 = 0,
    urlSchemes: []const []const u8 = &.{},
    fileAssociations: []const FileAssociation = &.{},
};

fn token(value: []const u8, extra: []const u8) bool {
    if (value.len == 0 or value.len > 127 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, extra, c) == null) return false;
    return true;
}

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Config {
    const config = try std.json.parseFromSliceLeaky(Config, arena, bytes, .{ .ignore_unknown_fields = true });
    if (config.schemaVersion != 1) return error.UnsupportedAssociationVersion;
    var count = config.urlSchemes.len;
    for (config.urlSchemes) |scheme| {
        if (!token(scheme, "+-.") or !std.ascii.isAlphabetic(scheme[0])) return error.InvalidUrlScheme;
    }
    for (config.fileAssociations) |assoc| {
        if (assoc.name.len == 0 or assoc.name.len > 512) return error.InvalidFileTypeName;
        for (assoc.name) |c| if (std.ascii.isControl(c)) return error.InvalidFileTypeName;
        for (assoc.ext) |ext| {
            if (!token(ext, "+-_.") or ext[ext.len - 1] == '.') return error.InvalidFileExtension;
        }
        for (assoc.mimeTypes) |mime| {
            const sep = std.mem.indexOfScalar(u8, mime, '/') orelse return error.InvalidMimeType;
            if (!token(mime[0..sep], "!#$&^_-.+") or !token(mime[sep + 1 ..], "!#$&^_-.+") or
                std.ascii.eqlIgnoreCase(mime[0..sep], "x-scheme-handler")) return error.InvalidMimeType;
        }
        count += assoc.ext.len + assoc.mimeTypes.len;
    }
    if (count > 256 or config.fileAssociations.len > 256) return error.TooManyLaunchAssociations;
    return config;
}

/// The caller's scratch arena owns both the JSON buffer and parsed slices.
pub fn load(arena: std.mem.Allocator, io: std.Io, app_dir: []const u8) !Config {
    const resources_path = try std.fs.path.join(arena, &.{ app_dir, "Resources" });
    var resources = try std.Io.Dir.cwd().openDir(io, resources_path, .{ .follow_symlinks = false });
    defer resources.close(io);
    const name = "launch-associations.json";
    const stat = resources.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidLaunchAssociations;
    const file = try resources.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return parse(arena, try reader.interface.allocRemaining(arena, .limited(64 * 1024)));
}

test "launch association metadata is opt-in, bounded, and versioned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "Resources", .default_dir);
    const app = try tmp.dir.realPathFileAlloc(io, ".", a);
    try std.testing.expectEqual(0, (try load(a, io, app)).urlSchemes.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "Resources/launch-associations.json", .data =
        \\{"schemaVersion":1,"urlSchemes":["tool+test"],"fileAssociations":[{"name":"文書","ext":["tar.gz"]},{"name":"Disabled","role":"None"}]}
    });
    const config = try load(a, io, app);
    try std.testing.expectEqualStrings("tool+test", config.urlSchemes[0]);
    try std.testing.expect(config.fileAssociations[0].enabled());
    try std.testing.expect(!config.fileAssociations[1].enabled());
    try std.testing.expectError(error.UnsupportedAssociationVersion, parse(a, "{\"schemaVersion\":2}"));
    try std.testing.expectError(error.InvalidUrlScheme, parse(a, "{\"schemaVersion\":1,\"urlSchemes\":[\"a;bad\"]}"));
    try std.testing.expectError(error.InvalidFileExtension, parse(a,
        \\{"schemaVersion":1,"fileAssociations":[{"name":"Bad","ext":["../bad"]}]}
    ));
    try std.testing.expectError(error.InvalidMimeType, parse(a,
        \\{"schemaVersion":1,"fileAssociations":[{"name":"Bad","mimeTypes":["text/plain;bad"]}]}
    ));
}
