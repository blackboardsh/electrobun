// Trusted surfaces can share fonts and renderer caches while retaining independent documents.
const std = @import("std");
const Ui = @import("ui.zig").Ui;
const Portable = @import("text/portable.zig").PortableBackend;
const tpl = @import("template.zig");
const rx = @import("reactive.zig");
const cpu = @import("render/cpu.zig");
const a = std.heap.wasm_allocator;
const patch = @import("patch.zig");
const events = @import("events.zig");
const Document = struct {
    ui: *Ui,
    touch_last: ?[2]f32 = null,
    patches: patch.Tree = .{},
    patch_observations: std.ArrayList(i32) = .empty,
    rt: rx.Runtime,
    scope: rx.ScopeId = undefined,
    mounter: tpl.Mounter = undefined,
    mounts: std.ArrayList(struct { template: *tpl.Template, instance: *tpl.Instance }) = .empty,
    semantic: ax.Cache = .{},
    semantic_dirty: bool = true,
    clipboard: []const u8 = "",
    link_scratch: std.heap.ArenaAllocator = .init(a),

    fn create() !*Document {
        const doc = try a.create(Document);
        errdefer a.destroy(doc);
        doc.* = .{ .ui = try Ui.create(a, .{ .fonts = gpu.fonts }), .rt = rx.Runtime.init(a) };
        errdefer doc.ui.destroy();
        errdefer doc.rt.deinit();
        doc.scope = try doc.rt.scope(0);
        doc.mounter = .{ .gpa = a, .ui = doc.ui, .rt = &doc.rt };
        return doc;
    }

    fn destroy(doc: *Document) void {
        doc.patches.deinit(doc.ui);
        doc.patch_observations.deinit(a);
        for (doc.mounts.items) |entry| {
            entry.instance.destroy();
            entry.template.destroy();
        }
        doc.mounts.deinit(a);
        doc.semantic.deinit(a);
        a.free(doc.clipboard);
        doc.link_scratch.deinit();
        doc.rt.deinit();
        doc.ui.destroy();
        a.destroy(doc);
    }
};

var default_document: *Document = undefined;
var active: *Document = undefined;
var documents: std.AutoHashMapUnmanaged(usize, *Document) = .empty;
var next_handle: usize = 1;
var ui: *Ui = undefined;
var gpu: @import("render/gpu.zig").Renderer = undefined;
var renderer: cpu.Renderer = undefined;
var image: ?cpu.Image = null;
var cache = @import("render/damage.zig").Cache{ .arena = .init(a) };
var pixels_valid = false;
// Only drawFullCanvas may reuse a previously submitted GPU frame. CPU
// rendering, changing documents or replacing resources revokes it.
const Canvas = struct { w: u32, h: u32, scale: f32, image_limit: u32, layer_limit: u32, backdrop: bool };
var last_canvas: ?Canvas = null;
var dirty_pixels: [4]u32 = .{ 0, 0, 0, 0 };
export fn frameDamage() *const [4]u32 {
    return &dirty_pixels;
}
// Device pixels, borrowed until the next frame or document switch. Older
// clients still read the enclosing rectangle through frameDamage().
export fn frameDamageCount() u32 {
    if (!pixels_valid or dirty_pixels[2] == 0 or dirty_pixels[3] == 0) return 0;
    return @intCast(cache.rects().len);
}
export fn frameDamageRects() ?[*]const [4]u32 {
    if (frameDamageCount() == 0) return null;
    return cache.rects().ptr;
}
fn invalidatePixels() void {
    last_canvas = null;
    cache.invalidate();
    pixels_valid = false;
}

extern "surface" fn dispatch(id: u32) void;
extern "surface" fn systemGlyph(text: [*]const u8, len: usize, size: f32, flags: u32, subpixel: f32, box: ?*[4]i32, pixels: ?[*]u8) f32;

// Only the trusted browser adapter opts in, after initialization. Headless
// and test hosts keep the embedded-font path.
export fn enableSystemGlyphs() void {
    last_canvas = null;
    const backend: *Portable = @ptrCast(@alignCast(gpu.fonts.ptr));
    backend.opts.platform_glyphs = systemGlyph;
}

fn emit(ctx: ?*anyopaque, _: *rx.Runtime, _: rx.ScopeId, raw: ?*anyopaque) void {
    if (raw) |args| {
        const call: *tpl.CallArgs = @ptrCast(@alignCast(args));
        if (call.event) |event| {
            if (event.type == .contextmenu) event.preventDefault();
            // The template and patch paths share the same tree event adapter.
            if (patch.treeControl(ui, event) != null)
                return emitPatch(active, @intCast(@intFromPtr(ctx)), @tagName(event.type), event);
        }
    }
    const saved_tree = tree_info;
    tree_info = null;
    defer tree_info = saved_tree;
    dispatch(@intFromPtr(ctx));
}
export fn alloc(len: usize) ?[*]u8 {
    return (a.alloc(u8, len) catch return null).ptr;
}
export fn init(font: [*]const u8, len: usize) bool {
    const fonts = Portable.create(a, .{ .system_fonts = false }) catch return false;
    const face: *Portable = @ptrCast(@alignCast(fonts.ptr));
    face.addBorrowed(font[0..len]) catch return false;
    gpu = .initBrowser(a, fonts);
    renderer = cpu.Renderer.init(a, fonts);
    default_document = Document.create() catch return false;
    useDocument(0);
    return true;
}

// Handle zero selects the original document created by init.
export fn newDocument() usize {
    if (next_handle == 0) return 0;
    const doc = Document.create() catch return 0;
    const handle = next_handle;
    documents.put(a, handle, doc) catch {
        doc.destroy();
        return 0;
    };
    next_handle +%= 1;
    useDocument(handle);
    return handle;
}
export fn useDocument(handle: usize) void {
    active = if (handle == 0) default_document else documents.get(handle) orelse return;
    invalidatePixels();
    ui = active.ui;
    renderer.store = &ui.images;
}
export fn dropDocument(handle: usize) void {
    if (patch_event != null) return;
    const entry = documents.fetchRemove(handle) orelse return;
    if (active == entry.value) useDocument(0);
    entry.value.destroy();
}
export fn handler(p: [*]const u8, len: usize, id: u32) bool {
    defer a.free(p[0..@max(1, len)]);
    active.rt.defineHandler(active.scope, p[0..len], .{ .func = emit, .ctx = @ptrFromInt(id) }) catch return false;
    return true;
}
// Consume the temporary UTF-8 copy. Reactive values own their strings.
export fn textValue(p: [*]u8, len: usize, v: [*]u8, n: usize) u32 {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(v[0..@max(1, n)]);
    const id = active.rt.defineValue(active.scope, p[0..len], .{ .string = v[0..n] }) catch return 0;
    active.rt.flush();
    return id;
}
export fn number(p: [*]const u8, len: usize, v: f64) u32 {
    defer a.free(p[0..@max(1, len)]);
    return active.rt.defineValue(active.scope, p[0..len], .{ .number = v }) catch 0;
}
export fn set(id: u32, v: f64) void {
    active.rt.set(id, .{ .number = v }) catch return;
    active.rt.flush();
}
export fn setTransparent(enabled: bool) void {
    ui.setTransparent(enabled);
}
export fn mount(p: [*]const u8, len: usize, css: [*]const u8, n: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(css[0..@max(1, n)]);
    const body = @import("html.zig").ensureBody(ui.doc) catch return false;
    ui.addCss(css[0..n]) catch return false;
    active.mounts.ensureUnusedCapacity(a, 1) catch return false;
    const template = tpl.compile(a, p[0..len], null) catch return false;
    const instance = active.mounter.mount(template, active.scope, body, 0) catch {
        template.destroy();
        return false;
    };
    active.mounts.appendAssumeCapacity(.{ .template = template, .instance = instance });
    active.rt.flush();
    return true;
}
// ASCII CSS keywords with a stable pointer per shape. No allocations
// or per-frame string conversion on the pointer path.
export fn cursorName() [*:0]const u8 {
    return switch (ui.ix.cursor) {
        inline else => |c| comptime blk: {
            const raw = @tagName(c);
            var name: [raw.len:0]u8 = undefined;
            @memcpy(&name, raw);
            for (&name) |*ch| if (ch.* == '_') {
                ch.* = '-';
            };
            const css = name;
            break :blk &css;
        },
    };
}
export fn hitTest(x: f32, y: f32) u32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return 0;
    const id = ui.ix.hitTest(x, y);
    return if (id == @import("dom.zig").null_id) 0 else id;
}
// Let Escape reach the engine before a host shortcut or terminal consumes it.
export fn hasInternalDrag() bool {
    return ui.ix.hasInternalDrag() or ui.ix.hasPointerCapture() or ui.ix.hasScrollbarDrag();
}
export fn canDragText() bool {
    return ui.ix.canDragText();
}
export fn startTextDrag() bool {
    const started = ui.ix.startTextDrag();
    active.rt.flush();
    return started;
}
export fn acceptsInternalDrop() bool {
    return ui.ix.internal_drag.accepted;
}
export fn contextMenuAt(x: f32, y: f32) bool {
    var event = @import("events.zig").Event{ .type = .contextmenu, .target = ui.ix.hitTest(x, y), .x = x, .y = y, .button = 2 };
    // Outside a buttons capture the canvas forwards secondary presses
    // through contextmenu alone.
    if (ui.ix.buttons == 0) ui.ix.notifyOutside(.pointerdownoutside, &event);
    const handled = !ui.ix.dispatch(&event);
    active.rt.flush();
    return handled;
}
// Dispatch every move (including captured drags). Only skip scheduling
// a host paint if this move left the retained document clean.
export fn movePointer(x: f32, y: f32, shift: bool, ctrl: bool, alt: bool, meta: bool, seconds: f64) bool {
    const before = ui.doc.hovered;
    pointerInput(0, x, y, shift, ctrl, alt, meta, seconds);
    return before != ui.doc.hovered or ui.ix.buttons != 0 or ui.doc.needs_paint or
        ui.doc.sheets_dirty;
}
export fn pointerInput(kind: u32, x: f32, y: f32, shift: bool, ctrl: bool, alt: bool, meta: bool, seconds: f64) void {
    if (std.math.isFinite(seconds)) ui.ix.now = seconds;
    const mods: @import("events.zig").Modifiers = .{ .shift = shift, .ctrl = ctrl, .alt = alt, .meta = meta };
    switch (kind) {
        0 => ui.ix.pointerMove(x, y, mods),
        1 => ui.ix.pointerDown(x, y, 0, mods),
        2 => ui.ix.pointerUp(x, y, 0, mods),
        3 => ui.ix.pointerLeaveWindow(),
        4 => {
            ui.ix.pull.finish(&ui.ix, false);
            ui.ix.cancelPress(0);
            ui.ix.pointerLeaveWindow();
        },
        else => return,
    }
    active.rt.flush();
}

// The host wakes once per armed contact. Return -1 when idle, 0 when
// consumed, or the remaining delay in case the wake came early.
export fn touchHold(seconds: f64, cancel: bool) i32 {
    const ix = &ui.ix;
    if (ix.hold.target == 0) return -1;
    if (cancel or !std.math.isFinite(seconds)) {
        ix.hold.cancel(ix);
    } else if (!ix.hold.advance(ix, seconds)) {
        return @intCast(ix.hold.delay(seconds) orelse return -1);
    }
    active.rt.flush();
    return 0;
}

// Direct touches have a single owner. Mouse and pen use pointerInput.
export fn touchInput(kind: u32, x: f32, y: f32, shift: bool, ctrl: bool, alt: bool, meta: bool, seconds: f64) void {
    const ix = &ui.ix;
    if (kind == 1) {
        pointerInput(kind, x, y, shift, ctrl, alt, meta, seconds);
        active.touch_last = null;
        _ = ix.pull.watch(ix, x, y);
        _ = ix.hold.arm(ix, ix.now);
        return;
    }
    if (ix.hold.consumed and (kind == 0 or kind == 2)) {
        if (kind == 2) {
            ix.pointerLeaveWindow();
            active.rt.flush();
        }
        return;
    }
    if (ix.pull.id != 0 and (kind == 0 or kind == 2)) {
        const dx = x - ix.pull.x;
        const dy = y - ix.pull.y;
        if (active.touch_last == null and dx * dx + dy * dy < 8 * 8) {
            if (kind == 0) return;
            ix.pull.finish(ix, false);
        } else {
            if (active.touch_last == null) {
                ix.cancelPress(0);
                ix.pointerLeaveWindow();
            }
            const last = active.touch_last orelse .{ ix.pull.x, ix.pull.y };
            if (!ix.pull.move(ix, x, y))
                _ = ix.continueScroll(ix.pull.id, ix.pull.x, ix.pull.y, last[0] - x, last[1] - y);
            active.touch_last = .{ x, y };
            if (kind == 2) ix.pull.finish(ix, true);
            active.rt.flush();
            return;
        }
    }
    if (ix.hold.target != 0 and (kind == 0 or kind == 2)) {
        if (ix.hold.moved(x, y)) {
            ix.hold.cancel(ix);
            active.rt.flush();
            return;
        }
        if (kind == 2 and touchHold(seconds, false) == 0) return;
    }
    pointerInput(kind, x, y, shift, ctrl, alt, meta, seconds);
}

// Mouse Pointer Events report the first press and last release as down/up.
// Other changes in the chord arrive as moves with an updated buttons mask.
// Return 0 for the normal canvas path, 1 for observed middle input, 2 when
// its default was prevented, and 3 for a surface owning the entire chord.
export fn mouseButtonsInput(kind: u32, x: f32, y: f32, button: u32, held: u32, shift: bool, ctrl: bool, alt: bool, meta: bool, seconds: f64) u32 {
    const ix = &ui.ix;
    const mods: events.Modifiers = .{ .shift = shift, .ctrl = ctrl, .alt = alt, .meta = meta };
    if (std.math.isFinite(seconds)) ix.now = seconds;
    if (kind == 1) {
        if (button > 4 or ix.buttons != 0) return 0;
        const chord = ix.capturesButtonsAt(x, y);
        if (!chord and button != 1) return 0;
        const prevented = ix.pointerDownHandled(x, y, @intCast(button), mods);
        active.rt.flush();
        return if (chord) 3 else if (prevented) 2 else 1;
    }
    // Escape, removal or a new layout may already have cancelled the
    // gesture. Never start a fresh press from a late browser move.
    if (!ix.capture_buttons and ix.buttons & events.buttonMask(1) == 0) return 0;
    defer active.rt.flush();
    if (kind == 4) {
        ix.cancelPress(if (ix.capture_buttons) 0 else 1);
        ix.pointerLeaveWindow();
    } else if (kind == 3) {
        ix.pointerLeaveWindow();
    } else if (kind == 0 or kind == 2) {
        // WebKit can emit an intermediate pointerup with buttons still held.
        const next: u8 = @intCast(held & 31);
        if (!ix.capture_buttons) {
            if (next & events.buttonMask(1) == 0) ix.pointerUp(x, y, 1, mods) else ix.pointerMove(x, y, mods);
        } else if (next == ix.buttons) {
            ix.pointerMove(x, y, mods);
        } else {
            // Apply new presses first, keeping capture if moves coalesced.
            for ([_]bool{ true, false }) |down| {
                for (0..5) |i| {
                    if (!ix.capture_buttons) return 0;
                    const b: u8 = @intCast(i);
                    const bit = events.buttonMask(b);
                    if ((next ^ ix.buttons) & bit == 0 or (next & bit != 0) != down) continue;
                    if (down) ix.pointerDown(x, y, b, mods) else ix.pointerUp(x, y, b, mods);
                }
            }
        }
    }
    return 0;
}

export fn input(kind: u32, x: f32, y: f32) void {
    switch (kind) {
        0...3 => return pointerInput(kind, x, y, false, false, false, false, ui.ix.now),
        4 => ui.ix.keyDown("Tab", .{ .shift = x != 0 }),
        5 => ui.ix.keyDown("Enter", .{}),
        6 => ui.ix.keyUp("Enter", .{}),
        7 => {
            ui.ix.pull.finish(&ui.ix, false);
            ui.ix.windowBlur();
        },
        8 => ui.ix.keyDown(" ", .{}),
        9 => ui.ix.keyUp(" ", .{}),
        else => ui.ix.blur(),
    }
    active.rt.flush();
}
export fn frame(w: u32, h: u32, scale: f32) ?[*]u8 {
    last_canvas = null;
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    const changed = ui.update() catch return null;
    if (changed and !ui.composite_only) active.semantic_dirty = true;
    if (image) |*old| if (old.w != w or old.h != h) {
        invalidatePixels();
        old.deinit(a);
        image = null;
    };
    // The first render after allocating a target always clears it in full.
    if (image == null) image = cpu.Image.initUninitialized(a, w, h) catch return null;
    dirty_pixels = .{ 0, 0, 0, 0 };
    if (!changed and pixels_valid and cache.scale == scale) return image.?.px.ptr;
    pixels_valid = false;
    dirty_pixels = cache.render(&renderer, &ui.dl, &image.?, scale) catch return null;
    pixels_valid = true;
    return image.?.px.ptr;
}

var primitives: []const u8 = &.{};
// The host dropped its textures. Forget their glyph coordinates too, so
// the next frame uploads every referenced glyph into the new atlases.
// Keep layout, focus, field contents, undo and scroll in the same instance.
export fn suspendRenderer() void {
    invalidatePixels();
    if (image) |*old| old.deinit(a);
    image = null;
    dirty_pixels = .{ 0, 0, 0, 0 };
    // Return damage snapshots, glyph bitmaps and shadow masks to the
    // allocator too. The host has discarded both canvas backing stores.
    cache.deinit();
    cache = .{ .arena = .init(a) };
    renderer.deinit();
    renderer = .init(a, gpu.fonts);
    renderer.store = &ui.images;
    primitives = &.{};
    const fonts = gpu.fonts;
    gpu.deinitSinglePass();
    gpu = .initBrowser(a, fonts);
}

export fn draw(w: u32, h: u32, scale: f32) usize {
    return drawFrame(w, h, scale, false);
}
fn drawFrame(w: u32, h: u32, scale: f32, reuse: bool) usize {
    last_canvas = null;
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    if (ui.update() catch return 0) {
        if (!ui.composite_only) active.semantic_dirty = true;
        pixels_valid = false;
        // Reuse is restricted to an unchanged standalone target that the
        // host successfully presented. Other paints rebuild the GPU batch.
        if (reuse and ui.composite_only) {
            if (gpu.recomposeGradients(&ui.dl)) |bytes| {
                primitives = bytes;
                return primitives.len;
            }
        }
    } else if (reuse) return std.math.maxInt(usize);
    primitives = gpu.browserFrame(&ui.dl, w, h, scale) catch return 0;
    // A temporary software fallback must not pin an extra RGBA snapshot
    // for the rest of a hardware-accelerated session.
    if (cache.underlay != null) invalidatePixels();
    return primitives.len;
}
// The image records and pixel addresses are valid until the next UI update.
export fn drawImages(w: u32, h: u32, scale: f32, max_dimension: u32) usize {
    return drawWithImages(w, h, scale, max_dimension, false);
}
fn drawWithImages(w: u32, h: u32, scale: f32, max_dimension: u32, reuse: bool) usize {
    gpu.store = &ui.images;
    gpu.image_limit = max_dimension;
    defer {
        gpu.store = null;
        gpu.image_limit = 0;
    }
    return drawFrame(w, h, scale, reuse);
}

// -1 in JS means keep the visible canvas. Zero still requests CPU fallback.
// A host may opt in only after submitting the last successful full draw.
export fn drawFullCanvas(w: u32, h: u32, scale: f32, max_dimension: u32, max_layers: u32, backdrop: bool, reuse: bool) usize {
    gpu.layer_limit = max_layers;
    gpu.allow_backdrop = backdrop;
    gpu.full_canvas = true;
    defer {
        gpu.full_canvas = false;
        gpu.layer_limit = 0;
        gpu.allow_backdrop = false;
    }
    const target = Canvas{ .w = w, .h = h, .scale = scale, .image_limit = max_dimension, .layer_limit = max_layers, .backdrop = backdrop };
    const same = reuse and last_canvas != null and std.meta.eql(last_canvas.?, target);
    const n = drawWithImages(w, h, scale, max_dimension, same);
    if (n != 0 and active == default_document and documents.count() == 0) last_canvas = target;
    return n;
}
export fn drawLayers(w: u32, h: u32, scale: f32, max_dimension: u32, max_layers: u32) usize {
    gpu.layer_limit = max_layers;
    defer gpu.layer_limit = 0;
    return drawImages(w, h, scale, max_dimension);
}
// Extended layers require a presenter that can blur the current target.
// Legacy hosts calling drawLayers still fall back to the software renderer.
export fn drawEffects(w: u32, h: u32, scale: f32, max_dimension: u32, max_layers: u32) usize {
    gpu.allow_backdrop = true;
    defer gpu.allow_backdrop = false;
    return drawLayers(w, h, scale, max_dimension, max_layers);
}
export fn layerCommands() [*]const [2]u32 {
    return gpu.layer_commands.items.ptr;
}
export fn layerCount() usize {
    return gpu.layer_commands.items.len;
}
export fn imageDraws() [*]const [6]u32 {
    return gpu.image_draws.items.ptr;
}
export fn imageCount() usize {
    return gpu.image_draws.items.len;
}
export fn data() [*]const u8 {
    return primitives.ptr;
}

// Reader pages use inert HTML, never the reactive template compiler.
// The host owns the URL table and supplies only numeric link handles.
export fn document(p: [*]const u8, len: usize, css: [*]const u8, n: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(css[0..@max(1, n)]);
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
// IDs are opaque strings. Workspace IDs can contain punctuation, including
// CSS pseudo-class separators, and must never be interpreted as selectors.
export fn findViewById(p: [*]const u8, len: usize) u32 {
    defer a.free(p[0..@max(1, len)]);
    if (len == 0) return 0;
    return ui.doc.elementById(p[0..len]);
}
export fn findView(p: [*]const u8, len: usize) u32 {
    defer a.free(p[0..@max(1, len)]);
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
// Visible, axis-aligned parts of an embedded host view in CSS pixels.
// Subtract later hit regions so a sibling popup or splitter remains usable
// even though the embed must be composited above the GPU canvas. Return
// nothing for a detached/hidden view or excessively fragmented mask.
const Rect = @import("geom.zig").Rect;
var overlay_rects: [128]Rect = undefined;
export fn overlayRects(id: u32) ?*const [128]Rect {
    return visibleRects(id, 0);
}
// For an inert host surface behind a translucent backdrop. Ignore just
// that backdrop's own hit box, never the popup or its interactive children.
export fn overlayRectsBehind(id: u32, backdrop: u32) ?*const [128]Rect {
    if (backdrop == 0 or ui.doc.get(backdrop) == null) return null;
    return visibleRects(id, backdrop);
}
fn visibleRects(id: u32, backdrop: u32) ?*const [128]Rect {
    if (ui.doc.get(id) == null) return null;
    const hits = ui.dl.hits.items;
    var i = hits.len;
    var count: usize = 0;
    while (i > 0) {
        i -= 1;
        const hit = hits[i];
        if (hit.node != id or hit.text) continue;
        const transform = hit.inv.invert() orelse return null;
        const visible = transform.boundsOf(hit.rect.intersect(hit.clip));
        if (visible.isEmpty()) return null;
        overlay_rects[1] = visible;
        count = 1;
        break;
    }
    if (count == 0) return null;
    for (hits[i + 1 ..]) |hit| {
        if (hit.node == backdrop or ui.doc.get(hit.node) == null or ui.doc.isInclusiveAncestor(id, hit.node)) continue;
        const transform = hit.inv.invert() orelse continue;
        var rect = hit.rect;
        // A solid popover shadow beyond its hit box must remain above the
        // blurred host element as well.
        if (backdrop != 0 and !hit.text) for (@import("style.zig").of(ui.doc, hit.node).box_shadow) |sh| {
            if (!sh.inset and sh.blur == 0 and sh.color.a != 0)
                rect = rect.unite(hit.rect.outset(sh.spread).translate(sh.x, sh.y));
        };
        const cover = transform.boundsOf(rect.intersect(hit.clip));
        var j = count;
        while (j > 0) : (j -= 1) {
            const old = overlay_rects[j];
            const cut = old.intersect(cover);
            if (cut.isEmpty()) continue;
            overlay_rects[j] = overlay_rects[count];
            count -= 1;
            for ([_]Rect{
                .{ .x = old.x, .y = old.y, .w = old.w, .h = cut.y - old.y },
                .{ .x = old.x, .y = cut.bottom(), .w = old.w, .h = old.bottom() - cut.bottom() },
                .{ .x = old.x, .y = cut.y, .w = cut.x - old.x, .h = cut.h },
                .{ .x = cut.right(), .y = cut.y, .w = old.right() - cut.right(), .h = cut.h },
            }) |part| {
                if (part.isEmpty()) continue;
                if (count + 1 >= overlay_rects.len) return null;
                count += 1;
                overlay_rects[count] = part;
            }
        }
        if (count == 0) return null;
    }
    // First f32 is the length. Each subsequent record is x,y,width,height.
    overlay_rects[0] = .{ .x = @floatFromInt(count) };
    return &overlay_rects;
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
// Only expose the focused document's selection. The JS adapter copies it
// synchronously before returning to the event loop.
var selection_info: [2]u32 = undefined;
export fn clearSelectionBytes() void {
    a.free(active.clipboard);
    active.clipboard = "";
}
// Separate fallback so non-clipboard consumers still see an empty range.
export fn clipboardLines() ?*[2]u32 {
    clearSelectionBytes();
    active.clipboard = ui.ix.clipboardLines(ui.doc.focused, a) catch return null;
    if (active.clipboard.len == 0) return null;
    selection_info = .{ @intFromPtr(active.clipboard.ptr), @intCast(active.clipboard.len) };
    return &selection_info;
}
export fn selectionBytes() ?*[2]u32 {
    clearSelectionBytes();
    active.clipboard = ui.ix.copySelectionBytes(ui.doc.focused, a) catch return null;
    if (active.clipboard.len == 0) return null;
    selection_info = .{ @intFromPtr(active.clipboard.ptr), @intCast(active.clipboard.len) };
    return &selection_info;
}
export fn pasteText(p: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    const id = ui.doc.focused;
    if (ui.doc.get(id) == null or !@import("layout.zig").isTextInput(ui.doc, id)) return false;
    ui.ix.pasteText(p[0..len]);
    active.rt.flush();
    return true;
}
export fn setSelectionRange(id: u32, anchor: u32, caret: u32) bool {
    return ui.ix.setSelectionRange(id, anchor, caret);
}

export fn revealEditorRange(id: u32, anchor: u32, caret: u32) bool {
    const ok = ui.ix.revealEditorRange(id, anchor, caret);
    active.rt.flush();
    return ok;
}

export fn editorSelectionCount(id: u32) u32 {
    if (ui.doc.get(id) == null or !@import("layout.zig").isTextInput(ui.doc, id)) return 0;
    const edit = ui.ix.editState(id) catch return 0;
    return @intCast(edit.secondary.items.len + 1);
}

// UTF-8 byte offsets only. As with fieldInfo, copy the pair before calling
// again. Secondary ranges are stored in document order even for a reverse drag.
var editor_selection: [2]u32 = undefined;
export fn editorSelectionAt(id: u32, index: u32) ?*[2]u32 {
    if (textInputFlags(id) != 1) return null;
    const edit = ui.ix.editState(id) catch return null;
    if (index > edit.secondary.items.len) return null;
    if (index == 0) {
        editor_selection = .{ edit.anchor, edit.caret };
    } else {
        const r = edit.secondary.items[index - 1];
        editor_selection = if (r.reversed) .{ r.caret, r.anchor } else .{ r.anchor, r.caret };
    }
    return &editor_selection;
}

// Keep the original boolean ABI for independently cached browser hosts.
export fn editKey(p: [*]u8, len: usize, shift: bool, primary: bool, printable: bool, alt: bool, linux_shortcuts: bool, committed: bool) bool {
    return dispatchEditKey(p, len, .{ .shift = shift, .ctrl = primary, .alt = alt, .linux_shortcuts = linux_shortcuts }, printable, committed);
}

fn keyboardModifiers(bits: u32) events.Modifiers {
    return @bitCast(@as(u8, @truncate(bits & 63)));
}

export fn editKeyWithModifiers(p: [*]u8, len: usize, bits: u32, printable: bool, committed: bool) bool {
    return dispatchEditKey(p, len, keyboardModifiers(bits), printable, committed);
}

fn dispatchEditKey(p: [*]u8, len: usize, mods: events.Modifiers, printable: bool, committed: bool) bool {
    defer a.free(p[0..@max(1, len)]);
    if (!printable and ((hasInternalDrag() and std.mem.eql(u8, p[0..len], "Escape")) or modalKey(p[0..len], mods))) {
        ui.ix.keyDown(p[0..len], mods);
        active.rt.flush();
        return true;
    }
    const id = ui.doc.focused;
    if (id == 0) return false;
    if (!@import("layout.zig").isTextInput(ui.doc, id)) {
        if (printable or mods.primary()) return false;
        const key = p[0..len];
        if (!std.mem.startsWith(u8, key, "Arrow") and !std.mem.startsWith(u8, key, "Page") and
            !std.mem.eql(u8, key, "Home") and !std.mem.eql(u8, key, "End")) return false;
    }
    if (printable) {
        if (committed) ui.ix.committedText(p[0..len]) else ui.ix.textInput(p[0..len]);
    } else {
        ui.ix.keyDown(p[0..len], mods);
        ui.ix.keyUp(p[0..len], mods);
    }
    active.rt.flush();
    return true;
}

// Browser surfaces use the same semantic nodes and geometry as native hosts.
// Build on demand after layout. The host consumes bytes before sending input.
const ax = @import("a11y.zig");
export fn semantics() ?[*]const u8 {
    if (!active.semantic_dirty) return null;
    const changed = active.semantic.update(a, ui) catch return null;
    active.semantic_dirty = false;
    return if (changed) active.semantic.bytes.items.ptr else null;
}
export fn isPassword(id: u32) bool {
    return std.ascii.eqlIgnoreCase(ui.doc.getAttribute(id, "type") orelse "", "password");
}
export fn semanticAction(id: u32, action: u32, p: [*]u8, len: usize) void {
    defer if (len != 0) a.free(p[0..len]);
    const n = ui.doc.get(id) orelse return;
    if (n.kind != .element or n.hasAttr(ui.doc.atoms.disabled)) return;
    if (action > 4) return;
    ax.perform(ui, id, @fromBackingInt(@intCast(action)), p[0..len]);
    active.rt.flush();
    active.semantic_dirty = true;
}

// Trusted GPU UI hosts. These handles belong to this UI instance, never to
// guest WASM. Borrowed field data is valid until the next call into the UI.
export fn addFont(p: [*]u8, len: usize, data_: [*]u8, n: usize) bool {
    return addFontFace(p, len, data_, n, 400, false);
}
export fn addFontFace(p: [*]u8, len: usize, data_: [*]u8, n: usize, weight: f32, italic: bool) bool {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(data_[0..@max(1, n)]);
    if (len == 0 or n == 0 or !std.math.isFinite(weight) or weight < 1 or weight > 1000) return false;
    invalidatePixels();
    return ui.fonts.registerFont(p[0..len], data_[0..n], weight, italic);
}
export fn textByteAt(id: u32, x: f32, y: f32) i32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return -1;
    return @intCast(ui.ix.textByteAt(id, x, y) orelse return -1);
}
// Image metadata borrows the current editor buffer. All indices and ranges
// are in source order and UTF-8 bytes, independent of visual line wrapping.
export fn markdownImageCount(id: u32) usize {
    return ui.ix.markdownImages(id, null).len;
}
var markdown_image: [9]u32 = undefined;
export fn markdownImageInfo(id: u32, index: usize) ?*[9]u32 {
    const entries = ui.ix.markdownImages(id, null);
    if (index >= entries.len) return null;
    const item = entries[index];
    const src = item.source;
    markdown_image = .{
        src.start,                                                 src.end,
        if (src.alt.len == 0) 0 else @intFromPtr(src.alt.ptr),     @intCast(src.alt.len),
        if (src.title.len == 0) 0 else @intFromPtr(src.title.ptr), @intCast(src.title.len),
        if (src.url.len == 0) 0 else @intFromPtr(src.url.ptr),     @intCast(src.url.len),
        item.id,
    };
    return &markdown_image;
}
var markdown_image_bounds: [8]f32 = undefined;
export fn markdownImageBounds(id: u32, index: usize) ?*[8]f32 {
    const b = ui.ix.markdownImageBounds(id, index) orelse return null;
    markdown_image_bounds = .{ b.atom.x, b.atom.y, b.atom.w, b.atom.h, b.button.x, b.button.y, b.button.w, b.button.h };
    return &markdown_image_bounds;
}
export fn markdownImageAt(id: u32, x: f32, y: f32) usize {
    return (ui.ix.markdownImageAt(id, x, y) orelse return 0) + 1;
}
export fn setMarkdownImage(id: u32, index: usize, start: u32, end: u32, mode: u32, p: ?[*]u8, len: usize, occurrence: u32) bool {
    defer if (p) |ptr| a.free(ptr[0..@max(1, len)]);
    if (p == null and len != 0) return false;
    const value: @import("markdown_image.zig").Mode = switch (mode) {
        0 => .initial,
        1 => .loading,
        2 => .failed,
        3 => .loaded,
        4 => .blocked,
        else => return false,
    };
    return ui.setMarkdownImage(id, index, start, end, value, if (p) |ptr| ptr[0..len] else "", occurrence);
}
var text_mark_target: [2]u32 = undefined;
export fn textMarkAt(id: u32, x: f32, y: f32) ?*[2]u32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const tip = ui.ix.textMarkAt(id, x, y) orelse return null;
    text_mark_target = .{ @intFromPtr(tip.ptr), @intCast(tip.len) };
    return &text_mark_target;
}
var markdown_target: [2]u32 = undefined;
export fn markdownLinkAt(id: u32, x: f32, y: f32) ?*[2]u32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const href = ui.ix.markdownLinkAt(id, x, y) orelse return null;
    markdown_target = .{ @intFromPtr(href.ptr), @intCast(href.len) };
    return &markdown_target;
}
// A parsed link may be allocated even when there is no current layout.
// Keep the bytes valid until the host has copied the result.
export fn clearMarkdownCurrentLink() void {
    _ = active.link_scratch.reset(.free_all);
}
export fn markdownCurrentLink(id: u32) ?*[2]u32 {
    clearMarkdownCurrentLink();
    const href = ui.ix.markdownCurrentLink(id, active.link_scratch.allocator()) catch return null;
    if (href.len == 0) return null;
    markdown_target = .{ @intFromPtr(href.ptr), @intCast(href.len) };
    return &markdown_target;
}
export fn markdownSetLink(id: u32, p: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    const changed = ui.ix.markdownSetLink(id, p[0..len]);
    if (changed) active.rt.flush();
    return changed;
}
export fn markdownMode(id: u32, mode: u32) bool {
    const n = ui.doc.get(id) orelse return false;
    if (n.tag != ui.doc.atoms.textarea) return false;
    const value: []const u8 = switch (mode) {
        0 => "false",
        1 => "true",
        2 => "visual",
        else => return false,
    };
    ui.doc.setAttribute(id, "markdown", value) catch return false;
    ui.doc.markLayoutDirty(id);
    active.rt.flush();
    return true;
}
export fn markdownInTable(id: u32) bool {
    return ui.ix.markdownInTable(id);
}
export fn markdownCommand(id: u32, p: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    const changed = ui.ix.markdownCommand(id, p[0..len]);
    active.rt.flush();
    return changed;
}
export fn scrollTo(id: u32, x: f32, y: f32) bool {
    const changed = ui.ix.scrollTo(id, x, y);
    if (changed) active.rt.flush();
    return changed;
}
export fn wheelAt(x: f32, y: f32, dx: f32, dy: f32, shift: bool) void {
    ui.ix.wheel(x, y, dx, dy, .{ .shift = shift });
    active.rt.flush();
}
export fn focusedNode() u32 {
    return ui.doc.focused;
}
export fn focusNode(id: u32) void {
    if (id == 0) ui.ix.blur() else if (ui.doc.get(id) != null) ui.ix.focus(id, true);
    active.rt.flush();
}
// One allocation holds the UTF-8 key and straight RGBA8 payload.
export fn setImage(p: [*]u8, len: usize, key_len: usize, w: u32, h: u32) bool {
    defer a.free(p[0..@max(1, len)]);
    if (key_len == 0 or key_len >= len) return false;
    const pixels = p[key_len..len];
    if (pixels.len % 4 != 0 or @as(u64, w) * h != pixels.len / 4) return false;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const alpha: u16 = pixels[i + 3];
        if (alpha < 255) for (pixels[i..][0..3]) |*c| {
            c.* = @intCast((@as(u16, c.*) * alpha + 127) / 255);
        };
    }
    invalidatePixels();
    ui.images.setPixels(p[0..key_len], w, h, pixels) catch return false;
    return true;
}

export fn removeImage(p: [*]u8, len: usize) void {
    defer a.free(p[0..@max(1, len)]);
    invalidatePixels();
    ui.images.removePixels(p[0..len]);
}

// Changing a document palette must not recreate its input and undo state.
export fn bodyClass(p: [*]u8, len: usize) void {
    defer a.free(p[0..@max(1, len)]);
    const body = @import("html.zig").ensureBody(ui.doc) catch return;
    ui.doc.setAttribute(body, "class", p[0..len]) catch return;
    active.semantic_dirty = true;
}
export fn styleProperty(id: u32, p: [*]u8, len: usize, v: [*]u8, n: usize) void {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(v[0..@max(1, n)]);
    if (ui.doc.get(id) != null) ui.doc.setStyleProperty(id, p[0..len], v[0..n]) catch return;
}

// fieldInfo also describes lists and read-only views. Only let an enabled
// text control (1) or an explicit host terminal (4) open the browser IME.
// A private control (2) must never route its text to the host shortcut hook.
export fn textInputFlags(id: u32) u32 {
    const doc = ui.doc;
    const node = doc.get(id) orelse return 0;
    const layout = @import("layout.zig");
    if (!layout.isTextInput(doc, id)) return 0;
    const private: u32 = if (layout.isPassword(doc, id) or doc.getAttribute(id, "data-private") != null) 2 else 0;
    if (node.hasAttr(doc.atoms.disabled) or std.ascii.eqlIgnoreCase(doc.getAttribute(id, "aria-disabled") orelse "", "true")) return private;
    if (!node.hasAttr(doc.atoms.readonly)) return private | 1;
    if (private == 0 and node.tag == doc.atoms.textarea and std.mem.eql(u8, doc.getAttribute(id, "data-gpu-terminal") orelse "", "true")) return 4;
    return private;
}

// Keep the input/terminal/private flags stable for existing hosts.
export fn isMultilineText(id: u32) bool {
    const n = ui.doc.get(id) orelse return false;
    return n.tag == ui.doc.atoms.textarea;
}

// Text drops need the nearest insertion point, including empty rows and
// trailing whitespace. A glyph-only hit such as textByteAt would miss both.
export fn textDropOffset(id: u32, x: f32, y: f32) i32 {
    if (textInputFlags(id) != 1 or hasInternalDrag() or hitTest(x, y) != id) return -1;
    if (ui.doc.node(id).flags.layout_dirty) return -1;
    return @intCast(ui.ix.offsetAtPoint(id, x, y) orelse return -1);
}

// Candidate windows use CSS pixels, including nested scrolling and the
// mapping from UTF-8 value offsets to masked or visually formatted text.
var ime_rect: [4]f32 = undefined;
export fn imeRect() ?*const [4]f32 {
    const id = ui.doc.focused;
    const node = ui.doc.get(id) orelse return null;
    if (node.flags.layout_dirty or !@import("layout.zig").isTextInput(ui.doc, id)) return null;
    const caret = ui.ix.caretBounds(id) orelse return null;
    ime_rect = .{ caret.x, caret.y, caret.w, caret.h };
    return &ime_rect;
}

var field_info: [5]u32 = undefined;
export fn fieldInfo(id: u32) ?*[5]u32 {
    const node = ui.doc.get(id) orelse return null;
    const tag = ui.doc.tagName(id);
    if (std.mem.eql(u8, tag, "file-tree") or std.mem.eql(u8, tag, "virtual-list")) {
        const key = node.getAttr(ui.doc.atoms.value) orelse "";
        field_info = .{ @intFromPtr(key.ptr), @intCast(key.len), 0, 0, 0 };
        return &field_info;
    }
    if (!@import("layout.zig").isTextInput(ui.doc, id)) return null;
    const edit = ui.ix.editState(id) catch return null;
    field_info = .{ @intFromPtr(edit.text.items.ptr), @intCast(edit.text.items.len), edit.anchor, edit.caret, @intFromFloat(@max(0, node.scroll_y)) };
    return &field_info;
}
export fn codeLanguage(id: u32, p: [*]u8, n: usize) void {
    defer a.free(p[0..@max(1, n)]);
    if (ui.doc.get(id) != null) ui.doc.setAttribute(id, "data-language", p[0..n]) catch return;
}
export fn loadField(id: u32, p: [*]u8, n: usize) bool {
    defer a.free(p[0..@max(1, n)]);
    if (ui.doc.get(id) == null or !@import("layout.zig").isTextInput(ui.doc, id)) return false;
    ui.ix.setValue(id, p[0..n]) catch return false;
    ui.ix.resetEditor(id);
    return true;
}

export fn setEditorDiagnostics(id: u32, p: [*]u8, n: usize, raw: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, n)]);
    defer a.free(raw[0..@max(1, len)]);
    if (len % 12 != 0 or len > 4096 * 12) return false;
    const ranges = a.alloc(u32, len / 4) catch return false;
    defer a.free(ranges);
    for (ranges, 0..) |*v, i| v.* = std.mem.readInt(u32, raw[i * 4 ..][0..4], .little);
    ui.ix.setEditorDiagnostics(id, p[0..n], ranges) catch return false;
    return true;
}

// One owned allocation holds the expected UTF-8 document and the proposed
// insertion. The caret is an offset into the document portion, in bytes.
export fn setEditorSuggestion(id: u32, p: [*]u8, len: usize, split: usize, caret: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    if (split > len or caret > split) return false;
    ui.ix.setEditorSuggestion(id, p[0..split], caret, p[split..len]) catch return false;
    return true;
}
export fn clearEditorSuggestion(id: u32) void {
    ui.ix.clearEditorSuggestion(id);
}
export fn hasEditorSuggestion(id: u32) bool {
    return ui.ix.hasEditorSuggestion(id);
}
export fn acceptEditorSuggestion(id: u32, limit: usize) bool {
    const changed = ui.ix.acceptEditorSuggestion(id, limit) catch return false;
    if (changed) active.rt.flush();
    return changed;
}

export fn applyEditorCompletion(id: u32, p: [*]u8, n: usize, r: [*]u8, m: usize, caret: u32, limit: u32) bool {
    defer a.free(p[0..@max(n, 1)]);
    defer a.free(r[0..@max(m, 1)]);
    ui.ix.applyEditorCompletion(id, p[0..n], r[0..m], caret, limit) catch return false;
    active.rt.flush();
    return true;
}

export fn applyEditorFormat(id: u32, p: [*]u8, n: usize, r: [*]u8, m: usize, limit: u32) bool {
    defer a.free(p[0..@max(n, 1)]);
    defer a.free(r[0..@max(m, 1)]);
    ui.ix.applyEditorFormat(id, p[0..n], r[0..m], limit) catch return false;
    active.rt.flush();
    return true;
}

var editor_message: [80]u8 = undefined;
var editor_status: [2]u32 = undefined;
export fn editorCommand(id: u32, op: u32, p: [*]u8, n: usize, r: [*]u8, m: usize, exact: bool, limit: u32) *[2]u32 {
    defer a.free(p[0..@max(n, 1)]);
    defer a.free(r[0..@max(m, 1)]);
    // Preserve the existing command numbers. 0x10 requests whole words,
    // 0x20 keeps focus while stepping and 0x40 uses regular expressions.
    const command: @import("editor_search.zig").Command = switch (op & ~@as(u32, 0x1f0)) {
        1 => .previous,
        2 => .replace,
        3 => .all,
        4 => .go,
        5 => .conflict,
        6 => .current,
        7 => .incoming,
        8 => .both,
        9 => .preview,
        10 => .select_all,
        11 => .clear,
        12 => .scope,
        else => .next,
    };
    const message = ui.ix.editorCommandWithOptions(id, command, p[0..n], r[0..m], .{
        .exact = exact,
        .whole_word = op & 0x10 != 0,
        .keep_focus = op & 0x20 != 0,
        .regex = op & 0x40 != 0,
        .selection_only = op & 0x80 != 0,
        .preserve_case = op & 0x100 != 0,
    }, limit, &editor_message) catch |err| switch (err) {
        error.MalformedConflict => "Check conflict markers",
        error.NoConflict => "No conflicts",
        error.InvalidLocation => "Invalid line",
        error.EmptyQuery => "Enter text",
        error.EmptySelection => "Select text first",
        error.InvalidRegex => "Invalid regex",
        error.UnsupportedRegex => "Unsupported regex",
        error.RegexLimit => "Regex too complex",
        error.EditTooLarge => "Edit too large",
        error.ReadOnly => "Read only",
        else => "Cannot edit",
    };
    active.rt.flush();
    editor_status = .{ @intFromPtr(message.ptr), @intCast(message.len) };
    return &editor_status;
}

var editor_position: [5]u32 = undefined;
export fn editorHasConflict(id: u32) bool {
    if (ui.doc.get(id) == null or !@import("layout.zig").isTextInput(ui.doc, id)) return false;
    const e = ui.ix.editState(id) catch return false;
    return @import("editor_merge.zig").hasMarkers(e.text.items);
}

export fn editorPosition(id: u32) ?*[5]u32 {
    const node = ui.doc.get(id) orelse return null;
    if (!@import("layout.zig").isTextInput(ui.doc, id)) return null;
    const edit = ui.ix.editState(id) catch return null;
    const pos = edit.editorPosition(ui.ix.gpa) catch return null;
    editor_position = .{ pos.line, pos.column, pos.lines, pos.caret, @intFromFloat(@max(0, node.scroll_y)) };
    return &editor_position;
}

/// Sparse [start,end,foreground,background] tuples supplied by the web host.
/// Foreground bits 24..27 mean italic, underline, strike, default ink.
/// Legacy -1 still means plain default ink.
export fn setTextViewport(id: u32, p: [*]u8, n: usize, raw: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, n)]);
    defer a.free(raw[0..@max(1, len)]);
    if (len % 16 != 0 or len / 16 > n or !@import("layout.zig").isTextInput(ui.doc, id)) return false;
    const runs = a.alloc(@import("paint.zig").TextRun, len / 16) catch return false;
    defer a.free(runs);
    for (runs, 0..) |*run, i| {
        const tuple = raw[i * 16 ..][0..16];
        const fg = std.mem.readInt(u32, tuple[8..12], .little);
        const bg = std.mem.readInt(u32, tuple[12..16], .little);
        const flags = if (fg > 0x0fffffff) 8 else fg >> 24;
        run.* = .{
            .start = std.mem.readInt(u32, tuple[0..4], .little),
            .end = std.mem.readInt(u32, tuple[4..8], .little),
            .italic = flags & 1 != 0,
            .underline = flags & 2 != 0,
            .strike = flags & 4 != 0,
            .foreground = if (flags & 8 != 0) null else @import("geom.zig").Color.hex(fg & 0xffffff),
            .background = if (bg > 0xffffff) null else @import("geom.zig").Color.hex(bg),
        };
    }
    ui.ix.setViewport(id, p[0..n], runs) catch return false;
    return true;
}

// DSP1 shares the currently selected document, renderer and input engine.
// These functions consume the same alloc(max(1,len)) copies as mount().
export fn applyPatch(p: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    if (patch_event != null or len > patch.max_bytes) return false;
    const body = @import("html.zig").ensureBody(ui.doc) catch return false;
    active.patches.apply(ui, body, p[0..len], .{ .context = active, .call = emitPatch }) catch return false;
    active.semantic_dirty = true;
    return true;
}

export fn patchDocumentTheme(p: [*]u8, len: usize, accent: [*]u8, n: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    defer a.free(accent[0..@max(1, n)]);
    if (patch_event != null or len > 256 or n > 256 or
        !std.unicode.utf8ValidateSlice(p[0..len]) or !std.unicode.utf8ValidateSlice(accent[0..n])) return false;
    _ = @import("html.zig").ensureBody(ui.doc) catch return false;
    const html = ui.doc.documentElement();
    ui.doc.setAttribute(html, "data-theme", p[0..len]) catch return false;
    ui.doc.setAttribute(html, "data-accent", accent[0..n]) catch return false;
    active.semantic_dirty = true;
    return true;
}

export fn patchNode(handle: u32) u32 {
    return active.patches.node(handle);
}

export fn patchMountHandle(id: u32) u32 {
    return active.patches.mountHandle(id);
}

// Borrowed until the next poll or document disposal. Copy the rows before
// calling back into the UI. Zero indicates no pending geometry changes.
export fn patchObserve() ?[*]const i32 {
    if (patch_event != null) return null;
    const out = &active.patch_observations;
    active.patches.observe(ui, out) catch return null;
    return if (out.items.len == 0) null else out.items.ptr;
}

export fn patchScrollIntoView(id: u32) void {
    if (ui.doc.isAlive(id)) ui.ix.scrollIntoView(id);
}

export fn patchBinding(id: u32, p: [*]u8, len: usize) u32 {
    defer a.free(p[0..@max(1, len)]);
    return active.patches.binding(id, p[0..len]);
}

var patch_event: ?*events.Event = null;
var patch_info: [12]u32 = @splat(0);
var tree_info: ?[4]u32 = null;
var key_result: u32 = 0;

fn emitPatch(ctx: ?*anyopaque, binding: u32, name: []const u8, event: *events.Event) void {
    const document_ctx: *Document = @ptrCast(@alignCast(ctx.?));
    const detail = patch.inputForEvent(document_ctx.ui, event) orelse return;
    const value = detail.value;
    const key = detail.key;
    const previous = patch_event;
    const saved = patch_info;
    const saved_tree = tree_info;
    defer {
        patch_event = previous;
        patch_info = saved;
        tree_info = saved_tree;
    }
    patch_event = event;
    tree_info = if (detail.tree) |tree| .{
        if (tree.drag_key.len == 0) 0 else @intFromPtr(tree.drag_key.ptr),
        @intCast(tree.drag_key.len),
        tree.detail,
        @intFromBool(tree.external_drop),
    } else null;
    patch_info = .{
        if (value.len == 0) 0 else @intFromPtr(value.ptr), @intCast(value.len),
        if (key.len == 0) 0 else @intFromPtr(key.ptr),     @intCast(key.len),
        @bitCast(detail.mods),                             @bitCast(detail.x),
        @bitCast(detail.y),                                @bitCast(detail.button),
        event.target,                                      event.current_target,
        @intFromPtr(name.ptr),                             @intCast(name.len),
    };
    dispatch(binding);
}

// All three strings are borrowed only for the synchronous surface.dispatch
// call. The listener receives the original spelling (e.g. mousedown).
export fn patchEvent() ?*const [12]u32 {
    return if (patch_event == null) null else &patch_info;
}

// Optional tree-only extension to the unchanged twelve-word event ABI.
// Source key bytes are borrowed for the same synchronous callback.
export fn patchTreeEvent() ?*const [4]u32 {
    return if (tree_info) |*tree| tree else null;
}

export fn patchResult(flags: u32) void {
    const event = patch_event orelse return;
    if ((flags & 1) != 0) event.preventDefault();
    if ((flags & 2) != 0) event.stopPropagation();
    if (event.type == .keydown or event.type == .keyup) key_result |= flags & 3;
}

// Modal keyboard navigation belongs to the embedded UI. In particular,
// browser Tab must not move focus to another DOM control at the same time.
fn modalKey(key: []const u8, mods: events.Modifiers) bool {
    return ui.ix.modal.top() != 0 and (std.mem.eql(u8, key, "Escape") or
        (!mods.ctrl and !mods.alt and !mods.meta and std.mem.eql(u8, key, "Tab")));
}

// Route keys for non-editable controls too. Text/IME commits remain separate.
export fn patchKey(p: [*]u8, len: usize, mods: u32, down: bool) u32 {
    defer a.free(p[0..@max(1, len)]);
    if (patch_event != null or len > 1024 or !std.unicode.utf8ValidateSlice(p[0..len])) return 0;
    const modifiers = keyboardModifiers(mods);
    key_result = if (down and ((hasInternalDrag() and std.mem.eql(u8, p[0..len], "Escape")) or modalKey(p[0..len], modifiers))) 3 else 0;
    if (down) ui.ix.dispatchKeyDown(p[0..len], modifiers, true) else ui.ix.keyUp(p[0..len], modifiers);
    active.rt.flush();
    return key_result;
}

// Browser documents advance only when the host is painting. Keep animation
// scheduling separate from the much slower insertion caret clock.
export fn setFrameTime(seconds: f64, reduced: bool) void {
    if (std.math.isFinite(seconds)) ui.tick(@max(seconds, ui.now));
    _ = ui.setReducedMotion(reduced);
}

export fn nextFrameDelay() i32 {
    if (ui.animator.active()) return 0;
    return @intCast(ui.caretBlinkDelay() orelse return -1);
}

var markdown_code_hit: [5]u32 = undefined;
export fn markdownCodeAt(id: u32, x: f32, y: f32) ?*[5]u32 {
    const hit = ui.ix.markdownCodeAt(id, x, y) orelse return null;
    markdown_code_hit = .{ hit.start, @bitCast(hit.right), @bitCast(hit.top), @intFromPtr(hit.language.ptr), @intCast(hit.language.len) };
    return &markdown_code_hit;
}
export fn markdownSetLanguage(id: u32, start: u32, p: [*]u8, len: usize) bool {
    defer a.free(p[0..@max(1, len)]);
    const changed = ui.ix.markdownSetLanguage(id, start, p[0..len]);
    active.rt.flush();
    return changed;
}
