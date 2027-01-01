//! DSP1 retained UI updates. Handles are local to one mount. Validate a
//! complete batch against a shadow of the guest tree before touching the UI.
//! Keep application data as text/attribute bytes, never as template source.
const std = @import("std");
const dom = @import("dom.zig");
const Ui = @import("ui.zig").Ui;
const events = @import("events.zig");
const layout = @import("layout.zig");
const Allocator = std.mem.Allocator;

pub const max_bytes = 16 * 1024 * 1024;
const max_ops = 262144;
const max_depth = 512;
const eq = std.mem.eql;

const Op = enum(u32) { element = 1, text, insert, destroy, set_text, attr, remove_attr, listen, unlisten };
const Record = struct {
    op: Op,
    handle: u32,
    key: []const u8 = "",
    value: []const u8 = "",
    parent: u32 = 0,
    before: u32 = 0,
    binding: u32 = 0,
};

const Reader = struct {
    bytes: []const u8,

    fn word(r: *Reader) !u32 {
        if (r.bytes.len < 4) return error.Truncated;
        const v = std.mem.readInt(u32, r.bytes[0..4], .little);
        r.bytes = r.bytes[4..];
        return v;
    }

    fn string(r: *Reader) ![]const u8 {
        const len = try r.word();
        if (len > r.bytes.len) return error.Truncated;
        const value = r.bytes[0..len];
        r.bytes = r.bytes[len..];
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidString;
        return value;
    }

    fn name(r: *Reader) ![]const u8 {
        const value = try r.string();
        if (value.len == 0 or value.len > 256) return error.InvalidName;
        for (value) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != ':' and c != '.') return error.InvalidName;
        }
        return value;
    }

    fn record(r: *Reader) !Record {
        var item: Record = .{
            .op = std.enums.fromInt(Op, try r.word()) orelse return error.InvalidOperation,
            .handle = try r.word(),
        };
        if (item.handle == 0 or item.handle > std.math.maxInt(i32)) return error.InvalidHandle;
        switch (item.op) {
            .element, .remove_attr => item.key = try r.name(),
            .text, .set_text => item.value = try r.string(),
            .insert => {
                item.parent = try r.word();
                item.before = try r.word();
            },
            .destroy => {},
            .attr => {
                item.key = try r.name();
                item.value = try r.string();
            },
            .listen, .unlisten => {
                item.key = try r.name();
                item.binding = try r.word();
                if (item.binding == 0 or item.binding > std.math.maxInt(i32)) return error.InvalidBinding;
            },
        }
        return item;
    }
};

/// Borrowed during event dispatch. Both the WebAssembly renderer and the
/// native host use this boundary so private input never enters a guest.
pub const Input = struct {
    value: []const u8,
    key: []const u8,
    mods: i32,
    x: i32,
    y: i32,
    button: i32,
    // Supplemental data does not overload the W3C key, button or modifiers.
    tree: ?TreeInput = null,
};

pub const TreeInput = struct {
    drag_key: []const u8,
    external_drop: bool,
    detail: u32,
};

/// A menu originates at a mounted row. The list itself emits changes and
/// drops. Ordinary DOM drops (including other draggables over a list) have
/// no tree source and must keep their original dispatch shape.
pub fn treeControl(engine: *Ui, event: *const events.Event) ?dom.NodeId {
    switch (event.type) {
        .contextmenu, .change => {},
        .drop => if (event.drag_key.len == 0) return null,
        else => return null,
    }
    const lists = &engine.virtual_lists.entries;
    if (lists.contains(event.target)) return event.target;
    if (event.type == .contextmenu) {
        const row = engine.doc.get(event.target) orelse return null;
        if (lists.contains(row.parent)) return row.parent;
    }
    return null;
}

fn coordinate(v: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -2147483648.0, 2147483520.0));
}

pub fn inputForEvent(engine: *Ui, event: *const events.Event) ?Input {
    const doc = engine.doc;
    const target = doc.get(event.target) orelse return null;
    const kind = target.getAttr(doc.atoms.type) orelse "";
    const tree = treeControl(engine, event);
    const private_tree = if (tree) |id| doc.getAttribute(id, "data-private") != null or
        std.ascii.eqlIgnoreCase(doc.getAttribute(id, "type") orelse "", "password") else false;
    const secret = private_tree or std.ascii.eqlIgnoreCase(kind, "password") or doc.getAttribute(event.target, "data-private") != null;
    const check = std.ascii.eqlIgnoreCase(kind, "checkbox") or std.ascii.eqlIgnoreCase(kind, "radio");
    // Code editors often hold megabytes. Keyboard shortcuts only need
    // modifiers and key names. Input/change still deliver the edited text.
    const key_only = switch (event.type) {
        .keydown, .keyup, .pointerdown, .pointerup, .pointermove, .pointercancel, .pointerenter, .pointerleave, .pointerover, .pointerout, .wheel, .scroll, .contextmenu => doc.getAttribute(event.target, "data-key-only") != null,
        else => false,
    };
    const value: []const u8 = if (secret or key_only or event.type.isOutside()) "" else if (event.drag_source != 0)
        event.data
    else if (check)
        (if (target.state.checked) "true" else "false")
    else if (event.type == .drop or event.type == .beforeinput or event.type == .compositionupdate)
        event.data
    else if (event.type == .pointermove and target.tag == doc.atoms.textarea and doc.getAttribute(event.target, "data-text-mark-hover") != null)
        engine.ix.textMarkAt(event.target, event.x, event.y) orelse ""
    else if (target.tag == doc.atoms.input or target.tag == doc.atoms.textarea or target.tag == doc.atoms.select)
        engine.ix.value(event.target)
    else
        event.data;
    // Preserve named navigation keys for private fields without forwarding
    // the characters typed into a secret or the value of that field.
    const key = if (event.type.isOutside() or (secret and (std.unicode.utf8CountCodepoints(event.key) catch 0) <= 1)) "" else event.key;
    const x = switch (event.type) {
        .wheel => event.delta_x,
        .scroll => target.scroll_x,
        else => event.x,
    };
    const y = switch (event.type) {
        .wheel => event.delta_y,
        .scroll => target.scroll_y,
        else => event.y,
    };
    return .{
        .value = value,
        .key = key,
        .mods = @as(u8, @bitCast(event.mods)) & 15,
        .x = coordinate(x),
        .y = coordinate(y),
        .button = event.button,
        .tree = if (tree != null and !secret and !key_only) .{
            .drag_key = event.drag_key,
            .external_drop = event.external_drop,
            .detail = event.detail,
        } else null,
    };
}

pub const Handler = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque, u32, []const u8, *events.Event) void,
};

const Observation = enum(i32) {
    layout = 1,
    resize = 2,
    mount = 3,
    bounds = 4,

    fn parse(name: []const u8) ?Observation {
        if (eq(u8, name, "bounds")) return .bounds;
        if (eq(u8, name, "layout")) return .layout;
        if (eq(u8, name, "resize")) return .resize;
        if (eq(u8, name, "mount")) return .mount;
        return null;
    }
};

const Geometry = [8]i32;

fn pixel(v: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -2147483648.0, 2147483520.0));
}

fn measure(doc: *dom.Document, id: dom.NodeId) ?Geometry {
    const n = doc.get(id) orelse return null;
    const box = layout.boxOfNode(n) orelse return null;
    // Descendants may retain cached boxes while an ancestor is display:none.
    var cur = id;
    while (cur != doc.root) {
        const el = doc.get(cur) orelse return null;
        const b = layout.boxOfNode(el) orelse return null;
        if (!b.placed) return null;
        cur = el.parent;
    }
    const client = box.paddingBox();
    return .{
        pixel(box.x + box.rel_x),            pixel(box.y + box.rel_y),
        pixel(box.w),                        pixel(box.h),
        pixel(n.scroll_x),                   pixel(n.scroll_y),
        pixel(@max(client.w, box.scroll_w)), pixel(@max(client.h, box.scroll_h)),
    };
}

const Listener = struct {
    handle: u32,
    binding: u32,
    name: []const u8,
    handler: Handler,
    listener: u32 = 0,
    observation: ?Observation,
    previous: ?Geometry = null,

    fn invoke(context: ?*anyopaque, e: *events.Event) void {
        const self: *Listener = @ptrCast(@alignCast(context.?));
        self.handler.call(self.handler.context, self.binding, self.name, e);
    }

    fn release(self: *Listener, ui: *Ui) void {
        if (self.listener != 0) ui.ix.removeListener(self.listener);
        ui.gpa.free(self.name);
        ui.gpa.destroy(self);
    }
};

const Node = struct {
    id: dom.NodeId = 0,
    text: bool,
    parent: u32 = 0,
    depth: u32 = 0, // zero until inserted
    removed: bool = false,
    children: u32 = 0,
    // Shadow ancestry only. Sibling order belongs to the actual document.
    first: u32 = 0,
    prev: u32 = 0,
    next: u32 = 0,
};
const Nodes = std.AutoHashMapUnmanaged(u32, Node);
const Listeners = std.AutoHashMapUnmanaged(u32, *Listener);

/// Bind one instance to one UI and one parent. Release before destroying the
/// UI. The host owns the parent and must leave all guest subtrees intact.
pub const Tree = struct {
    nodes: Nodes = .empty,
    listeners: Listeners = .empty,
    observers: std.ArrayList(*Listener) = .empty,
    parent: dom.NodeId = 0,
    owner: ?*Ui = null,
    poisoned: bool = false,
    last_handle: u32 = 0,
    last_binding: u32 = 0,
    move_budget: usize = max_ops,

    pub fn deinit(self: *Tree, ui: *Ui) void {
        std.debug.assert(self.owner == null or self.owner == ui);
        var it = self.listeners.valueIterator();
        while (it.next()) |l| l.*.release(ui);
        self.listeners.deinit(ui.gpa);
        self.observers.deinit(ui.gpa);
        var nodes = self.nodes.valueIterator();
        while (nodes.next()) |n| {
            if (n.parent == 0 and ui.doc.isAlive(n.id)) ui.destroyNode(n.id);
        }
        self.nodes.deinit(ui.gpa);
        self.* = .{};
    }

    pub fn node(self: *const Tree, handle: u32) dom.NodeId {
        const n = self.nodes.get(handle) orelse return 0;
        return if (!self.poisoned and self.owner.?.doc.isAlive(n.id)) n.id else 0;
    }

    /// Inverse lookup for starting a capture. Retain only the guest handle
    /// across patches and resolve it with node() on subsequent pointer events.
    pub fn mountHandle(self: *const Tree, id: dom.NodeId) u32 {
        if (id == 0 or self.poisoned or self.owner == null or !self.owner.?.doc.isAlive(id)) return 0;
        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.id == id) return entry.key_ptr.*;
        }
        return 0;
    }

    /// Poll once after layout. A count word precedes each batch of 11-word
    /// rows: engine ID, binding, x/y (viewport for bounds, else parent-relative), width and
    /// height, scroll x/y, scroll width/height, and Observation ordinal.
    pub fn observe(self: *const Tree, ui: *Ui, out: *std.ArrayList(i32)) !void {
        out.clearRetainingCapacity();
        if (self.poisoned or self.owner != ui or self.observers.items.len == 0) return;
        // Allocate once before updating delivery state, so an allocation
        // failure cannot consume a mount or resize notification.
        try out.ensureTotalCapacity(ui.gpa, 1 + 11 * self.observers.items.len);
        out.appendAssumeCapacity(0);
        for (self.observers.items) |l| {
            const kind = l.observation.?;
            if (kind == .mount and l.previous != null) continue;
            const id = self.node(l.handle);
            var g = measure(ui.doc, id) orelse {
                l.previous = null;
                continue;
            };
            if (kind == .bounds) {
                // Unlike layout, an anchored popup needs the trigger in
                // viewport coordinates. Use the painted border box so nested
                // scrolling, sticky positioning and transforms all agree
                // with the pixel the user pointed at.
                // The element precedes its ::before and ::after paint
                // records, which may share its node ID (e.g. a tab underline).
                for (ui.dl.hits.items) |hit| {
                    if (hit.node != id or hit.text) continue;
                    const transform = hit.inv.invert() orelse continue;
                    const rect = transform.boundsOf(hit.rect);
                    g[0] = pixel(rect.x);
                    g[1] = pixel(rect.y);
                    g[2] = pixel(rect.w);
                    g[3] = pixel(rect.h);
                    break;
                } else {
                    // Non-interactive boxes may have no hit entry.
                    const origin = ui.ix.contentOrigin(id) orelse continue;
                    const box = layout.boxOfNode(ui.doc.node(id)) orelse continue;
                    const content = box.contentBox();
                    g[0] = pixel(origin[0] - content.x);
                    g[1] = pixel(origin[1] - content.y);
                }
            }
            if (l.previous) |old| {
                if (kind == .resize) {
                    if (g[2] == old[2] and g[3] == old[3]) continue;
                } else if (eq(i32, &old, &g)) continue;
            }
            l.previous = g;
            out.appendAssumeCapacity(@bitCast(id));
            out.appendAssumeCapacity(@intCast(l.binding));
            out.appendSliceAssumeCapacity(&g);
            out.appendAssumeCapacity(@backingInt(kind));
            out.items[0] += 1;
        }
        if (out.items[0] == 0) out.clearRetainingCapacity();
    }

    pub fn binding(self: *const Tree, id: dom.NodeId, name: []const u8) u32 {
        if (id == 0) return 0;
        var result: u32 = 0;
        var it = self.listeners.valueIterator();
        while (it.next()) |entry| {
            const l = entry.*;
            if (eq(u8, l.name, name) and self.node(l.handle) == id and
                (result == 0 or l.binding < result)) result = l.binding;
        }
        return result;
    }

    fn live(self: *const Tree, handle: u32) bool {
        var current = handle;
        while (current != 0) {
            const n = self.nodes.get(current) orelse return false;
            if (n.removed) return false;
            current = n.parent;
        }
        return true;
    }

    fn unlink(self: *Tree, n: *Node) void {
        if (n.parent == 0) return;
        const p = self.nodes.getPtr(n.parent).?;
        p.children -= 1;
        if (n.prev == 0) p.first = n.next else self.nodes.getPtr(n.prev).?.next = n.next;
        if (n.next != 0) self.nodes.getPtr(n.next).?.prev = n.prev;
        n.prev = 0;
        n.next = 0;
    }

    // Validate and update descendant depths on the staged copy. The visit
    // budget prevents repeated moves of a large tree monopolizing the host.
    fn setDepth(self: *Tree, n: *Node, depth: u32) !void {
        if (depth > max_depth) return error.InvalidParent;
        if (self.move_budget == 0) return error.LimitExceeded;
        self.move_budget -= 1;
        n.depth = depth;
        var id = n.first;
        while (id != 0) {
            const child = self.nodes.getPtr(id).?;
            try self.setDepth(child, depth + 1);
            id = child.next;
        }
    }

    fn validate(self: *Tree, ui: *Ui, rec: Record, handler: Handler) !void {
        const h = rec.handle;
        if (rec.op == .element or rec.op == .text) {
            if (self.nodes.contains(h) or self.nodes.count() >= max_ops) return error.InvalidHandle;
            try self.nodes.put(ui.gpa, h, .{ .text = rec.op == .text });
            return;
        }
        const n = self.nodes.getPtr(h) orelse return error.InvalidHandle;
        if (!self.live(h)) return error.InvalidHandle;
        if (rec.op == .insert) {
            const moving = n.depth != 0 and n.parent != rec.parent;
            if (rec.before != 0) {
                const b = self.nodes.get(rec.before) orelse return error.InvalidSibling;
                if (h == rec.before or b.parent != rec.parent or b.removed or b.depth == 0) return error.InvalidSibling;
            }
            var depth: u32 = 1;
            if (rec.parent != 0) {
                const p = self.nodes.getPtr(rec.parent) orelse return error.InvalidParent;
                if (p.text or p.depth == 0 or !self.live(rec.parent) or p.depth >= max_depth) return error.InvalidParent;
                depth = p.depth + 1;
            }
            if (moving) {
                var ancestor = rec.parent;
                while (ancestor != 0) {
                    if (ancestor == h) return error.InvalidParent;
                    ancestor = self.nodes.get(ancestor).?.parent;
                }
                self.unlink(n);
                try self.setDepth(n, depth);
            }
            if ((moving or n.depth == 0) and rec.parent != 0) {
                const p = self.nodes.getPtr(rec.parent).?;
                p.children += 1;
                n.next = p.first;
                if (n.next != 0) self.nodes.getPtr(n.next).?.prev = h;
                p.first = h;
            }
            n.parent = rec.parent;
            n.depth = depth;
            return;
        }
        if (n.depth == 0) return error.DetachedNode;
        if (rec.op == .destroy) {
            n.removed = true;
            self.unlink(n);
            return;
        }
        if (n.text != (rec.op == .set_text)) return error.InvalidKind;
        switch (rec.op) {
            .listen => {
                if (self.listeners.contains(rec.binding) or self.listeners.count() >= max_ops) return error.InvalidBinding;
                const l = try ui.gpa.create(Listener);
                errdefer ui.gpa.destroy(l);
                l.* = .{ .binding = rec.binding, .handle = h, .name = try ui.gpa.dupe(u8, rec.key), .handler = handler, .observation = Observation.parse(rec.key) };
                errdefer ui.gpa.free(l.name);
                try self.listeners.put(ui.gpa, rec.binding, l);
            },
            .unlisten => {
                const l = self.listeners.get(rec.binding) orelse return error.InvalidBinding;
                if (l.handle != h or !eq(u8, rec.key, l.name)) return error.InvalidBinding;
                _ = self.listeners.remove(rec.binding);
            },
            else => {},
        }
    }

    fn mutate(self: *Tree, ui: *Ui, rec: Record) !void {
        const doc = ui.doc;
        const n = self.nodes.getPtr(rec.handle).?;
        switch (rec.op) {
            .element => n.id = try doc.createElement(rec.key),
            .text => n.id = try doc.createText(rec.value),
            .insert => {
                const parent = if (rec.parent == 0) self.parent else self.nodes.get(rec.parent).?.id;
                const before = if (rec.before == 0) 0 else self.nodes.get(rec.before).?.id;
                const move = doc.node(n.id).parent != 0;
                const focused = doc.focused;
                const pending = ui.pending_autofocus;
                doc.insertBefore(parent, n.id, before);
                if (move) {
                    doc.focused = focused;
                    ui.pending_autofocus = pending;
                }
            },
            .destroy => ui.destroyNode(n.id),
            .set_text => try doc.setText(n.id, rec.value),
            .attr, .remove_attr => {
                var buf: [256]u8 = undefined;
                const name = std.ascii.lowerString(&buf, rec.key);
                const set = rec.op == .attr;
                // Spark View.scrollTop is a property. Consume it without
                // invalidating CSS or the accessibility tree on every frame.
                if (eq(u8, name, "data-eb-scroll-top")) {
                    _ = ui.pending_scroll_top.swapRemove(n.id);
                    if (set) {
                        const top = std.fmt.parseUnsigned(i32, rec.value, 10) catch return;
                        try ui.pending_scroll_top.put(ui.gpa, n.id, top);
                    }
                    return;
                }
                if (set) try doc.setAttribute(n.id, name, rec.value) else try doc.removeAttribute(n.id, name);
                if (eq(u8, name, "value") and layout.isTextInput(doc, n.id)) {
                    // Input events often echo the current field. setValue
                    // preserves selection, composition and undo on equal text.
                    if (set and eq(u8, doc.getAttribute(n.id, "data-edit-source") orelse "", "peer"))
                        try ui.ix.setPeerValue(n.id, rec.value)
                    else
                        try ui.ix.setValue(n.id, rec.value);
                }
                if (set and eq(u8, name, "autofocus") and ui.pending_autofocus == 0) ui.pending_autofocus = n.id;
            },
            .listen => {
                const l = self.listeners.get(rec.binding).?;
                if (l.observation != null) return;
                if (events.EventType.fromName(l.name)) |kind| {
                    l.listener = try ui.ix.addListener(n.id, kind, Listener.invoke, l);
                }
            },
            .unlisten => {
                // A retained element can be rebound to a different item.
                // A press belongs to the old source, and acceptance of an
                // old drop zone never authorizes its replacement.
                if (ui.ix.pointer_capture == n.id) switch (events.EventType.fromName(rec.key) orelse return) {
                    .pointerdown, .pointermove, .pointerup, .pointercancel => ui.ix.cancelPress(0),
                    else => {},
                };
                if (!ui.ix.hasInternalDrag()) return;
                const drag = &ui.ix.internal_drag;
                switch (events.EventType.fromName(rec.key) orelse return) {
                    .dragstart, .dragend => if (doc.isInclusiveAncestor(n.id, drag.source)) {
                        ui.ix.cancelPress(0);
                    },
                    .dragover, .drop => if (doc.isInclusiveAncestor(n.id, drag.target)) {
                        drag.accepted = false;
                    },
                    else => {},
                }
            },
        }
    }

    pub fn apply(self: *Tree, ui: *Ui, parent: dom.NodeId, bytes: []const u8, handler: Handler) !void {
        if (self.poisoned) return error.Invalidated;
        if (self.owner != null and (self.owner != ui or self.parent != parent)) return error.WrongDocument;
        if (!ui.doc.isAlive(parent) or !ui.doc.node(parent).isElement()) return error.InvalidParent;
        if (bytes.len > max_bytes) return error.LimitExceeded;
        var reader: Reader = .{ .bytes = bytes };
        if (try reader.word() != 0x31505344 or try reader.word() != bytes.len) return error.InvalidHeader;
        const count = try reader.word();
        if (count > max_ops or count > reader.bytes.len / 8) return error.InvalidCount;
        if (count == 0) {
            if (reader.bytes.len != 0) return error.TrailingBytes;
            return;
        }
        var owned = self.nodes.valueIterator();
        while (owned.next()) |n| {
            const actual = ui.doc.get(n.id) orelse return error.StaleTree;
            const p = if (n.parent == 0) parent else self.nodes.get(n.parent).?.id;
            if (actual.parent != p or actual.child_count < n.children) return error.StaleTree;
            const extra = actual.child_count - n.children;
            if (extra != 0 and !ui.virtual_lists.ownsGeneratedChildren(n.id, extra)) return error.StaleTree;
        }
        var next: Tree = .{ .parent = parent, .owner = ui, .last_handle = self.last_handle, .last_binding = self.last_binding };
        defer {
            next.nodes.deinit(ui.gpa);
            next.observers.deinit(ui.gpa);
            var listeners = next.listeners.iterator();
            while (listeners.next()) |entry| {
                if (!self.listeners.contains(entry.key_ptr.*)) entry.value_ptr.*.release(ui);
            }
            next.listeners.deinit(ui.gpa);
        }
        next.nodes = try self.nodes.clone(ui.gpa);
        next.listeners = try self.listeners.clone(ui.gpa);
        const records = try ui.gpa.alloc(Record, count);
        defer ui.gpa.free(records);
        for (records) |*rec| {
            rec.* = try reader.record();
            // The guest assigns monotonic IDs but visits siblings backwards.
            // Compare to the last committed batch, not to the previous op.
            if (rec.op == .element or rec.op == .text) {
                if (rec.handle <= self.last_handle) return error.InvalidHandle;
                next.last_handle = @max(next.last_handle, rec.handle);
            }
            if (rec.op == .listen) {
                if (rec.binding <= self.last_binding) return error.InvalidBinding;
                next.last_binding = @max(next.last_binding, rec.binding);
            }
            if (rec.op == .unlisten and !self.listeners.contains(rec.binding)) return error.InvalidBinding;
            try next.validate(ui, rec.*, handler);
        }
        if (reader.bytes.len != 0) return error.TrailingBytes;
        var staged = next.nodes.valueIterator();
        while (staged.next()) |n| if (n.depth == 0) return error.DetachedNode;
        var observed = next.listeners.valueIterator();
        while (observed.next()) |l| {
            if (l.*.observation != null and next.live(l.*.handle)) try next.observers.append(ui.gpa, l.*);
        }
        // An allocation failure inside the engine can leave partial DOM
        // changes. Reject further diffs until the host recreates the UI.
        for (records) |rec| next.mutate(ui, rec) catch |err| {
            self.poisoned = true;
            return err;
        };
        var nodes = next.nodes.iterator();
        while (nodes.next()) |entry| {
            if (!ui.doc.isAlive(entry.value_ptr.id)) next.nodes.removeByPtr(entry.key_ptr);
        }
        var listeners = next.listeners.iterator();
        while (listeners.next()) |entry| {
            const l = entry.value_ptr.*;
            if (!next.nodes.contains(l.handle)) {
                if (!self.listeners.contains(l.binding)) l.release(ui);
                next.listeners.removeByPtr(entry.key_ptr);
            }
        }
        // The deferred cleanup now holds the old maps and releases only
        // listeners that did not survive into the new document state.
        std.mem.swap(Tree, self, &next);
    }
};

const TestBatch = struct {
    data: [4096]u8 = undefined,
    len: usize = 12,
    count: u32 = 0,
    fn put(b: *TestBatch, v: u32) void {
        std.mem.writeInt(u32, b.data[b.len..][0..4], v, .little);
        b.len += 4;
    }
    fn string(b: *TestBatch, s: []const u8) void {
        b.put(@intCast(s.len));
        @memcpy(b.data[b.len..][0..s.len], s);
        b.len += s.len;
    }
    fn add(b: *TestBatch, r: Record) void {
        b.count += 1;
        b.put(@backingInt(r.op));
        b.put(r.handle);
        switch (r.op) {
            .element, .remove_attr => b.string(r.key),
            .text, .set_text => b.string(r.value),
            .attr => {
                b.string(r.key);
                b.string(r.value);
            },
            .insert => {
                b.put(r.parent);
                b.put(r.before);
            },
            .listen, .unlisten => {
                b.string(r.key);
                b.put(r.binding);
            },
            .destroy => {},
        }
    }
    fn finish(b: *TestBatch) []u8 {
        std.mem.writeInt(u32, b.data[0..4], 0x31505344, .little);
        std.mem.writeInt(u32, b.data[4..8], @intCast(b.len), .little);
        std.mem.writeInt(u32, b.data[8..12], b.count, .little);
        return b.data[0..b.len];
    }
};

fn testEvent(ctx: ?*anyopaque, id: u32, _: []const u8, ev: *events.Event) void {
    const out: *u32 = @ptrCast(@alignCast(ctx.?));
    out.* = id;
    ev.preventDefault();
}

test "DSP1 retained input, move, event, teardown" {
    const gpa = std.testing.allocator;
    const ui = try Ui.create(gpa, .{ .fonts = try @import("text/font.zig").MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    var fired: u32 = 0;
    const handler: Handler = .{ .call = testEvent, .context = &fired };
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "div" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .text, .handle = 2, .value = "<b>λ</b>" });
    b.add(.{ .op = .insert, .handle = 2, .parent = 1 });
    b.add(.{ .op = .element, .handle = 3, .key = "textarea" });
    b.add(.{ .op = .insert, .handle = 3, .parent = 1 });
    b.add(.{ .op = .attr, .handle = 3, .key = "value", .value = "hello" });
    b.add(.{ .op = .listen, .handle = 3, .key = "mousedown", .binding = 9 });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqualStrings("<b>λ</b>", ui.doc.node(tree.node(2)).text.items);
    const field = tree.node(3);
    ui.ix.focus(field, true);
    const edit = try ui.ix.editState(field);
    edit.caret = 2;
    var e: events.Event = .{ .type = .pointerdown, .target = field };
    try std.testing.expect(!ui.ix.dispatch(&e));
    try std.testing.expectEqual(9, fired);
    b = .{};
    b.add(.{ .op = .insert, .handle = 3, .parent = 1, .before = 2 });
    b.add(.{ .op = .attr, .handle = 3, .key = "value", .value = "hello" });
    b.add(.{ .op = .unlisten, .handle = 3, .key = "mousedown", .binding = 9 });
    b.add(.{ .op = .listen, .handle = 3, .key = "format", .binding = 10 });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqual(field, ui.doc.node(tree.node(1)).first_child);
    try std.testing.expectEqual(field, ui.doc.focused);
    try std.testing.expectEqual(2, edit.caret);
    try std.testing.expectEqual(10, tree.binding(field, "format"));
    try std.testing.expectEqual(0, tree.binding(field, "mousedown"));
    b = .{};
    b.add(.{ .op = .element, .handle = 4, .key = "div" });
    b.add(.{ .op = .insert, .handle = 4 });
    b.add(.{ .op = .insert, .handle = 1, .parent = 4 });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqual(3, tree.nodes.get(3).?.depth);
    b = .{};
    b.add(.{ .op = .insert, .handle = 4, .parent = 1 });
    try std.testing.expectError(error.InvalidParent, tree.apply(ui, parent, b.finish(), handler));
    b = .{};
    b.add(.{ .op = .insert, .handle = 3, .parent = 4 });
    b.add(.{ .op = .destroy, .handle = 1 });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqual(field, tree.node(3));
    try std.testing.expectEqual(field, ui.doc.focused);
    try std.testing.expectEqual(2, edit.caret);
    try std.testing.expectEqual(10, tree.binding(field, "format"));
    b = .{};
    b.add(.{ .op = .destroy, .handle = 4 });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqual(0, tree.node(3));
    try std.testing.expectEqual(0, tree.listeners.count());
    try std.testing.expect(!ui.doc.isAlive(field));
    b = .{};
    b.add(.{ .op = .element, .handle = 3, .key = "input" });
    b.add(.{ .op = .insert, .handle = 3 });
    try std.testing.expectError(error.InvalidHandle, tree.apply(ui, parent, b.finish(), handler));
}

test "DSP1 pointer capture never transfers a pending release to a replacement binding" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    const Probe = struct {
        cancelled: usize = 0,
        released: u32 = 0,
        fn record(ctx: ?*anyopaque, binding_id: u32, _: []const u8, e: *events.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (e.type) {
                .pointerdown => e.preventDefault(),
                .pointercancel => self.cancelled += 1,
                .pointerup => self.released = binding_id,
                else => unreachable,
            }
        }
    };
    var probe: Probe = .{};
    const handler: Handler = .{ .call = Probe.record, .context = &probe };
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "div" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:90px;height:60px" });
    b.add(.{ .op = .attr, .handle = 1, .key = "data-pointer-capture", .value = "primary" });
    b.add(.{ .op = .listen, .handle = 1, .key = "pointerdown", .binding = 1 });
    b.add(.{ .op = .listen, .handle = 1, .key = "pointercancel", .binding = 2 });
    b.add(.{ .op = .listen, .handle = 1, .key = "pointerup", .binding = 3 });
    try tree.apply(ui, parent, b.finish(), handler);
    ui.resize(200, 180, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    ix.pointerDown(20, 20, 0, .{});
    try t.expect(ix.hasPointerCapture());
    b = .{};
    b.add(.{ .op = .unlisten, .handle = 1, .key = "pointerup", .binding = 3 });
    b.add(.{ .op = .listen, .handle = 1, .key = "pointerup", .binding = 4 });
    try tree.apply(ui, parent, b.finish(), handler);
    ix.pointerUp(20, 20, 0, .{});
    try t.expectEqual(1, probe.cancelled);
    try t.expectEqual(0, probe.released);
    ix.pointerDown(20, 20, 0, .{});
    ix.pointerUp(160, 20, 0, .{});
    try t.expectEqual(4, probe.released);
}

test "DSP1 internal drag cannot follow a replacement binding on a retained row" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    const Probe = struct {
        starts: usize = 0,
        ends: usize = 0,
        drops: usize = 0,

        fn record(ctx: ?*anyopaque, _: u32, _: []const u8, e: *events.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (e.type) {
                .dragstart => self.starts += 1,
                .dragend => self.ends += 1,
                .dragover => e.preventDefault(),
                .drop => self.drops += 1,
                else => unreachable,
            }
        }
    };
    var probe: Probe = .{};
    const handler: Handler = .{ .call = Probe.record, .context = &probe };
    var b: TestBatch = .{};
    for ([_]u32{ 1, 2 }) |h| {
        b.add(.{ .op = .element, .handle = h, .key = "div" });
        b.add(.{ .op = .insert, .handle = h });
        b.add(.{ .op = .attr, .handle = h, .key = "style", .value = "width:90px;height:60px" });
    }
    b.add(.{ .op = .attr, .handle = 1, .key = "draggable", .value = "true" });
    b.add(.{ .op = .listen, .handle = 1, .key = "dragstart", .binding = 1 });
    b.add(.{ .op = .listen, .handle = 1, .key = "dragend", .binding = 2 });
    b.add(.{ .op = .listen, .handle = 2, .key = "dragover", .binding = 3 });
    b.add(.{ .op = .listen, .handle = 2, .key = "drop", .binding = 4 });
    try tree.apply(ui, parent, b.finish(), handler);
    ui.resize(200, 180, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    ix.pointerDown(20, 20, 0, .{});
    try t.expect(ix.hasInternalDrag());
    b = .{};
    b.add(.{ .op = .unlisten, .handle = 1, .key = "dragstart", .binding = 1 });
    b.add(.{ .op = .listen, .handle = 1, .key = "dragstart", .binding = 5 });
    try tree.apply(ui, parent, b.finish(), handler);
    ix.pointerMove(20, 90, .{});
    ix.pointerUp(20, 90, 0, .{});
    try t.expectEqual(0, probe.starts);

    ix.pointerDown(20, 20, 0, .{});
    ix.pointerMove(20, 90, .{});
    try t.expect(ix.internal_drag.accepted);
    b = .{};
    b.add(.{ .op = .unlisten, .handle = 2, .key = "drop", .binding = 4 });
    b.add(.{ .op = .listen, .handle = 2, .key = "drop", .binding = 6 });
    try tree.apply(ui, parent, b.finish(), handler);
    ix.pointerUp(20, 90, 0, .{});
    try t.expectEqual(1, probe.starts);
    try t.expectEqual(1, probe.ends);
    try t.expectEqual(0, probe.drops);
}

test "DSP1 rejects malformed packets atomically and isolates mount points" {
    const gpa = std.testing.allocator;
    const ui = try Ui.create(gpa, .{ .fonts = try @import("text/font.zig").MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    var fired: u32 = 0;
    const handler: Handler = .{ .call = testEvent, .context = &fired };
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "button" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .text, .handle = 2, .value = "old" });
    b.add(.{ .op = .insert, .handle = 2, .parent = 1 });
    b.add(.{ .op = .listen, .handle = 1, .key = "click", .binding = 7 });
    const bytes = b.finish();
    for (0..bytes.len) |cut| {
        std.mem.writeInt(u32, bytes[4..8], @intCast(cut), .little);
        if (tree.apply(ui, parent, bytes[0..cut], handler)) return error.TruncationAccepted else |_| {}
        try std.testing.expectEqual(0, ui.doc.node(parent).child_count);
    }
    try tree.apply(ui, parent, b.finish(), handler);
    const button = tree.node(1);
    const text_node = tree.node(2);
    b = .{};
    b.add(.{ .op = .set_text, .handle = 2, .value = "must not commit" });
    b.add(.{ .op = .unlisten, .handle = 1, .key = "click", .binding = 7 });
    b.add(.{ .op = .listen, .handle = 1, .key = "input", .binding = 8 });
    const good_len = b.len;
    const invalid = [_]Record{
        .{ .op = .element, .handle = 1, .key = "button" },
        .{ .op = .destroy, .handle = 99 },
        .{ .op = .insert, .handle = 1, .parent = 1 },
        .{ .op = .insert, .handle = 1, .before = 2 },
        .{ .op = .insert, .handle = 2, .parent = 1, .before = 2 },
        .{ .op = .listen, .handle = 1, .key = "click", .binding = 8 },
        .{ .op = .set_text, .handle = 1, .value = "bad" },
        .{ .op = .attr, .handle = 2, .key = "name", .value = "bad" },
        .{ .op = .attr, .handle = 1, .key = "bad name" },
        .{ .op = .attr, .handle = 1, .key = "name", .value = "\xff" },
        .{ .op = .element, .handle = 3, .key = "detached" },
    };
    for (invalid) |record| {
        b.len = good_len;
        b.count = 3;
        b.add(record);
        if (tree.apply(ui, parent, b.finish(), handler)) return error.InvalidRecordAccepted else |_| {}
        try std.testing.expectEqualStrings("old", ui.doc.node(text_node).text.items);
        try std.testing.expectEqual(7, tree.binding(button, "click"));
        try std.testing.expectEqual(0, tree.binding(button, "input"));
    }
    b = .{};
    b.add(.{ .op = .destroy, .handle = 1 });
    b.add(.{ .op = .set_text, .handle = 2, .value = "stale" });
    try std.testing.expectError(error.InvalidHandle, tree.apply(ui, parent, b.finish(), handler));
    try std.testing.expectError(error.WrongDocument, tree.apply(ui, button, b.finish(), handler));
    b = .{};
    b.add(.{ .op = .set_text, .handle = 2, .value = "newλ" });
    b.add(.{ .op = .attr, .handle = 1, .key = "ariaLabel", .value = "test" });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expectEqualStrings("newλ", ui.doc.node(text_node).text.items);
    try std.testing.expectEqualStrings("test", ui.doc.getAttribute(button, "arialabel").?);
    b = .{};
    b.add(.{ .op = .remove_attr, .handle = 1, .key = "ariaLabel" });
    try tree.apply(ui, parent, b.finish(), handler);
    try std.testing.expect(ui.doc.getAttribute(button, "arialabel") == null);
    const foreign = try ui.doc.createElement("input");
    ui.doc.appendChild(button, foreign);
    try std.testing.expectError(error.StaleTree, tree.apply(ui, parent, b.finish(), handler));
    try std.testing.expect(ui.doc.isAlive(foreign));
    ui.destroyNode(foreign);
}

test "DSP1 scrollTop targets new rows, preserves gestures and cancels stale requests" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    ui.resize(480, 320, 1);
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    var rows: std.ArrayList(i32) = .empty;
    defer rows.deinit(t.allocator);
    var fired: u32 = 0;
    const handler: Handler = .{ .call = testEvent, .context = &fired };
    const key = "data-eb-scroll-top";
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "div" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:120px;height:50px;overflow:auto" });
    b.add(.{ .op = .attr, .handle = 1, .key = key, .value = "500" });
    b.add(.{ .op = .listen, .handle = 1, .key = "layout", .binding = 1 });
    b.add(.{ .op = .listen, .handle = 1, .key = "scroll", .binding = 2 });
    b.add(.{ .op = .element, .handle = 2, .key = "div" });
    b.add(.{ .op = .insert, .handle = 2, .parent = 1 });
    b.add(.{ .op = .attr, .handle = 2, .key = "style", .value = "width:300px;height:160px" });
    try tree.apply(ui, parent, b.finish(), handler);
    const id = tree.node(1);
    _ = try ui.update();
    try t.expectEqual(2, fired);
    try tree.observe(ui, &rows);
    try t.expectEqual(110, rows.items[8]);

    // Prepending a page changes the content height in this same frame.
    try t.expect(ui.ix.scrollTo(id, 17, 34));
    b = .{};
    b.add(.{ .op = .attr, .handle = 1, .key = key, .value = "234" });
    b.add(.{ .op = .attr, .handle = 2, .key = "style", .value = "width:300px;height:360px" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try t.expectEqualSlices(i32, &.{ 17, 234 }, rows.items[7..9]);

    // A touch movement echoed by the integer layout observer must not
    // trigger a second scroll event or erase fractional pixels.
    try t.expect(ui.ix.scrollTo(id, 17, 123.25));
    fired = 0;
    b = .{};
    b.add(.{ .op = .attr, .handle = 1, .key = key, .value = "123" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try t.expectEqual(@as(f32, 123.25), ui.doc.node(id).scroll_y);
    try t.expectEqual(0, fired);
    for ([_][]const u8{ "bad", "-1", "2147483648" }) |invalid| {
        b = .{};
        b.add(.{ .op = .attr, .handle = 1, .key = key, .value = "10" });
        b.add(.{ .op = .attr, .handle = 1, .key = key, .value = invalid });
        try tree.apply(ui, parent, b.finish(), handler);
        _ = try ui.update();
        try t.expectEqual(0, fired);
    }
    b = .{};
    b.add(.{ .op = .attr, .handle = 1, .key = key, .value = "81" });
    try tree.apply(ui, parent, b.finish(), handler);
    tree.deinit(ui);
    tree = .{};
    _ = try ui.update();
    try t.expectEqual(0, fired);
}

test "DSP1 post-layout subscriptions measure boxes and suppress unchanged frames" {
    const gpa = std.testing.allocator;
    const ui = try Ui.create(gpa, .{ .fonts = try @import("text/font.zig").MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    ui.resize(480, 320, 1);
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    var rows: std.ArrayList(i32) = .empty;
    defer rows.deinit(gpa);
    const handler: Handler = .{ .call = testEvent };
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "div" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:120px;height:50px;overflow:auto;margin-left:13px" });
    b.add(.{ .op = .element, .handle = 2, .key = "div" });
    b.add(.{ .op = .insert, .handle = 2, .parent = 1 });
    b.add(.{ .op = .attr, .handle = 2, .key = "style", .value = "width:300px;height:160px" });
    b.add(.{ .op = .listen, .handle = 1, .key = "layout", .binding = 101 });
    b.add(.{ .op = .listen, .handle = 1, .key = "resize", .binding = 102 });
    b.add(.{ .op = .listen, .handle = 1, .key = "mount", .binding = 103 });
    try tree.apply(ui, parent, b.finish(), handler);
    const id = tree.node(1);
    try std.testing.expectEqual(1, tree.mountHandle(id));
    try std.testing.expectEqual(0, tree.mountHandle(parent));
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(0, rows.items.len);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(34, rows.items.len);
    try std.testing.expectEqual(3, rows.items[0]);
    var seen: u8 = 0;
    for (0..3) |i| {
        const row = rows.items[1 + i * 11 ..][0..11];
        try std.testing.expectEqual(@as(i32, @bitCast(id)), row[0]);
        try std.testing.expectEqual(100 + row[10], row[1]);
        try std.testing.expectEqual(13, row[2]);
        try std.testing.expectEqualSlices(i32, &.{ 120, 50, 0, 0, 300, 160 }, row[4..10]);
        seen |= @as(u8, 1) << @intCast(row[10]);
    }
    try std.testing.expectEqual(14, seen);
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(0, rows.items.len);
    try std.testing.expect(ui.ix.scrollTo(id, 25, 31));
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(12, rows.items.len);
    try std.testing.expectEqual(101, rows.items[2]);
    try std.testing.expectEqualSlices(i32, &.{ 25, 31 }, rows.items[7..9]);

    b = .{};
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:140px;height:40px;overflow:auto" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(23, rows.items.len);
    try std.testing.expectEqual(2, rows.items[0]);
    try std.testing.expectEqual(203, rows.items[2] + rows.items[13]);
    try std.testing.expectEqualSlices(i32, &.{ 140, 40 }, rows.items[5..7]);

    b = .{};
    b.add(.{ .op = .unlisten, .handle = 1, .key = "layout", .binding = 101 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:150px;height:40px" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(12, rows.items.len);
    try std.testing.expectEqual(102, rows.items[2]);
    // A hidden ancestor can leave an old layout box on its descendants.
    // The next visible frame must remeasure them without remounting.
    b = .{};
    b.add(.{ .op = .listen, .handle = 2, .key = "resize", .binding = 104 });
    b.add(.{ .op = .listen, .handle = 2, .key = "mount", .binding = 105 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "display:none" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(0, rows.items.len);
    b = .{};
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "width:150px;height:40px" });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(34, rows.items.len);
    try std.testing.expectEqual(311, rows.items[2] + rows.items[13] + rows.items[24]);
    b = .{};
    b.add(.{ .op = .destroy, .handle = 1 });
    try tree.apply(ui, parent, b.finish(), handler);
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(0, rows.items.len);
    try std.testing.expectEqual(0, tree.mountHandle(id));
}

test "DSP1 viewport bounds follow a scrolling ancestor without changing local layout" {
    const gpa = std.testing.allocator;
    const ui = try Ui.create(gpa, .{ .fonts = try @import("text/font.zig").MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    ui.resize(480, 320, 1);
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    var rows: std.ArrayList(i32) = .empty;
    defer rows.deinit(gpa);
    var b: TestBatch = .{};
    b.add(.{ .op = .element, .handle = 1, .key = "div" });
    b.add(.{ .op = .insert, .handle = 1 });
    b.add(.{ .op = .attr, .handle = 1, .key = "style", .value = "margin-left:40px;overflow:auto;width:100px;height:64px" });
    b.add(.{ .op = .element, .handle = 2, .key = "div" });
    b.add(.{ .op = .insert, .handle = 2, .parent = 1 });
    b.add(.{ .op = .attr, .handle = 2, .key = "style", .value = "padding:4px;border:2px solid red;width:220px;height:98px" });
    b.add(.{ .op = .listen, .handle = 2, .key = "bounds", .binding = 1 });
    b.add(.{ .op = .listen, .handle = 2, .key = "layout", .binding = 2 });
    try tree.apply(ui, parent, b.finish(), .{ .call = testEvent });
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(23, rows.items.len);
    const start: usize = if (rows.items[2] == 1) 3 else 14;
    const other: usize = if (start == 3) 14 else 3;
    const x = rows.items[start];
    const y = rows.items[start + 1];
    try std.testing.expect(x >= rows.items[other] + 40);
    try std.testing.expectEqual(rows.items[other + 2], rows.items[start + 2]);
    try std.testing.expect(ui.ix.scrollTo(tree.node(1), 20, 12));
    _ = try ui.update();
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(12, rows.items.len);
    try std.testing.expectEqual(1, rows.items[2]);
    try std.testing.expectEqualSlices(i32, &.{ x - 20, y - 12 }, rows.items[3..5]);
    try tree.observe(ui, &rows);
    try std.testing.expectEqual(0, rows.items.len);
}

test "DSP1 input masks private controls and preserves named keys, wheel deltas and key-only dispatch" {
    const gpa = std.testing.allocator;
    const ui = try Ui.create(gpa, .{ .fonts = try @import("text/font.zig").MockBackend.create(gpa) });
    ui.owns_fonts = true;
    defer ui.destroy();
    const node = try ui.doc.createElement("input");
    defer ui.destroyNode(node);
    var event = events.Event{ .type = .keydown, .target = node, .key = "λ", .data = "λ" };
    try ui.ix.setValue(node, "example");
    try std.testing.expectEqualStrings("example", inputForEvent(ui, &event).?.value);
    try ui.doc.setAttribute(node, "data-key-only", "");
    try std.testing.expectEqualStrings("", inputForEvent(ui, &event).?.value);
    event.type = .input;
    try std.testing.expectEqualStrings("example", inputForEvent(ui, &event).?.value);
    try ui.doc.setAttribute(node, "data-private", "");
    try std.testing.expectEqualStrings("", inputForEvent(ui, &event).?.value);
    event.type = .keydown;
    try std.testing.expectEqualStrings("", inputForEvent(ui, &event).?.key);
    event.key = "ArrowDown";
    try std.testing.expectEqualStrings("ArrowDown", inputForEvent(ui, &event).?.key);
    event.type = .wheel;
    event.delta_x = -2.75;
    event.delta_y = 5.4;
    const wheel = inputForEvent(ui, &event).?;
    try std.testing.expectEqual(@as(i32, -3), wheel.x);
    try std.testing.expectEqual(@as(i32, 5), wheel.y);
}

test "virtual rows - patch input preserves row metadata without overloading buttons or private events" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<file-tree id='tree' rows='row'></file-tree><button id='other'>Other</button>");
    ui.resize(320, 320, 1);
    _ = try ui.update();
    const d = ui.doc;
    const tree = d.elementById("tree");
    const row = ui.virtual_lists.mountedRow(tree, 0).?.slot;
    var event = events.Event{ .type = .drop, .target = tree, .data = "row", .drag_key = "Δ", .mods = .{ .ctrl = true }, .x = 14, .y = 24 };
    const input = inputForEvent(ui, &event).?;
    try t.expectEqualStrings("row", input.value);
    try t.expectEqualStrings("", input.key);
    try t.expectEqual(0, input.button);
    try t.expectEqual(2, input.mods);
    try t.expectEqualStrings("Δ", input.tree.?.drag_key);
    try t.expect(!input.tree.?.external_drop);
    event.data = "";
    event.external_drop = true;
    try t.expect(inputForEvent(ui, &event).?.tree.?.external_drop);
    event.drag_key = "";
    try t.expect(inputForEvent(ui, &event).?.tree == null);

    event = .{ .type = .change, .target = tree, .data = "row", .detail = 1 };
    try t.expectEqual(1, inputForEvent(ui, &event).?.tree.?.detail);
    event.target = d.elementById("other");
    try t.expect(inputForEvent(ui, &event).?.tree == null);
    event = .{ .type = .contextmenu, .target = row, .data = "row", .button = 2 };
    try t.expect(inputForEvent(ui, &event).?.tree != null);
    try d.setAttribute(tree, "data-private", "");
    try t.expectEqualStrings("", inputForEvent(ui, &event).?.value);
    try t.expect(inputForEvent(ui, &event).?.tree == null);
    event = .{ .type = .drop, .target = tree, .data = "row", .drag_key = "secret" };
    try t.expectEqualStrings("", inputForEvent(ui, &event).?.value);
    try t.expect(inputForEvent(ui, &event).?.tree == null);
}

test "DSP1 virtual rows - fresh snapshots accept only the control's mounted slots and spacers" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    ui.resize(320, 260, 1);
    const parent = try @import("html.zig").ensureBody(ui.doc);
    var tree: Tree = .{};
    defer tree.deinit(ui);
    const handler: Handler = .{ .call = testEvent };
    var batch: TestBatch = .{};
    for ([_][]const u8{ "file-tree", "virtual-list" }, 1..) |tag, i| {
        const handle: u32 = @intCast(i);
        batch.add(.{ .op = .element, .handle = handle, .key = tag });
        batch.add(.{ .op = .insert, .handle = handle });
        batch.add(.{ .op = .attr, .handle = handle, .key = "rows", .value = "old\tFirst\nother\tSecond" });
    }
    try tree.apply(ui, parent, batch.finish(), handler);
    _ = try ui.update();
    const first = tree.node(1);
    const second = tree.node(2);
    const slot = ui.virtual_lists.mountedRow(first, 0).?.slot;
    batch = .{};
    batch.add(.{ .op = .attr, .handle = 1, .key = "rows", .value = "new\tUpdated" });
    batch.add(.{ .op = .attr, .handle = 2, .key = "value", .value = "other" });
    try tree.apply(ui, parent, batch.finish(), handler);
    _ = try ui.update();
    const updated = ui.virtual_lists.mountedRow(first, 0).?;
    try t.expectEqualStrings("new", updated.key);
    try t.expectEqual(slot, updated.slot);
    try t.expectEqualStrings("other", ui.ix.value(second));

    // Both an extra element and a foreign replacement with the exact same
    // child count must still invalidate the shadow before applying any edit.
    const foreign = try ui.doc.createElement("div");
    ui.doc.appendChild(first, foreign);
    batch = .{};
    batch.add(.{ .op = .attr, .handle = 2, .key = "value", .value = "old" });
    try t.expectError(error.StaleTree, tree.apply(ui, parent, batch.finish(), handler));
    ui.destroyNode(slot);
    try t.expectError(error.StaleTree, tree.apply(ui, parent, batch.finish(), handler));
    try t.expectEqualStrings("other", ui.ix.value(second));
}
