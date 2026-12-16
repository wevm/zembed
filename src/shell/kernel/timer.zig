//! A host lends one monotonic time domain per job. No clock or handles enter a process image.
const std = @import("std");
const assert = std.debug.assert;

/// The driver updates time before a poll and waits outside the kernel after a timer yield.
/// A process cannot carry an absolute deadline across clock domains.
pub const Driver = struct {
    now_ns: u64,
    ceiling_ns: u64,
    wake_ns: ?u64 = null,
    /// Only a root wrapper with a single sleeping child may arm this deadline.
    child_end_ns: ?u64 = null,

    pub fn advance(self: *Driver, sample_ns: u64) error{InvalidClock}!void {
        assert(self.now_ns <= self.ceiling_ns);
        if (sample_ns < self.now_ns or sample_ns > self.ceiling_ns) return error.InvalidClock;
        self.now_ns = sample_ns;
        self.wake_ns = null;
    }

    pub fn deadline(self: Driver, delay_ns: u64) error{Limit}!u64 {
        assert(self.now_ns <= self.ceiling_ns);
        const end = std.math.add(u64, self.now_ns, delay_ns) catch return error.Limit;
        if (end > self.ceiling_ns) return error.Limit;
        std.debug.assert(end >= self.now_ns);
        return end;
    }

    pub fn ready(self: *Driver, end: u64) error{Limit}!bool {
        assert(self.now_ns <= self.ceiling_ns);
        if (end > self.ceiling_ns or self.now_ns > self.ceiling_ns) return error.Limit;
        if (self.now_ns >= end) return true;
        self.wake_ns = @min(self.wake_ns orelse end, end);
        std.debug.assert(self.wake_ns.? > self.now_ns);
        return false;
    }
};
