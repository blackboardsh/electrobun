//! Drive actual hit testing, bubbling and the same input path as the hosts.
const std = @import("std");
const t = std.testing;
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;
const Id = @import("dom.zig").NodeId;

const Scene = struct {
    ui: *Ui,
    source: Id,
    zone: Id,
    target: Id,
    log: [32]events.Event = undefined,
    count: usize = 0,
    veto: ?events.EventType = null,
    reject: ?events.EventType = null,
    remove_on_over: bool = false,

    fn init(s: *Scene) !void {
        const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
        ui.owns_fonts = true;
        errdefer ui.destroy();
        try ui.setHtml(
            \\<body style='margin:0'>
            \\<div id='stage' style='width:300px;height:140px;position:relative'>
            \\  <div id='source' draggable='TRUE' style='width:80px;height:80px'>
            \\    <div id='icon' style='width:50px;height:30px'></div>
            \\    <div id='close' draggable='false' style='width:50px;height:30px'></div>
            \\  </div>
            \\  <div id='zone' style='position:absolute;left:100px;top:0;width:80px;height:80px'>
            \\    <div id='leaf' style='width:50px;height:30px'></div>
            \\  </div>
            \\</div></body>
        );
        ui.resize(300, 140, 1);
        _ = try ui.update();
        s.* = .{
            .ui = ui,
            .source = ui.doc.elementById("source"),
            .zone = ui.doc.elementById("zone"),
            .target = ui.doc.elementById("leaf"),
        };
        try t.expectEqual(ui.doc.elementById("icon"), ui.ix.hitTest(10, 10));
        try t.expectEqual(ui.doc.elementById("close"), ui.ix.hitTest(10, 40));
        try t.expectEqual(s.target, ui.ix.hitTest(110, 10));
        const stage = ui.doc.elementById("stage");
        for ([_][]const u8{ "ondragstart", "dragEnter", "dragLeave", "dragover", "drop", "dragend", "click", "dblclick" }) |name| {
            _ = try ui.ix.addListener(stage, events.EventType.fromName(name).?, listen, s);
        }
    }

    fn listen(context: ?*anyopaque, e: *events.Event) void {
        const s: *Scene = @ptrCast(@alignCast(context.?));
        if (s.veto == e.type) e.preventDefault();
        if ((e.type == .dragover or e.type == .drop) and s.reject != e.type and
            s.ui.doc.isInclusiveAncestor(s.zone, e.target)) e.preventDefault();
        s.log[s.count] = e.*;
        s.count += 1;
        if (e.type == .dragover and s.remove_on_over) s.ui.destroyNode(e.target);
    }

    fn expect(s: *Scene, order: []const events.EventType) !void {
        try t.expectEqual(order.len, s.count);
        for (s.log[0..s.count], order) |ev, kind| {
            try t.expectEqual(kind, ev.type);
            if (kind != .click and kind != .dblclick) try t.expectEqual(s.source, ev.drag_source);
        }
    }

    fn start(s: *Scene) void {
        s.ui.ix.pointerDown(10, 10, 0, .{});
        s.ui.ix.pointerMove(110, 10, .{});
    }
};

test "internal drag uses draggable ancestor, hit target, release modifiers and one bubbling drop" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerMove(13, 13, .{});
    try s.expect(&.{});
    ix.pointerMove(110, 10, .{ .alt = true });
    try t.expect(ix.dragging());
    ix.pointerUp(110, 10, 0, .{ .alt = true });
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .drop, .dragend });
    try t.expectEqual(s.source, s.log[0].target);
    try t.expectEqual(s.target, s.log[3].target);
    try t.expectEqual(s.source, s.log[4].target);
    try t.expectEqual(s.ui.doc.elementById("stage"), s.log[3].current_target);
    try t.expectEqual(1, s.log[0].buttons);
    try t.expectEqual(0, s.log[3].buttons);
    try t.expectEqual(110, s.log[3].x);
    try t.expect(s.log[3].mods.alt);
    try t.expectEqualStrings("copy", s.log[4].data);
    try t.expect(!ix.dragging());
}

test "internal drag tracks the last hit and modifier changes even without a final pointermove" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerMove(14, 10, .{});
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragenter, .dragover, .drop, .dragend });
    try t.expectEqual(s.target, s.log[3].related);
    try t.expectEqual(s.ui.doc.elementById("icon"), s.log[4].related);
    try t.expectEqualStrings("move", s.log[7].data);
    s.count = 0;
    s.start();
    ix.pointerUp(110, 10, 0, .{ .ctrl = true });
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragover, .drop, .dragend });
    try t.expect(s.log[3].mods.ctrl);
    try t.expectEqualStrings("copy", s.log[5].data);
}

test "internal drag leaves clicks intact below threshold and suppresses clicks on veto or return" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerUp(13, 10, 0, .{});
    try s.expect(&.{.click});
    s.count = 0;
    s.veto = .dragstart;
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerMove(40, 10, .{});
    ix.pointerMove(10, 10, .{});
    ix.pointerUp(10, 10, 0, .{});
    try s.expect(&.{.dragstart});
    s.count = 0;
    s.veto = null;
    s.start();
    ix.pointerUp(10, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragenter, .dragover, .dragleave, .dragend });
    try t.expectEqualStrings("none", s.log[7].data);
    s.count = 0;
    ix.pointerDown(10, 10, 0, .{});
    ix.pointerUp(10, 10, 0, .{});
    try s.expect(&.{.click});
}

test "internal drag cancellation clears active state and never drops after a late release" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    for (0..5) |i| {
        s.count = 0;
        s.start();
        switch (i) {
            0 => ix.cancelPress(0),
            1 => ix.keyDown("Escape", .{}),
            2 => ix.pointerLeaveWindow(),
            3 => ix.pointerUp(-20, 10, 0, .{}),
            else => ix.pointerDown(10, 10, 0, .{}),
        }
        ix.cancelPress(0);
        ix.pointerUp(110, 10, 0, .{});
        try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragend });
        try t.expectEqualStrings("none", s.log[4].data);
        try t.expectEqual(0, ix.buttons);
        try t.expectEqual(0, s.ui.doc.active);
        try t.expect(!ix.dragging());
    }
}

test "internal drag requires accepted dragover and reports rejected drops" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    s.reject = .dragover;
    s.start();
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragend });
    try t.expectEqualStrings("none", s.log[4].data);
    s.count = 0;
    s.reject = .drop;
    s.start();
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .drop, .dragend });
    try t.expectEqualStrings("none", s.log[4].data);
}

test "internal drag excludes controls, secondary presses and disabled sources" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(10, 40, 0, .{});
    ix.pointerMove(110, 10, .{});
    try t.expect(!ix.dragging());
    ix.cancelPress(0);
    ix.pointerDown(10, 10, 2, .{});
    ix.pointerMove(110, 10, .{});
    ix.pointerUp(110, 10, 2, .{});
    try s.ui.doc.setAttribute(s.source, "disabled", "");
    s.start();
    ix.cancelPress(0);
    try s.expect(&.{});
}

test "internal drag cannot start under inert content or a canceled pointer press" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const stage = s.ui.doc.elementById("stage");
    try s.ui.doc.setAttribute(stage, "inert", "");
    s.start();
    try t.expect(!ix.hasInternalDrag());
    ix.cancelPress(0);
    try s.ui.doc.removeAttribute(stage, "inert");
    ix.pointerDown(10, 10, 0, .{});
    try t.expect(ix.hasInternalDrag() and !ix.dragging());
    ix.keyDown("Escape", .{});
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{});

    s.veto = .pointerdown;
    _ = try ix.addListener(stage, .pointerdown, Scene.listen, &s);
    s.start();
    try t.expect(!ix.hasInternalDrag());
    try t.expectEqual(1, s.count);
    try t.expectEqual(events.EventType.pointerdown, s.log[0].type);
}

test "internal drag rechecks the target after a patch makes it inert" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    s.start();
    try s.ui.doc.setAttribute(s.zone, "inert", "");
    s.ui.ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragend });
    try t.expectEqualStrings("none", s.log[4].data);
}

test "internal drag cancels on source destruction and invalidates a destroyed target during dispatch" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    s.remove_on_over = true;
    s.start();
    try t.expect(!s.ui.doc.isAlive(s.target));
    s.remove_on_over = false;
    ix.pointerMove(110, 10, .{});
    try t.expectEqual(s.zone, s.log[4].target);
    s.ui.destroyNode(s.source);
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragenter, .dragover, .dragleave, .dragend });
    try t.expectEqualStrings("none", s.log[6].data);
    try t.expect(!ix.dragging());
}

test "system text drag needs a live opt-in source and shares one internal lifecycle" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    ix.pointerDown(10, 10, 0, .{});
    try t.expect(!ix.startTextDrag());
    try s.ui.doc.setAttribute(s.source, "data-drag-out", "text/html");
    try t.expect(!ix.canDragText());
    try s.ui.doc.setAttribute(s.source, "data-drag-out", "text/plain");
    ix.pointerMove(11, 10, .{});
    const stage = s.ui.doc.elementById("stage");
    try s.ui.doc.setAttribute(stage, "data-private", "");
    try t.expect(!ix.startTextDrag());
    try s.ui.doc.removeAttribute(stage, "data-private");
    try t.expect(ix.canDragText());
    try t.expect(ix.startTextDrag());
    try t.expect(ix.startTextDrag());
    try s.expect(&.{.dragstart});
    ix.pointerMove(110, 10, .{});
    try t.expect(ix.internal_drag.accepted);
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .drop, .dragend });
    try t.expect(!ix.canDragText());
}

test "system text drag respects a veto, cancellation and opt-in removal" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    try s.ui.doc.setAttribute(s.source, "data-drag-out", "text/plain");
    s.veto = .dragstart;
    ix.pointerDown(10, 10, 0, .{});
    try t.expect(!ix.startTextDrag());
    ix.pointerUp(10, 10, 0, .{});
    try s.expect(&.{.dragstart});
    s.count = 0;
    s.veto = null;
    s.start();
    try t.expect(ix.startTextDrag());
    try s.ui.doc.removeAttribute(s.source, "data-drag-out");
    try t.expect(!ix.startTextDrag());
    ix.cancelPress(0);
    ix.pointerUp(110, 10, 0, .{});
    try s.expect(&.{ .dragstart, .dragenter, .dragover, .dragleave, .dragend });
    try t.expectEqualStrings("none", s.log[4].data);
}

test "internal drag reports external only for opted-in outside release, never cancellation" {
    var s: Scene = undefined;
    try s.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    try s.ui.doc.setAttribute(s.source, "data-drag-out", "external");
    for (0..6) |i| {
        s.count = 0;
        s.start();
        ix.pointerLeaveWindow();
        try t.expect(ix.dragging());
        ix.pointerMove(-20, 10, .{});
        switch (i) {
            0 => ix.keyDown("Escape", .{}),
            1 => ix.windowBlur(),
            2 => ix.cancelPress(0),
            3 => ix.pointerUp(10, 10, 0, .{}), // rejected inside
            4 => ix.pointerUp(110, 10, 0, .{}), // accepted after reentry
            else => {},
        }
        ix.pointerUp(-20, 10, 0, .{});
        const last = s.log[s.count - 1];
        try t.expectEqual(events.EventType.dragend, last.type);
        try t.expectEqualStrings(if (i == 5) "external" else if (i == 4) "move" else "none", last.data);
        try t.expect(!ix.dragging());
    }
    // No intermediate move outside the view is required.
    s.count = 0;
    s.start();
    ix.pointerUp(300, 10, 0, .{});
    try t.expectEqualStrings("external", s.log[s.count - 1].data);
}
