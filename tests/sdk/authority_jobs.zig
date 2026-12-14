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
};

fn check(receipt: sdk.Os.CommandReceipt, expected: Expected) !void {
    var result = receipt;
    defer result.deinit();
    try std.testing.expectEqual(expected.status, result.status);
    try std.testing.expectEqual(expected.code, result.code);
    try std.testing.expectEqual(expected.fuel, result.fuel);
    try std.testing.expectEqual(0, result.stdout.len);
    try std.testing.expectEqual(0, result.stderr.len);
    try std.testing.expect(!result.truncated);
}

pub fn main(init: std.process.Init) !void {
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
