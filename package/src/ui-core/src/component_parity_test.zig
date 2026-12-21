//! Exercise the same scene and input sequence as components/panels.test.mjs.
//! Render whole frames here. The browser runner uses the damage cache, so a
//! stale region can fail even when the final document and layout agree.
const std = @import("std");
const t = std.testing;
const data = @import("testdata");
const Ui = @import("ui.zig").Ui;
const Portable = @import("text/portable.zig").PortableBackend;
const cpu = @import("render/cpu.zig");

const Step = struct {
    name: []const u8,
    width: u32,
    height: u32,
    scale: f32,
    click: ?[2]f32 = null,
    select: ?[2]u32 = null,
    focus: ?[]const u8 = null,
    key: ?[]const u8 = null,
    paste: ?[]const u8 = null,
    editor: []const u8,
    shell: []const u8,
};

fn expectBounds(ui: *Ui, id: u32, expected: [4]f32) !void {
    const origin = ui.ix.contentOrigin(id) orelse return error.MissingOrigin;
    const box = @import("layout.zig").boxOfNode(ui.doc.node(id)) orelse return error.MissingLayout;
    const content = box.contentBox();
    try t.expectEqual(expected, [4]f32{ origin[0], origin[1], content.w, content.h });
}

test "component parity: code editor beside a file and terminal with fractional and high DPI" {
    const parsed = try std.json.parseFromSlice([]const Step, t.allocator, data.panels.steps, .{});
    defer parsed.deinit();
    const fonts = try Portable.create(t.allocator, .{ .system_fonts = false });
    defer fonts.deinit();
    const face: *Portable = @ptrCast(@alignCast(fonts.ptr));
    try face.addBorrowed(data.fonts.roboto);
    const ui = try Ui.create(t.allocator, .{ .fonts = fonts });
    defer ui.destroy();
    try ui.addCss(data.panels.css);
    try ui.setHtml(data.panels.html);
    const editor = ui.doc.elementById("editor");
    const shell = ui.doc.elementById("shell");
    try ui.ix.setValue(editor, parsed.value[0].editor);
    var renderer = cpu.Renderer.init(t.allocator, fonts);
    defer renderer.deinit();
    renderer.store = &ui.images;
    const dir = if (t.environ.getAlloc(t.allocator, "ELECTROBUN_UI_SNAPSHOTS")) |path| blk: {
        defer t.allocator.free(path);
        try std.Io.Dir.createDirAbsolute(t.io, path, .default_dir);
        break :blk try std.Io.Dir.openDirAbsolute(t.io, path, .{});
    } else |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    defer if (dir) |out| out.close(t.io);
    for (parsed.value, 0..) |step, i| {
        errdefer std.debug.print("Component frame {s}\n", .{step.name});
        const w: f32 = @floatFromInt(step.width);
        const h: f32 = @floatFromInt(step.height);
        ui.resize(w, h, step.scale);
        if (i == 0 or !std.mem.eql(u8, step.shell, parsed.value[i - 1].shell))
            try ui.ix.setViewport(shell, step.shell, &.{});
        if (step.click) |p| {
            ui.ix.now = @floatFromInt(i + 1);
            ui.ix.pointerMove(p[0], p[1], .{});
            ui.ix.pointerDown(p[0], p[1], 0, .{});
            ui.ix.pointerUp(p[0], p[1], 0, .{});
        }
        if (step.select) |r| try t.expect(ui.ix.setSelectionRange(ui.doc.focused, r[0], r[1]));
        if (step.paste) |text| ui.ix.pasteText(text);
        if (step.key) |key| {
            ui.ix.dispatchKeyDown(key, .{}, true);
            ui.ix.keyUp(key, .{});
        }
        _ = try ui.update();
        if (step.focus) |name| try t.expectEqual(ui.doc.elementById(name), ui.doc.focused);
        try t.expectEqualStrings(step.shell, ui.ix.value(shell));
        try t.expectEqualStrings(step.editor, ui.ix.value(editor));
        try expectBounds(ui, editor, .{ 144, 0, w - 144, h - 64 });
        try expectBounds(ui, shell, .{ 104, h - 60, w - 104, 60 });
        var image = try cpu.Image.init(t.allocator, @intFromFloat(w * step.scale), @intFromFloat(h * step.scale));
        defer image.deinit(t.allocator);
        try renderer.render(&ui.dl, &image, step.scale);
        try t.expect(!std.mem.eql(u8, image.px[0..4], image.px[image.px.len - 4 ..]));
        if (dir) |out| {
            var buf: [64]u8 = undefined;
            const file = try std.fmt.bufPrint(&buf, "{s}.rgba", .{step.name});
            try out.writeFile(t.io, .{ .sub_path = file, .data = image.px, .flags = .{ .exclusive = true } });
        }
    }
}
