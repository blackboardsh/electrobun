const std = @import("std");
const eb = @import("electrobun");
const updates = @import("managed_updates.zig");
const expect = std.testing.expect;
const same = std.mem.eql;
const check_id = "11111111111111111111111111111111";
const download_id = "22222222222222222222222222222222";
const apply_id = "33333333333333333333333333333333";
const token = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const digest = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn Result(comptime T: type) type {
    return struct {
        value: T,
        pub fn deinit(_: @This()) void {}
    };
}
const Reply = Result(eb.UpdaterRequestResult);
const Fake = struct {
    allocator: std.mem.Allocator = std.testing.allocator,
    controller: updates.Controller = .{},
    operation: ?eb.UpdaterOperation = null,
    records: [1]eb.UpdaterOperation = undefined,
    calls: std.ArrayList(u8) = .empty,
    choice: c_int = 0,
    cancel_copy: bool = false,
    reads: usize = 0,
    launched: bool = false,
    restarted: bool = false,
    allow: bool = true,
    timer: bool = true,
    posted: bool = false,
    available: bool = true,
    target_version: []const u8 = "1.0.1",
    cached: bool = false,
    handed_off: bool = true,
    authority: []const u8 = "direct",
    channel: []const u8 = "canary",
    mutation: enum { none, token, hash, id, version, veto, timer } = .none,

    fn event(f: *Fake, click: bool, button: c_int) void {
        f.choice = button;
        if (!click) f.posted = false;
        f.controller.run(Host{ .core = f }, click);
    }
    fn deinit(f: *Fake) void {
        f.calls.deinit(f.allocator);
    }
    const Host = struct {
        core: *Fake,
        pub fn canRestart(h: Host) bool {
            return h.core.allow;
        }
        pub fn quit(h: Host) void {
            h.core.restarted = true;
        }
        pub fn arm(h: Host) bool {
            h.core.posted = h.core.timer;
            return h.core.posted;
        }
    };
    pub fn showMessageBox(f: *Fake, options: eb.MessageBoxOptions) !c_int {
        try expect(options.default_id == 0 and options.cancel_id == 0);
        try expect(std.mem.indexOf(u8, options.message, "private-id") == null);
        if (options.buttons.len == 1) return 0;
        if (f.cancel_copy and same(u8, options.buttons[1], "Copy ID")) return 0;
        if (same(u8, options.buttons[1], "Download") or same(u8, options.buttons[1], "Install and Restart")) {
            try expect(std.mem.indexOf(u8, options.message, "1.0.0") != null);
            try expect(std.mem.indexOf(u8, options.message, "1.0.1") != null);
        }
        if (same(u8, options.buttons[1], "Install and Restart")) {
            // Exercise nested events, as a native dialog may run a nested loop.
            f.controller.run(Host{ .core = f }, true);
            f.controller.run(Host{ .core = f }, false);
            f.launched = true;
            if (f.mutation == .veto) f.allow = false;
            if (f.mutation == .timer) f.timer = false;
        }
        return f.choice;
    }
    pub fn getInstallationId(f: *Fake) !?[]u8 {
        try f.calls.append(f.allocator, 'i');
        return try f.allocator.dupe(u8, "private-idaaaaaaaaaaaaaaaaaaaaaa");
    }
    pub fn clipboardWriteText(f: *Fake, text: []const u8) !void {
        try expect(same(u8, text, "private-idaaaaaaaaaaaaaaaaaaaaaa"));
        try f.calls.append(f.allocator, 'c');
    }
    fn begin(f: *Fake, code: u8, name: []const u8, id: []const u8, phase: eb.UpdaterOperationState) !Reply {
        try f.calls.append(f.allocator, code);
        f.operation = .{ .operationId = id, .operation = name, .state = phase, .@"error" = null, .updateInfo = null };
        return .{ .value = .{ .schemaVersion = 1, .accepted = true, .operationId = id, .@"error" = null } };
    }
    pub fn updaterCheck(f: *Fake) !Reply {
        return f.begin('C', "check", check_id, .completed);
    }
    pub fn updaterDownload(f: *Fake) !Reply {
        return f.begin('D', "download", download_id, .completed);
    }
    pub fn updaterRequestApply(f: *Fake) !Reply {
        return f.begin('P', "requestApply", apply_id, .awaitingApproval);
    }
    pub fn updaterCancel(f: *Fake, id: []const u8) !Reply {
        try expect(same(u8, f.operation.?.operationId, id));
        return f.begin('X', "cancel", id, .cancelled);
    }
    pub fn updaterApproveApply(f: *Fake, id: []const u8, approval: []const u8, approve: bool) !Reply {
        try expect(same(u8, id, apply_id) and same(u8, approval, token));
        return f.begin(if (approve) 'Y' else 'N', "requestApply", id, if (approve) .running else .cancelled);
    }
    pub fn updaterGetState(f: *Fake) !Result(eb.UpdaterState) {
        f.reads += 1;
        const op = f.operation;
        if (op) |v| f.records[0] = v;
        const phase = if (op) |v| v.state else .idle;
        const change = if (f.launched) f.mutation else .none;
        return .{ .value = .{
            .schemaVersion = 1,
            .revision = 0,
            .channelRoot = "",
            .operationId = if (change == .id) check_id else if (op) |v| v.operationId else null,
            .operation = if (op) |v| v.operation else null,
            .operationState = phase,
            .localInfo = .{ .identifier = "test.app", .name = "Sample", .version = "1.0.0", .hash = "old", .baseUrl = "", .channel = f.channel, .managed = .{ .appId = "app", .apiUrl = "fixture" }, .updateAuthority = f.authority },
            .updateInfo = .{ .version = if (change == .version) "1.0.2" else f.target_version, .hash = "new", .updateAvailable = f.available, .updateReady = f.cached or op != null and !same(u8, op.?.operationId, check_id), .@"error" = "" },
            .approval = if (phase == .awaitingApproval) .{ .id = if (change == .token) check_id else token, .preparedHash = if (change == .hash) "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" else digest } else null,
            .quitReady = f.handed_off and f.launched and phase == .completed,
            .operations = if (op != null) &f.records else &.{},
        } };
    }

    fn prepare(f: *Fake) !void {
        f.event(true, 2);
        try std.testing.expectEqualStrings("C", f.calls.items);
        f.event(false, 1);
        try std.testing.expectEqualStrings("CD", f.calls.items);
        f.event(false, 0);
        try std.testing.expectEqualStrings("CDP", f.calls.items);
    }
};

test "managed updates require explicit matching metadata and yield to app-owned controls" {
    var f = Fake{};
    defer f.deinit();
    const build = "{\"managed\":{\"appId\":\"app\",\"apiUrl\":\"fixture\"},\"buildEnvironment\":\"canary\"";
    try expect(!updates.enabled(f.allocator, build ++ "}", &f));
    try expect(!updates.enabled(f.allocator, build ++ ",\"managedUpdateControls\":\"true\"}", &f));
    try expect(!updates.enabled(f.allocator, build ++ ",\"managedUpdateControls\":true,\"updateAuthority\":\"external\"}", &f));
    try expect(f.reads == 0);
    try expect(updates.enabled(f.allocator, build ++ ",\"managedUpdateControls\":true}", &f));
    try expect(!updates.enabled(f.allocator, "{\"managed\":{\"appId\":\"other\",\"apiUrl\":\"fixture\"},\"buildEnvironment\":\"canary\",\"managedUpdateControls\":true}", &f));
    f.authority = "external";
    try expect(!updates.enabled(f.allocator, build ++ ",\"managedUpdateControls\":true}", &f));
    f.authority = "direct";
    f.channel = "stable";
    try expect(!updates.enabled(f.allocator, build ++ ",\"managedUpdateControls\":true}", &f));
    try expect(updates.enabled(f.allocator, "{\"managed\":{\"appId\":\"app\",\"apiUrl\":\"fixture\"},\"buildEnvironment\":\"stable\",\"managedUpdateControls\":true}", &f));
    try expect(updates.conflicts("hop", "updater") and updates.conflicts("hop", "onQuitRequested"));
    try expect(!updates.conflicts("hop", "trayItem"));
    try expect(updates.conflicts("hop", "setApplicationMenu") == (@import("builtin").os.tag != .windows));
    try expect(f.calls.items.len == 0);
}

test "private copy and cancellation do not contact the update service" {
    var f = Fake{};
    defer f.deinit();
    f.event(true, -1);
    f.event(false, 2);
    try expect(f.calls.items.len == 0 and !f.posted);
    f.cancel_copy = true;
    f.event(true, 1);
    try expect(f.calls.items.len == 0 and !f.posted);
    f.cancel_copy = false;
    f.event(true, 1);
    try std.testing.expectEqualStrings("ic", f.calls.items);
    try expect(!f.posted);
}

test "download, handoff and quit each require their own evidence" {
    var f = Fake{};
    defer f.deinit();
    try f.prepare();
    f.event(false, 1);
    f.event(false, 0);
    try expect(!f.restarted and f.posted);
    f.operation.?.state = .completed;
    f.event(false, 0);
    try expect(f.restarted and !f.posted);
    f.event(true, 2);
    try std.testing.expectEqualStrings("CDPY", f.calls.items);
}

test "decline, dismiss, stale approval and unavailable restart never approve or quit" {
    for ([_]c_int{ 0, -1, 2 }) |choice| {
        var f = Fake{};
        defer f.deinit();
        try f.prepare();
        f.event(false, choice);
        try std.testing.expectEqualStrings("CDPN", f.calls.items);
        try expect(!f.restarted and !f.posted);
    }
    inline for (.{ .id, .hash, .version, .token, .veto, .timer }) |mutation| {
        var f = Fake{ .mutation = mutation };
        defer f.deinit();
        try f.prepare();
        f.event(false, 1);
        try std.testing.expectEqualStrings(if (mutation == .timer or mutation == .veto) "CDPN" else "CDPX", f.calls.items);
        try expect(!f.restarted and !f.posted);
    }
}

test "cancel and network failure permit manual retry without idle polling" {
    var f = Fake{};
    defer f.deinit();
    f.event(true, 2);
    f.event(true, 1);
    f.event(false, 0);
    f.event(true, 2);
    f.operation.?.state = .failed;
    f.event(false, 0);
    f.event(true, 2);
    f.event(false, 0);
    try std.testing.expectEqualStrings("CXCXC", f.calls.items);
    try expect(!f.restarted and !f.posted);
}

test "missing quitReady and failed downloads cannot restart the app" {
    var f = Fake{ .handed_off = false };
    defer f.deinit();
    try f.prepare();
    f.event(false, 1);
    f.operation.?.state = .completed;
    f.event(false, 0);
    try expect(!f.restarted and !f.posted);
    f.event(true, 2);
    f.event(false, 1);
    f.operation.?.state = .failed;
    f.event(false, 0);
    try expect(!f.restarted and !f.posted);
    try std.testing.expectEqualStrings("CDPYCDX", f.calls.items);
}

test "without a wakeup no network request starts and no background work runs when current" {
    var f = Fake{ .timer = false, .available = false };
    defer f.deinit();
    f.event(true, 2);
    try expect(f.calls.items.len == 0 and !f.posted);
    f.timer = true;
    f.event(true, 2);
    f.event(false, 1);
    try expect(!f.posted and !f.restarted);
    try std.testing.expectEqualStrings("C", f.calls.items);
}

test "a cached download still requires a fresh check and restart decision" {
    var f = Fake{ .cached = true };
    defer f.deinit();
    f.event(true, 2);
    f.event(false, 1);
    f.event(false, 0);
    try std.testing.expectEqualStrings("CPN", f.calls.items);
    try expect(!f.restarted and !f.posted);
}

test "a changed selection before approval cannot silently replace the requested update" {
    var f = Fake{};
    defer f.deinit();
    try f.prepare();
    f.target_version = "1.0.3";
    f.event(false, 1);
    try std.testing.expectEqualStrings("CDPX", f.calls.items);
    try expect(!f.restarted and !f.posted and !f.launched);
}

test "only a managed borderless Windows app without another tray needs a host tray" {
    try expect(same(u8, updates.trayLabel(.windows, true, true, "", false), "Show Window"));
    try expect(same(u8, updates.trayLabel(.windows, true, true, "Open Pet", true), "Open Pet"));
    try expect(updates.trayLabel(.windows, false, true, "", false).len == 0);
    try expect(updates.trayLabel(.windows, true, false, "", false).len == 0);
    try expect(updates.trayLabel(.windows, true, true, "", true).len == 0);
    try expect(updates.trayLabel(.linux, true, true, "", false).len == 0);
    try expect(updates.trayLabel(.macos, true, true, "", false).len == 0);
}

test "managed trays remain identifiable without a packaged icon" {
    try expect(same(u8, updates.trayTitle(.macos, true, false, "Pet"), "Pet"));
    try expect(same(u8, updates.trayTitle(.windows, true, false, "Pet"), "Pet"));
    const long_name: [128]u8 = @splat('x');
    try expect(same(u8, updates.trayTitle(.windows, true, true, &long_name), "Updates…"));
    try expect(same(u8, updates.trayTitle(.macos, true, false, ""), "Updates…"));
    try expect(updates.trayTitle(.macos, true, true, "Pet").len == 0);
    try expect(updates.trayTitle(.linux, true, false, "Pet").len == 0);
    try expect(updates.trayTitle(.windows, false, false, "Pet").len == 0);
}

test "tray command precedes Quit, preserves guest items, and yields to collisions" {
    const a = std.testing.allocator;
    var items = [_]updates.TrayItem{.{ .action = "save", .label = "Save", .checked = true }};
    const menu = try updates.trayMenu(a, &items, "", "Updates…");
    defer a.free(menu.json);
    const wire = try std.json.parseFromSlice([]updates.TrayItem, a, menu.json, .{});
    defer wire.deinit();
    try expect(menu.has_update and wire.value.len == 3 and wire.value[0].checked);
    try expect(same(u8, wire.value[1].action, updates.tray_action));
    try expect(same(u8, wire.value[2].action, "@quit"));
    try expect(items[0].checked and same(u8, items[0].label, "Save"));
    for ([_]updates.TrayItem{
        .{ .action = "save", .label = "Updates…" },
        .{ .action = "save", .label = "Cancel Update Check…" },
        .{ .action = updates.tray_action, .label = "Guest command" },
    }) |collision| {
        items[0] = collision;
        const hidden = try updates.trayMenu(a, &items, "Open", "Cancel Update Check…");
        defer a.free(hidden.json);
        try expect(!hidden.has_update);
        const parsed = try std.json.parseFromSlice([]updates.TrayItem, a, hidden.json, .{});
        defer parsed.deinit();
        try expect(parsed.value.len == 3 and same(u8, parsed.value[1].label, collision.label));
    }
}

test "replacing Show and Quit after a tray refresh leaves host strings out of guest storage" {
    const a = std.testing.allocator;
    const show = updates.trayLabel(.windows, true, true, "", false);
    var items: std.ArrayList(updates.TrayItem) = .empty;
    defer items.deinit(a);
    const initial = try updates.trayMenu(a, items.items, show, "Updates…");
    defer a.free(initial.json);
    const defaults = try std.json.parseFromSlice([]updates.TrayItem, a, initial.json, .{});
    defer defaults.deinit();
    try expect(defaults.value.len == 3 and items.items.len == 0);
    try expect(same(u8, defaults.value[0].label, "Show Window") and same(u8, defaults.value[2].label, "Quit"));
    try items.append(a, .{ .label = "Exit", .action = "@quit" });
    try items.append(a, .{ .label = "Restore", .action = "@show", .checked = true });
    for ([_]?[]const u8{ "Updates…", null }) |label| {
        const result = try updates.trayMenu(a, items.items, show, label);
        defer a.free(result.json);
        const wire = try std.json.parseFromSlice([]updates.TrayItem, a, result.json, .{});
        defer wire.deinit();
        const entries = wire.value;
        try expect(result.has_update == (label != null));
        try expect(entries.len == (if (label == null) @as(usize, 2) else 3));
        try expect(same(u8, entries[0].label, "Restore") and entries[0].checked);
        try expect(same(u8, entries[entries.len - 1].label, "Exit"));
        try expect(items.items.len == 2 and same(u8, items.items[0].action, "@quit"));
    }
}

test "dev and mismatched managed endpoints stay disabled even with opt-in" {
    var f = Fake{ .channel = "dev" };
    defer f.deinit();
    try expect(!updates.enabled(f.allocator,
        \\{"managed":{"appId":"app","apiUrl":"fixture"},"buildEnvironment":"dev","managedUpdateControls":true}
    , &f));
    f.channel = "canary";
    try expect(!updates.enabled(f.allocator,
        \\{"managed":{"appId":"app","apiUrl":"other"},"buildEnvironment":"canary","managedUpdateControls":true}
    , &f));
    try expect(f.calls.items.len == 0 and !f.posted);
}

test "declining the download never prepares or approves an update" {
    var f = Fake{};
    defer f.deinit();
    f.event(true, 2);
    f.event(false, 0);
    f.event(false, 1);
    try std.testing.expectEqualStrings("C", f.calls.items);
    try expect(!f.restarted and !f.posted and !f.launched);
}
