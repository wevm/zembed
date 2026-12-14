//! Measure one native client from spawn through wait, as in bench/sessions.zig.
//! Fenced RDTSC measures elapsed timestamp ticks, not cycles spent on the CPU.
const std = @import("std");
const builtin = @import("builtin");

fn ticks() ?u64 {
    if (builtin.cpu.arch != .x86_64) return null;
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("lfence; rdtsc; lfence"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        :
        : .{ .memory = true });
    return (@as(u64, hi) << 32) | lo;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingClient;
    const io = init.io;
    const start = std.Io.Timestamp.now(io, .awake);
    const before = ticks();
    var child = try std.process.spawn(io, .{
        .argv = args[1..],
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    const term = try child.wait(io);
    const after = ticks();
    const ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    if (term != .exited or term.exited != 0) return error.ClientFailed;
    const usage = child.resource_usage_statistics;
    const ru = usage.rusage orelse return error.MissingUsage;
    const us = (ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec;
    const rss = usage.getMaxRss() orelse return error.MissingPeakRss;
    if (us <= 0 or rss == 0) return error.MissingUsage;
    const elapsed = if (before) |begin| after.? - begin else null;
    std.debug.print("{f}\n", .{std.json.fmt(.{
        .wallMs = @as(f64, @floatFromInt(ns)) / 1e6,
        .cpuMs = @as(f64, @floatFromInt(us)) / 1e3,
        .rssKiB = rss / 1024,
        .tscTicks = elapsed,
    }, .{})});
}
