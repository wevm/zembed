//! Runs one command and reports its CPU and peak RSS, for bench/python/run.py.
//!
//! bench-python-usage REPORT COMMAND [ARGS...]
//!
//! Linux records the exec caller's resident set as the child's starting peak, so a Python
//! runner would add its own 17 MiB to every sample. This small process starts the command
//! instead, with stdout inherited, and writes `CPU_US PEAK_RSS_BYTES` to REPORT. Its exit
//! code is the command's, or 255 for a signal.
const std = @import("std");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    var child = try std.process.spawn(io, .{
        .argv = args[2..],
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    const ru = child.resource_usage_statistics.rusage orelse return error.NoUsage;
    const cpu_us = (ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec;
    const rss = child.resource_usage_statistics.getMaxRss() orelse return error.NoUsage;
    assert(cpu_us >= 0);
    var buffer: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "{d} {d}\n", .{ cpu_us, rss });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = line });
    std.process.exit(switch (term) {
        .exited => |code| code,
        else => 255,
    });
}
