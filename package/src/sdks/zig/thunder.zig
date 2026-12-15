//! Thunder v1 triangle stream. Positions are homogeneous clip coordinates.
//! The host consumes a frame synchronously and owns any GPU-side copies.
const std = @import("std");

pub const Vertex = extern struct {
    position: [4]f32,
    color: [3]f32,
};
comptime {
    if (@sizeOf(Vertex) != 28 or @offsetOf(Vertex, "color") != 16) @compileError("Thunder vertex layout mismatch");
}
pub const max_vertices = 49152;
pub const Upload = *const fn ([*]const Vertex, u32) callconv(.c) bool;

pub const Frame = struct {
    vertices: []const Vertex,

    /// The returned slice borrows Wasm memory only until the next guest call.
    pub fn fromWasm(memory: []const u8, offset: i32, count: i32) !Frame {
        if (count < 0 or count > max_vertices or @rem(count, 3) != 0) return error.InvalidTriangleList;
        if (offset < 0 or offset & 3 != 0) return error.InvalidOffset;
        const start: usize = @intCast(offset);
        const len = @as(usize, @intCast(count)) * @sizeOf(Vertex);
        if (start > memory.len or len > memory.len - start) return error.OutOfBounds;
        const data = memory[start..][0..len];
        if (@intFromPtr(data.ptr) % @alignOf(Vertex) != 0) return error.InvalidOffset;
        const vertices: []const Vertex = @alignCast(std.mem.bytesAsSlice(Vertex, data));
        for (vertices) |vertex| {
            for (vertex.position) |v| if (!std.math.isFinite(v)) return error.InvalidVertex;
            for (vertex.color) |v| if (!std.math.isFinite(v)) return error.InvalidVertex;
        }
        return .{ .vertices = vertices };
    }

    pub fn submit(self: Frame, upload: Upload) !void {
        if (self.vertices.len > max_vertices or self.vertices.len % 3 != 0) return error.InvalidTriangleList;
        if (!upload(self.vertices.ptr, @intCast(self.vertices.len))) return error.UploadFailed;
    }
};

test "Thunder validates the complete Wasm range and triangle layout" {
    var data = std.mem.zeroes([3]Vertex);
    const memory = std.mem.asBytes(&data);
    const frame = try Frame.fromWasm(memory, 0, 3);
    try std.testing.expectEqual(3, frame.vertices.len);
    try std.testing.expectError(error.InvalidTriangleList, Frame.fromWasm(memory, 0, 2));
    try std.testing.expectError(error.InvalidTriangleList, Frame.fromWasm(memory, 0, max_vertices + 3));
    try std.testing.expectError(error.InvalidOffset, Frame.fromWasm(memory, 1, 3));
    try std.testing.expectError(error.OutOfBounds, Frame.fromWasm(memory, 4, 3));
    data[2].color[2] = std.math.nan(f32);
    try std.testing.expectError(error.InvalidVertex, Frame.fromWasm(memory, 0, 3));
}
