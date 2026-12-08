//! Final process boundary for disposable Windows update helpers. Call only
//! after the operation's scoped cleanup has returned: workers must be joined,
//! files synced/closed, and lifecycle locks released before reaching here.
//!
//! Returning from main additionally joins std.start's global Threaded pool.
//! That optional runtime teardown can stall after a completed operation; the
//! OS can reclaim the remaining process-wide runtime state when we exit.
const std = @import("std");

pub fn finish(code: u8) noreturn {
    std.process.exit(code);
}

pub fn finishResult(result: anyerror!void) noreturn {
    result catch |err| {
        // Match std.start's error status and diagnostics without re-entering
        // its global I/O teardown after operation-owned cleanup has finished.
        std.log.err("{t}", .{err});
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        finish(1);
    };
    finish(0);
}
