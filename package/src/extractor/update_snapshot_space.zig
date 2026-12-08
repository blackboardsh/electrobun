//! Advisory free-space information for the directory holding an update snapshot.
//! Queries use an already-open directory so aliases and mount points resolve to
//! the same filesystem as subsequent handle-relative snapshot writes.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const windows = std.os.windows;

// Keep platform libc struct layouts in C; this Zig version has no @cImport.
extern "c" fn electrobun_update_snapshot_space(
    fd: c_int,
    available_units: *u64,
    fragment_size: *u64,
    volume_id: *u64,
    volume_id_known: *c_int,
) c_int;

pub const VolumeSpace = struct {
    available_bytes: u64,
    /// Unknown identity must be treated conservatively when reserving space
    /// shared by the snapshot and the destination stage.
    volume_id: ?u64,
};

/// An unavailable advisory probe does not prevent attempting the update.
/// Callers must still handle real write failures after a successful probe.
pub fn query(io: Io, directory: Io.Dir) Io.Cancelable!?VolumeSpace {
    try io.checkCancel();
    const result = switch (builtin.os.tag) {
        .windows => queryWindows(directory),
        .macos, .linux => queryPosix(directory),
        else => null,
    };
    try io.checkCancel();
    return result;
}

fn availableBytes(allocation_units: anytype, sectors_per_unit: anytype, bytes_per_sector: anytype) ?u64 {
    const units = std.math.cast(u64, allocation_units) orelse return null;
    const sectors = std.math.cast(u64, sectors_per_unit) orelse return null;
    const bytes = std.math.cast(u64, bytes_per_sector) orelse return null;
    if (sectors == 0 or bytes == 0) return null;
    const unit_size = @mulWithOverflow(sectors, bytes);
    if (unit_size[1] != 0) return null;
    const available = @mulWithOverflow(units, unit_size[0]);
    if (available[1] != 0) return null;
    return available[0];
}

fn queryPosix(directory: Io.Dir) ?VolumeSpace {
    var available_units: u64 = 0;
    var fragment_size: u64 = 0;
    var volume_id: u64 = 0;
    var volume_id_known: c_int = 0;
    if (electrobun_update_snapshot_space(
        directory.handle,
        &available_units,
        &fragment_size,
        &volume_id,
        &volume_id_known,
    ) == 0) return null;
    return .{
        .available_bytes = availableBytes(available_units, @as(u64, 1), fragment_size) orelse return null,
        .volume_id = if (volume_id_known != 0) volume_id else null,
    };
}

// FILE_FS_FULL_SIZE_INFORMATION and FILE_ID_INFORMATION are absent from this
// Zig version's Windows types; their query functions and class enums exist.
const FullSizeInformation = extern struct {
    TotalAllocationUnits: i64,
    CallerAvailableAllocationUnits: i64,
    ActualAvailableAllocationUnits: i64,
    SectorsPerAllocationUnit: u32,
    BytesPerSector: u32,
};

const IdInformation = extern struct {
    VolumeSerialNumber: u64,
    FileId: [16]u8,
};

fn queryWindows(directory: Io.Dir) ?VolumeSpace {
    var status: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    var space: FullSizeInformation = std.mem.zeroes(FullSizeInformation);
    if (windows.ntdll.NtQueryVolumeInformationFile(
        directory.handle,
        &status,
        &space,
        @sizeOf(FullSizeInformation),
        .FullSize,
    ) != .SUCCESS or status.Information < @sizeOf(FullSizeInformation)) return null;
    const available = availableBytes(
        space.CallerAvailableAllocationUnits,
        space.SectorsPerAllocationUnit,
        space.BytesPerSector,
    ) orelse return null;

    var id: IdInformation = std.mem.zeroes(IdInformation);
    status = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    const volume_id: ?u64 = if (windows.ntdll.NtQueryInformationFile(
        directory.handle,
        &status,
        &id,
        @sizeOf(IdInformation),
        .Id,
    ) == .SUCCESS and status.Information >= @sizeOf(IdInformation) and id.VolumeSerialNumber != 0)
        id.VolumeSerialNumber
    else
        null;
    return .{ .available_bytes = available, .volume_id = volume_id };
}

test "snapshot space uses a real opened directory on supported platforms" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos and builtin.os.tag != .linux)
        return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const space = (try query(std.testing.io, tmp.dir)) orelse return error.MissingVolumeSpace;
    try std.testing.expect(space.available_bytes > 0);
    try std.testing.expect(space.volume_id != null);
}

test "snapshot space directory aliases retain their physical volume identity" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos and builtin.os.tag != .linux)
        return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "child", .default_dir);
    var alias = try tmp.dir.openDir(io, "child/..", .{});
    defer alias.close(io);
    const direct_space = (try query(io, tmp.dir)) orelse return error.MissingVolumeSpace;
    const alias_space = (try query(io, alias)) orelse return error.MissingVolumeSpace;
    try std.testing.expect(direct_space.volume_id != null);
    try std.testing.expectEqual(direct_space.volume_id, alias_space.volume_id);
}

test "snapshot space calculates caller units and rejects malformed or overflowing sizes" {
    try std.testing.expectEqual(@as(?u64, 3 * 8 * 512), availableBytes(@as(i64, 3), @as(u32, 8), @as(u32, 512)));
    try std.testing.expectEqual(@as(?u64, 0), availableBytes(@as(i64, 0), @as(u32, 8), @as(u32, 512)));
    try std.testing.expectEqual(@as(?u64, null), availableBytes(@as(i64, -1), @as(u32, 8), @as(u32, 512)));
    try std.testing.expectEqual(@as(?u64, null), availableBytes(@as(i64, 1), @as(u32, 0), @as(u32, 512)));
    try std.testing.expectEqual(@as(?u64, null), availableBytes(@as(i64, 1), @as(u32, 8), @as(u32, 0)));
    try std.testing.expectEqual(@as(?u64, null), availableBytes(@as(u64, 1), std.math.maxInt(u64), @as(u64, 2)));
    try std.testing.expectEqual(@as(?u64, null), availableBytes(std.math.maxInt(u64), @as(u64, 2), @as(u64, 1)));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), availableBytes(std.math.maxInt(u64), @as(u64, 1), @as(u64, 1)));
}

test "snapshot space unavailable native handle is an advisory fallback" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos and builtin.os.tag != .linux)
        return error.SkipZigTest;
    const invalid: Io.Dir = .{ .handle = if (builtin.os.tag == .windows) windows.INVALID_HANDLE_VALUE else -1 };
    try std.testing.expectEqual(@as(?VolumeSpace, null), try query(std.testing.io, invalid));
}

test "snapshot space propagates cancellation before and after native probes" {
    const Cancellation = struct {
        remaining_checks: usize,

        fn check(context: ?*anyopaque) Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.remaining_checks == 0) return error.Canceled;
            self.remaining_checks -= 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable = std.testing.io.vtable.*;
    vtable.checkCancel = Cancellation.check;
    var canceled: Cancellation = .{ .remaining_checks = 0 };
    const io: Io = .{ .userdata = &canceled, .vtable = &vtable };
    try std.testing.expectError(error.Canceled, query(io, tmp.dir));
    canceled.remaining_checks = 1;
    try std.testing.expectError(error.Canceled, query(io, tmp.dir));
}
