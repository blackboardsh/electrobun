//! Per-user freedesktop registration. The applications database advertises
//! handlers. Do not write mimeapps.list or replace the user's defaults.
const std = @import("std");
const associations = @import("launch_associations.zig");

pub const Plan = struct {
    mime_types: []const u8 = "",
    xml: []const u8 = "",
};

pub fn load(arena: std.mem.Allocator, io: std.Io, app_dir: []const u8) !Plan {
    const config = try associations.load(arena, io, app_dir);
    var globs: []const u8 = "";
    for (config.fileAssociations) |assoc| {
        if (assoc.enabled() and assoc.ext.len > 0) {
            // Reuse installed definitions for e.g. *.txt and *.png. Claiming
            // a new MIME type for a known extension breaks unrelated apps.
            globs = std.Io.Dir.cwd().readFileAlloc(io, "/usr/share/mime/globs2", arena, .limited(4 * 1024 * 1024)) catch "";
            break;
        }
    }
    return plan(arena, config, globs);
}

fn writeXml(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try writer.writeAll("&amp;"),
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        else => try writer.writeByte(c),
    };
}

fn plan(arena: std.mem.Allocator, config: associations.Config, globs: []const u8) !Plan {
    var types: std.StringArrayHashMapUnmanaged(void) = .empty;
    var extensions: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    for (config.urlSchemes) |scheme| {
        try types.put(arena, try std.fmt.allocPrint(arena, "x-scheme-handler/{s}", .{try std.ascii.allocLowerString(arena, scheme)}), {});
    }
    for (config.fileAssociations) |assoc| {
        if (!assoc.enabled()) continue;
        for (assoc.ext) |ext| try extensions.put(arena, try std.ascii.allocLowerString(arena, ext), null);
    }

    // Only literal extension globs are unambiguous. Complex patterns and
    // case-sensitive definitions need explicit mimeTypes in the app config.
    var lines = std.mem.tokenizeScalar(u8, globs, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        _ = fields.next();
        const mime = fields.next() orelse continue;
        const pattern = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, pattern, "*.") or fields.next() != null) continue;
        const slot = extensions.getPtr(pattern[2..]) orelse continue;
        if (slot.* == null and std.mem.indexOfAny(u8, mime, ";\r\\") == null) slot.* = mime;
    }

    var xml = std.Io.Writer.Allocating.init(arena);
    const out = &xml.writer;
    for (config.fileAssociations) |assoc| {
        if (!assoc.enabled()) continue;
        for (assoc.mimeTypes) |mime| try types.put(arena, try std.ascii.allocLowerString(arena, mime), {});
        for (assoc.ext) |raw| {
            const ext = try std.ascii.allocLowerString(arena, raw);
            const previous = extensions.getPtr(ext).?;
            if (previous.*) |mime| {
                try types.put(arena, mime, {});
                continue;
            }
            const mime = if (assoc.mimeTypes.len > 0)
                try std.ascii.allocLowerString(arena, assoc.mimeTypes[0])
            else
                try std.fmt.allocPrint(arena, "application/x-electrobun-{s}", .{ext});
            try types.put(arena, mime, {});
            previous.* = mime;
            if (xml.written().len == 0) try out.writeAll(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<mime-info xmlns=\"http://www.freedesktop.org/standards/shared-mime-info\">\n",
            );
            try out.writeAll("  <mime-type type=\"");
            try writeXml(out, mime);
            try out.writeAll("\"><comment>");
            try writeXml(out, assoc.name);
            try out.print("</comment><glob pattern=\"*.{s}\"/></mime-type>\n", .{ext});
        }
    }
    if (xml.written().len != 0) try out.writeAll("</mime-info>\n");
    var list = std.Io.Writer.Allocating.init(arena);
    for (types.keys()) |mime| try list.writer.print("{s};", .{mime});
    return .{ .mime_types = list.written(), .xml = xml.written() };
}

// Derive the filename from the installation identity. Never accept an
// arbitrary cleanup path from an editable uninstall manifest.
pub fn packageName(arena: std.mem.Allocator, identifier: []const u8, channel: []const u8) ![]const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(identifier);
    hash.update("\x00");
    hash.update(channel);
    const digest = hash.finalResult();
    return std.fmt.allocPrint(arena, "electrobun-{x}.xml", .{digest[0..16]});
}

test "known extensions use system MIME and do not shadow other applications" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try plan(arena.allocator(), .{
        .urlSchemes = &.{ "App+demo", "app+demo" },
        .fileAssociations = &.{
            .{ .name = "Text", .ext = &.{"TXT"} },
            .{ .name = "No handler", .role = "None", .ext = &.{"ignored"} },
            .{ .name = "No handler", .rank = "None", .mimeTypes = &.{"text/hidden"} },
            .{ .name = "Plain", .mimeTypes = &.{"Text/Plain"} },
        },
    }, "# sample\n50:text/plain:*.txt\n");
    try std.testing.expectEqualStrings("x-scheme-handler/app+demo;text/plain;", result.mime_types);
    try std.testing.expectEqualStrings("", result.xml);
}

test "custom extension metadata handles Unicode, XML and multiple extensions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try plan(a, .{
        .fileAssociations = &.{
            .{ .name = "Illustration & <絵>", .ext = &.{ "drawing", "DRAWING" } },
            .{ .name = "Packed", .ext = &.{"drawing.gz"}, .mimeTypes = &.{"application/vnd.example.drawing"} },
        },
    }, "");
    try std.testing.expectEqualStrings("application/x-electrobun-drawing;application/vnd.example.drawing;", result.mime_types);
    try std.testing.expect(std.mem.indexOf(u8, result.xml, "Illustration &amp; &lt;絵&gt;") != null);
    try std.testing.expectEqual(2, std.mem.count(u8, result.xml, "<glob "));
    try std.testing.expect(std.mem.indexOf(u8, result.xml, "*.drawing.gz") != null);
    try std.testing.expect(!std.mem.eql(u8, try packageName(a, "example", "canary"), try packageName(a, "example", "stable")));
}

fn ensureDirectory(io: std.Io, parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    parent.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return parent.openDir(io, name, .{ .follow_symlinks = false });
}

pub fn installPackage(io: std.Io, data_home: std.Io.Dir, basename: []const u8, xml: []const u8) ![64]u8 {
    var mime = try ensureDirectory(io, data_home, "mime");
    defer mime.close(io);
    var packages = try ensureDirectory(io, mime, "packages");
    defer packages.close(io);
    // Never overwrite an existing package (including a user-edited reinstall).
    const file = try packages.createFile(io, basename, .{ .exclusive = true });
    defer file.close(io);
    errdefer packages.deleteFile(io, basename) catch {};
    try file.writeStreamingAll(io, xml);
    try file.sync(io);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(xml, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn refresh(io: std.Io, mime_dir: []const u8) void {
    var child = std.process.spawn(io, .{
        .argv = &.{ "update-mime-database", mime_dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| {
        std.debug.print("Warning: could not update MIME database: {}\n", .{err});
        return;
    };
    const status = child.wait(io) catch return;
    if (status != .exited or status.exited != 0) std.debug.print("Warning: update-mime-database failed: {}\n", .{status});
}

test "installer preserves an existing XML file and refuses symlinked MIME directories" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "other", .default_dir);
    try tmp.dir.symLink(io, "other", "mime", .{ .is_directory = true });
    if (installPackage(io, tmp.dir, "document.xml", "content")) |_| return error.ExpectedSymlinkRefusal else |err| switch (err) {
        error.SymLinkLoop, error.NotDir => {},
        else => return err,
    }
    try tmp.dir.deleteFile(io, "mime");
    _ = try installPackage(io, tmp.dir, "document.xml", "content");
    try std.testing.expectError(error.PathAlreadyExists, installPackage(io, tmp.dir, "document.xml", "new"));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("content", try tmp.dir.readFile(io, "mime/packages/document.xml", &buffer));
}
