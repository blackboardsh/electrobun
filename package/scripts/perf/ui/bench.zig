// Headless comparison of fresh, retained and incremental CPU raster.
// No host, GPU work, frame uploads or platform presentation included.
// Timed stage order rotates by frame. Pixel comparisons outside timing.
const std = @import("std");
const eb = @import("electrobun_ui");
const a = std.heap.c_allocator;
const W = 1280;
const H = 720;
const warmups = 9;
const row = "<div class='row'>Desktop application   ·   Review changes   ·   In progress</div>";
const rows = blk: {
    var content: []const u8 = "";
    for (0..18) |_| content = content ++ row;
    break :blk content;
};
const html =
    "<style>body { margin:0; font:14px system-ui; }" ++
    "#panel { width:1280px;height:720px;background:#f5f5fa;padding:20px;box-sizing:border-box }" ++
    "#status {width:132px;height:26px;line-height:26px;text-align:center;border-radius:6px;background:#bae6fd}" ++
    ".row {width:480px;height:28px;line-height:28px;background:#ffffff;margin-top:5px;border-radius:5px;padding-left:10px}" ++
    "</style><div id='panel'><div id='status'>Sync state</div>" ++ rows ++ "</div>";
fn emit(io: std.Io, comptime format: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, format, args));
}
fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}
fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(now(io)).toNanoseconds());
}
fn raster(io: std.Io, samples: usize, sparse: bool, scale: u32) !void {
    const engine = try eb.Ui.create(a, .{});
    defer engine.destroy();
    try engine.setHtml(html);
    const s: f32 = @floatFromInt(scale);
    const w = W * scale;
    const h = H * scale;
    engine.resize(W, H, s);
    _ = try engine.update();
    const id = engine.doc.elementById(if (sparse) "status" else "panel");
    if (id == eb.dom.null_id) return error.MissingTarget;
    var retained = eb.cpu.Renderer.init(a, engine.fonts);
    defer retained.deinit();
    retained.store = &engine.images;
    var full = try eb.cpu.Image.init(a, w, h);
    defer full.deinit(a);
    var partial = eb.cpu.Renderer.init(a, engine.fonts);
    defer partial.deinit();
    partial.store = &engine.images;
    var frame = try eb.cpu.Image.init(a, w, h);
    defer frame.deinit(a);
    var cache = eb.damage.Cache{ .arena = .init(a) };
    defer cache.deinit();
    for (0..warmups + samples) |i| {
        const start = now(io);
        try engine.doc.setStyleProperty(id, "background-color", if (i % 2 == 0) "#a6e6ca" else "#ffd6af");
        if (!try engine.update()) return error.UnchangedFrame;
        const update = elapsed(io, start);
        var times = [_]u64{ 0, 0, 0 };
        var fresh: eb.cpu.Renderer = undefined;
        var current: eb.cpu.Image = undefined;
        for (0..3) |j| {
            const k = (j + i) % 3;
            const t = now(io);
            switch (k) {
                0 => {
                    fresh = eb.cpu.Renderer.init(a, engine.fonts);
                    fresh.store = &engine.images;
                    current = try eb.cpu.Image.init(a, w, h);
                    try fresh.render(&engine.dl, &current, s);
                },
                1 => try retained.render(&engine.dl, &full, s),
                2 => _ = try cache.render(&partial, &engine.dl, &frame, s),
                else => unreachable,
            }
            times[k] = elapsed(io, t);
        }
        if (!std.mem.eql(u8, current.px, frame.px) or !std.mem.eql(u8, current.px, full.px)) return error.DifferentPixels;
        const end = now(io);
        current.deinit(a);
        fresh.deinit();
        times[0] += elapsed(io, end);
        var area: u64 = 0;
        for (cache.rects()) |rc| area += @as(u64, rc[2]) * rc[3];
        if (area == 0) return error.NoDamage;
        if (i >= warmups) try emit(io, "{s},{},{},{},{},{},{},{},{},{}\n", .{ if (sparse) "badge" else "panel", w, h, i - warmups, engine.dl.cmds.items.len, update, times[0], times[1], times[2], area });
    }
}

const Action = enum { typing, scroll, resize };
const lines = 2000;

// Run a real editor update and retained CPU raster in one interval. Render a
// full reference separately so pixel verification stays outside the sample.
fn editor(io: std.Io, samples: usize, action: Action) !void {
    const ui = try eb.Ui.create(a, .{});
    defer ui.destroy();
    try ui.setHtml("<style>body { margin:0 } textarea {display:block;width:100%;height:640px;font:14px monospace;line-height:18px;padding:0;border:0}</style><textarea id='code' data-code-editor></textarea>");
    const id = ui.doc.elementById("code");
    if (id == eb.dom.null_id) return error.MissingEditor;
    var document: std.ArrayList(u8) = .empty;
    defer document.deinit(a);
    var cursor: u32 = 0;
    for (0..lines) |line| {
        if (line == lines / 2) cursor = @intCast(document.items.len);
        try document.print(a, "const entry_{d} = {{ name: 'Electrobun', status: 'pending' }};\n", .{line});
    }
    try ui.ix.setValue(id, document.items);
    ui.resize(W, H, 1);
    ui.ix.focus(id, true);
    if (!ui.ix.setSelectionRange(id, cursor, cursor)) return error.Selection;
    _ = try ui.update();

    var cpu = eb.cpu.Renderer.init(a, ui.fonts);
    defer cpu.deinit();
    var ref = eb.cpu.Renderer.init(a, ui.fonts);
    defer ref.deinit();
    var frame = try eb.cpu.Image.init(a, W, H);
    defer frame.deinit(a);
    var cache = eb.damage.Cache{ .arena = .init(a) };
    defer cache.deinit();
    _ = try cache.render(&cpu, &ui.dl, &frame, 1);
    var expected = document.items.len;
    for (0..warmups + samples) |i| {
        const w: u32 = if (action == .resize and i % 2 == 0) W - 200 else W;
        const start = now(io);
        switch (action) {
            .typing => {
                ui.ix.textInput("x");
                expected += 1;
            },
            .scroll => if (!ui.ix.scrollBy(id, 0, if (i % 2 == 0) -72 else 72)) return error.NoScroll,
            .resize => ui.resize(@floatFromInt(w), H, 1),
        }
        if (!try ui.update()) return error.UnchangedEditor;
        const update = elapsed(io, start);
        if (frame.w != w) {
            const next = try eb.cpu.Image.init(a, w, H);
            frame.deinit(a);
            frame = next;
            cache.valid = false;
        }
        _ = try cache.render(&cpu, &ui.dl, &frame, 1);
        const total = elapsed(io, start);
        if (ui.ix.value(id).len != expected) return error.EditFailed;
        var reference = try eb.cpu.Image.init(a, w, H);
        defer reference.deinit(a);
        try ref.render(&ui.dl, &reference, 1);
        if (!std.mem.eql(u8, frame.px, reference.px)) return error.DifferentEditorPixels;
        if (i >= warmups) try emit(io, "{s},{},{},{}\n", .{ @tagName(action), i - warmups, update, total });
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSampleCount;
    const samples = try std.fmt.parseInt(usize, args[1], 10);
    if (samples == 0 or samples > 1000) return error.InvalidSampleCount;
    for ([_]u32{ 1, 2 }) |scale| {
        try raster(init.io, samples, true, scale);
        try raster(init.io, samples, false, scale);
    }
    for ([_]Action{ .typing, .scroll, .resize }) |action| try editor(init.io, samples, action);
}
