// These modules use per-test state. Load their original tests into one
// native ReleaseSafe runner without importing the Kitchen app or its SDK.
test "collect callback observations" {
    _ = @import("webview_observations.zig");
    _ = @import("window_size_observation.zig");
    _ = @import("fullscreen_observation.zig");
}
