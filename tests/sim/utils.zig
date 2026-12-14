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
}
