//! Jobpipes P1 through P4: a bounded byte FIFO with nonblocking endpoint operations.
const std = @import("std");
const assert = std.debug.assert;

pub const Pipe = struct {
    const limit = 4096;

    storage: [limit]u8 = @splat(0),
    capacity: u32 = limit,
    head: u32 = 0,
    len: u32 = 0,
    reader_closed: bool = false,
    writer_closed: bool = false,

    pub fn write(self: *Pipe, bytes: []const u8) error{ WouldBlock, BrokenPipe }!u32 {
        assert(self.capacity <= limit);
        assert(self.len <= self.capacity);
        if (bytes.len == 0) return 0;
        // P4. Closure takes priority over backpressure.
        if (self.reader_closed or self.writer_closed) return error.BrokenPipe;
        // P1. Commit only the prefix that fits, even across the ring boundary.
        if (self.len == self.capacity) return error.WouldBlock;
        const n: u32 = @intCast(@min(bytes.len, self.capacity - self.len));
        const tail = (self.head + self.len) % self.capacity;
        const first = @min(n, self.capacity - tail);
        @memcpy(self.storage[tail..][0..first], bytes[0..first]);
        @memcpy(self.storage[0 .. n - first], bytes[first..n]);
        self.len += n;
        assert(self.len <= self.capacity);
        return n;
    }

    pub fn read(self: *Pipe, out: []u8) error{WouldBlock}!u32 {
        assert(self.capacity <= limit);
        assert(self.len <= self.capacity);
        if (out.len == 0 or self.reader_closed) return 0;
        // P3. The last writer leaves buffered bytes available before EOF.
        if (self.len == 0) return if (self.writer_closed) 0 else error.WouldBlock;
        // P2. The head advances by exactly the number of bytes delivered.
        const n: u32 = @intCast(@min(out.len, self.len));
        const first = @min(n, self.capacity - self.head);
        @memcpy(out[0..first], self.storage[self.head..][0..first]);
        @memcpy(out[first..n], self.storage[0 .. n - first]);
        self.head = (self.head + n) % self.capacity;
        self.len -= n;
        assert(self.head < self.capacity);
        return n;
    }

    pub fn closeReader(self: *Pipe) void {
        assert(self.len <= self.capacity);
        self.reader_closed = true;
    }

    pub fn closeWriter(self: *Pipe) void {
        assert(self.len <= self.capacity);
        self.writer_closed = true;
    }
};
