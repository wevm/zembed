//! Run one private workspace operation per process. Only the log crosses the boundary.
const std = @import("std");
const sdk = @import("sdk");
const equal = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 3) return error.InvalidArguments;
    const calculate = std.mem.eql(u8, args[1], "calculate");
    const peer = std.mem.eql(u8, args[1], "peer");
    const read = std.mem.eql(u8, args[1], "read");
    if (std.mem.eql(u8, args[1], "authority")) {
        if (args.len != 2) return error.InvalidArguments;
        try authority(init);
        return std.Io.File.stdout().writeStreamingAll(init.io, "ok");
    }
    if (!calculate and (!(peer or read) or args.len != 3)) return error.InvalidArguments;

    const input: sdk.Os.Seed = .{ .path = "/work/input.json", .data = "[31,11]" };
    const log: sdk.Os.Seed = .{ .path = "/work/log", .data = if (args.len == 3) args[2] else "" };
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = if (calculate)
            &.{ sdk.fs(), sdk.sh(), sdk.python() }
        else
            &.{ sdk.fs(), sdk.sh() },
        .files = if (!calculate) &.{log} else if (args.len == 3) &.{ input, log } else &.{input},
    });
    defer os.deinit();
    if (calculate) try appendTotal(os);
    if (peer) _ = try os.fs.appendFile(.{ .path = "log", .data = "B" });
    const reader = try os.scope(.{
        .programs = &.{ "fs", "sh", "cat" },
        .permissions = .{ .read = &.{"/work"} },
    });
    var receipt = try reader.sh.exec(.{ .source = "cat log" });
    defer receipt.deinit();
    try expect(receipt.exit_code == 0);
    try equal("", receipt.stderr);
    try std.Io.File.stdout().writeStreamingAll(init.io, receipt.stdout);
}

fn appendTotal(os: sdk.Os) !void {
    const worker = try os.scope(.{ .programs = &.{ "fs", "sh", "jq", "sort", "py" } });
    var sorted = try worker.sh.exec(.{ .source = "jq -r '.[]' < input.json | sort -n > numbers" });
    defer sorted.deinit();
    try expect(sorted.exit_code == 0);
    var buf: [32]u8 = undefined;
    try equal("11\n31\n", try worker.fs.readFile(.{ .path = "numbers", .buffer = &buf }));
    var result = try worker.py().exec(.{
        .source =
        \\total = sum(map(int, open('numbers').read().splitlines()))
        \\with open('log', 'a') as f:
        \\    f.write(str(total))
        ,
    });
    defer result.deinit();
    try equal("", result.stderr);
    try expect(result.code == 0);
}

fn authority(init: std.process.Init) !void {
    var empty = try sdk.Os.createLite(init.gpa, init.io, .{});
    defer empty.deinit();
    for ([_][]const u8{ "fs", "sh", "py", "js" }) |name| {
        try expectError(error.Denied, empty.scope(.{ .programs = &.{name} }));
    }

    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh(), sdk.python(), sdk.javascript(.{}) },
        .files = &.{.{ .path = "/work/log", .data = "private" }},
    });
    defer os.deinit();
    const reader = try os.scope(.{
        .programs = &.{ "fs", "sh", "cat", "py" },
        .permissions = .{ .read = &.{"/work"} },
        .limits = .{ .fuel = 100_000, .memory_bytes = 32 << 20 },
    });
    const child = try reader.scope(.{});
    try expectError(error.Denied, child.scope(.{ .programs = &.{"js"} }));
    try expectError(error.Denied, child.scope(.{ .programs = &.{ "sh", "sort" } }));
    try expectError(error.Denied, child.scope(.{ .permissions = .{ .write = &.{"/work"} } }));
    try expectError(error.Denied, child.js.exec(.{ .source = "text(1)" }));
    try expectError(error.Denied, child.fs.appendFile(.{ .path = "log", .data = "X" }));
    try expectError(error.Denied, child.sh.exec(.{ .source = "cat log >> log" }));
    try expectError(error.Denied, child.sh.exec(.{ .source = "cat log | sort" }));
    var denied = try child.py().exec(.{
        .source = "with open('log', 'w') as f:\n    f.write('X')",
    });
    defer denied.deinit();
    try expect(denied.code != 0);
    try expect(std.mem.find(u8, denied.stderr, "PermissionError") != null);
    var allowed = try child.sh.exec(.{ .source = "cat log | cat" });
    defer allowed.deinit();
    try expect(allowed.exit_code == 0);
    try equal("private", allowed.stdout);

    try expectError(error.Limit, child.scope(.{ .limits = .{ .fuel = 100_001 } }));
    try expectError(error.Limit, child.scope(.{ .limits = .{ .memory_bytes = (32 << 20) + 1 } }));
    const read = "print(open('log').read())";
    try expectError(error.Limit, child.py().exec(.{ .source = read, .fuel = 100_001 }));
    var at_limit = try child.py().exec(.{ .source = read, .fuel = 100_000 });
    defer at_limit.deinit();
    try expect(at_limit.code == 0);
    try equal("private\n", at_limit.stdout);
    const short = try child.scope(.{ .limits = .{ .fuel = 7 } });
    try expectError(error.Limit, short.sh.exec(.{ .source = "cat log" }));
    try isolation(os);
}

fn isolation(os: sdk.Os) !void {
    try expectError(error.Denied, os.sh.exec(.{ .source = "cat /etc/hosts" }));
    try expectError(error.Unsupported, os.sh.exec(.{ .source = "/bin/echo hi" }));
    try expectError(error.Unsupported, os.sh.exec(.{ .source = "cat log &" }));
    var env = try os.sh.exec(.{ .source = "env" });
    defer env.deinit();
    try expect(env.exit_code == 0);
    try equal("", env.stdout);
    var job = try os.js.exec(.{
        .source = "await Promise.resolve(); globalThis.marker = 1; text(marker)",
    });
    defer job.deinit();
    try expect(job.status == .exited);
    try equal("1", job.output[0].text);
    var fresh = try os.js.exec(.{ .source = "text([typeof marker,typeof process,typeof fetch])" });
    defer fresh.deinit();
    try expect(fresh.status == .exited);
    try equal("[\"undefined\",\"undefined\",\"undefined\"]", fresh.output[0].text);
    var limited = try os.js.exec(.{ .source = "for(;;){}", .limits = .{ .fuel = 21_000 } });
    defer limited.deinit();
    try expect(limited.status.limited == .fuel);
}
