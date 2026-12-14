//! Transfer a utility checkpoint from a native process into a fresh Wasm instance.
const std = @import("std");
const utils = @import("utils");
pub var stream = utils.Stream{};

fn finite(options: utils.Options) !void {
    var call = options;
    call.args = &.{"0.000"};
    if ((try utils.run("sleep", call)).status != 0) return error.WrongStatus;
    call.args = &.{".000000001"};
    if (utils.run("sleep", call)) |_| return error.MissingTimer else |err| {
        if (err != error.Unsupported) return err;
    }
    call.args = &.{};
    call.stdin = "one\n";
    if (!std.mem.eql(u8, (try utils.run("shuf", call)).stdout, "one\n")) return error.WrongRow;
    call.stdin = "one\ntwo\n";
    if (utils.run("shuf", call)) |_| return error.AmbientEntropy else |err| {
        if (err != error.Denied) return err;
    }
    call.entropy = &.{1};
    if (!std.mem.eql(u8, (try utils.run("shuf", call)).stdout, "two\none\n")) return error.WrongDraw;
}

pub fn exercise() !void {
    var stdout: [64]u8 = undefined;
    var stderr: [64]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var options: utils.Options = .{
        .args = &.{"key"},
        .stdin = "not the file",
        .stdout = &stdout,
        .stderr = &stderr,
        .scratch = &scratch,
    };
    try finite(options);
    for ([_][]const u8{ "cat", "printenv", "tee" }) |name| {
        if (utils.run(name, options)) |_| return error.AmbientAccess else |err| {
            if (err != error.Denied) return err;
        }
    }
    var data: [4]u8 = undefined;
    var length: ?u32 = null;
    options.targets = &.{.{ .name = "key", .buffer = &data, .length = &length }};
    options.stdin = "10\n2";
    _ = try utils.run("tee", options);
    if (length != 4 or !std.mem.eql(u8, &data, "10\n2")) return error.WrongWrite;
    options.files = &.{.{ .name = "key", .value = &data }};
    options.env = &.{.{ .name = "key", .value = "red" }};
    const value = try utils.run("printenv", options);
    if (!std.mem.eql(u8, value.stdout, "red\n")) return error.WrongVariable;
    options.args = &.{ "-n", "key" };
    options.stdin = "wrong source";
    const result = try utils.run("sort", options);
    if (!std.mem.eql(u8, result.stdout, "2\n10\n")) return error.WrongFile;
    try stream.append(result.stdout);
    try stream.acknowledge(1);
}

export fn prepare() usize {
    exercise() catch return 0;
    return @intFromPtr(&stream);
}

export fn size() u32 {
    return @sizeOf(utils.Stream);
}

export fn resumeCount(count: u32) usize {
    stream.acknowledge(count) catch return 0;
    const pending = stream.pending() catch return 0;
    return @intFromPtr(pending.ptr);
}
