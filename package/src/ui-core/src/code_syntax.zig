//! One byte per source byte, cached with textarea layout. Glyph source
//! offsets handle UTF-8, tabs and multiple glyphs for a single token.
const std = @import("std");
const Color = @import("geom.zig").Color;

pub const Language = enum {
    typescript,
    javascript,
    json,
    zig,
    rust,
    python,
    shell,
    go,
    odin,
    c,
    cpp,
    objc,
    objcpp,
    html,
    css,

    pub fn parse(name: []const u8) ?Language {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(name, "go") or eq(name, "golang")) return .go;
        if (eq(name, "odin")) return .odin;
        if (eq(name, "c") or eq(name, "h")) return .c;
        if (eq(name, "c++") or eq(name, "cpp") or eq(name, "cxx") or eq(name, "cc") or eq(name, "hpp") or eq(name, "hh") or eq(name, "hxx")) return .cpp;
        if (eq(name, "m") or eq(name, "objc") or eq(name, "objective-c") or eq(name, "obj-c")) return .objc;
        if (eq(name, "mm") or eq(name, "objcpp") or eq(name, "objc++") or eq(name, "objective-cpp") or eq(name, "objective-c++") or eq(name, "obj-c++")) return .objcpp;
        if (eq(name, "html") or eq(name, "htm") or eq(name, "gpuui") or eq(name, "warren") or eq(name, "svg")) return .html;
        if (eq(name, "css")) return .css;
        if (eq(name, "py") or eq(name, "python") or eq(name, "python3")) return .python;
        if (eq(name, "sh") or eq(name, "shell") or eq(name, "bash") or eq(name, "zsh")) return .shell;
        if (eq(name, "typescriptreact") or eq(name, "cts") or eq(name, "mts") or eq(name, "tsx") or eq(name, "spark") or eq(name, "typescript") or eq(name, "ts") or eq(name, "assemblyscript")) return .typescript;
        if (eq(name, "javascriptreact") or eq(name, "cjs") or eq(name, "jsx") or eq(name, "mjs") or eq(name, "javascript") or eq(name, "js")) return .javascript;
        if (eq(name, "json") or eq(name, "jsonc") or eq(name, "json5")) return .json;
        if (eq(name, "zig")) return .zig;
        if (eq(name, "rust") or eq(name, "rs")) return .rust;
        return null;
    }
};

pub const Kind = enum(u8) {
    plain,
    keyword,
    string,
    number,
    comment,
    type_name,
    delimiter,
    bracket1,
    bracket2,
    bracket3,
    function_call,

    pub fn color(kind: Kind, base: Color) Color {
        return Palette.forEditor(base, .transparent).color(kind, base);
    }
};

pub const Palette = struct {
    keyword: u32,
    string: u32,
    number: u32,
    comment: u32,
    type_name: ?u32 = null,
    delimiter: ?u32 = null,
    brackets: ?[3]u32 = null,

    /// A theme is a whitespace-separated set of six-digit RGB colors
    /// (optional #): keyword string number type comment bracket1 bracket2
    /// bracket3 [delimiter]. A malformed theme falls back as a whole.
    pub fn forTheme(base: Color, background: Color, overrides: []const u8) Palette {
        return parseTheme(overrides) orelse forEditor(base, background);
    }

    fn parseTheme(overrides: []const u8) ?Palette {
        if (overrides.len == 0 or overrides.len > 256) return null;
        var colors: [9]u32 = undefined;
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, overrides, " \t\r\n");
        while (it.next()) |token| {
            if (count == colors.len) return null;
            const rgb = if (token[0] == '#') token[1..] else token;
            if (rgb.len != 6) return null;
            var color_value: u32 = 0;
            for (rgb) |c| color_value = color_value * 16 + (std.fmt.charToDigit(c, 16) catch return null);
            colors[count] = color_value;
            count += 1;
        }
        if (count < 8) return null;
        return .{
            .keyword = colors[0],
            .string = colors[1],
            .number = colors[2],
            .type_name = colors[3],
            .comment = colors[4],
            .brackets = colors[5..8].*,
            .delimiter = if (count == 9) colors[8] else null,
        };
    }

    /// Pure black on white and white on black opt into high contrast.
    /// On transparent editors the backing surface is unknown, so retain
    /// the previous foreground-based choice.
    pub fn forEditor(base: Color, background: Color) Palette {
        if (background.eql(Color.black) and base.eql(Color.white))
            return .{ .keyword = 0xffc4ff, .string = 0x93ffbe, .number = 0xffdf82, .comment = 0xc1d7ee };
        if (background.eql(Color.white) and base.eql(Color.black))
            return .{ .keyword = 0x520084, .string = 0x004621, .number = 0x7a2200, .comment = 0x344357 };
        const light_text = if (background.a == 255)
            @as(u32, background.r) * 299 + @as(u32, background.g) * 587 + @as(u32, background.b) * 114 < 128000
        else
            base.g >= 128;
        if (light_text) return .{ .keyword = 0xd8acff, .string = 0x99e3b4, .number = 0xffbc85, .comment = 0x99aaba };
        return .{ .keyword = 0x7228ac, .string = 0x096536, .number = 0xa23a02, .comment = 0x556570 };
    }

    pub fn color(self: Palette, kind: Kind, base: Color) Color {
        var result = Color.hex(switch (kind) {
            .plain => return base,
            .keyword => self.keyword,
            .function_call => self.type_name orelse self.keyword,
            .string => self.string,
            .number => self.number,
            .comment => self.comment,
            .type_name => self.type_name orelse return base,
            .delimiter => self.delimiter orelse return base,
            .bracket1, .bracket2, .bracket3 => (self.brackets orelse return base)[@backingInt(kind) - @backingInt(Kind.bracket1)],
        });
        result.a = base.a;
        return result;
    }
};

fn contains(words: []const u8, word: []const u8) bool {
    var iter = std.mem.tokenizeScalar(u8, words, ' ');
    while (iter.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn keyword(lang: Language, word: []const u8) bool {
    if (word.len > 24) return false;
    if (lang == .go) return contains("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var nil true false iota", word);
    if (lang == .odin) return contains("package import foreign proc struct union enum bit_set bit_field map dynamic matrix distinct when where using defer or_return or_else or_break or_continue if else for in not_in switch case break continue fallthrough return do cast transmute auto_cast context typeid any nil true false size_of align_of offset_of type_of", word);
    if (cFamily(lang)) {
        if (contains("alignas alignof auto break case const constexpr continue default do else enum extern false for goto if inline nullptr register restrict return sizeof static static_assert struct switch thread_local true typedef typeof union volatile while _Alignas _Alignof _Atomic _Bool _Complex _Generic _Noreturn _Static_assert _Thread_local NULL", word)) return true;
        if ((lang == .objc or lang == .objcpp) and contains("self super nil Nil YES NO instancetype strong weak nonatomic readonly readwrite copy assign retain nullable nonnull", word)) return true;
        return (lang == .cpp or lang == .objcpp) and contains("and asm catch class concept consteval constinit const_cast co_await co_return co_yield decltype delete dynamic_cast explicit export final friend mutable namespace new noexcept operator or override private protected public reinterpret_cast requires static_cast template this throw try typename typeid using virtual", word);
    }
    if (lang == .json) return contains("true false null", word);
    if (lang == .python) return contains("False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield", word);
    if (lang == .shell) return contains("case do done elif else esac export fi for function if in local return then until while", word);
    if (contains("break const continue else false for if return true while", word)) return true;
    switch (lang) {
        .zig => return contains("addrspace align allowzero and anyframe anytype asm async await callconv catch comptime defer enum errdefer error export extern fn inline linksection noalias noinline nosuspend null opaque or orelse packed pub resume struct suspend switch test threadlocal try undefined union unreachable usingnamespace var volatile", word),
        .rust => return contains("as async await crate dyn enum extern fn impl in let loop match mod move mut pub ref self Self static struct super trait type unsafe use where yield", word),
        .json, .python, .shell, .go, .odin, .c, .cpp, .objc, .objcpp, .html, .css => unreachable,
        .typescript, .javascript => {
            if (lang == .typescript and contains("abstract any as boolean declare enum implements infer interface keyof namespace never number private protected public readonly string type unknown", word)) return true;
            return contains("async await case catch class debugger default delete do export extends finally from function get import in instanceof let new null of set static super switch this throw try typeof undefined var void with yield", word);
        },
    }
}

fn cFamily(lang: Language) bool {
    return lang == .c or lang == .cpp or lang == .objc or lang == .objcpp;
}

fn nativeType(lang: Language, word: []const u8) bool {
    if (word.len > 24) return false;
    if (lang == .go) return contains("bool byte complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr any comparable", word);
    if (lang == .odin) return contains("bool b8 b16 b32 b64 byte int uint uintptr rawptr rune string cstring i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f16 f32 f64 complex32 complex64 complex128", word);
    return cFamily(lang) and (contains("void bool char int short long float double signed unsigned size_t ptrdiff_t wchar_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t uintptr_t intptr_t char8_t char16_t char32_t", word) or ((lang == .objc or lang == .objcpp) and contains("id Class SEL BOOL NSInteger NSUInteger CGFloat", word)));
}
fn identifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 128;
}

pub fn tokenize(gpa: std.mem.Allocator, text: []const u8, lang: Language) ![]Kind {
    return tokenizeImpl(gpa, text, lang, false);
}

pub fn tokenizeTheme(gpa: std.mem.Allocator, text: []const u8, lang: Language, overrides: []const u8) ![]Kind {
    return tokenizeImpl(gpa, text, lang, Palette.parseTheme(overrides) != null);
}

fn typeName(lang: Language, word: []const u8) bool {
    if (lang == .json) return false;
    if (std.ascii.isUpper(word[0])) return true;
    if (word.len > 16) return false;
    switch (lang) {
        .zig => {
            if (word[0] == '@') return true;
            if ((word[0] == 'u' or word[0] == 'i') and word.len > 1 and std.mem.indexOfNone(u8, word[1..], "0123456789") == null) return true;
            return contains("bool anyopaque anyerror comptime_int comptime_float isize usize f16 f32 f64 f80 f128 noreturn void type", word);
        },
        .rust => return contains("bool char str f32 f64 i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize", word),
        .typescript => return contains("any bigint boolean never number object string symbol unknown void i8 i16 i32 i64 isize u8 u16 u32 u64 usize f32 f64 bool", word),
        .javascript, .json, .shell, .python, .go, .odin, .c, .cpp, .objc, .objcpp, .html, .css => return false,
    }
}

fn bracket(depth: usize) Kind {
    return @fromBackingInt(@intCast(@backingInt(Kind.bracket1) + depth % 3));
}

fn tokenizeImpl(gpa: std.mem.Allocator, text: []const u8, lang: Language, themed: bool) ![]Kind {
    const kinds = try gpa.alloc(Kind, text.len);
    fill(kinds, text, lang, themed);
    return kinds;
}

/// Fence offsets refer to the original Markdown, including line breaks and
/// invisible delimiters. Only allocate if the document uses a known lexer.
pub fn fenced(a: std.mem.Allocator, text: []const u8, blocks: []const @import("markdown_blocks.zig").Block, theme: []const u8) ![]const Kind {
    var kinds: []Kind = &.{};
    const themed = Palette.parseTheme(theme) != null;
    for (blocks) |block| {
        if (block != .code) continue;
        const code = block.code;
        if (code.body == code.end_body) continue;
        const open = std.mem.trimStart(u8, text[code.start..code.body], " \t");
        var info = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, open, open[0..1]), " \t\r\n");
        const lang = Language.parse(info.next() orelse continue) orelse continue;
        if (kinds.len == 0) {
            kinds = try a.alloc(Kind, text.len);
            @memset(kinds, .plain);
        }
        fill(kinds[code.body..code.end_body], text[code.body..code.end_body], lang, themed);
    }
    return kinds;
}

pub fn fill(kinds: []Kind, text: []const u8, lang: Language, themed: bool) void {
    if (lang == .html or lang == .css) return @import("markup_syntax.zig").fill(kinds, text, lang, themed);
    const native = cFamily(lang) or lang == .go or lang == .odin;
    const hash_comment = lang == .python or lang == .shell;
    var nesting: usize = 0;
    // Retain matching pairs while the user types an incomplete expression.
    // For extreme nesting, keep cycling by depth without growing the stack.
    var closing: [256]u8 = undefined;
    const js = lang == .javascript or lang == .typescript;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        const c = text[i];
        i += 1;
        const next = if (i < text.len) text[i] else 0;
        var kind: Kind = .plain;
        if (c == '#' and (cFamily(lang) or lang == .odin)) {
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
            while (i < text.len and identifier(text[i])) i += 1;
            kind = .keyword;
        } else if ((lang == .objc or lang == .objcpp) and c == '@' and next == '"') {
            kind = .string;
        } else if ((hash_comment and c == '#') or (!hash_comment and c == '/' and next == '/') or (lang == .zig and c == '\\' and next == '\\')) {
            kind = if (c == '/' or c == '#') .comment else .string;
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        } else if (!hash_comment and lang != .zig and c == '/' and next == '*') {
            kind = .comment;
            i += 1;
            var depth: usize = 1;
            while (i < text.len and depth > 0) {
                if (std.mem.startsWith(u8, text[i..], "*/")) {
                    depth -= 1;
                    i += 2;
                } else if ((lang == .rust or lang == .odin) and std.mem.startsWith(u8, text[i..], "/*")) {
                    depth += 1;
                    i += 2;
                } else i += 1;
            }
        } else if (lang == .rust and c == '\'' and identifier(next) and !(i + 1 < text.len and text[i + 1] == '\'')) {
            // A Rust lifetime like 'a must not consume the rest of the line.
            while (i < text.len and identifier(text[i])) i += 1;
        } else if (c == '"' or c == '\'' or ((js or lang == .go or lang == .odin) and c == '\x60')) {
            kind = .string;
            while (i < text.len) {
                const ch = text[i];
                if (ch == '\n' and (js or lang == .json or native) and c != '\x60') break;
                i += 1;
                if (ch == c) break;
                if (ch == '\\' and i < text.len and !(c == '\x60' and native)) i += 1;
            }
        } else if (std.ascii.isDigit(c) or (js and c == '.' and std.ascii.isDigit(next)) or
            (lang == .json and (c == '-' or c == '+' or c == '.') and std.ascii.isDigit(next)))
        {
            kind = .number;
            while (i < text.len) : (i += 1) {
                const ch = text[i];
                if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
                if (ch == '.' and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) continue;
                if ((ch == '+' or ch == '-') and (text[i - 1] == 'e' or text[i - 1] == 'E')) continue;
                break;
            }
        } else if (identifier(c) or ((lang == .zig or lang == .objc or lang == .objcpp or lang == .odin) and c == '@')) {
            while (i < text.len and identifier(text[i])) i += 1;
            if (native and (c == '@' or keyword(lang, text[start..i]))) {
                kind = .keyword;
            } else if (native and nativeType(lang, text[start..i])) {
                kind = if (themed) .type_name else .keyword;
            } else if (themed and typeName(lang, text[start..i])) {
                kind = .type_name;
            } else if (c == '@' or keyword(lang, text[start..i])) {
                kind = .keyword;
            } else if ((js or native) and std.mem.startsWith(u8, std.mem.trimStart(u8, text[i..], " \t"), "(")) {
                kind = .function_call;
            }
        } else if (themed) switch (c) {
            '(', '[', '{' => {
                kind = bracket(nesting);
                if (nesting < closing.len) closing[nesting] = if (c == '(') ')' else c + 2;
                nesting += 1;
            },
            ')', ']', '}' => {
                if (nesting > 0 and (nesting > closing.len or closing[nesting - 1] == c)) {
                    nesting -= 1;
                    kind = bracket(nesting);
                } else kind = .delimiter;
            },
            ';', ',', '.', ':' => kind = .delimiter,
            else => {},
        };
        @memset(kinds[start..i], kind);
    }
}

const sample = "#012345 aabbcc 123456 abcDEF #876543 FEDCBA 000000 456789";

test "syntax theme accepts RGB palettes and rejects partial or malformed values" {
    const t = std.testing;
    const base = Color.rgba(55, 66, 77, 88);
    const palette = Palette.forTheme(base, .black, sample);
    try t.expectEqual(base, palette.color(.delimiter, base));
    try t.expectEqual(Color.rgba(0xab, 0xcd, 0xef, 88), palette.color(.type_name, base));
    try t.expectEqual(Color.rgba(0, 0, 0, 88), palette.color(.bracket2, base));
    try t.expectEqual(Color.rgba(1, 2, 3, 88), Palette.forTheme(base, .white, sample ++ " 010203").color(.delimiter, base));
    for ([_][]const u8{ "", "#ffffff", sample ++ " bad", sample ++ " 000000 000000", sample ++ " 12_ab3", sample ++ " ##12345" }) |bad| {
        try t.expectEqual(Palette.forEditor(base, .white), Palette.forTheme(base, .white, bad));
    }
}

test "themed syntax pairs nested brackets ignoring strings and comments" {
    const t = std.testing;
    const source = "const x: Thing = f({a: [0, g(\"}])\")] /* ( */});";
    const kinds = try tokenizeTheme(t.allocator, source, .typescript, sample);
    defer t.allocator.free(kinds);
    const expected = [_]Kind{ .bracket1, .bracket2, .bracket3, .bracket1, .bracket1, .bracket3, .bracket2, .bracket1 };
    var i: usize = 0;
    for (kinds) |kind| switch (kind) {
        .bracket1, .bracket2, .bracket3 => {
            try t.expectEqual(expected[i], kind);
            i += 1;
        },
        else => {},
    };
    try t.expectEqual(expected.len, i);
    try t.expectEqual(Kind.delimiter, kinds[7]);
    try t.expectEqual(Kind.type_name, kinds[9]);
    const fallback = try tokenizeTheme(t.allocator, source, .typescript, "#222222");
    defer t.allocator.free(fallback);
    const normal = try tokenize(t.allocator, source, .typescript);
    defer t.allocator.free(normal);
    try t.expectEqualSlices(Kind, normal, fallback);
    try t.expectEqual(Kind.plain, normal[9]);
}

test "themed syntax recognizes types and handles malformed and deeply nested input" {
    const t = std.testing;
    for ([_]Language{ .typescript, .javascript, .zig, .rust }, [_][]const u8{ "number", "Array", "u42", "usize" }) |lang, name| {
        const tokens = try tokenizeTheme(t.allocator, name, lang, sample);
        defer t.allocator.free(tokens);
        for (tokens) |k| try t.expectEqual(Kind.type_name, k);
    }
    var deep: [1029]u8 = undefined;
    @memcpy(deep[0..4], "([)]");
    @memset(deep[4..516], '(');
    @memset(deep[516..], ')');
    const kinds = try tokenizeTheme(t.allocator, &deep, .rust, sample);
    defer t.allocator.free(kinds);
    try t.expectEqual(Kind.delimiter, kinds[2]);
    try t.expectEqual(Kind.bracket2, kinds[3]);
    try t.expectEqual(Kind.bracket1, kinds[deep.len - 1]);
}

test "JSON manifests, comments and partially typed strings retain syntax on later rows" {
    const t = std.testing;
    for ([_][]const u8{ "JSON", "jsonc", "json5" }) |name| {
        const source =
            \\{"name":"β","number":-1.2e+3,"flags":[true,false,null], // note
            \\"incomplete": "hello
            \\"ok": 42}
        ;
        const lang = Language.parse(name) orelse return error.MissingJSON;
        const kinds = try tokenizeTheme(t.allocator, source, lang, sample);
        defer t.allocator.free(kinds);
        try t.expectEqual(source.len, kinds.len);
        for ([_][]const u8{ "name", "β", "-1.2e+3", "true", "false", "null", "note", "42" }, [_]Kind{ .string, .string, .number, .keyword, .keyword, .keyword, .comment, .number }) |value, expected| {
            const start = std.mem.indexOf(u8, source, value).?;
            for (kinds[start .. start + value.len]) |kind| try t.expectEqual(expected, kind);
        }
    }
}

test "native language keywords, builtins, directives, literals, comments and calls" {
    const t = std.testing;
    for ([_]Language{ .go, .odin, .c, .cpp, .objc, .objcpp }, [_][]const u8{ "golang", "odin", "c", "c++", "objective-c", "objective-c++" }, [_][]const u8{ "func", "proc", "typedef", "namespace", "@interface", "@implementation" }) |lang, name, word| {
        try t.expectEqual(lang, Language.parse(name).?);
        const src = try std.mem.concat(t.allocator, u8, &.{ word, " int print(\"ok\") // hi" });
        defer t.allocator.free(src);
        const tokens = try tokenizeTheme(t.allocator, src, lang, sample);
        defer t.allocator.free(tokens);
        try t.expectEqual(Kind.keyword, tokens[0]);
        try t.expectEqual(Kind.type_name, tokens[word.len + 1]);
        try t.expectEqual(Kind.function_call, tokens[word.len + 5]);
        try t.expectEqual(Kind.string, tokens[word.len + 11]);
        try t.expectEqual(Kind.comment, tokens[src.len - 1]);
    }
    const header = try tokenize(t.allocator, "#include <stdio.h>", .c);
    defer t.allocator.free(header);
    try t.expectEqual(Kind.keyword, header[2]);
    const raw = try tokenize(t.allocator, "\x60raw\n// literal\x60", .go);
    defer t.allocator.free(raw);
    try t.expectEqual(Kind.string, raw[7]);
}
