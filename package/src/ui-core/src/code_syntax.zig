//! One byte per source byte, cached with textarea layout. Glyph source
//! offsets handle UTF-8, tabs and multiple glyphs for a single token.
const std = @import("std");
const Color = @import("geom.zig").Color;

pub const Language = enum {
    typescript,
    javascript,
    zig,
    rust,

    pub fn parse(name: []const u8) ?Language {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(name, "typescript") or eq(name, "ts") or eq(name, "assemblyscript")) return .typescript;
        if (eq(name, "javascript") or eq(name, "js")) return .javascript;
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

    pub fn color(kind: Kind, base: Color) Color {
        const light_text = base.g >= 128;
        var result = switch (kind) {
            .plain => return base,
            .keyword => Color.hex(if (light_text) 0xd8acff else 0x7228ac),
            .string => Color.hex(if (light_text) 0x99e3b4 else 0x096536),
            .number => Color.hex(if (light_text) 0xffbc85 else 0xa23a02),
            .comment => Color.hex(if (light_text) 0x99aaba else 0x556570),
        };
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
    if (word.len > 16) return false;
    if (contains("break const continue else false for if return true while", word)) return true;
    switch (lang) {
        .zig => return contains("addrspace align allowzero and anyframe anytype asm async await callconv catch comptime defer enum errdefer error export extern fn inline linksection noalias noinline nosuspend null opaque or orelse packed pub resume struct suspend switch test threadlocal try undefined union unreachable usingnamespace var volatile", word),
        .rust => return contains("as async await crate dyn enum extern fn impl in let loop match mod move mut pub ref self Self static struct super trait type unsafe use where yield", word),
        .typescript, .javascript => {
            if (lang == .typescript and contains("abstract any as boolean declare enum implements infer interface keyof namespace never number private protected public readonly string type unknown", word)) return true;
            return contains("async await case catch class debugger default delete do export extends finally from function get import in instanceof let new null of set static super switch this throw try typeof undefined var void with yield", word);
        },
    }
}

fn identifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 128;
}

pub fn tokenize(gpa: std.mem.Allocator, text: []const u8, lang: Language) ![]Kind {
    const kinds = try gpa.alloc(Kind, text.len);
    const js = lang == .javascript or lang == .typescript;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        const c = text[i];
        i += 1;
        const next = if (i < text.len) text[i] else 0;
        var kind: Kind = .plain;
        if ((c == '/' and next == '/') or (lang == .zig and c == '\\' and next == '\\')) {
            kind = if (c == '/') .comment else .string;
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        } else if (lang != .zig and c == '/' and next == '*') {
            kind = .comment;
            i += 1;
            var depth: usize = 1;
            while (i < text.len and depth > 0) {
                if (std.mem.startsWith(u8, text[i..], "*/")) {
                    depth -= 1;
                    i += 2;
                } else if (lang == .rust and std.mem.startsWith(u8, text[i..], "/*")) {
                    depth += 1;
                    i += 2;
                } else i += 1;
            }
        } else if (lang == .rust and c == '\'' and identifier(next) and !(i + 1 < text.len and text[i + 1] == '\'')) {
            // A Rust lifetime like 'a must not consume the rest of the line.
            while (i < text.len and identifier(text[i])) i += 1;
        } else if (c == '"' or c == '\'' or (js and c == '\x60')) {
            kind = .string;
            while (i < text.len) {
                const ch = text[i];
                if (ch == '\n' and js and c != '\x60') break;
                i += 1;
                if (ch == c) break;
                if (ch == '\\' and i < text.len) i += 1;
            }
        } else if (std.ascii.isDigit(c) or (js and c == '.' and std.ascii.isDigit(next))) {
            kind = .number;
            while (i < text.len) : (i += 1) {
                const ch = text[i];
                if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
                if (ch == '.' and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) continue;
                if ((ch == '+' or ch == '-') and (text[i - 1] == 'e' or text[i - 1] == 'E')) continue;
                break;
            }
        } else if (identifier(c) or (lang == .zig and c == '@')) {
            while (i < text.len and identifier(text[i])) i += 1;
            if (c == '@' or keyword(lang, text[start..i])) kind = .keyword;
        }
        @memset(kinds[start..i], kind);
    }
    return kinds;
}
