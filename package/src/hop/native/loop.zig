// Always post to the native event loop. Layout watches fire under the UI lock.
const builtin = @import("builtin");
const Work = *const fn (?*anyopaque) callconv(.c) void;
extern var _dispatch_main_q: opaque {};
extern fn dispatch_async_f(*anyopaque, ?*anyopaque, Work) void;
extern fn dispatch_time(u64, i64) u64;
extern fn dispatch_after_f(u64, *anyopaque, ?*anyopaque, Work) void;
extern fn hopSchedule(u32, ?*anyopaque, Work) bool;

extern fn hopCanPostFromWorker() bool;

// Standalone Zig tests have no platform dispatcher.
pub var test_worker_posts = true;

pub fn canPostFromWorker() bool {
    if (builtin.is_test) return test_worker_posts;
    return builtin.os.tag != .windows or hopCanPostFromWorker();
}

pub fn post(ms: u32, ctx: ?*anyopaque, work: Work) void {
    if (!tryPost(ms, ctx, work)) @panic("Hop event loop unavailable");
}

pub fn tryPost(ms: u32, ctx: ?*anyopaque, work: Work) bool {
    // Standalone Zig tests run without the desktop host. Rejected operations
    // must never queue work. Kitchen exercises real dispatch on each OS.
    if (builtin.is_test) @panic("Unexpected desktop dispatch in a standalone Spark test");
    if (builtin.os.tag == .macos) {
        if (ms == 0) dispatch_async_f(&_dispatch_main_q, ctx, work) else dispatch_after_f(dispatch_time(0, @as(i64, ms) * 1000000), &_dispatch_main_q, ctx, work);
        return true;
    }
    return hopSchedule(ms, ctx, work);
}
