//! Bounded UTF-8 paths exchanged with native dialogs and drag sessions.
const std = @import("std");

pub const max_path = 128 * 1024;

pub fn bounded(text: [*:0]const u8, max: usize) ?[]const u8 {
    var len: usize = 0;
    while (len <= max) : (len += 1) {
        if (text[len] == 0) return text[0..len];
    }
    return null;
}

pub fn validPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path)) return false;
    if (@import("builtin").os.tag == .windows) {
        // A lone leading slash is relative to the current drive.
        if (path.len < 3) return false;
        if (path[1] == ':') return std.ascii.isAlphabetic(path[0]);
        return path[1] == '/' or path[1] == '\\';
    }
    return true;
}
