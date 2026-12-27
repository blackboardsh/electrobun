//! Optional window persistence. Import this file as a separate Zig module
//! with the same named "electrobun" dependency as the application.
//! The application chooses stable labels, storage and when to save.
//!
//! Seed State with a normal window frame. Observe settled changes, skipping
//! transition frames. At launch, decode for the expected label and restore
//! against one Core.getAllDisplays snapshot. Apply the normal frame first,
//! then maximize if requested. Keep app defaults if storage is invalid or
//! the desktop is unavailable. No monitor ID or native handle is persisted.

const std = @import("std");
const sdk = @import("electrobun");

pub const Mode = enum { normal, maximized, minimized, fullscreen };
pub const Placement = struct { frame: sdk.Rect, maximized: bool };

pub const State = struct {
    /// Borrowed from init or decode. Keep the application's label alive.
    label: []const u8,
    normal_bounds: sdk.Rect,
    maximized: bool,

    pub fn init(label: []const u8, normal_bounds: sdk.Rect) !State {
        if (label.len == 0 or label.len > 256 or
            std.mem.indexOfScalar(u8, label, 0) != null or !std.unicode.utf8ValidateSlice(label))
            return error.InvalidLabel;
        if (!valid(normal_bounds)) return error.InvalidBounds;
        return .{ .label = label, .normal_bounds = normal_bounds, .maximized = false };
    }

    /// A maximized frame is never the next normal frame. Minimize and
    /// fullscreen preserve both the previous normal frame and maximize flag.
    pub fn observe(self: *State, mode: Mode, frame: sdk.Rect) !void {
        switch (mode) {
            .normal => {
                if (!valid(frame)) return error.InvalidBounds;
                self.normal_bounds = frame;
                self.maximized = false;
            },
            .maximized => self.maximized = true,
            .minimized, .fullscreen => {},
        }
    }

    /// Caller owns the returned JSON bytes.
    pub fn encode(self: State, allocator: std.mem.Allocator) ![]u8 {
        _ = try init(self.label, self.normal_bounds);
        return std.json.Stringify.valueAlloc(allocator, .{
            .schemaVersion = @as(u32, 1),
            .label = self.label,
            .normalBounds = self.normal_bounds,
            .maximized = self.maximized,
        }, .{});
    }

    pub fn decode(allocator: std.mem.Allocator, label: []const u8, bytes: []const u8) !State {
        if (bytes.len > 4096) return error.InvalidWindowState;
        // sdk.Rect has defaults for new windows. Persisted rectangles must
        // supply every field so truncated data cannot create a new frame.
        const Record = struct {
            schemaVersion: u32,
            label: std.json.Value,
            normalBounds: struct { x: f64, y: f64, width: f64, height: f64 },
            maximized: bool,
        };
        const json = try std.json.parseFromSlice(Record, allocator, bytes, .{ .ignore_unknown_fields = true });
        defer json.deinit();
        const record = json.value;
        if (record.schemaVersion != 1) return error.UnsupportedWindowState;
        if (record.label != .string or !std.mem.eql(u8, label, record.label.string)) return error.LabelMismatch;
        const r = record.normalBounds;
        var state = try init(label, .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height });
        state.maximized = record.maximized;
        return state;
    }

    /// Use Core's logical overlap and nearest-monitor policy. No scale
    /// multiplication is needed when a display's backing scale changes.
    pub fn restore(self: State, core: *sdk.Core, displays: []const sdk.Display) !Placement {
        const index = try core.bestDisplay(displays, self.normal_bounds);
        return self.fit(displays[index].workArea);
    }

    /// Pure placement for an already selected display. Keep the entire
    /// frame in its current work area, including title bar and controls.
    pub fn fit(self: State, area: sdk.Rect) !Placement {
        if (!valid(self.normal_bounds) or !valid(area)) return error.InvalidBounds;
        const saved = self.normal_bounds;
        const w = @min(saved.width, area.width);
        const h = @min(saved.height, area.height);
        return .{
            .frame = .{
                .x = std.math.clamp(saved.x, area.x, area.x + (area.width - w)),
                .y = std.math.clamp(saved.y, area.y, area.y + (area.height - h)),
                .width = w,
                .height = h,
            },
            .maximized = self.maximized,
        };
    }
};

fn valid(r: sdk.Rect) bool {
    return std.math.isFinite(r.x) and std.math.isFinite(r.y) and
        r.width >= 1 and r.height >= 1 and
        std.math.isFinite(r.x + r.width) and std.math.isFinite(r.y + r.height);
}

const t = std.testing;
const normal: sdk.Rect = .{ .x = -1010.5, .y = -120, .width = 900, .height = 600 };

test "maximized, minimized and fullscreen frames cannot overwrite normal bounds" {
    var state = try State.init("editor/雪", normal);
    try state.observe(.maximized, .{ .width = 1920, .height = 1080 });
    try state.observe(.minimized, .{ .width = 0 });
    try state.observe(.fullscreen, .{ .height = 1440 });
    const bytes = try state.encode(t.allocator);
    defer t.allocator.free(bytes);
    try t.expectError(error.LabelMismatch, State.decode(t.allocator, "editor/2", bytes));
    var restored = try State.decode(t.allocator, "editor/雪", bytes);
    try t.expect(restored.maximized);
    try t.expectEqual(normal, restored.normal_bounds);
    try t.expectError(error.InvalidBounds, restored.observe(.normal, .{ .x = std.math.nan(f64) }));
    try t.expect(restored.maximized);
    try restored.observe(.normal, .{ .width = 450 });
    try t.expect(!restored.maximized);
    try t.expectEqual(450, restored.normal_bounds.width);
}

test "version and complete bounds are required" {
    const v2 =
        \\{"schemaVersion":2,"label":"a","normalBounds":{"x":0,"y":0,"width":1,"height":1},"maximized":false}
    ;
    try t.expectError(error.UnsupportedWindowState, State.decode(t.allocator, "a", v2));
    try t.expectError(error.MissingField, State.decode(t.allocator, "a",
        \\{"schemaVersion":1,"label":"a","normalBounds":{"x":0,"y":0},"maximized":false}
    ));
    try t.expectError(error.InvalidLabel, State.init("", normal));
    try t.expectError(error.InvalidBounds, State.init("a", .{ .height = -1 }));
}

test "logical placement preserves fractions, shifts controls and shrinks to remaining work area" {
    var state = try State.init("a", normal);
    const original = try state.fit(.{ .x = -1440, .y = -340, .width = 1440, .height = 900 });
    try t.expectEqual(normal, original.frame);
    state.maximized = true;
    const moved = try state.fit(.{ .x = 0, .y = 32, .width = 800, .height = 500 });
    try t.expectEqual(sdk.Rect{ .x = 0, .y = 32, .width = 800, .height = 500 }, moved.frame);
    try t.expect(moved.maximized);
    const shifted = try state.fit(.{ .x = -1440, .y = -320, .width = 1200, .height = 700 });
    try t.expectEqual(@as(f64, -1140), shifted.frame.x);
    try t.expectEqual(@as(f64, -220), shifted.frame.y);
    try t.expectError(error.InvalidBounds, state.fit(.{ .width = 0 }));
}
