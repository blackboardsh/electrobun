//! Bounded output jobs, keyed by a host-only token and the original view.
//! The native renderer owns document identity. Core owns the destination
//! directory and never discloses it to renderers or guest code.
const std = @import("std");
const paths = @import("file_paths.zig");
const clipboard = @import("clipboard.zig");
const save = @import("save_as.zig");
const Status = @import("api.zig").Status;
const a = std.heap.c_allocator;
pub const Wake = save.Wake;
pub const Dismiss = save.Dismiss;
pub const Done = *const fn (u64, u32, ?[*]const u8, u32) callconv(.c) void;
pub const Query = *const fn (u32, *u32) callconv(.c) u32;
pub const Start = *const fn (u32, u32, ?*const Settings, u64, Done) callconv(.c) u32;
pub const Kind = enum(u32) { print = 1, pdf = 2, snapshot = 4 };
pub const limit = 16;

pub const Backend = struct {
    query: Query,
    start: Start,
    cancel: save.Cancel,
    lifecycle: @import("webview_lifecycle.zig").Setter,

    pub fn load(comptime lookup: anytype) ?Backend {
        return .{
            .query = lookup(Query, "electrobunNativeWebviewOutputCapabilities") orelse return null,
            .start = lookup(Start, "electrobunNativeStartWebviewOutput") orelse return null,
            .cancel = lookup(save.Cancel, "electrobunNativeCancelWebviewOutput") orelse return null,
            .lifecycle = lookup(@import("webview_lifecycle.zig").Setter, "setWebviewLifecycleHandler") orelse return null,
        };
    }
};

// Capturing and checking are a single optional capability. A legacy start
// cannot safely emulate a document check across a dispatch to the UI thread.
pub const DocumentBackend = struct {
    const Capture = *const fn (u32, *u64) callconv(.c) u32;
    const GuardedStart = *const fn (u32, u64, u32, ?*const Settings, u64, Done) callconv(.c) u32;
    capture: Capture,
    start: GuardedStart,

    pub fn load(comptime lookup: anytype) ?DocumentBackend {
        return .{
            .capture = lookup(Capture, "electrobunNativeGetWebviewOutputDocument") orelse return null,
            .start = lookup(GuardedStart, "electrobunNativeStartWebviewOutputForDocument") orelse return null,
        };
    }
};

pub const Settings = extern struct {
    width: f64,
    height: f64,
    marginTop: f64,
    marginRight: f64,
    marginBottom: f64,
    marginLeft: f64,

    pub fn parse(raw: [*:0]const u8) !?Settings {
        const json = paths.bounded(raw, 2048) orelse return error.InvalidOptions;
        if (json.len == 0) return null;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidOptions;
        const obj = parsed.value.object;
        if (obj.count() == 0) return null;
        const fields = @typeInfo(Settings).@"struct".field_names;
        if (obj.count() != fields.len) return error.InvalidOptions;
        var result: Settings = undefined;
        inline for (fields) |field| {
            const n: f64 = switch (obj.get(field) orelse return error.InvalidOptions) {
                .integer => |v| @floatFromInt(v),
                .float => |v| v,
                else => return error.InvalidOptions,
            };
            if (!std.math.isFinite(n) or n < 0 or n > 14400) return error.InvalidOptions;
            @field(result, field) = n;
        }
        if (result.width < 36 or result.height < 36 or result.marginLeft + result.marginRight > result.width - 1 or
            result.marginTop + result.marginBottom > result.height - 1) return error.InvalidOptions;
        return result;
    }
};

pub fn validPath(kind: Kind, value: []const u8) bool {
    if (kind == .print) return value.len == 0;
    const ext: []const u8 = if (kind == .pdf) ".pdf" else ".png";
    if (!paths.validPath(value) or !std.ascii.endsWithIgnoreCase(value, ext)) return false;
    const name = std.fs.path.basename(value);
    if (name.len <= ext.len) return false;
    for (name) |ch| if (ch == ':' or std.ascii.isControl(ch)) return false;
    return true;
}

pub fn fileStatus(err: anyerror) Status {
    return switch (err) {
        error.PathAlreadyExists, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .denied,
        else => .failed,
    };
}

pub const Target = struct {
    dir: std.Io.Dir,
    leaf: []u8,

    pub fn open(io: std.Io, path: []const u8) !Target {
        const parent = std.fs.path.dirname(path) orelse return error.InvalidPath;
        const leaf = std.fs.path.basename(path);
        const dir = try std.Io.Dir.openDirAbsolute(io, parent, .{});
        errdefer dir.close(io);
        if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| if (err != error.FileNotFound) return err;
        return .{ .dir = dir, .leaf = try a.dupe(u8, leaf) };
    }

    pub fn close(self: Target, io: std.Io) void {
        self.dir.close(io);
        a.free(self.leaf);
    }

    // Run on the completion worker without the registry lock. The caller
    // rechecks ownership and cancellation before the final no-replace link.
    pub fn stage(self: Target, io: std.Io, kind: Kind, ptr: ?[*]const u8, len: u32) !std.Io.File.Atomic {
        if (ptr == null or len == 0 or len > 64 << 20) return error.InvalidOutput;
        const bytes = ptr.?[0..len];
        switch (kind) {
            .snapshot => if (!clipboard.validPNG(bytes)) return error.InvalidOutput,
            .pdf => if (!std.mem.startsWith(u8, bytes, "%PDF-") or !std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, " \r\n\t"), "%%EOF")) return error.InvalidOutput,
            .print => return error.InvalidOutput,
        }
        var file = try self.dir.createFileAtomic(io, self.leaf, .{
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        errdefer file.deinit(io);
        try file.file.writeStreamingAll(io, bytes);
        return file;
    }
};

pub const Entry = struct {
    owner: u32,
    kind: Kind,
    token: u64,
    cancel: save.Cancel,
    wake: ?Wake,
    target: ?Target,
    published: bool = false,
    finishing: bool = false,
    status: Status = .would_block,
    waking: ?std.Thread.Id = null,

    pub fn dismiss(self: Entry) Dismiss {
        return .{ .token = self.token, .cancel = self.cancel };
    }

    pub fn clear(self: *Entry, io: std.Io) void {
        if (self.target) |target| target.close(io);
        self.target = null;
    }
};

pub const Registry = struct {
    entries: [limit]?Entry = @splat(null),
    next: u64 = 0x504f000000000001,
    count: usize = 0,
    closed: bool = false,

    pub fn reserve(self: *Registry, id: u32, kind: Kind, target: ?Target, cancel: save.Cancel, wake: ?Wake) ?u64 {
        if (self.next == 0) return null;
        var empty: ?*?Entry = null;
        for (&self.entries) |*slot| {
            if (slot.*) |entry| {
                if (entry.owner == id) return null;
            } else empty = slot;
        }
        const slot = empty orelse return null;
        const token = self.next;
        self.next +%= 1;
        self.count += 1;
        slot.* = .{ .token = token, .owner = id, .kind = kind, .target = target, .cancel = cancel, .wake = wake };
        return token;
    }

    pub fn find(self: *Registry, token: u64) ?*Entry {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.token == token) return entry;
        };
        return null;
    }

    pub fn byView(self: *Registry, id: u32) ?*Entry {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.owner == id) return entry;
        };
        return null;
    }

    pub fn owned(self: *Registry, id: u32, token: u64) ?*Entry {
        const entry = self.find(token) orelse return null;
        return if (entry.owner == id and entry.published) entry else null;
    }

    pub fn remove(self: *Registry, io: std.Io, token: u64) ?Dismiss {
        for (&self.entries) |*slot| {
            const entry = if (slot.*) |*e| e else continue;
            if (entry.token != token) continue;
            const cancel = if (entry.published and entry.status == .would_block) entry.dismiss() else null;
            entry.clear(io);
            slot.* = null;
            self.count -= 1;
            return cancel;
        }
        return null;
    }
};

test "page settings accept complete point dimensions and reject ambiguous geometry" {
    const t = std.testing;
    try t.expect(try Settings.parse("") == null);
    try t.expect(try Settings.parse("{ }") == null);
    const page = (try Settings.parse(
        \\{"height":612,"width":792,"marginTop":20.5,"marginBottom":0,"marginLeft":72,"marginRight":36}
    )).?;
    try t.expectEqual(792, page.width);
    try t.expectEqual(20.5, page.marginTop);
    for ([_][*:0]const u8{
        "[]", "{\"width\":612}",
        \\{"width":612,"height":792,"marginTop":-1,"marginBottom":0,"marginLeft":0,"marginRight":0}
        ,
        \\{"width":612,"height":792,"marginTop":0,"marginBottom":0,"marginLeft":600,"marginRight":12}
        ,
        \\{"width":612,"height":"792","marginTop":0,"marginBottom":0,"marginLeft":0,"marginRight":0}
        ,
        \\{"width":612,"height":792,"marginTop":0,"marginBottom":0,"marginLeft":0,"marginRight":0,"unknown":1}
        ,
    }) |bad| try t.expectError(error.InvalidOptions, Settings.parse(bad));
    try t.expect(validPath(.print, ""));
    try t.expect(!validPath(.snapshot, "relative.png"));
    try t.expect(!validPath(.pdf, ""));
    const root = if (@import("builtin").os.tag == .windows) "C:\\tmp\\" else "/tmp/";
    try t.expect(validPath(.snapshot, root ++ "shot.PNG"));
    try t.expect(!validPath(.pdf, root ++ "report.pdf.exe"));
    try t.expect(!validPath(.print, root ++ "report.pdf"));
}
