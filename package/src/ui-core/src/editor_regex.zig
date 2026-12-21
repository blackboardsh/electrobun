//! Bounded, prioritized regular expressions for Find. Compile to a small
//! instruction graph. A single reverse pass records one success bit per
//! position and one choice bit per split. Forward iteration follows those
//! choices only for non-overlapping matches. No backtracking, retries from
//! each starting position, document copies, or per-position capture arrays.
const std = @import("std");
const search = @import("editor_search.zig");
const Allocator = std.mem.Allocator;
const cap = 256;
pub const pattern_limit = 4096;
const max_groups = 9;
const work_limit = 32 * 1024 * 1024;
const Error = error{ InvalidRegex, UnsupportedRegex, RegexLimit };
const Id = u16;
const forever = std.math.maxInt(Id);
const missing = std.math.maxInt(u32);

const Atom = struct {
    kind: enum { literal, digit, word, space } = .literal,
    lo: u21 = 0,
    hi: u21 = 0,
    inverted: bool = false,

    fn literal(c: u21) Atom {
        return .{ .lo = c, .hi = c };
    }
    fn contains(self: Atom, c: u21, exact: bool) bool {
        const ok = switch (self.kind) {
            .digit => c >= '0' and c <= '9',
            .word => c <= 127 and word(@intCast(c)),
            .space => switch (c) {
                9...13, ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
                else => false,
            },
            .literal => (c >= self.lo and c <= self.hi) or
                (!exact and c < 128 and std.ascii.isAlphabetic(@intCast(c)) and (c ^ 32) >= self.lo and (c ^ 32) <= self.hi),
        };
        return ok != self.inverted;
    }
};
fn word(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}
const Op = enum {
    accept,
    char,
    dot,
    class,
    negate,
    start,
    end,
    boundary,
    nonboundary,
    fork,
    save,
    reset,
    // Temporary syntax tree nodes, lowered before matching.
    empty,
    concat,
    group,
    repeat,
};
const Node = struct {
    op: Op,
    a: Id = 0,
    b: Id = 0,
    min: Id = 0,
    max: Id = 0,
    lazy: bool = false,
    first_group: u8 = 0,
    last_group: u8 = 0,
};
const Inst = struct { op: Op, next: Id = 0, arg: Id = 0, extra: Id = 0 };

const Parser = struct {
    expr: []const u8,
    engine: *Matcher,
    at: usize = 0,
    nodes: [cap]Node = undefined,
    count: Id = 0,
    groups: u8 = 0,
    atoms: Id = 0,
    visits: usize = 0,

    fn add(p: *Parser, node: Node) Error!Id {
        if (p.count == cap) return error.RegexLimit;
        p.nodes[p.count] = node;
        p.count += 1;
        return p.count - 1;
    }
    fn store(p: *Parser, item: Atom) Error!Id {
        if (p.atoms == cap) return error.RegexLimit;
        p.engine.atoms[p.atoms] = item;
        p.atoms += 1;
        return p.atoms - 1;
    }
    fn eat(p: *Parser, ch: u8) bool {
        if (p.at == p.expr.len or p.expr[p.at] != ch) return false;
        p.at += 1;
        return true;
    }
    fn scalar(p: *Parser) Error!u21 {
        if (p.at >= p.expr.len) return error.InvalidRegex;
        const len = std.unicode.utf8ByteSequenceLength(p.expr[p.at]) catch return error.InvalidRegex;
        if (len > p.expr.len - p.at) return error.InvalidRegex;
        p.at += len;
        return std.unicode.utf8Decode(p.expr[p.at - len .. p.at]) catch error.InvalidRegex;
    }
    fn escaped(p: *Parser, in_class: bool) Error!Atom {
        const c = try p.scalar();
        return switch (c) {
            'd', 'D' => .{ .kind = .digit, .inverted = c == 'D' },
            'w', 'W' => .{ .kind = .word, .inverted = c == 'W' },
            's', 'S' => .{ .kind = .space, .inverted = c == 'S' },
            'n' => Atom.literal('\n'),
            'r' => Atom.literal('\r'),
            't' => Atom.literal('\t'),
            'v' => Atom.literal(11),
            'f' => Atom.literal(12),
            'b' => if (in_class) Atom.literal(8) else error.InvalidRegex,
            '0' => if (p.at < p.expr.len and std.ascii.isDigit(p.expr[p.at])) error.UnsupportedRegex else Atom.literal(0),
            'x', 'u' => blk: {
                const len: usize = if (c == 'u') 4 else 2;
                if (len > p.expr.len - p.at) return error.InvalidRegex;
                const digits = p.expr[p.at..][0..len];
                for (digits) |b| if (!std.ascii.isHex(b)) return error.InvalidRegex;
                p.at += len;
                const value = std.fmt.parseUnsigned(u21, digits, 16) catch return error.InvalidRegex;
                if (value >= 0xd800 and value <= 0xdfff) return error.UnsupportedRegex;
                break :blk Atom.literal(value);
            },
            else => if (c <= 127 and std.ascii.isAlphanumeric(@intCast(c))) error.UnsupportedRegex else Atom.literal(c),
        };
    }
    fn classAtom(p: *Parser) Error!Atom {
        if (p.eat('\\')) return p.escaped(true);
        return Atom.literal(try p.scalar());
    }
    fn characterClass(p: *Parser) Error!Id {
        const neg = p.eat('^');
        const start = p.atoms;
        while (!p.eat(']')) {
            var first = try p.classAtom();
            if (p.at + 1 < p.expr.len and p.expr[p.at + 1] != ']' and p.eat('-')) {
                const last = try p.classAtom();
                if (first.kind != .literal or last.kind != .literal or last.lo < first.lo) return error.InvalidRegex;
                first.hi = last.lo;
            }
            _ = try p.store(first);
        }
        return p.add(.{ .op = if (neg) .negate else .class, .a = start, .b = p.atoms });
    }
    fn atom(p: *Parser, depth: usize) Error!Id {
        if (p.eat('(')) {
            if (depth >= 24) return error.RegexLimit;
            var group: Id = 0;
            if (p.eat('?')) {
                if (!p.eat(':')) return error.UnsupportedRegex;
            } else {
                if (p.groups == max_groups) return error.RegexLimit;
                p.groups += 1;
                group = p.groups;
            }
            const expr = try p.expression(depth + 1);
            if (!p.eat(')')) return error.InvalidRegex;
            return if (group == 0) expr else p.add(.{ .op = .group, .a = expr, .b = (group - 1) * 2 });
        }
        if (p.eat('[')) return p.characterClass();
        if (p.eat('^')) return p.add(.{ .op = .start });
        if (p.eat('$')) return p.add(.{ .op = .end });
        if (p.eat('.')) return p.add(.{ .op = .dot });
        if (p.eat('*') or p.eat('+') or p.eat('?') or p.eat('{')) return error.InvalidRegex;
        const item = if (p.eat('\\')) blk: {
            if (p.eat('b')) return p.add(.{ .op = .boundary });
            if (p.eat('B')) return p.add(.{ .op = .nonboundary });
            break :blk try p.escaped(false);
        } else Atom.literal(try p.scalar());
        return p.add(.{ .op = .char, .a = try p.store(item) });
    }
    fn countNumber(p: *Parser) Error!Id {
        const start = p.at;
        var n: Id = 0;
        while (p.at < p.expr.len and std.ascii.isDigit(p.expr[p.at])) : (p.at += 1) {
            n = n * 10 + (p.expr[p.at] - '0');
            if (n > cap) return error.RegexLimit;
        }
        if (start == p.at) return error.InvalidRegex;
        return n;
    }
    fn term(p: *Parser, depth: usize) Error!Id {
        const groups = p.groups;
        const value = try p.atom(depth);
        var min: Id = 0;
        var max: Id = forever;
        if (p.eat('?')) {
            max = 1;
        } else if (p.eat('+')) {
            min = 1;
        } else if (p.eat('{')) {
            min = try p.countNumber();
            if (!p.eat(',')) max = min else if (p.at < p.expr.len and p.expr[p.at] != '}') {
                max = try p.countNumber();
            }
            if (min > max or !p.eat('}')) return error.InvalidRegex;
        } else if (!p.eat('*')) return value;
        switch (p.nodes[value].op) {
            .start, .end, .boundary, .nonboundary => return error.InvalidRegex,
            else => {},
        }
        return p.add(.{ .op = .repeat, .a = value, .min = min, .max = max, .lazy = p.eat('?'), .first_group = groups, .last_group = p.groups });
    }
    fn sequence(p: *Parser, depth: usize) Error!Id {
        var result: ?Id = null;
        while (p.at < p.expr.len and p.expr[p.at] != ')' and p.expr[p.at] != '|') {
            const value = try p.term(depth);
            result = if (result) |prev| try p.add(.{ .op = .concat, .a = prev, .b = value }) else value;
        }
        return result orelse p.add(.{ .op = .empty });
    }
    fn expression(p: *Parser, depth: usize) Error!Id {
        var result = try p.sequence(depth);
        while (p.eat('|')) result = try p.add(.{ .op = .fork, .a = result, .b = try p.sequence(depth) });
        return result;
    }

    fn body(p: *Parser, node: Node, after: Id) Error!Id {
        const child = try p.lower(node.a, after);
        if (node.first_group == node.last_group) return child;
        // Captures inside a repeated alternative belong to its last iteration.
        return p.engine.emit(.{ .op = .reset, .next = child, .arg = node.first_group * 2, .extra = node.last_group * 2 });
    }
    fn lower(p: *Parser, id: Id, after: Id) Error!Id {
        p.visits += 1;
        if (p.visits > cap * 8) return error.RegexLimit;
        const m = p.engine;
        const n = p.nodes[id];
        switch (n.op) {
            .empty => return after,
            .concat => return p.lower(n.a, try p.lower(n.b, after)),
            .group => {
                const end = try m.emit(.{ .op = .save, .next = after, .arg = n.b + 1 });
                const start = try p.lower(n.a, end);
                return m.emit(.{ .op = .save, .next = start, .arg = n.b });
            },
            .fork => return m.branch(try p.lower(n.a, after), try p.lower(n.b, after)),
            .repeat => {
                var next = after;
                var required = n.min;
                if (n.max == forever) {
                    const loop = try m.branch(0, 0);
                    const child = try p.body(n, loop);
                    m.code[loop].next = if (n.lazy) after else child;
                    m.code[loop].arg = if (n.lazy) child else after;
                    next = loop;
                    if (required > 0) {
                        required -= 1;
                        next = child;
                    }
                } else {
                    for (n.min..n.max) |_| {
                        const child = try p.body(n, next);
                        next = if (n.lazy) try m.branch(after, child) else try m.branch(child, after);
                    }
                }
                for (0..required) |_| next = try p.body(n, next);
                return next;
            },
            else => return m.emit(.{ .op = n.op, .next = after, .arg = n.a, .extra = n.b }),
        }
    }
};

pub const Hit = struct {
    start: usize,
    end: usize,
    marks: [2 * max_groups]u32 = @splat(missing),
};
pub const Matcher = struct {
    a: Allocator,
    text: []const u8,
    exact: bool,
    whole_word: bool,
    code: [cap]Inst = undefined,
    count: Id = 0,
    root: Id = 0,
    atoms: [cap]Atom = undefined,
    order: [cap]Id = undefined,
    states: Id = 0,
    stride: usize = 1,
    trace: []u8 = &.{},
    from: usize = 0,
    groups: u8 = 0,

    fn emit(m: *Matcher, inst: Inst) Error!Id {
        if (m.count == cap) return error.RegexLimit;
        m.code[m.count] = inst;
        m.count += 1;
        return m.count - 1;
    }
    fn branch(m: *Matcher, left: Id, right: Id) Error!Id {
        const result = try m.emit(.{ .op = .fork, .next = left, .arg = right, .extra = @intCast(m.stride) });
        m.stride += 1;
        return result;
    }

    // A consuming instruction reads only the next scalar's row. Resolve
    // same-row dependencies once, and reject unbounded nullable loops.
    fn visit(m: *Matcher, marks: *[cap]u8, pc: Id) Error!void {
        if (marks[pc] == 2) return;
        if (marks[pc] == 1) return error.UnsupportedRegex;
        marks[pc] = 1;
        const ins = m.code[pc];
        switch (ins.op) {
            .accept, .char, .dot, .class, .negate => {},
            .fork => {
                try m.visit(marks, ins.next);
                try m.visit(marks, ins.arg);
            },
            else => try m.visit(marks, ins.next),
        }
        marks[pc] = 2;
        m.order[m.states] = pc;
        m.states += 1;
    }
    pub fn init(m: *Matcher, a: Allocator, text: []const u8, pattern: []const u8, exact: bool, whole_word: bool) !void {
        if (pattern.len > pattern_limit) return error.RegexLimit;
        m.* = .{ .a = a, .text = text, .exact = exact, .whole_word = whole_word };
        var parser = Parser{ .expr = pattern, .engine = m };
        const root = try parser.expression(0);
        if (parser.at != pattern.len) return error.InvalidRegex;
        m.groups = parser.groups;
        m.root = try parser.lower(root, try m.emit(.{ .op = .accept }));
        var marks: [cap]u8 = @splat(0);
        var cost: usize = m.count;
        for (m.code[0..m.count], 0..) |ins, pc| {
            try m.visit(&marks, @intCast(pc));
            if (ins.op == .class or ins.op == .negate) cost += ins.extra - ins.arg;
        }
        // Reject expensive patterns before scanning or allocating a table.
        // At most one trace bit per instruction per byte, at most 4 MiB.
        if (text.len >= work_limit / cost) return error.RegexLimit;
        m.trace = try a.alloc(u8, ((text.len + 1) * m.stride + 7) / 8);
        errdefer m.deinit();
        @memset(m.trace, 0);
        var rows: [2][cap]bool = undefined;
        var current: u1 = 0;
        var end = text.len;
        var pos = end;
        var ch: u21 = 0;
        while (true) {
            m.step(&rows[current], &rows[1 - current], pos, ch);
            if (pos == 0) break;
            current = 1 - current;
            end = pos;
            pos -= 1;
            while (pos > 0 and text[pos] & 0xc0 == 0x80) pos -= 1;
            if (text[pos] < 128 and end == pos + 1) {
                ch = text[pos];
            } else {
                const width = std.unicode.utf8ByteSequenceLength(text[pos]) catch return error.InvalidUtf8;
                if (end - pos != width) return error.InvalidUtf8;
                ch = std.unicode.utf8Decode(text[pos..end]) catch return error.InvalidUtf8;
            }
        }
    }
    pub fn deinit(m: *Matcher) void {
        m.a.free(m.trace);
    }
    inline fn set(m: *Matcher, bit: usize) void {
        m.trace[bit >> 3] |= @as(u8, 1) << @intCast(bit & 7);
    }
    inline fn has(m: *const Matcher, bit: usize) bool {
        return m.trace[bit >> 3] & (@as(u8, 1) << @intCast(bit & 7)) != 0;
    }
    fn inClass(m: *const Matcher, ins: Inst, ch: u21) bool {
        for (m.atoms[ins.arg..ins.extra]) |item| if (item.contains(ch, m.exact)) return true;
        return false;
    }
    fn step(m: *Matcher, row: *[cap]bool, next: *const [cap]bool, pos: usize, ch: u21) void {
        const end = pos == m.text.len;
        const left = if (pos == 0) 0 else m.text[pos - 1];
        const right = if (end) 0 else m.text[pos];
        const base = pos * m.stride;
        for (m.order[0..m.states]) |pc| {
            const ins = m.code[pc];
            row[pc] = switch (ins.op) {
                .accept => !m.whole_word or !search.isWordChar(right),
                .char => !end and next[ins.next] and m.atoms[ins.arg].contains(ch, m.exact),
                .dot => !end and next[ins.next] and ch != '\n' and ch != '\r' and ch != 0x2028 and ch != 0x2029,
                .class, .negate => !end and next[ins.next] and (m.inClass(ins, ch) != (ins.op == .negate)),
                .start => (pos == 0 or left == '\n' or (left == '\r' and right != '\n')) and row[ins.next],
                .end => (end or right == '\r' or (right == '\n' and left != '\r')) and row[ins.next],
                .boundary, .nonboundary => ((word(left) != word(right)) == (ins.op == .boundary)) and row[ins.next],
                .save, .reset => row[ins.next],
                .fork => blk: {
                    if (row[ins.next]) m.set(base + ins.extra);
                    break :blk row[ins.next] or row[ins.arg];
                },
                else => unreachable,
            };
        }
        if (row[m.root] and (!m.whole_word or !search.isWordChar(left))) m.set(base);
    }

    pub fn nextMatch(m: *Matcher) ?Hit {
        while (m.from <= m.text.len and !m.has(m.from * m.stride)) m.from += 1;
        if (m.from > m.text.len) return null;
        var result = Hit{ .start = m.from, .end = m.from };
        var pc = m.root;
        while (true) {
            const ins = m.code[pc];
            pc = ins.next;
            switch (ins.op) {
                .accept => break,
                .fork => if (!m.has(result.end * m.stride + ins.extra)) {
                    pc = ins.arg;
                },
                .save => result.marks[ins.arg] = @intCast(result.end),
                .reset => @memset(result.marks[ins.arg..ins.extra], missing),
                .char, .dot, .class, .negate => result.end += std.unicode.utf8ByteSequenceLength(m.text[result.end]) catch unreachable,
                .start, .end, .boundary, .nonboundary => {},
                else => unreachable,
            }
        }
        // Continuation bytes never have success bits. Empty matches make
        // progress even at a line boundary or after the last scalar.
        m.from = @max(result.end, result.start + 1);
        return result;
    }
};

test "editor regex handles ordered branches and nested greedy repetitions without retrying a suffix" {
    const t = std.testing;
    var m: Matcher = undefined;
    try m.init(t.allocator, "aaaaa", "(a+)+b|a", false, false);
    defer m.deinit();
    for (0..5) |i| {
        const hit = m.nextMatch().?;
        try t.expectEqual(i, hit.start);
        try t.expectEqual(i + 1, hit.end);
    }
    try t.expect(m.nextMatch() == null);
}

test "editor regex rejects malformed and unbounded expressions before allocating a large trace" {
    const t = std.testing;
    var m: Matcher = undefined;
    for ([_][]const u8{ "(", ")", "[", "[z-a]", "a{3,1}", "a{1", "*a", "a**", "\\", "\\u00x0" }) |p| {
        try t.expectError(error.InvalidRegex, m.init(t.allocator, "a", p, true, false));
    }
    for ([_][]const u8{ "(?=a)", "(?<=a)", "(a)\\1", "(?:a?)*", "\\p{Letter}" }) |p| {
        try t.expectError(error.UnsupportedRegex, m.init(t.allocator, "a", p, true, false));
    }
    for ([_][]const u8{ "a{300}", "(ab){150}", "((a{0}){200}){200}" }) |p| {
        try t.expectError(error.RegexLimit, m.init(t.allocator, "a", p, true, false));
    }
    const text = try t.allocator.alloc(u8, 256 * 1024);
    defer t.allocator.free(text);
    @memset(text, 'a');
    try t.expectError(error.RegexLimit, m.init(t.allocator, text, "a{200}", true, false));
    try t.expectError(error.InvalidUtf8, m.init(t.allocator, "\xf0\x90", ".", true, false));
}
