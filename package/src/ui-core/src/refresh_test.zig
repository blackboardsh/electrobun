const t = @import("std").testing;
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;

const Log = struct {
    count: usize = 0,
    id: u32 = 0,

    fn handle(ctx: ?*anyopaque, event: *events.Event) void {
        const self: *Log = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.id = event.target;
    }
};

fn fixture(log: *Log) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(
        \\<body style='margin:0'><div id='outer' data-eb-refresh style='height:190px;overflow:auto'>
        \\<div id='list' data-eb-refresh style='height:100px;overflow:auto'>
        \\<div id='row' style='height:340px;background:blue'></div></div>
        \\<div id='nested' style='height:48px;overflow:auto'><div style='height:110px'></div></div>
        \\<div style='height:120px'></div></div></body>
    );
    ui.resize(320, 320, 1);
    _ = try ui.update();
    for ([_][]const u8{ "outer", "list" }) |name|
        _ = try ui.ix.addListener(ui.doc.elementById(name), .refresh, Log.handle, log);
    return ui;
}

test "pull refresh clips its reveal, keeps real offsets and fires once on release" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("list");
    const row = ui.doc.elementById("row");
    try t.expectEqual(row, ix.hitTest(40, 10));
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.pull.move(ix, 40, 780));
    _ = try ui.update();
    try t.expectEqual(id, ix.hitTest(40, 10));
    try t.expectEqual(row, ix.hitTest(40, 40));
    try t.expect(ix.hitTest(40, 105) != row);
    try t.expectEqual(@as(f32, 0), ui.doc.node(id).scroll_y);
    try t.expectEqual(0, log.count);
    ix.pull.finish(ix, true);
    ix.pull.finish(ix, true);
    _ = try ui.update();
    try t.expectEqual(1, log.count);
    try t.expectEqual(id, log.id);
    try t.expectEqual(row, ix.hitTest(40, 10));
}

test "pull refresh never upgrades ordinary scroll, busy controls or cancelled contacts" {
    var log: Log = .{};
    const ui = try fixture(&log);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("list");
    try t.expect(!ix.pull.watch(ix, 40, 110)); // nested scroller has no control
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(!ix.pull.move(ix, 90, 15)); // horizontal first
    try t.expect(!ix.pull.move(ix, 40, 95));
    ix.pull.finish(ix, true);
    try t.expect(ix.scrollTo(id, 0, 20));
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.scrollTo(id, 0, 0));
    try t.expect(!ix.pull.move(ix, 40, 95));
    ix.pull.finish(ix, true);
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.pull.move(ix, 40, 95));
    try t.expect(ix.pull.move(ix, 40, 48)); // reverse through threshold
    ix.pull.finish(ix, true);
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.pull.move(ix, 40, 95));
    ix.pull.finish(ix, false);
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.pull.move(ix, 40, 95));
    try ui.doc.setAttribute(id, "aria-busy", "true");
    ix.pull.finish(ix, true);
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(!ix.pull.move(ix, 40, 95));
    ix.pull.finish(ix, true);
    try ui.doc.setAttribute(id, "aria-busy", "false");
    try t.expect(ix.pull.watch(ix, 40, 10));
    try t.expect(ix.pull.move(ix, 40, 95));
    ui.destroyNode(id);
    try t.expect(ix.pull.move(ix, 40, 96)); // still owns the gesture
    ix.pull.finish(ix, true);
    try t.expectEqual(0, log.count);
}
