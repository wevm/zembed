//! Check the utility registry's cat through a one-byte cat | cat pipeline.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const bytes = std.testing.expectEqualSlices;
const programs = [_]kernel.Program{
    .{ .name = "pair", .run = pair, .portable = true },
    jobs.program("cat"),
};

fn pair(ctx: *kernel.Context) kernel.Action {
    std.debug.assert(ctx.slot == 0);
    std.debug.assert(ctx.args.len == 0);
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{ .{ .name = "cat" }, .{ .name = "cat" } } };
}

fn limits(n: u32) kernel.Limits {
    // The parent spends two polls. Each cat reads through EOF and exits.
    // The source reads chunks, the sink reads bytes, and both write one byte per poll.
    const chunks = (n + 16383) / 16384;
    return .{
        .pipe_bytes = 1,
        .output_bytes = n,
        .fuel = 6 + chunks + 3 * n,
        .io_bytes = 4 * n,
    };
}

fn check(job: *kernel.Job, input: []const u8) !void {
    const budget = limits(@intCast(input.len));
    const result = job.wait();
    try expect(result.status == .exited);
    try expect(result.code == 0);
    try expect(!result.truncated);
    try bytes(u8, input, result.stdout);
    try bytes(u8, "", result.stderr);
    try equal(budget.fuel, result.fuel);
    try equal(budget.io_bytes, job.image.transferred);
}

fn boundaries(gpa: std.mem.Allocator, input: []const u8) !void {
    for ([_]u32{ 0, 1, 16383, 16384, 16385, 65535, 65536 }) |n| {
        const request: kernel.Request = .{ .name = "pair", .stdin = input[0..n] };
        const job = try kernel.Job.init(gpa, &programs, request, limits(n));
        defer job.deinit();
        try check(job, request.stdin);
    }
    try std.testing.expectError(error.Limit, kernel.Job.init(gpa, &programs, .{
        .name = "pair",
        .stdin = input,
    }, .{}));
}

fn short(gpa: std.mem.Allocator) !void {
    const request: kernel.Request = .{ .name = "pair", .stdin = "abcd" };
    const exact = limits(4);
    var budget = exact;
    budget.fuel -= 1;
    const fuel = try kernel.Job.init(gpa, &programs, request, budget);
    defer fuel.deinit();
    const exhausted = fuel.wait();
    try expect(exhausted.status == .limited);
    try equal(exact.fuel - 1, exhausted.fuel);
    try bytes(u8, "abcd", exhausted.stdout);

    budget = exact;
    budget.io_bytes -= 1;
    const io = try kernel.Job.init(gpa, &programs, request, budget);
    defer io.deinit();
    const limited = io.wait();
    try expect(limited.status == .limited);
    try equal(exact.io_bytes - 1, io.image.transferred);
    try bytes(u8, "abc", limited.stdout);

    budget = exact;
    budget.output_bytes -= 1;
    const output = try kernel.Job.init(gpa, &programs, request, budget);
    defer output.deinit();
    const clipped = output.wait();
    try expect(clipped.status == .exited);
    try expect(clipped.code == 0);
    try expect(clipped.truncated);
    try bytes(u8, "abc", clipped.stdout);
    try equal(exact.fuel, clipped.fuel);
    try equal(exact.io_bytes, output.image.transferred);
}

fn blocked(gpa: std.mem.Allocator, portable: bool) !void {
    const request: kernel.Request = .{ .name = "pair", .stdin = "abcdef" };
    var budget = limits(6);
    budget.portable = portable;
    const job = try kernel.Job.init(gpa, &programs, request, budget);
    defer job.deinit();
    try expect(job.step());
    var ctx = job.next() orelse return error.NoCat;
    try bytes(u8, "cat", ctx.name);
    try equal(2, ctx.state.len);
    const action = programs[1].run(&ctx);
    job.submit(action, ctx.used);

    // Two bytes reached stdout, the third fills the pipe and the fourth waits.
    for (2..10) |_| try expect(job.step());
    try expect(job.image.processes[1].phase == .writing);
    try equal(13, job.image.transferred);
    const clone = if (portable)
        try kernel.Job.init(gpa, &programs, .{ .name = "pair" }, budget)
    else
        null;
    defer if (clone) |copy| copy.deinit();
    if (clone) |copy| copy.image = job.image;

    const cancelled = job.cancel();
    try expect(cancelled.status == .cancelled);
    try expect(cancelled.code == null);
    try bytes(u8, "ab", cancelled.stdout);
    try equal(10, cancelled.fuel);
    try expect(!job.step());
    try expect(job.wait().status == .cancelled);
    if (clone) |copy| try check(copy, request.stdin);
}

fn denied(gpa: std.mem.Allocator) !void {
    const job = try kernel.Job.init(gpa, &programs, .{
        .name = "cat",
        .args = &.{"log"},
        .stdin = "not the file",
    }, .{});
    defer job.deinit();
    try expect(job.step());
    const file = job.pending(0) orelse return error.NoRead;
    try expect(file.kind == .read);
    try bytes(u8, "log", file.path);
    try expect(job.complete(0, file.id, .denied));
    const result = job.wait();
    try expect(result.status == .failed);
    try expect(result.code == null);
    try bytes(u8, "", result.stdout);
    try equal(0, job.image.transferred);
}

pub fn main(init: std.process.Init) !void {
    try equal(2, programs[1].no_args_state_bytes);
    var input: [65537]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i + (i >> 8));
    try boundaries(init.gpa, &input);
    try short(init.gpa);
    try blocked(init.gpa, false);
    try blocked(init.gpa, true);
    try denied(init.gpa);
}
