//! The UI engine facade: one document with its style engine, layout and
//! display list. Hosts (windows, bindings, tests) drive it with mutations and
//! call `update()` once per frame.
const std = @import("std");
const builtin = @import("builtin");
const dom = @import("dom.zig");
const html = @import("html.zig");
const style_mod = @import("style.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const font = @import("text/font.zig");
const events = @import("events.zig");
const anim = @import("anim.zig");
const images = @import("images.zig");
const geom = @import("geom.zig");

const Allocator = std.mem.Allocator;
const ios = builtin.os.tag == .ios or builtin.os.tag == .maccatalyst;

pub const Options = struct {
    /// text backend; null = platform default
    fonts: ?font.Backend = null,
};

/// CoreText on iOS and macOS, the pure-Zig portable backend elsewhere. Set
/// ELECTROBUN_UI_PORTABLE_TEXT=1 to use the portable backend on macOS too.
pub fn defaultFonts(gpa: Allocator) !font.Backend {
    if (ios or (builtin.os.tag == .macos and !envFlag("ELECTROBUN_UI_PORTABLE_TEXT")))
        return @import("text/coretext.zig").CoreTextBackend.create(gpa);
    return @import("text/portable.zig").PortableBackend.create(gpa, .{});
}

fn envFlag(name: [:0]const u8) bool {
    const v = std.c.getenv(name) orelse return false;
    return v[0] != 0 and v[0] != '0';
}

pub const Ui = struct {
    gpa: Allocator,
    doc: *dom.Document,
    styles: style_mod.Engine,
    fonts: font.Backend,
    owns_fonts: bool,
    layout: layout.Layout,
    dl: paint.DisplayList,
    virtual_lists: @import("virtual_list.zig").Registry = .{},
    /// autofocus element inserted since the last update
    pending_autofocus: dom.NodeId = dom.null_id,
    /// One-shot scroll requests can arrive in the same patch as new rows.
    /// Clamp to the new content size, not the previous frame's bounds.
    pending_scroll_top: std.array_hash_map.Auto(dom.NodeId, i32) = .empty,
    /// Hosts with a regular event pump can tick the blink clock themselves.
    host_ticks_caret: bool = false,
    ix: events.Interaction,
    animator: anim.Animator,
    images: images.Store,
    paint_hooks: paint.Hooks = .{},
    /// seconds, advanced by `tick`
    now: f64 = 0,
    width: f32 = 800,
    height: f32 = 600,
    scale: f32 = 1,
    dark: bool = false,
    /// The surface is alpha-composited (a transparent window, an overlay
    /// view): with no html/body background the canvas stays transparent
    /// instead of painting the default white.
    transparent: bool = false,
    reduced_motion: bool = false,
    /// set when the display list changed since the last `takeFrame`
    frame_dirty: bool = true,
    /// A retained animation changed pixels without changing layout, input,
    /// native surfaces or accessibility. Valid for the latest update only.
    composite_only: bool = false,

    pub fn create(gpa: Allocator, opts: Options) !*Ui {
        const ui = try gpa.create(Ui);
        errdefer gpa.destroy(ui);
        const fonts = opts.fonts orelse try defaultFonts(gpa);
        const doc = try dom.Document.init(gpa);
        doc.node_finalizer = finalizeNode;
        ui.* = .{
            .gpa = gpa,
            .doc = doc,
            .styles = style_mod.Engine.init(gpa),
            .fonts = fonts,
            .owns_fonts = opts.fonts == null,
            .layout = layout.Layout.init(gpa, doc, fonts),
            .dl = paint.DisplayList.init(gpa),
            .ix = undefined,
            .animator = undefined,
            .images = images.Store.init(gpa),
        };
        ui.images.owner = doc;
        ui.images.slot_listener = .{ .ctx = ui, .change = imageSlotChanged };
        ui.ix = events.Interaction.init(gpa, doc, &ui.layout, &ui.dl);
        ui.ix.prepare_editor_layout = prepareEditorLayout;
        ui.animator = anim.Animator.init(gpa, doc, &ui.styles);
        ui.styles.on_style_change = anim.Animator.onStyleChange;
        ui.styles.on_style_change_ctx = &ui.animator;
        ui.layout.hooks = .{ .ctx = ui, .control_text = controlText, .control_runs = controlRuns, .control_images = controlImages, .natural_size = naturalSize, .registered_size = registeredSize };
        ui.paint_hooks = .{ .ctx = ui, .text_state = textState, .image_for = imageFor, .half_image = halfImage, .svg_image = svgImage };
        doc.observer = observe;
        doc.observer_ctx = ui;
        return ui;
    }

    fn controlImages(ctx: ?*anyopaque, node: dom.NodeId, parsed: []const @import("markdown.zig").Image) []const @import("markdown_image.zig").Entry {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        return ui.ix.markdownImages(node, parsed);
    }

    fn imageSlotChanged(ctx: *anyopaque, slot: []const u8, removed: bool) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        var controls = ui.ix.edits.iterator();
        while (controls.next()) |control| {
            const images_state = control.value_ptr.*.images orelse continue;
            for (images_state.entries) |*entry| {
                if (!std.mem.eql(u8, slot, entry.slot)) continue;
                // Removing a key revokes this binding, including if another
                // document registers different pixels under the same key.
                if (removed) {
                    ui.gpa.free(entry.slot);
                    entry.slot = "";
                    entry.mode = .failed;
                }
                ui.doc.markLayoutDirty(control.key_ptr.*);
            }
        }
    }

    fn registeredSize(ctx: ?*anyopaque, slot: []const u8) ?[2]f32 {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.startsWith(u8, slot, "slot:") or slot.len <= 5) return null;
        const id = ui.images.by_url.get(slot) orelse return null;
        const img = ui.images.get(id) orelse return null;
        return .{ img.css_w, img.css_h };
    }

    /// Only a trusted host can bind pixels. Never use a destination from
    /// Markdown here, even if the author typed an existing slot name.
    pub fn setMarkdownImage(ui: *Ui, node: dom.NodeId, index: usize, start: u32, end: u32, mode: @import("markdown_image.zig").Mode, slot: []const u8, occurrence: u32) bool {
        const entries = ui.ix.markdownImages(node, null);
        if (index >= entries.len or occurrence == 0) return false;
        const e = ui.ix.edits.get(node) orelse return false;
        const entry = &e.images.?.entries[index];
        if (entry.id != occurrence or entry.source.start != start or entry.source.end != end) return false;
        if (mode == .loaded) {
            if (registeredSize(ui, slot) == null) return false;
        } else if (slot.len != 0) return false;
        if (mode == entry.mode and std.mem.eql(u8, slot, entry.slot)) return true;
        const copy = ui.gpa.dupe(u8, slot) catch return false;
        ui.gpa.free(entry.slot);
        entry.slot = copy;
        entry.mode = mode;
        ui.doc.markLayoutDirty(node);
        ui.doc.needs_paint = true;
        if (ui.ix.host.request_frame) |request| request(ui.ix.host.ctx);
        return true;
    }

    fn controlRuns(ctx: ?*anyopaque, node: dom.NodeId) []const paint.TextRun {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        const e = ui.ix.edits.get(node) orelse return &.{};
        return e.runs.items;
    }

    fn controlText(ctx: ?*anyopaque, doc: *dom.Document, node: dom.NodeId) ?[]const u8 {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        _ = doc;
        const e = ui.ix.edits.get(node) orelse return null;
        if (ui.doc.node(node).getAttr(ui.doc.atoms.type)) |t| if (std.ascii.eqlIgnoreCase(t, "password")) {
            return ui.layout.passwordMask(e.text.items);
        };
        return e.text.items;
    }

    fn naturalSize(ctx: ?*anyopaque, doc: *dom.Document, node: dom.NodeId) ?[2]f32 {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        const src = doc.node(node).getAttr(doc.atoms.src) orelse return null;
        const id = ui.images.load(src) orelse return null;
        const img = ui.images.get(id).?;
        return .{ img.css_w, img.css_h };
    }

    fn imageFor(ctx: ?*anyopaque, url: []const u8) ?paint.ImageRef {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        const id = ui.images.load(url) orelse return null;
        const img = ui.images.get(id).?;
        return .{ .id = id, .w = @floatFromInt(img.w), .h = @floatFromInt(img.h), .version = img.version };
    }

    fn halfImage(ctx: ?*anyopaque, id: u32) ?u32 {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        return ui.images.halfImage(id);
    }

    fn svgImage(ctx: ?*anyopaque, node: dom.NodeId, w: f32, h: f32, color: geom.Color) ?paint.ImageRef {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        const id = ui.images.svgImage(ui.doc, node, w, h, ui.scale, color) orelse return null;
        const img = ui.images.get(id).?;
        return .{ .id = id, .w = @floatFromInt(img.w), .h = @floatFromInt(img.h) };
    }

    fn textState(ctx: ?*anyopaque, node: dom.NodeId) ?paint.TextState {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        const e = ui.ix.edits.get(node) orelse return null;
        const blurred = ui.doc.focused != node;
        if (blurred and !e.styled and !e.search_preview and e.search_hits.items.len == 0 and e.diagnostics.items.len == 0 and
            ui.doc.getAttribute(node, "data-line-numbers") == null) return null;
        return .{
            .styled = e.styled or blurred,
            .show_minimap_thumb = ui.ix.hover_minimap == node,
            .diagnostics = e.diagnostics.items,
            .suggestion = if (e.suggestion.len > 0 and ui.ix.hasEditorSuggestion(node)) e.suggestion else "",
            .runs = e.runs.items,
            .extra_selections = if (blurred or e.styled) &.{} else e.secondary.items,
            .search_hits = e.search_hits.items,
            .caret = ui.ix.layoutOffset(node, e, e.caret),
            .anchor = ui.ix.layoutOffset(node, e, e.anchor),
            .scroll_x = ui.doc.node(node).scroll_x,
            .scroll_y = ui.doc.node(node).scroll_y,
        };
    }

    fn observe(doc: *dom.Document, kind: dom.MutationKind, node: dom.NodeId, ctx: ?*anyopaque) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx.?));
        if (kind == .attribute and doc.node(node).tag == doc.atoms.textarea) ui.ix.imageAttributesChanged(node);
        if (kind == .attribute and doc.node(node).hasAttr(doc.atoms.@"data-eb-modal"))
            ui.ix.modal.track(ui.gpa, node) catch {};
        ui.virtual_lists.observe(ui, kind, node) catch {};
        if (kind != .inserted or ui.pending_autofocus != dom.null_id) return;
        // HTML autofocus: the first autofocus element in an inserted subtree
        // takes focus once (applied at the next update, if still connected)
        var cur = node;
        while (cur != dom.null_id) : (cur = doc.nextInTree(cur, node)) {
            const n = doc.node(cur);
            if (n.kind == .element and n.hasAttr(doc.atoms.autofocus)) {
                ui.pending_autofocus = cur;
                return;
            }
        }
    }

    fn applyAutofocus(ui: *Ui) void {
        const id = ui.pending_autofocus;
        ui.pending_autofocus = dom.null_id;
        if (id == dom.null_id or ui.doc.get(id) == null) return;
        if (!ui.doc.isInclusiveAncestor(ui.doc.root, id)) return;
        if (ui.ix.modal.ownsAutofocus(ui.doc, id)) return;
        ui.ix.focus(id, false);
    }

    /// Destroy a node subtree, dropping its listeners and editing state.
    pub fn destroyNode(ui: *Ui, id: dom.NodeId) void {
        var cur = id;
        while (cur != dom.null_id) : (cur = ui.doc.nextInTree(cur, id)) ui.ix.removeNodeListeners(cur);
        ui.doc.destroy(id);
    }

    fn finalizeNode(doc: *dom.Document, n: *dom.Node) void {
        style_mod.finalizeNode(doc, n);
        layout.finalizeNode(doc, n);
    }

    pub fn destroy(ui: *Ui) void {
        const gpa = ui.gpa;
        ui.pending_scroll_top.deinit(gpa);
        ui.virtual_lists.deinit(gpa);
        ui.doc.deinit();
        ui.styles.deinit();
        ui.layout.deinit();
        ui.ix.deinit();
        ui.animator.deinit();
        ui.images.deinit();
        ui.dl.deinit();
        if (ui.owns_fonts) ui.fonts.deinit();
        gpa.destroy(ui);
    }

    /// Replace the body content with parsed HTML (styles in <style> are added).
    pub fn setHtml(ui: *Ui, src: []const u8) !void {
        const body = try html.ensureBody(ui.doc);
        var c = ui.doc.node(body).first_child;
        while (c != dom.null_id) {
            const next = ui.doc.node(c).next;
            ui.destroyNode(c);
            c = next;
        }
        try html.parseInto(ui.doc, ui.doc.root, src, .{});
    }

    /// The built-in component stylesheet (eb-* classes; see src/components).
    pub const components_css = @embedFile("components/electrobun.css");

    pub fn useComponents(ui: *Ui) !void {
        _ = try ui.doc.addStylesheet(components_css);
    }

    pub fn addCss(ui: *Ui, css: []const u8) !void {
        _ = try ui.doc.addStylesheet(css);
    }

    pub fn resize(ui: *Ui, w: f32, h: f32, scale: f32) void {
        if (w == ui.width and h == ui.height and scale == ui.scale) return;
        ui.width = w;
        ui.height = h;
        ui.scale = scale;
        ui.ix.pixel_scale = scale;
        ui.doc.needs_paint = true;
        const root = ui.doc.documentElement();
        if (root != dom.null_id) ui.doc.markLayoutDirty(root);
    }

    pub fn setColorScheme(ui: *Ui, dark: bool) void {
        ui.dark = dark;
    }

    /// Wake an idle presenter once. The next layout publishes the media
    /// environment and recomputes the cascade before applying animations.
    pub fn setReducedMotion(ui: *Ui, reduced: bool) bool {
        if (ui.reduced_motion == reduced) return false;
        ui.reduced_motion = reduced;
        ui.doc.needs_paint = true;
        return true;
    }

    /// Supplies CSS env(preferred-text-scale). Wake the presenter if true.
    pub fn setPreferredTextScale(ui: *Ui, scale: f32) bool {
        if (!ui.styles.setPreferredTextScale(scale)) return false;
        ui.doc.needs_paint = true;
        return true;
    }

    /// See `transparent`.
    pub fn setTransparent(ui: *Ui, on: bool) void {
        if (ui.transparent == on) return;
        ui.transparent = on;
        ui.doc.needs_paint = true;
    }

    /// Advance the clock (seconds). Drives caret blinking and animations.
    pub fn tick(ui: *Ui, now: f64) void {
        ui.now = now;
        ui.ix.now = now;
        if (ui.hasBlinkingCaret()) {
            const vis = ui.ix.caretVisible();
            if (vis != ui.paint_hooks.caret_visible) {
                ui.paint_hooks.caret_visible = vis;
                ui.doc.needs_paint = true;
            }
        }
    }

    // Match the insertion carets in paint.zig. A host-supplied text
    // viewport owns its cursor, even with no color runs. A selection can
    // coexist with a collapsed secondary caret in a multi-cursor editor.
    fn hasBlinkingCaret(ui: *const Ui) bool {
        const edit = ui.ix.edits.get(ui.doc.focused) orelse return false;
        if (edit.styled) return false;
        if (edit.anchor == edit.caret) return true;
        for (edit.secondary.items) |range| if (range.anchor == range.caret) return true;
        return false;
    }

    /// Milliseconds to the next caret transition for timer-driven hosts.
    /// Round up so a fractional deadline cannot turn into a busy loop.
    pub fn caretBlinkDelay(ui: *const Ui) ?u32 {
        if (!ui.hasBlinkingCaret()) return null;
        const elapsed = @max(0, ui.ix.now - ui.ix.caret_time);
        return @intFromFloat(@ceil((0.5 - @mod(elapsed, 0.5)) * 1000));
    }

    /// Whether the host should keep producing frames (caret blink, animations).
    pub fn wantsFrames(ui: *const Ui) bool {
        if (ui.animator.active()) return true;
        return !ui.host_ticks_caret and ui.hasBlinkingCaret();
    }

    fn layoutWithContainers(ui: *Ui) !void {
        // Nested containers can resize when a parent query changes. Bound
        // pathological feedback from intrinsically sized containers.
        var pass: usize = 0;
        while (try ui.layout.run(ui.width, ui.height)) : (pass += 1) {
            if (pass == 8 or !ui.styles.refreshContainers(ui.doc)) break;
            _ = try ui.styles.update(ui.doc);
            ui.animator.apply(ui.now);
        }
    }

    fn prepareEditorLayout(ix: *events.Interaction) bool {
        const ui: *Ui = @fieldParentPtr("ix", ix);
        _ = ui.prepareLayout(false) catch return false;
        return true;
    }

    fn prepareLayout(ui: *Ui, allow_composite: bool) !bool {
        ui.styles.setEnv(.{ .width = ui.width, .height = ui.height, .dark = ui.dark, .reduced_motion = ui.reduced_motion, .resolution = ui.scale });
        ui.animator.now = if (ui.animator.now == 0) ui.now else ui.animator.now;
        ui.animator.reduced_motion = ui.reduced_motion;
        ui.animator.style_time = ui.now;
        defer ui.animator.style_time = null;
        const restyled = try ui.styles.update(ui.doc);
        const clean = allow_composite and !restyled and !ui.doc.needs_paint and !ui.ix.caret_moved and ui.animator.running.items.len == 0;
        const epoch = ui.doc.layout_epoch;
        const version = ui.doc.version;
        ui.animator.apply(ui.now);
        try ui.layoutWithContainers();
        if (clean and ui.doc.needs_paint and epoch == ui.doc.layout_epoch and version == ui.doc.version) {
            if (ui.dl.composite(&ui.animator)) |changed| {
                // Virtual lists and input can still request a full repaint below.
                ui.doc.needs_paint = false;
                return changed;
            }
        }
        return false;
    }

    /// Run style, layout and paint as needed. Returns true if a new frame is ready.
    pub fn update(ui: *Ui) !bool {
        ui.composite_only = false;
        ui.applyAutofocus();
        const composited = try ui.prepareLayout(true);
        errdefer ui.doc.needs_paint = true;
        while (ui.pending_scroll_top.pop()) |target| {
            const n = ui.doc.get(target.key) orelse continue;
            const top: f32 = @floatFromInt(target.value);
            // Layout observations return integer pixels. Echoing one must
            // never quantize a continuing fractional scroll gesture.
            if (@round(n.scroll_y) != top) _ = ui.ix.scrollTo(target.key, n.scroll_x, top);
        }
        if (try ui.virtual_lists.refresh(ui)) {
            _ = try ui.styles.update(ui.doc);
            try ui.layoutWithContainers();
        }
        if (try ui.ix.modal.sync(&ui.ix)) _ = try ui.prepareLayout(false);
        ui.ix.afterLayout();
        // styles and layout now reference only live style data
        ui.doc.releaseRetired();
        // Input may have arrived between frames, when the clock still
        // referred to the last paint. Show a full first blink period.
        if (ui.ix.caret_moved) {
            ui.ix.caret_moved = false;
            ui.ix.caret_time = ui.now;
            ui.paint_hooks.caret_visible = true;
        }
        if (!ui.doc.needs_paint) {
            ui.ix.refreshCursor();
            ui.composite_only = composited;
            if (composited) ui.frame_dirty = true;
            return composited;
        }
        var painter = paint.Painter{ .doc = ui.doc, .pull = ui.ix.pull, .L = &ui.layout, .dl = &ui.dl, .hooks = ui.paint_hooks, .scale = ui.scale, .transparent_canvas = ui.transparent };
        try painter.paint();
        ui.ix.refreshCursor();
        ui.doc.needs_paint = false;
        ui.frame_dirty = true;
        return true;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testUi(markup: []const u8) !*Ui {
    const ui = try Ui.create(std.testing.allocator, .{ .fonts = try font.MockBackend.create(std.testing.allocator) });
    ui.owns_fonts = true;
    try ui.setHtml(markup);
    ui.resize(400, 300, 1);
    _ = try ui.update();
    return ui;
}

const Counter = struct {
    n: u32 = 0,
    last: events.EventType = .click,
    fn cb(ctx: ?*anyopaque, ev: *events.Event) void {
        const c: *Counter = @ptrCast(@alignCast(ctx.?));
        c.n += 1;
        c.last = ev.type;
    }
};

test "transparent surfaces keep an unpainted canvas transparent" {
    const ui = try testUi(
        \\<style>html, body { background: transparent; margin: 0 }</style><div>x</div>
    );
    defer ui.destroy();
    // an opaque window gets the default white canvas
    try std.testing.expect(ui.dl.background.eql(geom.Color.white));
    ui.setTransparent(true);
    _ = try ui.update();
    try std.testing.expectEqual(@as(u8, 0), ui.dl.background.a);
    // a page background still wins
    try ui.addCss("body { background: #123456 }");
    _ = try ui.update();
    try std.testing.expect(ui.dl.background.eql(geom.Color.hex(0x123456)));
}

test "hover restyles and click dispatches" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .b { width: 100px; height: 40px; background: #111 } .b:hover { background: #222 }</style>
        \\<div class="b" id="b"><span id="s">x</span></div>
    );
    defer ui.destroy();
    const b = try style_mod.querySelector(ui.doc, ui.doc.root, "#b");
    var counter = Counter{};
    _ = try ui.ix.addListener(b, .click, Counter.cb, &counter);
    ui.ix.pointerMove(10, 10, .{});
    _ = try ui.update();
    try std.testing.expect(style_mod.of(ui.doc, b).background_color.eql(geom.Color.hex(0x222222)));
    ui.ix.pointerDown(10, 10, 0, .{});
    ui.ix.pointerUp(10, 10, 0, .{});
    try std.testing.expectEqual(@as(u32, 1), counter.n);
    ui.ix.pointerMove(300, 200, .{});
    _ = try ui.update();
    try std.testing.expect(style_mod.of(ui.doc, b).background_color.eql(geom.Color.hex(0x111111)));
}

test "paint-only restyles keep cached inline style pointers valid" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .b { color: #111 } .b:hover { color: #222 } .b::after { content: "!" } .b:hover::after { color: #333 }</style>
        \\<div class="b" id="b">hello <span>world</span></div>
    );
    defer ui.destroy();
    const b = try style_mod.querySelector(ui.doc, ui.doc.root, "#b");
    for (0..4) |i| {
        if (i % 2 == 0) ui.ix.pointerMove(5, 5, .{}) else ui.ix.pointerMove(390, 290, .{});
        _ = try ui.update();
        const il = layout.boxOfNode(ui.doc.node(b)).?.inline_layout.?;
        for (il.frags) |f| {
            if (f.kind != .text or f.item.pseudo != .none) continue;
            try std.testing.expect(f.style == style_mod.of(ui.doc, f.item.node));
        }
    }
    try std.testing.expect(style_mod.of(ui.doc, b).color.eql(geom.Color.hex(0x111111)));
}

test "clicking into a placeholder puts the caret at the start of the value" {
    const ui = try testUi(
        \\<style>body { margin: 0; font-size: 10px } input { width: 300px }</style>
        \\<input id="t" placeholder="Ada Lovelace">
    );
    defer ui.destroy();
    const t = try style_mod.querySelector(ui.doc, ui.doc.root, "#t");
    const o = ui.ix.contentOrigin(t).?;
    // press over the middle of the placeholder text
    ui.ix.pointerDown(o[0] + 30, o[1] + 4, 0, .{});
    ui.ix.pointerUp(o[0] + 30, o[1] + 4, 0, .{});
    _ = try ui.update();
    ui.ix.textInput("a");
    _ = try ui.update();
    ui.ix.textInput("b");
    try std.testing.expectEqualStrings("ab", ui.ix.value(t));
}

test "password fields reject clipboard export and retain no typing history" {
    const ui = try testUi("<input id='pw' type='password'><input id='plain'>");
    defer ui.destroy();
    const Spy = struct {
        var copies: usize = 0;
        fn copy(_: ?*anyopaque, _: []const u8) void {
            copies += 1;
        }
    };
    ui.ix.host.clipboard_write = Spy.copy;
    const pw = ui.doc.elementById("pw");
    const plain = ui.doc.elementById("plain");
    for ([_]u32{ pw, plain }) |id| {
        ui.ix.focus(id, true);
        ui.ix.textInput("example");
        ui.ix.textInput("!");
        ui.ix.keyDown("a", .{ .meta = true, .ctrl = true });
        ui.ix.keyDown("c", .{ .meta = true, .ctrl = true });
        ui.ix.keyDown("x", .{ .meta = true, .ctrl = true });
        if (id == pw) {
            try std.testing.expectEqual(0, Spy.copies);
            try std.testing.expectEqualStrings("example!", ui.ix.value(id));
            try std.testing.expectEqual(0, (try ui.ix.editState(id)).undo.items.len);
        }
    }
    try std.testing.expectEqual(2, Spy.copies);
    try std.testing.expectEqualStrings("", ui.ix.value(plain));
}

test "password caret tracks the bullets, not the value bytes" {
    const ui = try testUi(
        \\<style>body { margin: 0; font-size: 10px } input { width: 300px }</style>
        \\<input id="p" type="password">
    );
    defer ui.destroy();
    const p = try style_mod.querySelector(ui.doc, ui.doc.root, "#p");
    const o0 = ui.ix.contentOrigin(p).?;
    ui.ix.pointerDown(o0[0] + 5, o0[1] + 4, 0, .{});
    ui.ix.pointerUp(o0[0] + 5, o0[1] + 4, 0, .{});
    var last_x: f32 = -1;
    var step: f32 = 0;
    const chars = [_][]const u8{ "h", "u", "n", "t", "é", "r", "2" };
    for (chars, 0..) |ch, i| {
        ui.ix.textInput(ch);
        _ = try ui.update();
        const il = layout.boxOfNode(ui.doc.node(p)).?.inline_layout.?;
        const e = ui.ix.edits.get(p).?;
        const c = il.caretAt(p, ui.ix.layoutOffset(p, e, e.caret)).?;
        // every keystroke moves the caret right by exactly one bullet
        if (i == 1) step = c.x - last_x;
        if (i >= 1) try std.testing.expectApproxEqAbs(step, c.x - last_x, 0.01);
        try std.testing.expect(c.x > last_x);
        last_x = c.x;
    }
    try std.testing.expectEqualStrings("huntér2", ui.ix.value(p));
    // clicking past the end maps back to the end of the value
    const o = ui.ix.contentOrigin(p).?;
    try std.testing.expectEqual(@as(?u32, "huntér2".len), ui.ix.offsetAtPoint(p, o[0] + 250, o[1] + 4));
}

test "window drag regions click when the window didn't move" {
    const ui = try testUi(
        \\<style>body { margin: 0 } #p { width: 120px; height: 40px; -webkit-app-region: drag } #p:active { background: red }</style>
        \\<div id="p">pill</div>
    );
    defer ui.destroy();
    const p = try style_mod.querySelector(ui.doc, ui.doc.root, "#p");
    var counter = Counter{};
    _ = try ui.ix.addListener(p, .click, Counter.cb, &counter);
    const Drag = struct {
        var moved = false;
        fn begin(_: ?*anyopaque) bool {
            return moved;
        }
    };
    ui.ix.host.begin_window_drag = Drag.begin;
    // press without moving: the modal drag returns unmoved -> click
    ui.ix.pointerDown(10, 10, 0, .{});
    try std.testing.expectEqual(@as(u32, 1), counter.n);
    try std.testing.expectEqual(@as(u8, 0), ui.ix.buttons);
    try std.testing.expect(!ui.doc.node(p).state.active);
    // dragged: no click, and no press state left behind
    Drag.moved = true;
    ui.ix.pointerDown(10, 10, 0, .{});
    try std.testing.expectEqual(@as(u32, 1), counter.n);
    try std.testing.expectEqual(@as(u8, 0), ui.ix.buttons);
    try std.testing.expect(!ui.doc.node(p).state.active);
    try std.testing.expectEqual(dom.null_id, ui.ix.down_target);
}

test "autofocus focuses an inserted element once" {
    const ui = try testUi("<style>body { margin: 0 }</style><div id=\"host\"></div>");
    defer ui.destroy();
    const host = try style_mod.querySelector(ui.doc, ui.doc.root, "#host");
    const wrap = try ui.doc.createElement("div");
    const input = try ui.doc.createElement("input");
    try ui.doc.setAttribute(input, "autofocus", "");
    ui.doc.appendChild(wrap, input);
    ui.doc.appendChild(host, wrap);
    _ = try ui.update();
    try std.testing.expectEqual(input, ui.doc.focused);
    // only on insertion: blurring and updating again doesn't refocus
    ui.ix.blur();
    _ = try ui.update();
    try std.testing.expectEqual(dom.null_id, ui.doc.focused);
    // an autofocus element removed before the update is ignored
    const other = try ui.doc.createElement("input");
    try ui.doc.setAttribute(other, "autofocus", "");
    ui.doc.appendChild(host, other);
    ui.destroyNode(other);
    _ = try ui.update();
    try std.testing.expectEqual(dom.null_id, ui.doc.focused);
}

test "checkbox, label and typing" {
    const ui = try testUi(
        \\<style>body { margin: 0; font-size: 10px }</style>
        \\<label id="l"><input type="checkbox" id="c"> Remember</label><br><input id="t" value="ab">
    );
    defer ui.destroy();
    const c = try style_mod.querySelector(ui.doc, ui.doc.root, "#c");
    const t = try style_mod.querySelector(ui.doc, ui.doc.root, "#t");
    // click the checkbox
    ui.ix.click(c, 0, 0, .{}, 1);
    try std.testing.expect(ui.doc.node(c).state.checked);
    // clicking the label toggles it back
    ui.ix.click(try style_mod.querySelector(ui.doc, ui.doc.root, "#l"), 0, 0, .{}, 1);
    try std.testing.expect(!ui.doc.node(c).state.checked);
    // focus the text input and type
    ui.ix.focus(t, false);
    ui.ix.textInput("cd");
    try std.testing.expectEqualStrings("abcd", ui.ix.value(t));
    ui.ix.keyDown("ArrowLeft", .{});
    ui.ix.keyDown("Backspace", .{});
    try std.testing.expectEqualStrings("abd", ui.ix.value(t));
    ui.ix.keyDown("a", .{ .meta = true, .ctrl = true });
    ui.ix.textInput("z");
    try std.testing.expectEqualStrings("z", ui.ix.value(t));
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true });
    try std.testing.expectEqualStrings("abd", ui.ix.value(t));
    _ = try ui.update();
    // tab navigation goes checkbox -> text input
    ui.ix.blur();
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(c, ui.doc.focused);
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(t, ui.doc.focused);
}

test "range track clicks and captured drags update value and commit once" {
    const ui = try testUi(
        \\<style>body { margin: 0 } input { display: block; margin: 0; width: 200px; height: 16px }</style>
        \\<input type="range" id="r" value="25">
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    var inputs = Counter{};
    var changes = Counter{};
    _ = try ui.ix.addListener(r, .input, Counter.cb, &inputs);
    _ = try ui.ix.addListener(r, .change, Counter.cb, &changes);
    ui.ix.pointerDown(146, 8, 0, .{});
    try std.testing.expectEqualStrings("75", ui.ix.value(r));
    try std.testing.expectEqual(r, ui.doc.focused);
    try std.testing.expectEqual(@as(u32, 1), inputs.n);
    try std.testing.expectEqual(@as(u32, 0), changes.n);
    _ = try ui.update();
    // Dragging away from the track keeps the original range captured.
    ui.ix.pointerMove(250, 80, .{});
    try std.testing.expectEqualStrings("100", ui.ix.value(r));
    ui.ix.pointerMove(-50, 80, .{});
    try std.testing.expectEqualStrings("0", ui.ix.value(r));
    ui.ix.pointerUp(100, 80, 0, .{});
    try std.testing.expectEqualStrings("50", ui.ix.value(r));
    try std.testing.expectEqual(@as(u32, 4), inputs.n);
    try std.testing.expectEqual(@as(u32, 1), changes.n);
    ui.ix.pointerMove(190, 8, .{});
    try std.testing.expectEqualStrings("50", ui.ix.value(r));
    try std.testing.expectEqual(dom.null_id, ui.ix.drag_range);
}

test "range thumb grabs preserve offset and secondary clicks do not change it" {
    const ui = try testUi(
        \\<style>body { margin: 0 } input { display: block; margin: 0; width: 200px; height: 16px }</style>
        \\<input type="range" id="r" value="50">
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    ui.ix.pointerDown(105, 8, 0, .{});
    try std.testing.expectEqualStrings("50", ui.ix.value(r));
    ui.ix.pointerMove(141, 8, .{});
    try std.testing.expectEqualStrings("70", ui.ix.value(r));
    ui.ix.pointerUp(141, 8, 0, .{});
    ui.ix.pointerDown(10, 8, 2, .{});
    ui.ix.pointerMove(50, 8, .{});
    ui.ix.pointerUp(50, 8, 2, .{});
    try std.testing.expectEqualStrings("70", ui.ix.value(r));
}

test "range controlled values share min max and step rules with painting" {
    const ui = try testUi(
        \\<style>body { margin: 0 } input { display: block; margin: 0; width: 200px; height: 16px }</style>
        \\<input type="range" id="r" min="10" max="20" step="2" value="10">
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    try ui.ix.setValue(r, "15");
    try std.testing.expectEqualStrings("16", ui.ix.value(r));
    try std.testing.expectEqualStrings("16", ui.doc.node(r).getAttr(ui.doc.atoms.value).?);
    try std.testing.expect(!ui.ix.edits.contains(r));
    _ = try ui.update();
    var thumb_found = false;
    for (ui.dl.cmds.items) |cmd| switch (cmd) {
        .rect => |rect| if (rect.rect.w == 16 and rect.rect.h == 16) {
            try std.testing.expectApproxEqAbs(@as(f32, 110.4), rect.rect.x, 0.01);
            thumb_found = true;
        },
        else => {},
    };
    try std.testing.expect(thumb_found);
    ui.ix.pointerDown(190, 8, 0, .{});
    ui.ix.pointerUp(190, 8, 0, .{});
    try std.testing.expectEqualStrings("20", ui.ix.value(r));
    try ui.doc.setAttribute(r, "step", "0.25");
    try ui.ix.setValue(r, "12.37");
    try std.testing.expectEqualStrings("12.25", ui.ix.value(r));
    try ui.doc.setAttribute(r, "step", "any");
    try ui.ix.setValue(r, "12.375");
    try std.testing.expectEqualStrings("12.375", ui.ix.value(r));
    try ui.ix.setValue(r, "1000");
    try std.testing.expectEqualStrings("20", ui.ix.value(r));
    try ui.ix.setValue(r, "nan");
    try std.testing.expectEqualStrings("15", ui.ix.value(r));
    try ui.doc.setAttribute(r, "max", "5");
    try ui.ix.setValue(r, "15");
    try std.testing.expectEqualStrings("10", ui.ix.value(r));
}

test "range disabled and prevented presses do not start a drag" {
    const ui = try testUi(
        \\<style>body { margin: 0 } input { display: block; margin: 0; width: 200px; height: 16px }</style>
        \\<input type="range" id="r" value="25" disabled>
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    ui.ix.pointerDown(146, 8, 0, .{});
    ui.ix.pointerMove(192, 8, .{});
    ui.ix.pointerUp(192, 8, 0, .{});
    try std.testing.expectEqualStrings("25", ui.ix.value(r));
    try ui.doc.removeAttribute(r, "disabled");
    const Prevent = struct {
        fn cb(_: ?*anyopaque, ev: *events.Event) void {
            ev.preventDefault();
        }
    };
    _ = try ui.ix.addListener(r, .pointerdown, Prevent.cb, null);
    ui.ix.pointerDown(146, 8, 0, .{});
    ui.ix.pointerMove(192, 8, .{});
    ui.ix.pointerUp(192, 8, 0, .{});
    try std.testing.expectEqualStrings("25", ui.ix.value(r));
    try std.testing.expectEqual(dom.null_id, ui.ix.drag_range);
}

test "range drag follows CSS transforms and ancestor scrolling" {
    const ui = try testUi(
        \\<style>body { margin: 0 } #s { position: relative; width: 400px; height: 120px; overflow: auto }
        \\#content { height: 300px } input { position: absolute; left: 20px; top: 100px; display: block; margin: 0;
        \\width: 200px; height: 16px; transform-origin: 0 0; transform: translateX(10px) scaleX(1.5) }</style>
        \\<div id="s"><div id="content"><input type="range" id="r" value="25"></div></div>
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    const s = ui.doc.elementById("s");
    _ = ui.ix.scrollBy(s, 0, 80);
    _ = try ui.update();
    try std.testing.expectEqual(r, ui.ix.hitTest(249, 28));
    ui.ix.pointerDown(249, 28, 0, .{});
    try std.testing.expectEqualStrings("75", ui.ix.value(r));
    ui.ix.pointerMove(500, 200, .{});
    try std.testing.expectEqualStrings("100", ui.ix.value(r));
    ui.ix.pointerUp(500, 200, 0, .{});
}

test "range removal during input releases its captured drag" {
    const ui = try testUi(
        \\<style>body { margin: 0 } input { display: block; margin: 0; width: 200px; height: 16px }</style>
        \\<input type="range" id="r" value="25">
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    const Remove = struct {
        fn cb(ctx: ?*anyopaque, ev: *events.Event) void {
            const owner: *Ui = @ptrCast(@alignCast(ctx.?));
            owner.destroyNode(ev.target);
        }
    };
    _ = try ui.ix.addListener(r, .input, Remove.cb, ui);
    ui.ix.pointerDown(146, 8, 0, .{});
    ui.ix.pointerMove(250, 80, .{});
    ui.ix.pointerUp(250, 80, 0, .{});
    try std.testing.expectEqual(dom.null_id, ui.ix.drag_range);
    try std.testing.expect(ui.doc.get(r) == null);
}

test "image invalidation follows reused DOM slots" {
    const ui = try testUi("<div></div>");
    defer ui.destroy();
    const old = try ui.doc.createElement("div");
    ui.doc.destroy(old);
    const id = try ui.doc.createElement("img");
    try std.testing.expect(id != old);
    try ui.doc.setAttribute(id, "src", "slot:test");
    ui.doc.appendChild(ui.doc.documentElement(), id);
    try ui.images.setPixels("slot:test", 1, 1, &.{ 255, 255, 255, 255 });
    ui.images.removePixels("slot:test");
}

test "wheel scrolls overflow containers" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .s { height: 100px; overflow: auto } .c { height: 500px }</style>
        \\<div class="s" id="s"><div class="c"></div></div>
    );
    defer ui.destroy();
    const s = try style_mod.querySelector(ui.doc, ui.doc.root, "#s");
    ui.ix.wheel(10, 10, 0, 50, .{});
    try std.testing.expectEqual(@as(f32, 50), ui.doc.node(s).scroll_y);
    ui.ix.wheel(10, 10, 0, 1000, .{});
    try std.testing.expectEqual(@as(f32, 400), ui.doc.node(s).scroll_y);
    try std.testing.expect(!ui.ix.scrollTo(s, 10, 999));
    try std.testing.expect(ui.ix.scrollTo(s, 0, -1));
    try std.testing.expectEqual(@as(f32, 0), ui.doc.node(s).scroll_y);
    try std.testing.expect(!ui.ix.scrollTo(s, 0, std.math.nan(f32)));
}

test "css transitions and keyframes" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .b { width: 100px; height: 40px; opacity: 1; transition: opacity 1s linear, width 1s linear }
        \\ .b.off { opacity: 0; width: 200px }
        \\ @keyframes pulse { from { opacity: 1 } 50% { opacity: .2 } to { opacity: 1 } }
        \\ .k { animation: pulse 2s linear infinite; width: 10px; height: 10px }</style>
        \\<div class="b" id="b"></div><div class="k" id="k"></div>
    );
    defer ui.destroy();
    const b = try style_mod.querySelector(ui.doc, ui.doc.root, "#b");
    const k = try style_mod.querySelector(ui.doc, ui.doc.root, "#k");
    try ui.doc.setAttribute(b, "class", "b off");
    ui.tick(0.0);
    _ = try ui.update();
    ui.tick(0.5);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), style_mod.of(ui.doc, b).opacity, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 150), layout.boxOfNode(ui.doc.node(b)).?.w, 0.5);
    try std.testing.expect(ui.wantsFrames());
    // keyframes at t=0.5s of 2s: halfway to the 50% keyframe -> 0.6
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), style_mod.of(ui.doc, k).opacity, 0.02);
    // interrupt: go back; starts from the current value 0.5
    try ui.doc.setAttribute(b, "class", "b");
    _ = try ui.update();
    ui.tick(1.0);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), style_mod.of(ui.doc, b).opacity, 0.01);
    ui.tick(2.0);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 100), layout.boxOfNode(ui.doc.node(b)).?.w, 0.5);
}

test "preferred text scale reflows opted-in styles once without changing display density" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>
        \\:root { --scale: env(preferred-text-scale, 1); font-size: calc(1rem * var(--scale)); }
        \\#copy { font-size: 125%; line-height: 1.25; }
        \\#caption { font-size: clamp(12px, calc(14px * env(preferred-text-scale)), 22px); }
        \\#code { font-size: 13px; }
        \\</style><div id="copy">Welcome</div><div id="caption">Details</div><div id="code">Terminal</div>
    );
    defer ui.destroy();
    const copy = ui.doc.elementById("copy");
    const caption = ui.doc.elementById("caption");
    const code = ui.doc.elementById("code");
    try t.expectEqual(@as(f32, 20), style_mod.of(ui.doc, copy).font_size);
    ui.resize(400, 300, 3);
    _ = try ui.update();
    for ([_]f32{ 1.5, 2, 0.75, 1 }, [_]f32{ 21, 22, 12, 14 }) |scale, capped| {
        try t.expect(ui.setPreferredTextScale(scale));
        try t.expect(try ui.update());
        try t.expectEqual(@as(f32, 20) * scale, style_mod.of(ui.doc, copy).font_size);
        try t.expectEqual(@as(f32, 25) * scale, layout.boxOfNode(ui.doc.node(copy)).?.h);
        try t.expectEqual(capped, style_mod.of(ui.doc, caption).font_size);
        try t.expectEqual(@as(f32, 13), style_mod.of(ui.doc, code).font_size);
        try t.expectEqual(@as(f32, 3), ui.scale);
        try t.expect(!ui.setPreferredTextScale(scale));
        try t.expect(!try ui.update());
    }
}

test "preferred text scale stays dormant until a matching rule reads it" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>#copy {font-size: 16px}
        \\#copy.large {font-size: calc(16px * env(preferred-text-scale))}</style>
        \\<div id="copy">Welcome</div>
    );
    defer ui.destroy();
    const copy = ui.doc.elementById("copy");
    const version = ui.doc.version;
    for ([_]f32{ 1.25, 0, -1, std.math.inf(f32), std.math.nan(f32) }) |scale| {
        try t.expect(!ui.setPreferredTextScale(scale));
        try t.expect(!ui.doc.needs_paint and !try ui.update());
    }
    try t.expectEqual(version, ui.doc.version);
    try ui.doc.setAttribute(copy, "class", "large");
    try t.expect(try ui.update());
    try t.expectEqual(@as(f32, 20), style_mod.of(ui.doc, copy).font_size);
}

test "reduced motion wakes an idle UI once and updates CSS media queries" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>#b { height: 10px }
        \\ @media (prefers-reduced-motion: no-preference) { #b { width: 40px } }
        \\ @media (prefers-reduced-motion: reduce) { #b { width: 80px } }</style>
        \\<div id="b"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    try t.expectEqual(@as(f32, 40), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expect(!ui.wantsFrames() and !ui.doc.needs_paint);
    try t.expect(!ui.setReducedMotion(false));
    try t.expect(!ui.doc.needs_paint);
    try t.expect(ui.setReducedMotion(true));
    try t.expect(ui.doc.needs_paint);
    try t.expect(try ui.update());
    try t.expectEqual(@as(f32, 80), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expect(!ui.wantsFrames());
    const version = ui.doc.version;
    try t.expect(!ui.setReducedMotion(true));
    try t.expect(!ui.doc.needs_paint);
    try t.expect(!try ui.update());
    try t.expectEqual(version, ui.doc.version);
    try t.expect(ui.setReducedMotion(false));
    try t.expect(try ui.update());
    try t.expectEqual(@as(f32, 40), layout.boxOfNode(ui.doc.node(b)).?.w);
}

test "reduced motion settles in-flight CSS transitions and suppresses new ones until restored" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>.b { width: 100px; height: 10px; opacity: 1; transition: width 10s linear, opacity 10s linear }
        \\ .b.off { width: 200px; opacity: 0 }</style>
        \\<div id="b" class="b"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    try ui.doc.setAttribute(b, "class", "b off");
    _ = try ui.update();
    ui.tick(1);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 110), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expectApproxEqAbs(@as(f32, 0.9), style_mod.of(ui.doc, b).opacity, 0.01);
    try t.expect(ui.wantsFrames());
    try t.expect(ui.setReducedMotion(true));
    try t.expect(try ui.update());
    try t.expectEqual(@as(f32, 200), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expectEqual(@as(f32, 0), style_mod.of(ui.doc, b).opacity);
    try t.expect(!ui.wantsFrames());
    try t.expect(!try ui.update());
    try ui.doc.setAttribute(b, "class", "b");
    _ = try ui.update();
    try t.expectEqual(@as(f32, 100), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, b).opacity);
    try t.expect(!ui.wantsFrames());
    try t.expect(ui.setReducedMotion(false));
    try ui.doc.setAttribute(b, "class", "b off");
    _ = try ui.update();
    ui.tick(6);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.5), style_mod.of(ui.doc, b).opacity, 0.01);
    try t.expect(ui.wantsFrames());
}

test "restoring motion after idle starts new transitions and media keyframes at the current tick" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes reveal { from { opacity: 0 } to { opacity: 1 } }
        \\ #b { width: 30px; height: 10px; transition: width 2s linear }
        \\ @media (prefers-reduced-motion: no-preference) {
        \\   #b { width: 130px; animation: reveal 2s linear forwards }
        \\ }</style><div id="b"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    try t.expect(ui.setReducedMotion(true));
    ui.tick(1);
    _ = try ui.update();
    try t.expect(!ui.wantsFrames());
    try t.expectEqual(@as(f32, 30), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expect(ui.setReducedMotion(false));
    for ([_]f64{ 100, 101, 102 }, [_]f32{ 0, 0.5, 1 }) |now, phase| {
        ui.tick(now);
        _ = try ui.update();
        try t.expectApproxEqAbs(phase, style_mod.of(ui.doc, b).opacity, 0.01);
        try t.expectApproxEqAbs(30 + 100 * phase, layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
        try t.expectEqual(phase < 1, ui.wantsFrames());
    }
}

test "a class change after idle starts CSS at the current tick without freezing a spring" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes fade { from { opacity: 1 } to { opacity: 0 } }
        \\ #b { width: 20px; height: 10px; transition: width 2s linear }
        \\ #b.on { width: 60px; animation: fade 2s linear }</style>
        \\<div id="b"></div><div id="spring"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    const spring = ui.doc.elementById("spring");
    ui.tick(1);
    _ = try ui.update();
    try t.expect(!ui.wantsFrames());
    try ui.animator.springTo(spring, .opacity, .{ .num = 0 }, .{});
    try ui.doc.setAttribute(b, "class", "on");
    ui.tick(100);
    _ = try ui.update();
    try t.expectEqual(@as(f32, 20), layout.boxOfNode(ui.doc.node(b)).?.w);
    try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, b).opacity);
    try t.expect(style_mod.of(ui.doc, spring).opacity < 1);
    ui.tick(101);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 40), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expectApproxEqAbs(@as(f32, 0.5), style_mod.of(ui.doc, b).opacity, 0.01);
}

test "built-in components settle on reduced motion without replaying old entrances" {
    const t = std.testing;
    const ui = try testUi(
        \\<div class="eb-spinner"></div>
        \\<div id="skeleton" class="eb-skeleton"></div>
        \\<div id="toast" class="eb-toast"></div>
        \\<div class="eb-popover"><div id="pop"></div></div>
        \\<div id="overlay" class="eb-overlay"><div id="dialog" class="eb-dialog"></div></div>
    );
    defer ui.destroy();
    try ui.useComponents();
    ui.tick(1);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    ui.tick(1.05);
    _ = try ui.update();
    try t.expect(style_mod.of(ui.doc, ui.doc.elementById("toast")).opacity < 1);
    try t.expect(ui.setReducedMotion(true));
    _ = try ui.update();
    try t.expect(!ui.wantsFrames());
    for ([_][]const u8{ "skeleton", "toast", "pop", "overlay", "dialog" }) |id| {
        try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, ui.doc.elementById(id)).opacity);
    }
    ui.tick(20);
    try t.expect(ui.setReducedMotion(false));
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    for ([_][]const u8{ "toast", "pop", "overlay", "dialog" }) |id| {
        try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, ui.doc.elementById(id)).opacity);
    }
}

test "reduced motion preserves authored keyframes, springs and caret deadlines" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes fade { from { opacity: 1 } to { opacity: 0 } }
        \\ #fade { animation: fade 2s linear infinite }
        \\ @media (prefers-reduced-motion: no-preference) { #optional { animation: fade 2s linear infinite } }</style>
        \\<div id="fade"></div><div id="optional"></div><div id="spring"></div><input id="text">
    );
    defer ui.destroy();
    ui.host_ticks_caret = true;
    ui.ix.focus(ui.doc.elementById("text"), true);
    ui.ix.textInput("a");
    const spring = ui.doc.elementById("spring");
    try ui.animator.springTo(spring, .opacity, .{ .num = 0 }, .{});
    ui.tick(0.2);
    _ = try ui.update();
    ui.tick(0.25);
    _ = try ui.update();
    const optional = ui.doc.elementById("optional");
    try t.expect(style_mod.of(ui.doc, optional).opacity < 1);
    const delay = ui.caretBlinkDelay();
    try t.expect(delay != null);
    try t.expect(ui.setReducedMotion(true));
    _ = try ui.update();
    try t.expectEqual(delay, ui.caretBlinkDelay());
    try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, optional).opacity);
    try t.expect(style_mod.of(ui.doc, spring).opacity < 1);
    ui.tick(1);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.5), style_mod.of(ui.doc, ui.doc.elementById("fade")).opacity, 0.01);
    try t.expect(ui.wantsFrames());
}

test "paused CSS keyframes hold their sample without frames and resume through the finite end" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes grow {
        \\   from { width: 100px; transform: translateX(0px) }
        \\   to { width: 200px; transform: translateX(40px) }
        \\ }
        \\ #b { height: 10px; animation: grow 4s linear forwards }
        \\ #b.held { animation: grow 4s linear forwards paused }</style>
        \\<div id="b"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    ui.tick(1);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    try t.expectApproxEqAbs(@as(f32, 125), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try ui.doc.setAttribute(b, "class", "held");
    _ = try ui.update();
    try t.expect(!ui.wantsFrames());
    // Other host updates can reset the frame arena while the run is paused.
    for ([_]f64{ 2, 8, 64 }) |now| {
        ui.tick(now);
        try t.expect(!try ui.update());
        try t.expectApproxEqAbs(@as(f32, 125), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
        try t.expectApproxEqAbs(@as(f32, 10), style_mod.of(ui.doc, b).transform[0].translate.x.px, 0.01);
        try t.expect(!ui.wantsFrames());
    }
    // No ticks at all between the last paused frame and resuming.
    try ui.doc.setAttribute(b, "class", "");
    ui.tick(100);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    try t.expectApproxEqAbs(@as(f32, 125), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    ui.tick(102);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 175), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    ui.tick(103);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 200), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expect(!ui.wantsFrames());
}

test "a paused animation leaves its sibling running and stays asleep when the sibling finishes" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes fade { from { opacity: 1 } to { opacity: 0 } }
        \\ @keyframes grow { from { width: 100px } to { width: 200px } }
        \\ #b { height: 10px; animation: fade 4s linear infinite, grow 2s linear forwards }
        \\ @media (prefers-reduced-motion: reduce) {
        \\   #b { animation: fade 4s linear infinite paused, grow 2s linear forwards }
        \\ }</style><div id="b"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    ui.tick(0.5);
    _ = try ui.update();
    try t.expect(ui.setReducedMotion(true));
    _ = try ui.update();
    ui.tick(1);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.875), style_mod.of(ui.doc, b).opacity, 0.01);
    try t.expectApproxEqAbs(@as(f32, 150), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expect(ui.wantsFrames());
    ui.tick(2);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.875), style_mod.of(ui.doc, b).opacity, 0.01);
    try t.expectApproxEqAbs(@as(f32, 200), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expect(!ui.wantsFrames());
    const epoch = ui.doc.layout_epoch;
    ui.tick(3);
    try t.expect(!try ui.update());
    try t.expectEqual(epoch, ui.doc.layout_epoch);
    try t.expectApproxEqAbs(@as(f32, 200), layout.boxOfNode(ui.doc.node(b)).?.w, 0.01);
    try t.expect(ui.setReducedMotion(false));
    ui.tick(10);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    ui.tick(10.5);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.75), style_mod.of(ui.doc, b).opacity, 0.01);
}

test "non-filling keyframes restore the cascade before a paused sibling lets the UI sleep" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes fade { from { opacity: 1 } to { opacity: 0 } }
        \\ @keyframes grow {
        \\   from { width: 100px; transform: translateX(0px) }
        \\   to { width: 200px; transform: translateX(40px) }
        \\ }
        \\ div { width: 40px; height: 10px }
        \\ #b { animation: fade 4s linear infinite paused, grow 2s linear }
        \\ #c { animation: grow 2s linear backwards }</style>
        \\<div id="b"></div><div id="c"></div>
    );
    defer ui.destroy();
    const nodes = [_]dom.NodeId{ ui.doc.elementById("b"), ui.doc.elementById("c") };
    ui.tick(1);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    for (nodes) |id| try t.expectApproxEqAbs(@as(f32, 150), layout.boxOfNode(ui.doc.node(id)).?.w, 0.01);
    ui.tick(2);
    _ = try ui.update();
    // Follow the host's real scheduling decision. An unconditional extra
    // update would hide the last frame getting stuck at the endpoint.
    if (ui.wantsFrames()) {
        ui.tick(2.01);
        _ = try ui.update();
    }
    try t.expect(!ui.wantsFrames());
    for (nodes) |id| {
        try t.expectEqual(@as(f32, 40), layout.boxOfNode(ui.doc.node(id)).?.w);
        try t.expectEqual(@as(usize, 0), style_mod.of(ui.doc, id).transform.len);
    }
    const epoch = ui.doc.layout_epoch;
    ui.tick(3);
    try t.expect(!try ui.update());
    try t.expectEqual(epoch, ui.doc.layout_epoch);
}

test "an initially paused animation retains its delay and zero-duration runs never request frames" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>@keyframes fade { from { opacity: 1 } to { opacity: 0 } }
        \\ #b { animation: fade 4s linear 2s backwards paused }
        \\ #b.play { animation: fade 4s linear 2s backwards }
        \\ #zero { animation: fade 0s infinite }</style>
        \\<div id="b"></div><div id="zero"></div>
    );
    defer ui.destroy();
    const b = ui.doc.elementById("b");
    try t.expect(!ui.wantsFrames());
    try ui.doc.setAttribute(b, "class", "play");
    ui.tick(100);
    _ = try ui.update();
    try t.expect(ui.wantsFrames());
    ui.tick(101);
    _ = try ui.update();
    try t.expectEqual(@as(f32, 1), style_mod.of(ui.doc, b).opacity);
    ui.tick(103);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 0.75), style_mod.of(ui.doc, b).opacity, 0.01);
}

test "finished animations restore cascaded values without a restyle trigger" {
    const ui = try testUi(
        \\<style>body { margin: 0 }
        \\ @keyframes in { from { opacity: 0; transform: translateY(8px) scale(.98) } }
        \\ .t { width: 50px; height: 20px; box-shadow: 0 4px 12px rgba(0,0,0,.2); animation: in .2s ease-out }
        \\ .m { width: 50px; height: 20px; transform: translateX(0px); transition: transform .2s linear }
        \\ .m.on { transform: translateX(40px) }</style>
        \\<div class="t" id="t"></div><div class="m" id="m"></div>
    );
    defer ui.destroy();
    const t = try style_mod.querySelector(ui.doc, ui.doc.root, "#t");
    const m = try style_mod.querySelector(ui.doc, ui.doc.root, "#m");
    try ui.doc.setAttribute(m, "class", "m on");
    var now: f64 = 0;
    while (now < 0.6) : (now += 1.0 / 60.0) {
        ui.tick(now);
        _ = try ui.update();
    }
    const ts = style_mod.of(ui.doc, t);
    try std.testing.expectApproxEqAbs(@as(f32, 1), ts.opacity, 0.001);
    try std.testing.expectEqual(@as(usize, 0), ts.transform.len);
    try std.testing.expectEqual(@as(usize, 1), ts.box_shadow.len);
    try std.testing.expectApproxEqAbs(@as(f32, 12), ts.box_shadow[0].blur, 0.001);
    // the transition's end value is the cascaded one, not frame-arena data
    const ms = style_mod.of(ui.doc, m);
    try std.testing.expectEqual(@as(usize, 1), ms.transform.len);
    try std.testing.expect(!ui.wantsFrames());
}

test "opacity layers cover box-shadow and overflowing descendants" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .l { position: absolute; left: 50px; top: 50px; width: 100px; height: 40px; opacity: .5; box-shadow: 0 10px 20px #000 }
        \\ .o { position: absolute; left: 90px; top: 60px; width: 30px; height: 30px; background: red }</style>
        \\<div class="l"><div class="o"></div></div>
    );
    defer ui.destroy();
    var found = false;
    for (ui.dl.cmds.items) |c| switch (c) {
        .push_layer => |l| {
            found = true;
            // border box is 50..150 x 50..90; shadow reaches ~30px further down
            try std.testing.expect(l.bounds.y + l.bounds.h >= 90 + 10 + 25);
            try std.testing.expect(l.bounds.x <= 50 - 25);
            // the absolutely positioned child overflows to x = 170
            try std.testing.expect(l.bounds.x + l.bounds.w >= 170);
        },
        else => {},
    };
    try std.testing.expect(found);
}

test "springs" {
    const ui = try testUi(
        \\<style>body { margin: 0 } .b { width: 10px; height: 10px }</style><div class="b" id="b"></div>
    );
    defer ui.destroy();
    const b = try style_mod.querySelector(ui.doc, ui.doc.root, "#b");
    try ui.animator.springTo(b, .opacity, .{ .num = 0 }, .{});
    var t: f64 = 0;
    while (t < 3) : (t += 1.0 / 60.0) {
        ui.tick(t);
        _ = try ui.update();
    }
    try std.testing.expect(!ui.animator.active());
    try std.testing.expectApproxEqAbs(@as(f32, 0), style_mod.of(ui.doc, b).opacity, 0.001);
    // the resting value survives restyles
    ui.doc.markStyleDirty(b);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 0), style_mod.of(ui.doc, b).opacity, 0.001);
}

test "select popup" {
    const ui = try testUi(
        \\<style>body { margin: 0 }</style><select id="s"><option value="a">Alpha</option><option value="b" selected>Beta</option><option value="c">Gamma</option></select>
    );
    defer ui.destroy();
    const sel = try style_mod.querySelector(ui.doc, ui.doc.root, "#s");
    var counter = Counter{};
    _ = try ui.ix.addListener(sel, .change, Counter.cb, &counter);
    try std.testing.expectEqualStrings("b", ui.ix.value(sel));
    ui.ix.click(sel, 0, 0, .{}, 1);
    try std.testing.expect(ui.ix.popup != 0);
    _ = try ui.update();
    ui.ix.keyDown("ArrowDown", .{});
    ui.ix.keyDown("Enter", .{});
    try std.testing.expectEqual(@as(dom.NodeId, 0), ui.ix.popup);
    try std.testing.expectEqualStrings("c", ui.ix.value(sel));
    try std.testing.expectEqual(@as(u32, 1), counter.n);
    // clicking an option in the popup
    ui.ix.click(sel, 0, 0, .{}, 1);
    _ = try ui.update();
    const first = ui.doc.node(ui.ix.popup).first_child;
    const b = layout.boxOfNode(ui.doc.node(first)).?;
    const o = ui.ix.contentOrigin(first).?;
    _ = b;
    ui.ix.pointerDown(o[0] + 2, o[1] + 2, 0, .{});
    ui.ix.pointerUp(o[0] + 2, o[1] + 2, 0, .{});
    try std.testing.expectEqualStrings("a", ui.ix.value(sel));
}

test "nowrap shrink-to-fit boxes fit their text" {
    // spaces in nowrap text are not break opportunities, so they count
    // toward min-content (an absolutely positioned tooltip was too narrow)
    const ui = try testUi(
        \\<style>body { margin: 0; font-size: 14px } .h { position: relative; display: inline-flex; margin: 50px }
        \\ .t { position: absolute; left: 50%; bottom: 100%; transform: translateX(-50%); padding: 4px 8px; font-size: 12px; white-space: nowrap }
        \\ .w { position: absolute; left: 50%; top: 100%; padding: 4px 8px; font-size: 12px }</style>
        \\<div class="h"><button>Hover me</button><div class="t" id="t">Tooltips are CSS :hover</div><div class="w" id="w">wraps at spaces normally</div></div>
    );
    defer ui.destroy();
    const t = try style_mod.querySelector(ui.doc, ui.doc.root, "#t");
    const b = layout.boxOfNode(ui.doc.node(t)).?;
    var text_w: f32 = 0;
    for (b.inline_layout.?.frags) |f| text_w = @max(text_w, f.x + f.w);
    try std.testing.expect(b.w - b.padding.horizontal() >= text_w - 0.01);
    // normal white-space still shrinks to the widest word, not the sum
    const w = try style_mod.querySelector(ui.doc, ui.doc.root, "#w");
    const wl = layout.boxOfNode(ui.doc.node(w)).?.inline_layout.?;
    try std.testing.expect(wl.lines.len > 1);
}

test "keyboard slider steps, paging, endpoints, disabled and canceled keydown" {
    const ui = try testUi(
        \\<input type="range" min="-5" max="15" step="0.5" value="1" id="r">
        \\<input type="range" min="0" max="100" step="any" id="any">
    );
    defer ui.destroy();
    const r = ui.doc.elementById("r");
    var inputs = Counter{};
    var changes = Counter{};
    _ = try ui.ix.addListener(r, .input, Counter.cb, &inputs);
    _ = try ui.ix.addListener(r, .change, Counter.cb, &changes);
    ui.ix.keyDown("Tab", .{});
    for ([_][]const u8{ "ArrowUp", "ArrowRight", "ArrowLeft", "ArrowDown", "PageUp", "PageDown", "Home", "End", "End", "ArrowUp" }, [_][]const u8{ "1.5", "2", "1.5", "1", "3", "1", "-5", "15", "15", "15" }) |k, expected| {
        ui.ix.keyDown(k, .{});
        try std.testing.expectEqualStrings(expected, ui.ix.value(r));
    }
    try ui.doc.setAttribute(r, "disabled", "");
    ui.ix.keyDown("Home", .{});
    try ui.doc.removeAttribute(r, "disabled");
    _ = try ui.ix.addListener(r, .keydown, struct {
        fn cb(_: ?*anyopaque, ev: *events.Event) void {
            ev.preventDefault();
        }
    }.cb, null);
    ui.ix.keyDown("Home", .{});
    try std.testing.expectEqualStrings("15", ui.ix.value(r));
    try std.testing.expectEqual(@as(u32, 8), inputs.n);
    try std.testing.expectEqual(inputs.n, changes.n);
    const any = ui.doc.elementById("any");
    ui.ix.focus(any, true);
    ui.ix.keyDown("ArrowLeft", .{});
    try std.testing.expectEqualStrings("49", ui.ix.value(any));
}

test "keyboard radio groups use one tab stop, wrap and respect forms" {
    const ui = try testUi(
        \\<form id="f"><input type="radio" name="x" id="a"><input type="radio" name="x" disabled>
        \\<input type="radio" name="x" style="display:none"><input type="radio" name="x" id="b" checked></form>
        \\<form><input type="radio" name="x" id="other" checked></form>
        \\<input type="radio" form="f" id="c" name="x">
        \\<input type="submit" id="submit">
    );
    defer ui.destroy();
    const a = ui.doc.elementById("a");
    const b = ui.doc.elementById("b");
    const c = ui.doc.elementById("c");
    const other = ui.doc.elementById("other");
    var changes = Counter{};
    _ = try ui.ix.addListener(a, .change, Counter.cb, &changes);
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(b, ui.doc.focused);
    ui.ix.keyDown("ArrowLeft", .{});
    try std.testing.expectEqual(a, ui.doc.focused);
    try std.testing.expect(ui.doc.node(a).state.focus_visible);
    try std.testing.expect(ui.doc.node(a).state.checked);
    try std.testing.expect(!ui.doc.node(b).state.checked);
    try std.testing.expect(ui.doc.node(other).state.checked);
    ui.ix.keyDown("ArrowUp", .{});
    try std.testing.expectEqual(c, ui.doc.focused);
    ui.ix.keyDown("ArrowRight", .{});
    try std.testing.expectEqual(a, ui.doc.focused);
    try std.testing.expectEqual(@as(u32, 2), changes.n);
    ui.ix.keyDown("ArrowDown", .{});
    try std.testing.expectEqual(b, ui.doc.focused);
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(other, ui.doc.focused);
    ui.ix.keyDown("Tab", .{ .shift = true });
    try std.testing.expectEqual(b, ui.doc.focused);
    ui.ix.keyDown("Tab", .{ .shift = true });
    const submit = ui.doc.elementById("submit");
    try std.testing.expectEqual(submit, ui.doc.focused);
    var clicks = Counter{};
    _ = try ui.ix.addListener(submit, .click, Counter.cb, &clicks);
    ui.ix.keyDown("Enter", .{});
    try std.testing.expectEqual(@as(u32, 1), clicks.n);
}

test "keyboard select skips disabled options, exits on Tab and activates custom buttons" {
    const ui = try testUi(
        \\<select id="s"><option disabled>X</option><option selected>A</option><option disabled>X</option><option>B</option><option disabled>X</option></select>
        \\<div role="button" tabindex="0" id="btn">Do it</div>
    );
    defer ui.destroy();
    const s = ui.doc.elementById("s");
    const btn = ui.doc.elementById("btn");
    ui.ix.focus(s, false);
    ui.ix.keyDown("Enter", .{});
    try std.testing.expect(ui.doc.node(s).state.focus_visible);
    ui.ix.keyDown("ArrowDown", .{});
    try std.testing.expectEqual(@as(usize, 3), ui.ix.popup_index);
    ui.ix.keyDown("ArrowUp", .{});
    try std.testing.expectEqual(@as(usize, 1), ui.ix.popup_index);
    ui.ix.keyDown("End", .{});
    try std.testing.expectEqual(@as(usize, 3), ui.ix.popup_index);
    ui.ix.keyDown("Home", .{});
    try std.testing.expectEqual(@as(usize, 1), ui.ix.popup_index);
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(dom.null_id, ui.ix.popup);
    try std.testing.expectEqual(btn, ui.doc.focused);
    var clicks = Counter{};
    _ = try ui.ix.addListener(btn, .click, Counter.cb, &clicks);
    ui.ix.keyDown(" ", .{});
    ui.ix.keyDown("Enter", .{});
    try ui.doc.setAttribute(btn, "aria-disabled", "true");
    ui.ix.keyDown("Enter", .{});
    try std.testing.expectEqual(@as(u32, 2), clicks.n);
}

test "code editor block indentation keeps reversed UTF-8 selection, undo, escape and Tab" {
    const ui = try testUi(
        \\<textarea data-code-editor id="src">α
        \\two
        \\end</textarea><button id="next">Run</button>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.focus(id, true);
    const e = try ui.ix.editState(id);
    var inputs = Counter{};
    _ = try ui.ix.addListener(id, .input, Counter.cb, &inputs);
    e.anchor = 7;
    e.caret = 0;
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqualStrings("  α\n  two\nend", ui.ix.value(id));
    try std.testing.expectEqual(@as(u32, 11), e.anchor);
    try std.testing.expectEqual(@as(u32, 2), e.caret);
    ui.ix.keyDown("Tab", .{ .shift = true });
    try std.testing.expectEqualStrings("α\ntwo\nend", ui.ix.value(id));
    try std.testing.expectEqual(@as(u32, 2), inputs.n);
    ui.ix.keyDown("z", .{ .ctrl = true, .meta = true });
    try std.testing.expectEqualStrings("  α\n  two\nend", ui.ix.value(id));
    try std.testing.expectEqual(@as(u32, 11), e.anchor);
    ui.ix.keyDown("Escape", .{});
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqual(ui.doc.elementById("next"), ui.doc.focused);
}

test "code editor no wrap, caret reveal, wheel, blank lines and Tab stops" {
    const ui = try testUi(
        \\<textarea id="src" data-code-editor data-indent-size="4" style="width:80px;height:50px;display:block;font-size:12px;line-height:16px;padding:0;border:0"></textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.focus(id, true);
    ui.ix.textInput("a");
    ui.ix.keyDown("Tab", .{});
    try std.testing.expectEqualStrings("a   ", ui.ix.value(id));
    ui.ix.textInput("this is a very long line which would wrap in an ordinary textarea");
    _ = try ui.update();
    const n = ui.doc.node(id);
    const box = layout.boxOfNode(n).?;
    try std.testing.expectEqual(@as(usize, 1), box.inline_layout.?.lines.len);
    try std.testing.expect(n.scroll_x > 0);
    try std.testing.expect(ui.ix.scrollBy(id, -10000, 0));
    _ = try ui.update();
    try std.testing.expectEqual(@as(f32, 0), n.scroll_x);
    ui.ix.textInput("\n\n\n\n");
    _ = try ui.update();
    const il = box.inline_layout.?;
    try std.testing.expectEqual(@as(usize, 5), il.lines.len);
    try std.testing.expect(n.scroll_y > 0);
    const end = ui.ix.value(id).len;
    try std.testing.expectEqual(end, il.offsetAt(id, 0, il.lines[4].y + 2).?.int());
    ui.ix.keyDown("ArrowUp", .{});
    try std.testing.expectEqual(end - 1, (try ui.ix.editState(id)).caret);
    ui.ix.textInput("  hello");
    ui.ix.keyDown("Enter", .{});
    try std.testing.expect(std.mem.endsWith(u8, ui.ix.value(id), "  hello\n  \n"));
}

test "code editor groups sustained typing even across a pause and splits on a new word" {
    const ui = try testUi("<textarea id='src' data-code-editor></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.focus(id, true);
    const e = try ui.ix.editState(id);
    const primary = events.Modifiers{ .meta = true, .ctrl = true };
    const word = "autocomplete";
    // Typing lasts longer than a second, but each key is only 125 ms apart.
    for (0..word.len) |i| {
        ui.tick(ui.now + 0.125);
        ui.ix.textInput(word[i .. i + 1]);
    }
    try std.testing.expectEqual(1, e.undo.items.len);
    ui.tick(ui.now + 3.2);
    ui.ix.textInput("d");
    try std.testing.expectEqual(1, e.undo.items.len);
    ui.ix.textInput(" ");
    ui.ix.textInput("x");
    try std.testing.expectEqual(2, e.undo.items.len);
    ui.ix.keyDown("z", primary);
    try std.testing.expectEqualStrings(word ++ "d", ui.ix.value(id));
    ui.ix.keyDown("z", primary);
    try std.testing.expectEqualStrings("", ui.ix.value(id));
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true, .shift = true });
    try std.testing.expectEqualStrings(word ++ "d", ui.ix.value(id));
    ui.ix.textInput("s");
    try std.testing.expectEqual(0, e.redo.items.len);
    ui.ix.keyDown("z", primary);
    try std.testing.expectEqualStrings(word ++ "d", ui.ix.value(id));
}

test "code editor bounds snapshot bytes and resets existing history on document switch" {
    const ui = try testUi(
        \\<textarea id="src" data-code-editor></textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    const text = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    try ui.ix.setValue(id, text);
    ui.ix.focus(id, true);
    const e = try ui.ix.editState(id);
    // Each paste is a separate edit, forcing eviction at the byte budget.
    for (0..12) |_| ui.ix.pasteText("a");
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true });
    try std.testing.expectEqual(text.len + 11, ui.ix.value(id).len);
    var bytes: usize = 0;
    for (e.undo.items) |s| bytes += s.text.len;
    for (e.redo.items) |s| bytes += s.text.len;
    try std.testing.expect(e.undo.items.len > 0 and e.redo.items.len > 0);
    try std.testing.expect(bytes <= events.Interaction.history_limit);
    try ui.ix.setValue(id, "new file");
    ui.ix.resetEditor(id);
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true });
    ui.ix.keyDown("y", .{ .meta = true, .ctrl = true });
    try std.testing.expectEqualStrings("new file", ui.ix.value(id));
    try std.testing.expectEqual(@as(u32, 0), e.caret);
    try std.testing.expectEqual(@as(u32, 0), e.anchor);
    try std.testing.expectEqualStrings("new file", e.focus_value);
}

test "code editor first click after unfocused wheel uses scrolled coordinates" {
    const ui = try testUi(
        \\<style>body { margin: 0 }</style>
        \\<textarea id="src" data-code-editor style="width:80px;height:45px;display:block;font-size:12px;line-height:16px;padding:0;border:0">one
        \\two
        \\three
        \\four
        \\five
        \\six</textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.resetEditor(id);
    try std.testing.expect(ui.ix.scrollBy(id, 0, 32));
    _ = try ui.update();
    ui.ix.pointerDown(1, 4, 0, .{});
    try std.testing.expectEqual(id, ui.doc.focused);
    try std.testing.expectEqual(@as(u32, 8), (try ui.ix.editState(id)).caret);
}

test "code editor switches syntax palettes with computed colors" {
    const ui = try testUi(
        \\<textarea data-code-editor data-language="ts" id="src">const x = 42; // note
        \\"Hello"</textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    const Case = struct { style: []const u8, colors: [5]u32 };
    for ([_]Case{
        .{ .style = "background:#fff;color:#202020", .colors = .{ 0x202020, 0x7228ac, 0x096536, 0xa23a02, 0x556570 } },
        .{ .style = "background:#fff;color:#000", .colors = .{ 0x000000, 0x520084, 0x004621, 0x7a2200, 0x344357 } },
        .{ .style = "background:#000;color:#fff", .colors = .{ 0xffffff, 0xffc4ff, 0x93ffbe, 0xffdf82, 0xc1d7ee } },
        .{ .style = "background:#1e1e1e;color:#d4d4d4", .colors = .{ 0xd4d4d4, 0xd8acff, 0x99e3b4, 0xffbc85, 0x99aaba } },
    }) |case| {
        try ui.doc.setAttribute(id, "style", case.style);
        _ = try ui.update();
        for (case.colors) |color| {
            for (ui.dl.cmds.items) |cmd| {
                if (cmd == .glyphs and cmd.glyphs.color.eql(geom.Color.hex(color))) break;
            } else return error.MissingTokenColor;
        }
    }
}

test "code editor colors code without moving glyphs or changing the caret" {
    const syntax = @import("code_syntax.zig");
    const ui = try testUi(
        \\<textarea data-code-editor id="src" style="color:white;background:#111">const α = 42; // note
        \\"Hello"</textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.focus(id, true);
    const before = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const before_caret = before.caretAt(id, .of(11)).?;
    const glyphs = try std.testing.allocator.dupe(@TypeOf(before.glyphs[0]), before.glyphs);
    defer std.testing.allocator.free(glyphs);
    try std.testing.expectEqual(0, before.syntax.len);
    try ui.doc.setAttribute(id, "data-language", "TS");
    _ = try ui.update();
    const after = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try std.testing.expectEqualDeep(glyphs, after.glyphs);
    try std.testing.expectEqual(before_caret, after.caretAt(id, .of(11)).?);
    var seen = [_]bool{ false, false, false, false, false };
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .glyphs) continue;
        for ([_]syntax.Kind{ .plain, .keyword, .string, .number, .comment }, 0..) |kind, i| {
            if (cmd.glyphs.color.eql(kind.color(geom.Color.white))) seen[i] = true;
        }
    }
    for (seen) |found| try std.testing.expect(found);
    try ui.ix.setValue(id, "/* open\nconst x = 9;");
    _ = try ui.update();
    for (layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.syntax) |kind| try std.testing.expectEqual(syntax.Kind.comment, kind);
    try ui.doc.setAttribute(id, "data-language", "unknown");
    _ = try ui.update();
    try std.testing.expectEqual(0, layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.syntax.len);
}

test "code editor tokenizer handles escaped strings, Rust lifetimes and nested comments, Zig builtins" {
    const syntax = @import("code_syntax.zig");
    const Case = struct { lang: syntax.Language, text: []const u8, key: []const u8, kind: syntax.Kind };
    for ([_]Case{
        .{ .lang = .rust, .text = "fn main<'a>() { /* outer /* nested */ fn */ }", .key = "nested", .kind = .comment },
        .{ .lang = .rust, .text = "&'a str; let mut x = 1", .key = "let", .kind = .keyword },
        .{ .lang = .zig, .text = "const x = @import(\"x\");", .key = "@import", .kind = .keyword },
        .{ .lang = .zig, .text = "const x = 0x2a;", .key = "0x2a", .kind = .number },
        .{ .lang = .javascript, .text = "const x = \"\\\"//abc\";", .key = "//", .kind = .string },
        .{ .lang = .typescript, .text = "export interface X {}", .key = "interface", .kind = .keyword },
    }) |c| {
        const kinds = try syntax.tokenize(std.testing.allocator, c.text, c.lang);
        defer std.testing.allocator.free(kinds);
        const at = std.mem.indexOf(u8, c.text, c.key).?;
        for (kinds[at..][0..c.key.len]) |k| try std.testing.expectEqual(c.kind, k);
    }
}

test "host-ticked caret repaints only on blink transitions" {
    const ui = try testUi("<input id='field'>");
    defer ui.destroy();
    ui.tick(0);
    ui.ix.focus(ui.doc.elementById("field"), true);
    ui.ix.textInput("a");
    _ = try ui.update();
    try std.testing.expect(ui.wantsFrames());
    ui.host_ticks_caret = true;
    try std.testing.expect(!ui.wantsFrames());
    ui.tick(0.4);
    try std.testing.expect(!ui.doc.needs_paint);
    ui.tick(0.6);
    try std.testing.expect(ui.doc.needs_paint);
    try std.testing.expect(!ui.paint_hooks.caret_visible);
    _ = try ui.update();
    ui.tick(0.9);
    try std.testing.expect(!ui.doc.needs_paint);
    ui.tick(1.1);
    try std.testing.expect(ui.doc.needs_paint and ui.paint_hooks.caret_visible);
}

test "caret timer sleeps for styled viewports and selections, restarts after idle" {
    const t = std.testing;
    const ui = try testUi("<textarea readonly id='term'></textarea><textarea data-code-editor id='src'></textarea>");
    defer ui.destroy();
    const term = ui.doc.elementById("term");
    const src = ui.doc.elementById("src");
    ui.ix.focus(term, true);
    try ui.ix.setViewportWithCursor(term, "prompt", &.{}, 4);
    _ = try ui.update();
    try t.expect(ui.caretBlinkDelay() == null);
    try t.expect(!ui.wantsFrames());
    ui.tick(0.625);
    try t.expect(!try ui.update());
    try ui.ix.setViewport(term, "next", &.{});
    try t.expect(try ui.update());
    try t.expect(ui.caretBlinkDelay() == null);

    // The input lands after a long idle interval. The last frame timestamp
    // is stale until the host starts rendering the typed character.
    ui.ix.focus(src, true);
    ui.ix.textInput("abc");
    ui.tick(10.25);
    try t.expect(try ui.update());
    try t.expect(ui.paint_hooks.caret_visible);
    try t.expectEqual(500, ui.caretBlinkDelay().?);
    ui.tick(10.375);
    try t.expectEqual(375, ui.caretBlinkDelay().?);
    ui.tick(10.7499);
    try t.expectEqual(1, ui.caretBlinkDelay().?);
    try t.expect(!try ui.update());
    ui.tick(10.75);
    try t.expect(try ui.update());
    try t.expect(!ui.paint_hooks.caret_visible);
    try t.expectEqual(500, ui.caretBlinkDelay().?);

    try t.expect(ui.ix.setSelectionRange(src, 0, 2));
    _ = try ui.update();
    try t.expect(!ui.wantsFrames());
    try t.expect(ui.caretBlinkDelay() == null);
    const edit = try ui.ix.editState(src);
    try edit.secondary.append(ui.ix.gpa, .{ .anchor = 3, .caret = 3 });
    try t.expect(ui.wantsFrames());
    try t.expectEqual(500, ui.caretBlinkDelay().?);
    ui.ix.focus(dom.null_id, false);
    try t.expect(ui.caretBlinkDelay() == null);
}

test "editor search selection, replace all, undo and redo" {
    const ui = try testUi("<textarea id='code' data-code-editor></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("code");
    try ui.ix.setValue(id, "a🐇 a🐇");
    ui.ix.resetEditor(id);
    var status: [80]u8 = undefined;
    try std.testing.expectEqualStrings("1 of 2", try ui.ix.editorCommand(id, .next, "🐇", "", false, 100, &status));
    const e = try ui.ix.editState(id);
    try std.testing.expectEqual([2]u32{ 1, 5 }, e.selection());
    try std.testing.expectEqualStrings("Replaced 2", try ui.ix.editorCommand(id, .all, "🐇", "b", false, 100, &status));
    try std.testing.expectEqualStrings("ab ab", ui.ix.value(id));
    const primary: events.Modifiers = if (builtin.os.tag.isDarwin()) .{ .meta = true } else .{ .ctrl = true };
    ui.ix.keyDown("z", primary);
    try std.testing.expectEqualStrings("a🐇 a🐇", ui.ix.value(id));
    try std.testing.expectEqual([2]u32{ 1, 5 }, e.selection());
    var redo = primary;
    redo.shift = true;
    var parked: events.Interaction.EditorHistory = .{};
    defer parked.deinit(&ui.ix);
    parked.swap(e);
    try std.testing.expectEqual(@as(usize, 5), parked.bytes());
    try ui.ix.setValue(id, "another file");
    ui.ix.resetEditor(id);
    ui.ix.keyDown("z", redo);
    try std.testing.expectEqualStrings("another file", ui.ix.value(id));
    try ui.ix.setValue(id, "a🐇 a🐇");
    ui.ix.resetEditor(id);
    parked.swap(try ui.ix.editState(id));
    try std.testing.expectEqual(@as(usize, 0), parked.bytes());
    ui.ix.keyDown("z", redo);
    try std.testing.expectEqualStrings("ab ab", ui.ix.value(id));
    try ui.doc.setAttribute(id, "readonly", "");
    try std.testing.expectError(error.ReadOnly, ui.ix.editorCommand(id, .all, "b", "z", true, 100, &status));
    try std.testing.expectEqualStrings("ab ab", ui.ix.value(id));
}

test "editor position invalidates on same-length edits and counts Unicode" {
    const ui = try testUi("<textarea id='code' data-code-editor></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("code");
    try ui.ix.setValue(id, "a\n🐇");
    const e = try ui.ix.editState(id);
    const pos = try e.editorPosition(ui.ix.gpa);
    try std.testing.expect(pos.line == 2 and pos.column == 2 and pos.lines == 2);
    try ui.ix.setValue(id, "ab🐇");
    const updated = try e.editorPosition(ui.ix.gpa);
    try std.testing.expect(updated.line == 1 and updated.column == 4 and updated.lines == 1);
    ui.ix.resetEditor(id);
    try std.testing.expectEqual(1, (try e.editorPosition(ui.ix.gpa)).column);
}

test "viewport paints italic and decorated runs with stable glyph positions" {
    const ui = try testUi("<textarea id='term' wrap='off' style='white-space:pre'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("term");
    const fg = geom.Color.hex(0x123456);
    try ui.ix.setViewport(id, "abcd", &.{.{ .start = 1, .end = 3, .foreground = fg, .italic = true, .underline = true, .strike = true }});
    _ = try ui.update();
    var lines: usize = 0;
    var ink = false;
    var plain = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .glyphs and cmd.glyphs.color.eql(fg) and cmd.glyphs.italic) ink = true;
        if (cmd == .glyphs and !cmd.glyphs.italic) plain = true;
        if (cmd == .rect and cmd.rect.color.eql(fg) and cmd.rect.rect.w > 0) lines += 1;
    }
    try std.testing.expect(ink and plain);
    try std.testing.expectEqual(2, lines);
}

test "viewport paints synthetic italic within the glyph damage region and restores plain pixels" {
    const cpu = @import("render/cpu.zig");
    const ui = try testUi("<textarea id='term' wrap='off' style='white-space:pre'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("term");
    const gpa = std.testing.allocator;
    var renderer = cpu.Renderer.init(gpa, ui.fonts);
    defer renderer.deinit();
    var cache = @import("render/damage.zig").Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    var frame = try cpu.Image.init(gpa, 400, 300);
    defer frame.deinit(gpa);
    var plain = try cpu.Image.init(gpa, 400, 300);
    defer plain.deinit(gpa);
    for ([_]bool{ false, true, false }, 0..) |italic, i| {
        try ui.ix.setViewport(id, "abcd", &.{.{ .start = 1, .end = 3, .italic = italic }});
        _ = try ui.update();
        try renderer.render(&ui.dl, &frame, 1);
        if (i == 0) {
            @memcpy(plain.px, frame.px);
            try cache.remember(&ui.dl, 1);
        } else if (italic) {
            const damage = cache.region(&ui.dl, 1, &renderer) orelse return error.FullRepaint;
            try std.testing.expect(!std.mem.eql(u8, frame.px, plain.px));
            for (0..300) |y| for (0..400) |x| {
                const at = (y * 400 + x) * 4;
                if (!std.mem.eql(u8, frame.px[at..][0..4], plain.px[at..][0..4]))
                    try std.testing.expect(damage.contains(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 }));
            };
        } else try std.testing.expectEqualSlices(u8, plain.px, frame.px);
    }
}

test "viewport paints selection-safe RGB runs on unfocused text and invalidates on edits" {
    const ui = try testUi("<textarea id='term' wrap='off' style='white-space:pre'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("term");
    const fg = geom.Color.hex(0x123456);
    const bg = geom.Color.hex(0x875412);
    try ui.ix.setViewport(id, "αb\n ", &.{ .{ .start = 0, .end = 2, .foreground = fg }, .{ .start = 4, .end = 5, .background = bg } });
    _ = try ui.update();
    var ink = false;
    var block = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .glyphs and cmd.glyphs.color.eql(fg)) ink = true;
        if (cmd == .rect and cmd.rect.color.eql(bg) and cmd.rect.rect.w > 0) block = true;
    }
    try std.testing.expect(ink);
    try std.testing.expect(block);
    try std.testing.expectError(error.InvalidRange, ui.ix.setViewport(id, "α", &.{.{ .start = 1, .end = 2 }}));
    try ui.ix.setValue(id, "plain");
    try std.testing.expect(!(try ui.ix.editState(id)).styled);
}

test "streaming viewport follows the end, respects scrollback and preserves a selection" {
    const ui = try testUi("<textarea id='chat' readonly data-follow-tail style='white-space:pre-wrap;width:180px;height:60px;overflow:auto'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("chat");
    const node = ui.doc.node(id);
    const text = "αbc\n" ++ "abc\nabc\nabc\nabc\nabc\nabc\nabc\nabc\n";
    try ui.ix.setViewport(id, text, &.{});
    _ = try ui.update();
    const first = node.scroll_y;
    try std.testing.expect(first > 50);
    try ui.ix.setViewport(id, text ++ "last\n", &.{});
    _ = try ui.update();
    try std.testing.expect(node.scroll_y > first);
    try std.testing.expect(ui.ix.scrollBy(id, 0, -40));
    const before = node.scroll_y;
    const edit = try ui.ix.editState(id);
    edit.anchor = 0;
    edit.caret = 2;
    try ui.ix.setViewport(id, text ++ "last\nmore\n", &.{});
    _ = try ui.update();
    try std.testing.expectEqual(before, node.scroll_y);
    try std.testing.expectEqual(2, edit.caret);
    try std.testing.expectEqual(0, edit.anchor);
    edit.anchor = edit.caret;
    try std.testing.expect(ui.ix.scrollBy(id, 0, 1e5));
    try ui.ix.setViewport(id, text ++ text, &.{});
    _ = try ui.update();
    try std.testing.expect(node.scroll_y > first * 1.5);
}

test "editor diagnostics respect UTF-8, overlapping severities, focus and stale revisions" {
    const ui = try testUi(
        \\<textarea id="src" data-code-editor style="display:block;width:220px;height:90px">abαd
        \\efg</textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    const text = "abαd\nefg";
    const ix = &ui.ix;
    try ix.setEditorDiagnostics(id, text, &.{ 0, 5, 2, 2, 4, 1, 6, 8, 3, 9, 9, 4 });
    try std.testing.expectError(error.StaleDocument, ix.setEditorDiagnostics(id, "stale", &.{}));
    try std.testing.expectError(error.InvalidDiagnostic, ix.setEditorDiagnostics(id, text, &.{ 3, 5, 1 }));
    try std.testing.expectError(error.InvalidDiagnostic, ix.setEditorDiagnostics(id, text, &.{ 2, 5, 0 }));
    try std.testing.expectError(error.InvalidDiagnostic, ix.setEditorDiagnostics(id, text, &.{ 2, 11, 1 }));
    _ = try ui.update();
    const palette = [_]u32{ 0xf14c4c, 0xe5ab20, 0x3794ff, 0x8996a7 };
    var counts = [_]usize{ 0, 0, 0, 0 };
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        for (palette, 0..) |color, i| if (cmd.rect.color.eql(geom.Color.hex(color))) {
            counts[i] += 1;
            try std.testing.expect(cmd.rect.rect.w > 0 and cmd.rect.rect.h == 1.5);
        };
    }
    try std.testing.expectEqual([_]usize{ 1, 2, 1, 1 }, counts);
    ix.focus(id, true);
    ix.textInput("x");
    _ = try ui.update();
    try std.testing.expectEqual(0, (try ix.editState(id)).diagnostics.items.len);
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        for (palette) |color| try std.testing.expect(!cmd.rect.color.eql(geom.Color.hex(color)));
    }
}

test "Markdown field retains source offsets across styled runs and toggles" {
    const t = std.testing;
    const ui = try testUi("<textarea markdown style='width:240px;height:300px' id='m'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    const source = "# Test\n\n**bold** _text_ ~~cut~~ [a](b)\n- [x] done\n`code` ā\n";
    ui.ix.focus(id, true);
    try ui.ix.setValue(id, source);
    _ = try ui.update();
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expect(il.markdown != null);
    var seen: [6]bool = @splat(false);
    for (il.frags) |f| {
        const st = f.style;
        if (f.text_start == 1 and st.font_size > 16) seen[0] = true;
        if (f.text_start == 10 and st.font_weight >= 700) seen[1] = true;
        if (st.font_style == .italic) seen[2] = true;
        if (st.text_decoration.line_through) seen[3] = true;
        if (st.text_decoration.underline) seen[4] = true;
        if (std.mem.eql(u8, st.font_family[0], "monospace")) seen[5] = true;
    }
    for (seen) |s| try t.expect(s);
    for (0..source.len + 1) |i| {
        if (i < source.len and source[i] & 0xc0 == 0x80) continue;
        const c = il.caretAt(id, .of(@intCast(i))).?;
        try t.expectEqual(i, il.offsetAt(id, c.x, c.y + c.h / 2).?.int());
    }
    ui.ix.keyDown("a", .{ .meta = true, .ctrl = true });
    ui.ix.textInput("**a long wrapped line of text with more words than fit in the textarea**");
    _ = try ui.update();
    try t.expect(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.lines.len > 1);
    try ui.doc.setAttribute(id, "markdown", "false");
    _ = try ui.update();
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true });
    _ = try ui.update();
    try t.expect(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?.markdown == null);
    try t.expectEqualStrings(source, ui.ix.value(id));
}

test "scrolling text hit regions cannot cover adjacent controls" {
    const ui = try testUi(
        \\<button id="copy" style="display:block;width:180px;height:36px">Copy</button>
        \\<textarea readonly id="chat" data-follow-tail markdown="ranges" style="display:block;white-space:pre-wrap;width:180px;height:60px;overflow:auto"></textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("chat");
    const copy = ui.doc.elementById("copy");
    const text = "abcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\nabcdefghijk\n";
    try ui.ix.setViewport(id, text, &.{.{ .start = 0, .end = text.len }});
    _ = try ui.update();
    try std.testing.expect(ui.doc.node(id).scroll_y > 50);
    const origin = ui.ix.contentOrigin(id).?;
    const above = ui.ix.contentOrigin(copy).?;
    for (1..25) |dy| {
        const y = above[1] + @as(f32, @floatFromInt(dy));
        try std.testing.expectEqual(copy, ui.ix.hitTest(origin[0] + 12, y));
    }
    try std.testing.expectEqual(id, ui.ix.hitTest(origin[0] + 12, origin[1] + 10));
}

test "extra selections clip to scrolled code, carets blink together and handle blank lines" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>body {margin:0} textarea{display:block;padding:0;border:0;white-space:pre;width:72px;height:54px;line-height:20px;font-size:10px;color:#123456}</style>
        \\<textarea id="src" data-code-editor data-language="ts"></textarea>
    );
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.tick(0);
    ui.ix.focus(id, true);
    const text = "off\nαbcdefghijklmnopqrstuvwxyz\n\nabcde\nend\nut";
    try ui.ix.setValue(id, text);
    _ = try ui.update();
    const edit = try ui.ix.editState(id);
    const first = "off\n".len;
    const blank = first + "αbcdefghijklmnopqrstuvwxyz\n".len;
    edit.anchor = blank + 3;
    edit.caret = edit.anchor;
    try edit.secondary.appendSlice(ui.ix.gpa, &.{
        .{ .anchor = 0, .caret = 0 },
        .{ .anchor = first, .caret = first + 4 },
        .{ .anchor = first + 5, .caret = first + 5 },
        .{ .anchor = first + 7, .caret = first + 24 },
        .{ .anchor = blank, .caret = blank },
        .{ .anchor = text.len, .caret = text.len },
    });
    _ = ui.ix.scrollTo(id, 0, 24);
    ui.doc.needs_paint = true;
    _ = try ui.update();
    const color = geom.Color.hex(0x123456);
    const highlight = geom.Color.rgba(0, 117, 255, 70);
    var cursors: usize = 0;
    var highlights: usize = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        const r = cmd.rect.rect;
        if (cmd.rect.color.eql(color)) {
            cursors += 1;
            try t.expect(r.y >= 0 and r.y < 54);
        } else if (cmd.rect.color.eql(highlight)) {
            highlights += 1;
            try t.expectEqual(@as(f32, 0), r.y);
            try t.expectEqual(@as(f32, 16), r.h);
            if (highlights == 2) try t.expectEqual(@as(f32, 72), r.right());
        }
    }
    try t.expectEqual(3, cursors);
    try t.expectEqual(2, highlights);
    ui.tick(0.7);
    _ = try ui.update();
    highlights = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        try t.expect(!cmd.rect.color.eql(color));
        if (cmd.rect.color.eql(highlight)) highlights += 1;
    }
    try t.expectEqual(2, highlights);
    ui.tick(1.1);
    try t.expect(ui.ix.scrollTo(id, 30, 24));
    _ = try ui.update();
    highlights = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect or !cmd.rect.color.eql(highlight)) continue;
        highlights += 1;
        try t.expect(cmd.rect.rect.x >= 0 and cmd.rect.rect.right() <= 72);
    }
    try t.expectEqual(1, highlights);
}

test "extra selections draw one caret at a soft wrap and span visible fragments" {
    const t = std.testing;
    const ui = try testUi("<textarea id='src' data-code-editor style='width:68px;height:210px;font-size:10px;line-height:16px;white-space:pre-wrap;color:#123456'>abc def ghi jkl mno pqr stu vwx yz</textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    ui.ix.focus(id, true);
    _ = try ui.update();
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expect(il.lines.len >= 3);
    const edit = try ui.ix.editState(id);
    const wrap = il.frags[il.lines[1].frag_start].text_start;
    edit.anchor = 0;
    edit.caret = 0;
    try edit.secondary.append(ui.ix.gpa, .{ .anchor = wrap, .caret = wrap });
    ui.doc.needs_paint = true;
    _ = try ui.update();
    var carets: usize = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .rect and cmd.rect.color.eql(geom.Color.hex(0x123456))) carets += 1;
    }
    try t.expectEqual(2, carets);
    edit.secondary.items[0] = .{ .anchor = 1, .caret = @intCast(edit.text.items.len) };
    ui.doc.needs_paint = true;
    _ = try ui.update();
    var marks: usize = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .rect and cmd.rect.color.eql(geom.Color.rgba(0, 117, 255, 70))) marks += 1;
    }
    try t.expectEqual(il.lines.len, marks);
}

test "image-rendering pixelated keeps texels sharp and auto restores smooth interpolation" {
    const cpu = @import("render/cpu.zig");
    const ui = try testUi(
        \\<style>body{margin:0} img{display:block;width:8px;height:4px} div{image-rendering:pixelated}</style>
        \\<img src="slot:x"><div><img src="slot:x"><img src="slot:x" style="image-rendering:auto"></div>
    );
    defer ui.destroy();
    try ui.images.setPixels("slot:x", 2, 1, &.{ 255, 0, 0, 255, 0, 0, 255, 255 });
    _ = try ui.update();
    var renderer = cpu.Renderer.init(ui.gpa, ui.fonts);
    defer renderer.deinit();
    renderer.store = &ui.images;
    var target = try cpu.Image.init(ui.gpa, 8, 12);
    defer target.deinit(ui.gpa);
    try renderer.render(&ui.dl, &target, 1);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, target.get(3, 5));
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, target.get(4, 5));
    const smooth = target.get(3, 1);
    try std.testing.expect(smooth[0] > 0 and smooth[2] > 0);
    try std.testing.expectEqual(smooth, target.get(3, 9));
}

test "parking a document keeps extra selections and whole word matching private" {
    const ui = try testUi("<textarea id='code' data-code-editor></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("code");
    try ui.ix.setValue(id, "cat cat");
    ui.ix.resetEditor(id);
    const e = try ui.ix.editState(id);
    try e.secondary.append(ui.ix.gpa, .{ .anchor = 4, .caret = 7 });
    e.whole_word = true;
    e.anchor = 0;
    e.caret = 3;
    ui.ix.focus(id, true);
    ui.ix.blur();
    try std.testing.expectEqual([2]u32{ 0, 3 }, e.selection());
    var parked: events.Interaction.EditorHistory = .{};
    defer parked.deinit(&ui.ix);
    parked.swap(e);
    try std.testing.expect(parked.bytes() >= @sizeOf(events.EditState.Selection));
    try std.testing.expect(e.secondary.items.len == 0 and !e.whole_word);
    ui.ix.resetEditor(id);
    parked.swap(e);
    try std.testing.expect(e.whole_word and e.secondary.items.len == 1);
    try std.testing.expect(e.secondary.items[0].anchor == 4 and e.secondary.items[0].caret == 7);
}

test "editor suggestion paints clipped multiline ghost without changing source geometry and commits one undo" {
    const t = std.testing;
    const ui = try testUi("<textarea id='c' data-code-editor wrap='off' style='width:140px;height:110px;font-size:14px;line-height:20px'>ab\nc</textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("c");
    ix.focus(id, true);
    const e = try ix.editState(id);
    e.anchor = 1;
    e.caret = 1;
    _ = try ui.update();
    var inputs = Counter{};
    _ = try ix.addListener(id, .input, Counter.cb, &inputs);
    const original = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const before = original.caretAt(id, .of(1)).?;
    var suggestion = "x\nαy".*;
    try ix.setEditorSuggestion(id, "ab\nc", 1, &suggestion);
    @memset(&suggestion, '?');
    try t.expect(ix.hasEditorSuggestion(id));
    _ = try ui.update();
    try t.expect(original == layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?);
    try t.expectEqual(before, original.caretAt(id, .of(1)).?);
    try t.expectEqualStrings("ab\nc", ix.value(id));
    try t.expectEqual([2]u32{ 1, 1 }, e.selection());
    try t.expectEqual(0, inputs.n);
    try t.expectEqual(0, e.undo.items.len);
    var found = @as([5]?paint.GlyphInstance, @splat(null));
    var depth: usize = 0;
    for (ui.dl.cmds.items) |cmd| switch (cmd) {
        .push_clip => depth += 1,
        .pop_clip => depth -= 1,
        .glyphs => |batch| for (batch.glyphs) |glyph| {
            const i = std.mem.indexOfScalar(u8, "abcyx", std.math.cast(u8, glyph.id) orelse continue) orelse continue;
            try t.expect(depth > 0);
            try t.expectEqual(i >= 3, batch.color.a < 255);
            found[i] = glyph;
        },
        else => {},
    };
    for (found) |g| try t.expect(g != null);
    try t.expectEqual(found[0].?.y, found[4].?.y);
    try t.expect(found[0].?.x < found[4].?.x);
    try t.expectEqual(found[1].?.y, found[3].?.y);
    try t.expect(found[3].?.x < found[1].?.x);
    try t.expect(found[1].?.y < found[2].?.y);
    try t.expectError(error.EditTooLarge, ix.acceptEditorSuggestion(id, 5));
    try t.expect(try ix.acceptEditorSuggestion(id, 100));
    try t.expect(!try ix.acceptEditorSuggestion(id, 100));
    try t.expectEqualStrings("ax\nαyb\nc", ix.value(id));
    try t.expectEqual("ax\nαy".len, e.caret);
    try t.expectEqual(1, inputs.n);
    ix.keyDown("z", .{ .ctrl = true, .meta = true });
    try t.expectEqualStrings("ab\nc", ix.value(id));
    try t.expectEqual([2]u32{ 1, 1 }, e.selection());
}

test "editor suggestion rejects stale replies and expires on motion input blur and reset" {
    const t = std.testing;
    const ui = try testUi("<textarea id='c' data-code-editor placeholder='Placeholder'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("c");
    const ix = &ui.ix;
    ix.focus(id, true);
    try ix.setEditorSuggestion(id, "", 0, "hint");
    try t.expectError(error.StaleDocument, ix.setEditorSuggestion(id, "old", 0, "stale"));
    try t.expectError(error.InvalidUtf8, ix.setEditorSuggestion(id, "", 0, "\xff"));
    try t.expect(ix.hasEditorSuggestion(id));
    _ = try ui.update();
    for (ui.dl.cmds.items) |cmd| if (cmd == .glyphs) {
        try t.expect(cmd.glyphs.color.a < 255);
    };
    ix.textInput("α");
    try t.expectEqualStrings("α", ix.value(id));
    try t.expect(!ix.hasEditorSuggestion(id));
    try ix.setEditorSuggestion(id, "α", 2, "x");
    ix.keyDown("ArrowLeft", .{});
    ix.keyDown("ArrowRight", .{});
    try t.expect(!ix.hasEditorSuggestion(id));
    try ix.setEditorSuggestion(id, "α", 2, "x");
    ix.blur();
    ix.focus(id, true);
    try t.expect(!ix.hasEditorSuggestion(id));
    try ix.setEditorSuggestion(id, "α", 2, "x");
    ix.clearEditorSuggestion(id);
    try t.expect(!ix.hasEditorSuggestion(id));
    try ix.setEditorSuggestion(id, "α", 2, "x");
    ix.resetEditor(id);
    try t.expect(!ix.hasEditorSuggestion(id));
}

test "editor suggestion retains visible prefix on clipping and refuses noncollapsed selections" {
    const t = std.testing;
    const ui = try testUi("<textarea id='c' data-code-editor wrap='off' style='width:140px;height:21px;font-size:14px;line-height:20px'>ab</textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("c");
    ix.focus(id, true);
    const e = try ix.editState(id);
    e.anchor = 0;
    e.caret = 1;
    try t.expectError(error.StaleDocument, ix.setEditorSuggestion(id, "ab", 1, "x"));
    try t.expectEqual([2]u32{ 0, 1 }, e.selection());
    e.anchor = 1;
    for ([_][]const u8{ "x", "x\ny\nz" }, 0..) |text, i| {
        try ix.setEditorSuggestion(id, "ab", 1, text);
        _ = try ui.update();
        var prefix: ?f32 = null;
        var suffix: ?f32 = null;
        var ghost: ?f32 = null;
        for (ui.dl.cmds.items) |cmd| if (cmd == .glyphs) {
            for (cmd.glyphs.glyphs) |g| switch (g.id) {
                'a' => prefix = g.x,
                'b' => suffix = g.x,
                'x' => ghost = g.x,
                'z' => return error.OffscreenSuggestion,
                else => {},
            };
        };
        try t.expect(prefix.? < ghost.?);
        if (i == 0) try t.expect(ghost.? < suffix.?) else try t.expectEqual(null, suffix);
    }
}

// MockBackend uses the Unicode scalar as the glyph id. Inspect the glyphs
// actually assigned to lines, since the editor intentionally retains source.
fn expectMarkdownGlyphs(il: *const @import("inline.zig").InlineLayout, expected: []const u8) !void {
    var chars = std.unicode.Utf8Iterator{ .bytes = expected, .i = 0 };
    for (il.frags) |frag| {
        if (frag.kind != .text) continue;
        for (il.glyphs[frag.glyph_start..frag.glyph_end]) |glyph| {
            try std.testing.expectEqual(chars.nextCodepoint() orelse return error.UnexpectedGlyph, glyph.id);
        }
    }
    try std.testing.expect(chars.nextCodepoint() == null);
}

test "visual Markdown hides syntax without changing source or ordinary Markdown rendering" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='width:320px;height:220px;white-space:pre-wrap;font-size:16px'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    const source = "# Heading\n**bold**\n[label](url)\n- [ ] café\n- [x] done";
    ui.ix.focus(id, true);
    try ui.ix.setValue(id, source);
    _ = try ui.update();
    {
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expect(il.markdown != null);
        try t.expectEqual(5, il.lines.len);
        try expectMarkdownGlyphs(il, "Headingboldlabel☐ café☑ done");
        try t.expectEqualStrings(source, ui.ix.value(id));
        const bold = il.frags[il.lines[1].frag_start];
        try t.expect(bold.style.font_weight >= 700);
        // Zero advance is important even if delimiter paint is suppressed.
        try t.expectEqual(@as(f32, 7 * 14), il.lines[0].w);
        try t.expectEqual(@as(f32, 4 * 8), il.lines[1].w);
        try t.expectEqual(@as(f32, 5 * 8), il.lines[2].w);
        try t.expectEqual(@as(f32, 6 * 8), il.lines[3].w);
        try t.expectEqual(@as(f32, 6 * 8), il.lines[4].w);
        const task = il.lines[3];
        const origin = ui.ix.contentOrigin(id).?;
        const x = origin[0] + task.x + 4;
        const y = origin[1] + task.y + task.h / 2;
        ui.ix.pointerDown(x, y, 0, .{});
        ui.ix.pointerUp(x, y, 0, .{});
    }
    _ = try ui.update();
    try t.expectEqualStrings("# Heading\n**bold**\n[label](url)\n- [x] café\n- [x] done", ui.ix.value(id));
    try expectMarkdownGlyphs(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?, "Headingboldlabel☑ café☑ done");
    ui.ix.keyDown("z", .{ .meta = true, .ctrl = true });
    ui.ix.keyUp("z", .{});
    for ([_][]const u8{ "true", "false" }, 0..) |mode, i| {
        try ui.doc.setAttribute(id, "markdown", mode);
        _ = try ui.update();
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expectEqual(i == 0, il.markdown != null);
        try expectMarkdownGlyphs(il, "# Heading**bold**[label](url)- [ ] café- [x] done");
        try t.expectEqualStrings(source, ui.ix.value(id));
    }
}

test "visual Markdown wrapped UTF-8 links map pointer positions to original bytes" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='display:block;padding:0;border:0;width:88px;height:220px;white-space:pre-wrap;font-size:16px'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    const label = "café and 東京 words";
    const url = "https://example.test/a/very/long/hidden/path";
    const source = "[" ++ label ++ "](" ++ url ++ ")";
    ui.ix.focus(id, true);
    try ui.ix.setValue(id, source);
    _ = try ui.update();
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expect(il.lines.len > 1);
    try expectMarkdownGlyphs(il, label);
    const origin = ui.ix.contentOrigin(id).?;
    const index = "[café and 東京 wo".len;
    const c = il.caretAt(id, .of(index)).?;
    try t.expect(c.y > il.lines[0].y);
    try t.expectEqual(index, il.offsetAt(id, c.x, c.y + c.h / 2).?.int());
    const x = origin[0] + c.x + 1;
    const y = origin[1] + c.y + c.h / 2;
    try t.expectEqualStrings(url, ui.ix.markdownLinkAt(id, x, y) orelse return error.MissingVisualLink);
    ui.ix.pointerDown(x, y, 0, .{});
    ui.ix.pointerUp(x, y, 0, .{});
    try t.expectEqual(index, (try ui.ix.editState(id)).caret);
    ui.ix.textInput("X");
    try t.expectEqualStrings(source[0..index] ++ "X" ++ source[index..], ui.ix.value(id));
}

test "visual Markdown arrows and delete operate on visible text at formatting boundaries" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='width:320px;height:140px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    ui.ix.focus(id, true);
    try ui.ix.setValue(id, "a **bé** c");
    _ = try ui.update();
    const edit = try ui.ix.editState(id);
    edit.caret = 2;
    edit.anchor = edit.caret;
    ui.ix.keyDown("ArrowRight", .{});
    ui.ix.keyUp("ArrowRight", .{});
    try t.expectEqual("a **b".len, edit.caret);
    for (0..2) |_| {
        ui.ix.keyDown("ArrowRight", .{});
        ui.ix.keyUp("ArrowRight", .{});
    }
    try t.expectEqual("a **bé** ".len, edit.caret);
    try ui.ix.setValue(id, "a [éx](url) c");
    _ = try ui.update();
    edit.caret = 2;
    edit.anchor = edit.caret;
    ui.ix.keyDown("Delete", .{});
    ui.ix.keyUp("Delete", .{});
    _ = try ui.update();
    try t.expectEqualStrings("a [x](url) c", ui.ix.value(id));
    try expectMarkdownGlyphs(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?, "a x c");
    // Removing the last visible letter also removes its invisible destination.
    ui.ix.keyDown("Delete", .{});
    ui.ix.keyUp("Delete", .{});
    _ = try ui.update();
    try t.expectEqualStrings("a  c", ui.ix.value(id));
    try expectMarkdownGlyphs(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?, "a  c");
}

test "visual Markdown file accepts whole-source formatting without enabling code edits" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' data-code-editor></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    ui.ix.focus(id, true);
    try ui.ix.setValue(id, "# Guide");
    _ = try ui.update();
    try ui.ix.applyEditorFormat(id, "# Guide", "# Guide\n", 1024);
    try t.expectEqualStrings("# Guide\n", ui.ix.value(id));
    try t.expectError(error.ReadOnly, ui.ix.applyEditorCompletion(id, "# Guide\n", "bad", 3, 1024));
    try t.expect(ui.ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings("# Guide", ui.ix.value(id));
}

// All boxes in these fixtures intersect the viewport. Match their actual
// display-list commands, including the horizontal scroll offset of code.
fn expectMarkdownPaint(ui: *Ui) !void {
    const t = std.testing;
    const id = ui.doc.elementById("m");
    const node = ui.doc.node(id);
    const origin = ui.ix.contentOrigin(id).?;
    const il = layout.boxOfNode(node).?.inline_layout.?;
    for (il.markdown_boxes) |box| {
        const bounds = geom.Rect{
            .x = origin[0] - node.scroll_x + box.x,
            .y = origin[1] - node.scroll_y + box.y,
            .w = box.w,
            .h = box.h,
        };
        var borders: usize = 0;
        var fills: usize = 0;
        for (ui.dl.cmds.items) |cmd| switch (cmd) {
            .border => |border| if (std.meta.eql(bounds, border.rect)) {
                for (border.sides) |edge| try t.expect(edge.width > 0 and edge.color.a > 0 and edge.style == .solid);
                borders += 1;
            },
            .rect => |fill| if (std.meta.eql(bounds, fill.rect)) {
                try t.expect(fill.color.a > 0);
                fills += 1;
            },
            else => {},
        };
        try t.expectEqual(1, borders);
        try t.expectEqual(@as(usize, @intFromBool(box.kind != .cell)), fills);
    }
}

test "visual Markdown table with only a header omits the divider and paints no body rows" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='display:block;width:360px;height:120px'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    try ui.ix.setValue(id, "| Name | Score |\n| --- | --- |");
    _ = try ui.update();
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try expectMarkdownGlyphs(il, "NameScore");
    try t.expectEqual(2, il.markdown_boxes.len);
    for (il.markdown_boxes) |box| try t.expect(box.kind == .header);
    try expectMarkdownPaint(ui);
}

test "visual Markdown table aligns header and cells, supports empty cell typing and Tab navigation" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='display:block;width:370px;height:200px;padding:0;border:0;white-space:pre-wrap;font-size:16px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("m");
    const header = "| Name | Score |\n| :--- | ---: |\n";
    const source = header ++ "|  | 9 |\n| Longer | 123 |";
    const blank = header.len + 2;
    ix.focus(id, true);
    try ix.setValue(id, source);
    _ = try ui.update();
    {
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try expectMarkdownGlyphs(il, "NameScore9Longer123");
        try expectMarkdownPaint(ui);
        const boxes = il.markdown_boxes;
        try t.expectEqual(6, boxes.len);
        for (boxes, 0..) |box, i| {
            try t.expect(if (i < 2) box.kind == .header else box.kind == .cell);
            try t.expect(box.w > 0 and box.h > 0);
            const col = i % 2;
            try t.expectEqual(boxes[col].x, box.x);
            try t.expectEqual(boxes[col].w, box.w);
            if (col == 1) {
                try t.expect(box.x >= boxes[i - 1].x + boxes[i - 1].w);
                try t.expectEqual(boxes[i - 1].y, box.y);
                try t.expectEqual(boxes[i - 1].h, box.h);
            }
            if (i >= 2) try t.expect(box.y >= boxes[i - 2].y + boxes[i - 2].h);
        }
        // MockBackend advances digits by 8px. The right-aligned column has
        // a common trailing edge even when adjacent cells have different widths.
        const nine = il.caretAt(id, .of(header.len + "|  | ".len)).?;
        const digits = il.caretAt(id, .of(source.len - "123 |".len)).?;
        try t.expectApproxEqAbs(nine.x + 8, digits.x + 24, 0.01);
        const origin = ix.contentOrigin(id).?;
        const cell = boxes[2];
        const x = origin[0] + cell.x + cell.w / 2;
        const y = origin[1] + cell.y + cell.h / 2;
        ix.pointerDown(x, y, 0, .{});
        ix.pointerUp(x, y, 0, .{});
    }
    const edit = try ix.editState(id);
    try t.expectEqual(blank, edit.caret);
    try t.expectEqual(blank, edit.anchor);
    ix.textInput("Zoë");
    _ = try ui.update();
    const edited = header ++ "| Zoë | 9 |\n| Longer | 123 |";
    try t.expectEqualStrings(edited, ix.value(id));
    try expectMarkdownGlyphs(layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?, "NameScoreZoë9Longer123");

    ix.keyDown("Tab", .{});
    ix.keyUp("Tab", .{});
    try t.expectEqual(id, ui.doc.focused);
    const score = header.len + "| Zoë | ".len;
    try t.expect(edit.caret >= score and edit.caret <= score + 1);
    ix.keyDown("Tab", .{ .shift = true });
    ix.keyUp("Tab", .{});
    try t.expectEqual(id, ui.doc.focused);
    try t.expect(edit.caret >= blank and edit.caret <= blank + "Zoë".len);
    try t.expectEqualStrings(edited, ix.value(id));
    ix.keyDown("z", .{ .meta = true, .ctrl = true });
    ix.keyUp("z", .{});
    _ = try ui.update();
    try t.expectEqualStrings(source, ix.value(id));
}

test "visual Markdown fenced code keeps literal pipes, scrolls horizontally and admits pointer edits" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='display:block;width:120px;height:220px;padding:0;border:0;white-space:pre-wrap;overflow:auto;font-size:16px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("m");
    const open = "```ts\n";
    const first = "| a | b |";
    const second = "| --- | --- |";
    const third = "| **literal** | const value = héllo || fallback |";
    const source = open ++ first ++ "\n" ++ second ++ "\n" ++ third ++ "\n```";
    ix.focus(id, true);
    try ix.setValue(id, source);
    _ = try ui.update();
    const target = source.len - "back |\n```".len;
    {
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expectEqual(1, il.markdown_boxes.len);
        const box = il.markdown_boxes[0];
        try t.expect(box.kind == .code and box.w > 120 and box.h > 0);
        try expectMarkdownGlyphs(il, first ++ second ++ third);
        for (il.frags) |f| {
            if (f.kind != .text or f.glyph_end == f.glyph_start) continue;
            try t.expectEqualStrings("monospace", f.style.font_family[0]);
        }
        const start = il.caretAt(id, .of(source.len - third.len - "\n```".len)).?;
        const click = il.caretAt(id, .of(target)).?;
        try t.expectEqual(start.y, click.y);
        try t.expect(click.x > 120);
        _ = ix.scrollTo(id, click.x - 60, 0);
    }
    _ = try ui.update();
    const scroll = ui.doc.node(id).scroll_x;
    try t.expect(scroll > 0);
    const origin = ix.contentOrigin(id).?;
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try expectMarkdownPaint(ui);
    const caret = il.caretAt(id, .of(target)).?;
    const x = origin[0] + caret.x - scroll + 1;
    const y = origin[1] + caret.y + caret.h / 2;
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqual(target, (try ix.editState(id)).caret);
    ix.textInput("X");
    _ = try ui.update();
    try t.expectEqualStrings(source[0..target] ++ "X" ++ source[target..], ix.value(id));
}

test "visual Markdown wide table scrolls to a later column without wrapping its row" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='display:block;width:140px;height:170px;padding:0;border:0;overflow:auto;white-space:pre-wrap;font-size:16px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("m");
    const before = "| Name | City |\n| --- | --- |\n| This cell must stay on one line | ";
    const source = before ++ "Montréal |";
    ix.focus(id, true);
    try ix.setValue(id, source);
    _ = try ui.update();
    const target = before.len + "Montré".len;
    {
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expectEqual(4, il.markdown_boxes.len);
        const first = il.caretAt(id, .of(before.len - "This cell must stay on one line | ".len)).?;
        const city = il.caretAt(id, .of(target)).?;
        try t.expectEqual(first.y, city.y);
        try t.expect(city.x > 140);
        _ = ix.scrollTo(id, city.x - 70, 0);
    }
    _ = try ui.update();
    const scroll = ui.doc.node(id).scroll_x;
    try t.expect(scroll > 0);
    const origin = ix.contentOrigin(id).?;
    const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const cell = il.caretAt(id, .of(target)).?;
    const x = origin[0] + cell.x - scroll + 1;
    const y = origin[1] + cell.y + cell.h / 2;
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqual(target, (try ix.editState(id)).caret);
    try t.expectEqualStrings(source, ix.value(id));
}

test "visual Markdown arrows cross differently sized heading, code and grid rows exactly once" {
    const t = std.testing;
    const ui = try testUi("<textarea id='m' markdown='visual' style='width:360px;height:340px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("m");
    ui.ix.focus(id, true);
    const src = "# Title\n~~~txt\nsource\n~~~\n| Name | Value |\n| --- | --- |\n| Row | Example |\nEnd";
    try ui.ix.setValue(id, src);
    _ = try ui.update();
    const edit = try ui.ix.editState(id);
    edit.caret = 2;
    edit.anchor = edit.caret;
    for ([_][]const u8{ "source", "Name", "Row", "End", "Row", "Name", "source", "Title" }, 0..) |word, i| {
        const key: []const u8 = if (i < 4) "ArrowDown" else "ArrowUp";
        ui.ix.keyDown(key, .{});
        ui.ix.keyUp(key, .{});
        const start = std.mem.indexOf(u8, src, word).?;
        try t.expect(edit.caret >= start and edit.caret <= start + word.len);
        try t.expectEqual(edit.caret, edit.anchor);
    }
}

test "container queries use content box, reflow on pane resize, and ignore unrelated siblings" {
    const ui = try testUi(
        \\<style>
        \\#pane { container-type: inline-size; box-sizing:border-box; width: 430px; padding: 14px; border:1px solid; }
        \\@container(max-width:400px){ .hide { display:none } }
        \\@container missing (max-width:500px) { #outside { display:none } }
        \\</style>
        \\<div id="pane"><div id="inside" class="hide"></div></div><div id="outside" class="hide"></div>
    );
    defer ui.destroy();
    const pane = try style_mod.querySelector(ui.doc, ui.doc.root, "#pane");
    const inside = try style_mod.querySelector(ui.doc, ui.doc.root, "#inside");
    const outside = try style_mod.querySelector(ui.doc, ui.doc.root, "#outside");
    try std.testing.expectEqual(.none, style_mod.of(ui.doc, inside).display);
    try std.testing.expectEqual(.block, style_mod.of(ui.doc, outside).display);
    try ui.doc.setStyleProperty(pane, "width", "431px");
    _ = try ui.update();
    try std.testing.expectEqual(.block, style_mod.of(ui.doc, inside).display);
    try ui.doc.setStyleProperty(pane, "width", "330px");
    _ = try ui.update();
    try std.testing.expectEqual(.none, style_mod.of(ui.doc, inside).display);
    try std.testing.expect(!try ui.update());
}

test "nested container queries choose nearest eligible axis and settle within one frame" {
    const ui = try testUi(
        \\<style>
        \\#outer { container-type: size; width: 520px; height: 360px }
        \\#inner { container-type: inline-size; width: 450px; height: 410px }
        \\@media (min-width: 380px) { @container (max-height: 360px) {
        \\  #inner { width: 210px }
        \\  @container (max-width: 210px) { #probe { display:none } }
        \\} }
        \\</style>
        \\<div id="outer"><div id="inner"><div id="probe"></div></div></div>
    );
    defer ui.destroy();
    const outer = try style_mod.querySelector(ui.doc, ui.doc.root, "#outer");
    const probe = try style_mod.querySelector(ui.doc, ui.doc.root, "#probe");
    try std.testing.expectEqual(.none, style_mod.of(ui.doc, probe).display);
    try ui.doc.setStyleProperty(outer, "height", "361px");
    _ = try ui.update();
    try std.testing.expectEqual(.block, style_mod.of(ui.doc, probe).display);
    try ui.doc.setStyleProperty(outer, "height", "300px");
    _ = try ui.update();
    try std.testing.expectEqual(.none, style_mod.of(ui.doc, probe).display);
    ui.resize(350, 310, 1);
    _ = try ui.update();
    try std.testing.expectEqual(.block, style_mod.of(ui.doc, probe).display);
}

test "container queries update cqw values independently of breakpoint changes" {
    const ui = try testUi(
        \\<style>
        \\body { margin: 0 }
        \\#pane { container-type:inline-size; width: 70% }
        \\#popover { width:min(340px,var(--dash-images-model-menu-width,340px),calc(100cqw - 28px)); height:24px }
        \\#other { container-type:inline-size; width: 100px }
        \\#other div { width:50cqw; height: 12px }
        \\</style>
        \\<div id="pane"><div id="other"><div></div></div><div id="popover"></div></div>
    );
    defer ui.destroy();
    const popover = try style_mod.querySelector(ui.doc, ui.doc.root, "#popover");
    const nested = try style_mod.querySelector(ui.doc, ui.doc.root, "#other div");
    try std.testing.expectApproxEqAbs(@as(f32, 252), layout.boxOfNode(ui.doc.node(popover)).?.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 50), layout.boxOfNode(ui.doc.node(nested)).?.w, 0.01);
    ui.resize(500, 300, 1);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 322), layout.boxOfNode(ui.doc.node(popover)).?.w, 0.01);
    ui.resize(700, 300, 1);
    _ = try ui.update();
    try std.testing.expectApproxEqAbs(@as(f32, 340), layout.boxOfNode(ui.doc.node(popover)).?.w, 0.01);
    try std.testing.expect(!try ui.update());
}

test "container queries follow a moved tab and release its previous pane and stylesheet" {
    const ui = try testUi(
        \\<style>.pane{container-type:inline-size} #small{width:150px} #large{width:720px}</style>
        \\<div id="small" class="pane"><div id="tab"></div></div><div class="pane" id="large"></div>
    );
    defer ui.destroy();
    const tab = ui.doc.elementById("tab");
    const small = ui.doc.elementById("small");
    const large = ui.doc.elementById("large");
    const sheet = try ui.doc.addStylesheet("#tab { width:50cqw; @container (min-width: 500px) { height:42px } }");
    _ = try ui.update();
    const box = layout.boxOfNode(ui.doc.node(tab)).?;
    try std.testing.expectEqual(@as(f32, 75), box.w);
    try std.testing.expectEqual(@as(f32, 0), box.h);
    ui.doc.appendChild(large, tab);
    ui.doc.destroy(small);
    _ = try ui.update();
    try std.testing.expectEqual(@as(f32, 360), box.w);
    try std.testing.expectEqual(@as(f32, 42), box.h);
    ui.doc.removeStylesheet(sheet);
    _ = try ui.update();
    try std.testing.expectEqual(@as(f32, 720), box.w);
    try std.testing.expectEqual(@as(f32, 0), box.h);
}

test "CPU damage stays local across transformed and clipped hover controls" {
    const ui = try testUi(
        \\<style>body { margin:0 }
        \\.row { width:120px;height:24px; overflow:hidden }
        \\.row:hover { background:#abc;color:#444 }
        \\.row:hover span { transform: translateX(3px); opacity:.6 }
        \\</style><div class="row"><span>one</span></div><div class="row"><span>two</span></div>
        \\<div style="height:140px"></div><div>unchanged</div>
    );
    defer ui.destroy();
    const gpa = std.testing.allocator;
    const cpu = @import("render/cpu.zig");
    var renderer = cpu.Renderer.init(gpa, ui.fonts);
    defer renderer.deinit();
    var cache = @import("render/damage.zig").Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    try cache.remember(&ui.dl, 1);
    try std.testing.expect(cache.region(&ui.dl, 1, &renderer).?.isEmpty());
    var frame = try cpu.Image.init(gpa, 400, 300);
    defer frame.deinit(gpa);
    var full = try cpu.Image.init(gpa, 400, 300);
    defer full.deinit(gpa);
    try renderer.render(&ui.dl, &frame, 1);
    for ([_]f32{ 10, 34, 10, 80 }) |y| {
        ui.ix.pointerMove(20, y, .{});
        _ = try ui.update();
        const damage = cache.region(&ui.dl, 1, &renderer) orelse return error.FullRepaint;
        try std.testing.expect(!damage.isEmpty() and damage.right() < 150 and damage.bottom() < 70);
        try renderer.render(&ui.dl, &full, 1);
        for (0..300) |py| for (0..400) |px| {
            const at = (py * 400 + px) * 4;
            if (!std.mem.eql(u8, frame.px[at..][0..4], full.px[at..][0..4]))
                try std.testing.expect(damage.contains(.{ .x = @as(f32, @floatFromInt(px)) + 0.5, .y = @as(f32, @floatFromInt(py)) + 0.5 }));
        };
        @memcpy(frame.px, full.px);
        try cache.remember(&ui.dl, 1);
    }
}

test "pointer shapes follow text runs, links, disabled fields, hover rules and departure" {
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<style>body{margin:0}div,a,input{display:block;box-sizing:border-box;height:30px;width:210px;line-height:30px}#edge:hover{cursor:col-resize}</style>
        \\<div>Hello</div><a href="https://example.org"><span>Website</span></a>
        \\<input readonly><input disabled><div id="edge"></div><div style="user-select:none">Label</div>
    );
    ui.resize(300, 230, 1);
    _ = try ui.update();
    const ix = &ui.ix;
    ix.pointerMove(3, 12, .{});
    try t.expectEqual(events.Cursor.text, ix.cursor);
    ix.pointerMove(180, 12, .{});
    try t.expectEqual(events.Cursor.default, ix.cursor);
    ix.pointerMove(3, 42, .{});
    try t.expectEqual(events.Cursor.pointer, ix.cursor);
    ix.pointerMove(100, 72, .{});
    try t.expectEqual(events.Cursor.text, ix.cursor);
    ix.pointerMove(100, 102, .{});
    try t.expectEqual(events.Cursor.default, ix.cursor);
    ix.pointerMove(100, 132, .{});
    _ = try ui.update();
    try t.expectEqual(events.Cursor.col_resize, ix.cursor);
    ix.pointerLeaveWindow();
    try t.expectEqual(events.Cursor.default, ix.cursor);
    ix.pointerMove(3, 162, .{});
    try t.expectEqual(events.Cursor.default, ix.cursor);
}

test "CoreText at 3x supplies both native GPU atlases and the CPU fallback" {
    if (!ios and builtin.os.tag != .macos) return error.SkipZigTest;
    if (builtin.os.tag == .macos and envFlag("ELECTROBUN_UI_PORTABLE_TEXT")) return error.SkipZigTest;
    const t = std.testing;
    const ui = try Ui.create(t.allocator, .{});
    defer ui.destroy();
    try ui.setHtml("<body style='margin:0;font-family:system-ui;font-size:20px;color:black'>A👋</body>");
    ui.resize(96, 40, 3);
    ui.setTransparent(true);
    _ = try ui.update();

    const Atlas = struct {
        var heights = [_]u32{ 0, 0 };
        fn upload(kind: u32, _: u32, _: u32, _: u32, h: u32, _: [*]const u8) callconv(.c) void {
            if (kind < heights.len) heights[kind] = h;
        }
    };
    var gpu = @import("render/gpu.zig").Renderer.initBrowser(t.allocator, ui.fonts);
    defer gpu.deinitSinglePass();
    gpu.atlas_upload = Atlas.upload;
    gpu.configureNativeFrame(&ui.images, 288, 120);
    _ = try gpu.browserFrame(&ui.dl, 288, 120, 3);
    for (Atlas.heights) |height| try t.expect(height > 30);

    var surface = @import("render/damage.zig").Surface.init(t.allocator);
    defer surface.reset();
    const image = try surface.draw(ui, 288, 120, 3);
    var black = false;
    var color = false;
    for (0..image.px.len / 4) |i| {
        const px = image.px[i * 4 ..][0..4];
        if (px[3] < 128) continue;
        if (px[0] == 0 and px[1] == 0 and px[2] == 0) black = true;
        if (px[0] != px[2]) color = true;
    }
    try t.expect(black and color);
}

test "minified image-rendering auto integrates thin strokes in CPU and GPU draws" {
    const t = std.testing;
    const cpu = @import("render/cpu.zig");
    const gpu = @import("render/gpu.zig");
    const ui = try testUi(
        \\<style>body{margin:0} img{display:block;width:4px;height:4px}</style>
        \\<img src="slot:grid"><img src="slot:grid" style="image-rendering:pixelated">
        \\<img src="slot:grid" style="width:16px;height:16px">
        \\<img src="slot:grid" style="transform:scale(4);transform-origin:top left">
    );
    defer ui.destroy();
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |i| {
        const value: u8 = if (i % 4 == 0) 255 else 0;
        pixels[i * 4 ..][0..4].* = .{ value, value, value, 255 };
    }
    try ui.images.setPixels("slot:grid", 16, 16, &pixels);
    _ = try ui.update();
    var renderer = cpu.Renderer.init(ui.gpa, ui.fonts);
    defer renderer.deinit();
    renderer.store = &ui.images;
    var target = try cpu.Image.init(ui.gpa, 32, 48);
    defer target.deinit(ui.gpa);
    var cache = @import("render/damage.zig").Cache{ .arena = .init(ui.gpa) };
    defer cache.deinit();
    _ = try cache.render(&renderer, &ui.dl, &target, 1);
    try t.expectEqual([4]u8{ 64, 64, 64, 255 }, target.get(1, 1));
    try t.expectEqual([4]u8{ 0, 0, 0, 255 }, target.get(1, 5));
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, target.get(4, 10));

    var presenter = gpu.Renderer.initBrowser(ui.gpa, ui.fonts);
    defer presenter.deinitSinglePass();
    presenter.store = &ui.images;
    presenter.image_limit = 1024;
    _ = try presenter.browserFrame(&ui.dl, 32, 48, 1);
    const draws = presenter.image_draws.items;
    try t.expectEqual(4, draws.len);
    try t.expectEqual(4, draws[0][3]);
    const level = ui.images.get(@intCast(draws[0][1])).?;
    try t.expectEqual(@intFromPtr(level.px.ptr), draws[0][5]);
    try t.expectEqualSlices(u8, &.{ 64, 64, 64, 255 }, level.px[0..4]);
    const original = ui.images.load("slot:grid").?;
    for (draws[1..]) |draw| try t.expectEqual(original, draw[1]);

    // A gallery slot can change without changing geometry or texture IDs.
    const first = draws[0];
    @memset(&pixels, 255);
    try ui.images.setPixels("slot:grid", 16, 16, &pixels);
    _ = try ui.update();
    _ = try cache.render(&renderer, &ui.dl, &target, 1);
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, target.get(1, 1));
    _ = try presenter.browserFrame(&ui.dl, 32, 48, 1);
    const next = presenter.image_draws.items[0];
    try t.expectEqual(first[1], next[1]);
    try t.expect(first[2] != next[2]);
}

test "minified cover keeps fractional cropping and selects by device pixels" {
    const t = std.testing;
    const ui = try testUi("<img src='slot:a' style='display:block;width:4px;height:4px;object-fit:cover'>");
    defer ui.destroy();
    const pixels: [17 * 11 * 4]u8 = @splat(255);
    try ui.images.setPixels("slot:a", 17, 11, &pixels);
    for ([_]f32{ 2.75, 1.25, 2.75 }) |scale| {
        ui.resize(32, 32, scale);
        _ = try ui.update();
        const draw = for (ui.dl.cmds.items) |cmd| {
            if (cmd == .image) break cmd.image;
        } else return error.MissingImage;
        const original = ui.images.load("slot:a").?;
        if (scale == 1.25) {
            try t.expect(draw.image != original);
            try t.expectEqual(@as(f32, 1.5), draw.src.x);
            try t.expectEqual(@as(f32, 5.5), draw.src.w);
            try t.expectEqual(@as(f32, 5.5), draw.src.h);
        } else {
            try t.expectEqual(original, draw.image);
            try t.expectEqual(@as(f32, 3), draw.src.x);
            try t.expectEqual(@as(f32, 11), draw.src.w);
        }
    }
}

test "animated gradient background positioning clips ink and stops at hover end" {
    const ui = try testUi(
        \\<style>body { margin: 0 } div { width: 100px; height: 20px }
        \\ [data-hot=true] { background-image: linear-gradient(110deg, red, blue) !important;
        \\ background-size: 250% 100% !important; animation: shimmer 2.8s ease-in-out infinite }
        \\ @keyframes shimmer { from { background-position: 75% 0 } to { background-position: -50% 0 } }
        \\ </style><div id="hot"></div><div id="cold"></div>
    );
    defer ui.destroy();
    const hot = ui.doc.elementById("hot");
    try std.testing.expect(!ui.wantsFrames());
    try ui.doc.setAttribute(hot, "data-hot", "true");
    for ([_]f64{ 0, 1.4 }, [_]f32{ -112.5, -18.75 }) |time, x| {
        ui.tick(time);
        _ = try ui.update();
        try std.testing.expect(ui.wantsFrames());
        try std.testing.expectEqual(time != 0, ui.composite_only);
        var count: usize = 0;
        for (ui.dl.cmds.items) |cmd| if (cmd == .gradient) {
            count += 1;
            try std.testing.expectApproxEqAbs(x, cmd.gradient.rect.x, 0.1);
            try std.testing.expectEqual(@as(f32, 250), cmd.gradient.rect.w);
            try std.testing.expectEqual(@as(f32, 100), cmd.gradient.clip.w);
        };
        try std.testing.expectEqual(1, count);
    }
    try std.testing.expect(!try ui.update()); // Same phase has no new pixels.
    try ui.doc.setAttribute(hot, "data-hot", "false");
    _ = try ui.update();
    try std.testing.expect(!ui.composite_only);
    try std.testing.expect(!ui.wantsFrames());
    try ui.doc.setAttribute(hot, "data-hot", "true");
    _ = try ui.update();
    try std.testing.expect(ui.wantsFrames());
    ui.destroyNode(hot);
    _ = try ui.update();
    try std.testing.expect(!ui.wantsFrames());
}

test "animated gradient compositor matches a rebuilt batch, including reordered z layers" {
    const t = std.testing;
    const gpu = @import("render/gpu.zig");
    const ui = try testUi(
        \\<style>body{margin:0} div, span {width:100px;height:20px;background-image:linear-gradient(110deg,red,blue);
        \\ background-size:250% 100%;animation:shimmer 2s linear infinite}
        \\ @keyframes shimmer {from { background-position:75% 0 } to { background-position:-50% 0 }}
        \\ </style><div>title</div><div style="position:absolute;left:50px;z-index:-1"></div>
        \\<span>inline</span><img src="slot:avatar" style="width:2px;height:2px">
    );
    defer ui.destroy();
    try ui.images.setPixels("slot:avatar", 1, 1, &.{ 255, 0, 0, 255 });
    _ = try ui.update();
    var presenter = gpu.Renderer.initBrowser(ui.gpa, ui.fonts);
    defer presenter.deinitSinglePass();
    presenter.store = &ui.images;
    presenter.image_limit = 1024;
    presenter.atlas_upload = struct {
        fn upload(_: u32, _: u32, _: u32, _: u32, _: u32, _: [*]const u8) callconv(.c) void {}
    }.upload;
    const generation = ui.dl.generation;
    const before = try ui.gpa.dupe(u8, try presenter.browserFrame(&ui.dl, 400, 300, 1));
    defer ui.gpa.free(before);
    ui.tick(0.5);
    try t.expect(try ui.update());
    try t.expect(ui.composite_only);
    try t.expectEqual(generation, ui.dl.generation);
    const after = try ui.gpa.dupe(u8, presenter.recomposeGradients(&ui.dl).?);
    defer ui.gpa.free(after);
    try t.expect(!std.mem.eql(u8, before, after));
    ui.doc.needs_paint = true;
    try t.expect(try ui.update());
    try t.expect(!ui.composite_only);
    try t.expect(presenter.recomposeGradients(&ui.dl) == null);
    try t.expectEqualSlices(u8, after, try presenter.browserFrame(&ui.dl, 400, 300, 1));
    ui.tick(1);
    try t.expect(try ui.update());
    try t.expect(presenter.recomposeGradients(&ui.dl) != null);
    try ui.images.setPixels("slot:avatar", 1, 1, &.{ 0, 0, 255, 255 });
    try t.expect(presenter.recomposeGradients(&ui.dl) == null);
}

test "compositor only moves inert leaves and opacity within existing layers" {
    const t = std.testing;
    const ui = try testUi(
        \\<style>div {width:10px;height:10px;background-color:red;pointer-events:none;
        \\ animation:move 2s linear infinite}
        \\ @keyframes move {from {transform:translateX(1px);opacity:0.25} to {transform:translateX(40px);opacity:0.75}}
        \\ </style><div aria-hidden="true" id="icon"></div>
    );
    defer ui.destroy();
    ui.tick(0.5);
    try t.expect(try ui.update());
    try t.expect(ui.composite_only);
    try t.expect(!ui.dl.gradient_only);
    const cmds = try ui.gpa.dupe(paint.Cmd, ui.dl.cmds.items);
    defer ui.gpa.free(cmds);
    ui.doc.needs_paint = true;
    try t.expect(try ui.update());
    try t.expectEqual(cmds.len, ui.dl.cmds.items.len);
    for (cmds, ui.dl.cmds.items) |old, new| switch (old) {
        .push_transform => try t.expectEqual(old.push_transform, new.push_transform),
        .push_layer => try t.expectEqual(old.push_layer.opacity, new.push_layer.opacity),
        else => {},
    };
    try ui.doc.setAttribute(ui.doc.elementById("icon"), "style", "pointer-events:auto");
    _ = try ui.update();
    ui.tick(1);
    try t.expect(try ui.update());
    try t.expect(!ui.composite_only);
}

test "Notes editor highlights Markdown fences in source and visual modes" {
    const t = std.testing;
    const syntax = @import("code_syntax.zig");
    const ui = try testUi("<textarea id='notes' data-markdown-syntax style='width:480px;height:480px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("notes");
    const text = "β const\r\n```ts title\r\nconst a = 12;\r\n```\r\n~~~py\ndef x(): # foo\n~~~\n```unknown\nconst b = 5\n```";
    try ui.ix.setValue(id, text);
    for ([_][]const u8{ "false", "visual" }) |mode| {
        try ui.doc.setAttribute(id, "markdown", mode);
        _ = try ui.update();
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expectEqual(text.len, il.syntax.len);
        for ([_][]const u8{ "const", "const a", "12", "def", "# foo", "const b" }, [_]syntax.Kind{ .plain, .keyword, .number, .keyword, .comment, .plain }) |part, kind| {
            try t.expectEqual(kind, il.syntax[std.mem.indexOf(u8, text, part).?]);
        }
    }
}

test "Notes editor paints JavaScript calls and strings in compact and multiline Markdown fences" {
    const t = std.testing;
    const ui = try testUi("<textarea id='notes' data-markdown-syntax style='color:white;background:#111;width:380px;height:260px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("notes");
    const text = "β\n```javascript console.log('hi') ```\n```js\nconsole.log('hi')\n```";
    try ui.ix.setValue(id, text);
    for ([_][]const u8{ "false", "visual" }) |mode| {
        try ui.doc.setAttribute(id, "markdown", mode);
        _ = try ui.update();
        const il = layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
        try t.expectEqual(text.len, il.syntax.len);
        try t.expectEqual(if (mode[0] == 'v') @as(usize, 2) else 0, il.markdown_boxes.len);
        var calls: usize = 0;
        var strings: usize = 0;
        for (ui.dl.cmds.items) |cmd| {
            if (cmd != .glyphs) continue;
            if (cmd.glyphs.color.eql(geom.Color.hex(0xd8acff))) calls += cmd.glyphs.glyphs.len;
            if (cmd.glyphs.color.eql(geom.Color.hex(0x99e3b4))) strings += cmd.glyphs.glyphs.len;
        }
        try t.expectEqual(2 * "log".len, calls);
        try t.expectEqual(2 * "'hi'".len, strings);
    }
}

test "native and markup keywords paint in standalone editors and both Markdown modes" {
    const t = std.testing;
    const ui = try testUi("<textarea id='editor' data-code-editor style='color:white;background:#111;width:380px;height:260px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("editor");
    for ([_][]const u8{ "go", "odin", "c", "cpp", "objective-c", "objective-cpp", "html", "css" }, [_][]const u8{ "func run()", "run :: proc()", "typedef int X;", "namespace App {}", "@interface App", "@implementation App", "<main>demo</main>", "body { color: black; }" }) |label, code| {
        try ui.doc.setAttribute(id, "data-language", label);
        for ([_][]const u8{ "editor", "false", "visual" }) |mode| {
            if (mode[0] == 'e') {
                try ui.doc.removeAttribute(id, "data-markdown-syntax");
                try ui.doc.setAttribute(id, "markdown", "false");
                try ui.ix.setValue(id, code);
            } else {
                try ui.doc.setAttribute(id, "data-markdown-syntax", "");
                try ui.doc.setAttribute(id, "markdown", mode);
                const src = try std.mem.concat(t.allocator, u8, &.{ "\x60\x60\x60", label, "\n", code, "\n\x60\x60\x60" });
                defer t.allocator.free(src);
                try ui.ix.setValue(id, src);
            }
            _ = try ui.update();
            var painted = false;
            for (ui.dl.cmds.items) |cmd| {
                if (cmd == .glyphs and cmd.glyphs.color.eql(geom.Color.hex(0xd8acff))) painted = true;
            }
            if (!painted) std.debug.print("No highlighted token for {s} in {s}\n", .{ label, mode });
            try t.expect(painted);
        }
    }
}
