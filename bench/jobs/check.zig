//! Drive interleaved jobs through short writes, cancellation and child slot reuse.
const std = @import("std");
const Kernel = @import("kernel");
const assert = std.debug.assert;
const expect = std.testing.expect;
const expectBytes = std.testing.expectEqualStrings;

const programs = [_]Kernel.Program{
    .{ .name = "twice", .run = twice },
    .{ .name = "source", .run = prefix },
    .{ .name = "sink", .run = expand },
};

const mixed = [_]Kernel.Program{
    .{ .name = "twice", .run = twice, .portable = true },
    .{ .name = "source", .run = splice, .portable = true, .state_bytes = 0 },
    .{ .name = "sink", .run = drain, .portable = true, .state_bytes = 7 },
};

fn twice(ctx: *Kernel.Context) Kernel.Action {
    assert(ctx.state.len == 65536);
    assert(ctx.state[0] <= 2);
    if (ctx.code != 0 or ctx.state[0] == 2) return .{ .exit = ctx.code };
    ctx.state[0] += 1;
    return .{ .pipeline = &.{ .{ .name = "source" }, .{ .name = "sink" } } };
}

fn fresh(ctx: *Kernel.Context) bool {
    assert(ctx.initial);
    assert(ctx.state.len == 65536);
    if (ctx.input.len != 0 or ctx.eof or ctx.count != 0) return false;
    if (!std.mem.allEqual(u8, ctx.state, 0)) return false;
    ctx.state[ctx.state.len - 1] = 0xff;
    return true;
}

// A short write advances only the output cursor, not the last read.
fn prefix(ctx: *Kernel.Context) Kernel.Action {
    if (ctx.initial) return if (fresh(ctx)) .{ .read = 4 } else .fail;
    if (ctx.broken or ctx.input.len != 4) return .fail;
    const saved = ctx.state[2..6];
    if (ctx.state[0] == 0) {
        @memcpy(saved, ctx.input);
        ctx.state[0] = 1;
        return .{ .stdout = ">" };
    }
    if (!std.mem.eql(u8, saved, ctx.input)) return .fail;
    assert(ctx.count > 0);
    assert(ctx.count <= 4);
    ctx.state[1] += @intCast(ctx.count);
    const sent = ctx.state[1] - 1;
    if (sent == ctx.input.len) return .{ .exit = 0 };
    return .{ .stdout = ctx.input[sent..] };
}

// Delay the first read until a one-byte pipe stalls the second write.
fn expand(ctx: *Kernel.Context) Kernel.Action {
    if (ctx.initial and !fresh(ctx)) return .fail;
    assert(ctx.state[0] <= 4);
    assert(ctx.input.len <= 1);
    switch (ctx.state[0]) {
        0, 1 => {
            ctx.state[0] += 1;
            return .yield;
        },
        2, 4 => {
            if (ctx.state[0] == 4 and !std.mem.eql(u8, ctx.input, ctx.state[2..3])) return .fail;
            ctx.state[0] = 3;
            return .{ .read = 1 };
        },
        3 => {
            if (ctx.eof) return .{ .exit = 0 };
            ctx.state[0] = 4;
            ctx.state[1] = std.ascii.toUpper(ctx.input[0]);
            ctx.state[2] = ctx.input[0];
            return .{ .stdout = ctx.state[1..3] };
        },
        else => unreachable,
    }
}

// Distinct transfer counts encode the next action without continuation bytes.
fn splice(ctx: *Kernel.Context) Kernel.Action {
    assert(ctx.state.len == 0);
    if (ctx.initial) return .{ .read = 4 };
    assert(ctx.input.len == 4);
    return switch (ctx.count) {
        4 => .{ .stdout = ctx.input[0..3] },
        3 => .{ .stdout = "!?" },
        2 => .{ .exit = 0 },
        else => .fail,
    };
}

// Read two bytes before the literal joins the last byte of the stdin span.
fn drain(ctx: *Kernel.Context) Kernel.Action {
    assert(ctx.state.len == 7);
    if (ctx.initial) {
        if (!std.mem.allEqual(u8, ctx.state, 0)) return .fail;
        @memset(ctx.state, 0xff);
        return .yield;
    }
    if (ctx.eof) return .{ .exit = 0 };
    if (ctx.state[0] == 0xff) {
        ctx.state[0] = 0;
        return .{ .read = 2 };
    }
    assert(ctx.input.len == ctx.count);
    ctx.state[0] = 0xff;
    return .{ .stdout = ctx.input };
}

fn check(result: Kernel.Result, expected: []const u8, truncated: bool) !void {
    try expect(result.status == .exited);
    try expect(result.code == 0);
    try expect(result.truncated == truncated);
    try expectBytes("", result.stderr);
    try expectBytes(expected, result.stdout);
}

fn compare(gpa: std.mem.Allocator) !void {
    const request: Kernel.Request = .{ .name = "twice", .stdin = "abcdefgh" };
    // Each pass replaces the fourth byte with two punctuation marks.
    const expected = "abc!?efg!?";
    for ([_]u32{ 10, 1, 3, 9 }) |limit| {
        var limits: Kernel.Limits = .{ .pipe_bytes = 3, .output_bytes = limit };
        const spans = try Kernel.Job.init(gpa, &mixed, request, limits);
        defer spans.deinit();
        limits.portable = true;
        const portable = try Kernel.Job.init(gpa, &mixed, request, limits);
        defer portable.deinit();
        const reference = portable.wait();
        try check(reference, expected[0..limit], limit < expected.len);
        try std.testing.expectEqualDeep(reference, spans.wait());
    }
    var oversized = mixed;
    oversized[0].state_bytes = 65537;
    try std.testing.expectError(error.Limit, Kernel.Job.init(gpa, &oversized, request, .{}));
}

pub fn main(init: std.process.Init) !void {
    try compare(init.gpa);
    var input = "abcdefgh".*;
    const request: Kernel.Request = .{ .name = "twice", .stdin = &input };
    const a = try Kernel.Job.init(init.gpa, &programs, request, .{ .pipe_bytes = 1 });
    defer a.deinit();
    input = "ijklmnop".*;
    const b = try Kernel.Job.init(init.gpa, &programs, request, .{ .pipe_bytes = 3 });
    defer b.deinit();
    input = "qrstuvwx".*;
    const cut = try Kernel.Job.init(init.gpa, &programs, request, .{ .pipe_bytes = 1 });
    defer cut.deinit();

    for (0..6) |_| {
        try expect(a.step());
        try expect(b.step());
        try expect(cut.step());
    }
    const cancelled = cut.cancel();
    try expect(cancelled.status == .cancelled);
    try expect(cancelled.code == null);
    try expectBytes("", cancelled.stdout);
    try expect(!cut.step());

    // Each four-byte group adds a prefix, then each byte expands to uppercase and original.
    const first = a.wait();
    try check(b.wait(), ">>IiJjKkLl>>MmNnOoPp", false);
    try check(first, ">>AaBbCcDd>>EeFfGgHh", false);
    try expect(cut.wait().status == .cancelled);
}
