//! Native text input is delivered separately from key bindings. The
//! engine indexes UTF-8 bytes. AppKit and UIKit speak in UTF-16 ranges.
const std = @import("std");
pub const NativeInput = @import("input.zig").NativeInput;
const layout = @import("../layout.zig");
const Interaction = @import("../events.zig").Interaction;
const none = std.math.maxInt(isize);
const Token = struct { id: u32, serial: u64 };

pub const Range = struct {
    start: usize = none,
    len: usize = 0,

    fn bytes(self: Range, text: []const u8, clip: bool) ?[2]u32 {
        const start = byteAt(text, self.start, clip) orelse return null;
        const end = if (self.len == 0) start else byteAt(text, self.start +| self.len, clip) orelse return null;
        return .{ start, end };
    }
};
pub const Selection = union(enum) { bytes: u32, utf16: Range };

fn byteAt(text: []const u8, offset: usize, clip: bool) ?u32 {
    var i: usize = 0;
    var units: usize = 0;
    while (i < text.len and units < offset) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        units += if (len == 4) @as(usize, 2) else 1;
        if (units > offset) return if (clip) @intCast(i) else null;
        i += len;
    }
    if (i > text.len or (!clip and units != offset)) return null;
    return std.math.cast(u32, i);
}

fn utf16(text: []const u8, range: [2]u32) [2]usize {
    const count = @import("../events.zig").utf16Length;
    return .{ count(text[0..range[0]]), count(text[range[0]..range[1]]) };
}

fn terminal(ix: *Interaction, id: u32) bool {
    const doc = ix.doc;
    const node = doc.get(id) orelse return false;
    return node.tag == doc.atoms.textarea and !node.hasAttr(doc.atoms.disabled) and
        doc.getAttribute(id, "data-private") == null and
        std.mem.eql(u8, doc.getAttribute(id, "data-gpu-terminal") orelse "", "true");
}

pub const Session = struct {
    owner: ?Token = null,
    // A PTY viewport is read-only. Keep its marked bytes out of the
    // viewport and the PTY, including while new screen data arrives.
    pending: []u8 = &.{},
    pending_selection: [2]u32 = .{ 0, 0 },

    pub fn reset(self: *Session, a: std.mem.Allocator) void {
        @memset(@as([]volatile u8, self.pending), 0);
        a.free(self.pending);
        self.* = .{};
    }

    pub fn active(self: *const Session, ix: *Interaction) bool {
        const token = self.owner orelse return false;
        if (token.id != ix.doc.focused or token.serial != ix.focus_serial or ix.doc.get(token.id) == null) return false;
        if (self.pending.len != 0) return terminal(ix, token.id);
        const edit = ix.edits.get(token.id) orelse return false;
        return edit.composing != null;
    }

    /// Return selection followed by marked range. Do not expose the size
    /// or selection of a password field, surrounding content or PTY output.
    pub fn ranges(self: *const Session, ix: *Interaction) ?[4]usize {
        const id = ix.doc.focused;
        if (ix.doc.get(id) == null or !layout.isTextInput(ix.doc, id)) return null;
        if (terminal(ix, id)) {
            if (!self.active(ix)) return .{ 0, 0, none, 0 };
            const sel = utf16(self.pending, self.pending_selection);
            return .{ sel[0], sel[1], 0, @import("../events.zig").utf16Length(self.pending) };
        }
        const e = ix.edits.get(id) orelse return null;
        if (layout.isPassword(ix.doc, id) or ix.doc.getAttribute(id, "data-private") != null) {
            const span = e.composing orelse return .{ 0, 0, none, 0 };
            const sel = e.selection();
            const text = e.text.items[span[0]..span[1]];
            const rel = utf16(text, .{ sel[0] - span[0], sel[1] - span[0] });
            return .{ rel[0], rel[1], 0, @import("../events.zig").utf16Length(text) };
        }
        const sel = utf16(e.text.items, e.selection());
        const mark = if (e.composing) |cr| utf16(e.text.items, cr) else [2]usize{ none, 0 };
        return .{ sel[0], sel[1], mark[0], mark[1] };
    }

    fn cancel(self: *Session, ix: *Interaction) void {
        self.reset(ix.gpa);
        ix.cancelComposition();
    }

    /// kind 0 inserts text, 1 updates (or cancels) a preedit and 2
    /// accepts the current mark. Older wrappers send one UTF-8 caret.
    pub fn deliver(self: *Session, ix: *Interaction, filter: ?NativeInput, kind: u32, text: []const u8, selection: Selection, replacement: Range) void {
        const a = ix.gpa;
        const id = ix.doc.focused;
        const active_mark = self.active(ix);
        if (self.owner != null and !active_mark) {
            // A late result must never type into a new field or a new
            // document mounted on the same editor.
            self.reset(a);
            return;
        }
        if (id == 0 or ix.doc.get(id) == null or !layout.isTextInput(ix.doc, id)) return;
        if (kind > 2) return;
        if (!std.unicode.utf8ValidateSlice(text)) return self.cancel(ix);
        const pty = terminal(ix, id);
        const node = ix.doc.node(id);
        if (node.hasAttr(ix.doc.atoms.disabled) or (!pty and node.hasAttr(ix.doc.atoms.readonly)) or
            std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "aria-disabled") orelse "", "true")) return self.cancel(ix);
        if (kind == 2) {
            if (!active_mark) return;
            const bytes = if (pty) self.pending else blk: {
                const e = ix.edits.get(id) orelse return;
                const cr = e.composing orelse return;
                break :blk e.text.items[cr[0]..cr[1]];
            };
            const copy = a.dupe(u8, bytes) catch return;
            defer {
                @memset(@as([]volatile u8, copy), 0);
                a.free(copy);
            }
            return self.deliver(ix, filter, 0, copy, .{ .bytes = 1 }, .{});
        }
        if (text.len == 0) return self.cancel(ix);
        // A private control has no surrounding text in the client. Its
        // selection or active mark is the only valid replacement.
        var target: ?[2]u32 = null;
        if (!pty and replacement.start != none and !layout.isPassword(ix.doc, id) and
            ix.doc.getAttribute(id, "data-private") == null)
        {
            const e = ix.edits.get(id) orelse return;
            const dest = replacement.bytes(e.text.items, false) orelse return self.cancel(ix);
            if (e.composing) |cr| {
                // An explicit range may refer to the existing mark, but
                // stale offsets must never overwrite an unrelated selection.
                if (cr[0] != dest[0] or cr[1] != dest[1]) return self.cancel(ix);
            } else target = dest;
        }
        if (kind == 1) {
            const sel = switch (selection) {
                .bytes => |loc| blk: {
                    var pos: u32 = @intCast(@min(loc, text.len));
                    while (pos != 0 and pos < text.len and text[pos] & 0xc0 == 0x80) pos -= 1;
                    break :blk [2]u32{ pos, pos };
                },
                .utf16 => |range| range.bytes(text, true) orelse return,
            };
            const token = Token{ .id = id, .serial = ix.focus_serial };
            if (pty) {
                if (filter == null or text.len > 64 * 1024) return self.cancel(ix);
                const pending = a.dupe(u8, text) catch return self.cancel(ix);
                self.reset(a);
                self.pending = pending;
                self.pending_selection = sel;
            } else {
                ix.setCompositionRange(text, sel[0], sel[1], target);
                const e = ix.edits.get(id) orelse return;
                if (e.composing == null) return self.reset(a);
            }
            self.owner = token;
            return;
        }
        self.reset(a);
        if (filter) |f| if (f.send(f.context, .{ .text = text }) == .handled) return;
        if (pty or ix.doc.focused != id) return;
        if (target) |dest| return ix.committedReplacement(text, dest);
        // Unmarked IME results (XIM preedit-done before commit, IMM
        // result-only) must still undo separately from ordinary typing.
        const commit = active_mark or replacement.start != none or (selection == .bytes and selection.bytes == 1);
        if (commit) ix.committedText(text) else ix.textInput(text);
    }
};

const t = std.testing;
const Ui = @import("../ui.zig").Ui;
const primary = @import("../events.zig").Modifiers{ .ctrl = true, .meta = true };

fn fixture() !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("../text/font.zig").MockBackend.create(t.allocator) });
    errdefer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='editor' data-code-editor></textarea><input id='field'>");
    ui.resize(360, 220, 1);
    _ = try ui.update();
    ui.ix.focus(ui.doc.elementById("editor"), false);
    return ui;
}

test "IME cancellation preserves reversed selections, redo and model echoes without stray input" {
    const Probe = struct {
        input: usize = 0,
        starts: usize = 0,
        ends: usize = 0,
        block: bool = false,
        fn event(ctx: ?*anyopaque, ev: *@import("../events.zig").Event) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev.type) {
                .beforeinput => if (p.block) ev.preventDefault(),
                .input => p.input += 1,
                .compositionstart => p.starts += 1,
                .compositionend => p.ends += 1,
                else => {},
            }
        }
    };
    const ui = try fixture();
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.focused;
    const e = try ix.editState(id);
    const original = "a🐇éZ";
    try ix.setValue(id, original);
    try t.expect(ix.setSelectionRange(id, 7, 1));
    ix.textInput("x");
    ix.keyDown("z", primary);
    try t.expectEqual(1, e.redo.items.len);
    var probe: Probe = .{};
    for ([_]@import("../events.zig").EventType{ .compositionstart, .compositionend, .beforeinput, .input }) |kind|
        _ = try ix.addListener(id, kind, Probe.event, &probe);

    // IMMs can send an empty notification before the first mark.
    ix.setComposition("", 0);
    try t.expectEqualStrings(original, ix.value(id));
    ix.setComposition("m", 1);
    ix.setComposition("ma", 2);
    try ix.setValue(id, original);
    try t.expectEqualStrings("amaZ", ix.value(id));
    try t.expectEqual(0, probe.input);
    try t.expectEqual(1, probe.starts);
    ix.keyDown("Escape", .{});
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });
    try t.expectEqual(1, probe.ends);
    try t.expectEqual(0, e.undo.items.len);
    try t.expectEqual(1, e.redo.items.len);

    // The IME can mark text outside the selection, e.g. a correction.
    var session: Session = .{};
    defer session.reset(t.allocator);
    session.deliver(ix, null, 1, "国", .{ .utf16 = .{ .start = 1 } }, .{ .start = 3, .len = 1 });
    try t.expectEqualStrings("a🐇国Z", ix.value(id));
    session.deliver(ix, null, 1, "", .{ .bytes = 0 }, .{});
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });
    session.deliver(ix, null, 1, "国", .{ .bytes = 3 }, .{ .start = 3, .len = 1 });
    session.deliver(ix, null, 0, "雪", .{ .bytes = 1 }, .{ .start = 3, .len = 1 });
    try t.expectEqualStrings("a🐇雪Z", ix.value(id));
    try t.expectEqual(1, probe.input);
    try t.expectEqual(1, e.undo.items.len);
    ix.keyDown("z", primary);
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });

    probe.block = true;
    session.deliver(ix, null, 0, "国", .{ .bytes = 1 }, .{ .start = 3, .len = 1 });
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });
    ix.setComposition("m", 1);
    ix.committedText("我");
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual(2, probe.input); // the committed correction and its undo
    try t.expectEqual(probe.starts, probe.ends);
    try t.expectEqual(1, e.redo.items.len);
    try t.expect(e.composing == null);
}

test "IME over-limit replacement cannot leave an earlier candidate pending for unmark" {
    const ui = try fixture();
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("field");
    try ui.doc.setAttribute(id, "maxlength", "1");
    ix.focus(id, false);
    var session: Session = .{};
    defer session.reset(t.allocator);
    session.deliver(ix, null, 1, "n", .{ .bytes = 1 }, .{});
    session.deliver(ix, null, 1, "🐇", .{ .bytes = 4 }, .{});
    try t.expectEqualStrings("", ix.value(id));
    try t.expect(!session.active(ix));
    session.deliver(ix, null, 2, "", .{ .bytes = 0 }, .{});
    try t.expectEqualStrings("", ix.value(id));
    session.deliver(ix, null, 0, "你", .{ .bytes = 1 }, .{});
    try t.expectEqualStrings("你", ix.value(id));
}

test "IME commits all code selections together and never targets a replacement document" {
    const ui = try fixture();
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.focused;
    const e = try ix.editState(id);
    try ix.setValue(id, "a a a");
    var status: [64]u8 = undefined;
    _ = try ix.editorCommand(id, .select_all, "a", "", false, 100, &status);
    try t.expectEqual(2, e.secondary.items.len);
    ix.setComposition("n", 1);
    ix.cancelComposition();
    try t.expectEqual(2, e.secondary.items.len);
    ix.setComposition("n", 1);
    ix.textInput("你");
    try t.expectEqualStrings("你 你 你", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a a a", ix.value(id));
    try t.expectEqual(2, e.secondary.items.len);

    var session: Session = .{};
    defer session.reset(t.allocator);
    session.deliver(ix, null, 1, "n", .{ .bytes = 1 }, .{});
    try ix.setValue(id, "unrelated");
    ix.resetEditor(id);
    session.deliver(ix, null, 0, "late", .{ .bytes = 1 }, .{});
    try t.expectEqualStrings("unrelated", ix.value(id));
    try t.expectEqual(0, e.secondary.items.len);
    try t.expectEqual(0, e.undo.items.len);
    session.deliver(ix, null, 1, "n", .{ .bytes = 1 }, .{});
    ix.windowBlur();
    ix.focus(id, false);
    session.deliver(ix, null, 0, "late", .{ .bytes = 1 }, .{});
    try t.expectEqualStrings("unrelated", ix.value(id));
}
