//! At most one pending direct-touch hold per document. Only touch hosts arm
//! it. Keyboard, mouse and accessibility clicks keep their normal semantics.
const std = @import("std");
const dom = @import("dom.zig");
const events = @import("events.zig");
const Interaction = events.Interaction;
const Id = dom.NodeId;

// A downward swipe must make the same decision here and in refresh.zig.
const slop = 8;
const duration = 0.5;

fn owner(ix: *Interaction) Id {
    if (ix.buttons != 1 or ix.hasPointerCapture() or ix.hasScrollbarDrag() or ix.hasInternalDrag() or
        ix.drag_select != 0 or ix.drag_range != 0 or ix.drag_minimap != 0 or ix.popup != 0) return 0;
    const doc = ix.doc;
    const a = &doc.atoms;
    const inert = doc.interner.lookup("inert");
    var target: Id = 0;
    var id = ix.down_target;
    while (doc.get(id)) |n| : (id = n.parent) {
        if (id == doc.root) return target;
        if (n.kind != .element) continue;
        if (n.tag == a.input or n.tag == a.textarea or n.tag == a.select or n.hasAttr(a.contenteditable) or
            n.hasAttr(a.disabled) or n.hasAttr(a.hidden) or
            std.mem.eql(u8, n.getAttr(a.@"aria-disabled") orelse "", "true")) return 0;
        if (inert) |attr| if (n.hasAttr(attr)) return 0;
        if (target == 0) {
            if (n.listeners & events.EventType.longpress.mask() != 0) {
                target = id;
            } else if (n.tag == a.button or n.hasAttr(a.href) or n.listeners & events.EventType.click.mask() != 0) return 0;
        }
    }
    return 0;
}

pub const Hold = struct {
    target: Id = 0,
    down: Id = 0,
    listener: u32 = 0,
    deadline: f64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    consumed: bool = false,

    pub fn arm(h: *Hold, ix: *Interaction, now: f64) bool {
        const id = owner(ix);
        if (id == 0 or !ix.modal.allows(ix.doc, id)) return false;
        // Listener masks are conservative. Confirm the actual binding so a
        // retained row with a removed or replaced handler cannot inherit it.
        for (ix.listeners.items) |l| {
            if (l.node != id or l.type != .longpress) continue;
            h.* = .{
                .target = id,
                .down = ix.down_target,
                .listener = l.id,
                .deadline = now + duration,
                .x = ix.pointer_x,
                .y = ix.pointer_y,
            };
            return true;
        }
        return false;
    }

    pub fn delay(h: *const Hold, now: f64) ?u32 {
        if (h.target == 0) return null;
        return @intFromFloat(@ceil(std.math.clamp(h.deadline - now, 0, duration) * 1000));
    }

    pub fn moved(h: *const Hold, x: f32, y: f32) bool {
        const dx = x - h.x;
        const dy = y - h.y;
        return dx * dx + dy * dy >= slop * slop;
    }

    /// Drop the paired click too. A cancelled press must never activate
    /// a replacement row on release.
    pub fn cancel(h: *Hold, ix: *Interaction) void {
        if (h.target == 0) return;
        h.* = .{ .consumed = true };
        ix.ignored_ups |= 1;
        ix.last_click_target = 0;
        ix.pull.finish(ix, false);
        ix.cancelPress(0);
    }

    /// Called on the host's wake and on release (which can precede a
    /// scheduled frame). Use current hit testing after layout changes.
    pub fn advance(h: *Hold, ix: *Interaction, now: f64) bool {
        if (h.target == 0) return false;
        if (ix.down_target != h.down or owner(ix) != h.target or !ix.modal.allows(ix.doc, h.target) or
            !ix.isRendered(h.target) or ix.hitTest(h.x, h.y) != h.down)
        {
            h.cancel(ix);
            return true;
        }
        if (now < h.deadline) return false;
        var event = events.Event{ .type = .longpress, .target = h.target, .x = h.x, .y = h.y };
        h.cancel(ix);
        _ = ix.dispatch(&event);
        return true;
    }
};
