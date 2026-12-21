// Thin Zig bindings for the browser guest ABI. No AssemblyScript runtime is
// linked. The host consumes pointers synchronously during each call.
const unicode = @import("std").unicode;
const host = struct {
    extern "hop" fn window(title: usize) void;
    extern "hop" fn signal(name: usize, value: f64) void;
    extern "hop" fn text(name: usize, value: usize) void;
    extern "hop" fn setValue(id: usize, value: usize) void;
    extern "hop" fn readValue(id: usize, ptr: usize, capacity: usize) usize;
};

// The worker reads UTF-16LE with a four-byte byte count immediately before
// the payload. Encode the signal names at compile time.
fn key(comptime name: []const u8) usize {
    const words = comptime unicode.utf8ToUtf16LeStringLiteral(name);
    const Key = extern struct { bytes: u32, data: [words.len + 1]u16 };
    const literal = &struct {
        const value = Key{ .bytes = words.len * 2, .data = words[0 .. words.len + 1].* };
    }.value;
    return @intFromPtr(&literal.data);
}

pub fn window(comptime title: []const u8) void {
    host.window(key(title));
}

pub fn signal(comptime name: []const u8, number: f64) void {
    host.signal(key(name), number);
}

const String = extern struct {
    bytes: u32 = 0,
    data: [4096]u16 = undefined,

    fn encode(self: *String, utf8: []const u8) !usize {
        if (try unicode.calcUtf16LeLen(utf8) > self.data.len) return error.StringTooLong;
        self.bytes = @intCast(2 * try unicode.utf8ToUtf16Le(&self.data, utf8));
        return @intFromPtr(&self.data);
    }
};

pub fn text(comptime name: []const u8, utf8: []const u8) !void {
    var string: String = .{};
    host.text(key(name), try string.encode(utf8));
}

pub fn setValue(comptime id: []const u8, utf8: []const u8) !void {
    var string: String = .{};
    host.setValue(key(id), try string.encode(utf8));
}

// The shared worker returns zero if the field is absent, empty or too large.
pub fn value(comptime id: []const u8, buffer: []u8) []const u8 {
    const length = host.readValue(key(id), @intFromPtr(buffer.ptr), buffer.len);
    return buffer[0..length];
}
