//! Transfer a utility checkpoint from a native process into a fresh Wasm instance.
const std = @import("std");
const utils = @import("utils");
pub var stream = utils.Stream{};

fn finite(options: utils.Options) !void {
    var call = options;
    call.stdin = "a1\nABC\na42 z\nA7\nb88";
    call.args = &.{ "-Einm2", "^a[0-9]+$|^b" };
    const hits = try utils.run("grep", call);
    if (!std.mem.eql(u8, hits.stdout, "1:a1\n4:A7\n")) return error.WrongMatch;
    call.args = &.{ "-ow", "a[0-9]+" };
    const words = try utils.run("rg", call);
    if (!std.mem.eql(u8, words.stdout, "a1\na42\n")) return error.WrongWord;
    call.args = &.{ "-En", "s/[0-9]+/(&)/gp" };
    const edits = try utils.run("sed", call);
    if (!std.mem.eql(u8, edits.stdout, "a(1)\na(42) z\nA(7)\nb(88)")) return error.WrongEdit;
    call.args = &.{"/^[[:alpha:]][[:digit:]]+$/ {print NR}"};
    const rows = try utils.run("awk", call);
    if (!std.mem.eql(u8, rows.stdout, "1\n4\n5\n")) return error.WrongRecord;
    call.stdin = "[{\"ok\":false},{\"ok\":true}]";
    call.args = &.{ "-c", ".[] | select(.ok == true) | keys" };
    const keys = try utils.run("jq", call);
    if (!std.mem.eql(u8, keys.stdout, "[\"ok\"]\n")) return error.WrongKeys;
    call.stdin = "aaB\n";
    call.args = &.{"s/a*/x/g"};
    if (!std.mem.eql(u8, (try utils.run("sed", call)).stdout, "xBx\n")) return error.EmptyMatch;
    if (utils.supportsOptions("grep", &.{ "-E", "[z-a]" })) return error.InvalidRange;
    if (utils.supportsOptions("sed", &.{"s/a/b/e"})) return error.ExternalOperation;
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
    if (!utils.supportsStream("sort", options.args)) return error.MissingOperand;
    if (utils.supportsStream("tee", &.{"key"})) return error.AmbientAccess;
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
