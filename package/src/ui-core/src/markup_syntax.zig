//! Byte-preserving highlighting for HTML, GPU UI templates and CSS.
//! Embedded languages share the editor's palette and source positions.
const std = @import("std");
const syntax = @import("code_syntax.zig");
const Kind = syntax.Kind;
const S = []const u8;

pub fn fill(kinds: []Kind, text: S, lang: syntax.Language, themed: bool) void {
    @memset(kinds, .plain);
    if (lang == .css) css(kinds, text, themed, false) else html(kinds, text, themed);
}

fn quotedEnd(s: S, start: usize) usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == s[start]) return i + 1;
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
    }
    return i;
}

fn after(s: S, start: usize, end: S) usize {
    return if (std.mem.indexOfPos(u8, s, start, end)) |at| at + end.len else s.len;
}

fn space(s: S, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    return i;
}

// An unquoted binding can contain comparisons, spaces and nested braces.
// Limit quoted interpolations to the containing attribute's value.
fn binding(kinds: []Kind, s: S, start: usize, themed: bool) usize {
    var i = start + 1;
    var depth: usize = 1;
    while (i < s.len and depth != 0) {
        switch (s[i]) {
            '"', '\'', '`' => {
                i = quotedEnd(s, i);
                continue;
            },
            '{' => depth += 1,
            '}' => depth -= 1,
            else => {},
        }
        i += 1;
    }
    syntax.fill(kinds[start..i], s[start..i], .javascript, themed);
    if (!themed) {
        kinds[start] = .keyword;
        if (depth == 0) kinds[i - 1] = .keyword;
    }
    return i;
}

fn attribute(kinds: []Kind, s: S, start: usize, name: S, themed: bool) usize {
    if (s[start] == '{') return binding(kinds, s, start, themed);
    const quoted = s[start] == '"' or s[start] == '\'';
    var end = start;
    if (quoted) {
        end = quotedEnd(s, start);
    } else {
        while (end < s.len and !std.ascii.isWhitespace(s[end]) and s[end] != '>' and !std.mem.startsWith(u8, s[end..], "/>")) end += 1;
    }
    @memset(kinds[start..end], .string);
    var i = start + @as(usize, @intFromBool(quoted));
    const limit = if (quoted and end > i and s[end - 1] == s[start]) end - 1 else end;
    if (std.ascii.eqlIgnoreCase(name, "style")) {
        css(kinds[i..limit], s[i..limit], themed, true);
    }
    while (std.mem.indexOfScalarPos(u8, s[0..limit], i, '{')) |at| {
        i = binding(kinds, s[0..limit], at, themed);
    }
    return end;
}

fn rawEnd(s: S, start: usize, tag: S) usize {
    var i = start;
    while (std.mem.indexOfPos(u8, s, i, "</")) |at| {
        i = at + 2;
        if (!std.ascii.startsWithIgnoreCase(s[i..], tag)) continue;
        const end = i + tag.len;
        if (end == s.len or s[end] == '>' or std.ascii.isWhitespace(s[end])) return at;
    }
    return s.len;
}

fn html(kinds: []Kind, s: S, themed: bool) void {
    var i: usize = 0;
    while (i < s.len) {
        const start = i;
        i += 1;
        if (s[start] == '{') {
            i = binding(kinds, s, start, themed);
            continue;
        }
        if (s[start] != '<' or i == s.len) continue;
        if (std.mem.startsWith(u8, s[start..], "<!--")) {
            i = after(s, start + 4, "-->");
            @memset(kinds[start..i], .comment);
            continue;
        }
        const closing = s[i] == '/';
        if (closing) i += 1;
        if (i == s.len or (!std.ascii.isAlphabetic(s[i]) and s[i] != '!' and s[i] != '?')) continue;
        const begin = i;
        while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != '>' and s[i] != '/') i += 1;
        const tag = s[begin..i];
        @memset(kinds[start..begin], .delimiter);
        @memset(kinds[begin..i], .keyword);
        while (i < s.len) {
            i = space(s, i);
            if (i == s.len) break;
            if (s[i] == '>' or std.mem.startsWith(u8, s[i..], "/>")) {
                const single = s[i] == '/';
                const end = i + @as(usize, if (single) 2 else 1);
                @memset(kinds[i..end], .delimiter);
                i = end;
                const script = std.ascii.eqlIgnoreCase(tag, "script");
                if (!closing and !single and (script or std.ascii.eqlIgnoreCase(tag, "style"))) {
                    const stop = rawEnd(s, i, tag);
                    if (script) syntax.fill(kinds[i..stop], s[i..stop], .javascript, themed) else css(kinds[i..stop], s[i..stop], themed, false);
                    i = stop;
                }
                break;
            }
            const key = i;
            while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != '=' and s[i] != '>' and s[i] != '/') i += 1;
            if (key == i) {
                i += 1;
                continue;
            }
            const name = s[key..i];
            @memset(kinds[key..i], if (themed) .type_name else .number);
            i = space(s, i);
            if (i == s.len or s[i] != '=') continue;
            kinds[i] = .delimiter;
            i = space(s, i + 1);
            if (i < s.len) i = attribute(kinds, s, i, name, themed);
        }
    }
}

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 128;
}

fn css(kinds: []Kind, s: S, themed: bool, inline_style: bool) void {
    var depth: usize = @intFromBool(inline_style);
    var value = false;
    var i: usize = 0;
    while (i < s.len) {
        const start = i;
        const c = s[i];
        i += 1;
        var kind: Kind = .plain;
        if (c == '/' and i < s.len and s[i] == '*') {
            i = after(s, i + 1, "*/");
            kind = .comment;
        } else if (c == '"' or c == '\'') {
            i = quotedEnd(s, start);
            kind = .string;
        } else if (std.ascii.isDigit(c) or ((c == '.' or c == '-' or c == '+') and i < s.len and std.ascii.isDigit(s[i]))) {
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '.' or s[i] == '%')) i += 1;
            kind = .number;
        } else if (nameChar(c) or c == '#' or c == '.' or c == '@' or c == '!') {
            while (i < s.len and nameChar(s[i])) i += 1;
            const next = space(s, i);
            if (c == '#' and value) {
                kind = .number;
            } else if (c == '@' or c == '!' or (!value and depth != 0 and next < s.len and s[next] == ':')) {
                kind = .keyword;
            } else if (i < s.len and s[i] == '(') {
                kind = .function_call;
            } else if (value) {
                kind = .string;
            } else kind = if (themed) .type_name else .keyword;
        } else switch (c) {
            '{', '}' => {
                if (c == '{') depth += 1 else depth -|= 1;
                value = false;
                kind = if (themed) .bracket1 else .delimiter;
            },
            ':', ';' => {
                value = c == ':' and depth != 0;
                kind = .delimiter;
            },
            '(', ')', '[', ']' => kind = if (themed) .bracket2 else .delimiter,
            ',' => kind = .delimiter,
            else => {},
        }
        @memset(kinds[start..i], kind);
    }
}

fn expectTokens(comptime s: S, lang: syntax.Language, themed: bool, cases: []const struct { S, Kind }) !void {
    var kinds: [s.len]Kind = undefined;
    syntax.fill(&kinds, s, lang, themed);
    for (cases) |case| {
        const at = std.mem.indexOf(u8, s, case[0]).?;
        for (kinds[at..][0..case[0].len]) |kind| try std.testing.expectEqual(case[1], kind);
    }
    // Every incomplete prefix is reachable while typing.
    for (0..s.len) |i| syntax.fill(kinds[0..i], s[0..i], lang, themed);
}

test "markup preserves UTF-8 offsets and resumes after mixed-case script and style" {
    try expectTokens(
        \\β<!-- <p> --><STYLE>.card { padding: 8px; }</style>
        \\<Script type="module">const n = 1 < 2; log("ok");</SCRIPT>
        \\<strong style='color: #fee;'>Text</strong>
    , .html, true, &.{
        .{ "β", .plain },
        .{ "<p>", .comment },
        .{ "STYLE", .keyword },
        .{ ".card", .type_name },
        .{ "padding", .keyword },
        .{ "8px", .number },
        .{ "module", .string },
        .{ "const", .keyword },
        .{ "log", .function_call },
        .{ "ok", .string },
        .{ "SCRIPT", .keyword },
        .{ "strong", .keyword },
        .{ "color", .keyword },
        .{ "#fee", .number },
        .{ "Text", .plain },
    });
}

test "markup recognizes GPU UI binding expressions and quoted interpolations" {
    try expectTokens(
        \\<button class:on={n > 1} onclick={remove(item)} title="Items: {count + 2}">{n ? '}' : false}</button>
    , .html, true, &.{
        .{ "button", .keyword }, .{ "class:on", .type_name }, .{ "1", .number },   .{ "onclick", .type_name }, .{ "remove", .function_call },
        .{ "Items:", .string },  .{ "2", .number },           .{ "'}'", .string }, .{ "false", .keyword },
    });
}

test "markup CSS selectors, dimensions, colors and comments use default palette" {
    try expectTokens(
        \\@media screen { #app:hover { margin: -2.5em 50%; color: #abc; padding: var(--pad); /* } */ content: "a;b"; } }
    , .css, false, &.{
        .{ "@media", .keyword }, .{ "#app", .keyword },      .{ "margin", .keyword },  .{ "-2.5em", .number }, .{ "50%", .number },
        .{ "#abc", .number },    .{ "var", .function_call }, .{ "/* } */", .comment }, .{ "a;b", .string },
    });
}
