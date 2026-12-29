const t = @import("std").testing;
const a11y = @import("a11y.zig");
const dom = @import("dom.zig");
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;

const open = "position:fixed;inset:0;background:#333;z-index:10";

fn fixture() !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(
        \\<body style='margin:0'>
        \\<div id='page' style='height:260px;overflow:auto'>
        \\  <button id='opener' style='height:30px;width:100px'>Open</button>
        \\  <div style='height:500px'></div>
        \\  <div id='veil' style='display:none' role='dialog' aria-label='Confirm' aria-modal='true' tabindex='-1' data-eb-modal='dismiss'>
        \\    <div id='card' style='position:absolute;left:50px;top:50px;width:200px;height:120px;overflow:auto;background:white'>
        \\      <button id='first'>Cancel</button><input id='second' autofocus>
        \\      <button disabled>Confirm</button><div style='height:300px'>Terms</div>
        \\    </div>
        \\  </div>
        \\  <div id='nested' style='display:none' data-eb-modal='manual' tabindex='-1'><div>Saving</div></div>
        \\</div></body>
    );
    ui.resize(300, 260, 1);
    _ = try ui.update();
    try t.expectEqual(dom.null_id, ui.doc.focused);
    ui.ix.focus(ui.doc.elementById("opener"), true);
    try ui.doc.setAttribute(ui.doc.elementById("veil"), "style", open);
    _ = try ui.update();
    return ui;
}

const Log = struct {
    cancels: usize = 0,
    background: usize = 0,

    fn handle(ctx: ?*anyopaque, event: *events.Event) void {
        const self: *Log = @ptrCast(@alignCast(ctx.?));
        switch (event.type) {
            .cancel => self.cancels += 1,
            .keydown => event.preventDefault(),
            else => self.background += 1,
        }
    }
};

test "modal traps focus and assistive actions, dismisses only on Escape and actual backdrop taps" {
    const ui = try fixture();
    defer ui.destroy();
    const ix = &ui.ix;
    const doc = ui.doc;
    const opener = doc.elementById("opener");
    const veil = doc.elementById("veil");
    const first = doc.elementById("first");
    const second = doc.elementById("second");
    try t.expectEqual(veil, ix.modal.top());
    try t.expectEqual(second, doc.focused);
    ix.keyDown("Tab", .{});
    try t.expectEqual(first, doc.focused);
    ix.keyDown("Tab", .{ .shift = true });
    try t.expectEqual(second, doc.focused);
    var log: Log = .{};
    _ = try ix.addListener(veil, .cancel, Log.handle, &log);
    _ = try ix.addListener(opener, .click, Log.handle, &log);
    _ = try ix.addListener(opener, .pointerdownoutside, Log.handle, &log);
    _ = try ix.addListener(doc.elementById("page"), .keydown, Log.handle, &log);
    const tree = try a11y.build(t.allocator, ui);
    defer {
        tree.deinit();
        t.allocator.destroy(tree);
    }
    try t.expectEqual(.dialog, tree.nodes.items[0].role);
    try t.expectEqualStrings("Confirm", tree.nodes.items[0].name);
    for (tree.nodes.items) |node| try t.expect(doc.isInclusiveAncestor(veil, node.id));
    a11y.perform(ui, opener, .press, "");
    ix.focus(opener, false);
    try t.expectEqual(second, doc.focused);
    ix.keyDown("Escape", .{});
    try t.expectEqual(1, log.cancels);
    ix.pointerDown(100, 140, 0, .{});
    ix.pointerUp(10, 15, 0, .{});
    try t.expectEqual(1, log.cancels);
    ix.pointerDown(10, 15, 0, .{});
    ix.pointerUp(10, 15, 0, .{});
    try t.expectEqual(2, log.cancels);
    try t.expectEqual(0, log.background);
    try doc.setAttribute(veil, "data-eb-modal", "manual");
    ix.pointerDown(10, 15, 0, .{});
    ix.pointerUp(10, 15, 0, .{});
    try t.expectEqual(2, log.cancels);
    _ = try ix.addListener(veil, .keydown, Log.handle, &log);
    ix.keyDown("Escape", .{});
    try t.expectEqual(2, log.cancels);
    try doc.setAttribute(veil, "style", "display:none");
    _ = try ui.update();
    try t.expectEqual(opener, doc.focused);
    try t.expect(doc.node(opener).state.focus_visible);
}

test "modal stacks restore focus on close, tolerate unmounted openers and handle panels without tab stops" {
    const ui = try fixture();
    defer ui.destroy();
    const doc = ui.doc;
    const nested = doc.elementById("nested");
    const veil = doc.elementById("veil");
    const first = doc.elementById("first");
    ui.ix.focus(first, true);
    try doc.setAttribute(nested, "style", open);
    _ = try ui.update();
    try t.expectEqual(nested, doc.focused);
    ui.ix.keyDown("Tab", .{});
    try t.expectEqual(nested, doc.focused);
    ui.destroyNode(nested);
    _ = try ui.update();
    try t.expectEqual(first, doc.focused);
    ui.destroyNode(doc.elementById("opener"));
    ui.destroyNode(veil);
    _ = try ui.update();
    try t.expectEqual(dom.null_id, doc.focused);
    try t.expectEqual(0, ui.ix.modal.candidates.items.len);
}

test "modal confines wheel and momentum scrolling to the card even at the edge" {
    const ui = try fixture();
    defer ui.destroy();
    const ix = &ui.ix;
    const page = ui.doc.elementById("page");
    const card = ui.doc.elementById("card");
    const veil = ui.doc.elementById("veil");
    try t.expectEqual(card, ix.wheelTarget(100, 130, 0, 70, .{}));
    try t.expect(ui.doc.node(card).scroll_y > 0);
    ix.wheel(100, 130, 0, 1000, .{});
    try t.expect(!ix.wheelMoved(100, 130, 0, 100, .{}));
    try t.expect(!ix.wheelMoved(20, 20, 0, 100, .{}));
    try t.expect(!ix.continueScroll(page, 20, 20, 0, 100));
    try t.expectEqual(0, ui.doc.node(page).scroll_y);
    try ui.doc.setAttribute(veil, "style", "display:none");
    _ = try ui.update();
    try t.expectEqual(page, ix.wheelTarget(20, 20, 0, 90, .{}));
}

test "modal returns past a dismissed parent and closes a select before the whole dialog" {
    const ui = try fixture();
    defer ui.destroy();
    const doc = ui.doc;
    const nested = doc.elementById("nested");
    const veil = doc.elementById("veil");
    try doc.setAttribute(nested, "style", open);
    const select = try doc.createElement("select");
    const option = try doc.createElement("option");
    doc.appendChild(option, try doc.createText("Blue"));
    doc.appendChild(select, option);
    doc.appendChild(nested, select);
    _ = try ui.update();
    try t.expectEqual(select, doc.focused);
    var log: Log = .{};
    _ = try ui.ix.addListener(nested, .cancel, Log.handle, &log);
    ui.ix.openPopup(select);
    _ = try ui.update();
    try t.expect(doc.isInclusiveAncestor(nested, ui.ix.popup));
    ui.ix.keyDown("Escape", .{});
    try t.expectEqual(dom.null_id, ui.ix.popup);
    try t.expectEqual(0, log.cancels);
    try doc.setAttribute(veil, "style", "display:none");
    _ = try ui.update();
    try t.expectEqual(select, doc.focused);
    ui.ix.keyDown("Escape", .{});
    try t.expectEqual(1, log.cancels);
    ui.destroyNode(nested);
    _ = try ui.update();
    try t.expectEqual(doc.elementById("opener"), doc.focused);
}
