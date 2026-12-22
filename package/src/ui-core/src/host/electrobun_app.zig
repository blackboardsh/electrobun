//! Zig apps in Electrobun windows: mount a comptime app (state struct with
//! Signal/List fields, methods as handlers, `template` and optional `style`)
//! into an Electrobun WGPU view, in-process.
//!
//!   var state = App{};
//!   const ui = try electrobun_ui.electrobun.mountApp(App, &state, .{
//!       .view = try core.getWGPUViewPointer(view_id),
//!       .dawn_path = dawn_path,
//!   });
//!
//! Handlers and event listeners run on the main thread with the UI locked.
//! Mutate state from any other thread inside `ui.lock()` / `ui.unlock()`;
//! unlocking schedules a frame.
const std = @import("std");
const capi = @import("../capi.zig");
const app = @import("../app.zig");
const ui_mod = @import("../ui.zig");
const host = @import("electrobun.zig");

pub const MountOptions = struct {
    /// the WGPU view's native pointer (AbstractView*), e.g. Core.getWGPUViewPointer
    view: *anyopaque,
    /// path to libwebgpu_dawn; null uses the platform default search
    dawn_path: ?[:0]const u8 = null,
    /// add the built-in eb-* component stylesheet
    components: bool = false,
    /// extra stylesheets, applied after `T.style`
    css: []const []const u8 = &.{},
    /// force the color scheme (null follows the system)
    dark: ?bool = null,
    /// the window or view is alpha-composited: with no html/body background
    /// the canvas stays transparent instead of white
    transparent: bool = false,
};

pub const Error = error{ CreateFailed, AttachFailed, MountFailed };

pub fn Mounted(comptime T: type) type {
    return struct {
        const Self = @This();
        id: u32,
        inner: *app.Mounted(T),

        /// Take the UI lock before touching state from a non-main thread.
        pub fn lock(_: Self) void {
            capi.lock();
        }

        /// Release the lock; schedules a frame if anything changed.
        pub fn unlock(_: Self) void {
            capi.unlock();
        }

        /// Opt in to host-driven caret blinking. Call under the lock on each
        /// event loop tick, even while idle. Animations keep their frame clock.
        pub fn pollCaret(self: Self) void {
            host.pollCaret(self.id);
        }

        pub fn ui(self: Self) *ui_mod.Ui {
            return self.inner.ui;
        }

        pub fn setDark(self: Self, dark: bool) void {
            capi.lock();
            defer capi.unlock();
            self.inner.ui.setColorScheme(dark);
            self.inner.ui.doc.markAllStyleDirty();
        }

        pub fn destroy(self: Self) void {
            host.ebui_detach_view(self.id);
            capi.lock();
            self.inner.destroy();
            capi.unlock();
            capi.ebui_destroy(self.id);
        }
    };
}

/// Create a UI instance, attach it to `opts.view`, and mount `state`.
pub fn mountApp(comptime T: type, state: *T, opts: MountOptions) Error!Mounted(T) {
    return mountAppWithPresenter(T, state, opts, null);
}

/// Supply a presenter for this document without changing the app model or its
/// lifetime. Attach runs outside the UI lock. On success the presenter must
/// register with host.attachPresenter, so detach and destroy stay paired.
pub fn mountAppWithPresenter(comptime T: type, state: *T, opts: MountOptions, comptime attach: ?*const fn (u32, *anyopaque) bool) Error!Mounted(T) {
    if (attach != null and opts.dawn_path != null) return error.AttachFailed;
    const id = capi.ebui_create();
    if (id == 0) return error.CreateFailed;
    errdefer capi.ebui_destroy(id);
    // before attaching: the host picks how to present from it at the first frame
    if (opts.transparent) capi.ebui_set_transparent(id, true);
    const attached = if (attach) |mount|
        mount(id, opts.view)
    else
        host.ebui_attach_wgpu_view(id, opts.view, if (opts.dawn_path) |p| p.ptr else null);
    if (!attached) return error.AttachFailed;
    errdefer host.ebui_detach_view(id);

    capi.lock();
    defer capi.unlock();
    const ui = capi.engine(id) orelse return error.CreateFailed;
    if (opts.components) _ = ui.doc.addStylesheet(ui_mod.Ui.components_css) catch return error.MountFailed;
    if (opts.dark) |d| ui.setColorScheme(d);
    const inner = app.mount(T, ui, state) catch return error.MountFailed;
    errdefer inner.destroy();
    // app stylesheets come after the component sheet and T.style
    for (opts.css) |css| _ = ui.doc.addStylesheet(css) catch return error.MountFailed;
    return .{ .id = id, .inner = inner };
}

test "mountApp type-checks for a comptime app" {
    const Counter = struct {
        count: app.Signal(i64) = .init(0),
        pub fn inc(self: *@This()) void {
            self.count.set(self.count.peek() + 1);
        }
        pub const template = "<button onclick={inc}>{count}</button>";
    };
    // compile-only: attaching needs a live Electrobun WGPU view
    if (false) {
        var s = Counter{};
        const m = try mountApp(Counter, &s, .{ .view = undefined });
        m.lock();
        m.unlock();
        m.setDark(true);
        m.destroy();
    }
}

test "typed presenter receives the app document and failed attachment destroys it" {
    const Counter = struct {
        count: app.Signal(i64) = .init(0),
        pub const template = "<button class='eb-btn'>{count}</button>";

        var observed: u32 = 0;
        var accept: bool = false;
        var native_view: u8 = 0;
        fn attach(id: u32, view: *anyopaque) bool {
            capi.lock();
            defer capi.unlock();
            if (view != @as(*anyopaque, &native_view) or capi.engine(id) == null) return false;
            observed = id;
            return accept;
        }
        fn alive() bool {
            capi.lock();
            defer capi.unlock();
            return capi.engine(observed) != null;
        }
    };
    var state = Counter{};
    const options: MountOptions = .{ .view = &Counter.native_view, .components = true, .dark = true };
    try std.testing.expectError(error.AttachFailed, mountAppWithPresenter(Counter, &state, .{
        .view = &Counter.native_view,
        .dawn_path = "unused",
    }, Counter.attach));
    try std.testing.expectEqual(@as(u32, 0), Counter.observed);
    try std.testing.expectError(error.AttachFailed, mountAppWithPresenter(Counter, &state, options, Counter.attach));
    try std.testing.expect(Counter.observed != 0 and !Counter.alive());
    Counter.accept = true;
    {
        const m = try mountAppWithPresenter(Counter, &state, options, Counter.attach);
        defer m.destroy();
        try std.testing.expectEqual(Counter.observed, m.id);
        m.lock();
        defer m.unlock();
        try std.testing.expect(m.ui() == capi.engine(m.id).?);
        state.count.set(3);
        try std.testing.expectEqual(@as(i64, 3), state.count.peek());
    }
    try std.testing.expect(!Counter.alive());
}
