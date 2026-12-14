//! Run a host command and read its binary output, diagnostic and exit code separately.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.command(.{ .name = "report", .run = report })},
    });
    defer os.deinit();

    const job = try os.command.spawn(.{ .name = "report", .args = &.{"note"} });
    defer job.deinit();

    const result = job.wait();
    std.debug.print("{d} bytes, stderr: {s}, exit: {?d}\n", .{
        result.stdout.len, result.stderr, result.code,
    });
}

fn report(ctx: *sdk.kernel.Context) sdk.kernel.Action {
    if (ctx.args.len != 1) return .{ .exit = 2 };

    ctx.state[0] += 1;
    return switch (ctx.state[0]) {
        1 => .{ .stdout = "\xff\x00A" },
        2 => .{ .stderr = ctx.args[0] },
        else => .{ .exit = 7 },
    };
}
