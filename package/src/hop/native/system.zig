// Desktop services. Never retain pointers into the guest across a modal loop.
const std = @import("std");
const eb = @import("electrobun");
const storage = @import("storage.zig");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;

pub fn System(comptime Caller: type, comptime Host: type) type {
    return struct {
        const core = Host.backend;
        var selected: ?[][]u8 = null;
        var pending: usize = 0;
        var picking = false;

        const Request = struct {
            kind: enum { shell, pick, tray, notification },
            op: i32,
            strings: [3]?[]u8 = @splat(null),

            fn free(self: *Request) void {
                for (self.strings) |item| if (item) |buf| a.free(buf);
                a.destroy(self);
            }

            fn enqueue(initial: Request, c: *Caller, pointers: []const i32) bool {
                if (pending >= 8) return false;
                const req = a.create(Request) catch return false;
                req.* = initial;
                for (pointers, 0..) |ptr, i| req.strings[i] = Host.read(c, ptr) catch {
                    req.free();
                    return false;
                };
                pending += 1;
                loop.post(0, req, run);
                return true;
            }

            fn run(ctx: ?*anyopaque) callconv(.c) void {
                const self: *Request = @ptrCast(@alignCast(ctx.?));
                defer self.free();
                pending -= 1;
                self.perform() catch |err| std.log.warn("Spark {s}: {s}", .{ @tagName(self.kind), @errorName(err) });
            }

            fn perform(self: *Request) !void {
                const first = self.strings[0].?;
                switch (self.kind) {
                    .notification => try core.showNotification(.{ .title = first, .body = self.strings[1].?, .subtitle = self.strings[2].?, .silent = self.op != 0 }),
                    .tray => {
                        const id = Host.tray.*;
                        if (id == 0) return;
                        switch (self.op) {
                            1 => try core.showTray(id),
                            2 => try core.hideTray(id),
                            3 => try core.setTrayTitle(id, first),
                            4 => {
                                try core.removeTray(id);
                                Host.tray.* = 0;
                            },
                            else => return error.InvalidCommand,
                        }
                    },
                    .shell => {
                        const path = try storage.resolveShellFile(a, first, self.op == 3);
                        defer a.free(path);
                        switch (self.op) {
                            1 => {
                                if (try core.showMessageBox(.{ .title = "Open file", .message = "Open this file with the default application?", .detail = path, .buttons = &.{ "Cancel", "Open" }, .cancel_id = 0 }) != 1) return;
                                if (!try core.openPath(path)) return error.OpenFailed;
                            },
                            2 => try core.showItemInFolder(path),
                            3 => if (!try core.moveToTrash(path)) return error.TrashFailed,
                            else => return error.InvalidCommand,
                        }
                    },
                    .pick => {
                        if (selected) |old| core.freeDialogPaths(old);
                        selected = self.pick() catch null;
                        picking = false;
                        Host.dispatch(first);
                    },
                }
            }
            fn pick(self: *Request) ![][]u8 {
                const folders = self.op & 2 != 0;
                const multi = self.op & 4 != 0;
                const paths = try core.openFileDialogPaths(.{
                    .starting_folder = self.strings[2].?,
                    .allowed_file_types = self.strings[1].?,
                    .can_choose_directory = folders,
                    .can_choose_files = !folders,
                    .allows_multiple_selection = multi,
                });
                errdefer core.freeDialogPaths(paths);
                if (paths.len > 256 or (!multi and paths.len > 1)) return error.TooManyFiles;
                for (paths) |path| {
                    if (path.len == 0 or path.len > 65536 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
                    const stat = try std.Io.Dir.cwd().statFile(eb.defaultIo(), path, .{ .follow_symlinks = false });
                    if (stat.kind != @as(std.Io.File.Kind, if (folders) .directory else .file)) return error.InvalidPath;
                }
                for (paths) |path| try storage.grant(path, folders);
                return paths;
            }
        };

        pub fn pickPaths(c: *Caller, handler: i32, types: i32, start: i32, flags: i32) void {
            if (picking or (flags != 1 and flags != 2 and flags != 5 and flags != 6)) return;
            picking = Request.enqueue(.{ .kind = .pick, .op = flags }, c, &.{ handler, types, start });
        }
        fn write(c: *Caller, ptr: i32, cap: i32, data: []const u8) i32 {
            if (cap != 0) {
                const dest = Host.output(c, ptr, cap) orelse return 0;
                if (dest.len < data.len) return 0;
                @memcpy(dest[0..data.len], data);
            }
            return @intCast(data.len);
        }
        pub fn pickedPath(c: *Caller, index: i32, ptr: i32, cap: i32) i32 {
            const paths = selected orelse return 0;
            if (index < 0 or index >= paths.len) return 0;
            return write(c, ptr, cap, paths[@intCast(index)]);
        }
        pub fn systemPath(c: *Caller, name: i32, ptr: i32, cap: i32) i32 {
            const key = Host.read(c, name) catch return 0;
            defer a.free(key);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const result = storage.systemPath(arena.allocator(), key) catch return 0;
            return write(c, ptr, cap, result);
        }
        pub fn appDataPath(c: *Caller, ptr: i32, cap: i32) i32 {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const path = storage.appRoot(arena.allocator()) catch return 0;
            return write(c, ptr, cap, path);
        }
        pub fn shellPath(c: *Caller, op: i32, ptr: i32) i32 {
            if (op < 1 or op > 3) return 0;
            const path = Host.read(c, ptr) catch return 0;
            defer a.free(path);
            const resolved = storage.resolveShellFile(a, path, op == 3) catch return 0;
            defer a.free(resolved);
            return @intFromBool(Request.enqueue(.{ .kind = .shell, .op = op }, c, &.{ptr}));
        }
        pub fn trayCommand(c: *Caller, op: i32, title: i32) void {
            _ = Request.enqueue(.{ .kind = .tray, .op = op }, c, &.{title});
        }
        pub fn trayBounds(c: *Caller, ptr: i32) i32 {
            const id = Host.tray.*;
            if (id == 0) return 0;
            const bounds = core.getTrayBounds(id) catch return 0;
            if (bounds.width <= 0 or bounds.height <= 0) return 0;
            const dest = Host.output(c, ptr, 32) orelse return 0;
            const values = [4]f64{ bounds.x, bounds.y, bounds.width, bounds.height };
            @memcpy(dest, std.mem.asBytes(&values));
            return 1;
        }
        pub fn showNotification(c: *Caller, title: i32, body: i32, subtitle: i32, silent: i32) void {
            _ = Request.enqueue(.{ .kind = .notification, .op = silent }, c, &.{ title, body, subtitle });
        }
    };
}
