const std = @import("std");
const ui = @import("electrobun_ui");
const device = @import("component_device.zig");
test {
    _ = @import("component_presenter.zig");
    _ = @import("view_sources.zig");
}
const expect = std.testing.expect;
const width = 240;
const height = 120;
const size = width * height * 4;

// Apply only the submitted regions to a second surface. Its contents must
// match the complete image, including after a device switch or a lost blit.
const Target = struct {
    pixels: [size]u8 = @splat(0),
    cpu: bool = true,
    fail_bitmap: bool = false,
    fail_gpu: bool = false,
    unsupported: bool = false,
    matches: bool = true,
    submissions: usize = 0,

    pub fn software(self: *Target) bool {
        return self.cpu;
    }

    pub fn render(self: *Target, _: u32, _: u32, _: f32, bytes: []const u8, _: *ui.gpu.Renderer) bool {
        if (self.fail_gpu) {
            self.cpu = true;
            return false;
        }
        if (self.unsupported or bytes.len == 0) return false;
        @memset(&self.pixels, 0x77);
        return true;
    }

    pub fn bitmap(self: *Target, w: u32, h: u32, _: f32, pixels: []const u8, regions: []const [4]u32) usize {
        self.submissions += 1;
        if (self.fail_bitmap or w != width or h != height or pixels.len != size) return 0;
        if (regions.len == 0) {
            @memcpy(&self.pixels, pixels);
            return size;
        }
        var sent: usize = 0;
        for (regions) |rect| {
            for (rect[1]..rect[1] + rect[3]) |y| {
                const start = (y * w + rect[0]) * 4;
                const end = start + rect[2] * 4;
                @memcpy(self.pixels[start..end], pixels[start..end]);
                sent += end - start;
            }
        }
        self.matches = self.matches and std.mem.eql(u8, &self.pixels, pixels);
        return sent;
    }
};

fn upload(_: u32, _: u32, _: u32, _: u32, _: u32, _: [*]const u8) callconv(.c) void {}

test "dirty transfers, clean exposures and device recovery preserve the entire frame" {
    const engine = try ui.Ui.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    try engine.setHtml("<style>body{background:#003366;margin:0}#cell{width:14px;height:8px;background:#00cc00}</style><div id='cell'></div>");
    engine.resize(width, height, 1);
    _ = try engine.update();
    const cell = engine.doc.elementById("cell");
    try expect(cell != ui.dom.null_id);
    var state: device.State = .{};
    defer state.deinit();
    var target: Target = .{};
    var counters: ui.frame_profile.Counters = .{};
    const first = (try state.draw(&target, engine, width, height, 1, upload, &counters, .skip)).?;
    try expect(first.bytes == size and first.backend == .cpu and target.matches);
    try engine.doc.setStyleProperty(cell, "background-color", "#ff3300");
    _ = try engine.update();
    const change = (try state.draw(&target, engine, width, height, 1, upload, &counters, .skip)).?;
    try expect(change.bytes > 0 and change.bytes < size and target.matches);
    change.record(&counters);
    try expect(counters.cpu == 1 and counters.frame_bytes == change.bytes);
    try expect(try state.draw(&target, engine, width, height, 1, upload, null, .skip) == null);
    try expect(target.submissions == 2);

    const expected = target.pixels;
    @memset(&target.pixels, 0);
    const exposure = (try state.draw(&target, engine, width, height, 1, upload, null, .repaint)).?;
    try expect(exposure.bytes == size and std.mem.eql(u8, &target.pixels, &expected));
    target.cpu = false;
    const gpu = (try state.draw(&target, engine, width, height, 1, upload, &counters, .skip)).?;
    gpu.record(&counters);
    try expect(gpu.backend != .cpu and counters.gpu == 1 and state.surface.image == null);
    const os = @import("builtin").os.tag;
    try expect(counters.metal == @intFromBool(os == .macos or os == .ios));
    target.fail_gpu = true;
    const recovery = (try state.draw(&target, engine, width, height, 1, upload, null, .skip)).?;
    try expect(recovery.bytes == size and recovery.backend == .cpu and target.matches);
    try expect(std.mem.eql(u8, &target.pixels, &expected));

    target.fail_bitmap = true;
    try engine.doc.setStyleProperty(cell, "background-color", "#ffee00");
    _ = try engine.update();
    try std.testing.expectError(error.RasterPresent, state.draw(&target, engine, width, height, 1, upload, null, .skip));
    target.fail_bitmap = false;
    const retry = (try state.draw(&target, engine, width, height, 1, upload, null, .skip)).?;
    try expect(retry.bytes == size and target.matches);
}

test "a new software destination receives all pixels after a transient GPU bitmap" {
    const engine = try ui.Ui.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    try engine.setHtml("<style>body{background:#003366;margin:0}#cell{width:14px;height:8px;background:#00cc00}</style><div id='cell'></div>");
    engine.resize(width, height, 1);
    _ = try engine.update();
    const cell = engine.doc.elementById("cell");
    try expect(cell != ui.dom.null_id);
    for ([_]bool{ false, true }) |change| {
        var state: device.State = .{};
        defer state.deinit();
        var target: Target = .{ .cpu = false, .unsupported = true };
        const first = (try state.draw(&target, engine, width, height, 1, upload, null, .skip)).?;
        try expect(first.backend == .cpu and !target.cpu and first.bytes == size);
        if (change) {
            try engine.doc.setStyleProperty(cell, "background-color", "#ff3300");
            _ = try engine.update();
        }
        // The previous bitmap was uploaded to the GPU. Losing the device
        // replaces that destination with a blank software surface.
        @memset(&target.pixels, 0);
        target.fail_gpu = true;
        var counters: ui.frame_profile.Counters = .{};
        const recovery = (try state.draw(&target, engine, width, height, 1, upload, &counters, .skip)) orelse return error.MissedRecovery;
        try expect(target.cpu and target.matches and recovery.bytes == size);
        // Count the full transfer, but only the actual CPU paint work.
        try expect(counters.dirty_pixels < width * height);
        try expect((counters.dirty_pixels > 0) == change);
        try expect(try state.draw(&target, engine, width, height, 1, upload, null, .skip) == null);
        try expect(target.submissions == 2);
    }
}
