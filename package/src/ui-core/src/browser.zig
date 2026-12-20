// Trusted surfaces can share fonts and renderer caches while retaining independent documents.
const std = @import("std");
const Ui = @import("ui.zig").Ui;
const Portable = @import("text/portable.zig").PortableBackend;
const tpl = @import("template.zig");
const rx = @import("reactive.zig");
const cpu = @import("render/cpu.zig");
const a = std.heap.wasm_allocator;
const Document = struct {
    ui: *Ui,
    rt: rx.Runtime,
    scope: rx.ScopeId = undefined,
    mounter: tpl.Mounter = undefined,
    mounts: std.ArrayList(struct { template: *tpl.Template, instance: *tpl.Instance }) = .empty,
    semantic_bytes: std.ArrayList(u8) = .empty,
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
        for (doc.mounts.items) |entry| {
            entry.instance.destroy();
            entry.template.destroy();
        }
        doc.mounts.deinit(a);
        doc.semantic_bytes.deinit(a);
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

extern "surface" fn dispatch(id: u32) void;
fn emit(ctx: ?*anyopaque, _: *rx.Runtime, _: rx.ScopeId, raw: ?*anyopaque) void {
    if (raw) |args| {
        const call: *tpl.CallArgs = @ptrCast(@alignCast(args));
        if (call.event) |event| {
            if (event.type == .contextmenu) event.preventDefault();
        }
    }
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
    ui = active.ui;
    renderer.store = &ui.images;
}
export fn dropDocument(handle: usize) void {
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
    ui.transparent = enabled;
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
export fn contextMenuAt(x: f32, y: f32) bool {
    var event = @import("events.zig").Event{ .type = .contextmenu, .target = ui.ix.hitTest(x, y), .x = x, .y = y, .button = 2 };
    const handled = !ui.ix.dispatch(&event);
    active.rt.flush();
    return handled;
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
            ui.ix.cancelPress(0);
            ui.ix.pointerLeaveWindow();
        },
        else => return,
    }
    active.rt.flush();
}
export fn input(kind: u32, x: f32, y: f32) void {
    switch (kind) {
        0...3 => return pointerInput(kind, x, y, false, false, false, false, ui.ix.now),
        4 => ui.ix.keyDown("Tab", .{ .shift = x != 0 }),
        5 => ui.ix.keyDown("Enter", .{}),
        6 => ui.ix.keyUp("Enter", .{}),
        8 => ui.ix.keyDown(" ", .{}),
        9 => ui.ix.keyUp(" ", .{}),
        else => ui.ix.blur(),
    }
    active.rt.flush();
}
export fn frame(w: u32, h: u32, scale: f32) ?[*]u8 {
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    if (ui.update() catch return null) active.semantic_dirty = true;
    if (image) |*old| if (old.w != w or old.h != h) {
        old.deinit(a);
        image = null;
    };
    if (image == null) image = cpu.Image.init(a, w, h) catch return null;
    renderer.render(&ui.dl, &image.?, scale) catch return null;
    return image.?.px.ptr;
}

var primitives: []const u8 = &.{};
// The host dropped its textures. Forget their glyph coordinates too, so
// the next frame uploads every referenced glyph into the new atlases.
// Keep layout, focus, field contents, undo and scroll in the same instance.
export fn suspendRenderer() void {
    if (image) |*old| old.deinit(a);
    image = null;
    primitives = &.{};
    const fonts = gpu.fonts;
    gpu.deinitSinglePass();
    gpu = .initBrowser(a, fonts);
}

export fn draw(w: u32, h: u32, scale: f32) usize {
    ui.resize(@as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, scale);
    if (ui.update() catch return 0) active.semantic_dirty = true;
    primitives = gpu.browserFrame(&ui.dl, w, h, scale) catch return 0;
    return primitives.len;
}
// The image records and pixel addresses are valid until the next UI update.
export fn drawImages(w: u32, h: u32, scale: f32, max_dimension: u32) usize {
    gpu.store = &ui.images;
    gpu.image_limit = max_dimension;
    defer {
        gpu.store = null;
        gpu.image_limit = 0;
    }
    return draw(w, h, scale);
}
export fn drawLayers(w: u32, h: u32, scale: f32, max_dimension: u32, max_layers: u32) usize {
    gpu.layer_limit = max_layers;
    defer gpu.layer_limit = 0;
    return drawImages(w, h, scale, max_dimension);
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
export fn selectionBytes() ?*[2]u32 {
    clearSelectionBytes();
    const id = ui.doc.focused;
    const layout = @import("layout.zig");
    if (ui.doc.get(id) == null or !layout.isTextInput(ui.doc, id) or layout.isPassword(ui.doc, id)) return null;
    const edit = ui.ix.editState(id) catch return null;
    active.clipboard = edit.copySelections(a) catch return null;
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
export fn editorSelectionCount(id: u32) u32 {
    if (ui.doc.get(id) == null or !@import("layout.zig").isTextInput(ui.doc, id)) return 0;
    const edit = ui.ix.editState(id) catch return 0;
    return @intCast(edit.secondary.items.len + 1);
}

export fn editKey(p: [*]u8, len: usize, shift: bool, primary: bool, printable: bool, alt: bool, linux_shortcuts: bool) bool {
    defer a.free(p[0..@max(1, len)]);
    const id = ui.doc.focused;
    if (id == 0) return false;
    if (!@import("layout.zig").isTextInput(ui.doc, id)) {
        if (printable or primary) return false;
        const key = p[0..len];
        if (!std.mem.startsWith(u8, key, "Arrow") and !std.mem.startsWith(u8, key, "Page") and
            !std.mem.eql(u8, key, "Home") and !std.mem.eql(u8, key, "End")) return false;
    }
    if (printable) {
        ui.ix.textInput(p[0..len]);
    } else {
        const mods: @import("events.zig").Modifiers = .{ .shift = shift, .ctrl = primary, .alt = alt, .linux_shortcuts = linux_shortcuts };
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
    const tree = ax.build(a, ui) catch return null;
    defer {
        tree.deinit();
        a.destroy(tree);
    }
    active.semantic_bytes.clearRetainingCapacity();
    ax.serialize(tree, a, &active.semantic_bytes) catch return null;
    active.semantic_dirty = false;
    return active.semantic_bytes.items.ptr;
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
    defer a.free(p[0..@max(1, len)]);
    defer a.free(data_[0..@max(1, n)]);
    return ui.fonts.registerFont(p[0..len], data_[0..n], 400, false);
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
    ui.images.setPixels(p[0..key_len], w, h, pixels) catch return false;
    return true;
}

export fn removeImage(p: [*]u8, len: usize) void {
    defer a.free(p[0..@max(1, len)]);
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
    const command: @import("editor_search.zig").Command = switch (op) {
        1 => .previous,
        2 => .replace,
        3 => .all,
        4 => .go,
        5 => .conflict,
        6 => .current,
        7 => .incoming,
        8 => .both,
        else => .next,
    };
    const message = ui.ix.editorCommand(id, command, p[0..n], r[0..m], exact, limit, &editor_message) catch |err| switch (err) {
        error.MalformedConflict => "Check conflict markers",
        error.NoConflict => "No conflicts",
        error.InvalidLocation => "Invalid line",
        error.EmptyQuery => "Enter text",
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
        run.* = .{
            .start = std.mem.readInt(u32, tuple[0..4], .little),
            .end = std.mem.readInt(u32, tuple[4..8], .little),
            .foreground = if (fg > 0xffffff) null else @import("geom.zig").Color.hex(fg),
            .background = if (bg > 0xffffff) null else @import("geom.zig").Color.hex(bg),
        };
    }
    ui.ix.setViewport(id, p[0..n], runs) catch return false;
    return true;
}
