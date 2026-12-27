// Linked exclusively into the macOS acceptance fixture. Drive the actual app
// menu and return scripted answers at the modal boundary, never at Core APIs.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
extern fn recordDecision(event: [*:0]const u8) void;
extern fn chooseUpdates() void;

var step: usize = 0;
var backend: *eb.Core = undefined;
pub fn start(core: *eb.Core) void {
    backend = core;
    recordDecision("mounted");
    loop.post(400, null, open);
}

fn open(_: ?*anyopaque) callconv(.c) void {
    chooseUpdates();
}

fn stop(_: ?*anyopaque) callconv(.c) void {
    backend.stopEventLoop() catch fail();
}

fn fail() noreturn {
    recordDecision("failed");
    std.process.exit(2);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Prompt = struct {
    message: []const u8,
    buttons: []const []const u8,
};
const home: Prompt = .{ .message = "Installed version 1.0.0 (stable)", .buttons = &.{ "Close", "Copy installation ID", "Check for Updates" } };
const download: Prompt = .{ .message = "Installed version 1.0.0. Download version 1.0.1?", .buttons = &.{ "Not now", "Download" } };
const restart: Prompt = .{ .message = "Update from 1.0.0 to 1.0.1 and restart now? Unsaved changes will be lost.", .buttons = &.{ "Not now", "Install and Restart" } };
const Decision = struct { prompt: Prompt, choice: c_int, event: [:0]const u8 };
const script = [_]Decision{
    .{ .prompt = home, .choice = 2, .event = "check" },
    .{ .prompt = download, .choice = 0, .event = "later" },
    .{ .prompt = home, .choice = 2, .event = "retry" },
    .{ .prompt = download, .choice = 1, .event = "download" },
    .{ .prompt = restart, .choice = 0, .event = "defer" },
    .{ .prompt = home, .choice = 2, .event = "recheck" },
    .{ .prompt = restart, .choice = 1, .event = "approve" },
};

const after = [_]Decision{
    .{ .prompt = .{ .message = "Installed version 1.0.1 (stable)", .buttons = home.buttons }, .choice = 2, .event = "updated" },
    .{ .prompt = .{ .message = "No update available.", .buttons = &.{"OK"} }, .choice = 0, .event = "current" },
};

pub fn answer(core: *eb.Core, options: eb.MessageBoxOptions) !c_int {
    if (!eq(options.title, "App Updates") or options.default_id != 0 or options.cancel_id != 0) fail();
    const state = try core.updaterGetState();
    defer state.deinit();
    const updated = eq(state.value.localInfo.version, "1.0.1");
    const decisions: []const Decision = if (updated) &after else &script;
    if (step >= decisions.len) fail();
    const item = decisions[step];
    if (!eq(options.message, item.prompt.message) or item.prompt.buttons.len != options.buttons.len) fail();
    for (options.buttons, item.prompt.buttons) |button, expected| if (!eq(button, expected)) fail();
    step += 1;
    recordDecision(item.event.ptr);
    if (updated and step == after.len) loop.post(100, null, stop) else if (item.choice == 0) loop.post(500, null, open);
    return item.choice;
}
