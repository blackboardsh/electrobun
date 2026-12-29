const t = @import("std").testing;
const events = @import("events.zig");
const ax = @import("a11y.zig");
const Ui = @import("ui.zig").Ui;

const Log = struct {
    clicks: u32 = 0,
    doubles: u32 = 0,
    presses: u32 = 0,
    releases: u32 = 0,
    holds: u32 = 0,

    fn record(ctx: ?*anyopaque, event: *events.Event) void {
        const log: *Log = @ptrCast(@alignCast(ctx.?));
        switch (event.type) {
            .click => log.clicks += 1,
            .dblclick => log.doubles += 1,
            .pointerdown => log.presses += 1,
            .pointerup => log.releases += 1,
            .longpress => log.holds += 1,
            else => unreachable,
        }
    }
};

fn fixture(log: *Log) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(
        \\<body style="margin:0"><div id="parent">
        \\<button id="button" type="button" disabled style="display:block;width:160px;height:48px;text-align:left">
        \\<span id="icon" style="display:block;width:70px;height:24px">First</span></button></div></body>
    );
    ui.resize(260, 120, 1);
    _ = try ui.update();
    const parent = ui.doc.elementById("parent");
    const button = ui.doc.elementById("button");
    const icon = ui.doc.elementById("icon");
    try t.expectEqual(button, ui.ix.hitTest(140, 24));
    try t.expectEqual(icon, ui.ix.hitTest(22, 24));
    for ([_]u32{ parent, button, icon }) |node| {
        _ = try ui.ix.addListener(node, .click, Log.record, log);
        _ = try ui.ix.addListener(node, .dblclick, Log.record, log);
    }
    _ = try ui.ix.addListener(button, .pointerdown, Log.record, log);
    _ = try ui.ix.addListener(button, .pointerup, Log.record, log);
    _ = try ui.ix.addListener(button, .longpress, Log.record, log);
    return ui;
}

test "disabled button blocks activation on its face and descendants without filtering raw events" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    const button = ui.doc.elementById("button");
    const icon = ui.doc.elementById("icon");
    for ([_]f32{ 140, 140, 22, 22 }) |x| {
        ix.pointerDown(x, 24, 0, .{});
        try t.expect(!ix.hold.arm(ix, 0));
        ix.pointerUp(x, 24, 0, .{});
    }
    try t.expectEqual(4, log.presses);
    try t.expectEqual(4, log.releases);
    try t.expect(!ix.isFocusable(button));
    ix.focus(button, true);
    ix.keyDown("Enter", .{});
    ix.keyDown(" ", .{});
    ax.perform(ui, button, .press, "");
    ax.perform(ui, icon, .press, "");
    try t.expectEqual(0, log.clicks);
    try t.expectEqual(0, log.doubles);
    try t.expectEqual(0, log.holds);
    // Deliberate raw event dispatch is independent of user activation.
    var event = events.Event{ .type = .click, .target = icon };
    _ = ix.dispatch(&event);
    try t.expectEqual(3, log.clicks);
}

test "disabled button changes during a press cannot leak a click or prime a double click" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("button");
    ix.pointerDown(22, 24, 0, .{});
    try ui.doc.removeAttribute(id, "disabled");
    _ = try ui.update();
    ix.pointerUp(22, 24, 0, .{});
    ix.pointerDown(22, 24, 0, .{});
    try ui.doc.setAttribute(id, "disabled", "");
    _ = try ui.update();
    ix.pointerUp(22, 24, 0, .{});
    try t.expectEqual(0, log.clicks);
    try ui.doc.removeAttribute(id, "disabled");
    _ = try ui.update();
    ix.pointerDown(22, 24, 0, .{});
    ix.pointerUp(22, 24, 0, .{});
    try t.expectEqual(3, log.clicks);
    try t.expectEqual(0, log.doubles);
    ix.pointerDown(22, 24, 0, .{});
    ix.pointerUp(22, 24, 0, .{});
    try t.expectEqual(6, log.clicks);
    try t.expectEqual(3, log.doubles);
    ax.perform(ui, id, .press, "");
    ix.keyDown("Enter", .{});
    ix.keyDown(" ", .{});
    try t.expectEqual(12, log.clicks);
    ix.pointerDown(140, 24, 0, .{});
    try t.expect(ix.hold.arm(ix, 1));
    try t.expect(ix.hold.advance(ix, 1.5));
    ix.pointerUp(140, 24, 0, .{});
    try t.expectEqual(1, log.holds);
    try t.expectEqual(12, log.clicks);
}
