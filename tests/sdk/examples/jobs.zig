//! Run utilities and trusted commands with literal arguments and a shared job budget.
const std = @import("std");
const sdk = @import("sdk");
const kernel = sdk.kernel;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    try utilities(init);
    try processes(init);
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

fn processes(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.sh()},
        .permissions = .{ .clock = true },
        .limits = .{ .io_bytes = 4096, .output_bytes = 4, .timer_ms = 1000 },
    });
    defer os.deinit();
    var yes = try os.command.exec(.{ .name = "yes" });
    defer yes.deinit();
    try expect(yes.status == .limited);
    try expect(yes.truncated);
    try equal("y\ny\n", yes.stdout);
    var lines = try os.command.exec(.{
        .name = "xargs",
        .args = &.{ "-n", "1", "echo" },
        .stdin = "a b",
    });
    defer lines.deinit();
    try expect(lines.code == 0);
    try equal("a\nb\n", lines.stdout);
    // Even empty input cannot bypass admission of the implicit echo child.
    const restricted = try os.scope(.{ .programs = &.{"xargs"} });
    try expectError(error.Denied, restricted.command.spawn(.{
        .name = "xargs",
        .args = &.{"-r"},
    }));
    var pause = try os.command.exec(.{ .name = "sleep", .args = &.{"0"} });
    defer pause.deinit();
    try expect(pause.code == 0);
    var expired = try os.command.exec(.{ .name = "timeout", .args = &.{ ".001", "sleep", "1" } });
    defer expired.deinit();
    try expect(expired.code == 124);
    var disabled = try os.command.exec(.{ .name = "gtimeout", .args = &.{ "0", "true" } });
    defer disabled.deinit();
    try expect(disabled.code == 0);
    try std.Io.File.stdout().writeStreamingAll(init.io, yes.stdout);
    try std.Io.File.stdout().writeStreamingAll(init.io, lines.stdout);
}

fn utilities(init: std.process.Init) !void {
    try expectError(error.Unsupported, sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.command(.{ .name = "cat", .run = cat }), sdk.sh() },
    }));
    const large: [65537]u8 = @splat(0);
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.sh(), sdk.command(.{ .name = "write", .run = write }) },
        .files = &.{
            .{ .path = "/work/data/list", .data = "b\n" },
            .{ .path = "/work/large", .data = &large },
        },
    });
    defer os.deinit();
    var limited = try os.command.exec(.{ .name = "cat", .args = &.{"large"} });
    defer limited.deinit();
    try expect(limited.status == .limited);
    try expect(limited.fuel == 1);
    // A host callback cannot borrow the utility adapter's workspace binding.
    var unbound = try os.command.exec(.{ .name = "write", .args = &.{"/work/data/list"} });
    defer unbound.deinit();
    try expect(unbound.code == 1);
    var buf: [8]u8 = undefined;
    try expectError(error.Denied, os.fs.readFile(.{ .path = "/work/data/list", .buffer = &buf }));
    const reader = try os.scope(.{
        .programs = &.{"cat"},
        .permissions = .{ .read = &.{"/work/data/list"} },
    });
    try expect(reader.capabilities.commands.len == 1);
    try equal("cat", reader.capabilities.commands[0]);
    try expect(reader.capabilities.languages.len == 0);
    try expectError(error.Denied, reader.command.spawn(.{ .name = "tee" }));
    try expectError(error.Denied, reader.scope(.{ .programs = &.{"sort"} }));
    try expectError(error.Unsupported, reader.command.spawn(.{ .name = "cat", .args = &.{"-n"} }));
    try expectError(error.Unsupported, os.command.spawn(.{
        .name = "tee",
        .args = &.{ "one", "two" },
    }));

    // A pending read observes the append at use, not a snapshot from spawn.
    const pending = try reader.command.spawn(.{ .name = "cat", .args = &.{"/work/data/list"} });
    defer pending.deinit();
    const writer = try os.scope(.{
        .cwd = "/work/data",
        .programs = &.{"tee"},
        .permissions = .{ .write = &.{"/work/data"} },
    });
    var append = try writer.command.exec(.{
        .name = "tee",
        .args = &.{ "-a", "list" },
        .stdin = "a\n",
    });
    defer append.deinit();
    try expect(append.code == 0);
    try equal("a\n", append.stdout);
    const result = pending.wait();
    try expect(result.code == 0);
    try equal("b\na\n", result.stdout);
    var sorted = try os.command.exec(.{ .name = "sort", .stdin = result.stdout });
    defer sorted.deinit();
    try expect(sorted.code == 0);
    try equal("a\nb\n", sorted.stdout);
    try utilityLimits(os);
    const files = try os.scope(.{
        .cwd = "/work/data",
        .permissions = .{ .read = &.{"/work/data"}, .write = &.{ "/work/data/list", "/work/data/saved" } },
        .programs = &.{ "ls", "mv", "rm" },
    });
    var moved = try files.command.exec(.{ .name = "mv", .args = &.{ "list", "saved" } });
    defer moved.deinit();
    try expect(moved.code == 0);
    var entries = try files.command.exec(.{ .name = "ls" });
    defer entries.deinit();
    try equal("saved\n", entries.stdout);
    var removed = try files.command.exec(.{ .name = "rm", .args = &.{ "-f", "saved" } });
    defer removed.deinit();
    try expect(removed.code == 0);
}

fn utilityLimits(os: sdk.Os) !void {
    const write_list: sdk.Os.Command.Request = .{
        .name = "tee",
        .args = &.{"/work/data/list"},
        .stdin = "\xff\x00",
    };
    const read_list: sdk.Os.Command.Request = .{ .name = "cat", .args = &.{"/work/data/list"} };
    const read_log: sdk.Os.Command.Request = .{ .name = "cat", .args = &.{"/tmp/log"} };
    const read_only = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    for ([_]sdk.Os.Command.Request{
        write_list,
        read_log,
        .{ .name = "cat", .args = &.{"/w/data/list"} },
        .{ .name = "cat", .args = &.{"/outside"} },
        .{ .name = "cat", .args = &.{"../list"} },
    }) |request| {
        var denied = try read_only.command.exec(request);
        defer denied.deinit();
        try expect(denied.status == .failed);
        try equal("", denied.stdout);
    }
    const scratch = try os.scope(.{ .permissions = .{ .read = &.{"/tmp"} } });
    var blocked = try scratch.command.exec(read_list);
    defer blocked.deinit();
    try expect(blocked.status == .failed);
    var missing = try scratch.command.exec(read_log);
    defer missing.deinit();
    try expect(missing.code == 1);
    const cancelled = try os.command.spawn(write_list);
    defer cancelled.deinit();
    try expect(cancelled.cancel().status == .cancelled);
    try expect(cancelled.wait().status == .cancelled);
    // Two bytes cover stdin, but not the write. The file must not change.
    const small = try os.scope(.{ .limits = .{ .io_bytes = 2 } });
    for ([_]sdk.Os.Command.Request{ write_list, read_list }) |request| {
        var limited = try small.command.exec(request);
        defer limited.deinit();
        try expect(limited.status == .limited);
        try equal("", limited.stdout);
    }
    var unchanged = try os.command.exec(read_list);
    defer unchanged.deinit();
    try equal("b\na\n", unchanged.stdout);
    var replaced = try os.command.exec(write_list);
    defer replaced.deinit();
    try expect(replaced.code == 0);
    var updated = try os.command.exec(read_list);
    defer updated.deinit();
    try equal("\xff\x00", updated.stdout);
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
