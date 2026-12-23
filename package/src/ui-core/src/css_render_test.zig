const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const cpu = @import("render/cpu.zig");
const style = @import("style.zig");
const svg = @import("svg.zig");
const Color = @import("geom.zig").Color;

fn scene(markup: []const u8) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    errdefer ui.destroy();
    try ui.setHtml(markup);
    ui.resize(240, 240, 1);
    _ = try ui.update();
    return ui;
}

fn pixels(ui: *Ui) !cpu.Image {
    var image = try cpu.Image.init(t.allocator, 240, 240);
    errdefer image.deinit(t.allocator);
    var renderer = cpu.Renderer.init(t.allocator, ui.fonts);
    defer renderer.deinit();
    renderer.store = &ui.images;
    try renderer.render(&ui.dl, &image, 1);
    return image;
}

test "CSS rendering: negative pseudo layers leave controls on top and extend the hover area" {
    const ui = try scene(
        \\<style>
        \\body{margin:0}
        \\#menu{position:relative;z-index:3;left:10px;top:10px;width:160px;height:44px;background:#fff}
        \\#menu::after{content:'';position:absolute;inset:-5px 0;z-index:-1;background:#db0893}
        \\#menu::before{content:'';position:absolute;inset:0;z-index:-2;background:#f06020}
        \\button{display:block;padding:0;border:0;width:95px;height:32px;background:#0456bb}
        \\#over{position:absolute;left:50px;top:0;width:15px;height:28px;z-index:0;background:#007755}
        \\</style><div id="menu"><button id="action"></button><div id="over"></div></div>
    );
    defer ui.destroy();
    var image = try pixels(ui);
    defer image.deinit(t.allocator);
    try t.expectEqual(ui.doc.elementById("action"), ui.dl.hitTest(30, 20));
    try t.expectEqual([4]u8{ 4, 86, 187, 255 }, image.get(30, 20));
    try t.expectEqual(ui.doc.elementById("over"), ui.dl.hitTest(65, 20));
    try t.expectEqual([4]u8{ 0, 119, 85, 255 }, image.get(65, 20));
    try t.expectEqual(ui.doc.elementById("menu"), ui.dl.hitTest(30, 7));
    try t.expectEqual([4]u8{ 219, 8, 147, 255 }, image.get(30, 7));
    try t.expectEqual([4]u8{ 219, 8, 147, 255 }, image.get(132, 20));
    try ui.doc.setStyleProperty(ui.doc.elementById("menu"), "overflow", "hidden");
    _ = try ui.update();
    try t.expect(ui.dl.hitTest(30, 7) != ui.doc.elementById("menu"));
    try t.expectEqual(ui.doc.elementById("action"), ui.dl.hitTest(30, 20));
}

test "CSS rendering: SVG paint inherits variables, respects the cascade and invalidates the cache" {
    const ui = try scene(
        \\<style>
        \\body{margin:0;--leaf:#059b22;--sky:#0555f0}
        \\svg{display:block;color:#e49139}
        \\#red{fill:#d90000}
        \\</style><body id="body"><svg id="art" width="100" height="20" viewBox="0 0 100 20">
        \\<rect width="20" height="20" fill="var(--leaf)"/>
        \\<rect x="20" width="20" height="20" fill="none" style="fill:var(--sky)"/>
        \\<rect x="40" width="20" height="20" fill="black" id="red"/>
        \\<g fill="var(--missing, currentColor)" stroke="var(--leaf)">
        \\<rect x="60" width="20" height="20"/>
        \\<rect x="80" width="20" height="20" fill="none" color="#de9abc" stroke="currentColor"/>
        \\</g></svg></body>
    );
    defer ui.destroy();
    const art = ui.doc.elementById("art");
    const pic = try svg.fromDom(t.allocator, ui.doc, art, Color.black);
    defer {
        pic.deinit();
        t.allocator.destroy(pic);
    }
    try t.expectEqual(5, pic.shapes.len);
    try t.expectEqual(Color.hex(0x059b22), pic.shapes[0].fill.?);
    try t.expectEqual(Color.hex(0x0555f0), pic.shapes[1].fill.?);
    try t.expectEqual(Color.hex(0xd90000), pic.shapes[2].fill.?);
    try t.expectEqual(Color.hex(0xe49139), pic.shapes[3].fill.?);
    try t.expectEqual(Color.hex(0x059b22), pic.shapes[3].stroke.?);
    try t.expect(pic.shapes[4].fill == null);
    try t.expectEqual(Color.hex(0xde9abc), pic.shapes[4].stroke.?);
    var before = try pixels(ui);
    defer before.deinit(t.allocator);
    try t.expectEqual([4]u8{ 5, 155, 34, 255 }, before.get(10, 10));
    try ui.doc.setStyleProperty(ui.doc.elementById("body"), "--leaf", "#aa11aa");
    _ = try ui.update();
    var after = try pixels(ui);
    defer after.deinit(t.allocator);
    try t.expectEqual([4]u8{ 170, 17, 170, 255 }, after.get(10, 10));
    try t.expectEqual([4]u8{ 5, 85, 240, 255 }, after.get(30, 10));
}

fn svgRect(ui: *Ui) !@import("geom.zig").Rect {
    for (ui.dl.cmds.items) |cmd| if (cmd == .image) return cmd.image.rect;
    return error.MissingSvg;
}

test "CSS rendering: exact-size SVG keeps one-pixel detail without moving its hit box" {
    const ui = try scene(
        \\<style>body{margin:0}div{display:flex;align-items:center;justify-content:center;width:23px;height:23px}</style>
        \\<div><svg id="icon" width="8" height="8" viewBox="0 0 8 8"><rect x="2" width="1" height="8" fill="#000"/></svg></div>
    );
    defer ui.destroy();
    try t.expectEqual(ui.doc.elementById("icon"), ui.dl.hitTest(7.75, 9));
    const rect = try svgRect(ui);
    try t.expectEqual(@as(f32, 8), rect.x);
    try t.expectEqual(@as(f32, 8), rect.y);
    var image = try pixels(ui);
    defer image.deinit(t.allocator);
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, image.get(9, 10));
    try t.expectEqual([4]u8{ 0, 0, 0, 255 }, image.get(10, 10));
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, image.get(11, 10));

    // Snap in device pixels. When a rounded raster size requires
    // resampling, keep the original destination at that zoom.
    for ([_]f32{ 2, 1.25, 1.3 }, [_]f32{ 7.5, 7.2, 7.5 }) |scale, x| {
        ui.resize(240, 240, scale);
        _ = try ui.update();
        const scaled = try svgRect(ui);
        try t.expectApproxEqAbs(x, scaled.x, 0.0001);
        try t.expectApproxEqAbs(x, scaled.y, 0.0001);
        try t.expectEqual(@as(f32, 8), scaled.w);
    }
}

test "CSS rendering: exact-size SVG preserves fractional scrolling and transforms" {
    const ui = try scene(
        \\<style>body{margin:0}#outer{width:50px;height:50px;overflow:auto}
        \\#inner{width:100px;height:100px;overflow:auto}#body{width:200px;height:200px}
        \\svg{display:block;position:relative;left:12.5px;top:14.5px}</style>
        \\<div id="outer"><div id="inner"><div id="body"><svg width="8" height="8">
        \\<rect width="8" height="8"/></svg></div></div></div>
    );
    defer ui.destroy();
    const outer = ui.doc.elementById("outer");
    const inner = ui.doc.elementById("inner");
    const start = try svgRect(ui);
    try t.expectEqual(@as(f32, 13), start.x);
    try t.expectEqual(@as(f32, 15), start.y);
    try t.expect(ui.ix.scrollTo(outer, 0.25, 1.5));
    try t.expect(ui.ix.scrollTo(inner, 0.5, 0.125));
    _ = try ui.update();
    const moved = try svgRect(ui);
    try t.expectEqual(start.x - 0.75, moved.x);
    try t.expectEqual(start.y - 1.625, moved.y);
    // A deliberate transform controls its own positioning.
    try ui.doc.setStyleProperty(inner, "transform", "translateX(0.25px)");
    _ = try ui.update();
    const transformed = try svgRect(ui);
    try t.expectEqual(@as(f32, 12.5 - 0.75), transformed.x);
    try t.expectEqual(@as(f32, 14.5 - 1.625), transformed.y);
}

fn click(ui: *Ui, x: f32, y: f32) !void {
    ui.ix.pointerMove(x, y, .{});
    ui.ix.pointerDown(x, y, 0, .{});
    ui.ix.pointerUp(x, y, 0, .{});
    _ = try ui.update();
}

test "CSS rendering: closed details hide explicit display, plain text and all but the first summary" {
    const ui = try scene(
        \\<style>body{margin:0}summary{display:flex;height:35px}button{display:block;width:80px;height:28px}</style>
        \\<details id="panel"><summary id="toggle">More</summary><div id="row" style="display:flex!important;height:54px"><button id="submit">Submit</button></div>Secret<summary id="second">Later</summary></details><button id="outside">After</button>
    );
    defer ui.destroy();
    const doc = ui.doc;
    const row = doc.elementById("row");
    const submit = doc.elementById("submit");
    const outside = doc.elementById("outside");
    const toggle = doc.elementById("toggle");
    const second = doc.elementById("second");
    try t.expectEqual(.none, style.of(doc, row).display);
    try t.expectEqual(.none, style.of(doc, second).display);
    try t.expectEqual(outside, ui.dl.hitTest(22, 48));
    ui.ix.focusNext(false);
    try t.expectEqual(toggle, doc.focused);
    ui.ix.focusNext(false);
    try t.expectEqual(outside, doc.focused);
    try click(ui, 22, 18);
    try t.expectEqual(.flex, style.of(doc, row).display);
    try t.expectEqual(.flex, style.of(doc, second).display);
    try t.expectEqual(submit, ui.dl.hitTest(22, 48));
    try t.expect(ui.ix.contentOrigin(submit) != null);
    try click(ui, 22, ui.ix.contentOrigin(second).?[1] + 10);
    try t.expect(doc.node(doc.elementById("panel")).hasAttr(doc.atoms.open));
    try click(ui, 22, 18);
    try t.expectEqual(outside, ui.dl.hitTest(22, 48));
    try t.expect(ui.ix.contentOrigin(row) == null);
    try t.expect(ui.ix.contentOrigin(submit) == null);
    const tree = try @import("a11y.zig").build(t.allocator, ui);
    defer {
        tree.deinit();
        t.allocator.destroy(tree);
    }
    for (tree.nodes.items) |node| {
        try t.expect(node.id != submit and node.id != second);
        try t.expect(std.mem.indexOf(u8, node.name, "Secret") == null);
    }
}

test "scrollbar hover uses track and thumb CSS without covering rows at rest" {
    const ui = try scene(
        \\<style>
        \\body{margin:0;--thumb:#0ac421}
        \\#list{overflow:auto;width:120px;height:100px}
        \\#row{height:400px;background:#123456}
        \\*::-webkit-scrollbar{width:8px;height:8px}
        \\*::-webkit-scrollbar-thumb{background:transparent}
        \\*:hover::-webkit-scrollbar-thumb{background:var(--thumb);border:2px solid transparent;background-clip:padding-box;border-radius:0}
        \\*::-webkit-scrollbar-track{background:transparent}
        \\</style><body><div id="list"><div id="row"></div></div></body>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("list");
    const content = [4]u8{ 18, 52, 86, 255 };
    var before = try pixels(ui);
    defer before.deinit(t.allocator);
    try t.expectEqual(content, before.get(116, 10));
    ui.ix.pointerMove(40, 16, .{});
    _ = try ui.update();
    var during = try pixels(ui);
    defer during.deinit(t.allocator);
    try t.expectEqual([4]u8{ 10, 196, 33, 255 }, during.get(116, 10));
    try t.expectEqual(content, during.get(113, 10));
    try t.expectEqual(content, during.get(119, 10));
    try t.expectEqual(content, during.get(116, 30));
    try t.expectEqual(id, ui.dl.hitTest(116, 10));
    ui.ix.pointerMove(145, 110, .{});
    _ = try ui.update();
    var after = try pixels(ui);
    defer after.deinit(t.allocator);
    try t.expectEqual(content, after.get(116, 10));
    try t.expect(ui.ix.scrollBy(id, 0, 38));
    _ = try ui.update();
    try t.expectEqual(@as(f32, 38), ui.doc.node(id).scroll_y);
}

test "scrollbar drag preserves the grip, clamps outside, cancels and notices overflow changes" {
    const ui = try scene(
        \\<style>body{margin:0}#box{overflow:auto;width:100px;height:100px}#row{width:400px;height:400px}</style>
        \\<body><div id="box"><div id="row"></div></div></body>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("box");
    const n = ui.doc.node(id);
    const ix = &ui.ix;
    ix.pointerDown(96, 6, 0, .{});
    try t.expect(ix.hasScrollbarDrag());
    ix.pointerMove(75, 6, .{});
    try t.expectEqual(@as(f32, 0), n.scroll_y);
    ix.pointerMove(75, 40.5, .{});
    try t.expectApproxEqAbs(@as(f32, 150), n.scroll_y, 0.01);
    _ = try ui.update();
    ix.pointerUp(230, 180, 0, .{});
    try t.expectEqual(@as(f32, 300), n.scroll_y);
    try t.expect(!ix.hasScrollbarDrag());
    _ = try ui.update();
    ix.pointerDown(46, 96, 0, .{});
    try t.expectApproxEqAbs(@as(f32, 150), n.scroll_x, 0.01);
    ix.keyDown("Escape", .{});
    ix.pointerUp(-50, 96, 0, .{});
    try t.expectApproxEqAbs(@as(f32, 150), n.scroll_x, 0.01);
    _ = try ui.update();
    ix.pointerDown(46, 96, 0, .{});
    try t.expect(ix.hasScrollbarDrag());
    try ui.doc.setStyleProperty(id, "scrollbar-width", "none");
    _ = try ui.update();
    ix.pointerMove(84, 96, .{});
    try t.expect(!ix.hasScrollbarDrag());
    ix.pointerUp(84, 96, 0, .{});
    try t.expect(ui.dl.hitTest(96, 10) != id);
    try t.expect(ix.scrollBy(id, -32, -32));
    try t.expectApproxEqAbs(@as(f32, 118), n.scroll_x, 0.01);
    try t.expectApproxEqAbs(@as(f32, 268), n.scroll_y, 0.01);
}

test "CSS rendering: a clipped list paints only intersecting labels and icons, preserving hits and scrolling" {
    const row =
        \\<div><svg width="8" height="8"><rect width="8" height="8" fill="red"/></svg> label</div>
    ;
    const ui = try scene(
        \\<style>body{margin:0}main{overflow:auto;height:48px;width:160px}
        \\div{height:24px;overflow:hidden;white-space:nowrap}svg{vertical-align:top}</style>
        \\<main id="list">
    ++ comptime list: {
        var rows: []const u8 = "";
        for (0..100) |_| rows = rows ++ row;
        break :list rows;
    } ++ "</main>");
    defer ui.destroy();
    const list = ui.doc.elementById("list");
    const last = ui.doc.node(list).last_child;
    for ([_]f32{ 0, 96.5, 2400 }) |top| {
        if (top != 0) {
            try t.expect(ui.ix.scrollTo(list, 0, top));
            _ = try ui.update();
        }
        var labels: usize = 0;
        var icons: usize = 0;
        var clips: usize = 0;
        for (ui.dl.cmds.items) |cmd| switch (cmd) {
            .glyphs => labels += 1,
            .image => icons += 1,
            .push_clip => clips += 1,
            else => {},
        };
        try t.expect(labels >= 2 and labels <= 4);
        try t.expect(icons >= 2 and icons <= 4);
        try t.expect(clips <= 1 + labels + icons);
        var image = try pixels(ui);
        defer image.deinit(t.allocator);
        try t.expectEqual([4]u8{ 255, 0, 0, 255 }, image.get(3, 27));
        try t.expectEqual([4]u8{ 255, 255, 255, 255 }, image.get(3, 51));
        var retained = false;
        for (ui.dl.hits.items) |hit| if (hit.node == last and !hit.text) {
            retained = true;
            break;
        };
        try t.expect(retained);
    }
    try t.expectEqual(last, ui.dl.hitTest(110, 34));
}

test "CSS rendering: clip culling keeps transformed and fixed descendants" {
    const ui = try scene(
        \\<style>body{margin:0}main{height:60px;overflow:hidden}
        \\#row{height:20px;overflow:hidden;transform:translateY(-120px)}
        \\#off{overflow:hidden;height:20px}
        \\#floating{position:fixed;left:90px;top:20px;width:24px;height:24px;background:#00ff00}</style>
        \\<main><div style="height:120px"></div><div id="row"><svg width="12" height="12" style="display:block">
        \\<rect width="12" height="12" fill="red"/></svg></div>
        \\<div id="off">Hidden<span id="floating">X</span></div></main>
    );
    defer ui.destroy();
    var image = try pixels(ui);
    defer image.deinit(t.allocator);
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, image.get(6, 6));
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, image.get(111, 41));
    try t.expectEqual(ui.doc.elementById("floating"), ui.dl.hitTest(111, 41));
}

test "CSS rendering: a sole inline run paints once after flex and retains interactive positioned children" {
    const ui = try scene(
        \\<style>body{margin:0}main{display:flex;width:160px;line-height:20px;position:relative}
        \\#icon{display:inline-block;width:20px;height:20px;vertical-align:top;background:#ff0000}
        \\#popup{display:none;position:absolute;left:120px;top:0;width:20px;height:20px;background:#00ff00}
        \\</style><main id="row">label<!--skip--><span id="icon"></span><span id="popup"></span></main>
    );
    defer ui.destroy();
    const row = ui.doc.elementById("row");
    const icon = ui.doc.elementById("icon");
    const popup = ui.doc.elementById("popup");
    try ui.doc.setStyleProperty(row, "display", "block");
    for ([_]bool{ false, true, false }) |open| {
        try ui.doc.setStyleProperty(popup, "display", if (open) "block" else "none");
        _ = try ui.update();
        const box = ui.layout.getBox(.{ .node = row }).?;
        try t.expectEqual(!open, box.inline_layout != null);
        var labels: usize = 0;
        var icons: usize = 0;
        for (ui.dl.hits.items) |hit| {
            if (hit.node == row and hit.text) labels += 1;
            if (hit.node == icon) {
                icons += 1;
                try t.expectEqual(icon, ui.dl.hitTest(hit.rect.x + 2, hit.rect.y + 2));
            }
        }
        try t.expectEqual(1, labels);
        try t.expectEqual(1, icons);
        try t.expectEqual(open, ui.dl.hitTest(130, 10) == popup);
        var image = try pixels(ui);
        defer image.deinit(t.allocator);
        try t.expectEqual(@as(u8, if (open) 0 else 255), image.get(130, 10)[0]);
    }
}

test "CSS rendering: positioned siblings replay a nested clip once per run across scrolling" {
    const ui = try scene(
        \\<style>body{margin:0}main{width:80px;height:60px;overflow:hidden;border-radius:12px}
        \\section{width:120px;height:40px;overflow:auto;scrollbar-width:none}
        \\div{position:relative;height:20px;background:#ff0000}
        \\#blue{background:#0000ff}#last{background:#00ff00}
        \\#popup{display:none;position:fixed;left:110px;top:4px;width:12px;height:12px;
        \\background:#ff0000;box-shadow:12px 0 2px #000}</style>
        \\<main><section id="list"><div></div><div id="blue"></div><div></div>
        \\<div></div><aside id="popup"></aside><div></div><div></div><div></div><div id="last"></div></section></main>
    );
    defer ui.destroy();
    const list = ui.doc.elementById("list");
    const last = ui.doc.elementById("last");
    const popup = ui.doc.elementById("popup");
    var renderer = cpu.Renderer.init(t.allocator, ui.fonts);
    defer renderer.deinit();
    var cache = @import("render/damage.zig").Cache{ .arena = .init(t.allocator) };
    defer cache.deinit();
    var target = try cpu.Image.init(t.allocator, 240, 240);
    defer target.deinit(t.allocator);
    for (0..4) |step| {
        const scrolled = step > 0;
        const opened = step == 2;
        if (step == 1) {
            try t.expect(ui.ix.scrollTo(list, 0, 120));
            _ = try ui.update();
        }
        if (step >= 2) {
            try ui.doc.setStyleProperty(popup, "display", if (opened) "block" else "none");
            _ = try ui.update();
        }
        var pushes: usize = 0;
        var pops: usize = 0;
        for (ui.dl.cmds.items) |cmd| switch (cmd) {
            .push_clip => pushes += 1,
            .pop_clip => pops += 1,
            else => {},
        };
        // Both original clips have empty flow. Only retain the replay for
        // all eight rows. An intervening fixed overlay splits that run.
        try t.expectEqual(@as(usize, if (opened) 4 else 2), pushes);
        try t.expectEqual(opened, ui.dl.hitTest(115, 10) == popup);
        try t.expectEqual(pushes, pops);
        const visible = if (scrolled) last else ui.doc.elementById("blue");
        try t.expectEqual(visible, ui.dl.hitTest(40, 30));
        try t.expect(ui.dl.hitTest(86, 30) != visible);
        var retained = false;
        for (ui.dl.hits.items) |hit| if (hit.node == last) {
            retained = true;
            try t.expectEqual(80, hit.clip.w);
            try t.expectEqual(40, hit.clip.h);
        };
        try t.expect(retained);
        var image = try pixels(ui);
        defer image.deinit(t.allocator);
        _ = try cache.render(&renderer, &ui.dl, &target, 1);
        try t.expectEqualSlices(u8, image.px, target.px);
        try t.expectEqual(opened, image.get(128, 10)[0] < 128);
        const white = [4]u8{ 255, 255, 255, 255 };
        try t.expectEqual(white, image.get(0, 0));
        try t.expectEqual(white, image.get(86, 30));
        try t.expectEqual(white, image.get(40, 46));
        try t.expectEqual(if (scrolled) [4]u8{ 0, 255, 0, 255 } else [4]u8{ 0, 0, 255, 255 }, image.get(40, 30));
    }
}

// Render the same, already laid-out tree into a fresh display list. This
// also catches stale caret/text hit targets that a pixel diff cannot see.
fn expectFullPaint(ui: *Ui) !void {
    const paint = @import("paint.zig");
    var full = paint.DisplayList.init(t.allocator);
    defer full.deinit();
    var painter = paint.Painter{ .doc = ui.doc, .L = &ui.layout, .dl = &full, .hooks = ui.paint_hooks, .scale = ui.scale };
    try painter.paint();
    try t.expectEqualDeep(full.cmds.items, ui.dl.cmds.items);
    try t.expectEqualDeep(full.hits.items, ui.dl.hits.items);
    try t.expectEqualDeep(full.drag_regions.items, ui.dl.drag_regions.items);
    try t.expectEqualDeep(full.surfaces.items, ui.dl.surfaces.items);
    var actual = try pixels(ui);
    defer actual.deinit(t.allocator);
    var expected = try cpu.Image.init(t.allocator, 240, 240);
    defer expected.deinit(t.allocator);
    var renderer = cpu.Renderer.init(t.allocator, ui.fonts);
    defer renderer.deinit();
    renderer.store = &ui.images;
    try renderer.render(&full, &expected, 1);
    try t.expectEqualSlices(u8, expected.px, actual.px);
}

test "CSS rendering: retained flow groups preserve pixels and hits through hover, scroll and replacement" {
    const ui = try scene(
        \\<style>body{margin:0}section{overflow:auto;width:210px;height:140px}
        \\div{padding:2px;height:26px;background:#abcdef;border:1px solid #f84}
        \\span:hover{color:red;pointer-events:none}div:hover{background:#55e}
        \\#pin{position:fixed;left:190px;top:9px;z-index:8;background:#a88}
        \\</style><section id="s"><div>A<span id="a">one</span></div><div id="b">two</div>
        \\<div>three</div><div>four</div><div>five</div><div>six</div><div>seven</div>
        \\<div>eight</div><div>nine</div><div>ten</div></section><aside id="pin">!</aside>
    );
    defer ui.destroy();
    ui.doc.needs_paint = true;
    _ = try ui.update();
    try t.expect(ui.dl.retained.count >= 6);
    try t.expect(ui.dl.retained.buffer.len <= 256 * 1024);
    try expectFullPaint(ui);
    // Invalidate just the descendant, then its row and the next row.
    ui.doc.setState(ui.doc.elementById("a"), .{ .hover = true });
    _ = try ui.update();
    try t.expect(ui.dl.retained.reused >= 5);
    try expectFullPaint(ui);
    ui.ix.pointerMove(65, 43, .{});
    _ = try ui.update();
    try t.expect(ui.dl.retained.reused >= 4);
    try expectFullPaint(ui);
    try t.expect(ui.ix.scrollTo(ui.doc.elementById("s"), 0, 60));
    _ = try ui.update();
    try t.expectEqual(0, ui.dl.retained.reused);
    try expectFullPaint(ui);
    try t.expect(ui.ix.scrollTo(ui.doc.elementById("s"), 0, 0));
    _ = try ui.update();
    try t.expect(ui.dl.retained.reused >= 4);
    try expectFullPaint(ui);
    ui.doc.destroy(ui.doc.elementById("b"));
    _ = try ui.update();
    try t.expectEqual(0, ui.dl.retained.count);
    try expectFullPaint(ui);
}

test "CSS rendering: retained clipped labels track scroll offsets and animated colors" {
    const ui = try scene(
        \\<style>body{margin:0}div{height:18px;width:140px;overflow:hidden;border:1px solid #666;
        \\background:red;white-space:nowrap}</style><div id="row">a long line to scroll horizontally</div>
        \\<div>label</div><div>label</div><div>label</div><div>label</div>
        \\<div>label</div><div>label</div><div>label</div><div>label</div>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("row");
    for (0..2) |_| {
        ui.doc.needs_paint = true;
        _ = try ui.update();
    }
    try t.expect(ui.doc.node(id).paint_slot != 0);
    const prior = ui.dl.retained.reused;
    try t.expect(prior > 1);
    ui.doc.node(id).scroll_x = 17;
    ui.doc.needs_paint = true;
    _ = try ui.update();
    try t.expectEqual(prior - 1, ui.dl.retained.reused);
    try expectFullPaint(ui);
    ui.doc.node(id).scroll_x = 0;
    try ui.animator.springTo(id, .background_color, .{ .color = Color.hex(0x003399) }, .{});
    for (0..3) |frame| {
        ui.tick(@as(f64, @floatFromInt(frame + 1)) / 60);
        _ = try ui.update();
        try t.expectEqual(prior - 1, ui.dl.retained.reused);
        try expectFullPaint(ui);
    }
}
