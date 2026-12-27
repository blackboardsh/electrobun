//! Consume the file buffers returned by the Spark bundle reader. Only the
//! compiled template and document-owned stylesheet outlive startup.
const std = @import("std");
const ui = @import("electrobun_ui");
const Allocator = std.mem.Allocator;

pub fn compileOwned(gpa: Allocator, html: []u8) !*ui.template.Template {
    defer gpa.free(html);
    return ui.template.compile(gpa, html, null);
}

pub fn styleOwned(gpa: Allocator, css: []u8, target: ?*ui.Ui) !*ui.Ui {
    defer gpa.free(css);
    const engine = target orelse return error.NoUI;
    _ = try engine.doc.addStylesheet(css);
    return engine;
}

test "Spark view bindings and CSS survive reuse of both file buffers" {
    const t = std.testing;
    const html = "<button id='press' onclick={n++}>Press</button><p if={n > 0} id='late'>Count: {n}</p>";
    const css = "body { --ink: #123456 } #late { color: var(--ink) }";
    const engine = try ui.Ui.create(t.allocator, .{ .fonts = try ui.font.MockBackend.create(t.allocator) });
    engine.owns_fonts = true;
    defer engine.destroy();

    // Keep the released storage addressable so a borrowed slice will see
    // poison even on allocators that usually leave freed contents intact.
    var storage: [256 * 1024]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&storage);
    var counter = t.FailingAllocator.init(pool.allocator(), .{});
    const gpa = counter.allocator();
    {
        const tpl = try compileOwned(gpa, try gpa.dupe(u8, html));
        defer tpl.destroy();
        @memset(storage[0..html.len], 0xa5);
        const template_bytes = counter.allocated_bytes - counter.freed_bytes;
        const offset = pool.end_index;
        _ = try styleOwned(gpa, try gpa.dupe(u8, css), engine);
        @memset(storage[offset..][0..css.len], 0xa5);
        try t.expectEqual(template_bytes, counter.allocated_bytes - counter.freed_bytes);

        var rt = ui.reactive.Runtime.init(t.allocator);
        defer rt.deinit();
        const scope = try rt.scope(0);
        _ = try rt.defineValue(scope, "n", .{ .number = 0 });
        var mounter = ui.template.Mounter{ .gpa = t.allocator, .ui = engine, .rt = &rt };
        const inst = try mounter.mount(tpl, scope, try ui.html.ensureBody(engine.doc), ui.dom.null_id);
        defer inst.destroy();
        engine.resize(320, 200, 1);
        _ = try engine.update();
        try t.expectEqual(ui.dom.null_id, engine.doc.elementById("late"));
        const button = engine.doc.elementById("press");
        try t.expect(button != ui.dom.null_id);
        engine.ix.click(button, 0, 0, .{}, 1);
        _ = try engine.update();
        const late = engine.doc.elementById("late");
        try t.expect(late != ui.dom.null_id);
        try t.expect(ui.style.of(engine.doc, late).color.eql(ui.geom.Color.hex(0x123456)));
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(t.allocator);
        try engine.doc.textContent(late, &text);
        try t.expectEqualStrings("Count: 1", text.items);
    }
    try t.expectEqual(counter.allocated_bytes, counter.freed_bytes);
}

test "Spark view files are released on invalid HTML expressions and missing UI" {
    const t = std.testing;
    try t.expectError(error.Syntax, compileOwned(t.allocator, try t.allocator.dupe(u8, "<p>{n +}</p>")));
    try t.expectError(error.NoUI, styleOwned(t.allocator, try t.allocator.dupe(u8, "body{}"), null));
}
