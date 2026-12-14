//! Compare warm stdin calls with the cost of copying the answer or counting delimiters.
const std = @import("std");
const utils = @import("utils");
const linux = std.os.linux;
const assert = std.debug.assert;
const Bytes = []const u8;

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn now(clock: linux.clockid_t) !u64 {
    var t: linux.timespec = undefined;
    if (linux.clock_gettime(clock, &t) != 0) return error.Clock;
    assert(t.nsec >= 0);
    assert(t.nsec < std.time.ns_per_s);
    return @intCast(t.sec * std.time.ns_per_s + t.nsec);
}

fn call(name: Bytes, options: utils.Options) !Bytes {
    const result = try utils.run(name, options);
    if (result.status != 0 or result.stderr.len != 0) return error.BadResult;
    assert(result.stdout.len <= options.stdout.len);
    assert(result.stdout.ptr == options.stdout.ptr);
    return result.stdout;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 4) return error.BadArguments;
    const name = args[1];
    const rounds = try std.fmt.parseInt(u32, args[2], 10);
    if (rounds == 0) return error.BadArguments;
    const floor = args.len == 4;
    if (floor and !eq(args[3], "floor")) return error.BadArguments;

    var sorted: [1024][16]u8 = undefined;
    var rows: @TypeOf(sorted) = undefined;
    for (&sorted, 0..) |*row, i| {
        _ = try std.fmt.bufPrint(row, "{d:0>15}\n", .{i});
        rows[i * 613 % rows.len] = row.*;
    }
    const input = std.mem.asBytes(&rows);
    const expected: Bytes = if (eq(name, "sort")) std.mem.asBytes(&sorted) else if (eq(name, "head"))
        input[0..160]
    else if (eq(name, "tail"))
        input[input.len - 160 ..]
    else if (eq(name, "wc") or eq(name, "grep"))
        "1024\n"
    else if (eq(name, "cat") or eq(name, "uniq")) input else return error.BadArguments;
    var output: [16384]u8 = undefined;
    var diagnostics: [1024]u8 = undefined;
    var scratch: [31712]u8 = undefined;
    const options: utils.Options = .{
        .args = if (eq(name, "wc")) &.{"-l"} else if (eq(name, "grep")) &.{ "-c", "0000" } else &.{},
        .stdin = input,
        .stdout = &output,
        .stderr = &diagnostics,
        .scratch = &scratch,
    };
    try std.testing.expectEqualStrings(expected, try call(name, options));
    const cpu = try now(.THREAD_CPUTIME_ID);
    const start = try now(.MONOTONIC);
    if (!floor) {
        for (0..rounds) |_| std.mem.doNotOptimizeAway(try call(name, options));
    } else if (eq(name, "wc") or eq(name, "grep")) {
        for (0..rounds) |_| {
            std.mem.doNotOptimizeAway(input);
            std.mem.doNotOptimizeAway(std.mem.countScalar(u8, input, '\n'));
        }
    } else for (0..rounds) |_| {
        @memcpy(output[0..expected.len], expected);
        std.mem.doNotOptimizeAway(&output);
    }
    const wall = try now(.MONOTONIC) - start;
    const spent = try now(.THREAD_CPUTIME_ID) - cpu;
    var line: [100]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "{s} {d} {d}\n", .{
        name, wall / rounds, spent / rounds,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}
