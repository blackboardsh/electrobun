//! Markdown live editing styles. Never interpret HTML or fetch a link. Every
//! run addresses the original source, including editable delimiter bytes.
const std = @import("std");
const blocks = @import("markdown_blocks.zig");
const Style = @import("style.zig").Style;
const typography = @import("markdown_style.zig");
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
// Presentation bits live above the composable text styles. Layout and
// editing use the same source coordinates, including hidden delimiters.
const hide = 1024;
const open = 2048;
const close_marker = 4096;
const glyph_mask = 7 << 13;
const dot = 1 << 13;
const quote = 2 << 13;
const unchecked = 3 << 13;
const checked = 4 << 13;
// Separate head and continuation tags keep adjacent images indivisible
// without consuming any UTF-8 source bytes or introducing editable sentinels.
const image_head = 5 << 13;
const image_body = 6 << 13;
const quote_text = 7 << 13;
// Header cells are distinct from strong spans within a cell. These flags
// never occur together for an ordinary Markdown run.
const table_header = marker | bullet;

pub fn blockMarker(kind: u16) typography.Marker {
    return switch (kind & glyph_mask) {
        quote => .quote,
        checked => .checked,
        unchecked => .unchecked,
        else => .none,
    };
}

pub fn headingLevel(kind: u16) u16 {
    return kind & heading;
}

pub fn imageStart(kind: u16) bool {
    return kind & glyph_mask == image_head;
}

pub fn imageBody(kind: u16) bool {
    return kind & glyph_mask == image_body;
}

/// Metadata borrows the original source. No URL reaches the image loader.
pub const Image = struct {
    start: u32,
    end: u32,
    alt: S,
    title: S,
    url: S,
};

pub const ImageList = std.ArrayList(Image);

pub fn hidden(kind: u16) bool {
    return kind & hide != 0;
}
pub fn opening(kind: u16) bool {
    return kind & open != 0;
}
pub fn closing(kind: u16) bool {
    return kind & close_marker != 0;
}
pub fn replacement(kind: u16) ?S {
    return switch (kind & glyph_mask) {
        dot => "•",
        quote => "▎",
        unchecked => "☐",
        checked => "☑",
        else => null,
    };
}

pub const Pair = struct { start: usize, body: usize, end_body: usize, end: usize };

pub fn enabled(value: ?S) bool {
    const v = value orelse return false;
    return !std.mem.eql(u8, v, "0") and !std.ascii.eqlIgnoreCase(v, "false");
}

pub fn styled(base: *const Style, kind: u16) Style {
    return styledBlock(base, kind, null);
}

pub fn styledBlock(base: *const Style, kind: u16, options: ?*const typography.Metrics) Style {
    var s = base.*;
    const size = [_]f32{ 1, 1.75, 1.5, 1.32, 1.18, 1.1, 1 };
    const header = options != null and kind & table_header == table_header;
    if (kind & heading != 0) {
        s.font_size *= if (options) |m| m.heading_sizes[kind & heading] else size[kind & heading];
        s.line_height = .{ .number = if (options) |m| m.heading_height else 1.5 };
    }
    if (options) |m| {
        if (header) s.font_weight = m.header_weight;
        if (kind & heading != 0) s.font_weight = m.heading_weight;
        if (kind & strong != 0) s.font_weight = m.strong_weight;
        if (kind & glyph_mask == quote_text or kind & heading == 6)
            s.color = typography.color(base, "--markdown-quote-color", base.color);
    } else if (kind & (strong | heading | bullet) != 0) s.font_weight = @max(700, s.font_weight);
    if (kind & italic != 0) s.font_style = .italic;
    if (kind & code != 0) s.font_family = &.{"monospace"};
    if (kind & (link | code) != 0 or (!header and kind & bullet != 0)) {
        const light_ink = @as(u16, s.color.r) + s.color.g + s.color.b > 380;
        const alpha = s.color.a;
        s.color = if (kind & code != 0)
            if (light_ink) Color.rgba(118, 222, 194, alpha) else Color.rgba(6, 106, 91, alpha)
        else
            s.accent_color orelse if (light_ink) Color.rgba(122, 186, 255, alpha) else Color.rgba(34, 86, 186, alpha);
    }
    if (!header and kind & marker != 0) s.color.a = @intCast(@as(u16, s.color.a) * 55 / 100);
    if (kind & link != 0) s.text_decoration.underline = true;
    if (kind & strike != 0) s.text_decoration.line_through = true;
    s.text_decoration_color = s.color;
    return s;
}

fn repeat(line: S, ch: u8) usize {
    for (line, 0..) |c, i| if (c != ch) return i;
    return line.len;
}

pub const Span = struct {
    start: u32,
    end: u32,
    action: union(enum) { url: S, task: u8 },
};

const Target = struct {
    close: usize,
    url: S,
    title: S,
    end: usize,
};

fn skipSpace(s: S, p: *usize) void {
    while (p.* < s.len and std.ascii.isWhitespace(s[p.*])) p.* += 1;
}

// Parse one single-line inline link. Keep the URL in source form: host
// adapters decide whether it is an allowed destination.
fn target(s: S, image: bool) ?Target {
    var i: usize = 1;
    var brackets: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == ']') {
            if (brackets == 0) break;
            brackets -= 1;
        }
        if (s[i] == '[') {
            if (!image or brackets == 16) return null;
            brackets += 1;
        }
        if (s[i] == '\\') i += 1;
    }
    const close = i;
    if (i + 1 >= s.len or s[i + 1] != '(') return null;
    i += 2;
    skipSpace(s, &i);
    const angle = i < s.len and s[i] == '<';
    if (angle) i += 1;
    const start = i;
    var nesting: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (image and c == '\\' and i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) {
            i += 1;
            continue;
        }
        if (angle) {
            if (c == '>') break;
            if (c == '<') return null;
        } else {
            if (std.ascii.isWhitespace(c)) break;
            if (c == '(') nesting += 1;
            if (c == ')') {
                if (nesting == 0) break;
                nesting -= 1;
            }
        }
    }
    if (i >= s.len or nesting != 0 or (!image and i == start)) return null;
    const url = s[start..i];
    if (angle) i += 1;
    var caption: S = "";
    const title = i;
    skipSpace(s, &i);
    if (i > title and i < s.len and (s[i] == '"' or s[i] == '\'' or s[i] == '(')) {
        const delimiter = if (s[i] == '(') @as(u8, ')') else s[i];
        i += 1;
        const caption_start = i;
        while (i < s.len and s[i] != delimiter) : (i += 1) {
            if (s[i] == '\\') i += 1;
        }
        if (i >= s.len) return null;
        caption = s[caption_start..i];
        i += 1;
        skipSpace(s, &i);
    }
    if (i >= s.len or s[i] != ')') return null;
    return .{ .close = close, .url = url, .title = caption, .end = i };
}

const Spans = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Span) = .empty,
    rich: bool,
    options: ?*const typography.Metrics,
    pairs: ?*std.ArrayList(Pair),
    images: ?*ImageList,

    fn delimiters(self: *Spans, kinds: []u16, base: u16, offset: usize, start: usize, body: usize, end_body: usize, end: usize) !void {
        const conceal = self.rich and body < end_body;
        @memset(kinds[start..body], if (conceal) hide | open else base | marker);
        @memset(kinds[end_body..end], if (conceal) hide | close_marker else base | marker);
        if (conceal) if (self.pairs) |pairs| try pairs.append(self.a, .{
            .start = offset + start,
            .body = offset + body,
            .end_body = offset + end_body,
            .end = offset + end,
        });
    }
};

fn inlineStyles(line: S, kinds: []u16, base: u16, depth: u8, spans: *Spans, offset: usize) std.mem.Allocator.Error!void {
    @memset(kinds, base);
    if (depth >= 6) return;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '!' and i + 1 < line.len and line[i + 1] == '[') {
            if (spans.images) |images| {
                const label = i + 1;
                const t = target(line[label..@min(line.len, label + 4096)], true) orelse continue;
                const end = label + t.end + 1;
                try images.append(spans.a, .{
                    .start = @intCast(offset + i),
                    .end = @intCast(offset + end),
                    .alt = line[label + 1 .. label + t.close],
                    .url = t.url,
                    .title = t.title,
                });
                kinds[i] = image_head;
                @memset(kinds[i + 1 .. end], image_body);
                i = end - 1;
                continue;
            }
        }
        if (c == '[') {
            // Bounded lookahead keeps malformed input cheap on every edit.
            const window = line[i..@min(line.len, i + 1024)];
            const t = target(window, false) orelse continue;
            if (i > 0 and line[i - 1] == '!') {
                i += t.end;
                continue;
            }
            try spans.list.append(spans.a, .{ .start = @intCast(offset + i + 1), .end = @intCast(offset + i + t.close), .action = .{ .url = try spans.a.dupe(u8, t.url) } });
            try inlineStyles(window[1..t.close], kinds[i + 1 .. i + t.close], base | link, depth + 1, spans, offset + i + 1);
            try spans.delimiters(kinds, base, offset, i, i + 1, i + t.close, i + t.end + 1);
            i += t.end;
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
        if (c == '`') @memset(kinds[i + 1 .. end], base | code) else try inlineStyles(line[i + 1 .. end], kinds[i + 1 .. end], base | flag, depth + 1, spans, offset + i + 1);
        try spans.delimiters(kinds, base, offset, start, i + 1, end, end + count);
        i = end + count - 1;
    }
}

// Bare URI spans keep the original byte offsets for editing.
pub fn autoLinks(src: S, kinds: []u16, a: std.mem.Allocator, existing: []const Span, prefix: S, raw: bool) ![]const Span {
    var spans: std.ArrayList(Span) = .empty;
    var at: usize = 0;
    var next: usize = 0;
    if (prefix.len > 0) while (std.mem.findPos(u8, src, at, prefix)) |start| {
        at = start + prefix.len;
        if (start > 0 and std.mem.findScalar(u8, " \t\r\n([<{\"'*", src[start - 1]) == null) continue;
        if (kinds[start] & (code | link) != 0 or hidden(kinds[start])) continue;
        while (at < src.len and src[at] > 32 and std.mem.findScalar(u8, "<>\"'[](){}*\x60", src[at]) == null and !hidden(kinds[at])) at += 1;
        const url = std.mem.trimEnd(u8, src[start..at], ".,;:!?");
        if (url.len <= prefix.len or url.len > 8192) continue;
        while (next < existing.len and existing[next].start <= start) : (next += 1) try spans.append(a, existing[next]);
        try spans.append(a, .{ .start = @intCast(start), .end = @intCast(start + url.len), .action = .{ .url = try a.dupe(u8, url) } });
        for (kinds[start..][0..url.len]) |*kind| kind.* |= link;
    };
    if (raw) {
        @memset(kinds, 0);
        for (spans.items) |span| @memset(kinds[span.start..span.end], link);
    }
    if (spans.items.len == 0) return existing;
    try spans.appendSlice(a, existing[next..]);
    return spans.items;
}

test "autolink keeps offsets and excludes code and existing links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "(dash://tasks/a), [B](dash://notes/b) \x60a dash://notes/code\x60 dash://notes/c.";
    var kinds: [src.len]u16 = undefined;
    const existing = try visual(src, &kinds, a);
    const spans = try autoLinks(src, &kinds, a, existing, "dash://", false);
    try std.testing.expectEqual(3, spans.len);
    try std.testing.expectEqualStrings("dash://tasks/a", spans[0].action.url);
    try std.testing.expectEqualStrings("dash://notes/b", spans[1].action.url);
    try std.testing.expectEqualStrings("dash://notes/c", spans[2].action.url);
    _ = try classify(src, &kinds, a);
    const raw = try autoLinks(src, &kinds, a, &.{}, "dash://", true);
    try std.testing.expectEqual(3, raw.len);
    try std.testing.expectEqual(link, kinds[1]);
}

pub fn classify(src: S, kinds: []u16, a: std.mem.Allocator) ![]const Span {
    return parse(src, kinds, a, false, null, &.{}, null, null);
}

pub fn visual(src: S, kinds: []u16, a: std.mem.Allocator) ![]const Span {
    return visualBlocks(src, kinds, a, try blocks.blocks(a, src));
}

/// The caller can share one scan between shaping and block geometry.
pub fn visualBlocks(src: S, kinds: []u16, a: std.mem.Allocator, items: []const blocks.Block) ![]const Span {
    return parse(src, kinds, a, true, null, items, null, null);
}

/// Pairs appear inside out so an edit removing the last character in
/// nested formatting can also remove any now-empty wrappers.
pub fn visualWithPairs(src: S, kinds: []u16, a: std.mem.Allocator, pairs: *std.ArrayList(Pair)) ![]const Span {
    return visualWithPairsAndBlocks(src, kinds, a, pairs, try blocks.blocks(a, src));
}

pub fn visualWithPairsAndBlocks(src: S, kinds: []u16, a: std.mem.Allocator, pairs: *std.ArrayList(Pair), items: []const blocks.Block) ![]const Span {
    return parse(src, kinds, a, true, pairs, items, null, null);
}

pub fn visualImages(src: S, kinds: []u16, a: std.mem.Allocator, pairs: ?*std.ArrayList(Pair), items: []const blocks.Block, images: *ImageList) ![]const Span {
    return parse(src, kinds, a, true, pairs, items, images, null);
}

pub fn visualLayout(src: S, kinds: []u16, a: std.mem.Allocator, items: []const blocks.Block, images: ?*ImageList, options: ?*const typography.Metrics) ![]const Span {
    return parse(src, kinds, a, true, null, items, images, options);
}

fn styleTable(src: S, kinds: []u16, grid: blocks.Grid, spans: *Spans) !void {
    // Only cell contents and the breaks between visible rows participate
    // in layout. Trimmed source ranges stay intact for editing and saving.
    @memset(kinds[grid.start..grid.end], hide);
    for (grid.cells, 0..) |cell, i| {
        if (i != 0 and i % grid.columns == 0) {
            const previous = grid.cells[i - 1].end;
            if (std.mem.lastIndexOfScalar(u8, src[previous..cell.start], '\n')) |lf| kinds[previous + lf] = 0;
        }
        const body = src[cell.start..cell.end];
        const styles = kinds[cell.start..cell.end];
        const header: u16 = if (spans.options != null) table_header else strong;
        try inlineStyles(body, styles, if (i < grid.columns) header else 0, 0, spans, cell.start);
        var j: usize = 0;
        while (j + 1 < body.len) : (j += 1) {
            if (body[j] != '\\') continue;
            if (body[j + 1] == '|' and !hidden(styles[j]) and !imageBody(styles[j])) styles[j] = hide;
            j += 1;
        }
    }
}

fn parse(src: S, kinds: []u16, a: std.mem.Allocator, rich: bool, pairs: ?*std.ArrayList(Pair), items: []const blocks.Block, images: ?*ImageList, options: ?*const typography.Metrics) ![]const Span {
    var spans = Spans{ .a = a, .rich = rich, .options = options, .pairs = pairs, .images = images };
    @memset(kinds, 0);
    var lines = std.mem.splitScalar(u8, src, '\n');
    var fence: S = "";
    var offset: usize = 0;
    var block_index: usize = 0;
    var block_end: usize = 0;
    while (lines.next()) |raw| {
        if (offset < block_end) {
            offset += raw.len + 1;
            continue;
        }
        if (block_index < items.len) {
            const item = items[block_index];
            const start = switch (item) {
                inline else => |v| v.start,
            };
            if (offset == start) {
                switch (item) {
                    .code => |block| {
                        @memset(kinds[block.start..block.body], hide | open);
                        @memset(kinds[block.body..block.end_body], code);
                        @memset(kinds[block.end_body..block.end], hide | close_marker);
                        block_end = block.end;
                    },
                    .table => |grid| {
                        try styleTable(src, kinds, grid, &spans);
                        block_end = grid.end;
                    },
                }
                offset += raw.len + 1;
                block_index += 1;
                continue;
            }
        }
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
            if (rich and line.len > hashes + 1) {
                skip += 1;
                @memset(out[0..skip], hide | open);
            } else @memset(out[0..skip], marker | base);
        } else if (line[0] == '>') {
            base = if (options != null) quote_text else italic;
            skip = repeat(line, '>');
            @memset(out[0..skip], if (rich) quote | bullet else bullet);
        } else {
            var n: usize = 0;
            while (n < line.len and std.ascii.isDigit(line[n])) n += 1;
            if (n + 1 < line.len and line[n + 1] == ' ' and (if (n == 0) line[0] == '-' or line[0] == '*' or line[0] == '+' else line[n] == '.' or line[n] == ')')) {
                skip = n + 1;
                if (line.len >= skip + 4 and line[skip + 1] == '[' and line[skip + 3] == ']') {
                    const state = line[skip + 2];
                    if ((state == ' ' or state == 'x' or state == 'X') and (line.len == skip + 4 or std.ascii.isWhitespace(line[skip + 4]))) {
                        const start: u32 = @intCast(offset - 1 - line.len + skip + 1);
                        try spans.list.append(a, .{ .start = start, .end = start + 3, .action = .{ .task = state } });
                        if (state != ' ' and (options == null or options.?.task_strike)) base = strike;
                        skip += 4;
                    }
                }
                if (rich and n == 0) {
                    if (skip == 1) {
                        out[0] = dot | bullet;
                    } else {
                        @memset(out[0..2], hide);
                        @memset(out[2..5], if (line[3] != ' ') checked | bullet else unchecked | bullet);
                    }
                } else @memset(out[0..skip], bullet);
            }
        }
        try inlineStyles(line[skip..], out[skip..], base, 0, &spans, offset - 1 - line.len + skip);
    }
    return spans.list.items;
}

test "markdown labels skip code, image, escaped links and accept titles" {
    const t = std.testing;
    const src =
        \\![image](img) [visible](https://a.test/(path) 'title') `[code](bad)` \[escaped](bad)
        \\~~~
        \\[fence](bad)
        \\~~~
        \\**[東京](<https://b.test> "hello")**
    ;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var kinds: [src.len]u16 = undefined;
    const spans = try classify(src, &kinds, storage.allocator());
    try t.expectEqual(2, spans.len);
    try t.expectEqualStrings("visible", src[spans[0].start..spans[0].end]);
    try t.expectEqualStrings("https://a.test/(path)", spans[0].action.url);
    try t.expectEqualStrings("東京", src[spans[1].start..spans[1].end]);
    try t.expectEqualStrings("https://b.test", spans[1].action.url);
}

test "visual tables retain source spans and never style across cell boundaries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const src = "Title\n| **Item** | Value |\n| :--- | ---: |\n| [a](https://example.org) | b\\|c |\n| **open | end** |\nTail";
    var kinds: [src.len]u16 = undefined;
    const spans = try visual(src, &kinds, arena.allocator());
    var shown: std.ArrayList(u8) = .empty;
    for (src, kinds) |byte, kind| if (!hidden(kind)) {
        try shown.append(arena.allocator(), byte);
    };
    try t.expectEqualStrings("Title\nItemValue\nab|c\n**openend**\nTail", shown.items);
    try t.expectEqual(1, spans.len);
    try t.expectEqualStrings("a", src[spans[0].start..spans[0].end]);
    try t.expectEqualStrings("https://example.org", spans[0].action.url);
    try t.expect(kinds[std.mem.indexOf(u8, src, "Value").?] & strong != 0);
    _ = try classify(src, &kinds, arena.allocator());
    for (kinds) |kind| try t.expect(!hidden(kind));
}

test "only complete visual code fences conceal delimiters and contents stay literal" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const src = "A\n~~~ts\n| x | y |\n| --- | --- |\n[raw](url)\n~~~\nB\n~~~\n~~~\nC\n~~~js\nunfinished";
    var kinds: [src.len]u16 = undefined;
    const spans = try visual(src, &kinds, arena.allocator());
    try t.expectEqual(0, spans.len);
    var shown: std.ArrayList(u8) = .empty;
    for (src, kinds) |byte, kind| if (!hidden(kind)) {
        try shown.append(arena.allocator(), byte);
    };
    try t.expectEqualStrings("A\n| x | y |\n| --- | --- |\n[raw](url)\nB\n\nC\n~~~js\nunfinished", shown.items);
    try t.expectEqual(code, kinds[std.mem.indexOf(u8, src, "raw").?]);
}
