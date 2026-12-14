//! Alternate fresh processes in 21 pairs. Preserve fleet totals and emit Uphill inputs.
const std = @import("std");
const names = [_][]const u8{ "sqlite", "zembed" };
const metrics = [_][]const u8{ "cold", "cold-cpu", "warm", "warm-cpu", "rss" };
const trials = 21;
const Row = [metrics.len]u64;

fn parse(line: []const u8, name: []const u8, count: []const u8) !Row {
    var fields = std.mem.tokenizeAny(u8, line, ",\n");
    if (!std.mem.eql(u8, fields.next() orelse return error.Name, name)) return error.Subject;
    if (!std.mem.eql(u8, fields.next() orelse return error.Count, count)) return error.Fleet;
    var v: [6]u64 = undefined;
    for (&v) |*n| n.* = try std.fmt.parseInt(u64, fields.next() orelse return error.Missing, 10);
    if (fields.next() != null or v[2] == 0) return error.InvalidSample;
    return .{ v[0], v[1], v[3] / v[2], v[4] / v[2], v[5] * 1024 };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedBinDirAndCsv;
    const csv = try std.Io.Dir.cwd().createFile(io, args[2], .{});
    defer csv.close(io);
    var buf: [4096]u8 = undefined;
    var file = csv.writer(io, &buf);
    var output: [4096]u8 = undefined;
    var stream = std.Io.File.stdout().writerStreaming(io, &output);
    const out = &stream.interface;
    try file.interface.writeAll("pair,size_bytes,subject,sessions,cold_ns,cold_cpu_ns," ++
        "warm_count,warm_ns,warm_cpu_ns,peak_kib\n");
    var paths: [2][]const u8 = undefined;
    var sizes: [2]u64 = undefined;
    for (names, 0..) |name, i| {
        paths[i] = try arena.print("{s}/{s}", .{ args[1], name });
        sizes[i] = (try std.Io.Dir.cwd().statFile(io, paths[i], .{})).size;
        try out.print("{s}: forks-size {d}B\n", .{ name, sizes[i] });
    }
    for ([_][]const u8{ "1", "10", "50" }) |count| {
        var samples: [2][metrics.len][trials]u64 = undefined;
        for (0..trials) |pair| {
            for (0..2) |slot| {
                const i = (pair + slot) % 2;
                const child = try std.process.run(init.gpa, io, .{
                    .argv = &.{ paths[i], count },
                    .stdout_limit = .limited(4096),
                    .stderr_limit = .limited(4096),
                });
                defer init.gpa.free(child.stdout);
                defer init.gpa.free(child.stderr);
                if (!child.term.success()) {
                    std.debug.print("{s}", .{child.stderr});
                    return error.Driver;
                }
                const row = try parse(child.stderr, names[i], count);
                for (row, 0..) |n, k| samples[i][k][pair] = n;
                try file.interface.print("{d},{d},{s}", .{ pair + 1, sizes[i], child.stderr });
            }
        }
        try file.interface.flush();
        for (names, 0..) |name, i| {
            for (metrics, 0..) |metric, k| {
                const values = &samples[i][k];
                std.mem.sort(u64, values, {}, std.sort.asc(u64));
                for ([_]u32{ 50, 95 }) |p| {
                    const n = values[(trials * p + 99) / 100 - 1];
                    try out.print("{s}: forks-{s}-{s}-p{d} {d}{s}\n", .{
                        name, metric, count, p, n, if (k == 4) "B" else "ns",
                    });
                }
            }
        }
    }
    try out.flush();
}
