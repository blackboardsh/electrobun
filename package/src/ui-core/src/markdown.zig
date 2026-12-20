//! Markdown live editing styles. Never interpret HTML or fetch a link. Every
//! run addresses the original source, including editable delimiter bytes.
const std = @import("std");
const Style = @import("style.zig").Style;
const Color = @import("geom.zig").Color;
const S = []const u8;
const heading = 7;
const strong = 8;
const italic = 16;
const strike = 32;
const link = 64;
const code = 128;
const marker = 256;
const bullet = 512;

pub fn enabled(value: ?S) bool {
    const v = value orelse return false;
    return !std.mem.eql(u8, v, "0") and !std.ascii.eqlIgnoreCase(v, "false");
}

pub fn styled(base: *const Style, kind: u16) Style {
    var s = base.*;
    const size = [_]f32{ 1, 1.75, 1.5, 1.32, 1.18, 1.1, 1 };
    if (kind & heading != 0) {
        s.font_size *= size[kind & heading];
        s.line_height = .{ .number = 1.5 };
    }
    if (kind & (strong | heading | bullet) != 0) s.font_weight = @max(700, s.font_weight);
    if (kind & italic != 0) s.font_style = .italic;
    if (kind & code != 0) s.font_family = &.{"monospace"};
    if (kind & (link | bullet | code) != 0) {
        const light_ink = @as(u16, s.color.r) + s.color.g + s.color.b > 380;
        const alpha = s.color.a;
        s.color = if (kind & code != 0)
            if (light_ink) Color.rgba(118, 222, 194, alpha) else Color.rgba(6, 106, 91, alpha)
        else
            s.accent_color orelse if (light_ink) Color.rgba(122, 186, 255, alpha) else Color.rgba(34, 86, 186, alpha);
    }
    if (kind & marker != 0) s.color.a = @intCast(@as(u16, s.color.a) * 55 / 100);
    if (kind & link != 0) s.text_decoration.underline = true;
    if (kind & strike != 0) s.text_decoration.line_through = true;
    s.text_decoration_color = s.color;
    return s;
}

fn repeat(line: S, ch: u8) usize {
    for (line, 0..) |c, i| if (c != ch) return i;
    return line.len;
}

fn inlineStyles(line: S, kinds: []u16, base: u16, depth: u8) void {
    @memset(kinds, base);
    if (depth >= 6) return;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '[') {
            // Bounded lookahead keeps malformed input cheap on every edit.
            const window = line[i..@min(line.len, i + 1024)];
            const mid = std.mem.find(u8, window, "](") orelse continue;
            const end = std.mem.findScalarPos(u8, window, mid + 2, ')') orelse continue;
            kinds[i] = base | marker;
            inlineStyles(window[1..mid], kinds[i + 1 .. i + mid], base | link, depth + 1);
            @memset(kinds[i + mid .. i + end + 1], base | marker);
            i += end;
            continue;
        }
        if (c != '*' and c != '_' and c != '~' and c != '`') continue;
        if (c == '_' and i > 0 and std.ascii.isAlphanumeric(line[i - 1])) continue;
        const count = repeat(line[i..], c);
        const start = i;
        i += count - 1;
        if (count > 3 or (c == '~' and count != 2) or i + 1 >= line.len) continue;
        if (c != '`' and std.ascii.isWhitespace(line[i + 1])) continue;
        const end = std.mem.findPos(u8, line[0..@min(line.len, i + 1024)], i + 1, line[start .. i + 1]) orelse continue;
        if (end == i + 1 or (c != '`' and std.ascii.isWhitespace(line[end - 1]))) continue;
        const flag: u16 = if (c == '`') code else if (c == '~') strike else switch (count) {
            1 => italic,
            2 => strong,
            else => strong | italic,
        };
        @memset(kinds[start .. i + 1], base | marker);
        if (c == '`') @memset(kinds[i + 1 .. end], base | code) else inlineStyles(line[i + 1 .. end], kinds[i + 1 .. end], base | flag, depth + 1);
        @memset(kinds[end .. end + count], base | marker);
        i = end + count - 1;
    }
}

pub fn classify(src: S, kinds: []u16) void {
    @memset(kinds, 0);
    var lines = std.mem.splitScalar(u8, src, '\n');
    var fence: S = "";
    var offset: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        var out = kinds[offset + raw.len - line.len .. offset + raw.len];
        offset += raw.len + 1;
        if (line.len == 0) continue;
        if (fence.len > 0) {
            if (repeat(line, fence[0]) >= fence.len) {
                fence = "";
                @memset(out, marker);
            } else @memset(out, code);
            continue;
        }
        if (line[0] == '`' or line[0] == '~') {
            const n = repeat(line, line[0]);
            if (n >= 3) {
                fence = line[0..n];
                @memset(out, marker);
                continue;
            }
        }
        var base: u16 = 0;
        var skip: usize = 0;
        const hashes = repeat(line, '#');
        if (hashes > 0 and hashes <= 6 and hashes < line.len and line[hashes] == ' ') {
            base = @intCast(hashes);
            skip = hashes;
            @memset(out[0..skip], marker | base);
        } else if (line[0] == '>') {
            base = italic;
            skip = repeat(line, '>');
            @memset(out[0..skip], bullet);
        } else {
            var n: usize = 0;
            while (n < line.len and std.ascii.isDigit(line[n])) n += 1;
            if (n + 1 < line.len and line[n + 1] == ' ' and (if (n == 0) line[0] == '-' or line[0] == '*' or line[0] == '+' else line[n] == '.' or line[n] == ')')) {
                skip = n + 1;
                if (line.len >= skip + 4 and line[skip + 1] == '[' and line[skip + 3] == ']') {
                    if (line[skip + 2] == 'x' or line[skip + 2] == 'X') base = strike;
                    skip += 4;
                }
                @memset(out[0..skip], bullet);
            }
        }
        inlineStyles(line[skip..], out[skip..], base, 0);
    }
}
