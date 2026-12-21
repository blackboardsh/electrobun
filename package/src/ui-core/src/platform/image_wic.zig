//! Decode a memory-backed first frame with Windows Imaging Component. This
//! uses the installed WebP codec without starting a browser or opening paths.
const std = @import("std");
const win = std.os.windows;
const GUID = win.GUID;
const Error = @import("../image/webp.zig").Error;
const unavailable = error.WebPUnavailable;
const invalid = error.InvalidImage;
const clsid_factory = GUID.parse("{cacaf262-9370-4615-a13b-9f5539da4c0a}");
const iid_factory = GUID.parse("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}");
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

pub fn decode(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32) Error!@import("../image/common.zig").Decoded {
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

    // IWICImagingFactory::CreateDecoderFromStream, WICDecodeMetadataCacheOnDemand.
    const open = factory.method(4, fn (Ref, Ref, ?*const GUID, u32, *Ref) callconv(.winapi) i32);
    var decoder: Ref = undefined;
    const result = open(factory, stream, null, 0, &decoder);
    if (result < 0) return switch (@as(u32, @bitCast(result))) {
        0x88982f50 => unavailable, // WINCODEC_ERR_COMPONENTNOTFOUND
        else => invalid,
    };
    defer decoder.release();

    // IWICBitmapDecoder::GetFrame, IWICBitmapSource::GetSize and CopyPixels.
    const getFrame = decoder.method(13, fn (Ref, u32, *Ref) callconv(.winapi) i32);
    var frame: Ref = undefined;
    if (getFrame(decoder, 0, &frame) < 0) return invalid;
    defer frame.release();
    var width: u32 = 0;
    var height: u32 = 0;
    const getSize = frame.method(3, fn (Ref, *u32, *u32) callconv(.winapi) i32);
    if (getSize(frame, &width, &height) < 0 or width != w or height != h) return invalid;
    var source: Ref = undefined;
    if (convert(&pixel_format_prgba, frame, &source) < 0) return invalid;
    defer source.release();
    const copyPixels = source.method(7, fn (Ref, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) i32);
    const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
    errdefer gpa.free(out);
    if (copyPixels(source, null, w * 4, @intCast(out.len), out.ptr) < 0) return invalid;
    return .{ .w = w, .h = h, .px = out };
}
