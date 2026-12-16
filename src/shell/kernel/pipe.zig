//! Jobpipes P1 through P4: a bounded byte FIFO with nonblocking endpoint operations.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

pub const Pipe = struct {
    const limit = 4096;
    const spans = !@import("builtin").cpu.arch.isWasm();

    capacity: u32 = limit,
    head: u32 = 0,
    len: u32 = 0,
    reader_closed: bool = false,
    writer_closed: bool = false,
    // A nonempty FIFO may point into the job's immutable input instead of the ring.
    start: ?u32 = null,
    storage: [limit]u8 = @splat(0),

    pub fn reset(self: *Pipe, capacity: u32) void {
        assert(capacity > 0);
        assert(capacity <= limit);
        self.capacity = capacity;
        self.head = 0;
        self.len = 0;
        self.reader_closed = false;
        self.writer_closed = false;
        self.start = null;
    }

    pub fn write(self: *Pipe, bytes: []const u8) error{ WouldBlock, BrokenPipe }!u32 {
        assert(self.len <= self.capacity);
        assert(bytes.len <= max_len);
        return self.writeFrom(bytes, "");
    }

    /// All offers on this edge share one immutable input until the last read.
    pub fn writeFrom(
        self: *Pipe,
        bytes: []const u8,
        input: []const u8,
    ) error{ WouldBlock, BrokenPipe }!u32 {
        assert(self.capacity <= limit);
        assert(self.len <= self.capacity);
        if (bytes.len == 0) return 0;
        // P4. Closure takes priority over backpressure.
        if (self.reader_closed or self.writer_closed) return error.BrokenPipe;
        // P1. Commit only the prefix that fits, even across the ring boundary.
        if (self.len == self.capacity) return error.WouldBlock;
        const n: u32 = @intCast(@min(bytes.len, self.capacity - self.len));
        if (spans and self.len == 0 and input.len >= n) {
            const offset = @intFromPtr(bytes.ptr) -% @intFromPtr(input.ptr);
            if (offset <= input.len - n) self.start = @intCast(offset);
        }
        if (if (spans) self.start else null) |start| {
            const end = start + self.len;
            if (end + n <= input.len and bytes.ptr == input[end..].ptr) {
                self.len += n;
                return n;
            }
            // A different source joins an unread span. Move the prefix into the ring once.
            @memcpy(self.storage[0..self.len], input[start..end]);
            self.head = 0;
            self.start = null;
        }
        const tail = (self.head + self.len) % self.capacity;
        const first = @min(n, self.capacity - tail);
        @memcpy(self.storage[tail..][0..first], bytes[0..first]);
        @memcpy(self.storage[0 .. n - first], bytes[first..n]);
        self.len += n;
        assert(self.len <= self.capacity);
        return n;
    }

    pub fn read(self: *Pipe, out: []u8) error{WouldBlock}!u32 {
        assert(out.len <= max_len);
        assert(self.start == null);
        var source: ?u32 = null;
        return self.readSpan(out, &source);
    }

    /// Return the input offset in source instead of filling out for an immutable span.
    pub fn readSpan(self: *Pipe, out: []u8, source: *?u32) error{WouldBlock}!u32 {
        assert(self.capacity <= limit);
        assert(self.len <= self.capacity);
        source.* = if (spans) self.start else null;
        if (out.len == 0 or self.reader_closed) return 0;
        // P3. The last writer leaves buffered bytes available before EOF.
        if (self.len == 0) return if (self.writer_closed) 0 else error.WouldBlock;
        // P2. The head advances by exactly the number of bytes delivered.
        const n: u32 = @intCast(@min(out.len, self.len));
        if (source.*) |start| {
            self.start = if (n == self.len) null else start + n;
        } else {
            const first = @min(n, self.capacity - self.head);
            @memcpy(out[0..first], self.storage[self.head..][0..first]);
            @memcpy(out[first..n], self.storage[0 .. n - first]);
        }
        self.head = (self.head + n) % self.capacity;
        self.len -= n;
        assert(self.head < self.capacity);
        return n;
    }

    pub fn closeReader(self: *Pipe) void {
        assert(self.capacity <= Pipe.limit);
        assert(self.len <= self.capacity);
        self.reader_closed = true;
    }

    pub fn closeWriter(self: *Pipe) void {
        assert(self.capacity <= Pipe.limit);
        assert(self.len <= self.capacity);
        self.writer_closed = true;
    }
};
