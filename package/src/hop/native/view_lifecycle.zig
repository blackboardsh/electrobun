// Native lifecycle records never travel through the page/legacy event bridge.
// A single queued job covers bursts from all producer threads. Only that
// event-loop turn touches the Spark views or invokes a guest callback.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");

pub fn Delivery(comptime drain: *const fn (?*anyopaque) callconv(.c) void) type {
    return struct {
        var pending = std.atomic.Value(bool).init(false);
        pub var enabled = false;

        pub fn subscribe(core: *eb.Core) bool {
            if (!enabled) {
                core.setWebviewLifecycleWakeHandler(wake) catch return false;
                enabled = true;
            }
            return true;
        }

        pub fn wake(_: u32) callconv(.c) void {
            if (pending.swap(true, .acq_rel)) return;
            if (!loop.tryPost(0, null, drain)) pending.store(false, .release);
        }

        pub fn begin() void {
            pending.store(false, .release);
        }
    };
}

// Borrowed only for the duration of the exported callback. Explicitly project
// fields instead of forwarding Core JSON (which contains the native view ID).
pub fn field(record: eb.WebviewLifecycleEvent, index: i32, out: []u8) i32 {
    const text = switch (index) {
        0 => @tagName(record.phase),
        1 => record.url,
        2 => return decimal(record.sequence, out),
        3 => return decimal(record.navigationId, out),
        4 => return decimal(record.documentEpoch, out),
        5 => return decimal(record.code, out),
        6 => record.reason,
        else => return 0,
    };
    if (text.len > out.len) return 0;
    @memcpy(out[0..text.len], text);
    return @intCast(text.len);
}

fn decimal(value: anytype, out: []u8) i32 {
    const text = std.fmt.bufPrint(out, "{d}", .{value}) catch return 0;
    return @intCast(text.len);
}
