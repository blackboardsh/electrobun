const t = @import("std").testing;
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;

const Log = struct {
    held: u32 = 0,
    clicked: u32 = 0,
    listener: u32 = 0,

    fn handle(ctx: ?*anyopaque, ev: *events.Event) void {
        const log: *Log = @ptrCast(@alignCast(ctx.?));
        if (ev.type == .longpress) log.held += 1 else log.clicked += 1;
    }
};

fn fixture(log: *Log) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(
        \\<body style="margin:0">
        \\<div id="list" style="height:120px;overflow:auto" data-eb-refresh>
        \\<button id="card" style="display:block;width:180px;height:40px"><span>Pin</span></button>
        \\<input id="editor" style="display:block;height:32px">
        \\<button id="plain" style="display:block;width:180px;height:38px">Normal</button>
        \\<div style="height:300px"></div></div>
        \\<div id="overlay" style="display:none" data-eb-modal tabindex="-1">Details</div></body>
    );
    ui.resize(240, 180, 1);
    _ = try ui.update();
    const card = ui.doc.elementById("card");
    log.listener = try ui.ix.addListener(card, .longpress, Log.handle, log);
    _ = try ui.ix.addListener(card, .click, Log.handle, log);
    return ui;
}

test "long press uses one deadline and consumes only the held tap" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    ix.pointerDown(12, 18, 0, .{});
    try t.expect(ix.hold.delay(0) == null); // mouse
    ix.pointerUp(12, 18, 0, .{});
    ix.pointerDown(12, 18, 0, .{});
    try t.expect(ix.hold.arm(ix, 8));
    try t.expectEqual(@as(?u32, 500), ix.hold.delay(8));
    try t.expect(!ix.hold.advance(ix, 8.49));
    ix.pointerUp(12, 18, 0, .{});
    try t.expect(ix.hold.delay(9) == null);
    try t.expectEqual(2, log.clicked);
    ix.pointerDown(12, 18, 0, .{});
    try t.expect(ix.pull.watch(ix, 12, 18));
    try t.expect(ix.hold.arm(ix, 10));
    try t.expect(ix.hold.advance(ix, 10.5));
    try t.expect(!ix.hold.advance(ix, 11));
    try t.expectEqual(0, ix.pull.id);
    ix.pointerUp(12, 18, 0, .{});
    try t.expectEqual(1, log.held);
    try t.expectEqual(2, log.clicked);
    ix.pointerDown(12, 18, 0, .{});
    ix.pointerUp(12, 18, 0, .{});
    try t.expectEqual(3, log.clicked);
}

test "long press leaves edits and ordinary taps alone and rejects disabled controls" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    const card = ui.doc.elementById("card");
    _ = try ix.addListener(ui.doc.elementById("editor"), .longpress, Log.handle, &log);
    _ = try ix.addListener(ui.doc.elementById("list"), .longpress, Log.handle, &log);
    for ([_]f32{ 51, 90 }) |y| {
        ix.pointerDown(12, y, 0, .{});
        try t.expect(!ix.hold.arm(ix, 0));
        ix.pointerUp(12, y, 0, .{});
    }
    for ([_][]const u8{ "disabled", "aria-disabled", "inert" }) |flag| {
        try ui.doc.setAttribute(card, flag, "true");
        _ = try ui.update();
        ix.pointerDown(12, 18, 0, .{});
        try t.expect(!ix.hold.arm(ix, 0));
        ix.cancelPress(0);
        try ui.doc.removeAttribute(card, flag);
    }
}

test "long press cannot cross cancellation, scrolling, modal or retained row changes" {
    const cases = enum { cancel, blur, wheel, scroll, disabled, rebind, remove, modal, second };
    for ([_]cases{ .cancel, .blur, .wheel, .scroll, .disabled, .rebind, .remove, .modal, .second }) |case| {
        var log: Log = .{};
        const ui = try fixture(&log);
        defer ui.destroy();
        const ix = &ui.ix;
        const card = ui.doc.elementById("card");
        ix.pointerDown(12, 18, 0, .{});
        try t.expect(ix.hold.arm(ix, 0));
        switch (case) {
            .cancel => ix.cancelPress(0),
            .blur => ix.windowBlur(),
            .wheel => ix.wheel(12, 18, 0, -4, .{}),
            .scroll => try t.expect(ix.scrollTo(ui.doc.elementById("list"), 0, 3)),
            .disabled => try ui.doc.setAttribute(card, "disabled", ""),
            .rebind => {
                ix.removeListener(log.listener);
                _ = try ix.addListener(card, .longpress, Log.handle, &log);
            },
            .remove => ui.destroyNode(card),
            .modal => try ui.doc.setAttribute(ui.doc.elementById("overlay"), "style", "position:fixed;inset:0"),
            .second => ix.hold.cancel(ix),
        }
        _ = try ui.update();
        _ = ix.hold.advance(ix, 1);
        ix.pointerUp(12, 18, 0, .{});
        try t.expectEqual(0, log.held);
        try t.expectEqual(0, log.clicked);
        try t.expect(ix.hold.delay(1) == null);
    }
}
