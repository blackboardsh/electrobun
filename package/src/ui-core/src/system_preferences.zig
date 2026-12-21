//! Native appearance and motion preferences for a GPU UI host.
//!
//! Call read(.{}) once after platform initialization. Re-read using the
//! previous value on activation or the host's existing settings timer, even
//! when the app overrides the color scheme. No observers or timers are
//! retained. This query never dispatches synchronously to another UI thread.
const std = @import("std");
const builtin = @import("builtin");
const dynlib = @import("platform/dynlib.zig");

pub const Preferences = struct {
    light: bool = false,
    reduced_motion: bool = false,

    /// Returns true only when the host needs to republish preferences.
    pub fn refresh(self: *Preferences) bool {
        const next = read(self.*);
        if (std.meta.eql(self.*, next)) return false;
        self.* = next;
        return true;
    }
};

/// Each missing preference preserves its own fallback, so transient native
/// failures cannot flip an existing theme or re-enable motion.
pub fn read(fallback: Preferences) Preferences {
    if (comptime !builtin.link_libc) return fallback;
    const sample: Sample = switch (builtin.os.tag) {
        .macos => mac(),
        .windows => Windows.read(),
        .linux => linuxDesktop(),
        else => .{},
    };
    return sample.resolve(fallback);
}

const Sample = struct {
    light: ?bool = null,
    reduced_motion: ?bool = null,

    fn resolve(self: Sample, fallback: Preferences) Preferences {
        return .{
            .light = self.light orelse fallback.light,
            .reduced_motion = self.reduced_motion orelse fallback.reduced_motion,
        };
    }
};

fn appleLight(style: ?[]const u8) ?bool {
    // macOS removes AppleInterfaceStyle in light mode.
    const value = style orelse return true;
    if (std.ascii.eqlIgnoreCase(value, "Dark")) return false;
    if (std.ascii.eqlIgnoreCase(value, "Light")) return true;
    return null;
}

fn mac() Sample {
    const objc = @import("host/objc.zig");
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var result: Sample = .{};
    // Read the system value, independent of a window's NSAppearance override.
    if (objc.msg(objc.id, objc.class("NSUserDefaults"), "standardUserDefaults", .{})) |defaults| {
        if (objc.nsStringZ("AppleInterfaceStyle")) |key| {
            const style = objc.msg(objc.id, defaults, "stringForKey:", .{key});
            result.light = appleLight(if (style != null) objc.utf8(style) else null);
        }
    }
    if (objc.msg(objc.id, objc.class("NSWorkspace"), "sharedWorkspace", .{})) |workspace| {
        const selector = "accessibilityDisplayShouldReduceMotion";
        if (objc.msg(bool, workspace, "respondsToSelector:", .{objc.sel(selector)}))
            result.reduced_motion = objc.msg(bool, workspace, selector, .{});
    }
    return result;
}

// Native WinAPI in production. The injected test functions run using the
// host ABI when this module is tested on a non-Windows machine.
const win_cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;
const Windows = struct {
    const Spi = *const fn (u32, u32, *i32, u32) callconv(win_cc) i32;
    const Registry = *const fn (usize, [*:0]const u16, [*:0]const u16, u32, ?*u32, *u32, *u32) callconv(win_cc) i32;

    fn read() Sample {
        // NativeWrapper already imports both APIs. A headless host can use
        // the same module without linking a GUI library or loading a DLL.
        return query(dynlib.loadedSymbol(Spi, &.{"user32.dll"}, "SystemParametersInfoW"), dynlib.loadedSymbol(Registry, &.{"advapi32.dll"}, "RegGetValueW"));
    }

    fn query(spi: ?Spi, get: ?Registry) Sample {
        var result: Sample = .{};
        if (spi) |parameters| {
            const spi_getclientareaanimation = 0x1042;
            var animations: i32 = 0;
            if (parameters(spi_getclientareaanimation, 0, &animations, 0) != 0)
                result.reduced_motion = animations == 0;
        }
        if (get) |reg| {
            // Predefined Windows handles are sign-extended from LONG.
            const hkcu: usize = @bitCast(@as(isize, -2147483647));
            const subkey = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
            const name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
            const rrf_rt_reg_dword = 0x10;
            var value: u32 = 0;
            var size: u32 = @sizeOf(u32);
            if (reg(hkcu, subkey, name, rrf_rt_reg_dword, null, &value, &size) == 0 and
                size == @sizeOf(u32) and value <= 1) result.light = value == 1;
        }
        return result;
    }
};

const Ref = *anyopaque;
const Z = [*:0]const u8;

fn loaded(comptime Api: type, comptime module: [:0]const u8) ?Api {
    var api: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(api, name) = dynlib.loadedSymbol(T, &.{module}, name) orelse return null;
    }
    return api;
}

const Scheme = enum { light, dark, default };

fn schemeOf(text: []const u8) ?Scheme {
    if (std.mem.eql(u8, text, "prefer-dark")) return .dark;
    if (std.mem.eql(u8, text, "prefer-light")) return .light;
    if (std.mem.eql(u8, text, "default")) return .default;
    return null;
}

fn themeLight(name: []const u8) ?bool {
    if (name.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(name, "HighContrastInverse")) return false;
    var parts = std.mem.tokenizeAny(u8, name, " -_:");
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "dark")) return false;
    }
    return true;
}

const Desktop = struct {
    scheme: ?Scheme = null,
    theme_light: ?bool = null,
    animations: ?bool = null,

    fn combine(self: Desktop, gtk: Sample) Sample {
        const light = if (self.scheme) |scheme| switch (scheme) {
            .light => true,
            .dark => false,
            .default => gtk.light orelse self.theme_light orelse true,
        } else gtk.light orelse self.theme_light;
        // Either desktop or toolkit can suppress animations for accessibility.
        const motion = if (self.animations) |enabled| !enabled or gtk.reduced_motion == true else gtk.reduced_motion;
        return .{ .light = light, .reduced_motion = motion };
    }
};

// Only inspect schemas and libraries already available to the process.
// GSettings can abort on a nonexistent schema or key, so check both and
// verify the type of each GVariant before asking for its payload.
const Gio = struct {
    g_settings_schema_source_get_default: *const fn () callconv(.c) ?Ref,
    g_settings_schema_source_lookup: *const fn (Ref, Z, c_int) callconv(.c) ?Ref,
    g_settings_schema_unref: *const fn (Ref) callconv(.c) void,
    g_settings_schema_has_key: *const fn (Ref, Z) callconv(.c) c_int,
    g_settings_new_full: *const fn (Ref, ?Ref, ?Ref) callconv(.c) ?Ref,
    g_settings_get_value: *const fn (Ref, Z) callconv(.c) ?Ref,
    g_variant_is_of_type: *const fn (Ref, Z) callconv(.c) c_int,
    g_variant_get_boolean: *const fn (Ref) callconv(.c) c_int,
    g_variant_get_string: *const fn (Ref, ?*usize) callconv(.c) ?Z,
    g_variant_unref: *const fn (Ref) callconv(.c) void,
    g_object_unref: *const fn (Ref) callconv(.c) void,

    fn value(api: *const Gio, schema: Ref, settings: Ref, key: Z, kind: Z) ?Ref {
        if (api.g_settings_schema_has_key(schema, key) == 0) return null;
        const v = api.g_settings_get_value(settings, key) orelse return null;
        if (api.g_variant_is_of_type(v, kind) != 0) return v;
        api.g_variant_unref(v);
        return null;
    }

    fn read(api: *const Gio) Desktop {
        const source = api.g_settings_schema_source_get_default() orelse return .{};
        const schema = api.g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", 1) orelse return .{};
        defer api.g_settings_schema_unref(schema);
        const settings = api.g_settings_new_full(schema, null, null) orelse return .{};
        defer api.g_object_unref(settings);
        var result: Desktop = .{};
        if (api.value(schema, settings, "enable-animations", "b")) |v| {
            defer api.g_variant_unref(v);
            result.animations = api.g_variant_get_boolean(v) != 0;
        }
        if (api.value(schema, settings, "color-scheme", "s")) |v| {
            defer api.g_variant_unref(v);
            if (api.g_variant_get_string(v, null)) |s| result.scheme = schemeOf(std.mem.span(s));
        }
        if (result.scheme == null or result.scheme == .default) {
            if (api.value(schema, settings, "gtk-theme", "s")) |v| {
                defer api.g_variant_unref(v);
                if (api.g_variant_get_string(v, null)) |s| result.theme_light = themeLight(std.mem.span(s));
            }
        }
        return result;
    }
};

const Gtk = struct {
    g_main_context_default: *const fn () callconv(.c) ?Ref,
    g_main_context_is_owner: *const fn (Ref) callconv(.c) c_int,
    gdk_display_get_default: *const fn () callconv(.c) ?Ref,
    gtk_settings_get_default: *const fn () callconv(.c) ?Ref,
    g_object_get: *const fn (Ref, Z, ...) callconv(.c) void,
    g_free: *const fn (?*anyopaque) callconv(.c) void,

    fn read(api: *const Gtk) Sample {
        // A worker can read GSettings directly. GTK objects are confined to
        // the thread running the event loop, even when the UI lock is held.
        const context = api.g_main_context_default() orelse return .{};
        if (api.g_main_context_is_owner(context) == 0 or api.gdk_display_get_default() == null) return .{};
        const settings = api.gtk_settings_get_default() orelse return .{};
        var name: ?[*:0]u8 = null;
        var animations: c_int = -1;
        var dark: c_int = 0;
        api.g_object_get(settings, "gtk-enable-animations", &animations, @as(Z, "gtk-theme-name"), &name, @as(Z, "gtk-application-prefer-dark-theme"), &dark, @as(?Z, null));
        defer if (name) |s| api.g_free(@ptrCast(s));
        return .{
            .light = if (dark != 0) false else if (name) |s| themeLight(std.mem.span(s)) else null,
            .reduced_motion = if (animations < 0) null else animations == 0,
        };
    }
};

fn linuxDesktop() Sample {
    const desktop = if (loaded(Gio, "libgio-2.0.so.0")) |api| api.read() else Desktop{};
    const gtk = if (loaded(Gtk, "libgtk-3.so.0")) |api| api.read() else Sample{};
    return desktop.combine(gtk);
}

test "a failed read preserves each field independently, and a later read can clear either flag" {
    const t = std.testing;
    const initial: Preferences = .{ .light = true, .reduced_motion = true };
    try t.expectEqual(initial, (Sample{}).resolve(initial));
    const dark = (Sample{ .light = false }).resolve(initial);
    try t.expect(!dark.light and dark.reduced_motion);
    const resumed = (Sample{ .reduced_motion = false }).resolve(dark);
    try t.expect(!resumed.light and !resumed.reduced_motion);
    try t.expectEqual(@as(?bool, true), appleLight(null));
    try t.expectEqual(@as(?bool, false), appleLight("Dark"));
    try t.expectEqual(@as(?bool, true), appleLight("Light"));
    try t.expectEqual(@as(?bool, null), appleLight("unknown"));
}

test "Windows samples client animations and the application color scheme independently" {
    const Mock = struct {
        var animations: i32 = 0;
        var theme: u32 = 1;
        var size: u32 = 4;
        var status: i32 = 0;

        fn spi(action: u32, param: u32, data: *i32, flags: u32) callconv(win_cc) i32 {
            std.debug.assert(action == 0x1042 and param == 0 and flags == 0);
            data.* = animations;
            return @intFromBool(status == 0);
        }
        fn reg(key: usize, path: [*:0]const u16, name: [*:0]const u16, flags: u32, kind: ?*u32, data: *u32, len: *u32) callconv(win_cc) i32 {
            std.debug.assert(@as(isize, @bitCast(key)) == -2147483647);
            std.debug.assert(std.mem.eql(u16, std.mem.span(path), std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize")));
            std.debug.assert(std.mem.eql(u16, std.mem.span(name), std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme")));
            std.debug.assert(flags == 0x10 and kind == null and len.* == 4);
            data.* = theme;
            len.* = size;
            return status;
        }
    };
    const t = std.testing;
    const first = Windows.query(Mock.spi, Mock.reg).resolve(.{});
    try t.expect(first.light and first.reduced_motion);
    Mock.animations = 1;
    Mock.theme = 0;
    try t.expectEqual(Preferences{}, Windows.query(Mock.spi, Mock.reg).resolve(first));
    try t.expectEqual(Preferences{ .light = true }, Windows.query(Mock.spi, null).resolve(first));
    Mock.theme = 2;
    try t.expect(Windows.query(null, Mock.reg).light == null);
    Mock.theme = 0;
    Mock.size = 2;
    try t.expect(Windows.query(null, Mock.reg).light == null);
    Mock.size = 4;
    Mock.status = 2;
    try t.expectEqual(first, Windows.query(Mock.spi, Mock.reg).resolve(first));
}

test "Linux honors explicit color choices, legacy themes and toolkit motion settings" {
    const t = std.testing;
    const dark_gtk: Sample = .{ .light = themeLight("Adwaita-dark"), .reduced_motion = true };
    const light_gtk: Sample = .{ .light = themeLight("Yaru"), .reduced_motion = false };
    var desktop: Desktop = .{ .scheme = schemeOf("prefer-light"), .animations = true };
    try t.expectEqual(Sample{ .light = true, .reduced_motion = true }, desktop.combine(dark_gtk));
    desktop = .{ .scheme = schemeOf("prefer-dark"), .animations = false };
    try t.expectEqual(Sample{ .light = false, .reduced_motion = true }, desktop.combine(light_gtk));
    desktop = .{ .scheme = schemeOf("default"), .theme_light = themeLight("Breeze-Dark") };
    try t.expectEqual(@as(?bool, false), desktop.combine(.{}).light);
    try t.expectEqual(light_gtk, desktop.combine(light_gtk));
    try t.expectEqual(Sample{}, (Desktop{}).combine(.{}));
    try t.expectEqual(@as(?bool, false), themeLight("Adwaita:dark"));
    try t.expectEqual(@as(?bool, false), themeLight("HighContrastInverse"));
    try t.expectEqual(@as(?bool, null), themeLight(""));
    try t.expectEqual(@as(?Scheme, null), schemeOf("other"));
}

test "GSettings validates schemas, keys and types, and releases every temporary reference" {
    const Fake = struct {
        var available = false;
        var wrong_type = false;
        var enabled = true;
        var refs: u8 = 0;
        var object: u8 = 0;
        fn source() callconv(.c) ?Ref {
            return &object;
        }
        fn lookup(_: Ref, name: Z, recurse: c_int) callconv(.c) ?Ref {
            std.debug.assert(std.mem.eql(u8, std.mem.span(name), "org.gnome.desktop.interface") and recurse == 1);
            if (!available) return null;
            refs += 1;
            return &object;
        }
        fn create(_: Ref, _: ?Ref, _: ?Ref) callconv(.c) ?Ref {
            refs += 1;
            return &object;
        }
        fn has(_: Ref, key: Z) callconv(.c) c_int {
            return @intFromBool(std.mem.eql(u8, std.mem.span(key), "enable-animations"));
        }
        fn get(settings: Ref, key: Z) callconv(.c) ?Ref {
            std.debug.assert(has(settings, key) == 1);
            refs += 1;
            return &object;
        }
        fn matches(_: Ref, kind: Z) callconv(.c) c_int {
            std.debug.assert(std.mem.eql(u8, std.mem.span(kind), "b"));
            return @intFromBool(!wrong_type);
        }
        fn boolean(_: Ref) callconv(.c) c_int {
            std.debug.assert(!wrong_type);
            return @intFromBool(enabled);
        }
        fn string(_: Ref, _: ?*usize) callconv(.c) ?Z {
            unreachable;
        }
        fn release(_: Ref) callconv(.c) void {
            refs -= 1;
        }
    };
    const api: Gio = .{
        .g_settings_schema_source_get_default = Fake.source,
        .g_settings_schema_source_lookup = Fake.lookup,
        .g_settings_schema_unref = Fake.release,
        .g_settings_schema_has_key = Fake.has,
        .g_settings_new_full = Fake.create,
        .g_settings_get_value = Fake.get,
        .g_variant_is_of_type = Fake.matches,
        .g_variant_get_boolean = Fake.boolean,
        .g_variant_get_string = Fake.string,
        .g_variant_unref = Fake.release,
        .g_object_unref = Fake.release,
    };
    try std.testing.expectEqual(Desktop{}, api.read());
    Fake.available = true;
    Fake.wrong_type = true;
    try std.testing.expectEqual(Desktop{}, api.read());
    Fake.wrong_type = false;
    try std.testing.expectEqual(Desktop{ .animations = true }, api.read());
    Fake.enabled = false;
    try std.testing.expectEqual(Desktop{ .animations = false }, api.read());
    try std.testing.expectEqual(@as(u8, 0), Fake.refs);
}
