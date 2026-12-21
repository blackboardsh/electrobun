const std = @import("std");
const t = std.testing;
const events = @import("events.zig");
const Ui = @import("ui.zig").Ui;
const Id = @import("dom.zig").NodeId;

const Scene = struct {
    ui: *Ui,
    menu: Id,
    one: Id,
    two: Id,
    other: Id,
    log: [20]events.Event = undefined,
    count: usize = 0,

    fn init() !Scene {
        const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
        ui.owns_fonts = true;
        errdefer ui.destroy();
        try ui.setHtml(
            \\<body style='margin:0'>
            \\<div id='stage'>
            \\  <div id='menu' style='width:120px;height:100px'>
            \\    <button id='one' style='width:80px;height:30px'>One</button>
            \\    <button id='two' style='width:80px;height:30px'>Two</button>
            \\  </div>
            \\  <input id='other' type='password' value='field' style='position:absolute;left:150px;top:0;width:100px;height:30px'>
            \\</div></body>
        );
        ui.resize(300, 120, 1);
        _ = try ui.update();
        return .{
            .ui = ui,
            .menu = ui.doc.elementById("menu"),
            .one = ui.doc.elementById("one"),
            .two = ui.doc.elementById("two"),
            .other = ui.doc.elementById("other"),
        };
    }

    fn record(context: ?*anyopaque, e: *events.Event) void {
        const s: *Scene = @ptrCast(@alignCast(context.?));
        s.log[s.count] = e.*;
        s.count += 1;
        if (e.type.isOutside()) {
            e.preventDefault();
            e.stopPropagation();
        }
    }
};

test "outside notifications exclude the owning subtree and preserve press, focus and click defaults" {
    var s = try Scene.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const press = events.EventType.fromName("onPointerDownOutside").?;
    const focus = events.EventType.fromName("focusoutside").?;
    try t.expect(!press.bubbles() and !focus.bubbles());
    _ = try ix.addListener(s.menu, press, Scene.record, &s);
    _ = try ix.addListener(s.menu, focus, Scene.record, &s);
    _ = try ix.addListener(s.ui.doc.elementById("stage"), press, Scene.record, &s);
    _ = try ix.addListener(s.other, .pointerdown, Scene.record, &s);
    _ = try ix.addListener(s.other, .click, Scene.record, &s);
    try t.expectEqual(3, ix.outside_listeners.items.len);
    try t.expectEqual(2, ix.listeners.items.len);

    ix.pointerDown(12, 12, 0, .{});
    ix.pointerUp(12, 12, 0, .{});
    ix.focus(s.two, true);
    ix.focus(s.one, true);
    try t.expectEqual(0, s.count);
    ix.pointerDown(180, 15, 0, .{ .alt = true });
    ix.pointerUp(180, 15, 0, .{ .alt = true });
    try t.expectEqual(s.other, s.ui.doc.focused);
    try t.expectEqual(4, s.count);
    try t.expectEqual(press, s.log[0].type);
    try t.expectEqual(events.EventType.pointerdown, s.log[1].type);
    try t.expectEqual(focus, s.log[2].type);
    try t.expectEqual(events.EventType.click, s.log[3].type);
    try t.expect(s.log[0].mods.alt);
    try t.expectEqual(180, s.log[0].x);
    for ([_]usize{ 0, 2 }) |i| {
        try t.expectEqual(s.menu, s.log[i].target);
        try t.expectEqual(s.menu, s.log[i].current_target);
        try t.expectEqual(s.other, s.log[i].related);
        try t.expectEqualStrings("", s.log[i].key);
        try t.expectEqualStrings("", s.log[i].data);
    }
}

test "outside focus observes committed destinations and leaving the window" {
    var s = try Scene.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const listener = try ix.addListener(s.menu, .focusoutside, Scene.record, &s);
    ix.focus(s.one, false);
    ix.focus(s.two, true);
    try t.expectEqual(0, s.count);
    ix.focus(s.other, true);
    ix.focus(s.other, true);
    try t.expectEqual(1, s.count);
    ix.focus(s.two, true);
    ix.windowBlur();
    try t.expectEqual(2, s.count);
    try t.expectEqual(0, s.log[1].related);
    ix.removeListener(listener);
    ix.focus(s.other, true);
    try t.expectEqual(2, s.count);
    try t.expectEqual(0, ix.outside_listeners.items.len);
}

test "outside listeners can retire current and later subscriptions and register a replacement" {
    var s = try Scene.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const Change = struct {
        scene: *Scene,
        first: u32 = 0,

        fn call(context: ?*anyopaque, _: *events.Event) void {
            const c: *@This() = @ptrCast(@alignCast(context.?));
            const ui = c.scene.ui;
            ui.ix.removeListener(c.first);
            ui.destroyNode(c.scene.two);
            _ = ui.ix.addListener(c.scene.menu, .pointerdownoutside, Scene.record, c.scene) catch unreachable;
            ui.ix.focus(c.scene.other, true);
        }
    };
    var change = Change{ .scene = &s };
    change.first = try ix.addListener(s.menu, .pointerdownoutside, Change.call, &change);
    _ = try ix.addListener(s.two, .pointerdownoutside, Scene.record, &s);
    _ = try ix.addListener(s.menu, .focusoutside, Scene.record, &s);
    var e = events.Event{ .type = .pointerdown, .target = s.other, .key = "a", .data = "unused", .button = 2 };
    try t.expect(ix.dispatch(&e));
    try t.expectEqual(1, s.count);
    try t.expectEqual(events.EventType.focusoutside, s.log[0].type);
    try t.expectEqual(2, ix.outside_listeners.items.len);
    try t.expect(ix.dispatch(&e));
    try t.expectEqual(2, s.count);
    try t.expectEqual(events.EventType.pointerdownoutside, s.log[1].type);
    try t.expectEqual(2, s.log[1].button);
    try t.expectEqualStrings("", s.log[1].key);
    try t.expectEqualStrings("", s.log[1].data);
    s.ui.destroyNode(s.menu);
    try t.expectEqual(0, ix.outside_listeners.items.len);
    try t.expect(ix.dispatch(&e));
    try t.expectEqual(2, s.count);
}

test "outside listeners respect reparenting and ignore detached and inert observers" {
    var s = try Scene.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const doc = s.ui.doc;
    _ = try ix.addListener(s.menu, .pointerdownoutside, Scene.record, &s);
    var e = events.Event{ .type = .pointerdown, .target = s.other };
    doc.removeChild(s.menu);
    _ = ix.dispatch(&e);
    doc.appendChild(doc.elementById("stage"), s.menu);
    try doc.setAttribute(s.menu, "inert", "");
    _ = ix.dispatch(&e);
    try t.expectEqual(0, s.count);
    try doc.removeAttribute(s.menu, "inert");
    _ = ix.dispatch(&e);
    try t.expectEqual(1, s.count);
    doc.appendChild(s.menu, s.other);
    _ = ix.dispatch(&e);
    try t.expectEqual(1, s.count);
}

test "outside focus redirection does not announce a stale destination" {
    var s = try Scene.init();
    defer s.ui.destroy();
    const ix = &s.ui.ix;
    const Redirect = struct {
        fn call(context: ?*anyopaque, _: *events.Event) void {
            const scene: *Scene = @ptrCast(@alignCast(context.?));
            scene.ui.ix.focus(scene.one, true);
        }
    };
    _ = try ix.addListener(s.menu, .focusoutside, Redirect.call, &s);
    _ = try ix.addListener(s.menu, .focusoutside, Scene.record, &s);
    _ = try ix.addListener(s.other, .focusin, Scene.record, &s);
    ix.focus(s.other, true);
    try t.expectEqual(s.one, s.ui.doc.focused);
    try t.expectEqual(0, s.count);
}
