//! Retained fixed-height virtual rows shared by template and direct DOM hosts.
//! Row labels only ever become text nodes. Never parse row data as markup.
const std = @import("std");
const dom = @import("dom.zig");
const events = @import("events.zig");
const layout = @import("layout.zig");
const Ui = @import("ui.zig").Ui;
const Id = dom.NodeId;
const Allocator = std.mem.Allocator;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn px(n: usize) f32 {
    return @floatFromInt(n);
}
const Row = struct {
    key: []const u8,
    label: []const u8,
    depth: usize,
    closed: bool = false,
    branch: bool = false,
};
/// "summary-rows" presents flat rows as key<TAB>title<TAB>preview<TAB>date<TAB>1|0.
/// Only the visible slots get a subtree. Split metadata on demand to keep
/// the row table as small as the plain list, even with many offscreen rows.
const Summary = struct {
    title: Id,
    pin: Id,
    preview: Id,
    date: Id,

    const clip = "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;pointer-events:none";
    const pin_style = "width:15px;height:15px;flex-shrink:0;pointer-events:none";
    const markup =
        "<div class=\"eb-row-heading\" style=\"display:flex;align-items:center;min-width:0;pointer-events:none\">" ++
        "<span class=\"eb-row-title\" style=\"flex:1;min-width:0;" ++ clip ++ "\">.</span>" ++
        "<svg class=\"eb-row-pin\" aria-hidden=\"true\" viewBox=\"0 0 24 24\" width=\"15\" height=\"15\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.6\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
        "<path d=\"m16 3 5 5-3 1-4 4v4l-3-3-6 6 6-6-3-3h4l4-4z\"/></svg></div>" ++
        "<div class=\"eb-row-preview\" style=\"" ++ clip ++ "\">.</div>" ++
        "<div class=\"eb-row-date\" style=\"" ++ clip ++ "\">.</div>";

    fn textChild(d: *dom.Document, n: *dom.Node) ?Id {
        const text = d.get(n.first_child) orelse return null;
        return if (text.kind == .text) text.id else null;
    }
    fn nodes(d: *dom.Document, id: Id) ?Summary {
        const heading = d.get(d.node(id).first_child) orelse return null;
        const title = d.get(heading.first_child) orelse return null;
        const pin = d.get(title.next) orelse return null;
        const preview = d.get(heading.next) orelse return null;
        const date = d.get(preview.next) orelse return null;
        return .{
            .title = textChild(d, title) orelse return null,
            .pin = pin.id,
            .preview = textChild(d, preview) orelse return null,
            .date = textChild(d, date) orelse return null,
        };
    }
    fn update(s: Summary, d: *dom.Document, id: Id, label: []const u8) !void {
        var fields = std.mem.splitScalar(u8, label, '\t');
        const title = fields.first();
        const preview = fields.next() orelse "";
        const date = fields.next() orelse "";
        const pinned = eq(fields.next() orelse "", "1");
        try d.setText(s.title, title);
        try d.setText(s.preview, preview);
        try d.setText(s.date, date);
        try d.setAttribute(s.pin, "style", if (pinned) pin_style else pin_style ++ ";display:none");
        if (pinned) {
            const name = try std.mem.concat(d.gpa, u8, &.{ title, ", pinned" });
            defer d.gpa.free(name);
            try d.setAttribute(id, "aria-label", name);
        } else try d.setAttribute(id, "aria-label", title);
    }
};

const List = struct {
    ui: *Ui,
    id: Id,
    tree: bool,
    icons: ?IconResolver = null,
    lazy: bool = false,
    summary: bool = false,
    data: []const u8 = "",
    rows: std.ArrayList(Row) = .empty,
    visible: std.ArrayList(usize) = .empty,
    slots: std.ArrayList(Id) = .empty,
    top: Id = 0,
    bottom: Id = 0,
    first: usize = 0,
    count: usize = 0,
    height: usize = 24,
    page: f32 = 0,
    dirty: bool = true,
    changed: bool = true,
    selected: ?usize = null,
    // Keep the selection that is actually on screen across batched key events.
    selection_only: ?struct { previous: ?usize } = null,
    indicator: Id = 0,
    listeners: [7]u32 = @splat(0),
    press: ?struct { slot: Id, row: usize, x: f32, y: f32, drag: bool = false } = null,

    fn destroy(l: *List) void {
        l.releaseObserver();
        const a = l.ui.gpa;
        for (l.listeners) |lid| if (lid != 0) l.ui.ix.removeListener(lid);
        a.free(l.data);
        l.rows.deinit(a);
        l.slots.deinit(a);
        l.visible.deinit(a);
        a.destroy(l);
    }

    fn load(l: *List, source: []const u8, lazy: bool, summary: bool) !void {
        const a = l.ui.gpa;
        l.cancelDrag();
        const data = try a.dupe(u8, source);
        errdefer a.free(data);
        var closed: std.StringHashMapUnmanaged(void) = .empty;
        defer closed.deinit(a);
        for (l.rows.items) |r| if (r.closed) {
            try closed.put(a, r.key, {});
        };
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(a);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        var limit: usize = 0;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const item = if (l.tree and !summary) std.mem.trimStart(u8, line, "\t") else line;
            const split = std.mem.indexOfScalar(u8, item, '\t') orelse item.len;
            if (split == 0) continue;
            const key = item[0..split];
            const depth = @min(64, limit, line.len - item.len);
            const label = if (split == item.len) key else item[split + 1 ..];
            const branch = lazy and label.len >= 2 and label[1] == '\t' and (label[0] == '+' or label[0] == '-');
            try rows.append(a, .{ .key = key, .label = if (branch) label[2..] else label, .depth = depth, .closed = if (lazy) branch and label[0] == '+' else closed.contains(key), .branch = branch });
            limit = depth + 1;
        }
        try l.visible.ensureTotalCapacity(a, rows.items.len);
        l.rows.deinit(a);
        a.free(l.data);
        l.rows = rows;
        l.lazy = lazy;
        l.summary = summary;
        l.data = data;
        l.flatten();
    }
    // A slot is a physical hit target, not the identity of its current row.
    // Even lists without drop handlers can receive a synthesized click after
    // scrolling or replacing the snapshot between press and release.
    fn retirePress(l: *List, keep: usize) void {
        const ix = &l.ui.ix;
        if (ix.down_target == dom.null_id or keep >= l.count) return;
        if (std.mem.indexOfScalar(Id, l.slots.items[keep..l.count], ix.down_target) == null) return;
        ix.down_target = dom.null_id;
        l.cancelDrag();
    }
    fn flatten(l: *List) void {
        l.retirePress(0);
        l.visible.clearRetainingCapacity();
        var hidden_depth: usize = 999;
        for (l.rows.items, 0..) |r, i| {
            if (r.depth > hidden_depth) continue;
            hidden_depth = if (r.closed) r.depth else 999;
            l.visible.appendAssumeCapacity(i);
        }
        l.selection_only = null;
        l.dirty = true;
    }
    fn parent(l: *List, i: usize) bool {
        return l.rows.items[i].branch or (i + 1 < l.rows.items.len and l.rows.items[i + 1].depth > l.rows.items[i].depth);
    }
    fn owns(l: *List, id: Id) bool {
        const node = l.ui.doc.get(id) orelse return false;
        return node.parent == l.id;
    }
    fn intact(l: *List) bool {
        if (!l.owns(l.top) or !l.owns(l.bottom)) return false;
        for (l.slots.items) |id| {
            if (!l.owns(id)) return false;
            if (l.summary) {
                if (Summary.nodes(l.ui.doc, id) == null) return false;
                continue;
            }
            const text = l.ui.doc.get(l.ui.doc.node(id).first_child) orelse return false;
            if (text.kind != .text) return false;
        }
        return true;
    }
    fn styleSelection(l: *List, id: Id, active: bool) !void {
        const d = l.ui.doc;
        try d.setAttribute(id, "aria-selected", if (active) "true" else "false");
        const class = if (l.summary)
            if (active) "eb-row eb-summary-row selected" else "eb-row eb-summary-row"
        else if (active) "eb-row selected" else "eb-row";
        try d.setAttribute(id, "class", class);
    }

    fn refresh(l: *List) !bool {
        const d = l.ui.doc;
        const node = d.node(l.id);
        const box = layout.boxOfNode(node) orelse return false;
        const h = box.contentBox().h;
        if (h <= 0) return false;
        if (l.changed) {
            const data = d.getAttribute(l.id, "rows") orelse "";
            const summary = if (d.getAttribute(l.id, "summary-rows")) |value| !eq(value, "0") and !std.ascii.eqlIgnoreCase(value, "false") else false;
            const lazy = l.tree and !summary and d.getAttribute(l.id, "lazy") != null;
            if (!eq(data, l.data) or lazy != l.lazy or summary != l.summary) try l.load(data, lazy, summary);
            const size = std.fmt.parseInt(usize, d.getAttribute(l.id, "row-height") orelse "24", 10) catch 24;
            l.height = std.math.clamp(size, 12, 512);
            const key = d.getAttribute(l.id, "value") orelse "";
            l.selected = null;
            if (key.len > 0) for (l.visible.items, 0..) |i, v| {
                if (eq(l.rows.items[i].key, key)) {
                    l.selected = v;
                    break;
                }
            };
            if (key.len > 0 and l.selected == null) try d.removeAttribute(l.id, "value");
            l.changed = false;
            l.selection_only = null;
            l.dirty = true;
        }
        // A direct DOM host can replace the contents while retaining the list node.
        if (l.top != 0 and !l.intact()) {
            l.retirePress(0);
            if (l.owns(l.top)) l.ui.destroyNode(l.top);
            if (l.owns(l.bottom)) l.ui.destroyNode(l.bottom);
            for (l.slots.items) |id| if (l.owns(id)) {
                l.ui.destroyNode(id);
            };
            l.top = 0;
            l.count = 0;
            l.slots.clearRetainingCapacity();
            l.selection_only = null;
            l.dirty = true;
        }
        if (l.top == 0) {
            l.top = try d.createElement("div");
            d.appendChild(l.id, l.top);
            l.bottom = try d.createElement("div");
            d.appendChild(l.id, l.bottom);
        }
        l.page = h;
        const n = l.visible.items.len;
        const rh = px(l.height);
        node.scroll_y = std.math.clamp(node.scroll_y, 0, @max(0, px(n) * rh - h));
        // A scroller clips at its padding box. Keep the partially visible
        // row over the top padding, but reveal a selection inside the content.
        const first = @min(n, @as(usize, @intFromFloat(@max(0, node.scroll_y - box.padding.top) / rh)));
        const count = @min(n - first, @as(usize, @intFromFloat(@min(4096, @ceil(box.paddingBox().h / rh) + 1))));
        if (!l.dirty and first == l.first and count == l.count) return false;
        l.retirePress(if (first == l.first) count else 0);
        l.indicate(0);
        // Selection changes need neither slot rebinding nor host icon lookups.
        // A moved viewport or structural update must still bind every slot.
        if (l.selection_only) |pending| {
            if (first == l.first and count == l.count) {
                for ([_]?usize{ pending.previous, l.selected }) |maybe| {
                    const pos = maybe orelse continue;
                    if (pos >= first and pos < first + count)
                        try l.styleSelection(l.slots.items[pos - first], pos == l.selected);
                }
                l.selection_only = null;
                l.dirty = false;
                return true;
            }
            l.selection_only = null;
        }
        var buf: [192]u8 = undefined;
        try d.setAttribute(l.top, "style", try std.fmt.bufPrint(&buf, "height:{d}px", .{first * l.height}));
        try d.setAttribute(l.bottom, "style", try std.fmt.bufPrint(&buf, "height:{d}px", .{(n - first - count) * l.height}));
        while (l.slots.items.len < count) {
            try l.slots.ensureUnusedCapacity(l.ui.gpa, 1);
            const id = try d.createElement("div");
            errdefer l.ui.destroyNode(id);
            d.insertBefore(l.id, id, l.bottom);
            if (l.summary) {
                try @import("html.zig").parseInto(d, id, Summary.markup, .{ .implicit_root = false, .collect_styles = false });
            } else d.appendChild(id, try d.createText(""));
            try d.setAttribute(id, "role", "button");
            l.slots.appendAssumeCapacity(id);
        }
        for (l.slots.items, 0..) |id, s| {
            if (s >= count) {
                try d.setAttribute(id, "hidden", "");
                if (l.summary) {
                    const summary = Summary.nodes(d, id) orelse return error.InvalidSummary;
                    try summary.update(d, id, "");
                } else {
                    const mark = d.node(id).first_child;
                    try d.setText(mark, "");
                    if (l.icons != null and mark != d.node(id).last_child) {
                        try d.removeAttribute(d.node(mark).next, "src");
                        try d.setText(d.node(d.node(id).last_child).first_child, "");
                    }
                }
                // Inline display and component styles outrank the UA hidden
                // rule. Recycled slots must not paint or accept a pointer.
                try d.setAttribute(id, "style", "display:none");
                try d.removeAttribute(id, "aria-label");
                try d.removeAttribute(id, "aria-expanded");
                try d.removeAttribute(id, "aria-selected");
                try d.removeAttribute(id, "class");
                continue;
            }
            try d.removeAttribute(id, "hidden");
            const v = s + first;
            const i = l.visible.items[v];
            const row = l.rows.items[i];
            const branch = l.parent(i);
            const active = l.selected == v;
            try l.styleSelection(id, active);
            if (l.summary) {
                const summary = Summary.nodes(d, id) orelse return error.InvalidSummary;
                try d.setAttribute(id, "style", try std.fmt.bufPrint(&buf, "display:block;box-sizing:border-box;height:{d}px", .{l.height}));
                try summary.update(d, id, row.label);
                continue;
            }
            try d.setAttribute(id, "aria-label", row.label);
            if (branch) try d.setAttribute(id, "aria-expanded", if (row.closed) "false" else "true") else try d.removeAttribute(id, "aria-expanded");
            if (l.icons) |icons| {
                // Keep the slot itself as the hit target for selection, menus and drops.
                const mark = d.node(id).first_child;
                if (mark == d.node(id).last_child) {
                    const image = try d.createElement("img");
                    const text = try d.createText("");
                    const caption = try d.createElement("span");
                    try d.setAttribute(image, "style", "width:16px;height:16px;margin-right:5px;flex-shrink:0;pointer-events:none");
                    try d.setAttribute(caption, "style", "overflow:hidden;white-space:nowrap;text-overflow:ellipsis;pointer-events:none");
                    d.appendChild(caption, text);
                    d.appendChild(id, image);
                    d.appendChild(id, caption);
                }
                const img = d.node(mark).next;
                const text = d.node(d.node(id).last_child).first_child;
                try d.setAttribute(id, "style", try std.fmt.bufPrint(&buf, "display:flex;align-items:center;box-sizing:border-box;height:{d}px;padding-left:{d}px", .{ l.height, (if (branch) @as(usize, 5) else 19) + row.depth * 16 }));
                try d.setText(mark, if (!branch) "" else if (row.closed) "▸  " else "▾  ");
                try d.setAttribute(img, "src", icons.resolve(icons.context, row.label, branch, !row.closed));
                try d.setText(text, row.label);
                continue;
            }
            try d.setAttribute(id, "style", try std.fmt.bufPrint(&buf, "box-sizing:border-box;height:{d}px;line-height:{d}px;padding-left:{d}px", .{ l.height, l.height, 8 + row.depth * 16 }));
            const label = if (branch) try std.mem.concat(l.ui.gpa, u8, &.{ if (row.closed) "▸  " else "▾  ", row.label }) else row.label;
            defer if (branch) l.ui.gpa.free(label);
            try d.setText(d.node(id).first_child, label);
        }
        l.first = first;
        l.count = count;
        l.dirty = false;
        return true;
    }
    fn rowAt(l: *List, target: Id) ?usize {
        const slot = std.mem.indexOfScalar(Id, l.slots.items[0..l.count], target) orelse return null;
        if (l.first + slot >= l.visible.items.len) return null;
        return l.visible.items[l.first + slot];
    }

    fn indicate(l: *List, id: Id) void {
        if (l.indicator == id) return;
        const d = l.ui.doc;
        if (l.indicator != 0 and l.owns(l.indicator)) d.removeAttribute(l.indicator, "data-drop-target") catch {};
        l.indicator = id;
        if (id != 0) d.setAttribute(id, "data-drop-target", "") catch {};
    }
    fn releaseObserver(l: *List) void {
        if (l.ui.ix.drag_observer) |observer| {
            if (observer.source == l.id) l.ui.ix.drag_observer = null;
        }
    }
    fn cancelDrag(l: *List) void {
        l.releaseObserver();
        l.indicate(0);
        const press = l.press orelse return;
        if (l.ui.ix.down_target == press.slot) l.ui.ix.down_target = dom.null_id;
        l.press = null;
    }
    fn externalEnabled(l: *List) bool {
        const attr = l.ui.doc.getAttribute(l.id, "external-drop") orelse return false;
        return !eq(attr, "0") and !std.ascii.eqlIgnoreCase(attr, "false");
    }
    fn observeDrag(ctx: *anyopaque, event: ?*const events.Event) void {
        const l: *List = @ptrCast(@alignCast(ctx));
        const ev = event orelse return l.cancelDrag();
        const press = if (l.press) |*p| p else return;
        const d = l.ui.doc;
        if (l.ui.ix.down_target != press.slot or l.dirty or l.changed or !l.externalEnabled() or !l.owns(press.slot) or
            l.rowAt(press.slot) != press.row or !d.isInclusiveAncestor(d.root, l.id) or d.getAttribute(l.id, "disabled") != null or
            d.get(ev.target) == null or ev.default_prevented) return l.cancelDrag();
        if (d.isInclusiveAncestor(l.id, ev.target)) {
            if (ev.type == .pointerup) l.cancelDrag();
            return;
        }
        l.indicate(0);
        const dx = ev.x - press.x;
        const dy = ev.y - press.y;
        press.drag = press.drag or dx * dx + dy * dy >= 25;
        if (ev.type != .pointerup) return;
        const released = press.*;
        l.cancelDrag();
        if (released.drag) l.drop(released.row, null, true, ev);
    }
    fn pointer(ctx: ?*anyopaque, ev: *events.Event) void {
        const l: *List = @ptrCast(@alignCast(ctx.?));
        const d = l.ui.doc;
        const ix = &l.ui.ix;
        if (ev.type == .pointerleave) return l.indicate(0);
        if (ev.type == .pointerdown or ev.type == .pointerup) l.indicate(0);
        if (ev.type == .pointerdown) l.press = null;
        if (ev.button != 0 or ev.default_prevented or l.changed or l.dirty or d.getAttribute(l.id, "disabled") != null or d.node(l.id).listeners & events.EventType.drop.mask() == 0) return;
        if (ev.type == .pointerdown) {
            l.press = .{ .slot = ev.target, .row = l.rowAt(ev.target) orelse return, .x = ev.x, .y = ev.y };
            if (l.externalEnabled()) ix.drag_observer = .{ .source = l.id, .ctx = l, .notify = observeDrag };
            return;
        }
        var press = l.press orelse return;
        if (press.slot != ix.down_target) return;
        if (l.externalEnabled() and (!l.owns(press.slot) or l.rowAt(press.slot) != press.row)) return l.cancelDrag();
        const dx = ev.x - press.x;
        const dy = ev.y - press.y;
        press.drag = press.drag or dx * dx + dy * dy >= 25;
        if (ev.type == .pointermove) {
            if (press.drag) {
                const dest = l.rowAt(ev.target);
                l.indicate(if (dest != null and dest != press.row) ev.target else 0);
            }
            l.press = press;
            return;
        }
        l.releaseObserver();
        l.press = null;
        if (!press.drag) return;
        // Suppress the synthesized click, including a drag back to the source.
        ix.down_target = dom.null_id;
        const dest = l.rowAt(ev.target);
        if (dest == press.row or (dest == null and ev.target != l.id)) return;
        l.drop(press.row, dest, false, ev);
    }
    fn drop(l: *List, source: usize, dest: ?usize, external: bool, ev: *const events.Event) void {
        const ix = &l.ui.ix;
        // Callbacks can remove the tree or replace its rows during dispatch.
        const a = l.ui.gpa;
        const from = a.dupe(u8, l.rows.items[source].key) catch return;
        defer a.free(from);
        const to = a.dupe(u8, if (dest) |i| l.rows.items[i].key else "") catch return;
        defer a.free(to);
        var result = events.Event{ .type = .drop, .external_drop = external, .target = l.id, .drag_key = from, .data = to, .mods = ev.mods, .x = ev.x, .y = ev.y };
        _ = ix.dispatch(&result);
    }
    fn handle(ctx: ?*anyopaque, ev: *events.Event) void {
        const l: *List = @ptrCast(@alignCast(ctx.?));
        if (ev.type == .keydown and eq(ev.key, "Escape") and l.press != null) {
            if (l.ui.ix.down_target == l.press.?.slot) ev.preventDefault();
            l.cancelDrag();
            return;
        }
        const n = l.visible.items.len;
        if (n == 0 or l.changed or ev.default_prevented or l.ui.doc.getAttribute(l.id, "disabled") != null) return;
        const d = l.ui.doc;
        const key = ev.key;
        var pos = l.selected orelse @min(l.first, n - 1);
        var toggle = false;
        if (ev.type == .click or ev.type == .contextmenu) {
            if (l.dirty) return;
            const s = std.mem.indexOfScalar(Id, l.slots.items[0..l.count], ev.target) orelse return;
            pos = l.first + s;
            // An earlier event can collapse a branch before the next frame.
            if (pos >= n) return;
            if (ev.type == .contextmenu) {
                // Enrich the original bubbling event without selecting or expanding.
                ev.data = l.rows.items[l.visible.items[pos]].key;
                return;
            }
            toggle = true;
        } else {
            const page = @max(1, @as(usize, @intFromFloat(l.page / px(l.height))));
            const i = l.visible.items[pos];
            if (eq(key, "Home")) {
                pos = 0;
            } else if (eq(key, "End")) {
                pos = n - 1;
            } else if (eq(key, "ArrowDown")) {
                if (l.selected != null) pos = @min(pos + 1, n - 1);
            } else if (eq(key, "ArrowUp")) {
                if (l.selected != null) pos -|= 1;
            } else if (eq(key, "PageDown")) {
                pos = @min(n - 1, pos + page);
            } else if (eq(key, "PageUp")) {
                pos -|= page;
            } else if (eq(key, "Enter") or eq(key, " ")) {
                toggle = true;
            } else if (eq(key, "ArrowRight") and l.tree) {
                if (l.parent(i)) {
                    if (l.rows.items[i].closed) toggle = true else if (pos + 1 < n and l.rows.items[l.visible.items[pos + 1]].depth > l.rows.items[i].depth) {
                        pos += 1;
                    }
                }
            } else if (eq(key, "ArrowLeft") and l.tree) {
                if (l.parent(i) and !l.rows.items[i].closed) toggle = true else if (l.rows.items[i].depth != 0) {
                    while (pos > 0 and l.rows.items[l.visible.items[pos]].depth >= l.rows.items[i].depth) pos -= 1;
                }
            } else return;
        }
        ev.preventDefault();
        const idx = l.visible.items[pos];
        const row = &l.rows.items[idx];
        if (toggle and !l.lazy and l.parent(idx)) {
            row.closed = !row.closed;
            l.flatten();
        }
        if (!l.dirty) l.selection_only = .{ .previous = l.selected };
        l.selected = pos;
        l.dirty = true;
        const node = d.node(l.id);
        const y = px(pos) * px(l.height);
        node.scroll_y = @max(0, @min(y, @max(node.scroll_y, y + px(l.height) - l.page)));
        d.setAttribute(l.id, "value", row.key) catch return;
        l.changed = false;
        d.needs_paint = true;
        const id = l.id;
        const ix = &l.ui.ix;
        // A focus or change handler can synchronously replace all rows.
        const a = l.ui.gpa;
        const selected_key = a.dupe(u8, row.key) catch return;
        defer a.free(selected_key);
        ix.focus(id, ev.type == .keydown);
        if (d.get(id) == null) return;
        // Navigation changes the selection. Only activation asks the host to
        // open a document or load/collapse the selected directory.
        var change = events.Event{ .type = .change, .target = id, .detail = @intFromBool(toggle), .data = selected_key };
        _ = ix.dispatch(&change);
    }
};

pub const IconResolver = struct {
    context: *anyopaque,
    resolve: *const fn (*anyopaque, []const u8, bool, bool) []const u8,
};

pub const Registry = struct {
    /// Retained hosts own their declarative children. Only a complete set
    /// of this control's own slots and two spacers may exist in addition.
    pub fn ownsGeneratedChildren(reg: *const Registry, id: Id, extra: usize) bool {
        const list = reg.entries.get(id) orelse return false;
        return list.top != 0 and extra == list.slots.items.len + 2 and list.intact();
    }

    /// Read a mounted row without changing the selection. Keys are borrowed
    /// until the next refresh. Scrolling may rebind a slot to another key.
    pub fn mountedRow(reg: *const Registry, id: Id, index: usize) ?struct { slot: Id, key: []const u8 } {
        const list = reg.entries.get(id) orelse return null;
        if (list.changed or list.dirty or index >= list.count or index >= list.slots.items.len) return null;
        const slot = list.slots.items[index];
        if (!list.owns(slot) or list.first + index >= list.visible.items.len) return null;
        const row = list.visible.items[list.first + index];
        return .{ .slot = slot, .key = list.rows.items[row].key };
    }

    /// Register trusted image keys without interpreting row text as markup.
    /// The context must remain valid until the list is destroyed or rebound.
    pub fn setIcons(reg: *Registry, id: Id, resolver: IconResolver) !void {
        const list = reg.entries.get(id) orelse return error.MissingList;
        list.icons = resolver;
        list.selection_only = null;
        list.dirty = true;
        list.ui.doc.needs_paint = true;
    }

    entries: std.AutoHashMapUnmanaged(Id, *List) = .empty,
    pub fn observe(reg: *Registry, ui: *Ui, kind: dom.MutationKind, id: Id) !void {
        if (kind == .attribute) {
            if (reg.entries.get(id)) |l| l.changed = true;
            return;
        }
        if (kind != .inserted or !ui.doc.node(id).isElement()) return;
        const tag = ui.doc.tagName(id);
        const tree = eq(tag, "file-tree");
        if (!tree and !eq(tag, "virtual-list")) return;
        if (reg.entries.contains(id)) return;
        const l = try ui.gpa.create(List);
        l.* = .{ .ui = ui, .id = id, .tree = tree };
        errdefer l.destroy();
        l.listeners[0] = try ui.ix.addListener(id, .click, List.handle, l);
        l.listeners[1] = try ui.ix.addListener(id, .keydown, List.handle, l);
        l.listeners[2] = try ui.ix.addListener(id, .contextmenu, List.handle, l);
        if (tree) {
            l.listeners[3] = try ui.ix.addListener(id, .pointerdown, List.pointer, l);
            l.listeners[4] = try ui.ix.addListener(id, .pointermove, List.pointer, l);
            l.listeners[5] = try ui.ix.addListener(id, .pointerup, List.pointer, l);
            l.listeners[6] = try ui.ix.addListener(id, .pointerleave, List.pointer, l);
        }
        if (ui.doc.getAttribute(id, "tabindex") == null) try ui.doc.setAttribute(id, "tabindex", "0");
        try reg.entries.put(ui.gpa, id, l);
    }
    pub fn refresh(reg: *Registry, ui: *Ui) !bool {
        var changed = false;
        var it = reg.entries.iterator();
        while (it.next()) |entry| {
            const l = entry.value_ptr.*;
            if (ui.doc.get(l.id) == null) {
                _ = reg.entries.remove(l.id);
                l.destroy();
            } else if (try l.refresh()) changed = true;
        }
        return changed;
    }
    pub fn deinit(reg: *Registry, a: Allocator) void {
        var it = reg.entries.valueIterator();
        while (it.next()) |l| l.*.destroy();
        reg.entries.deinit(a);
    }
};

test "virtual rows - external drop is opt-in, originates at source and never clicks" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}file-tree{display:block;height:100px;width:120px;overflow:auto}</style>
        \\<file-tree id="one" external-drop></file-tree>
        \\<file-tree id="two"></file-tree>
    );
    ui.resize(400, 300, 1);
    const d = ui.doc;
    const ix = &ui.ix;
    const one = d.elementById("one");
    const two = d.elementById("two");
    try d.setAttribute(one, "rows", "a\tAlpha\nb\tBravo\nc\tCharlie\nd\tDelta\ne\tEcho\nf\tFoxtrot");
    try d.setAttribute(two, "rows", "z\tZulu");
    const Record = struct {
        clicks: usize = 0,
        drops: usize = 0,
        external: bool = false,
        target: Id = dom.null_id,
        source_a: bool = false,
        dest_b: bool = false,
        x: f32 = 0,
        y: f32 = 0,
        fn record(ctx: ?*anyopaque, ev: *events.Event) void {
            const rec: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ev.type == .click) {
                rec.clicks += 1;
                return;
            }
            rec.drops += 1;
            rec.external = ev.external_drop;
            rec.target = ev.target;
            rec.source_a = eq(ev.drag_key, "a");
            rec.dest_b = eq(ev.data, "b");
            rec.x = ev.x;
            rec.y = ev.y;
        }
    };
    var record = Record{};
    _ = try ix.addListener(d.documentElement(), .click, Record.record, &record);
    _ = try ix.addListener(one, .drop, Record.record, &record);
    _ = try ix.addListener(two, .drop, Record.record, &record);
    _ = try ui.update();
    const mounted = ui.virtual_lists.mountedRow(one, 0).?;
    try t.expectEqualStrings("a", mounted.key);
    try t.expectEqual(one, d.node(mounted.slot).parent);
    try t.expect(ui.virtual_lists.mountedRow(one, 6) == null);
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerMove(180, 200, .{});
    _ = try ui.update();
    ix.pointerUp(236, 210, 0, .{});
    try t.expectEqual(1, record.drops);
    try t.expect(record.source_a and record.external and !record.dest_b);
    try t.expectEqual(one, record.target);
    try t.expectEqual(236, record.x);
    try t.expectEqual(210, record.y);
    // Release over a sibling tree with no intermediate motion. The host
    // alone determines whether the coordinates identify a valid pane.
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerUp(20, 112, 0, .{});
    try t.expectEqual(2, record.drops);
    try t.expect(record.source_a and record.external);
    try t.expectEqual(one, record.target);
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerUp(20, 36, 0, .{});
    try t.expectEqual(3, record.drops);
    try t.expect(!record.external and record.source_a and record.dest_b);
    // Escape, press cancellation and below-threshold releases are inert.
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerMove(195, 12, .{});
    ix.keyDown("Escape", .{});
    ix.pointerUp(195, 12, 0, .{});
    ix.pointerDown(20, 12, 0, .{});
    ix.cancelPress(0);
    ix.pointerUp(200, 12, 0, .{});
    ix.pointerDown(119, 12, 0, .{});
    try t.expect(ix.drag_observer != null);
    ix.pointerUp(121, 12, 0, .{});
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerMove(195, 12, .{});
    ix.pointerUp(20, 12, 0, .{});
    try t.expectEqual(3, record.drops);
    try t.expectEqual(0, record.clicks);
    // Ordinary clicks and non-opted-in trees retain their behavior.
    ix.pointerDown(20, 12, 0, .{});
    ix.pointerUp(20, 12, 0, .{});
    try t.expectEqual(1, record.clicks);
    _ = try ui.update();
    ix.pointerDown(20, 112, 0, .{});
    ix.pointerUp(210, 200, 0, .{});
    try t.expectEqual(3, record.drops);
    // Recycled slots, data reloads and destroyed nodes must never leak
    // the original source identity into a subsequent release.
    ix.pointerDown(20, 12, 0, .{});
    try t.expect(ix.drag_observer != null);
    ix.wheel(20, 12, 0, 40, .{});
    _ = try ui.update();
    ix.pointerUp(200, 12, 0, .{});
    try t.expectEqual(3, record.drops);
    ix.pointerDown(20, 12, 0, .{});
    try t.expect(ix.drag_observer != null);
    try d.setAttribute(one, "rows", "new\tReplacement");
    try t.expect(ui.virtual_lists.mountedRow(one, 0) == null);
    _ = try ui.update();
    try t.expectEqualStrings("new", ui.virtual_lists.mountedRow(one, 0).?.key);
    try t.expect(ui.virtual_lists.mountedRow(one, 1) == null);
    ix.pointerUp(200, 12, 0, .{});
    try t.expectEqual(3, record.drops);
    ix.pointerDown(20, 12, 0, .{});
    try t.expect(ix.drag_observer != null);
    ui.destroyNode(one);
    _ = try ui.update();
    try t.expect(ui.virtual_lists.mountedRow(one, 0) == null);
    ix.pointerUp(200, 12, 0, .{});
    try t.expectEqual(3, record.drops);
    try t.expect(ix.drag_observer == null);
}

test "virtual rows - summary cards recycle title preview date and pin with a single row target" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}file-tree{display:block;width:220px;height:156px;overflow:auto}.eb-summary-row{padding:8px}.eb-row-heading{gap:6px}.eb-row-title{font-weight:600}.eb-row-preview{font-size:11px}.eb-row-date{font-size:10px}</style>
        \\<file-tree summary-rows id="notes" row-height="78"></file-tree>
    );
    ui.resize(400, 300, 1);
    const d = ui.doc;
    const id = d.elementById("notes");
    try d.setAttribute(id, "rows", "1\tFirst\t<svg>literal\tMar 1\t1\n2\tSecond\tTwo\tMar 2\t0\n3\tThird\t\tMar 3\t0\n4\tFourth\tDetails\tMar 4\t1\n5\tFifth\tMore\tMar 5\t0");
    _ = try ui.update();
    const list = ui.virtual_lists.entries.get(id).?;
    try t.expectEqual(3, list.slots.items.len);
    const slot = list.slots.items[0];
    const summary = Summary.nodes(d, slot).?;
    try t.expectEqualStrings("First", d.node(summary.title).text.items);
    try t.expectEqualStrings("<svg>literal", d.node(summary.preview).text.items);
    try t.expectEqualStrings("Mar 1", d.node(summary.date).text.items);
    try t.expectEqualStrings("First, pinned", d.getAttribute(slot, "aria-label").?);
    try t.expectEqualStrings("svg", d.tagName(summary.pin));
    try t.expectEqualStrings(Summary.pin_style, d.getAttribute(summary.pin, "style").?);
    const pin = ui.ix.contentOrigin(summary.pin).?;
    try t.expect(pin[0] > 150 and pin[0] < 220);
    try t.expectEqual(slot, ui.ix.hitTest(pin[0] + 5, pin[1] + 5));
    for ([_]f32{ 12, 32, 52 }) |y| try t.expectEqual(slot, ui.ix.hitTest(12, y));
    ui.ix.pointerDown(22, 33, 0, .{});
    ui.ix.pointerUp(22, 33, 0, .{});
    _ = try ui.update();
    try t.expectEqualStrings("1", ui.ix.value(id));
    try t.expectEqualStrings("eb-row eb-summary-row selected", d.getAttribute(slot, "class").?);
    ui.ix.keyDown("ArrowDown", .{});
    _ = try ui.update();
    try t.expectEqualStrings("2", ui.ix.value(id));
    try t.expect(ui.ix.scrollTo(id, 0, 156));
    _ = try ui.update();
    try t.expectEqual(slot, list.slots.items[0]);
    try t.expectEqualStrings("Third", d.node(summary.title).text.items);
    try t.expectEqualStrings("", d.node(summary.preview).text.items);
    try t.expectEqualStrings("Mar 3", d.node(summary.date).text.items);
    try t.expectEqualStrings("Third", d.getAttribute(slot, "aria-label").?);
    try t.expect(std.mem.endsWith(u8, d.getAttribute(summary.pin, "style").?, "display:none"));
    try d.setAttribute(id, "rows", "3\tUpdated\tpreview\tDec 20\t1");
    _ = try ui.update();
    try t.expectEqualStrings("Updated", d.node(summary.title).text.items);
    try t.expectEqualStrings("preview", d.node(summary.preview).text.items);
    try t.expectEqualStrings(Summary.pin_style, d.getAttribute(summary.pin, "style").?);
    try t.expect(d.getAttribute(list.slots.items[1], "hidden") != null);
    try t.expectEqual(id, ui.ix.hitTest(20, 98));
    try d.removeAttribute(id, "summary-rows");
    try d.setAttribute(id, "rows", "a\tPlain text");
    _ = try ui.update();
    try t.expectEqualStrings("Plain text", d.node(d.node(list.slots.items[0]).first_child).text.items);
    try t.expect(d.get(summary.title) == null);
    try d.setAttribute(id, "summary-rows", "");
    _ = try ui.update();
    try t.expectEqualStrings("Plain text", d.node(Summary.nodes(d, list.slots.items[0]).?.title).text.items);
}

test "virtual rows - rebinding a pressed slot cannot activate a different item" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}file-tree,virtual-list{width:180px;height:60px}</style>
        \\<virtual-list id="list" row-height="20"></virtual-list>
        \\<file-tree id="tree" row-height="20"></file-tree>
    );
    ui.resize(240, 180, 1);
    const d = ui.doc;
    const ix = &ui.ix;
    const Record = struct {
        events_seen: usize = 0,
        fn record(ctx: ?*anyopaque, _: *events.Event) void {
            const rec: *@This() = @ptrCast(@alignCast(ctx.?));
            rec.events_seen += 1;
        }
    };
    var record = Record{};
    const rows = "a\tAlpha\nb\tBeta\nc\tΓάμμα\nd\tDelta\ne\tEcho\nf\tFoxtrot\ng\tGolf";
    for ([_][]const u8{ "list", "tree" }, 0..) |name, i| {
        const y = 10 + px(i) * 60;
        const id = d.elementById(name);
        _ = try ix.addListener(id, .change, Record.record, &record);
        _ = try ix.addListener(id, .drop, Record.record, &record);
        try d.setAttribute(id, "rows", rows);
        _ = try ui.update();
        const slot = ui.virtual_lists.mountedRow(id, 0).?.slot;
        try t.expectEqual(slot, ix.hitTest(35, y));
        ix.pointerDown(35, y, 0, .{});
        ix.wheel(35, y, 0, 40, .{});
        _ = try ui.update();
        try t.expectEqual(slot, ix.hitTest(35, y));
        try t.expectEqualStrings("c", ui.virtual_lists.mountedRow(id, 0).?.key);
        ix.pointerUp(35, y, 0, .{});
        try t.expectEqual(0, record.events_seen);
        try t.expectEqualStrings("", ix.value(id));

        // A new snapshot can replace a row while the pointer is still down.
        ix.pointerDown(35, y, 0, .{});
        try d.setAttribute(id, "rows", "x\tReplacement");
        _ = try ui.update();
        ix.pointerUp(35, y, 0, .{});
        try t.expectEqual(0, record.events_seen);
        try t.expectEqualStrings("", ix.value(id));
        try d.setAttribute(id, "rows", rows);
        _ = try ui.update();

        // Crossing the drag threshold must not carry a recycled source.
        ix.pointerDown(35, y, 0, .{});
        ix.pointerMove(35, y + 20, .{});
        ix.wheel(35, y, 0, 40, .{});
        _ = try ui.update();
        ix.pointerUp(35, y + 20, 0, .{});
        try t.expectEqual(0, record.events_seen);
        ix.focus(id, true);
        ix.keyDown("ArrowDown", .{});
        _ = try ui.update();
        try t.expectEqualStrings("c", ix.value(id));
        ix.keyDown("PageDown", .{});
        _ = try ui.update();
        try t.expectEqualStrings("f", ix.value(id));
        record.events_seen = 0;
    }
}

test "virtual rows - decorated rows keep fixed geometry and retire unused icon slots" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}file-tree{width:180px;height:60px}.eb-row{padding:3px;border:1px solid gray}</style>
        \\<file-tree id="tree" row-height="20"></file-tree>
    );
    ui.resize(240, 180, 1);
    const d = ui.doc;
    const id = d.elementById("tree");
    const Icons = struct {
        fn resolve(ctx: *anyopaque, _: []const u8, folder: bool, expanded: bool) []const u8 {
            const calls: *usize = @ptrCast(@alignCast(ctx));
            calls.* += 1;
            return if (!folder) "doc" else if (expanded) "open" else "closed";
        }
    };
    var calls: usize = 0;
    try ui.virtual_lists.setIcons(id, .{ .context = &calls, .resolve = Icons.resolve });
    const rows = "a\tFolder\n\tb\t<file>\nc\tOther\nd\tLast";
    try d.setAttribute(id, "rows", rows);
    try d.setAttribute(id, "value", "b");
    _ = try ui.update();
    const first = ui.virtual_lists.mountedRow(id, 0).?.slot;
    const second = ui.virtual_lists.mountedRow(id, 1).?.slot;
    try t.expectEqual(20, layout.boxOfNode(d.node(first)).?.h);
    try t.expectEqual(second, ui.ix.hitTest(45, 21));
    try t.expectEqualStrings("open", d.getAttribute(d.node(d.node(first).first_child).next, "src").?);
    const img = d.node(d.node(second).first_child).next;
    const caption = d.node(d.node(second).last_child).first_child;
    try t.expectEqualStrings("<file>", d.node(caption).text.items);
    const bound = calls;
    try t.expect(bound > 0);
    ui.ix.focus(id, true);
    ui.ix.keyDown("ArrowUp", .{});
    ui.ix.keyDown("ArrowDown", .{});
    ui.ix.keyDown("ArrowDown", .{});
    _ = try ui.update();
    const third = ui.virtual_lists.mountedRow(id, 2).?.slot;
    try t.expectEqual(bound, calls);
    try t.expectEqualStrings("false", d.getAttribute(second, "aria-selected").?);
    try t.expectEqualStrings("true", d.getAttribute(third, "aria-selected").?);
    try t.expectEqualStrings("eb-row selected", d.getAttribute(third, "class").?);

    // Replacing the data before the next paint supersedes the pending selection.
    ui.ix.keyDown("ArrowUp", .{});
    try d.setAttribute(id, "rows", "only\tOnly");
    _ = try ui.update();
    try t.expectEqual(id, ui.ix.hitTest(45, 35));
    try t.expect(ui.virtual_lists.mountedRow(id, 1) == null);
    try t.expect(d.getAttribute(second, "aria-selected") == null);
    try t.expect(d.getAttribute(img, "src") == null);
    try t.expectEqualStrings("", d.node(caption).text.items);
    try t.expectEqualStrings("", ui.ix.value(id));
    try d.setAttribute(id, "rows", rows);
    _ = try ui.update();
    try t.expectEqual(second, ui.ix.hitTest(45, 21));
    try t.expectEqualStrings("doc", d.getAttribute(img, "src").?);
    try t.expectEqualStrings("<file>", d.node(caption).text.items);
}
