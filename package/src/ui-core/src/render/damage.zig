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

pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    previous: []const Cmd = &.{},
    valid: bool = false,
    scale: f32 = 0,
    bg: geom.Color = undefined,
    underlay: ?Raster = null,
    effect: ?backdrop.Plan = null,
    prefix: []const Cmd = &.{},
    versions: []const u32 = &.{},

    pub fn invalidate(c: *Cache) void {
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

    /// Repaint a retained CPU target and return its dirty device rectangle.
    /// Invalidate the cache when replacing the framebuffer or image store.
    pub fn render(c: *Cache, renderer: *@import("cpu.zig").Renderer, dl: *const paint.DisplayList, target: *@import("cpu.zig").Image, scale: f32) ![4]u32 {
        const w = target.w;
        const h = target.h;
        var foreground = dl.*;
        const info = try c.split(renderer, &foreground, w, h, scale);
        if (info == null) c.dropUnderlay();
        const base = if (c.underlay) |*img| img else null;
        const damage = c.region(&foreground, scale, renderer);
        c.valid = false;
        var dirty: [4]u32 = .{ 0, 0, 0, 0 };
        if (damage) |area| {
            const b = area.intersect(.{ .w = @floatFromInt(w), .h = @floatFromInt(h) });
            if (!b.isEmpty()) {
                const x: u32 = @intFromFloat(@floor(b.x));
                const y: u32 = @intFromFloat(@floor(b.y));
                const width = @min(w, @as(u32, @intFromFloat(@ceil(b.right())))) - x;
                const height = @min(h, @as(u32, @intFromFloat(@ceil(b.bottom())))) - y;
                try renderer.renderOver(&foreground, target, scale, x, y, width, height, base);
                dirty = .{ x, y, width, height };
            }
        } else {
            try renderer.renderOver(&foreground, target, scale, 0, 0, w, h, base);
            dirty = .{ 0, 0, w, h };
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
                area = area.unite(a.visible(prev.?, renderer) orelse return null);
                prev = a.next() catch return null;
            }
            if (drop_new) {
                area = area.unite(b.visible(now.?, renderer) orelse return null);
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
