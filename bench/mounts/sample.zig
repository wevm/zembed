//! Pair fresh processes in alternating order. Reject a bad answer before reporting a sample.
const std = @import("std");
const assert = std.debug.assert;
const Str = []const u8;

const Case = struct {
    host: Str,
    sessions: Str,
    cycles: Str,
    mode: Str,
    trial: u32,
};

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &writer.interface;
    try out.writeAll("trial,host,sessions,mode,ops,sum,wall_ns,cpu_ns,rss_bytes,size_bytes\n");
    const modes = [_]Str{ "direct", "guard" };
    for (0..30) |trial| {
        for ([_]Str{ "native", "wasm" }) |host| {
            for ([_]Str{ "1", "10", "50" }) |sessions| {
                for ([_]Str{ "0", "200000" }) |cycles| {
                    for (0..2) |i| {
                        try measure(init.io, out, .{
                            .host = host,
                            .sessions = sessions,
                            .cycles = cycles,
                            .mode = modes[(trial + i) % 2],
                            .trial = @intCast(trial),
                        });
                    }
                }
            }
        }
        try out.flush();
    }
}

fn measure(io: std.Io, out: *std.Io.Writer, case: Case) !void {
    const n = try std.fmt.parseInt(u32, case.sessions, 10);
    const cycles = try std.fmt.parseInt(u32, case.cycles, 10);
    assert(n > 0);
    assert(cycles % n == 0);
    const wasm = std.mem.eql(u8, case.host, "wasm");
    var path: [64]u8 = undefined;
    const exe = try std.fmt.bufPrint(&path, ".zig-cache/{s}{s}", .{
        case.mode, if (wasm) ".wasm" else "",
    });
    const size = (try std.Io.Dir.cwd().statFile(io, exe, .{})).size;
    const argv = [_]Str{ "node", "host.mjs", exe, case.sessions, case.cycles };
    const start = std.Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = if (wasm) &argv else argv[2..],
        .stdout = .pipe,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    var buf: [128]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const line = try reader.interface.takeDelimiter('\n') orelse return error.NoAnswer;
    const term = try child.wait(io);
    const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    if (term != .exited or term.exited != 0) return error.Failed;
    const ru = child.resource_usage_statistics.rusage orelse return error.NoUsage;
    const us = (ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec;
    const rss = child.resource_usage_statistics.getMaxRss() orelse return error.NoUsage;
    var fields = std.mem.splitScalar(u8, line, ',');
    const sum = try std.fmt.parseInt(u32, fields.first(), 10);
    const wall = try std.fmt.parseInt(i96, fields.next() orelse return error.NoWall, 10);
    const cpu = try std.fmt.parseInt(i64, fields.next() orelse return error.NoCpu, 10);
    // Session i ends in byte 63 + i, once per cycle.
    if (sum != (63 * n + n * (n - 1) / 2) * @max(1, cycles / n)) return error.BadAnswer;
    try out.print("{d},{s},{s},{s},{d},{d},{d},{d},{d},{d}\n", .{
        case.trial,
        case.host,
        case.sessions,
        case.mode,
        3 * @max(n, cycles),
        sum,
        if (cycles == 0) elapsed else wall,
        if (cycles == 0) us * 1000 else cpu,
        rss,
        size,
    });
}
