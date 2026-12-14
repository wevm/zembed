//! Run trusted commands with literal arguments, private streams and a shared job budget.
const std = @import("std");
const sdk = @import("sdk");
const kernel = sdk.kernel;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var receipt = try run(init);
    defer receipt.deinit();
    // The owner and its jobs no longer exist. The receipt still owns both streams.
    try expect(receipt.status == .exited);
    try expect(receipt.code == 7);
    try expect(receipt.fuel == 3);
    try equal("\xff\x00A", receipt.stdout);
    try equal("note", receipt.stderr);
    try expect(!receipt.truncated);
    try std.Io.File.stdout().writeStreamingAll(init.io, "3 bytes, stderr: note, exit: 7\n");
}

fn run(init: std.process.Init) !sdk.Os.CommandReceipt {
    var name = "cat".*;
    var programs = [_]sdk.Os.Program{
        sdk.command(.{ .name = &name, .run = cat }),
        sdk.command(.{ .name = "pipe", .run = pipe }),
        sdk.command(.{ .name = "report", .run = report }),
        sdk.command(.{ .name = "write", .run = write }),
    };
    try expectError(error.Unsupported, sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ programs[0], programs[0] },
    }));
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &programs,
        .limits = .{ .fuel = 500, .pipe_bytes = 1 },
    });
    defer os.deinit();
    name[0] = 'b';
    programs[0] = programs[1];
    try expectError(error.NotFound, os.command.spawn(.{ .name = "bat" }));
    try expectError(error.Unsupported, os.command.spawn(.{ .name = "" }));
    const empty = try os.scope(.{ .programs = &.{} });
    try expectError(error.Denied, empty.command.spawn(.{ .name = "cat" }));
    const view = try os.scope(.{ .programs = &.{ "pipe", "cat" }, .permissions = .{} });
    try expect(view.capabilities.commands.len == 2);
    try expectError(error.Denied, view.command.spawn(.{ .name = "report" }));
    try expectError(error.Denied, view.scope(.{ .programs = &.{"report"} }));
    try expectError(error.Denied, view.scope(.{ .permissions = .{ .read = &.{"/tmp"} } }));
    try expectError(error.Limit, view.scope(.{ .limits = .{ .fuel = 501 } }));
    const small = try view.scope(.{ .limits = .{ .memory_bytes = (5 << 20) - 1 } });
    try expectError(error.Limit, small.command.spawn(.{ .name = "cat" }));
    try checkAccess(os);
    try checkPipeline(view);
    const pending = try view.command.spawn(.{ .name = "pipe", .stdin = "AB" });
    defer pending.deinit();
    var result = try os.command.exec(.{ .name = "report", .args = &.{"a | b"} });
    errdefer result.deinit();
    os.close();
    os.close();
    try expect(pending.wait().status == .cancelled);
    try expect(pending.cancel().status == .cancelled);
    try expectError(error.Closed, view.command.spawn(.{ .name = "pipe" }));
    return result;
}

fn checkAccess(os: sdk.Os) !void {
    const allowed = try os.command.spawn(.{ .name = "write", .args = &.{"/tmp/log"} });
    defer allowed.deinit();
    try expect(allowed.wait().code == 0);
    const restricted = try os.scope(.{ .permissions = .{} });
    const denied = try restricted.command.spawn(.{
        .name = "write",
        .args = &.{"/tmp/log"},
    });
    defer denied.deinit();
    try expect(denied.wait().code == 1);
    const external = try os.command.spawn(.{ .name = "write", .args = &.{"/outside"} });
    defer external.deinit();
    try expect(external.wait().code == 1);
}

fn write(ctx: *kernel.Context) kernel.Action {
    if (ctx.reply) |reply| return switch (reply) {
        .ok => .{ .exit = 0 },
        .denied => .{ .exit = 1 },
        else => .fail,
    };
    return .{ .file = .{ .id = 1, .kind = .write, .path = ctx.args[0], .data = "X" } };
}

fn checkPipeline(view: sdk.Os.View) !void {
    const parent = try view.scope(.{ .programs = &.{"pipe"} });
    var disabled = try parent.command.exec(.{ .name = "pipe" });
    defer disabled.deinit();
    try expect(disabled.status == .failed);
    const exact = try view.scope(.{ .limits = .{ .memory_bytes = 5 << 20 } });
    const job = try exact.command.spawn(.{ .name = "pipe", .stdin = "AB" });
    defer job.deinit();
    const result = job.wait();
    try expect(result.status == .exited);
    try equal("AB", result.stdout);
    try expect(job.cancel().status == .exited);
    const output = try view.scope(.{ .limits = .{ .output_bytes = 1 } });
    var clipped = try output.command.exec(.{ .name = "pipe", .stdin = "AB" });
    defer clipped.deinit();
    try equal("A", clipped.stdout);
    try expect(clipped.truncated);
    try expect(clipped.status == .exited);
    const fuel = try view.scope(.{ .limits = .{ .fuel = 1 } });
    var limited = try fuel.command.exec(.{ .name = "pipe" });
    defer limited.deinit();
    try expect(limited.status == .limited);
    try expect(limited.code == null);
    const io = try view.scope(.{ .limits = .{ .io_bytes = 1 } });
    var exhausted = try io.command.exec(.{ .name = "cat", .stdin = "A" });
    defer exhausted.deinit();
    try expect(exhausted.status == .limited);
    try equal("", exhausted.stdout);
    const cancelled = try view.command.spawn(.{ .name = "cat" });
    defer cancelled.deinit();
    try expect(cancelled.cancel().status == .cancelled);
    try expect(cancelled.wait().status == .cancelled);
}

fn cat(ctx: *kernel.Context) kernel.Action {
    if (ctx.state[0] == 0) {
        ctx.state[0] = 1;
        return .{ .read = 1 };
    }
    if (ctx.eof) return .{ .exit = 0 };
    ctx.state[0] = 0;
    return .{ .stdout = ctx.input };
}

fn pipe(ctx: *kernel.Context) kernel.Action {
    if (ctx.state[0] != 0) return .{ .exit = ctx.code };
    ctx.state[0] = 1;
    return .{ .pipeline = &.{ .{ .name = "cat" }, .{ .name = "cat" } } };
}

fn report(ctx: *kernel.Context) kernel.Action {
    if (ctx.args.len != 1 or !std.mem.eql(u8, ctx.args[0], "a | b")) return .fail;
    ctx.state[0] += 1;
    return switch (ctx.state[0]) {
        1 => .{ .stdout = "\xff\x00A" },
        2 => .{ .stderr = "note" },
        else => .{ .exit = 7 },
    };
}
