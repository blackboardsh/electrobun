//! Verified-TLS, bounded, deadline-limited update bodies. A consumer sees the
//! live response stream, so full archives need no compressed temporary file.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const A = std.mem.Allocator;
const max_redirects = 5;
pub const Consumer = *const fn (context: *anyopaque, reader: *Io.Reader) anyerror!void;
const TransferKind = enum { patch, full };
const progress_prefix = "ELECTROBUN_UPDATE_BYTES_V1 ";
pub const Options = struct {
    progress: ?TransferKind = null,
    configured_http: bool = false,
    max_bytes: u64 = 16 * 1024 * 1024 * 1024,
    timeout_ms: u32 = 600_000,
    /// Managed routing only; callers validate the initial URL against installed configuration.
    installation_id: ?[]const u8 = null,
};

pub fn validInstallationId(value: []const u8) bool {
    if (value.len != 32) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

pub fn checkedUri(url: []const u8) !std.Uri {
    return updateUri(url, false);
}

pub fn updateUri(url: []const u8, configured_http: bool) !std.Uri {
    if (url.len == 0 or url.len > 8192) return error.InvalidUpdateUrl;
    for (url) |byte| if (byte < 0x21 or byte == 0x7f or byte == '\\') return error.InvalidUpdateUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidUpdateUrl;
    if (uri.user != null or uri.password != null or uri.fragment != null or uri.port == 0) return error.InvalidUpdateUrl;
    const host = switch (uri.host orelse return error.InvalidUpdateUrl) {
        .raw, .percent_encoded => |value| value,
    };
    if (host.len == 0 or std.mem.indexOfScalar(u8, host, '%') != null) return error.InvalidUpdateUrl;
    if (!std.mem.eql(u8, uri.scheme, "https")) {
        if (!std.mem.eql(u8, uri.scheme, "http")) return error.InsecureUpdateUrl;
        if (std.ascii.eqlIgnoreCase(host, "localhost")) uri.host = .{ .raw = "127.0.0.1" } else if (!configured_http) {
            const address = Io.net.IpAddress.parseLiteral(host) catch return error.InsecureUpdateUrl;
            if (!switch (address) {
                .ip4 => |ip| ip.bytes[0] == 127,
                .ip6 => |ip| ip.isLoopBack(),
            }) return error.InsecureUpdateUrl;
        }
    }
    return uri;
}

pub fn fetch(allocator: A, io: Io, url: []const u8, context: *anyopaque, consume: Consumer, options: Options) !void {
    _ = try updateUri(url, options.configured_http);
    if (options.installation_id) |id| if (!validInstallationId(id)) return error.InvalidInstallationId;
    if (builtin.os.tag == .windows) {
        const executable = if (builtin.is_test)
            try allocator.dupe(u8, @import("update_http_test_options").worker_path)
        else
            try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(executable);
        return fetchWorker(allocator, io, executable, worker_mode, url, context, consume, options);
    }
    const Transfer = struct {
        result: anyerror!void,
        finished_at: Io.Clock.Timestamp,

        fn run(a: A, transfer_io: Io, transfer_url: []const u8, transfer_context: *anyopaque, consumer: Consumer, transfer_options: Options) @This() {
            const result = exchange(a, transfer_io, transfer_url, transfer_context, consumer, transfer_options);
            return .{ .result = result, .finished_at = .now(transfer_io, .awake) };
        }
    };
    const Outcome = union(enum) { transfer: Transfer, timer: Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &buffer);
    defer select.cancelDiscard();
    const deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake } }).toDeadline(io);
    try select.concurrent(.transfer, Transfer.run, .{ allocator, io, url, context, consume, options });
    try select.concurrent(.timer, Io.Timeout.sleep, .{ deadline, io });
    return switch (try select.await()) {
        // The timer task may be scheduled late on a busy machine. Completion
        // order alone must not accept a transfer that exceeded the deadline.
        .transfer => |transfer| if (transfer.finished_at.compare(.gte, deadline.deadline)) error.UpdateDownloadTimeout else transfer.result,
        .timer => error.UpdateDownloadTimeout,
    };
}

const worker_mode = "--update-http-worker";
const result_prefix = "ELECTROBUN_UPDATE_HTTP_RESULT_V1:";
// The smoke runs in a fresh image on each attempt. A timeout alone cannot
// distinguish a stalled request from a worker stuck after its final write.
// Keep this out of the production wire protocol and never echo raw stderr.
const trace_worker = @hasDecl(@import("root"), "trace_update_http_worker");
const stage_prefix = "ELECTROBUN_HTTP_STAGE:";
const Stage = enum { request_input, connect_tls, send_request, response_head, response_body, cleanup, report_result };

fn stage(io: Io, comptime value: Stage) void {
    if (trace_worker) Io.File.stderr().writeStreamingAll(io, stage_prefix ++ @tagName(value) ++ "\n") catch {};
}

const WorkerRequest = struct { url: []const u8, options: Options };

/// Both extractor and headless installer dispatch this before their normal CLI.
/// This process owns network state whose tasks can stall during cancellation. Its
/// parent enforces the deadline by terminating the exact process/job instead.
pub fn workerDispatch(init: std.process.Init) ?u8 {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return null;
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return null;
    if (!std.mem.eql(u8, mode, worker_mode)) return null;
    stage(init.io, .request_input);
    const result = if (args.next() != null) error.InvalidArguments else workerRun(init);
    stage(init.io, .report_result);
    const name = if (result) |_| "OK" else |err| @errorName(err);
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, result_prefix ++ "{s}\n", .{name}) catch return 1;
    Io.File.stderr().writeStreamingAll(init.io, line) catch return 1;
    return if (result) |_| 0 else |_| 1;
}

fn workerRun(init: std.process.Init) !void {
    // A single newline-delimited JSON request avoids command-line disclosure
    // and bounds IPC parsing even if this private entry is invoked directly.
    var buffer: [16 * 1024]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(init.io, &buffer);
    const bytes = try input.interface.takeDelimiterExclusive('\n');
    var request = try std.json.parseFromSlice(WorkerRequest, init.gpa, bytes, .{});
    defer request.deinit();
    _ = try updateUri(request.value.url, request.value.options.configured_http);
    if (request.value.options.installation_id) |id| if (!validInstallationId(id)) return error.InvalidInstallationId;
    const Output = struct {
        io: Io,
        fn consume(pointer: *anyopaque, reader: *Io.Reader) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            var chunk: [64 * 1024]u8 = undefined;
            while (true) {
                const count = try reader.readSliceShort(&chunk);
                if (count == 0) return;
                try Io.File.stdout().writeStreamingAll(self.io, chunk[0..count]);
            }
        }
    };
    var output: Output = .{ .io = init.io };
    // Deliberately bypass fetch: the supervising process owns the timer and
    // worker lifetime; recursively spawning another worker would lose that.
    try exchange(init.gpa, init.io, request.value.url, &output, Output.consume, request.value.options);
}

const NativeChild = extern struct {
    process: ?*anyopaque = null,
    job: ?*anyopaque = null,
    input: ?*anyopaque = null,
    output: ?*anyopaque = null,
    err: ?*anyopaque = null,
};
extern "c" fn electrobun_http_spawn(executable: [*:0]const u16, mode: [*:0]const u16, child: *NativeChild) u32;
extern "c" fn electrobun_http_poll(process: *anyopaque, exit_code: *u32) u32;
extern "c" fn electrobun_http_terminate(child: *NativeChild) void;
extern "c" fn electrobun_http_close(child: *NativeChild) void;

const WorkerDiagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,
    fn drain(self: *WorkerDiagnostics, io: Io, file: Io.File) !void {
        var buffer: [1024]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        while (true) {
            const bytes = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return reader.err orelse err,
                error.StreamTooLong => try reader.interface.take(buffer.len),
            };
            if (std.mem.startsWith(u8, bytes, progress_prefix) and bytes.len <= 96) {
                Io.File.stderr().writeStreamingAll(io, bytes) catch {};
                continue;
            }
            const count = bytes.len;
            const kept = @min(self.len, self.buffer.len - count);
            std.mem.copyForwards(u8, self.buffer[0..kept], self.buffer[self.len - kept .. self.len]);
            @memcpy(self.buffer[kept..][0..count], bytes[0..count]);
            self.len = kept + count;
        }
    }
    fn lastStage(self: *const WorkerDiagnostics) []const u8 {
        var latest: []const u8 = "unobserved";
        var lines = std.mem.splitScalar(u8, self.buffer[0..self.len], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, stage_prefix)) continue;
            const value = std.meta.stringToEnum(Stage, line[stage_prefix.len..]) orelse continue;
            latest = @tagName(value);
        }
        return latest;
    }

    fn result(self: *const WorkerDiagnostics, exit_code: u32) !void {
        const text = std.mem.trimEnd(u8, self.buffer[0..self.len], "\r\n");
        const offset = std.mem.lastIndexOf(u8, text, result_prefix) orelse return error.UpdateHttpWorkerFailed;
        if (offset != 0 and text[offset - 1] != '\n') return error.UpdateHttpWorkerFailed;
        const name = text[offset + result_prefix.len ..];
        if (std.mem.eql(u8, name, "OK")) return if (exit_code == 0) {} else error.UpdateHttpWorkerFailed;
        if (exit_code == 0) return error.UpdateHttpWorkerFailed;
        inline for (.{
            error.UpdateArtifactNotFound,        error.UpdateHttpStatus,        error.UpdateDownloadTooLarge,
            error.EmptyUpdateDownload,           error.TruncatedUpdateDownload, error.TooManyUpdateRedirects,
            error.UpdateRedirectLocationMissing, error.InvalidUpdateRedirect,   error.UpdateRedirectDowngrade,
            error.UnsafeUpdateRedirect,          error.InvalidUpdateUrl,        error.InsecureUpdateUrl,
            error.InvalidInstallationId,         error.UpdateDownloadTimeout,
        }) |err| if (std.mem.eql(u8, name, @errorName(err))) return err;
        if (name.len > 0 and name.len <= 128) {
            for (name) |byte| if (!std.ascii.isAlphanumeric(byte)) return error.UpdateHttpWorkerFailed;
            std.debug.print("Update transport failed ({s}).\n", .{name});
        }
        return error.UpdateHttpWorkerFailed;
    }
};

fn fetchWorker(a: A, io: Io, executable: []const u8, mode: []const u8, url: []const u8, context: *anyopaque, consume: Consumer, options: Options) !void {
    try io.checkCancel();
    const deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake } }).toDeadline(io);
    const request = try std.json.Stringify.valueAlloc(a, WorkerRequest{ .url = url, .options = options }, .{});
    defer a.free(request);
    if (request.len >= 16 * 1024) return error.InvalidUpdateUrl;
    const wide_executable = try std.unicode.wtf8ToWtf16LeAllocZ(a, executable);
    defer a.free(wide_executable);
    const wide_mode = try std.unicode.wtf8ToWtf16LeAllocZ(a, mode);
    defer a.free(wide_mode);
    var child: NativeChild = .{};
    const spawn_error = electrobun_http_spawn(wide_executable, wide_mode, &child);
    if (spawn_error != 0) {
        std.debug.print("Could not start update HTTP worker (Windows error {d}).\n", .{spawn_error});
        return error.UpdateHttpWorkerSpawnFailed;
    }
    defer electrobun_http_close(&child);
    const Transfer = struct {
        result: anyerror!void,
        fn run(transfer_io: Io, input: Io.File, output: Io.File, json: []const u8, pointer: *anyopaque, consumer: Consumer) @This() {
            return .{ .result = execute(transfer_io, input, output, json, pointer, consumer) };
        }
        fn execute(transfer_io: Io, input: Io.File, output: Io.File, json: []const u8, pointer: *anyopaque, consumer: Consumer) !void {
            try input.writeStreamingAll(transfer_io, json);
            try input.writeStreamingAll(transfer_io, "\n");
            var buffer: [64 * 1024]u8 = undefined;
            var reader = output.readerStreaming(transfer_io, &buffer);
            try consumer(pointer, &reader.interface);
            _ = try reader.interface.discardRemaining();
        }
    };
    const Process = struct {
        fn wait(process_io: Io, handle: *anyopaque) !u32 {
            while (true) {
                var exit_code: u32 = 0;
                switch (electrobun_http_poll(handle, &exit_code)) {
                    0 => return exit_code,
                    1 => try Io.sleep(process_io, .fromMilliseconds(10), .awake),
                    else => return error.UpdateHttpWorkerWaitFailed,
                }
            }
        }
    };
    const Outcome = union(enum) { transfer: Transfer, diagnostics: anyerror!void, process: anyerror!u32, timer: Io.Cancelable!void };
    var diagnostics: WorkerDiagnostics = .{};
    var transferred = false;
    var drained = false;
    var exit_code: ?u32 = null;
    // Registered before cancellation so the diagnostics reader has joined
    // before we inspect its bytes. Flags describe observed select completions.
    errdefer if (trace_worker) {
        std.debug.print("HTTPS worker failed (budget={d}ms) last_stage={s} transfer_done={} stderr_done={} process_done={}\n", .{
            options.timeout_ms, diagnostics.lastStage(), transferred, drained, exit_code != null,
        });
    };
    var buffer: [4]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &buffer);
    defer select.cancelDiscard();
    // Execute this BEFORE joining pipe tasks. Killing the exact job closes the
    // worker's pipes even when network-task cancellation cannot complete.
    // Keep all handles alive until those tasks have joined, then close them.
    defer electrobun_http_terminate(&child);
    try select.concurrent(.transfer, Transfer.run, .{ io, Io.File{ .handle = @ptrCast(child.input.?), .flags = .{ .nonblocking = false } }, Io.File{ .handle = @ptrCast(child.output.?), .flags = .{ .nonblocking = false } }, request, context, consume });
    try select.concurrent(.diagnostics, WorkerDiagnostics.drain, .{ &diagnostics, io, Io.File{ .handle = @ptrCast(child.err.?), .flags = .{ .nonblocking = false } } });
    try select.concurrent(.process, Process.wait, .{ io, child.process.? });
    try select.concurrent(.timer, Io.Timeout.sleep, .{ deadline, io });
    var consumer_error: ?anyerror = null;
    while (!transferred or !drained or exit_code == null) {
        switch (try select.await()) {
            .timer => return error.UpdateDownloadTimeout,
            .transfer => |transfer| {
                transfer.result catch |err| {
                    consumer_error = err;
                    // Stop promptly when extraction/disk writes fail. Retain
                    // the child's result channel: structured consumers may
                    // instead have rejected EOF from a genuine HTTP failure.
                    electrobun_http_terminate(&child);
                };
                transferred = true;
            },
            .diagnostics => |result| {
                try result;
                drained = true;
            },
            .process => |result| exit_code = try result,
        }
        if (Io.Clock.Timestamp.now(io, .awake).compare(.gte, deadline.deadline)) return error.UpdateDownloadTimeout;
    }
    diagnostics.result(exit_code.?) catch |err| return if (err == error.UpdateHttpWorkerFailed) consumer_error orelse err else err;
    if (consumer_error) |err| return err;
}

fn exchange(allocator: A, io: Io, url: []const u8, context: *anyopaque, consume: Consumer, options: Options) !void {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var redirects: std.heap.ArenaAllocator = .init(allocator);
    defer redirects.deinit();
    var current_url = url;
    var installation_id = options.installation_id;
    var followed: usize = 0;
    while (true) {
        try io.checkCancel();
        const headers: [1]std.http.Header = .{.{ .name = "X-Electrobun-Installation-Id", .value = installation_id orelse "" }};
        stage(io, .connect_tls);
        var request = try client.request(.GET, try updateUri(current_url, options.configured_http), .{
            // Inspect every destination before connecting. Automatic redirects
            // cannot enforce our HTTPS and loopback-origin restrictions.
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = if (installation_id != null) &headers else &.{},
        });
        defer {
            if (request.connection) |connection| connection.closing = true;
            request.deinit();
        }
        request.accept_encoding = @splat(false);
        request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        stage(io, .send_request);
        try request.sendBodiless();
        stage(io, .response_head);
        var response = try request.receiveHead(&.{});
        switch (response.head.status) {
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                if (followed == max_redirects) return error.TooManyUpdateRedirects;
                const location = response.head.location orelse return error.UpdateRedirectLocationMissing;
                const next_url = try redirectWithPolicy(redirects.allocator(), current_url, location, options.configured_http);
                installation_id = try redirectedInstallationId(installation_id, current_url, next_url);
                current_url = next_url;
                followed += 1;
                // Closing the old connection avoids downloading an arbitrary
                // redirect body. Only the final response reaches the consumer.
                continue;
            },
            else => {},
        }
        if (response.head.status == .not_found) return error.UpdateArtifactNotFound;
        if (response.head.status != .ok) return error.UpdateHttpStatus;
        if (response.head.content_length) |length| if (length > options.max_bytes) return error.UpdateDownloadTooLarge;
        stage(io, .response_body);
        var transfer: [64 * 1024]u8 = undefined;
        var reader: CountedReader = undefined;
        reader.init(response.reader(&transfer), options.max_bytes);
        if (options.progress) |kind| reader.progress = .{ .io = io, .kind = kind, .total = response.head.content_length };
        consume(context, &reader.interface) catch |err| return reader.err orelse err;
        _ = reader.interface.discardRemaining() catch |err| return reader.err orelse err;
        stage(io, .cleanup);
        if (reader.received == 0) return error.EmptyUpdateDownload;
        if (response.head.content_length) |length| if (length != reader.received) return error.TruncatedUpdateDownload;
        if (reader.progress) |*progress| progress.report(reader.received, true);
        return;
    }
}

fn uriHost(uri: std.Uri) []const u8 {
    return switch (uri.host.?) {
        .raw, .percent_encoded => |value| value,
    };
}

/// Once a redirect leaves the trusted origin, never restore the identifier.
fn redirectedInstallationId(id: ?[]const u8, previous: []const u8, next: []const u8) !?[]const u8 {
    if (id == null) return null;
    const from = try checkedUri(previous);
    const to = try checkedUri(next);
    const from_port = from.port orelse @as(u16, if (std.mem.eql(u8, from.scheme, "https")) 443 else 80);
    const to_port = to.port orelse @as(u16, if (std.mem.eql(u8, to.scheme, "https")) 443 else 80);
    return if (std.ascii.eqlIgnoreCase(from.scheme, to.scheme) and
        std.ascii.eqlIgnoreCase(uriHost(from), uriHost(to)) and from_port == to_port) id else null;
}

fn redirectUrl(allocator: A, previous: []const u8, location: []const u8) ![]u8 {
    return redirectWithPolicy(allocator, previous, location, false);
}
fn redirectWithPolicy(allocator: A, previous: []const u8, location: []const u8, configured_http: bool) ![]u8 {
    if (location.len == 0 or location.len > 8192) return error.InvalidUpdateRedirect;
    for (location) |byte| if (byte < 0x21 or byte == 0x7f or byte == '\\') return error.InvalidUpdateRedirect;
    const base = try updateUri(previous, configured_http);
    var storage: [3 * 8192]u8 = undefined;
    @memcpy(storage[0..location.len], location);
    var auxiliary: []u8 = &storage;
    const resolved = base.resolveInPlace(location.len, &auxiliary) catch return error.InvalidUpdateRedirect;
    const url = try std.fmt.allocPrint(allocator, "{f}", .{resolved});
    errdefer allocator.free(url);
    const destination = try updateUri(url, configured_http);
    if (std.mem.eql(u8, base.scheme, "https") and !std.mem.eql(u8, destination.scheme, "https"))
        return error.UpdateRedirectDowngrade;
    // HTTP grants access to one configured origin only.
    if (std.mem.eql(u8, destination.scheme, "http") and
        (!std.ascii.eqlIgnoreCase(uriHost(base), uriHost(destination)) or (base.port orelse 80) != (destination.port orelse 80)))
        return error.UnsafeUpdateRedirect;
    return url;
}

// The byte counter lives before decompression. Use the same bounded
// diagnostic pipe as preparation errors, including in the Windows worker.
const Progress = struct {
    io: Io,
    kind: TransferKind,
    total: ?u64,
    last: ?Io.Clock.Timestamp = null,
    sent: u64 = 0,

    fn report(self: *Progress, bytes: u64, final: bool) void {
        if (bytes == self.sent) return;
        const now = Io.Clock.Timestamp.now(self.io, .awake);
        if (!final) if (self.last) |last| {
            if (last.durationTo(now).raw.toMilliseconds() < 100) return;
        };
        self.last = now;
        self.sent = bytes;
        var buffer: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, progress_prefix ++ "{s} {d} {d}\n", .{ @tagName(self.kind), bytes, self.total orelse 0 }) catch return;
        Io.File.stderr().writeStreamingAll(self.io, line) catch {};
    }
};

const CountedReader = struct {
    progress: ?Progress,
    source: *Io.Reader,
    interface: Io.Reader,
    buffer: [64 * 1024]u8,
    max_bytes: u64,
    received: u64 = 0,
    err: ?anyerror = null,

    fn init(self: *CountedReader, source: *Io.Reader, max_bytes: u64) void {
        self.progress = null;
        self.source = source;
        self.max_bytes = max_bytes;
        self.received = 0;
        self.err = null;
        self.interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = &self.buffer, .seek = 0, .end = 0 };
    }
    fn stream(reader: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        return fill(reader);
    }
    fn readVec(reader: *Io.Reader, _: [][]u8) Io.Reader.Error!usize {
        return fill(reader);
    }
    fn fill(reader: *Io.Reader) Io.Reader.Error!usize {
        const self: *CountedReader = @alignCast(@fieldParentPtr("interface", reader));
        // readVec may be called by peek/fill while a suffix is still unread.
        // Preserve it before appending: Zstd table parsing routinely needs a
        // contiguous view spanning transport reads.
        const unread = reader.end - reader.seek;
        std.debug.assert(unread < reader.buffer.len);
        @memmove(reader.buffer[0..unread], reader.buffer[reader.seek..reader.end]);
        reader.seek = 0;
        reader.end = unread;
        const count = self.source.readSliceShort(reader.buffer[unread..]) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
        if (count == 0) return error.EndOfStream;
        if (count > self.max_bytes - self.received) {
            self.err = error.UpdateDownloadTooLarge;
            return error.ReadFailed;
        }
        self.received += count;
        if (self.progress) |*progress| progress.report(self.received, false);
        reader.end += count;
        return 0;
    }
};

pub fn download(allocator: A, io: Io, url: []const u8, file: Io.File, options: Options) !void {
    const Context = struct {
        io: Io,
        file: Io.File,
        fn consume(context: *anyopaque, reader: *Io.Reader) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var buffer: [64 * 1024]u8 = undefined;
            while (true) {
                const count = try reader.readSliceShort(&buffer);
                if (count == 0) break;
                try self.file.writeStreamingAll(self.io, buffer[0..count]);
            }
            try self.file.sync(self.io);
        }
    };
    var context: Context = .{ .io = io, .file = file };
    try fetch(allocator, io, url, &context, Context.consume, options);
}

test "native prepare only permits HTTPS and literal loopback HTTP" {
    _ = try checkedUri("https://artifacts.electrobun.dev/app.tar.zst");
    _ = try checkedUri("http://127.0.0.1:4317/app.tar.zst");
    _ = try checkedUri("http://[::1]/app.tar.zst");
    const local = try checkedUri("http://LOCALHOST/app.tar.zst");
    try std.testing.expectEqualStrings("127.0.0.1", local.host.?.raw);
    for ([_][]const u8{ "http://example.com/a", "http://127.0.0.1.evil.test/a", "http://192.168.0.1/a", "ftp://example.com/a" }) |url|
        try std.testing.expectError(error.InsecureUpdateUrl, checkedUri(url));
    for ([_][]const u8{ "https://user:pass@example.com/a", "https://example.com/a#fragment", "https://exa%6dple.com/a", "https://example.com:0/a" }) |url|
        try std.testing.expectError(error.InvalidUpdateUrl, checkedUri(url));
}

test "streaming HTTP reader enforces size limits without buffering body" {
    var source: Io.Reader = .fixed("abcdef");
    var reader: CountedReader = undefined;
    reader.init(&source, 5);
    var output: [8]u8 = undefined;
    try std.testing.expectError(error.ReadFailed, reader.interface.readSliceShort(&output));
    try std.testing.expectEqual(error.UpdateDownloadTooLarge, reader.err.?);
    try std.testing.expectEqual(@as(u64, 0), reader.received);
}

test "streaming HTTP reader preserves unread bytes when a peek crosses a buffer boundary" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.alloc(u8, 64 * 1024 + 32);
    defer allocator.free(bytes);
    for (bytes, 0..) |*byte, index| byte.* = @truncate(index *% 37);
    var source: Io.Reader = .fixed(bytes);
    var reader: CountedReader = undefined;
    reader.init(&source, bytes.len);
    const prefix = bytes.len - 39;
    try std.testing.expectEqualSlices(u8, bytes[0..prefix], try reader.interface.take(prefix));
    // Zstd table parsing peeks beyond the remaining compressed bytes, then
    // consumes only part of that view. Both operations must retain the suffix.
    try std.testing.expectEqualSlices(u8, bytes[prefix..][0..16], try reader.interface.peek(16));
    try std.testing.expectEqualSlices(u8, bytes[prefix..][0..9], try reader.interface.take(9));
    try std.testing.expectEqualSlices(u8, bytes[prefix + 9 ..], try reader.interface.take(bytes.len - prefix - 9));
    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
    try std.testing.expectEqual(@as(u64, bytes.len), reader.received);
}

test "redirect destinations resolve relative references and preserve HTTPS" {
    const allocator = std.testing.allocator;
    const relative = try redirectUrl(allocator, "https://example.test/releases/start", "../assets/archive.tar.zst?token=a%2Fb");
    defer allocator.free(relative);
    try std.testing.expectEqualStrings("https://example.test/assets/archive.tar.zst?token=a%2Fb", relative);
    const cdn = try redirectUrl(allocator, "https://example.test/releases/start", "//cdn.example.test/download?signature=abc");
    defer allocator.free(cdn);
    try std.testing.expectEqualStrings("https://cdn.example.test/download?signature=abc", cdn);
    try std.testing.expectError(error.UpdateRedirectDowngrade, redirectUrl(allocator, "https://example.test/a", "http://127.0.0.1/a"));
    try std.testing.expectError(error.UnsafeUpdateRedirect, redirectUrl(allocator, "http://127.0.0.1:4000/a", "http://127.0.0.1:4001/a"));
    try std.testing.expectError(error.InsecureUpdateUrl, redirectUrl(allocator, "http://127.0.0.1/a", "http://example.test/a"));
    try std.testing.expectError(error.InvalidUpdateUrl, redirectUrl(allocator, "https://example.test/a", "https://user:secret@cdn.example.test/a"));
    try std.testing.expectError(error.InvalidUpdateRedirect, redirectUrl(allocator, "https://example.test/a", "/bad\r\nInjected:header"));
}

const TestServer = struct {
    listener: Io.net.Server,
    steps: []const Step = &.{},
    requests: std.atomic.Value(usize) = .init(0),
    body_bytes: std.atomic.Value(usize) = .init(0),
    const Step = struct {
        path: []const u8,
        status: u16 = 200,
        location: ?[]const u8 = null,
        body: []const u8 = "",
        delay_ms: u32 = 0,
        body_delay_ms: u32 = 0,
        byte_delay_ms: u32 = 0,
        installation_id: ?[]const u8 = null,
    };
    fn init() !TestServer {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(std.testing.io, .{}) };
    }
    fn deinit(self: *TestServer) void {
        self.listener.deinit(std.testing.io);
    }
    fn url(self: *TestServer, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}{s}", .{ self.listener.socket.address.getPort(), path });
    }
    fn serve(self: *TestServer) !void {
        const io = std.testing.io;
        for (self.steps) |step| {
            const connection = try self.listener.accept(io);
            defer connection.close(io);
            var read_buffer: [4096]u8 = undefined;
            var reader = connection.reader(io, &read_buffer);
            const line = try reader.interface.takeDelimiterInclusive('\n');
            var parts = std.mem.splitScalar(u8, line, ' ');
            try std.testing.expectEqualStrings("GET", parts.next().?);
            try std.testing.expectEqualStrings(step.path, parts.next().?);
            var id_seen = false;
            while (true) {
                const header = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, header, "\r\n")) break;
                const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(header[0..colon], "X-Electrobun-Installation-Id")) continue;
                try std.testing.expect(!id_seen);
                id_seen = true;
                try std.testing.expectEqualStrings(step.installation_id orelse return error.UnexpectedInstallationHeader, std.mem.trim(u8, header[colon + 1 ..], " \r\n"));
            }
            try std.testing.expectEqual(step.installation_id != null, id_seen);
            _ = self.requests.fetchAdd(1, .release);
            if (step.delay_ms != 0) try Io.sleep(io, .fromMilliseconds(step.delay_ms), .awake);
            var write_buffer: [4096]u8 = undefined;
            var writer = connection.writer(io, &write_buffer);
            try writer.interface.print("HTTP/1.1 {d} Response\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ step.status, step.body.len });
            if (step.location) |location| try writer.interface.print("Location: {s}\r\n", .{location});
            try writer.interface.writeAll("\r\n");
            try writer.interface.flush();
            if (step.body_delay_ms != 0) try Io.sleep(io, .fromMilliseconds(step.body_delay_ms), .awake);
            if (step.byte_delay_ms == 0) {
                try writer.interface.writeAll(step.body);
                try writer.interface.flush();
                _ = self.body_bytes.fetchAdd(step.body.len, .release);
            } else for (step.body) |byte| {
                try writer.interface.writeByte(byte);
                try writer.interface.flush();
                _ = self.body_bytes.fetchAdd(1, .release);
                try Io.sleep(io, .fromMilliseconds(step.byte_delay_ms), .awake);
            }
        }
    }
};

fn testDownload(server: *TestServer, url: []const u8, options: Options) ![]u8 {
    return testDownloadWithIo(server, url, options, std.testing.io);
}

fn testDownloadWithIo(server: *TestServer, url: []const u8, options: Options, io: Io) ![]u8 {
    const allocator = std.testing.allocator;
    var serving = try io.concurrent(TestServer.serve, .{server});
    defer serving.cancel(io) catch {};
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const file = try temporary.dir.createFile(io, "download", .{ .read = true });
    defer file.close(io);
    try download(allocator, io, url, file, options);
    try serving.await(io);
    return temporary.dir.readFileAlloc(io, "download", allocator, .limited(1024 * 1024));
}

test "HTTP download follows five relative and absolute redirects into one streamed body" {
    const allocator = std.testing.allocator;
    var server = try TestServer.init();
    defer server.deinit();
    const start = try server.url("/releases/start");
    defer allocator.free(start);
    const absolute = try server.url("/assets/two");
    defer allocator.free(absolute);
    server.steps = &.{
        .{ .path = "/releases/start", .status = 301, .location = "../assets/one?token=a" },
        .{ .path = "/assets/one?token=a", .status = 302, .location = absolute },
        .{ .path = "/assets/two", .status = 303, .location = "/assets/three" },
        .{ .path = "/assets/three", .status = 307, .location = "four" },
        .{ .path = "/assets/four", .status = 308, .location = "/final?signature=a%2Fb&expires=1" },
        .{ .path = "/final?signature=a%2Fb&expires=1", .body = "payload\x00\xff" },
    };
    const result = try testDownload(&server, start, .{ .timeout_ms = 3000 });
    defer allocator.free(result);
    try std.testing.expectEqualStrings("payload\x00\xff", result);
}

test "managed installation routing survives same-origin HTTP redirects" {
    const allocator = std.testing.allocator;
    const id = "abcdef0123456789abcdef0123456789";
    var server = try TestServer.init();
    defer server.deinit();
    const start = try server.url("/managed/start");
    defer allocator.free(start);
    const final = try server.url("/managed/full.tar.zst");
    defer allocator.free(final);
    server.steps = &.{
        .{ .path = "/managed/start", .status = 302, .location = "patch", .installation_id = id },
        .{ .path = "/managed/patch", .status = 307, .location = final, .installation_id = id },
        .{ .path = "/managed/full.tar.zst", .body = "payload", .installation_id = id },
    };
    const result = try testDownload(&server, start, .{ .timeout_ms = 3000, .installation_id = id });
    defer allocator.free(result);
    try std.testing.expectEqualStrings("payload", result);
}

test "managed installation identifiers are permanently stripped after an origin change" {
    const id = "abcdef0123456789abcdef0123456789";
    try std.testing.expectEqualStrings(id, (try redirectedInstallationId(id, "https://updates.example/a", "https://UPDATES.example:443/b")).?);
    for ([_][]const u8{ "https://cdn.example/a", "https://updates.example:444/a", "http://127.0.0.1/a" }) |destination| {
        const stripped = try redirectedInstallationId(id, "https://updates.example/a", destination);
        try std.testing.expectEqual(@as(?[]const u8, null), stripped);
        try std.testing.expectEqual(@as(?[]const u8, null), try redirectedInstallationId(stripped, destination, "https://updates.example/a"));
    }
    for ([_][]const u8{ "", "abcdef", "ABCDEF0123456789abcdef0123456789", "abcdef0123456789abcdef012345678x", "abcdef0123456789abcdef0123456789\r\n" }) |invalid|
        try std.testing.expect(!validInstallationId(invalid));
    try std.testing.expect(validInstallationId(id));
}

test "HTTP streaming decodes compressed Zstd blocks across buffer boundaries" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const frame = @embedFile("testdata/http-compressed-blocks.zst");
    // A valid skippable frame positions the compressed Huffman table across
    // the transport's 64 KiB boundary. Decoding raw blocks cannot expose this.
    const frame_offset = 64 * 1024 - 20;
    const compressed = try allocator.alloc(u8, frame_offset + frame.len);
    defer allocator.free(compressed);
    @memset(compressed[0..frame_offset], 0);
    std.mem.writeInt(u32, compressed[0..4], 0x184d2a50, .little);
    std.mem.writeInt(u32, compressed[4..8], frame_offset - 8, .little);
    @memcpy(compressed[frame_offset..], frame);
    var server = try TestServer.init();
    defer server.deinit();
    const url = try server.url("/archive.tar.zst");
    defer allocator.free(url);
    server.steps = &.{.{ .path = "/archive.tar.zst", .body = compressed }};
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    const Context = struct {
        size: usize = 0,
        hash: [32]u8 = undefined,
        fn consume(pointer: *anyopaque, input: *Io.Reader) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            const zstd = std.compress.zstd;
            const window = try std.testing.allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
            defer std.testing.allocator.free(window);
            var decoder: zstd.Decompress = .init(input, window, .{ .verify_checksum = false });
            var digest: std.crypto.hash.sha2.Sha256 = .init(.{});
            var bytes: [4096]u8 = undefined;
            while (true) {
                const count = decoder.reader.readSliceShort(&bytes) catch |err| return decoder.err orelse err;
                if (count == 0) break;
                self.size += count;
                digest.update(bytes[0..count]);
            }
            self.hash = digest.finalResult();
        }
    };
    var context: Context = .{};
    try fetch(allocator, io, url, &context, Context.consume, .{ .timeout_ms = 5000 });
    try serving.await(io);
    try std.testing.expectEqual(@as(usize, 8192), context.size);
    try std.testing.expectEqualStrings("07e0756ccdfdb405f9e883e589b1f338f6b53daff3f1783dfbbda63320374c52", &std.fmt.bytesToHex(context.hash, .lower));
}

test "HTTP redirect loops stop after five followed responses" {
    const allocator = std.testing.allocator;
    var server = try TestServer.init();
    defer server.deinit();
    const start = try server.url("/loop");
    defer allocator.free(start);
    const steps: [6]TestServer.Step = @splat(.{ .path = "/loop", .status = 302, .location = "/loop" });
    server.steps = &steps;
    try std.testing.expectError(error.TooManyUpdateRedirects, testDownload(&server, start, .{ .timeout_ms = 3000 }));
}

test "HTTP redirects cannot escape local HTTP policy or omit a destination" {
    const allocator = std.testing.allocator;
    for ([_]?[]const u8{ "http://example.test/artifact", null }) |location| {
        var server = try TestServer.init();
        defer server.deinit();
        const start = try server.url("/start");
        defer allocator.free(start);
        server.steps = &.{.{ .path = "/start", .status = 302, .location = location }};
        try std.testing.expectError(if (location != null) error.InsecureUpdateUrl else error.UpdateRedirectLocationMissing, testDownload(&server, start, .{ .timeout_ms = 3000 }));
    }
}

test "the download deadline covers the complete redirect chain" {
    const allocator = std.testing.allocator;
    var server = try TestServer.init();
    defer server.deinit();
    const start = try server.url("/start");
    defer allocator.free(start);
    server.steps = &.{
        .{ .path = "/start", .status = 302, .location = "/final", .delay_ms = 60 },
        .{ .path = "/final", .body = "late payload", .delay_ms = 60 },
    };
    const result = testDownload(&server, start, .{ .timeout_ms = 100 });
    defer if (result) |bytes| allocator.free(bytes) else |_| {};
    try std.testing.expectError(error.UpdateDownloadTimeout, result);
}

test "a delayed timer cannot accept a transfer completed past the deadline" {
    const allocator = std.testing.allocator;
    var server = try TestServer.init();
    defer server.deinit();
    const start = try server.url("/start");
    defer allocator.free(start);
    server.steps = &.{
        .{ .path = "/start", .status = 302, .location = "/final", .delay_ms = 60 },
        .{ .path = "/final", .body = "late payload", .delay_ms = 60 },
    };

    // Delay only the client's deadline task. The server still uses the real
    // test IO, so the transfer finishes first but beyond its original budget.
    // This reproduces a delayed timer on a busy VM without scheduling races.
    var delayed_timer_vtable = std.testing.io.vtable.*;
    delayed_timer_vtable.sleep = struct {
        fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
            const delayed: Io.Timeout = switch (timeout) {
                .deadline => |deadline| .{ .deadline = deadline.addDuration(.{
                    .raw = .fromMilliseconds(1000),
                    .clock = deadline.clock,
                }) },
                else => timeout,
            };
            return std.testing.io.vtable.sleep(userdata, delayed);
        }
    }.sleep;
    const io: Io = .{ .userdata = std.testing.io.userdata, .vtable = &delayed_timer_vtable };
    const result = testDownloadWithIo(&server, start, .{ .timeout_ms = 100 }, io);
    defer if (result) |bytes| allocator.free(bytes) else |_| {};
    try std.testing.expectError(error.UpdateDownloadTimeout, result);
}

const WorkerTestConsumer = struct {
    received: std.atomic.Value(usize) = .init(0),
    fn consume(pointer: *anyopaque, reader: *Io.Reader) !void {
        const self: *@This() = @ptrCast(@alignCast(pointer));
        var bytes: [256]u8 = undefined;
        while (true) {
            var slices = [_][]u8{&bytes};
            const count = reader.readVec(&slices) catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            _ = self.received.fetchAdd(count, .release);
        }
    }
};

fn expectBounded(started: Io.Clock.Timestamp, milliseconds: u32) !void {
    const latest = started.addDuration(.{ .raw = .fromMilliseconds(milliseconds), .clock = .awake });
    try std.testing.expect(Io.Clock.Timestamp.now(std.testing.io, .awake).compare(.lt, latest));
}

test "Windows worker hard deadline kills a noncooperative native wait and permits retry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var context: WorkerTestConsumer = .{};
    const started = Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.UpdateDownloadTimeout, fetchWorker(a, io, @import("update_http_test_options").worker_path, "--update-http-worker-stall", "https://example.test/never-contacted", &context, WorkerTestConsumer.consume, .{ .timeout_ms = 3000 }));
    try expectBounded(started, 8000);
    try std.testing.expectEqual(@as(usize, 5), context.received.load(.acquire));
    var server = try TestServer.init();
    defer server.deinit();
    const url = try server.url("/retry");
    defer a.free(url);
    server.steps = &.{.{ .path = "/retry", .body = "retry succeeded" }};
    const body = try testDownload(&server, url, .{ .timeout_ms = 5000 });
    defer a.free(body);
    try std.testing.expectEqualStrings("retry succeeded", body);
}

test "Windows worker deadline covers stalled headers body and continuous trickles" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const trickle: [100]u8 = @splat('x');
    for ([_]TestServer.Step{
        .{ .path = "/stall", .body = "payload", .delay_ms = 10000 },
        .{ .path = "/stall", .body = "payload", .body_delay_ms = 10000 },
        .{ .path = "/stall", .body = &trickle, .byte_delay_ms = 100 },
    }) |step| {
        var server = try TestServer.init();
        defer server.deinit();
        const url = try server.url("/stall");
        defer a.free(url);
        server.steps = &.{step};
        const started = Io.Clock.Timestamp.now(std.testing.io, .awake);
        try std.testing.expectError(error.UpdateDownloadTimeout, testDownload(&server, url, .{ .timeout_ms = 3000 }));
        try expectBounded(started, 8000);
        try std.testing.expectEqual(@as(usize, 1), server.requests.load(.acquire));
        if (step.byte_delay_ms != 0) try std.testing.expect(server.body_bytes.load(.acquire) > 0);
    }
}

test "Windows worker requires successful exit after a complete body" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var context: WorkerTestConsumer = .{};
    try std.testing.expectError(error.UpdateHttpWorkerFailed, fetchWorker(std.testing.allocator, std.testing.io, @import("update_http_test_options").worker_path, "--update-http-worker-exit-failure", "https://example.test/never-contacted", &context, WorkerTestConsumer.consume, .{ .timeout_ms = 5000 }));
    try std.testing.expectEqual(@as(usize, 13), context.received.load(.acquire));
}

test "Windows worker preserves HTTP errors when archive consumer rejects EOF" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const ConsumerFixture = struct {
        fn consume(_: *anyopaque, reader: *Io.Reader) !void {
            _ = try reader.takeArray(512);
            return error.UnexpectedArchiveBody;
        }
    };
    var context: u8 = 0;
    var server = try TestServer.init();
    defer server.deinit();
    const url = try server.url("/missing");
    defer a.free(url);
    server.steps = &.{.{ .path = "/missing", .status = 404 }};
    var serving = try io.concurrent(TestServer.serve, .{&server});
    defer serving.cancel(io) catch {};
    try std.testing.expectError(error.UpdateArtifactNotFound, fetch(a, io, url, &context, ConsumerFixture.consume, .{ .timeout_ms = 5000 }));
    try serving.await(io);
}

test "Windows worker cancellation joins an uncancellable child before returning" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var context: WorkerTestConsumer = .{};
    var transfer = try io.concurrent(fetchWorker, .{ std.testing.allocator, io, @import("update_http_test_options").worker_path, "--update-http-worker-stall", "https://example.test/never-contacted", &context, WorkerTestConsumer.consume, Options{ .timeout_ms = 10000 } });
    var joined = false;
    defer if (!joined) transfer.cancel(io) catch {};
    const ready_deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake } }).toDeadline(io);
    while (context.received.load(.acquire) == 0) {
        if (Io.Clock.Timestamp.now(io, .awake).compare(.gte, ready_deadline.deadline)) return error.WorkerDidNotStart;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    const started = Io.Clock.Timestamp.now(io, .awake);
    const result = transfer.cancel(io);
    joined = true;
    try std.testing.expectError(error.Canceled, result);
    try expectBounded(started, 5000);
}

test "Windows worker deadline includes a blocked stdin request" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var url: [8100]u8 = @splat('x');
    const prefix = "https://example.test/";
    @memcpy(url[0..prefix.len], prefix);
    var context: WorkerTestConsumer = .{};
    const started = Io.Clock.Timestamp.now(std.testing.io, .awake);
    // The fixture never reads stdin. This request exceeds the pipe capacity,
    // so a write performed before the supervisor starts would hang forever.
    try std.testing.expectError(error.UpdateDownloadTimeout, fetchWorker(a, std.testing.io, @import("update_http_test_options").worker_path, "--update-http-worker-stall", &url, &context, WorkerTestConsumer.consume, .{ .timeout_ms = 3000 }));
    try expectBounded(started, 8000);
    try std.testing.expectEqual(@as(usize, 0), context.received.load(.acquire));
}

test "Windows worker job terminates its worker when the preparation owner dies" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("update_http_owner_death_test.zig").run(@import("update_http_test_options").worker_path);
}

test "Windows disposable completion preserves cleanup and status without joining a stuck global pool" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try @import("update_process_exit_test.zig").run(@import("update_http_test_options").worker_path);
    if (builtin.cpu.arch == .aarch64) {
        try @import("update_process_exit_test.zig").run(@import("update_http_test_options").emulated_worker_path);
    }
}

test "HTTPS smoke diagnoses only known worker stages without accepting incomplete results" {
    const t = std.testing;
    var d = WorkerDiagnostics{};
    try t.expectEqualStrings("unobserved", d.lastStage());
    const progress = stage_prefix ++ "connect_tls\n" ++ stage_prefix ++ "response_head\n" ++
        stage_prefix ++ "private-data\nnoise " ++ stage_prefix ++ "cleanup\n";
    @memcpy(d.buffer[0..progress.len], progress);
    d.len = progress.len;
    try t.expectEqualStrings("response_head", d.lastStage());
    try t.expectError(error.UpdateHttpWorkerFailed, d.result(0));

    const done = stage_prefix ++ "report_result\n" ++ result_prefix ++ "OK\n";
    @memcpy(d.buffer[d.len..][0..done.len], done);
    d.len += done.len;
    try t.expectEqualStrings("report_result", d.lastStage());
    try d.result(0);
    try t.expectError(error.UpdateHttpWorkerFailed, d.result(1));
}

test "artifact downloads keep configured HTTP on the installed host and port" {
    const a = std.testing.allocator;
    const base = "http://updates.lan:8080/release/";
    try std.testing.expectError(error.InsecureUpdateUrl, checkedUri(base));
    const url = try redirectWithPolicy(a, base, "next", true);
    defer a.free(url);
    try std.testing.expectEqualStrings("http://updates.lan:8080/release/next", url);
    try std.testing.expectError(error.UnsafeUpdateRedirect, redirectWithPolicy(a, base, "http://other.lan:8080/next", true));
}
