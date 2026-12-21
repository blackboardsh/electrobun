//! Drive text control chrome through the same retained input path as native
//! and WebAssembly. Coordinates are CSS pixels, even on high-DPI displays.
const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const events = @import("events.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const Id = @import("dom.zig").NodeId;

fn scene(html: []const u8) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(html);
    ui.resize(320, 260, 2);
    _ = try ui.update();
    return ui;
}

fn field(ui: *Ui) Id {
    return ui.doc.elementById("field");
}

fn box(ui: *Ui) *layout.Box {
    return layout.boxOfNode(ui.doc.node(field(ui))).?;
}

fn region(ui: *Ui, kind: enum { grip, vertical, horizontal }) !paint.HitRegion {
    for (ui.ix.dl.hits.items) |hit| {
        if (hit.node == field(ui) and switch (kind) {
            .grip => hit.resize,
            .vertical => hit.bar == .vertical,
            .horizontal => hit.bar == .horizontal,
        }) return hit;
    }
    return error.RegionMissing;
}

fn count(ctx: ?*anyopaque, _: *events.Event) void {
    const n: *usize = @ptrCast(@alignCast(ctx.?));
    n.* += 1;
}

const row =
    \\<body style="margin:0"><div style="display:flex;align-items:flex-end;gap:8px">
    \\<textarea id="field" style="resize:vertical;flex:1;min-width:0;box-sizing:border-box;
    \\height:60px;min-height:36px;max-height:140px;border:0;padding:8px 9px">example</textarea>
    \\<button style="width:32px;height:32px"></button></div>
    \\<button id="other" style="position:absolute;left:0;top:180px;width:80px;height:44px">other</button>
;

test "textarea resize paints both strokes in the field color on light and dark backgrounds" {
    const cpu = @import("render/cpu.zig");
    const ui = try scene(
        \\<style>textarea{position:absolute;top:0;left:0;border:0;padding:0;border-radius:0;
        \\width:80px;height:40px;resize:vertical;color:black;background:white}
        \\#dark{left:80px;background:black;color:white}#fixed{left:160px;resize:none}</style>
        \\<textarea id="field"></textarea><textarea id="dark"></textarea><textarea id="fixed"></textarea>
    );
    defer ui.destroy();
    var renderer = cpu.Renderer.init(t.allocator, ui.fonts);
    defer renderer.deinit();
    for ([_]u32{ 1, 2 }) |scale| {
        var image = try cpu.Image.init(t.allocator, 240 * scale, 40 * scale);
        defer image.deinit(t.allocator);
        try renderer.render(&ui.dl, &image, @floatFromInt(scale));
        for ([_]u32{ 3, 5 }) |d| {
            const x = (80 - d) * scale;
            const y = (40 - d) * scale;
            try t.expect(image.get(x, y)[0] < 235);
            try t.expect(image.get(x + 80 * scale, y)[0] > 20);
            try t.expectEqual(255, image.get(x + 160 * scale, y)[0]);
        }
    }
}

test "textarea resize uses a captured grip, keeps the selection and survives edits" {
    const ui = try scene(row);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = field(ui);
    const original = box(ui).borderBox();
    try t.expectEqual(60, original.h);
    const x = original.w - 6;
    ix.focus(id, false);
    try t.expect(ix.setSelectionRange(id, 5, 2));
    _ = try ui.update();
    var sent: usize = 0;
    for ([_]events.EventType{ .pointerdown, .pointerup, .click, .input, .change }) |kind| {
        _ = try ix.addListener(id, kind, count, &sent);
    }
    ix.pointerMove(16, 18, .{});
    try t.expectEqual(.text, ix.cursor);
    ix.pointerMove(x, 54, .{});
    try t.expectEqual(.ns_resize, ix.cursor);
    ix.pointerDown(x, 54, 0, .{});
    try t.expect(ix.hasPointerCapture());
    try t.expectEqual(0, ix.drag_select);
    ix.pointerLeaveWindow();
    ix.pointerMove(-40, 94, .{});
    _ = try ui.update();
    try t.expectEqual(100, box(ui).h);
    try t.expectEqual(original.w, box(ui).w);
    try t.expectEqual(.ns_resize, ix.cursor);
    ix.pointerMove(60, -10, .{});
    _ = try ui.update();
    try t.expectEqual(36, box(ui).h);
    ix.pointerUp(20, 200, 0, .{});
    _ = try ui.update();
    try t.expectEqual(140, box(ui).h);
    try t.expectEqual(original.w, box(ui).w);
    try t.expect(!ix.hasPointerCapture());
    try t.expectEqual(0, ix.buttons);
    try t.expectEqual(0, sent);
    try t.expectEqual(id, ui.doc.focused);
    const edit = try ix.editState(id);
    try t.expectEqual(5, edit.anchor);
    try t.expectEqual(2, edit.caret);
    try ix.setValue(id, "new\ncontent");
    _ = try ui.update();
    try t.expectEqual(140, box(ui).h);
    ix.pointerDown(15, 16, 0, .{});
    try t.expectEqual(id, ix.drag_select);
    ix.pointerMove(x, 134, .{});
    ix.pointerUp(x, 134, 0, .{});
    _ = try ui.update();
    try t.expectEqual(140, box(ui).h);
    try t.expect(edit.anchor != edit.caret);
}

test "textarea resize obeys live percentage bounds, content box sizing and scaled coordinates" {
    const ui = try scene(
        \\<body style="margin:0"><div id="parent" style="height:200px;transform-origin:0 0;transform:scale(1.5)">
        \\<textarea id="field" style="display:block;resize:vertical;box-sizing:content-box;
        \\width:120px;height:50px;min-height:20%;max-height:50%;border:2px solid;padding:5px"></textarea></div>
    );
    defer ui.destroy();
    const ix = &ui.ix;
    try t.expectEqual(64, box(ui).h);
    ix.pointerDown(189, 84, 0, .{});
    try t.expect(ix.hasPointerCapture());
    ix.pointerMove(100, 114, .{});
    _ = try ui.update();
    try t.expectEqual(84, box(ui).h);
    ix.pointerMove(100, -60, .{});
    _ = try ui.update();
    try t.expectEqual(54, box(ui).h);
    ix.pointerUp(100, 250, 0, .{});
    _ = try ui.update();
    try t.expectEqual(114, box(ui).h);
    const parent = ui.doc.elementById("parent");
    try ui.doc.setAttribute(parent, "style", "height:120px");
    _ = try ui.update();
    try t.expectEqual(74, box(ui).h);
    try ui.doc.setAttribute(parent, "style", "height:300px");
    _ = try ui.update();
    try t.expectEqual(114, box(ui).h);
    try t.expectEqual(134, box(ui).w);
}

test "textarea resize resolves percentage limits through inline ancestors" {
    const ui = try scene(
        \\<body style="margin:0"><div style="height:200px"><span>
        \\<textarea id="field" style="resize:vertical;box-sizing:border-box;
        \\width:160px;height:80px;min-height:19%;max-height:69%"></textarea></span></div>
    );
    defer ui.destroy();
    const ix = &ui.ix;
    const grip = (try region(ui, .grip)).rect;
    ix.pointerDown(grip.x + 6, grip.y + 6, 0, .{});
    ix.pointerMove(40, 0, .{});
    _ = try ui.update();
    try t.expectEqual(38, box(ui).h);
    ix.pointerUp(40, 260, 0, .{});
    _ = try ui.update();
    try t.expectEqual(138, box(ui).h);
}

test "textarea resize reserves a fixed grip beside both live scrollbars" {
    const ui = try scene(
        \\<body style="margin:0"><div id="parent" style="height:200px;overflow:auto">
        \\<div style="height:72px"></div><textarea id="field" style="display:block;resize:vertical;
        \\width:130px;height:64px;white-space:pre;line-height:20px;border:0;padding:0"></textarea>
        \\<div style="height:200px"></div></div>
    );
    defer ui.destroy();
    const id = field(ui);
    const ix = &ui.ix;
    try ix.setValue(id, "1234567890123456789012345678901234567890\n1\n2\n3\n4\n5\n6\n7\n8");
    _ = try ui.update();
    try t.expect(ix.scrollTo(ui.doc.elementById("parent"), 0, 40));
    _ = try ui.update();
    const grip = (try region(ui, .grip)).rect;
    const v = (try region(ui, .vertical)).rect;
    const h = (try region(ui, .horizontal)).rect;
    try t.expectEqual(96, grip.y + grip.h);
    try t.expect(v.y + v.h <= grip.y);
    try t.expect(h.x + h.w <= grip.x);
    ix.wheel(20, 50, 0, 20, .{});
    _ = try ui.update();
    const n = ui.doc.node(id);
    try t.expectEqual(20, n.scroll_y);
    try t.expectEqual(grip, (try region(ui, .grip)).rect);
    ix.pointerDown(v.x + 2, v.y + 5, 0, .{});
    try t.expect(ix.hasScrollbarDrag());
    ix.pointerUp(v.x, 260, 0, .{});
    _ = try ui.update();
    try t.expectEqual(box(ui).scroll_h - 64, n.scroll_y);
    ix.pointerDown(h.x + 4, h.y + 2, 0, .{});
    try t.expect(ix.hasScrollbarDrag());
    ix.pointerUp(300, h.y, 0, .{});
    _ = try ui.update();
    try t.expect(n.scroll_x > 0);
    const sx = n.scroll_x;
    ix.pointerDown(124, 90, 0, .{});
    try t.expect(ix.hasPointerCapture());
    try t.expect(!ix.hasScrollbarDrag());
    ix.pointerUp(90, 130, 0, .{});
    _ = try ui.update();
    try t.expectEqual(104, box(ui).h);
    try t.expectEqual(sx, n.scroll_x);
    try t.expectEqual(box(ui).scroll_h - 104, n.scroll_y);
    try t.expectEqual(40, ui.doc.node(ui.doc.elementById("parent")).scroll_y);
}

test "textarea resize is opt-in, works without scrollbars, and grid stretch respects a drag" {
    const ui = try scene(
        \\<body style="margin:0"><div style="display:grid;grid-template-rows:100px">
        \\<textarea id="field" readonly style="resize:vertical;scrollbar-width:none;width:140px;box-sizing:border-box"></textarea>
        \\</div><input style="resize:vertical"><textarea disabled style="resize:vertical"></textarea>
        \\<textarea></textarea><textarea style="resize:none"></textarea><textarea style="resize:horizontal"></textarea>
    );
    defer ui.destroy();
    for (ui.ix.dl.hits.items) |hit| if (hit.resize) try t.expectEqual(field(ui), hit.node);
    try t.expectEqual(100, box(ui).h);
    const ix = &ui.ix;
    ix.pointerDown(134, 94, 0, .{});
    ix.pointerUp(134, 64, 0, .{});
    _ = try ui.update();
    try t.expectEqual(70, box(ui).h);
    try ui.doc.setAttribute(field(ui), "style", "resize:none;width:140px;box-sizing:border-box");
    _ = try ui.update();
    try t.expectEqual(100, box(ui).h);
    try t.expectError(error.RegionMissing, region(ui, .grip));
}

test "textarea resize cancels on blur, Escape, disabling, style change or removal and consumes a late release" {
    for (0..6) |reason| {
        const ui = try scene(row);
        defer ui.destroy();
        const ix = &ui.ix;
        const id = field(ui);
        var sent: usize = 0;
        const other = ui.doc.elementById("other");
        _ = try ix.addListener(other, .pointerup, count, &sent);
        _ = try ix.addListener(other, .click, count, &sent);
        ix.focus(other, false);
        ix.pointerDown(box(ui).w - 6, 54, 0, .{});
        try t.expect(ix.hasPointerCapture());
        try t.expectEqual(other, ui.doc.focused);
        ix.pointerMove(20, 84, .{});
        _ = try ui.update();
        try t.expectEqual(90, box(ui).h);
        switch (reason) {
            0 => ix.windowBlur(),
            1 => ix.keyDown("Escape", .{}),
            2 => try ui.doc.setAttribute(id, "disabled", ""),
            3 => try ui.doc.setAttribute(id, "style", "resize:none"),
            4 => try ui.doc.setAttribute(id, "style", "display:none;resize:vertical"),
            else => ui.destroyNode(id),
        }
        _ = try ui.update();
        try t.expect(!ix.hasPointerCapture());
        try t.expectEqual(0, ix.buttons);
        ix.pointerUp(20, 200, 0, .{});
        try t.expectEqual(0, sent);
        ix.pointerDown(20, 200, 0, .{});
        ix.pointerUp(20, 200, 0, .{});
        try t.expectEqual(2, sent);
    }
}
