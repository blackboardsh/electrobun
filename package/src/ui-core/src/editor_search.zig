//! Shared literal and regular-expression search for native and browser code editors. Offsets in the
//! editing engine are UTF-8 byte offsets. Line and column numbers start at 1.
const std = @import("std");
pub const Command = enum(u8) { next, previous, replace, all, go, conflict, current, incoming, both, preview, select_all, clear, scope };
pub const Options = struct { exact: bool = false, whole_word: bool = false, keep_focus: bool = false, regex: bool = false, preserve_case: bool = false, selection_only: bool = false };
pub const Scope = struct {
    start: u32,
    end: u32,
    // Offset changes are staged until an edit actually commits.
    delta: i64 = 0,
    pub fn before(_: void, a: Scope, b: Scope) bool {
        return a.start < b.start;
    }
};
pub const Range = struct { anchor: u32, caret: u32 };
pub const Matches = struct {
    ranges: std.ArrayList(Range) = .empty,
    limit: usize,
    // Display-only decorations have a separate budget. Find Next and the
    // count still see the full document. Never silently truncate an edit.
    decorations: bool = false,
    fn add(self: *Matches, a: std.mem.Allocator, start: usize, end: usize) !void {
        if (self.ranges.items.len >= self.limit) {
            if (self.decorations) return;
            return error.EditTooLarge;
        }
        try self.ranges.append(a, .{ .anchor = @intCast(start), .caret = @intCast(end) });
    }
};
pub const Result = struct {
    anchor: usize,
    caret: usize,
    count: usize = 0,
    ordinal: usize = 0,
    replaced: usize = 0,
    output: ?[]u8 = null,

    pub fn label(self: Result, buf: []u8) []const u8 {
        if (self.replaced != 0) return std.fmt.bufPrint(buf, "Replaced {d}", .{self.replaced}) catch "";
        if (self.ordinal != 0) return std.fmt.bufPrint(buf, "{d} of {d}", .{ self.ordinal, self.count }) catch "";
        return "No matches";
    }
};
fn fold(c: u8, exact: bool) u8 {
    return if (exact) c else std.ascii.toLower(c);
}
// Keep the same identifier boundaries for Find, double-click and Cmd+D.
pub fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
fn go(text: []const u8, query: []const u8) !Result {
    var parts = std.mem.splitScalar(u8, query, ':');
    var line = std.fmt.parseInt(usize, parts.next().?, 10) catch return error.InvalidLocation;
    var column = if (parts.next()) |c| std.fmt.parseInt(usize, c, 10) catch return error.InvalidLocation else @as(usize, 1);
    if (line == 0 or column == 0 or parts.next() != null) return error.InvalidLocation;
    var p: usize = 0;
    while (line > 1) : (line -= 1) p = (std.mem.indexOfScalarPos(u8, text, p, '\n') orelse return error.InvalidLocation) + 1;
    while (column > 1 and p < text.len and text[p] != '\n' and text[p] != '\r') : (column -= 1) p += try std.unicode.utf8ByteSequenceLength(text[p]);
    return .{ .anchor = p, .caret = p };
}

pub fn run(a: std.mem.Allocator, text: []const u8, lo: usize, hi: usize, cmd: Command, query: []const u8, replacement: []const u8, exact: bool, limit: usize) !Result {
    return runWithOptions(a, text, lo, hi, cmd, query, replacement, .{ .exact = exact }, limit, null);
}

const regex = @import("editor_regex.zig");

// Like case-insensitive search, case shaping changes ASCII letters only.
// Treat matching snake/kebab components separately (HTTP_api -> JSON_key).
fn shapeCase(source: []const u8, output: []u8) void {
    if (source.len == 0 or output.len == 0) return;
    const dash = std.mem.countScalar(u8, source, '-');
    const under = std.mem.countScalar(u8, source, '_');
    const kebab = dash != 0 and dash == std.mem.countScalar(u8, output, '-');
    const snake = under != 0 and under == std.mem.countScalar(u8, output, '_');
    if (kebab != snake) {
        const sep: u8 = if (kebab) '-' else '_';
        var source_parts = std.mem.splitScalar(u8, source, sep);
        var start: usize = 0;
        while (source_parts.next()) |part| {
            const end = std.mem.indexOfScalarPos(u8, output, start, sep) orelse output.len;
            shapeCase(part, output[start..end]);
            start = end + 1;
        }
        return;
    }
    var upper = false;
    var lower = false;
    for (source) |ch| {
        lower = lower or std.ascii.isLower(ch);
        upper = upper or std.ascii.isUpper(ch);
    }
    if (!lower or !upper) {
        for (output) |*ch| ch.* = if (!lower) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
    } else if (std.ascii.isUpper(source[0])) output[0] = std.ascii.toUpper(output[0]) else if (std.ascii.isLower(source[0])) output[0] = std.ascii.toLower(output[0]);
}

// Share navigation, hit capture and atomic replacement for both matchers.
// This state borrows the document. Allocate text only for an actual edit.
const Collector = struct {
    a: std.mem.Allocator,
    text: []const u8,
    lo: usize,
    hi: usize,
    cmd: Command,
    replacement: []const u8,
    limit: usize,
    matches: ?*Matches,
    result: Result,
    first: Range = undefined,
    last: Range = undefined,
    out: std.ArrayList(u8) = .empty,
    copied: usize = 0,
    expansion_budget: usize = 16 * 1024 * 1024,
    preserve_case: bool,
    scopes: []Scope,
    scope_index: usize = 0,

    fn inScope(c: *Collector, start: usize, end: usize) bool {
        if (c.scopes.len == 0) return true;
        while (c.scope_index < c.scopes.len) {
            const scope = c.scopes[c.scope_index];
            if (start < scope.start) return false;
            if (start <= scope.end) return end <= scope.end;
            c.scope_index += 1;
        }
        return false;
    }

    fn append(c: *Collector, bytes: []const u8) !void {
        if (bytes.len > c.limit - c.out.items.len) return error.EditTooLarge;
        try c.out.appendSlice(c.a, bytes);
    }

    fn expand(c: *Collector, hit: *const regex.Hit, groups: usize) !void {
        const repl = c.replacement;
        // Empty capture substitutions can take work without producing bytes.
        if (repl.len > c.expansion_budget) return error.RegexLimit;
        c.expansion_budget -= repl.len;
        var at: usize = 0;
        var start: usize = 0;
        while (at + 1 < repl.len) : (at += 1) {
            const token = repl[at + 1];
            const value: []const u8 = switch (repl[at]) {
                '\\' => switch (token) {
                    'n' => "\n",
                    't' => "\t",
                    'r' => "\r",
                    '\\' => "\\",
                    else => continue,
                },
                '$' => switch (token) {
                    '$' => "$",
                    '0', '&' => c.text[hit.start..hit.end],
                    '1'...'9' => blk: {
                        if (token - '0' > groups) continue;
                        const i = 2 * (token - '1');
                        const a = hit.marks[i];
                        const b = hit.marks[i + 1];
                        break :blk if (a < b and b <= hit.end) c.text[a..b] else "";
                    },
                    else => continue,
                },
                else => continue,
            };
            try c.append(repl[start..at]);
            try c.append(value);
            start = at + 2;
            at += 1;
        }
        try c.append(repl[start..]);
    }

    fn add(c: *Collector, start: usize, end: usize, hit: ?*const regex.Hit, groups: usize) !void {
        if (c.matches) |list| try list.add(c.a, start, end);
        const r = &c.result;
        const range = Range{ .anchor = @intCast(start), .caret = @intCast(end) };
        if (r.count == 0) c.first = range;
        c.last = range;
        r.count += 1;
        if (c.cmd == .all or (c.cmd == .replace and c.lo == start and c.hi == end)) {
            try c.append(c.text[c.copied..start]);
            const at = c.out.items.len;
            if (hit) |h| try c.expand(h, groups) else try c.append(c.replacement);
            if (c.preserve_case) shapeCase(c.text[start..end], c.out.items[at..]);
            if (c.scopes.len != 0) c.scopes[c.scope_index].delta += @as(i64, @intCast(c.out.items.len - at)) - @as(i64, @intCast(end - start));
            c.copied = end;
            r.replaced += 1;
            if (r.replaced == 1) r.caret = c.out.items.len;
            return;
        }
        // Later hits still count, but their offsets are in the old buffer.
        // A replacement's byte caret must stay in the new buffer.
        if (r.replaced != 0) return;
        const again = start == end and start == c.lo and c.lo == c.hi;
        const eligible = switch (c.cmd) {
            .preview, .select_all => start >= c.lo,
            .previous => end <= c.lo and !again,
            else => start >= c.hi and !again,
        };
        if (eligible and (c.cmd == .previous or r.ordinal == 0)) {
            r.ordinal = r.count;
            r.anchor = start;
            r.caret = end;
        }
    }

    fn finish(c: *Collector) !Result {
        const r = &c.result;
        if (r.replaced > 0) {
            try c.append(c.text[c.copied..]);
            r.output = try c.out.toOwnedSlice(c.a);
            r.anchor = r.caret;
        } else if (r.count != 0 and r.ordinal == 0) {
            const wrap = if (c.cmd == .previous) c.last else c.first;
            r.ordinal = if (c.cmd == .previous) r.count else 1;
            r.anchor = wrap.anchor;
            r.caret = wrap.caret;
        }
        return r.*;
    }
};

pub fn runWithOptions(a: std.mem.Allocator, text: []const u8, lo: usize, hi: usize, cmd: Command, query: []const u8, replacement: []const u8, options: Options, limit: usize, matches: ?*Matches) !Result {
    return runScoped(a, text, lo, hi, cmd, query, replacement, options, limit, matches, &.{});
}

pub fn runScoped(a: std.mem.Allocator, text: []const u8, lo: usize, hi: usize, cmd: Command, query: []const u8, replacement: []const u8, options: Options, limit: usize, matches: ?*Matches, scopes: []Scope) !Result {
    if (options.selection_only and scopes.len == 0) return error.EmptySelection;
    for (scopes) |*scope| scope.delta = 0;
    const exact = options.exact;
    if (cmd == .clear) return .{ .anchor = lo, .caret = hi };
    if (cmd == .conflict or cmd == .current or cmd == .incoming or cmd == .both) return @import("editor_merge.zig").run(a, text, lo, hi, cmd, limit);
    if (query.len == 0) return error.EmptyQuery;
    if (cmd == .go) return go(text, query);
    if (options.regex and query.len > regex.pattern_limit) return error.RegexLimit;
    if (!std.unicode.utf8ValidateSlice(query) or !std.unicode.utf8ValidateSlice(replacement)) return error.InvalidUtf8;
    var collector = Collector{ .scopes = scopes, .preserve_case = options.preserve_case and (!options.regex or std.mem.indexOfScalar(u8, replacement, '$') == null), .a = a, .text = text, .lo = lo, .hi = hi, .cmd = cmd, .replacement = replacement, .limit = limit, .matches = matches, .result = .{ .anchor = lo, .caret = hi } };
    defer collector.out.deinit(a);
    // A toggled regex option should not make ordinary literal searches
    // through large buffers pay the VM cost. Keep replacement expansion.
    if (options.regex and std.mem.indexOfAny(u8, query, "\\^$.|?*+()[]{}") != null) {
        var m: regex.Matcher = undefined;
        try m.init(a, text, query, exact, options.whole_word);
        defer m.deinit();
        if (scopes.len != 0) m.from = scopes[0].start;
        while (m.nextMatch()) |hit| {
            if (collector.inScope(hit.start, hit.end)) try collector.add(hit.start, hit.end, &hit, m.groups);
        }
        return collector.finish();
    }
    if (query.len > text.len) return collector.result;
    // Prefix table avoids repeatedly comparing a long common prefix in
    // generated sources. Reset after each hit for non-overlapping edits.
    const prefix = try a.alloc(usize, query.len);
    defer a.free(prefix);
    prefix[0] = 0;
    var j: usize = 0;
    for (1..query.len) |i| {
        const c = fold(query[i], exact);
        while (j != 0 and c != fold(query[j], exact)) j = prefix[j - 1];
        if (c == fold(query[j], exact)) j += 1;
        prefix[i] = j;
    }
    j = 0;
    for (text, 0..) |raw, i| {
        const c = fold(raw, exact);
        while (j != 0 and c != fold(query[j], exact)) j = prefix[j - 1];
        if (c == fold(query[j], exact)) j += 1;
        if (j != query.len) continue;
        const start = i + 1 - query.len;
        if (!collector.inScope(start, i + 1) or (options.whole_word and ((start != 0 and isWordChar(text[start - 1])) or (i + 1 < text.len and isWordChar(text[i + 1]))))) {
            // A rejected hit can overlap a valid one. Continue the prefix
            // search instead of skipping a full query length.
            j = prefix[j - 1];
            continue;
        }
        j = 0;
        if (options.regex and (cmd == .replace or cmd == .all)) {
            try collector.add(start, i + 1, &.{ .start = start, .end = i + 1 }, 0);
        } else try collector.add(start, i + 1, null, 0);
    }
    return collector.finish();
}

test "editor search wraps, respects case and navigates by Unicode column" {
    const a = std.testing.allocator;
    const text = "Aba aba\n🐇hi";
    const n = try run(a, text, 4, 7, .next, "aba", "", false, 100);
    try std.testing.expect(n.count == 2 and n.anchor == 0 and n.ordinal == 1);
    const p = try run(a, text, 0, 0, .previous, "aba", "", true, 100);
    try std.testing.expect(p.count == 1 and p.anchor == 4);
    const g = try run(a, text, 0, 0, .go, "2:2", "", false, 100);
    try std.testing.expectEqualStrings("hi", text[g.caret..]);
    try std.testing.expectError(error.InvalidLocation, run(a, text, 0, 0, .go, "3", "", false, 100));
}
test "editor search replacements are bounded, non-overlapping and literal" {
    const a = std.testing.allocator;
    const r = try run(a, "aaaaa", 0, 0, .all, "aa", "🐇", false, 20);
    defer a.free(r.output.?);
    try std.testing.expectEqualStrings("🐇🐇a", r.output.?);
    try std.testing.expectEqual(2, r.replaced);
    try std.testing.expectError(error.EditTooLarge, run(a, "aaaaa", 0, 0, .all, "aa", "🐇", false, 8));
    const one = try run(a, "foo foo", 4, 7, .replace, "foo", "", false, 100);
    defer a.free(one.output.?);
    try std.testing.expectEqualStrings("foo ", one.output.?);
    try std.testing.expectEqual(4, one.caret);
}

test "editor regex captures, optional alternatives and replacement escapes retain exact UTF-8 bytes" {
    const t = std.testing;
    const a = t.allocator;
    const source = "x42: 🐇\r\nkey2: 雪\nother";
    const pattern = "^(\\w+?)(\\d{1,3}):\\s*([^\\r\\n]+)$";
    const opts = Options{ .regex = true };
    const p = try runWithOptions(a, source, 0, 0, .preview, pattern, "", opts, 100, null);
    try t.expectEqual(@as(usize, 2), p.count);
    try t.expectEqualStrings("x42: 🐇", source[p.anchor..p.caret]);
    const n = try runWithOptions(a, source, 0, p.caret, .next, pattern, "", opts, 100, null);
    try t.expectEqualStrings("key2: 雪", source[n.anchor..n.caret]);
    const r = try runWithOptions(a, source, 0, 0, .all, pattern, "$3\\t$1[$2] $$", opts, 100, null);
    defer a.free(r.output.?);
    try t.expectEqualStrings("🐇\tx[42] $\r\n雪\tkey[2] $\nother", r.output.?);
    const one = try runWithOptions(a, source, n.anchor, n.caret, .replace, pattern, "$&=$0", opts, 100, null);
    defer a.free(one.output.?);
    try t.expectEqualStrings("x42: 🐇\r\nkey2: 雪=key2: 雪\nother", one.output.?);
    try t.expectError(error.EditTooLarge, runWithOptions(a, source, 0, 0, .all, pattern, "$1$2$3", opts, 2, null));
}

test "editor regex empty matches, CRLF line anchors and Unicode scalars advance deterministically" {
    const a = std.testing.allocator;
    const text = "🐇\r\nZ";
    const opts = Options{ .regex = true };
    const r = try runWithOptions(a, text, 0, 0, .all, "^|$", "/", opts, 100, null);
    defer a.free(r.output.?);
    try std.testing.expectEqualStrings("/🐇/\r\n/Z/", r.output.?);
    const n = try runWithOptions(a, text, 0, 0, .next, "^", "", opts, 100, null);
    try std.testing.expect(n.anchor == 6 and n.caret == 6);
    const p = try runWithOptions(a, text, 6, 6, .previous, "^", "", opts, 100, null);
    try std.testing.expect(p.anchor == 0 and p.caret == 0);
    const all = try runWithOptions(a, text, 0, 0, .all, ".", "<$0>", opts, 100, null);
    defer a.free(all.output.?);
    try std.testing.expectEqualStrings("<🐇>\r\n<Z>", all.output.?);
    const optional = try runWithOptions(a, "ba b", 0, 0, .all, "(?:(b)|a)+", "<$1>", opts, 100, null);
    defer a.free(optional.output.?);
    try std.testing.expectEqualStrings("<> <b>", optional.output.?);
}

test "editor single replacement never moves the new byte caret into a later pre-edit hit" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |use_regex| {
        const r = try runWithOptions(a, "x x x", 0, 1, .replace, "x", "🐇", .{ .regex = use_regex }, 100, null);
        defer a.free(r.output.?);
        try std.testing.expectEqualStrings("🐇 x x", r.output.?);
        try std.testing.expect(r.anchor == 4 and r.caret == 4 and r.replaced == 1);
    }
}

test "selection-limited search shapes static replacement case per hit" {
    const a = std.testing.allocator;
    const contents = "cat Cat cat CAT cAt cat";
    var scopes = [_]Scope{ .{ .start = 4, .end = 11 }, .{ .start = 12, .end = 19 } };
    const r = try runScoped(a, contents, 4, 11, .all, "cat", "bunny", .{ .selection_only = true, .preserve_case = true }, 120, null, &scopes);
    defer a.free(r.output.?);
    try std.testing.expectEqualStrings("cat Bunny bunny BUNNY bunny cat", r.output.?);
    try std.testing.expectEqual(@as(i64, 4), scopes[1].delta);
    const shaped = try runWithOptions(a, "API_Version v-NAME", 0, 0, .all, "api_version", "web_method", .{ .preserve_case = true }, 100, null);
    defer a.free(shaped.output.?);
    try std.testing.expectEqualStrings("WEB_Method v-NAME", shaped.output.?);
    try std.testing.expectError(error.EmptySelection, runWithOptions(a, contents, 0, 0, .all, "cat", "bunny", .{ .selection_only = true }, 120, null));
    scopes[0] = .{ .start = 1, .end = 3 };
    const overlap = try runScoped(a, "aaa", 0, 0, .all, "aa", "b", .{ .selection_only = true }, 100, null, scopes[0..1]);
    defer a.free(overlap.output.?);
    try std.testing.expectEqualStrings("ab", overlap.output.?);
}
