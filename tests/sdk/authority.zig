//! Check inherited and dropped authority through the public Zig SDK.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const Calls = std.atomic.Value(u32);

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1) {
        try @import("authority_jobs.zig").main(init);
        return @import("authority_forks.zig").main(init);
    }
    if (args.len == 2) return checkpoint(init, args[1]);
    if (args.len != 5) return error.InvalidArguments;
    var buffer: [512]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    var calls = Calls.init(0);
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .files = &.{
            .{ .path = "/work/a/log", .data = "A" },
            .{ .path = "/work/a2/log", .data = "other" },
        },
        .programs = &.{
            sdk.javascript(.{
                .context = &calls,
                .tools = &.{"price"},
                .tool = price,
            }),
            sdk.sh(),
            sdk.python(),
        },
    });
    defer os.deinit();
    try files(os, out);
    try python(os, out);
    try combined(os, init.arena.allocator(), out);

    var branch = try os.fork();
    defer branch.deinit();
    try expectError(error.Denied, branch.scope(.{ .tools = &.{"price"} }));
    for ([_][]const u8{ "js", "sh", "py" }) |program|
        try expectError(error.Denied, branch.scope(.{ .programs = &.{program} }));

    const view = try os.scope(.{ .tools = &.{"price"} });
    var result = try view.js.exec(.{ .source = args[1] });
    defer result.deinit();
    try equal("42", try singleText(&result));
    try expect(calls.load(.monotonic) == 1);
    try out.writeAll("tool=42\n");

    const bare = try view.scope(.{ .tools = &.{} });
    var denied = try bare.js.exec(.{ .source = args[1] });
    defer denied.deinit();
    try std.testing.expectEqual(sdk.Os.Outcome{ .failed = .permission_denied }, denied.status);
    try expect(denied.output.len == 0);
    try expect(calls.load(.monotonic) == 1);
    try out.writeAll("drop=permission-denied\n");
    try expectError(error.Denied, bare.scope(.{ .tools = &.{"price"} }));
    try out.writeAll("regain=denied\n");

    const capped = try os.scope(.{ .limits = .{ .fuel = 21_000 } });
    const child = try capped.scope(.{});
    var limited = try child.js.exec(.{ .source = args[2] });
    defer limited.deinit();
    try std.testing.expectEqual(sdk.Os.Outcome{ .limited = .fuel }, limited.status);
    try expect(limited.output.len == 0);
    try out.writeAll("fuel=limited\n");

    var fresh = try sdk.Os.create(init.gpa, init.io, .{});
    defer fresh.deinit();
    try expect(fresh.capabilities.host_tools.len == 0);
    var ambient = try fresh.js.exec(.{ .source = args[3] });
    defer ambient.deinit();
    const text = try singleText(&ambient);
    try expect(std.mem.indexOfAny(u8, text, "\r\n") == null);
    try out.print("ambient={s}\n", .{text});
    var network = try fresh.js.exec(.{ .source = args[4] });
    defer network.deinit();
    try std.testing.expectEqual(sdk.Os.Outcome{ .failed = .permission_denied }, network.status);
    try expect(network.output.len == 0);
    try out.writeAll("network=permission-denied\n");
    try out.flush();
}

fn checkpoint(init: std.process.Init, source: []const u8) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{ .sandbox = .{ .env = &.{
            .{ .name = "ZEMBED_SAMPLE", .value = "green" },
            .{ .name = "ZEMBED_OTHER", .value = "red" },
        } } })},
    });
    defer os.deinit();
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const input = try stdin.interface.allocRemaining(init.arena.allocator(), .limited(8 << 20));
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    const grants: sdk.Grants = .{ .env = &.{"ZEMBED_SAMPLE"} };
    const stop: sdk.Call = .{ .id = 1, .tool = "stop", .input = "7" };
    if (input.len == 0) {
        var cell = try os.js.spawn(.{ .source = source, .sandbox = grants });
        defer cell.deinit();
        try std.testing.expectEqualDeep(sdk.State{
            .status = .waiting,
            .pending = &.{stop},
            .events = &.{.{ .call = stop }},
        }, cell.state());
        try cell.snapshot(out);
    } else for (0..2) |i| {
        var cell = if (i == 0)
            try os.js.restore(input)
        else
            try os.js.restoreScoped(input, grants);
        defer cell.deinit();
        try std.testing.expectEqualDeep(sdk.State{
            .status = .waiting,
            .pending = &.{stop},
        }, cell.state());
        try cell.resolve(.{ .id = 1, .value = "null" });
        const state = cell.state();
        try expect(state.status == .done);
        try expect(state.@"error" == null);
        try expect(state.pending.len == 0);
        try expect(state.events.len == 1);
        try expect(state.events[0] == .output);
        try expect(state.events[0].output == .text);
        const text = state.events[0].output.text;
        try expect(std.mem.indexOfAny(u8, text, "\r\n") == null);
        try out.print("{s}\n", .{text});
    }
    try out.flush();
}

fn files(os: sdk.Os, out: *std.Io.Writer) !void {
    var buffer: [64]u8 = undefined;
    const log: sdk.Os.Files.Read = .{ .path = "/work/a/log", .buffer = &buffer };
    const append: sdk.Os.Seed = .{ .path = log.path, .data = "B" };
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work/a"} } });
    const inherited = try reader.scope(.{});
    try equal("A", try inherited.fs.readFile(log));
    try out.writeAll("read=A\n");
    try expectError(error.Denied, reader.fs.appendFile(append));
    try out.writeAll("write=denied\n");
    const empty = try reader.scope(.{ .permissions = .{} });
    try expectError(error.Denied, empty.fs.readFile(log));
    try out.writeAll("empty=denied\n");
    const write: sdk.Os.Scope = .{ .permissions = .{ .write = &.{"/work/a"} } };
    try expectError(error.Denied, reader.scope(write));
    try out.writeAll("widen=denied\n");
    const sibling: sdk.Os.Files.Read = .{ .path = "/work/a2/log", .buffer = &buffer };
    try equal("other", try os.fs.readFile(sibling));
    try expectError(error.Denied, reader.fs.readFile(sibling));
    try out.writeAll("sibling=denied\n");
    const writer = try os.scope(write);
    try expect(try writer.fs.appendFile(append) == .committed);
    try equal("AB", try os.fs.readFile(log));
    try out.writeAll("append=AB\n");

    try expectError(error.Denied, reader.sh.exec(.{ .source = "printf X | cat >> /work/a/log" }));
    try out.writeAll("shell-write=denied\n");
    try expectError(error.Denied, reader.sh.exec(.{ .source = "cat /work/a2/log" }));
    try out.writeAll("shell-sibling=denied\n");

    const printer = try os.scope(.{ .programs = &.{ "fs", "sh", "printf" } });
    try expectError(error.Denied, printer.sh.exec(.{
        .source = "printf X >> /work/a/log; cat /work/a/log",
    }));
    const programs = &.{ "fs", "sh", "printf", "cat" };
    try expectError(error.Denied, printer.scope(.{ .programs = programs }));
    try out.writeAll("utility=denied\n");

    const capped = try os.scope(.{ .limits = .{ .fuel = 1 } });
    const child = try capped.scope(.{});
    try expectError(error.Limit, child.sh.exec(.{ .source = "printf X" }));
    try expectError(error.Limit, child.scope(.{ .limits = .{ .fuel = 2 } }));
    try out.writeAll("shell-fuel=limited\n");

    const pipeline = try os.scope(.{
        .programs = programs,
        .permissions = .{ .read = &.{"/work/a"}, .write = &.{"/work/a/log"} },
    });
    var result = try pipeline.sh.exec(.{
        .source = "printf C | cat >> /work/a/log; cat /work/a/log",
    });
    defer result.deinit();
    try expect(result.exit_code == 0);
    try equal("ABC", result.stdout);
    try equal("", result.stderr);
    try out.writeAll("pipeline=ABC\n");
}

// Python reads the shell's output without inheriting its writer or its utilities.
fn python(os: sdk.Os, out: *std.Io.Writer) !void {
    const parent = try os.scope(.{
        .programs = &.{ "fs", "py" },
        .permissions = .{ .read = &.{"/work/a"} },
        .limits = .{ .fuel = 100_000, .memory_bytes = 32 << 20 },
    });
    const reader = try parent.scope(.{});
    const read = "print(open('/work/a/log').read())";
    try expectError(error.Limit, reader.py().exec(.{ .source = read, .fuel = 100_001 }));
    try expectError(error.Limit, reader.scope(.{ .limits = .{ .memory_bytes = (32 << 20) + 1 } }));
    try expectError(error.Denied, reader.sh.exec(.{ .source = "cat /work/a/log" }));
    try expectError(error.Denied, reader.js.exec(.{ .source = "text(1)" }));
    const isolated = try reader.scope(.{ .programs = &.{"py"} });
    try expectError(error.Denied, isolated.scope(.{ .programs = &.{"fs"} }));
    try permissionError(isolated, read);
    try permissionError(reader, "print(open('/work/a2/log').read())");
    try permissionError(reader, "with open('/work/a/log', 'a') as f:\n    f.write('X')");
    var result = try reader.py().exec(.{ .source = read, .fuel = 100_000 });
    defer result.deinit();
    try expect(result.code == 0);
    try equal("", result.stderr);
    try equal("ABC\n", result.stdout);
    try out.print("py={s}py-files=denied\npy-limits=bounded\n", .{result.stdout});
}

fn permissionError(view: sdk.Os.View, source: []const u8) !void {
    var result = try view.py().exec(.{ .source = source });
    defer result.deinit();
    try expect(result.code == 1);
    try equal("", result.stdout);
    try equal("PermissionError\n", result.stderr);
}

fn combined(os: sdk.Os, arena: std.mem.Allocator, out: *std.Io.Writer) !void {
    const writer = try os.scope(.{
        .cwd = "/work/a",
        .permissions = .{ .read = &.{"/work/a"}, .write = &.{"/work/a/log"} },
        .programs = &.{ "fs", "py", "sh", "cat" },
        .tools = &.{},
    });
    const append = "with open('log', 'a') as f:\n    f.write('D')";
    var result = try writer.py().exec(.{ .source = append });
    defer result.deinit();
    try expect(result.code == 0);
    try equal("", result.stdout);
    try equal("", result.stderr);
    var cat = try writer.sh.exec(.{ .source = "cat log" });
    defer cat.deinit();
    try expect(cat.exit_code == 0);
    try equal("", cat.stderr);
    try equal("ABCD", cat.stdout);
    try out.print("combined={s}\n", .{cat.stdout});
    const files_only = try writer.scope(.{ .programs = &.{"fs"} });
    try expectError(error.Denied, files_only.py().exec(.{ .source = append }));
    try expectError(error.Denied, files_only.scope(.{ .programs = &.{"py"} }));
    try out.writeAll("py-drop=denied\n");

    const hits = try writer.fs.grep(.{ .arena = arena, .path = "/work/a", .text = "BC" });
    try expect(!hits.truncated);
    try expect(hits.matches.len == 1);
    const hit = hits.matches[0];
    try expect(hit.line == 1);
    try out.print("m2={s}:{d}-{d}\n", .{ hit.path, hit.start_byte, hit.end_byte });
    const sibling = "/work/a2/log";
    try expectError(error.Denied, writer.fs.grep(.{ .arena = arena, .path = "/work", .text = "BC" }));
    try expectError(error.Denied, writer.fs.open(.{ .path = sibling }));
    try expectError(error.Denied, writer.fs.rename(.{ .path = "log", .to = sibling }));
    const reader = try writer.scope(.{ .permissions = .{ .read = &.{"/work/a"} } });
    try expectError(error.Denied, reader.fs.rm(.{ .path = "log" }));
    var buf: [64]u8 = undefined;
    try equal("ABCD", try os.fs.readFile(.{ .path = "/work/a/log", .buffer = &buf }));
    try equal("other", try os.fs.readFile(.{ .path = sibling, .buffer = &buf }));
    try out.writeAll("m2-cross=denied\n");
}

// The receipt owns the returned text.
fn singleText(receipt: *const sdk.Os.Receipt) ![]const u8 {
    try std.testing.expectEqual(sdk.Os.Outcome{ .exited = 0 }, receipt.status);
    try expect(receipt.output.len == 1);
    try expect(receipt.output[0] == .text);
    return receipt.output[0].text;
}

fn price(ctx: ?*anyopaque, _: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
    const calls: *Calls = @ptrCast(@alignCast(ctx.?));
    _ = calls.fetchAdd(1, .monotonic);
    if (!std.mem.eql(u8, call.tool, "price")) return .{ .value = "null" };
    return .{ .value = "21" };
}
