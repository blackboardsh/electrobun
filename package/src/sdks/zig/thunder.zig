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

/// Retained geometry stores xyz/rgb/normal/uv interleaved, then u32 indices.
/// All slices borrow guest memory only until the synchronous host copy.
pub const UploadData = struct {
    data: []const u8,
    indices: []const u32,
    width: u32 = 0,
    height: u32 = 0,

    pub fn fromWasm(memory: []const u8, kind: i32, ptr: i32, n: i32, ip: i32, m: i32) !UploadData {
        if (n <= 0 or m <= 0) return error.InvalidSize;
        const x: u32 = @intCast(n);
        const y: u32 = @intCast(m);
        if (kind == -1) {
            if (x > 2048 or y > 2048) return error.InvalidSize;
            return .{ .data = try range(memory, ptr, x * y * 4), .indices = &.{}, .width = x, .height = y };
        }
        if (kind != 0 or x > 65536 or y > 393216 or y % 3 != 0) return error.InvalidSize;
        const data = try words(f32, memory, ptr, x * 11);
        for (data) |v| if (!std.math.isFinite(v)) return error.InvalidVertex;
        const indices = try words(u32, memory, ip, y);
        for (indices) |index| if (index >= x) return error.InvalidIndex;
        return .{ .data = std.mem.sliceAsBytes(data), .indices = indices };
    }
};

fn range(memory: []const u8, ptr: i32, len: usize) ![]const u8 {
    if (ptr < 0) return error.InvalidOffset;
    const start: usize = @intCast(ptr);
    if (start > memory.len or len > memory.len - start) return error.OutOfBounds;
    return memory[start..][0..len];
}

fn words(comptime T: type, memory: []const u8, ptr: i32, count: usize) ![]const T {
    const data = try range(memory, ptr, count * @sizeOf(T));
    if (ptr & 3 != 0 or @intFromPtr(data.ptr) % @alignOf(T) != 0) return error.InvalidOffset;
    return @alignCast(std.mem.bytesAsSlice(T, data));
}

pub fn drawsFromWasm(memory: []const u8, ptr: i32, n: i32) ![]const f32 {
    if (n < 0 or n > 1024) return error.InvalidDrawCount;
    const data = try words(f32, memory, ptr, @as(usize, @intCast(n)) * 48);
    for (data) |v| if (!std.math.isFinite(v)) return error.InvalidTransform;
    return data;
}

test "Thunder retained resources and transforms validate guest memory before upload" {
    var a = std.mem.zeroes([48]u32);
    const m = std.mem.asBytes(&a);
    const mesh = try UploadData.fromWasm(m, 0, 0, 3, 132, 3);
    try std.testing.expectEqual(3, mesh.indices.len);
    a[34] = 3;
    try std.testing.expectError(error.InvalidIndex, UploadData.fromWasm(m, 0, 0, 3, 132, 3));
    try std.testing.expectError(error.InvalidOffset, UploadData.fromWasm(m, 0, 1, 3, 132, 3));
    try std.testing.expectError(error.OutOfBounds, UploadData.fromWasm(m, -1, 1, 8, 0, 6));
    try std.testing.expectError(error.InvalidSize, UploadData.fromWasm(m, -1, 0, 999999, 0, 999999));
    try std.testing.expectError(error.InvalidDrawCount, drawsFromWasm(m, 0, 1025));
    a[47] = @bitCast(std.math.nan(f32));
    try std.testing.expectError(error.InvalidTransform, drawsFromWasm(m, 0, 1));
}
