//! Decode a memory-backed first frame with Windows Imaging Component. This
//! uses the installed WebP codec without starting a browser or opening paths.
const std = @import("std");
const win = std.os.windows;
const GUID = win.GUID;
const Error = @import("../image/webp.zig").Error;
const Decoded = @import("../image/common.zig").Decoded;
const unavailable = error.WebPUnavailable;
const invalid = error.InvalidImage;
const clsid_factory = GUID.parse("{cacaf262-9370-4615-a13b-9f5539da4c0a}");
const iid_factory = GUID.parse("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}");
const container_webp = GUID.parse("{e094b0e2-67f2-45b3-b0ea-115337ca7cf3}");
const pixel_format_prgba = GUID.parse("{3cc4a650-a527-4d37-a916-3142c7ebedba}");

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?win.HMODULE;
extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?win.FARPROC;

fn system(comptime name: []const u8) Error!win.HMODULE {
    // LOAD_LIBRARY_SEARCH_SYSTEM32 only. The current directory can be a project.
    return LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral(name), null, 0x800) orelse unavailable;
}

fn proc(module: win.HMODULE, comptime name: [:0]const u8, comptime T: type) Error!*const T {
    return @ptrCast(@alignCast(GetProcAddress(module, name.ptr) orelse return unavailable));
}

const Interface = extern struct {
    table: [*]const *const anyopaque,

    fn method(self: *Interface, comptime slot: usize, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.table[slot]));
    }
    fn release(self: *Interface) void {
        _ = self.method(2, fn (*Interface) callconv(.winapi) u32)(self);
    }
};
const Ref = *Interface;

pub fn decode(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32) Error!Decoded {
    return decodeFormat(gpa, data, w, h, &container_webp);
}

fn check(hr: i32, stage: enum { discovery, stream }) Error!void {
    if (hr >= 0) return;
    return switch (@as(u32, @bitCast(hr))) {
        0x8007000e => error.OutOfMemory, // E_OUTOFMEMORY
        // A registered decoder can still depend on a missing codec extension.
        0x80040154, // REGDB_E_CLASSNOTREG
        0x8007007e, // HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND)
        0x88982f50, // WINCODEC_ERR_COMPONENTNOTFOUND
        0x88982f8b, // WINCODEC_ERR_COMPONENTINITIALIZEFAILURE
        => unavailable,
        // Discovery has no stream. UNKNOWNIMAGEFORMAT there means no decoder
        // for the container. Once reading a stream it means bad image data.
        else => if (stage == .discovery) unavailable else invalid,
    };
}

fn decodeFormat(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32, format: *const GUID) Error!Decoded {
    if (data.len > std.math.maxInt(u32)) return invalid;
    const ole = try system("ole32.dll");
    defer _ = FreeLibrary(ole);
    const shell = try system("shlwapi.dll");
    defer _ = FreeLibrary(shell);
    const codecs = try system("windowscodecs.dll");
    defer _ = FreeLibrary(codecs);

    const init = try proc(ole, "CoInitializeEx", fn (?*anyopaque, u32) callconv(.winapi) i32);
    const uninit = try proc(ole, "CoUninitialize", fn () callconv(.winapi) void);
    const create = try proc(ole, "CoCreateInstance", fn (*const GUID, ?Ref, u32, *const GUID, *Ref) callconv(.winapi) i32);
    const memoryStream = try proc(shell, "SHCreateMemStream", fn ([*]const u8, u32) callconv(.winapi) ?Ref);
    const convert = try proc(codecs, "WICConvertBitmapSource", fn (*const GUID, Ref, *Ref) callconv(.winapi) i32);

    const hr = init(null, 0); // COINIT_MULTITHREADED; tolerate a pre-existing STA.
    if (hr < 0 and @as(u32, @bitCast(hr)) != 0x80010106) return unavailable;
    defer if (hr >= 0) uninit();

    var factory: Ref = undefined;
    if (create(&clsid_factory, null, 1, &iid_factory, &factory) < 0) return unavailable;
    defer factory.release();
    const stream = memoryStream(data.ptr, @intCast(data.len)) orelse return error.OutOfMemory;
    defer stream.release();

    // IWICImagingFactory::CreateDecoder takes the container identified by
    // inspect(). Separate codec discovery from IWICBitmapDecoder::Initialize,
    // where a registered decoder can reject malformed bytes.
    const find = factory.method(7, fn (Ref, *const GUID, ?*const GUID, *Ref) callconv(.winapi) i32);
    var decoder: Ref = undefined;
    try check(find(factory, format, null, &decoder), .discovery);
    defer decoder.release();
    const initialize = decoder.method(4, fn (Ref, Ref, u32) callconv(.winapi) i32);
    try check(initialize(decoder, stream, 0), .stream); // WICDecodeMetadataCacheOnDemand

    // IWICBitmapDecoder::GetFrame, IWICBitmapSource::GetSize and CopyPixels.
    const getFrame = decoder.method(13, fn (Ref, u32, *Ref) callconv(.winapi) i32);
    var frame: Ref = undefined;
    try check(getFrame(decoder, 0, &frame), .stream);
    defer frame.release();
    var width: u32 = 0;
    var height: u32 = 0;
    const getSize = frame.method(3, fn (Ref, *u32, *u32) callconv(.winapi) i32);
    try check(getSize(frame, &width, &height), .stream);
    if (width != w or height != h) return invalid;
    var source: Ref = undefined;
    try check(convert(&pixel_format_prgba, frame, &source), .stream);
    defer source.release();
    const copyPixels = source.method(7, fn (Ref, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) i32);
    const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
    errdefer gpa.free(out);
    try check(copyPixels(source, null, w * 4, @intCast(out.len), out.ptr), .stream);
    return .{ .w = w, .h = h, .px = out };
}

test "WebP WIC distinguishes missing codecs, invalid streams and allocation errors" {
    const t = std.testing;
    const unknown: i32 = @bitCast(@as(u32, 0x88982f07));
    try check(0, .discovery);
    try check(1, .stream);
    try t.expectError(unavailable, check(unknown, .discovery));
    try t.expectError(invalid, check(unknown, .stream));
    try t.expectError(invalid, check(@bitCast(@as(u32, 0x88982f60)), .stream)); // WINCODEC_ERR_BADIMAGE
    try t.expectError(unavailable, check(@bitCast(@as(u32, 0x88982f50)), .discovery));
    try t.expectError(unavailable, check(@bitCast(@as(u32, 0x80040154)), .stream));
    try t.expectError(error.OutOfMemory, check(@bitCast(@as(u32, 0x8007000e)), .discovery));
    try t.expectError(error.OutOfMemory, check(@bitCast(@as(u32, 0x8007000e)), .stream));
}

test "WebP WIC memory stream and pixel conversion with the built-in BMP decoder" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // Exercise the entire COM path even on Windows Server without WebP.
    const t = std.testing;
    const bmp = GUID.parse("{0af1d87e-fcfe-4188-bdeb-a7906471cbe3}");
    const bytes = @import("testdata").images.rgb24_bmp;
    const unknown = GUID.parse("{00000000-0000-0000-0000-000000000001}");
    try t.expectError(unavailable, decodeFormat(t.allocator, bytes, 37, 29, &unknown));
    const img = try decodeFormat(t.allocator, bytes, 37, 29, &bmp);
    defer t.allocator.free(img.px);
    const expected = @import("image_portable.zig").decode(t.allocator, bytes) orelse return invalid;
    defer t.allocator.free(expected.px);
    try t.expectEqualSlices(u8, expected.px, img.px);
    try t.expectError(invalid, decodeFormat(t.allocator, bytes[0..14], 37, 29, &bmp));
    try t.expectError(invalid, decodeFormat(t.allocator, bytes, 36, 29, &bmp));
    try t.expectError(error.OutOfMemory, decodeFormat(t.failing_allocator, bytes, 37, 29, &bmp));
}
