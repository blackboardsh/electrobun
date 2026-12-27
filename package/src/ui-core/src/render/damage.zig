// Retain a value snapshot, since the painter reuses its arena each frame.
// Compare paint primitives in device space including their transformed clips.
// Unsupported effects, surfaces and unbalanced stacks require full redraw.
const std = @import("std");
const geom = @import("../geom.zig");
const paint = @import("../paint.zig");
const Cmd = paint.Cmd;
const Rect = geom.Rect;
const backdrop = @import("backdrop.zig");
const Raster = @import("cpu.zig").Image;

// Every tile currently costs one foreground replay. Bound both the number of
// replays and the bookkeeping, even for a terminal changing thousands of runs.
const Tile = [4]u32;
const Regions = struct {
    tiles: [8]Tile = undefined,
    count: usize = 0,
    viewport: Tile = .{ 0, 0, 0, 0 },
    replay: u64 = 0,

    fn init(w: u32, h: u32, commands: usize) Regions {
        // Estimate replay cost in pixels. More commands justify painting
        // across a wider gap, but never spend over 1/128 of the target on it.
        return .{
            .viewport = .{ 0, 0, w, h },
            .replay = @min(@as(u64, w) * h / 128, 512 + @as(u64, @min(commands, 4096)) * 4),
        };
    }

    fn full(r: *Regions) void {
        r.tiles[0] = r.viewport;
        r.count = if (area(r.viewport) == 0) 0 else 1;
    }

    fn area(b: Tile) u64 {
        return @as(u64, b[2]) * b[3];
    }

    fn join(a: Tile, b: Tile) Tile {
        const x = @min(a[0], b[0]);
        const y = @min(a[1], b[1]);
        return .{ x, y, @max(a[0] + a[2], b[0] + b[2]) - x, @max(a[1] + a[3], b[1] + b[3]) - y };
    }

    fn add(r: *Regions, bounds: Rect) void {
        const w = r.viewport[2];
        const h = r.viewport[3];
        const b = bounds.intersect(.{ .w = @floatFromInt(w), .h = @floatFromInt(h) });
        if (b.isEmpty()) return;
        const x: u32 = @intFromFloat(@floor(b.x));
        const y: u32 = @intFromFloat(@floor(b.y));
        var tile = Tile{ x, y, @min(w, @as(u32, @intFromFloat(@ceil(b.right())))) - x, @min(h, @as(u32, @intFromFloat(@ceil(b.bottom())))) - y };
        // Always fold intersections, including ones introduced by a merge.
        // Otherwise, only bridge gaps cheaper than another pass. When full,
        // fold into the existing tile with the least extra area.
        while (r.count > 0) {
            var best: usize = 0;
            var cost: u64 = std.math.maxInt(u64);
            for (r.tiles[0..r.count], 0..) |old, i| {
                const box = join(old, tile);
                if (box[2] < old[2] + tile[2] and box[3] < old[3] + tile[3]) {
                    if (std.meta.eql(old, box)) return;
                    best = i;
                    cost = 0;
                    break;
                }
                const gap = area(box) - area(old) - area(tile);
                if (gap < cost) {
                    best = i;
                    cost = gap;
                }
            }
            if (cost > r.replay and r.count < r.tiles.len) break;
            tile = join(r.tiles[best], tile);
            r.count -= 1;
            r.tiles[best] = r.tiles[r.count];
        }
        r.tiles[r.count] = tile;
        r.count += 1;
    }

    fn finish(r: *Regions) Tile {
        if (r.count == 0) return .{ 0, 0, 0, 0 };
        var box = r.tiles[0];
        var pixels = area(box);
        for (r.tiles[1..r.count]) |t| {
            box = join(box, t);
            pixels += area(t) + r.replay;
        }
        // A dense update gains little from clipping and strided clears.
        const total = area(r.viewport);
        if (pixels >= total - total / 8) {
            r.full();
            return r.viewport;
        }
        return box;
    }
};

/// Retained CPU fallback for one attached UI. Call invalidate after a failed
/// presentation or out-of-band image change. Reset on detach or a successful
/// switch to hardware, so a temporary fallback doesn't pin a second frame.
pub const Surface = struct {
    renderer: ?@import("cpu.zig").Renderer = null,
    image: ?Raster = null,
    damage: Cache,
    image_generation: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Surface {
        return .{ .damage = .{ .arena = .init(allocator) } };
    }

    pub fn reset(self: *Surface) void {
        const allocator = self.damage.arena.child_allocator;
        if (self.renderer) |*r| r.deinit();
        if (self.image) |*img| img.deinit(allocator);
        self.damage.deinit();
        self.* = init(allocator);
    }

    pub fn invalidate(self: *Surface) void {
        self.damage.invalidate();
    }

    /// The returned frame is complete even when only a small tile was painted.
    /// Its pixels and damage.rects() are borrowed until the next draw or reset.
    pub fn draw(self: *Surface, engine: *@import("../ui.zig").Ui, w: u32, h: u32, scale: f32) !*const Raster {
        const allocator = self.damage.arena.child_allocator;
        errdefer self.reset();
        if (self.renderer == null) {
            self.renderer = @import("cpu.zig").Renderer.init(allocator, engine.fonts);
            self.renderer.?.store = &engine.images;
        }
        if (self.image) |*old| {
            if (old.w != w or old.h != h) {
                self.invalidate();
                old.deinit(allocator);
                self.image = null;
            }
        }
        // An invalid cache always repaints the complete target.
        if (self.image == null) self.image = try Raster.initUninitialized(allocator, w, h);
        // An image slot can keep its ID and bounds while its pixels change.
        // Capture after render, which itself may populate mip levels.
        if (self.image_generation != engine.images.generation) self.invalidate();
        _ = try self.damage.render(&self.renderer.?, &engine.dl, &self.image.?, scale);
        self.image_generation = engine.images.generation;
        return &self.image.?;
    }
};

pub const Cache = struct {
    regions: Regions = .{},
    arena: std.heap.ArenaAllocator,
    previous: []const Cmd = &.{},
    valid: bool = false,
    scale: f32 = 0,
    bg: geom.Color = undefined,
    underlay: ?Raster = null,
    effect: ?backdrop.Plan = null,
    prefix: []const Cmd = &.{},
    versions: []const u32 = &.{},

    /// Non-overlapping device rectangles painted by the last successful render.
    /// Borrowed until the next render or invalidation. Empty for an idle frame.
    pub fn rects(c: *const Cache) []const [4]u32 {
        return c.regions.tiles[0..c.regions.count];
    }

    pub fn invalidate(c: *Cache) void {
        c.regions.count = 0;
        c.valid = false;
        c.dropUnderlay();
    }

    pub fn deinit(c: *Cache) void {
        c.dropUnderlay();
        c.arena.deinit();
    }

    fn dropUnderlay(c: *Cache) void {
        if (c.underlay) |*old| {
            old.deinit(c.arena.child_allocator);
            c.underlay = null;
            c.valid = false;
        }
    }

    // Snapshot the immutable scene through the scrim, never the dialog.
    // A foreground edit can restore even a tiny tile without replaying the
    // rest of the window or reading neighboring pixels from an old overlay.
    fn split(c: *Cache, renderer: *@import("cpu.zig").Renderer, dl: *paint.DisplayList, w: u32, h: u32, scale: f32) !?backdrop.Plan {
        // At most one 4K RGBA snapshot. Larger scenes still use the linear
        // memory blur, but are never retained as a second framebuffer.
        if (@as(u64, w) * h > 8 * 1024 * 1024) return null;
        const info = backdrop.plan(dl.cmds.items, w, h, scale) orelse return null;
        if (c.underlay) |*old| {
            if (old.w != w or old.h != h) c.dropUnderlay();
        }
        if (c.underlay == null) {
            c.underlay = Raster.initUninitialized(c.arena.child_allocator, w, h) catch return null;
            c.valid = false;
        }
        const content = dl.cmds.items[0..info.start];
        var matches = c.valid and c.scale == scale and std.meta.eql(c.bg, dl.background) and
            c.effect != null and std.meta.eql(c.effect.?, info) and c.prefix.len == content.len;
        if (matches) {
            var n: usize = 0;
            for (c.prefix, content) |a, b| {
                if (!same(a, b) or (b == .image and imageVersion(renderer, b.image.image) != c.versions[n])) {
                    matches = false;
                    break;
                }
                if (b == .image) n += 1;
            }
        }
        if (!matches) {
            c.valid = false;
            var scene = dl.*;
            scene.cmds.items = scene.cmds.items[0..info.end];
            try renderer.render(&scene, &c.underlay.?, scale);
        }
        dl.cmds.items = dl.cmds.items[info.end..];
        return info;
    }

    fn imageVersion(renderer: *@import("cpu.zig").Renderer, id: u32) u32 {
        const store = renderer.store orelse return 0;
        return if (store.get(id)) |img| img.version else 0;
    }

    /// Repaint a retained CPU target and return the union of its dirty rectangles.
    /// Invalidate the cache when replacing the framebuffer or image store.
    pub fn render(c: *Cache, renderer: *@import("cpu.zig").Renderer, dl: *const paint.DisplayList, target: *@import("cpu.zig").Image, scale: f32) ![4]u32 {
        const w = target.w;
        const h = target.h;
        var foreground = dl.*;
        const info = try c.split(renderer, &foreground, w, h, scale);
        if (info == null) c.dropUnderlay();
        const base = if (c.underlay) |*img| img else null;
        const resized = c.regions.viewport[2] != w or c.regions.viewport[3] != h;
        c.regions = Regions.init(w, h, foreground.cmds.items.len);
        if (resized or c.compare(&foreground, scale, renderer, &c.regions) == null) c.regions.full();
        c.valid = false;
        const dirty = c.regions.finish();
        for (c.rects()) |tile| {
            try renderer.renderOver(&foreground, target, scale, tile[0], tile[1], tile[2], tile[3], base);
        }
        c.remember(&foreground, scale) catch return dirty;
        if (info) |plan| {
            c.valid = false;
            const alloc = c.arena.allocator();
            c.prefix = snapshot(alloc, dl.cmds.items[0..plan.start]) catch return dirty;
            var versions: std.ArrayList(u32) = .empty;
            for (c.prefix) |cmd| if (cmd == .image) {
                versions.append(alloc, imageVersion(renderer, cmd.image.image)) catch return dirty;
            };
            c.versions = versions.items;
            c.effect = plan;
            c.valid = true;
        }
        return dirty;
    }

    pub fn remember(c: *Cache, dl: *const paint.DisplayList, scale: f32) !void {
        c.valid = false;
        c.scale = scale;
        _ = c.arena.reset(.retain_capacity);
        c.effect = null;
        c.prefix = &.{};
        c.versions = &.{};
        c.previous = snapshot(c.arena.allocator(), dl.cmds.items) catch |err| switch (err) {
            error.Effect => return,
            else => return err,
        };
        c.bg = dl.background;
        c.valid = true;
    }

    fn snapshot(alloc: std.mem.Allocator, items: []const Cmd) ![]const Cmd {
        const cmds = try alloc.dupe(Cmd, items);
        for (cmds) |*cmd| switch (cmd.*) {
            .glyphs => |*g| g.glyphs = try alloc.dupe(paint.GlyphInstance, g.glyphs),
            .gradient => |*g| g.gradient.stops = try alloc.dupe(@import("../style.zig").GradientStop, g.gradient.stops),
            .push_layer => |l| if (l.filters.len != 0 or l.backdrop.len != 0) return error.Effect,
            else => {},
        };
        return cmds;
    }

    fn same(a: Cmd, b: Cmd) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        var copy = b;
        switch (a) {
            .glyphs => |g| {
                if (g.glyphs.len != b.glyphs.glyphs.len) return false;
                for (g.glyphs, b.glyphs.glyphs) |x, y| if (!std.meta.eql(x, y)) return false;
                copy.glyphs.glyphs = g.glyphs;
            },
            .gradient => |g| {
                const stops = b.gradient.gradient.stops;
                if (g.gradient.stops.len != stops.len) return false;
                for (g.gradient.stops, stops) |x, y| if (!std.meta.eql(x, y)) return false;
                copy.gradient.gradient.stops = g.gradient.stops;
            },
            .push_layer => |l| {
                if (b.push_layer.filters.len != 0 or b.push_layer.backdrop.len != 0) return false;
                copy.push_layer.filters = l.filters;
                copy.push_layer.backdrop = l.backdrop;
            },
            else => {},
        }
        return std.meta.eql(a, copy);
    }

    fn localBounds(cmd: Cmd) ?Rect {
        return switch (cmd) {
            .rect => |r| r.rect.outset(1),
            // Match drawShadow's three-sigma cutoff, allowing for antialiasing.
            .shadow => |s| if (s.inset) s.box.outset(1) else s.box.translate(s.offset_x, s.offset_y).outset(@max(0, s.spread) + 1.5 * s.blur + 2),
            else => null,
        };
    }

    // Compare rendered primitives instead of raw stack instructions. Adding an
    // icon to a hovered row can insert many nested clips and transforms before
    // the next unchanged primitive. Never split an opacity group: composition
    // of two translucent elements differs when grouped together.
    const Scope = struct {
        transform: geom.Transform,
        // Deferred positioned children restore their ancestor clips. Even a
        // simple overlay inside nested scrollers can cross 64 entries. Store
        // the source command index, keeping the larger stack compact.
        chain: [128]struct { t: geom.Transform, index: usize } = undefined,
        depth: usize = 0,
    };
    const Walk = struct {
        cmds: []const Cmd,
        index: usize = 0,
        transforms: [64]geom.Transform = undefined,
        depth: usize = 0,
        scope: Scope,
        viewport_clips: usize = 0,
        // Prefix of live clips already compared with the other walk.
        matched: usize = 0,
        clip_dirty: bool = false,
        clip_bounds: ?Rect = null,

        // Rows scrolled outside a list can still have paint commands. A
        // one-pixel fringe covers antialiasing at fractional clip edges.
        // Keep conservative bounds for groups and complex transforms.
        fn visible(w: *Walk, atom: Atom, renderer: *@import("cpu.zig").Renderer) ?Rect {
            var bounds = atom.bounds(renderer) orelse return null;
            if (atom.cmds[0] == .push_layer) return bounds;
            // Many runs can share a clip stack. Compute its conservative
            // visible area once, only if a changed command needs it.
            if (w.clip_dirty) {
                w.clip_dirty = false;
                w.clip_bounds = null;
                for (w.scope.chain[0..w.scope.depth]) |clip| {
                    const t = clip.t;
                    if (t.b != 0 or t.c != 0 or @abs(t.a) != @abs(t.d) or @abs(t.a) < 0.00001) continue;
                    const outer = t.boundsOf(w.cmds[clip.index].push_clip.rect).outset(1);
                    w.clip_bounds = if (w.clip_bounds) |b| b.intersect(outer) else outer;
                }
            }
            if (w.clip_bounds) |b| bounds = bounds.intersect(b);
            return bounds;
        }

        fn next(w: *Walk) !?Atom {
            while (w.index < w.cmds.len) {
                const at = w.index;
                const cmd = w.cmds[at];
                w.index += 1;
                switch (cmd) {
                    .push_transform => |t| {
                        if (w.depth == 64) return error.Deep;
                        w.transforms[w.depth] = w.scope.transform;
                        w.depth += 1;
                        w.scope.transform = t.then(w.scope.transform);
                    },
                    .pop_transform => {
                        if (w.depth == 0) return error.Bad;
                        w.depth -= 1;
                        w.scope.transform = w.transforms[w.depth];
                    },
                    .push_clip => {
                        if (w.scope.depth == w.scope.chain.len) return error.Deep;
                        w.scope.chain[w.scope.depth] = .{ .t = w.scope.transform, .index = at };
                        w.scope.depth += 1;
                        w.clip_dirty = true;
                    },
                    .pop_clip => {
                        if (w.scope.depth == 0) {
                            if (w.viewport_clips == 0) return error.Bad;
                            w.viewport_clips -= 1;
                            continue;
                        }
                        w.scope.depth -= 1;
                        w.clip_dirty = true;
                        w.matched = @min(w.matched, w.scope.depth);
                    },
                    .pop_layer => return error.Bad,
                    else => {
                        if (cmd == .push_layer) {
                            var depth: usize = 1;
                            while (w.index < w.cmds.len and depth != 0) : (w.index += 1) {
                                const op = w.cmds[w.index];
                                if (op == .push_layer) depth += 1;
                                if (op == .pop_layer) depth -= 1;
                            }
                            if (depth != 0) return error.Bad;
                        }
                        return .{ .cmds = w.cmds[at..w.index], .t = w.scope.transform };
                    },
                }
            }
            return null;
        }
    };
    const Atom = struct {
        cmds: []const Cmd,
        t: geom.Transform,
        fn bounds(atom: Atom, renderer: *@import("cpu.zig").Renderer) ?Rect {
            const cmd = atom.cmds[0];
            const t = atom.t;
            return switch (cmd) {
                .glyphs => |g| renderer.glyphBounds(t, g),
                .push_layer => |l| t.boundsOf(l.bounds).outset(2),
                .image => |im| t.boundsOf(im.rect.outset(1)),
                .border => |b| t.boundsOf(b.rect.outset(1)),
                .gradient => |g| t.boundsOf(g.clip.outset(1)),
                else => t.boundsOf(localBounds(cmd) orelse return null),
            };
        }
    };
    fn equal(x: Atom, y: Atom, a: *Walk, b: *Walk) bool {
        if (x.cmds.len != y.cmds.len or !std.meta.eql(x.t, y.t) or a.scope.depth != b.scope.depth) return false;
        for (x.cmds, y.cmds) |xc, yc| if (!same(xc, yc)) return false;
        for (@min(a.matched, b.matched)..a.scope.depth) |i| {
            const ac = a.scope.chain[i];
            const bc = b.scope.chain[i];
            if (!std.meta.eql(ac.t, bc.t) or !std.meta.eql(a.cmds[ac.index].push_clip, b.cmds[bc.index].push_clip)) return false;
        }
        a.matched = a.scope.depth;
        b.matched = b.scope.depth;
        return true;
    }
    pub fn region(c: *Cache, dl: *const paint.DisplayList, scale: f32, renderer: *@import("cpu.zig").Renderer) ?Rect {
        return c.compare(dl, scale, renderer, null);
    }
    fn compare(c: *Cache, dl: *const paint.DisplayList, scale: f32, renderer: *@import("cpu.zig").Renderer, regions: ?*Regions) ?Rect {
        if (!c.valid or scale != c.scale or !std.meta.eql(c.bg, dl.background)) return null;
        for (dl.cmds.items) |cmd| if (cmd == .push_layer and (cmd.push_layer.filters.len != 0 or cmd.push_layer.backdrop.len != 0)) return null;
        const root = geom.Transform.scaling(scale, scale);
        var a = Walk{ .cmds = c.previous, .scope = .{ .transform = root } };
        var b = Walk{ .cmds = dl.cmds.items, .scope = .{ .transform = root } };
        if (c.effect) |info| {
            a.viewport_clips = info.viewport_clips;
            b.viewport_clips = info.viewport_clips;
        }
        var area: Rect = .{};
        var lookaheads: usize = 0;
        var suffix: ?usize = null;
        var prev = a.next() catch return null;
        var now = b.next() catch return null;
        while (prev != null or now != null) {
            if (prev != null and now != null and equal(prev.?, now.?, &a, &b)) {
                prev = a.next() catch return null;
                now = b.next() catch return null;
                continue;
            }
            // Search ahead after insertions and removals, reserving some
            // searches for decorations near the end of the display list.
            const left = a.cmds.len - a.index;
            const right = b.cmds.len - b.index;
            const near_end = @min(left, right) < 32;
            // Filtering a long list can consume every search before a
            // shared window border. Hold that unchanged tail while the
            // longer walk catches up. Only equal() can skip
            // an atom, so changed clips and transforms still cause damage.
            if (near_end and left != right and suffix == null) {
                var n: usize = 0;
                while (n < @min(32, a.cmds.len, b.cmds.len) and same(a.cmds[a.cmds.len - n - 1], b.cmds[b.cmds.len - n - 1])) n += 1;
                suffix = n;
            }
            const hold_old = left < right and prev != null and left + prev.?.cmds.len <= (suffix orelse 0);
            const hold_new = right < left and now != null and right + now.?.cmds.len <= (suffix orelse 0);
            const scan = !hold_old and !hold_new and (lookaheads < 64 or (near_end and lookaheads < 128));
            if (scan) lookaheads += 1;
            const drop_old = !hold_old and prev != null and (!scan or now == null or !nearby(&b, prev.?.cmds[0]));
            const drop_new = !hold_new and now != null and (!scan or !drop_old or prev == null or !nearby(&a, now.?.cmds[0]));
            if (drop_old) {
                const bounds = a.visible(prev.?, renderer) orelse return null;
                if (regions) |r| r.add(bounds) else area = area.unite(bounds);
                prev = a.next() catch return null;
            }
            if (drop_new) {
                const bounds = b.visible(now.?, renderer) orelse return null;
                if (regions) |r| r.add(bounds) else area = area.unite(bounds);
                now = b.next() catch return null;
            }
        }
        return area;
    }
    // A single virtualized row can carry over 100 stack instructions.
    // Limit resynchronization cost when most of the viewport changes.
    fn nearby(w: *const Walk, target: Cmd) bool {
        const tag = std.meta.activeTag(target);
        for (w.cmds[w.index..][0..@min(w.cmds.len - w.index, 512)]) |*cmd| {
            if (std.meta.activeTag(cmd.*) != tag) continue;
            // Scrolling runs change vertical position together. Reject them
            // before copying the command and comparing every glyph or edge.
            switch (target) {
                .rect => |r| if (r.rect.y != cmd.rect.rect.y) continue,
                .border => |b| if (b.rect.y != cmd.border.rect.y) continue,
                .glyphs => |g| {
                    const other = cmd.glyphs.glyphs;
                    if (g.glyphs.len != other.len or (other.len != 0 and g.glyphs[0].y != other[0].y)) continue;
                },
                else => {},
            }
            if (same(target, cmd.*)) return true;
        }
        return false;
    }
};

test "large edits keep unchanged window decorations out of the damage region" {
    const gpa = std.testing.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = @import("cpu.zig").Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var cache = Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    // Hundreds of changed lines and an insertion before a window-wide
    // decoration. Both the old and new extents must be repainted.
    for ([_]usize{ 330, 350 }, 0..) |count, pass| {
        dl.reset();
        const x: f32 = if (pass == 0) 310 else 340;
        for (0..count) |i| try dl.push(.{ .rect = .{
            .rect = .{ .x = x, .y = 50 + @as(f32, @floatFromInt(i)), .w = 100, .h = 1 },
            .radii = .{},
            .color = .black,
        } });
        try dl.push(.{ .rect = .{ .rect = .{ .w = 1600, .h = 3 }, .radii = .{}, .color = .black } });
        if (pass == 0) try cache.remember(&dl, 1);
    }
    const damage = cache.region(&dl, 1, &renderer) orelse return error.UnexpectedFullRepaint;
    try std.testing.expect(damage.eql(.{ .x = 309, .y = 49, .w = 132, .h = 352 }));
}

test "retained CPU target matches a full redraw across motion, idle and scale changes" {
    const cpu = @import("cpu.zig");
    const gpa = std.testing.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = cpu.Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var cache = Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    var target = try cpu.Image.init(gpa, 101, 50);
    defer target.deinit(gpa);
    var expected = try cpu.Image.init(gpa, 101, 50);
    defer expected.deinit(gpa);
    for ([_]f32{ 3, 10, 10, 10 }, 0..) |x, step| {
        dl.reset();
        const scale: f32 = if (step < 3) 1 else 2;
        try dl.push(.{ .rect = .{ .rect = .{ .x = x, .y = 6, .w = 15, .h = 16 }, .radii = .{}, .color = .black } });
        const dirty = try cache.render(&renderer, &dl, &target, scale);
        try renderer.render(&dl, &expected, scale);
        try std.testing.expectEqualSlices(u8, expected.px, target.px);
        switch (step) {
            1 => try std.testing.expect(dirty[2] > 0 and dirty[2] < target.w),
            2 => try std.testing.expectEqual(0, dirty[2]),
            else => try std.testing.expectEqual(target.w, dirty[2]),
        }
    }
}

test "backdrop cache restores only foreground damage and invalidates the exact painted scene" {
    const cpu = @import("cpu.zig");
    const gpa = std.testing.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = cpu.Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var images = @import("../images.zig").Store.init(gpa);
    defer images.deinit();
    renderer.store = &images;
    try images.setPixels("slot:behind", 1, 1, &.{ 200, 90, 40, 255 });
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var cache = Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    var target = try cpu.Image.init(gpa, 70, 42);
    defer target.deinit(gpa);
    var reference = try cpu.Image.init(gpa, 70, 42);
    defer reference.deinit(gpa);
    dl.background = .black;
    const clip = Cmd{ .push_clip = .{ .rect = .{ .w = 70, .h = 42 }, .radii = .{} } };
    const box = Rect{ .x = 3, .y = 6, .w = 63, .h = 34 };
    try dl.push(clip);
    try dl.push(clip);
    try dl.push(.{ .rect = .{ .rect = .{ .w = 35, .h = 42 }, .radii = .{}, .color = .white } });
    try dl.push(.{ .image = .{ .rect = .{ .x = 48, .y = 9, .w = 10, .h = 14 }, .radii = .{}, .image = images.by_url.get("slot:behind").?, .src = .{ .w = 1, .h = 1 } } });
    try dl.push(.{ .push_layer = .{ .opacity = 1, .bounds = box, .backdrop = &.{.{ .blur = 2 }} } });
    try dl.push(.{ .rect = .{ .rect = box, .radii = .{}, .color = .{ .r = 3, .g = 8, .b = 13, .a = 50 } } });
    try dl.push(.pop_layer);
    try dl.push(.{ .rect = .{ .rect = .{ .x = 24, .y = 10, .w = 9, .h = 12 }, .radii = .{}, .color = .black } });
    try dl.push(.pop_clip);
    try dl.push(.pop_clip);
    try dl.push(.{ .rect = .{ .rect = .{ .y = 40, .w = 70, .h = 1 }, .radii = .{}, .color = .black } });
    const items = dl.cmds.items;
    for (0..11) |step| {
        switch (step) {
            1 => items[7].rect.rect.x = 31,
            3 => try images.setPixels("slot:behind", 1, 1, &.{ 5, 4, 3, 12 }),
            4 => items[5].rect.color.a = 100,
            5 => items[2].rect.rect.w = 37,
            6 => items[4].push_layer.backdrop = &.{.{ .blur = 3 }},
            7 => dl.background = .white,
            8 => cache.valid = false,
            9 => items[1].push_clip.rect.w = 60,
            10 => dl.cmds.items = items[2..4],
            else => {},
        }
        const dirty = try cache.render(&renderer, &dl, &target, 1);
        try renderer.render(&dl, &reference, 1);
        try std.testing.expectEqualSlices(u8, reference.px, target.px);
        switch (step) {
            0 => {
                try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, target.get(34, 5));
                try std.testing.expect(target.get(34, 8)[0] > 80 and target.get(34, 8)[0] < 160);
                try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, target.get(24, 10));
            },
            1 => try std.testing.expectEqual([4]u32{ 23, 9, 18, 14 }, dirty),
            2 => try std.testing.expectEqual([4]u32{ 0, 0, 0, 0 }, dirty),
            else => try std.testing.expectEqual([4]u32{ 0, 0, 70, 42 }, dirty),
        }
        try std.testing.expectEqual(step < 9, cache.underlay != null);
    }
    dl.cmds.items = items;
}

test "filtering long clipped lists preserves the common tail and repaints moved decorations" {
    const cpu = @import("cpu.zig");
    const gpa = std.testing.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = cpu.Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    dl.background = .white;
    var cache = Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    var target = try cpu.Image.init(gpa, 101, 50);
    defer target.deinit(gpa);
    var expected = try cpu.Image.init(gpa, 101, 50);
    defer expected.deinit(gpa);

    for ([_]usize{ 720, 2, 720, 2 }, 0..) |count, step| {
        dl.reset();
        try dl.push(.{ .push_transform = geom.Transform.translation(13, 6) });
        try dl.push(.{ .push_clip = .{
            .rect = .{ .x = 3.5, .y = 6.25, .w = 28, .h = 13.75 },
            .radii = .{},
        } });
        for (0..count) |i| try dl.push(.{ .rect = .{
            .rect = .{ .x = 1, .y = 6 + @as(f32, @floatFromInt(i)), .w = 80, .h = 1 },
            .radii = .{},
            .color = .black,
        } });
        try dl.push(.pop_clip);
        try dl.push(.pop_transform);
        // Identical commands, but a different transform on the last step.
        try dl.push(.{ .push_transform = geom.Transform.translation(0, if (step == 3) 2 else 0) });
        try dl.push(.{ .rect = .{ .rect = .{ .w = 101, .h = 2 }, .radii = .{}, .color = .black } });
        try dl.push(.{ .rect = .{ .rect = .{ .y = 43, .w = 101, .h = 2 }, .radii = .{}, .color = .black } });
        try dl.push(.pop_transform);
        const dirty = try cache.render(&renderer, &dl, &target, 1);
        try renderer.render(&dl, &expected, 1);
        try std.testing.expectEqualSlices(u8, expected.px, target.px);
        if (step == 1 or step == 2) {
            try std.testing.expect(dirty[0] >= 15 and dirty[1] >= 11);
            try std.testing.expect(dirty[0] + dirty[2] <= 46 and dirty[1] + dirty[3] <= 27);
        } else try std.testing.expectEqual(target.w, dirty[2]);
    }
}

test "deep clip stacks preserve damage across sibling replacements and transform changes" {
    const cpu = @import("cpu.zig");
    const a = std.testing.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(a);
    defer fonts.deinit();
    var renderer = cpu.Renderer.init(a, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(a);
    defer dl.deinit();
    var cache = Cache{ .arena = .init(a) };
    defer cache.deinit();
    var target = try cpu.Image.init(a, 128, 96);
    defer target.deinit(a);
    var expected = try cpu.Image.init(a, target.w, target.h);
    defer expected.deinit(a);

    const clip = Cmd{ .push_clip = .{ .rect = .{ .x = 14.25, .y = 10.5, .w = 64, .h = 42 }, .radii = .all(3) } };
    const ink = Cmd{ .rect = .{ .rect = .{ .w = 120, .h = 90 }, .radii = .{}, .color = .black } };
    // Replaying the nested clips of deferred positioned descendants can
    // produce a long shared prefix before the first changed sibling.
    for (0..5) |step| {
        dl.reset();
        const depth: usize = if (step == 4) 130 else 84;
        for (0..depth) |_| try dl.push(clip);
        try dl.push(.{ .push_clip = .{ .rect = .{ .y = 18, .w = 23, .h = 8 }, .radii = .{} } });
        try dl.push(ink);
        try dl.push(.pop_clip);
        const x: f32 = if (step < 2) 30 else 41;
        try dl.push(.{ .push_transform = geom.Transform.translation(x, 14) });
        try dl.push(.{ .push_clip = .{ .rect = .{ .w = 27, .h = 22 }, .radii = .all(if (step == 0) 0 else 6) } });
        try dl.push(.pop_transform);
        try dl.push(ink);
        try dl.push(.pop_clip);
        for (0..depth) |_| try dl.push(.pop_clip);
        const dirty = try cache.render(&renderer, &dl, &target, 1);
        try renderer.render(&dl, &expected, 1);
        try std.testing.expectEqualSlices(u8, expected.px, target.px);
        switch (step) {
            1, 2 => try std.testing.expect(dirty[0] > 23 and dirty[2] > 0 and dirty[0] + dirty[2] < 78),
            3 => try std.testing.expectEqual(0, dirty[2]),
            else => try std.testing.expectEqual(target.w, dirty[2]),
        }
    }
}

test "damage lookahead rejects moved rows but verifies exact matches at the same Y" {
    const glyphs = [_]paint.GlyphInstance{
        .{ .font = 0, .id = 'A', .x = 4, .y = 16 },
        .{ .font = 0, .id = 'B', .x = 12, .y = 16 },
    };
    var changed = glyphs;
    changed[1].id = 'C';
    var moved = glyphs;
    moved[0].y = 30;
    const items = [_]Cmd{
        .{ .rect = .{ .rect = .{ .y = 16, .w = 32, .h = 32 }, .radii = .{}, .color = .black } },
        .{ .glyphs = .{ .glyphs = &.{}, .color = .black, .size = 16 } },
        .{ .glyphs = .{ .glyphs = &moved, .color = .black, .size = 16 } },
        .{ .glyphs = .{ .glyphs = &changed, .color = .black, .size = 16 } },
        .{ .glyphs = .{ .glyphs = &glyphs, .color = .black, .size = 16 } },
    };
    const walk = Cache.Walk{ .cmds = &items, .scope = .{ .transform = .identity } };
    try std.testing.expect(Cache.nearby(&walk, items[1]));
    try std.testing.expect(Cache.nearby(&walk, items[4]));
    var before = walk;
    before.cmds = items[0..4];
    try std.testing.expect(!Cache.nearby(&before, items[4]));
}

test "damage separates distant edits, merges inexpensive gaps and falls back on dense coverage" {
    const t = std.testing;
    const a = Rect{ .x = 0, .y = 1, .w = 20, .h = 30 };
    const b = a.translate(50, 0);
    // The 900-pixel gap is cheaper than replaying the long list, but
    // more expensive than a second replay of a two-command display list.
    for ([_]usize{ 2, 500 }, [_]usize{ 2, 1 }) |commands, expected| {
        var r = Regions.init(640, 480, commands);
        r.add(a);
        r.add(b);
        r.add(a);
        try t.expectEqual(Tile{ 0, 1, 70, 30 }, r.finish());
        try t.expectEqual(expected, r.count);
    }

    var dense = Regions.init(640, 480, 200);
    dense.add(.{ .x = -1, .w = 600, .h = 600 });
    try t.expectEqual(Tile{ 0, 0, 640, 480 }, dense.finish());
    try t.expectEqual(1, dense.count);

    // More islands than fit in the fixed array. Forced merges must not
    // discard any updates, overlap another tile or escape the viewport.
    var sparse = Regions.init(1000, 1000, 5);
    var marks: [23]Rect = undefined;
    for (&marks, 0..) |*mark, i| {
        mark.* = .{
            .x = @as(f32, @floatFromInt(i % 5 * 230)) - 1.25,
            .y = @as(f32, @floatFromInt(i / 5 * 210)) + 0.25,
            .w = 7,
            .h = 6,
        };
        sparse.add(mark.*);
    }
    _ = sparse.finish();
    try t.expect(sparse.count > 1 and sparse.count <= 8);
    const tiles = sparse.tiles[0..sparse.count];
    for (tiles, 0..) |tile, i| {
        try t.expect(tile[0] + tile[2] <= 1000 and tile[1] + tile[3] <= 1000);
        for (tiles[0..i]) |other| {
            const both = Regions.join(tile, other);
            try t.expect(both[2] >= tile[2] + other[2] or both[3] >= tile[3] + other[3]);
        }
    }
    for (marks) |mark| {
        for (tiles) |tile| {
            const box = Rect{ .x = @floatFromInt(tile[0]), .y = @floatFromInt(tile[1]), .w = @floatFromInt(tile[2]), .h = @floatFromInt(tile[3]) };
            if (box.intersect(mark).eql(mark.intersect(.{ .w = 1000, .h = 1000 }))) break;
        } else return error.DroppedDamage;
    }
}

test "damage of linked gradients and clipped scrolling matches full repaint at fractional scale" {
    const t = std.testing;
    const cpu = @import("cpu.zig");
    const gpa = t.allocator;
    const fonts = try @import("../text/font.zig").MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = cpu.Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var cache = Cache{ .arena = .init(gpa) };
    defer cache.deinit();
    var target = try Raster.init(gpa, 600, 360);
    defer target.deinit(gpa);
    var expected = try Raster.init(gpa, target.w, target.h);
    defer expected.deinit(gpa);
    const stops = [_]@import("../style.zig").GradientStop{
        .{ .color = .rgba(88, 111, 8, 120), .pos = null },
        .{ .color = .rgba(16, 79, 245, 231), .pos = null },
    };
    const spots = [_]Rect{
        .{ .x = 12, .y = 238, .w = 100, .h = 22 },
        .{ .x = 365, .y = 20, .w = 97, .h = 20 },
    };
    for (0..12) |step| {
        dl.reset();
        dl.background = .white;
        // Translucent unchanged content crosses each partial repaint edge.
        try dl.push(.{ .rect = .{ .rect = .{ .x = 18, .y = 0, .w = 450, .h = 288 }, .color = .rgba(140, 86, 49, 114), .radii = .all(6) } });
        for (spots, 0..) |clip, i| {
            try dl.push(.{ .push_clip = .{ .rect = clip, .radii = .all(3) } });
            // A scroll clip inside the header clip, with an offscreen row.
            try dl.push(.{ .push_clip = .{ .rect = clip.translate(1.5, 0), .radii = .{} } });
            const offset: f32 = if (step >= 4 and step <= 7) @floatFromInt((step - 3) * 2) else 0;
            try dl.push(.{ .push_transform = geom.Transform.translation(0, -offset) });
            for (0..3) |row| try dl.push(.{ .rect = .{
                .rect = clip.translate(0, @as(f32, @floatFromInt(row * 17)) - 12),
                .color = .rgba(55, 50, 177, 70),
                .radii = .all(4),
            } });
            try dl.push(.pop_transform);
            if (step != 9 or i == 0) {
                const phase: f32 = @floatFromInt(@as(usize, @min(step, 4)) * 6);
                const bar = Rect{ .x = clip.x - phase, .y = clip.y, .w = clip.w * 2, .h = clip.h };
                try dl.push(.{ .gradient = .{ .clip = clip, .rect = bar, .radii = .all(3), .gradient = .{
                    .kind = .linear,
                    .angle = 1.7,
                    .to_corner = null,
                    .circle = false,
                    .cx = .{},
                    .cy = .{},
                    .repeating = false,
                    .stops = &stops,
                } } });
            }
            try dl.push(.pop_clip);
            try dl.push(.pop_clip);
        }
        // An unsupported filter must revert to full redraw, even if all
        // preceding commands would have produced only a few small regions.
        if (step == 10) {
            try dl.push(.{ .push_layer = .{ .bounds = spots[0], .opacity = 1, .filters = &.{.{ .blur = 1 }} } });
            try dl.push(.{ .rect = .{ .rect = spots[0], .color = .black, .radii = .{} } });
            try dl.push(.pop_layer);
        }
        const dirty = try cache.render(&renderer, &dl, &target, 1.25);
        try renderer.render(&dl, &expected, 1.25);
        try t.expectEqualSlices(u8, expected.px, target.px);
        const tiles = cache.rects();
        switch (step) {
            0, 10, 11 => try t.expectEqualSlices(Tile, &.{.{ 0, 0, target.w, target.h }}, tiles),
            1...8 => {
                try t.expectEqual(2, tiles.len);
                try t.expectEqual(dirty, Regions.join(tiles[0], tiles[1]));
                try t.expect(Regions.area(tiles[0]) + Regions.area(tiles[1]) < Regions.area(dirty) / 10);
            },
            9 => try t.expectEqual(1, tiles.len),
            else => unreachable,
        }
        if (step < 10) {
            _ = try cache.render(&renderer, &dl, &target, 1.25);
            try t.expectEqual(0, cache.rects().len);
        }
    }
}

test "presenter surface retains sparse updates and recovers after failure, resize and GPU switch" {
    const t = std.testing;
    const a = t.allocator;
    const engine = try @import("../ui.zig").Ui.create(a, .{ .fonts = try @import("../text/font.zig").MockBackend.create(a) });
    engine.owns_fonts = true;
    defer engine.destroy();
    var surface = Surface.init(a);
    defer surface.reset();
    var full = @import("cpu.zig").Renderer.init(a, engine.fonts);
    defer full.deinit();
    var pixels: ?[*]u8 = null;
    for (0..7) |step| {
        const w: u32 = if (step < 4) 120 else 90;
        const scale: f32 = if (step < 5) 1 else 2;
        engine.dl.reset();
        try engine.dl.push(.{ .rect = .{
            .rect = .{ .x = if (step == 0) 2 else 7, .y = 3, .w = 8, .h = 4 },
            .radii = .{},
            .color = .black,
        } });
        if (step == 3) surface.invalidate(); // failed submit
        if (step == 6) {
            surface.reset(); // hardware resumed
            try t.expect(surface.image == null and surface.renderer == null);
        }
        const image = try surface.draw(engine, w, 60, scale);
        const regions = surface.damage.rects();
        var reference = try Raster.init(a, w, 60);
        defer reference.deinit(a);
        try full.render(&engine.dl, &reference, scale);
        try t.expectEqualSlices(u8, reference.px, image.px);
        if (step == 0) pixels = image.px.ptr;
        if (step < 4) try t.expect(pixels.? == image.px.ptr);
        switch (step) {
            1 => try t.expect(regions.len > 0 and regions[0][2] < w),
            2 => try t.expectEqual(0, regions.len),
            else => try t.expectEqualSlices(Tile, &.{.{ 0, 0, w, 60 }}, regions),
        }
    }
}

test "presenter surface notices in-place image updates without a display list change" {
    const t = std.testing;
    const a = t.allocator;
    const engine = try @import("../ui.zig").Ui.create(a, .{ .fonts = try @import("../text/font.zig").MockBackend.create(a) });
    engine.owns_fonts = true;
    defer engine.destroy();
    var surface = Surface.init(a);
    defer surface.reset();
    try engine.images.setPixels("slot:preview", 1, 1, &.{ 255, 0, 0, 255 });
    try engine.dl.push(.{ .image = .{
        .rect = .{ .w = 20, .h = 20 },
        .radii = .{},
        .image = engine.images.by_url.get("slot:preview").?,
        .src = .{ .w = 1, .h = 1 },
    } });
    const before = try surface.draw(engine, 30, 30, 1);
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, before.get(10, 10));
    try engine.images.setPixels("slot:preview", 1, 1, &.{ 0, 0, 255, 255 });
    const after = try surface.draw(engine, 30, 30, 1);
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, after.get(10, 10));
    engine.images.removePixels("slot:preview");
    const cleared = try surface.draw(engine, 30, 30, 1);
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, cleared.get(10, 10));
}
