//! Run a fixed two-stage utility pipeline from stdin to stdout.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");

fn pair(ctx: *kernel.Context) kernel.Action {
    std.debug.assert(ctx.slot == 0);
    std.debug.assert(ctx.args.len == 0);
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{ .{ .name = "cat" }, .{ .name = "cat" } } };
}

pub fn main(init: std.process.Init) !void {
    const programs = [_]kernel.Program{
        .{ .name = "pair", .run = pair, .state_bytes = 1 },
        jobs.program("cat"),
    };
    var input: [65537]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const n = try reader.interface.readSliceShort(&input);
    if (n == input.len) return error.TooLong;
    const job = try kernel.Job.init(init.gpa, &programs, .{
        .name = "pair",
        .stdin = input[0..n],
    }, .{});
    defer job.deinit();
    const result = job.wait();
    if (result.status != .exited or result.code != 0) return error.JobFailed;
    if (result.truncated or result.stderr.len != 0) return error.BadStreams;
    std.debug.assert(job.image.transferred == 4 * n);
    std.debug.assert(result.stdout.len == n);
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
