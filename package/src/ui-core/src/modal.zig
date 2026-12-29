//! Opt-in modal scopes shared by HTML templates and retained Spark views.
//! The component owns visibility. The renderer owns focus, hit testing and
//! the cancel request, so the behavior also works with a native host.
const std = @import("std");
const dom = @import("dom.zig");
const style = @import("style.zig");
const Id = dom.NodeId;
const none = dom.null_id;

const Active = struct {
    id: Id,
    opener: Id,
    keyboard: bool,
};

pub const Dialogs = struct {
    // Track only explicit markers. Never scan the workbench on frame ticks.
    candidates: std.ArrayList(Id) = .empty,
    stack: std.ArrayList(Active) = .empty,

    pub fn deinit(self: *Dialogs, a: std.mem.Allocator) void {
        self.candidates.deinit(a);
        self.stack.deinit(a);
    }

    pub fn track(self: *Dialogs, a: std.mem.Allocator, id: Id) !void {
        if (std.mem.indexOfScalar(Id, self.candidates.items, id) == null)
            try self.candidates.append(a, id);
    }

    pub fn top(self: *const Dialogs) Id {
        return if (self.stack.getLastOrNull()) |e| e.id else none;
    }

    pub fn allows(self: *const Dialogs, doc: *const dom.Document, id: Id) bool {
        const active = self.top();
        return active == none or (doc.isAlive(id) and doc.isInclusiveAncestor(active, id));
    }

    pub fn scope(self: *const Dialogs, doc: *const dom.Document, id: Id) Id {
        if (self.allows(doc, id)) return id;
        const active = self.top();
        return if (doc.isAlive(active)) active else none;
    }

    // A hidden dialog's autofocus must not move focus before opening and
    // thereby replace the opener we need to restore.
    pub fn ownsAutofocus(self: *const Dialogs, doc: *const dom.Document, id: Id) bool {
        if (self.candidates.items.len == 0) return false;
        var cur = id;
        while (cur != none) : (cur = doc.node(cur).parent) {
            if (doc.node(cur).hasAttr(doc.atoms.@"data-eb-modal")) return cur != self.top();
        }
        return false;
    }

    fn visible(ix: anytype, id: Id) bool {
        const doc = ix.doc;
        const n = doc.get(id) orelse return false;
        return n.hasAttr(doc.atoms.@"data-eb-modal") and doc.isInclusiveAncestor(doc.root, id) and
            style.of(doc, id).visibility == .visible and ix.isRendered(id);
    }

    fn initial(ix: anytype, overlay: Id) void {
        const doc = ix.doc;
        var cur = doc.nextInTree(overlay, overlay);
        while (cur != none) : (cur = doc.nextInTree(cur, overlay)) {
            if (doc.node(cur).hasAttr(doc.atoms.autofocus) and ix.isFocusable(cur) and ix.isRendered(cur)) {
                ix.focus(cur, true);
                if (doc.focused == cur) ix.scrollIntoView(cur);
                return;
            }
        }
        ix.focusNext(false);
        // A read-only panel can have no tabbable children.
        if (doc.isAlive(overlay) and !ix.modal.allows(doc, doc.focused)) ix.focus(overlay, true);
    }

    /// Reconcile after layout to observe display:none on the overlay itself
    /// or an ancestor. Node IDs include generations, even across slot reuse.
    pub fn sync(self: *Dialogs, ix: anytype) !bool {
        if (self.candidates.items.len == 0 and self.stack.items.len == 0) return false;
        const doc = ix.doc;
        const before = self.top();
        var restore: Id = doc.focused;
        var keyboard = if (doc.get(restore)) |n| n.state.focus_visible else false;
        var i: usize = 0;
        while (i < self.stack.items.len) {
            if (visible(ix, self.stack.items[i].id)) {
                i += 1;
                continue;
            }
            const removed = self.stack.orderedRemove(i);
            if (i < self.stack.items.len) {
                // The underlying dialog closed first. Its successor must
                // eventually return to the original invoker.
                self.stack.items[i].opener = removed.opener;
                self.stack.items[i].keyboard = removed.keyboard;
            } else {
                restore = removed.opener;
                keyboard = removed.keyboard;
            }
        }
        i = 0;
        while (i < self.candidates.items.len) {
            const id = self.candidates.items[i];
            if (!doc.isAlive(id) or !doc.node(id).hasAttr(doc.atoms.@"data-eb-modal")) {
                _ = self.candidates.orderedRemove(i);
                continue;
            }
            i += 1;
            if (!visible(ix, id)) continue;
            for (self.stack.items) |entry| {
                if (entry.id == id) break;
            } else {
                try self.stack.append(ix.gpa, .{ .id = id, .opener = restore, .keyboard = keyboard });
                restore = none;
            }
        }
        const active = self.top();
        if (before == active) return false;
        doc.semantic_revision +%= 1;
        ix.hold.cancel(ix);
        if (ix.popup != none) ix.closePopup();
        if (ix.buttons != 0) ix.cancelPress(0);
        if (restore != none and self.allows(doc, restore) and doc.isAlive(restore) and
            doc.isInclusiveAncestor(doc.root, restore) and ix.isFocusable(restore) and ix.isRendered(restore))
        {
            ix.focus(restore, keyboard);
        } else if (active != none and doc.isAlive(active)) {
            initial(ix, active);
        } else ix.blur();
        return true;
    }
};
