// Dispatch modal native work outside guest calls. Platform callbacks copy
// their payload before returning and re-enter the guest on the event thread.
const std = @import("std");
const loop = @import("loop.zig");
const eb = @import("electrobun");
const storage = @import("storage.zig");
const a = std.heap.c_allocator;

pub fn Desktop(comptime Caller: type, comptime Host: type) type {
    return struct {
        const core = Host.backend;
        var ready_action: ?[]u8 = null;
        var reopen_action: ?[]u8 = null;
        var url_action: ?[]u8 = null;
        var last_path: []const u8 = "";
        var last_url: []const u8 = "";
        var ready = false;

        // Share one native wakeup. In particular, Win32's scheduler also
        // handles frame, menu, network and window work on this same thread.
        const Timer = struct { id: i32, action: []u8, due: i64, period: i32 };
        var timers: [64]?Timer = @splat(null);
        var next_id: i32 = 0;
        var ticking = false;

        fn now() i64 {
            return std.Io.Clock.awake.now(eb.defaultIo()).toMilliseconds();
        }

        pub fn scheduleTimer(c: *Caller, ptr: i32, delay: i32, repeat: i32) i32 {
            if (delay < 0) return 0;
            for (&timers) |*slot| {
                if (slot.* != null) continue;
                const action = Host.read(c, ptr) catch return 0;
                if (action.len == 0 or action.len > 256) {
                    a.free(action);
                    return 0;
                }
                next_id = if (next_id == std.math.maxInt(i32)) 1 else next_id + 1;
                const interval = @max(delay, 10);
                slot.* = .{ .id = next_id, .action = action, .due = now() + interval, .period = if (repeat != 0) interval else 0 };
                if (!ticking) {
                    ticking = true;
                    loop.post(10, null, tick);
                }
                return next_id;
            }
            return 0;
        }

        pub fn cancelTimer(_: *Caller, id: i32) void {
            for (&timers) |*slot| {
                const item = slot.* orelse continue;
                if (item.id != id) continue;
                a.free(item.action);
                slot.* = null;
                return;
            }
        }

        fn tick(_: ?*anyopaque) callconv(.c) void {
            const time = now();
            if (ready) {
                for (&timers) |*slot| {
                    const item = slot.* orelse continue;
                    if (item.due > time) continue;
                    // A callback may cancel itself or replace another timer.
                    var name: [256]u8 = undefined;
                    @memcpy(name[0..item.action.len], item.action);
                    if (item.period == 0) {
                        slot.* = null;
                        a.free(item.action);
                    } else slot.*.?.due = time + item.period;
                    Host.dispatch(name[0..item.action.len], null);
                }
            }
            ticking = false;
            var delay: i64 = 50;
            for (timers) |entry| {
                const item = entry orelse continue;
                ticking = true;
                delay = @min(delay, item.due - time);
            }
            if (ticking) loop.post(@intCast(@max(10, delay)), null, tick);
        }

        fn replace(target: *?[]u8, c: *Caller, ptr: i32) void {
            const name = Host.read(c, ptr) catch return Host.invalid();
            if (target.*) |old| a.free(old);
            target.* = name;
        }
        pub fn onReady(c: *Caller, ptr: i32) void {
            if (!ready) replace(&ready_action, c, ptr);
        }
        pub fn didMount() void {
            ready = true;
            if (ready_action) |action| {
                ready_action = null;
                defer a.free(action);
                Host.dispatch(action, null);
            }
        }
        pub fn onReopen(c: *Caller, ptr: i32) void {
            replace(&reopen_action, c, ptr);
            core.setAppReopenHandler(reopen) catch Host.invalid();
        }
        pub fn onOpenURL(c: *Caller, ptr: i32) void {
            replace(&url_action, c, ptr);
            core.setURLOpenHandler(receiveURL) catch Host.invalid();
        }
        fn reopen() callconv(.c) void {
            loop.post(0, null, deliverReopen);
        }
        fn deliverReopen(_: ?*anyopaque) callconv(.c) void {
            if (reopen_action) |name| Host.dispatch(name, null);
        }
        fn receiveURL(url: [*:0]const u8) callconv(.c) void {
            postString(url, deliverURL);
        }
        fn deliverURL(ctx: ?*anyopaque) callconv(.c) void {
            const value: *[]u8 = @ptrCast(@alignCast(ctx.?));
            defer a.destroy(value);
            a.free(last_url);
            last_url = value.*;
            if (url_action) |name| Host.dispatch(name, null);
        }
        fn postString(ptr: [*:0]const u8, handler: *const fn (?*anyopaque) callconv(.c) void) void {
            const data = std.mem.span(ptr);
            if (data.len == 0 or data.len > 65536) return;
            const value = a.create([]u8) catch return;
            value.* = a.dupe(u8, data) catch {
                a.destroy(value);
                return;
            };
            loop.post(0, @ptrCast(value), handler);
        }
        fn menuAction(_: u32, action: [*:0]const u8) callconv(.c) void {
            postString(action, deliverAction);
        }
        fn deliverAction(ctx: ?*anyopaque) callconv(.c) void {
            const value: *[]u8 = @ptrCast(@alignCast(ctx.?));
            defer a.destroy(value);
            defer a.free(value.*);
            Host.dispatch(value.*, null);
        }

        const Request = struct {
            kind: enum { menu, context, message, file },
            args: [4]?[]u8 = @splat(null),

            fn dispose(self: *Request) void {
                for (self.args) |arg| if (arg) |s| a.free(s);
                a.destroy(self);
            }
            fn post(c: *Caller, kind: @FieldType(Request, "kind"), ptrs: []const i32) void {
                const self = a.create(Request) catch return Host.invalid();
                self.* = .{ .kind = kind };
                for (ptrs, 0..) |ptr, i| self.args[i] = Host.read(c, ptr) catch {
                    self.dispose();
                    return Host.invalid();
                };
                loop.post(0, self, perform);
            }
            fn perform(ctx: ?*anyopaque) callconv(.c) void {
                const self: *Request = @ptrCast(@alignCast(ctx.?));
                defer self.dispose();
                const first = self.args[0].?;
                switch (self.kind) {
                    .menu, .context => self.menu(first) catch |err| std.log.warn("Spark menu: {s}", .{@errorName(err)}),
                    .message => Host.dispatch(self.args[3].?, self.message() catch -1),
                    .file => {
                        const path = pick(self.args[1].?) catch "";
                        a.free(last_path);
                        last_path = path;
                        Host.dispatch(first, null);
                    },
                }
            }
            fn menu(self: *Request, json: []const u8) !void {
                const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
                defer parsed.deinit();
                if (!validMenu(parsed.value, 0)) return error.InvalidMenu;
                if (self.kind == .menu) return core.setApplicationMenuJson(json, menuAction);
                try core.showContextMenuJson(json, menuAction);
            }
            fn validMenu(value: std.json.Value, depth: u8) bool {
                if (depth > 8 or value != .array) return false;
                for (value.array.items) |item| {
                    if (item != .object) return false;
                    if (item.object.get("submenu")) |sub| if (!validMenu(sub, depth + 1)) return false;
                    for ([_][]const u8{ "type", "role", "label", "action", "accelerator" }) |key| {
                        if (item.object.get(key)) |v| if (v != .string) return false;
                    }
                    for ([_][]const u8{ "enabled", "hidden", "checked" }) |key| {
                        if (item.object.get(key)) |v| if (v != .bool) return false;
                    }
                }
                return true;
            }
            fn message(self: *Request) !i32 {
                var buttons: [8][]const u8 = undefined;
                var len: usize = 0;
                var it = std.mem.tokenizeScalar(u8, self.args[2].?, ',');
                while (it.next()) |label| {
                    if (len == buttons.len) return error.TooManyButtons;
                    buttons[len] = label;
                    len += 1;
                }
                return core.showMessageBox(.{
                    .title = self.args[0].?,
                    .message = self.args[1].?,
                    .buttons = if (len == 0) &.{"OK"} else buttons[0..len],
                });
            }
            fn pick(types: []const u8) ![]const u8 {
                const paths = try core.openFileDialogPaths(.{ .allowed_file_types = types, .can_choose_directory = false, .allows_multiple_selection = false });
                defer core.freeDialogPaths(paths);
                if (paths.len != 1 or paths[0].len == 0) return "";
                try storage.grant(paths[0], false);
                return a.dupe(u8, paths[0]);
            }
        };
        pub fn setApplicationMenu(c: *Caller, ptr: i32) void {
            Request.post(c, .menu, &.{ptr});
        }
        pub fn showContextMenu(c: *Caller, ptr: i32) void {
            Request.post(c, .context, &.{ptr});
        }
        pub fn showMessageBox(c: *Caller, title: i32, message: i32, buttons: i32, handler: i32) void {
            Request.post(c, .message, &.{ title, message, buttons, handler });
        }
        pub fn openFileDialog(c: *Caller, handler: i32, types: i32) void {
            Request.post(c, .file, &.{ handler, types });
        }

        fn write(c: *Caller, ptr: i32, cap: i32, data: []const u8) i32 {
            const out = Host.output(c, ptr, cap) orelse return 0;
            if (data.len > out.len) return 0;
            @memcpy(out[0..data.len], data);
            return @intCast(data.len);
        }
        pub fn dialogPath(c: *Caller, ptr: i32, cap: i32) i32 {
            return write(c, ptr, cap, last_path);
        }
        pub fn openedURL(c: *Caller, ptr: i32, cap: i32) i32 {
            return write(c, ptr, cap, last_url);
        }
        pub fn clipboardFormats(c: *Caller, ptr: i32, cap: i32) i32 {
            const data = core.clipboardAvailableFormatsCsv() catch return 0;
            defer a.free(data);
            return write(c, ptr, cap, data);
        }
        pub fn windowState(_: *Caller) i32 {
            const id = Host.id.*;
            if (id == 0) return 0;
            var bits: i32 = 0;
            if (core.isWindowVisible(id)) bits |= 1;
            if (core.isWindowMinimized(id)) bits |= 2;
            if (core.isWindowMaximized(id)) bits |= 4;
            if (core.isWindowFullScreen(id)) bits |= 8;
            if (core.isWindowAlwaysOnTop(id)) bits |= 16;
            return bits;
        }

        const Binding = struct {
            keys: []u8,
            action: []u8,
            fn dispose(self: Binding) void {
                a.free(self.keys);
                a.free(self.action);
            }
        };
        var bindings: std.ArrayList(Binding) = .empty;
        fn lookup(keys: []const u8) ?usize {
            for (bindings.items, 0..) |binding, i| if (std.mem.eql(u8, binding.keys, keys)) return i;
            return null;
        }
        pub fn shortcut(c: *Caller, keys_ptr: i32, action_ptr: i32) void {
            const keys = Host.read(c, keys_ptr) catch return Host.invalid();
            const action = Host.read(c, action_ptr) catch {
                a.free(keys);
                return Host.invalid();
            };
            const binding = Binding{ .keys = keys, .action = action };
            if (lookup(keys)) |i| {
                bindings.items[i].dispose();
                bindings.items[i] = binding;
                return;
            }
            if (bindings.items.len >= 32) return binding.dispose();
            bindings.ensureUnusedCapacity(a, 1) catch return binding.dispose();
            if (bindings.items.len == 0) core.setGlobalShortcutCallback(onShortcut) catch return binding.dispose();
            if (!(core.registerGlobalShortcut(keys) catch false)) {
                std.log.warn("Shortcut unavailable: {s}", .{keys});
                return binding.dispose();
            }
            bindings.appendAssumeCapacity(binding);
        }
        fn onShortcut(keys: [*:0]const u8) callconv(.c) void {
            postString(keys, deliverShortcut);
        }
        fn deliverShortcut(ctx: ?*anyopaque) callconv(.c) void {
            const value: *[]u8 = @ptrCast(@alignCast(ctx.?));
            defer a.destroy(value);
            defer a.free(value.*);
            const i = lookup(value.*) orelse return;
            // The callback may unregister itself.
            const name = a.dupe(u8, bindings.items[i].action) catch return;
            defer a.free(name);
            Host.dispatch(name, null);
        }
        pub fn unregisterShortcut(c: *Caller, ptr: i32) void {
            const keys = Host.read(c, ptr) catch return;
            defer a.free(keys);
            const i = lookup(keys) orelse return;
            if (core.unregisterGlobalShortcut(keys) catch false) bindings.swapRemove(i).dispose();
        }
        pub fn unregisterAllShortcuts(_: *Caller) void {
            core.unregisterAllGlobalShortcuts() catch return;
            for (bindings.items) |binding| binding.dispose();
            bindings.clearRetainingCapacity();
        }
        pub fn isShortcutRegistered(c: *Caller, ptr: i32) i32 {
            const keys = Host.read(c, ptr) catch return 0;
            defer a.free(keys);
            return @intFromBool(core.isGlobalShortcutRegistered(keys) catch false);
        }
    };
}
