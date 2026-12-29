//! Native iOS host for an application's statically linked Spark component.
//! One engine per layer. No process-global surface, VM, timer or window.
const std = @import("std");
const eb = @import("electrobun_ui");
const submission = @import("component_device");
const App = @import("mobile_app").App;
const alloc = std.heap.c_allocator;

// The iOS application owns fatal-error reporting, not Zig's CLI IO backend.
pub const panic = std.debug.FullPanic(fatal);
fn fatal(msg: []const u8, _: ?usize) noreturn {
    _ = std.c.write(2, msg.ptr, msg.len);
    @trap();
}

const Host = struct {
    ui: *eb.Ui,
    device: *submission.Device,
    presenter: submission.State = .{},
    application: App,
    backend: submission.Backend = .pending,
    invalidated: bool = true,
    before_press: u32 = 0,
    pressed: bool = false,
    failed: bool = false,

    fn create(layer: *anyopaque, directory: []const u8) !*Host {
        const h = try alloc.create(Host);
        errdefer alloc.destroy(h);
        const device = submission.Device.create(0, layer) orelse return error.NoSurface;
        errdefer device.destroy();
        const ui = try eb.Ui.create(alloc, .{});
        errdefer ui.destroy();
        ui.host_ticks_caret = true;
        h.* = .{ .ui = ui, .device = device, .application = .{} };
        try h.application.init(ui, directory);
        return h;
    }

    fn frame(h: *Host) !i32 {
        const ui = h.ui;
        if (ui.width <= 0 or ui.height <= 0) return -1;
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) == 0)
            ui.tick(@as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9);
        var paint = h.invalidated;
        var more = false;
        // A layout observer can update the guest. Commit only the final display
        // list, and yield if layout fails to converge within this turn.
        for (0..4) |_| {
            try h.application.reconcile();
            if (try ui.update()) paint = true;
            more = try h.application.afterLayout();
            if (!more) break;
        }
        if (paint) {
            const w: u32 = @intFromFloat(@round(ui.width * ui.scale));
            const height: u32 = @intFromFloat(@round(ui.height * ui.scale));
            const previous = uploading;
            uploading = h.device;
            defer uploading = previous;
            if (try h.presenter.draw(h.device, ui, w, height, ui.scale, atlas, null, if (h.invalidated) .repaint else .skip)) |presented| {
                h.backend = presented.backend;
            }
            h.invalidated = false;
        }
        if (more or ui.wantsFrames()) return 0;
        if (ui.caretBlinkDelay()) |delay| return @intCast(delay);
        return -1;
    }
};

// The atlas callback is synchronous, like the native desktop presenter.
// All submissions are on the UIKit main thread, with nesting restored on exit.
var uploading: ?*submission.Device = null;
fn atlas(kind: u32, x: u32, y: u32, w: u32, height: u32, bytes: [*]const u8) callconv(.c) void {
    if (uploading) |device| device.atlas(kind, x, y, w, height, bytes);
}

fn report(err: anyerror) void {
    const name = @errorName(err);
    _ = std.c.write(2, name.ptr, name.len);
    _ = std.c.write(2, "\n", 1);
}
export fn ebgpu_create(layer: *anyopaque, directory: [*:0]const u8) ?*Host {
    return Host.create(layer, std.mem.span(directory)) catch |err| {
        report(err);
        return null;
    };
}

export fn ebgpu_destroy(h: *Host) void {
    h.application.deinit();
    h.presenter.deinit();
    h.device.destroy();
    h.ui.destroy();
    alloc.destroy(h);
}

export fn ebgpu_resize(h: *Host, w: f64, height: f64, scale: f64) void {
    if (h.failed or !(w > 0 and height > 0 and scale > 0 and scale <= 8 and w * scale <= 16384 and height * scale <= 16384)) return;
    h.ui.resize(@floatCast(w), @floatCast(height), @floatCast(scale));
    h.invalidated = true;
    h.application.resize(@intFromFloat(@round(w)), @intFromFloat(@round(height))) catch |err| {
        report(err);
        h.failed = true;
    };
}
export fn ebgpu_frame(h: *Host) i32 {
    if (h.failed) return -2;
    return h.frame() catch |err| {
        report(err);
        h.failed = true;
        return -2;
    };
}
export fn ebgpu_backend(h: *Host) i32 {
    return switch (h.backend) {
        .metal => 1,
        .cpu => 2,
        else => 0,
    };
}
export fn ebgpu_pointer(h: *Host, kind: i32, px: f64, py: f64, dx: f64, dy: f64) void {
    if (h.failed) return;
    const ix = &h.ui.ix;
    const x: f32 = @floatCast(px);
    const y: f32 = @floatCast(py);
    switch (kind) {
        0 => {
            h.before_press = h.ui.doc.focused;
            h.pressed = true;
            ix.pointerDown(x, y, 0, .{});
        },
        1 => if (h.pressed) ix.pointerMove(x, y, .{}),
        2 => if (h.pressed) {
            h.pressed = false;
            ix.pointerUp(x, y, 0, .{});
            ix.pointerLeaveWindow();
        },
        3 => if (h.pressed) {
            h.pressed = false;
            ix.cancelPress(0);
            ix.pointerLeaveWindow();
            if (h.ui.doc.focused != h.before_press) {
                if (h.before_press != 0 and h.ui.doc.isAlive(h.before_press) and ix.isFocusable(h.before_press))
                    ix.focus(h.before_press, false)
                else
                    ix.blur();
            }
        },
        4 => ix.wheel(x, y, @floatCast(dx), @floatCast(dy), .{}),
        else => {},
    }
}
export fn ebgpu_dragging(h: *Host) bool {
    const ix = &h.ui.ix;
    return h.pressed and (ix.hasPointerCapture() or ix.hasScrollbarDrag() or ix.hasInternalDrag() or ix.drag_range != 0 or ix.drag_minimap != 0);
}
export fn ebgpu_keyboard(h: *Host) i32 {
    const doc = h.ui.doc;
    const id = doc.focused;
    if (id == 0 or !doc.isAlive(id)) return 0;
    if (doc.getAttribute(id, "data-gpu-terminal") != null) return 4;
    if (!eb.layout.isTextInput(doc, id) or doc.getAttribute(id, "readonly") != null) return 0;
    if (eb.layout.isPassword(doc, id)) return 2;
    if (std.mem.eql(u8, doc.getAttribute(id, "type") orelse "", "email")) return 3;
    return 1;
}
export fn ebgpu_key(h: *Host, named: [*:0]const u8, value: [*:0]const u8, flags: u32) void {
    if (h.failed) return;
    const ix = &h.ui.ix;
    const mods: eb.events.Modifiers = .{ .shift = flags & 1 != 0, .ctrl = flags & 2 != 0, .alt = flags & 4 != 0, .meta = flags & 8 != 0, .mac_shortcuts = true };
    const key = std.mem.span(named);
    if (key.len > 0) {
        ix.keyDown(key, mods);
        ix.keyUp(key, mods);
    } else if (value[0] != 0) {
        ix.textInput(std.mem.span(value));
    }
}
