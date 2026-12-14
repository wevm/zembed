//! Drive kernel continuations through the scoped SDK network handle.
const std = @import("std");
const kernel = @import("kernel");
const sdk = @import("sdk");
const Driver = @import("net_kernel").Driver(kernel, *const sdk.Os.Network);
const net = sdk.Net;
const t = std.testing;
const programs = [_]kernel.Program{.{ .name = "git", .run = Driver.run }};
const args = &.{ "upload-pack", "https://git.test/repo" };
const packet = "0008want\x00\xff\r\n";

test "portable jobs reject a live network program before dispatch" {
    try t.expectError(error.Denied, kernel.Job.init(t.allocator, &.{sdk.network("git").command}, .{
        .name = "git",
        .args = args,
    }, .{ .portable = true }));
}

// A single-use in-memory provider. A second claim cannot dispatch the POST again.
const Service = struct {
    claimed: bool = false,
    finished: bool = false,

    fn claim(ptr: ?*anyopaque, _: std.Io, _: std.mem.Allocator, effect: net.Effect) !net.Claim {
        const self: *Service = @ptrCast(@alignCast(ptr.?));
        if (!std.mem.eql(u8, effect.id, "fetch-1") or effect.hop != 0) return .conflict;
        if (self.claimed) return .uncertain;
        self.claimed = true;
        return .fresh;
    }

    fn fetch(_: ?*anyopaque, _: std.Io, arena: std.mem.Allocator, hop: net.Hop) net.Outcome {
        const r = hop.request;
        if (!std.mem.eql(u8, r.url, "https://git.test/repo/git-upload-pack") or
            !std.mem.eql(u8, r.method, "POST")) return error.Transport;
        return .{
            .protocol = "HTTP/1.1",
            .status = 200,
            .reason = "OK",
            .headers = &.{},
            .body = std.mem.concat(arena, u8, &.{ "PACK", r.body }) catch return error.Limit,
        };
    }

    fn finish(ptr: ?*anyopaque, _: std.Io, _: net.Effect, _: net.Outcome) !bool {
        const self: *Service = @ptrCast(@alignCast(ptr.?));
        if (!self.claimed or self.finished) return false;
        self.finished = true;
        return true;
    }

    fn open(self: *Service) !sdk.Os {
        return sdk.Os.createLite(t.allocator, t.io, .{
            .permissions = .{ .net = &.{"git.test"} },
            .net = .{
                .context = self,
                .binding = "git-service",
                .methods = &.{"POST"},
                .claim = claim,
                .fetch = fetch,
                .finish = finish,
            },
        });
    }
};

fn start(input: []const u8) !*kernel.Job {
    return kernel.Job.init(t.allocator, &programs, .{
        .name = "git",
        .args = args,
        .stdin = input,
    }, .{});
}

fn dispatch(job: *kernel.Job, handle: *const sdk.Os.Network) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    // The kernel reads the initial input and EOF in separate polls.
    for (0..3) |_| {
        var ctx = job.next() orelse return error.Stopped;
        try Driver.submit(job, &ctx, .{
            .arena = arena.allocator(),
            .id = "fetch-1",
            .deadline = .fromNow(t.io, .{ .clock = .boot, .raw = .fromSeconds(5) }),
            .net = handle,
        });
        if (ctx.eof) return;
    }
    return error.NoYield;
}

test "a scoped POST yields and resumes after the host and arena close" {
    const job = try start(packet);
    defer job.deinit();
    var service: Service = .{};
    {
        var os = try service.open();
        defer os.deinit();
        const view = try os.scope(.{});
        try dispatch(job, view.net);
        try t.expect(service.finished);
    }
    var ctx = job.next() orelse return error.NoResume;
    const output = Driver.run(&ctx);
    try t.expect(output == .stdout);
    job.submit(output, ctx.used);
    const result = job.wait();
    try t.expectEqual(kernel.Status.exited, result.status);
    try t.expectEqual(0, result.code.?);
    try t.expectEqualSlices(u8, "PACK" ++ packet, result.stdout);
}

test "registration alone and a narrower scope never claim a request" {
    const automatic = try start(packet);
    defer automatic.deinit();
    try t.expectEqual(kernel.Status.failed, automatic.wait().status);

    var service: Service = .{};
    var os = try service.open();
    defer os.deinit();
    const denied = try os.scope(.{ .permissions = .{} });
    const job = try start(packet);
    defer job.deinit();
    try t.expectError(error.Denied, dispatch(job, denied.net));
    try t.expectEqual(kernel.Status.failed, job.wait().status);
    try t.expect(!service.claimed);
}

test "one extra input byte fails before dispatch and an oversized reply never reaches stdout" {
    const large: [65525]u8 = @splat(42);
    var service: Service = .{};
    var os = try service.open();
    defer os.deinit();
    const overflow = try start(&large);
    defer overflow.deinit();
    try t.expectError(error.Limit, dispatch(overflow, os.net));
    try t.expect(!service.claimed);
    const exact = try start(large[0..65524]);
    defer exact.deinit();
    try t.expectError(error.Limit, dispatch(exact, os.net));
    try t.expect(service.finished);
    try t.expectEqual(0, exact.wait().stdout.len);
}

fn pipeline(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "copy" },
        .{ .name = "git", .args = args },
        .{ .name = "copy" },
    } };
}

fn copy(ctx: *kernel.Context) kernel.Action {
    if (ctx.broken) return .fail;
    if (ctx.eof) return .{ .exit = 0 };
    ctx.state[0] ^= 1;
    return if (ctx.state[0] == 1) .{ .read = 1 } else .{ .stdout = ctx.input };
}

test "one-byte pipes preserve the entire POST and drain the reply without a second effect" {
    const job = try kernel.Job.init(t.allocator, &.{
        .{ .name = "pipe", .run = pipeline },
        .{ .name = "copy", .run = copy },
        programs[0],
    }, .{ .name = "pipe", .stdin = packet }, .{ .pipe_bytes = 1, .fuel = 256 });
    defer job.deinit();
    var service: Service = .{};
    var os = try service.open();
    defer os.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    while (job.next()) |current| {
        var ctx = current;
        if (std.mem.eql(u8, ctx.name, "git")) {
            try Driver.submit(job, &ctx, .{
                .arena = arena.allocator(),
                .id = "fetch-1",
                .deadline = .fromNow(t.io, .{ .clock = .boot, .raw = .fromSeconds(5) }),
                .net = os.net,
            });
        } else {
            const action = if (ctx.slot == 0) pipeline(&ctx) else copy(&ctx);
            job.submit(action, ctx.used);
        }
    }
    const result = job.wait();
    try t.expectEqual(kernel.Status.exited, result.status);
    try t.expectEqualSlices(u8, "PACK" ++ packet, result.stdout);
}
