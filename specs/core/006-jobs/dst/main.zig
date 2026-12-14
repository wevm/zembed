//! Simulate Jobpipes P1 through P4 through cooperative children and a file driver.
//! The oracle compares the sink with the source, independent of the ring and schedule.
const std = @import("std");
const kernel = @import("kernel");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const Bytes = []const u8;
const payload = "abcde\x00fghijklmnop\xffqrstuvwxyz";

const programs = [_]kernel.Program{
    .{ .name = "parent", .run = parent, .portable = true },
    .{ .name = "source", .run = source, .portable = true },
    .{ .name = "sink", .run = sink, .portable = true },
    .{ .name = "local", .run = sink },
    .{ .name = "commit", .run = commit, .portable = true },
    .{ .name = "scratch", .run = scratch, .portable = true },
};

fn parent(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    if (ctx.args.len == 0) return .{ .pipeline = &.{ .{ .name = "source" }, .{ .name = "sink" } } };
    if (std.mem.eql(u8, ctx.args[0], "local"))
        return .{ .pipeline = &.{ .{ .name = "commit" }, .{ .name = "local" } } };
    return .{ .pipeline = &.{ .{ .name = "commit" }, .{ .name = "missing" } } };
}

fn source(ctx: *kernel.Context) kernel.Action {
    const options: *const Schedule = @ptrCast(@alignCast(ctx.host.?));
    if (ctx.initial) return .{ .stdout = payload[0..3] };
    if (ctx.broken) {
        if (ctx.count != 0 or options.gate != .close) return .fail;
        if (ctx.state[1] == 0) {
            ctx.state[1] = 1;
            return .{ .stderr = "broken" };
        }
        return .fail;
    }
    if (ctx.state[1] != 0) return .{ .exit = 1 };
    // No nonempty offer may resume with zero progress on an open pipe.
    const offset = ctx.state[0];
    if (ctx.count == 0 or ctx.count > payload.len - offset) return .fail;
    if (offset == 0 and ctx.count != @min(options.capacity, 3)) return .fail;
    ctx.state[0] += @intCast(ctx.count);
    if (ctx.state[0] == payload.len) return .{ .exit = 0 };
    return .{ .stdout = payload[ctx.state[0]..] };
}

fn sink(ctx: *kernel.Context) kernel.Action {
    const options: *const Schedule = @ptrCast(@alignCast(ctx.host orelse return .fail));
    if (ctx.initial and options.gate != .open)
        return .{ .file = .{ .kind = .read, .id = 1, .path = "gate" } };
    if (ctx.reply) |reply| {
        if (reply != .ok) return .fail;
        if (options.gate == .close) return .{ .exit = 7 };
    }
    if (ctx.state[0] == 0) {
        ctx.state[0] = 1;
        return .{ .read = options.chunk };
    }
    if (ctx.count != ctx.input.len) return .fail;
    if (ctx.eof) return if (ctx.count == 0) .{ .exit = 7 } else .fail;
    if (ctx.count == 0 or ctx.count > options.chunk) return .fail;
    ctx.state[0] = 0;
    return .{ .stdout = ctx.input };
}

const Schedule = struct {
    capacity: u8,
    chunk: u8,
    gate: enum { open, drain, close, cancel } = .open,
    output: u32 = payload.len,
};

fn pipeline(gpa: std.mem.Allocator, options: Schedule) !void {
    var schedule = options;
    const job = try kernel.Job.init(gpa, &programs, .{ .name = "parent", .host = &schedule }, .{
        .pipe_bytes = options.capacity,
        .output_bytes = options.output,
        .fuel = 128,
    });
    defer job.deinit();

    if (options.gate != .open) {
        // Three slots: parent waits for both children, writer for space, reader for a file.
        for (0..4) |_| try expect(job.step());
        try expect(!job.step());
        const gate = job.pending(2) orelse return error.PeerNotParked;
        try equal("gate", gate.path);
        if (options.gate == .cancel) {
            try expect(job.cancel().status == .cancelled);
            try expect(!job.complete(2, gate.id, .{ .ok = "" }));
            return;
        }
        try expect(job.complete(2, gate.id, .{ .ok = "" }));
    }
    const result = job.wait();
    try expect(result.status == .exited);
    try expect(result.code == 7);
    if (options.gate == .close) {
        try equal("broken", result.stderr);
        try equal("", result.stdout);
    } else {
        try equal("", result.stderr);
        try equal(payload[0..options.output], result.stdout);
        try expect(result.truncated == (options.output < payload.len));
    }
}

fn commit(ctx: *kernel.Context) kernel.Action {
    if (ctx.initial) return .{ .file = .{
        .kind = .append,
        .id = 42,
        .path = "log",
        .data = "entry\n",
    } };
    const reply = ctx.reply orelse return .fail;
    return switch (reply) {
        .ok => .{ .exit = 0 },
        .denied => .{ .exit = 1 },
        else => .fail,
    };
}

fn cancellation(gpa: std.mem.Allocator) !void {
    for (0..3) |cut| {
        const job = try kernel.Job.init(gpa, &programs, .{ .name = "commit" }, .{});
        defer job.deinit();
        if (cut > 0) {
            try expect(job.step());
            try expect(job.pending(0) != null);
            try expect(!job.complete(0, 41, .{ .ok = "" }));
        }
        if (cut == 2) try expect(job.complete(0, 42, .{ .ok = "" }));
        const expected: kernel.Status = if (cut == 1) .uncertain else .cancelled;
        try expect(job.cancel().status == expected);
        try expect(job.pending(0) == null);
        try expect(!job.complete(0, 42, .{ .ok = "" }));
        try expect(job.wait().status == expected);
    }
}

// A child owns the append. Its stdout retains the effect even if the receipt never arrives.
fn worker(io: std.Io, data: Bytes, confirm: bool) !void {
    try std.Io.File.stdout().writeStreamingAll(io, data);
    if (confirm) try std.Io.File.stdout().writeStreamingAll(io, "ok\n");
    try std.posix.raise(.KILL);
    return error.Survived;
}

fn loss(init: std.process.Init, exe: Bytes) !void {
    for ([_]bool{ false, true }) |confirmed| {
        const job = try kernel.Job.init(init.gpa, &programs, .{ .name = "commit" }, .{});
        defer job.deinit();
        try expect(job.step());
        const file = job.pending(0) orelse return error.NoDispatch;
        try expect(file.kind == .append);
        try equal("log", file.path);
        const run = try std.process.run(init.gpa, init.io, .{
            .argv = &.{ exe, "worker", file.data, if (confirmed) "ack" else "cut" },
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(1024),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
        });
        defer init.gpa.free(run.stdout);
        defer init.gpa.free(run.stderr);
        try expect(run.term == .signal and run.term.signal == .KILL);
        try equal("", run.stderr);
        try equal(if (confirmed) "entry\nok\n" else "entry\n", run.stdout);
        const receipt = std.mem.endsWith(u8, run.stdout, "ok\n");
        try expect(job.complete(0, file.id, if (receipt) .{ .ok = "" } else .uncertain));
        try expect(!job.complete(0, file.id, .{ .ok = "" }));
        const result = job.wait();
        if (confirmed) try expect(result.code == 0) else try expect(result.status == .uncertain);
        try expect(job.pending(0) == null);
    }
}

fn scratch(ctx: *kernel.Context) kernel.Action {
    const path = "/tmp/shared";
    const phase = ctx.state[0];
    ctx.state[0] += 1;
    if (phase == 0) return .{ .file = .{ .id = 1, .kind = .read, .path = path } };
    const reply = ctx.reply orelse return .fail;
    if (phase == 1 and reply == .missing) return .{ .file = .{
        .id = 2,
        .kind = .write,
        .path = path,
        .data = ctx.args[0],
    } };
    if (reply != .ok) return .fail;
    if (phase == 2) return .{ .file = .{ .id = 3, .kind = .read, .path = path } };
    if (phase == 3 and std.mem.eql(u8, reply.ok, ctx.args[0])) return .{ .exit = 0 };
    return .fail;
}

fn isolation(gpa: std.mem.Allocator) !void {
    const a = try kernel.Job.init(gpa, &programs, .{ .name = "scratch", .args = &.{"a"} }, .{});
    defer a.deinit();
    const b = try kernel.Job.init(gpa, &programs, .{ .name = "scratch", .args = &.{"b"} }, .{});
    defer b.deinit();
    for ([_]*kernel.Job{ a, b, a, b }) |job| {
        for (0..2) |_| {
            try expect(job.step());
            try expect(job.pending(0) == null);
        }
    }
    try expect(a.wait().code == 0);
    try expect(b.wait().code == 0);
}

fn limits(gpa: std.mem.Allocator) !void {
    for ([_]Bytes{ "missing", "local" }) |child| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "parent",
            .args = &.{child},
        }, .{ .portable = true });
        defer job.deinit();
        const result = job.wait();
        try expect(result.status == .failed);
        try expect(result.fuel == 1);
    }
    for (0..3) |fuel| {
        const job = try kernel.Job.init(gpa, &programs, .{ .name = "commit" }, .{
            .write = false,
            .fuel = fuel,
        });
        defer job.deinit();
        try expect(job.step() == (fuel != 0));
        try expect(job.pending(0) == null);
        const result = job.wait();
        try expect(result.fuel == fuel);
        if (fuel == 2) try expect(result.code == 1) else try expect(result.status == .limited);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 4 and std.mem.eql(u8, args[1], "worker"))
        return worker(init.io, args[2], std.mem.eql(u8, args[3], "ack"));
    // At capacity five a read of two leaves one byte. The next four wrap past the tail.
    for ([_]u8{ 1, 2, 3, 5, 8 }) |capacity| {
        for ([_]u8{ 1, 2, 4, 9 }) |chunk| {
            try pipeline(init.gpa, .{ .capacity = capacity, .chunk = chunk });
        }
    }
    try pipeline(init.gpa, .{ .capacity = 2, .chunk = 1, .gate = .drain });
    try pipeline(init.gpa, .{ .capacity = 2, .chunk = 1, .gate = .close });
    try pipeline(init.gpa, .{ .capacity = 2, .chunk = 1, .gate = .cancel });
    try pipeline(init.gpa, .{ .capacity = 5, .chunk = 2, .output = 7 });
    try cancellation(init.gpa);
    try isolation(init.gpa);
    try limits(init.gpa);
    if (@import("builtin").os.tag != .windows) try loss(init, args[0]);
}
