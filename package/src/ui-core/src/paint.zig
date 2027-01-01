//! Painting: walks the laid-out tree in CSS painting order (stacking contexts,
//! z-index, positioned elements) and emits a backend-agnostic display list.
//! All coordinates are absolute CSS pixels; transforms and clips are explicit
//! stack operations so the GPU and CPU renderers interpret them identically.
const std = @import("std");
const dom = @import("dom.zig");
const geom = @import("geom.zig");
const text_marks = @import("text_marks.zig");
const style_mod = @import("style.zig");
const layout = @import("layout.zig");
const inline_mod = @import("inline.zig");
const markdown_style = @import("markdown_style.zig");
const font = @import("text/font.zig");
const props = @import("css/properties.zig");
const range_mod = @import("range.zig");
const minimap = @import("minimap.zig");
const editor_gutter = @import("editor_gutter.zig");
const scrollbar = @import("scrollbar.zig");
const refresh = @import("refresh.zig");
const Palette = @import("code_syntax.zig").Palette;
const diagnostic_colors = [_]u32{ 0xf14c4c, 0xe5ab20, 0x3794ff, 0x8996a7 };

const Allocator = std.mem.Allocator;
const Document = dom.Document;
const NodeId = dom.NodeId;
const null_id = dom.null_id;
const Style = style_mod.Style;
const Rect = geom.Rect;
const Color = geom.Color;
const Corners = geom.Corners;
const Edges = geom.Edges;
const Item = layout.Item;
const Box = layout.Box;

pub const BorderSide = struct {
    width: f32,
    color: Color,
    style: props.BorderStyle,
};

pub const GlyphInstance = struct {
    id: u32,
    font: font.FontId,
    x: f32, // baseline origin, absolute
    y: f32,
};

pub const Cmd = union(enum) {
    /// filled (rounded) rectangle
    rect: struct { rect: Rect, radii: Corners, color: Color },
    /// border ring between the border box and the padding box
    border: struct { rect: Rect, radii: Corners, sides: [4]BorderSide },
    /// box-shadow; outer shadows are clipped to outside `box`, inset inside it
    shadow: struct { box: Rect, radii: Corners, offset_x: f32, offset_y: f32, blur: f32, spread: f32, color: Color, inset: bool },
    gradient: struct { rect: Rect, radii: Corners, clip: Rect, gradient: style_mod.Gradient },
    glyphs: struct { glyphs: []const GlyphInstance, color: Color, size: f32, shadow: ?style_mod.Shadow = null, italic: bool = false },
    // Keep source changes visible to retained CPU damage tracking even
    // when a dynamic image reuses the same id and dimensions.
    image: struct { rect: Rect, radii: Corners, image: u32, src: Rect, opacity: f32 = 1, pixelated: bool = false, version: u32 = 0 },
    /// a native surface (webview, wgpu view) occupies this rect
    surface: struct { rect: Rect, node: NodeId },
    push_clip: ClipEntry,
    pop_clip,
    push_layer: struct { opacity: f32, bounds: Rect, filters: []const style_mod.Filter = &.{}, backdrop: []const style_mod.Filter = &.{}, radii: Corners = .{} },
    pop_layer,
    push_transform: geom.Transform,
    pop_transform,
};

pub const textarea_grip_size: f32 = 12;

pub const HitRegion = struct {
    bar: scrollbar.Axis = .none,
    resize: bool = false,
    // Keep text distinct from its parent's padding without a second glyph scan.
    text: bool = false,
    node: NodeId,
    rect: Rect,
    radii: Corners,
    /// intersection of active overflow clips (same space as `rect`)
    clip: Rect,
    /// maps window coordinates into the region's coordinate space
    inv: geom.Transform,
};

// A command index, not a pointer: the display list grows while painting
// and negative stacking contexts can rotate an already painted range.
const AnimationSlot = struct {
    node: NodeId,
    prop: props.PropId,
    index: usize,
    area: Rect,
};

pub const DisplayList = struct {
    // Bound both host-side mapping and per-frame matching cost. Dense
    // animations continue through the ordinary painter.
    pub const max_animation_slots = 64;
    animation_slots: std.ArrayList(AnimationSlot) = .empty,
    animation_overflow: bool = false,
    gradient_only: bool = false,
    generation: u64 = 0,
    arena: std.heap.ArenaAllocator,
    retained: Retained = .{},
    cmds: std.ArrayList(Cmd) = .empty,
    /// hit-test regions in paint order (last = topmost)
    hits: std.ArrayList(HitRegion) = .empty,
    /// hit regions for native-surface anchoring
    surfaces: std.ArrayList(struct { node: NodeId, rect: Rect }) = .empty,
    /// window drag regions (app-region: drag)
    drag_regions: std.ArrayList(Rect) = .empty,
    no_drag_regions: std.ArrayList(Rect) = .empty,
    width: f32 = 0,
    height: f32 = 0,
    background: Color = Color.white,

    pub fn init(gpa: Allocator) DisplayList {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }
    pub fn deinit(dl: *DisplayList) void {
        dl.arena.child_allocator.free(dl.retained.buffer);
        dl.arena.deinit();
    }
    pub fn reset(dl: *DisplayList) void {
        _ = dl.arena.reset(.retain_capacity);
        dl.cmds = .empty;
        dl.animation_slots = .empty;
        dl.animation_overflow = false;
        dl.gradient_only = false;
        dl.generation +%= 1;
        dl.hits = .empty;
        dl.surfaces = .empty;
        dl.drag_regions = .empty;
        dl.no_drag_regions = .empty;
    }
    fn a(dl: *DisplayList) Allocator {
        return dl.arena.allocator();
    }
    pub fn push(dl: *DisplayList, c: Cmd) !void {
        try dl.cmds.append(dl.a(), c);
    }

    fn rememberAnimation(dl: *DisplayList, node: NodeId, prop: props.PropId, area: Rect, index: usize) void {
        if (dl.animation_overflow) return;
        if (dl.animation_slots.items.len >= max_animation_slots) {
            dl.animation_overflow = true;
            return;
        }
        dl.animation_slots.append(dl.a(), .{ .node = node, .prop = prop, .index = index, .area = area }) catch {
            dl.animation_overflow = true;
        };
    }

    /// Only called for an otherwise unchanged scene. Return null to repaint
    /// normally if even one property would change stacking or hit geometry.
    pub fn composite(dl: *DisplayList, animator: *const @import("anim.zig").Animator) ?bool {
        dl.gradient_only = false;
        if (dl.animation_overflow or dl.animation_slots.items.len == 0 or
            animator.running.items.len != 0 or animator.keyframes.items.len == 0 or animator.keyframes.items.len > max_animation_slots) return null;
        var changed = false;
        var gradients = true;
        for (animator.keyframes.items) |k| {
            const node = animator.doc.get(k.node) orelse return null;
            const ns = style_mod.get(node) orelse return null;
            if (ns.child_reads_local) return null;
            const st = &ns.s;
            for (k.props_used) |prop| {
                var found = false;
                for (dl.animation_slots.items) |slot| {
                    if (slot.node != k.node or slot.prop != prop) continue;
                    found = true;
                    const cmd = &dl.cmds.items[slot.index];
                    switch (prop) {
                        .background_position => {
                            // Mixed raster/gradient backgrounds also move
                            // image quads and may need their own clips.
                            for (st.background_image) |bg| if (bg != .gradient) return null;
                            const rect = gradientRect(st, slot.area);
                            if (!cmd.gradient.rect.eql(rect)) changed = true;
                            cmd.gradient.rect = rect;
                        },
                        .opacity => {
                            gradients = false;
                            if (st.opacity <= 0.001 or st.opacity >= 1) return null;
                            if (cmd.push_layer.opacity != st.opacity) changed = true;
                            cmd.push_layer.opacity = st.opacity;
                        },
                        .transform => {
                            gradients = false;
                            const t = computeTransform(st, slot.area);
                            if (!st.hasTransform() or t.isIdentity()) return null;
                            if (!std.meta.eql(cmd.push_transform, t)) changed = true;
                            cmd.push_transform = t;
                        },
                        else => return null,
                    }
                }
                if (!found) return null;
            }
        }
        dl.gradient_only = gradients;
        if (changed and !gradients) dl.generation +%= 1;
        return changed;
    }

    /// Topmost node under a window-space point.
    pub fn hitTest(dl: *const DisplayList, x: f32, y: f32) NodeId {
        return dl.hitTestLive(x, y, null);
    }

    /// Hit test, skipping regions whose node was destroyed since the last
    /// paint (e.g. a closed popup) when `doc` is given.
    pub fn hitTestLive(dl: *const DisplayList, x: f32, y: f32, doc: ?*const dom.Document) NodeId {
        return if (dl.regionAt(x, y, doc)) |h| h.node else null_id;
    }

    pub fn regionAt(dl: *const DisplayList, x: f32, y: f32, doc: ?*const dom.Document) ?*const HitRegion {
        var i = dl.hits.items.len;
        while (i > 0) {
            i -= 1;
            const h = dl.hits.items[i];
            if (doc) |d| if (d.get(h.node) == null) continue;
            const p = h.inv.apply(.{ .x = x, .y = y });
            if (!h.clip.contains(p)) continue;
            if (!h.rect.contains(p)) continue;
            if (!h.radii.isZero() and @import("render/sdf.zig").roundedRect(p.x, p.y, h.rect, h.radii) > 0) continue;
            return &dl.hits.items[i];
        }
        return null;
    }
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// image id for an <img> / url(), or null if not loaded
    image_for: ?*const fn (ctx: ?*anyopaque, url: []const u8) ?ImageRef = null,
    /// Optional prefiltered half-resolution level for minified rasters.
    half_image: ?*const fn (ctx: ?*anyopaque, id: u32) ?u32 = null,
    /// caret / selection for focused text controls
    text_state: ?*const fn (ctx: ?*anyopaque, node: NodeId) ?TextState = null,
    /// rasterize an inline <svg> at a size (CSS px) with currentColor
    svg_image: ?*const fn (ctx: ?*anyopaque, node: NodeId, w: f32, h: f32, color: Color) ?ImageRef = null,
    /// time in seconds for caret blinking
    caret_visible: bool = true,
};

pub const ImageRef = struct { id: u32, w: f32, h: f32, version: u32 = 0 };

pub const TextRun = struct {
    start: u32,
    end: u32,
    foreground: ?Color = null,
    background: ?Color = null,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,

    fn at(runs: []const TextRun, src: u32) ?*const TextRun {
        var lo: usize = 0;
        var hi = runs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (runs[mid].end <= src) lo = mid + 1 else hi = mid;
        }
        return if (lo < runs.len and runs[lo].start <= src) &runs[lo] else null;
    }
};

pub const Diagnostic = struct {
    start: u32,
    end: u32,
    kind: u2,
    fn firstAfter(items: []const Diagnostic, offset: u32) usize {
        var lo: usize = 0;
        var hi = items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (items[mid].end <= offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};
/// Sorted, disjoint secondary selections of a code editor. A collapsed
/// range is a caret. UTF-8 offsets in textarea values equal layout offsets.
pub const Selection = struct {
    anchor: u32,
    caret: u32,
    // The painter consumes normalized bounds. The editor also tracks
    // which end moves and a preferred column through shorter lines.
    reversed: bool = false,
    goal_x: ?f32 = null,
};
pub const TextState = struct {
    show_minimap_thumb: bool = false,
    suggestion: []const u8 = "",
    extra_selections: []const Selection = &.{},
    search_hits: []const @import("editor_search.zig").Range = &.{},
    diagnostics: []const Diagnostic = &.{},
    styled: bool = false,
    runs: []const TextRun = &.{},
    caret: inline_mod.TextOffset,
    anchor: inline_mod.TextOffset,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
};

const ClipEntry = struct { rect: Rect, radii: Corners };
const unbounded = Rect{ .x = -1e9, .y = -1e9, .w = 2e9, .h = 2e9 };

/// Immutable for this frame. Sibling stacking contexts retain one pointer
/// rather than copying their entire clip stack on deferral and again on use.
/// Keep exact hit bounds separate from the one-device-pixel ink margin.
const ClipPath = struct {
    parent: ?*const ClipPath,
    depth: usize,
    entry: ClipEntry,
    hit: Rect,
    ink: Rect,

    fn replay(path: *const ClipPath, dl: *DisplayList) !void {
        // Renderers still need every original rounded clip in parent-first
        // order. Walk backwards into the reserved slice without recursion.
        const cmds = try dl.cmds.addManyAsSlice(dl.a(), path.depth);
        var current: ?*const ClipPath = path;
        while (current) |clip| : (current = clip.parent) {
            cmds[clip.depth - 1] = .{ .push_clip = clip.entry };
        }
    }
};

/// A boundary between complete paint sequences. Keep hit testing and native
/// surfaces in the same order as the commands that draw them.
const PaintMark = struct {
    cmds: usize,
    hits: usize,
    surfaces: usize,
    drag_regions: usize,
    no_drag_regions: usize,

    fn capture(dl: *const DisplayList) PaintMark {
        var mark: PaintMark = undefined;
        inline for (comptime std.meta.fieldNames(PaintMark)) |name| {
            @field(mark, name) = @field(dl, name).items.len;
        }
        return mark;
    }

    fn insertBefore(flow: PaintMark, dl: *DisplayList, negative: PaintMark) void {
        const end = dl.cmds.items.len;
        for (dl.animation_slots.items) |*slot| {
            if (slot.index >= negative.cmds) {
                slot.index -= negative.cmds - flow.cmds;
            } else if (slot.index >= flow.cmds) {
                slot.index += end - negative.cmds;
            }
        }
        inline for (comptime std.meta.fieldNames(PaintMark)) |name| {
            const start = @field(flow, name);
            const mid = @field(negative, name);
            const items = @field(dl, name).items;
            if (mid > start and mid < items.len) std.mem.rotate(@TypeOf(items[0]), items[start..], mid - start);
        }
    }
};

/// Cache non-overlapping, self-contained normal-flow runs. The first paint
/// after layout never records. Subsequent paint-only frames can reuse labels,
/// rows and whole static groups. The single allocation includes all glyphs,
/// commands, hit regions and metadata, and is bounded per display list.
const Retained = struct {
    const Entry = struct {
        node: NodeId,
        x: f32,
        y: f32,
        clip: Rect,
        ink: Rect,
        revision: u64,
        scroll_x: f32,
        scroll_y: f32,
        cmds: []const Cmd,
        hits: []const HitRegion,
    };
    const limit = 256 * 1024;
    buffer: []u8 = &.{},
    storage: std.heap.FixedBufferAllocator = undefined,
    entries: []Entry = &.{},
    count: usize = 0,
    epoch: ?u64 = null,
    owner: ?*Document = null,
    scale: f32 = 0,
    recording: bool = false,
    reused: usize = 0,
    cold_frames: u8 = 0,
    empty_sample: bool = false,

    fn begin(r: *Retained, p: *Painter) void {
        // Scroll offsets or style edits can invalidate most of a sample.
        // Rebuild only after sustained misses, never twice in one frame.
        if (r.count != 0 and r.reused * 2 < r.count) {
            r.cold_frames += 1;
            if (r.cold_frames == 16) r.count = 0;
        } else r.cold_frames = 0;
        p.doc.paint_revision +%= 1;
        if (r.recording and r.count == 0) r.empty_sample = true;
        r.reused = 0;
        r.recording = false;
        if (r.epoch != p.doc.layout_epoch or r.owner != p.doc or r.scale != p.scale) {
            r.count = 0;
            r.empty_sample = false;
            r.epoch = p.doc.layout_epoch;
            r.owner = p.doc;
            r.scale = p.scale;
            return;
        }
        if (r.count != 0 or r.empty_sample or p.dl.hits.items.len < 16) return;
        const gpa = p.dl.arena.child_allocator;
        const size = @min(limit, p.dl.hits.items.len *| 256);
        if (size > r.buffer.len) {
            const next = gpa.alloc(u8, size) catch return;
            gpa.free(r.buffer);
            r.buffer = next;
        }
        r.cold_frames = 0;
        r.storage = .init(r.buffer);
        r.entries = r.storage.allocator().alloc(Entry, r.buffer.len / 512) catch return;
        r.recording = true;
    }

    fn replay(r: *Retained, p: *Painter, n: *const dom.Node, x: f32, y: f32) !bool {
        const slot = n.paint_slot;
        if (slot == 0 or slot > r.count) return false;
        const entry = &r.entries[slot - 1];
        if (entry.node != n.id or entry.revision != n.paint_revision or
            entry.x != x or entry.y != y or entry.scroll_x != n.scroll_x or entry.scroll_y != n.scroll_y or
            !entry.clip.eql(p.currentClip()) or !entry.ink.eql(p.currentInk())) return false;
        try p.dl.cmds.appendSlice(p.a(), entry.cmds);
        try p.dl.hits.appendSlice(p.a(), entry.hits);
        r.reused += 1;
        return true;
    }

    fn capture(r: *Retained, p: *Painter, mark: PaintMark, n: *dom.Node, x: f32, y: f32) void {
        const dl = p.dl;
        if (mark.drag_regions != dl.drag_regions.items.len or mark.no_drag_regions != dl.no_drag_regions.items.len or
            mark.surfaces != dl.surfaces.items.len) return;
        const cmds = dl.cmds.items[mark.cmds..];
        const hits = dl.hits.items[mark.hits..];
        if (cmds.len == 0 or (cmds.len < 3 and hits.len < 4)) return;
        // Keep only value commands and make glyphs independent of both
        // the frame arena and the style/shape data retired by Ui.update.
        for (cmds) |c| switch (c) {
            .glyphs, .rect, .border, .shadow, .push_clip, .pop_clip => {},
            else => return,
        };
        const a = r.storage.allocator();
        const start = r.storage.end_index;
        const copy = a.dupe(Cmd, cmds) catch return;
        for (copy) |*cmd| if (cmd.* == .glyphs) {
            cmd.glyphs.glyphs = a.dupe(GlyphInstance, cmd.glyphs.glyphs) catch {
                r.storage.end_index = start;
                return;
            };
        };
        const targets = a.dupe(HitRegion, hits) catch {
            r.storage.end_index = start;
            return;
        };
        r.entries[r.count] = .{
            .node = n.id,
            .revision = n.paint_revision,
            .x = x,
            .y = y,
            .clip = p.currentClip(),
            .ink = p.currentInk(),
            .scroll_x = n.scroll_x,
            .scroll_y = n.scroll_y,
            .cmds = copy,
            .hits = targets,
        };
        r.count += 1;
        n.paint_slot = @intCast(r.count);
        p.doc.has_paint_slots = true;
        if (r.count == r.entries.len) r.recording = false;
    }
};

const Deferred = struct {
    it: Item,
    z: i32,
    order: u32,
    /// absolute position of the element's parent box origin
    px: f32,
    py: f32,
    clip_path: ?*const ClipPath,
    transforms: []const geom.Transform,
};

pub const Painter = struct {
    doc: *Document,
    pull: refresh.Gesture = .{},
    L: *layout.Layout,
    dl: *DisplayList,
    hooks: Hooks = .{},
    clip_path: ?*const ClipPath = null,
    transforms: std.ArrayList(geom.Transform) = .empty,
    order: u32 = 0,
    inside_layer: bool = false,
    scale: f32 = 1,
    /// no html/body background leaves the canvas transparent, not white
    transparent_canvas: bool = false,
    /// Increment whenever a subtree depends on external paint state.
    dynamic: usize = 0,

    pub fn paint(p: *Painter) !void {
        const doc = p.doc;
        p.dl.retained.begin(p);
        p.dl.reset();
        p.dl.width = p.L.viewport_w;
        p.dl.height = p.L.viewport_h;
        const root = doc.documentElement();
        if (root == null_id) return;
        // canvas background propagates from html, else body (CSS 2.1 §14.2)
        const rst = style_mod.of(doc, root);
        var bg = rst.background_color;
        if (bg.a == 0) {
            const body = firstChildTag(doc, root, doc.atoms.body);
            if (body != null_id) bg = style_mod.of(doc, body).background_color;
        }
        p.dl.background = if (bg.a != 0) bg else if (p.transparent_canvas) Color.transparent else Color.white;
        try p.paintStackingContext(.{ .node = root }, 0, 0, true);
    }

    fn a(p: *Painter) Allocator {
        return p.dl.arena.allocator();
    }

    fn currentTransform(p: *const Painter) geom.Transform {
        var t = geom.Transform.identity;
        for (p.transforms.items) |x| t = x.then(t);
        return t;
    }

    fn currentInverse(p: *const Painter) geom.Transform {
        if (p.transforms.items.len == 0) return geom.Transform.identity;
        return p.currentTransform().invert() orelse geom.Transform.identity;
    }

    fn currentClip(p: *const Painter) Rect {
        return if (p.clip_path) |path| path.hit else unbounded;
    }

    fn currentInk(p: *const Painter) Rect {
        return if (p.clip_path) |path| path.ink else unbounded;
    }

    fn pushClip(p: *Painter, entry: ClipEntry) !void {
        const pad = 1 / p.scale;
        const viewport = Rect{ .w = p.dl.width, .h = p.dl.height };
        const ink = if (p.clip_path) |path| path.ink else viewport.outset(pad);
        const path = try p.a().create(ClipPath);
        path.* = .{
            .parent = p.clip_path,
            .depth = if (p.clip_path) |parent| parent.depth + 1 else 1,
            .entry = entry,
            .hit = p.currentClip().intersect(entry.rect),
            .ink = ink.intersect(entry.rect.outset(pad)),
        };
        try p.dl.push(.{ .push_clip = entry });
        p.clip_path = path;
    }

    fn popClip(p: *Painter) !void {
        // A clipped-out label may still contribute hits or deferred boxes
        // without producing ink. Those already retain their own clip data.
        if (p.dl.cmds.getLast() == .push_clip) {
            _ = p.dl.cmds.pop();
        } else try p.dl.push(.pop_clip);
        p.clip_path = p.clip_path.?.parent;
    }

    // Only reject ink constrained by explicit clipping, never infer text
    // bounds from a line box. Glyphs, shadows and decorations may overhang.
    // Layers may sample outside the clip and transforms change clip spaces.
    fn clippedOut(p: *const Painter, bounds: ?Rect) bool {
        const path = p.clip_path orelse return false;
        if (p.inside_layer or p.transforms.items.len != 0) return false;
        if (bounds) |r| return path.ink.intersect(r.outset(1 / p.scale)).isEmpty();
        return path.ink.isEmpty();
    }

    fn addHit(p: *Painter, node: NodeId, st: *const Style, r: Rect, radii: Corners, text: bool) !void {
        if (st.pointer_events == .none or st.visibility != .visible) return;
        try p.dl.hits.append(p.a(), .{ .text = text, .node = node, .rect = r, .radii = radii, .clip = p.currentClip(), .inv = p.currentInverse() });
    }

    fn createsStackingContext(st: *const Style, is_root: bool) bool {
        if (is_root) return true;
        if (st.position != .static and st.z_index != null) return true;
        if (st.opacity < 1 or st.hasTransform() or st.filter.len > 0 or st.backdrop_filter.len > 0) return true;
        if (st.position == .fixed or st.position == .sticky) return true;
        return false;
    }

    fn isDeferred(st: *const Style) bool {
        return st.z_index != null or st.position != .static or createsStackingContext(st, false);
    }

    /// Paint an element that forms a stacking context (or positioned element)
    /// at parent origin (px, py).
    fn paintStackingContext(p: *Painter, it: Item, px: f32, py: f32, is_root: bool) Allocator.Error!void {
        const st = p.L.styleOf(it);
        const box = p.L.getBox(it) orelse return;
        if (!box.placed and !is_root) return;
        if (st.display == .none) return;
        const x = px + box.x + box.rel_x;
        const y = py + box.y + box.rel_y;
        const bb = Rect{ .x = x, .y = y, .w = box.w, .h = box.h };

        const animate = it.pseudo == .none and st.animations.len != 0;
        const mark = if (animate) PaintMark.capture(p.dl) else undefined;
        // transform
        var pushed_transform = false;
        if (st.hasTransform()) {
            const t = computeTransform(st, bb);
            if (!t.isIdentity()) {
                try p.dl.push(.{ .push_transform = t });
                try p.transforms.append(p.a(), t);
                pushed_transform = true;
            }
        }
        var pushed_layer = false;
        if (st.opacity < 1 or st.filter.len > 0 or st.backdrop_filter.len > 0) {
            if (st.opacity <= 0.001 and st.filter.len == 0) {
                if (pushed_transform) {
                    try p.dl.push(.pop_transform);
                    _ = p.transforms.pop();
                }
                return;
            }
            try p.dl.push(.{ .push_layer = .{ .opacity = st.opacity, .bounds = bb, .filters = st.filter, .backdrop = st.backdrop_filter, .radii = radiiOf(st, bb) } });
            pushed_layer = true;
        }
        const enclosing_layer = p.inside_layer;
        p.inside_layer = enclosing_layer or pushed_layer;
        defer p.inside_layer = enclosing_layer;
        const layer_cmd = if (pushed_layer) p.dl.cmds.items.len - 1 else 0;

        var deferred: std.ArrayList(Deferred) = .empty;
        var flow: PaintMark = undefined;
        try p.paintElement(it, st, box, x, y, &deferred, &flow);

        // positioned descendants and child stacking contexts, by z-index
        std.mem.sort(Deferred, deferred.items, {}, struct {
            fn lt(_: void, l: Deferred, r: Deferred) bool {
                if (l.z != r.z) return l.z < r.z;
                return l.order < r.order;
            }
        }.lt);
        // We discover positioned descendants while painting normal flow.
        // Insert negative layers between the context background and flow.
        // Each sequence has balanced clips, transforms and opacity layers.
        var i: usize = 0;
        if (deferred.items.len > 0 and deferred.items[0].z < 0) {
            const negative = PaintMark.capture(p.dl);
            while (i < deferred.items.len and deferred.items[i].z < 0) i += 1;
            try p.paintDeferred(deferred.items[0..i]);
            flow.insertBefore(p.dl, negative);
        }
        try p.paintDeferred(deferred.items[i..]);

        if (animate and pushed_layer and st.filter.len == 0 and st.backdrop_filter.len == 0)
            p.dl.rememberAnimation(it.node, .opacity, bb, layer_cmd);
        // Only move a decorative leaf when nothing else depends on its
        // transform: no nested layer bounds, input, semantics or child view.
        if (animate and pushed_transform and !enclosing_layer and !is_root and
            p.doc.node(it.node).first_child == null_id and st.pointer_events == .none and
            !layout.isReplaced(p.doc, it.node) and
            std.mem.eql(u8, p.doc.getAttribute(it.node, "aria-hidden") orelse "", "true") and
            deferred.items.len == 0 and p.dl.hits.items.len == mark.hits and
            p.dl.surfaces.items.len == mark.surfaces and p.dl.drag_regions.items.len == mark.drag_regions and
            p.dl.no_drag_regions.items.len == mark.no_drag_regions and !st.clipsContent() and
            st.filter.len == 0 and st.backdrop_filter.len == 0)
            p.dl.rememberAnimation(it.node, .transform, bb, mark.cmds);

        if (pushed_layer) {
            // the layer must cover everything painted into it: shadows and
            // overflowing descendants extend past the border box
            const cmds = p.dl.cmds.items;
            if (inkBounds(cmds[layer_cmd + 1 ..])) |ink| {
                const l = &cmds[layer_cmd].push_layer;
                l.bounds = l.bounds.unite(ink);
            }
            try p.dl.push(.pop_layer);
        }
        if (pushed_transform) {
            try p.dl.push(.pop_transform);
            _ = p.transforms.pop();
        }
    }

    /// Union of the ink rects of `cmds`, in the coordinate space they start
    /// in (nested transforms are applied the way the renderers apply them).
    fn inkBounds(cmds: []const Cmd) ?Rect {
        var stack: [32]geom.Transform = undefined;
        var depth: usize = 0;
        var cur = geom.Transform.identity;
        var acc: ?Rect = null;
        for (cmds) |c| {
            const r: ?Rect = switch (c) {
                .rect => |x| x.rect,
                .border => |x| x.rect,
                .shadow => |x| if (x.inset) x.box else x.box.outset(x.spread + x.blur * 1.5 + 1).translate(x.offset_x, x.offset_y),
                .gradient => |x| x.clip,
                .image => |x| x.rect,
                .surface => |x| x.rect,
                .glyphs => |x| blk: {
                    if (x.glyphs.len == 0) break :blk null;
                    var g: ?Rect = null;
                    for (x.glyphs) |gi| {
                        const gr = Rect{ .x = gi.x - x.size * 0.25, .y = gi.y - x.size * 1.25, .w = x.size * 1.5, .h = x.size * 1.75 };
                        g = if (g) |prev| prev.unite(gr) else gr;
                    }
                    if (x.shadow) |sh| if (g) |gg| {
                        g = gg.unite(gg.outset(sh.blur * 1.5 + 1).translate(sh.x, sh.y));
                    };
                    break :blk g;
                },
                .push_transform => |t| {
                    if (depth < stack.len) stack[depth] = cur;
                    depth += 1;
                    cur = t.then(cur);
                    continue;
                },
                .pop_transform => {
                    if (depth > 0) depth -= 1;
                    cur = if (depth < stack.len) stack[depth] else geom.Transform.identity;
                    continue;
                },
                else => null,
            };
            if (r) |rr| {
                const br = cur.boundsOf(rr);
                acc = if (acc) |prev| prev.unite(br) else br;
            }
        }
        return acc;
    }

    fn paintDeferred(p: *Painter, items: []const Deferred) !void {
        // Positioned siblings in a scroll container typically have the same
        // clip path. Keep the original stacking order and replay that path
        // only once per consecutive run. A transform starts its own run.
        var i: usize = 0;
        while (i < items.len) {
            const first = i;
            i += 1;
            if (items[first].transforms.len == 0) {
                while (i < items.len and items[i].clip_path == items[first].clip_path and items[i].transforms.len == 0) i += 1;
            }
            try p.paintDeferredRun(items[first..i]);
        }
    }

    fn paintDeferredRun(p: *Painter, items: []const Deferred) !void {
        const d = items[0];
        const saved_path = p.clip_path;
        const saved_tf = p.transforms;
        p.clip_path = d.clip_path;
        p.transforms = .empty;
        for (d.transforms) |t| {
            try p.dl.push(.{ .push_transform = t });
            try p.transforms.append(p.a(), t);
        }
        if (d.clip_path) |path| try path.replay(p.dl);
        const start = p.dl.cmds.items.len;
        for (items) |item| try p.paintStackingContext(item.it, item.px, item.py, false);
        if (d.clip_path) |path| {
            if (p.dl.cmds.items.len == start) {
                p.dl.cmds.shrinkRetainingCapacity(start - path.depth);
            } else {
                const pops = try p.dl.cmds.addManyAsSlice(p.a(), path.depth);
                @memset(pops, .pop_clip);
            }
        }
        for (d.transforms) |_| try p.dl.push(.pop_transform);
        p.clip_path = saved_path;
        p.transforms = saved_tf;
    }

    fn defer_(p: *Painter, list: *std.ArrayList(Deferred), it: Item, st: *const Style, px: f32, py: f32) !void {
        p.dynamic += 1;
        p.order += 1;
        const origin = if (st.position == .fixed) p.L.fixedParentOrigin(it) else [2]f32{ px, py };
        try list.append(p.a(), .{
            .it = it,
            .z = st.z_index orelse 0,
            .order = p.order,
            .px = origin[0],
            .py = origin[1],
            // Fixed descendants escape scroll clips, but keep transforms.
            .clip_path = if (st.position == .fixed) null else p.clip_path,
            .transforms = try p.a().dupe(geom.Transform, p.transforms.items),
        });
    }

    /// Background, border, content and outline of one element. Positioned
    /// children are deferred to the enclosing stacking context.
    fn paintElement(p: *Painter, it: Item, st: *const Style, box: *Box, x: f32, y: f32, deferred: *std.ArrayList(Deferred), flow: ?*PaintMark) Allocator.Error!void {
        const doc = p.doc;
        const bb = Rect{ .x = x, .y = y, .w = box.w, .h = box.h };
        const visible = st.visibility == .visible;
        const radii = radiiOf(st, bb);
        // Replaced content consults external hooks. Clip containers have
        // independent scroll positions. Image URLs can become ready without
        // a style or layout change. Propagate the boundary to all ancestors.
        const replaced = it.pseudo == .none and layout.isReplaced(doc, it.node);
        if (p.dl.retained.recording) {
            if (replaced or st.background_image.len != 0) p.dynamic += 1;
            if (st.clipsContent()) p.dynamic += 1;
        }
        const is_root = it.pseudo == .none and it.node == doc.documentElement();
        const is_body = it.pseudo == .none and doc.node(it.node).tag == doc.atoms.body and doc.node(it.node).parent == doc.documentElement();

        try p.addHit(it.node, st, bb, radii, false);
        if (visible) {
            // background propagated to the canvas is not painted again
            const skip_bg = is_root or (is_body and style_mod.of(doc, doc.documentElement()).background_color.a == 0);
            try p.paintBoxDecorations(it, st, box, bb, radii, skip_bg);
            if (st.app_region == .drag) try p.dl.drag_regions.append(p.a(), bb);
            if (st.app_region == .no_drag) try p.dl.no_drag_regions.append(p.a(), bb);
        }
        if (flow) |mark| mark.* = PaintMark.capture(p.dl);

        // replaced content
        if (replaced) {
            if (visible) try p.paintReplaced(it, st, box, bb);
            if (visible and doc.node(it.node).tag == doc.atoms.textarea) {
                const pad = bb.inset(box.border);
                const grip = if (st.resize == .vertical and !doc.node(it.node).hasAttr(doc.atoms.disabled))
                    @max(0, @min(textarea_grip_size, pad.w, pad.h))
                else
                    0;
                try p.paintScrollbars(it, st, box, bb, grip);
                if (grip > 0) try p.paintResizeGrip(it.node, st, pad, grip);
            }
            try p.paintOutline(st, bb, radii);
            return;
        }

        // clip for overflow
        const clip = st.clipsContent();
        if (clip) {
            const pad = Rect{ .x = x + box.border.left, .y = y + box.border.top, .w = @max(0, box.w - box.border.horizontal()), .h = @max(0, box.h - box.border.vertical()) };
            const inner_r = radii.shrink(@max(box.border.left, box.border.top));
            try p.pushClip(.{ .rect = pad, .radii = inner_r });
        }
        const sx: f32 = if (clip) p.doc.node(it.node).scroll_x else 0;
        const sy: f32 = if (clip) p.doc.node(it.node).scroll_y else 0;
        const cx = x - sx;
        // Reveal a small progress indicator inside the scroller's clip.
        // Its offset affects both painted rows and hit positions, never
        // layout, scroll events, the virtual row window or pagination.
        const reveal = if (visible and clip and sy == 0 and it.pseudo == .none and doc.node(it.node).hasAttr(doc.atoms.@"data-eb-refresh"))
            try p.paintRefresh(it.node, st, bb.inset(box.border))
        else
            0;
        const cy = y - sy + reveal;

        // With a sole inline run, layout already put all children in its
        // fragments (including atomic boxes). An out-of-flow child creates
        // a separate block run, so mixed content still takes the full path.
        const pb = box.padding.add(box.border);
        if (box.inline_layout) |il| {
            try p.paintInline(il, cx + pb.left, cy + pb.top, deferred, cx, cy, &.{}, null);
        } else {
            for (box.anon.items) |an| try p.paintInline(an.il, cx + pb.left, cy + an.y, deferred, cx, cy, &.{}, null);
            try p.paintBlockChildren(it, st, cx, cy, deferred);
        }

        if (clip) {
            try p.popClip();
            // scrollbars for scroll containers
            if (visible) try p.paintScrollbars(it, st, box, bb, 0);
        }
        if (visible) try p.paintOutline(st, bb, radii);
    }

    fn paintBlockChildren(p: *Painter, it: Item, st: *const Style, cx: f32, cy: f32, deferred: *std.ArrayList(Deferred)) Allocator.Error!void {
        const doc = p.doc;
        var kids = p.L.childIterator(it);
        while (kids.next()) |k| {
            if (doc.node(k.node).kind == .text and k.pseudo == .none) {
                // Only flex/grid use anonymous text boxes. After switching
                // to block flow a cached box can still hold the old label,
                // now painted by the inline run above.
                if (!st.isFlexContainer() and !st.isGridContainer()) continue;
                const kb = p.L.getBox(k) orelse continue;
                if (!kb.placed) continue;
                if (kb.inline_layout) |il| try p.paintInline(il, cx + kb.x, cy + kb.y, deferred, cx, cy, &.{}, null);
                continue;
            }
            const kst = p.L.styleOf(k);
            if (kst.display == .none) continue;
            const kb = p.L.getBox(k) orelse continue;
            if (!kb.placed or kb.in_inline) continue;
            if (isDeferred(kst)) {
                try p.defer_(deferred, k, kst, cx, cy);
                continue;
            }
            const kx = cx + kb.x + kb.rel_x;
            const ky = cy + kb.y + kb.rel_y;
            const cache = &p.dl.retained;
            const node = doc.node(k.node);
            if ((cache.recording or cache.count != 0) and k.pseudo == .none and node.first_child != null_id and
                !p.inside_layer and p.transforms.items.len == 0 and !p.clippedOut(null))
            {
                if (!cache.recording and try cache.replay(p, node, kx, ky)) continue;
                if (cache.recording) {
                    const mark = PaintMark.capture(p.dl);
                    // The root's own scroll offset is part of the key.
                    // A descendant's independent scroll blocks capture.
                    const before = p.dynamic + @as(usize, @intFromBool(kst.clipsContent()));
                    const count = cache.count;
                    try p.paintElement(k, kst, kb, kx, ky, deferred, null);
                    // A descendant capture already owns part of this range.
                    if (p.dynamic == before and count == cache.count and cache.recording) cache.capture(p, mark, node, kx, ky);
                    continue;
                }
            }
            try p.paintElement(k, kst, kb, kx, ky, deferred, null);
        }
    }

    fn paintBoxDecorations(p: *Painter, it: Item, st: *const Style, box: *Box, bb: Rect, radii: Corners, skip_bg: bool) !void {
        // outer shadows (painted before the background, clipped outside)
        var i = st.box_shadow.len;
        while (i > 0) {
            i -= 1;
            const sh = st.box_shadow[i];
            if (sh.inset or sh.color.a == 0) continue;
            try p.dl.push(.{ .shadow = .{ .box = bb, .radii = radii, .offset_x = sh.x, .offset_y = sh.y, .blur = sh.blur, .spread = sh.spread, .color = sh.color, .inset = false } });
        }
        if (!skip_bg) {
            const clip_rect = switch (st.background_clip) {
                .padding_box => bb.inset(box.border),
                .content_box => bb.inset(box.border.add(box.padding)),
                else => bb,
            };
            const clip_radii = if (st.background_clip == .border_box) radii else radii.shrink(@max(box.border.left, box.border.top));
            if (st.background_color.a > 0) {
                try p.dl.push(.{ .rect = .{ .rect = clip_rect, .radii = clip_radii, .color = st.background_color } });
            }
            // background images paint top layer first in the list -> draw in reverse
            var k = st.background_image.len;
            while (k > 0) {
                k -= 1;
                switch (st.background_image[k]) {
                    .gradient => |g| {
                        const area = bgPositioningArea(st, bb, box);
                        if (it.pseudo == .none and st.animations.len != 0)
                            p.dl.rememberAnimation(it.node, .background_position, area, p.dl.cmds.items.len);
                        try p.dl.push(.{ .gradient = .{ .rect = gradientRect(st, area), .radii = clip_radii, .clip = clip_rect, .gradient = g } });
                    },
                    .url => |u| if (p.hooks.image_for) |f| if (f(p.hooks.ctx, u)) |img| {
                        const area = bgPositioningArea(st, bb, box);
                        const dst = bgImageRect(st, area, img.w, img.h);
                        try p.dl.push(.{ .push_clip = .{ .rect = clip_rect, .radii = clip_radii } });
                        try p.paintRaster(img, dst, .{}, .{ .w = img.w, .h = img.h }, st.image_rendering == .pixelated);
                        try p.dl.push(.pop_clip);
                    },
                }
            }
        }
        // inset shadows
        i = st.box_shadow.len;
        while (i > 0) {
            i -= 1;
            const sh = st.box_shadow[i];
            if (!sh.inset or sh.color.a == 0) continue;
            const pad = bb.inset(box.border);
            try p.dl.push(.{ .shadow = .{ .box = pad, .radii = radii.shrink(@max(box.border.left, box.border.top)), .offset_x = sh.x, .offset_y = sh.y, .blur = sh.blur, .spread = sh.spread, .color = sh.color, .inset = true } });
        }
        // border
        const bw = box.border;
        if (bw.top > 0 or bw.right > 0 or bw.bottom > 0 or bw.left > 0) {
            try p.dl.push(.{ .border = .{ .rect = bb, .radii = radii, .sides = .{
                .{ .width = bw.top, .color = st.border_color[0], .style = st.border_style[0] },
                .{ .width = bw.right, .color = st.border_color[1], .style = st.border_style[1] },
                .{ .width = bw.bottom, .color = st.border_color[2], .style = st.border_style[2] },
                .{ .width = bw.left, .color = st.border_color[3], .style = st.border_style[3] },
            } } });
        }
    }

    fn paintOutline(p: *Painter, st: *const Style, bb: Rect, radii: Corners) !void {
        if (st.outline_style == .none or st.outline_width <= 0 or st.outline_color.a == 0) return;
        const o = st.outline_offset + st.outline_width;
        const r = bb.outset(o);
        const rr = Corners{ .tl = if (radii.tl > 0) radii.tl + o else 0, .tr = if (radii.tr > 0) radii.tr + o else 0, .br = if (radii.br > 0) radii.br + o else 0, .bl = if (radii.bl > 0) radii.bl + o else 0 };
        const side: BorderSide = .{ .width = st.outline_width, .color = st.outline_color, .style = st.outline_style };
        try p.dl.push(.{ .border = .{ .rect = r, .radii = rr, .sides = .{ side, side, side, side } } });
    }

    fn paintResizeGrip(p: *Painter, id: NodeId, st: *const Style, pad: Rect, size: f32) !void {
        const x = pad.x + pad.w;
        const y = pad.y + pad.h;
        const unit = size / textarea_grip_size;
        const ink = st.color.withAlpha(0.55);
        // Two diagonal strokes, inside a larger, stationary hit area.
        for ([_]f32{ 7.5, 4 }) |length| {
            try p.segment(.{ .x = x - length * unit, .y = y - 1.5 * unit }, .{ .x = x - 1.5 * unit, .y = y - length * unit }, unit, ink);
        }
        if (st.pointer_events != .none) {
            const hit: Rect = .{ .x = x - size, .y = y - size, .w = size, .h = size };
            try p.dl.hits.append(p.a(), .{ .node = id, .resize = true, .rect = hit, .radii = .{}, .clip = p.currentClip(), .inv = p.currentInverse() });
        }
    }

    fn paintRefresh(p: *Painter, id: NodeId, st: *const Style, pad: Rect) !f32 {
        const busy = refresh.busy(p.doc, id);
        const progress = if (busy) 1 else if (p.pull.id == id) p.pull.distance / refresh.threshold else 0;
        if (progress == 0 or pad.h <= 0 or pad.w <= 0) return 0;
        const height = @min(36, pad.h * 0.5) * progress;
        const span = @min(pad.w * 0.75, 48);
        const cx = pad.x + pad.w * 0.5;
        const cy = pad.y + height * 0.5;
        if (busy) {
            // A static ellipsis needs neither a display link nor a motion
            // preference override while waiting for the network.
            for (0..3) |i| {
                const x = cx + (@as(f32, @floatFromInt(i)) - 1) * @min(8, span / 3);
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = x - 2, .y = cy - 2, .w = 4, .h = 4 }, .radii = Corners.all(2), .color = st.color } });
            }
        } else {
            const w = span * progress;
            const h: f32 = if (progress == 1) 5 else @min(height, 3);
            try p.dl.push(.{ .rect = .{ .rect = .{ .x = cx - w * 0.5, .y = cy - h * 0.5, .w = w, .h = h }, .radii = Corners.all(h / 2), .color = st.color.withAlpha(if (progress == 1) 1 else 0.55) } });
        }
        return height;
    }

    fn paintScrollbars(p: *Painter, it: Item, st: *const Style, box: *Box, bb: Rect, grip: f32) !void {
        if (st.scrollbar_width == .none) return;
        if (box.editor_overview and std.mem.eql(u8, p.doc.getAttribute(it.node, "scrollbar") orelse "", "hidden")) return;
        const pad = bb.inset(box.border);
        const vertical = (st.overflow_y == .scroll or st.overflow_y == .auto) and box.scroll_h > pad.h + 0.5;
        const horizontal = (st.overflow_x == .scroll or st.overflow_x == .auto) and box.scroll_w > pad.w + 0.5;
        if (!vertical and !horizontal) return;
        const n = p.doc.node(it.node);
        var theme: scrollbar.Theme = .{};
        if (style_mod.get(n)) |ns| if (ns.scrollbars) |custom| {
            theme = custom.*;
        };
        if (st.scrollbar_width == .thin) {
            theme.width = @min(6, theme.width);
            theme.height = @min(6, theme.height);
        }
        if (box.editor_overview) {
            const muted = editor_gutter.color(st, it.node, "--editor-scrollbar") orelse Color.hex(0x8f8e9b);
            theme = .{ .width = 14, .height = 12, .thumb = muted.withAlpha(if (n.state.hover) 0.2 else 0.11), .radius = 0, .inset = .{} };
        }
        const width = if (vertical) @min(pad.w, theme.width) else 0;
        const height = if (horizontal) @min(pad.h, theme.height) else 0;
        if (width > 0) {
            const corner = @max(grip, if (box.editor_overview) 0 else height);
            const track: Rect = .{ .x = pad.x + pad.w - width, .y = pad.y, .w = width, .h = pad.h - corner };
            if (scrollbar.geometry(.vertical, track, pad.h, box.scroll_h, n.scroll_y)) |bar|
                try p.paintBar(it.node, st, bar, &theme);
        }
        if (height > 0) {
            const inset = if (box.editor_overview) box.padding.horizontal() + box.minimap_width else 0;
            const corner = @max(grip, if (box.editor_overview) 0 else width);
            const track: Rect = .{ .x = pad.x + (if (box.editor_overview) box.padding.left else 0), .y = pad.y + pad.h - height, .w = pad.w - inset - corner, .h = height };
            if (scrollbar.geometry(.horizontal, track, pad.w - inset, box.scroll_w - inset, n.scroll_x)) |bar|
                try p.paintBar(it.node, st, bar, &theme);
        }
    }

    fn paintBar(p: *Painter, id: NodeId, st: *const Style, bar: scrollbar.Geometry, theme: *const scrollbar.Theme) !void {
        if (theme.track.a != 0) try p.dl.push(.{ .rect = .{ .rect = bar.track, .radii = Corners.all(0), .color = theme.track } });
        const thumb = bar.thumb.inset(theme.inset);
        if (!thumb.isEmpty() and theme.thumb.a != 0) {
            const radius = @min(theme.radius, @min(thumb.w, thumb.h) / 2);
            try p.dl.push(.{ .rect = .{ .rect = thumb, .radii = Corners.all(radius), .color = theme.thumb } });
        }
        if (st.pointer_events != .none and st.visibility == .visible) {
            // The exterior inset of a transparent overlay stays part of
            // the row or adjacent resize edge. Keep the full track length.
            var hit = bar.track;
            if (theme.track.a == 0) {
                if (bar.axis == .vertical) {
                    hit.w -= @min(theme.inset.right, @max(0, hit.w - 6));
                } else {
                    hit.h -= @min(theme.inset.bottom, @max(0, hit.h - 6));
                }
            }
            try p.dl.hits.append(p.a(), .{ .node = id, .bar = bar.axis, .rect = hit, .radii = Corners.all(0), .clip = p.currentClip(), .inv = p.currentInverse() });
        }
    }

    fn paintRaster(p: *Painter, img: ImageRef, dst: Rect, radii: Corners, source: Rect, pixelated: bool) !void {
        var image = img.id;
        var src = source;
        // Base-level bilinear sampling alone misses source pixels when a
        // thumbnail shrinks by 2x or more. Stop before either transformed
        // axis would be upscaled. Geometry and clips stay in CSS coordinates.
        if (!pixelated and !dst.isEmpty()) if (p.hooks.half_image) |half| {
            var width = dst.w * p.scale;
            var height = dst.h * p.scale;
            if (p.transforms.items.len != 0) {
                const t = p.currentTransform();
                width *= @sqrt(t.a * t.a + t.b * t.b);
                height *= @sqrt(t.c * t.c + t.d * t.d);
            }
            while (width > 0 and height > 0 and src.w >= width * 2 and src.h >= height * 2) {
                image = half(p.hooks.ctx, image) orelse break;
                src = .{ .x = src.x / 2, .y = src.y / 2, .w = src.w / 2, .h = src.h / 2 };
            }
        };
        try p.dl.push(.{ .image = .{ .rect = dst, .radii = radii, .image = image, .src = src, .pixelated = pixelated, .version = img.version } });
    }

    // Inline SVGs are already rasterized at device resolution. Align a
    // one-to-one draw to the pixel grid so filtering doesn't soften the
    // raster a second time. Snap the layout origin before scroll offsets
    // so a fractional scroll still moves the image by that exact amount.
    fn svgDestination(p: *const Painter, node: NodeId, content: Rect, img: ImageRef) Rect {
        if (p.transforms.items.len != 0 or content.w * p.scale != img.w or content.h * p.scale != img.h) return content;
        var scroll: geom.Point = .{};
        var parent = p.doc.node(node).parent;
        while (parent != null_id) {
            const n = p.doc.node(parent);
            if ((n.scroll_x != 0 or n.scroll_y != 0) and n.kind == .element and style_mod.of(p.doc, parent).clipsContent()) {
                scroll.x += n.scroll_x;
                scroll.y += n.scroll_y;
            }
            parent = n.parent;
        }
        var dst = content;
        dst.x = snap(content.x + scroll.x, p.scale) - scroll.x;
        dst.y = snap(content.y + scroll.y, p.scale) - scroll.y;
        return dst;
    }

    fn paintReplaced(p: *Painter, it: Item, st: *const Style, box: *Box, bb: Rect) !void {
        const doc = p.doc;
        const n = doc.node(it.node);
        const w = &doc.atoms;
        const content = bb.inset(box.border.add(box.padding));
        const radii = radiiOf(st, bb);
        const accent = st.accent_color orelse Color.hex(0x0075ff);
        if (n.tag == w.img) {
            const src = n.getAttr(w.src) orelse return;
            const f = p.hooks.image_for orelse return;
            const img = f(p.hooks.ctx, src) orelse return;
            const fit = objectFit(st.object_fit, content, img.w, img.h);
            const inner_radii = radii.shrink(@max(box.border.left + box.padding.left, box.border.top + box.padding.top));
            try p.dl.push(.{ .push_clip = .{ .rect = content, .radii = inner_radii } });
            try p.paintRaster(img, fit.dst, .{}, fit.src, st.image_rendering == .pixelated);
            try p.dl.push(.pop_clip);
            return;
        }
        if (n.tag == w.svg) {
            // SVG destinations can snap by at most half a device pixel.
            // Keep the hit and decorations even if no raster is needed.
            if (p.clippedOut(content)) return;
            const f = p.hooks.svg_image orelse return;
            const img = f(p.hooks.ctx, it.node, content.w, content.h, st.color) orelse return;
            const dst = p.svgDestination(it.node, content, img);
            try p.dl.push(.{ .image = .{ .rect = dst, .radii = .{}, .image = img.id, .src = .{ .w = img.w, .h = img.h } } });
            return;
        }
        if (n.tag == w.webview or n.tag == w.wgpu or (doc.interner.lookup("video") != null and n.tag == doc.interner.lookup("video").?)) {
            try p.dl.push(.{ .surface = .{ .rect = content, .node = it.node } });
            try p.dl.surfaces.append(p.a(), .{ .node = it.node, .rect = content });
            return;
        }
        if (n.tag == w.progress) {
            const max = attrF(n, w.max) orelse 1;
            const val = attrF(n, w.value) orelse 0;
            const frac = std.math.clamp(val / @max(0.0001, max), 0, 1);
            try p.dl.push(.{ .rect = .{ .rect = .{ .x = content.x, .y = content.y, .w = content.w * frac, .h = content.h }, .radii = radii, .color = accent } });
            return;
        }
        if (n.tag == w.input) {
            const t = n.getAttr(w.type) orelse "";
            if (std.ascii.eqlIgnoreCase(t, "checkbox") and n.state.checked) {
                try p.checkmark(bb, Color.white);
                return;
            }
            if (std.ascii.eqlIgnoreCase(t, "radio") and n.state.checked) {
                const d = @min(bb.w, bb.h) * 0.4;
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = bb.x + (bb.w - d) / 2, .y = bb.y + (bb.h - d) / 2, .w = d, .h = d }, .radii = Corners.all(d / 2), .color = Color.white } });
                return;
            }
            if (std.ascii.eqlIgnoreCase(t, "range")) {
                const frac = range_mod.Range.fromNode(doc, it.node).fraction();
                const track_h: f32 = 4;
                const ty = content.y + (content.h - track_h) / 2;
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = content.x, .y = ty, .w = content.w, .h = track_h }, .radii = Corners.all(2), .color = Color.hex(0xd0d0d0) } });
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = content.x, .y = ty, .w = content.w * frac, .h = track_h }, .radii = Corners.all(2), .color = accent } });
                const kd: f32 = @min(16, content.h);
                const kx = content.x + (content.w - kd) * frac;
                try p.dl.push(.{ .shadow = .{ .box = .{ .x = kx, .y = content.y + (content.h - kd) / 2, .w = kd, .h = kd }, .radii = Corners.all(kd / 2), .offset_x = 0, .offset_y = 1, .blur = 2, .spread = 0, .color = Color.rgba(0, 0, 0, 80), .inset = false } });
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = kx, .y = content.y + (content.h - kd) / 2, .w = kd, .h = kd }, .radii = Corners.all(kd / 2), .color = accent } });
                return;
            }
            if (std.ascii.eqlIgnoreCase(t, "color")) {
                const v = n.getAttr(w.value) orelse "#000000";
                const c = if (v.len > 1 and v[0] == '#') (@import("css/values.zig").parseHex(v[1..]) orelse Color.black) else Color.black;
                try p.dl.push(.{ .rect = .{ .rect = content, .radii = Corners.all(2), .color = c } });
                return;
            }
        }
        // text controls (input, textarea, select)
        if (box.inline_layout) |il| {
            const ts: ?TextState = if (p.hooks.text_state) |f| f(p.hooks.ctx, it.node) else null;
            const scroll_x: f32 = if (ts) |s| s.scroll_x else if (n.tag == w.textarea) n.scroll_x else 0;
            const scroll_y: f32 = if (ts) |s| s.scroll_y else if (n.tag == w.textarea) n.scroll_y else 0;
            // Partially visible lines extend beyond the control. Clip their
            // pointer targets to the same bounds as the displayed text.
            const map = if (box.minimap_width > 0) minimap.geometry(doc, it.node, .{ content.x, content.y }) else null;
            const palette = if (map != null or il.syntax.len > 0) Palette.forTheme(st.color, st.background_color, doc.getAttribute(it.node, "data-syntax-theme") orelse "") else null;
            var clip = ClipEntry{ .rect = bb.inset(box.border), .radii = radii.shrink(box.border.left) };
            if (box.editor_overview) clip.rect.w = @max(0, clip.rect.w - box.padding.right);
            if (map) |g| clip.rect.w = @max(0, g.track.x - clip.rect.x);
            const numbered = content.x > clip.rect.x + 8 and editor_gutter.enabled(doc, it.node, st);
            const editor_accent = if (numbered) st.accent_color else null;
            const selected = if (editor_accent) |color| color.withAlpha(if (doc.focused == it.node) 0.25 else 0.14) else Color.rgba(0, 117, 255, 70);
            const active = if (numbered and ts != null) editor_gutter.lineAtOffset(il, ts.?.caret.int()) else 0;
            if (numbered) {
                const gutter = Rect{ .x = clip.rect.x, .y = clip.rect.y, .w = @min(content.x - clip.rect.x, clip.rect.w), .h = clip.rect.h };
                try p.paintLineNumbers(it, st, il, gutter, content.y - scroll_y, active);
                clip.rect.x += gutter.w;
                clip.rect.w -= gutter.w;
            }
            try p.pushClip(clip);
            const ox = content.x - scroll_x;
            const oy = content.y - scroll_y;
            if (numbered and active < il.lines.len and (ts == null or (ts.?.anchor == ts.?.caret and ts.?.extra_selections.len == 0))) {
                if (editor_gutter.color(st, it.node, "--editor-line-highlight")) |highlight| {
                    const line = il.lines[active];
                    const row = Rect{ .x = clip.rect.x, .y = oy + line.y, .w = clip.rect.w, .h = line.h };
                    if (!row.intersect(clip.rect).isEmpty()) try p.dl.push(.{ .rect = .{ .rect = row, .radii = .{}, .color = highlight } });
                }
            }
            // Paint behind the selection and text using the same clipped,
            // scrolled coordinates as caret and pointer hit testing.
            // Rows have monotonically increasing bottoms. Jump over the
            // scrolled prefix even when a document has thousands of cells.
            var first_box: usize = 0;
            var limit_box = il.markdown_boxes.len;
            while (first_box < limit_box) {
                const mid = first_box + (limit_box - first_box) / 2;
                const md_cell = il.markdown_boxes[mid];
                if (oy + md_cell.y + md_cell.h <= clip.rect.y) first_box = mid + 1 else limit_box = mid;
            }
            for (il.markdown_boxes[first_box..]) |box_md| {
                const r = Rect{ .x = ox + box_md.x, .y = oy + box_md.y, .w = box_md.w, .h = box_md.h };
                if (r.y >= clip.rect.bottom()) break;
                if (r.bottom() <= clip.rect.y or r.right() <= clip.rect.x or r.x >= clip.rect.right()) continue;
                const ink = st.color;
                if (il.markdown_metrics != null and box_md.kind != .code) {
                    // Collapse adjacent cell borders. Snap shared edges once
                    // so fractional widths do not open gaps in the grid.
                    const left = snap(r.x, p.scale);
                    const top = @ceil(r.y * p.scale) / p.scale;
                    const height = if (box_md.last_row) snap(r.h, p.scale) else @ceil(r.bottom() * p.scale) / p.scale - top;
                    const rect = Rect{ .x = left, .y = top, .w = snap(r.right(), p.scale) - left, .h = height };
                    if (box_md.kind == .header) {
                        const fill = markdown_style.color(st, "--markdown-table-header-background", ink.withAlpha(0.09));
                        try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = fill } });
                    }
                    const border = markdown_style.color(st, "--markdown-table-border-color", ink.withAlpha(0.16));
                    const side = BorderSide{ .width = 1, .color = border, .style = .solid };
                    const none = BorderSide{ .width = 0, .color = .{}, .style = .none };
                    try p.dl.push(.{ .border = .{ .rect = rect, .radii = .{}, .sides = .{ side, if (box_md.last_col) side else none, if (box_md.last_row) side else none, side } } });
                    continue;
                }
                const corners = if (box_md.kind == .code) Corners.all(6) else Corners{};
                if (box_md.kind != .cell) {
                    const tone = Color.rgba(ink.r, ink.g, ink.b, if (box_md.kind == .header) 22 else 14);
                    try p.dl.push(.{ .rect = .{ .rect = r, .radii = corners, .color = tone } });
                }
                const edge = BorderSide{ .width = 1, .color = Color.rgba(ink.r, ink.g, ink.b, 40), .style = .solid };
                try p.dl.push(.{ .border = .{ .rect = r, .radii = corners, .sides = .{ edge, edge, edge, edge } } });
            }
            const runs: []const TextRun = if (ts) |state| state.runs else &.{};
            const diagnostics: []const Diagnostic = if (ts) |state| state.diagnostics else &.{};
            // Cull before painting selections too. Keep the full line table
            // since every visible fragment retains its original line index.
            const suggestion = if (ts) |s| s.suggestion else "";
            il.refreshMarkdown(st);
            var visible = il.*;
            if (suggestion.len != 0 or ((map != null or runs.len != 0 or il.markdown != null or il.syntax.len != 0 or diagnostics.len != 0 or doc.getAttribute(it.node, "data-code-editor") != null) and st.text_shadow.len == 0)) {
                const first = firstVisibleLine(il, bb.y - st.font_size - oy);
                var end = first;
                while (end < il.lines.len and oy + il.lines[end].y <= bb.y + bb.h + st.font_size) end += 1;
                visible.frags = if (first == end) &.{} else il.frags[il.lines[first].frag_start..il.lines[end - 1].frag_end];
            }
            // Paint atoms before the selection so a selected opaque image
            // receives the same translucent highlight as the surrounding text.
            if (il.markdown_quotes.len != 0) try p.paintMarkdownQuotes(il, ox, oy, clip.rect, st);
            if (visible.markdown_images.len != 0 or visible.markdown_metrics != null) {
                for (visible.frags) |f| {
                    if (f.style.visibility != .visible or f.marker == .quote) continue;
                    if (f.marker != .none) {
                        const rect = il.markerScreenRect(f, ox, oy, p.scale);
                        if (!rect.intersect(clip.rect).isEmpty()) try p.paintMarkdownMarker(f.marker, rect, st);
                        continue;
                    }
                    if (!f.isImage()) continue;
                    const area = Rect{ .x = ox + f.x, .y = oy + f.y, .w = f.w, .h = f.h };
                    if (area.intersect(clip.rect).isEmpty()) continue;
                    const i = il.imageIndexAt(f.text_start) orelse continue;
                    try p.paintMarkdownImage(&il.markdown_images[i], area, st);
                }
            }
            if (n.tag == w.textarea and il.markdown == null and runs.len == 0) {
                if (doc.getAttribute(it.node, "data-text-marks")) |raw| {
                    const marks = try text_marks.rangesFor(p.a(), raw, p.L.controlText(it.node));
                    if (marks.len > 0) try p.paintEditorSelections(il, it.node, marks, ox, oy, clip.rect, null, search_color);
                }
            }
            var carets: std.ArrayList(Rect) = .empty;
            if (ts) |s| if (s.search_hits.len != 0) {
                try p.paintEditorSelections(il, it.node, s.search_hits, ox, oy, clip.rect, null, if (editor_accent) |color| color.withAlpha(0.15) else search_color);
            };
            if (ts) |s| if (s.extra_selections.len != 0) {
                const primary = Selection{ .anchor = @min(s.anchor.int(), s.caret.int()), .caret = @max(s.anchor.int(), s.caret.int()) };
                try p.paintEditorSelections(il, it.node, @as([]const Selection, &.{primary}), ox, oy, clip.rect, &carets, selected);
                try p.paintEditorSelections(il, it.node, s.extra_selections, ox, oy, clip.rect, &carets, selected);
            };
            // selection highlight
            if (ts) |s| if (s.extra_selections.len == 0 and s.caret != s.anchor and runs.len == 0) {
                const lo = @min(s.caret.int(), s.anchor.int());
                const hi = @max(s.caret.int(), s.anchor.int());
                try p.paintSelection(&visible, it.node, lo, hi, ox, oy, selected);
                // A selected line break occupies a cell even on a blank row.
                if (numbered) {
                    const first = firstVisibleLine(il, clip.rect.y - oy);
                    for (il.lines[first..], first..) |line, i| {
                        if (oy + line.y >= clip.rect.bottom()) break;
                        const next = editor_gutter.start(il, i + 1) orelse continue;
                        if (!editor_gutter.startsLine(il, i + 1) or lo >= next or next > hi) continue;
                        const cell = Rect{ .x = ox + line.x + line.w, .y = oy + line.y, .w = st.font_size * 0.6, .h = line.h };
                        try p.dl.push(.{ .rect = .{ .rect = cell, .radii = .{}, .color = selected } });
                    }
                }
            };
            var caret: ?inline_mod.InlineLayout.Caret = null;
            if (ts) |s| {
                if (!s.styled and s.extra_selections.len == 0 and s.caret == s.anchor and (p.hooks.caret_visible or suggestion.len != 0))
                    caret = il.caretAt(it.node, s.caret);
            }
            if (suggestion.len != 0 and caret != null and oy + caret.?.y < clip.rect.bottom() and oy + caret.?.y + caret.?.h > clip.rect.y) {
                try p.paintSuggested(it, st, &visible, ts.?, caret.?, ox, oy, clip.rect, palette);
            } else try p.paintControlText(&visible, ox, oy, runs, diagnostics, palette);
            if (ts) |s| if (runs.len != 0 and s.extra_selections.len == 0 and s.caret != s.anchor) {
                try p.paintSelection(&visible, it.node, @min(s.caret.int(), s.anchor.int()), @max(s.caret.int(), s.anchor.int()), ox, oy, Color.rgba(0, 117, 255, 90));
            };
            if (ts) |s| if (!s.styled and p.hooks.caret_visible) {
                const caret_color = st.caret_color orelse st.color;
                for (carets.items) |r| try p.dl.push(.{ .rect = .{ .rect = r, .radii = .{}, .color = caret_color } });
                if (caret) |c| {
                    try p.dl.push(.{ .rect = .{ .rect = .{ .x = @round((ox + c.x) * p.scale) / p.scale, .y = oy + c.y, .w = 1.5, .h = c.h }, .radii = .{}, .color = caret_color } });
                }
            };
            try p.popClip();
            if (map) |g| try minimap.draw(p.dl, g, il, p.L.controlText(it.node), st.color, palette.?, ts != null and ts.?.show_minimap_thumb);
            if (box.editor_overview and il.lines.len > 0 and content.h >= 4) {
                if (ts) |state| {
                    const ruler = Rect{ .x = content.right(), .y = content.y, .w = box.padding.right, .h = content.h };
                    try p.overviewMarks(il, ruler, box.scroll_h, map, state.search_hits);
                    try p.overviewMarks(il, ruler, box.scroll_h, map, state.diagnostics);
                    const active_line = il.lines[editor_gutter.lineAtOffset(il, state.caret.int())];
                    const y = @min(ruler.bottom() - 2, ruler.y + @floor((active_line.y + active_line.h / 2) * ruler.h / box.scroll_h));
                    try p.dl.push(.{ .rect = .{ .rect = .{ .x = ruler.x, .y = y, .w = ruler.w, .h = 2 }, .radii = .{}, .color = (st.accent_color orelse st.color).withAlpha(0.47) } });
                }
            }
            if (n.tag == w.select) {
                // dropdown chevron
                const cx = bb.x + bb.w - box.border.right - 12;
                const cy = bb.y + bb.h / 2;
                try p.chevron(cx, cy, st.color);
            }
        }
    }

    fn firstVisibleLine(il: *const inline_mod.InlineLayout, top: f32) usize {
        var first: usize = 0;
        var limit = il.lines.len;
        while (first < limit) {
            const mid = first + (limit - first) / 2;
            const line = il.lines[mid];
            if (line.y + line.h < top) first = mid + 1 else limit = mid;
        }
        return first;
    }

    // The editor reserves the gutter in its left padding. Shape digits once
    // per paint, then emit one glyph batch for just the visible source lines.
    // Use the same baselines as the text so empty lines and scrolling align.
    fn paintLineNumbers(p: *Painter, it: Item, st: *const Style, il: *const inline_mod.InlineLayout, gutter: Rect, oy: f32, active: usize) !void {
        const first = firstVisibleLine(il, gutter.y - oy);
        var style = st.*;
        style.white_space = .pre;
        const gap = editor_gutter.gap(p.doc, it.node);
        const normal = editor_gutter.color(st, it.node, "--editor-line-number") orelse st.color.withAlpha(0.55);
        const current = editor_gutter.color(st, it.node, "--editor-active-line-number") orelse st.color;
        if (gap <= 8) style.font_size *= 0.88;
        var scratch = std.heap.ArenaAllocator.init(p.L.gpa);
        defer scratch.deinit();
        var builder = inline_mod.Builder{ .L = p.L, .gpa = p.L.gpa, .arena = scratch.allocator() };
        try builder.addText(it, &style, "0123456789");
        const digits = try builder.finish(.{ .owner = it, .owner_style = &style, .avail = null, .perform = true, .indent = 0 });
        defer digits.destroy(p.L.gpa);
        if (digits.glyphs.len != 10) return;
        var ordinary: std.ArrayList(GlyphInstance) = .empty;
        var focused: std.ArrayList(GlyphInstance) = .empty;
        const total = if (il.lines.len == 0) 0 else editor_gutter.sourceLine(il, il.lines.len - 1) + 1;
        const active_line = editor_gutter.sourceLine(il, active);
        const columns: f32 = @floatFromInt(std.fmt.count("{d}", .{total}));
        const inset = @min(gap, @max(1, gutter.w - columns * digits.glyphs[0].advance));
        for (il.lines[first..], first..) |line, idx| {
            if (oy + line.y >= gutter.bottom()) break;
            if (!editor_gutter.startsLine(il, idx)) continue;
            const source_line = editor_gutter.sourceLine(il, idx);
            const batch = if (source_line == active_line) &focused else &ordinary;
            var x = gutter.right() - inset;
            var value = source_line + 1;
            while (value != 0) : (value /= 10) {
                const digit = digits.glyphs[value % 10];
                x -= digit.advance;
                try batch.append(p.a(), .{ .id = digit.id, .font = digit.font, .x = x, .y = oy + line.baseline + digit.y });
            }
        }
        if (ordinary.items.len == 0 and focused.items.len == 0) return;
        try p.dl.push(.{ .push_clip = .{ .rect = gutter, .radii = .{} } });
        if (ordinary.items.len != 0) try p.dl.push(.{ .glyphs = .{ .glyphs = ordinary.items, .color = normal, .size = style.font_size } });
        if (focused.items.len != 0) try p.dl.push(.{ .glyphs = .{ .glyphs = focused.items, .color = current, .size = style.font_size } });
        try p.dl.push(.pop_clip);
    }

    fn paintControlText(p: *Painter, il: *const inline_mod.InlineLayout, ox: f32, oy: f32, runs: []const TextRun, diagnostics: []const Diagnostic, palette: ?Palette) !void {
        var dummy: std.ArrayList(Deferred) = .empty;
        try p.paintInline(il, ox, oy, &dummy, ox, oy, runs, palette);
        if (diagnostics.len > 0) try p.paintDiagnostics(il, diagnostics, ox, oy);
    }

    // Shape just the insertion using the editor's font, line metrics and tabs.
    // Paint the existing visible fragments on either side at translated
    // origins. Document layout, syntax offsets and scroll extent stay intact.
    fn paintSuggested(p: *Painter, it: Item, st: *const Style, visible: *const inline_mod.InlineLayout, state: TextState, caret: inline_mod.InlineLayout.Caret, ox: f32, oy: f32, clip: Rect, palette: ?Palette) !void {
        var ghost = st.*;
        ghost.white_space = .pre;
        ghost.color = st.color.withAlpha(0.48);
        ghost.text_shadow = &.{};
        ghost.pointer_events = .none;
        var scratch = std.heap.ArenaAllocator.init(p.L.gpa);
        defer scratch.deinit();
        var builder = inline_mod.Builder{ .L = p.L, .gpa = p.L.gpa, .arena = scratch.allocator() };
        const y = oy + caret.y;
        var insert = state.suggestion;
        var bottom = y;
        for (insert, 0..) |ch, i| if (ch == '\n') {
            bottom += caret.h;
            if (bottom >= clip.bottom()) {
                insert = insert[0 .. i + 1];
                break;
            }
        };
        try builder.addText(it, &ghost, insert);
        const preview = try builder.finish(.{ .owner = it, .owner_style = &ghost, .avail = null, .perform = true, .indent = caret.x });
        defer preview.destroy(p.L.gpa);
        try p.paintControlText(preview, ox, y, &.{}, &.{}, null);
        if (p.L.controlText(it.node).len == 0) return; // suppress placeholder

        const last = preview.lines[preview.lines.len - 1];
        const dx = last.w - caret.x;
        const dy = last.y;
        const at = state.caret.int();
        var part = visible.*;
        for (visible.frags, 0..) |frag, i| {
            const row = visible.lines[frag.line];
            if (row.y < caret.y or (row.y == caret.y and frag.text_end <= at)) {
                part.frags = visible.frags[i..][0..1];
                try p.paintControlText(&part, ox, oy, state.runs, state.diagnostics, palette);
                continue;
            }
            var suffix = frag;
            if (row.y == caret.y and frag.text_start < at) {
                while (suffix.glyph_start < frag.glyph_end and visible.glyphs[suffix.glyph_start].src < at) suffix.glyph_start += 1;
                var prefix = frag;
                prefix.text_end = at;
                prefix.glyph_end = suffix.glyph_start;
                prefix.w = caret.x - frag.x;
                part.frags = (&prefix)[0..1];
                try p.paintControlText(&part, ox, oy, state.runs, state.diagnostics, palette);
                suffix.text_start = at;
            }
            if (oy + row.y + dy >= clip.bottom()) break;
            part.frags = (&suffix)[0..1];
            try p.paintControlText(&part, ox + (if (row.y == caret.y) dx else 0), oy + dy, state.runs, state.diagnostics, palette);
        }
    }

    /// A stroke between two points with round caps (a rotated capsule). Glyphs
    /// are drawn as polylines through explicit points, so joints always meet.
    fn segment(p: *Painter, from: geom.Point, to: geom.Point, width: f32, color: Color) !void {
        const dx = to.x - from.x;
        const dy = to.y - from.y;
        const len = @sqrt(dx * dx + dy * dy);
        const cx = (from.x + to.x) / 2;
        const cy = (from.y + to.y) / 2;
        const r = width / 2;
        const t = geom.Transform.translation(-cx, -cy).then(geom.Transform.rotation(std.math.atan2(dy, dx))).then(geom.Transform.translation(cx, cy));
        try p.dl.push(.{ .push_transform = t });
        try p.dl.push(.{ .rect = .{ .rect = .{ .x = cx - len / 2 - r, .y = cy - r, .w = len + width, .h = width }, .radii = Corners.all(r), .color = color } });
        try p.dl.push(.pop_transform);
    }

    fn polyline(p: *Painter, pts: []const geom.Point, width: f32, color: Color) !void {
        for (pts[0 .. pts.len - 1], pts[1..]) |from, to| try p.segment(from, to, width, color);
    }

    // A quote's first character can scroll offscreen while its rule is
    // still visible. Search by rule bottom independently of glyph culling.
    fn paintMarkdownQuotes(p: *Painter, il: *const inline_mod.InlineLayout, ox: f32, oy: f32, clip: Rect, st: *const Style) !void {
        var start: usize = 0;
        var end = il.markdown_quotes.len;
        while (start < end) {
            const mid = start + (end - start) / 2;
            const f = il.frags[il.markdown_quotes[mid]];
            if (oy + il.markerRect(f).bottom() <= clip.y) start = mid + 1 else end = mid;
        }
        const color = markdown_style.color(st, "--markdown-quote-border-color", st.color.withAlpha(0.4));
        for (il.markdown_quotes[start..]) |index| {
            const f = il.frags[index];
            const rect = il.markerScreenRect(f, ox, oy, p.scale);
            if (rect.y >= clip.bottom()) break;
            if (f.style.visibility != .visible or rect.intersect(clip).isEmpty()) continue;
            try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = color } });
        }
    }

    fn paintMarkdownMarker(p: *Painter, mark: markdown_style.Marker, rect: Rect, st: *const Style) !void {
        const color = markdown_style.color;
        const offset = markdown_style.length(st, "--markdown-task-shadow-offset", 0);
        if (offset > 0) {
            const shadow = color(st, "--markdown-task-shadow-color", st.color.withAlpha(0.3));
            try p.dl.push(.{ .rect = .{ .rect = rect.translate(offset, offset), .radii = .{}, .color = shadow } });
        }
        const fill = if (mark == .checked) st.accent_color orelse st.color else color(st, "--markdown-task-background", .{});
        const edge = BorderSide{ .width = 1, .style = .solid, .color = color(st, "--markdown-task-border-color", st.color) };
        try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = fill } });
        try p.dl.push(.{ .border = .{ .rect = rect, .radii = .{}, .sides = .{ edge, edge, edge, edge } } });
        if (mark != .checked) return;
        const ink = color(st, "--markdown-task-check-color", Color.white);
        if (!markdown_style.steppedCheck(st)) return p.checkmark(rect, ink);
        // A stepped glyph on an eight-unit grid. Snap shared edges as
        // opposed to individual bar widths, including at fractional zoom.
        const side = @min(rect.w, markdown_style.length(st, "--markdown-task-check-size", rect.w * 0.6));
        const unit = side / 8;
        const ox = rect.x + (rect.w - side) / 2;
        const oy = rect.y + (rect.h - side) / 2;
        for (0..7) |i| {
            const column: f32 = @floatFromInt(i);
            const row = 6 - @abs(column - 2);
            const x = snap(ox + column * unit, p.scale);
            const y = snap(oy + row * unit, p.scale);
            const w = snap(ox + (column + 2) * unit, p.scale) - x;
            const h = snap(oy + (row + 1) * unit, p.scale) - y;
            if (w > 0 and h > 0) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = y, .w = w, .h = h }, .radii = .{}, .color = ink } });
        }
    }

    /// Checkmark inside a checkbox's border box.
    fn checkmark(p: *Painter, bb: Rect, color: Color) !void {
        const u = @min(bb.w, bb.h);
        const ox = bb.x + (bb.w - u) / 2;
        const oy = bb.y + (bb.h - u) / 2;
        const pts = [_]geom.Point{
            .{ .x = ox + u * 0.26, .y = oy + u * 0.53 },
            .{ .x = ox + u * 0.43, .y = oy + u * 0.70 },
            .{ .x = ox + u * 0.75, .y = oy + u * 0.32 },
        };
        try p.polyline(&pts, @max(1.5, u * 0.13), color);
    }

    /// Downward chevron centred on (cx, cy), for select boxes.
    fn chevron(p: *Painter, cx: f32, cy: f32, color: Color) !void {
        const pts = [_]geom.Point{
            .{ .x = cx - 3.5, .y = cy - 1.75 },
            .{ .x = cx, .y = cy + 1.75 },
            .{ .x = cx + 3.5, .y = cy - 1.75 },
        };
        try p.polyline(&pts, 1.5, color);
    }

    // Search and diagnostic ranges are source-ordered. Keep the overview
    // ruler proportional to the complete scroll extent, and the minimap
    // stripes aligned to its moving row window. Coalesce repeated marks.
    fn overviewMarks(p: *Painter, il: *const inline_mod.InlineLayout, ruler: Rect, total: f32, map: ?minimap.Geometry, items: anytype) !void {
        var previous_line: ?usize = null;
        var previous_y: ?f32 = null;
        for (items) |mark| {
            const diagnostic = @TypeOf(mark) == Diagnostic;
            const index = editor_gutter.lineAtOffset(il, if (diagnostic) mark.start else mark.anchor);
            if (previous_line == index) continue;
            previous_line = index;
            const line = il.lines[index];
            const color = if (diagnostic) Color.hex(diagnostic_colors[mark.kind]) else Color.hex(0xd18616);
            const height = @min(ruler.h, @max(4, @ceil(line.h * ruler.h / total)));
            const y = @min(ruler.bottom() - height, ruler.y + @floor(line.y * ruler.h / total));
            if (previous_y != y) {
                previous_y = y;
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = ruler.x + 1, .y = y, .w = @max(1, ruler.w / 2 - 1), .h = height }, .radii = .{}, .color = color.withAlpha(if (diagnostic) 0.85 else 0.5) } });
            }
            if (map) |g| {
                if (index < g.first) continue;
                const top = g.track.y + @as(f32, @floatFromInt(index - g.first)) * 2;
                if (top + 2 > g.track.bottom()) continue;
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = g.track.x + 8, .y = top, .w = @max(1, g.track.w - 8), .h = 2 }, .radii = .{}, .color = color.withAlpha(0.35) } });
            }
        }
    }

    fn paintDiagnostics(p: *Painter, il: *const inline_mod.InlineLayout, items: []const Diagnostic, ox: f32, oy: f32) !void {
        for (il.frags) |f| {
            if (f.kind != .text or f.ellipsis) continue;
            const line = il.lines[f.line];
            const glyphs = il.glyphs[f.glyph_start..f.glyph_end];
            var g: usize = 0;
            for (items[Diagnostic.firstAfter(items, f.text_start)..]) |mark| {
                if (mark.start >= f.text_end) break;
                while (g < glyphs.len and glyphs[g].src < mark.start) g += 1;
                if (g >= glyphs.len) break;
                const start = g;
                while (g < glyphs.len and glyphs[g].src < mark.end) g += 1;
                if (start == g) continue;
                const left = glyphs[start].x;
                const width = glyphs[g - 1].x + glyphs[g - 1].advance - left;
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = ox + f.x + left, .y = oy + line.y + line.h - 2, .w = @max(width, 2), .h = 1.5 }, .radii = .{}, .color = Color.hex(diagnostic_colors[mark.kind]) } });
            }
        }
    }

    // Visit only lines inside the scrolled control and only ranges on
    // those lines. Repeated caretAt calls would rescan the entire document
    // once per cursor. Defer caret ink until glyphs have been painted.
    // Search hits share the visible-range walk but never create edit
    // carets. A zero-width match has its own persistent amber marker.
    const search_color = Color.rgba(245, 168, 32, 90);
    fn paintEditorSelections(p: *Painter, il: *const inline_mod.InlineLayout, node: NodeId, ranges: anytype, ox: f32, oy: f32, clip: Rect, carets: ?*std.ArrayList(Rect), color: Color) !void {
        const marks = @TypeOf(ranges) == []const text_marks.Range;
        var start: usize = 0;
        var end = il.lines.len;
        while (start < end) {
            const mid = (start + end) / 2;
            const line = il.lines[mid];
            if (oy + line.y + line.h <= clip.y) start = mid + 1 else end = mid;
        }
        for (il.lines[start..]) |line| {
            const y = oy + line.y;
            if (y >= clip.bottom()) break;
            if (line.empty_offset) |at| {
                const idx = selectionAt(ranges, at);
                if (idx < ranges.len and ranges[idx].anchor == at and ranges[idx].caret == at)
                    try p.appendCaret(carets, clip, ox + line.x, y, line.h, if (marks) ranges[idx].color else search_color);
                continue;
            }
            for (il.frags[line.frag_start..line.frag_end], line.frag_start..) |f, fi| {
                if (f.kind != .text or f.item.node != node or f.ellipsis) continue;
                const glyphs = il.glyphs[f.glyph_start..f.glyph_end];
                var gi: usize = 0;
                var x = ox + f.x;
                for (ranges[selectionAt(ranges, f.text_start)..]) |r| {
                    if (r.anchor > f.text_end) break;
                    while (gi < glyphs.len and glyphs[gi].src < r.anchor) : (gi += 1)
                        x = ox + f.x + glyphs[gi].x + glyphs[gi].advance;
                    if (r.caret == r.anchor) {
                        // At soft wraps or rich run boundaries the cursor
                        // belongs to the next fragment, as in caretAt.
                        if (r.anchor == f.text_end and fi + 1 < il.frags.len and il.frags[fi + 1].text_start == r.anchor) continue;
                        try p.appendCaret(carets, clip, x, y, line.h, if (marks) r.color else search_color);
                        continue;
                    }
                    if (gi >= glyphs.len or glyphs[gi].src >= r.caret) continue;
                    const sx = ox + f.x + glyphs[gi].x;
                    while (gi < glyphs.len and glyphs[gi].src < r.caret) : (gi += 1)
                        x = ox + f.x + glyphs[gi].x + glyphs[gi].advance;
                    const rect = clip.intersect(.{ .x = sx, .y = y, .w = x - sx, .h = line.h });
                    if (rect.isEmpty()) continue;
                    try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = if (marks) r.color.withAlpha(0.23) else color } });
                    if (marks) {
                        const rule = clip.intersect(.{ .x = sx, .y = y + line.h - 1.5, .w = x - sx, .h = 1.5 });
                        if (!rule.isEmpty()) try p.dl.push(.{ .rect = .{ .rect = rule, .radii = .{}, .color = r.color } });
                    }
                }
            }
        }
    }
    fn selectionAt(ranges: anytype, offset: u32) usize {
        var lo: usize = 0;
        var hi = ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (ranges[mid].caret < offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    fn appendCaret(p: *Painter, carets: ?*std.ArrayList(Rect), clip: Rect, x: f32, y: f32, h: f32, marker: Color) !void {
        if (carets != null and !p.hooks.caret_visible) return;
        const rect = clip.intersect(.{ .x = @round(x * p.scale) / p.scale, .y = y, .w = 1.5, .h = h });
        if (rect.isEmpty()) return;
        if (carets) |list| {
            try list.append(p.a(), rect);
        } else try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = marker } });
    }

    const md_image = @import("markdown_image.zig");

    fn paintImageLabel(p: *Painter, label: md_image.Label, area: Rect, baseline: f32, color: Color) !void {
        if (label.glyphs.len == 0 or area.w <= 4) return;
        const clip = Rect{ .x = area.x + 2, .y = area.y, .w = area.w - 4, .h = area.h };
        const clipped = label.width > clip.w;
        if (clipped) try p.dl.push(.{ .push_clip = .{ .rect = clip, .radii = .{} } });
        const out = try p.a().alloc(GlyphInstance, label.glyphs.len);
        var x = area.x + @max(2, (area.w - label.width) / 2);
        var n: usize = 0;
        for (label.glyphs) |g| {
            if (x >= clip.right()) break;
            out[n] = .{ .id = g.id, .font = g.font, .x = x + g.x_offset, .y = area.y + baseline + g.y_offset };
            n += 1;
            x += g.advance;
        }
        if (n > 0) try p.dl.push(.{ .glyphs = .{ .glyphs = out[0..n], .color = color, .size = md_image.label_size } });
        if (clipped) try p.dl.push(.pop_clip);
    }

    fn paintMarkdownImage(p: *Painter, image: *const md_image.Box, area: Rect, st: *const Style) !void {
        const radius = Corners.all(4);
        if (image.slot.len != 0) {
            // Only explicit host-registered slot keys reach this path.
            const lookup = p.hooks.image_for orelse return;
            const img = lookup(p.hooks.ctx, image.slot) orelse return;
            try p.paintRaster(img, area, radius, .{ .w = img.w, .h = img.h }, st.image_rendering == .pixelated);
            return;
        }
        const label = image.fallback.translate(area.x, area.y);
        const edge = BorderSide{ .width = 1, .color = st.color.withAlpha(0.32), .style = .dashed };
        try p.dl.push(.{ .border = .{ .rect = label, .radii = radius, .sides = .{ edge, edge, edge, edge } } });
        try p.paintImageLabel(image.label, label, image.baseline, st.color.withAlpha(0.8));
        if (image.button.isEmpty()) return;
        const button = image.button.translate(area.x, area.y);
        const accent = st.accent_color orelse st.color;
        const outline = BorderSide{ .width = 1, .color = accent.withAlpha(0.25), .style = .solid };
        try p.dl.push(.{ .rect = .{ .rect = button, .radii = radius, .color = accent.withAlpha(0.08) } });
        try p.dl.push(.{ .border = .{ .rect = button, .radii = radius, .sides = .{ outline, outline, outline, outline } } });
        try p.paintImageLabel(image.action, button, image.baseline, if (image.loading) st.color.withAlpha(0.55) else accent);
    }

    pub fn paintSelection(p: *Painter, il: *const inline_mod.InlineLayout, node: NodeId, lo: u32, hi: u32, ox: f32, oy: f32, color: Color) !void {
        for (il.frags) |f| {
            if (f.kind != .text or f.item.node != node or f.ellipsis) continue;
            if (hi <= f.text_start or lo >= f.text_end) continue;
            if (f.marker != .none) {
                const rect = il.markerScreenRect(f, ox, oy, p.scale);
                try p.dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = color } });
                continue;
            }
            if (f.isImage()) {
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = ox + f.x, .y = oy + f.y, .w = f.w, .h = f.h }, .radii = Corners.all(4), .color = color } });
                continue;
            }
            var x0: ?f32 = null;
            var x1: f32 = f.x;
            for (il.glyphs[f.glyph_start..f.glyph_end]) |g| {
                if (g.src >= lo and g.src < hi) {
                    if (x0 == null) x0 = f.x + g.x;
                    x1 = f.x + g.x + g.advance;
                }
            }
            if (x0) |sx| {
                const band = il.textBand(f, 0);
                try p.dl.push(.{ .rect = .{ .rect = .{ .x = ox + sx, .y = oy + band.y, .w = x1 - sx, .h = band.h }, .radii = .{}, .color = color } });
            }
        }
    }

    /// Inline content: inline-box decorations, text runs, decorations; atomic
    /// inlines are painted as their own (non-stacking) boxes.
    fn paintInline(p: *Painter, il: *const inline_mod.InlineLayout, ox: f32, oy: f32, deferred: *std.ArrayList(Deferred), parent_x: f32, parent_y: f32, runs: []const TextRun, syntax_palette: ?Palette) Allocator.Error!void {
        const doc = p.doc;
        // inline box backgrounds and borders
        for (il.frags) |f| {
            if (f.kind != .inline_box) continue;
            const st = f.style;
            if (st.visibility != .visible) continue;
            const bw = st.borderWidths();
            const pad = layout.resolvePadding(st, 0);
            const x0 = ox + f.x + (if (f.first) (st.margin[3].resolve(0) orelse 0) else 0);
            var x1 = ox + f.x + f.w;
            if (f.last) x1 -= st.margin[1].resolve(0) orelse 0;
            const r = Rect{ .x = x0, .y = oy + f.y - pad.top - bw.top, .w = @max(0, x1 - x0), .h = f.h + pad.vertical() + bw.vertical() };
            var radii = radiiOf(st, r);
            if (!f.first) {
                radii.tl = 0;
                radii.bl = 0;
            }
            if (!f.last) {
                radii.tr = 0;
                radii.br = 0;
            }
            for (st.box_shadow) |sh| if (!sh.inset and sh.color.a > 0) {
                try p.dl.push(.{ .shadow = .{ .box = r, .radii = radii, .offset_x = sh.x, .offset_y = sh.y, .blur = sh.blur, .spread = sh.spread, .color = sh.color, .inset = false } });
            };
            if (st.background_color.a > 0) try p.dl.push(.{ .rect = .{ .rect = r, .radii = radii, .color = st.background_color } });
            for (st.background_image) |img| switch (img) {
                .gradient => |g| {
                    if (f.item.pseudo == .none and st.animations.len != 0)
                        p.dl.rememberAnimation(f.item.node, .background_position, r, p.dl.cmds.items.len);
                    try p.dl.push(.{ .gradient = .{ .rect = gradientRect(st, r), .radii = radii, .clip = r, .gradient = g } });
                },
                else => {},
            };
            if (bw.top > 0 or bw.bottom > 0 or (f.first and bw.left > 0) or (f.last and bw.right > 0)) {
                try p.dl.push(.{ .border = .{ .rect = r, .radii = radii, .sides = .{
                    .{ .width = bw.top, .color = st.border_color[0], .style = st.border_style[0] },
                    .{ .width = if (f.last) bw.right else 0, .color = st.border_color[1], .style = st.border_style[1] },
                    .{ .width = bw.bottom, .color = st.border_color[2], .style = st.border_style[2] },
                    .{ .width = if (f.first) bw.left else 0, .color = st.border_color[3], .style = st.border_style[3] },
                } } });
            }
            if (st.app_region == .drag) try p.dl.drag_regions.append(p.a(), r);
            if (f.item.pseudo == .none) try p.addHit(f.item.node, st, r, radii, false);
        }
        // Keep collecting hit targets and visiting atomic children (a fixed
        // child can escape overflow) even when no text pixels are visible.
        const skip_text = p.clippedOut(null);
        // atomic inlines and text, in order
        for (il.frags) |f| {
            switch (f.kind) {
                .text => {
                    const st = f.style;
                    if (st.visibility != .visible) continue;
                    {
                        // text hits resolve to the element containing the text
                        var hn = f.item.node;
                        if (doc.node(hn).kind == .text) hn = doc.node(hn).parent;
                        try p.addHit(hn, st, .{ .x = ox + f.x, .y = oy + p.lineTop(il, f), .w = f.w, .h = il.lines[f.line].h }, .{}, true);
                    }
                    if (skip_text) continue;
                    const n_glyphs = f.glyph_end - f.glyph_start;
                    if (n_glyphs == 0) continue;
                    const out = try p.a().alloc(GlyphInstance, n_glyphs);
                    for (il.glyphs[f.glyph_start..f.glyph_end], out) |g, *o| {
                        o.* = .{ .id = g.id, .font = g.font, .x = ox + f.x + g.x, .y = oy + f.baseline + g.y };
                    }
                    for (st.text_shadow) |sh| {
                        if (sh.color.a == 0) continue;
                        try p.dl.push(.{ .glyphs = .{ .glyphs = out, .color = sh.color, .size = st.font_size, .shadow = sh } });
                    }
                    if (runs.len != 0) {
                        const glyphs = il.glyphs[f.glyph_start..f.glyph_end];
                        var start: usize = 0;
                        while (start < glyphs.len) {
                            const run = TextRun.at(runs, glyphs[start].src);
                            var end = start + 1;
                            while (end < glyphs.len and TextRun.at(runs, glyphs[end].src) == run) end += 1;
                            var color = st.color;
                            if (run) |r| {
                                color = r.foreground orelse color;
                                if (r.background) |bg| {
                                    const x = out[start].x;
                                    const right = out[end - 1].x + glyphs[end - 1].advance;
                                    try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = oy + p.lineTop(il, f), .w = @max(0, right - x), .h = il.lines[f.line].h }, .radii = .{}, .color = bg } });
                                }
                            }
                            // Keep slant in the glyph renderer. Positions, advances and hit
                            // testing stay identical to plain monospace text.
                            const italic = if (run) |r| r.italic else false;
                            const base = oy + f.baseline;
                            try p.dl.push(.{ .glyphs = .{ .glyphs = out[start..end], .color = color, .size = st.font_size, .italic = italic } });
                            if (run) |r| {
                                if (r.underline or r.strike) {
                                    const m = p.L.fonts.metrics(p.L.fonts.resolve(layout.fontSpec(st)));
                                    const th = @max(1, @round(m.underline_thickness * p.scale) / p.scale);
                                    const x = out[start].x;
                                    const w = @max(0, out[end - 1].x + glyphs[end - 1].advance - x);
                                    if (r.underline) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = snap(base + @max(m.underline_pos, 1), p.scale), .w = w, .h = th }, .radii = .{}, .color = color } });
                                    if (r.strike) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = snap(base - m.x_height / 2 - th / 2, p.scale), .w = w, .h = th }, .radii = .{}, .color = color } });
                                }
                            }
                            start = end;
                        }
                    } else if (il.syntax.len == 0) {
                        try p.dl.push(.{ .glyphs = .{ .glyphs = out, .color = st.color, .size = st.font_size } });
                    } else {
                        const palette = syntax_palette orelse Palette.forEditor(st.color, st.background_color);
                        // Partition the shaped glyphs in place. Token boundaries
                        // never participate in wrapping, metrics or caret layout.
                        const glyphs = il.glyphs[f.glyph_start..f.glyph_end];
                        var start: usize = 0;
                        while (start < glyphs.len) {
                            const kind = il.syntax[@min(glyphs[start].src, il.syntax.len - 1)];
                            var end = start + 1;
                            while (end < glyphs.len and il.syntax[@min(glyphs[end].src, il.syntax.len - 1)] == kind) end += 1;
                            try p.dl.push(.{ .glyphs = .{ .glyphs = out[start..end], .color = palette.color(kind, st.color), .size = st.font_size, .italic = kind == .comment and palette.brackets != null } });
                            start = end;
                        }
                    }
                    try p.paintDecorations(f, st, ox, oy);
                },
                .atomic => {
                    const kst = p.L.styleOf(f.item);
                    const kb = p.L.getBox(f.item) orelse continue;
                    if (isDeferred(kst)) {
                        try p.defer_(deferred, f.item, kst, parent_x, parent_y);
                        continue;
                    }
                    try p.paintElement(f.item, kst, kb, parent_x + kb.x + kb.rel_x, parent_y + kb.y + kb.rel_y, deferred, null);
                },
                .inline_box => {},
            }
        }
    }

    fn lineTop(p: *Painter, il: *const inline_mod.InlineLayout, f: inline_mod.Frag) f32 {
        _ = p;
        return il.lines[f.line].y;
    }

    fn paintDecorations(p: *Painter, f: inline_mod.Frag, st: *const Style, ox: f32, oy: f32) !void {
        // decorations propagate from inline ancestors up to the block owner
        var deco = st.text_decoration;
        var color = st.text_decoration_color;
        var cur = f.item.node;
        const doc = p.doc;
        if (doc.node(cur).kind == .text) cur = doc.node(cur).parent;
        var depth: usize = 0;
        while (cur != null_id and doc.node(cur).kind == .element and depth < 32) : (depth += 1) {
            const s = style_mod.of(doc, cur);
            if (s.text_decoration.underline or s.text_decoration.line_through or s.text_decoration.overline) {
                deco.underline = deco.underline or s.text_decoration.underline;
                deco.line_through = deco.line_through or s.text_decoration.line_through;
                deco.overline = deco.overline or s.text_decoration.overline;
                color = s.text_decoration_color;
            }
            if (s.display != .inline_) break;
            cur = doc.node(cur).parent;
        }
        if (!deco.underline and !deco.line_through and !deco.overline) return;
        const fid = p.L.fonts.resolve(layout.fontSpec(st));
        const m = p.L.fonts.metrics(fid);
        const th = @max(1, @round(m.underline_thickness * p.scale) / p.scale);
        const x = ox + f.x;
        const w = f.w;
        const base = oy + f.baseline;
        if (deco.underline) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = snap(base + @max(m.underline_pos, 1), p.scale), .w = w, .h = th }, .radii = .{}, .color = color } });
        if (deco.line_through) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = snap(base - m.x_height / 2 - th / 2, p.scale), .w = w, .h = th }, .radii = .{}, .color = color } });
        if (deco.overline) try p.dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = snap(base - m.ascent, p.scale), .w = w, .h = th }, .radii = .{}, .color = color } });
    }
};

fn snap(v: f32, scale: f32) f32 {
    return @round(v * scale) / scale;
}

fn attrF(n: *const dom.Node, a: dom.Atom) ?f32 {
    const v = n.getAttr(a) orelse return null;
    return std.fmt.parseFloat(f32, std.mem.trim(u8, v, " ")) catch null;
}

fn firstChildTag(doc: *const Document, parent: NodeId, tag: dom.Atom) NodeId {
    var c = doc.node(parent).first_child;
    while (c != null_id) : (c = doc.node(c).next) if (doc.node(c).kind == .element and doc.node(c).tag == tag) return c;
    return null_id;
}

pub fn radiiOf(st: *const Style, r: Rect) Corners {
    const c = Corners{
        .tl = st.radius[0].resolve(@min(r.w, r.h)),
        .tr = st.radius[1].resolve(@min(r.w, r.h)),
        .br = st.radius[2].resolve(@min(r.w, r.h)),
        .bl = st.radius[3].resolve(@min(r.w, r.h)),
    };
    // percentages resolve per axis in CSS; using the smaller side keeps 50% circular
    return c.clampTo(r.w, r.h);
}

pub fn computeTransform(st: *const Style, bb: Rect) geom.Transform {
    const ox = bb.x + st.transform_origin[0].resolve(bb.w);
    const oy = bb.y + st.transform_origin[1].resolve(bb.h);
    var t = geom.Transform.translation(-ox, -oy);
    // individual properties apply before `transform`: translate, rotate, scale, then transform list
    var m = geom.Transform.identity;
    for (st.transform) |op| {
        const om: geom.Transform = switch (op) {
            .translate => |tr| geom.Transform.translation(tr.x.resolve(bb.w), tr.y.resolve(bb.h)),
            .scale => |s| geom.Transform.scaling(s.x, s.y),
            .rotate => |r| geom.Transform.rotation(r),
            .skew => |s| .{ .a = 1, .b = @tan(s.y), .c = @tan(s.x), .d = 1 },
            .matrix => |mm| mm,
        };
        // CSS transform lists compose left-to-right as post-multiplication:
        // the rightmost function applies first.
        m = om.then(m);
    }
    t = t.then(m);
    if (st.scale) |s| t = t.then(geom.Transform.scaling(s[0], s[1]));
    if (st.rotate) |r| t = t.then(geom.Transform.rotation(r));
    if (st.translate) |tr| t = t.then(geom.Transform.translation(tr[0].resolve(bb.w), tr[1].resolve(bb.h)));
    return t.then(geom.Transform.translation(ox, oy));
}

fn bgPositioningArea(st: *const Style, bb: Rect, box: *const Box) Rect {
    _ = st;
    return bb.inset(box.border);
}

// Gradients have no intrinsic aspect ratio. Each auto dimension fills
// its own axis. Keep the sampling rectangle independent of the paint clip.
fn gradientRect(st: *const Style, area: Rect) Rect {
    if (st.background_size != .size) return area;
    const sz = st.background_size.size;
    const ctx = @import("css/values.zig").Ctx{};
    const w = if (sz.w) |l| @import("css/values.zig").computeLength(l, ctx).resolve(area.w) else area.w;
    const h = if (sz.h) |l| @import("css/values.zig").computeLength(l, ctx).resolve(area.h) else area.h;
    return .{ .x = area.x + st.background_position[0].resolve(area.w - w), .y = area.y + st.background_position[1].resolve(area.h - h), .w = w, .h = h };
}

fn bgImageRect(st: *const Style, area: Rect, iw: f32, ih: f32) Rect {
    var w = iw;
    var h = ih;
    switch (st.background_size) {
        .cover => {
            const s = @max(area.w / iw, area.h / ih);
            w = iw * s;
            h = ih * s;
        },
        .contain => {
            const s = @min(area.w / iw, area.h / ih);
            w = iw * s;
            h = ih * s;
        },
        .size => |sz| {
            const ctx = @import("css/values.zig").Ctx{};
            if (sz.w) |lw| w = @import("css/values.zig").computeLength(lw, ctx).resolve(area.w);
            if (sz.h) |lh| h = @import("css/values.zig").computeLength(lh, ctx).resolve(area.h);
            if (sz.w != null and sz.h == null) h = ih * (w / iw);
            if (sz.h != null and sz.w == null) w = iw * (h / ih);
        },
    }
    const px = area.x + st.background_position[0].resolve(area.w - w);
    const py = area.y + st.background_position[1].resolve(area.h - h);
    return .{ .x = px, .y = py, .w = w, .h = h };
}

fn objectFit(fit: props.ObjectFit, content: Rect, iw: f32, ih: f32) struct { dst: Rect, src: Rect } {
    const full_src = Rect{ .w = iw, .h = ih };
    if (iw <= 0 or ih <= 0) return .{ .dst = content, .src = full_src };
    switch (fit) {
        .fill => return .{ .dst = content, .src = full_src },
        .contain, .scale_down => {
            var s = @min(content.w / iw, content.h / ih);
            if (fit == .scale_down) s = @min(s, 1);
            const w = iw * s;
            const h = ih * s;
            return .{ .dst = .{ .x = content.x + (content.w - w) / 2, .y = content.y + (content.h - h) / 2, .w = w, .h = h }, .src = full_src };
        },
        .cover => {
            const s = @max(content.w / iw, content.h / ih);
            const sw = content.w / s;
            const sh = content.h / s;
            return .{ .dst = content, .src = .{ .x = (iw - sw) / 2, .y = (ih - sh) / 2, .w = sw, .h = sh } };
        },
        .none => {
            return .{ .dst = .{ .x = content.x + (content.w - iw) / 2, .y = content.y + (content.h - ih) / 2, .w = iw, .h = ih }, .src = full_src };
        },
    }
}
