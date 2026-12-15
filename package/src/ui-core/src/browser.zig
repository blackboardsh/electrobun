// One isolated instance per surface. Its memory is reclaimed on relaunch.
const std = @import("std");
const Ui = @import("ui.zig").Ui;
const Portable = @import("text/portable.zig").PortableBackend;
const tpl = @import("template.zig");
const rx = @import("reactive.zig");
const cpu = @import("render/cpu.zig");
const a = std.heap.wasm_allocator;
var ui: *Ui = undefined;
var rt: rx.Runtime = undefined;
var scope: rx.ScopeId = undefined;
var mounter: tpl.Mounter = undefined;
var gpu: @import("render/gpu.zig").Renderer = undefined;
var renderer: cpu.Renderer = undefined;
var image: ?cpu.Image = null;

extern "surface" fn dispatch(id: u32) void;
fn emit(ctx: ?*anyopaque, _: *rx.Runtime, _: rx.ScopeId, _: ?*anyopaque) void {
    dispatch(@intFromPtr(ctx));
}
export fn alloc(len: usize) ?[*]u8 {
    return (a.alloc(u8, len) catch return null).ptr;
}
export fn init(font: [*]const u8, len: usize) bool {
    const fonts = Portable.create(a, .{ .system_fonts = false }) catch return false;
    const face: *Portable = @ptrCast(@alignCast(fonts.ptr));
    face.addBorrowed(font[0..len]) catch return false;
    ui = Ui.create(a, .{ .fonts = fonts }) catch return false;
    rt = rx.Runtime.init(a);
    scope = rt.scope(0) catch return false;
    mounter = .{ .gpa = a, .ui = ui, .rt = &rt };
    gpu = .initBrowser(a, fonts);
    renderer = cpu.Renderer.init(a, fonts);
    renderer.store = &ui.images;
    return true;
}
export fn handler(p: [*]const u8, len: usize, id: u32) bool {
    rt.defineHandler(scope, p[0..len], .{ .func = emit, .ctx = @ptrFromInt(id) }) catch return false;
    return true;
}
// Consume the temporary UTF-8 copy. Reactive values own their strings.
export fn textValue(p: [*]u8, len: usize, v: [*]u8, n: usize) u32 {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(v[0..@max(1, n)]);
    const id = rt.defineValue(scope, p[0..len], .{ .string = v[0..n] }) catch return 0;
    rt.flush();
    return id;
}
export fn number(p: [*]const u8, len: usize, v: f64) u32 {
    return rt.defineValue(scope, p[0..len], .{ .number = v }) catch 0;
}
export fn set(id: u32, v: f64) void {
    rt.set(id, .{ .number = v }) catch return;
    rt.flush();
}
export fn setTransparent(enabled: bool) void {
    ui.transparent = enabled;
}
export fn mount(p: [*]const u8, len: usize, css: [*]const u8, n: usize) bool {
    const body = @import("html.zig").ensureBody(ui.doc) catch return false;
    ui.addCss(css[0..n]) catch return false;
    const template = tpl.compile(a, p[0..len], null) catch return false;
    _ = mounter.mount(template, scope, body, 0) catch return false;
    rt.flush();
    return true;
}
export fn input(kind: u32, x: f32, y: f32) void {
    switch (kind) {
        0 => ui.ix.pointerMove(x, y, .{}),
        1 => ui.ix.pointerDown(x, y, 0, .{}),
        2 => ui.ix.pointerUp(x, y, 0, .{}),
        3 => ui.ix.pointerLeaveWindow(),
        4 => ui.ix.focusNext(x != 0),
        5 => ui.ix.keyDown("Enter", .{}),
        6 => ui.ix.keyUp("Enter", .{}),
        else => ui.ix.blur(),
    }
    rt.flush();
}
export fn frame(w: u32, h: u32, scale: f32) ?[*]u8 {
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    _ = ui.update() catch return null;
    if (image) |*old| if (old.w != w or old.h != h) {
        old.deinit(a);
        image = null;
    };
    if (image == null) image = cpu.Image.init(a, w, h) catch return null;
    renderer.render(&ui.dl, &image.?, scale) catch return null;
    return image.?.px.ptr;
}

var primitives: []const u8 = &.{};
export fn draw(w: u32, h: u32, scale: f32) usize {
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    _ = ui.update() catch return 0;
    primitives = gpu.browserFrame(&ui.dl, w, h, scale) catch return 0;
    return primitives.len;
}
export fn data() [*]const u8 {
    return primitives.ptr;
}

// Reader pages use inert HTML, never the reactive template compiler.
// The host owns the URL table and supplies only numeric link handles.
export fn document(p: [*]const u8, len: usize, css: [*]const u8, n: usize) bool {
    ui.addCss(css[0..n]) catch return false;
    ui.setHtml(p[0..len]) catch return false;
    return true;
}
export fn linkAt(x: f32, y: f32) u32 {
    var id = ui.ix.hitTest(x, y);
    while (id != @import("dom.zig").null_id) : (id = ui.doc.node(id).parent) {
        if (ui.doc.getAttribute(id, "data-link")) |value| {
            return std.fmt.parseInt(u32, value, 10) catch 0;
        }
    }
    return 0;
}
export fn scroll(dy: f32) void {
    _ = ui.ix.scrollBy(ui.doc.documentElement(), 0, dy);
}

// The host composites child surfaces using the same content origin as desktop.
var bounds: [4]f32 = undefined;
export fn findView(p: [*]const u8, len: usize) u32 {
    const id = @import("style.zig").querySelector(ui.doc, ui.doc.root, p[0..len]) catch return 0;
    return if (id == @import("dom.zig").null_id) 0 else id;
}
export fn viewBounds(id: u32) ?*[4]f32 {
    const origin = ui.ix.contentOrigin(id) orelse return null;
    const box = @import("layout.zig").boxOfNode(ui.doc.node(id)) orelse return null;
    const content = box.contentBox();
    bounds = .{ origin[0], origin[1], content.w, content.h };
    return &bounds;
}
export fn viewSource(id: u32, out: [*]u8, capacity: usize) usize {
    const src = ui.doc.getAttribute(id, "src") orelse return 0;
    if (src.len > capacity) return 0;
    @memcpy(out[0..src.len], src);
    return src.len;
}

export fn fieldValue(p: [*]u8, len: usize, out: [*]u8, capacity: usize) usize {
    defer a.free(p[0..@max(1, len)]);
    const id = ui.doc.elementById(p[0..len]);
    if (id == 0) return 0;
    const bytes = ui.ix.value(id);
    if (bytes.len > capacity) return 0;
    @memcpy(out[0..bytes.len], bytes);
    return bytes.len;
}
export fn setField(p: [*]u8, len: usize, v: [*]u8, n: usize) void {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(v[0..@max(1, n)]);
    const id = ui.doc.elementById(p[0..len]);
    if (id != 0) ui.ix.setValue(id, v[0..n]) catch return;
}
export fn editKey(p: [*]u8, len: usize, shift: bool, primary: bool, printable: bool) bool {
    defer a.free(p[0..@max(1, len)]);
    const id = ui.doc.focused;
    if (id == 0) return false;
    const tag = ui.doc.tagName(id);
    if (!std.mem.eql(u8, tag, "input") and !std.mem.eql(u8, tag, "textarea")) return false;
    if (printable) {
        ui.ix.textInput(p[0..len]);
    } else {
        ui.ix.keyDown(p[0..len], .{ .shift = shift, .ctrl = primary });
        ui.ix.keyUp(p[0..len], .{ .shift = shift, .ctrl = primary });
    }
    return true;
}
