const ui = @import("electrobun_ui");
pub const App = struct {
    pub fn init(_: *App, app: *ui.Ui, _: []const u8) !void {
        try app.setHtml(
            \\<style>body {margin:0}
            \\ button {display:block;box-sizing:border-box;width:300px;height:2em;margin:0}
            \\ #copy {font-size:calc(17px * env(preferred-text-scale, 1))} #fixed {font-size:13px}</style>
            \\<button id="copy">Scale</button>
            \\<button id="fixed">Fixed</button>
        );
    }
    pub fn resize(_: *App, _: u32, _: u32) !void {}
    pub fn reconcile(_: *App) !void {}
    pub fn afterLayout(_: *App) !bool {
        return false;
    }
    pub fn deinit(_: *App) void {}
};
