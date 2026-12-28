//! Nonblocking readiness pipe for Unix consumers. Send one byte per edge.
//! Never let an idle reader or a full pipe block its producer under a lock.
const std = @import("std");
const c = std.c;

pub fn configure(fd: c_int) !void {
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.ConfigureFailed;
    const flags = c.fcntl(fd, c.F.GETFL);
    const nonblocking: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblocking) < 0) return error.ConfigureFailed;
}

pub fn create() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (@import("builtin").os.tag == .linux) {
        if (c.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.WakeupFailed;
    } else {
        if (c.pipe(&fds) != 0) return error.WakeupFailed;
        errdefer for (fds) |fd| {
            _ = c.close(fd);
        };
        for (fds) |fd| try configure(fd);
    }
    return fds;
}

// A full pipe is already readable. A signal that interrupted the write
// must not strand a queue that might never receive another message.
pub fn notify(fd: c_int) bool {
    while (true) {
        const n = c.write(fd, "\x01", 1);
        if (n == 1) return true;
        switch (std.posix.errno(n)) {
            .INTR => continue,
            .AGAIN => return true,
            else => return false,
        }
    }
}

test "wake pipe is nonblocking at both ends, close-on-exec and reusable after a read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const fds = try create();
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    for (fds) |fd| {
        const descriptor = c.fcntl(fd, c.F.GETFD);
        try t.expect(descriptor >= 0 and descriptor & c.FD_CLOEXEC != 0);
        const flags = c.fcntl(fd, c.F.GETFL);
        const nonblocking: c_int = @bitCast(c.O{ .NONBLOCK = true });
        try t.expect(flags >= 0 and flags & nonblocking != 0);
    }
    var result: [2]u8 = undefined;
    for (0..2) |_| {
        try t.expectEqual(c.E.AGAIN, std.posix.errno(c.read(fds[0], &result, result.len)));
        try t.expect(notify(fds[1]));
        try t.expectEqual(1, c.read(fds[0], &result, result.len));
        try t.expectEqual(1, result[0]);
    }
    try t.expectError(error.ConfigureFailed, configure(-1));
}
