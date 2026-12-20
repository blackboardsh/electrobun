//! Input handling: hit testing, hover/active/focus state, DOM-style event
//! dispatch (target + bubbling), scrolling, keyboard focus navigation, form
//! control default actions and text editing for <input>/<textarea>.
const std = @import("std");
const dom = @import("dom.zig");
const geom = @import("geom.zig");
const style_mod = @import("style.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const minimap = @import("minimap.zig");
const inline_mod = @import("inline.zig");
const range_mod = @import("range.zig");
const visual_md = @import("markdown_edit.zig");
const TextOffset = inline_mod.TextOffset;

const Allocator = std.mem.Allocator;
const Document = dom.Document;
const NodeId = dom.NodeId;
const null_id = dom.null_id;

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

    pub fn bubbles(t: EventType) bool {
        return switch (t) {
            .pointerenter, .pointerleave, .focus, .blur, .scroll, .toggle, .resize => false,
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
    _pad: u3 = 0,

    /// the platform's primary shortcut modifier (cmd on macOS, ctrl elsewhere)
    pub fn primary(m: Modifiers) bool {
        return if (@import("builtin").os.tag == .macos) m.meta else m.ctrl;
    }
};

pub const Event = struct {
    type: EventType,
    target: NodeId,
    current_target: NodeId = null_id,
    /// window coordinates (CSS px)
    x: f32 = 0,
    y: f32 = 0,
    button: u8 = 0,
    buttons: u8 = 0,
    detail: u32 = 0,
    mods: Modifiers = .{},
    delta_x: f32 = 0,
    delta_y: f32 = 0,
    /// W3C `key` value ("a", "Enter", "ArrowLeft", ...)
    key: []const u8 = "",
    from_clipboard: bool = false,
    /// input text (input/beforeinput/composition)
    data: []const u8 = "",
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

/// Text editing state of one text control.
pub const EditState = struct {
    suggestion: []const u8 = "",
    suggestion_at: u32 = 0,
    styled: bool = false,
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
    /// IME composition range (marked text), if composing
    composing: ?[2]u32 = null,
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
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
    const Snapshot = struct {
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
        e.secondary.clearRetainingCapacity();
        e.whole_word = false;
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
        const ranges = try e.orderedRanges(a);
        defer a.free(ranges);
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(a);
        for (ranges) |r| {
            if (r.caret > e.text.items.len or r.anchor >= r.caret) continue;
            if (result.items.len > 0) try result.append(a, '\n');
            try result.appendSlice(a, e.text.items[r.anchor..r.caret]);
        }
        return result.toOwnedSlice(a);
    }

    fn dropSuggestion(e: *EditState, gpa: Allocator) void {
        gpa.free(e.suggestion);
        e.suggestion = "";
    }

    fn deinit(e: *EditState, gpa: Allocator) void {
        e.dropSuggestion(gpa);
        e.secondary.deinit(gpa);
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
    request_frame: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const Interaction = struct {
    gpa: Allocator,
    doc: *Document,
    L: *layout.Layout,
    dl: *paint.DisplayList,
    host: Host = .{},
    listeners: std.ArrayList(Listener) = .empty,
    next_listener: u32 = 1,
    /// all events are also reported here (bindings that queue events)
    sink: ?*const fn (ctx: ?*anyopaque, ev: *const Event) void = null,
    sink_ctx: ?*anyopaque = null,
    edits: std.AutoHashMapUnmanaged(NodeId, *EditState) = .empty,

    pointer_x: f32 = -1,
    pointer_y: f32 = -1,
    buttons: u8 = 0,
    down_target: NodeId = null_id,
    /// An opt-in drag source can observe the rest of its gesture after
    /// pointer dispatch without stealing events from the actual target.
    drag_observer: ?DragObserver = null,
    task_press: ?TaskPress = null,

    last_click_time: f64 = 0,
    last_click_x: f32 = 0,
    last_click_y: f32 = 0,
    last_click_target: NodeId = null_id,
    click_count: u32 = 0,
    cursor: Cursor = .default,
    /// selecting text with the mouse in a text control
    drag_select: NodeId = null_id,
    drag_minimap: NodeId = null_id,
    minimap_grab: f32 = 0,
    /// Range controls keep receiving a drag after the pointer leaves the track.
    drag_range: NodeId = null_id,
    range_start_value: f64 = 0,
    range_drag_offset: f32 = 0,
    range_value_buf: [128]u8 = undefined,
    keyboard_focus: bool = false,
    next_serial: u32 = 0,
    /// open <select> popup: the select, its listbox overlay and highlighted index
    popup_select: NodeId = null_id,
    popup: NodeId = null_id,
    popup_index: usize = 0,
    now: f64 = 0,
    /// time of the last caret movement (blink restarts)
    caret_time: f64 = 0,

    pub fn init(gpa: Allocator, doc: *Document, L: *layout.Layout, dl: *paint.DisplayList) Interaction {
        return .{ .gpa = gpa, .doc = doc, .L = L, .dl = dl };
    }

    pub fn deinit(ix: *Interaction) void {
        ix.listeners.deinit(ix.gpa);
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

    pub fn addListener(ix: *Interaction, node: NodeId, t: EventType, func: *const fn (?*anyopaque, *Event) void, ctx: ?*anyopaque) !u32 {
        const id = ix.next_listener;
        ix.next_listener += 1;
        try ix.listeners.append(ix.gpa, .{ .node = node, .type = t, .func = func, .ctx = ctx, .id = id });
        ix.doc.node(node).listeners |= t.mask();
        return id;
    }

    pub fn removeListener(ix: *Interaction, id: u32) void {
        for (ix.listeners.items, 0..) |l, i| {
            if (l.id == id) {
                _ = ix.listeners.swapRemove(i);
                return;
            }
        }
    }

    /// Remove all listeners of a node (when it is destroyed).
    pub fn removeNodeListeners(ix: *Interaction, node: NodeId) void {
        if (ix.drag_observer) |drag| {
            if (drag.source == node or ix.down_target == node) ix.notifyDrag(null);
        }
        if (ix.drag_range == node) ix.drag_range = null_id;
        if (ix.drag_minimap == node) ix.drag_minimap = null_id;
        var i: usize = 0;
        while (i < ix.listeners.items.len) {
            if (ix.listeners.items[i].node == node) _ = ix.listeners.swapRemove(i) else i += 1;
        }
        if (ix.edits.fetchRemove(node)) |kv| {
            kv.value.deinit(ix.gpa);
            ix.gpa.destroy(kv.value);
        }
    }

    /// Dispatch to target and (if bubbling) its ancestors. Returns false if
    /// the default action was prevented.
    pub fn dispatch(ix: *Interaction, ev: *Event) bool {
        if (ev.target == null_id or ix.doc.get(ev.target) == null) return true;
        if (ev.serial == 0) {
            ix.next_serial +%= 1;
            if (ix.next_serial == 0) ix.next_serial = 1;
            ev.serial = ix.next_serial;
        }
        if (ix.sink) |s| s(ix.sink_ctx, ev);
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
            if (!ev.type.bubbles()) break;
            cur = n.parent;
        }
        for (path_buf[0..n_path]) |id| {
            const n = ix.doc.get(id) orelse continue;
            if (n.listeners & ev.type.mask() != 0) {
                ev.current_target = id;
                var i: usize = 0;
                while (i < ix.listeners.items.len) : (i += 1) {
                    const l = ix.listeners.items[i];
                    if (l.node == id and l.type == ev.type) l.func(l.ctx, ev);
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

    pub fn hitTest(ix: *Interaction, x: f32, y: f32) NodeId {
        const hit = ix.dl.hitTestLive(x, y, ix.doc);
        if (hit != null_id) return hit;
        return ix.bodyOrRoot();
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
        if (!grabbed) ix.scrollMinimap(id, hit);
        return true;
    }

    fn scrollMinimap(ix: *Interaction, id: NodeId, hit: MinimapPoint) void {
        const node = ix.doc.get(id) orelse return;
        const target = hit.map.scrollForY(hit.point.y, ix.minimap_grab * hit.map.thumb.h);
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
        ix.scrollMinimap(id, hit);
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
        const target = ix.hitTest(x, y);
        ix.updateHover(target);
        if (ix.popup != null_id and ix.doc.isInclusiveAncestor(ix.popup, target)) {
            if (ix.optionIndexOf(target)) |idx| ix.highlightPopup(idx);
        }
        // text selection drag
        if (ix.drag_select != null_id and ix.buttons & 1 != 0) {
            if (ix.edits.get(ix.drag_select)) |e| {
                if (ix.offsetAtPoint(ix.drag_select, x, y)) |off| {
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
        ix.updateCursor(target);
    }

    pub fn pointerLeaveWindow(ix: *Interaction) void {
        ix.task_press = null;
        ix.updateHover(null_id);
        ix.pointer_x = -1;
        ix.pointer_y = -1;
    }

    fn updateHover(ix: *Interaction, target_in: NodeId) void {
        const target = if (target_in != null_id and ix.doc.get(target_in) == null) ix.bodyOrRoot() else target_in;
        const old = ix.doc.hovered;
        if (old == target) return;
        if (old != null_id and ix.doc.get(old) == null) ix.doc.hovered = null_id;
        const prev = ix.doc.hovered;
        const common = if (prev != null_id and target != null_id) ix.commonAncestor(prev, target) else null_id;
        if (prev != null_id) {
            var ev = Event{ .type = .pointerout, .target = prev, .related = target, .x = ix.pointer_x, .y = ix.pointer_y };
            _ = ix.dispatch(&ev);
            // pointerleave on each element left (deepest first)
            var cur = prev;
            while (cur != null_id and cur != common) : (cur = ix.doc.node(cur).parent) {
                var lv = Event{ .type = .pointerleave, .target = cur, .related = target, .x = ix.pointer_x, .y = ix.pointer_y };
                _ = ix.dispatch(&lv);
            }
            ix.setChainState(prev, "hover", false, common);
        }
        ix.doc.hovered = target;
        if (target != null_id) {
            ix.setChainState(target, "hover", true, null_id);
            var ev = Event{ .type = .pointerover, .target = target, .related = prev, .x = ix.pointer_x, .y = ix.pointer_y };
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
                var en = Event{ .type = .pointerenter, .target = chain[n], .related = prev, .x = ix.pointer_x, .y = ix.pointer_y };
                _ = ix.dispatch(&en);
            }
        }
    }

    fn updateCursor(ix: *Interaction, target: NodeId) void {
        var c: Cursor = .default;
        if (target != null_id and ix.doc.get(target) != null) {
            const st = style_mod.of(ix.doc, target);
            c = st.cursor;
            if (c == .auto) {
                // auto: text cursor over selectable text controls, else default
                c = if (ix.edits.contains(target) or layout.isTextInput(ix.doc, target)) .text else .default;
            }
        }
        if (ix.drag_minimap != null_id) {
            c = .grabbing;
        } else if (ix.minimapPoint(target, ix.pointer_x, ix.pointer_y)) |hit| {
            if (hit.inside()) c = if (hit.map.max_scroll <= 0) .default else if (hit.map.thumb.contains(hit.point)) .grab else .pointer;
        }
        if (c != ix.cursor) {
            ix.cursor = c;
            if (ix.host.set_cursor) |f| f(ix.host.ctx, c);
        }
    }

    pub fn pointerDown(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers) void {
        ix.pointer_x = x;
        ix.pointer_y = y;
        ix.notifyDrag(null);
        ix.buttons |= @as(u8, 1) << @intCast(@min(button, 7));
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
        ix.updateHover(target);
        ix.down_target = target;
        ix.task_press = null;
        var ev = Event{ .type = .pointerdown, .target = target, .x = x, .y = y, .button = button, .buttons = ix.buttons, .mods = mods };
        const proceed = ix.dispatch(&ev);
        if (!proceed) ix.notifyDrag(null);
        if (target == null_id) return;
        ix.setChainState(target, "active", true, null_id);
        ix.doc.active = target;
        if (!proceed) return;
        if (button == 0) {
            // window drag regions
            if (ix.inDragRegion(x, y)) {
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
                    if (ix.offsetAtPoint(focus_target, x, y)) |off| {
                        if (mods.alt and !mods.ctrl and !mods.meta and !mods.shift and ix.codeEditor(focus_target)) {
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
            }
        }
        if (button == 2) {
            var cm = Event{ .type = .contextmenu, .target = target, .x = x, .y = y, .button = button, .mods = mods };
            _ = ix.dispatch(&cm);
        }
    }

    /// End a press without a release event or click (the gesture was taken
    /// over, e.g. by a window drag).
    pub fn cancelPress(ix: *Interaction, button: u8) void {
        ix.notifyDrag(null);
        ix.task_press = null;
        ix.buttons &= ~(@as(u8, 1) << @intCast(@min(button, 7)));
        if (ix.doc.active != null_id and ix.doc.get(ix.doc.active) != null) ix.setChainState(ix.doc.active, "active", false, null_id);
        ix.doc.active = null_id;
        ix.down_target = null_id;
        ix.drag_select = null_id;
        ix.drag_range = null_id;
        if (ix.drag_minimap != null_id) {
            ix.drag_minimap = null_id;
            ix.updateCursor(ix.hitTest(ix.pointer_x, ix.pointer_y));
        }
    }

    pub fn pointerUp(ix: *Interaction, x: f32, y: f32, button: u8, mods: Modifiers) void {
        const moved = ix.pointer_x != x or ix.pointer_y != y;
        ix.pointer_x = x;
        ix.pointer_y = y;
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
        ix.buttons &= ~(@as(u8, 1) << @intCast(@min(button, 7)));
        const target = ix.hitTest(x, y);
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
        if (mods.alt and ix.doc.get(click_target) != null and ix.codeEditor(click_target)) {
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
                if (ix.click_count == 2) selectWord(e) else {
                    e.anchor = 0;
                    e.caret = @intCast(e.text.items.len);
                }
                ix.touchCaret(click_target);
            }
        }
        ix.click(click_target, x, y, mods, ix.click_count);
    }

    /// Synthesize a click (also used for keyboard activation).
    pub fn click(ix: *Interaction, target: NodeId, x: f32, y: f32, mods: Modifiers, count: u32) void {
        ix.dispatchClick(target, x, y, mods, count, null);
    }

    fn dispatchClick(ix: *Interaction, target: NodeId, x: f32, y: f32, mods: Modifiers, count: u32, task: ?TaskPress) void {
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
            ix.textChanged(target);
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
            if (n.tag == w.summary) {
                const p = n.parent;
                if (p != null_id and doc.node(p).tag == w.details) {
                    if (doc.node(p).hasAttr(w.open)) {
                        doc.removeAttribute(p, "open") catch {};
                    } else doc.setAttribute(p, "open", "") catch {};
                    _ = ix.fire(.toggle, p);
                }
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
        const target = ix.hitTest(x, y);
        var ev = Event{ .type = .wheel, .target = target, .x = x, .y = y, .delta_x = dx, .delta_y = dy, .mods = mods };
        if (!ix.dispatch(&ev)) return;
        // shift+wheel scrolls horizontally
        var sx = dx;
        var sy = dy;
        if (mods.shift and sx == 0) {
            sx = sy;
            sy = 0;
        }
        _ = ix.scrollBy(target, sx, sy);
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
        n.scroll_x = nx;
        n.scroll_y = ny;
        ix.doc.needs_paint = true;
        _ = ix.fire(.scroll, id);
        ix.requestFrame();
        return true;
    }

    /// Scroll the nearest scrollable ancestor(s) of `from`. Returns true if anything moved.
    pub fn scrollBy(ix: *Interaction, from: NodeId, dx0: f32, dy0: f32) bool {
        var dx = dx0;
        var dy = dy0;
        var cur = from;
        var moved = false;
        while (cur != null_id and (dx != 0 or dy != 0)) : (cur = ix.doc.node(cur).parent) {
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
                moved = true;
                ix.doc.needs_paint = true;
                _ = ix.fire(.scroll, cur);
                // scroll chaining stops at the first container that consumed it
                break;
            }
        }
        if (moved) ix.requestFrame();
        return moved;
    }

    // -----------------------------------------------------------------------
    // Focus
    // -----------------------------------------------------------------------

    pub fn isFocusable(ix: *Interaction, id: NodeId) bool {
        const doc = ix.doc;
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
        if (n.tag == w.button or n.tag == w.select or n.tag == w.textarea or n.tag == w.summary) return true;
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
                if (keyboard and !ix.codeEditor(id) and !ix.markdownField(id)) {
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
        _ = ix.fire(.focusin, id);
    }

    pub fn blur(ix: *Interaction) void {
        const doc = ix.doc;
        const old = doc.focused;
        if (old == null_id or doc.get(old) == null) {
            doc.focused = null_id;
            return;
        }
        doc.focused = null_id;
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
                if (!ix.codeEditor(old)) {
                    live.clearSecondary();
                    if (!ix.markdownField(old)) live.anchor = live.caret;
                }
                live.composing = null;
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
        var cur = doc.root;
        var order: usize = 0;
        while (cur != null_id) : (cur = doc.nextInTree(cur, doc.root)) {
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

    fn isRendered(ix: *Interaction, id: NodeId) bool {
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
        ix.last_click_target = null_id;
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
        var ev = Event{ .type = .keydown, .target = target, .key = key, .mods = mods };
        if (!ix.dispatch(&ev)) return;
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

    /// Committed text input (after IME composition or plain typing).
    pub fn textInput(ix: *Interaction, text: []const u8) void {
        ix.commitText(text, false);
    }

    pub fn pasteText(ix: *Interaction, text: []const u8) void {
        ix.commitText(text, true);
    }

    fn commitText(ix: *Interaction, text: []const u8, from_clipboard: bool) void {
        const doc = ix.doc;
        const id = doc.focused;
        if (id == null_id or !layout.isTextInput(doc, id)) return;
        const e = ix.editState(id) catch return;
        if (ix.editBlocked(id)) return;
        var filtered: std.ArrayList(u8) = .empty;
        defer filtered.deinit(ix.gpa);
        const multiline = doc.node(id).tag == doc.atoms.textarea;
        for (text) |c| {
            if (c == '\r') continue;
            if (c == '\n' and !multiline) continue;
            if (c < 0x20 and c != '\n' and c != '\t') continue;
            filtered.append(ix.gpa, c) catch return;
        }
        if (filtered.items.len == 0 and e.composing == null) return;
        var bi = Event{ .type = .beforeinput, .target = id, .data = filtered.items, .from_clipboard = from_clipboard };
        if (!ix.dispatch(&bi) or doc.focused != id or ix.edits.get(id) != e or ix.editBlocked(id)) return;
        if (e.secondary.items.len != 0) {
            ix.multiEdit(id, e, if (from_clipboard) .paste else .insert, filtered.items);
            return;
        }
        if (e.composing) |cr| {
            e.caret = cr[1];
            e.anchor = cr[0];
            e.composing = null;
            ix.replaceSelection(id, e, filtered.items, false);
            var ce = Event{ .type = .compositionend, .target = id, .data = filtered.items };
            _ = ix.dispatch(&ce);
        } else ix.replaceSelection(id, e, filtered.items, true);
    }

    /// IME marked (composing) text; `sel` is the selection within it.
    pub fn setComposition(ix: *Interaction, text: []const u8, sel: u32) void {
        const doc = ix.doc;
        const id = doc.focused;
        if (id == null_id or !layout.isTextInput(doc, id)) return;
        const e = ix.editState(id) catch return;
        if (ix.editBlocked(id)) return;
        const starting = e.composing == null;
        if (starting and e.secondary.items.len > 0) {
            // An IME owns a single marked range. Preserve the pre-composition selections for undo.
            ix.pushUndo(e);
            e.clearSecondary();
        }
        if (e.composing) |cr| {
            e.anchor = cr[0];
            e.caret = cr[1];
        }
        // The first marked range may span several formatted runs. Subsequent
        // IME updates own the inserted bytes and must replace them verbatim.
        var start = e.selection()[0];
        if (starting and ix.visualMarkdown(id)) {
            if (!ix.visualEdit(id, e, .insert, null, text)) return;
            if (ix.edits.get(id) != e or ix.doc.focused != id) return;
            start = e.caret -| @as(u32, @intCast(text.len));
        } else ix.replaceSelection(id, e, text, false);
        if (ix.edits.get(id) != e or ix.doc.focused != id) return;
        const marked = if (ix.visualMarkdown(id)) e.caret -| start else @as(u32, @intCast(text.len));
        if (marked == 0) {
            e.composing = null;
        } else {
            e.composing = .{ start, start + marked };
            e.caret = start + @min(sel, marked);
            e.anchor = e.caret;
        }
        var ev = Event{ .type = if (starting) .compositionstart else .compositionupdate, .target = id, .data = text };
        _ = ix.dispatch(&ev);
        ix.reportImeRect(id);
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
        e.caret = @intCast(e.text.items.len);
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

    pub fn setValue(ix: *Interaction, id: NodeId, v: []const u8) !void {
        if (ix.isRange(id)) {
            const range = ix.rangeOf(id);
            _ = try ix.writeRangeValue(id, range.sanitize(range_mod.number(v) orelse range.midpoint()));
            return;
        }
        const e = try ix.editState(id);
        if (std.mem.eql(u8, e.text.items, v)) return;
        e.text.clearRetainingCapacity();
        try e.text.appendSlice(ix.gpa, v);
        e.clearSecondary();
        e.caret = @intCast(e.text.items.len);
        e.anchor = e.caret;
        e.composing = null;
        ix.textChanged(id);
    }

    /// Update a selectable text viewport whose cursor is drawn by the host.
    /// Runs use ordered, non-overlapping UTF-8 byte ranges.
    /// On a readonly textarea with markdown="ranges", a run with no
    /// foreground or background opts into Markdown. All gaps stay literal.
    pub fn setViewport(ix: *Interaction, id: NodeId, text: []const u8, runs: []const paint.TextRun) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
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
        const end = @max(old_anchor, old_caret);
        const keep_selection = follow and old_anchor != old_caret and end <= text.len and
            std.mem.eql(u8, e.text.items[0..end], text[0..end]);
        const limit = e.tail_limit;
        try ix.setValue(id, text);
        if (keep_selection) {
            e.anchor = old_anchor;
            e.caret = old_caret;
        }
        if (follow) e.tail_limit = limit orelse 0;
        e.styled = true;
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
        if (ix.edits.get(id)) |e| {
            e.dropSuggestion(ix.gpa);
            e.reveal_after_layout = ix.doc.focused == id;
            e.diagnostics.clearRetainingCapacity();
            e.styled = false;
            e.tail_limit = null;
            e.runs.clearRetainingCapacity();
            e.line_starts.clearRetainingCapacity();
            e.position = null;
            e.table_context = null;
        }
        ix.doc.markLayoutDirty(id);
        ix.doc.node(id).flags.text_dirty = true;
        // :placeholder-shown depends on emptiness
        ix.doc.markStyleDirty(id);
        if (ix.doc.focused == id) {
            ix.touchCaret(id);
        } else {
            ix.doc.node(id).scroll_x = 0;
            ix.doc.node(id).scroll_y = 0;
            ix.requestFrame();
        }
    }

    fn touchCaret(ix: *Interaction, id: NodeId) void {
        if (ix.edits.get(id)) |e| e.dropSuggestion(ix.gpa);
        ix.caret_time = ix.now;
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
        e.dropSuggestion(ix.gpa);
        e.clearSecondary();
        ix.clearHistory(&e.undo);
        ix.clearHistory(&e.redo);
        e.composing = null;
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
        const snap = EditState.Snapshot{ .text = copy, .caret = e.caret, .anchor = e.anchor, .secondary = extras, .goal_x = e.goal_x, .whole_word = e.whole_word };
        dest.append(ix.gpa, snap) catch snap.free(ix.gpa);
    }

    fn pushUndo(ix: *Interaction, e: *EditState) void {
        ix.clearHistory(&e.redo);
        ix.snapshot(e, &e.undo, &e.redo);
    }

    fn restore(ix: *Interaction, id: NodeId, e: *EditState, from: *History, to: *History) void {
        if (from.items.len == 0) return;
        e.text.ensureTotalCapacity(ix.gpa, from.items[from.items.len - 1].text.len) catch return;
        const snap = from.pop().?;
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
        ix.textChanged(id);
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
        if (primary.anchor == primary.caret) {
            selectWord(e);
            if (e.anchor == e.caret) return;
            e.clearSecondary();
            e.whole_word = true;
        } else {
            // Auto-selected identifiers match complete words. An explicitly
            // selected substring can also match inside a larger identifier.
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

    fn addVerticalCaret(ix: *Interaction, id: NodeId, e: *EditState, down: bool) void {
        if (e.composing != null or e.styled) return;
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

    const Motion = enum { left, right, up, down, home, end };
    fn movedRange(ix: *Interaction, id: NodeId, e: *EditState, range: EditState.Selection, move: Motion, mods: Modifiers) EditState.Selection {
        const text = e.text.items;
        const anchor = if (range.reversed) range.caret else range.anchor;
        const caret = if (range.reversed) range.anchor else range.caret;
        const collapse = !mods.shift and anchor != caret;
        const line_mod = @import("builtin").os.tag == .macos and mods.meta;
        const word = if (@import("builtin").os.tag == .macos) mods.alt else mods.ctrl;
        const multiline = ix.doc.node(id).tag == ix.doc.atoms.textarea;
        const vertical = (move == .up or move == .down) and multiline and !line_mod;
        var gx = if (vertical) range.goal_x else null;
        const next: u32 = switch (move) {
            .left => if (collapse) range.anchor else if (line_mod) lineStart(text, caret) else if (word) prevWord(text, caret) else prevChar(text, caret),
            .right => if (collapse) range.caret else if (line_mod) lineEnd(text, caret) else if (word) nextWord(text, caret) else nextChar(text, caret),
            .up, .down => if (vertical) ix.verticalMove(id, e, caret, &gx, move == .down) else if (move == .down) @intCast(text.len) else 0,
            .home => if (multiline and !mods.primary()) lineStart(text, caret) else 0,
            .end => if (multiline and !mods.primary()) lineEnd(text, caret) else @intCast(text.len),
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
        if (ix.visualMarkdown(id)) {
            if (e.composing != null) return;
            const line = @import("builtin").os.tag == .macos and mods.meta;
            const word = if (@import("builtin").os.tag == .macos) mods.alt else mods.ctrl;
            const direction: ?visual_md.Move = switch (move) {
                .left => if (line) .home else if (word) .word_left else .left,
                .right => if (line) .end else if (word) .word_right else .right,
                .home => if (mods.primary()) .start else .home,
                .end => if (mods.primary()) .finish else .end,
                .up => if (line) .start else null,
                .down => if (line) .finish else null,
            };
            const text = e.text.items;
            if (direction) |dir| {
                const next = visual_md.move(ix.gpa, text, .{ .anchor = e.anchor, .caret = e.caret }, dir, mods.shift) catch return;
                e.anchor = next.anchor;
                e.caret = next.caret;
                e.goal_x = null;
            } else {
                const offset = ix.verticalMove(id, e, e.caret, &e.goal_x, move == .down);
                e.caret = visual_md.snap(ix.gpa, text, offset) catch return;
                if (!mods.shift) e.anchor = e.caret;
            }
            e.clearSecondary();
            return ix.touchCaret(id);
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

    const MultiOp = enum { insert, paste, tab, back, back_word, back_line, delete, delete_word, newline };

    // Construct the result in a single forward pass. Reject the entire
    // operation on size/allocator failure. Overlapping deletions coalesce.
    fn multiEdit(ix: *Interaction, id: NodeId, e: *EditState, op: MultiOp, insert: []const u8) void {
        if (ix.editBlocked(id) or e.composing != null or !ix.codeEditor(id)) return;
        const text = e.text.items;
        if (text.len + e.secondary.items.len * @sizeOf(EditState.Selection) > history_limit or !std.unicode.utf8ValidateSlice(insert)) return;
        const max = if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch history_limit else history_limit;
        const limit = @min(history_limit, @max(max, text.len));
        const ranges = e.orderedRanges(ix.gpa) catch return;
        defer ix.gpa.free(ranges);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ix.gpa);
        var parts = std.mem.splitScalar(u8, insert, '\n');
        const split = op == .paste and std.mem.countScalar(u8, insert, '\n') + 1 == ranges.len;
        const primary = e.primaryRange();
        var main: usize = 0;
        var count: usize = 0;
        var pos: u32 = 0;
        for (ranges) |r| {
            var start = r.anchor;
            var end = r.caret;
            if (end > text.len or start > end) return;
            if (start == end) switch (op) {
                .back => start = prevChar(text, start),
                .back_word => start = prevWord(text, start),
                .back_line => start = lineStart(text, start),
                .delete => end = nextChar(text, end),
                .delete_word => end = nextWord(text, end),
                else => {},
            };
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
                if (out.items.len + 1 + indent - begin > limit) return;
                out.append(ix.gpa, '\n') catch return;
                out.appendSlice(ix.gpa, text[begin..indent]) catch return;
            } else {
                const piece = if (split) parts.next().? else insert;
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
        const changed = !std.mem.eql(u8, text, out.items);
        if (changed) {
            ix.pushUndo(e);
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
            var ev = Event{ .type = .input, .target = id, .data = insert };
            _ = ix.dispatch(&ev);
        } else ix.touchCaret(id);
    }

    fn replaceSelection(ix: *Interaction, id: NodeId, e: *EditState, text: []const u8, undoable: bool) void {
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
            e.caret = visual_md.snap(ix.gpa, src, pos) catch return;
            e.anchor = e.caret;
        }
        const len: u32 = @intCast(e.text.items.len);
        const raw = e.selection();
        const sel = [2]u32{ @min(raw[0], len), @min(raw[1], len) };
        if (sel[0] == sel[1] and text.len == 0) return;
        // maxlength
        var insert = text;
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch std.math.maxInt(usize);
            const remaining = max -| (e.text.items.len - (sel[1] - sel[0]));
            if (insert.len > remaining) insert = insert[0..utf8Floor(insert, remaining)];
        }
        if (undoable and !layout.isPassword(ix.doc, id)) ix.pushUndo(e);
        e.clearSecondary();
        e.text.replaceRange(ix.gpa, sel[0], sel[1] - sel[0], insert) catch return;
        e.caret = sel[0] + @as(u32, @intCast(insert.len));
        e.anchor = e.caret;
        e.goal_x = null;
        ix.textChanged(id);
        var ev = Event{ .type = .input, .target = id, .data = insert };
        _ = ix.dispatch(&ev);
    }

    pub const SearchCommand = @import("editor_search.zig").Command;
    /// Find, select, or replace text in a code editor. The host supplies the
    /// document limit and owns the status buffer. Replace All is a single edit.
    pub fn editorCommand(ix: *Interaction, id: NodeId, cmd: SearchCommand, query: []const u8, replacement: []const u8, exact: bool, limit: usize, buf: []u8) ![]const u8 {
        const n = ix.doc.get(id) orelse return error.NoEditor;
        if (!ix.codeEditor(id) or n.hasAttr(ix.doc.atoms.disabled)) return error.NoEditor;
        const e = try ix.editState(id);
        if (e.composing != null) return error.Composing;
        const sel = e.selection();
        const max = if (n.getAttr(ix.doc.atoms.maxlength)) |v| @min(limit, std.fmt.parseInt(usize, v, 10) catch limit) else limit;
        const result = try @import("editor_search.zig").run(ix.gpa, e.text.items, sel[0], sel[1], cmd, query, replacement, exact, @min(max, history_limit));
        if (result.output) |out| {
            defer ix.gpa.free(out);
            if (n.hasAttr(ix.doc.atoms.readonly)) return error.ReadOnly;
            if (e.text.items.len > history_limit) return error.EditTooLarge;
            if (!std.mem.eql(u8, e.text.items, out)) {
                try e.text.ensureTotalCapacity(ix.gpa, out.len);
                ix.pushUndo(e);
                e.text.clearRetainingCapacity();
                e.text.appendSliceAssumeCapacity(out);
                e.clearSecondary();
                e.anchor = @intCast(result.anchor);
                e.caret = @intCast(result.caret);
                e.goal_x = null;
                ix.textChanged(id);
                _ = ix.fire(.input, id);
            }
        }
        if (result.count == 0 and cmd != .go) return "No matches";
        if (ix.doc.get(id) == null) return error.NoEditor;
        const active = try ix.editState(id);
        if (result.caret <= active.text.items.len and result.anchor <= active.text.items.len) {
            active.clearSecondary();
            active.anchor = @intCast(result.anchor);
            active.caret = @intCast(result.caret);
            active.goal_x = null;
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
        const n = ix.doc.get(id) orelse return error.NoEditor;
        // Format-on-save operates on the whole source buffer in either
        // presentation. Only caret-based code operations require raw mode.
        if (!ix.codeField(id) or (cursor != null and ix.visualMarkdown(id)) or ix.editBlocked(id)) return error.ReadOnly;
        const e = try ix.editState(id);
        if (e.composing != null) return error.Composing;
        if (!std.mem.eql(u8, e.text.items, expected)) return error.StaleDocument;
        const changed = !std.mem.eql(u8, expected, replacement);
        if (!changed and cursor == null) return;
        const max = if (n.getAttr(ix.doc.atoms.maxlength)) |v| @min(limit, std.fmt.parseInt(usize, v, 10) catch limit) else limit;
        if (expected.len > history_limit or replacement.len > @min(max, history_limit)) return error.EditTooLarge;
        if (!std.unicode.utf8ValidateSlice(replacement)) return error.InvalidUtf8;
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

    fn codeEditor(ix: *Interaction, id: NodeId) bool {
        // Raw code-editor edits (multi-caret, line commands, auto-indent)
        // cannot safely operate on hidden Markdown delimiter ranges.
        return ix.codeField(id) and !ix.visualMarkdown(id);
    }

    fn codeField(ix: *Interaction, id: NodeId) bool {
        return ix.doc.node(id).tag == ix.doc.atoms.textarea and ix.doc.getAttribute(id, "data-code-editor") != null;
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
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch history_limit;
            if (!dedent and out.items.len > max) return;
        }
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
        if (next.len > text.len) {
            if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
                const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch history_limit;
                if (next.len > max) return;
            }
        }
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
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch std.math.maxInt(usize);
            if (!dedent and e.text.items.len - (edit.end - edit.start) + edit.replacement.len > max) return;
        }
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

    fn visualMarkdown(ix: *Interaction, id: NodeId) bool {
        return ix.doc.node(id).tag == ix.doc.atoms.textarea and std.ascii.eqlIgnoreCase(ix.doc.getAttribute(id, "markdown") orelse "", "visual");
    }

    /// Map visible selections back to Markdown before mutating the document.
    /// Capture the actual caret (not a synthesized deletion range) for undo.
    fn visualEdit(ix: *Interaction, id: NodeId, e: *EditState, action: visual_md.Action, extend: ?visual_md.Move, insert: []const u8) bool {
        if (ix.editBlocked(id) or e.composing != null) return false;
        const src = e.text.items;
        var range = visual_md.Range{ .anchor = e.anchor, .caret = e.caret };
        if (extend) |direction| {
            if (e.anchor == e.caret) {
                range = visual_md.move(ix.gpa, src, range, direction, true) catch return false;
                if (range.anchor == range.caret) return false;
            }
        }
        const result = (visual_md.edit(ix.gpa, src, range, if (extend != null) .insert else action, insert) catch return false) orelse return false;
        defer ix.gpa.free(result.text);
        if (result.caret > result.text.len) return false;
        if (std.mem.eql(u8, src, result.text)) {
            e.anchor = result.caret;
            e.caret = result.caret;
            e.goal_x = null;
            ix.touchCaret(id);
            return true;
        }
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch std.math.maxInt(usize);
            if (result.text.len > max and result.text.len > src.len) return false;
        }
        e.text.ensureTotalCapacity(ix.gpa, result.text.len) catch return false;
        ix.pushUndo(e);
        e.clearSecondary();
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(result.text);
        e.caret = result.caret;
        e.anchor = result.caret;
        e.goal_x = null;
        ix.textChanged(id);
        var ev = Event{ .type = .input, .target = id, .data = insert };
        _ = ix.dispatch(&ev);
        return true;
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
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch std.math.maxInt(usize);
            if (edit.text.len > max and edit.text.len > e.text.items.len) return false;
        }
        if (std.mem.eql(u8, e.text.items, edit.text)) return true;
        e.text.ensureTotalCapacity(ix.gpa, edit.text.len) catch return false;
        ix.pushUndo(e);
        e.clearSecondary();
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(edit.text);
        e.anchor = edit.anchor;
        e.caret = edit.caret;
        e.goal_x = null;
        e.reveal_after_layout = true;
        ix.textChanged(id);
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
        if (ix.doc.node(id).getAttr(ix.doc.atoms.maxlength)) |ml| {
            const max = std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch std.math.maxInt(usize);
            if (size > max and size > e.text.items.len) return false;
        }
        e.text.ensureTotalCapacity(ix.gpa, size) catch return false;
        ix.pushUndo(e);
        e.text.replaceRangeAssumeCapacity(edit.start, edit.end - edit.start, edit.replacement);
        e.clearSecondary();
        e.anchor = edit.anchor;
        e.caret = edit.caret;
        e.goal_x = null;
        e.reveal_after_layout = true;
        ix.textChanged(id);
        _ = ix.fire(.input, id);
        return true;
    }

    fn editKey(ix: *Interaction, id: NodeId, key: []const u8, mods: Modifiers) void {
        const e = ix.editState(id) catch return;
        const doc = ix.doc;
        const multiline = doc.node(id).tag == doc.atoms.textarea;
        const readonly = doc.node(id).hasAttr(doc.atoms.readonly);
        const text = e.text.items;
        const word = if (@import("builtin").os.tag == .macos) mods.alt else mods.ctrl;
        const line_mod = @import("builtin").os.tag == .macos and mods.meta;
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
        if (add_cursor and ix.codeEditor(id) and (eqKey(key, "ArrowUp") or eqKey(key, "ArrowDown"))) {
            ix.addVerticalCaret(id, e, eqKey(key, "ArrowDown"));
            return;
        }
        if (mods.primary() and !mods.alt) {
            if (mods.shift and eqKey(key, "l") and ix.codeEditor(id)) {
                ix.selectAllOccurrences(id, e);
                return;
            }
            if (!mods.shift and (eqKey(key, "b") or eqKey(key, "i"))) {
                _ = ix.markdownCommand(id, if (eqKey(key, "b")) "bold" else "italic");
                return;
            }
            if (!mods.shift and eqKey(key, "d") and ix.codeEditor(id)) {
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
                if (layout.isPassword(doc, id)) return;
                if (e.secondary.items.len != 0) {
                    const clip = e.copySelections(ix.gpa) catch return;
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
                            const clip = visual_md.visible(ix.gpa, text, .{ .anchor = e.anchor, .caret = e.caret }) catch return;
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
        inline for (.{ "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End" }, [_]Motion{ .left, .right, .up, .down, .home, .end }) |name, move| {
            if (std.mem.eql(u8, key, name)) return ix.moveSelections(id, e, move, mods);
        }
        if (std.mem.eql(u8, key, "Backspace")) {
            if (readonly) return;
            if (ix.visualMarkdown(id)) {
                _ = ix.visualEdit(id, e, .backspace, if (line_mod) .home else if (word) .word_left else null, "");
                return;
            }
            if (e.secondary.items.len > 0) return ix.multiEdit(id, e, if (line_mod) .back_line else if (word) .back_word else .back, "");
            const sel = e.selection();
            if (sel[0] == sel[1]) {
                e.anchor = if (line_mod) lineStart(text, e.caret) else if (word) prevWord(text, e.caret) else prevChar(text, e.caret);
            }
            ix.replaceSelection(id, e, "", true);
            return;
        } else if (std.mem.eql(u8, key, "Delete")) {
            if (readonly) return;
            if (ix.visualMarkdown(id)) {
                _ = ix.visualEdit(id, e, .delete, if (word) .word_right else null, "");
                return;
            }
            const sel = e.selection();
            if (e.secondary.items.len > 0) return ix.multiEdit(id, e, if (word) .delete_word else .delete, "");
            if (sel[0] == sel[1]) e.anchor = if (word) nextWord(text, e.caret) else nextChar(text, e.caret);
            ix.replaceSelection(id, e, "", true);
            return;
        } else if (std.mem.eql(u8, key, "Enter")) {
            if (multiline) {
                if (readonly) return;
                if (ix.codeEditor(id)) {
                    if (e.secondary.items.len > 0) return ix.multiEdit(id, e, .newline, "");
                    const pos = e.selection()[0];
                    const start = lineStart(text, pos);
                    var end = start;
                    while (end < pos and (text[end] == ' ' or text[end] == '\t')) end += 1;
                    const insert = std.mem.concat(ix.gpa, u8, &.{ "\n", text[start..end] }) catch return;
                    defer ix.gpa.free(insert);
                    ix.replaceSelection(id, e, insert, true);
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
        return @intCast(utf8Floor(v, @min(at.int(), v.len)));
    }

    fn caretRect(ix: *const Interaction, id: NodeId, il: *const inline_mod.InlineLayout, e: *const EditState) ?inline_mod.InlineLayout.Caret {
        return il.caretAt(id, ix.layoutOffset(id, e, e.caret));
    }

    fn verticalMove(ix: *Interaction, id: NodeId, e: *EditState, caret: u32, goal_x: *?f32, down: bool) u32 {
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
            if (!down and first == 0) return 0;
            if (down and first + 1 == il.lines.len) return @intCast(e.text.items.len);
            const row = il.lines[if (down) first + 1 else first - 1];
            const hit = il.offsetAt(id, gx, row.y + row.h / 2) orelse return caret;
            return ix.valueOffset(id, e, hit);
        }
        const ny = if (down) c.y + c.h * 1.5 else c.y - c.h * 0.5;
        if (ny < 0) return 0;
        if (ny > il.height) return @intCast(e.text.items.len);
        const at = il.offsetAt(id, gx, ny) orelse return caret;
        return ix.valueOffset(id, e, at);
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

    /// Returns a URL borrowed until the next layout. Unlike offsetAtPoint,
    /// this only accepts a glyph inside a visible link label.
    pub fn markdownLinkAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?[]const u8 {
        const span = ix.markdownSpanAt(id, x, y) orelse return null;
        return if (span.action == .url) span.action.url else null;
    }

    fn markdownSpanAt(ix: *Interaction, id: NodeId, x: f32, y: f32) ?@import("markdown.zig").Span {
        const n = ix.doc.get(id) orelse return null;
        if (n.tag != ix.doc.atoms.textarea or n.hasAttr(ix.doc.atoms.disabled) or n.flags.layout_dirty or !@import("markdown.zig").enabled(ix.doc.getAttribute(id, "markdown"))) return null;
        const b = layout.boxOfNode(n) orelse return null;
        const il = b.inline_layout orelse return null;
        if (il.markdown_spans.len == 0 or ix.hitTest(x, y) != id) return null;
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
                for (il.glyphs[f.glyph_start..f.glyph_end]) |g| {
                    const left = f.x + g.x;
                    if (px < left or px >= left + g.advance) continue;
                    for (il.markdown_spans) |span| {
                        if (g.src < span.start) break;
                        if (g.src < span.end) return span;
                    }
                    return null;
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
        // Streaming logs follow new lines and wrapped text on resize, until
        // the reader scrolls back or selects a passage to copy.
        var entries = ix.edits.iterator();
        while (entries.next()) |entry| {
            const edit = entry.value_ptr.*;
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
        if (!e.reveal_after_layout) return;
        e.reveal_after_layout = false;
        ix.ensureCaretVisible(id);
        ix.reportImeRect(id);
    }

    fn ensureCaretVisible(ix: *Interaction, id: NodeId) void {
        const e = ix.edits.get(id) orelse return;
        const node = ix.doc.node(id);
        const b = layout.boxOfNode(node) orelse return;
        const il = b.inline_layout orelse return;
        const c = ix.caretRect(id, il, e) orelse return;
        const cw = b.contentBox().w;
        const ch = b.h - b.border.vertical() - b.padding.vertical();
        node.scroll_x = @min(node.scroll_x, @max(0, il.width - cw + 2));
        node.scroll_y = @min(node.scroll_y, @max(0, il.height - ch));
        if (c.x - node.scroll_x > cw - 2) node.scroll_x = c.x - cw + 2;
        if (c.x - node.scroll_x < 0) node.scroll_x = @max(0, c.x);
        if (c.y + c.h - node.scroll_y > ch) node.scroll_y = c.y + c.h - ch;
        if (c.y - node.scroll_y < 0) node.scroll_y = @max(0, c.y);
    }

    fn reportImeRect(ix: *Interaction, id: NodeId) void {
        const f = ix.host.ime_rect orelse return;
        const e = ix.edits.get(id) orelse return;
        const b = layout.boxOfNode(ix.doc.node(id)) orelse return;
        const il = b.inline_layout orelse return;
        const c = ix.caretRect(id, il, e) orelse return;
        const o = ix.contentOrigin(id) orelse return;
        f(ix.host.ctx, .{ .x = o[0] + c.x - ix.doc.node(id).scroll_x, .y = o[1] + c.y - ix.doc.node(id).scroll_y, .w = 1, .h = c.h });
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

fn utf8Floor(s: []const u8, n: usize) usize {
    var i = @min(n, s.len);
    while (i > 0 and i < s.len and (s[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

fn prevChar(s: []const u8, start: u32) u32 {
    var i = start;
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and (s[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

fn nextChar(s: []const u8, start: u32) u32 {
    var i = start;
    if (i >= s.len) return @intCast(s.len);
    i += 1;
    while (i < s.len and (s[i] & 0xc0) == 0x80) i += 1;
    return i;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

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

fn lineEnd(s: []const u8, start: u32) u32 {
    var i = start;
    while (i < s.len and s[i] != '\n') i += 1;
    return i;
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
    for (0..4) |_| ix.keyDown("z", primary);
    try t.expectEqualStrings("café café2 café café", e.text.items);
    try t.expectEqual(2, e.secondary.items.len);
    ix.keyDown("y", primary);
    try t.expectEqualStrings("名 café2 名 名", e.text.items);
    ix.keyDown("z", primary);
    ix.pasteText("one\r\ntwo\nthree");
    try t.expectEqualStrings("one café2 two three", e.text.items);
    try t.expectEqual(11, inputs);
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
    ix.wheel(x, y, 0, -20, .{});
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
