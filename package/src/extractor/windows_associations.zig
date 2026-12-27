//! Per-user Windows shell registration. Offer this installation in Open With
//! and Default Apps without changing UserChoice or another program's handler.
//! https://learn.microsoft.com/windows/win32/shell/default-programs
const std = @import("std");
const associations = @import("launch_associations.zig");
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const registered = "Software\\RegisteredApplications";
const classes = "Software\\Classes\\";
const marker = "ElectrobunLaunchAssociations";

const Value = struct {
    key: []const u8,
    name: []const u8,
    data: []const u8,

    // Only a matching prior installation may migrate the exact old command.
    // Never adopt a different executable, argument list, or registry value.
    fn matchesLegacyCommand(self: Value, actual: []const u8, legacy: []const u8) bool {
        return self.name.len == 0 and std.mem.endsWith(u8, self.key, "\\shell\\open\\command") and
            std.mem.eql(u8, actual, legacy);
    }
};

const Plan = struct {
    a: Allocator,
    values: std.ArrayList(Value) = .empty,

    fn add(self: *Plan, key: []const u8, name: []const u8, data: []const u8) !void {
        try self.values.append(self.a, .{ .key = key, .name = name, .data = data });
    }

    fn handler(self: *Plan, id: []const u8, display: []const u8, launcher: []const u8, protocol: bool) !void {
        const root = try fmt(self.a, classes ++ "{s}", .{id});
        try self.add(root, "", display);
        if (protocol) try self.add(root, "URL Protocol", "");
        try self.add(try fmt(self.a, "{s}\\DefaultIcon", .{root}), "", try fmt(self.a, "\"{s}\",0", .{launcher}));
        const command = try fmt(self.a, "{s}\\shell\\open\\command", .{root});
        try self.add(command, "", try fmt(self.a, "\"{s}\" --electrobun-open -- \"%1\"", .{launcher}));
    }
};

const App = struct {
    id: []const u8,
    capabilities: []const u8,
    launcher: []const u8,
    display: []const u8,

    fn init(a: Allocator, identifier: []const u8, channel: []const u8, launcher: []const u8, display: []const u8) !App {
        // ProgIDs have a 39-character limit. Never interpolate package-supplied
        // names, application paths or identifiers into registry key paths.
        const identity = try fmt(a, "{s}\x00{s}", .{ identifier, channel });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
        const id = try fmt(a, "EB{x}", .{digest[0..16]});
        return .{
            .id = id,
            .capabilities = try fmt(a, "Software\\Electrobun\\{s}\\Capabilities", .{id}),
            .launcher = launcher,
            .display = display,
        };
    }

    fn plan(self: App, a: Allocator, config: associations.Config) !Plan {
        var p: Plan = .{ .a = a };
        const files = try fmt(a, "{s}\\FileAssociations", .{self.capabilities});
        const urls = try fmt(a, "{s}\\URLAssociations", .{self.capabilities});
        const file_id = try fmt(a, "{s}.File", .{self.id});
        const url_id = try fmt(a, "{s}.URL", .{self.id});
        var has_files = false;
        for (config.fileAssociations) |file| {
            if (!file.enabled()) continue;
            for (file.ext) |ext| {
                const suffix = try fmt(a, ".{s}", .{ext});
                try p.add(files, suffix, file_id);
                try p.add(try fmt(a, classes ++ "{s}\\OpenWithProgids", .{suffix}), file_id, "");
                has_files = true;
            }
        }
        for (config.urlSchemes) |scheme| try p.add(urls, scheme, url_id);
        if (p.values.items.len == 0) return p;
        if (has_files) try p.handler(file_id, self.display, self.launcher, false);
        if (config.urlSchemes.len != 0) try p.handler(url_id, self.display, self.launcher, true);
        try p.add(self.capabilities, "ApplicationDescription", self.display);
        try p.add(self.capabilities, "ApplicationIcon", try fmt(a, "\"{s}\",0", .{self.launcher}));
        try p.add(registered, self.id, self.capabilities);
        // Uninstall can run after the bundle has been removed. Remember the
        // declarative inputs, not an arbitrary list of keys to delete.
        try p.add(self.capabilities, marker, try std.json.Stringify.valueAlloc(a, .{ .schemaVersion = config.schemaVersion, .urlSchemes = config.urlSchemes, .fileAssociations = config.fileAssociations, .display = self.display }, .{}));
        return p;
    }
};

const Undo = struct { value: Value, old: ?[]const u8 };

fn reconcile(a: Allocator, registry: anytype, app: App, config: associations.Config) !void {
    const prior = try registry.get(app.capabilities, marker);
    var old_app = app;
    if (prior) |bytes| {
        const stored = try std.json.parseFromSliceLeaky(struct { display: []const u8 }, a, bytes, .{ .ignore_unknown_fields = true });
        old_app.display = stored.display;
    }
    const next = try app.plan(a, config);
    const legacy = try fmt(a, "\"{s}\" -- \"%1\"", .{app.launcher});
    // An identical refresh should only repair missing values. Avoid taking
    // working handlers offline or broadcasting redundant shell notifications.
    const unchanged = prior != null and next.values.items.len != 0 and
        std.mem.eql(u8, next.values.items[next.values.items.len - 1].data, prior.?);
    const old = try old_app.plan(a, if (prior != null and !unchanged) try associations.parse(a, prior.?) else .{});
    var undo: std.ArrayList(Undo) = .empty;
    try undo.ensureTotalCapacity(a, old.values.items.len + next.values.items.len);
    errdefer {
        while (undo.pop()) |entry| registry.put(entry.value.key, entry.value.name, entry.old) catch
            std.debug.print("Warning: could not restore Windows launch association\n", .{});
    }
    for (old.values.items) |value| {
        const actual = (registry.get(value.key, value.name) catch |err| switch (err) {
            error.UnsupportedRegistryType => continue,
            else => return err,
        }) orelse continue;
        // Preserve values changed by a different application or by the user.
        if (!std.mem.eql(u8, actual, value.data) and !value.matchesLegacyCommand(actual, legacy)) continue;
        try registry.put(value.key, value.name, null);
        undo.appendAssumeCapacity(.{ .value = value, .old = actual });
    }
    for (next.values.items) |value| {
        const previous = try registry.get(value.key, value.name);
        if (previous) |data| {
            if (std.mem.eql(u8, data, value.data)) continue;
            if (!unchanged or !value.matchesLegacyCommand(data, legacy)) return error.LaunchAssociationConflict;
        }
        try registry.put(value.key, value.name, value.data);
        undo.appendAssumeCapacity(.{ .value = value, .old = previous });
    }
    if (undo.items.len != 0) registry.changed();
}

pub fn apply(allocator: Allocator, io: std.Io, identifier: []const u8, channel: []const u8, display: []const u8, app_dir: []const u8, mode: enum { install, uninstall }) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: associations.Config = if (mode == .install) try associations.load(a, io, app_dir) else .{};
    const launcher = try std.fs.path.join(a, &.{ app_dir, "bin", "launcher.exe" });
    try reconcile(a, Registry{ .a = a }, try App.init(a, identifier, channel, launcher, display), config);
}

const Registry = struct {
    a: Allocator,
    const Key = *opaque {};
    const hkcu: Key = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2147483647))));
    const Wide = [*:0]const u16;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ;
    const success = 0;
    const missing = 2;
    const reg_sz = 1;
    const rrf_rt_reg_sz = 2;
    const key_read = 0x20019;
    extern "advapi32" fn RegGetValueW(Key, Wide, Wide, u32, ?*u32, ?*anyopaque, *u32) callconv(.winapi) i32;
    extern "advapi32" fn RegSetKeyValueW(Key, Wide, Wide, u32, *const anyopaque, u32) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyValueW(Key, Wide, Wide) callconv(.winapi) i32;
    extern "advapi32" fn RegOpenKeyExW(Key, Wide, u32, u32, *Key) callconv(.winapi) i32;
    extern "advapi32" fn RegQueryInfoKeyW(Key, ?*u16, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*anyopaque) callconv(.winapi) i32;
    extern "advapi32" fn RegCloseKey(Key) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyW(Key, Wide) callconv(.winapi) i32;
    extern "shell32" fn SHChangeNotify(i32, u32, ?*const anyopaque, ?*const anyopaque) callconv(.winapi) void;

    fn get(self: Registry, key: []const u8, name: []const u8) !?[]const u8 {
        const path = try wide(self.a, key);
        const field = try wide(self.a, name);
        var bytes: u32 = 0;
        switch (RegGetValueW(hkcu, path, field, rrf_rt_reg_sz, null, null, &bytes)) {
            missing => return null,
            1630 => return error.UnsupportedRegistryType, // ERROR_UNSUPPORTED_TYPE
            success => {},
            else => return error.ReadLaunchAssociation,
        }
        if (bytes < 2 or bytes > 1024 * 1024 or bytes % 2 != 0) return error.InvalidLaunchAssociation;
        const buffer = try self.a.alloc(u16, bytes / 2);
        if (RegGetValueW(hkcu, path, field, rrf_rt_reg_sz, null, buffer.ptr, &bytes) != success) return error.ReadLaunchAssociation;
        return try decodeString(self.a, buffer, bytes);
    }

    // RegGetValueW can reserve an additional terminator during the size
    // probe. Only the actual byte count returned by the second call is valid.
    fn decodeString(a: Allocator, buffer: []const u16, bytes: u32) ![]const u8 {
        if (bytes < 2 or bytes % 2 != 0 or bytes > buffer.len * 2) return error.InvalidLaunchAssociation;
        const result = buffer[0 .. bytes / 2];
        if (std.mem.indexOfScalar(u16, result, 0) != result.len - 1) return error.InvalidLaunchAssociation;
        return try std.unicode.wtf16LeToWtf8Alloc(a, result[0 .. result.len - 1]);
    }

    fn put(self: Registry, key: []const u8, name: []const u8, data: ?[]const u8) !void {
        const path = try wide(self.a, key);
        const field = try wide(self.a, name);
        if (data) |value| {
            const text = try wide(self.a, value);
            if (RegSetKeyValueW(hkcu, path, field, reg_sz, text.ptr, @intCast((text.len + 1) * 2)) != success) return error.WriteLaunchAssociation;
        } else {
            if (RegDeleteKeyValueW(hkcu, path, field) != success) return error.DeleteLaunchAssociation;
            if (!std.mem.eql(u8, key, registered) and !std.mem.startsWith(u8, key, classes ++ ".")) self.prune(key);
        }
    }

    // Never delete a shared extension key, even if OpenWithProgids is empty.
    fn prune(self: Registry, key: []const u8) void {
        var current = key;
        while (!std.mem.eql(u8, current, "Software\\Classes") and !std.mem.eql(u8, current, "Software\\Electrobun")) {
            const path = wide(self.a, current) catch return;
            var handle: Key = undefined;
            if (RegOpenKeyExW(hkcu, path, 0, key_read, &handle) != success) return;
            var children: u32 = 0;
            var values: u32 = 0;
            const result = RegQueryInfoKeyW(handle, null, null, null, &children, null, null, &values, null, null, null, null);
            _ = RegCloseKey(handle);
            if (result != success or children != 0 or values != 0 or RegDeleteKeyW(hkcu, path) != success) return;
            current = current[0 .. std.mem.lastIndexOfScalar(u8, current, '\\') orelse return];
        }
    }

    fn changed(_: Registry) void {
        SHChangeNotify(0x08000000, 0, null, null); // SHCNE_ASSOCCHANGED
    }
};

const MemoryRegistry = struct {
    a: Allocator,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,
    fail_on: ?[]const u8 = null,
    notifications: usize = 0,

    fn get(self: *MemoryRegistry, key: []const u8, name: []const u8) (Allocator.Error || error{UnsupportedRegistryType})!?[]const u8 {
        return self.values.get(try fmt(self.a, "{s}|{s}", .{ key, name }));
    }

    fn put(self: *MemoryRegistry, key: []const u8, name: []const u8, data: ?[]const u8) !void {
        if (self.fail_on) |fail| if (std.mem.eql(u8, fail, name)) {
            self.fail_on = null;
            return error.InjectedFailure;
        };
        const path = try fmt(self.a, "{s}|{s}", .{ key, name });
        if (data) |value| try self.values.put(self.a, path, value) else _ = self.values.remove(path);
    }

    fn changed(self: *MemoryRegistry) void {
        self.notifications += 1;
    }
};

test "Windows handlers quote Unicode paths, isolate channels and preserve existing defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry: MemoryRegistry = .{ .a = a };
    const stable = try App.init(a, "example.test", "stable", "C:\\アプリ Space\\bin\\launcher.exe", "Éditeur");
    const beta = try App.init(a, "example.test", "beta", "D:\\App\\bin\\launcher.exe", "Beta");
    const config = try associations.parse(a,
        \\{"schemaVersion":1,"fileAssociations":[{"name":"文書","ext":["abc"]},{"name":"ignored","ext":["txt"],"role":"None"}],"urlSchemes":["example+xyz"]}
    );
    try registry.put(classes ++ ".abc", "", "Other.Application");
    try registry.put(classes ++ "example+xyz", "", "Another.Application");
    try reconcile(a, &registry, stable, .{});
    try std.testing.expectEqual(0, registry.notifications);
    try reconcile(a, &registry, stable, config);
    try reconcile(a, &registry, stable, config);
    try std.testing.expectEqual(1, registry.notifications);
    try reconcile(a, &registry, beta, config);
    const url_id = (try registry.get(try fmt(a, "{s}\\URLAssociations", .{stable.capabilities}), "example+xyz")).?;
    const file_id = (try registry.get(try fmt(a, "{s}\\FileAssociations", .{stable.capabilities}), ".abc")).?;
    try std.testing.expect(try registry.get(try fmt(a, "{s}\\FileAssociations", .{stable.capabilities}), ".txt") == null);
    for ([_][]const u8{ url_id, file_id }) |id| {
        try std.testing.expect(id.len <= 39);
        const command = (try registry.get(try fmt(a, classes ++ "{s}\\shell\\open\\command", .{id}), "")).?;
        try std.testing.expectEqualStrings("\"C:\\アプリ Space\\bin\\launcher.exe\" --electrobun-open -- \"%1\"", command);
    }
    try std.testing.expectEqualStrings("", (try registry.get(classes ++ ".abc\\OpenWithProgids", file_id)).?);
    try std.testing.expectEqualStrings("Other.Application", (try registry.get(classes ++ ".abc", "")).?);
    try std.testing.expectEqualStrings("Another.Application", (try registry.get(classes ++ "example+xyz", "")).?);
    try reconcile(a, &registry, stable, .{});
    try std.testing.expect(try registry.get(classes ++ ".abc\\OpenWithProgids", file_id) == null);
    try std.testing.expectEqualStrings(beta.capabilities, (try registry.get(registered, beta.id)).?);
    try registry.put(registered, beta.id, "replacement");
    try reconcile(a, &registry, beta, .{});
    try std.testing.expectEqualStrings("replacement", (try registry.get(registered, beta.id)).?);
    try std.testing.expectEqual(3, registry.values.count());
}

test "Windows handler update rolls back partial writes and removes retired entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry: MemoryRegistry = .{ .a = a };
    var app = try App.init(a, "example.test", "stable", "D:\\App\\bin\\launcher.exe", "Original");
    try reconcile(a, &registry, app, .{ .schemaVersion = 1, .urlSchemes = &.{"old"} });
    const count = registry.values.count();
    const urls = try fmt(a, "{s}\\URLAssociations", .{app.capabilities});
    registry.fail_on = "new";
    app.display = "Renamed";
    const next: associations.Config = .{ .schemaVersion = 1, .urlSchemes = &.{ "new", "additional" } };
    try std.testing.expectError(error.InjectedFailure, reconcile(a, &registry, app, next));
    try std.testing.expectEqual(count, registry.values.count());
    try std.testing.expectEqualStrings("Original", (try registry.get(app.capabilities, "ApplicationDescription")).?);
    try std.testing.expect(try registry.get(urls, "old") != null);
    try reconcile(a, &registry, app, next);
    try std.testing.expect(try registry.get(urls, "old") == null);
    try std.testing.expect(try registry.get(urls, "new") != null);
    try reconcile(a, &registry, app, .{});
    try std.testing.expectEqual(0, registry.values.count());
}

test "Windows registry strings use returned bytes and ignore unused probe capacity" {
    const a = std.testing.allocator;
    const buffer = [_]u16{ '名', 0, 0xaaaa };
    const decoded = try Registry.decodeString(a, &buffer, 4);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("名", decoded);
    const empty = try Registry.decodeString(a, &.{ 0, 0xaaaa }, 2);
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);
    for ([_]u32{ 0, 2, 3, 6, 8 }) |invalid| {
        try std.testing.expectError(error.InvalidLaunchAssociation, Registry.decodeString(a, &buffer, invalid));
    }
}

test "Windows marker upgrade, conflict rollback and uninstall accept only owned commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry: MemoryRegistry = .{ .a = a };
    const app = try App.init(a, "example.test", "stable", "C:\\App Space\\launcher.exe", "Example");
    const config = try associations.parse(a,
        \\{"schemaVersion":1,"fileAssociations":[{"name":"Doc","ext":["abc"]}],"urlSchemes":["example"]}
    );
    const file = try fmt(a, classes ++ "{s}.File\\shell\\open\\command", .{app.id});
    const url = try fmt(a, classes ++ "{s}.URL\\shell\\open\\command", .{app.id});
    const legacy = "\"C:\\App Space\\launcher.exe\" -- \"%1\"";
    const current = "\"C:\\App Space\\launcher.exe\" --electrobun-open -- \"%1\"";
    const foreign = "\"C:\\App Space\\launcher.exe\" --extra -- \"%1\"";

    // A matching executable alone is not proof of a previous installation.
    try registry.put(file, "", legacy);
    try std.testing.expectError(error.LaunchAssociationConflict, reconcile(a, &registry, app, config));
    try std.testing.expectEqual(1, registry.values.count());
    try registry.put(file, "", null);
    try reconcile(a, &registry, app, config);
    try registry.put(file, "", legacy);
    try registry.put(url, "", foreign);
    try std.testing.expectError(error.LaunchAssociationConflict, reconcile(a, &registry, app, config));
    try std.testing.expectEqualStrings(legacy, (try registry.get(file, "")).?);
    try std.testing.expectEqualStrings(foreign, (try registry.get(url, "")).?);

    try registry.put(url, "", legacy);
    try reconcile(a, &registry, app, config);
    try std.testing.expectEqualStrings(current, (try registry.get(file, "")).?);
    try std.testing.expectEqualStrings(current, (try registry.get(url, "")).?);
    try std.testing.expectEqual(2, registry.notifications);

    try registry.put(file, "", legacy);
    try registry.put(url, "", foreign);
    try reconcile(a, &registry, app, .{});
    try std.testing.expect(try registry.get(file, "") == null);
    try std.testing.expectEqualStrings(foreign, (try registry.get(url, "")).?);
    try std.testing.expectEqual(1, registry.values.count());
}
