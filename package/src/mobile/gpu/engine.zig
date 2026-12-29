//! Native iOS host for an application's statically linked Spark component.
//! One engine per layer. No process-global surface, VM, timer or window.
const std = @import("std");
const eb = @import("electrobun_ui");
const submission = @import("component_device");
const App = @import("mobile_app").App;
const alloc = std.heap.c_allocator;

fn monotonic() ?f64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return null;
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}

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
    accessibility: eb.a11y.Cache = .{},
    ime: eb.ime.Session = .{},
    backend: submission.Backend = .pending,
    invalidated: bool = true,
    before_press: u32 = 0,
    scroller: u32 = 0,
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
        if (monotonic()) |now| ui.tick(now);
        var paint = h.invalidated;
        var more = false;
        // A layout observer can update the guest. Commit only the final display
        // list, and yield if layout fails to converge within this turn.
        for (0..4) |_| {
            try h.application.reconcile();
            if (try ui.update()) paint = true;
            const held = ui.ix.hold.advance(&ui.ix, ui.now);
            if (held) h.pressed = false;
            more = try h.application.afterLayout() or held;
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
        const wake = if (@hasDecl(App, "delay")) h.application.delay() else null;
        var input = ui.caretBlinkDelay();
        if (ui.ix.hold.delay(ui.now)) |ms| input = @min(ms, input orelse ms);
        if (input) |delay| return @intCast(if (wake) |ms| @min(delay, ms) else delay);
        if (wake) |ms| return @intCast(@min(ms, std.math.maxInt(i32)));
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

export fn ebgpu_active(h: *Host, active: bool) void {
    if (!h.failed and @hasDecl(App, "setActive")) h.application.setActive(active);
}

export fn ebgpu_destroy(h: *Host) void {
    h.ime.reset(h.ui.ix.gpa);
    h.accessibility.deinit(alloc);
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
export fn ebgpu_keyboard_inset(h: *Host, points: f64) void {
    if (h.failed or !std.math.isFinite(points)) return;
    if (@hasDecl(App, "keyboardInset")) h.application.keyboardInset(@max(0, points)) catch |err| {
        report(err);
        h.failed = true;
    };
}

export fn ebgpu_accessibility_read(h: *Host, packet: *?[*]const u8) usize {
    packet.* = null;
    if (h.failed or h.ui.width <= 0 or h.ui.height <= 0) return 0;
    h.accessibility.clip_hidden = true;
    if (!(h.accessibility.update(alloc, h.ui) catch {
        // Clear stale controls on allocation failure. Retry on the next frame.
        packet.* = &[_]u8{ 0, 0, 0, 0 };
        return 4;
    })) return 0;
    packet.* = h.accessibility.bytes.items.ptr;
    return h.accessibility.bytes.items.len;
}
export fn ebgpu_accessibility_discard(h: *Host) void {
    h.accessibility.deinit(alloc);
}
export fn ebgpu_accessibility_action(h: *Host, id: u32, action: u8) bool {
    if (h.failed or !h.ui.doc.isAlive(id) or action > @backingInt(eb.a11y.Action.decrement)) return false;
    if (!h.ui.ix.modal.allows(h.ui.doc, id)) return false;
    eb.a11y.perform(h.ui, id, @fromBackingInt(action), "");
    return true;
}
export fn ebgpu_reduce_motion(h: *Host, reduced: bool) bool {
    return !h.failed and h.ui.setReducedMotion(reduced);
}
export fn ebgpu_preferred_text_scale(h: *Host, scale: f64) bool {
    return !h.failed and h.ui.setPreferredTextScale(@floatCast(scale));
}

export fn ebgpu_long_press(h: *Host, kind: i32) bool {
    if (h.failed) return false;
    const ix = &h.ui.ix;
    if (kind == 0) return h.pressed and ix.hold.arm(ix, monotonic() orelse return false);
    if (kind == 2) {
        _ = ix.hold.advance(ix, monotonic() orelse h.ui.now);
        if (ix.hold.consumed) {
            h.pressed = false;
            ix.pointerLeaveWindow();
        }
    }
    return ix.hold.consumed;
}

export fn ebgpu_pull(h: *Host, kind: i32, px: f64, py: f64) bool {
    if (h.failed) return false;
    const ix = &h.ui.ix;
    switch (kind) {
        0 => {
            h.scroller = 0;
            return h.pressed and ix.pull.watch(ix, @floatCast(px), @floatCast(py));
        },
        1 => if (ix.pull.move(ix, @floatCast(px), @floatCast(py))) return true,
        else => {},
    }
    ix.pull.finish(ix, kind == 2);
    return false;
}

export fn ebgpu_scroll(h: *Host, px: f64, py: f64, dx: f64, dy: f64) bool {
    if (h.failed) return false;
    h.scroller = 0;
    if (@hasDecl(App, "pointer") and h.application.pointer(4, px, py, dx, dy)) return false;
    h.scroller = h.ui.ix.wheelTarget(@floatCast(px), @floatCast(py), @floatCast(dx), @floatCast(dy), .{});
    return h.scroller != 0;
}

export fn ebgpu_continue_scroll(h: *Host, px: f64, py: f64, dx: f64, dy: f64) bool {
    if (h.failed or h.scroller == 0) return false;
    if (h.ui.ix.continueScroll(h.scroller, @floatCast(px), @floatCast(py), @floatCast(dx), @floatCast(dy))) return true;
    h.scroller = 0;
    return false;
}

export fn ebgpu_pointer(h: *Host, kind: i32, px: f64, py: f64, dx: f64, dy: f64) void {
    if (h.failed) return;
    if (@hasDecl(App, "pointer") and h.application.pointer(kind, px, py, dx, dy)) return;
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
    if (id == 0 or !doc.isAlive(id) or doc.getAttribute(id, "disabled") != null) return 0;
    if (doc.getAttribute(id, "data-gpu-terminal") != null and !eb.layout.isPassword(doc, id)) return 4;
    if (!eb.layout.isTextInput(doc, id) or doc.getAttribute(id, "readonly") != null) return 0;
    if (eb.layout.isPassword(doc, id)) return 2;
    if (std.ascii.eqlIgnoreCase(doc.getAttribute(id, "type") orelse "", "email")) return 3;
    return 1;
}
// Matches EBGPUKeyboardTraits. Copy only recognized hint attributes and
// do not retain document pointers while UIKit is handling a focus change.
const KeyboardTraits = extern struct {
    inputmode: [16]u8,
    enterkeyhint: [16]u8,
    autocomplete: [32]u8,
    autocapitalize: [16]u8,
    autocorrect: [8]u8,
    spellcheck: [8]u8,
};
fn hint(dest: []u8, value: []const u8) void {
    if (value.len >= dest.len or std.mem.indexOfScalar(u8, value, 0) != null) return;
    _ = std.ascii.lowerString(dest, value);
}
fn keyboardLayout(kind: []const u8, input: []const u8) []const u8 {
    for ([_][]const u8{ "numeric", "decimal", "email", "url", "tel", "search", "text", "none" }) |name| {
        if (std.ascii.eqlIgnoreCase(input, name)) return name;
    }
    if (std.ascii.eqlIgnoreCase(kind, "number")) return "decimal";
    for ([_][]const u8{ "email", "url", "tel", "search" }) |name| {
        if (std.ascii.eqlIgnoreCase(kind, name)) return name;
    }
    return "text";
}
export fn ebgpu_keyboard_traits(h: *Host, out: *KeyboardTraits) i32 {
    out.* = std.mem.zeroes(KeyboardTraits);
    const mode = ebgpu_keyboard(h);
    if (mode == 0 or mode == 4) return mode;
    const doc = h.ui.doc;
    const id = doc.focused;
    const kind = doc.getAttribute(id, "type") orelse "";
    const input = doc.getAttribute(id, "inputmode") orelse "";
    hint(&out.inputmode, keyboardLayout(kind, input));
    if (doc.getAttribute(id, "enterkeyhint")) |key| {
        hint(&out.enterkeyhint, key);
    } else if (std.ascii.eqlIgnoreCase(kind, "search")) hint(&out.enterkeyhint, "search");
    if (doc.getAttribute(id, "data-code-editor") != null) return mode;
    if (doc.getAttribute(id, "autocomplete")) |value| {
        // HTML autocomplete may include section and shipping/billing prefixes.
        var tokens = std.mem.tokenizeAny(u8, value, " \t\n\r\x0c");
        var last: []const u8 = "";
        while (tokens.next()) |token| last = token;
        hint(&out.autocomplete, last);
    }
    if (mode == 2 or doc.getAttribute(id, "data-private") != null) return mode;
    if (doc.getAttribute(id, "autocapitalize")) |value| hint(&out.autocapitalize, value);
    if (doc.getAttribute(id, "autocorrect")) |value| hint(&out.autocorrect, value);
    if (doc.getAttribute(id, "spellcheck")) |value| hint(&out.spellcheck, if (value.len == 0) "true" else value);
    return mode;
}

export fn ebgpu_ime_focus(h: *Host) u64 {
    if (h.failed) return 0;
    const mode = ebgpu_keyboard(h);
    const doc = h.ui.doc;
    if (mode == 0 or mode == 2 or doc.getAttribute(doc.focused, "data-private") != null or
        std.ascii.eqlIgnoreCase(doc.getAttribute(doc.focused, "aria-disabled") orelse "", "true")) return 0;
    return h.ui.ix.focus_serial;
}

export fn ebgpu_ime_active(h: *Host, owner: u64) bool {
    return owner != 0 and owner == ebgpu_ime_focus(h) and h.ime.active(&h.ui.ix);
}

fn imeTerminal(ctx: *anyopaque, input: eb.ime.NativeInput.Event) eb.ime.NativeInput.Result {
    const h: *Host = @ptrCast(@alignCast(ctx));
    if (@hasDecl(App, "key") and input == .text) _ = h.application.key("", input.text, 0);
    return .handled;
}

export fn ebgpu_ime_edit(h: *Host, owner: u64, action: u32, text: [*:0]const u8, start: usize, len: usize) bool {
    if (h.failed or owner == 0 or action > 2) return false;
    const ix = &h.ui.ix;
    if (owner != ebgpu_ime_focus(h)) {
        // A delayed callback for a recycled field must not affect its successor.
        if (h.ime.owner) |token| if (token.serial == owner) {
            if (h.ime.active(ix)) ix.cancelComposition();
            h.ime.reset(ix.gpa);
        };
        return false;
    }
    const bytes = std.mem.span(text);
    if (action != 1 and !h.ime.active(ix)) {
        h.ime.reset(ix.gpa);
        return false;
    }
    const filter: ?eb.ime.NativeInput = if (ebgpu_keyboard(h) == 4) .{ .context = h, .send = imeTerminal } else null;
    h.ime.deliver(ix, filter, action, bytes, .{ .utf16 = .{ .start = start, .len = len } }, .{});
    return action != 1 or h.ime.active(ix);
}

export fn ebgpu_ime_caret(h: *Host, rect: *[4]f64) bool {
    if (ebgpu_ime_focus(h) == 0) return false;
    const bounds = h.ui.ix.caretBounds(h.ui.doc.focused) orelse return false;
    rect.* = .{ bounds.x, bounds.y, bounds.w, bounds.h };
    return true;
}

export fn ebgpu_key(h: *Host, named: [*:0]const u8, value: [*:0]const u8, flags: u32) void {
    if (h.failed) return;
    const ix = &h.ui.ix;
    const mods: eb.events.Modifiers = .{ .shift = flags & 1 != 0, .ctrl = flags & 2 != 0, .alt = flags & 4 != 0, .meta = flags & 8 != 0, .mac_shortcuts = true };
    const key = std.mem.span(named);
    if (@hasDecl(App, "key") and h.application.key(key, std.mem.span(value), flags)) return;
    if (key.len > 0) {
        ix.keyDown(key, mods);
        ix.keyUp(key, mods);
    } else if (value[0] != 0) {
        ix.textInput(std.mem.span(value));
    }
}
