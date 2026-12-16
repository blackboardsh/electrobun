// A headless contract test for the actual Hello Spark module. Validate every
// command, including both names of each menu item and the numeric signals.
const std = @import("std");
const Kind = enum { window, tray, menu, checkbox, signal };
fn matches(mem: []const u8, offset: u32, ascii: []const u8) bool {
    const p: usize = offset;
    if (p < 4 or p > mem.len) return false;
    const len = std.mem.readInt(u32, mem[p - 4 ..][0..4], .little);
    if (len != ascii.len * 2 or len > mem.len - p) return false;
    for (ascii, 0..) |ch, i| if (mem[p + i * 2] != ch or mem[p + i * 2 + 1] != 0) return false;
    return true;
}
pub const Host = struct {
    failed: bool = false,
    commands: usize = 0,
    pub fn record(self: *Host, m: []const u8, kind: Kind, p: u32, h: u32, v: f64) void {
        const ok = switch (self.commands) {
            0 => kind == .window and matches(m, p, "Hello Spark"),
            1 => kind == .tray and matches(m, p, "Show Hello Spark"),
            2, 7 => kind == .checkbox and matches(m, p, "Dark Mode") and matches(m, h, "toggleDark") and v == @as(f64, if (self.commands == 2) 0 else 1),
            3, 8 => kind == .signal and matches(m, p, "dark") and v == @as(f64, if (self.commands == 3) 0 else 1),
            4 => kind == .menu and matches(m, p, "Reset Counter") and matches(m, h, "reset"),
            5, 9 => kind == .signal and matches(m, p, "count") and v == 0,
            6 => kind == .signal and matches(m, p, "count") and v == 1,
            else => kind == .signal and matches(m, p, "count") and v == @as(f64, @floatFromInt(self.commands - 9)),
        };
        if (!ok) self.failed = true;
        self.commands += 1;
    }
    pub fn bench(self: *Host, r: anytype, io: std.Io, t0: std.Io.Timestamp, compute: bool) !void {
        try r.event("start");
        const t1 = std.Io.Clock.awake.now(io);
        if (self.commands != 6 or self.failed) return error.InvalidStart;
        try r.event("bump");
        try r.event("toggleDark");
        try r.event("reset");
        if (self.commands != 10 or self.failed) return error.InvalidEvent;
        const t2 = std.Io.Clock.awake.now(io);
        const n = 50000;
        for (0..n) |_| try r.event("bump");
        const t3 = std.Io.Clock.awake.now(io);
        if (self.commands != 10 + n or self.failed) return error.SignalMismatch;
        var work_ns: i96 = 0;
        if (compute) {
            if (try r.work() != -408214969) return error.WrongResult;
            const t4 = std.Io.Clock.awake.now(io);
            for (0..3) |_| if (try r.work() != -408214969) return error.WrongResult;
            work_ns = @divTrunc(t4.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 3);
        }
        std.debug.print("start_ns={d} event_ns={d} work_ns={d}\n", .{ t0.durationTo(t1).toNanoseconds(), @divTrunc(t2.durationTo(t3).toNanoseconds(), n), work_ns });
    }
};
