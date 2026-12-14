//! Run real utility stages with short pipes and transfer the job after each poll.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const expect = std.testing.expect;

fn pipeline(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "jq", .args = &.{".[]"} },
        .{ .name = "sort", .args = &.{"-n"} },
        .{ .name = "cat" },
    } };
}

const programs = [_]kernel.Program{
    .{ .name = "pipeline", .run = pipeline, .portable = true },
    .{ .name = "jq", .run = jobs.poll, .portable = true },
    .{ .name = "sort", .run = jobs.poll, .portable = true },
    .{ .name = "cat", .run = jobs.poll, .portable = true },
    .{ .name = "tee", .run = jobs.poll, .portable = true },
    .{ .name = "printenv", .run = jobs.poll, .portable = true },
};

pub fn main(init: std.process.Init) !void {
    for (1..17) |capacity| {
        const first = try kernel.Job.init(init.gpa, &programs, .{
            .name = "pipeline",
            .stdin = "[31,11,2]",
        }, .{ .pipe_bytes = @intCast(capacity), .portable = true });
        defer first.deinit();
        const second = try kernel.Job.init(init.gpa, &programs, .{
            .name = "pipeline",
        }, .{ .pipe_bytes = @intCast(capacity), .portable = true });
        defer second.deinit();
        var job = first;
        for (0..128) |_| {
            if (!job.step()) break;
            const dest = if (job == first) second else first;
            @memcpy(std.mem.asBytes(&dest.image), std.mem.asBytes(&job.image));
            job = dest;
        } else return error.Stalled;
        const result = job.wait();
        try expect(result.status == .exited);
        try expect(result.code == 0);
        try std.testing.expectEqualStrings("2\n11\n31\n", result.stdout);
    }
    const denied = try kernel.Job.init(init.gpa, &programs, .{
        .name = "cat",
        .args = &.{"/work/log"},
    }, .{});
    defer denied.deinit();
    try expect(denied.wait().status == .failed);
    try files(init.gpa);
    try environment(init.gpa);
}

fn files(gpa: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |allowed| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "sort",
            .args = &.{ "-n", "log" },
            .stdin = "wrong source",
        }, .{ .read = allowed });
        defer job.deinit();
        try expect(job.step());
        if (!allowed) {
            try expect(job.pending(0) == null);
            try expect(job.wait().status == .failed);
            continue;
        }
        const read = job.pending(0) orelse return error.MissingRead;
        try expect(read.kind == .read);
        try std.testing.expectEqualStrings("log", read.path);
        try expect(job.complete(0, read.id, .{ .ok = "10\n3" }));
        try std.testing.expectEqualStrings("3\n10\n", job.wait().stdout);
    }
    for ([_]bool{ false, true }) |confirmed| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "tee",
            .args = &.{ "-a", "log" },
            .stdin = "B",
        }, .{});
        defer job.deinit();
        for (0..8) |_| {
            if (!job.step()) break;
        } else return error.Stalled;
        const write = job.pending(0) orelse return error.MissingWrite;
        try expect(write.kind == .append);
        try std.testing.expectEqualStrings("B", write.data);
        if (!confirmed) {
            try expect(job.cancel().status == .uncertain);
            continue;
        }
        try expect(job.complete(0, write.id, .{ .ok = "" }));
        try expect(!job.complete(0, write.id, .{ .ok = "" }));
        try std.testing.expectEqualStrings("B", job.wait().stdout);
    }
}

fn environment(gpa: std.mem.Allocator) !void {
    for ([_]bool{ true, false }) |allowed| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "printenv",
            .args = &.{"COLOR"},
        }, .{});
        defer job.deinit();
        var ctx = job.next() orelse return error.MissingPoll;
        const action = if (allowed)
            jobs.pollWithEnv(&ctx, &.{.{ .name = "COLOR", .value = "red" }})
        else
            jobs.poll(&ctx);
        job.submit(action, ctx.used);
        const result = job.wait();
        try std.testing.expectEqualStrings(if (allowed) "red\n" else "", result.stdout);
        try expect(result.status == if (allowed) kernel.Status.exited else kernel.Status.failed);
    }
}
