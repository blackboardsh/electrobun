//! Accessibility tree: semantic nodes (role, name, value, states, bounds)
//! derived from the DOM and layout, serialized for the platform host
//! (NSAccessibility on macOS; UIA / AT-SPI hosts consume the same format).
const std = @import("std");
const dom = @import("dom.zig");
const style_mod = @import("style.zig");
const range_mod = @import("range.zig");
const layout = @import("layout.zig");
const events = @import("events.zig");
const ui_mod = @import("ui.zig");

const Rect = @import("geom.zig").Rect;
const Allocator = std.mem.Allocator;
const NodeId = dom.NodeId;
const null_id = dom.null_id;

pub const Role = enum(u8) {
    group = 0,
    button,
    link,
    checkbox,
    radio,
    text_field,
    text_area,
    static_text,
    heading,
    image,
    list,
    list_item,
    slider,
    progress,
    combo_box,
    tab,
    tab_list,
    dialog,
    menu,
    menu_item,
    switch_,
    table,
    row,
    cell,
    toolbar,
    navigation,
    main,
    form,
    separator,
    status,
    alert,
};

pub const State = packed struct(u16) {
    focused: bool = false,
    disabled: bool = false,
    checked: bool = false,
    mixed: bool = false,
    expanded: bool = false,
    collapsed: bool = false,
    selected: bool = false,
    required: bool = false,
    readonly: bool = false,
    focusable: bool = false,
    toggle: bool = false,
    protected: bool = false,
    _pad: u4 = 0,
};

pub const Node = struct {
    id: NodeId,
    parent: u32, // index into nodes, 0xffffffff = root
    role: Role,
    level: u8 = 0,
    state: State = .{},
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    name: []const u8,
    value: []const u8,
    description: []const u8 = "",
    min: f32 = 0,
    max: f32 = 0,
    now: f32 = 0,
};

pub const Tree = struct {
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,

    stream: ?*Snapshot = null,
    painted: std.AutoHashMapUnmanaged(NodeId, Rect) = .empty,

    fn collect(t: *Tree, ui: *ui_mod.Ui) !void {
        const root = ui.doc.documentElement();
        if (root == null_id) return;
        // Layout origins don't include CSS transforms. Use the same border
        // box and clip as pointer hit testing, including ancestor transforms.
        // A single reverse pass keeps the primary element's box ahead of
        // any ::before/::after records sharing its id. Ordinary untransformed
        // controls need no entry or additional allocation.
        var i = ui.dl.hits.items.len;
        while (i != 0) {
            i -= 1;
            const hit = &ui.dl.hits.items[i];
            if (hit.text or hit.bar != .none) continue;
            const clipped = hit.rect.x < hit.clip.x or hit.rect.y < hit.clip.y or
                hit.rect.right() > hit.clip.right() or hit.rect.bottom() > hit.clip.bottom();
            if (hit.inv.isIdentity() and !clipped) {
                if (t.painted.count() != 0) _ = t.painted.remove(hit.node);
                continue;
            }
            const transform = hit.inv.invert() orelse continue;
            // Keep fully offscreen controls reachable by keyboard navigation.
            const visible = if (clipped) hit.rect.intersect(hit.clip) else hit.rect;
            const rect = transform.boundsOf(if (visible.isEmpty()) hit.rect else visible);
            try t.painted.put(t.arena.allocator(), hit.node, rect);
        }
        try visit(t, ui, root, no_parent);
    }

    fn append(t: *Tree, n: Node) !void {
        if (t.stream) |s| return s.node(n);
        try t.nodes.append(t.arena.allocator(), n);
    }

    pub fn deinit(t: *Tree) void {
        t.arena.deinit();
    }
};

const no_parent: u32 = 0xffffffff;

fn roleFromAttr(r: []const u8) ?Role {
    const map = std.StaticStringMap(Role).initComptime(.{
        .{ "button", .button },         .{ "link", .link },          .{ "checkbox", .checkbox },
        .{ "radio", .radio },           .{ "textbox", .text_field }, .{ "heading", .heading },
        .{ "img", .image },             .{ "image", .image },        .{ "list", .list },
        .{ "listitem", .list_item },    .{ "slider", .slider },      .{ "progressbar", .progress },
        .{ "combobox", .combo_box },    .{ "tab", .tab },            .{ "tablist", .tab_list },
        .{ "dialog", .dialog },         .{ "alertdialog", .dialog }, .{ "menu", .menu },
        .{ "menubar", .menu },          .{ "menuitem", .menu_item }, .{ "switch", .switch_ },
        .{ "table", .table },           .{ "grid", .table },         .{ "row", .row },
        .{ "cell", .cell },             .{ "gridcell", .cell },      .{ "toolbar", .toolbar },
        .{ "navigation", .navigation }, .{ "main", .main },          .{ "form", .form },
        .{ "status", .status },         .{ "alert", .alert },        .{ "separator", .separator },
        .{ "group", .group },           .{ "region", .group },
    });
    return map.get(r);
}

fn attr(doc: *const dom.Document, n: *const dom.Node, comptime name: []const u8) ?[]const u8 {
    // A semantic pass reads the same attributes for every control. Resolve
    // names at document creation rather than hashing strings per node.
    const key = comptime if (std.mem.eql(u8, name, "aria-label")) "aria_label" else name;
    return n.getAttr(@field(doc.atoms, key));
}

fn tagIs(doc: *const dom.Document, n: *const dom.Node, name: []const u8) bool {
    return std.mem.eql(u8, doc.interner.str(n.tag), name);
}

/// Semantic role of an element, or null if it is presentational.
fn roleOf(doc: *const dom.Document, id: NodeId) ?struct { role: Role, level: u8 } {
    const n = doc.node(id);
    if (attr(doc, n, "role")) |r| {
        if (std.mem.eql(u8, r, "presentation") or std.mem.eql(u8, r, "none")) return null;
        if (roleFromAttr(r)) |role| {
            const level = if (role == .heading) std.fmt.parseInt(u8, attr(doc, n, "aria-level") orelse "2", 10) catch 2 else 0;
            return .{ .role = role, .level = if (role == .heading and level == 0) 2 else level };
        }
    }
    const tag = doc.interner.str(n.tag);
    const t = std.StaticStringMap(Role).initComptime(.{
        .{ "button", .button }, .{ "a", .link },            .{ "textarea", .text_area }, .{ "select", .combo_box },
        .{ "img", .image },     .{ "svg", .image },         .{ "ul", .list },            .{ "ol", .list },
        .{ "li", .list_item },  .{ "progress", .progress }, .{ "dialog", .dialog },      .{ "table", .table },
        .{ "tr", .row },        .{ "td", .cell },           .{ "th", .cell },            .{ "nav", .navigation },
        .{ "main", .main },     .{ "form", .form },         .{ "hr", .separator },       .{ "summary", .button },
        .{ "menu", .menu },
    });
    if (tag.len == 2 and tag[0] == 'h' and tag[1] >= '1' and tag[1] <= '6') return .{ .role = .heading, .level = tag[1] - '0' };
    if (std.mem.eql(u8, tag, "input")) {
        const ty = attr(doc, n, "type") orelse "text";
        if (std.ascii.eqlIgnoreCase(ty, "checkbox")) return .{ .role = .checkbox, .level = 0 };
        if (std.ascii.eqlIgnoreCase(ty, "radio")) return .{ .role = .radio, .level = 0 };
        if (std.ascii.eqlIgnoreCase(ty, "range")) return .{ .role = .slider, .level = 0 };
        if (std.ascii.eqlIgnoreCase(ty, "button") or std.ascii.eqlIgnoreCase(ty, "submit") or std.ascii.eqlIgnoreCase(ty, "reset")) return .{ .role = .button, .level = 0 };
        if (std.ascii.eqlIgnoreCase(ty, "hidden")) return null;
        return .{ .role = .text_field, .level = 0 };
    }
    if (std.mem.eql(u8, tag, "a") and n.getAttr(doc.atoms.href) == null) return null;
    if (t.get(tag)) |r| return .{ .role = r, .level = 0 };
    return null;
}

fn collectText(doc: *const dom.Document, id: NodeId, out: *std.ArrayList(u8), a: Allocator) !void {
    try collect(doc, id, out, a, false);
}

fn collect(doc: *const dom.Document, id: NodeId, out: *std.ArrayList(u8), a: Allocator, include_hidden: bool) !void {
    const n = doc.node(id);
    if (n.kind == .text) {
        if (!include_hidden and style_mod.of(doc, id).display == .none) return;
        // collapse whitespace
        var prev_space = out.items.len == 0 or out.items[out.items.len - 1] == ' ';
        for (n.text.items) |ch| {
            if (std.ascii.isWhitespace(ch)) {
                if (!prev_space) try out.append(a, ' ');
                prev_space = true;
            } else {
                try out.append(a, ch);
                prev_space = false;
            }
        }
        return;
    }
    if (n.kind != .element) return;
    if (!include_hidden) {
        const st = style_mod.of(doc, id);
        if (st.display == .none or st.visibility != .visible) return;
        if (attr(doc, n, "aria-hidden")) |h| if (std.mem.eql(u8, h, "true")) return;
    }
    if (attr(doc, n, "aria-label")) |l| {
        try out.appendSlice(a, l);
        try out.append(a, ' ');
        return;
    }
    // A referenced label may point directly to a protected textarea.
    if (attr(doc, n, "data-private") != null or std.ascii.eqlIgnoreCase(attr(doc, n, "type") orelse "", "password")) return;
    if (n.tag == doc.atoms.img) if (attr(doc, n, "alt")) |alt| {
        try out.appendSlice(a, alt);
        return;
    };
    var c = n.first_child;
    while (c != null_id) : (c = doc.node(c).next) try collect(doc, c, out, a, include_hidden);
}

fn ariaTrue(doc: *const dom.Document, n: *const dom.Node, comptime name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(attr(doc, n, name) orelse "", "true");
}

// Use document ID references in author order. Read the referenced subtree
// directly so self references and cycles cannot recurse through IDREFs.
fn referencedText(doc: *const dom.Document, n: *const dom.Node, comptime key: []const u8, fallback: []const u8, a: Allocator) ![]const u8 {
    const refs = attr(doc, n, key) orelse return fallback;
    var ids = std.mem.tokenizeAny(u8, refs, " \r\n\t\x0c");
    var buf: std.ArrayList(u8) = .empty;
    var seen: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
    while (ids.next()) |ref| {
        const target = doc.elementById(ref);
        if (target == null_id or (try seen.getOrPut(a, target)).found_existing) continue;
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] != ' ') try buf.append(a, ' ');
        const st = style_mod.of(doc, target);
        try collect(doc, target, &buf, a, st.display == .none or st.visibility != .visible or ariaTrue(doc, doc.node(target), "aria-hidden"));
    }
    const text = std.mem.trim(u8, buf.items, " ");
    return if (text.len == 0) fallback else text;
}

fn labelFor(doc: *const dom.Document, id: NodeId, a: Allocator) ![]const u8 {
    const n = doc.node(id);
    // <label for=id>
    if (n.getAttr(doc.atoms.id)) |eid| {
        var cur = doc.root;
        while (cur != null_id) : (cur = doc.nextInTree(cur, doc.root)) {
            const cn = doc.node(cur);
            if (cn.kind == .element and cn.tag == doc.atoms.label) {
                if (cn.getAttr(doc.atoms.for_)) |f| if (std.mem.eql(u8, f, eid)) {
                    var buf: std.ArrayList(u8) = .empty;
                    try collectText(doc, cur, &buf, a);
                    return std.mem.trim(u8, buf.items, " ");
                };
            }
        }
    }
    // wrapping <label>
    var p = n.parent;
    while (p != null_id and doc.node(p).kind == .element) : (p = doc.node(p).parent) {
        if (doc.node(p).tag == doc.atoms.label) {
            var buf: std.ArrayList(u8) = .empty;
            try collectText(doc, p, &buf, a);
            return std.mem.trim(u8, buf.items, " ");
        }
    }
    return "";
}

/// Build the accessibility tree for the current layout.
pub fn build(gpa: Allocator, ui: *ui_mod.Ui) !*Tree {
    const t = try gpa.create(Tree);
    t.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer {
        t.deinit();
        gpa.destroy(t);
    }
    try t.collect(ui);
    return t;
}

fn visit(t: *Tree, ui: *ui_mod.Ui, id: NodeId, parent_index: u32) Allocator.Error!void {
    const doc = ui.doc;
    const a = t.arena.allocator();
    const n = doc.node(id);
    if (n.kind == .text) {
        if (style_mod.of(doc, id).display == .none) return;
        // loose text directly in a container becomes static text
        const trimmed = std.mem.trim(u8, n.text.items, " \t\r\n");
        if (trimmed.len == 0) return;
        // frame of the nearest laid-out ancestor (inline elements have no box)
        var host = n.parent;
        while (host != null_id and doc.node(host).kind == .element) : (host = doc.node(host).parent) {
            if (layout.boxOfNode(doc.node(host))) |hb| if (hb.placed) break;
        }
        if (host == null_id or doc.node(host).kind != .element) return;
        const b = layout.boxOfNode(doc.node(host)) orelse return;
        const rect = t.painted.get(host) orelse blk: {
            const o = ui.ix.contentOrigin(host) orelse return;
            break :blk Rect{ .x = o[0], .y = o[1], .w = b.w, .h = b.h };
        };
        try t.append(.{ .id = id, .parent = parent_index, .role = .static_text, .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h, .name = if (t.stream != null) trimmed else try a.dupe(u8, trimmed), .value = "" });
        return;
    }
    if (n.kind != .element) return;
    const st = style_mod.of(doc, id);
    if (st.display == .none or st.visibility != .visible) return;
    if (attr(doc, n, "aria-hidden")) |h| if (std.mem.eql(u8, h, "true")) return;
    const role = roleOf(doc, id);
    var my_index = parent_index;
    if (role) |r| {
        var name = try referencedText(doc, n, "aria-labelledby", attr(doc, n, "aria-label") orelse "", a);
        var value: []const u8 = "";
        var state = State{};
        state.protected = attr(doc, n, "data-private") != null or std.ascii.eqlIgnoreCase(attr(doc, n, "type") orelse "", "password");
        state.focused = doc.focused == id;
        state.disabled = n.hasAttr(doc.atoms.disabled) or ariaTrue(doc, n, "aria-disabled");
        state.focusable = ui.ix.isFocusable(id);
        state.checked = n.state.checked or (if (attr(doc, n, "aria-checked")) |c| std.mem.eql(u8, c, "true") else false);
        state.mixed = std.ascii.eqlIgnoreCase(attr(doc, n, "aria-checked") orelse "", "mixed");
        if (r.role == .button) {
            const pressed = attr(doc, n, "aria-pressed") orelse "";
            const mixed = std.ascii.eqlIgnoreCase(pressed, "mixed");
            const on = std.ascii.eqlIgnoreCase(pressed, "true");
            if (mixed or on or std.ascii.eqlIgnoreCase(pressed, "false")) {
                state.toggle = true;
                state.checked = on;
                state.mixed = mixed;
            }
        }
        state.selected = if (attr(doc, n, "aria-selected")) |c| std.mem.eql(u8, c, "true") else false;
        if (attr(doc, n, "aria-expanded")) |e| {
            state.expanded = std.mem.eql(u8, e, "true");
            state.collapsed = !state.expanded;
        }
        state.required = n.hasAttr(doc.atoms.required) or ariaTrue(doc, n, "aria-required");
        state.readonly = n.hasAttr(doc.atoms.readonly) or ariaTrue(doc, n, "aria-readonly");
        var min: f32 = 0;
        var max: f32 = 0;
        var now: f32 = 0;
        if (!state.protected and name.len == 0 and r.role == .button and n.tag == doc.atoms.input)
            name = n.getAttr(doc.atoms.value) orelse "";
        switch (r.role) {
            // Live regions expose their content through their children. A
            // second copy in the name would announce the message twice.
            .status, .alert => {},
            .text_field, .text_area, .combo_box => {
                if (name.len == 0) name = try labelFor(doc, id, a);
                if (name.len == 0) name = n.getAttr(doc.atoms.placeholder) orelse "";
                if (!state.protected) value = if (t.stream != null) ui.ix.value(id) else try a.dupe(u8, ui.ix.value(id));
            },
            .checkbox, .radio, .slider, .switch_ => {
                if (name.len == 0) name = try labelFor(doc, id, a);
                if (r.role == .slider) {
                    const range = range_mod.Range.fromNode(doc, id);
                    min = @floatCast(range.min);
                    max = @floatCast(range.max);
                    now = @floatCast(range.value);
                }
            },
            .progress => {
                max = parseF(n.getAttr(doc.atoms.max)) orelse 1;
                now = parseF(n.getAttr(doc.atoms.value)) orelse 0;
            },
            .image => {
                if (name.len == 0) name = n.getAttr(doc.atoms.alt) orelse (attr(doc, n, "title") orelse "");
            },
            else => {
                if (name.len == 0) {
                    var buf: std.ArrayList(u8) = .empty;
                    try collectText(doc, id, &buf, a);
                    name = std.mem.trim(u8, buf.items, " ");
                }
            },
        }
        if (r.role == .slider or r.role == .progress) {
            min = parseF(attr(doc, n, "aria-valuemin")) orelse min;
            max = @max(min, parseF(attr(doc, n, "aria-valuemax")) orelse
                if (r.role == .progress and !tagIs(doc, n, "progress")) @as(f32, 100) else max);
            now = std.math.clamp(parseF(attr(doc, n, "aria-valuenow")) orelse now, min, max);
            value = attr(doc, n, "aria-valuetext") orelse "";
        }
        const b = layout.boxOfNode(n);
        var x: f32 = 0;
        var y: f32 = 0;
        var w: f32 = 0;
        var h: f32 = 0;
        if (t.painted.get(id)) |rect| {
            x = rect.x;
            y = rect.y;
            w = rect.w;
            h = rect.h;
        } else if (b) |box| if (ui.ix.contentOrigin(id)) |o| {
            x = o[0] - box.border.left - box.padding.left;
            y = o[1] - box.border.top - box.padding.top;
            w = box.w;
            h = box.h;
        };
        try t.append(.{
            .id = id,
            .parent = parent_index,
            .role = r.role,
            .level = r.level,
            .state = state,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .name = name,
            .value = value,
            .description = try referencedText(doc, n, "aria-describedby", attr(doc, n, "aria-description") orelse attr(doc, n, "title") orelse "", a),
            .min = min,
            .max = max,
            .now = now,
        });
        my_index = if (t.stream) |s| s.count - 1 else @intCast(t.nodes.items.len - 1);
        // leaf roles: their text is the name, children are not exposed
        switch (r.role) {
            .button, .link, .checkbox, .radio, .text_field, .text_area, .image, .heading, .slider, .progress, .combo_box, .tab, .menu_item, .switch_ => return,
            else => {},
        }
    }
    var c = n.first_child;
    while (c != null_id) : (c = doc.node(c).next) try visit(t, ui, c, my_index);
}

fn parseF(number: ?[]const u8) ?f32 {
    const s = number orelse return null;
    const v = std.fmt.parseFloat(f32, std.mem.trim(u8, s, " ")) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

// The browser consumes bytes synchronously. Compare against its last packet
// in place and skip unmodified regions, especially large editor contents.
// Use the same wire format as serialize(). A zero-node packet clears the
// mirror. A null host pointer means the previous snapshot is still current.
const Snapshot = struct {
    out: *std.ArrayList(u8),
    gpa: Allocator,
    cursor: usize = 4,
    count: u32 = 0,
    changed: bool = false,

    fn bytes(self: *Snapshot, value: []const u8) !void {
        const end = self.cursor + value.len;
        if (end > self.out.items.len) {
            try self.out.resize(self.gpa, end);
        } else if (std.mem.eql(u8, self.out.items[self.cursor..end], value)) {
            self.cursor = end;
            return;
        }
        @memcpy(self.out.items[self.cursor..end], value);
        self.changed = true;
        self.cursor = end;
    }
    fn node(self: *Snapshot, n: Node) !void {
        const header = record(n);
        try self.bytes(&header);
        for ([_][]const u8{ n.name, n.value, n.description }) |s| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(s.len), .little);
            try self.bytes(&len);
            try self.bytes(s);
        }
        self.count += 1;
    }
};

fn record(n: Node) [40]u8 {
    var header: [40]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], n.id, .little);
    std.mem.writeInt(u32, header[4..8], n.parent, .little);
    header[8] = @backingInt(n.role);
    header[9] = n.level;
    std.mem.writeInt(u16, header[10..12], @bitCast(n.state), .little);
    inline for (.{ n.x, n.y, n.w, n.h, n.min, n.max, n.now }, 0..) |v, i| {
        std.mem.writeInt(u32, header[12 + i * 4 ..][0..4], @bitCast(v), .little);
    }
    return header;
}

pub fn snapshot(gpa: Allocator, ui: *ui_mod.Ui, out: *std.ArrayList(u8)) !bool {
    errdefer out.clearRetainingCapacity();
    const first = out.items.len < 4;
    if (first) try out.resize(gpa, 4);
    var stream = Snapshot{ .out = out, .gpa = gpa, .changed = first };
    var t = Tree{ .arena = std.heap.ArenaAllocator.init(gpa), .stream = &stream };
    defer t.deinit();
    try t.collect(ui);
    if (!stream.changed and stream.cursor == out.items.len and std.mem.readInt(u32, out.items[0..4], .little) == stream.count) return false;
    std.mem.writeInt(u32, out.items[0..4], stream.count, .little);
    out.shrinkRetainingCapacity(stream.cursor);
    return true;
}

/// Serialize for the native host. Per node: id u32, parent u32, role u8,
/// level u8, state u16, x y w h f32, min max now f32, name/value/description
/// as u32 length + UTF-8 bytes.
pub fn serialize(t: *const Tree, gpa: Allocator, out: *std.ArrayList(u8)) !void {
    const W = struct {
        fn u32_(o: *std.ArrayList(u8), g: Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            try o.appendSlice(g, &b);
        }
        fn str(o: *std.ArrayList(u8), g: Allocator, s: []const u8) !void {
            try u32_(o, g, @intCast(s.len));
            try o.appendSlice(g, s);
        }
    };
    try W.u32_(out, gpa, @intCast(t.nodes.items.len));
    for (t.nodes.items) |n| {
        try out.appendSlice(gpa, &record(n));
        try W.str(out, gpa, n.name);
        try W.str(out, gpa, n.value);
        try W.str(out, gpa, n.description);
    }
}

pub const Action = enum(u8) { press = 0, focus = 1, increment = 2, decrement = 3, set_value = 4 };

/// Perform an assistive-technology action on a node.
pub fn perform(ui: *ui_mod.Ui, id: NodeId, action: Action, value: []const u8) void {
    const node = ui.doc.get(id) orelse return;
    if (node.kind != .element or node.hasAttr(ui.doc.atoms.disabled)) return;
    if (action != .focus and ariaTrue(ui.doc, node, "aria-disabled")) return;
    if ((action == .set_value or action == .increment or action == .decrement) and
        (node.hasAttr(ui.doc.atoms.readonly) or ariaTrue(ui.doc, node, "aria-readonly"))) return;
    switch (action) {
        .press => {
            if (ui.ix.isFocusable(id)) ui.ix.focus(id, true);
            ui.ix.click(id, 0, 0, .{}, 1);
        },
        .focus => ui.ix.focus(id, true),
        .increment, .decrement => {
            if (range_mod.isRange(ui.doc, id)) {
                _ = ui.ix.rangeKey(id, if (action == .increment) "ArrowRight" else "ArrowLeft");
                return;
            }
            const n = ui.doc.node(id);
            const w = &ui.doc.atoms;
            const cur = parseF(n.getAttr(w.value)) orelse 50;
            const step = parseF(n.getAttr(w.step)) orelse 1;
            const min = parseF(n.getAttr(w.min)) orelse 0;
            const max = parseF(n.getAttr(w.max)) orelse 100;
            const next = std.math.clamp(if (action == .increment) cur + step else cur - step, min, max);
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch return;
            ui.doc.setAttribute(id, "value", s) catch {};
            var ev = events.Event{ .type = .input, .target = id };
            _ = ui.ix.dispatch(&ev);
        },
        .set_value => {
            ui.ix.setValue(id, value) catch {};
            var ev = events.Event{ .type = .input, .target = id };
            _ = ui.ix.dispatch(&ev);
        },
    }
}

// ---------------------------------------------------------------------------

const font = @import("text/font.zig");

test "accessibility tree" {
    const ui = try ui_mod.Ui.create(std.testing.allocator, .{ .fonts = try font.MockBackend.create(std.testing.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<nav><a href="#">Home</a></nav>
        \\<h2>Settings</h2>
        \\<label>Email <input id="e" value="a@b.c"></label>
        \\<button aria-label="Close"><svg></svg></button>
        \\<button aria-pressed="true">On</button>
        \\<button aria-pressed="false">Off</button>
        \\<button aria-pressed="mixed">Mixed</button>
        \\<div><span>plain text</span></div>
        \\<input type="checkbox" id="c" checked><label for="c">Remember me</label>
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const t = try build(std.testing.allocator, ui);
    defer {
        t.deinit();
        std.testing.allocator.destroy(t);
    }
    const find = struct {
        fn f(tree: *const Tree, role: Role) ?Node {
            for (tree.nodes.items) |n| if (n.role == role) return n;
            return null;
        }
    }.f;
    var toggles: usize = 0;
    for (t.nodes.items) |node| {
        if (!node.state.toggle) continue;
        toggles += 1;
        try std.testing.expectEqual(std.mem.eql(u8, node.name, "On"), node.state.checked);
        try std.testing.expectEqual(std.mem.eql(u8, node.name, "Mixed"), node.state.mixed);
    }
    try std.testing.expectEqual(@as(usize, 3), toggles);
    try std.testing.expectEqualStrings("Home", find(t, .link).?.name);
    try std.testing.expect(find(t, .navigation) != null);
    try std.testing.expectEqual(@as(u8, 2), find(t, .heading).?.level);
    try std.testing.expectEqualStrings("Email", find(t, .text_field).?.name);
    try std.testing.expectEqualStrings("a@b.c", find(t, .text_field).?.value);
    try std.testing.expectEqualStrings("Close", find(t, .button).?.name);
    try std.testing.expectEqualStrings("Remember me", find(t, .checkbox).?.name);
    try std.testing.expect(find(t, .checkbox).?.state.checked);
    var saw_plain = false;
    for (t.nodes.items) |n| if (n.role == .static_text and std.mem.eql(u8, n.name, "plain text")) {
        saw_plain = true;
    };
    try std.testing.expect(saw_plain);
}

test "accessibility references, mixed states and protected input" {
    const ui = try ui_mod.Ui.create(std.testing.allocator, .{ .fonts = try font.MockBackend.create(std.testing.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<span id="item">report</span><span id="verb">Save</span>
        \\<span id="hint" style="display:none">Local copy</span>
        \\<button aria-labelledby="verb item item missing" aria-label="Unused" aria-describedby="hint">Test</button>
        \\<input type="password" id="secret" value="sensitive" aria-readonly="true" aria-required="true">
        \\<input type="checkbox" aria-checked="mixed" aria-disabled="true">
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const t = try build(std.testing.allocator, ui);
    defer {
        t.deinit();
        std.testing.allocator.destroy(t);
    }
    var count: usize = 0;
    for (t.nodes.items) |node| {
        switch (node.role) {
            .button => {
                try std.testing.expectEqualStrings("Save report", node.name);
                try std.testing.expectEqualStrings("Local copy", node.description);
            },
            .text_field => {
                try std.testing.expectEqualStrings("", node.value);
                try std.testing.expect(node.state.readonly and node.state.required);
                perform(ui, node.id, .set_value, "changed");
                try std.testing.expectEqualStrings("•••••••••", ui.ix.value(node.id));
            },
            .checkbox => {
                try std.testing.expect(node.state.disabled and node.state.mixed);
                perform(ui, node.id, .press, "");
                try std.testing.expect(!ui.doc.node(node.id).state.checked);
            },
            else => continue,
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "accessibility announces levels, submit captions and bounded ranges" {
    const ui = try ui_mod.Ui.create(std.testing.allocator, .{ .fonts = try font.MockBackend.create(std.testing.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<div role="heading" aria-level="3">Summary</div>
        \\<input type="submit" value="Send">
        \\<input type="range" min="2" max="20" step="3" value="7">
        \\<div role="progressbar" aria-valuenow="30" aria-valuetext="3 of 10"></div>
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const t = try build(std.testing.allocator, ui);
    defer {
        t.deinit();
        std.testing.allocator.destroy(t);
    }
    var count: usize = 0;
    for (t.nodes.items) |node| {
        switch (node.role) {
            .heading => try std.testing.expectEqual(@as(u8, 3), node.level),
            .button => try std.testing.expectEqualStrings("Send", node.name),
            .slider => {
                try std.testing.expectEqual(@as(f32, 8), node.now);
                perform(ui, node.id, .increment, "");
                try std.testing.expectEqual(@as(f64, 11), range_mod.Range.fromNode(ui.doc, node.id).value);
            },
            .progress => {
                try std.testing.expectEqualStrings("3 of 10", node.value);
                try std.testing.expectEqual(@as(f32, 30), node.now);
            },
            else => continue,
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
}

test "status and alert preserve message children and existing role indices" {
    try std.testing.expectEqual(@as(u8, 28), @backingInt(Role.separator));
    const ui = try ui_mod.Ui.create(std.testing.allocator, .{ .fonts = try font.MockBackend.create(std.testing.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml("<div role=\"status\">Saving</div><div role=\"alert\" aria-label=\"Sync error\">Offline</div>");
    ui.resize(400, 300, 1);
    _ = try ui.update();
    const t = try build(std.testing.allocator, ui);
    defer {
        t.deinit();
        std.testing.allocator.destroy(t);
    }
    var seen: usize = 0;
    for (t.nodes.items) |node| {
        if (node.role == .status) try std.testing.expectEqualStrings("", node.name);
        if (node.role == .alert) try std.testing.expectEqualStrings("Sync error", node.name);
        if (node.role != .static_text or node.parent == no_parent) continue;
        const parent = t.nodes.items[node.parent].role;
        if (parent == .status or parent == .alert) {
            try std.testing.expectEqualStrings(if (parent == .status) "Saving" else "Offline", node.name);
            seen |= if (parent == .status) @as(usize, 1) else 2;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
}

test "browser snapshots redact private fields and emit only semantic changes" {
    const gpa = std.testing.allocator;
    const ui = try ui_mod.Ui.create(gpa, .{ .fonts = try font.MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<div id="panel">
        \\<input data-private value="token-123" aria-label="Access token">
        \\<textarea id="memo" data-private>memo-456</textarea>
        \\<button aria-describedby="memo">Save</button>
        \\<input id="regular" value="plain">
        \\</div>
    );
    ui.resize(400, 300, 1);
    _ = try ui.update();
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(gpa);
    try std.testing.expect(try snapshot(gpa, ui, &packet));
    const tree = try build(gpa, ui);
    defer {
        tree.deinit();
        gpa.destroy(tree);
    }
    var reference: std.ArrayList(u8) = .empty;
    defer reference.deinit(gpa);
    try serialize(tree, gpa, &reference);
    try std.testing.expectEqualSlices(u8, reference.items, packet.items);
    try std.testing.expect(std.mem.indexOf(u8, packet.items, "plain") != null);
    for ([_][]const u8{ "token-123", "memo-456" }) |secret| try std.testing.expect(std.mem.indexOf(u8, packet.items, secret) == null);
    try std.testing.expect(!try snapshot(gpa, ui, &packet));
    try ui.ix.setValue(ui.doc.elementById("memo"), "memo-789");
    _ = try ui.update();
    try std.testing.expect(!try snapshot(gpa, ui, &packet));
    try ui.doc.setAttribute(ui.doc.elementById("regular"), "data-private", "");
    _ = try ui.update();
    try std.testing.expect(try snapshot(gpa, ui, &packet));
    try std.testing.expect(std.mem.indexOf(u8, packet.items, "plain") == null);
    try ui.doc.setAttribute(ui.doc.elementById("panel"), "aria-hidden", "true");
    _ = try ui.update();
    try std.testing.expect(try snapshot(gpa, ui, &packet));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, packet.items);
    try std.testing.expect(!try snapshot(gpa, ui, &packet));
}

test "accessibility centers track translated, scrolled and clipped menu rows" {
    const gpa = std.testing.allocator;
    const ui = try ui_mod.Ui.create(gpa, .{ .fonts = try font.MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<style>
        \\body { margin:0 }
        \\#menu { position:fixed;left:70px;top:270px;transform:translate(10px,-110px);width:200px }
        \\#list { height:60px;overflow-y:auto;transform:translate(20px,5px) }
        \\button {display:block;box-sizing:border-box;width:160px;height:40px;margin:0}
        \\#target::after {content:"";position:absolute;width:4px;height:2px}
        \\</style>
        \\<div id="menu" role="menu"><div id="list">
        \\<button role="menuitem">Copy</button>
        \\<button role="menuitem" id="target">Rename</button>
        \\<button role="menuitem">Delete</button>
        \\</div></div>
    );
    ui.resize(480, 300, 1);
    _ = try ui.update();
    const id = ui.doc.elementById("target");
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(gpa);
    for ([_]f32{ 0, 20, 50 }, [_]f32{ 20, 40, 30 }) |scroll, expected_height| {
        if (scroll > 0) {
            try std.testing.expect(ui.ix.scrollTo(ui.doc.elementById("list"), 0, scroll));
            _ = try ui.update();
        }
        const tree = try build(gpa, ui);
        defer {
            tree.deinit();
            gpa.destroy(tree);
        }
        for (tree.nodes.items) |row| {
            if (row.id != id) continue;
            try std.testing.expectEqual(@as(f32, 100), row.x);
            try std.testing.expectEqual(expected_height, row.h);
            try std.testing.expectEqual(id, ui.dl.hitTest(row.x + row.w / 2, row.y + row.h / 2));
            break;
        } else return error.MissingMenuItem;
        try std.testing.expect(try snapshot(gpa, ui, &packet));
        var reference: std.ArrayList(u8) = .empty;
        defer reference.deinit(gpa);
        try serialize(tree, gpa, &reference);
        try std.testing.expectEqualSlices(u8, reference.items, packet.items);
        try std.testing.expect(!try snapshot(gpa, ui, &packet));
    }
}
