//! Check authority across a pipeline and the boundary between jobs.
const std = @import("std");
const sdk = @import("sdk");
const kernel = sdk.kernel;
const path = "/tmp/mark";

fn mark(ctx: *kernel.Context) kernel.Action {
    if (ctx.initial) return .{ .file = .{
        .id = 1,
        .kind = .read,
        .path = if (ctx.args.len == 0) path else ctx.args[0],
    } };
    return switch (ctx.reply orelse return .fail) {
        .missing => .{ .file = .{ .id = 2, .kind = .write, .path = path, .data = "\x07" } },
        .denied => .{ .exit = 13 },
        .ok => |data| if (data.len == 0) .{ .exit = 0 } else .fail,
        else => .fail,
    };
}

fn probe(ctx: *kernel.Context) kernel.Action {
    if (ctx.initial) return .{ .pipeline = &.{.{ .name = "mark" }} };
    if (ctx.code != 0) return .{ .exit = ctx.code };
    if (ctx.reply) |reply| return switch (reply) {
        .ok => |data| if (data.len == 1) .{ .exit = data[0] } else .fail,
        else => .fail,
    };
    return .{ .file = .{ .id = 1, .kind = .read, .path = path } };
}

const Expected = struct {
    status: kernel.Status = .exited,
    code: ?u8 = null,
    fuel: u64,
    stdout: []const u8 = "",
};

fn check(receipt: sdk.Os.CommandReceipt, expected: Expected) !void {
    var result = receipt;
    defer result.deinit();
    try std.testing.expectEqual(expected.status, result.status);
    try std.testing.expectEqual(expected.code, result.code);
    try std.testing.expectEqual(expected.fuel, result.fuel);
    try std.testing.expectEqualStrings(expected.stdout, result.stdout);
    try std.testing.expectEqual(0, result.stderr.len);
    try std.testing.expect(!result.truncated);
}

pub fn main(init: std.process.Init) !void {
    try binaryJobs(init);
    try namespace(init);
    try utilities(init);
    try interrupt(init);
    var os = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{
        sdk.command(.{ .name = "mark", .run = mark }),
        sdk.command(.{ .name = "probe", .run = probe }),
    } });
    defer os.deinit();
    const view = try os.scope(.{
        .limits = .{ .fuel = 6, .io_bytes = 2 },
        .permissions = .{ .read = &.{"/tmp"}, .write = &.{"/tmp"} },
        .programs = &.{ "mark", "probe" },
    });
    const out = std.Io.File.stdout();
    const restricted = try (try view.scope(.{ .programs = &.{"probe"} })).scope(.{});
    try check(try view.command.exec(.{ .name = "mark" }), .{ .code = 0, .fuel = 3 });
    try check(try os.command.exec(.{
        .name = "mark",
        .args = &.{"/work/log"},
    }), .{ .code = 13, .fuel = 2 });
    try std.testing.expectError(error.Denied, restricted.command.spawn(.{ .name = "mark" }));
    try check(try restricted.command.exec(.{ .name = "probe" }), .{ .status = .failed, .fuel = 1 });
    try out.writeStreamingAll(init.io, "command allow=0 deny=denied child=failed:1\n");

    // Only the child in this job can supply the mark. Each process takes three steps.
    const inherited = try view.scope(.{});
    try check(try inherited.command.exec(.{ .name = "probe" }), .{ .code = 7, .fuel = 6 });
    const bare = try (try view.scope(.{ .permissions = .{} })).scope(.{});
    try check(try bare.command.exec(.{ .name = "probe" }), .{ .code = 13, .fuel = 4 });
    try out.writeStreamingAll(init.io, "scratch private=7:6 none=13:4\n");

    // The child writes one byte and the parent reads one. Neither alone exceeds either cap.
    for ([_]sdk.Os.Budget{ .{ .fuel = 5 }, .{ .io_bytes = 1 } }) |limits| {
        const low = try (try view.scope(.{ .limits = limits })).scope(.{});
        try check(try low.command.exec(.{ .name = "probe" }), .{ .status = .limited, .fuel = 5 });
    }
    try out.writeStreamingAll(init.io, "pipeline fuel=5:limited io=1:limited\n");
}

fn namespace(init: std.process.Init) !void {
    const large: [65537]u8 = @splat(0);
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.sh()},
        .files = &.{
            .{ .path = "/work/in/item", .data = &large },
            .{ .path = "/work/in/.hidden", .data = "" },
            .{ .path = "/work/in/sub/leaf", .data = "" },
            .{ .path = "/work/out/item", .data = "old" },
        },
    });
    defer os.deinit();
    const move: sdk.Os.Command.Request = .{ .name = "mv", .args = &.{ "in/item", "out/item" } };
    const rm: sdk.Os.Command.Request = .{ .name = "rm", .args = &.{ "-f", "out/item" } };
    for ([_]sdk.Os.Permissions{
        .{ .write = &.{"/work"} },
        .{ .read = &.{"/work/in"}, .write = &.{"/work/in"} },
        .{ .read = &.{"/work/in"}, .write = &.{"/work/out"} },
    }) |permissions| {
        const denied = try os.scope(.{ .permissions = permissions });
        try check(try denied.command.exec(move), .{ .status = .failed, .fuel = 2 });
    }
    const reader = try os.scope(.{ .cwd = "/work/in", .permissions = .{ .read = &.{"/work/in"} } });
    try check(try reader.command.exec(.{ .name = "ls" }), .{
        .code = 0,
        .stdout = "item\nsub\n",
        .fuel = 12,
    });
    try check(try reader.command.exec(.{ .name = "ls", .args = &.{"/work"} }), .{
        .status = .failed,
        .fuel = 7,
    });
    try check(try reader.command.exec(rm), .{ .status = .failed, .fuel = 2 });
    const mover = try os.scope(.{ .permissions = .{
        .read = &.{"/work/in/item"},
        .write = &.{ "/work/in/item", "/work/out/item" },
    } });
    try check(try mover.command.exec(move), .{ .code = 0, .fuel = 2 });
    try check(try mover.command.exec(move), .{ .code = 1, .fuel = 2 });
    var observed = try os.command.exec(.{ .name = "cat", .args = &.{"out/item"} });
    defer observed.deinit();
    try std.testing.expect(observed.status == .limited);
    const writer = try os.scope(.{ .permissions = .{ .write = &.{"/work/out/item"} } });
    for (0..2) |_| try check(try writer.command.exec(rm), .{ .code = 0, .fuel = 2 });
    try check(try os.command.exec(.{ .name = "ls", .args = &.{"out"} }), .{ .code = 0, .fuel = 5 });
}

fn binaryJobs(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{.sh} });
    defer os.deinit();
    const digest = "c933d2fe5a3675b959c287c271739ac2db888cc8c0d68c1c5b58ac5b80f5d735  -\n";
    const names = [_][]const u8{ "base64", "sha256sum" };
    // Two reads, one compute poll plus three input bytes, then exit.
    const bounded = try os.scope(.{ .limits = .{ .fuel = 7 } });
    for (names, [_][]const u8{ "/wAK\n", digest }, 0..) |name, stdout, i| {
        const view = try bounded.scope(.{ .programs = &.{name} });
        const input: sdk.Os.Command.Request = .{ .name = name, .stdin = "\xff\x00\n" };
        try check(try view.command.exec(input), .{ .code = 0, .fuel = 7, .stdout = stdout });
        try std.testing.expectError(error.Denied, view.command.spawn(.{
            .name = names[1 - i],
            .stdin = input.stdin,
        }));
        const low = try view.scope(.{ .limits = .{ .fuel = 1 } });
        try check(try low.command.exec(input), .{ .status = .limited, .fuel = 1 });
    }
}

fn pair(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "sleep", .args = &.{".002"} },
        .{ .name = "sleep", .args = &.{".001"} },
    } };
}

fn utilities(init: std.process.Init) !void {
    const reject = std.testing.expectError;
    const delay: sdk.Os.Command.Request = .{ .name = "sleep", .args = &.{".002"} };
    try reject(error.Limit, sdk.Os.createLite(init.gpa, init.io, .{
        .limits = .{ .timer_ms = 86_400_001 },
    }));
    var bare = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{.sh} });
    defer bare.deinit();
    try reject(error.Denied, bare.scope(.{ .permissions = .{ .clock = true } }));
    try reject(error.Denied, bare.command.spawn(delay));
    try check(try bare.command.exec(.{ .name = "sleep", .args = &.{"0"} }), .{
        .code = 0,
        .fuel = 1,
    });
    const small = try bare.scope(.{ .limits = .{ .fuel = 2, .output_bytes = 4 } });
    var yes = try small.command.exec(.{ .name = "yes" });
    defer yes.deinit();
    try std.testing.expectEqual(kernel.Status.limited, yes.status);
    try std.testing.expectEqualStrings("y\ny\n", yes.stdout);
    var lines = try bare.command.exec(.{
        .name = "xargs",
        .args = &.{ "-n", "1", "echo" },
        .stdin = "one two",
    });
    defer lines.deinit();
    try std.testing.expectEqual(0, lines.code.?);
    try std.testing.expectEqualStrings("one\ntwo\n", lines.stdout);

    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ .sh, sdk.command(.{ .name = "pair", .run = pair }) },
        .permissions = .{ .clock = true },
    });
    defer os.deinit();
    const day = try os.scope(.{ .limits = .{ .timer_ms = 86_400_000 } });
    const view = try (try day.scope(.{ .limits = .{ .timer_ms = 2 } })).scope(.{});
    try reject(error.Limit, view.scope(.{ .limits = .{ .timer_ms = 3 } }));
    const dropped = try view.scope(.{ .permissions = .{} });
    try reject(error.Denied, dropped.scope(.{ .permissions = .{ .clock = true } }));
    try reject(error.Denied, dropped.command.spawn(delay));
    const zero = try view.scope(.{ .limits = .{ .timer_ms = 0 } });
    try reject(error.Limit, zero.command.spawn(delay));
    const restricted = try view.scope(.{ .programs = &.{ "timeout", "xargs" } });
    try reject(error.Denied, restricted.command.spawn(.{ .name = "xargs" }));
    try reject(error.Denied, restricted.command.spawn(.{
        .name = "timeout",
        .args = &.{ ".001", "sleep", "1" },
    }));
    // Two jobs each spend the whole budget. Each sleep yields once and exits on the next poll.
    const start = std.Io.Clock.boot.now(init.io);
    for (0..2) |_| try check(try view.command.exec(delay), .{ .code = 0, .fuel = 2 });
    const elapsed = start.durationTo(std.Io.Clock.boot.now(init.io));
    try std.testing.expect(elapsed.nanoseconds >= 4_000_000);
    // Both siblings must arm before the first wait. A serial driver exceeds the 2 ms ceiling.
    try check(try view.command.exec(.{ .name = "pair" }), .{ .code = 0, .fuel = 6 });
    for ([_][]const u8{ "timeout", "gtimeout" }) |name| {
        try check(try view.command.exec(.{ .name = name, .args = &.{ ".001", "sleep", "1" } }), .{
            .code = 124,
            .fuel = 4,
        });
        var child = try view.command.exec(.{ .name = name, .args = &.{ "0", "false" } });
        defer child.deinit();
        try std.testing.expectEqual(1, child.code.?);
    }
}

const Alarm = struct {
    io: std.Io,
    armed: std.Io.Event = .unset,

    fn run(ctx: *kernel.Context) kernel.Action {
        const alarm: *Alarm = @ptrCast(@alignCast(ctx.host.?));
        const timer = ctx.clock orelse return .fail;
        if (timer.ready(3_000_000_000) catch return .fail) return .{ .exit = 0 };
        alarm.armed.set(alarm.io);
        return .yield;
    }
};

fn interrupt(init: std.process.Init) !void {
    for ([_]bool{ false, true }) |close| {
        var alarm: Alarm = .{ .io = init.io };
        var os = try sdk.Os.createLite(init.gpa, init.io, .{
            .permissions = .{ .clock = true },
            .programs = &.{sdk.command(.{ .name = "alarm", .run = Alarm.run, .context = &alarm })},
        });
        defer os.deinit();
        const job = try os.command.spawn(.{ .name = "alarm" });
        defer job.deinit();
        var running = try init.io.concurrent(sdk.Os.Job.wait, .{job});
        defer _ = running.cancel(init.io);
        try alarm.armed.waitTimeout(init.io, .{ .duration = .{
            .clock = .boot,
            .raw = .fromSeconds(2),
        } });
        const start = std.Io.Clock.boot.now(init.io);
        if (close) os.close() else _ = job.cancel();
        const result = running.await(init.io);
        const elapsed = start.durationTo(std.Io.Clock.boot.now(init.io));
        try std.testing.expect(elapsed.nanoseconds < 2_000_000_000);
        try std.testing.expectEqual(kernel.Status.cancelled, result.status);
        try std.testing.expectEqual(1, result.fuel);
    }
}
