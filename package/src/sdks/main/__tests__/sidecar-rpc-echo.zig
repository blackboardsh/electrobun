const std = @import("std");
const rpc = @import("rpc");
var input: [rpc.max_payload]u8 = undefined;
var output: [rpc.max_payload]u8 = undefined;
pub fn main(init: std.process.Init) !void {
    var dec: rpc.Decoder = .{ .storage = &input };
    while (true) {
        const n = std.Io.File.stdin().readStreaming(init.io, &.{dec.writable()}) catch |err| switch (err) {
            error.EndOfStream => return dec.end(),
            else => return err,
        };
        const f = (try dec.advance(n)) orelse continue;
        var enc: rpc.Encoder = switch (f.kind) {
            .cancel => continue,
            .bytes => try rpc.bytes(f.payload),
            .request => blk: {
                const req = try f.parseRequest(std.json.Value, init.gpa);
                defer req.deinit();
                const m = req.value.method;
                if (std.mem.eql(u8, m, "wait")) continue;
                const noisy = std.mem.eql(u8, m, "noisy");
                if (noisy) try std.Io.File.stderr().writeStreamingAll(init.io, &@as([131072]u8, @splat(88)));
                if (noisy or std.mem.eql(u8, m, "echo")) break :blk try rpc.result(&output, f.id, req.value.params);
                break :blk try rpc.failure(&output, f.id, .{ .code = "BAD", .message = "oops" });
            },
            else => return error.Invalid,
        };
        while (enc.pending().len > 0) {
            try std.Io.File.stdout().writeStreamingAll(init.io, enc.pending());
            try enc.advance(enc.pending().len);
        }
    }
}
