//! Linux Python CLI comparison, with paired samples as in bench/python/run.zig.
//! Pass CPython, nanocode-python and candidate paths in that order. A dash skips a slot.
//! Stdout holds raw CSV. Stderr holds medians and executable sizes.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Text = []const u8;
const engines = [_]Text{ "cpython", "rustpython", "zembed" };
// Extra pairs reduce startup noise without growing the candidate's arena.
const rounds = 21;

const Case = struct {
    name: Text,
    setup: Text = "",
    expression: Text,
    expected: Text,
    extra: u32 = 32,
    input: Text = "",
    batch_output: ?Text = null,
};

// Each numeric batch retains 33 lists of 512 values in the 2 MiB arena.
// Limit dictionary batches to nine tables since old hash slots and keys stay live.
// The JSON batch parses 576 objects and skips 288 whitespace rows in one stream.
const cases = [_]Case{
    .{
        .name = "jsonl",
        .setup = "import sys\nimport json\n",
        .expression = "sum([json.loads(line)['n'] for line in sys.stdin if line.strip()])",
        .input = jsonLines(),
        .extra = 8,
        .expected = "1344\n", // Each block sums to 32 times (11 + 31).
        .batch_output = "12096\n",
    },
    .{
        .name = "squares",
        .expression = "sum([i * i for i in range(512)])",
        .expected = "44608256\n", // The sum of squares is 511 * 512 * 1023 / 6.
    },
    .{
        .name = "filtered",
        .setup = "values = list(range(1024))\n",
        .expression = "sum([n for n in values if n % 2])",
        .expected = "262144\n", // The first 512 odd numbers sum to 512 squared.
    },
    .{
        .name = "lookup",
        .expression = "{str(i): i for i in range(512)}['511']",
        .extra = 8,
        .expected = "511\n",
    },
};

fn jsonLines() Text {
    comptime var input: Text = "";
    inline for (0..32) |_| input = input ++ "{\"n\":11}\r\n\n{\"n\":31}\n";
    return input;
}

const Sample = struct { cpu_us: i64, wall_ns: i64, rss: u64 };
const Pair = [2]Sample;
const Invocation = struct { path: Text, case: Case, count: u32 };

fn run(io: Io, options: Invocation) !Sample {
    const case = options.case;
    const count = options.count;
    assert(count > 0);
    assert(count <= case.extra + 1);
    const stream = case.batch_output != null;
    const repeats = if (stream) 1 else count;
    const expected = if (count == 1) case.expected else case.batch_output orelse case.expected;
    var buf: [1024]u8 = undefined;
    var source = Io.Writer.fixed(&buf);
    try source.writeAll(case.setup);
    // A pipe has one cursor. Scale the records rather than reread an exhausted stream.
    if (!stream) try source.print("for repeat in range({d}):\n    ", .{count});
    try source.print("print({s})\n", .{case.expression});

    const start = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = &.{ options.path, "-c", source.buffered() },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    if (stream) for (0..count) |_| try child.stdin.?.writeStreamingAll(io, case.input);
    child.stdin.?.close(io);
    child.stdin = null;
    var output: [1024]u8 = undefined;
    assert(expected.len * repeats < output.len);
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const len = try reader.interface.readSliceShort(&output);
    if (len == output.len) return error.OutputLimit;
    const term = try child.wait(io);
    const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    const stats = child.resource_usage_statistics;
    const usage = stats.rusage orelse return error.MissingUsage;
    const user = usage.utime;
    const system = usage.stime;
    var ok = term == .exited and term.exited == 0 and len == expected.len * repeats;
    var chunks = std.mem.window(u8, output[0..len], expected.len, expected.len);
    while (chunks.next()) |line| ok = ok and std.mem.eql(u8, line, expected);
    if (!ok) {
        std.debug.print("{s} {s} x{d}: {any}, stdout={s}\n", .{
            options.path, case.name, count, term, output[0..len],
        });
        return error.BadReply;
    }
    return .{
        .cpu_us = (user.sec + system.sec) * 1000000 + user.usec + system.usec,
        .wall_ns = @intCast(elapsed),
        .rss = stats.getMaxRss() orelse return error.MissingUsage,
    };
}

fn report(samples: [rounds]Pair, case: Case) void {
    assert(rounds % 2 == 1);
    assert(case.extra > 0);
    var cold: [rounds]i64 = undefined;
    var wall: [rounds]i64 = undefined;
    var warm: [rounds]i64 = undefined;
    var peak: [rounds]u64 = undefined;
    var batch: [rounds]u64 = undefined;
    for (samples, 0..) |pair, i| {
        cold[i] = pair[0].cpu_us;
        wall[i] = pair[0].wall_ns;
        warm[i] = pair[1].cpu_us - pair[0].cpu_us;
        peak[i] = pair[0].rss;
        batch[i] = pair[1].rss;
    }
    std.mem.sort(i64, &cold, {}, std.sort.asc(i64));
    std.mem.sort(i64, &wall, {}, std.sort.asc(i64));
    std.mem.sort(i64, &warm, {}, std.sort.asc(i64));
    std.mem.sort(u64, &peak, {}, std.sort.asc(u64));
    std.mem.sort(u64, &batch, {}, std.sort.asc(u64));
    const mid = rounds / 2;
    const delta: f64 = @floatFromInt(warm[mid]);
    const extra: f64 = @floatFromInt(case.extra);
    std.debug.print("{s},{d},{d},{d},{d},", .{
        case.name, cold[mid], wall[mid], peak[mid], batch[mid],
    });
    if (delta > 0) {
        std.debug.print("{d:.3}\n", .{delta / extra});
    } else {
        std.debug.print("unresolved\n", .{});
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedCPythonRustPythonZembedPaths;
    var sizes: [engines.len]u64 = undefined;
    var active: u32 = 0;
    for (args[1..], &sizes) |path, *size| {
        if (std.mem.eql(u8, path, "-")) continue;
        size.* = (try Io.Dir.cwd().statFile(io, path, .{})).size;
        active += 1;
    }
    if (active == 0) return error.NoEngine;
    var buf: [4096]u8 = undefined;
    var raw = Io.File.stdout().writerStreaming(io, &buf);
    try raw.interface.writeAll("engine,case,round,count,cpu_us,wall_ns,rss_bytes\n");
    const header = "engine,bytes,case,cold_cpu_us,cold_wall_ns,rss_B,batch_rss_B,warm_cpu_us\n";
    std.debug.print(header, .{});
    for (cases) |case| {
        var samples: [engines.len][rounds]Pair = undefined;
        for (0..rounds) |r| {
            for (0..engines.len) |j| {
                const i = (r + j) % engines.len;
                const path = args[i + 1];
                if (std.mem.eql(u8, path, "-")) continue;
                for (0..2) |k| {
                    const b = (k + r) % 2;
                    const count = if (b == 0) 1 else case.extra + 1;
                    const s = try run(io, .{ .path = path, .case = case, .count = count });
                    samples[i][r][b] = s;
                    try raw.interface.print("{s},{s},{d},{d},{d},{d},{d}\n", .{
                        engines[i], case.name, r + 1, count, s.cpu_us, s.wall_ns, s.rss,
                    });
                    try raw.interface.flush();
                }
            }
        }
        for (engines, args[1..], 0..) |name, path, i| {
            if (std.mem.eql(u8, path, "-")) continue;
            std.debug.print("{s},{d},", .{ name, sizes[i] });
            report(samples[i], case);
        }
    }
}
