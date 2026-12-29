const events = @import("../events.zig");

/// Optional native accelerator layer, invoked synchronously on the host
/// thread under the UI lock. No borrowed text may survive the callback.
pub const NativeInput = struct {
    pub const Event = union(enum) {
        key: struct { key: []const u8, mods: events.Modifiers, down: bool, named: bool },
        wheel: struct { x: f32, y: f32, dx: f32, dy: f32 },
        text: []const u8,
        paste: []const u8,
    };
    pub const Result = enum { pass, handled, allow_text, request_paste };

    context: *anyopaque,
    send: *const fn (*anyopaque, Event) Result,
    /// Native drag destination, in logical view coordinates. An empty path
    /// probes acceptance. Borrowed UTF-8 paths are delivered only on drop.
    file_drop: ?*const fn (*anyopaque, f32, f32, []const u8) bool = null,
};
