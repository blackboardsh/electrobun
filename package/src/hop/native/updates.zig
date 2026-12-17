// Commands operate only on the configuration derived from the running bundle.
// The guest cannot set the update authority, channel, executable or helper.
const std = @import("std");
const eb = @import("electrobun");

// Return one coherent snapshot. Never repeat a command to measure its reply.
const Reply = struct {
    bytes: []u8,
    length: usize = 0,

    fn field(self: *Reply, value: []const u8) !void {
        if (self.bytes.len - self.length < 4 + value.len) return error.ResponseTooLarge;
        std.mem.writeInt(u32, self.bytes[self.length..][0..4], @intCast(value.len), .little);
        self.length += 4;
        @memcpy(self.bytes[self.length..][0..value.len], value);
        self.length += value.len;
    }
};

pub fn handle(core: *eb.Core, action: i32, operation: []const u8, approval: []const u8, bytes: []u8) !i32 {
    var reply = Reply{ .bytes = bytes };
    if (action == 10) {
        const cursor = try std.fmt.parseInt(u64, operation, 10);
        const events = try core.updaterGetEvents(cursor, 1);
        defer events.deinit();
        if (events.value.entries.len == 0) return 0;
        const event = events.value.entries[0];
        var number: [48]u8 = undefined;
        try reply.field(try std.fmt.bufPrint(&number, "{d}", .{events.value.nextSequence}));
        try reply.field(if (events.value.overflow) "1" else "");
        try reply.field(event.operationId orelse "");
        try reply.field(event.status);
        try reply.field(event.message);
        const details = event.details orelse eb.UpdaterEventDetails{};
        try reply.field(if (details.progress) |value| try std.fmt.bufPrint(&number, "{d}", .{value}) else "");
        try reply.field(details.errorMessage orelse "");
    } else if (action == 9) {
        const snapshot = try core.updaterGetState();
        defer snapshot.deinit();
        for (snapshot.value.operations) |op| {
            if (!std.mem.eql(u8, op.operationId, operation)) continue;
            try reply.field(op.operation);
            try reply.field(@tagName(op.state));
            try reply.field(op.@"error" orelse if (op.updateInfo) |info| info.@"error" else "");
            try reply.field(if (op.updateInfo) |info| info.version else "");
            try reply.field(if (op.updateInfo != null and op.updateInfo.?.updateAvailable) "1" else "");
            try reply.field(if (op.updateInfo != null and op.updateInfo.?.updateReady) "1" else "");
            break;
        }
    } else if (action == 1) {
        const snapshot = try core.updaterGetState();
        defer snapshot.deinit();
        const state = snapshot.value;
        try reply.field(state.localInfo.version);
        try reply.field(state.localInfo.channel);
        try reply.field(state.operationId orelse "");
        try reply.field(state.operation orelse "");
        try reply.field(@tagName(state.operationState));
        try reply.field(state.updateInfo.version);
        try reply.field(if (state.approval) |v| v.id else "");
        try reply.field(if (state.approval) |v| v.preparedHash else "");
        try reply.field(if (state.updateInfo.updateAvailable) "1" else "");
        try reply.field(if (state.updateInfo.updateReady) "1" else "");
        try reply.field(if (state.quitReady) "1" else "");
        var message = state.updateInfo.@"error";
        if (state.operationId) |id| {
            for (state.operations) |op| {
                if (std.mem.eql(u8, op.operationId, id)) {
                    message = op.@"error" orelse message;
                    break;
                }
            }
        }
        try reply.field(message);
    } else {
        const result = switch (action) {
            2 => try core.updaterCheck(),
            3 => try core.updaterDownload(),
            4 => try core.updaterRequestApply(),
            5, 6 => try core.updaterApproveApply(operation, approval, action == 5),
            7 => try core.updaterCancel(operation),
            8 => try core.updaterReconcile(),
            else => return error.InvalidAction,
        };
        defer result.deinit();
        try reply.field(if (result.value.accepted) "1" else "");
        try reply.field(result.value.operationId orelse "");
        try reply.field(result.value.@"error" orelse "");
    }
    return @intCast(reply.length);
}

test "Spark updater rejects invalid commands before accessing core" {
    var core: eb.Core = undefined;
    try std.testing.expectError(error.InvalidAction, handle(&core, 11, "", "", &.{}));
}
test "Spark updater encodes byte lengths and refuses truncated output" {
    var bytes: [6]u8 = undefined;
    var reply = Reply{ .bytes = &bytes };
    try reply.field("π");
    try std.testing.expectEqualSlices(u8, "\x02\x00\x00\x00π", &bytes);
    try std.testing.expectError(error.ResponseTooLarge, reply.field(""));
}
