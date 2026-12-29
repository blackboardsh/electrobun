//! Opt-in direct-touch gesture. Wheel/trackpad input and native momentum
//! never enter this state machine. Scroll offsets always stay in bounds.
const std = @import("std");
const dom = @import("dom.zig");
const events = @import("events.zig");
const layout = @import("layout.zig");
const style = @import("style.zig");
const Interaction = events.Interaction;

pub const threshold: f32 = 64;

pub fn busy(doc: *const dom.Document, id: dom.NodeId) bool {
    const value = doc.getAttribute(id, "aria-busy") orelse return false;
    return std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
}

/// The closest scroller owns the contact, including when it has reached
/// either edge. An outer list must not steal a nested scroll or text edit.
fn target(ix: *Interaction, x: f32, y: f32) dom.NodeId {
    const doc = ix.doc;
    var id = ix.hitTest(x, y);
    if (!ix.modal.allows(doc, id)) return 0;
    while (doc.get(id)) |node| : (id = node.parent) {
        if (node.kind != .element) continue;
        if (node.tag == doc.atoms.textarea or node.tag == doc.atoms.input) return 0;
        const st = style.of(doc, id);
        const vertical = st.overflow_y == .scroll or st.overflow_y == .auto;
        if (vertical and node.hasAttr(doc.atoms.@"data-eb-refresh") and !node.hasAttr(doc.atoms.disabled)) return id;
        if (vertical or st.overflow_x == .scroll or st.overflow_x == .auto) return 0;
        if (id == ix.modal.top()) break;
    }
    return 0;
}

pub const Gesture = struct {
    id: dom.NodeId = 0,
    x: f32 = 0,
    y: f32 = 0,
    eligible: bool = false,
    captured: bool = false,
    distance: f32 = 0,

    /// Call after pointer down. The scroll position must be at the top
    /// already, not just reach it partway through a swipe.
    pub fn watch(g: *Gesture, ix: *Interaction, x: f32, y: f32) bool {
        g.finish(ix, false);
        if (ix.hasPointerCapture() or ix.hasScrollbarDrag() or ix.hasInternalDrag() or ix.drag_range != 0 or ix.drag_minimap != 0) return false;
        const id = target(ix, x, y);
        if (id == 0) return false;
        g.* = .{ .id = id, .x = x, .y = y, .eligible = ix.doc.node(id).scroll_y == 0 and !busy(ix.doc, id) };
        return true;
    }

    fn valid(g: *const Gesture, ix: *Interaction) bool {
        const node = ix.doc.get(g.id) orelse return false;
        const box = layout.boxOfNode(node) orelse return false;
        // Rows move under the original contact as the indicator is revealed.
        // A newly exposed child must not take over the captured gesture.
        return node.scroll_y == 0 and box.placed and ix.doc.isInclusiveAncestor(ix.doc.root, g.id) and
            node.hasAttr(ix.doc.atoms.@"data-eb-refresh") and !node.hasAttr(ix.doc.atoms.disabled) and
            !busy(ix.doc, g.id) and ix.modal.allows(ix.doc, g.id) and
            ix.doc.isInclusiveAncestor(g.id, ix.hitTest(g.x, g.y));
    }

    /// Call after crossing touch slop and cancelling the press. Once
    /// captured, consume the entire gesture, even if the list goes away.
    pub fn move(g: *Gesture, ix: *Interaction, x: f32, y: f32) bool {
        const dy = y - g.y;
        if (!g.captured) {
            if (!g.eligible or dy <= @abs(x - g.x) or !g.valid(ix)) {
                g.eligible = false;
                return false;
            }
            g.captured = true;
        } else if (g.eligible and !g.valid(ix)) g.eligible = false;
        const distance = if (g.eligible) std.math.clamp(dy, 0, threshold) else 0;
        if (distance != g.distance) {
            g.distance = distance;
            ix.doc.needs_paint = true;
        }
        return true;
    }

    pub fn finish(g: *Gesture, ix: *Interaction, released: bool) void {
        const id = g.id;
        const fire = released and g.distance >= threshold and g.valid(ix);
        if (g.distance > 0) ix.doc.needs_paint = true;
        g.* = .{};
        if (fire) {
            var event = events.Event{ .type = .refresh, .target = id };
            _ = ix.dispatch(&event);
        }
    }
};
