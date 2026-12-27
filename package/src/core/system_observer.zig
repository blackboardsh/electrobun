//! Appearance and power share the same process-wide, UI-thread observer
//! lifetime. Registration is serialized by the owner. Delivery may reenter.
const std = @import("std");
const Status = @import("api.zig").Status;

pub fn status(raw: u32) Status {
    return switch (raw) {
        0 => .ok,
        1 => .unavailable,
        2 => .denied,
        5 => .invalid_argument,
        6 => .invalid_handle,
        8 => .would_block,
        9 => .closed,
        else => .failed,
    };
}

pub fn Observer(comptime Handler: type, comptime State: type) type {
    return struct {
        const Self = @This();
        pub const Setter = *const fn (?Handler) callconv(.c) u32;

        callback: std.atomic.Value(?Handler) = .init(null),
        // Owned by the native UI thread until synchronous detach returns.
        state: State = .{},

        pub fn active(self: *const Self) bool {
            return self.callback.load(.acquire) != null;
        }

        /// Replacing a handler preserves the baseline. Never hold a lock
        /// across synchronous UI dispatch or user callbacks.
        pub fn set(self: *Self, native: Setter, handler: ?Handler, receive: Handler) Status {
            if (handler == null) {
                if (!self.active()) return .ok;
                const result = status(native(null));
                if (result == .ok) {
                    self.callback.store(null, .release);
                    self.state = .{};
                }
                return result;
            }
            if (self.callback.swap(handler, .acq_rel) != null) return .ok;
            const result = status(native(receive));
            if (result != .ok) self.callback.store(null, .release);
            return result;
        }
    };
}
