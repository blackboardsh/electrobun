//! Input handling: hit testing, hover/active/focus state, DOM-style event
//! dispatch (target + bubbling), scrolling, keyboard focus navigation, form
//! control default actions and text editing for <input>/<textarea>.
const std = @import("std");
const builtin = @import("builtin");
const dom = @import("dom.zig");
const geom = @import("geom.zig");
const style_mod = @import("style.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const scrollbar = @import("scrollbar.zig");
const minimap = @import("minimap.zig");
const gutter = @import("editor_gutter.zig");
const inline_mod = @import("inline.zig");
const range_mod = @import("range.zig");
const visual_md = @import("markdown_edit.zig");
const md_image = @import("markdown_image.zig");
const editor_search = @import("editor_search.zig");
const TextOffset = inline_mod.TextOffset;

const Allocator = std.mem.Allocator;
const Document = dom.Document;
const NodeId = dom.NodeId;
const null_id = dom.null_id;

test {
    _ = @import("copy_spacers_test.zig");
    _ = @import("markdown_image_test.zig");
    _ = @import("editor_interaction_test.zig");
    _ = @import("drag_test.zig");
    _ = @import("capture_test.zig");
    _ = @import("textarea_resize_test.zig");
    _ = @import("outside_test.zig");
    _ = @import("modal_test.zig");
    _ = @import("refresh_test.zig");
    _ = @import("long_press_test.zig");
    _ = @import("disabled_button_test.zig");
    _ = @import("patch.zig"); // Retained listener lifetime across a drag.
}

pub const EventType = enum(u6) {
    pointerdown,
    pointerup,
    pointermove,
    pointerenter,
    pointerleave,
    pointerover,
    pointerout,
    click,
    dblclick,
    contextmenu,
    wheel,
    scroll,
    keydown,
    keyup,
    input,
    change,
    focus,
    blur,
    focusin,
    focusout,
    submit,
    toggle,
    beforeinput,
    compositionstart,
    compositionupdate,
    compositionend,
    // synthetic, for bindings
    resize,
    drop,
    // Append to preserve the ordinals used by the C API.
    dragstart,
    dragenter,
    dragleave,
    dragover,
    dragend,
    pointerdownoutside,
    focusoutside,
    pointercancel,
    cancel,
    refresh,
    longpress,

    pub fn isOutside(t: EventType) bool {
        return t == .pointerdownoutside or t == .focusoutside;
    }

    pub fn bubbles(t: EventType) bool {
        return switch (t) {
            .longpress, .refresh, .cancel, .pointerenter, .pointerleave, .focus, .blur, .scroll, .toggle, .resize, .pointerdownoutside, .focusoutside => false,
            else => true,
        };
    }
    pub fn mask(t: EventType) u64 {
        return @as(u64, 1) << @backingInt(t);
    }
    pub fn fromName(name: []const u8) ?EventType {
        const n = if (std.mem.startsWith(u8, name, "on")) name[2..] else name;
        var buf: [32]u8 = undefined;
        if (n.len > buf.len) return null;
        const lower = std.ascii.lowerString(&buf, n);
        if (std.mem.eql(u8, lower, "mousedown")) return .pointerdown;
        if (std.mem.eql(u8, lower, "mouseup")) return .pointerup;
        if (std.mem.eql(u8, lower, "mousemove")) return .pointermove;
        if (std.mem.eql(u8, lower, "mouseenter")) return .pointerenter;
        if (std.mem.eql(u8, lower, "mouseleave")) return .pointerleave;
        if (std.mem.eql(u8, lower, "mouseover")) return .pointerover;
        if (std.mem.eql(u8, lower, "mouseout")) return .pointerout;
        return std.meta.stringToEnum(EventType, lower);
    }
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
    // Browser hosts supply the platform layout for editor accelerators.
    linux_shortcuts: bool = false,
    mac_shortcuts: bool = false,
    _pad: u2 = 0,

    fn wordMotion(m: Modifiers) bool {
        if (builtin.os.tag.isDarwin()) return m.alt;
        // Browsers also accept Ctrl shortcuts on a Mac. Command always
        // takes precedence over word motion when both are held.
        return !m.meta and (m.ctrl or (m.mac_shortcuts and m.alt));
    }

    fn lineMotion(m: Modifiers) bool {
        return m.meta and (builtin.os.tag.isDarwin() or builtin.cpu.arch.isWasm());
    }

    /// The platform's primary shortcut modifier (Command on macOS and iOS).
    pub fn primary(m: Modifiers) bool {
        // Wasm receives the actual DOM modifier bits. Its target OS
        // (WASI) cannot tell us whether the browser runs on macOS.
        if (builtin.cpu.arch.isWasm()) return m.meta or m.ctrl;
        return if (builtin.os.tag.isDarwin()) m.meta else m.ctrl;
    }
};

/// DOM button numbers and the held-buttons mask use different orders for
/// the middle and secondary buttons.
pub fn buttonMask(button: u8) u8 {
    return switch (button) {
        1 => 4,
        2 => 2,
        0, 3...7 => @as(u8, 1) << @intCast(button),
        else => 0,
    };
}

test "pointer capture uses DOM buttons masks for primary, middle, secondary and extra buttons" {
    for ([_]u8{ 1, 4, 2, 8, 16, 32, 64, 128 }, 0..) |mask, button| {
        try std.testing.expectEqual(mask, buttonMask(@intCast(button)));
    }
    try std.testing.expectEqual(0, buttonMask(255));
}

pub const Event = struct {
    type: EventType,
    target: NodeId,
    current_target: NodeId = null_id,
    /// window coordinates (CSS px)
    x: f32 = 0,
    y: f32 = 0,
    button: u8 = 0, // Changed button: primary 0, middle 1, secondary 2.
    buttons: u8 = 0, // Held after this event: primary 1, middle 4, secondary 2.
    detail: u32 = 0,
    mods: Modifiers = .{},
    delta_x: f32 = 0,
    delta_y: f32 = 0,
    /// W3C `key` value ("a", "Enter", "ArrowLeft", ...)
    key: []const u8 = "",
    from_clipboard: bool = false,
    /// Input text, or the final effect ("none", "copy", "move", opt-in "external") on dragend.
    data: []const u8 = "",
    /// Document-local source for internal drags. No field values or paths
    /// are copied between nodes.
    drag_source: NodeId = null_id,
    /// Source row key on a file-tree drop. data carries the target key.
    drag_key: []const u8 = "",
    /// Released outside the source tree. The host chooses whether the
    /// release coordinates identify an eligible pane.
    external_drop: bool = false,
    related: NodeId = null_id,
    /// unique per dispatch (set by Interaction.dispatch)
    serial: u32 = 0,
    default_prevented: bool = false,
    propagation_stopped: bool = false,

    pub fn preventDefault(e: *Event) void {
        e.default_prevented = true;
    }
    pub fn stopPropagation(e: *Event) void {
        e.propagation_stopped = true;
    }
};

pub const Listener = struct {
    node: NodeId,
    type: EventType,
    func: *const fn (ctx: ?*anyopaque, ev: *Event) void,
    ctx: ?*anyopaque,
    id: u32,
};

// A single space belongs to the word that follows it. A run of several
// spaces is its own undo step. Direction changes also split deletions.
const EditGroup = enum {
    none,
    typing,
    newline,
    space,
    spaces,
    back,
    delete,

    fn typed(bytes: []const u8) EditGroup {
        if (bytes.len == 0 or bytes[0] < ' ' or (std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .none) != bytes.len) return .none;
        return if (bytes[0] == ' ') .space else .typing;
    }
};

/// Text editing state of one text control.
pub const EditState = struct {
    outside: ?visual_md.Outside = null,
    images: ?*md_image.State = null,
    suggestion: []const u8 = "",
    suggestion_at: u32 = 0,
    styled: bool = false,
    viewport_cursor: ?u32 = null,
    viewport_cursor_dirty: bool = false,
    tail_limit: ?f32 = null,
    diagnostics: std.ArrayList(paint.Diagnostic) = .empty,
    runs: std.ArrayList(paint.TextRun) = .empty,
    text: std.ArrayList(u8) = .empty,
    caret: u32 = 0,
    anchor: u32 = 0,
    release_tab: bool = false,
    line_starts: std.ArrayList(u32) = .empty,
    position: ?Position = null,
    table_context: ?struct { caret: u32, active: bool } = null,
    reveal_after_layout: bool = false,
    center_after_layout: bool = false,
    caret_viewport: [2]f32 = .{ 0, 0 },
    search_preview: bool = false,
    search_hits: std.ArrayList(editor_search.Range) = .empty,
    search_scope: std.ArrayList(editor_search.Scope) = .empty,
    /// IME composition range (marked text), if composing
    composing: ?[2]u32 = null,
    // Only the bytes touched by the IME are retained, even for a large
    // document. Undo and redo remain untouched until the IME commits.
    preedit: ?*Preedit = null,
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
    group: EditGroup = .none,
    /// preferred x for vertical caret motion
    goal_x: ?f32 = null,
    /// value captured on focus (for `change`)
    focus_value: []u8 = &.{},

    // Sorted disjoint ranges, excluding the primary (the most recent match).
    secondary: std.ArrayList(Selection) = .empty,
    whole_word: bool = false,

    pub const Position = struct { line: u32, column: u32, lines: u32, caret: u32 };

    /// Allocate line offsets only when an editor asks for a gutter or position.
    pub fn editorPosition(e: *EditState, a: Allocator) !Position {
        if (e.position) |p| if (p.caret == e.caret) return p;
        if (e.line_starts.items.len == 0) {
            errdefer e.line_starts.clearRetainingCapacity();
            try e.line_starts.append(a, 0);
            for (e.text.items, 0..) |c, i| if (c == '\n') {
                try e.line_starts.append(a, @intCast(i + 1));
            };
        }
        const starts = e.line_starts.items;
        var lo: usize = 0;
        var hi = starts.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (starts[mid] <= e.caret) lo = mid else hi = mid;
        }
        const column = try std.unicode.utf8CountCodepoints(e.text.items[starts[lo]..e.caret]);
        e.position = .{ .line = @intCast(lo + 1), .column = @intCast(column + 1), .lines = @intCast(starts.len), .caret = e.caret };
        return e.position.?;
    }
    pub const Selection = paint.Selection;
    const Preedit = struct {
        outside: ?visual_md.Outside = null,
        original: []u8,
        selection: Selection,
        secondary: std.ArrayList(Selection),
        whole_word: bool,
    };
    const Snapshot = struct {
        outside: ?visual_md.Outside = null,
        text: []u8,
        caret: u32,
        anchor: u32,
        secondary: []Selection,
        goal_x: ?f32,
        whole_word: bool,
        fn bytes(self: Snapshot) usize {
            return self.text.len + self.secondary.len * @sizeOf(Selection);
        }
        fn free(self: Snapshot, a: Allocator) void {
            a.free(self.text);
            a.free(self.secondary);
        }
    };

    pub fn clearSecondary(e: *EditState) void {
        e.outside = null;
        e.group = .none;
        e.secondary.clearRetainingCapacity();
        e.whole_word = false;
        e.search_preview = false;
        e.center_after_layout = false;
    }

    fn primaryRange(e: *const EditState) Selection {
        const sel = e.selection();
        return .{ .anchor = sel[0], .caret = sel[1], .reversed = e.caret < e.anchor, .goal_x = e.goal_x };
    }

    fn setPrimary(e: *EditState, r: Selection) void {
        e.anchor = if (r.reversed) r.caret else r.anchor;
        e.caret = if (r.reversed) r.anchor else r.caret;
        e.goal_x = r.goal_x;
    }

    fn orderedRanges(e: *const EditState, a: Allocator) ![]Selection {
        const result = try a.alloc(Selection, e.secondary.items.len + 1);
        const main = e.primaryRange();
        const ranges = e.secondary.items;
        var at: usize = 0;
        while (at < ranges.len and ranges[at].anchor < main.anchor) at += 1;
        @memcpy(result[0..at], ranges[0..at]);
        result[at] = main;
        @memcpy(result[at + 1 ..], ranges[at..]);
        return result;
    }

    /// Caller owns the selected text joined in document order. An empty
    /// result means the clipboard should be left untouched.
    pub fn copySelections(e: *const EditState, a: Allocator) ![]u8 {
        return e.copyWithSpacers(a, null);
    }

    fn copyWithSpacers(e: *const EditState, a: Allocator, spec: ?[]const u8) ![]u8 {
        const ranges = try e.orderedRanges(a);
        defer a.free(ranges);
        const text = e.text.items;
        var gaps: std.ArrayList([2]u32) = .empty;
        defer gaps.deinit(a);
        if (spec) |value| {
            if (!try parseSpacers(a, text, value, &gaps)) gaps.clearRetainingCapacity();
        }
        var gap: usize = 0;
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(a);
        for (ranges) |r| {
            if (r.caret > text.len or r.anchor >= r.caret) continue;
            const previous = result.items.len;
            if (previous > 0) try result.append(a, '\n');
            const start = result.items.len;
            var from = r.anchor;
            // Both lists are ordered. A gap can span multiple selections.
            while (gap < gaps.items.len) : (gap += 1) {
                const left, const right = gaps.items[gap];
                if (left >= r.caret) break;
                if (left > from) try result.appendSlice(a, text[from..left]);
                from = @max(from, right);
                if (right > r.caret) break;
            }
            if (from < r.caret) try result.appendSlice(a, text[from..r.caret]);
            if (result.items.len == start) result.shrinkRetainingCapacity(previous);
        }
        return result.toOwnedSlice(a);
    }

    // data-copy-omit="2:3,7:9" lists half-open UTF-8 byte ranges of
    // display-only LF spacers. A trailing spacer can supply the newline
    // after an unterminated source line. Ignore the entire map if stale.
    fn parseSpacers(a: Allocator, text: []const u8, spec: []const u8, gaps: *std.ArrayList([2]u32)) !bool {
        var previous: u32 = 0;
        var entries = std.mem.splitScalar(u8, spec, ',');
        while (entries.next()) |entry| {
            const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return false;
            if (std.mem.indexOfNone(u8, entry, "0123456789:") != null) return false;
            const left = std.fmt.parseUnsigned(u32, entry[0..colon], 10) catch return false;
            const right = std.fmt.parseUnsigned(u32, entry[colon + 1 ..], 10) catch return false;
            if (left < previous or left >= right or right > text.len) return false;
            if (left != 0 and text[left - 1] != '\n' and right != text.len) return false;
            if (!std.mem.allEqual(u8, text[left..right], '\n')) return false;
            try gaps.append(a, .{ left, right });
            previous = right;
        }
        return true;
    }

    fn dropSuggestion(e: *EditState, gpa: Allocator) void {
        gpa.free(e.suggestion);
        e.suggestion = "";
    }

    fn discardImages(e: *EditState, gpa: Allocator) void {
        const images = e.images orelse return;
        images.deinit(gpa);
        gpa.destroy(images);
        e.images = null;
    }

    fn dropPreedit(e: *EditState, a: Allocator) void {
        e.composing = null;
        const draft = e.preedit orelse return;
        e.preedit = null;
        @memset(@as([]volatile u8, draft.original), 0);
        a.free(draft.original);
        draft.secondary.deinit(a);
        a.destroy(draft);
    }

    fn unchangedDuringPreedit(e: *const EditState, value: []const u8) bool {
        const mark = e.composing orelse return false;
        const src = e.text.items;
        const original = e.preedit.?.original;
        const start = mark[0];
        const tail = start + original.len;
        return value.len == tail + src.len - mark[1] and
            std.mem.eql(u8, value[0..start], src[0..start]) and
            std.mem.eql(u8, value[start..tail], original) and
            std.mem.eql(u8, value[tail..], src[mark[1]..]);
    }

    fn deinit(e: *EditState, gpa: Allocator) void {
        e.dropPreedit(gpa);
        e.discardImages(gpa);
        e.dropSuggestion(gpa);
        e.secondary.deinit(gpa);
        e.search_hits.deinit(gpa);
        e.search_scope.deinit(gpa);
        e.diagnostics.deinit(gpa);
        e.runs.deinit(gpa);
        e.line_starts.deinit(gpa);
        e.text.deinit(gpa);
        for (e.undo.items) |s| s.free(gpa);
        for (e.redo.items) |s| s.free(gpa);
        e.undo.deinit(gpa);
        e.redo.deinit(gpa);
        gpa.free(e.focus_value);
    }

    pub fn replacedRange(e: *const EditState) ?[2]u32 {
        const mark = e.composing orelse return null;
        return .{ mark[0], mark[0] + @as(u32, @intCast(e.preedit.?.original.len)) };
    }

    pub fn selection(e: *const EditState) [2]u32 {
        return .{ @min(e.caret, e.anchor), @max(e.caret, e.anchor) };
    }
};

pub const Cursor = @import("css/properties.zig").Cursor;

pub const Host = struct {
    ctx: ?*anyopaque = null,
    set_cursor: ?*const fn (ctx: ?*anyopaque, c: Cursor) void = null,
    clipboard_read: ?*const fn (ctx: ?*anyopaque, gpa: Allocator) ?[]u8 = null,
    clipboard_write: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// caret rectangle for IME candidate window placement (window coords)
    ime_rect: ?*const fn (ctx: ?*anyopaque, r: geom.Rect) void = null,
    /// Start a native window drag from the current press. Hosts whose drag
    /// is modal (macOS) return when the button is released, reporting
    /// whether the window moved; the press is then finished here: a press
    /// that didn't move the window still clicks.
    begin_window_drag: ?*const fn (ctx: ?*anyopaque) bool = null,
    /// Stage a plain-text offer for the active gesture. Empty clears it.
    drag_text: ?*const fn (ctx: ?*anyopaque, text: []const u8, allow_move: bool) void = null,
    request_frame: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const Interaction = struct {
    gpa: Allocator,
    doc: *Document,
    L: *layout.Layout,
    dl: *paint.DisplayList,
    host: Host = .{},
    modal: @import("modal.zig").Dialogs = .{},
    pull: @import("refresh.zig").Gesture = .{},
    hold: @import("long_press.zig").Hold = .{},
    /// Called only when a keyboard movement needs new editor row geometry
    /// before the next frame. Painting stays with the normal update.
    prepare_editor_layout: ?*const fn (*Interaction) bool = null,
    listeners: std.ArrayList(Listener) = .empty,
    // Keep document-level observations off the ordinary pointer path.
    outside_listeners: std.ArrayList(Listener) = .empty,
    outside_depth: usize = 0,
    next_listener: u32 = 1,
    /// all events are also reported here (bindings that queue events)
    sink: ?*const fn (ctx: ?*anyopaque, ev: *const Event) void = null,
    sink_ctx: ?*anyopaque = null,
    edits: std.AutoHashMapUnmanaged(NodeId, *EditState) = .empty,

    /// CSS to device scale for pixel-snapped control hit areas.
    pixel_scale: f32 = 1,
    pointer_x: f32 = -1,
    pointer_y: f32 = -1,
    buttons: u8 = 0,
    down_target: NodeId = null_id,
    // A captured handle owns the gesture even outside its bounds. Interactive
    // surfaces can opt into receiving every press and release in a chord.
    pointer_capture: NodeId = null_id,
    capture_buttons: bool = false,
    capture_click: ?[2]f32 = null,
    // Retain the original inverse and grab offset across display-list rebuilds.
    resize_drag: ?struct { inv: geom.Transform, y: f32, height: f32 } = null,
    ignored_ups: u8 = 0,
    /// An opt-in drag source can observe the rest of its gesture after
    /// pointer dispatch without stealing events from the actual target.
    drag_observer: ?DragObserver = null,
    internal_drag: InternalDrag = .{},
    task_press: ?TaskPress = null,
    next_image_id: u32 = 0,

    last_click_time: f64 = 0,
    last_click_x: f32 = 0,
    last_click_y: f32 = 0,
    last_click_target: NodeId = null_id,
    click_count: u32 = 0,
    cursor: Cursor = .default,
    /// selecting text with the mouse in a text control
    drag_select: NodeId = null_id,
    drag_lines: ?gutter.Range = null,
    bar_drag: ?struct { node: NodeId, axis: scrollbar.Axis, grab: f32 } = null,
    drag_minimap: NodeId = null_id,
    hover_minimap: NodeId = null_id,
    minimap_grab: f32 = 0,
    /// Range controls keep receiving a drag after the pointer leaves the track.
    drag_range: NodeId = null_id,
    range_start_value: f64 = 0,
    range_drag_offset: f32 = 0,
    range_value_buf: [128]u8 = undefined,
    keyboard_focus: bool = false,
    /// Invalidates late native IME replies, including a blur/refocus cycle.
    focus_serial: u64 = 0,
    next_serial: u32 = 0,
    /// open <select> popup: the select, its listbox overlay and highlighted index
    popup_select: NodeId = null_id,
    popup: NodeId = null_id,
    popup_index: usize = 0,
    now: f64 = 0,
    /// time of the last caret movement (blink restarts)
    caret_time: f64 = 0,
    caret_moved: bool = false,

    pub fn init(gpa: Allocator, doc: *Document, L: *layout.Layout, dl: *paint.DisplayList) Interaction {
        return .{ .gpa = gpa, .doc = doc, .L = L, .dl = dl };
    }

    pub fn deinit(ix: *Interaction) void {
        ix.modal.deinit(ix.gpa);
        ix.listeners.deinit(ix.gpa);
        ix.outside_listeners.deinit(ix.gpa);
        var it = ix.edits.valueIterator();
        while (it.next()) |e| {
            e.*.deinit(ix.gpa);
            ix.gpa.destroy(e.*);
        }
        ix.edits.deinit(ix.gpa);
    }

    // -----------------------------------------------------------------------
    // Listeners
    // -----------------------------------------------------------------------

    fn listenerList(ix: *Interaction, t: EventType) *std.ArrayList(Listener) {
        return if (t.isOutside()) &ix.outside_listeners else &ix.listeners;
    }

    pub fn addListener(ix: *Interaction, node: NodeId, t: EventType, func: *const fn (?*anyopaque, *Event) void, ctx: ?*anyopaque) !u32 {
        const id = ix.next_listener;
        ix.next_listener += 1;
        try ix.listenerList(t).append(ix.gpa, .{ .node = node, .type = t, .func = func, .ctx = ctx, .id = id });
        ix.doc.node(node).listeners |= t.mask();
        return id;
    }

    pub fn removeListener(ix: *Interaction, id: u32) void {
        if (ix.hold.listener == id) ix.hold.cancel(ix);
        for (ix.outside_listeners.items) |*l| {
            if (l.id == id) {
                l.id = 0;
                ix.compactOutside();
                return;
            }
        }
        for (ix.listeners.items, 0..) |l, i| {
            if (l.id == id) {
                _ = ix.listeners.swapRemove(i);
                return;
            }
        }
    }

    /// Remove all listeners of a node (when it is destroyed).
    pub fn removeNodeListeners(ix: *Interaction, node: NodeId) void {
        if (ix.hold.target == node or ix.hold.down == node) ix.hold.cancel(ix);
        if (ix.pointer_capture == node) ix.cancelPress(0);
        if (ix.internal_drag.source == node) ix.cancelPress(0);
        if (ix.internal_drag.target == node) {
            ix.internal_drag.target = null_id;
            ix.internal_drag.accepted = false;
        }
        if (ix.drag_observer) |drag| {
            if (drag.source == node or ix.down_target == node) ix.notifyDrag(null);
        }
        if (ix.bar_drag) |drag| if (drag.node == node) ix.cancelPress(0);
        if (ix.drag_range == node) ix.drag_range = null_id;
        if (ix.drag_minimap == node) ix.drag_minimap = null_id;
        if (ix.hover_minimap == node) ix.hover_minimap = null_id;
        for (ix.outside_listeners.items) |*l| {
            if (l.node == node) l.id = 0;
        }
        ix.compactOutside();
        var i: usize = 0;
        while (i < ix.listeners.items.len) {
            if (ix.listeners.items[i].node == node) _ = ix.listeners.swapRemove(i) else i += 1;
        }
        if (ix.edits.fetchRemove(node)) |kv| {
            kv.value.deinit(ix.gpa);
            ix.gpa.destroy(kv.value);
        }
    }

    fn beginEvent(ix: *Interaction, ev: *Event) void {
        if (ev.serial == 0) {
            ix.next_serial +%= 1;
            if (ix.next_serial == 0) ix.next_serial = 1;
            ev.serial = ix.next_serial;
        }
        if (ix.sink) |s| s(ix.sink_ctx, ev);
    }

    // During delivery a listener may remove itself, unmount another owner
    // or change focus. Retire slots immediately and compact after reentry.
    fn compactOutside(ix: *Interaction) void {
        if (ix.outside_depth != 0 or ix.outside_listeners.items.len == 0) return;
        var n: usize = 0;
        for (ix.outside_listeners.items, 0..) |l, i| {
            if (l.id == 0) continue;
            if (n != i) ix.outside_listeners.items[n] = l;
            n += 1;
        }
        ix.outside_listeners.shrinkRetainingCapacity(n);
    }

    /// Each observer receives its own non-bubbling notification. It cannot
    /// cancel the actual press/focus or read the destination control's data.
    pub fn notifyOutside(ix: *Interaction, kind: EventType, origin: *const Event) void {
        std.debug.assert(kind.isOutside());
        const count = ix.outside_listeners.items.len;
        if (count == 0) return;
        const focused = ix.doc.focused;
        ix.outside_depth += 1;
        defer {
            ix.outside_depth -= 1;
            ix.compactOutside();
        }
        for (0..count) |i| {
            if (kind == .focusoutside and ix.doc.focused != focused) break;
            const l = ix.outside_listeners.items[i];
            if (l.id == 0 or l.type != kind or !ix.liveEndpoint(l.node)) continue;
            if (origin.target != null_id) {
                if (!ix.doc.isAlive(origin.target)) break;
                if (ix.doc.isInclusiveAncestor(l.node, origin.target)) continue;
            }
            var ev = Event{
                .type = kind,
                .target = l.node,
                .related = origin.target,
                .x = origin.x,
                .y = origin.y,
                .button = origin.button,
                .buttons = origin.buttons,
                .mods = origin.mods,
            };
            ix.beginEvent(&ev);
            if (ix.outside_listeners.items[i].id != l.id or !ix.doc.isAlive(l.node)) continue;
            ev.current_target = l.node;
            l.func(l.ctx, &ev);
        }
    }

    /// Dispatch to target and (if bubbling) its ancestors. Returns false if
    /// the default action was prevented.
    pub fn dispatch(ix: *Interaction, ev: *Event) bool {
        if (ev.target == null_id or ix.doc.get(ev.target) == null) return true;
        if (ix.outside_listeners.items.len != 0 and (ev.type == .pointerdown or ev.type == .focusin)) {
            const focused = ix.doc.focused;
            ix.notifyOutside(if (ev.type == .pointerdown) .pointerdownoutside else .focusoutside, ev);
            if (!ix.doc.isAlive(ev.target) or (ev.type == .focusin and focused != ix.doc.focused)) return true;
        }
        ix.beginEvent(ev);
        // the propagation path is fixed before any listener runs (DOM semantics):
        // listeners may mutate or destroy the tree
        var path_buf: [256]NodeId = undefined;
        var n_path: usize = 0;
        var cur = ev.target;
        while (cur != null_id and n_path < path_buf.len) {
            const n = ix.doc.get(cur) orelse break;
            if (n.kind == .document) break;
            path_buf[n_path] = cur;
            n_path += 1;
            if (!ev.type.bubbles() or cur == ix.modal.top()) break;
            cur = n.parent;
        }
        for (path_buf[0..n_path]) |id| {
            const n = ix.doc.get(id) orelse continue;
            if (n.listeners & ev.type.mask() != 0) {
                ev.current_target = id;
                var i: usize = 0;
                const listeners = ix.listenerList(ev.type);
                while (i < listeners.items.len) : (i += 1) {
                    const l = listeners.items[i];
                    if (l.id != 0 and l.node == id and l.type == ev.type) l.func(l.ctx, ev);
                }
            }
            if (ev.propagation_stopped) break;
        }
        return !ev.default_prevented;
    }

    fn fire(ix: *Interaction, t: EventType, target: NodeId) bool {
        var ev = Event{ .type = t, .target = target, .x = ix.pointer_x, .y = ix.pointer_y };
        return ix.dispatch(&ev);
    }

    // -----------------------------------------------------------------------
    // Pointer
    // -----------------------------------------------------------------------

    pub const DragObserver = struct {
        source: NodeId,
        ctx: *anyopaque,
        notify: *const fn (*anyopaque, ?*const Event) void,
    };
    fn notifyDrag(ix: *Interaction, ev: ?*const Event) void {
        const observer = ix.drag_observer orelse return;
        if (ev == null or ev.?.type == .pointerup) ix.drag_observer = null;
        if (ix.doc.get(observer.source) != null) observer.notify(observer.ctx, ev);
    }

    const InternalDrag = struct {
        source: NodeId = null_id,
        target: NodeId = null_id,
        press_x: f32 = 0,
        press_y: f32 = 0,
        mods: Modifiers = .{},
        started: bool = false,
        accepted: bool = false,
    };

    /// Escape and capture loss also cancel a press below the drag threshold.
    pub fn hasInternalDrag(ix: *const Interaction) bool {
        return ix.internal_drag.source != null_id;
    }

    pub fn hasPointerCapture(ix: *const Interaction) bool {
        return ix.pointer_capture != null_id;
    }

    // An explicit resize handle can capture a press on itself or on its
    // decorative child. Plain buttons and editable fields keep their usual
    // press, hover, selection and click behavior.
    const Capture = struct { handle: NodeId, buttons: bool };

    fn captureHandle(ix: *Interaction, target: NodeId) ?Capture {
        const key = ix.doc.interner.lookup("data-pointer-capture") orelse return null;
        var cur = target;
        while (ix.doc.get(cur)) |n| : (cur = n.parent) {
            if (cur == ix.modal.top() or n.hasAttr(ix.doc.atoms.disabled)) return null;
            if (n.getAttr(key)) |v| {
                const buttons = std.mem.eql(u8, v, "buttons");
                if (!buttons and !std.mem.eql(u8, v, "primary")) return null;
                return .{ .handle = cur, .buttons = buttons };
            }
        }
        return null;
    }

    /// Browsers normally forward secondary input via contextmenu alone.
    /// Only opt-in surfaces need the full stream of mouse button changes.
    pub fn capturesButtonsAt(ix: *Interaction, x: f32, y: f32) bool {
        if (ix.hasPointerCapture()) return ix.capture_buttons;
        if (ix.popup != null_id or ix.hasScrollbarDrag() or ix.buttons != 0) return false;
        if (ix.doc.interner.lookup("data-pointer-capture") == null) return false;
        const region = ix.liveRegionAt(x, y);
        if (region) |r| if (r.bar != .none or r.resize) return false;
        const target = if (region) |r| r.node else ix.bodyOrRoot();
        const capture = ix.captureHandle(target) orelse return false;
        return capture.buttons;
    }

    fn captureValid(ix: *Interaction) bool {
        const id = ix.pointer_capture;
        if (ix.resize_drag == null) {
            const capture = ix.captureHandle(id) orelse return false;
            if (capture.handle != id or capture.buttons != ix.capture_buttons) return false;
        }
        const doc = ix.doc;
        const inert = doc.interner.lookup("inert");
        var cur = id;
        while (doc.get(cur)) |n| : (cur = n.parent) {
            if (cur == doc.root) return true;
            if (n.hasAttr(doc.atoms.hidden) or n.hasAttr(doc.atoms.disabled) or doc.isClosedDetailsContent(n)) return false;
            if (inert) |attr| if (n.hasAttr(attr)) return false;
            const style = style_mod.of(doc, cur);
            if (style.display == .none or style.visibility != .visible) return false;
            if (cur == id) {
                const box = layout.boxOfNode(n) orelse return false;
                if (ix.resize_drag != null and (n.tag != doc.atoms.textarea or style.resize != .vertical)) return false;
                if (style.pointer_events == .none or box.w <= 0 or box.h <= 0) return false;
            }
        }
        return false;
    }

    fn withinCaptureClick(ix: *Interaction) bool {
        const origin = ix.capture_click orelse return false;
        return @abs(ix.pointer_x - origin[0]) <= 4 and @abs(ix.pointer_y - origin[1]) <= 4;
    }

    fn capturedEvent(ix: *Interaction, target: NodeId, kind: EventType, button: u8, mods: Modifiers) void {
        var ev = Event{
            .type = kind,
            .target = target,
            .x = ix.pointer_x,
            .y = ix.pointer_y,
            .button = button,
            .buttons = ix.buttons,
            .mods = mods,
        };
        _ = ix.dispatch(&ev);
    }

    fn finishCapture(ix: *Interaction, button: u8, release: bool, mods: Modifiers) void {
        const target = ix.pointer_capture;
        if (release and ix.capture_buttons and ix.buttons & ~buttonMask(button) != 0) {
            ix.buttons &= ~buttonMask(button);
            return ix.capturedEvent(target, .pointerup, button, mods);
        }
        if (!release) {
            // Late releases from a cancelled gesture must not reach whatever
            // control now lies under the pointer.
            const lost = if (ix.capture_buttons) ix.buttons else @as(u8, 1);
            ix.ignored_ups |= lost;
            ix.buttons &= ~lost;
        }
        const resizing = ix.resize_drag != null;
        ix.resize_drag = null;
        ix.pointer_capture = null_id;
        ix.capture_buttons = false;
        // Captured handles normally suppress click entirely. A resizable
        // sash may opt into double-click reset after two stationary presses.
        const tap = release and ix.withinCaptureClick();
        ix.capture_click = null;
        const reset = tap and ix.last_click_target == target and ix.now - ix.last_click_time < 0.5 and
            @abs(ix.pointer_x - ix.last_click_x) <= 4 and @abs(ix.pointer_y - ix.last_click_y) <= 4;
        ix.last_click_target = if (tap and !reset) target else null_id;
        if (tap) {
            ix.last_click_time = ix.now;
            ix.last_click_x = ix.pointer_x;
            ix.last_click_y = ix.pointer_y;
        }
        ix.finishPress(button, false);
        if (!resizing) ix.capturedEvent(target, if (release) .pointerup else .pointercancel, button, mods);
        if (reset and ix.doc.isAlive(target)) {
            var dbl = Event{ .type = .dblclick, .target = target, .x = ix.pointer_x, .y = ix.pointer_y, .mods = mods, .detail = 2 };
            _ = ix.dispatch(&dbl);
        }
        const hit = if (release and ix.pointer_x >= 0 and ix.pointer_y >= 0 and ix.pointer_x < ix.L.viewport_w and ix.pointer_y < ix.L.viewport_h)
            ix.hitTest(ix.pointer_x, ix.pointer_y)
        else
            null_id;
        ix.updateHover(hit);
        ix.updateCursor(hit);
    }

    pub fn dragging(ix: *const Interaction) bool {
        return ix.internal_drag.started;
    }

    fn dragSource(ix: *Interaction, from: NodeId) NodeId {
        const doc = ix.doc;
        const attr = doc.interner.lookup("draggable") orelse return null_id;
        const w = &doc.atoms;
        var cur = from;
        while (doc.get(cur)) |n| : (cur = n.parent) {
            if (cur == ix.modal.top() or n.hasAttr(w.disabled)) return null_id;
            if (n.getAttr(attr)) |v| {
                if (std.ascii.eqlIgnoreCase(v, "true")) return cur;
                // A decorative image may opt out of dragging itself while
                // still serving as a handle for its draggable row.
                if (n.tag != w.img and std.ascii.eqlIgnoreCase(v, "false")) return null_id;
            }
            if (n.tag == w.input or n.tag == w.textarea or n.tag == w.select or
                n.tag == w.button or n.hasAttr(w.contenteditable)) return null_id;
        }
        return null_id;
    }

    /// A retained endpoint can be detached or made inert between events.
    fn liveEndpoint(ix: *Interaction, id: NodeId) bool {
        if (!ix.modal.allows(ix.doc, id)) return false;
        const inert = ix.doc.interner.lookup("inert");
        var cur = id;
        while (ix.doc.get(cur)) |n| : (cur = n.parent) {
            if (cur == ix.doc.root) return true;
            if (inert) |attr| if (n.hasAttr(attr)) return false;
        }
        return false;
    }

    fn dragEvent(ix: *Interaction, drag: InternalDrag, kind: EventType, target: NodeId, related: NodeId, data: []const u8) bool {
        var ev = Event{
            .type = kind,
            .target = target,
            .related = related,
            .drag_source = drag.source,
            .x = ix.pointer_x,
            .y = ix.pointer_y,
            .buttons = ix.buttons,
            .mods = drag.mods,
            .data = data,
        };
        return ix.dispatch(&ev);
    }

    /// Only an explicit source may offer plain text to the system. The
    /// content stays with the host and is never stored in this attribute.
    pub fn canDragText(ix: *Interaction) bool {
        const source = ix.internal_drag.source;
        const node = ix.doc.get(source) orelse return false;
        const name = ix.doc.interner.lookup("data-drag-out") orelse return false;
        const format = node.getAttr(name) orelse return false;
        if (!std.mem.eql(u8, format, "text/plain") or layout.isPassword(ix.doc, source)) return false;
        if (ix.doc.interner.lookup("data-private")) |private| {
            var cur = source;
            while (ix.doc.get(cur)) |ancestor| : (cur = ancestor.parent) {
                if (ancestor.hasAttr(private)) return false;
            }
        }
        return ix.liveEndpoint(source) and ix.dragSource(source) == source;
    }

    /// A trusted host can supply one text value during a live drag. No
    /// clipboard or field contents are consulted to synthesize a payload.
    pub fn offerDragText(ix: *Interaction, text: []const u8, mode: []const u8) bool {
        const send = ix.host.drag_text orelse return false;
        const move = std.mem.eql(u8, mode, "copyMove");
        if (!ix.dragging() or !ix.canDragText() or (!move and !std.mem.eql(u8, mode, "copy")) or
            text.len == 0 or text.len > 65536 or std.mem.indexOfScalar(u8, text, 0) != null or
            !std.unicode.utf8ValidateSlice(text)) return false;
        send(ix.host.ctx, text, move);
        return true;
    }

    /// A platform can cross its drag threshold before the next pointermove.
    /// Start the same gesture once and wait for an actual hit before dragover.
    pub fn startTextDrag(ix: *Interaction) bool {
        return ix.canDragText() and ix.startDrag() and ix.canDragText();
    }

    fn startDrag(ix: *Interaction) bool {
        const drag = &ix.internal_drag;
        if (drag.started) return true;
        const source = drag.source;
        // A drag that returns to its origin (or is vetoed) never clicks.
        ix.down_target = null_id;
        ix.last_click_target = null_id;
        if (!ix.liveEndpoint(source) or ix.dragSource(source) != source or
            !ix.dragEvent(drag.*, .dragstart, source, null_id, ""))
        {
            if (drag.source == source) drag.* = .{};
            return false;
        }
        if (drag.source != source) return false;
        drag.started = true;
        return true;
    }

    /// The source is fixed at press time. Enter/leave and over follow the
    /// live hit beneath the captured pointer, including nested drop zones.
    /// Returns true once the gesture owns the pointer, even if start is vetoed.
    fn trackDrag(ix: *Interaction, hit: NodeId, mods: Modifiers, release_at_rest: bool) bool {
        const drag = &ix.internal_drag;
        const source = drag.source;
        if (source == null_id) return false;
        const x = ix.pointer_x;
        const y = ix.pointer_y;
        const unchanged = release_at_rest and std.meta.eql(mods, drag.mods);
        drag.mods = mods;
        if (!drag.started) {
            if (@abs(x - drag.press_x) < 4 and @abs(y - drag.press_y) < 4) return false;
            if (!ix.startDrag()) return true;
        }
        if (!ix.liveEndpoint(source) or ix.dragSource(source) != source) {
            ix.endDrag(false);
            return true;
        }
        // hitTest normally falls back to the body even outside the window.
        const target = if (x >= 0 and y >= 0 and x < ix.L.viewport_w and y < ix.L.viewport_h and ix.liveEndpoint(hit)) hit else null_id;
        const old = drag.target;
        if (target == old and unchanged) return true;
        drag.accepted = false;
        if (target != old) {
            drag.target = null_id;
            if (old != null_id) _ = ix.dragEvent(drag.*, .dragleave, old, target, "");
            if (drag.source != source or !ix.liveEndpoint(target)) return true;
            drag.target = target;
            _ = ix.dragEvent(drag.*, .dragenter, target, old, "");
        }
        if (target != null_id and drag.source == source and drag.target == target) {
            // As in the DOM, only canceling dragover opts the target into drop.
            const accepted = !ix.dragEvent(drag.*, .dragover, target, null_id, "");
            if (drag.source == source and drag.target == target) drag.accepted = accepted;
        }
        return true;
    }

    // An outside release is useful to a host moving content between its
    // own windows. It is not an OS drop or a request to export any payload.
    fn tracksExternalRelease(ix: *Interaction) bool {
        const source = ix.internal_drag.source;
        if (source == null_id or !ix.liveEndpoint(source)) return false;
        const mode = ix.doc.getAttribute(source, "data-drag-out") orelse return false;
        return std.mem.eql(u8, mode, "external") and ix.dragSource(source) == source;
    }

    fn endDrag(ix: *Interaction, release: bool) void {
        // Drop handlers may remove or reparent either endpoint.
        const drag = ix.internal_drag;
        const external = release and drag.started and drag.target == null_id and
            (ix.pointer_x < 0 or ix.pointer_y < 0 or ix.pointer_x >= ix.L.viewport_w or ix.pointer_y >= ix.L.viewport_h) and
            ix.tracksExternalRelease();
        ix.internal_drag = .{};
        if (!drag.started) return;
        if (ix.host.drag_text) |send| send(ix.host.ctx, "", false);
        var effect: []const u8 = if (external) "external" else "none";
        if (release and drag.accepted and ix.liveEndpoint(drag.source) and ix.liveEndpoint(drag.target)) {
            if (!ix.dragEvent(drag, .drop, drag.target, null_id, "")) {
                effect = if (drag.mods.alt or drag.mods.ctrl) "copy" else "move";
            }
        } else if (drag.target != null_id) {
            _ = ix.dragEvent(drag, .dragleave, drag.target, null_id, "");
        }
        _ = ix.dragEvent(drag, .dragend, drag.source, null_id, effect);
    }

    fn liveRegionAt(ix: *Interaction, x: f32, y: f32) ?*const paint.HitRegion {
        const region = ix.dl.regionAt(x, y, ix.doc) orelse return null;
        return if (ix.modal.allows(ix.doc, region.node)) region else null;
    }

    pub fn hitTest(ix: *Interaction, x: f32, y: f32) NodeId {
        const hit = ix.dl.hitTestLive(x, y, ix.doc);
        return ix.modal.scope(ix.doc, if (hit != null_id) hit else ix.bodyOrRoot());
    }

    pub fn hasScrollbarDrag(ix: *const Interaction) bool {
        return ix.bar_drag != null;
    }

    fn dragResize(ix: *Interaction) void {
        const drag = ix.resize_drag orelse return;
        const id = ix.pointer_capture;
        const box = layout.boxOfNode(ix.doc.node(id)) orelse return;
        const inputs = box.final orelse return;
        const y = drag.inv.apply(.{ .x = ix.pointer_x, .y = ix.pointer_y }).y;
        if (!std.math.isFinite(y)) return;
        const sizes = layout.Layout.resolveSizes(style_mod.of(ix.doc, id), box, inputs.cb_w, inputs.cb_h);
        // Leave a usable grip on otherwise unconstrained fields. An explicit
        // max-height may still be smaller, and min-height wins conflicts.
        const floor = @min(drag.height, box.border.vertical() + paint.textarea_grip_size);
        const h = layout.Layout.clampH(sizes, @max(floor, drag.height + (y - drag.y)));
        if (h == (box.resized_height orelse box.h)) return;
        box.resized_height = h;
        ix.doc.markLayoutDirty(id);
        ix.requestFrame();
    }

    const ScrollPoint = struct { geometry: scrollbar.Geometry, coord: f32 };

    fn barPoint(ix: *Interaction, region: *const paint.HitRegion) ?ScrollPoint {
        const n = ix.doc.get(region.node) orelse return null;
        const box = layout.boxOfNode(n) orelse return null;
        const local = region.inv.apply(.{ .x = ix.pointer_x, .y = ix.pointer_y });
        const vertical = region.bar == .vertical;
        const inset = if (!vertical and box.editor_overview) box.padding.horizontal() + box.minimap_width else 0;
        return .{
            .geometry = scrollbar.geometry(region.bar, region.rect, if (vertical) box.h - box.border.vertical() else box.w - box.border.horizontal() - inset, if (vertical) box.scroll_h else box.scroll_w - inset, if (vertical) n.scroll_y else n.scroll_x) orelse return null,
            .coord = if (vertical) local.y else local.x,
        };
    }

    fn dragBar(ix: *Interaction) void {
        const drag = ix.bar_drag orelse return;
        // Do not retain pointers into the display list. A scroll listener
        // may have recycled a virtual list or removed this viewport.
        for (ix.dl.hits.items) |*region| {
            if (region.bar != drag.axis or region.node != drag.node) continue;
            const hit = ix.barPoint(region) orelse break;
            const n = ix.doc.get(drag.node) orelse break;
            const pos = hit.geometry.scrollFor(hit.coord, drag.grab);
            _ = if (drag.axis == .vertical)
                ix.scrollTo(drag.node, n.scroll_x, pos)
            else
                ix.scrollTo(drag.node, pos, n.scroll_y);
            return;
        }
        ix.cancelPress(0);
    }

    const MinimapPoint = struct {
        map: minimap.Geometry,
        point: geom.Point,

        fn inside(self: MinimapPoint) bool {
            return self.map.track.contains(self.point);
        }
    };

    /// Use the same untransformed content rectangle as paint. The inverse
    /// transform also works during a captured drag outside the textarea.
    fn minimapPoint(ix: *Interaction, id: NodeId, x: f32, y: f32) ?MinimapPoint {
        const n = ix.doc.get(id) orelse return null;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.disabled) or ix.doc.getAttribute(id, "minimap") == null) return null;
        const box = layout.boxOfNode(n) orelse return null;
        // The textarea border box precedes same-node text fragments.
        // The latter move with the content and cannot anchor the map.
        for (ix.dl.hits.items) |hit| {
            if (hit.node != id) continue;
            const content = hit.rect.inset(box.border.add(box.padding));
            return .{ .map = minimap.geometry(ix.doc, id, .{ content.x, content.y }) orelse return null, .point = hit.inv.apply(.{ .x = x, .y = y }) };
        }
        return null;
    }

    fn gutterY(ix: *Interaction, id: NodeId, x: f32, y: f32, dragging_lines: bool) ?f32 {
        const n = ix.doc.get(id) orelse return null;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.disabled) or
            !gutter.enabled(ix.doc, id, style_mod.of(ix.doc, id))) return null;
        const box = layout.boxOfNode(n) orelse return null;
        if (box.padding.left <= 8) return null;
        // Use the control hit, not a horizontally scrolled text fragment.
        for (ix.dl.hits.items) |hit| {
            if (hit.node != id) continue;
            const frame = hit.rect.inset(box.border);
            const point = hit.inv.apply(.{ .x = x, .y = y });
            const right = frame.x + box.padding.left - gutter.gap(ix.doc, id);
            if (!dragging_lines and (!frame.contains(point) or point.x >= right)) return null;
            return point.y - frame.y - box.padding.top + n.scroll_y;
        }
        return null;
    }

    fn selectGutterLine(ix: *Interaction, id: NodeId, e: *EditState, x: f32, y: f32, extend: bool, dragging_lines: bool) bool {
        const local_y = ix.gutterY(id, x, y, dragging_lines) orelse return false;
        const box = layout.boxOfNode(ix.doc.node(id)) orelse return false;
        const il = box.inline_layout orelse return false;
        const row = gutter.lineAtY(il, local_y, @intCast(e.text.items.len)) orelse return false;
        if (!dragging_lines) {
            ix.drag_select = id;
            ix.drag_lines = if (extend) .{ .lo = e.anchor, .hi = e.anchor } else row;
            ix.down_target = null_id;
            ix.last_click_target = null_id;
            e.clearSecondary();
            e.goal_x = null;
        }
        const anchor = ix.drag_lines orelse return false;
        if (anchor.hi > e.text.items.len) return false;
        const reverse = row.lo < anchor.lo;
        const start = if (reverse) anchor.hi else anchor.lo;
        const end = if (reverse) row.lo else row.hi;
        if (!dragging_lines or e.caret != end or e.anchor != start) {
            e.anchor = start;
            e.caret = end;
            ix.touchCaret(id);
        }
        return true;
    }

    fn startMinimap(ix: *Interaction, id: NodeId, x: f32, y: f32) bool {
        const hit = ix.minimapPoint(id, x, y) orelse return false;
        if (!hit.inside()) return false;
        // Minimap gestures must not count toward the editor's double/triple
        // click, move the caret or start a text selection.
        ix.down_target = null_id;
        ix.last_click_target = null_id;
        ix.drag_select = null_id;
        if (ix.edits.get(id)) |e| e.reveal_after_layout = false;
        const thumb = hit.map.thumb;
        if (hit.map.max_scroll <= 0 or thumb.h <= 0) return true;
        const grabbed = thumb.contains(hit.point);
        ix.drag_minimap = id;
        ix.minimap_grab = if (grabbed) (hit.point.y - thumb.y) / thumb.h else 0.5;
        if (!grabbed) ix.scrollMinimap(id, hit, true);
        return true;
    }

    fn scrollMinimap(ix: *Interaction, id: NodeId, hit: MinimapPoint, center: bool) void {
        const node = ix.doc.get(id) orelse return;
        const target = if (center) hit.map.centerAt(hit.point.y) else hit.map.scrollForY(hit.point.y, ix.minimap_grab * hit.map.thumb.h);
        // Keep horizontal caret reveal (which includes a small cursor gutter)
        // untouched while moving only this viewport vertically.
        if (!std.math.isFinite(target) or @abs(target - node.scroll_y) <= 0.001) return;
        node.scroll_y = target;
        ix.doc.needs_paint = true;
        _ = ix.fire(.scroll, id);
        ix.requestFrame();
    }

    fn dragMinimap(ix: *Interaction, x: f32, y: f32) void {
        const id = ix.drag_minimap;
        const hit = ix.minimapPoint(id, x, y) orelse {
            ix.drag_minimap = null_id;
            return;
        };
        ix.scrollMinimap(id, hit, false);
    }

    fn isRange(ix: *Interaction, id: NodeId) bool {
        return range_mod.isRange(ix.doc, id);
    }

    fn rangeOf(ix: *Interaction, id: NodeId) range_mod.Range {
        return range_mod.Range.fromNode(ix.doc, id);
    }

    const RangeGeometry = struct { x: f32, start: f32, travel: f32, thumb: f32 };

    fn rangeGeometry(ix: *Interaction, id: NodeId, x: f32, y: f32) ?RangeGeometry {
        const n = ix.doc.get(id) orelse return null;
        const box = layout.boxOfNode(n) orelse return null;
        var i = ix.dl.hits.items.len;
        while (i > 0) {
            i -= 1;
            const hit = ix.dl.hits.items[i];
            if (hit.node != id) continue;
            const content = hit.rect.inset(box.border.add(box.padding));
            const thumb = @max(0, @min(16, content.h));
            if (content.w <= thumb) return null;
            return .{ .x = hit.inv.apply(.{ .x = x, .y = y }).x, .start = content.x + thumb / 2, .travel = content.w - thumb, .thumb = thumb };
        }
        return null;
    }

    fn writeRangeValue(ix: *Interaction, id: NodeId, value_in: f64) !bool {
        const changed = ix.rangeOf(id).value != value_in;
        var buf: [128]u8 = undefined;
        const value_text = std.fmt.bufPrint(&buf, "{d}", .{value_in}) catch
            try std.fmt.bufPrint(&buf, "{e}", .{value_in});
        if (std.mem.eql(u8, ix.doc.node(id).getAttr(ix.doc.atoms.value) orelse "", value_text)) return false;
        try ix.doc.setAttribute(id, "value", value_text);
        ix.requestFrame();
        return changed;
    }

    fn moveRange(ix: *Interaction, id: NodeId, x: f32, y: f32) void {
        if (!ix.isRange(id) or ix.doc.node(id).hasAttr(ix.doc.atoms.disabled)) {
            ix.drag_range = null_id;
            return;
        }
        const g = ix.rangeGeometry(id, x, y) orelse return;
        const value_in = ix.rangeOf(id).atFraction((g.x - g.start - ix.range_drag_offset) / g.travel);
        if (ix.writeRangeValue(id, value_in) catch false) _ = ix.fire(.input, id);
    }

    fn bodyOrRoot(ix: *Interaction) NodeId {
        if (ix.modal.top() != null_id and ix.doc.isAlive(ix.modal.top())) return ix.modal.top();
        const root = ix.doc.documentElement();
        if (root == null_id) return null_id;
        var c = ix.doc.node(root).first_child;
        while (c != null_id) : (c = ix.doc.node(c).next) {
            if (ix.doc.node(c).kind == .element and ix.doc.node(c).tag == ix.doc.atoms.body) return c;
        }
        return root;
    }

    fn setChainState(ix: *Interaction, from: NodeId, comptime field: []const u8, on: bool, stop_at: NodeId) void {
        var cur = from;
        while (cur != null_id and cur != stop_at) : (cur = ix.doc.node(cur).parent) {
            const n = ix.doc.get(cur) orelse return;
            if (n.kind != .element) continue;
            var s = n.state;
            if (@field(s, field) == on) continue;
            @field(s, field) = on;
            ix.doc.setState(cur, s);
        }
    }

    fn commonAncestor(ix: *Interaction, a: NodeId, b: NodeId) NodeId {
        var x = a;
        while (x != null_id) : (x = ix.doc.node(x).parent) {
            if (ix.doc.isInclusiveAncestor(x, b)) return x;
        }
        return null_id;
    }

    const TaskPress = struct {
        x: f32,
        y: f32,
        offset: u32,
        state: u8,
        fn valid(self: TaskPress, x: f32, y: f32, mods: Modifiers) bool {
            const dx = x - self.x;
            const dy = y - self.y;
            return !mods.alt and !mods.shift and !mods.meta and !mods.ctrl and dx * dx + dy * dy <= 16;
        }
    };
    pub fn pointerMove(ix: *Interaction, x: f32, y: f32, mods: Modifiers) void {
        if (ix.task_press) |press| {
            if (!press.valid(x, y, mods)) ix.task_press = null;
        }
        ix.pointer_x = x;
        ix.pointer_y = y;
        if (ix.hasScrollbarDrag()) return ix.dragBar();
        if (ix.hasPointerCapture()) {
            if (!ix.captureValid()) return ix.cancelPress(0);
            if (ix.resize_drag != null) return ix.dragResize();
            if (!ix.withinCaptureClick()) ix.capture_click = null;
            ix.capturedEvent(ix.pointer_capture, .pointermove, 0, mods);
            if (ix.hasPointerCapture()) ix.resolveCursor(ix.pointer_capture, .box);
            return;
        }
        const region = ix.liveRegionAt(x, y);
        const target = if (region) |h| h.node else ix.bodyOrRoot();
        const over = cursorHit(region);
        ix.updateHover(target);
        if (ix.buttons & 1 != 0 and ix.trackDrag(target, mods, false)) {
            ix.resolveCursor(target, over);
            return;
        }
        if (ix.popup != null_id and ix.doc.isInclusiveAncestor(ix.popup, target)) {
            if (ix.optionIndexOf(target)) |idx| ix.highlightPopup(idx);
        }
        // text selection drag
        if (ix.drag_select != null_id and ix.buttons & 1 != 0) {
            if (ix.edits.get(ix.drag_select)) |e| {
                if (ix.drag_lines != null) {
                    _ = ix.selectGutterLine(ix.drag_select, e, x, y, false, true);
                } else if (ix.offsetAtPoint(ix.drag_select, x, y)) |off| {
                    if (off != e.caret) {
                        e.caret = off;
                        ix.touchCaret(ix.drag_select);
                    }
                }
            }
        }
        var ev = Event{ .type = .pointermove, .target = target, .x = x, .y = y, .buttons = ix.buttons, .mods = mods };
        const proceed = ix.dispatch(&ev);
        if (ix.buttons & 1 != 0) ix.notifyDrag(&ev);
        if (proceed and ix.drag_range != null_id and ix.buttons & 1 != 0) {
            ix.moveRange(ix.drag_range, x, y);
        }
        if (proceed and ix.drag_minimap != null_id and ix.buttons & 1 != 0) ix.dragMinimap(x, y);
        ix.resolveCursor(target, over);
    }

    pub fn pointerLeaveWindow(ix: *Interaction) void {
        // A captured mouse drag can leave and re-enter the window. The
        // host sends cancellation separately when it loses the gesture.
        if (ix.hasPointerCapture() or ix.hasScrollbarDrag() or ix.tracksExternalRelease()) return;
        if (ix.hasInternalDrag()) ix.cancelPress(0);
        ix.task_press = null;
        ix.updateHover(null_id);
        ix.pointer_x = -1;
        ix.pointer_y = -1;
        ix.updateCursor(null_id);
    }

    fn updateHover(ix: *Interaction, target_in: NodeId) void {
        const target = if (target_in != null_id and ix.doc.get(target_in) == null) ix.bodyOrRoot() else target_in;
        const old = ix.doc.hovered;
        if (old == target) return;
        if (old != null_id and ix.doc.get(old) == null) ix.doc.hovered = null_id;
        const prev = ix.doc.hovered;
        const common = if (prev != null_id and target != null_id) ix.commonAncestor(prev, target) else null_id;
        if (prev != null_id) {
            var ev = Event{ .type = .pointerout, .target = prev, .related = target, .x = ix.pointer_x, .y = ix.pointer_y, .buttons = ix.buttons };
            _ = ix.dispatch(&ev);
            // pointerleave on each element left (deepest first)
            var cur = prev;
            while (cur != null_id and cur != common) : (cur = ix.doc.node(cur).parent) {
                var lv = Event{ .type = .pointerleave, .target = cur, .related = target, .x = ix.pointer_x, .y = ix.pointer_y, .buttons = ix.buttons };
                _ = ix.dispatch(&lv);
            }
            ix.setChainState(prev, "hover", false, common);
        }
        ix.doc.hovered = target;
        if (target != null_id) {
            ix.setChainState(target, "hover", true, null_id);
            var ev = Event{ .type = .pointerover, .target = target, .related = prev, .x = ix.pointer_x, .y = ix.pointer_y, .buttons = ix.buttons };
            _ = ix.dispatch(&ev);
            // pointerenter from the outermost entered element inward
            var chain: [128]NodeId = undefined;
            var n: usize = 0;
            var cur = target;
            while (cur != null_id and cur != common and n < chain.len) : (cur = ix.doc.node(cur).parent) {
                chain[n] = cur;
                n += 1;
            }
            while (n > 0) {
                n -= 1;
                var en = Event{ .type = .pointerenter, .target = chain[n], .related = prev, .x = ix.pointer_x, .y = ix.pointer_y, .buttons = ix.buttons };
                _ = ix.dispatch(&en);
            }
        }
    }

    const CursorHit = enum { box, text, resize };

    // Retain just the hit kind across user callbacks, which can repaint.
    fn cursorHit(hit: ?*const paint.HitRegion) CursorHit {
        const h = hit orelse return .box;
        return if (h.resize) .resize else if (h.text) .text else .box;
    }

    /// Re-evaluate CSS after hover styles, scrolling or a changed layout. Do
    /// not synthesize a pointer move (it would re-enter application handlers).
    pub fn refreshCursor(ix: *Interaction) void {
        if (ix.hasPointerCapture()) return ix.resolveCursor(ix.pointer_capture, .box);
        if (ix.pointer_x < 0 or ix.pointer_y < 0) return;
        const hit = ix.liveRegionAt(ix.pointer_x, ix.pointer_y);
        ix.resolveCursor(if (hit) |h| h.node else ix.bodyOrRoot(), cursorHit(hit));
    }

    fn updateCursor(ix: *Interaction, target: NodeId) void {
        if (target == null_id) return ix.resolveCursor(null_id, .box);
        ix.refreshCursor();
    }

    fn resolveCursor(ix: *Interaction, target: NodeId, over: CursorHit) void {
        var c: Cursor = .default;
        var hover_map = ix.drag_minimap;
        var resizing = ix.resize_drag != null;
        if (target != null_id and ix.doc.get(target) != null) {
            const st = style_mod.of(ix.doc, target);
            if (over == .resize and ix.buttons == 0 and st.resize == .vertical) resizing = true;
            c = st.cursor;
            if (c == .auto) {
                const selectable = over == .text and st.user_select != .none;
                c = if (selectable or layout.isTextInput(ix.doc, target)) .text else .default;
            }
            if (c == .text and ix.doc.node(target).tag == ix.doc.atoms.textarea) {
                // A read-only documentation view may open links but cannot
                // toggle task boxes. Use the same glyph hit as activation.
                const links = ix.doc.getAttribute(target, "data-markdown-links") != null;
                if ((links or ix.visualMarkdown(target)) and
                    !std.ascii.eqlIgnoreCase(ix.doc.getAttribute(target, "aria-disabled") orelse "", "true"))
                {
                    if (ix.markdownImageAt(target, ix.pointer_x, ix.pointer_y) != null) {
                        c = .pointer;
                    } else if (ix.markdownSpanAt(target, ix.pointer_x, ix.pointer_y)) |span| {
                        if (span.action == .url or !ix.editBlocked(target)) c = .pointer;
                    }
                }
            }
        }
        if (resizing) {
            c = .ns_resize;
        } else if (ix.hasScrollbarDrag()) {
            c = .default;
        } else if (target != null_id and (ix.drag_minimap != null_id or ix.dragging())) {
            c = .grabbing;
        } else if (ix.gutterY(target, ix.pointer_x, ix.pointer_y, false) != null) {
            c = .default;
        } else if (ix.minimapPoint(target, ix.pointer_x, ix.pointer_y)) |hit| {
            if (hit.inside()) {
                if (hit.map.line_h > 0) hover_map = target;
                c = if (hit.map.max_scroll <= 0) .default else if (hit.map.thumb.contains(hit.point)) .grab else .pointer;
            }
        }
        if (ix.hover_minimap != hover_map) {
            ix.hover_minimap = hover_map;
            ix.doc.needs_paint = true;
        }
        if (c != ix.cursor) {
            ix.cursor = c;
            if (ix.host.set_cursor) |f| f(ix.host.ctx, c);
        }
    }

    pub fn pointerDown(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers) void {
        _ = ix.pointerDownHandled(x, y, button, mods);
    }

    /// The web adapter leaves unconsumed middle-button defaults (e.g.
    /// autoscroll) to the browser. Native hosts use the ordinary void entry.
    pub fn pointerDownHandled(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers) bool {
        var prevented = false;
        ix.beginPress(x, y, button, mods, &prevented);
        return prevented;
    }

    fn beginPress(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers, prevented: *bool) void {
        const mask = buttonMask(button);
        if (mask == 0) return;
        if (button == 0) ix.hold = .{} else ix.hold.cancel(ix);
        ix.cancelComposition();
        if (ix.capture_buttons) {
            ix.pointer_x = x;
            ix.pointer_y = y;
            if (!ix.captureValid()) {
                ix.ignored_ups |= mask;
                return ix.cancelPress(0);
            }
            if (ix.buttons & mask != 0) return;
            ix.ignored_ups &= ~mask;
            ix.buttons |= mask;
            return ix.capturedEvent(ix.pointer_capture, .pointerdown, button, mods);
        }
        if (ix.hasPointerCapture() or ix.hasScrollbarDrag()) {
            if (button != 0) return;
            ix.cancelPress(0);
        }
        ix.ignored_ups &= ~mask;
        if (ix.hasInternalDrag()) ix.cancelPress(0);
        ix.pointer_x = x;
        ix.pointer_y = y;
        ix.notifyDrag(null);
        ix.buttons |= mask;
        const target = ix.hitTest(x, y);
        if (ix.popup != null_id) {
            if (ix.doc.isInclusiveAncestor(ix.popup, target)) {
                if (ix.optionIndexOf(target)) |idx| ix.choosePopup(idx);
                ix.buttons = 0;
                return;
            }
            // outside click dismisses (and is consumed when on the select)
            const on_select = ix.doc.isInclusiveAncestor(ix.popup_select, target);
            ix.closePopup();
            if (on_select) {
                ix.buttons = 0;
                return;
            }
        }
        if (button == 0) {
            if (ix.liveRegionAt(x, y)) |region| {
                if (region.resize) {
                    const box = layout.boxOfNode(ix.doc.node(target)) orelse return ix.cancelPress(0);
                    const local = region.inv.apply(.{ .x = x, .y = y });
                    ix.pointer_capture = target;
                    ix.resize_drag = .{ .inv = region.inv, .y = local.y, .height = box.h };
                    ix.down_target = null_id;
                    prevented.* = true;
                    ix.updateHover(target);
                    if (!ix.hasPointerCapture()) return;
                    if (!ix.captureValid()) return ix.cancelPress(0);
                    ix.resolveCursor(target, .resize);
                    return;
                }
                if (region.bar != .none) {
                    const hit = ix.barPoint(region) orelse return ix.cancelPress(0);
                    const grab = hit.geometry.grab(hit.coord);
                    ix.bar_drag = .{ .node = target, .axis = region.bar, .grab = grab orelse 0.5 };
                    ix.updateHover(target);
                    ix.resolveCursor(target, .box);
                    if (grab == null) ix.dragBar();
                    return;
                }
            }
        }
        // Preserve raw pointer events and hover. A press that starts on a
        // disabled button (including its icon or text) must not become a
        // click if the button is enabled before release.
        const passive = button == 0 and (ix.inDisabledButton(target) or
            (target != null_id and ix.doc.node(target).tag == ix.doc.atoms.textarea and ix.imageHit(target, x, y, .button) != null));
        ix.updateHover(target);
        ix.down_target = if (button == 0 and !passive) target else null_id;
        ix.task_press = null;
        var ev = Event{ .type = .pointerdown, .target = target, .x = x, .y = y, .button = button, .buttons = ix.buttons, .mods = mods };
        const proceed = ix.dispatch(&ev);
        prevented.* = !proceed;
        if (!proceed or passive) ix.notifyDrag(null);
        if (passive) {
            ix.last_click_target = null_id;
            ix.drag_select = null_id;
            return;
        }
        if (!ix.doc.isAlive(target) or ix.buttons & mask == 0) return;
        ix.setChainState(target, "active", true, null_id);
        ix.doc.active = target;
        if (ix.captureHandle(target)) |capture| {
            // Do not adopt a gesture whose first down belonged to another control.
            const start = if (capture.buttons) ix.buttons == mask else button == 0;
            if (start) {
                ix.pointer_capture = capture.handle;
                ix.capture_buttons = capture.buttons;
                ix.capture_click = if (!capture.buttons and ix.doc.getAttribute(capture.handle, "data-capture-dblclick") != null) .{ x, y } else null;
                ix.notifyDrag(null);
                ix.down_target = null_id;
                if (!ix.captureValid()) return ix.cancelPress(0);
                ix.resolveCursor(ix.pointer_capture, .box);
                return;
            }
        }
        if (!proceed or (target != null_id and target == ix.modal.top())) return;
        if (button == 0) {
            const source = ix.dragSource(target);
            // A draggable element in a title bar owns its primary press.
            if (source == null_id and ix.inDragRegion(x, y)) {
                if (ix.host.begin_window_drag) |f| {
                    // the drag consumed the release: finish the gesture
                    if (f(ix.host.ctx)) ix.cancelPress(button) else ix.pointerUp(x, y, button, mods);
                }
                return;
            }
            const focus_target = ix.focusableAncestor(target);
            ix.keyboard_focus = false;
            if (focus_target != null_id) ix.focus(focus_target, false) else ix.blur();
            if (ix.isRange(focus_target) and !ix.doc.node(focus_target).hasAttr(ix.doc.atoms.disabled)) {
                const range = ix.rangeOf(focus_target);
                if (ix.rangeGeometry(focus_target, x, y)) |g| {
                    ix.drag_range = focus_target;
                    ix.range_start_value = range.value;
                    const center = g.start + g.travel * range.fraction();
                    ix.range_drag_offset = if (@abs(g.x - center) <= g.thumb / 2) g.x - center else 0;
                    ix.moveRange(focus_target, x, y);
                }
            }
            if (ix.startMinimap(focus_target, x, y)) {
                ix.updateCursor(target);
                return;
            }
            // caret placement / selection start in text controls
            if (focus_target != null_id and ix.doc.get(focus_target) != null and layout.isTextInput(ix.doc, focus_target)) {
                if (ix.editState(focus_target)) |e| {
                    ix.drag_lines = null;
                    if (ix.selectGutterLine(focus_target, e, x, y, mods.shift, false)) return;
                    if (ix.offsetAtPoint(focus_target, x, y)) |off| {
                        if (mods.alt and !mods.ctrl and !mods.meta and !mods.shift and ix.multiCursor(focus_target)) {
                            if (ix.doc.getAttribute(focus_target, "data-markdown-autolink") != null and ix.markdownLinkAt(focus_target, x, y) != null) return;
                            ix.toggleCaret(focus_target, e, off);
                            ix.drag_select = null_id;
                            return;
                        }
                        e.caret = off;
                        e.clearSecondary();
                        if (!mods.shift) e.anchor = off;
                        e.goal_x = null;
                        ix.touchCaret(focus_target);
                    }
                    ix.drag_select = focus_target;
                    if (!mods.ctrl and !mods.meta and !mods.shift and !mods.alt and ix.markdownEnabled(focus_target)) {
                        if (ix.markdownSpanAt(focus_target, x, y)) |span| {
                            if (span.action == .task) ix.task_press = .{ .x = x, .y = y, .offset = span.start + 1, .state = span.action.task };
                        }
                    }
                } else |_| {}
            } else if (source != null_id and ix.drag_observer == null and ix.drag_range == null_id and
                ix.buttons & 1 != 0 and ix.liveEndpoint(source))
            {
                ix.internal_drag = .{ .source = source, .press_x = x, .press_y = y, .mods = mods };
            }
        }
        if (button == 2) {
            var cm = Event{ .type = .contextmenu, .target = target, .x = x, .y = y, .button = button, .buttons = ix.buttons, .mods = mods };
            _ = ix.dispatch(&cm);
        }
    }

    /// End a press without a release event or click (the gesture was taken
    /// over, e.g. by a window drag).
    pub fn cancelPress(ix: *Interaction, button: u8) void {
        if (button == 0 and ix.hold.target != 0) ix.hold = .{};
        if (button == 0 and ix.hasScrollbarDrag()) {
            ix.bar_drag = null;
            ix.ignored_ups |= 1;
        }
        if (ix.hasPointerCapture() and (ix.capture_buttons or button == 0)) return ix.finishCapture(button, false, .{});
        ix.finishPress(button, false);
    }

    fn finishPress(ix: *Interaction, button: u8, drop: bool) void {
        ix.notifyDrag(null);
        ix.task_press = null;
        ix.buttons &= ~buttonMask(button);
        if (ix.doc.active != null_id and ix.doc.get(ix.doc.active) != null) ix.setChainState(ix.doc.active, "active", false, null_id);
        ix.doc.active = null_id;
        ix.down_target = null_id;
        ix.drag_select = null_id;
        ix.drag_range = null_id;
        if (ix.hasInternalDrag()) {
            ix.endDrag(drop);
            ix.refreshCursor();
        }
        if (ix.drag_minimap != null_id) {
            ix.drag_minimap = null_id;
            ix.updateCursor(ix.hitTest(ix.pointer_x, ix.pointer_y));
        }
    }

    pub fn pointerUp(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers) void {
        if (button == 0) ix.hold = .{};
        const mask = buttonMask(button);
        if (mask == 0) return;
        if (ix.ignored_ups & mask != 0) {
            ix.ignored_ups &= ~mask;
            return;
        }
        const moved = ix.pointer_x != x or ix.pointer_y != y;
        ix.pointer_x = x;
        ix.pointer_y = y;
        if (ix.hasScrollbarDrag()) {
            if (button == 0) {
                if (moved) ix.dragBar();
                ix.bar_drag = null;
                ix.buttons &= ~@as(u8, 1);
                ix.updateHover(ix.hitTest(x, y));
                ix.refreshCursor();
            }
            return;
        }
        if (ix.hasPointerCapture()) {
            if ((ix.capture_buttons or button == 0) and ix.buttons & mask != 0) {
                const valid = ix.captureValid();
                if (valid and moved and ix.resize_drag != null) ix.dragResize();
                ix.finishCapture(button, valid, mods);
            }
            return;
        }
        if (button == 0 and ix.drag_select != null_id and ix.drag_lines != null and moved) {
            if (ix.edits.get(ix.drag_select)) |e| _ = ix.selectGutterLine(ix.drag_select, e, x, y, false, true);
        }
        if (button == 0 and ix.drag_minimap != null_id) {
            if (moved) ix.dragMinimap(x, y);
            ix.drag_minimap = null_id;
            ix.updateCursor(ix.hitTest(x, y));
        }
        if (button == 0 and ix.drag_range != null_id) {
            const range = ix.drag_range;
            ix.moveRange(range, x, y);
            ix.drag_range = null_id;
            if (ix.isRange(range) and !ix.doc.node(range).hasAttr(ix.doc.atoms.disabled) and
                ix.rangeOf(range).value != ix.range_start_value) _ = ix.fire(.change, range);
        }
        const target = ix.hitTest(x, y);
        if (button == 0 and ix.hasInternalDrag()) {
            // The host can coalesce the last move into the release.
            if (ix.trackDrag(target, mods, !moved)) return ix.finishPress(button, true);
            ix.internal_drag = .{};
        }
        ix.buttons &= ~mask;
        var ev = Event{ .type = .pointerup, .target = target, .x = x, .y = y, .button = button, .buttons = ix.buttons, .mods = mods };
        _ = ix.dispatch(&ev);
        if (button == 0) ix.notifyDrag(&ev);
        if (ix.doc.active != null_id and ix.doc.get(ix.doc.active) != null) ix.setChainState(ix.doc.active, "active", false, null_id);
        ix.doc.active = null_id;
        ix.drag_select = null_id;
        if (button != 0) return;
        const press = ix.task_press;
        ix.task_press = null;
        const down = ix.down_target;
        ix.down_target = null_id;
        if (down == null_id or ix.doc.get(down) == null) return;
        // click goes to the nearest common ancestor of down and up targets
        const click_target = if (down == target) target else ix.commonAncestor(down, target);
        if (click_target == null_id) return;
        // A drag out of the card or a release after touch cancellation is
        // never a backdrop tap. A dismissed overlay consumes the whole tap.
        if (click_target == ix.modal.top()) {
            if (down == target and !std.mem.eql(u8, ix.doc.getAttribute(target, "data-eb-modal") orelse "", "manual"))
                _ = ix.fire(.cancel, target);
            return;
        }
        if (press) |p| {
            if (target == down and p.valid(x, y, mods) and ix.markdownEnabled(target)) {
                if (ix.markdownSpanAt(target, x, y)) |span| {
                    if (span.action == .task and span.start + 1 == p.offset and span.action.task == p.state) {
                        ix.last_click_target = null_id;
                        ix.dispatchClick(target, x, y, mods, 1, p);
                        return;
                    }
                }
            }
        }
        // multi-click detection
        if (mods.alt and ix.doc.get(click_target) != null and ix.multiCursor(click_target)) {
            ix.last_click_target = null_id;
            ix.click(click_target, x, y, mods, 1);
            return;
        }
        if (click_target == ix.last_click_target and ix.now - ix.last_click_time < 0.5 and
            @abs(x - ix.last_click_x) <= 4 and @abs(y - ix.last_click_y) <= 4)
        {
            ix.click_count += 1;
        } else ix.click_count = 1;
        ix.last_click_time = ix.now;
        ix.last_click_x = x;
        ix.last_click_y = y;
        ix.last_click_target = click_target;
        if (ix.click_count >= 2) {
            if (ix.edits.get(click_target)) |e| {
                if (ix.click_count == 2) {
                    if (ix.imageHit(click_target, x, y, .atom)) |index| {
                        const image = e.images.?.entries[index].source;
                        e.anchor = image.start;
                        e.caret = image.end;
                    } else selectWord(e);
                } else {
                    e.anchor = 0;
                    e.caret = @intCast(e.text.items.len);
                }
                ix.touchCaret(click_target);
            }
        }
        ix.click(click_target, x, y, mods, ix.click_count);
    }

    fn inDisabledButton(ix: *const Interaction, target: NodeId) bool {
        const w = &ix.doc.atoms;
        var id = target;
        while (ix.doc.get(id)) |n| : (id = n.parent) {
            if (n.tag == w.button and n.hasAttr(w.disabled)) return true;
        }
        return false;
    }

    /// Synthesize a click (also used for keyboard activation).
    pub fn click(ix: *Interaction, target: NodeId, x: f32, y: f32, mods: Modifiers, count: u32) void {
        ix.dispatchClick(target, x, y, mods, count, null);
    }

    fn dispatchClick(ix: *Interaction, target: NodeId, x: f32, y: f32, mods: Modifiers, count: u32, task: ?TaskPress) void {
        if (!ix.modal.allows(ix.doc, target)) return;
        // Also covers keyboard, label and accessibility activation and
        // controls disabled during a press. Leave explicit dispatch alone.
        if (ix.inDisabledButton(target)) {
            ix.last_click_target = null_id;
            return;
        }
        var ev = Event{ .type = .click, .target = target, .x = x, .y = y, .mods = mods, .detail = count };
        if (count == 2) {
            var dbl = Event{ .type = .dblclick, .target = target, .x = x, .y = y, .mods = mods, .detail = 2 };
            _ = ix.dispatch(&dbl);
        }
        if (!ix.dispatch(&ev)) return;
        // the click handler may have removed the target
        if (ix.doc.get(target) == null) return;
        if (task) |p| {
            if (ix.doc.focused != target or !ix.markdownEnabled(target)) return;
            const e = ix.edits.get(target) orelse return;
            if (e.composing != null or e.text.items.len > history_limit or p.offset >= e.text.items.len or e.text.items[p.offset] != p.state) return;
            ix.pushUndo(e);
            e.text.items[p.offset] = if (p.state == ' ') 'x' else ' ';
            ix.textChangedAfter(target, .{ p.offset, p.offset + 1 });
            _ = ix.fire(.input, target);
            return;
        }
        ix.activationBehavior(target);
    }

    fn activationBehavior(ix: *Interaction, target: NodeId) void {
        const doc = ix.doc;
        const w = &doc.atoms;
        var cur = target;
        while (cur != null_id) : (cur = doc.node(cur).parent) {
            const n = doc.get(cur) orelse return;
            if (n.kind != .element) continue;
            if (n.tag == w.input) {
                if (n.hasAttr(w.disabled)) return;
                const t = n.getAttr(w.type) orelse "";
                if (std.ascii.eqlIgnoreCase(t, "checkbox")) {
                    var s = n.state;
                    s.checked = !s.checked;
                    s.indeterminate = false;
                    doc.setState(cur, s);
                    _ = ix.fire(.input, cur);
                    _ = ix.fire(.change, cur);
                } else if (std.ascii.eqlIgnoreCase(t, "radio")) {
                    if (!n.state.checked) {
                        ix.uncheckRadioGroup(cur);
                        var s = n.state;
                        s.checked = true;
                        doc.setState(cur, s);
                        _ = ix.fire(.input, cur);
                        _ = ix.fire(.change, cur);
                    }
                } else if (std.ascii.eqlIgnoreCase(t, "submit")) {
                    ix.submitForm(cur);
                }
                return;
            }
            if (n.tag == w.button) {
                if (n.hasAttr(w.disabled)) return;
                const t = n.getAttr(w.type) orelse "submit";
                if (std.ascii.eqlIgnoreCase(t, "submit")) ix.submitForm(cur);
                return;
            }
            if (n.tag == w.select) {
                if (n.hasAttr(w.disabled)) return;
                ix.openPopup(cur);
                return;
            }
            if (doc.isDisclosureSummary(n)) {
                const p = n.parent;
                if (doc.node(p).hasAttr(w.open)) {
                    doc.removeAttribute(p, "open") catch {};
                } else doc.setAttribute(p, "open", "") catch {};
                _ = ix.fire(.toggle, p);
                return;
            }
            if (n.tag == w.label) {
                const ctl = ix.labelControl(cur);
                if (ctl != null_id and ctl != target and !doc.isInclusiveAncestor(ctl, target)) {
                    if (layout.isTextInput(doc, ctl)) ix.focus(ctl, false) else ix.click(ctl, ix.pointer_x, ix.pointer_y, .{}, 1);
                }
                return;
            }
            if (n.tag == w.a) return;
        }
    }

    fn labelControl(ix: *Interaction, label: NodeId) NodeId {
        const doc = ix.doc;
        if (doc.node(label).getAttr(doc.atoms.for_)) |id| return doc.elementById(id);
        var cur = doc.nextInTree(label, label);
        while (cur != null_id) : (cur = doc.nextInTree(cur, label)) {
            const n = doc.node(cur);
            if (n.kind == .element and (n.tag == doc.atoms.input or n.tag == doc.atoms.textarea or n.tag == doc.atoms.select or n.tag == doc.atoms.button)) return cur;
        }
        return null_id;
    }

    const RadioGroup = struct { form: NodeId, name: dom.Atom };

    fn radioGroup(ix: *Interaction, id: NodeId) ?RadioGroup {
        const doc = ix.doc;
        const n = doc.node(id);
        if (n.kind != .element or n.tag != doc.atoms.input or
            !std.ascii.eqlIgnoreCase(n.getAttr(doc.atoms.type) orelse "", "radio")) return null;
        const name = n.getAttr(doc.atoms.name) orelse return null;
        if (name.len == 0) return null;
        const atom = doc.interner.intern(name) catch return null;
        const form = doc.interner.lookup("form");
        if (doc.getAttribute(id, "form")) |owner| {
            const target = doc.elementById(owner);
            return .{ .form = if (target != null_id and doc.node(target).tag == form) target else null_id, .name = atom };
        }
        var p = n.parent;
        while (p != null_id) : (p = doc.node(p).parent) {
            if (doc.node(p).tag == form) return .{ .form = p, .name = atom };
        }
        return .{ .form = null_id, .name = atom };
    }

    fn uncheckRadioGroup(ix: *Interaction, radio: NodeId) void {
        const doc = ix.doc;
        const group = ix.radioGroup(radio) orelse return;
        var cur = doc.root;
        while (cur != null_id) : (cur = doc.nextInTree(cur, doc.root)) {
            const n = doc.node(cur);
            if (cur == radio or !n.state.checked) continue;
            if (!std.meta.eql(ix.radioGroup(cur) orelse continue, group)) continue;
            var s = n.state;
            s.checked = false;
            doc.setState(cur, s);
        }
    }

    fn moveRadio(ix: *Interaction, id: NodeId, group: RadioGroup, backwards: bool, mods: Modifiers) void {
        const doc = ix.doc;
        var before: NodeId = null_id;
        var after: NodeId = null_id;
        var passed = false;
        var cur = doc.root;
        while (cur != null_id) : (cur = doc.nextInTree(cur, doc.root)) {
            if (cur == id) {
                passed = true;
                continue;
            }
            if (!std.meta.eql(ix.radioGroup(cur) orelse continue, group)) continue;
            if (!ix.isFocusable(cur) or !ix.isRendered(cur) or ix.tabIndex(cur) < 0) continue;
            const candidate = if (passed) &after else &before;
            if (backwards or candidate.* == null_id) candidate.* = cur;
        }
        const next = if (after == null_id or (backwards and before != null_id)) before else after;
        if (next == null_id) return;
        ix.keyboard_focus = true;
        ix.focus(next, true);
        if (doc.focused != next or doc.get(next) == null) return;
        ix.scrollIntoView(next);
        ix.click(next, 0, 0, mods, 1);
    }

    /// Shared by keyboard and assistive technology. Returns whether the key
    /// was handled, including a step against an endpoint with no value change.
    pub fn rangeKey(ix: *Interaction, id: NodeId, key: []const u8) bool {
        if (!ix.isRange(id) or ix.doc.node(id).hasAttr(ix.doc.atoms.disabled) or
            std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "aria-disabled") orelse "", "true")) return false;
        const r = ix.rangeOf(id);
        const span = r.max / 2 - r.min / 2;
        const step = r.step orelse span / 50;
        const page = @max(step, span / 5);
        const eq = std.mem.eql;
        const value_in = if (eq(u8, key, "ArrowUp") or eq(u8, key, "ArrowRight"))
            r.value + step
        else if (eq(u8, key, "ArrowDown") or eq(u8, key, "ArrowLeft"))
            r.value - step
        else if (eq(u8, key, "PageUp"))
            r.value + page
        else if (eq(u8, key, "PageDown"))
            r.value - page
        else if (eq(u8, key, "Home"))
            r.min
        else if (eq(u8, key, "End"))
            r.max
        else
            return false;
        const next = r.sanitize(value_in);
        if (next != r.value and (ix.writeRangeValue(id, next) catch false)) {
            _ = ix.fire(.input, id);
            _ = ix.fire(.change, id);
        }
        return true;
    }

    fn submitForm(ix: *Interaction, from: NodeId) void {
        const doc = ix.doc;
        const form = doc.interner.lookup("form") orelse return;
        var cur = from;
        while (cur != null_id) : (cur = doc.node(cur).parent) {
            if (doc.node(cur).kind == .element and doc.node(cur).tag == form) {
                _ = ix.fire(.submit, cur);
                return;
            }
        }
    }

    fn inDragRegion(ix: *Interaction, x: f32, y: f32) bool {
        const p = geom.Point{ .x = x, .y = y };
        for (ix.dl.no_drag_regions.items) |r| if (r.contains(p)) return false;
        for (ix.dl.drag_regions.items) |r| if (r.contains(p)) {
            // interactive descendants are excluded
            const t = ix.dl.hitTest(x, y);
            if (t != null_id and ix.focusableAncestor(t) != null_id) return false;
            return true;
        };
        return false;
    }

    pub fn wheel(ix: *Interaction, x: f32, y: f32, dx: f32, dy: f32, mods: Modifiers) void {
        _ = ix.wheelMoved(x, y, dx, dy, mods);
    }

    /// Dispatch one wheel event. Momentum should only start or continue
    /// when the default scroller moved. A custom wheel listener owns its
    /// gesture and can cancel the default scroll with preventDefault.
    pub fn wheelMoved(ix: *Interaction, x: f32, y: f32, dx: f32, dy: f32, mods: Modifiers) bool {
        return ix.wheelTarget(x, y, dx, dy, mods) != null_id;
    }

    pub fn wheelTarget(ix: *Interaction, x: f32, y: f32, dx: f32, dy: f32, mods: Modifiers) NodeId {
        ix.hold.cancel(ix);
        const target = ix.hitTest(x, y);
        var ev = Event{ .type = .wheel, .target = target, .x = x, .y = y, .delta_x = dx, .delta_y = dy, .mods = mods };
        if (!ix.dispatch(&ev)) return null_id;
        // shift+wheel scrolls horizontally
        var sx = dx;
        var sy = dy;
        if (mods.shift and sx == 0) {
            sx = sy;
            sy = 0;
        }
        return ix.scrollByTarget(target, sx, sy);
    }

    /// Continue a native fling on the original scroller only. Never send
    /// synthetic wheel events to a view that moved under the user's finger.
    pub fn continueScroll(ix: *Interaction, id: NodeId, x: f32, y: f32, dx: f32, dy: f32) bool {
        const n = ix.doc.get(id) orelse return false;
        if (!ix.modal.allows(ix.doc, id) or !ix.doc.isInclusiveAncestor(id, ix.hitTest(x, y))) return false;
        const st = style_mod.of(ix.doc, id);
        const root = id == ix.doc.documentElement();
        const sx = st.overflow_x == .scroll or st.overflow_x == .auto or (root and st.overflow_x == .visible);
        const sy = st.overflow_y == .scroll or st.overflow_y == .auto or (root and st.overflow_y == .visible);
        return ix.scrollTo(id, n.scroll_x + if (sx) dx else 0, n.scroll_y + if (sy) dy else 0);
    }

    /// Scroll only this container. Also clears offsets left behind when
    /// resized content no longer overflows the viewport.
    pub fn scrollTo(ix: *Interaction, id: NodeId, x: f32, y: f32) bool {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
        const n = ix.doc.get(id) orelse return false;
        if (n.kind != .element) return false;
        const box = layout.boxOfNode(n) orelse return false;
        const root = id == ix.doc.documentElement();
        const vw = if (root) ix.L.viewport_w else box.w - box.border.horizontal();
        const vh = if (root) ix.L.viewport_h else box.h - box.border.vertical();
        const cw = if (root) @max(box.w + box.margin.horizontal(), box.scroll_w) else box.scroll_w;
        const ch = if (root) @max(box.h + box.margin.vertical(), box.scroll_h) else box.scroll_h;
        const nx = std.math.clamp(x, 0, @max(0, cw - vw));
        const ny = std.math.clamp(y, 0, @max(0, ch - vh));
        if (nx == n.scroll_x and ny == n.scroll_y) return false;
        if (ix.hold.target != 0 and ix.doc.isInclusiveAncestor(id, ix.hold.down)) ix.hold.cancel(ix);
        n.scroll_x = nx;
        n.scroll_y = ny;
        ix.doc.needs_paint = true;
        _ = ix.fire(.scroll, id);
        ix.requestFrame();
        return true;
    }

    /// Scroll the nearest scrollable ancestor(s) of `from`. Returns true if anything moved.
    pub fn scrollBy(ix: *Interaction, from: NodeId, dx0: f32, dy0: f32) bool {
        return ix.scrollByTarget(from, dx0, dy0) != null_id;
    }

    fn scrollByTarget(ix: *Interaction, from: NodeId, dx0: f32, dy0: f32) NodeId {
        if (!ix.modal.allows(ix.doc, from)) return null_id;
        var dx = dx0;
        var dy = dy0;
        var cur = from;
        var moved: NodeId = null_id;
        const boundary = if (ix.doc.get(ix.modal.top())) |n| n.parent else null_id;
        while (cur != null_id and cur != boundary and (dx != 0 or dy != 0)) : (cur = ix.doc.node(cur).parent) {
            const n = ix.doc.node(cur);
            if (n.kind != .element) continue;
            const st = style_mod.of(ix.doc, cur);
            const box = layout.boxOfNode(n) orelse continue;
            const is_root = cur == ix.doc.documentElement();
            const scroll_x = st.overflow_x == .scroll or st.overflow_x == .auto or (is_root and st.overflow_x == .visible);
            const scroll_y = st.overflow_y == .scroll or st.overflow_y == .auto or (is_root and st.overflow_y == .visible);
            const vw = if (is_root) ix.L.viewport_w else box.w - box.border.horizontal();
            const vh = if (is_root) ix.L.viewport_h else box.h - box.border.vertical();
            const cw = if (is_root) @max(box.w + box.margin.left + box.margin.right, box.scroll_w) else box.scroll_w;
            const ch = if (is_root) @max(box.h + box.margin.top + box.margin.bottom, box.scroll_h) else box.scroll_h;
            const max_x = @max(0, cw - vw);
            const max_y = @max(0, ch - vh);
            var did = false;
            if (scroll_x and dx != 0 and max_x > 0) {
                const nx = std.math.clamp(n.scroll_x + dx, 0, max_x);
                if (nx != n.scroll_x) {
                    dx -= nx - n.scroll_x;
                    n.scroll_x = nx;
                    did = true;
                }
            }
            if (scroll_y and dy != 0 and max_y > 0) {
                const ny = std.math.clamp(n.scroll_y + dy, 0, max_y);
                if (ny != n.scroll_y) {
                    dy -= ny - n.scroll_y;
                    n.scroll_y = ny;
                    did = true;
                }
            }
            if (did) {
                if (ix.hold.target != 0 and ix.doc.isInclusiveAncestor(cur, ix.hold.down)) ix.hold.cancel(ix);
                moved = cur;
                ix.doc.needs_paint = true;
                _ = ix.fire(.scroll, cur);
                // scroll chaining stops at the first container that consumed it
                break;
            }
        }
        if (moved != null_id) ix.requestFrame();
        return moved;
    }

    // -----------------------------------------------------------------------
    // Focus
    // -----------------------------------------------------------------------

    pub fn isFocusable(ix: *Interaction, id: NodeId) bool {
        const doc = ix.doc;
        if (!ix.modal.allows(doc, id)) return false;
        const n = doc.node(id);
        if (n.kind != .element) return false;
        const w = &doc.atoms;
        if (n.hasAttr(w.disabled)) return false;
        const st = style_mod.of(doc, id);
        if (st.display == .none or st.visibility != .visible) return false;
        if (n.getAttr(w.tabindex)) |ti| {
            const v = std.fmt.parseInt(i32, std.mem.trim(u8, ti, " "), 10) catch 0;
            return v >= -1;
        }
        if (n.tag == w.input) {
            const t = n.getAttr(w.type) orelse "";
            return !std.ascii.eqlIgnoreCase(t, "hidden");
        }
        if (n.tag == w.button or n.tag == w.select or n.tag == w.textarea or doc.isDisclosureSummary(n)) return true;
        if (n.tag == w.a and n.hasAttr(w.href)) return true;
        if (n.hasAttr(w.contenteditable)) return true;
        return false;
    }

    fn tabIndex(ix: *Interaction, id: NodeId) i32 {
        const n = ix.doc.node(id);
        if (n.getAttr(ix.doc.atoms.tabindex)) |ti| return std.fmt.parseInt(i32, std.mem.trim(u8, ti, " "), 10) catch 0;
        return 0;
    }

    fn focusableAncestor(ix: *Interaction, from: NodeId) NodeId {
        var cur = from;
        while (cur != null_id) : (cur = ix.doc.node(cur).parent) {
            if (ix.doc.node(cur).kind == .document) break;
            if (ix.isFocusable(cur)) return cur;
        }
        return null_id;
    }

    pub fn focus(ix: *Interaction, id: NodeId, keyboard: bool) void {
        const doc = ix.doc;
        if (id != null_id and !ix.modal.allows(doc, id)) return;
        if (doc.focused == id) {
            if (keyboard and id != null_id and !doc.node(id).state.focus_visible) {
                var state = doc.node(id).state;
                state.focus_visible = true;
                doc.setState(id, state);
            }
            return;
        }
        ix.blur();
        // A blur listener may redirect focus or remove the destination.
        if (doc.focused != null_id or doc.get(id) == null) return;
        doc.focused = id;
        ix.focus_serial +%= 1;
        var s = doc.node(id).state;
        s.focus = true;
        // focus rings: keyboard focus, and always for text entry (like browsers)
        s.focus_visible = keyboard or layout.isTextInput(doc, id);
        doc.setState(id, s);
        // focus-within on ancestors
        var p = doc.node(id).parent;
        while (p != null_id and doc.node(p).kind == .element) : (p = doc.node(p).parent) {
            var ps = doc.node(p).state;
            ps.focus_within = true;
            doc.setState(p, ps);
        }
        if (layout.isTextInput(doc, id)) {
            if (ix.editState(id)) |e| {
                ix.gpa.free(e.focus_value);
                e.focus_value = ix.gpa.dupe(u8, e.text.items) catch &.{};
                e.release_tab = false;
                // Terminal focus routes keys to the PTY. TUI mouse reporting
                // consumes the press, so no local caret placement follows.
                const terminal = doc.node(id).hasAttr(doc.atoms.readonly) and doc.getAttribute(id, "data-gpu-terminal") != null;
                if (keyboard and !terminal and !ix.codeEditor(id) and !ix.markdownField(id)) {
                    e.anchor = 0;
                    e.caret = @intCast(e.text.items.len);
                }
                // A pointer press places the caret immediately after focus.
                // Keep its hit-test coordinates in the scrolled viewport.
                if (keyboard or doc.active != id or doc.node(id).tag != doc.atoms.textarea)
                    ix.touchCaret(id);
            } else |_| {}
        }
        _ = ix.fire(.focus, id);
        if (doc.focused == id) _ = ix.fire(.focusin, id);
    }

    /// Losing the entire surface has no destination inside the document.
    /// Ordinary focus changes use focusin to avoid firing between siblings.
    pub fn windowBlur(ix: *Interaction) void {
        ix.hold.cancel(ix);
        if (ix.hasInternalDrag() or ix.hasPointerCapture() or ix.hasScrollbarDrag()) ix.cancelPress(0);
        ix.blur();
        ix.notifyOutside(.focusoutside, &.{ .type = .focusout, .target = null_id, .x = ix.pointer_x, .y = ix.pointer_y });
    }

    pub fn blur(ix: *Interaction) void {
        const doc = ix.doc;
        const old = doc.focused;
        if (old == null_id or doc.get(old) == null) {
            doc.focused = null_id;
            return;
        }
        doc.focused = null_id;
        if (ix.edits.get(old)) |e| if (e.composing != null) {
            ix.restorePreedit(old, e);
            _ = ix.fire(.compositionend, old);
            if (doc.get(old) == null) return;
        };
        var s = doc.node(old).state;
        s.focus = false;
        s.focus_visible = false;
        doc.setState(old, s);
        var p = doc.node(old).parent;
        while (p != null_id and doc.node(p).kind == .element) : (p = doc.node(p).parent) {
            var ps = doc.node(p).state;
            ps.focus_within = false;
            doc.setState(p, ps);
        }
        if (ix.edits.get(old)) |e| {
            e.dropSuggestion(ix.gpa);
            if (!std.mem.eql(u8, e.focus_value, e.text.items)) _ = ix.fire(.change, old);
            // Keep a visual editor's selection when a formatting toolbar
            // takes focus. A change listener may have removed the field.
            if (ix.edits.get(old)) |live| {
                // A tab click blurs the editor before the host parks its document.
                if (!ix.multiCursor(old)) {
                    live.clearSecondary();
                    if (!ix.markdownField(old)) live.anchor = live.caret;
                }
            }
        }
        _ = ix.fire(.blur, old);
        _ = ix.fire(.focusout, old);
    }

    /// Move focus to the next/previous focusable element in tab order.
    pub fn focusNext(ix: *Interaction, backwards: bool) void {
        const doc = ix.doc;
        var list: std.ArrayList(struct { id: NodeId, ti: i32, order: usize }) = .empty;
        defer list.deinit(ix.gpa);
        var groups: std.AutoHashMapUnmanaged(RadioGroup, usize) = .empty;
        defer groups.deinit(ix.gpa);
        const scope = ix.modal.scope(doc, doc.root);
        var cur = scope;
        var order: usize = 0;
        while (cur != null_id) : (cur = doc.nextInTree(cur, scope)) {
            order += 1;
            if (doc.node(cur).kind != .element) continue;
            if (!ix.isFocusable(cur)) continue;
            // skip descendants of display:none ancestors (style of() already covers self)
            if (!ix.isRendered(cur)) continue;
            const ti = ix.tabIndex(cur);
            if (ti < 0) continue;
            // One Tab stop per group. Prefer the focused radio, then checked,
            // otherwise the first eligible member in document order.
            if (ix.radioGroup(cur)) |group| {
                const entry = groups.getOrPut(ix.gpa, group) catch return;
                if (entry.found_existing) {
                    const prior = &list.items[entry.value_ptr.*];
                    if (cur == doc.focused or (prior.id != doc.focused and doc.node(cur).state.checked))
                        prior.* = .{ .id = cur, .ti = ti, .order = order };
                    continue;
                }
                entry.value_ptr.* = list.items.len;
            }
            list.append(ix.gpa, .{ .id = cur, .ti = ti, .order = order }) catch return;
        }
        if (list.items.len == 0) return;
        std.mem.sort(@TypeOf(list.items[0]), list.items, {}, struct {
            fn lt(_: void, a: @TypeOf(list.items[0]), b: @TypeOf(list.items[0])) bool {
                const ka: i64 = if (a.ti == 0) std.math.maxInt(i32) else a.ti;
                const kb: i64 = if (b.ti == 0) std.math.maxInt(i32) else b.ti;
                if (ka != kb) return ka < kb;
                return a.order < b.order;
            }
        }.lt);
        var idx: usize = 0;
        var found = false;
        for (list.items, 0..) |e, i| if (e.id == doc.focused) {
            idx = i;
            found = true;
        };
        const n = list.items.len;
        const next = if (!found) (if (backwards) n - 1 else 0) else if (backwards) (idx + n - 1) % n else (idx + 1) % n;
        ix.keyboard_focus = true;
        ix.focus(list.items[next].id, true);
        if (doc.focused == list.items[next].id) ix.scrollIntoView(doc.focused);
    }

    pub fn isRendered(ix: *Interaction, id: NodeId) bool {
        var cur = id;
        while (cur != null_id and ix.doc.node(cur).kind == .element) : (cur = ix.doc.node(cur).parent) {
            if (style_mod.of(ix.doc, cur).display == .none) return false;
        }
        const b = layout.boxOfNode(ix.doc.node(id)) orelse return false;
        return b.placed;
    }

    /// Adjust scroll positions of ancestors so that `id` is visible.
    pub fn scrollIntoView(ix: *Interaction, id: NodeId) void {
        const doc = ix.doc;
        const b = layout.boxOfNode(doc.node(id)) orelse return;
        var x: f32 = 0;
        var y: f32 = 0;
        var cur = id;
        // accumulate offsets up to each scroll container
        while (cur != null_id and doc.node(cur).kind == .element) {
            const cb = layout.boxOfNode(doc.node(cur)) orelse break;
            x += cb.x;
            y += cb.y;
            if (cur == ix.modal.top()) break;
            const parent = doc.node(cur).parent;
            if (parent == null_id or doc.node(parent).kind != .element) break;
            const pst = style_mod.of(doc, parent);
            const pb = layout.boxOfNode(doc.node(parent)) orelse break;
            if (pst.clipsContent()) {
                const pn = doc.node(parent);
                const view_h = pb.h - pb.border.vertical();
                const view_w = pb.w - pb.border.horizontal();
                const top = y - pb.border.top;
                const left = x - pb.border.left;
                if (top < pn.scroll_y) pn.scroll_y = @max(0, top) else if (top + b.h > pn.scroll_y + view_h) pn.scroll_y = @min(@max(0, pb.scroll_h - view_h), top + b.h - view_h);
                if (left < pn.scroll_x) pn.scroll_x = @max(0, left) else if (left + b.w > pn.scroll_x + view_w) pn.scroll_x = @min(@max(0, pb.scroll_w - view_w), left + b.w - view_w);
                doc.needs_paint = true;
                // continue outward with the visible position
                x -= pn.scroll_x;
                y -= pn.scroll_y;
            }
            cur = parent;
        }
    }

    // -----------------------------------------------------------------------
    // Keyboard and text editing
    // -----------------------------------------------------------------------

    pub fn keyDown(ix: *Interaction, key: []const u8, mods: Modifiers) void {
        ix.dispatchKeyDown(key, mods, false);
    }

    // A browser sends a separate clipboard event with the actual payload.
    // Dispatch shortcuts to the guest, but defer the native cut/paste edit.
    pub fn dispatchKeyDown(ix: *Interaction, key: []const u8, mods: Modifiers, browser_clipboard: bool) void {
        ix.last_click_target = null_id;
        if ((ix.hasInternalDrag() or ix.hasPointerCapture() or ix.hasScrollbarDrag()) and std.mem.eql(u8, key, "Escape")) {
            ix.internal_drag.mods = mods;
            ix.cancelPress(0);
            return;
        }
        if (ix.drag_observer != null and std.mem.eql(u8, key, "Escape")) {
            ix.notifyDrag(null);
            return;
        }
        const doc = ix.doc;
        const target = if (doc.focused != null_id and doc.get(doc.focused) != null) doc.focused else ix.bodyOrRoot();
        if (ix.popup != null_id) {
            const down = std.mem.eql(u8, key, "ArrowDown");
            const up = std.mem.eql(u8, key, "ArrowUp");
            const home = std.mem.eql(u8, key, "Home");
            const end = std.mem.eql(u8, key, "End");
            if (down or up or home or end) {
                var index: usize = 0;
                var next: ?usize = null;
                var item = doc.node(ix.popup).first_child;
                while (item != null_id) : (item = doc.node(item).next) {
                    if (doc.getAttribute(item, "aria-disabled") == null and
                        (home or end or (down and index > ix.popup_index) or (up and index < ix.popup_index)))
                    {
                        next = index;
                        if (home or down) break;
                    }
                    index += 1;
                }
                if (next) |idx| ix.highlightPopup(idx);
            } else if (std.mem.eql(u8, key, "Enter") or std.mem.eql(u8, key, " ")) {
                ix.choosePopup(ix.popup_index);
            } else if (std.mem.eql(u8, key, "Escape")) {
                ix.closePopup();
            } else if (std.mem.eql(u8, key, "Tab")) {
                ix.closePopup();
                if (!mods.primary()) ix.focusNext(mods.shift);
            }
            return;
        }
        if (ix.edits.get(target)) |edit| if (edit.composing != null) {
            if (std.mem.eql(u8, key, "Escape")) ix.cancelComposition();
            return;
        };
        var ev = Event{ .type = .keydown, .target = target, .key = key, .mods = mods };
        if (!ix.dispatch(&ev)) return;
        if (ix.modal.top() != null_id and std.mem.eql(u8, key, "Escape")) {
            _ = ix.fire(.cancel, ix.modal.top());
            return;
        }
        if (browser_clipboard and mods.primary() and !mods.alt and
            (eqKey(key, "x") or eqKey(key, "c") or eqKey(key, "v"))) return;
        if (doc.focused != null_id and std.mem.eql(u8, key, "Tab") and !mods.ctrl and !mods.meta and !mods.alt and
            ix.visualMarkdown(doc.focused) and !ix.editBlocked(doc.focused))
        {
            const id = doc.focused;
            const e = ix.editState(id) catch return;
            if (e.composing != null) return;
            if (visual_md.tab(ix.gpa, e.text.items, e.caret, mods.shift) catch null) |target_cell| {
                e.anchor = target_cell;
                e.caret = target_cell;
                e.goal_x = null;
                ix.touchCaret(id);
                return;
            }
        }
        if (doc.focused != null_id and ix.codeEditor(doc.focused)) {
            const id = doc.focused;
            const e = ix.editState(id) catch return;
            const release = e.release_tab;
            e.release_tab = e.secondary.items.len == 0 and std.mem.eql(u8, key, "Escape");
            if (!release and !mods.ctrl and !mods.meta and !mods.alt and std.mem.eql(u8, key, "Tab") and
                !doc.node(id).hasAttr(doc.atoms.readonly) and !doc.node(id).hasAttr(doc.atoms.disabled) and
                !std.ascii.eqlIgnoreCase(doc.getAttribute(id, "aria-disabled") orelse "", "true"))
            {
                if (e.composing == null) ix.indentCode(id, e, mods.shift);
                return;
            }
        }
        if (std.mem.eql(u8, key, "Tab") and !mods.primary()) {
            ix.focusNext(mods.shift);
            return;
        }
        if (doc.focused != null_id and (doc.node(doc.focused).hasAttr(doc.atoms.disabled) or
            std.ascii.eqlIgnoreCase(doc.getAttribute(doc.focused, "aria-disabled") orelse "", "true"))) return;
        if (doc.focused != null_id and !mods.meta and !mods.ctrl and !mods.alt) {
            const id = doc.focused;
            if (!doc.node(id).state.focus_visible and (std.mem.startsWith(u8, key, "Arrow") or
                std.mem.eql(u8, key, " ") or std.mem.eql(u8, key, "Enter") or std.mem.eql(u8, key, "Home") or
                std.mem.eql(u8, key, "End") or std.mem.eql(u8, key, "PageDown") or std.mem.eql(u8, key, "PageUp")))
            {
                ix.keyboard_focus = true;
                ix.focus(id, true);
            }
            if (ix.rangeKey(id, key)) return;
            const up = std.mem.eql(u8, key, "ArrowUp");
            const down = std.mem.eql(u8, key, "ArrowDown");
            const left = std.mem.eql(u8, key, "ArrowLeft");
            if (up or down or left or std.mem.eql(u8, key, "ArrowRight")) {
                if (ix.radioGroup(id)) |group| {
                    ix.moveRadio(id, group, up or left, mods);
                    return;
                }
            }
            if (doc.node(id).tag == doc.atoms.select and (up or down or std.mem.eql(u8, key, " ") or std.mem.eql(u8, key, "Enter"))) {
                ix.openPopup(id);
                return;
            }
        }
        if (doc.focused != null_id and ix.edits.contains(doc.focused) or (doc.focused != null_id and layout.isTextInput(doc, doc.focused))) {
            ix.editKey(doc.focused, key, mods);
            return;
        }
        if (doc.focused != null_id) {
            const n = doc.node(doc.focused);
            const is_space = std.mem.eql(u8, key, " ");
            const is_enter = std.mem.eql(u8, key, "Enter");
            const role = doc.getAttribute(doc.focused, "role") orelse "";
            if ((is_space or is_enter) and (std.ascii.eqlIgnoreCase(role, "button") or n.tag == doc.atoms.button or n.tag == doc.atoms.summary or (n.tag == doc.atoms.input and !layout.isTextInput(doc, doc.focused)))) {
                if (n.tag == doc.atoms.input) {
                    const t = n.getAttr(doc.atoms.type) orelse "";
                    if (ix.isRange(doc.focused) or (is_enter and (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")))) return;
                }
                ix.click(doc.focused, 0, 0, mods, 1);
                return;
            }
            if (is_enter and (n.tag == doc.atoms.a or std.ascii.eqlIgnoreCase(role, "link"))) {
                ix.click(doc.focused, 0, 0, mods, 1);
                return;
            }
        }
        // keyboard scrolling
        const scroll_target = if (doc.hovered != null_id) doc.hovered else target;
        const page = ix.L.viewport_h * 0.85;
        if (std.mem.eql(u8, key, "ArrowDown")) _ = ix.scrollBy(scroll_target, 0, 40) else if (std.mem.eql(u8, key, "ArrowUp")) _ = ix.scrollBy(scroll_target, 0, -40) else if (std.mem.eql(u8, key, "PageDown") or (std.mem.eql(u8, key, " ") and !mods.shift)) _ = ix.scrollBy(scroll_target, 0, page) else if (std.mem.eql(u8, key, "PageUp") or (std.mem.eql(u8, key, " ") and mods.shift)) _ = ix.scrollBy(scroll_target, 0, -page) else if (std.mem.eql(u8, key, "Home")) _ = ix.scrollBy(scroll_target, 0, -1e9) else if (std.mem.eql(u8, key, "End")) _ = ix.scrollBy(scroll_target, 0, 1e9);
    }

    pub fn keyUp(ix: *Interaction, key: []const u8, mods: Modifiers) void {
        const doc = ix.doc;
        const target = if (doc.focused != null_id and doc.get(doc.focused) != null) doc.focused else ix.bodyOrRoot();
        var ev = Event{ .type = .keyup, .target = target, .key = key, .mods = mods };
        _ = ix.dispatch(&ev);
    }

    /// Plain typing, or a commit for a native marked range.
    pub fn textInput(ix: *Interaction, text: []const u8) void {
        ix.commitText(text, .typed, null);
    }

    /// Browser composition, dictation and replacement are delivered as
    /// a complete edit. Even one scalar needs its own undo boundary.
    pub fn committedText(ix: *Interaction, text: []const u8) void {
        ix.commitText(text, .commit, null);
    }

    /// Apply a native text correction without first changing the selection.
    /// A rejected correction and its undo both keep the directed selection.
    pub fn committedReplacement(ix: *Interaction, text: []const u8, range: [2]u32) void {
        ix.commitText(text, .commit, range);
    }

    pub fn pasteText(ix: *Interaction, text: []const u8) void {
        ix.commitText(text, .paste, null);
    }

    fn commitText(ix: *Interaction, text: []const u8, source: enum { typed, commit, paste }, replacement: ?[2]u32) void {
        const doc = ix.doc;
        const id = doc.focused;
        if (id == null_id or !layout.isTextInput(doc, id)) return;
        const e = ix.editState(id) catch return;
        if (ix.editBlocked(id)) return ix.cancelComposition();
        var filtered: std.ArrayList(u8) = .empty;
        defer filtered.deinit(ix.gpa);
        const multiline = doc.node(id).tag == doc.atoms.textarea;
        // Browser paste and IME bridges commonly supply LF even when the
        // file uses CRLF. Only inspect the document on a multiline insert.
        const code_lines = std.mem.indexOfAny(u8, text, "\r\n") != null and ix.codeEditor(id);
        const newline = if (code_lines) editorNewline(e.text.items) else "\n";
        for (text, 0..) |c, i| {
            if (code_lines and (c == '\n' or c == '\r')) {
                if (insideCRLF(text, i)) continue;
                filtered.appendSlice(ix.gpa, newline) catch return;
                continue;
            }
            if (c == '\r') continue;
            if (c == '\n' and !multiline) continue;
            if (c < 0x20 and c != '\n' and c != '\t') continue;
            filtered.append(ix.gpa, c) catch return;
        }
        const replaced = e.replacedRange();
        const composing = replaced != null;
        if (filtered.items.len == 0) {
            if (composing and source != .paste) ix.cancelComposition();
            return;
        }
        if (composing) ix.restorePreedit(id, e);
        var bi = Event{ .type = .beforeinput, .target = id, .data = filtered.items, .from_clipboard = source == .paste };
        if (!ix.dispatch(&bi) or doc.focused != id or ix.edits.get(id) != e or ix.editBlocked(id) or e.composing != null) {
            if (composing and doc.get(id) != null) _ = ix.fire(.compositionend, id);
            return;
        }
        const destination = replaced orelse replacement orelse e.selection();
        if (destination[0] > destination[1] or utf8Floor(e.text.items, destination[0]) != destination[0] or
            utf8Floor(e.text.items, destination[1]) != destination[1])
        {
            if (composing) _ = ix.fire(.compositionend, id);
            return;
        }
        const committed = if (composing) ix.limitInsert(id, e.text.items, destination, filtered.items) else filtered.items;
        const selected = e.selection();
        const targeted = selected[0] != destination[0] or selected[1] != destination[1];
        if (e.secondary.items.len != 0 and !targeted and replacement == null) {
            ix.multiEdit(id, e, if (composing) .commit else switch (source) {
                .typed => .insert,
                .commit => .commit,
                .paste => .paste,
            }, committed);
        } else if (committed.len != 0) {
            if (targeted and ix.visualMarkdown(id)) {
                e.outside = null;
                e.anchor = destination[0];
                e.caret = destination[1];
            }
            ix.replaceRange(id, e, destination, committed, true, if (!composing and source == .typed) EditGroup.typed(committed) else .none);
        }
        if (composing and doc.get(id) != null) {
            var ce = Event{ .type = .compositionend, .target = id, .data = committed };
            _ = ix.dispatch(&ce);
        }
    }

    // Undo the transient paint-only substitution without a history entry
    // or a synthetic input event. The buffer still fits the original bytes.
    fn restorePreedit(ix: *Interaction, id: NodeId, e: *EditState) void {
        const mark = e.composing orelse return;
        const draft = e.preedit.?;
        e.text.replaceRangeAssumeCapacity(mark[0], mark[1] - mark[0], draft.original);
        e.setPrimary(draft.selection);
        e.secondary.deinit(ix.gpa);
        e.secondary = draft.secondary;
        draft.secondary = .empty;
        e.whole_word = draft.whole_word;
        const outside = draft.outside;
        e.dropPreedit(ix.gpa);
        ix.textChangedAfter(id, mark);
        e.outside = outside;
    }

    pub fn cancelComposition(ix: *Interaction) void {
        const id = ix.doc.focused;
        const e = ix.edits.get(id) orelse return;
        if (e.composing == null) return;
        ix.restorePreedit(id, e);
        _ = ix.fire(.compositionend, id);
    }

    /// IME marked text. The selection is relative to the mark, in UTF-8 bytes.
    pub fn setComposition(ix: *Interaction, text: []const u8, sel: u32) void {
        ix.setCompositionRange(text, sel, sel, null);
    }

    /// An explicit replacement targets document bytes independently of
    /// the original selection, which cancellation and undo must restore.
    pub fn setCompositionRange(ix: *Interaction, text: []const u8, anchor: u32, caret: u32, replacement: ?[2]u32) void {
        if (text.len == 0) return ix.cancelComposition();
        const doc = ix.doc;
        const id = doc.focused;
        if (id == null_id or !layout.isTextInput(doc, id) or ix.editBlocked(id) or !std.unicode.utf8ValidateSlice(text)) return;
        const e = ix.editState(id) catch return;
        const starting = e.composing == null;
        const range = e.composing orelse replacement orelse e.selection();
        if (range[0] > range[1] or utf8Floor(e.text.items, range[0]) != range[0] or utf8Floor(e.text.items, range[1]) != range[1]) return;
        const draft = ix.limitInsert(id, e.text.items, range, text);
        // An unrepresentable replacement must not leave an older preedit
        // for a subsequent unmark to commit.
        if (draft.len == 0) return ix.cancelComposition();
        const removed = range[1] - range[0];
        const size = e.text.items.len - removed + draft.len;
        if (size > std.math.maxInt(u32)) return;
        e.text.ensureTotalCapacity(ix.gpa, size) catch return;
        if (starting) {
            const backup = ix.gpa.create(EditState.Preedit) catch return;
            const original = ix.gpa.dupe(u8, e.text.items[range[0]..range[1]]) catch {
                ix.gpa.destroy(backup);
                return;
            };
            backup.* = .{
                .original = original,
                .outside = e.outside,
                .selection = e.primaryRange(),
                .secondary = e.secondary,
                .whole_word = e.whole_word,
            };
            e.preedit = backup;
            e.secondary = .empty;
            e.clearSecondary();
        }
        e.text.replaceRangeAssumeCapacity(range[0], removed, draft);
        const start = range[0];
        e.composing = .{ start, start + @as(u32, @intCast(draft.len)) };
        e.anchor = start + @as(u32, @intCast(utf8Floor(draft, anchor)));
        e.caret = start + @as(u32, @intCast(utf8Floor(draft, caret)));
        e.goal_x = null;
        ix.textChangedAfter(id, range);
        var ev = Event{ .type = if (starting) .compositionstart else .compositionupdate, .target = id, .data = draft };
        _ = ix.dispatch(&ev);
    }

    fn initialCaretStart(ix: *Interaction, id: NodeId) bool {
        return ix.codeEditor(id) and std.mem.eql(u8, ix.doc.getAttribute(id, "data-initial-caret") orelse "", "start");
    }

    pub fn editState(ix: *Interaction, id: NodeId) !*EditState {
        if (ix.edits.get(id)) |e| return e;
        const e = try ix.gpa.create(EditState);
        e.* = .{};
        errdefer ix.gpa.destroy(e);
        // initial value: value attribute, or textarea content
        try e.text.appendSlice(ix.gpa, ix.L.controlText(id));
        if (ix.doc.node(id).getAttr(ix.doc.atoms.type)) |t| if (std.ascii.eqlIgnoreCase(t, "password")) {
            e.text.clearRetainingCapacity();
            try e.text.appendSlice(ix.gpa, ix.doc.node(id).getAttr(ix.doc.atoms.value) orelse "");
        };
        e.caret = if (ix.initialCaretStart(id)) 0 else @intCast(e.text.items.len);
        e.anchor = e.caret;
        try ix.edits.put(ix.gpa, id, e);
        return e;
    }

    /// Current value of a text control.
    pub fn value(ix: *Interaction, id: NodeId) []const u8 {
        if (ix.isRange(id)) return std.fmt.bufPrint(&ix.range_value_buf, "{d}", .{ix.rangeOf(id).value}) catch
            (std.fmt.bufPrint(&ix.range_value_buf, "{e}", .{ix.rangeOf(id).value}) catch "");
        if (ix.edits.get(id)) |e| return e.text.items;
        const doc = ix.doc;
        if (doc.node(id).tag == doc.atoms.select) {
            const opt = ix.selectedOption(id) orelse return "";
            if (doc.node(opt).getAttr(doc.atoms.value)) |v| return v;
        }
        return ix.L.controlText(id);
    }

    // -----------------------------------------------------------------------
    // <select> popup
    // -----------------------------------------------------------------------

    fn options(ix: *Interaction, sel: NodeId, out: *std.ArrayList(NodeId)) void {
        const doc = ix.doc;
        var cur = doc.nextInTree(sel, sel);
        while (cur != null_id) : (cur = doc.nextInTree(cur, sel)) {
            const n = doc.node(cur);
            if (n.kind == .element and n.tag == doc.atoms.option) out.append(ix.gpa, cur) catch return;
        }
    }

    fn selectedOption(ix: *Interaction, sel: NodeId) ?NodeId {
        var list: std.ArrayList(NodeId) = .empty;
        defer list.deinit(ix.gpa);
        ix.options(sel, &list);
        for (list.items) |o| if (ix.doc.node(o).hasAttr(ix.doc.atoms.selected)) return o;
        return if (list.items.len > 0) list.items[0] else null;
    }

    pub fn openPopup(ix: *Interaction, sel: NodeId) void {
        if (!ix.modal.allows(ix.doc, sel)) return;
        if (ix.popup != null_id) ix.closePopup();
        const doc = ix.doc;
        var list: std.ArrayList(NodeId) = .empty;
        defer list.deinit(ix.gpa);
        ix.options(sel, &list);
        if (list.items.len == 0) return;
        const origin = ix.contentOrigin(sel) orelse return;
        const b = layout.boxOfNode(doc.node(sel)) orelse return;
        const bx = origin[0] - b.border.left - b.padding.left;
        const by = origin[1] - b.border.top - b.padding.top;
        const pop = doc.createElement("ebui-listbox") catch return;
        var style_buf: [160]u8 = undefined;
        const below = by + b.h + 4;
        const style = std.fmt.bufPrint(&style_buf, "left: {d}px; top: {d}px; min-width: {d}px", .{ bx, below, b.w }) catch "";
        doc.setAttribute(pop, "style", style) catch {};
        doc.setAttribute(pop, "role", "listbox") catch {};
        var sel_index: usize = 0;
        const current = ix.selectedOption(sel);
        for (list.items, 0..) |o, i| {
            const item = doc.createElement("ebui-option") catch return;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(ix.gpa);
            doc.textContent(o, &text) catch {};
            const t = doc.createText(std.mem.trim(u8, text.items, " \t\r\n")) catch return;
            doc.appendChild(item, t);
            if (doc.node(o).hasAttr(doc.atoms.disabled)) doc.setAttribute(item, "aria-disabled", "true") catch {};
            if (current != null and current.? == o) {
                sel_index = i;
                doc.setAttribute(item, "aria-selected", "true") catch {};
            }
            doc.appendChild(pop, item);
        }
        doc.appendChild(ix.bodyOrRoot(), pop);
        ix.popup = pop;
        ix.popup_select = sel;
        var s = doc.node(sel).state;
        s.open = true;
        doc.setState(sel, s);
        ix.highlightPopup(sel_index);
        ix.requestFrame();
    }

    fn optionIndexOf(ix: *Interaction, target: NodeId) ?usize {
        const doc = ix.doc;
        var cur = target;
        while (cur != null_id and doc.node(cur).parent != ix.popup) : (cur = doc.node(cur).parent) {}
        if (cur == null_id) return null;
        var i: usize = 0;
        var c = doc.node(ix.popup).first_child;
        while (c != null_id) : (c = doc.node(c).next) {
            if (c == cur) return i;
            i += 1;
        }
        return null;
    }

    fn highlightPopup(ix: *Interaction, index: usize) void {
        const doc = ix.doc;
        var i: usize = 0;
        var c = doc.node(ix.popup).first_child;
        while (c != null_id) : (c = doc.node(c).next) {
            if (i == index) {
                doc.setAttribute(c, "class", "highlighted") catch {};
                ix.scrollIntoView(c);
            } else doc.removeAttribute(c, "class") catch {};
            i += 1;
        }
        ix.popup_index = index;
        ix.requestFrame();
    }

    fn choosePopup(ix: *Interaction, index: usize) void {
        const doc = ix.doc;
        const sel = ix.popup_select;
        var list: std.ArrayList(NodeId) = .empty;
        defer list.deinit(ix.gpa);
        ix.options(sel, &list);
        ix.closePopup();
        if (index >= list.items.len) return;
        const chosen = list.items[index];
        if (doc.node(chosen).hasAttr(doc.atoms.disabled)) return;
        const before = ix.selectedOption(sel);
        for (list.items) |o| {
            if (o == chosen) doc.setAttribute(o, "selected", "") catch {} else doc.removeAttribute(o, "selected") catch {};
        }
        doc.markLayoutDirty(sel);
        doc.node(sel).flags.text_dirty = true;
        if (before == null or before.? != chosen) {
            _ = ix.fire(.input, sel);
            _ = ix.fire(.change, sel);
        }
    }

    pub fn closePopup(ix: *Interaction) void {
        if (ix.popup == null_id) return;
        const doc = ix.doc;
        if (doc.get(ix.popup) != null) doc.destroy(ix.popup);
        if (doc.get(ix.popup_select) != null) {
            var s = doc.node(ix.popup_select).state;
            s.open = false;
            doc.setState(ix.popup_select, s);
        }
        ix.popup = null_id;
        ix.popup_select = null_id;
        ix.requestFrame();
    }

    /// A peer editing the same document sends complete values. Locate the
    /// unchanged prefix/suffix once and relocate all local ranges in one pass.
    /// Inside the replaced span keep the closest remaining UTF-8 boundary.
    const PeerChange = struct {
        start: usize,
        old_end: usize,
        new_end: usize,
        text: []const u8,

        fn init(old: []const u8, text: []const u8) PeerChange {
            const common = @min(old.len, text.len);
            const start = std.mem.findDiff(u8, old[0..common], text[0..common]) orelse common;
            var tail: usize = 0;
            while (tail < common - start and old[old.len - 1 - tail] == text[text.len - 1 - tail]) tail += 1;
            return .{ .start = start, .old_end = old.len - tail, .new_end = text.len - tail, .text = text };
        }

        fn offset(c: PeerChange, i: usize, right: bool) u32 {
            var at = if (i < c.start or (i == c.start and !right))
                i
            else if (i >= c.old_end)
                c.new_end + i - c.old_end
            else
                @min(i, c.new_end);
            while (at > 0 and at < c.text.len and c.text[at] & 0xc0 == 0x80) at -= 1;
            return @intCast(at);
        }

        fn project(c: PeerChange, r: EditState.Selection) EditState.Selection {
            return .{
                .anchor = c.offset(r.anchor, r.anchor != r.caret),
                .caret = c.offset(r.caret, false),
                .reversed = r.reversed,
            };
        }

        fn overlaps(a: EditState.Selection, b: EditState.Selection) bool {
            const lo = @max(a.anchor, b.anchor);
            const hi = @min(a.caret, b.caret);
            return lo < hi or (lo == hi and (a.anchor == a.caret or b.anchor == b.caret));
        }
    };

    /// Only peer edits opt in. Initial values, model changes, ordinary form
    /// controls and explicit setValue calls retain their reset semantics.
    pub fn setPeerValue(ix: *Interaction, id: NodeId, v: []const u8) !void {
        const e = ix.edits.get(id) orelse return ix.setValue(id, v);
        if (!ix.codeEditor(id) or e.composing != null) return ix.setValue(id, v);
        if (std.mem.eql(u8, e.text.items, v)) return;
        const change = PeerChange.init(e.text.items, v);
        try e.text.ensureTotalCapacity(ix.gpa, v.len);
        const primary = change.project(e.primaryRange());
        var count: usize = 0;
        for (e.secondary.items) |r| {
            const next = change.project(r);
            if (PeerChange.overlaps(next, primary) or (count > 0 and PeerChange.overlaps(next, e.secondary.items[count - 1]))) continue;
            e.secondary.items[count] = next;
            count += 1;
        }
        e.secondary.shrinkRetainingCapacity(count);
        e.setPrimary(primary);
        e.whole_word = false;
        e.group = .none;
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(v);
        const node = ix.doc.node(id);
        const scroll = .{ node.scroll_x, node.scroll_y };
        ix.textChanged(id);
        node.scroll_x, node.scroll_y = scroll;
    }

    pub fn setValue(ix: *Interaction, id: NodeId, v: []const u8) !void {
        if (ix.isRange(id)) {
            const range = ix.rangeOf(id);
            _ = try ix.writeRangeValue(id, range.sanitize(range_mod.number(v) orelse range.midpoint()));
            return;
        }
        const e = try ix.editState(id);
        if (std.mem.eql(u8, e.text.items, v)) return;
        if (e.unchangedDuringPreedit(v)) return;
        // A file may arrive after the control was mounted with an empty value.
        const first = e.text.items.len == 0 and e.undo.items.len == 0 and e.redo.items.len == 0 and ix.initialCaretStart(id);
        e.text.clearRetainingCapacity();
        try e.text.appendSlice(ix.gpa, v);
        e.clearSecondary();
        e.caret = if (first) 0 else @intCast(e.text.items.len);
        e.anchor = e.caret;
        e.dropPreedit(ix.gpa);
        ix.textChanged(id);
    }

    /// Update a selectable text viewport whose cursor is drawn by the host.
    /// Runs use ordered, non-overlapping UTF-8 byte ranges.
    /// On a readonly textarea with markdown="ranges", a run with no
    /// foreground or background opts into Markdown. All gaps stay literal.
    pub fn setViewport(ix: *Interaction, id: NodeId, text: []const u8, runs: []const paint.TextRun) !void {
        return ix.setViewportWithCursor(id, text, runs, null);
    }

    /// Anchor IME windows at the host's cursor, independently of the user's
    /// selection. A null offset restores normal selection-based placement.
    pub fn setViewportWithCursor(ix: *Interaction, id: NodeId, text: []const u8, runs: []const paint.TextRun, cursor: ?u32) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (cursor) |off| {
            if (off > text.len or (off < text.len and text[off] & 0xc0 == 0x80)) return error.InvalidRange;
        }
        var prev: u32 = 0;
        for (runs) |r| {
            if (r.start < prev or r.start >= r.end or r.end > text.len or
                text[r.start] & 0xc0 == 0x80 or (r.end < text.len and text[r.end] & 0xc0 == 0x80)) return error.InvalidRange;
            prev = r.end;
        }
        const e = try ix.editState(id);
        try e.runs.ensureTotalCapacity(ix.gpa, runs.len);
        const follow = ix.doc.getAttribute(id, "data-follow-tail") != null;
        const old_y = ix.doc.node(id).scroll_y;
        const old_anchor = e.anchor;
        const old_caret = e.caret;
        const had_cursor = e.viewport_cursor != null;
        const end = @max(old_anchor, old_caret);
        // PTY/log output can land between pointer down and the first move.
        // A collapsed anchor still belongs to an active drag in that interval.
        const keep_selection = follow and (old_anchor != old_caret or ix.drag_select == id) and end <= text.len and
            std.mem.eql(u8, e.text.items[0..end], text[0..end]);
        const limit = e.tail_limit;
        try ix.setValue(id, text);
        if (keep_selection) {
            e.anchor = old_anchor;
            e.caret = old_caret;
        }
        if (follow) e.tail_limit = limit orelse 0;
        e.styled = true;
        e.viewport_cursor = cursor;
        if (had_cursor or cursor != null) e.viewport_cursor_dirty = true;
        e.runs.clearRetainingCapacity();
        e.runs.appendSliceAssumeCapacity(runs);
        // The same bytes may now represent a different set of messages.
        if (ix.doc.node(id).hasAttr(ix.doc.atoms.readonly) and std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "markdown") orelse "", "ranges")) {
            ix.doc.markLayoutDirty(id);
        }
        e.reveal_after_layout = false;
        ix.doc.node(id).scroll_x = 0;
        ix.doc.node(id).scroll_y = if (follow) old_y else 0;
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    fn textChanged(ix: *Interaction, id: NodeId) void {
        ix.textChangedAfter(id, null);
    }

    fn textChangedAfter(ix: *Interaction, id: NodeId, range: ?[2]u32) void {
        if (ix.edits.get(id)) |e| {
            if (e.images) |images| images.changed(e.text.items.len, range);
            e.dropSuggestion(ix.gpa);
            e.search_hits.clearRetainingCapacity();
            e.search_scope.clearRetainingCapacity();
            e.search_preview = false;
            e.center_after_layout = false;
            e.reveal_after_layout = ix.doc.focused == id;
            e.diagnostics.clearRetainingCapacity();
            e.styled = false;
            e.viewport_cursor = null;
            e.viewport_cursor_dirty = false;
            e.tail_limit = null;
            e.runs.clearRetainingCapacity();
            e.line_starts.clearRetainingCapacity();
            e.position = null;
            e.table_context = null;
        }
        const node = ix.doc.node(id);
        node.flags.text_dirty = true;
        if (node.tag == ix.doc.atoms.textarea and node.hasAttr(ix.doc.atoms.readonly) and
            !node.hasAttr(ix.doc.atoms.placeholder) and ix.doc.getAttribute(id, "data-gpu-terminal") != null)
        {
            // No placeholder or DOM attribute changed. The host replaced
            // the viewport contents, not the style of the textarea.
            ix.L.dirtyViewport(id);
        } else {
            ix.doc.markLayoutDirty(id);
            // :placeholder-shown depends on emptiness
            ix.doc.markStyleDirty(id);
        }
        if (ix.doc.focused == id) {
            ix.touchCaret(id);
        } else {
            ix.doc.node(id).scroll_x = 0;
            ix.doc.node(id).scroll_y = 0;
            ix.requestFrame();
        }
    }

    /// Set a single directed selection in UTF-8 byte offsets. The caller
    /// controls focus. Invalid/stale offsets leave the selection untouched.
    pub fn setSelectionRange(ix: *Interaction, id: NodeId, anchor: u32, caret: u32) bool {
        const node = ix.doc.get(id) orelse return false;
        if (!layout.isTextInput(ix.doc, id) or node.hasAttr(ix.doc.atoms.disabled)) return false;
        const e = ix.editState(id) catch return false;
        if (e.composing != null) return false;
        const bytes = e.text.items;
        for ([_]u32{ anchor, caret }) |i| {
            if (i > bytes.len or (i < bytes.len and bytes[i] & 0xc0 == 0x80)) return false;
        }
        e.clearSecondary();
        e.anchor = anchor;
        e.caret = caret;
        e.goal_x = null;
        e.reveal_after_layout = ix.doc.focused == id;
        if (ix.doc.focused == id) {
            ix.touchCaret(id);
        } else {
            ix.doc.needs_paint = true;
            ix.requestFrame();
        }
        return true;
    }

    fn supportsEditorSearch(ix: *Interaction, id: NodeId, find_only: bool) bool {
        const doc = ix.doc;
        const n = doc.get(id) orelse return false;
        const allowed = if (doc.getAttribute(id, "data-markdown-find") != null)
            find_only and n.tag == doc.atoms.textarea
        else
            ix.codeEditor(id);
        return allowed and !n.hasAttr(doc.atoms.disabled) and doc.getAttribute(id, "data-private") == null and
            !std.ascii.eqlIgnoreCase(doc.getAttribute(id, "aria-disabled") orelse "", "true");
    }

    /// Directed UTF-8 byte range. Keep the first selected line centered
    /// even if the other end of the range extends beyond the viewport.
    pub fn revealEditorRange(ix: *Interaction, id: NodeId, anchor: u32, caret: u32) bool {
        const doc = ix.doc;
        if (!ix.supportsEditorSearch(id, false)) return false;
        if (!ix.setSelectionRange(id, anchor, caret)) return false;
        ix.focus(id, true);
        const e = ix.edits.get(id) orelse return false;
        if (doc.focused != id or e.anchor != anchor or e.caret != caret) return false;
        ix.requestEditorCenter(id, e);
        return true;
    }

    fn requestEditorCenter(ix: *Interaction, id: NodeId, e: *EditState) void {
        e.reveal_after_layout = false;
        e.center_after_layout = true;
        if (!ix.doc.node(id).flags.layout_dirty) _ = ix.centerEditorRange(id, e);
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    fn touchCaret(ix: *Interaction, id: NodeId) void {
        if (ix.edits.get(id)) |e| {
            e.group = .none;
            e.outside = null;
            e.dropSuggestion(ix.gpa);
            e.search_preview = false;
            e.center_after_layout = false;
        }
        ix.caret_time = ix.now;
        ix.caret_moved = true;
        ix.doc.needs_paint = true;
        ix.ensureCaretVisible(id);
        ix.reportImeRect(id);
        ix.requestFrame();
    }

    fn requestFrame(ix: *Interaction) void {
        if (ix.host.request_frame) |f| f(ix.host.ctx);
    }

    /// Begin a new document after setValue, even when the bytes are identical.
    /// Reusing a control must never make the previous file reachable via undo.
    pub fn resetEditor(ix: *Interaction, id: NodeId) void {
        const n = ix.doc.get(id) orelse return;
        if (!layout.isTextInput(ix.doc, id)) return;
        const e = ix.editState(id) catch return;
        ix.restorePreedit(id, e);
        if (e.images != null) {
            e.discardImages(ix.gpa);
            ix.doc.markLayoutDirty(id);
        }
        e.dropSuggestion(ix.gpa);
        e.clearSecondary();
        e.search_hits.clearRetainingCapacity();
        ix.clearHistory(&e.undo);
        ix.clearHistory(&e.redo);
        e.goal_x = null;
        e.caret = 0;
        e.anchor = 0;
        e.release_tab = false;
        e.diagnostics.clearRetainingCapacity();
        e.reveal_after_layout = ix.doc.focused == id;
        ix.gpa.free(e.focus_value);
        e.focus_value = if (ix.doc.focused == id) ix.gpa.dupe(u8, e.text.items) catch &.{} else &.{};
        n.scroll_x = 0;
        n.scroll_y = 0;
        if (ix.drag_select == id) ix.drag_select = null_id;
        if (ix.drag_minimap == id) ix.drag_minimap = null_id;
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    const History = std.ArrayList(EditState.Snapshot);
    /// Move undo/redo stacks and extra selections with the document.
    /// The host stores the primary caret and anchor alongside its scroll position.
    /// Swap only with the same document contents and Interaction allocator.
    pub const EditorHistory = struct {
        undo: History = .empty,
        redo: History = .empty,

        secondary: std.ArrayList(EditState.Selection) = .empty,
        whole_word: bool = false,

        pub fn swap(self: *EditorHistory, e: *EditState) void {
            e.group = .none;
            std.mem.swap(@TypeOf(e.secondary), &self.secondary, &e.secondary);
            std.mem.swap(bool, &self.whole_word, &e.whole_word);
            std.mem.swap(History, &self.undo, &e.undo);
            std.mem.swap(History, &self.redo, &e.redo);
        }

        pub fn bytes(self: *const EditorHistory) usize {
            var size: usize = self.secondary.capacity * @sizeOf(EditState.Selection);
            for (self.undo.items) |item| size += item.bytes();
            for (self.redo.items) |item| size += item.bytes();
            return size;
        }

        pub fn deinit(self: *EditorHistory, ix: *Interaction) void {
            ix.clearHistory(&self.undo);
            ix.clearHistory(&self.redo);
            self.secondary.deinit(ix.gpa);
            self.undo.deinit(ix.gpa);
            self.redo.deinit(ix.gpa);
            self.* = .{};
        }
    };

    pub const history_limit = 8 * 1024 * 1024;

    fn clearHistory(ix: *Interaction, history: *History) void {
        for (history.items) |s| s.free(ix.gpa);
        history.clearRetainingCapacity();
    }

    // The two stacks share a byte budget. Drop distant history before
    // copying, preserving the closest redo/undo operations where possible.
    fn snapshot(ix: *Interaction, e: *EditState, dest: *History, other: *History) void {
        var bytes = e.text.items.len + e.secondary.items.len * @sizeOf(EditState.Selection);
        if (bytes > history_limit) {
            ix.clearHistory(dest);
            return;
        }
        for (dest.items) |s| bytes += s.bytes();
        for (other.items) |s| bytes += s.bytes();
        while (bytes > history_limit or dest.items.len + other.items.len >= 200) {
            const stack = if (other.items.len > dest.items.len) other else dest;
            const removed = stack.orderedRemove(0);
            bytes -= removed.bytes();
            removed.free(ix.gpa);
        }
        const copy = ix.gpa.dupe(u8, e.text.items) catch return;
        const extras = ix.gpa.dupe(EditState.Selection, e.secondary.items) catch {
            ix.gpa.free(copy);
            return;
        };
        const snap = EditState.Snapshot{ .outside = e.outside, .text = copy, .caret = e.caret, .anchor = e.anchor, .secondary = extras, .goal_x = e.goal_x, .whole_word = e.whole_word };
        dest.append(ix.gpa, snap) catch snap.free(ix.gpa);
    }

    fn pushUndo(ix: *Interaction, e: *EditState) void {
        e.group = .none;
        ix.clearHistory(&e.redo);
        ix.snapshot(e, &e.undo, &e.redo);
    }

    // touchCaret closes a group on movement, including a trip away and
    // back to the same offset. Restore the new group only after our own
    // caret update and before input listeners can issue another command.
    fn beginEdit(ix: *Interaction, e: *EditState, kind: EditGroup) EditGroup {
        // Monaco groups by operation. Pausing within a word does not
        // change the operation or close the current undo step.
        const previous = e.group;
        const next = if (kind == .space and (previous == .space or previous == .spaces)) EditGroup.spaces else kind;
        const extend = switch (previous) {
            .none => false,
            .space => next == .typing or next == .spaces,
            else => previous == next,
        };
        if (!extend or e.undo.items.len == 0) ix.pushUndo(e);
        // Enter starts a new step, then accepts the first word on its line.
        return if (next == .newline) .typing else next;
    }

    fn restore(ix: *Interaction, id: NodeId, e: *EditState, from: *History, to: *History) void {
        if (from.items.len == 0) return;
        e.text.ensureTotalCapacity(ix.gpa, from.items[from.items.len - 1].text.len) catch return;
        const snap = from.pop().?;
        const change = imageChange(e, e.selection(), snap.text, .{ @min(snap.caret, snap.anchor), @max(snap.caret, snap.anchor) });
        ix.snapshot(e, to, from);
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(snap.text);
        e.caret = snap.caret;
        e.anchor = snap.anchor;
        e.goal_x = snap.goal_x;
        e.secondary.deinit(ix.gpa);
        e.secondary = .fromOwnedSlice(snap.secondary);
        e.whole_word = snap.whole_word;
        ix.gpa.free(snap.text);
        ix.textChangedAfter(id, change);
        e.outside = snap.outside;
        _ = ix.fire(.input, id);
    }

    fn editBlocked(ix: *Interaction, id: NodeId) bool {
        const n = ix.doc.get(id) orelse return true;
        return n.hasAttr(ix.doc.atoms.disabled) or n.hasAttr(ix.doc.atoms.readonly) or std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "aria-disabled") orelse "", "true");
    }

    fn selectNextOccurrence(ix: *Interaction, id: NodeId, e: *EditState) void {
        if (e.composing != null or e.styled) return;
        const primary = e.primaryRange();
        const text = e.text.items;
        if (primary.caret > text.len) return;
        var scratch = std.heap.ArenaAllocator.init(ix.gpa);
        defer scratch.deinit();
        const projection = if (ix.visualMarkdown(id)) visual_md.View.init(scratch.allocator(), text, false, ix.imageAtoms(id)) catch return else null;
        if (primary.anchor == primary.caret) {
            selectWord(e);
            if (projection) |v| {
                if (!v.literal(e.anchor, e.caret)) {
                    e.anchor = primary.anchor;
                    e.caret = primary.caret;
                    return;
                }
            }
            if (e.anchor == e.caret) return;
            e.clearSecondary();
            e.whole_word = true;
        } else {
            // Auto-selected identifiers match complete words. An explicitly
            // selected substring can also match inside a larger identifier.
            if (projection) |v| if (!v.literal(primary.anchor, primary.caret)) return;
            const query = text[primary.anchor..primary.caret];
            const ranges = e.secondary.items;
            const at = for (ranges, 0..) |r, i| {
                if (r.anchor > primary.anchor) break i;
            } else ranges.len;
            var found: ?u32 = null;
            for ([2][2]usize{ .{ primary.caret, text.len }, .{ 0, primary.anchor } }) |span| {
                var pos = span[0];
                var i: usize = 0;
                while (std.mem.indexOfPos(u8, text[0..span[1]], pos, query)) |start| {
                    const end = start + query.len;
                    while (i < ranges.len and ranges[i].caret <= start) i += 1;
                    if (i < ranges.len and ranges[i].anchor < end) {
                        pos = ranges[i].caret;
                        continue;
                    }
                    if (e.whole_word and ((start > 0 and isWordChar(text[start - 1])) or (end < text.len and isWordChar(text[end])))) {
                        pos = start + 1;
                        continue;
                    }
                    if (projection) |v| if (!v.literal(start, end)) {
                        pos = start + 1;
                        continue;
                    };
                    found = @intCast(start);
                    break;
                }
                if (found != null) break;
            }
            const next = found orelse return;
            e.secondary.insert(ix.gpa, at, primary) catch return;
            e.anchor = next;
            e.caret = next + @as(u32, @intCast(query.len));
        }
        e.goal_x = null;
        ix.touchCaret(id);
    }

    /// Scan once, excluding overlaps with the active selection. A repeated
    /// select-next loop would rescan every existing range for every match.
    fn selectAllOccurrences(ix: *Interaction, id: NodeId, e: *EditState) void {
        if (e.composing != null or e.styled) return;
        if (e.anchor == e.caret) ix.selectNextOccurrence(id, e);
        const r = e.primaryRange();
        const text = e.text.items;
        if (r.anchor == r.caret or r.caret > text.len) return;
        var scratch = std.heap.ArenaAllocator.init(ix.gpa);
        defer scratch.deinit();
        const projection = if (ix.visualMarkdown(id)) visual_md.View.init(scratch.allocator(), text, false, ix.imageAtoms(id)) catch return else null;
        if (projection) |v| if (!v.literal(r.anchor, r.caret)) return;
        const query = text[r.anchor..r.caret];
        var matches: std.ArrayList(EditState.Selection) = .empty;
        defer matches.deinit(ix.gpa);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, text, pos, query)) |start| {
            const end = start + query.len;
            if (start < r.caret and end > r.anchor) {
                pos = r.caret;
                continue;
            }
            if (e.whole_word and ((start > 0 and isWordChar(text[start - 1])) or (end < text.len and isWordChar(text[end])))) {
                pos = start + 1;
                continue;
            }
            if (projection) |v| if (!v.literal(start, end)) {
                pos = start + 1;
                continue;
            };
            if (text.len + (matches.items.len + 1) * @sizeOf(EditState.Selection) > history_limit) return;
            matches.append(ix.gpa, .{ .anchor = @intCast(start), .caret = @intCast(end), .reversed = r.reversed }) catch return;
            pos = end;
        }
        std.mem.swap(@TypeOf(matches), &e.secondary, &matches);
        ix.touchCaret(id);
    }

    fn toggleCaret(ix: *Interaction, id: NodeId, e: *EditState, offset: u32) void {
        if (e.composing != null or e.styled) return;
        const primary = e.primaryRange();
        if (primary.anchor <= offset and offset <= primary.caret) {
            if (e.secondary.items.len == 0) return;
            e.setPrimary(e.secondary.pop().?);
        } else {
            var at: usize = 0;
            for (e.secondary.items, 0..) |r, i| {
                if (r.anchor <= offset and offset <= r.caret) {
                    _ = e.secondary.orderedRemove(i);
                    e.whole_word = false;
                    ix.touchCaret(id);
                    return;
                }
                if (r.anchor < primary.anchor) at += 1;
            }
            if (e.text.items.len + (e.secondary.items.len + 1) * @sizeOf(EditState.Selection) > history_limit) return;
            e.secondary.insert(ix.gpa, at, primary) catch return;
            e.setPrimary(.{ .anchor = offset, .caret = offset });
        }
        e.whole_word = false;
        ix.touchCaret(id);
    }

    // A burst of keys may edit and navigate before the next frame.
    // Old glyph offsets would point into different lines of the new text.
    fn editorRowsReady(ix: *Interaction, id: NodeId, e: *EditState) bool {
        const flags = ix.doc.node(id).flags;
        if (!flags.text_dirty or !flags.layout_dirty or !ix.multiCursor(id)) return true;
        const prepare = ix.prepare_editor_layout orelse return true;
        return prepare(ix) and ix.doc.focused == id and ix.edits.get(id) == e;
    }

    fn addVerticalCaret(ix: *Interaction, id: NodeId, e: *EditState, down: bool) void {
        if (e.composing != null or e.styled or !ix.editorRowsReady(id, e)) return;
        const b = layout.boxOfNode(ix.doc.node(id)) orelse return;
        const il = b.inline_layout orelse return;
        const n = e.secondary.items.len + 1;
        if (e.text.items.len + n * @sizeOf(EditState.Selection) > history_limit) return;
        const ranges = ix.gpa.alloc(EditState.Selection, 2 * n) catch return;
        defer ix.gpa.free(ranges);
        @memcpy(ranges[0 .. n - 1], e.secondary.items);
        ranges[n - 1] = e.primaryRange();
        var count = n;
        for (ranges[0..n]) |r| {
            var left_goal: ?f32 = if (r.anchor == r.caret or r.reversed) r.goal_x else null;
            var right_goal: ?f32 = if (r.reversed) null else r.goal_x;
            const lo = ix.verticalMove(id, e, r.anchor, &left_goal, down);
            const hi = if (r.anchor == r.caret) lo else ix.verticalMove(id, e, r.caret, &right_goal, down);
            // Movement clamps to the buffer ends on the first/last row.
            // Adding a cursor must not create another on that same row.
            const before = il.caretAt(id, ix.layoutOffset(id, e, if (down) r.caret else r.anchor)) orelse continue;
            const after = il.caretAt(id, ix.layoutOffset(id, e, if (down) hi else lo)) orelse continue;
            if (before.y == after.y) continue;
            ranges[count] = .{ .anchor = @min(lo, hi), .caret = @max(lo, hi), .reversed = r.reversed, .goal_x = if (r.anchor == r.caret) left_goal else null };
            count += 1;
        }
        if (count == n) return;
        ix.applyRanges(id, e, ranges[0..count], ranges[count - 1]);
    }

    const Motion = enum { left, right, up, down, home, end, page_up, page_down };
    fn movedRange(ix: *Interaction, id: NodeId, e: *EditState, range: EditState.Selection, move: Motion, mods: Modifiers) EditState.Selection {
        const text = e.text.items;
        const anchor = if (range.reversed) range.caret else range.anchor;
        const caret = if (range.reversed) range.anchor else range.caret;
        const collapse = !mods.shift and anchor != caret;
        const line_mod = mods.lineMotion();
        const word = mods.wordMotion();
        const multiline = ix.doc.node(id).tag == ix.doc.atoms.textarea;
        const page = move == .page_up or move == .page_down;
        const vertical = (page or move == .up or move == .down) and multiline and !line_mod;
        var gx = if (vertical) range.goal_x else null;
        const next: u32 = switch (move) {
            .left => if (collapse) range.anchor else if (line_mod) lineStart(text, caret) else if (word) prevWord(text, caret) else prevChar(text, caret, ix.codeEditor(id)),
            .right => if (collapse) range.caret else if (line_mod) lineEnd(text, caret, ix.codeEditor(id)) else if (word) nextWord(text, caret) else nextChar(text, caret, ix.codeEditor(id)),
            .up, .down, .page_up, .page_down => if (vertical)
                ix.verticalStep(id, e, caret, &gx, move == .down or move == .page_down, page)
            else if (move == .down) @intCast(text.len) else 0,
            .home => if (multiline and !mods.primary()) lineStart(text, caret) else 0,
            .end => if (multiline and !mods.primary()) lineEnd(text, caret, ix.codeEditor(id)) else @intCast(text.len),
        };
        const fixed = if (mods.shift) anchor else next;
        return .{ .anchor = @min(fixed, next), .caret = @max(fixed, next), .reversed = next < fixed, .goal_x = gx };
    }

    fn rangeBefore(_: void, l: EditState.Selection, r: EditState.Selection) bool {
        return l.anchor < r.anchor or (l.anchor == r.anchor and l.caret < r.caret);
    }

    /// Motion can reorder selections or move several carets onto the same
    /// byte. Keep the newest selection's direction when it joins a group.
    /// Adjacent nonempty ranges remain independently editable.
    fn moveSelections(ix: *Interaction, id: NodeId, e: *EditState, move: Motion, mods: Modifiers) void {
        const vertical = move == .up or move == .down or move == .page_up or move == .page_down;
        if (vertical and !mods.meta and !ix.editorRowsReady(id, e)) return;
        if (ix.visualMarkdown(id)) {
            if (e.composing != null) return;
            const line = mods.lineMotion();
            const word = mods.wordMotion();
            const direction: ?visual_md.Move = switch (move) {
                .left => if (line) .home else if (word) .word_left else .left,
                .right => if (line) .end else if (word) .word_right else .right,
                .home => if (mods.primary()) .start else .home,
                .end => if (mods.primary()) .finish else .end,
                .up => if (line) .start else null,
                .down => if (line) .finish else null,
                .page_up, .page_down => return,
            };
            var scratch = std.heap.ArenaAllocator.init(ix.gpa);
            defer scratch.deinit();
            const projection = visual_md.View.init(scratch.allocator(), e.text.items, false, ix.imageAtoms(id)) catch return;
            if (e.secondary.items.len == 0 and e.anchor == e.caret and !mods.shift and !mods.meta and !mods.ctrl and !mods.alt and
                (move == .left or move == .right or move == .up or move == .down))
            {
                const after = move == .right or move == .down;
                if (e.outside orelse projection.outside(e.caret, after)) |edge| {
                    const outward = edge.after == after;
                    e.caret = if (!outward) edge.inner else if (after) @intCast(e.text.items.len) else 0;
                    e.anchor = e.caret;
                    e.goal_x = null;
                    ix.touchCaret(id);
                    if (outward) e.outside = edge;
                    return;
                }
            }
            const selections = scratch.allocator().alloc(EditState.Selection, e.secondary.items.len + 1) catch return;
            selections[0] = e.primaryRange();
            @memcpy(selections[1..], e.secondary.items);
            for (selections) |*r| {
                var anchor = if (r.reversed) r.caret else r.anchor;
                var caret = if (r.reversed) r.anchor else r.caret;
                if (direction) |dir| {
                    const next = visual_md.moveIn(projection, .{ .anchor = anchor, .caret = caret }, dir, mods.shift);
                    anchor = next.anchor;
                    caret = next.caret;
                    r.goal_x = null;
                } else {
                    const offset = ix.verticalMove(id, e, caret, &r.goal_x, move == .down);
                    caret = @intCast(projection.snapped(offset));
                    if (!mods.shift) anchor = caret;
                }
                r.anchor = @min(anchor, caret);
                r.caret = @max(anchor, caret);
                r.reversed = caret < anchor;
            }
            return ix.applyRanges(id, e, selections, selections[0]);
        }
        const primary = ix.movedRange(id, e, e.primaryRange(), move, mods);
        if (e.secondary.items.len == 0) {
            e.setPrimary(primary);
        } else {
            const ranges = ix.gpa.alloc(EditState.Selection, e.secondary.items.len + 1) catch return;
            defer ix.gpa.free(ranges);
            ranges[0] = primary;
            for (e.secondary.items, ranges[1..]) |r, *dst| dst.* = ix.movedRange(id, e, r, move, mods);
            return ix.applyRanges(id, e, ranges, primary);
        }
        e.whole_word = false;
        ix.touchCaret(id);
    }

    fn applyRanges(ix: *Interaction, id: NodeId, e: *EditState, ranges: []EditState.Selection, primary: EditState.Selection) void {
        std.mem.sort(EditState.Selection, ranges, {}, rangeBefore);
        var count: usize = 0;
        var main: usize = 0;
        for (ranges) |r| {
            const is_main = r.anchor == primary.anchor and r.caret == primary.caret;
            if (count > 0) {
                const prev = &ranges[count - 1];
                if (r.anchor < prev.caret or (r.anchor == prev.caret and (r.caret == r.anchor or prev.anchor == prev.caret))) {
                    prev.caret = @max(prev.caret, r.caret);
                    if (is_main) {
                        main = count - 1;
                        prev.reversed = primary.reversed;
                        prev.goal_x = primary.goal_x;
                    }
                    continue;
                }
            }
            if (is_main) main = count;
            ranges[count] = r;
            count += 1;
        }
        if (e.text.items.len + (count - 1) * @sizeOf(EditState.Selection) > history_limit) return;
        e.secondary.ensureTotalCapacity(ix.gpa, count - 1) catch return;
        e.setPrimary(ranges[main]);
        e.secondary.clearRetainingCapacity();
        e.secondary.appendSliceAssumeCapacity(ranges[0..main]);
        e.secondary.appendSliceAssumeCapacity(ranges[main + 1 .. count]);
        e.whole_word = false;
        ix.touchCaret(id);
    }

    const MultiOp = enum { insert, commit, paste, tab, back, back_word, back_line, delete, delete_word, newline, cut_lines };

    // DOM maxlength counts UTF-16 code units. Document, history and host
    // transfer limits remain byte budgets, independent of the attribute.
    fn maxLength(ix: *Interaction, id: NodeId) ?usize {
        const raw = ix.doc.node(id).getAttr(ix.doc.atoms.maxlength) orelse return null;
        return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
    }

    fn limitInsert(ix: *Interaction, id: NodeId, src: []const u8, sel: [2]u32, insert: []const u8) []const u8 {
        const max = ix.maxLength(id) orelse return insert;
        if (src.len - (sel[1] - sel[0]) + insert.len <= max) return insert;
        var room = max -| utf16Length(src[0..sel[0]]) -| utf16Length(src[sel[1]..]);
        var pos: usize = 0;
        while (pos < insert.len and room != 0) {
            const bytes = std.unicode.utf8ByteSequenceLength(insert[pos]) catch break;
            const units: usize = if (bytes == 4) 2 else 1;
            if (units > room or bytes > insert.len - pos) break;
            pos += bytes;
            room -= units;
        }
        if (insideCRLF(insert, pos) and ix.codeEditor(id)) pos -= 1;
        return insert[0..pos];
    }

    // Structured edits are atomic. A programmatically loaded overlong
    // value can still be shortened without first clearing the whole field.
    fn exceedsMaxLength(ix: *Interaction, id: NodeId, src: []const u8, start: usize, end: usize, insert: []const u8) bool {
        const max = ix.maxLength(id) orelse return false;
        if (src.len - (end - start) + insert.len <= max) return false;
        const added = utf16Length(insert);
        const room = max -| utf16Length(src[0..start]) -| utf16Length(src[end..]);
        return added > room and added > utf16Length(src[start..end]);
    }

    // Construct the result in a single forward pass. Reject the entire
    // operation on size/allocator failure. Overlapping deletions coalesce.
    fn multiEdit(ix: *Interaction, id: NodeId, e: *EditState, op: MultiOp, insert: []const u8) void {
        if (ix.editBlocked(id) or e.composing != null or !ix.multiCursor(id)) return;
        const text = e.text.items;
        if (text.len + e.secondary.items.len * @sizeOf(EditState.Selection) > history_limit or !std.unicode.utf8ValidateSlice(insert)) return;
        const limit = history_limit;
        const ranges = e.orderedRanges(ix.gpa) catch return;
        defer ix.gpa.free(ranges);
        if (ix.visualMarkdown(id)) {
            const action: visual_md.Action = switch (op) {
                .back => .backspace,
                .delete => .delete,
                else => .insert,
            };
            const extend: ?visual_md.Move = switch (op) {
                .back_word => .word_left,
                .delete_word => .word_right,
                .back_line => .home,
                else => null,
            };
            const replacement = if (op == .newline) editorNewline(text) else insert;
            const split = op == .paste and std.mem.countScalar(u8, insert, '\n') + 1 == ranges.len;
            const main = for (ranges, 0..) |r, i| {
                if (r.anchor == e.primaryRange().anchor) break i;
            } else return;
            const result = visual_md.editMany(ix.gpa, text, ranges, action, extend, replacement, split, ix.imageAtoms(id), limit - e.secondary.items.len * @sizeOf(EditState.Selection)) catch return;
            defer ix.gpa.free(result);
            if (ix.exceedsMaxLength(id, text, 0, text.len, result)) return;
            if (std.mem.eql(u8, result, text)) return ix.applyRanges(id, e, ranges, ranges[main]);
            e.text.ensureTotalCapacity(ix.gpa, result.len) catch return;
            const group = ix.beginEdit(e, switch (op) {
                .insert => EditGroup.typed(insert),
                .back => .back,
                .delete => .delete,
                else => .none,
            });
            e.text.clearRetainingCapacity();
            e.text.appendSliceAssumeCapacity(result);
            ix.applyRanges(id, e, ranges, ranges[main]);
            ix.textChanged(id);
            e.group = group;
            var ev = Event{ .type = .input, .target = id, .data = replacement };
            _ = ix.dispatch(&ev);
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ix.gpa);
        const newline = if (op == .newline) editorNewline(text) else "\n";
        var parts = std.mem.splitScalar(u8, insert, '\n');
        const split = op == .paste and std.mem.countScalar(u8, insert, '\n') + 1 == ranges.len;
        const primary = e.primaryRange();
        var main: usize = 0;
        var count: usize = 0;
        var pos: u32 = 0;
        var group: EditGroup = switch (op) {
            .insert => EditGroup.typed(insert),
            .newline => .newline,
            .back => .back,
            .delete => .delete,
            else => .none,
        };
        var deleting_line_break = false;
        for (ranges) |r| {
            var start = r.anchor;
            var end = r.caret;
            if (end > text.len or start > end) return;
            if (start == end) switch (op) {
                .cut_lines => {
                    // Ignore additional carets on a line already consumed.
                    if (start < pos) {
                        if (start == primary.anchor) main = count - 1;
                        continue;
                    }
                    start = lineStart(text, start);
                    end = lineEnd(text, end, true);
                    if (end < text.len) {
                        end = nextChar(text, end, true);
                    } else if (start > pos) {
                        // The final line owns its preceding line break unless
                        // an adjacent line was cut in the same transaction.
                        start = prevChar(text, start, true);
                    }
                },
                .back => start = prevChar(text, start, true),
                .back_word => start = prevWord(text, start),
                .back_line => start = lineStart(text, start),
                .delete => end = nextChar(text, end, true),
                .delete_word => end = nextWord(text, end),
                else => {},
            };
            if ((group == .back or group == .delete) and std.mem.indexOfScalar(u8, text[start..end], '\n') != null)
                deleting_line_break = true;
            if (start > pos) out.appendSlice(ix.gpa, text[pos..start]) catch return;
            if (op == .tab) {
                const line = lineStart(text, start);
                const col = std.unicode.utf8CountCodepoints(text[line..start]) catch return;
                const width = insert.len - col % insert.len;
                out.appendSlice(ix.gpa, insert[0..width]) catch return;
            } else if (op == .newline) {
                const begin = lineStart(text, start);
                var indent = begin;
                while (indent < start and (text[indent] == ' ' or text[indent] == '\t')) indent += 1;
                if (out.items.len + newline.len + indent - begin > limit) return;
                out.appendSlice(ix.gpa, newline) catch return;
                out.appendSlice(ix.gpa, text[begin..indent]) catch return;
            } else {
                const piece = if (split) std.mem.trimEnd(u8, parts.next().?, "\r") else insert;
                if (out.items.len + piece.len > limit) return;
                out.appendSlice(ix.gpa, piece) catch return;
            }
            pos = @max(pos, end);
            const off: u32 = @intCast(out.items.len);
            if (count == 0 or ranges[count - 1].caret != off) {
                ranges[count] = .{ .anchor = off, .caret = off };
                count += 1;
            }
            if (r.anchor == primary.anchor) main = count - 1;
        }
        if (out.items.len + text.len - pos > limit) return;
        out.appendSlice(ix.gpa, text[pos..]) catch return;
        if (out.items.len + (count - 1) * @sizeOf(EditState.Selection) > history_limit) return;
        if (ix.exceedsMaxLength(id, text, 0, text.len, out.items)) return;
        const changed = !std.mem.eql(u8, text, out.items);
        if (changed) {
            if (deleting_line_break) e.group = .none;
            group = ix.beginEdit(e, group);
            std.mem.swap(std.ArrayList(u8), &e.text, &out);
        }
        e.caret = ranges[main].caret;
        e.anchor = e.caret;
        e.clearSecondary();
        e.secondary.appendSliceAssumeCapacity(ranges[0..main]);
        e.secondary.appendSliceAssumeCapacity(ranges[main + 1 .. count]);
        e.goal_x = null;
        if (changed) {
            ix.textChanged(id);
            e.group = group;
            var ev = Event{ .type = .input, .target = id, .data = insert };
            _ = ix.dispatch(&ev);
        } else ix.touchCaret(id);
    }

    fn replaceSelection(ix: *Interaction, id: NodeId, e: *EditState, text: []const u8, undoable: bool) void {
        ix.replaceRange(id, e, e.selection(), text, undoable, .none);
    }

    fn replaceRange(ix: *Interaction, id: NodeId, e: *EditState, range: [2]u32, text: []const u8, undoable: bool, kind: EditGroup) void {
        var raw = range;
        if (undoable and ix.visualMarkdown(id)) {
            // Ordinary typing within a word cannot touch a fence or cell
            // separator. Use the direct insertion path there. Resolve the
            // remaining cases in source coordinates, including empty blocks.
            const pos = e.caret;
            const src = e.text.items;
            const plain = e.anchor == pos and pos > 0 and pos < src.len and
                std.ascii.isAlphanumeric(src[pos - 1]) and std.ascii.isAlphanumeric(src[pos]) and
                text.len == 1 and std.ascii.isAlphanumeric(text[0]);
            if (!plain) {
                _ = ix.visualEdit(id, e, .insert, null, text);
                return;
            }
            e.caret = visual_md.snapWithImages(ix.gpa, src, pos, ix.imageAtoms(id)) catch return;
            e.anchor = e.caret;
            raw = e.selection();
        }
        const len: u32 = @intCast(e.text.items.len);
        const sel = [2]u32{ @min(raw[0], len), @min(raw[1], len) };
        if (sel[0] == sel[1] and text.len == 0) return;
        const insert = ix.limitInsert(id, e.text.items, sel, text);
        if (text.len != 0 and insert.len == 0) return;
        // Crossing a line boundary begins another deletion group. Further
        // deletes in that direction can still join it.
        if ((kind == .back or kind == .delete) and std.mem.indexOfScalar(u8, e.text.items[sel[0]..sel[1]], '\n') != null)
            e.group = .none;
        var group: EditGroup = .none;
        if (undoable and !layout.isPassword(ix.doc, id))
            group = ix.beginEdit(e, if (kind != .none and ix.codeEditor(id)) kind else .none);
        e.clearSecondary();
        e.text.replaceRange(ix.gpa, sel[0], sel[1] - sel[0], insert) catch return;
        e.caret = sel[0] + @as(u32, @intCast(insert.len));
        e.anchor = e.caret;
        e.goal_x = null;
        ix.textChangedAfter(id, sel);
        e.group = group;
        var ev = Event{ .type = .input, .target = id, .data = insert };
        _ = ix.dispatch(&ev);
    }

    pub const SearchCommand = editor_search.Command;
    pub const SearchOptions = editor_search.Options;
    /// Find, select, or replace text in a code editor. The host supplies the
    /// document limit and owns the status buffer. Replace All is a single edit.
    pub fn editorCommand(ix: *Interaction, id: NodeId, cmd: SearchCommand, query: []const u8, replacement: []const u8, exact: bool, limit: usize, buf: []u8) ![]const u8 {
        return ix.editorCommandWithOptions(id, cmd, query, replacement, .{ .exact = exact }, limit, buf);
    }

    fn clearSearchPreview(ix: *Interaction, e: *EditState, keep_selection: bool) void {
        if (e.search_preview and !keep_selection) {
            e.caret = e.anchor;
            e.clearSecondary();
        }
        e.search_preview = false;
        e.search_hits.clearRetainingCapacity();
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    fn captureSearchScope(ix: *Interaction, e: *EditState) !void {
        const ranges = &e.search_scope;
        ranges.clearRetainingCapacity();
        try ranges.ensureTotalCapacity(ix.gpa, e.secondary.items.len + 1);
        for (0..e.secondary.items.len + 1) |i| {
            const selection = if (i == 0) e.primaryRange() else e.secondary.items[i - 1];
            const start = @min(selection.anchor, selection.caret);
            var end = @max(selection.anchor, selection.caret);
            // A drag ending at column one selects up to the preceding EOL.
            if (end > start and e.text.items[end - 1] == '\n') {
                end -= 1;
                if (end > start and e.text.items[end - 1] == '\r') end -= 1;
            }
            if (end > start) ranges.appendAssumeCapacity(.{ .start = start, .end = end });
        }
        if (ranges.items.len == 0) return error.EmptySelection;
        std.mem.sort(editor_search.Scope, ranges.items, {}, editor_search.Scope.before);
        var count: usize = 0;
        for (ranges.items) |range| {
            if (count != 0 and ranges.items[count - 1].end >= range.start) {
                ranges.items[count - 1].end = @max(ranges.items[count - 1].end, range.end);
            } else {
                ranges.items[count] = range;
                count += 1;
            }
        }
        ranges.shrinkRetainingCapacity(count);
    }

    pub fn editorCommandWithOptions(ix: *Interaction, id: NodeId, cmd: SearchCommand, query: []const u8, replacement: []const u8, opts: SearchOptions, limit: usize, buf: []u8) ![]const u8 {
        const find_only = switch (cmd) {
            .preview, .next, .previous, .clear => !opts.selection_only,
            else => false,
        };
        if (!ix.supportsEditorSearch(id, find_only)) return error.NoEditor;
        const e = try ix.editState(id);
        if (e.composing != null) return error.Composing;
        if (cmd == .scope) {
            try ix.captureSearchScope(e);
            return "";
        }
        if (cmd == .clear or (cmd == .preview and query.len == 0)) {
            if (cmd == .clear) e.search_scope.clearRetainingCapacity();
            ix.clearSearchPreview(e, cmd == .clear);
            return "";
        }
        const preview = cmd == .preview or (opts.keep_focus and (cmd == .next or cmd == .previous));
        const sel = e.selection();
        const decorate = cmd == .preview or cmd == .next or cmd == .previous or cmd == .replace;
        var matches = editor_search.Matches{
            .limit = if (decorate) 20_000 else 1 + (history_limit -| e.text.items.len) / @sizeOf(EditState.Selection),
            .decorations = decorate,
        };
        defer matches.ranges.deinit(ix.gpa);
        if (decorate) {
            e.search_hits.clearRetainingCapacity();
            std.mem.swap(std.ArrayList(editor_search.Range), &e.search_hits, &matches.ranges);
        }
        const scopes: []editor_search.Scope = if (opts.selection_only) e.search_scope.items else &.{};
        var scratch = std.heap.ArenaAllocator.init(ix.gpa);
        defer scratch.deinit();
        const projected = if (ix.visualMarkdown(id)) try visual_md.SearchText.init(scratch.allocator(), e.text.items, ix.imageAtoms(id)) else null;
        const text = if (projected) |p| p.text else e.text.items;
        const start = if (projected) |p| p.toVisible(sel[0]) else sel[0];
        const end = if (projected) |p| p.toVisible(sel[1]) else sel[1];
        var result = editor_search.runScoped(ix.gpa, text, start, end, cmd, query, replacement, opts, @min(limit, history_limit), if (cmd == .select_all or decorate) &matches else null, scopes) catch |err| {
            if (decorate) ix.clearSearchPreview(e, !preview);
            return err;
        };
        if (projected) |p| {
            result.anchor = p.toSource(result.anchor, false);
            result.caret = p.toSource(result.caret, true);
            for (matches.ranges.items) |*hit| {
                hit.anchor = p.toSource(hit.anchor, false);
                hit.caret = p.toSource(hit.caret, true);
            }
            e.outside = null;
        }
        if (decorate and result.output == null) std.mem.swap(std.ArrayList(editor_search.Range), &e.search_hits, &matches.ranges);
        if (result.output) |out| {
            var edited: std.ArrayList(u8) = .fromOwnedSlice(out);
            defer edited.deinit(ix.gpa);
            if (ix.editBlocked(id)) return error.ReadOnly;
            if (e.text.items.len > history_limit or ix.exceedsMaxLength(id, e.text.items, 0, e.text.items.len, out)) return error.EditTooLarge;
            if (!std.mem.eql(u8, e.text.items, out)) {
                ix.pushUndo(e);
                // The search already produced an owned replacement. Adopt
                // it directly instead of copying another document buffer.
                std.mem.swap(std.ArrayList(u8), &e.text, &edited);
                e.clearSecondary();
                e.anchor = @intCast(result.anchor);
                e.caret = @intCast(result.caret);
                e.goal_x = null;
                // Unrelated edits invalidate captured ranges. Only this
                // atomic replacement has exact per-range deltas to restore.
                var offset: i64 = 0;
                for (scopes) |*range| {
                    range.start = @intCast(range.start + offset);
                    offset += range.delta;
                    range.end = @intCast(range.end + offset);
                }
                e.search_scope.items.len = 0;
                ix.textChanged(id);
                e.search_scope.items.len = scopes.len;
                _ = ix.fire(.input, id);
            }
        }
        if (result.count == 0 and cmd != .go) {
            ix.clearSearchPreview(e, !preview);
            return "No matches";
        }
        if (ix.doc.get(id) == null) return error.NoEditor;
        const active = try ix.editState(id);
        if (result.caret <= active.text.items.len and result.anchor <= active.text.items.len) {
            if (cmd == .select_all) try active.secondary.ensureTotalCapacity(ix.gpa, matches.ranges.items.len - 1);
            if (!decorate) active.search_hits.clearRetainingCapacity();
            active.clearSecondary();
            active.anchor = @intCast(result.anchor);
            active.caret = @intCast(result.caret);
            active.goal_x = null;
            active.whole_word = opts.whole_word;
            if (cmd == .select_all) {
                for (matches.ranges.items) |hit| {
                    if (hit.anchor == result.anchor) continue;
                    active.secondary.appendAssumeCapacity(.{ .anchor = hit.anchor, .caret = hit.caret });
                }
            }
            if (preview) {
                active.dropSuggestion(ix.gpa);
                active.search_preview = true;
                ix.requestEditorCenter(id, active);
                return result.label(buf);
            }
            active.reveal_after_layout = true;
            ix.focus(id, true);
            if (ix.doc.focused == id) ix.touchCaret(id);
        }
        return if (cmd == .go) "" else result.label(buf);
    }

    // Keep the same position in the token stream through whitespace changes.
    fn formattedPosition(before: []const u8, after: []const u8, pos: u32) u32 {
        var cursor: usize = 0;
        for (before[0..@min(pos, before.len)]) |byte| {
            if (std.ascii.isWhitespace(byte)) continue;
            while (cursor < after.len and std.ascii.isWhitespace(after[cursor])) cursor += 1;
            if (cursor == after.len) break;
            cursor += 1;
        }
        while (cursor < after.len and (after[cursor] & 0xc0) == 0x80) cursor += 1;
        if (pos < before.len and !std.ascii.isWhitespace(before[pos])) {
            while (cursor < after.len and std.ascii.isWhitespace(after[cursor])) cursor += 1;
        }
        return @intCast(cursor);
    }

    /// UTF-8 byte offsets with exclusive ends and LSP severities (1–4).
    /// Resolve overlaps once per publication, leaving sorted paint spans.
    pub fn setEditorDiagnostics(ix: *Interaction, id: NodeId, expected: []const u8, ranges: []const u32) !void {
        if (ix.doc.get(id) == null or !ix.codeEditor(id)) return error.NoEditor;
        const e = try ix.editState(id);
        if (!std.mem.eql(u8, e.text.items, expected)) return error.StaleDocument;
        if (ranges.len % 3 != 0 or ranges.len > 4096 * 3) return error.InvalidDiagnostic;
        const Edge = struct {
            offset: u32,
            kind: u8,
            delta: i16,
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.offset < y.offset;
            }
        };
        const edges = try ix.gpa.alloc(Edge, ranges.len / 3 * 2);
        defer ix.gpa.free(edges);
        var i: usize = 0;
        while (i < ranges.len) : (i += 3) {
            var start = ranges[i];
            var end = ranges[i + 1];
            const kind = ranges[i + 2];
            if (start > end or end > expected.len or kind < 1 or kind > 4 or utf8Floor(expected, start) != start or utf8Floor(expected, end) != end) return error.InvalidDiagnostic;
            // A missing token often has an empty range at the end of a line.
            if (start == end) {
                if (end < expected.len and expected[end] != '\n' and expected[end] != '\r') {
                    end += 1;
                    while (end < expected.len and (expected[end] & 0xc0) == 0x80) end += 1;
                } else if (start > 0 and expected[start - 1] != '\n') start = @intCast(utf8Floor(expected, start - 1));
            }
            edges[i / 3 * 2] = .{ .offset = start, .kind = @intCast(kind - 1), .delta = 1 };
            edges[i / 3 * 2 + 1] = .{ .offset = end, .kind = @intCast(kind - 1), .delta = -1 };
        }
        std.mem.sort(Edge, edges, {}, Edge.before);
        try e.diagnostics.ensureTotalCapacity(ix.gpa, edges.len);
        e.diagnostics.clearRetainingCapacity();
        var active = [_]i16{ 0, 0, 0, 0 };
        var prev: u32 = 0;
        for (edges) |edge| {
            if (prev < edge.offset) for (active, 0..) |count, k| {
                if (count <= 0) continue;
                e.diagnostics.appendAssumeCapacity(.{ .start = prev, .end = edge.offset, .kind = @intCast(k) });
                break;
            };
            active[edge.kind] += edge.delta;
            prev = edge.offset;
        }
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    /// Apply one undoable formatter response without focusing a background tab.
    pub fn applyEditorFormat(ix: *Interaction, id: NodeId, expected: []const u8, formatted: []const u8, limit: usize) !void {
        try ix.applyEditorEdit(id, expected, formatted, null, limit);
    }

    /// Preview an insertion at a collapsed UTF-8 byte caret, without changing
    /// document layout, input events, selection, or history. Stale responses
    /// must not evict a newer preview. An empty insertion explicitly clears it.
    pub fn setEditorSuggestion(ix: *Interaction, id: NodeId, expected: []const u8, caret: usize, insert: []const u8) !void {
        if (insert.len == 0) return ix.clearEditorSuggestion(id);
        if (ix.doc.get(id) == null) return error.NoEditor;
        if (!ix.codeEditor(id) or ix.editBlocked(id)) return error.ReadOnly;
        const e = try ix.editState(id);
        if (e.composing != null) return error.Composing;
        if (ix.doc.focused != id or e.styled or e.secondary.items.len != 0 or e.anchor != caret or e.caret != caret or
            !std.mem.eql(u8, expected, e.text.items)) return error.StaleDocument;
        if (caret > expected.len or (caret < expected.len and expected[caret] & 0xc0 == 0x80)) return error.InvalidCaret;
        if (insert.len > history_limit -| expected.len) return error.EditTooLarge;
        if (!std.unicode.utf8ValidateSlice(insert)) return error.InvalidUtf8;
        if (ix.exceedsMaxLength(id, expected, caret, caret, insert)) return error.EditTooLarge;
        if (e.suggestion_at == caret and std.mem.eql(u8, e.suggestion, insert)) return;
        const owned = try ix.gpa.dupe(u8, insert);
        e.dropSuggestion(ix.gpa);
        e.suggestion = owned;
        e.suggestion_at = e.caret;
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    pub fn clearEditorSuggestion(ix: *Interaction, id: NodeId) void {
        const e = ix.edits.get(id) orelse return;
        if (e.suggestion.len == 0) return;
        e.dropSuggestion(ix.gpa);
        ix.doc.needs_paint = true;
        ix.requestFrame();
    }

    pub fn hasEditorSuggestion(ix: *Interaction, id: NodeId) bool {
        const e = ix.edits.get(id) orelse return false;
        return e.suggestion.len > 0 and e.suggestion_at == e.caret and e.anchor == e.caret and e.secondary.items.len == 0 and
            !e.styled and e.composing == null and ix.doc.focused == id and !ix.editBlocked(id) and ix.codeEditor(id);
    }

    /// Hosts choose the accept key. Commit through the editor's normal
    /// completion path so the entire insertion is one undoable input.
    pub fn acceptEditorSuggestion(ix: *Interaction, id: NodeId, limit: usize) !bool {
        if (!ix.hasEditorSuggestion(id)) return false;
        const e = ix.edits.get(id).?;
        const src = e.text.items;
        if (e.suggestion.len > limit -| src.len) return error.EditTooLarge;
        const replacement = try std.mem.concat(ix.gpa, u8, &.{ src[0..e.caret], e.suggestion, src[e.caret..] });
        defer ix.gpa.free(replacement);
        try ix.applyEditorCompletion(id, src, replacement, e.caret + e.suggestion.len, limit);
        return true;
    }

    /// Commit the completion and its additional edits as one undo step.
    /// caret is a UTF-8 byte offset in the replacement document.
    pub fn applyEditorCompletion(ix: *Interaction, id: NodeId, expected: []const u8, replacement: []const u8, caret: usize, limit: usize) !void {
        try ix.applyEditorEdit(id, expected, replacement, caret, limit);
    }

    fn applyEditorEdit(ix: *Interaction, id: NodeId, expected: []const u8, replacement: []const u8, cursor: ?usize, limit: usize) !void {
        if (ix.doc.get(id) == null) return error.NoEditor;
        // Format-on-save operates on the whole source buffer in either
        // presentation. Only caret-based code operations require raw mode.
        if (!ix.codeField(id) or (cursor != null and ix.visualMarkdown(id)) or ix.editBlocked(id)) return error.ReadOnly;
        const e = try ix.editState(id);
        if (e.composing != null) return error.Composing;
        if (!std.mem.eql(u8, e.text.items, expected)) return error.StaleDocument;
        const changed = !std.mem.eql(u8, expected, replacement);
        if (!changed and cursor == null) return;
        if (expected.len > history_limit or replacement.len > @min(limit, history_limit)) return error.EditTooLarge;
        if (!std.unicode.utf8ValidateSlice(replacement)) return error.InvalidUtf8;
        if (ix.exceedsMaxLength(id, expected, 0, expected.len, replacement)) return error.EditTooLarge;
        if (cursor) |offset| {
            if (offset > replacement.len or (offset < replacement.len and replacement[offset] & 0xc0 == 0x80)) return error.InvalidCaret;
            if (!changed) {
                e.clearSecondary();
                e.anchor = @intCast(offset);
                e.caret = @intCast(offset);
                e.goal_x = null;
                if (ix.doc.focused == id) ix.touchCaret(id);
                return;
            }
        }
        const anchor: u32 = if (cursor) |pos| @intCast(pos) else formattedPosition(expected, replacement, e.anchor);
        const caret: u32 = if (cursor) |pos| @intCast(pos) else formattedPosition(expected, replacement, e.caret);
        try e.text.ensureTotalCapacity(ix.gpa, replacement.len);
        ix.pushUndo(e);
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(replacement);
        e.clearSecondary();
        e.anchor = anchor;
        e.caret = caret;
        e.goal_x = null;
        e.reveal_after_layout = true;
        ix.textChanged(id);
        _ = ix.fire(.input, id);
    }

    // Rich text can opt in to multi-cursor editing without also enabling
    // raw line transformations, completions, indentation or line comments.
    fn multiCursor(ix: *const Interaction, id: NodeId) bool {
        return ix.codeEditor(id) or (ix.doc.node(id).tag == ix.doc.atoms.textarea and ix.doc.getAttribute(id, "data-multi-cursor") != null);
    }

    fn codeEditor(ix: *const Interaction, id: NodeId) bool {
        // Raw code-editor edits (line commands, auto-indent)
        // cannot safely operate on hidden Markdown delimiter ranges.
        return ix.codeField(id) and !ix.visualMarkdown(id);
    }

    fn codeField(ix: *const Interaction, id: NodeId) bool {
        return ix.doc.node(id).tag == ix.doc.atoms.textarea and ix.doc.getAttribute(id, "data-code-editor") != null;
    }

    fn copySpacers(ix: *Interaction, id: NodeId) ?[]const u8 {
        if (!ix.doc.node(id).hasAttr(ix.doc.atoms.readonly) or !ix.codeEditor(id)) return null;
        return ix.doc.getAttribute(id, "data-copy-omit");
    }

    // A clipboard gesture on a code editor with no selections copies the
    // current lines. Keep this separate from selection inspection: an empty
    // selection is still empty for search, drag, accessibility and snapshots.
    pub fn clipboardLines(ix: *Interaction, id: NodeId, a: Allocator) ![]u8 {
        if (id == null_id or id != ix.doc.focused or ix.editBlocked(id) or !ix.codeEditor(id) or
            ix.markdownEnabled(id) or ix.doc.getAttribute(id, "data-private") != null or
            layout.isPassword(ix.doc, id)) return &.{};
        const e = try ix.editState(id);
        if (e.composing != null or e.styled or e.caret != e.anchor) return &.{};
        for (e.secondary.items) |r| if (r.anchor != r.caret) return &.{};
        const ranges = try e.orderedRanges(a);
        defer a.free(ranges);
        const text = e.text.items;
        const newline = editorNewline(text);
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(a);
        var previous_end: ?u32 = null;
        for (ranges) |r| {
            if (r.caret > text.len) return &.{};
            if (previous_end) |end| if (r.caret <= end) continue;
            const start = lineStart(text, r.caret);
            const end = lineEnd(text, r.caret, true);
            try result.appendSlice(a, text[start..end]);
            try result.appendSlice(a, newline);
            previous_end = end;
        }
        return result.toOwnedSlice(a);
    }

    pub fn copySelectionBytes(ix: *Interaction, id: NodeId, a: Allocator) ![]u8 {
        const doc = ix.doc;
        if (doc.get(id) == null or !layout.isTextInput(doc, id) or layout.isPassword(doc, id) or doc.getAttribute(id, "data-private") != null) return &.{};
        const e = try ix.editState(id);
        if (ix.visualMarkdown(id)) {
            const ranges = try e.orderedRanges(a);
            defer a.free(ranges);
            return visual_md.copyRanges(a, e.text.items, ranges, ix.imageAtoms(id));
        }
        return e.copyWithSpacers(a, ix.copySpacers(id));
    }

    /// Process selected lines once, including when several matches share a line.
    fn multiIndent(ix: *Interaction, id: NodeId, e: *EditState, size: u32, dedent: bool) void {
        const text = e.text.items;
        if (text.len + e.secondary.items.len * @sizeOf(EditState.Selection) > history_limit) return;
        const ranges = e.orderedRanges(ix.gpa) catch return;
        defer ix.gpa.free(ranges);
        const primary = e.primaryRange();
        const original = ix.gpa.dupe(EditState.Selection, ranges) catch return;
        defer ix.gpa.free(original);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ix.gpa);
        var start: usize = 0;
        var active: usize = 0;
        while (start <= text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            while (active < original.len and original[active].caret < start) active += 1;
            const first = active + @as(usize, @intFromBool(active < original.len and original[active].caret == start and original[active].anchor < start));
            const line_begin = out.items.len;
            var skip: usize = 0;
            if (first < original.len and original[first].anchor <= end) {
                if (dedent) {
                    if (start < end and text[start] == '\t') skip = 1 else {
                        while (skip < size and start + skip < end and text[start + skip] == ' ') skip += 1;
                    }
                } else out.appendSlice(ix.gpa, "        "[0..size]) catch return;
            }
            for (original[active..], ranges[active..]) |r, *new| {
                if (r.anchor > end) break;
                if (r.anchor >= start) new.anchor = @intCast(out.items.len + (r.anchor - start -| skip));
                if (r.caret <= end) new.caret = if (r.caret == start and r.anchor < start) @intCast(line_begin) else @intCast(out.items.len + (r.caret - start -| skip));
            }
            const next = end + @as(usize, @intFromBool(end < text.len));
            out.appendSlice(ix.gpa, text[start + skip .. next]) catch return;
            if (out.items.len > history_limit) return;
            if (end == text.len) break;
            start = next;
        }
        if (std.mem.eql(u8, text, out.items) or out.items.len + e.secondary.items.len * @sizeOf(EditState.Selection) > history_limit) return;
        if (ix.exceedsMaxLength(id, text, 0, text.len, out.items)) return;
        ix.pushUndo(e);
        std.mem.swap(std.ArrayList(u8), &e.text, &out);
        e.clearSecondary();
        for (ranges, original) |r, prev| {
            if (prev.anchor == primary.anchor) {
                e.setPrimary(r);
            }
        }
        for (ranges, original) |r, prev| {
            if (prev.anchor == primary.anchor or (r.anchor == e.primaryRange().anchor and r.caret == e.primaryRange().caret)) continue;
            if (e.secondary.getLastOrNull()) |last| if (r.anchor == last.anchor and r.caret == last.caret) continue;
            var reset = r;
            reset.goal_x = null;
            e.secondary.appendAssumeCapacity(reset);
        }
        e.goal_x = null;
        ix.textChanged(id);
        _ = ix.fire(.input, id);
    }

    // Expand Line Selection includes the line at a range's end. Delete Line
    // excludes an end at column one, and combines adjacent blocks before
    // deleting so a final block also removes its preceding newline.
    fn wholeLines(ix: *Interaction, id: NodeId, e: *EditState, remove: bool) void {
        if (e.composing != null or e.styled or ix.markdownEnabled(id) or (remove and ix.editBlocked(id))) return;
        const text = e.text.items;
        if (text.len == 0 or text.len + e.secondary.items.len * @sizeOf(EditState.Selection) > history_limit) return;
        const ranges = e.orderedRanges(ix.gpa) catch return;
        defer ix.gpa.free(ranges);
        const primary = e.primaryRange();
        var count: usize = 0;
        var main: usize = 0;
        var column: usize = 0;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ix.gpa);
        var pos: u32 = 0;
        var i: usize = 0;
        while (i < ranges.len) {
            const first = ranges[i];
            const start = lineStart(text, first.anchor);
            if (remove) {
                const caret = if (first.reversed) first.anchor else first.caret;
                column = utf16Length(text[lineStart(text, caret)..caret]);
            }
            var end = start;
            var final = false;
            while (true) {
                const r = ranges[i];
                if (r.anchor == primary.anchor) main = count;
                const excludes_next = remove and r.caret > r.anchor and text[r.caret - 1] == '\n';
                if (excludes_next) {
                    end = @max(end, r.caret);
                } else if (r.caret >= end) {
                    const stop = lineEnd(text, r.caret, true);
                    final = stop == text.len;
                    end = nextChar(text, stop, true);
                }
                i += 1;
                if (i == ranges.len) break;
                const next = ranges[i].anchor;
                if (remove) {
                    if (next > end and lineStart(text, next) > end) break;
                } else if (next >= end) break;
            }
            if (remove) {
                const from = if (final and start > pos) prevChar(text, start, true) else start;
                out.appendSlice(ix.gpa, text[pos..from]) catch return;
                const target = if (final) lineStart(text, from) else end;
                const stop = if (final) from else lineEnd(text, target, true);
                var cursor = target;
                while (cursor < stop and column > 0) {
                    const units: usize = if (text[cursor] >= 0xf0) 2 else 1;
                    if (column < units) break;
                    column -= units;
                    cursor = nextChar(text, cursor, true);
                }
                const dest: u32 = @intCast(if (final)
                    out.items.len - (from - cursor)
                else
                    out.items.len + (cursor - target));
                ranges[count] = .{ .anchor = dest, .caret = dest };
                pos = end;
            } else ranges[count] = .{ .anchor = start, .caret = end };
            count += 1;
        }
        if (remove) {
            out.appendSlice(ix.gpa, text[pos..]) catch return;
            ix.pushUndo(e);
            std.mem.swap(std.ArrayList(u8), &e.text, &out);
        }
        e.group = .none;
        ix.applyRanges(id, e, ranges[0..count], ranges[main]);
        if (remove) {
            ix.textChanged(id);
            _ = ix.fire(.input, id);
        }
    }

    /// Line transforms work on sorted byte offsets. Keep the user's selection
    /// direction and the identity of the primary cursor across the rewrite.
    fn lineCommand(ix: *Interaction, id: NodeId, e: *EditState, comptime comment: bool, down: bool, duplicate: bool) void {
        if (ix.editBlocked(id) or e.composing != null or e.styled or ix.markdownEnabled(id)) return;
        const transform = if (comment) @import("code_comments.zig") else @import("code_lines.zig");
        const cost = e.secondary.items.len * @sizeOf(EditState.Selection);
        if (e.text.items.len + cost > history_limit) return;
        const selections = e.orderedRanges(ix.gpa) catch return;
        defer ix.gpa.free(selections);
        const offsets = ix.gpa.alloc(transform.Range, selections.len) catch return;
        defer ix.gpa.free(offsets);
        var main: usize = 0;
        const primary = e.primaryRange();
        for (selections, offsets, 0..) |r, *dst, i| {
            if (r.anchor == primary.anchor and r.caret == primary.caret) main = i;
            dst.* = .{ .anchor = r.anchor, .caret = r.caret };
        }
        const text = e.text.items;
        const result = (if (comment)
            transform.transform(ix.gpa, text, offsets, ix.doc.getAttribute(id, "data-language") orelse "")
        else
            transform.transform(ix.gpa, text, offsets, down, duplicate)) catch return;
        const next = result orelse return;
        defer ix.gpa.free(next);
        if (next.len + cost > history_limit) return;
        if (ix.exceedsMaxLength(id, text, 0, text.len, next)) return;
        for (selections, offsets) |*r, new| {
            if (new.anchor > new.caret or new.caret > next.len) return;
            r.anchor = new.anchor;
            r.caret = new.caret;
            r.goal_x = null;
        }
        const changed = !std.mem.eql(u8, text, next);
        if (changed) {
            e.text.ensureTotalCapacity(ix.gpa, next.len) catch return;
            ix.pushUndo(e);
            e.text.clearRetainingCapacity();
            e.text.appendSliceAssumeCapacity(next);
        }
        ix.applyRanges(id, e, selections, selections[main]);
        if (changed) {
            ix.textChanged(id);
            _ = ix.fire(.input, id);
        }
    }

    fn indentCode(ix: *Interaction, id: NodeId, e: *EditState, dedent: bool) void {
        const raw = ix.doc.getAttribute(id, "data-indent-size") orelse "2";
        const size = std.math.clamp(std.fmt.parseInt(u32, raw, 10) catch 2, 1, 8);
        if (e.secondary.items.len > 0) {
            if (!dedent and e.anchor == e.caret) {
                for (e.secondary.items) |r| {
                    if (r.anchor != r.caret) break;
                } else return ix.multiEdit(id, e, .tab, "        "[0..size]);
            }
            return ix.multiIndent(id, e, size, dedent);
        }
        const edit = (@import("code_edit.zig").indent(ix.gpa, e.text.items, e.anchor, e.caret, size, dedent) catch return) orelse return;
        defer ix.gpa.free(edit.replacement);
        if (ix.exceedsMaxLength(id, e.text.items, edit.start, edit.end, edit.replacement)) return;
        ix.pushUndo(e);
        e.text.replaceRange(ix.gpa, edit.start, edit.end - edit.start, edit.replacement) catch return;
        e.clearSecondary();
        e.anchor = edit.anchor;
        e.caret = edit.caret;
        e.goal_x = null;
        ix.textChanged(id);
        _ = ix.fire(.input, id);
    }

    // Toggling between raw and visual mode must retain the same selection.
    fn markdownField(ix: *Interaction, id: NodeId) bool {
        const n = ix.doc.get(id) orelse return false;
        return n.tag == ix.doc.atoms.textarea and ix.doc.getAttribute(id, "markdown") != null;
    }

    fn visualMarkdown(ix: *const Interaction, id: NodeId) bool {
        return ix.doc.node(id).tag == ix.doc.atoms.textarea and std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "markdown") orelse "", "visual");
    }

    /// Map visible selections back to Markdown before mutating the document.
    /// Capture the actual caret (not a synthesized deletion range) for undo.
    fn visualEdit(ix: *Interaction, id: NodeId, e: *EditState, action: visual_md.Action, extend: ?visual_md.Move, insert: []const u8) bool {
        if (ix.editBlocked(id) or e.composing != null) return false;
        const src = e.text.items;
        if (e.outside) |edge| {
            if (e.anchor != e.caret or e.caret != (if (edge.after) src.len else 0) or src.len == 0) {
                e.outside = null;
            } else if ((edge.after and action == .delete) or (!edge.after and action == .backspace)) {
                // Backspace inside a heading removes its prefix. At the
                // outside stop there is no preceding character to remove.
                return false;
            }
        }
        var range = visual_md.Range{ .anchor = e.anchor, .caret = e.caret, .images = ix.imageAtoms(id) };
        if (extend) |direction| {
            if (e.anchor == e.caret) {
                range = visual_md.move(ix.gpa, src, range, direction, true) catch return false;
                if (range.anchor == range.caret) return false;
            }
        }
        const result = if (e.outside != null and action == .insert and insert.len != 0 and range.anchor == range.caret)
            e.outside.?.insert(ix.gpa, src, insert, editorNewline(src)) catch return false
        else
            (visual_md.edit(ix.gpa, src, range, if (extend != null) .insert else action, insert) catch return false) orelse return false;
        defer ix.gpa.free(result.text);
        if (result.caret > result.text.len) return false;
        if (std.mem.eql(u8, src, result.text)) {
            // Pasting a copy over its original is still a new occurrence.
            // A host echo through setValue, by contrast, is not an edit.
            if (e.images) |images| {
                if (insert.len > 0 and range.anchor != range.caret) {
                    const lo = @min(range.anchor, range.caret);
                    const hi = @max(range.anchor, range.caret);
                    for (images.entries) |entry| {
                        if (entry.id == 0 or entry.source.start >= hi or entry.source.end <= lo) continue;
                        images.changed(src.len, .{ lo, hi });
                        ix.doc.markLayoutDirty(id);
                        break;
                    }
                }
            }
            e.anchor = result.caret;
            e.caret = result.caret;
            e.goal_x = null;
            ix.touchCaret(id);
            return true;
        }
        if (ix.exceedsMaxLength(id, src, 0, src.len, result.text)) return false;
        const change = imageChange(e, .{ @min(range.caret, range.anchor), @max(range.caret, range.anchor) }, result.text, .{ result.caret, result.caret });
        e.text.ensureTotalCapacity(ix.gpa, result.text.len) catch return false;
        ix.pushUndo(e);
        e.clearSecondary();
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(result.text);
        e.caret = result.caret;
        e.anchor = result.caret;
        e.goal_x = null;
        ix.textChangedAfter(id, change);
        var ev = Event{ .type = .input, .target = id, .data = insert };
        _ = ix.dispatch(&ev);
        return true;
    }

    fn imageAtoms(ix: *Interaction, id: NodeId) bool {
        const n = ix.doc.get(id) orelse return false;
        return n.tag == ix.doc.atoms.textarea and ix.doc.getAttribute(id, "data-markdown-images") != null and
            ix.visualMarkdown(id) and !layout.isPassword(ix.doc, id) and ix.doc.getAttribute(id, "data-private") == null;
    }

    pub fn imageAttributesChanged(ix: *Interaction, id: NodeId) void {
        const e = ix.edits.get(id) orelse return;
        if (e.images != null and !ix.imageAtoms(id)) e.discardImages(ix.gpa);
    }

    // Find the actual replaced range, bounded by both selections. A
    // backspace and a forward delete between identical tokens remove
    // different occurrences even though they yield exactly the same bytes.
    fn imageChange(e: *EditState, before: [2]u32, text: []const u8, after: [2]u32) ?[2]u32 {
        const images = e.images orelse return null;
        if (images.entries.len == 0) return null;
        const old = e.text.items;
        const first = @min(old.len, text.len, before[0], after[0]);
        const prefix = std.mem.indexOfDiff(u8, old[0..first], text[0..first]) orelse first;
        const max_suffix = @min(old.len -| before[1], text.len -| after[1]);
        var suffix: usize = 0;
        while (suffix < max_suffix and old[old.len - suffix - 1] == text[text.len - suffix - 1]) suffix += 1;
        return .{ @intCast(prefix), @intCast(old.len - suffix) };
    }

    /// Borrowed until the next UI mutation. A null parse requests the
    /// current buffer synchronously, including edits awaiting layout.
    pub fn markdownImages(ix: *Interaction, id: NodeId, parsed: ?[]const @import("markdown.zig").Image) []const md_image.Entry {
        if (!ix.imageAtoms(id)) return &.{};
        if (parsed) |spans| if (spans.len == 0 and !ix.edits.contains(id)) return &.{};
        const e = ix.editState(id) catch return &.{};
        if (e.images == null) {
            const state = ix.gpa.create(md_image.State) catch return &.{};
            state.* = md_image.State.init(ix.gpa);
            e.images = state;
        }
        const state = e.images.?;
        state.sync(ix.gpa, e.text.items, parsed, &ix.next_image_id) catch return &.{};
        return state.entries;
    }

    fn markdownEnabled(ix: *Interaction, id: NodeId) bool {
        const n = ix.doc.get(id) orelse return false;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.readonly) or n.hasAttr(ix.doc.atoms.disabled)) return false;
        const attr = ix.doc.getAttribute(id, "markdown") orelse return false;
        return !std.ascii.eqlIgnoreCase(attr, "false") and !std.mem.eql(u8, attr, "0");
    }

    pub fn markdownInTable(ix: *Interaction, id: NodeId) bool {
        if (!ix.markdownEnabled(id)) return false;
        const e = ix.edits.get(id) orelse return false;
        if (e.table_context) |cached| if (cached.caret == e.caret) return cached.active;
        const active = @import("markdown_blocks.zig").inTable(e.text.items, e.caret);
        e.table_context = .{ .caret = e.caret, .active = active };
        return active;
    }

    /// Return the destination at the current selection. The caller owns
    /// the scratch arena, and chooses which (if any) URLs to navigate.
    pub fn markdownCurrentLink(ix: *Interaction, id: NodeId, a: std.mem.Allocator) ![]const u8 {
        if (!ix.markdownEnabled(id)) return error.InvalidLinkSelection;
        const e = try ix.editState(id);
        if (e.composing != null or e.text.items.len > history_limit) return error.InvalidLinkSelection;
        return @import("markdown_link.zig").current(a, e.text.items, e.anchor, e.caret);
    }

    pub fn markdownSetLink(ix: *Interaction, id: NodeId, href: []const u8) bool {
        if (!ix.markdownEnabled(id) or ix.editBlocked(id) or href.len > 1024 or !std.unicode.utf8ValidateSlice(href)) return false;
        const e = ix.editState(id) catch return false;
        if (e.composing != null or e.text.items.len > history_limit) return false;
        var scratch = std.heap.ArenaAllocator.init(ix.gpa);
        defer scratch.deinit();
        const edit = @import("markdown_link.zig").apply(scratch.allocator(), e.text.items, e.anchor, e.caret, href) catch return false;
        if (edit.text.len > history_limit or edit.anchor > edit.text.len or edit.caret > edit.text.len) return false;
        if (ix.exceedsMaxLength(id, e.text.items, 0, e.text.items.len, edit.text)) return false;
        if (std.mem.eql(u8, e.text.items, edit.text)) return true;
        const change = imageChange(e, e.selection(), edit.text, .{ @min(edit.caret, edit.anchor), @max(edit.caret, edit.anchor) });
        e.text.ensureTotalCapacity(ix.gpa, edit.text.len) catch return false;
        ix.pushUndo(e);
        e.clearSecondary();
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(edit.text);
        e.anchor = edit.anchor;
        e.caret = edit.caret;
        e.goal_x = null;
        e.reveal_after_layout = true;
        ix.textChangedAfter(id, change);
        _ = ix.fire(.input, id);
        return true;
    }

    /// Apply one undoable formatting operation to a Markdown field. A toolbar
    /// can temporarily own focus. Restore the field without selecting all.
    pub fn markdownCommand(ix: *Interaction, id: NodeId, name: []const u8) bool {
        const md = @import("markdown_commands.zig");
        const cmd = std.meta.stringToEnum(md.Command, name) orelse return false;
        if (!ix.markdownEnabled(id)) return false;
        if (ix.doc.focused != id) ix.focus(id, false);
        if (ix.doc.focused != id or !ix.markdownEnabled(id)) return false;
        const e = ix.editState(id) catch return false;
        if (e.composing != null or e.text.items.len > history_limit) return false;
        if (cmd == .undo or cmd == .redo) {
            const from = if (cmd == .undo) &e.undo else &e.redo;
            if (from.items.len == 0) return false;
            ix.restore(id, e, from, if (cmd == .undo) &e.redo else &e.undo);
            return true;
        }
        const edit = md.format(ix.gpa, e.text.items, e.anchor, e.caret, cmd) catch return false;
        defer ix.gpa.free(edit.replacement);
        const size = e.text.items.len - (edit.end - edit.start) + edit.replacement.len;
        if (size > history_limit) return false;
        if (ix.exceedsMaxLength(id, e.text.items, edit.start, edit.end, edit.replacement)) return false;
        e.text.ensureTotalCapacity(ix.gpa, size) catch return false;
        ix.pushUndo(e);
        e.text.replaceRangeAssumeCapacity(edit.start, edit.end - edit.start, edit.replacement);
        e.clearSecondary();
        e.anchor = edit.anchor;
        e.caret = edit.caret;
        e.goal_x = null;
        e.reveal_after_layout = true;
        ix.textChangedAfter(id, .{ @intCast(edit.start), @intCast(edit.end) });
        _ = ix.fire(.input, id);
        return true;
    }

    fn editKey(ix: *Interaction, id: NodeId, key: []const u8, mods: Modifiers) void {
        const e = ix.editState(id) catch return;
        const doc = ix.doc;
        const multiline = doc.node(id).tag == doc.atoms.textarea;
        const readonly = doc.node(id).hasAttr(doc.atoms.readonly);
        const text = e.text.items;
        const word = mods.wordMotion();
        const line_mod = mods.lineMotion();
        if (mods.primary() and !mods.alt and !mods.shift and eqKey(key, "/") and ix.codeEditor(id)) {
            return ix.lineCommand(id, e, true, false, false);
        }
        const linux = @import("builtin").os.tag == .linux or mods.linux_shortcuts;
        const move_line = mods.alt and !mods.shift and !mods.ctrl and !mods.meta;
        const copy_line = mods.alt and mods.shift and !mods.meta and mods.ctrl == linux;
        if ((move_line or copy_line) and (eqKey(key, "ArrowUp") or eqKey(key, "ArrowDown")) and ix.codeEditor(id)) {
            return ix.lineCommand(id, e, false, eqKey(key, "ArrowDown"), copy_line);
        }
        const add_cursor = (mods.primary() and mods.alt and !mods.shift) or (linux and mods.shift and (mods.alt != mods.ctrl));
        if (add_cursor and ix.multiCursor(id) and (eqKey(key, "ArrowUp") or eqKey(key, "ArrowDown"))) {
            ix.addVerticalCaret(id, e, eqKey(key, "ArrowDown"));
            return;
        }
        if (mods.primary() and !mods.alt) {
            if (!mods.shift and eqKey(key, "l") and ix.codeEditor(id)) return ix.wholeLines(id, e, false);
            if (mods.shift and eqKey(key, "k") and ix.codeEditor(id)) return ix.wholeLines(id, e, true);
            if (mods.shift and eqKey(key, "l") and ix.multiCursor(id)) {
                ix.selectAllOccurrences(id, e);
                return;
            }
            if (!mods.shift and (eqKey(key, "b") or eqKey(key, "i"))) {
                _ = ix.markdownCommand(id, if (eqKey(key, "b")) "bold" else "italic");
                return;
            }
            if (!mods.shift and eqKey(key, "d") and ix.multiCursor(id)) {
                ix.selectNextOccurrence(id, e);
                return;
            }
            if (eqKey(key, "a")) {
                e.clearSecondary();
                e.anchor = 0;
                e.caret = @intCast(text.len);
                ix.touchCaret(id);
                return;
            }
            if (eqKey(key, "c") or eqKey(key, "x")) {
                if (layout.isPassword(doc, id) or doc.getAttribute(id, "data-private") != null) return;
                if (e.anchor == e.caret and !mods.shift) {
                    const lines = ix.clipboardLines(id, ix.gpa) catch return;
                    defer ix.gpa.free(lines);
                    if (lines.len > 0) {
                        if (ix.host.clipboard_write) |write| write(ix.host.ctx, lines);
                        if (eqKey(key, "x")) ix.multiEdit(id, e, .cut_lines, "");
                        return;
                    }
                }
                if (e.secondary.items.len != 0 or ix.copySpacers(id) != null) {
                    const clip = ix.copySelectionBytes(id, ix.gpa) catch return;
                    defer ix.gpa.free(clip);
                    if (clip.len == 0) return;
                    if (ix.host.clipboard_write) |f| f(ix.host.ctx, clip);
                    if (eqKey(key, "x") and !readonly) ix.multiEdit(id, e, .insert, "");
                    return;
                }
                const sel = e.selection();
                if (sel[0] != sel[1]) {
                    if (ix.host.clipboard_write) |f| {
                        if (ix.visualMarkdown(id)) {
                            const clip = ix.copySelectionBytes(id, ix.gpa) catch return;
                            defer ix.gpa.free(clip);
                            f(ix.host.ctx, clip);
                        } else f(ix.host.ctx, text[sel[0]..sel[1]]);
                    }
                    if (eqKey(key, "x") and !readonly) ix.replaceSelection(id, e, "", true);
                }
                return;
            }
            if (eqKey(key, "v")) {
                if (readonly) return;
                if (ix.host.clipboard_read) |f| if (f(ix.host.ctx, ix.gpa)) |clip| {
                    defer ix.gpa.free(clip);
                    ix.pasteText(clip);
                };
                return;
            }
            if (eqKey(key, "z")) {
                if (readonly or doc.node(id).hasAttr(doc.atoms.disabled)) return;
                if (mods.shift) ix.restore(id, e, &e.redo, &e.undo) else ix.restore(id, e, &e.undo, &e.redo);
                return;
            }
            if (eqKey(key, "y")) {
                if (readonly or doc.node(id).hasAttr(doc.atoms.disabled)) return;
                ix.restore(id, e, &e.redo, &e.undo);
                return;
            }
        }
        const page_down = std.mem.eql(u8, key, "PageDown");
        if ((page_down or std.mem.eql(u8, key, "PageUp")) and !mods.alt and !mods.ctrl and !mods.meta and ix.codeEditor(id) and !ix.visualMarkdown(id)) {
            ix.moveSelections(id, e, if (page_down) .page_down else .page_up, mods);
            ix.revealPageContext(id);
            return;
        }
        inline for (.{ "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End" }, [_]Motion{ .left, .right, .up, .down, .home, .end }) |name, move| {
            if (std.mem.eql(u8, key, name)) return ix.moveSelections(id, e, move, mods);
        }
        if (std.mem.eql(u8, key, "Backspace")) {
            if (readonly) return;
            if (e.secondary.items.len > 0) return ix.multiEdit(id, e, if (line_mod) .back_line else if (word) .back_word else .back, "");
            if (ix.visualMarkdown(id)) {
                _ = ix.visualEdit(id, e, .backspace, if (line_mod) .home else if (word) .word_left else null, "");
                return;
            }
            const sel = e.selection();
            const start = if (sel[0] != sel[1]) sel[0] else if (line_mod) lineStart(text, e.caret) else if (word) prevWord(text, e.caret) else prevChar(text, e.caret, ix.codeEditor(id));
            return ix.replaceRange(id, e, .{ start, sel[1] }, "", true, if (line_mod or word) .none else .back);
        } else if (std.mem.eql(u8, key, "Delete")) {
            if (readonly) return;
            if (e.secondary.items.len > 0) return ix.multiEdit(id, e, if (word) .delete_word else .delete, "");
            if (ix.visualMarkdown(id)) {
                _ = ix.visualEdit(id, e, .delete, if (word) .word_right else null, "");
                return;
            }
            const sel = e.selection();
            const end = if (sel[0] != sel[1]) sel[1] else if (word) nextWord(text, e.caret) else nextChar(text, e.caret, ix.codeEditor(id));
            return ix.replaceRange(id, e, .{ sel[0], end }, "", true, if (word) .none else .delete);
        } else if (std.mem.eql(u8, key, "Enter")) {
            if (multiline) {
                if (readonly) return;
                if (e.secondary.items.len > 0) return ix.multiEdit(id, e, .newline, "");
                if (ix.codeEditor(id)) {
                    const pos = e.selection()[0];
                    const start = lineStart(text, pos);
                    var end = start;
                    while (end < pos and (text[end] == ' ' or text[end] == '\t')) end += 1;
                    const insert = std.mem.concat(ix.gpa, u8, &.{ editorNewline(text), text[start..end] }) catch return;
                    defer ix.gpa.free(insert);
                    ix.replaceRange(id, e, e.selection(), insert, true, .newline);
                } else ix.replaceSelection(id, e, "\n", true);
            } else {
                if (!std.mem.eql(u8, e.focus_value, e.text.items)) {
                    _ = ix.fire(.change, id);
                    ix.gpa.free(e.focus_value);
                    e.focus_value = ix.gpa.dupe(u8, e.text.items) catch &.{};
                }
                ix.submitForm(id);
            }
            return;
        } else if (std.mem.eql(u8, key, "Escape")) {
            e.clearSecondary();
            e.anchor = e.caret;
            ix.touchCaret(id);
            return;
        }
    }

    // -----------------------------------------------------------------------
    // Value <-> layout offsets. A control's laid-out text differs from its
    // value (password bullets, placeholder when empty); these are the only
    // conversions between the two spaces.
    // -----------------------------------------------------------------------

    pub fn layoutOffset(ix: *const Interaction, id: NodeId, e: *const EditState, value_off: u32) TextOffset {
        const v = e.text.items;
        const off = @min(value_off, v.len);
        if (v.len == 0) return .of(0); // placeholder (or nothing) is shown
        if (layout.isPassword(ix.doc, id)) {
            const n = std.unicode.utf8CountCodepoints(v[0..off]) catch off;
            return .of(@intCast(n * inline_mod.password_bullet.len));
        }
        return .of(@intCast(off));
    }

    pub fn valueOffset(ix: *const Interaction, id: NodeId, e: *const EditState, at: TextOffset) u32 {
        const v = e.text.items;
        if (v.len == 0) return 0;
        if (layout.isPassword(ix.doc, id)) {
            var remaining = at.int() / inline_mod.password_bullet.len;
            var i: usize = 0;
            while (i < v.len and remaining > 0) : (remaining -= 1) {
                i += std.unicode.utf8ByteSequenceLength(v[i]) catch 1;
            }
            return @intCast(@min(i, v.len));
        }
        // Shaping skips CR. A hit at the right of a line maps to its LF.
        const pos = utf8Floor(v, @min(at.int(), v.len));
        return @intCast(if (insideCRLF(v, pos) and ix.codeEditor(id)) pos - 1 else pos);
    }

    fn caretRect(ix: *const Interaction, id: NodeId, il: *const inline_mod.InlineLayout, e: *const EditState) ?inline_mod.InlineLayout.Caret {
        return il.caretAt(id, ix.layoutOffset(id, e, e.caret));
    }

    fn verticalMove(ix: *Interaction, id: NodeId, e: *EditState, caret: u32, goal_x: *?f32, down: bool) u32 {
        return ix.verticalStep(id, e, caret, goal_x, down, false);
    }

    fn verticalStep(ix: *Interaction, id: NodeId, e: *EditState, caret: u32, goal_x: *?f32, down: bool, page: bool) u32 {
        const b = layout.boxOfNode(ix.doc.node(id)) orelse return caret;
        const il = b.inline_layout orelse return caret;
        const c = il.caretAt(id, ix.layoutOffset(id, e, caret)) orelse return caret;
        const gx = goal_x.* orelse c.x;
        goal_x.* = gx;
        if (il.visual_starts.len > 0) {
            // Padding and variable heading sizes make a line-height delta
            // unreliable. Hit the center of the actual adjacent visual row.
            var first: usize = 0;
            var last = il.visual_starts.len;
            while (first + 1 < last) {
                const mid = first + (last - first) / 2;
                if (il.visual_starts[mid] <= caret) first = mid else last = mid;
            }
            const grid = @import("markdown_layout.zig");
            if (grid.cellAt(il.markdown_boxes, il.lines[first].y, .{ .offset = caret })) |cell| {
                const top = cell.bandY(c.y + c.h / 2);
                const y = top + if (down) cell.text_height * 1.5 else -cell.text_height / 2;
                if (y >= cell.y + cell.padding_y and y < cell.last_text_y + cell.text_height) {
                    const hit = il.offsetAt(id, gx, y) orelse return caret;
                    return ix.valueOffset(id, e, hit);
                }
            }
            if (!down and first == 0) return 0;
            if (down and first + 1 == il.lines.len) return @intCast(e.text.items.len);
            const row = il.lines[if (down) first + 1 else first - 1];
            const y = if (grid.cellAt(il.markdown_boxes, row.y, .{ .x = gx })) |cell|
                (if (down) cell.y + cell.padding_y else cell.last_text_y) + cell.text_height / 2
            else
                row.y + row.h / 2;
            const hit = il.offsetAt(id, gx, y) orelse return caret;
            return ix.valueOffset(id, e, hit);
        }
        // Page motion preserves two rows of context and the preferred x
        // coordinate, even across a shorter line or an empty one.
        const step = if (page and c.h > 0) @max(1, @floor(b.contentBox().h / c.h) - 2) else 1;
        const ny = c.y + c.h * (0.5 + (if (down) step else -step));
        if (ny < 0) return 0;
        if (ny > il.height) return @intCast(e.text.items.len);
        const at = il.offsetAt(id, gx, ny) orelse return caret;
        return ix.valueOffset(id, e, at);
    }

    fn revealPageContext(ix: *Interaction, id: NodeId) void {
        const e = ix.edits.get(id) orelse return;
        const node = ix.doc.node(id);
        const box = layout.boxOfNode(node) orelse return;
        const il = box.inline_layout orelse return;
        const caret = ix.caretRect(id, il, e) orelse return;
        const height = box.contentBox().h;
        const margin = @min(caret.h * 5, @max(0, (height - caret.h) / 2));
        const low = caret.y + caret.h + margin - height;
        const high = caret.y - margin;
        const y = std.math.clamp(@min(high, @max(low, node.scroll_y)), 0, @max(0, il.height - height));
        if (node.scroll_y == y) return;
        node.scroll_y = y;
        ix.reportImeRect(id);
        _ = ix.fire(.scroll, id);
    }

    /// Map a window point to a value offset inside a text control.
    pub fn offsetAtPoint(ix: *Interaction, id: NodeId, x: f32, y: f32) ?u32 {
        const origin = ix.contentOrigin(id) orelse return null;
        const b = layout.boxOfNode(ix.doc.node(id)) orelse return null;
        const il = b.inline_layout orelse return 0;
        const e = ix.editState(id) catch return null;
        const at = il.offsetAt(id, x - origin[0] + ix.doc.node(id).scroll_x, y - origin[1] + ix.doc.node(id).scroll_y) orelse return 0;
        return ix.valueOffset(id, e, at);
    }

    pub const ImageBounds = struct { atom: geom.Rect, button: geom.Rect };

    /// Last painted CSS-pixel geometry. A host may be processing a pointer
    /// while the pressed style is dirty. Reject stale documents and replaced
    /// occurrences, not harmless changes to the surrounding chrome.
    pub fn markdownImageBounds(ix: *Interaction, id: NodeId, index: usize) ?ImageBounds {
        if (!ix.imageAtoms(id)) return null;
        const n = ix.doc.node(id);
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (index >= il.markdown_images.len) return null;
        const state = (ix.edits.get(id) orelse return null).images orelse return null;
        if (state.dirty or index >= state.entries.len) return null;
        const image = il.markdown_images[index];
        const entry = state.entries[index];
        if (image.id != entry.id or image.start != entry.source.start or image.end != entry.source.end) return null;
        const f = il.frags[image.fragment orelse return null];
        const origin = ix.contentOrigin(id) orelse return null;
        const atom = geom.Rect{ .x = origin[0] + f.x - n.scroll_x, .y = origin[1] + f.y - n.scroll_y, .w = f.w, .h = f.h };
        return .{ .atom = atom, .button = image.button.translate(atom.x, atom.y) };
    }

    pub fn markdownImageAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?usize {
        return ix.imageHit(id, x, y, .action);
    }

    fn imageHit(ix: *Interaction, id: NodeId, x: f32, y: f32, kind: enum { atom, button, action }) ?usize {
        if (!ix.imageAtoms(id) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        const n = ix.doc.node(id);
        if (n.hasAttr(ix.doc.atoms.disabled) or std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "aria-disabled") orelse "", "true")) return null;
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (il.markdown_images.len == 0 or ix.hitTest(x, y) != id) return null;
        const origin = ix.contentOrigin(id) orelse return null;
        const content = b.contentBox();
        if (x < origin[0] or x >= origin[0] + content.w or y < origin[1] or y >= origin[1] + content.h) return null;
        const py = y - origin[1] + n.scroll_y;
        // Search rows before fragments so moving over a long document does
        // not scan its offscreen images. All atoms are sorted in source order.
        var lo: usize = 0;
        var hi = il.lines.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const line = il.lines[mid];
            if (line.y + line.h <= py) lo = mid + 1 else hi = mid;
        }
        if (lo >= il.lines.len) return null;
        const line = il.lines[lo];
        for (il.frags[line.frag_start..line.frag_end]) |f| {
            if (!f.isImage()) continue;
            const index = il.imageIndexAt(f.text_start) orelse continue;
            const bounds = ix.markdownImageBounds(id, index) orelse continue;
            if (!bounds.atom.contains(.{ .x = x, .y = y })) continue;
            if (kind == .atom) return index;
            if (!bounds.button.contains(.{ .x = x, .y = y })) continue;
            if (kind == .button) return index;
            const entry = ix.edits.get(id).?.images.?.entries[index];
            if (il.markdown_images[index].loading or entry.mode == .loading or entry.mode == .blocked or entry.mode == .loaded) return null;
            return index;
        }
        return null;
    }

    pub const MarkdownCodeHit = struct {
        start: u32,
        right: f32,
        top: f32,
        language: []const u8,
    };

    fn codeTag(src: []const u8, code: @import("markdown_blocks.zig").Code) ?[2]u32 {
        if (code.body > src.len or code.start >= code.body) return null;
        const raw = std.mem.trimStart(u8, src[code.start..code.body], " \t");
        if (raw.len < 3 or (raw[0] != 96 and raw[0] != '~')) return null;
        const tag = std.mem.trimStart(u8, std.mem.trimStart(u8, raw, raw[0..1]), " \t");
        const start = code.body - tag.len;
        return .{ @intCast(start), @intCast(start + (std.mem.indexOfAny(u8, tag, " \t\r\n") orelse tag.len)) };
    }

    /// Match the entire painted row, including blank space and code padding.
    pub fn markdownCodeAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?MarkdownCodeHit {
        if (!ix.markdownField(id) or ix.editBlocked(id) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        const n = ix.doc.node(id);
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (il.markdown_fences.len == 0 or n.flags.layout_dirty) return null;
        const origin = ix.contentOrigin(id) orelse return null;
        const content = b.contentBox();
        if (x < origin[0] or x >= origin[0] + content.w or y < origin[1] or y >= origin[1] + content.h) return null;
        const py = y - origin[1] + n.scroll_y;
        var top: f32 = 0;
        const off = if (ix.visualMarkdown(id)) blk: {
            // Use the painted rectangle (including both padding bands), even
            // for empty blocks with no glyphs or fences next to a table.
            var first: usize = 0;
            var end = il.markdown_boxes.len;
            while (first < end) {
                const mid = (first + end) / 2;
                if (il.markdown_boxes[mid].y <= py) first = mid + 1 else end = mid;
            }
            if (first == 0) return null;
            const box = il.markdown_boxes[first - 1];
            if (box.kind != .code or py >= box.y + box.h) return null;
            top = box.y;
            break :blk box.start;
        } else ix.offsetAtPoint(id, x, y) orelse return null;
        var lo: usize = 0;
        var hi = il.markdown_fences.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (il.markdown_fences[mid].end < off) lo = mid + 1 else hi = mid;
        }
        if (lo == il.markdown_fences.len) return null;
        const code = il.markdown_fences[lo];
        if (code.start > off) return null;
        const e = ix.editState(id) catch return null;
        const tag = codeTag(e.text.items, code) orelse return null;
        const tag_name = e.text.items[tag[0]..tag[1]];
        const lang = @import("code_syntax.zig").Language.parse(tag_name);
        if (!ix.visualMarkdown(id)) {
            const first = il.caretAt(id, TextOffset.of(@intCast(code.start))) orelse return null;
            const last = il.caretAt(id, TextOffset.of(@intCast(code.end))) orelse return null;
            if (py < first.y or py >= last.y + last.h) return null;
            top = first.y;
        }
        return .{ .start = @intCast(code.start), .right = origin[0] + content.w, .top = @max(origin[1] + 24, origin[1] + top - n.scroll_y), .language = if (lang) |l| @tagName(l) else if (tag_name.len == 0 or std.ascii.eqlIgnoreCase(tag_name, "text")) "text" else "other" };
    }

    fn shiftedCodePosition(pos: u32, range: [2]u32, size: u32) u32 {
        if (pos <= range[0]) return pos;
        if (pos <= range[1]) return range[0] + size;
        return pos - (range[1] - range[0]) + size;
    }

    /// A single undo step, retaining every selection and the scroll position.
    pub fn markdownSetLanguage(ix: *Interaction, id: NodeId, start: u32, language: []const u8) bool {
        if (!ix.markdownField(id) or ix.editBlocked(id)) return false;
        const n = ix.doc.node(id);
        if (n.flags.layout_dirty) return false;
        if (!std.mem.eql(u8, language, "text") and @import("code_syntax.zig").Language.parse(language) == null) return false;
        const b = layout.boxOfNode(n) orelse return false;
        const il = b.inline_layout orelse return false;
        const e = ix.editState(id) catch return false;
        if (e.composing != null or e.text.items.len > history_limit) return false;
        for (il.markdown_fences) |code| {
            if (code.start != start) continue;
            const range = codeTag(e.text.items, code) orelse return false;
            const old = e.text.items[range[0]..range[1]];
            if (std.ascii.eqlIgnoreCase(old, language)) return false;
            const size = e.text.items.len - old.len + language.len;
            if (size > history_limit or ix.exceedsMaxLength(id, e.text.items, range[0], range[1], language)) return false;
            e.text.ensureTotalCapacity(ix.gpa, size) catch return false;
            ix.pushUndo(e);
            e.text.replaceRangeAssumeCapacity(range[0], old.len, language);
            const len: u32 = @intCast(language.len);
            e.caret = shiftedCodePosition(e.caret, range, len);
            e.anchor = shiftedCodePosition(e.anchor, range, len);
            if (e.outside) |*edge| edge.inner = shiftedCodePosition(edge.inner, range, len);
            for (e.secondary.items) |*r| {
                r.caret = shiftedCodePosition(r.caret, range, len);
                r.anchor = shiftedCodePosition(r.anchor, range, len);
            }
            e.goal_x = null;
            ix.textChangedAfter(id, range);
            e.reveal_after_layout = false;
            _ = ix.fire(.input, id);
            return true;
        }
        return false;
    }

    /// Returns a URL borrowed until the next layout. Unlike offsetAtPoint,
    /// this only accepts a glyph inside a visible link label.
    pub fn markdownLinkAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?[]const u8 {
        const span = ix.markdownSpanAt(id, x, y) orelse return null;
        return if (span.action == .url) span.action.url else null;
    }

    fn markdownSpanAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?@import("markdown.zig").Span {
        const n = ix.doc.get(id) orelse return null;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.disabled) or n.flags.layout_dirty or (!@import("markdown.zig").enabled(ix.doc.getAttribute(id, "markdown")) and ix.doc.getAttribute(id, "data-markdown-autolink") == null)) return null;
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (il.markdown_spans.len == 0) return null;
        const src = ix.glyphSourceAt(id, x, y) orelse return null;
        for (il.markdown_spans) |span| {
            if (src < span.start) break;
            if (src < span.end) return span;
        }
        return null;
    }

    /// Tooltip for a marked glyph. Copy it before modifying the document.
    pub fn textMarkAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?[]const u8 {
        if (ix.doc.get(id) == null) return null;
        const raw = ix.doc.getAttribute(id, "data-text-marks") orelse return null;
        const at = ix.textByteAt(id, x, y) orelse return null;
        return @import("text_marks.zig").tooltip(raw, ix.value(id), at);
    }

    /// UTF-8 offset under a visible glyph. Unlike a caret, never snap blank space.
    pub fn textByteAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?u32 {
        const n = ix.doc.get(id) orelse return null;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.disabled) or n.flags.layout_dirty or layout.isPassword(ix.doc, id) or ix.doc.getAttribute(id, "data-private") != null or @import("markdown.zig").enabled(ix.doc.getAttribute(id, "markdown"))) return null;
        return ix.glyphSourceAt(id, x, y);
    }

    fn glyphSourceAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?u32 {
        const n = ix.doc.get(id) orelse return null;
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (ix.hitTest(x, y) != id) return null;
        const origin = ix.contentOrigin(id) orelse return null;
        const box = b.contentBox();
        if (x < origin[0] or y < origin[1] or x >= origin[0] + box.w or y >= origin[1] + box.h) return null;
        const px = x - origin[0] + n.scroll_x;
        const py = y - origin[1] + n.scroll_y;
        for (il.lines) |line| {
            if (py < line.y) break;
            if (py >= line.y + line.h) continue;
            for (il.frags[line.frag_start..line.frag_end]) |f| {
                if (f.kind != .text or f.item.node != id or f.ellipsis) continue;
                if (il.markdown_metrics != null) {
                    if (f.marker != .none) {
                        if (f.marker != .quote) {
                            const area = il.markerScreenRect(f, origin[0] - n.scroll_x, origin[1] - n.scroll_y, ix.pixel_scale);
                            if (area.contains(.{ .x = x, .y = y })) return f.text_start;
                        }
                        continue;
                    }
                    const band = il.textBand(f, 0);
                    if (py < band.y or py >= band.bottom()) continue;
                }
                for (il.glyphs[f.glyph_start..f.glyph_end]) |g| {
                    const left = f.x + g.x;
                    if (px < left or px >= left + g.advance) continue;
                    return g.src;
                }
            }
            break;
        }
        return null;
    }

    /// Absolute content-box origin of a laid-out element (ignores transforms).
    pub fn contentOrigin(ix: *Interaction, id: NodeId) ?[2]f32 {
        const doc = ix.doc;
        const b = layout.boxOfNode(doc.node(id)) orelse return null;
        var x: f32 = b.border.left + b.padding.left;
        var y: f32 = b.border.top + b.padding.top;
        var cur = id;
        while (cur != null_id and doc.node(cur).kind == .element) {
            const cb = layout.boxOfNode(doc.node(cur)) orelse break;
            x += cb.x + cb.rel_x;
            y += cb.y + cb.rel_y;
            const parent = doc.node(cur).parent;
            if (parent == null_id or doc.node(parent).kind != .element) break;
            const pn = doc.node(parent);
            // A closed disclosure can retain boxes from its open state.
            if (pn.tag == doc.atoms.details and doc.isClosedDetailsContent(doc.node(cur))) return null;
            if (style_mod.of(doc, parent).clipsContent()) {
                x -= pn.scroll_x;
                y -= pn.scroll_y;
            }
            cur = parent;
        }
        return .{ x, y };
    }

    // Text changes invalidate the glyph runs. Reveal the caret once the new
    // line boxes exist, without snapping back on subsequent wheel events.
    pub fn afterLayout(ix: *Interaction) void {
        if (ix.hasPointerCapture() and !ix.captureValid()) ix.cancelPress(0);
        // Streaming logs follow new lines and wrapped text on resize, until
        // the reader scrolls back or selects a passage to copy.
        var centered = false;
        var entries = ix.edits.iterator();
        while (entries.next()) |entry| {
            const edit = entry.value_ptr.*;
            if (edit.center_after_layout and ix.centerEditorRange(entry.key_ptr.*, edit)) {
                edit.center_after_layout = false;
                if (entry.key_ptr.* == ix.doc.focused) centered = true;
            }
            const previous = edit.tail_limit orelse continue;
            const node = ix.doc.get(entry.key_ptr.*) orelse continue;
            const box = layout.boxOfNode(node) orelse continue;
            const limit = @max(0, box.scroll_h - (box.h - box.border.vertical()));
            const pinned = node.scroll_y >= previous - 1 and edit.anchor == edit.caret;
            edit.tail_limit = limit;
            ix.doc.node(entry.key_ptr.*).scroll_y = if (pinned) limit else @min(node.scroll_y, limit);
        }
        const id = ix.doc.focused;
        const e = ix.edits.get(id) orelse return;
        if (!centered and !e.reveal_after_layout and ix.visibleCaretClipped(id, e))
            e.reveal_after_layout = true;
        // A viewport cursor can move without an edit or a selection change.
        // Report the freshly laid out cell without revealing the selection.
        if (!e.reveal_after_layout and !centered and !e.viewport_cursor_dirty) return;
        e.viewport_cursor_dirty = false;
        if (e.reveal_after_layout) {
            e.reveal_after_layout = false;
            ix.ensureCaretVisible(id);
        }
        ix.reportImeRect(id);
    }

    // Code lines do not wrap. Compare the insertion point at the current
    // scroll offsets against the old content area before following it into
    // a smaller pane. Wheel and scrollbar movement can intentionally leave
    // the caret outside that area. A paint alone must never undo that.
    fn visibleCaretClipped(ix: *Interaction, id: NodeId, e: *EditState) bool {
        const node = ix.doc.get(id) orelse return false;
        const box = layout.boxOfNode(node) orelse return false;
        const content = box.contentBox();
        const old = e.caret_viewport;
        if (content.w == old[0] and content.h == old[1]) return false;
        e.caret_viewport = .{ content.w, content.h };
        if (content.w < 2 or content.h <= 0 or old[0] <= 0 or old[1] <= 0 or
            !ix.codeEditor(id) or ix.editBlocked(id) or e.styled) return false;
        const il = box.inline_layout orelse return false;
        const caret = ix.caretRect(id, il, e) orelse return false;
        const x = caret.x - node.scroll_x;
        const y = caret.y - node.scroll_y;
        const visible = x >= 0 and y >= 0 and x < old[0] and y + caret.h <= old[1];
        node.scroll_x = @min(node.scroll_x, @max(0, il.width - content.w + 2));
        node.scroll_y = @min(node.scroll_y, @max(0, if (box.editor_overview) box.scroll_h - box.paddingBox().h else il.height - content.h));
        return visible and (x + 2 > content.w or y + caret.h > content.h);
    }

    fn centerEditorRange(ix: *Interaction, id: NodeId, e: *EditState) bool {
        const node = ix.doc.get(id) orelse return false;
        if (e.text.items.len == 0) {
            node.scroll_x = 0;
            node.scroll_y = 0;
            return true;
        }
        const box = layout.boxOfNode(node) orelse return false;
        const il = box.inline_layout orelse return false;
        const content = box.contentBox();
        if (content.h <= 0 or content.w <= 0) return false;
        e.caret_viewport = .{ content.w, content.h };
        const offset = ix.layoutOffset(id, e, @min(e.anchor, e.caret));
        const c = il.caretAt(id, offset) orelse return false;
        node.scroll_y = std.math.clamp(c.y + (c.h - content.h) / 2, 0, @max(0, if (box.editor_overview) box.scroll_h - box.paddingBox().h else il.height - content.h));
        node.scroll_x = std.math.clamp(@min(c.x, @max(node.scroll_x, c.x - content.w + 2)), 0, @max(0, il.width - content.w + 2));
        ix.doc.needs_paint = true;
        return true;
    }

    fn ensureCaretVisible(ix: *Interaction, id: NodeId) void {
        const e = ix.edits.get(id) orelse return;
        const node = ix.doc.node(id);
        const b = layout.boxOfNode(node) orelse return;
        const il = b.inline_layout orelse return;
        const c = ix.caretRect(id, il, e) orelse return;
        const cw = b.contentBox().w;
        const ch = b.h - b.border.vertical() - b.padding.vertical();
        e.caret_viewport = .{ cw, ch };
        node.scroll_x = @min(node.scroll_x, @max(0, il.width - cw + 2));
        node.scroll_y = @min(node.scroll_y, @max(0, if (b.editor_overview) b.scroll_h - b.paddingBox().h else il.height - ch));
        if (c.x - node.scroll_x > cw - 2) node.scroll_x = c.x - cw + 2;
        if (c.x - node.scroll_x < 0) node.scroll_x = @max(0, c.x);
        if (c.y + c.h - node.scroll_y > ch) node.scroll_y = c.y + c.h - ch;
        if (c.y - node.scroll_y < 0) node.scroll_y = @max(0, c.y);
    }

    /// Coordinate IME and completion windows with the painted insertion point.
    pub fn caretBounds(ix: *Interaction, id: NodeId) ?geom.Rect {
        const node = ix.doc.get(id) orelse return null;
        const e = ix.edits.get(id) orelse return null;
        const b = layout.boxOfNode(node) orelse return null;
        const il = b.inline_layout orelse return null;
        const off = ix.layoutOffset(id, e, e.viewport_cursor orelse e.caret);
        const c = il.caretAt(id, off) orelse return null;
        const o = ix.contentOrigin(id) orelse return null;
        return .{ .x = o[0] + c.x - node.scroll_x, .y = o[1] + c.y - node.scroll_y, .w = 1, .h = c.h };
    }

    fn reportImeRect(ix: *Interaction, id: NodeId) void {
        const f = ix.host.ime_rect orelse return;
        f(ix.host.ctx, ix.caretBounds(id) orelse return);
    }

    /// Whether the caret should be drawn now (blinks at ~1Hz, solid right after edits).
    pub fn caretVisible(ix: *const Interaction) bool {
        const t = ix.now - ix.caret_time;
        if (t < 0.5) return true;
        return @mod(t - 0.5, 1.0) >= 0.5;
    }
};

fn eqKey(key: []const u8, k: []const u8) bool {
    return std.ascii.eqlIgnoreCase(key, k);
}

pub fn utf16Length(text: []const u8) usize {
    // A four-byte UTF-8 scalar encodes a surrogate pair. Count leading
    // bytes only, without allocating a second copy of the field.
    var units: usize = 0;
    for (text) |c| {
        if (c & 0xc0 != 0x80) units += if (c >= 0xf0) @as(usize, 2) else 1;
    }
    return units;
}

fn utf8Floor(s: []const u8, n: usize) usize {
    var i = @min(n, s.len);
    while (i > 0 and i < s.len and (s[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

fn insideCRLF(s: []const u8, at: usize) bool {
    return at > 0 and at < s.len and s[at - 1] == '\r' and s[at] == '\n';
}

// Follow the first line ending. Leave existing mixed endings untouched.
fn editorNewline(s: []const u8) []const u8 {
    const lf = std.mem.indexOfScalar(u8, s, '\n') orelse return "\n";
    return if (insideCRLF(s, lf)) "\r\n" else "\n";
}

fn prevChar(s: []const u8, start: u32, code: bool) u32 {
    var i = start;
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and (s[i] & 0xc0) == 0x80) i -= 1;
    return if (code and insideCRLF(s, i)) i - 1 else i;
}

fn nextChar(s: []const u8, start: u32, code: bool) u32 {
    var i = start;
    if (i >= s.len) return @intCast(s.len);
    i += 1;
    while (i < s.len and (s[i] & 0xc0) == 0x80) i += 1;
    return if (code and insideCRLF(s, i)) i + 1 else i;
}

const isWordChar = editor_search.isWordChar;

fn prevWord(s: []const u8, start: u32) u32 {
    var i = start;
    while (i > 0 and !isWordChar(s[i - 1])) i -= 1;
    while (i > 0 and isWordChar(s[i - 1])) i -= 1;
    return i;
}

fn nextWord(s: []const u8, start: u32) u32 {
    var i = start;
    while (i < s.len and !isWordChar(s[i])) i += 1;
    while (i < s.len and isWordChar(s[i])) i += 1;
    return i;
}

fn lineStart(s: []const u8, start: u32) u32 {
    var i = start;
    while (i > 0 and s[i - 1] != '\n') i -= 1;
    return i;
}

fn lineEnd(s: []const u8, start: u32, code: bool) u32 {
    var i = start;
    while (i < s.len and s[i] != '\n') i += 1;
    return if (code and insideCRLF(s, i)) i - 1 else i;
}

fn selectWord(e: *EditState) void {
    const s = e.text.items;
    var a = e.caret;
    var b = e.caret;
    while (a > 0 and isWordChar(s[a - 1])) a -= 1;
    while (b < s.len and isWordChar(s[b])) b += 1;
    e.anchor = a;
    e.caret = b;
}

test "markdown commands preserve edit history, focus, selection and opt-in" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<textarea id="a" data-code-editor markdown>éclair</textarea><button id="b"></button>
        \\<textarea id="plain"></textarea><textarea id="raw" markdown="false"></textarea><textarea id="off" markdown="0"></textarea>
        \\<textarea id="ro" markdown readonly></textarea><textarea id="disabled" markdown disabled></textarea>
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("a");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    e.anchor = 7;
    e.caret = 0;
    try ui.doc.setAttribute(id, "markdown", "false");
    ix.focus(ui.doc.elementById("b"), false);
    try ui.doc.setAttribute(id, "markdown", "true");
    ix.focus(id, true);
    try t.expectEqual(@as(u32, 7), e.anchor);
    try t.expectEqual(@as(u32, 0), e.caret);
    ix.focus(ui.doc.elementById("b"), false);
    try t.expect(ix.markdownCommand(id, "bold"));
    try t.expectEqual(id, ui.doc.focused);
    try t.expectEqualStrings("**éclair**", e.text.items);
    try t.expectEqual(@as(u32, 9), e.anchor);
    try t.expectEqual(@as(u32, 2), e.caret);
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings("éclair", e.text.items);
    try t.expect(!ix.markdownCommand(id, "undo"));
    try t.expect(ix.markdownCommand(id, "redo"));
    ix.keyDown("b", .{ .meta = true, .ctrl = true });
    try t.expectEqualStrings("éclair", e.text.items);
    ix.keyDown("i", .{ .meta = true, .ctrl = true });
    try t.expectEqualStrings("*éclair*", e.text.items);
    try t.expect(!ix.markdownCommand(id, "bogus"));
    for ([_][]const u8{ "plain", "raw", "off", "ro", "disabled" }) |key| try t.expect(!ix.markdownCommand(ui.doc.elementById(key), "code"));
    try ui.doc.setAttribute(id, "maxlength", "8");
    try t.expect(!ix.markdownCommand(id, "bold"));
    try ui.doc.setAttribute(id, "readonly", "");
    try t.expect(!ix.markdownCommand(id, "undo"));
    ix.keyDown("z", .{ .meta = true, .ctrl = true });
    try t.expectEqualStrings("*éclair*", e.text.items);
}

test "markdown link hit testing uses laid out glyphs and scroll position" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<textarea style="width:98px;height:44px;white-space:pre-wrap;font-size:14px;line-height:18px" id="a" markdown>[hello long wrapped label](https://a.test/a_(b) "title")</textarea>
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    const id = ui.doc.elementById("a");
    const origin = ix.contentOrigin(id).?;
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const start = il.caretAt(id, TextOffset.of(1)).?;
    const last = il.caretAt(id, TextOffset.of(23)).?;
    try t.expect(last.y > start.y);
    const x = origin[0] + start.x + 1;
    const y = origin[1] + start.y + start.h / 2;
    const url = "https://a.test/a_(b)";
    try t.expectEqualStrings(url, ix.markdownLinkAt(id, x, y) orelse return error.MissingLabel);
    try t.expect(ix.markdownLinkAt(id, origin[0] + 1, y) == null);
    try t.expect(ix.markdownLinkAt(id, x, y + last.y + 100) == null);
    try t.expect(ix.scrollTo(id, 0, last.y));
    try t.expectEqualStrings(url, ix.markdownLinkAt(id, origin[0] + last.x + 1, y) orelse return error.MissingWrappedLabel);
    try ui.doc.setAttribute(id, "markdown", "false");
    try t.expect(ix.markdownLinkAt(id, origin[0] + last.x + 1, y) == null);
}

test "markdown task click toggles one marker and ignores modified, cancelled or dragged gestures" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    const text = "- [ ] abc\n~~~\n- [ ] xyz\n~~~";
    try ui.setHtml("<textarea style=\"width:200px;height:180px;white-space:pre-wrap\" id=\"a\" markdown>" ++ text ++ "</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    const id = ui.doc.elementById("a");
    const origin = ix.contentOrigin(id).?;
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expectEqual(1, il.markdown_spans.len);
    const center = il.caretAt(id, TextOffset.of(3)).?;
    const x = origin[0] + center.x + 1;
    const y = origin[1] + center.y + center.h / 2;
    try t.expect(ix.markdownLinkAt(id, x, y) == null);
    const e = try ix.editState(id);
    ix.pointerDown(x, y, 0, .{ .meta = true });
    ix.pointerUp(x, y, 0, .{});
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{ .shift = true });
    ix.pointerDown(x, y, 0, .{});
    ix.pointerMove(x + 32, y, .{});
    ix.pointerMove(x, y, .{});
    ix.pointerUp(x, y, 0, .{});
    ix.pointerDown(x, y, 0, .{});
    ix.cancelPress(0);
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings(text, e.text.items);
    ix.pointerDown(x, y, 0, .{});
    _ = try ui.update();
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings("- [x] abc\n~~~\n- [ ] xyz\n~~~", e.text.items);
    _ = try ui.update();
    const checked = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    var struck = false;
    for (checked.frags) |f| {
        if (f.text_start <= 6 and f.text_end > 6) struck = f.style.text_decoration.line_through;
    }
    try t.expect(struck);
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings(text, e.text.items);
    try t.expect(ix.markdownCommand(id, "redo"));
    _ = try ui.update();
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings(text, e.text.items);
    try ui.doc.setAttribute(id, "markdown", "false");
    _ = try ui.update();
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try ui.doc.setAttribute(id, "markdown", "true");
    try ui.doc.setAttribute(id, "readonly", "");
    _ = try ui.update();
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings(text, e.text.items);
}

test "readonly markdown ranges isolate fences, links and task markers from literal viewport text" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='log' readonly markdown='ranges' style='width:550px;height:250px;white-space:pre-wrap'></textarea>");
    ui.resize(600, 300, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    const id = ui.doc.elementById("log");
    const gap = "🌱 [gap](https://plain.test)\n";
    const fg = gap ++ "[role](https://role.test)\n";
    const bg = fg ++ "[error](https://error.test)\n";
    const fence = bg ++ "~~~\n[unfinished](https://code.test)\n";
    const text = fence ++ "[label](https://a.test)\n- [ ] check";
    const runs = [_]paint.TextRun{
        .{ .start = gap.len, .end = fg.len, .foreground = @import("geom.zig").Color.hex(0xaa7722) },
        .{ .start = fg.len, .end = bg.len, .background = @import("geom.zig").Color.hex(0xbb2233) },
        .{ .start = bg.len, .end = fence.len },
        .{ .start = fence.len, .end = text.len },
    };
    try ix.setViewport(id, text, &runs);
    _ = try ui.update();
    const origin = ix.contentOrigin(id).?;
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expectEqual(2, il.markdown_spans.len);
    try t.expectEqual(fence.len + 1, il.markdown_spans[0].start);
    const label = il.caretAt(id, TextOffset.of(fence.len + 1)).?;
    const x = origin[0] + label.x + 1;
    const y = origin[1] + label.y + label.h / 2;
    try t.expectEqualStrings("https://a.test", ix.markdownLinkAt(id, x, y) orelse return error.MissingLabel);
    const task = il.caretAt(id, TextOffset.of(il.markdown_spans[1].start + 1)).?;
    const tx = origin[0] + task.x + 1;
    const ty = origin[1] + task.y + task.h / 2;
    ix.pointerDown(tx, ty, 0, .{});
    ix.pointerUp(tx, ty, 0, .{});
    try t.expectEqualStrings(text, ix.value(id));
    try ix.setViewport(id, text, runs[0..3]);
    _ = try ui.update();
    try t.expectEqual(0, layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.markdown_spans.len);
    try t.expect(ix.markdownLinkAt(id, x, y) == null);
    try t.expectEqualStrings(text, ix.value(id));
}

test "editor resize reveals a clipped caret but preserves deliberate scrolling" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body { margin:0 }</style>
        \\<textarea id="src" data-code-editor style="display:block;width:100vw;height:100vh;font-size:12px;line-height:16px;padding:0;border:0"></textarea>
    );
    ui.resize(400, 190, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, true);
    const source = "first\nsecond\nthird\nfourth\nfifth\nconst message = 'one long line of code'";
    ix.textInput(source);
    _ = try ui.update();
    const n = ui.doc.node(id);
    try t.expectEqual(@as(f32, 0), n.scroll_x);
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    ui.resize(140, 60, 1);
    _ = try ui.update();
    try t.expect(n.scroll_x > 30 and n.scroll_y > 10);
    const caret = ix.caretBounds(id).?;
    try t.expect(caret.x >= 0 and caret.x + caret.w <= 140);
    try t.expect(caret.y >= 0 and caret.y + caret.h <= 60);

    try t.expect(ix.scrollBy(id, -25, 0));
    _ = try ui.update();
    const left = n.scroll_x;
    try t.expect(ix.caretBounds(id).?.x > 140);
    ui.resize(110, 60, 1);
    _ = try ui.update();
    try t.expectEqual(left, n.scroll_x);
    try t.expect(ix.scrollBy(id, -10000, -10000));
    _ = try ui.update();
    ui.resize(90, 45, 1);
    _ = try ui.update();
    try t.expectEqual(@as(f32, 0), n.scroll_x);
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    try t.expectEqual(source.len, (try ix.editState(id)).caret);
    ix.keyDown("ArrowLeft", .{});
    _ = try ui.update();
    const moved = ix.caretBounds(id).?;
    try t.expect(moved.x >= 0 and moved.x + moved.w <= 90);
    try t.expect(moved.y >= 0 and moved.y + moved.h <= 45);
    try t.expect(ix.scrollBy(id, 0, -20));
    const above = n.scroll_y;
    ui.resize(90, 40, 1);
    _ = try ui.update();
    try t.expectEqual(above, n.scroll_y);
    ui.resize(400, 190, 1);
    _ = try ui.update();
    try t.expectEqual(@as(f32, 0), n.scroll_x);
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    try t.expectEqualStrings(source, ix.value(id));
    try t.expectEqual(1, (try ix.editState(id)).undo.items.len);
}

test "editor undo groups follow typed words, spaces, pauses, selections and direction" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor></textarea><textarea id='plain'></textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.focus(id, false);
    const e = try ix.editState(id);
    ix.textInput("a");
    ix.textInput("🌎");
    ix.textInput(" ");
    ix.textInput("b");
    ix.textInput("c");
    ix.textInput(" ");
    ix.textInput(" ");
    ix.textInput("d");
    try t.expectEqual(4, e.undo.items.len);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a🌎 bc  ", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a🌎 bc", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a🌎", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("", e.text.items);
    ix.textInput("a");
    ix.keyDown("ArrowLeft", .{});
    ix.keyDown("ArrowRight", .{});
    ix.textInput("b");
    ix.now += 2;
    ix.textInput("c");
    ix.textInput("d");
    try t.expectEqual(2, e.undo.items.len);
    try t.expectEqual(0, e.redo.items.len);
    try t.expect(ix.setSelectionRange(id, 2, 2));
    ix.keyDown("Backspace", .{});
    ix.keyDown("Backspace", .{});
    ix.keyDown("Delete", .{});
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings("", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("cd", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("abcd", e.text.items);
    try t.expectEqual(2, e.anchor);
    try t.expectEqual(2, e.caret);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a", e.text.items);
    const plain = ui.doc.elementById("plain");
    ix.focus(plain, false);
    ix.textInput("x");
    ix.textInput("y");
    ix.keyDown("z", primary);
    try t.expectEqualStrings("x", (try ix.editState(plain)).text.items);
}

test "editor undo groups typing after Enter and deletion after crossing a line" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor></textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.focus(id, false);
    ix.textInput("a");
    ix.textInput("b");
    ix.keyDown("Enter", .{});
    ix.keyDown("Enter", .{});
    ix.textInput("c");
    ix.textInput("d");
    for ([_][]const u8{ "ab\n", "ab", "" }) |expected| {
        ix.keyDown("z", primary);
        try t.expectEqualStrings(expected, ix.value(id));
    }
    for ([_]bool{ false, true }) |back| {
        try ix.setValue(id, "ab\ncd");
        ix.resetEditor(id);
        const pos: u32 = if (back) 5 else 0;
        try t.expect(ix.setSelectionRange(id, pos, pos));
        const key = if (back) "Backspace" else "Delete";
        for (0..4) |_| ix.keyDown(key, .{});
        try t.expectEqualStrings(if (back) "a" else "d", ix.value(id));
        ix.keyDown("z", primary);
        try t.expectEqualStrings(if (back) "ab\n" else "\ncd", ix.value(id));
        ix.keyDown("z", primary);
        try t.expectEqualStrings("ab\ncd", ix.value(id));
        try ix.setValue(id, "abcd");
        ix.resetEditor(id);
        try t.expect(ix.setSelectionRange(id, if (back) 4 else 0, 2));
        ix.keyDown(key, .{});
        ix.keyDown(key, .{});
        try t.expectEqualStrings(if (back) "a" else "d", ix.value(id));
        ix.keyDown("z", primary);
        try t.expectEqualStrings("abcd", ix.value(id));
    }
}

test "editor undo keeps paste, IME, completion and formatting isolated" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor></textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.focus(id, false);
    const e = try ix.editState(id);
    ix.textInput("a");
    ix.pasteText("b");
    ix.textInput("c");
    ix.setComposition("n", 1);
    ix.setComposition("ni", 2);
    ix.textInput("你");
    ix.textInput("d");
    try ix.applyEditorCompletion(id, "abc你d", "abc你def", "abc你def".len, 1024);
    ix.textInput("g");
    try ix.applyEditorFormat(id, "abc你defg", "abc你 defg", 1024);
    ix.textInput("h");
    for ([_][]const u8{ "abc你 defg", "abc你defg", "abc你def", "abc你d", "abc你", "abc", "ab", "a", "" }) |expected| {
        ix.keyDown("z", primary);
        try t.expectEqualStrings(expected, e.text.items);
    }
    try ix.setValue(id, "old old");
    ix.resetEditor(id);
    ix.keyDown("d", primary);
    ix.keyDown("d", primary);
    try t.expectEqual(1, e.secondary.items.len);
    ix.textInput("a");
    ix.committedText("雪");
    ix.textInput("b");
    // A multiline commit is repeated at both carets. Only a real paste can
    // distribute individual lines between different selections.
    ix.committedText("1\n2");
    try t.expectEqualStrings("a雪b1\n2 a雪b1\n2", e.text.items);
    for ([_][]const u8{ "a雪b a雪b", "a雪 a雪", "a a", "old old" }) |expected| {
        ix.keyDown("z", primary);
        try t.expectEqualStrings(expected, e.text.items);
        try t.expectEqual(1, e.secondary.items.len);
    }
}

test "multi selection occurrence wrap, edits, undo, redo and escape" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>café café2 café café</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    e.anchor = 15;
    e.caret = 15;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.keyDown("d", primary);
    try t.expectEqualStrings("café", e.text.items[e.anchor..e.caret]);
    try t.expectEqual(13, e.anchor);
    ix.keyDown("D", primary);
    try t.expectEqual(19, e.anchor);
    ix.keyDown("d", primary);
    try t.expectEqual(0, e.anchor);
    ix.keyDown("d", primary);
    try t.expectEqual(2, e.secondary.items.len);
    const copy = try e.copySelections(t.allocator);
    defer t.allocator.free(copy);
    try t.expectEqualStrings("café\ncafé\ncafé", copy);
    const Counter = struct {
        fn input(ctx: ?*anyopaque, _: *Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
    };
    var inputs: usize = 0;
    _ = try ix.addListener(id, .input, Counter.input, &inputs);
    ix.textInput("名");
    try t.expectEqual(1, inputs);
    try t.expectEqualStrings("名 café2 名 名", e.text.items);
    try t.expectEqual(3, e.caret);
    ix.textInput("!");
    try t.expectEqualStrings("名! café2 名! 名!", e.text.items);
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings("名 café2 名 名", e.text.items);
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings(" café2  ", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("名! café2 名! 名!", e.text.items);
    ix.keyDown("z", primary);
    try t.expectEqualStrings("café café2 café café", e.text.items);
    try t.expectEqual(2, e.secondary.items.len);
    ix.keyDown("y", primary);
    try t.expectEqualStrings("名! café2 名! 名!", e.text.items);
    ix.keyDown("z", primary);
    ix.pasteText("one\r\ntwo\nthree");
    try t.expectEqualStrings("one café2 two three", e.text.items);
    try t.expectEqual(9, inputs);
    ix.keyDown("Escape", .{});
    try t.expectEqual(0, e.secondary.items.len);
    ix.textInput("!");
    try t.expectEqualStrings("one! café2 two three", e.text.items);
}

test "multi selection explicit substring, cut, maxlength, selection reset and readonly" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor maxlength='7'>abababa</textarea><textarea id='plain'>abab</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const primary = Modifiers{ .meta = true, .ctrl = true };
    e.anchor = 3;
    e.caret = 0;
    ix.keyDown("d", primary);
    try t.expectEqual(4, e.anchor);
    ix.keyDown("d", primary);
    try t.expectEqual(1, e.secondary.items.len);
    ix.textInput("1234");
    try t.expectEqualStrings("abababa", e.text.items);
    try t.expectEqual(0, e.undo.items.len);
    ix.keyDown("x", primary);
    try t.expectEqualStrings("b", e.text.items);
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings("", e.text.items);
    try t.expectEqual(0, e.secondary.items.len);
    ix.keyDown("z", primary);
    try t.expectEqual(1, e.secondary.items.len);
    try ui.doc.setAttribute(id, "readonly", "");
    ix.textInput("n");
    ix.keyDown("Delete", .{});
    ix.keyDown("x", primary);
    try t.expectEqualStrings("b", e.text.items);
    ix.resetEditor(id);
    try t.expectEqual(0, e.secondary.items.len);
    const plain = ui.doc.elementById("plain");
    ix.focus(plain, false);
    ix.keyDown("d", primary);
    try t.expectEqual(0, (try ix.editState(plain)).secondary.items.len);
}

test "multi selection shared lines indent only once, movement and newline" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>x x\n  x</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const primary = Modifiers{ .meta = true, .ctrl = true };
    e.anchor = 0;
    e.caret = 0;
    for (0..3) |_| ix.keyDown("d", primary);
    ix.keyDown("Tab", .{});
    try t.expectEqualStrings("  x x\n    x", e.text.items);
    ix.keyDown("Tab", .{ .shift = true });
    try t.expectEqualStrings("x x\n  x", e.text.items);
    try t.expectEqual(6, e.anchor);
    try t.expectEqual(2, e.secondary.items.len);
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("Tab", .{});
    try t.expectEqualStrings("x  x \n  x ", e.text.items);
    ix.keyDown("Enter", .{});
    try t.expectEqualStrings("x \n x \n\n  x \n  ", e.text.items);
    ix.keyDown("z", primary);
    ix.keyDown("Home", .{});
    try t.expectEqual(1, e.secondary.items.len);
    ix.textInput(">");
    try t.expectEqualStrings(">x  x \n>  x ", e.text.items);
    try ix.setValue(id, "new");
    try t.expectEqual(0, e.secondary.items.len);
}

test "multi selection vertical motion preserves distinct columns through blank lines" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>ab x\n\n123456\na x\n.\n123456</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const primary = Modifiers{ .meta = true, .ctrl = true };
    e.anchor = 3;
    e.caret = 3;
    ix.keyDown("d", primary);
    ix.keyDown("d", primary);
    ix.keyDown("ArrowDown", .{});
    try t.expectEqual(5, e.secondary.items[0].caret);
    try t.expectEqual(18, e.caret);
    ix.textInput("x");
    ix.keyDown("z", primary);
    _ = try ui.update();
    ix.keyDown("ArrowDown", .{});
    try t.expectEqual(10, e.secondary.items[0].caret);
    try t.expectEqual(22, e.caret);
    ix.keyDown("ArrowUp", .{ .shift = true });
    ix.keyDown("ArrowUp", .{ .shift = true });
    const copy = try e.copySelections(t.allocator);
    defer t.allocator.free(copy);
    try t.expectEqualStrings("\n\n1234\n\n.\n123", copy);
    try t.expect(e.secondary.items[0].reversed);
    try t.expectEqual(16, e.caret);
    try t.expectEqual(22, e.anchor);
    ix.keyDown("ArrowDown", .{ .shift = true });
    ix.keyDown("ArrowDown", .{ .shift = true });
    try t.expectEqual(10, e.secondary.items[0].anchor);
    try t.expectEqual(10, e.secondary.items[0].caret);
    try t.expectEqual(22, e.caret);
    ix.textInput("!");
    try t.expectEqualStrings("ab x\n\n1234!56\na x\n.\n123!456", e.text.items);
}

test "multi selection reverse UTF-8 shift motion, undo and overlap" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>éxéxé</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    e.anchor = 2;
    e.caret = 3;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.keyDown("d", primary);
    ix.keyDown("ArrowLeft", .{});
    ix.keyDown("ArrowLeft", .{ .shift = true });
    ix.textInput("a");
    try t.expectEqualStrings("axaxé", e.text.items);
    ix.keyDown("z", primary);
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqual(e.anchor, e.caret);
    try t.expectEqual(2, e.secondary.items[0].anchor);
    try t.expectEqual(2, e.secondary.items[0].caret);
    ix.keyDown("ArrowRight", .{ .shift = true });
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqual(1, e.secondary.items.len);
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqual(0, e.secondary.items.len);
    try t.expectEqual(2, e.anchor);
    try t.expectEqual(8, e.caret);
    ix.textInput("!");
    try t.expectEqualStrings("é!", e.text.items);
}

test "editor minimap click and drag preserve selection, horizontal scroll and keyboard input" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}textarea{width:360px;height:120px;white-space:pre;overflow:auto;padding:5px;border:2px solid black;line-height:15px}</style>
        \\<textarea data-code-editor minimap id="editor"></textarea>
    );
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("editor");
    const ix = &ui.ix;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    for (0..40) |_| try bytes.appendSlice(t.allocator, "abcdef");
    try bytes.append(t.allocator, '\n');
    for (0..99) |_| try bytes.appendSlice(t.allocator, "abc def\n");
    const source = bytes.items;
    try ix.setValue(id, source);
    ix.resetEditor(id);
    ix.focus(id, false);
    _ = try ui.update();
    const e = try ix.editState(id);
    e.anchor = 1;
    e.caret = 3;
    try e.secondary.append(ix.gpa, .{ .anchor = 7, .caret = 9 });
    const g = minimap.geometry(ui.doc, id, ix.contentOrigin(id).?) orelse return error.ExpectedMap;
    const x = g.track.x + g.track.w / 2;
    const y = g.track.y + g.track.h * 0.75;
    const n = ui.doc.node(id);
    try t.expect(ix.scrollTo(id, 24, 0));
    ix.pointerMove(x, y, .{});
    try t.expectEqual(Cursor.pointer, ix.cursor);
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqual(@as(f32, 24), n.scroll_x);
    try t.expectApproxEqAbs(g.scrollForY(y, g.thumb.h / 2), n.scroll_y, 0.01);
    const clicked = n.scroll_y;
    const scroller = ix.wheelTarget(x, y, 0, -10, .{});
    try t.expectEqual(id, scroller);
    try t.expect(ix.continueScroll(scroller, x, y, 0, -10));
    try t.expect(!ix.continueScroll(scroller, -40, -40, 0, -10));
    try t.expectApproxEqAbs(clicked - 20, n.scroll_y, 0.01);
    const moved = minimap.geometry(ui.doc, id, ix.contentOrigin(id).?).?;
    const grab_y = moved.thumb.y + moved.thumb.h / 4;
    ix.pointerMove(x, grab_y, .{});
    try t.expectEqual(Cursor.grab, ix.cursor);
    ix.pointerDown(x, grab_y, 0, .{});
    try t.expectEqual(Cursor.grabbing, ix.cursor);
    try t.expectApproxEqAbs(clicked - 20, n.scroll_y, 0.01);
    ix.pointerMove(0, grab_y - 12, .{});
    try t.expectApproxEqAbs(moved.scrollForY(grab_y - 12, moved.thumb.h / 4), n.scroll_y, 0.01);
    ix.pointerMove(0, -20, .{});
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    ix.pointerUp(0, 190, 0, .{});
    try t.expectApproxEqAbs(g.max_scroll, n.scroll_y, 0.01);
    try t.expectEqual(id, ui.doc.focused);
    try t.expectEqual(0, e.undo.items.len);
    try t.expectEqual(1, e.anchor);
    try t.expectEqual(3, e.caret);
    try t.expectEqual(1, e.secondary.items.len);
    ix.textInput("!");
    try t.expect(std.mem.startsWith(u8, e.text.items, "a!defa!def"));
    _ = try ui.update();
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    ix.pointerDown(x, y, 0, .{});
    ix.cancelPress(0);
    const at_cancel = n.scroll_y;
    ix.pointerMove(0, 0, .{});
    ix.pointerUp(0, 0, 0, .{});
    try t.expectEqual(at_cancel, n.scroll_y);
    try t.expectEqual(1, e.secondary.items.len);
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerUp(10, 10, 0, .{});
    try t.expectEqual(0, e.secondary.items.len);
    try t.expect(e.caret > 10);
}

test "editor minimap readonly, transformed geometry, disabled map and document reuse" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}textarea{transform:translate(80px,20px);width:240px;height:80px;overflow:auto;line-height:15px}</style>
        \\<textarea data-code-editor readonly minimap id="editor">a
        \\b
        \\c
        \\d
        \\e
        \\f
        \\g
        \\h
        \\i
        \\j</textarea>
    );
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("editor");
    const ix = &ui.ix;
    ix.focus(id, false);
    _ = try ui.update();
    const g = minimap.geometry(ui.doc, id, ix.contentOrigin(id).?) orelse return error.ExpectedMap;
    const n = ui.doc.node(id);
    const e = try ix.editState(id);
    e.anchor = 0;
    e.caret = 1;
    const x = g.track.x + g.track.w / 2 + 80;
    const y = g.track.bottom() - 4 + 20;
    ix.pointerDown(x, y, 2, .{});
    ix.pointerUp(x, y, 2, .{});
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    ix.pointerDown(x, y, 0, .{});
    try t.expectEqual(id, ix.drag_minimap);
    try t.expectApproxEqAbs(g.max_scroll, n.scroll_y, 0.01);
    try t.expectEqual(0, e.anchor);
    try t.expectEqual(1, e.caret);
    ix.resetEditor(id);
    ix.pointerMove(x, y - 3, .{});
    ix.pointerUp(x, y - 3, 0, .{});
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    try ui.doc.setAttribute(id, "minimap", "false");
    _ = try ui.update();
    ix.pointerDown(x, y, 0, .{});
    try t.expectEqual(null_id, ix.drag_minimap);
    try t.expectEqual(id, ix.drag_select);
    ix.pointerUp(x, y, 0, .{});
}

test "vertical cursors translate disjoint selections, merge duplicates, and respect first and last rows" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>cat\ndog\nrat\nbat</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const vertical = Modifiers{ .meta = true, .ctrl = true, .alt = true };
    e.anchor = 3;
    e.caret = 0;
    ix.keyDown("ArrowUp", vertical);
    try t.expectEqual(0, e.secondary.items.len);
    try e.secondary.append(ix.gpa, .{ .anchor = 8, .caret = 11 });
    ix.keyDown("ArrowDown", vertical);
    try t.expectEqual(3, e.secondary.items.len);
    try t.expect(e.caret == 4 and e.anchor == 7);
    ix.keyDown("ArrowDown", vertical);
    try t.expectEqual(3, e.secondary.items.len);
    ix.textInput("X");
    try t.expectEqualStrings("X\nX\nX\nX", e.text.items);
    try ix.setValue(id, "12345\nx\n67890");
    ix.resetEditor(id);
    _ = try ui.update();
    e.caret = 4;
    e.anchor = 4;
    ix.keyDown("ArrowDown", vertical);
    ix.keyDown("ArrowDown", vertical);
    ix.keyDown("ArrowDown", vertical);
    try t.expectEqual(2, e.secondary.items.len);
    ix.textInput("!");
    try t.expectEqualStrings("1234!5\nx!\n6789!0", e.text.items);
}

test "select all occurrences respects identifier boundaries and an explicit substring" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>café café2 café</textarea>");
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const all = Modifiers{ .meta = true, .ctrl = true, .shift = true };
    e.anchor = 14;
    e.caret = 14;
    ix.keyDown("L", all);
    try t.expectEqual(1, e.secondary.items.len);
    try t.expectEqual(0, e.secondary.items[0].anchor);
    e.clearSecondary();
    e.anchor = 0;
    e.caret = 5;
    ix.keyDown("l", all);
    try t.expectEqual(2, e.secondary.items.len);
    ix.textInput("x");
    try t.expectEqualStrings("x x2 x", e.text.items);
}

test "editor rapid clicks distinguish word selection from independent and modified clicks" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor>one two three</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const origin = ix.contentOrigin(id).?;
    const e = try ix.editState(id);
    const click = struct {
        fn at(input: *Interaction, x: f32, y: f32, mods: Modifiers) void {
            input.pointerDown(x, y, 0, mods);
            input.pointerUp(x, y, 0, mods);
        }
    }.at;
    const x = origin[0] + 2;
    const y = origin[1] + 6;
    click(ix, x, y, .{});
    click(ix, x, y, .{});
    try t.expectEqualStrings("one", e.text.items[e.anchor..e.caret]);
    click(ix, x + 36, y, .{});
    try t.expectEqual(e.caret, e.anchor);
    ix.keyDown("ArrowLeft", .{});
    click(ix, x + 36, y, .{});
    try t.expectEqual(e.caret, e.anchor);
    click(ix, x, y, .{ .alt = true });
    try t.expectEqual(1, e.secondary.items.len);
    click(ix, x, y, .{ .alt = true });
    try t.expectEqual(0, e.secondary.items.len);
    ix.now += 1;
    click(ix, x, y, .{});
    ix.now += 1;
    click(ix, x, y, .{});
    try t.expectEqual(e.caret, e.anchor);
}

test "line commands keep reversed selections, support undo and respect editing guards" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-code-editor data-language='py'>one\ntwo</textarea>");
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    e.caret = 0;
    e.anchor = 3;
    const primary = Modifiers{ .ctrl = true, .meta = true };
    ix.keyDown("/", primary);
    try t.expectEqualStrings("# one\ntwo", e.text.items);
    try t.expectEqual(2, e.caret);
    try t.expectEqual(5, e.anchor);
    ix.keyDown("z", primary);
    ix.keyDown("ArrowDown", .{ .alt = true });
    try t.expectEqualStrings("two\none", e.text.items);
    try t.expectEqual(4, e.caret);
    try t.expectEqual(7, e.anchor);
    ix.keyDown("z", primary);
    try ui.doc.setAttribute(id, "maxlength", "7");
    ix.keyDown("/", primary);
    ix.keyDown("ArrowDown", .{ .alt = true, .shift = true, .ctrl = @import("builtin").os.tag == .linux });
    try ui.doc.setAttribute(id, "readonly", "");
    ix.keyDown("ArrowDown", .{ .alt = true });
    try t.expectEqualStrings("one\ntwo", e.text.items);
    try t.expectEqual(0, e.undo.items.len);
    try t.expectEqual(1, e.redo.items.len);
}

test "markdown commands table context, mutation and undo are shared by hosts" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='note' markdown>Hello</textarea>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("note");
    const ix = &ui.ix;
    const e = try ix.editState(id);
    try t.expect(ix.markdownCommand(id, "heading2"));
    try t.expectEqualStrings("## Hello", e.text.items);
    try t.expect(ix.markdownCommand(id, "codeblock"));
    try t.expectEqualStrings("```\n## Hello\n```", e.text.items);
    try t.expect(ix.markdownCommand(id, "codeblock"));
    try t.expectEqualStrings("## Hello", e.text.items);
    try t.expect(ix.markdownCommand(id, "heading2"));
    try t.expect(ix.markdownCommand(id, "rule"));
    try t.expectEqualStrings("Hello\n\n---\n\n", e.text.items);
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expect(!ix.markdownInTable(id));
    try t.expect(!ix.markdownCommand(id, "addrow"));
    try t.expect(ix.markdownCommand(id, "table"));
    const initial = "Hello\n\n|  |  |  |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |";
    try t.expectEqualStrings(initial, e.text.items);
    try t.expect(ix.markdownInTable(id));
    try t.expect(ix.markdownCommand(id, "addrow"));
    try t.expectEqualStrings(initial ++ "\n|  |  |  |", e.text.items);
    try t.expect(ix.markdownCommand(id, "addcolumn"));
    ix.textInput("new");
    try t.expect(std.mem.indexOf(u8, e.text.items, "|  | new |  |  |") != null);
    try t.expect(ix.markdownCommand(id, "deletecolumn"));
    try t.expect(ix.markdownCommand(id, "deleterow"));
    try t.expectEqualStrings(initial, e.text.items);
    try t.expect(ix.markdownCommand(id, "deletetable"));
    try t.expectEqualStrings("Hello\n\n", e.text.items);
    try t.expect(!ix.markdownInTable(id));
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings(initial, e.text.items);
    try t.expect(ix.markdownInTable(id));
    try t.expect(ix.markdownCommand(id, "redo"));
    try t.expect(!ix.markdownInTable(id));
}

test "visual markdown escapes document edges without editing until input" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='note' markdown='visual' data-multi-cursor></textarea>");
    ui.resize(500, 250, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("note");
    const ix = &ui.ix;
    ix.focus(id, false);
    const e = try ix.editState(id);
    const primary = Modifiers{ .meta = true, .ctrl = true };
    for ([_][3][]const u8{
        .{ "**bold**", "x**bold**", "**bold**x" },
        .{ "_hi_", "x _hi_", "_hi_x" },
        .{ "[abc](url)", "x[abc](url)", "[abc](url)x" },
        .{ "# title", "x\n# title", "# title\nx" },
        .{ "## **hi**", "x\n## **hi**", "## **hi**\nx" },
        .{ "> hi", "x\n> hi", "> hi\nx" },
        .{ "- hi", "x\n- hi", "- hi\nx" },
        .{ "```js\r\nx\r\n```", "x\r\n```js\r\nx\r\n```", "```js\r\nx\r\n```\r\nx" },
        .{ "~~~\n~~~", "x\n~~~\n~~~", "~~~\n~~~\nx" },
    }) |case| {
        try ix.setValue(id, case[0]);
        _ = try ui.update();
        for ([_][]const u8{ "ArrowLeft", "ArrowUp", "ArrowRight", "ArrowDown" }, 0..) |key, i| {
            const after = i >= 2;
            ix.keyDown(if (after) "End" else "Home", .{});
            const history = e.undo.items.len;
            ix.keyDown(key, .{});
            ix.keyDown(key, .{});
            ix.keyDown(if (after) "Delete" else "Backspace", .{});
            try t.expectEqual(if (after) case[0].len else 0, e.caret);
            try t.expectEqual(e.caret, e.anchor);
            try t.expectEqualStrings(case[0], ix.value(id));
            try t.expectEqual(history, e.undo.items.len);
            ix.textInput("x");
            try t.expectEqualStrings(case[if (after) 2 else 1], ix.value(id));
            try t.expectEqual(if (after) ix.value(id).len else 1, e.caret);
            ix.keyDown("z", primary);
            try t.expectEqualStrings(case[0], ix.value(id));
        }
    }
    try ix.setValue(id, "**hi**");
    ix.keyDown("Home", .{});
    ix.keyDown("ArrowLeft", .{});
    ix.keyDown("ArrowRight", .{});
    ix.textInput("y");
    try t.expectEqualStrings("**yhi**", ix.value(id));
    ix.keyDown("End", .{});
    ix.keyDown("ArrowDown", .{});
    ix.setComposition("n", 1);
    ix.textInput("你");
    try t.expectEqualStrings("**yhi**你", ix.value(id));
}

test "visual markdown navigation, selection edits and clipboard preserve source links" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='note' markdown='visual'></textarea>");
    ui.resize(500, 250, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("note");
    const ix = &ui.ix;
    const src = "## [abc](https://a.test) z";
    const primary = Modifiers{ .meta = true, .ctrl = true };
    const Clipboard = struct {
        bytes: [64]u8 = undefined,
        len: usize = 0,
        fn write(ctx: ?*anyopaque, value: []const u8) void {
            const clipboard: *@This() = @ptrCast(@alignCast(ctx.?));
            clipboard.len = value.len;
            @memcpy(clipboard.bytes[0..value.len], value);
        }
    };
    var clipboard = Clipboard{};
    ix.host = .{ .ctx = &clipboard, .clipboard_write = Clipboard.write };
    try ix.setValue(id, src);
    ix.focus(id, false);
    const e = try ix.editState(id);
    ix.keyDown("Home", .{});
    try t.expectEqual(4, e.caret);
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqualStrings("b", e.text.items[e.anchor..e.caret]);
    ix.textInput("é");
    try t.expectEqualStrings("## [aéc](https://a.test) z", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    try t.expectEqualStrings("b", e.text.items[e.anchor..e.caret]);
    ix.keyDown("Home", .{});
    for (0..3) |_| ix.keyDown("ArrowRight", .{ .shift = true });
    ix.pasteText("label");
    try t.expectEqualStrings("## [label](https://a.test) z", ix.value(id));
    ix.keyDown("z", primary);
    ix.keyDown("End", .{});
    ix.keyDown("ArrowLeft", .{});
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings("## [abc](https://a.test)z", ix.value(id));
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings("## [ab](https://a.test)z", ix.value(id));
    ix.keyDown("a", primary);
    ix.keyDown("c", primary);
    try t.expectEqualStrings("abz", clipboard.bytes[0..clipboard.len]);
    ix.keyDown("x", primary);
    try t.expectEqualStrings("", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("## [ab](https://a.test)z", ix.value(id));
    try ui.doc.setAttribute(id, "markdown", "true");
    ix.keyDown("Home", .{});
    try t.expectEqual(0, e.caret);
    ix.keyDown("a", primary);
    ix.keyDown("c", primary);
    try t.expectEqualStrings(ix.value(id), clipboard.bytes[0..clipboard.len]);
}

test "visual markdown delete and IME replacement each undo as one edit" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='note' markdown='visual'></textarea>");
    ui.resize(500, 250, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    const id = ui.doc.elementById("note");
    const primary = Modifiers{ .meta = true, .ctrl = true };
    try ix.setValue(id, "**hi**!");
    ix.focus(id, false);
    const e = try ix.editState(id);
    ix.keyDown("Home", .{});
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings("**i**!", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("**hi**!", ix.value(id));
    try t.expectEqual(2, e.caret);
    try t.expectEqual(e.caret, e.anchor);
    ix.keyDown("ArrowRight", .{ .shift = true });
    ix.setComposition("n", 1);
    ix.setComposition("ni", 2);
    ix.textInput("你");
    try t.expectEqualStrings("**你i**!", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("**hi**!", ix.value(id));
}

test "peer code edits preserve directed UTF-8 selections, scroll and focus without changing model reset" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='code' data-code-editor></textarea><button id='other'></button>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("code");
    const other = ui.doc.elementById("other");
    ui.ix.focus(other, false);
    try ui.ix.setValue(id, "x🐇 é\nok");
    try t.expect(ui.ix.setSelectionRange(id, 5, 1));
    const e = try ui.ix.editState(id);
    try e.secondary.append(ui.gpa, .{ .anchor = 6, .caret = 8 });
    ui.doc.node(id).scroll_x = 8;
    ui.doc.node(id).scroll_y = 17;
    try ui.ix.setPeerValue(id, "αx🐇 é\nok");
    try t.expectEqual(other, ui.doc.focused);
    try t.expectEqual(8, ui.doc.node(id).scroll_x);
    try t.expectEqual(17, ui.doc.node(id).scroll_y);
    try t.expectEqual(7, e.anchor);
    try t.expectEqual(3, e.caret);
    const selected = try e.copySelections(t.allocator);
    defer t.allocator.free(selected);
    try t.expectEqualStrings("🐇\né", selected);
    try ui.ix.setPeerValue(id, "αx");
    try t.expectEqual(3, e.anchor);
    try t.expectEqual(3, e.caret);
    try t.expectEqual(0, e.secondary.items.len);
    try ui.ix.setPeerValue(id, "🐇");
    try t.expectEqual(4, e.caret);
    try t.expect(ui.ix.setSelectionRange(id, 0, 4));
    try ui.ix.setValue(id, "new model");
    try t.expectEqual(9, e.caret);
    try t.expectEqual(9, e.anchor);
}

test "programmatic text selection honors UTF-8 boundaries and direction without taking focus" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='t'>é🐇</textarea><input disabled id='d'><button id='b'></button>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("t");
    const button = ui.doc.elementById("b");
    ui.ix.focus(button, false);
    try t.expect(ui.ix.setSelectionRange(id, 6, 2));
    try t.expectEqual(button, ui.doc.focused);
    try t.expect(!ui.ix.setSelectionRange(id, 1, 2));
    try t.expect(!ui.ix.setSelectionRange(id, 2, 5));
    try t.expect(!ui.ix.setSelectionRange(id, 7, 0));
    try t.expect(!ui.ix.setSelectionRange(button, 0, 0));
    try t.expect(!ui.ix.setSelectionRange(ui.doc.elementById("d"), 0, 0));
    const e = try ui.ix.editState(id);
    try t.expectEqual(@as(u32, 6), e.anchor);
    try t.expectEqual(@as(u32, 2), e.caret);
}

test "keyboard focus preserves terminal selection and selects ordinary field text" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea readonly data-gpu-terminal id='term'></textarea><input id='query'>");
    const ix = &ui.ix;
    const term = ui.doc.elementById("term");
    const query = ui.doc.elementById("query");
    try ix.setViewportWithCursor(term, "Codex", &.{}, 2);
    try ix.setValue(query, "find");
    try t.expect(ix.setSelectionRange(term, 3, 1));
    ix.focus(query, true);
    const field = try ix.editState(query);
    try t.expect(field.anchor == 0 and field.caret == 4);
    ix.focus(term, true);
    const screen = try ix.editState(term);
    try t.expect(screen.anchor == 3 and screen.caret == 1);
    ix.blur();
    try t.expect(ix.setSelectionRange(term, 2, 2));
    ix.focus(term, true);
    try t.expect(screen.anchor == 2 and screen.caret == 2);
}

test "IME on styled viewport follows the live cursor independently of selection" {
    const t = std.testing;
    const Sink = struct {
        rect: ?geom.Rect = null,
        fn report(ptr: ?*anyopaque, r: geom.Rect) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.rect = r;
        }
    };
    var sink: Sink = .{};
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<style>body{margin:0}textarea{width:240px;height:80px;padding:0;line-height:18px}</style><textarea data-gpu-terminal readonly id='term'></textarea>");
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("term");
    const ix = &ui.ix;
    ix.host.ctx = &sink;
    ix.host.ime_rect = Sink.report;
    ix.focus(id, false);
    const text = "ab界x\nsecond";
    try ix.setViewportWithCursor(id, text, &.{}, 2);
    _ = try ui.update();
    const cell = sink.rect.?;
    try t.expect(cell.x > 0);
    try t.expect(ix.setSelectionRange(id, text.len, 7));
    _ = try ui.update();
    try t.expectEqual(cell, ix.caretBounds(id).?);
    try t.expectEqual(cell, sink.rect.?);
    sink.rect = null;
    try ix.setViewportWithCursor(id, text, &.{}, 9);
    _ = try ui.update();
    const next = sink.rect.?;
    try t.expect(next.y > cell.y);
    try t.expectError(error.InvalidRange, ix.setViewportWithCursor(id, text, &.{}, 4));
    try t.expectError(error.InvalidRange, ix.setViewportWithCursor(id, text, &.{}, text.len + 1));
    try t.expectEqual(next, ix.caretBounds(id).?);
    try ix.setViewport(id, text, &.{});
    _ = try ui.update();
    try t.expect(sink.rect.?.x < next.x);
    const edit = try ix.editState(id);
    try t.expectEqual([2]u32{ text.len, 7 }, [2]u32{ edit.anchor, edit.caret });
}

test "follow-tail output between pointer down and first move retains the selection origin" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<style>body{margin:0}textarea{width:240px;height:80px;padding:0;line-height:18px}</style><textarea data-follow-tail readonly id='term'></textarea>");
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("term");
    const ix = &ui.ix;
    try ix.setViewport(id, "first output", &.{});
    _ = try ui.update();
    ix.pointerDown(3, 8, 0, .{});
    try t.expectEqual(id, ix.drag_select);
    const edit = try ix.editState(id);
    const origin = edit.anchor;
    try t.expectEqual(origin, edit.caret);
    try ix.setViewport(id, "first output\nsecond output", &.{});
    _ = try ui.update();
    ix.pointerMove(50, 8, .{});
    ix.pointerUp(50, 8, 0, .{});
    try t.expectEqual(origin, edit.anchor);
    try t.expect(edit.caret > origin and edit.caret <= "first output".len);
}

test "multi selection in Notes preserves visual delimiters and excludes hidden targets" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-multi-cursor data-markdown-syntax markdown='visual'></textarea>");
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const original = "**cat** [cat](https://cat.test)\n\n```ts\nconst cat = 2\n```";
    try ix.setValue(id, original);
    _ = try ui.update();
    ix.focus(id, false);
    const e = try ix.editState(id);
    e.anchor = 3;
    e.caret = 3;
    const primary = Modifiers{ .meta = true, .ctrl = true };
    ix.keyDown("d", primary);
    ix.keyDown("d", primary);
    try t.expectEqual(1, e.secondary.items.len);
    ix.keyDown("l", .{ .meta = true, .ctrl = true, .shift = true });
    try t.expectEqual(2, e.secondary.items.len);
    const copy = try ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(copy);
    try t.expectEqualStrings("cat\ncat\ncat", copy);
    ix.textInput("fox");
    try t.expectEqualStrings("**fox** [fox](https://cat.test)\n\n```ts\nconst fox = 2\n```", e.text.items);
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings("**fo** [fo](https://cat.test)\n\n```ts\nconst fo = 2\n```", e.text.items);
    ix.keyDown("z", primary);
    ix.keyDown("z", primary);
    try t.expectEqualStrings(original, e.text.items);
    ix.pasteText("one\r\ntwo\nthree");
    try t.expectEqualStrings("**one** [two](https://cat.test)\n\n```ts\nconst three = 2\n```", e.text.items);
    ix.keyDown("Escape", .{});
    try t.expectEqual(0, e.secondary.items.len);
}

test "Notes editor toggles Alt-click carets and types on adjacent lines in both modes" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='src' data-multi-cursor style='width:320px;height:170px'>one two\nred fox</textarea>");
    ui.resize(400, 300, 1);
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    const e = try ix.editState(id);
    for ([_][]const u8{ "false", "visual" }) |mode| {
        try ui.doc.setAttribute(id, "markdown", mode);
        try ix.setValue(id, "one two\nred fox");
        _ = try ui.update();
        ix.now += 1;
        const origin = ix.contentOrigin(id).?;
        const x = origin[0] + 2;
        const y = origin[1] + 6;
        ix.pointerDown(x, y, 0, .{});
        ix.pointerUp(x, y, 0, .{});
        for ([_]usize{ 1, 0 }) |count| {
            ix.pointerDown(x + 36, y, 0, .{ .alt = true });
            ix.pointerUp(x + 36, y, 0, .{ .alt = true });
            try t.expectEqual(count, e.secondary.items.len);
        }
        ix.keyDown("ArrowDown", .{ .meta = true, .ctrl = true, .alt = true });
        try t.expectEqual(1, e.secondary.items.len);
        ix.textInput("!");
        try t.expectEqualStrings("!one two\n!red fox", e.text.items);
        ix.keyDown("Escape", .{});
    }
}

test "markdown language edits both presentations without consuming the selection" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    const ix = &ui.ix;
    ui.resize(480, 380, 1);
    const source = "~~~\r\nβ\r\n~~~\r\n\n```js abc()```";
    for ([_][]const u8{ "visual", "false" }) |mode| {
        try ui.setHtml("<textarea style='width:420px;height:310px;white-space:pre-wrap' id='a' markdown='visual' data-markdown-syntax data-multi-cursor></textarea>");
        const id = ui.doc.elementById("a");
        try ui.doc.setAttribute(id, "markdown", mode);
        try ix.setValue(id, source);
        _ = try ui.update();
        const origin = ix.contentOrigin(id).?;
        const hit = ix.markdownCodeAt(id, origin[0] + 25, origin[1] + 7) orelse return error.MissingCode;
        try t.expectEqualStrings("text", hit.language);
        const e = try ix.editState(id);
        ix.focus(id, false);
        const start = std.mem.indexOf(u8, e.text.items, "β").?;
        const tail = std.mem.indexOf(u8, e.text.items, "abc").?;
        try t.expect(ix.setSelectionRange(id, @intCast(start + 2), @intCast(start)));
        try e.secondary.append(ix.gpa, .{ .anchor = @intCast(tail), .caret = @intCast(tail + 3) });
        try t.expect(!ix.markdownSetLanguage(id, 1, "rust"));
        try t.expect(!ix.markdownSetLanguage(id, 0, "js\ninvalid"));
        try t.expect(ix.markdownSetLanguage(id, hit.start, "rust"));
        try t.expect(std.mem.startsWith(u8, e.text.items, "~~~rust"));
        try t.expectEqual(start + 6, e.anchor);
        try t.expectEqual(start + 4, e.caret);
        try t.expectEqual(tail + 7, e.secondary.items[0].caret);
        _ = try ui.update();
        const second = std.mem.indexOf(u8, e.text.items, "```js").?;
        try t.expect(ix.markdownSetLanguage(id, @intCast(second), "text"));
        _ = try ui.update();
        try t.expectEqual(2, layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.markdown_fences.len);
        try t.expect(std.mem.endsWith(u8, e.text.items, "```text abc()```"));
        ix.keyDown("z", .{ .ctrl = true, .meta = true });
        try t.expect(std.mem.endsWith(u8, e.text.items, "```js abc()```"));
        ix.keyDown("z", .{ .ctrl = true, .meta = true });
        try t.expectEqual(start + 2, e.anchor);
        try t.expectEqual(tail + 3, e.secondary.items[0].caret);
    }
}
