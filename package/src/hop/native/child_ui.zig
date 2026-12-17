// Child windows share the app's Wasm instance. Each has a separate UI engine,
// reactive runtime, native view and Thunder presenter. Window handles are
// monotonic so a late attachment cannot target a replacement window.
const std = @import("std");
const ui = @import("electrobun_ui");
const windows = @import("windows.zig");
const presenter = @import("presenter.zig");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;

const Document = struct {
    handle: i32 = 0,
    native: u32 = 0,
    view: u32 = 0,
    id: u32 = 0,
    scope: u32 = 0,
    tpl: ?*ui.template.Template = null,
    instance: ?*ui.template.Instance = null,
    attached: bool = false,

    fn dispose(self: *Document) void {
        if (self.attached) ui.host_electrobun.ebui_detach_view(self.id);
        ui.capi.lock();
        defer ui.capi.unlock();
        if (self.instance) |i| i.destroy();
        if (self.tpl) |t| t.destroy();
        ui.capi.ebui_destroy(self.id);
        self.* = .{};
    }
};
var documents: [32]Document = @splat(.{});
var current: i32 = 0;

fn lookup(handle: i32) ?*Document {
    if (handle <= 0) return null;
    for (&documents) |*doc| if (doc.handle == handle) return doc;
    return null;
}

pub fn removeForWindow(native: u32) void {
    if (native == 0) return;
    for (&documents) |*doc| if (doc.native == native) doc.dispose();
}

pub fn ChildUI(comptime Caller: type, comptime Host: type) type {
    return struct {
        fn action(ctx: ?*anyopaque, rt: *ui.reactive.Runtime, _: u32, _: ?*anyopaque) void {
            for (documents) |doc| {
                if (!doc.attached) continue;
                const inst = ui.capi.instance(doc.id) orelse continue;
                if (&inst.rt != rt or windows.resolve(doc.handle) == null) continue;
                const previous = current;
                current = doc.handle;
                defer current = previous;
                const name: *const []const u8 = @ptrCast(@alignCast(ctx.?));
                Host.dispatch(name.*, null);
                return;
            }
        }

        fn prepare(doc: *Document, handle: i32, native: u32, html: []const u8, css: []const u8) !void {
            const id = ui.capi.ebui_create();
            if (id == 0) return error.NoUI;
            doc.* = .{ .id = id, .handle = handle, .native = native };
            errdefer doc.dispose();
            const inst = ui.capi.instance(id) orelse return error.NoUI;
            doc.scope = try inst.rt.scope(0);
            for (Host.handlers.items) |name| try inst.rt.defineHandler(doc.scope, name.*, .{ .func = action, .ctx = @ptrCast(@constCast(name)) });
            if (css.len != 0) _ = try inst.ui.doc.addStylesheet(css);
            doc.tpl = try ui.template.compile(a, html, null);
            loop.post(0, @ptrFromInt(@as(usize, @intCast(handle))), advance);
        }

        fn advance(ctx: ?*anyopaque) callconv(.c) void {
            const handle: i32 = @intCast(@intFromPtr(ctx));
            const doc = lookup(handle) orelse return;
            if (windows.resolve(handle) == null) return;
            step(doc, ctx) catch |err| {
                std.log.warn("Spark window {d} UI: {s}", .{ handle, @errorName(err) });
                if (doc.view != 0) Host.backend.removeWGPUView(doc.view) catch {};
                doc.dispose();
            };
        }
        fn step(doc: *Document, ctx: ?*anyopaque) !void {
            if (doc.view == 0) {
                const bounds = try Host.backend.getWindowFrame(doc.native);
                doc.view = try Host.backend.createWGPUView(.{ .window_id = doc.native, .frame = .{ .x = 0, .y = 0, .width = bounds.width, .height = bounds.height }, .auto_resize = true });
                // The macOS wrapper queues layer creation on the main queue.
                loop.post(0, ctx, advance);
                return;
            }
            const ptr = (try Host.backend.getWGPUViewPointer(doc.view)) orelse return error.NoView;
            ui.capi.lock();
            defer ui.capi.unlock();
            const inst = ui.capi.instance(doc.id) orelse return error.NoUI;
            doc.instance = try inst.mounter.mount(doc.tpl.?, doc.scope, try ui.html.ensureBody(inst.ui.doc), ui.dom.null_id);
            if (!presenter.attachChild(doc.id, ptr)) return error.NoPresenter;
            doc.attached = true;
        }

        pub fn command(c: *Caller, op: i32, handle: i32, p: i32, aux: i32, capacity: i32) i32 {
            if (op == 6) return current;
            if (handle <= 0) return 0;
            ui.capi.lock();
            defer ui.capi.unlock();
            const native = windows.resolve(handle) orelse return 0;
            const found = lookup(handle);
            if (op == 1) return @intFromBool(found != null and found.?.attached);
            const name = Host.read(c, p) catch return 0;
            defer a.free(name);
            if (op == 0) {
                if (found != null or name.len == 0) return 0;
                const css = Host.read(c, aux) catch return 0;
                defer a.free(css);
                for (&documents) |*doc| if (doc.handle == 0) {
                    prepare(doc, handle, native, name, css) catch return 0;
                    return 1;
                };
                return 0;
            }
            const doc = found orelse return 0;
            const inst = ui.capi.instance(doc.id) orelse return 0;
            switch (op) {
                2 => {
                    const bytes = Host.output(c, aux, 8) orelse return 0;
                    const number: f64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .little));
                    _ = inst.rt.defineValue(doc.scope, name, .{ .number = number }) catch return 0;
                },
                3 => {
                    const value = Host.read(c, aux) catch return 0;
                    defer a.free(value);
                    _ = inst.rt.defineValue(doc.scope, name, .{ .string = value }) catch return 0;
                },
                4, 5 => {
                    if (!doc.attached) return 0;
                    const node = inst.ui.doc.elementById(name);
                    if (node == ui.dom.null_id) return 0;
                    if (op == 4) {
                        const bytes = inst.ui.ix.value(node);
                        if (capacity < 0 or bytes.len > capacity) return 0;
                        const dest = Host.output(c, aux, capacity) orelse return 0;
                        @memcpy(dest[0..bytes.len], bytes);
                        return @intCast(bytes.len);
                    }
                    const value = Host.read(c, aux) catch return 0;
                    defer a.free(value);
                    inst.ui.ix.setValue(node, value) catch return 0;
                },
                else => return 0,
            }
            return 1;
        }
    };
}
