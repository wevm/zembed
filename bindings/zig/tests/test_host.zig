//! Host actions and checks that the colocated SDK tests share. No module imports it.
const std = @import("std");
const sdk = @import("sdk");
const testing = std.testing;
const Io = std.Io;

/// Fail unless output item `index` is text equal to `want`.
pub fn expectText(output: []const sdk.Output, index: u32, want: []const u8) !void {
    try testing.expect(index < output.len);
    try testing.expect(output[index] == .text);
    try testing.expectEqualStrings(want, output[index].text);
}

/// Fail unless event `index` is text output equal to `want`.
pub fn expectEvent(events: []const sdk.Event, index: u32, want: []const u8) !void {
    try testing.expect(index < events.len);
    try testing.expect(events[index] == .output);
    try expectText(&.{events[index].output}, 0, want);
}

/// Fail unless the run returned exactly one text item equal to `want`.
pub fn expectOnly(run: sdk.Run, want: []const u8) !void {
    try testing.expectEqual(1, run.output.len);
    try expectText(run.output, 0, want);
}

/// Run fresh JavaScript and fail unless it returns exactly one text item equal to `want`.
pub fn expectRun(js: anytype, source: []const u8, want: []const u8) !void {
    var diag = sdk.Diagnostics.init(testing.allocator);
    defer diag.deinit();
    var run = js.exec(source, .{ .diagnostics = &diag }) catch |err| {
        if (diag.failure) |failure| std.log.err("{s}", .{failure.stack orelse failure.message});
        if (diag.tool) |name| std.log.err("denied {s}", .{name});
        return err;
    };
    defer run.deinit();
    try expectOnly(run, want);
}

/// Fail unless the call returns `want`, and release a run it returns by mistake.
pub fn expectExecError(want: sdk.ExecError, result: sdk.ExecError!sdk.Run) !void {
    if (result) |run| {
        var owned = run;
        owned.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(want, err);
}

/// Repeat `text` `count` times. The caller owns the result.
pub fn repeat(gpa: std.mem.Allocator, text: []const u8, count: u32) ![]u8 {
    std.debug.assert(text.len != 0);
    const out = try gpa.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    std.debug.assert(out.len == text.len * count);
    return out;
}

/// Answer with the call's input.
pub fn echo(_: ?*anyopaque, _: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
    std.debug.assert(call.name.len != 0);
    return .{ .value = call.input };
}

/// Answer 21.
pub fn price(_: ?*anyopaque, _: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
    std.debug.assert(call.name.len != 0);
    return .{ .value = "21" };
}

/// Reject with a fixed message.
pub fn refuse(_: ?*anyopaque, _: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
    std.debug.assert(call.name.len != 0);
    return .{ .message = "Refused" };
}

/// Count calls in the context and answer the new count.
pub const Counter = struct {
    count: std.atomic.Value(u32) = .init(0),
    buffer: [16]u8 = undefined,

    pub fn tick(ctx: ?*anyopaque, _: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
        const self: *Counter = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(call.name.len != 0);
        const n = self.count.fetchAdd(1, .monotonic) + 1;
        // A concurrent caller may overwrite the digits. Only the count matters to the checks.
        return .{ .value = std.fmt.bufPrint(&self.buffer, "{d}", .{n}) catch unreachable };
    }

    pub fn load(self: *Counter) u32 {
        return self.count.load(.monotonic);
    }
};

/// Signal `started` and wait for cancellation or `release`, then answer null.
pub const Gate = struct {
    started: Io.Event = .unset,
    release: Io.Event = .unset,
    canceled: std.atomic.Value(bool) = .init(false),

    pub fn hold(ctx: ?*anyopaque, io: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(call.name.len != 0);
        self.started.set(io);
        self.release.waitTimeout(io, timeout) catch |err| switch (err) {
            error.Canceled => {
                self.canceled.store(true, .monotonic);
                return error.Canceled;
            },
            error.Timeout => return .{ .message = "Timeout" },
        };
        return .{ .value = "null" };
    }

    /// Wait until an action entered the gate.
    pub fn entered(self: *Gate, io: Io) !void {
        try self.started.waitTimeout(io, timeout);
        std.debug.assert(self.started.isSet());
    }
};

/// The longest wait for another thread's step.
pub const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

/// Record event tags in arrival order, one byte per event.
pub const Log = struct {
    bytes: [64]u8 = undefined,
    len: u32 = 0,

    pub fn add(self: *Log, byte: u8) void {
        std.debug.assert(self.len < self.bytes.len);
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    pub fn written(self: *const Log) []const u8 {
        std.debug.assert(self.len <= self.bytes.len);
        return self.bytes[0..self.len];
    }

    /// The tag of an event: c for a tool, T for a timer, o for text, i for an image, a for
    /// audio, s for a store, x for a cleared timer, m for a message, l for a log line, n for a
    /// notice and y for a yield.
    pub fn tag(event: sdk.Event) u8 {
        return switch (event) {
            .call => |call| if (call.timer_ms != null) 'T' else 'c',
            .output => |item| switch (item) {
                .text => 'o',
                .image => 'i',
                .audio => 'a',
            },
            .store => 's',
            .cleared => 'x',
            .message => 'm',
            .log => 'l',
            .notice => 'n',
            .yield => 'y',
        };
    }

    /// A session listener.
    pub fn listen(ctx: ?*anyopaque, event: sdk.Event) void {
        const self: *Log = @ptrCast(@alignCast(ctx.?));
        self.add(tag(event));
    }

    /// A host hook.
    pub fn hook(ctx: ?*anyopaque, event: sdk.Event) Io.Cancelable!void {
        const self: *Log = @ptrCast(@alignCast(ctx.?));
        self.add(tag(event));
    }
};
