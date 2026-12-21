const ui = @import("electrobun");

var count: u32 = 0;

export fn start() void {
    ui.window("Zig Counter");
    reset();
}

export fn bump() void {
    count +%= 1;
    ui.signal("count", @floatFromInt(count));
}

export fn reset() void {
    count = 0;
    ui.signal("count", 0);
}
