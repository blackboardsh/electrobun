// A host-only command. No guest event, signal, timer, storage or menu is used.
// Native dialogs can pump the event loop, so each decision is checked again
// against the core snapshot before proceeding.
const std = @import("std");
const eb = @import("electrobun");

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn conflicts(module: []const u8, name: []const u8) bool {
    return same(module, "hop") and (same(name, "updater") or same(name, "onQuitRequested") or
        (@import("builtin").os.tag != .windows and same(name, "setApplicationMenu")));
}

pub const tray_action = "@spark-managed-update";

// Borderless Win32 windows have no Alt+Space menu. Only supply a tray
// when the app opted into host controls and hasn't created its own.
pub fn trayLabel(os: std.Target.Os.Tag, managed: bool, borderless: bool, guest_label: []const u8, custom_tray: bool) []const u8 {
    if (os == .windows and managed and borderless and guest_label.len == 0 and !custom_tray) return "Show Window";
    return guest_label;
}

// The native Windows tray falls back to a generic icon. Give it a tooltip
// so two apps without icons can be distinguished. A macOS status item
// with neither an image nor a title has no visible click target.
pub fn trayTitle(os: std.Target.Os.Tag, managed: bool, icon_present: bool, name: []const u8) []const u8 {
    if (!managed) return "";
    switch (os) {
        .windows => {},
        .macos => if (icon_present) return "",
        else => return "",
    }
    // NOTIFYICONDATAW.szTip has room for 127 UTF-16 units and a terminator.
    if (name.len == 0 or name.len > 127 or std.mem.findScalar(u8, name, 0) != null) return "Updates…";
    return name;
}

pub const TrayItem = struct { label: []const u8, action: []const u8, checked: bool = false, enabled: bool = true };

// The guest owns every string in its mutable item list. Write host commands
// straight to the wire so a later checkbox update can only replace guest data.
pub fn trayMenu(allocator: std.mem.Allocator, items: []const TrayItem, show: []const u8, update: ?[]const u8) !struct { json: [:0]u8, has_update: bool } {
    var open = TrayItem{ .label = show, .action = "@show" };
    var quit = TrayItem{ .label = "Quit", .action = "@quit" };
    var command = update;
    for (items) |item| {
        if (same(item.action, open.action)) open = item;
        if (same(item.action, quit.action)) quit = item;
        if (command) |label| {
            if (same(item.action, tray_action) or same(item.label, "Updates…") or same(item.label, label)) command = null;
        }
    }
    if (command) |label| {
        if (same(show, "Updates…") or same(show, label)) command = null;
    }
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    var json: std.json.Stringify = .{ .writer = &buffer.writer };
    try json.beginArray();
    if (show.len != 0) try json.write(open);
    for (items) |item| {
        if (same(item.action, quit.action) or (show.len != 0 and same(item.action, open.action))) continue;
        try json.write(item);
    }
    if (command) |label| try json.write(TrayItem{ .label = label, .action = tray_action });
    try json.write(quit);
    try json.endArray();
    return .{ .json = try buffer.toOwnedSliceSentinel(0), .has_update = command != null };
}

const Build = struct {
    managedUpdateControls: bool = false,
    managed: eb.UpdaterManagedInfo,
    buildEnvironment: []const u8,
    updateAuthority: []const u8 = "direct",
};

pub fn enabled(allocator: std.mem.Allocator, bytes: []const u8, core: anytype) bool {
    const build = std.json.parseFromSlice(Build, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return false;
    defer build.deinit();
    const b = build.value;
    if (!b.managedUpdateControls or !same(b.updateAuthority, "direct") or
        !(same(b.buildEnvironment, "canary") or same(b.buildEnvironment, "stable"))) return false;
    const snapshot = core.updaterGetState() catch return false;
    defer snapshot.deinit();
    const local = snapshot.value.localInfo;
    const managed = local.managed orelse return false;
    const endpoint = managed.apiUrl orelse return false;
    return local.version.len > 0 and local.hash.len > 0 and managed.appId.len > 0 and same(managed.appId, b.managed.appId) and
        endpoint.len > 0 and same(endpoint, b.managed.apiUrl orelse return false) and
        same(local.updateAuthority orelse return false, "direct") and same(local.channel, b.buildEnvironment);
}

const Phase = enum { idle, check, download, requestApply, handoff, quitting };

fn dialog(core: anytype, message: []const u8, buttons: []const []const u8) !c_int {
    return core.showMessageBox(.{
        .title = "App Updates",
        .message = message,
        .buttons = buttons,
        .default_id = 0,
        .cancel_id = 0,
    });
}

fn notify(core: anytype, message: []const u8) void {
    _ = dialog(core, message, &.{"OK"}) catch {};
}

fn accepted(result: eb.UpdaterRequestResult) ![]const u8 {
    const id = result.operationId orelse return error.RequestRejected;
    if (!result.accepted or result.@"error" != null or id.len != 32) return error.RequestRejected;
    return id;
}

pub const Controller = struct {
    phase: Phase = .idle,
    operation: [32]u8 = undefined,
    // Remember the checked selection across asynchronous download and apply.
    target: [512]u8 = undefined,
    target_len: usize = 0,
    ticks: usize = 0,
    busy: bool = false,

    pub fn label(self: *const Controller) [:0]const u8 {
        return switch (self.phase) {
            .idle => "Updates…",
            .check => "Cancel Update Check…",
            .download => "Cancel Update Download…",
            .requestApply => "Cancel Update Preparation…",
            .handoff, .quitting => "Restarting…",
        };
    }

    // Host.arm is idempotent and coalesces one-shot wakes. Acquire a wake
    // before starting work, especially before irreversible helper handoff.
    pub fn run(self: *Controller, host: anytype, click: bool) void {
        if (self.busy or self.phase == .quitting) return;
        self.busy = true;
        defer self.busy = false;
        self.step(host, click) catch {
            const message = switch (self.phase) {
                .idle => "Could not complete this request. Try again from the installed app.",
                .check => "Update check failed. Check your connection and try again.",
                .download => "Could not download and verify the update. Check your connection and disk space, then retry.",
                .requestApply => "Could not verify the prepared update. Check for updates again.",
                .handoff, .quitting => "Could not confirm restart. Reopen the app and check its version.",
            };
            self.cancel(host.core);
            notify(host.core, message);
        };
        if (self.phase != .idle and self.phase != .quitting and !host.arm()) {
            self.cancel(host.core);
            notify(host.core, "Could not monitor the update. Reopen the app to check its version.");
        }
    }

    fn cancel(self: *Controller, core: anytype) void {
        if (self.phase == .check or self.phase == .download or self.phase == .requestApply) {
            if (core.updaterCancel(&self.operation)) |reply| reply.deinit() else |_| {}
        }
        self.phase = .idle;
    }

    fn start(self: *Controller, host: anytype, phase: Phase) !void {
        if (!host.arm()) return error.NoTimer;
        const response = switch (phase) {
            .check => try host.core.updaterCheck(),
            .download => try host.core.updaterDownload(),
            .requestApply => try host.core.updaterRequestApply(),
            else => unreachable,
        };
        defer response.deinit();
        const id = try accepted(response.value);
        @memcpy(&self.operation, id);
        self.phase = phase;
        self.ticks = 0;
    }

    fn step(self: *Controller, host: anytype, click: bool) !void {
        const core = host.core;
        if (self.phase == .idle) {
            if (!click) return;
            const snapshot = try core.updaterGetState();
            defer snapshot.deinit();
            const local = snapshot.value.localInfo;
            var buf: [256]u8 = undefined;
            const prompt = try std.fmt.bufPrint(&buf, "Installed version {s} ({s})", .{ local.version, local.channel });
            switch (try dialog(core, prompt, &.{ "Close", "Copy installation ID", "Check for Updates" })) {
                1 => {
                    if (try dialog(core, "Share this private ID only with the developer for an invitation. Clear your clipboard afterwards.", &.{ "Cancel", "Copy ID" }) != 1) return;
                    const id = (try core.getInstallationId()) orelse return error.MissingInstallation;
                    defer core.allocator.free(id);
                    if (id.len != 32) return error.InvalidInstallation;
                    try core.clipboardWriteText(id);
                    notify(core, "Installation ID copied.");
                },
                2 => try self.start(host, .check),
                else => {},
            }
            return;
        }
        if (click) {
            if (self.phase != .handoff and try dialog(core, "Stop the current update operation?", &.{ "Keep going", "Cancel update" }) == 1)
                self.cancel(core);
            return;
        }
        self.ticks += 1;
        if (self.ticks > 3600) return error.Timeout; // 30 min, including the core's 25 min preparation budget.
        const snapshot = try core.updaterGetState();
        defer snapshot.deinit();
        const state = snapshot.value;
        const kind = if (self.phase == .handoff) "requestApply" else @tagName(self.phase);
        const op = for (state.operations) |record| {
            if (same(record.operationId, &self.operation)) break record;
        } else return error.NoOperation;
        if (!same(op.operation, kind) or op.@"error" != null) return error.UnexpectedOperation;
        if (op.state == .queued or op.state == .running) return;
        if (!same(state.operationId orelse "", &self.operation) or state.operationState != op.state or
            !same(state.operation orelse "", kind)) return error.StaleOperation;
        if (self.phase == .handoff) {
            if (op.state != .completed or !state.quitReady or state.updateInfo.@"error".len != 0 or !host.canRestart()) return error.NoHandoff;
            self.phase = .quitting;
            host.quit();
            return;
        }
        if (state.quitReady or state.updateInfo.@"error".len != 0) return error.InvalidState;
        const info = state.updateInfo;
        if (info.updateAvailable) {
            if (info.version.len == 0 or info.hash.len == 0) return error.MissingTarget;
            var buf: [512]u8 = undefined;
            const target = try std.fmt.bufPrint(&buf, "{d}:{s}{s}", .{ info.version.len, info.version, info.hash });
            if (self.phase == .check) {
                @memcpy(self.target[0..target.len], target);
                self.target_len = target.len;
            } else if (!same(target, self.target[0..self.target_len])) return error.ChangedTarget;
        } else if (self.phase != .check) return error.MissingTarget;
        if (self.phase == .requestApply) return self.confirm(host, state);
        if (op.state != .completed) return error.OperationFailed;
        if (self.phase == .download and !info.updateReady) return error.NotPrepared;
        self.phase = .idle;
        if (!state.updateInfo.updateAvailable) {
            notify(core, "No update available.");
            return;
        }
        if (state.updateInfo.updateReady) return self.start(host, .requestApply);
        var buf: [256]u8 = undefined;
        const message = try std.fmt.bufPrint(&buf, "Installed version {s}. Download version {s}?", .{ state.localInfo.version, info.version });
        if (try dialog(core, message, &.{ "Not now", "Download" }) != 1) return;
        const fresh = try core.updaterGetState();
        defer fresh.deinit();
        if (!same(fresh.value.operationId orelse "", &self.operation) or fresh.value.operationState != .completed or
            !same(fresh.value.operation orelse "", "check") or !sameUpdate(state, fresh.value)) return error.StaleOperation;
        try self.start(host, .download);
    }

    fn sameUpdate(before: eb.UpdaterState, after: eb.UpdaterState) bool {
        return after.updateInfo.updateAvailable and !after.quitReady and after.updateInfo.@"error".len == 0 and
            same(before.updateInfo.hash, after.updateInfo.hash) and same(before.updateInfo.version, after.updateInfo.version);
    }

    fn confirm(self: *Controller, host: anytype, state: eb.UpdaterState) !void {
        const core = host.core;
        const approval = state.approval orelse return error.NoApproval;
        if (state.operationState != .awaitingApproval or !state.updateInfo.updateReady or
            !state.updateInfo.updateAvailable or state.updateInfo.version.len == 0 or
            approval.id.len != 32 or approval.preparedHash.len != 64) return error.InvalidApproval;
        var buf: [256]u8 = undefined;
        const message = try std.fmt.bufPrint(&buf, "Update from {s} to {s} and restart now? Unsaved changes will be lost.", .{ state.localInfo.version, state.updateInfo.version });
        const approved = try dialog(core, message, &.{ "Not now", "Install and Restart" }) == 1;
        const fresh = try core.updaterGetState();
        defer fresh.deinit();
        const now = fresh.value;
        const token = now.approval orelse return error.NoApproval;
        if (!same(now.operationId orelse "", &self.operation) or !same(now.operation orelse "", "requestApply") or
            now.operationState != .awaitingApproval or !sameUpdate(state, now) or !now.updateInfo.updateReady or
            !same(approval.id, token.id) or !same(approval.preparedHash, token.preparedHash)) return error.StaleApproval;
        const allow = approved and host.canRestart() and host.arm();
        const reply = try core.updaterApproveApply(&self.operation, token.id, allow);
        defer reply.deinit();
        if (!same(try accepted(reply.value), &self.operation)) return error.BadApproval;
        self.phase = if (allow) .handoff else .idle;
        self.ticks = 0;
        if (approved and !allow) notify(core, "Restart unavailable. Save your work, close other app windows and try again.");
    }
};
