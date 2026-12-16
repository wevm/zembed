//! A chunk stays in the process image until the final acknowledgment, including across a cut.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const cursor = @import("cursor.zig");

pub const Stream = extern struct {
    /// A stage with a kernel-owned chunk advances the same cursor without a second buffer.
    pub const advance = cursor.advance;

    total: u32 = 0,
    sent: u32 = 0,
    bytes: [16384]u8 = @splat(0),

    pub fn append(self: *Stream, bytes: []const u8) error{Limit}!void {
        assert(bytes.len <= max_len);
        if (self.total > self.bytes.len or bytes.len > self.bytes.len - self.total)
            return error.Limit;
        @memcpy(self.bytes[self.total..][0..bytes.len], bytes);
        self.total += @intCast(bytes.len);
        std.debug.assert(self.total <= self.bytes.len);
    }

    /// The suffix borrows this stream until the next read or acknowledgment.
    pub fn pending(self: *const Stream) error{Invalid}![]const u8 {
        if (self.total > self.bytes.len or self.sent > self.total) return error.Invalid;
        return self.bytes[self.sent..self.total];
    }

    pub fn acknowledge(self: *Stream, count: u32) error{Invalid}!void {
        self.sent = try cursor.advance(self.sent, self.total, count);
        if (self.sent == self.total) {
            self.sent = 0;
            self.total = 0;
        }
    }
};
