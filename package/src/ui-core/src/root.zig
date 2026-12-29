pub const geom = @import("geom.zig");
pub const atom = @import("atom.zig");
pub const dom = @import("dom.zig");
pub const html = @import("html.zig");
pub const style = @import("style.zig");
pub const font = @import("text/font.zig");
pub const layout = @import("layout.zig");
pub const inline_layout = @import("inline.zig");
pub const grid = @import("grid.zig");
pub const paint = @import("paint.zig");
pub const sdf = @import("render/sdf.zig");
pub const raster = @import("raster/path.zig");
pub const otf = @import("text/otf.zig");
pub const portable_text = @import("text/portable.zig");
pub const dynlib = @import("platform/dynlib.zig");
pub const system_preferences = @import("system_preferences.zig");
pub const cpu = @import("render/cpu.zig");
pub const damage = @import("render/damage.zig");
pub const frame_profile = @import("host/frame_profile.zig");
pub const wgpu = @import("render/wgpu.zig");
pub const gpu = @import("render/gpu.zig");
pub const patch = @import("patch.zig");
pub const events = @import("events.zig");
pub const ime = @import("host/ime.zig");
pub const terminal_input = @import("terminal_input.zig");
pub const anim = @import("anim.zig");
pub const reactive = @import("reactive.zig");
pub const svg = @import("svg.zig");
pub const images = @import("images.zig");
pub const a11y = @import("a11y.zig");
pub const template = @import("template.zig");
pub const app = @import("app.zig");
pub const capi = @import("capi.zig");
pub const host_electrobun = @import("host/electrobun.zig");
/// Zig apps in Electrobun windows (see host/electrobun_app.zig)
pub const electrobun = @import("host/electrobun_app.zig");
pub const Signal = app.Signal;
pub const List = app.List;
pub const mount = app.mount;
pub const Event = events.Event;
pub const ui = @import("ui.zig");
const fuzz_test = @import("fuzz_test.zig");
pub const Ui = ui.Ui;
pub const host_macos = if (@import("builtin").os.tag == .macos) @import("host/macos.zig") else struct {};
pub const coretext = switch (@import("builtin").os.tag) {
    .macos, .ios, .maccatalyst => @import("text/coretext.zig"),
    else => struct {},
};
pub const css_tokenizer = @import("css/tokenizer.zig");
pub const css_values = @import("css/values.zig");
pub const css_properties = @import("css/properties.zig");
pub const css_selector = @import("css/selector.zig");
pub const css_stylesheet = @import("css/stylesheet.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = fuzz_test;
    _ = @import("host/macos_keys.zig");
    _ = @import("lifetime_test.zig");
    _ = @import("css_render_test.zig");
    _ = @import("component_parity_test.zig");
}
