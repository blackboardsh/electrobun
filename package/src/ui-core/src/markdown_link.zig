//! Link dialog edits in UTF-8 source coordinates. Pass a scratch arena for
//! the parse, replacement, and returned slices. Never navigates or fetches.
const std = @import("std");
const md = @import("markdown.zig");
const A = std.mem.Allocator;
const S = []const u8;
const starts = std.ascii.startsWithIgnoreCase;
const invalid = error.InvalidLinkAddress;
const selection = error.InvalidLinkSelection;

pub const Result = struct { text: S, anchor: u32, caret: u32 };

fn explicit(value: S) bool {
    return starts(value, "https://") or starts(value, "http://") or starts(value, "mailto:");
}

fn space(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn trim(value: S) !S {
    var it = (std.unicode.Utf8View.init(value) catch return invalid).iterator();
    var first: ?usize = null;
    var last: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        if (bytes.len == 1 and (std.ascii.isControl(bytes[0]) or bytes[0] == '\\')) return invalid;
        if (!space(std.unicode.utf8Decode(bytes) catch return invalid)) {
            if (first == null) first = it.i - bytes.len;
            last = it.i;
        }
    }
    return value[first orelse 0 .. last];
}

fn hasSpace(value: S) bool {
    var it = std.unicode.Utf8View.initUnchecked(value).iterator();
    while (it.nextCodepoint()) |cp| if (space(cp)) return true;
    return false;
}

fn checkMail(a: A, path: S) !void {
    const raw = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
    for (raw, 0..) |c, i| if (c == '%' and (i + 2 >= raw.len or !std.ascii.isHex(raw[i + 1]) or !std.ascii.isHex(raw[i + 2]))) return invalid;
    const decoded = std.Uri.percentDecodeInPlace(try a.dupe(u8, raw));
    if (!std.unicode.utf8ValidateSlice(decoded) or hasSpace(decoded)) return invalid;
    for (decoded) |c| if (std.ascii.isControl(c)) return invalid;
    var recipients = std.mem.splitScalar(u8, decoded, ',');
    while (recipients.next()) |recipient| {
        const at = std.mem.findScalar(u8, recipient, '@') orelse return invalid;
        if (at == 0 or at + 1 == recipient.len or std.mem.findScalar(u8, recipient[at + 1 ..], '@') != null) return invalid;
    }
}

fn checkHost(authority: S, inferred: bool) !void {
    if (authority.len == 0 or hasSpace(authority) or std.mem.findScalar(u8, authority, '@') != null) return invalid;
    if (authority[0] == '[') {
        _ = std.Io.net.IpAddress.parseLiteral(authority) catch return invalid;
        return;
    }
    const colon = std.mem.findScalar(u8, authority, ':') orelse authority.len;
    var host = authority[0..colon];
    if (colon < authority.len) {
        // A bare scheme with a numeric payload is not a hostname and port.
        if (inferred and !std.ascii.eqlIgnoreCase(host, "localhost") and std.mem.findScalar(u8, host, '.') == null) return invalid;
        const port = authority[colon + 1 ..];
        for (port) |c| if (!std.ascii.isDigit(c)) return invalid;
        _ = std.fmt.parseInt(u16, port, 10) catch return invalid;
    }
    if (std.mem.endsWith(u8, host, ".")) host = host[0 .. host.len - 1];
    if (host.len == 0 or host.len > 253) return invalid;
    var numeric = true;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return invalid;
        for (label) |c| {
            if (c < 128 and !std.ascii.isAlphanumeric(c) and c != '-') return invalid;
            if (!std.ascii.isDigit(c)) numeric = false;
        }
    }
    if (numeric) _ = std.Io.net.IpAddress.parseIp4(host, 0) catch return invalid;
}

fn normalize(a: A, input: S) !S {
    const value = try trim(input);
    if (value.len == 0) return "";
    if (starts(value, "mailto:")) {
        try checkMail(a, value[7..]);
        return value;
    }
    const prefix: S = if (starts(value, "//")) "https:" else if (explicit(value)) "" else "https://";
    const href = if (prefix.len == 0) value else try std.mem.concat(a, u8, &.{ prefix, value });
    const rest = href[if (starts(href, "https://")) @as(usize, 8) else 7..];
    try checkHost(rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len], prefix.len == 8);
    return href;
}

const Link = struct { pair: md.Pair, href: S, start: usize, end: usize, angle: bool };

fn find(a: A, text: S, lo: usize, hi: usize) !?Link {
    if (hi > text.len or text.len > std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(text) or
        (lo < text.len and text[lo] & 0xc0 == 0x80) or (hi < text.len and text[hi] & 0xc0 == 0x80)) return selection;
    var pairs: std.ArrayList(md.Pair) = .empty;
    const spans = try md.visualWithPairs(text, try a.alloc(u16, text.len), a, &pairs);
    for (pairs.items) |p| {
        if (text[p.start] != '[' or hi <= p.start or lo >= p.end) continue;
        if (lo < p.start or hi > p.end) return selection;
        for (spans) |span| {
            if (span.start != p.body or span.end != p.end_body or span.action != .url) continue;
            var start = p.end_body + 2;
            while (std.ascii.isWhitespace(text[start])) start += 1;
            const angle = text[start] == '<';
            const end = start + span.action.url.len + @as(usize, if (angle) 2 else 0);
            return .{ .pair = p, .href = span.action.url, .start = start, .end = end, .angle = angle };
        }
    }
    // Don't split a formatting pair across the new link boundary. A
    // selection can wrap the entire run or sit within its visible body.
    for (pairs.items) |p| {
        if (hi <= p.start or lo >= p.end) continue;
        if (lo <= p.start and hi >= p.end) continue;
        if (lo >= p.body and hi <= p.end_body) continue;
        return selection;
    }
    return null;
}

pub fn current(a: A, text: S, anchor: u32, caret: u32) !S {
    const lo = @min(anchor, caret);
    const hi = @max(anchor, caret);
    if (try find(a, text, lo, hi)) |link| return link.href;
    const selected = trim(text[lo..hi]) catch return "";
    return if (explicit(selected)) selected else "";
}

fn destination(a: A, value: S, angle: bool) !S {
    if (!angle and !hasSpace(value) and std.mem.findAny(u8, value, "()<>") == null) return value;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '<');
    for (value) |c| switch (c) {
        '<' => try out.appendSlice(a, "%3C"),
        '>' => try out.appendSlice(a, "%3E"),
        else => try out.append(a, c),
    };
    try out.append(a, '>');
    return out.items;
}

fn escape(a: A, label: S) !S {
    var out: std.ArrayList(u8) = .empty;
    var escaped = false;
    for (label) |c| {
        if (!escaped and (c == '[' or c == ']')) try out.append(a, '\\');
        try out.append(a, c);
        escaped = c == '\\' and !escaped;
    }
    if (escaped) try out.append(a, '\\');
    return out.items;
}

pub fn apply(a: A, text: S, anchor: u32, caret: u32, href: S) !Result {
    const lo = @min(anchor, caret);
    const hi = @max(anchor, caret);
    const value = try normalize(a, href);
    var start: usize = lo;
    var finish: usize = hi;
    var edited: S = undefined;
    if (try find(a, text, lo, hi)) |link| {
        const p = link.pair;
        if (value.len == 0) {
            edited = try std.mem.concat(a, u8, &.{ text[0..p.start], text[p.body..p.end_body], text[p.end..] });
            start = p.start;
            finish = start + p.end_body - p.body;
        } else {
            edited = try std.mem.concat(a, u8, &.{ text[0..link.start], try destination(a, value, link.angle), text[link.end..] });
            start = p.body;
            finish = p.end_body;
        }
    } else {
        if (value.len == 0) return .{ .text = text, .anchor = anchor, .caret = caret };
        if (std.mem.find(u8, text[lo..hi], "![") != null) return selection;
        const label = try escape(a, if (hi == lo) value else text[lo..hi]);
        if (std.mem.findAny(u8, label, "\r\n") != null) return selection;
        edited = try std.mem.concat(a, u8, &.{ text[0..lo], "[", label, "](", try destination(a, value, false), ")", text[hi..] });
        start += 1;
        finish = start + label.len;
    }
    if (value.len != 0) {
        // Reject edits the visual parser cannot represent, including links
        // inside code fences and destinations beyond its lookahead limit.
        const check = try find(a, edited, start, finish) orelse return selection;
        if (check.pair.body != start or check.pair.end_body != finish) return selection;
    }
    return .{ .text = edited, .anchor = @intCast(if (anchor > caret) finish else start), .caret = @intCast(if (anchor > caret) start else finish) };
}

const t = std.testing;

test "markdown link normalizes common addresses without rewriting paths" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "example.com", "Example.com/Some%20Path?q=one#Section", "example.com:8080/path", "localhost", "localhost:3000/path", "127.0.0.1:8080", "[::1]:8080/path", "bücher.example/title", "example.com/path with spaces" }) |raw| {
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ "https://", raw }), try normalize(a, raw));
    }
    try t.expectEqualStrings("https://example.com/path", try normalize(a, " //example.com/path "));
    for ([_]S{ "HTTP://Example.com/path?x=1#two", "mailto:a@example.com,b@example.com?subject=Hello%20there", "http://localhost:3000" }) |raw| try t.expectEqualStrings(raw, try normalize(a, raw));
    for ([_]S{ "javascript:123", "javascript:alert(1)", "data:123", "https:example.com", "http:/example.com", "file:///tmp", "tel:1234", "https://", "https://example..com", "https://-example.com", "bad address.example", "/relative", "#anchor", "?query", "example.com:99999", "example.com:not-a-port", "999.999.999.999", "https://user:password@example.com", "user@example.com", "https://example.com/\\path", "https://example.com/\x00path", "\nexample.com", "https://example.com/\tpath", "https://example.com/\x7fpath", "mailto:", "mailto:invalid", "mailto:a@example.com,", "mailto:bad%20name@example.com", "mailto:bad%xx@example.com" }) |raw| try t.expectError(invalid, normalize(a, raw));
}

test "markdown link replaces the destination while preserving rich labels and titles" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = "a [**🐇**]( <https://old.com/a b> 'title' ) z\r\n";
    try t.expectEqualStrings("https://old.com/a b", try current(a, original, 5, 5));
    const updated = try apply(a, original, 5, 5, "new.com/a(b)<c>");
    try t.expectEqualStrings("a [**🐇**]( <https://new.com/a(b)%3Cc%3E> 'title' ) z\r\n", updated.text);
    try t.expectEqualStrings("**🐇**", updated.text[updated.anchor..updated.caret]);
    const removed = try apply(a, updated.text, updated.anchor, updated.caret, "  ");
    try t.expectEqualStrings("a **🐇** z\r\n", removed.text);
}

test "markdown link inserts, escapes and unlinks in source coordinates" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const added = try apply(a, "a [tag] b", 7, 2, "example.com/x (y)");
    try t.expectEqualStrings("a [\\[tag\\]](<https://example.com/x (y)>) b", added.text);
    try t.expect(added.anchor > added.caret);
    try t.expectEqualStrings("https://example.com/x (y)", try current(a, added.text, added.anchor, added.caret));
    try t.expectEqualStrings("https://foo.com", try current(a, "https://foo.com", 0, 15));
    try t.expectEqualStrings("[https://foo.com](https://foo.com)", (try apply(a, "", 0, 0, "foo.com")).text);
    try t.expectError(selection, apply(a, "🐇", 1, 2, "foo.com"));
    try t.expectError(selection, apply(a, "a [b](url) c", 0, 4, "foo.com"));
    try t.expectError(selection, apply(a, "`code`", 1, 5, "foo.com"));
}

test "markdown link avoids splitting emphasis and flattening images" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(selection, apply(a, "a **bold**", 0, 6, "example.com"));
    try t.expectError(selection, apply(a, "![photo](image)", 0, 15, "example.com"));
    try t.expectEqualStrings("**[bold](https://example.com)**", (try apply(a, "**bold**", 2, 6, "example.com")).text);
    try t.expectEqualStrings("[**bold**](https://example.com)", (try apply(a, "**bold**", 0, 8, "example.com")).text);
}
