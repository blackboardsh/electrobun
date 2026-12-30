//! Shared transport for manifest, checksum, patch and archive requests.
//! Resolve the proxy for each hop. Never forward origin headers in CONNECT.
const std = @import("std");
const Client = std.http.Client;
const Tls = std.crypto.tls.Client;
const A = std.mem.Allocator;

fn environment(a: A, comptime key: [:0]const u8) !?[]const u8 {
    if (@import("builtin").os.tag == .windows)
        return (std.process.Environ{ .block = .global }).getAlloc(a, key) catch |err| if (err == error.EnvironmentVariableMissing) return null else return err;
    return if (std.c.getenv(key)) |value| try a.dupe(u8, std.mem.span(value)) else null;
}

fn bypass(host: []const u8, port: u16, list: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "[::1]")) return true;
    if (std.Io.net.IpAddress.parseLiteral(host)) |address| {
        if (switch (address) {
            .ip4 => |ip| ip.bytes[0] == 127,
            .ip6 => |ip| ip.isLoopBack(),
        }) return true;
    } else |_| {}
    var parts = std.mem.tokenizeScalar(u8, list, ',');
    while (parts.next()) |part| {
        var rule = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, rule, "*")) return true;
        if (std.mem.lastIndexOfScalar(u8, rule, ':')) |index| {
            if (std.mem.indexOfScalar(u8, rule[index..], ']') == null) {
                if ((std.fmt.parseUnsigned(u16, rule[index + 1 ..], 10) catch continue) != port) continue;
                rule = rule[0..index];
            }
        }
        if (std.mem.startsWith(u8, rule, "*.")) rule = rule[2..];
        rule = std.mem.trimStart(u8, rule, ".");
        if (rule.len == 0 or !std.ascii.endsWithIgnoreCase(host, rule)) continue;
        if (host.len == rule.len or host[host.len - rule.len - 1] == '.') return true;
    }
    return false;
}

fn proxyFor(arena: A, uri: std.Uri, explicit: ?[]const u8) !?Client.Proxy {
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const host = switch (uri.host.?) {
        .raw, .percent_encoded => |value| value,
    };
    const excluded = try environment(arena, "no_proxy") orelse try environment(arena, "NO_PROXY") orelse "";
    if (bypass(host, uri.port orelse @as(u16, if (secure) 443 else 80), excluded)) return null;
    const scheme_proxy = if (secure)
        try environment(arena, "https_proxy") orelse try environment(arena, "HTTPS_PROXY")
    else
        try environment(arena, "http_proxy") orelse try environment(arena, "HTTP_PROXY");
    const value = explicit orelse scheme_proxy orelse try environment(arena, "all_proxy") orelse try environment(arena, "ALL_PROXY") orelse return null;
    if (value.len == 0) return null;
    const endpoint = std.Uri.parse(std.mem.trimEnd(u8, value, "/")) catch return error.InvalidUpdateProxy;
    if (!std.ascii.eqlIgnoreCase(endpoint.scheme, "http") or endpoint.user != null or endpoint.password != null or endpoint.query != null or endpoint.fragment != null or !endpoint.path.isEmpty() or endpoint.port == 0) return error.InvalidUpdateProxy;
    const hostname = switch (endpoint.host orelse return error.InvalidUpdateProxy) {
        .raw, .percent_encoded => |name| name,
    };
    return .{
        .host = std.Io.net.HostName.init(hostname) catch return error.InvalidUpdateProxy,
        .port = endpoint.port orelse 80,
        .protocol = .plain,
        .supports_connect = secure,
        .authorization = null,
    };
}

pub const Exchange = struct {
    client: Client,
    arena: std.heap.ArenaAllocator,
    proxy: ?Client.Proxy = null,
    tls: Tls = undefined,
    request: ?Client.Request = null,
    headers: [1]std.http.Header = undefined,

    pub fn init(a: A, io: std.Io) Exchange {
        return .{ .client = .{ .allocator = a, .io = io }, .arena = .init(a) };
    }

    pub fn deinit(self: *Exchange) void {
        if (self.request) |*request| {
            if (request.connection) |connection| connection.closing = true;
            request.deinit();
        }
        self.client.deinit();
        self.arena.deinit();
    }

    pub fn get(self: *Exchange, uri: std.Uri, identity: ?[]const u8, explicit: ?[]const u8) !std.http.Client.Response {
        const a = self.arena.allocator();
        self.proxy = try proxyFor(a, uri, explicit);
        var options: Client.RequestOptions = .{ .redirect_behavior = .unhandled, .keep_alive = false, .headers = .{ .accept_encoding = .{ .override = "identity" } } };
        if (identity) |id| {
            self.headers[0] = .{ .name = "X-Electrobun-Installation-Id", .value = id };
            options.extra_headers = &self.headers;
        }
        if (self.proxy) |*proxy| {
            if (proxy.supports_connect) {
                // The bundled std.http.Client's automatic proxy fallback can
                // send a plain request after CONNECT refusal. Require a tunnel
                // and perform origin TLS over it before writing any GET bytes.
                var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
                const host = try std.Io.net.HostName.fromUri(uri, &host_buffer);
                self.client.read_buffer_size = Tls.min_buffer_len;
                self.client.write_buffer_size = Tls.min_buffer_len;
                options.connection = try self.client.connectProxied(proxy, host, uri.port orelse 443);
            } else self.client.http_proxy = proxy;
        }
        self.request = self.client.request(.GET, uri, options) catch |err| {
            if (options.connection) |connection| {
                connection.closing = true;
                self.client.connection_pool.release(connection, self.client.io);
            }
            return err;
        };
        const request = &self.request.?;
        request.accept_encoding = @splat(false);
        request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        if (options.connection) |connection| {
            var entropy: [Tls.Options.entropy_len]u8 = undefined;
            try self.client.io.randomSecure(&entropy);
            self.tls = try Tls.init(connection.reader(), connection.writer(), .{
                .host = .{ .explicit = connection.host().bytes },
                .ca = .{ .bundle = .{ .gpa = self.client.allocator, .io = self.client.io, .lock = &self.client.ca_bundle_lock, .bundle = &self.client.ca_bundle } },
                .read_buffer = try a.alloc(u8, 2 * Tls.min_buffer_len),
                .write_buffer = try a.alloc(u8, Tls.min_buffer_len),
                .entropy = &entropy,
                .realtime_now = self.client.now.?,
            });
            const writer = &self.tls.writer;
            try writer.writeAll("GET ");
            try uri.writeToStream(writer, .{ .path = true, .query = true });
            try writer.writeAll(" HTTP/1.1\r\nHost: ");
            try uri.writeToStream(writer, .{ .authority = true });
            try writer.writeAll("\r\nConnection: close\r\nAccept-Encoding: identity\r\n");
            if (identity) |id| try writer.print("X-Electrobun-Installation-Id: {s}\r\n", .{id});
            try writer.writeAll("\r\n");
            try writer.flush();
            try connection.writer().flush();
            request.reader.in = &self.tls.reader;
        } else try request.sendBodiless();
        return request.receiveHead(&.{});
    }
};

test "proxy bypass honors loopback, hostname boundaries, port filters and wildcard" {
    try std.testing.expect(bypass("127.0.0.1", 123, ""));
    try std.testing.expect(bypass("cdn.EXAMPLE.org", 443, "test, .example.org:443"));
    try std.testing.expect(!bypass("cdn.example.org", 80, "example.org:443"));
    try std.testing.expect(!bypass("notexample.org", 443, "example.org"));
    try std.testing.expect(bypass("test", 80, "*"));
}
