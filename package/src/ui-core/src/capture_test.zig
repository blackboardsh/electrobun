//! Drive the same retained pointer dispatch used by WebAssembly and desktop.
const std = @import("std");
const t = std.testing;
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;
const Id = @import("dom.zig").NodeId;

const Scene = struct {
    ui: *Ui,
    handle: Id,
    other: Id,
    events_seen: [32]events.Event = undefined,
    count: usize = 0,
    prevent_press: bool = true,

    fn init(s: *Scene) !void {
        const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
        ui.owns_fonts = true;
        errdefer ui.destroy();
        try ui.setHtml(
            \\<body style="margin:0">
            \\<div id="parent" style="height:120px">
            \\  <div id="handle" data-pointer-capture="primary" style="width:4px;height:120px;cursor:ew-resize">
            \\    <div style="width:4px;height:40px"></div>
            \\  </div>
            \\</div>
            \\<button id="other" style="position:absolute;left:100px;top:5px;width:100px;height:80px;cursor:pointer">Test</button>
            \\</body>
        );
        ui.resize(320, 160, 1);
        _ = try ui.update();
        s.* = .{ .ui = ui, .handle = ui.doc.elementById("handle"), .other = ui.doc.elementById("other") };
        for ([_]Id{ s.handle, s.other }) |node| {
            for ([_]events.EventType{ .pointerdown, .pointermove, .pointerup, .pointercancel, .click, .dblclick, .contextmenu }) |kind| {
                _ = try ui.ix.addListener(node, kind, listen, s);
            }
        }
        _ = try ui.ix.addListener(ui.doc.node(s.other).parent, .click, listen, s);
        try t.expectEqual(s.handle, ui.ix.hitTest(2, 75));
        try t.expectEqual(s.other, ui.ix.hitTest(140, 30));
    }

    fn listen(context: ?*anyopaque, e: *events.Event) void {
        const s: *Scene = @ptrCast(@alignCast(context.?));
        if (s.prevent_press and e.type == .pointerdown and e.current_target == s.handle) e.preventDefault();
        s.events_seen[s.count] = e.*;
        s.count += 1;
    }

    fn expectPointer(s: *Scene, kind: events.EventType, button: u8, buttons: u8) !void {
        try t.expectEqual(1, s.count);
        const ev = s.events_seen[0];
        try t.expectEqual(kind, ev.type);
        try t.expectEqual(s.handle, ev.current_target);
        try t.expectEqual(button, ev.button);
        try t.expectEqual(buttons, ev.buttons);
        try t.expectEqual(buttons, s.ui.ix.buttons);
        try t.expectEqual(buttons != 0, s.ui.ix.hasPointerCapture());
        try t.expectEqual(buttons != 0, s.ui.doc.active != 0);
        s.count = 0;
    }
};

test "pointer capture buttons keeps mixed chords on one surface through the last release" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    try s.ui.doc.setAttribute(s.handle, "data-pointer-capture", "buttons");
    try s.ui.doc.setAttribute(s.handle, "data-capture-dblclick", "");
    _ = try s.ui.update();
    try t.expect(ix.capturesButtonsAt(2, 10));
    try t.expect(!ix.capturesButtonsAt(140, 30));
    ix.focus(s.other, true);
    // A secondary press on the decorative child can initiate capture. Even
    // with no preventDefault, a captured button is never a local context menu.
    s.prevent_press = false;
    ix.pointerDown(2, 10, 2, .{});
    try s.expectPointer(.pointerdown, 2, 2);
    try t.expectEqual(s.other, s.ui.doc.focused);
    ix.pointerLeaveWindow();
    ix.pointerDown(140, 30, 0, .{ .ctrl = true });
    try t.expect(s.events_seen[0].mods.ctrl);
    try t.expectEqual(s.handle, s.events_seen[0].target);
    try s.expectPointer(.pointerdown, 0, 3);
    ix.pointerDown(140, 30, 1, .{});
    try s.expectPointer(.pointerdown, 1, 7);
    ix.pointerMove(-20, -10, .{});
    try t.expectEqual(-20, s.events_seen[0].x);
    try s.expectPointer(.pointermove, 0, 7);
    ix.pointerUp(-20, -10, 0, .{});
    try s.expectPointer(.pointerup, 0, 6);
    ix.pointerUp(140, 30, 2, .{ .shift = true });
    try t.expect(s.events_seen[0].mods.shift);
    try s.expectPointer(.pointerup, 2, 4);
    try t.expectEqual(events.Cursor.ew_resize, ix.cursor);
    ix.pointerUp(140, 30, 1, .{});
    try s.expectPointer(.pointerup, 1, 0);
    try t.expectEqual(events.Cursor.pointer, ix.cursor);
    for ([_]u8{ 2, 1, 0, 0 }) |b| {
        ix.pointerDown(2, 75, b, .{});
        try s.expectPointer(.pointerdown, b, events.buttonMask(b));
        ix.pointerUp(2, 75, b, .{});
        try s.expectPointer(.pointerup, b, 0);
    }
}

test "pointer capture buttons cancels once and ignores every stale release" {
    for (0..7) |reason| {
        var s: Scene = undefined;
        try s.init();
        defer s.ui.destroy();
        const ix = &s.ui.ix;
        try s.ui.doc.setAttribute(s.handle, "data-pointer-capture", "buttons");
        _ = try s.ui.update();
        ix.pointerDown(2, 75, 1, .{});
        try s.expectPointer(.pointerdown, 1, 4);
        ix.pointerDown(140, 30, 2, .{});
        try s.expectPointer(.pointerdown, 2, 6);
        // Capture loss also applies to a gesture with no primary button.
        switch (reason) {
            0 => ix.windowBlur(),
            1 => ix.cancelPress(0),
            2 => ix.keyDown("Escape", .{}),
            3 => ix.cancelPress(2),
            4 => try s.ui.doc.setAttribute(s.handle, "data-pointer-capture", "primary"),
            5 => try s.ui.doc.setAttribute(s.handle, "hidden", ""),
            else => s.ui.destroyNode(s.handle),
        }
        _ = try s.ui.update();
        try s.expectPointer(.pointercancel, if (reason == 3) 2 else 0, 0);
        ix.cancelPress(0);
        ix.pointerUp(140, 30, 2, .{});
        ix.pointerUp(140, 30, 1, .{});
        try t.expectEqual(0, s.count);
        ix.pointerDown(140, 30, 2, .{});
        ix.pointerUp(140, 30, 2, .{});
        try t.expectEqual(3, s.count);
        try t.expectEqual(events.EventType.contextmenu, s.events_seen[1].type);
        try t.expectEqual(2, s.events_seen[1].buttons);
        try t.expectEqual(0, ix.buttons);
    }
}

test "pointer capture buttons permits repress, filters duplicates and clears cancellation on a fresh down" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    try s.ui.doc.setAttribute(s.handle, "data-pointer-capture", "buttons");
    _ = try s.ui.update();
    ix.pointerDown(2, 75, 0, .{});
    try s.expectPointer(.pointerdown, 0, 1);
    ix.pointerDown(140, 30, 2, .{});
    ix.pointerDown(140, 30, 2, .{});
    try s.expectPointer(.pointerdown, 2, 3);
    ix.pointerUp(140, 30, 1, .{});
    ix.pointerUp(140, 30, 0, .{});
    try s.expectPointer(.pointerup, 0, 2);
    ix.pointerDown(140, 30, 0, .{});
    try s.expectPointer(.pointerdown, 0, 3);
    ix.cancelPress(0);
    try s.expectPointer(.pointercancel, 0, 0);
    ix.pointerDown(2, 75, 2, .{});
    try s.expectPointer(.pointerdown, 2, 2);
    ix.pointerUp(140, 30, 0, .{});
    ix.pointerUp(140, 30, 2, .{});
    try s.expectPointer(.pointerup, 2, 0);
    try s.ui.doc.setAttribute(s.handle, "data-pointer-capture", "");
    ix.pointerDown(2, 75, 0, .{});
    try t.expect(!ix.hasPointerCapture());
}

test "pointer capture survives jumps across controls, outside the window and retained reflow" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.focus(s.other, true);
    ix.pointerDown(2, 10, 0, .{});
    try t.expect(ix.hasPointerCapture());
    try t.expectEqual(s.other, s.ui.doc.focused);
    ix.pointerMove(140, 30, .{ .shift = true });
    try t.expectEqual(s.handle, s.events_seen[1].target);
    try t.expectEqual(events.EventType.pointermove, s.events_seen[1].type);
    try t.expectEqual(140, s.events_seen[1].x);
    try t.expect(s.events_seen[1].mods.shift);
    try t.expectEqual(1, s.events_seen[1].buttons);
    ix.pointerLeaveWindow();
    ix.pointerMove(-100, -40, .{});
    try t.expectEqual(-100, s.events_seen[2].x);
    try s.ui.doc.setAttribute(s.handle, "style", "width:4px;height:120px;margin-left:65px;cursor:ew-resize");
    _ = try s.ui.update();
    try t.expectEqual(events.Cursor.ew_resize, ix.cursor);
    ix.pointerUp(150, 30, 0, .{});
    try t.expectEqual(4, s.count);
    try t.expectEqual(events.EventType.pointerup, s.events_seen[3].type);
    try t.expectEqual(s.handle, s.events_seen[3].target);
    try t.expectEqual(150, s.events_seen[3].x);
    try t.expectEqual(0, s.events_seen[3].buttons);
    try t.expect(!ix.hasPointerCapture());
    try t.expectEqual(events.Cursor.pointer, ix.cursor);
    ix.pointerDown(140, 30, 0, .{});
    ix.pointerUp(140, 30, 0, .{});
    try t.expectEqual(events.EventType.click, s.events_seen[6].type);
    try t.expectEqual(1, s.events_seen[6].detail);
}

test "pointer capture cancels once on host loss, Escape, hiding, removal or disabling" {
    for (0..10) |reason| {
        var s: Scene = undefined;
        try s.init();
        defer s.ui.destroy();
        const ix = &s.ui.ix;
        const doc = s.ui.doc;
        const parent = doc.elementById("parent");
        ix.pointerDown(2, 75, 0, .{});
        ix.pointerMove(145, 35, .{});
        try t.expect(ix.hasPointerCapture());
        switch (reason) {
            0 => ix.windowBlur(),
            1 => ix.cancelPress(0),
            2 => ix.keyDown("Escape", .{}),
            3 => try doc.setAttribute(parent, "hidden", ""),
            4 => try doc.setAttribute(parent, "style", "display:none"),
            5 => try doc.setAttribute(parent, "inert", ""),
            6 => try doc.setAttribute(s.handle, "disabled", ""),
            7 => try doc.removeAttribute(s.handle, "data-pointer-capture"),
            8 => s.ui.destroyNode(s.handle),
            else => s.ui.destroyNode(parent),
        }
        _ = try s.ui.update();
        try t.expect(!ix.hasPointerCapture());
        try t.expectEqual(0, ix.buttons);
        try t.expectEqual(0, doc.active);
        try t.expectEqual(0, ix.down_target);
        ix.cancelPress(0);
        ix.pointerUp(140, 30, 0, .{});
        try t.expectEqual(3, s.count);
        try t.expectEqual(events.EventType.pointercancel, s.events_seen[2].type);
        try t.expectEqual(s.handle, s.events_seen[2].target);
        try t.expectEqual(0, s.events_seen[2].buttons);
        ix.pointerDown(140, 30, 0, .{});
        ix.pointerUp(140, 30, 0, .{});
        try t.expectEqual(events.EventType.click, s.events_seen[5].type);
        try t.expectEqual(s.other, s.events_seen[5].target);
    }
}

test "pointer capture is primary only and a new press retires a missed release" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(2, 75, 2, .{});
    try t.expect(!ix.hasPointerCapture());
    ix.pointerUp(2, 75, 2, .{});
    s.count = 0;
    ix.pointerDown(2, 75, 0, .{});
    ix.pointerDown(140, 30, 2, .{});
    ix.pointerUp(140, 30, 2, .{});
    try t.expect(ix.hasPointerCapture());
    ix.pointerDown(140, 30, 0, .{});
    ix.pointerUp(140, 30, 0, .{});
    try t.expect(!ix.hasPointerCapture());
    try t.expectEqual(events.EventType.pointercancel, s.events_seen[1].type);
    try t.expectEqual(events.EventType.click, s.events_seen[4].type);
    try t.expectEqual(s.other, s.events_seen[4].target);
}

test "pointer capture double click reset is opt-in and excludes drags" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    for (0..2) |_| {
        ix.pointerDown(2, 75, 0, .{});
        ix.pointerUp(2, 75, 0, .{});
    }
    try t.expectEqual(4, s.count);
    try s.ui.doc.setAttribute(s.handle, "data-capture-dblclick", "");
    ix.pointerDown(2, 75, 0, .{});
    ix.pointerMove(90, 75, .{});
    ix.pointerUp(2, 75, 0, .{});
    for (0..2) |_| {
        ix.pointerDown(2, 75, 0, .{});
        ix.pointerUp(2, 75, 0, .{});
    }
    try t.expectEqual(12, s.count);
    try t.expectEqual(events.EventType.dblclick, s.events_seen[11].type);
    try t.expectEqual(s.handle, s.events_seen[11].target);
}
