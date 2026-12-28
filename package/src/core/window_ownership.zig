//! Non-owning window relationships. All functions run under the existing
//! window registry mutex. Store IDs only: native callbacks can close windows
//! and creation can relocate every hash table entry.
const std = @import("std");
const Status = @import("api.zig").Status;

pub const Links = struct {
    parent: u32 = 0,
    modal_child: u32 = 0,
    children: u32 = 0,
};

/// Check the proposed graph before dispatching any native UI changes.
pub fn validate(registry: anytype, child: u32, parent: u32, modal: bool) Status {
    if (parent == 0) return if (modal) .invalid_argument else .ok;
    var cursor = parent;
    while (cursor != 0) {
        if (cursor == child) return .invalid_argument;
        const window = registry.getPtr(cursor) orelse return .invalid_handle;
        if (window.ptr == null) return .invalid_handle;
        cursor = window.links.parent;
    }
    const current = registry.getPtr(parent).?.links.modal_child;
    if (modal and current != 0 and current != child) return .would_block;
    return .ok;
}

fn unlink(registry: anytype, child: u32, parent: u32) void {
    if (parent == 0) return;
    const owner = registry.getPtr(parent).?;
    owner.links.children -= 1;
    if (owner.links.modal_child == child) owner.links.modal_child = 0;
}

/// Called only after a successful native transition with both endpoints live.
pub fn attach(registry: anytype, child: u32, parent: u32, modal: bool) void {
    const links = &registry.getPtr(child).?.links;
    unlink(registry, child, links.parent);
    links.parent = parent;
    if (parent != 0) {
        const owner = registry.getPtr(parent).?;
        owner.links.children += 1;
        if (modal) owner.links.modal_child = child;
    }
}

/// Native wrappers handle focus and detach surviving windows. Forget the
/// graph edges before notifying user code. Leaf closes stay constant-time.
pub fn closed(registry: anytype, id: u32, links: Links) void {
    unlink(registry, id, links.parent);
    if (links.children == 0) return;
    var it = registry.valueIterator();
    while (it.next()) |window| {
        if (window.links.parent == id) window.links.parent = 0;
    }
}

test "ownership rejects cycles, serializes modal siblings, and orphans direct children only" {
    const t = std.testing;
    var token: u8 = 0;
    const Window = struct { ptr: ?*anyopaque, links: Links = .{} };
    var windows = std.AutoHashMap(u32, Window).init(t.allocator);
    defer windows.deinit();
    for (1..6) |id| try windows.put(@intCast(id), .{ .ptr = &token });
    try windows.put(6, .{ .ptr = null });
    try t.expectEqual(.invalid_handle, validate(&windows, 1, 6, false));
    try t.expectEqual(.invalid_handle, validate(&windows, 1, 7, false));
    try t.expectEqual(.invalid_argument, validate(&windows, 1, 0, true));
    try t.expectEqual(.invalid_argument, validate(&windows, 1, 1, false));
    attach(&windows, 2, 1, true);
    attach(&windows, 3, 2, false);
    attach(&windows, 4, 2, true);
    attach(&windows, 5, 4, false);
    try t.expectEqual(.invalid_argument, validate(&windows, 1, 5, false));
    try t.expectEqual(.would_block, validate(&windows, 3, 2, true));
    try t.expectEqual(.ok, validate(&windows, 4, 2, true));
    attach(&windows, 4, 2, false);
    try t.expectEqual(.ok, validate(&windows, 3, 2, true));
    attach(&windows, 3, 2, true);
    try t.expectEqual(2, windows.get(2).?.links.children);
    closed(&windows, 2, windows.fetchRemove(2).?.value.links);
    try t.expectEqual(Links{}, windows.get(1).?.links);
    try t.expectEqual(0, windows.get(3).?.links.parent);
    try t.expectEqual(0, windows.get(4).?.links.parent);
    try t.expectEqual(4, windows.get(5).?.links.parent);
    attach(&windows, 5, 1, true);
    try t.expectEqual(Links{}, windows.get(4).?.links);
    attach(&windows, 5, 0, false);
    try t.expectEqual(Links{}, windows.get(1).?.links);
}
