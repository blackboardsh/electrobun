//! Inline Markdown images are editing atoms, never image requests. The host
//! decides whether to fetch anything and can bind a pre-registered pixel
//! slot to exactly one occurrence in exactly one editor.
const std = @import("std");
const md = @import("markdown.zig");
const blocks = @import("markdown_blocks.zig");
const A = std.mem.Allocator;
const S = []const u8;

pub const Mode = enum(u8) { initial, loading, failed, loaded, blocked };

pub const Entry = struct {
    source: md.Image,
    raw: S,
    id: u32,
    mode: Mode = .initial,
    slot: S = "",
};

/// Unescape the presentation fields only. The raw Markdown is never
/// normalized, including backslashes, angle brackets or title delimiters.
pub fn unescape(a: A, s: S) !S {
    const out = try a.alloc(u8, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) i += 1;
        out[n] = s[i];
        n += 1;
    }
    return out[0..n];
}

/// Only a hint for showing the consent button. The trusted host must still
/// validate the destination and the actual user gesture before fetching.
pub fn external(url: S) bool {
    const authority = if (std.ascii.startsWithIgnoreCase(url, "https://")) url[8..] else if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return false;
    const host = authority[0 .. std.mem.indexOfAny(u8, authority, "/?#") orelse authority.len];
    if (host.len == 0 or std.mem.indexOfScalar(u8, host, '@') != null) return false;
    for (authority) |c| if (c <= 32 or c == 127 or c == '\\') return false;
    return true;
}

pub const State = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    length: usize = 0,
    dirty: bool = true,

    pub fn init(a: A) State {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }

    pub fn deinit(s: *State, a: A) void {
        for (s.entries) |item| a.free(item.slot);
        s.arena.deinit();
    }

    /// Shift only ranges outside the actual replaced bytes. Guessing by URL
    /// or a longest common prefix would transfer consent between duplicates.
    /// Multiple edits can arrive before the next frame.
    pub fn changed(s: *State, len: usize, range: ?[2]u32) void {
        s.dirty = true;
        const prior = s.length;
        s.length = len;
        for (s.entries) |*item| {
            const r = range orelse {
                item.id = 0;
                continue;
            };
            if (item.id == 0 or item.source.end <= r[0]) continue;
            if (item.source.start < r[1] or prior - item.source.start > len) {
                item.id = 0;
                continue;
            }
            item.source.start = @intCast(len - (prior - item.source.start));
            item.source.end = @intCast(len - (prior - item.source.end));
        }
    }

    /// The inline layout may supply its parse directly. A host enumerating
    /// before layout gets the same parser, operating on the latest edit.
    pub fn sync(s: *State, a: A, text: S, parsed: ?[]const md.Image, sequence: *u32) !void {
        if (!s.dirty) return;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const spans = parsed orelse blk: {
            if (std.mem.indexOf(u8, text, "![") == null) break :blk &[_]md.Image{};
            var images: md.ImageList = .empty;
            const kinds = try tmp.alloc(u16, text.len);
            _ = try md.visualImages(text, kinds, tmp, null, try blocks.blocks(tmp, text), &images);
            break :blk images.items;
        };

        var fresh = State.init(a);
        errdefer fresh.deinit(a);
        const storage = fresh.arena.allocator();
        const entries = try storage.alloc(Entry, spans.len);
        var old: usize = 0;
        for (spans, 0..) |span, i| {
            const entry = &entries[i];
            entry.* = .{
                .source = .{
                    .start = span.start,
                    .end = span.end,
                    .alt = try unescape(storage, span.alt),
                    .title = try unescape(storage, span.title),
                    .url = try unescape(storage, span.url),
                },
                .raw = try storage.dupe(u8, text[span.start..span.end]),
                .id = 0,
            };
            fresh.entries = entries[0 .. i + 1];
            while (old < s.entries.len and (s.entries[old].id == 0 or s.entries[old].source.start < span.start)) old += 1;
            if (old < s.entries.len) {
                const previous = s.entries[old];
                if (previous.source.start == span.start and previous.source.end == span.end and std.mem.eql(u8, entry.raw, previous.raw)) {
                    entry.id = previous.id;
                    entry.mode = previous.mode;
                    entry.slot = try a.dupe(u8, previous.slot);
                    old += 1;
                    continue;
                }
            }
            sequence.* +%= 1;
            if (sequence.* == 0) sequence.* = 1;
            entry.id = sequence.*;
        }
        fresh.dirty = false;
        fresh.length = text.len;
        s.deinit(a);
        s.* = fresh;
    }
};

const layout = @import("layout.zig");
const geom = @import("geom.zig");
const font = @import("text/font.zig");
const Style = @import("style.zig").Style;
const Rect = geom.Rect;
pub const label_size = 12;

pub const Label = struct {
    glyphs: []const font.Glyph = &.{},
    width: f32 = 0,

    fn shape(L: *layout.Layout, a: A, fid: font.FontId, text: S) !Label {
        var glyphs: std.ArrayList(font.Glyph) = .empty;
        try L.shapeCached(fid, text, &glyphs, a);
        var width: f32 = 0;
        for (glyphs.items) |g| width += g.advance;
        return .{ .glyphs = glyphs.items, .width = width };
    }
};

/// A line-breaking atomic box with a text byte range. Only real image
/// occurrences need this extra storage, regardless of the document size.
pub const Box = struct {
    start: u32,
    end: u32,
    id: u32,
    fragment: ?u32 = null,
    width: f32 = 0,
    height: f32 = 0,
    slot: S = "",
    fallback: Rect = .{},
    button: Rect = .{},
    label: Label = .{},
    action: Label = .{},
    baseline: f32 = 0,
    loading: bool = false,

    pub fn measure(L: *layout.Layout, a: A, style: *const Style, avail: ?f32, source: md.Image, entry: ?Entry) !Box {
        const limit = @max(1, avail orelse std.math.inf(f32));
        const mode = if (entry) |item| item.mode else Mode.initial;
        var box = Box{ .start = source.start, .end = source.end, .id = if (entry) |item| item.id else 0 };
        if (mode == .loaded) {
            // Slots come from the host binding, never from source.url.
            const slot = entry.?.slot;
            if (L.hooks.registered_size) |lookup| if (lookup(L.hooks.ctx, slot)) |size| {
                const scale = @min(1, limit / size[0], 600 / size[1]);
                box.width = scale * size[0];
                box.height = scale * size[1];
                box.slot = try a.dupe(u8, slot);
                return box;
            };
        }

        var spec = layout.fontSpec(style);
        spec.size = label_size;
        const fid = L.fonts.resolve(spec);
        const m = L.fonts.metrics(fid);
        const height = @max(22, @ceil(m.ascent + m.descent) + 6);
        const src = if (entry) |item| item.source else source;
        box.baseline = (height + m.ascent - m.descent) / 2;
        box.label = try Label.shape(L, a, fid, if (src.alt.len > 0) src.alt else "Image");
        box.width = @min(limit, @ceil(box.label.width) + 16);
        box.height = height;
        box.fallback = .{ .w = box.width, .h = height };
        if (mode == .blocked or !external(src.url)) return box;

        box.loading = mode == .loading;
        const title = switch (mode) {
            .loading => "Loading…",
            .failed, .loaded => "Retry external image",
            else => "Load external image",
        };
        box.action = try Label.shape(L, a, fid, title);
        if (box.action.width + 16 > limit) {
            const compact = switch (mode) {
                .loading => "…",
                .failed, .loaded => "Retry",
                else => "Load",
            };
            box.action = try Label.shape(L, a, fid, compact);
        }
        const w = @min(limit, @ceil(box.action.width) + 16);
        const gap = 6;
        // A narrow pane can still show the full intent of the button
        // without splitting the atom across editable lines.
        if (box.width + gap + w > limit) {
            box.button = .{ .y = height + 3, .w = w, .h = height };
            box.width = @max(box.width, w);
            box.height = box.button.bottom();
        } else {
            box.button = .{ .x = box.width + gap, .w = w, .h = height };
            box.width = box.button.right();
        }
        return box;
    }
};
