//! Overlay scrollbar geometry shared by painting and pointer handling. The
//! hit target reserves the whole track even for a thin, inset thumb.
const std = @import("std");
const geom = @import("geom.zig");
const Edges = geom.Edges;
const Rect = geom.Rect;
const Color = geom.Color;

pub const Axis = enum { none, vertical, horizontal };
pub const Theme = struct {
    width: f32 = 8,
    height: f32 = 8,
    track: Color = .{},
    thumb: Color = Color.rgba(0, 0, 0, 90),
    radius: f32 = 3,
    inset: Edges = Edges.all(1),
};

pub const Geometry = struct {
    axis: Axis,
    track: Rect,
    thumb: Rect,
    max_scroll: f32,

    fn start(g: Geometry) f32 {
        return if (g.axis == .vertical) g.track.y else g.track.x;
    }
    fn extent(g: Geometry) f32 {
        return if (g.axis == .vertical) g.track.h else g.track.w;
    }
    fn size(g: Geometry) f32 {
        return if (g.axis == .vertical) g.thumb.h else g.thumb.w;
    }
    pub fn grab(g: Geometry, point: f32) ?f32 {
        const offset = point - if (g.axis == .vertical) g.thumb.y else g.thumb.x;
        if (offset < 0 or offset >= g.size()) return null;
        return offset / g.size();
    }
    pub fn scrollFor(g: Geometry, point: f32, grabbed: f32) f32 {
        const travel = g.extent() - g.size();
        if (travel <= 0) return 0;
        const delta = point - g.start() - grabbed * g.size();
        return std.math.clamp(delta / travel, 0, 1) * g.max_scroll;
    }
};

pub fn geometry(axis: Axis, track: Rect, viewport: f32, content: f32, offset: f32) ?Geometry {
    const vertical = axis == .vertical;
    if (axis == .none or track.h <= 0 or track.w <= 0 or viewport <= 0 or content <= viewport + 0.5) return null;
    const length = if (vertical) track.h else track.w;
    const size = @max(@min(20, length * 0.5), length * viewport / content);
    const distance = (length - size) * std.math.clamp(offset / (content - viewport), 0, 1);
    var thumb = track;
    if (vertical) {
        thumb.y += distance;
        thumb.h = size;
    } else {
        thumb.x += distance;
        thumb.w = size;
    }
    return .{ .axis = axis, .track = track, .thumb = thumb, .max_scroll = content - viewport };
}
