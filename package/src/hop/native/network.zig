// All table operations and guest calls run on the UI thread. Workers only own
// the HTTP transaction, never pointers into the guest's linear memory.
const std = @import("std");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const Callback = *const fn ([]const u8, i32) void;
const Request = struct {
    io: std.Io,
    id: i32,
    method: std.http.Method,
    url: []u8,
    handler: []u8,
    body: []u8,
    headers: []u8,
    callback: Callback,
    ready: bool = false,
    complete: std.atomic.Value(bool) = .init(false),
    code: i32 = 0,
    buffer: []u8,
    length: usize = 0,

    fn free(self: *Request) void {
        a.free(self.url);
        a.free(self.handler);
        a.free(self.body);
        a.free(self.headers);
        a.free(self.buffer);
        a.destroy(self);
    }

    fn fetch(self: *Request) i32 {
        var client: std.http.Client = .{ .allocator = a, .io = self.io };
        defer client.deinit();
        var headers: [32]std.http.Header = undefined;
        const count = parseHeaders(self.headers, &headers) orelse return 0;
        var output = std.Io.Writer.fixed(self.buffer);
        const result = client.fetch(.{
            .location = .{ .url = self.url },
            .method = self.method,
            .payload = if (self.method.requestHasBody()) self.body else null,
            .response_writer = &output,
            .keep_alive = false,
            .redirect_behavior = .not_allowed,
            .extra_headers = headers[0..count],
        }) catch return 0;
        self.length = output.end;
        return @backingInt(result.status);
    }

    fn timeout(io: std.Io) void {
        std.Io.sleep(io, .fromSeconds(30), .awake) catch {};
    }

    fn timedFetch(self: *Request) i32 {
        const Outcome = union(enum) { response: i32, timeout: void };
        var events: [2]Outcome = undefined;
        var race = std.Io.Select(Outcome).init(self.io, &events);
        defer race.cancelDiscard();
        race.concurrent(.timeout, timeout, .{self.io}) catch return 0;
        race.concurrent(.response, fetch, .{self}) catch return 0;
        return switch (race.await() catch return 0) {
            .response => |status| status,
            .timeout => 0,
        };
    }

    fn work(self: *Request) void {
        self.code = self.timedFetch();
        if (self.code == 0) self.length = 0;
        self.complete.store(true, .release);
        if (@import("builtin").os.tag != .windows) loop.post(0, self, finish);
    }

    fn finish(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Request = @ptrCast(@alignCast(ctx.?));
        if (!self.complete.load(.acquire)) return loop.post(16, self, finish);
        self.ready = true;
        // The handler can release its request during the call.
        const handler = self.handler;
        self.handler = &.{};
        defer a.free(handler);
        self.callback(handler, self.id);
    }
};

fn parseHeaders(raw: []const u8, out: *[32]std.http.Header) ?usize {
    if (raw.len == 0) return 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (n >= out.len) return null;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const name = line[0..sep];
        if (name.len == 0) return null;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return null;
        for ([_][]const u8{ "host", "connection", "upgrade", "content-length", "transfer-encoding", "expect", "trailer", "te", "cookie", "origin", "referer", "accept-encoding" }) |blocked|
            if (std.ascii.eqlIgnoreCase(name, blocked)) return null;
        if (std.ascii.startsWithIgnoreCase(name, "proxy-") or std.ascii.startsWithIgnoreCase(name, "sec-")) return null;
        const value = std.mem.trim(u8, line[sep + 1 ..], " ");
        for (value) |ch| if (ch < 32 or ch > 126) return null;
        out[n] = .{ .name = name, .value = value };
        n += 1;
    }
    return n;
}

var slots: [8]?*Request = @splat(null);
var serial: i32 = 0;

pub fn start(io: std.Io, fields: [5][]u8, callback: Callback) i32 {
    const method, const url, const handler, const body, const headers = fields;
    defer a.free(method);
    var transferred = false;
    defer if (!transferred) {
        a.free(url);
        a.free(handler);
        a.free(body);
        a.free(headers);
    };
    const verb = std.meta.stringToEnum(std.http.Method, method) orelse return 0;
    switch (verb) {
        .GET, .HEAD, .DELETE => if (body.len > 0) return 0,
        .POST, .PUT, .PATCH => {},
        else => return 0,
    }
    for (url) |ch| if (ch <= 32 or ch == 127 or ch == '\\') return 0;
    const uri = std.Uri.parse(url) catch return 0;
    if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or uri.host == null or uri.user != null or uri.password != null or handler.len == 0) return 0;
    var temp: [32]std.http.Header = undefined;
    _ = parseHeaders(headers, &temp) orelse return 0;
    for (&slots) |*slot| {
        if (slot.* != null) continue;
        const req = a.create(Request) catch return 0;
        const buffer = a.alloc(u8, 1048576) catch {
            a.destroy(req);
            return 0;
        };
        transferred = true;
        serial = if (serial == std.math.maxInt(i32)) 1 else serial + 1;
        req.* = .{ .io = io, .id = serial, .method = verb, .url = url, .handler = handler, .body = body, .headers = headers, .callback = callback, .buffer = buffer };
        const thread = std.Thread.spawn(.{}, Request.work, .{req}) catch {
            req.free();
            return 0;
        };
        slot.* = req;
        thread.detach();
        // Windows SetTimer binds to its caller's message queue. Keep the
        // completion timer on the UI thread while the network worker runs.
        if (@import("builtin").os.tag == .windows) loop.post(16, req, Request.finish);
        return serial;
    }
    return 0;
}

pub fn get(id: i32) ?*Request {
    for (slots) |slot| if (slot) |req| {
        if (req.id == id and req.ready) return req;
    };
    return null;
}

pub fn release(id: i32) void {
    for (&slots) |*slot| if (slot.*) |req| {
        if (req.id == id and req.ready) {
            slot.* = null;
            req.free();
            return;
        }
    };
}

test "restricted headers" {
    var out: [32]std.http.Header = undefined;
    try std.testing.expect(parseHeaders("Content-Type: application/json\nX-Key: abc", &out) == 2);
    try std.testing.expect(parseHeaders("CONTENT-Length: 1", &out) == null);
    try std.testing.expect(parseHeaders("X-Key: abc\rHost: test", &out) == null);
}
