//! Linux CLI comparison. Each pair runs one body and then a batch in a fresh process.
//! Nanocode 3bd6e6f9, bin/nanocode-sim/src/workspacecrash.rs, supplies the file patterns.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Text = []const u8;
const rounds = 7;
const engines = [_]Text{ "cpython", "rustpython", "zembed" };

const Case = struct {
    name: Text,
    setup: Text = "",
    body: Text,
    expected: Text,
    extra: u32,
    input: Text = "",
    stream_batch: ?Text = null,
    files: bool = false,
};

const cases = [_]Case{
    .{ .name = "start", .body = "print(42)", .expected = "42\n", .extra = 4096 },
    .{
        .name = "loop",
        .body = "s = 0\nfor i in range(10000):\n    s += i\nprint(s)",
        .expected = "49995000\n",
        .extra = 16,
    },
    .{
        .name = "sum",
        .body = "print(sum(range(100000)))",
        .expected = "4999950000\n",
        .extra = 16,
    },
    .{
        .name = "stdin",
        .setup = "import sys\ndata = sys.stdin.read()\n",
        .body = "s = 0\nfor n in data.split():\n    s += int(n)\nprint(s)",
        .input = pairs(),
        .expected = "10752\n",
        .extra = 32,
    },
    .{
        .name = "lines",
        .setup = "import sys\ns = 0\n",
        .body = "for line in sys.stdin:\n    s += int(line)\nprint(s)",
        .input = pairs(),
        .expected = "10752\n",
        .extra = 32,
        // Each block holds 256 pairs of 11 and 31. The batch has 33 blocks.
        .stream_batch = "354816\n",
    },
    .{
        .name = "jsonl",
        .setup = "import sys\nimport json\ns = 0\n",
        .body =
        \\for line in sys.stdin:
        \\    if line.strip():
        \\        s += json.loads(line)['n']
        \\print(s)
        ,
        .input = jsonLines(),
        .expected = "1344\n",
        .extra = 8,
        .stream_batch = "12096\n",
    },
    .{
        .name = "pin",
        .setup = "import sys\nimport json\ndata = sys.stdin.read()\n",
        .input = "{\"dependencies\":{\"nanocode-ts\":\"1\"}," ++
            "\"devDependencies\":{\"nanocode-ts\":\"2\"}}",
        .body =
        \\d = json.loads(data)
        \\base = d.get('dependencies', {}).get('nanocode-ts')
        \\print(d.get('devDependencies', {}).get('nanocode-ts', base))
        ,
        .expected = "2\n",
        .extra = 256,
    },
    .{
        // A longer batch separates construction from interpreter startup noise.
        .name = "index",
        .body = "print({str(i): i for i in range(512)}['511'])",
        .expected = "511\n",
        .extra = 64,
    },
    .{
        // Duplicate IDs must replace values, even when a string collides with an integer.
        .name = "index-mixed",
        .setup = "ids = [21, -3, 21, '21', 5, -3]\n",
        .body = "print({str(i): i for i in ids})",
        .expected = "{'21': '21', '-3': -3, '5': 5}\n",
        .extra = 256,
    },
    .{
        .name = "join",
        .setup = "files = {'a':'11', 'b':'31'}\n",
        .body =
        \\s = ''
        \\for p in ['a', 'missing', 'b']:
        \\    s += files.get(p, '')
        \\    s += '|'
        \\print(s)
        ,
        .expected = "11||31|\n",
        .extra = 1024,
    },
    .{
        .name = "append",
        .files = true,
        .body =
        \\open('log', 'w').close()
        \\f = open('log', 'a')
        \\for s in ['11', '|', '31']:
        \\    f.write(s)
        \\    f.flush()
        \\f.close()
        \\print(open('log').read())
        ,
        .expected = "11|31\n",
        .extra = 64,
    },
    .{
        .name = "summary",
        .files = true,
        .setup = "import os\nopen('a','w').write('11')\nopen('b','w').write('31')\n",
        .body =
        \\s = ''
        \\for p in ['a', 'missing', 'b']:
        \\    if os.path.exists(p):
        \\        s += open(p).read()
        \\    s += '|'
        \\open('summary','w').write(s)
        \\print(open('summary').read())
        ,
        .expected = "11||31|\n",
        .extra = 64,
    },
};

fn pairs() Text {
    comptime var input: Text = "";
    inline for (0..256) |_| input = input ++ "11\n31\n";
    assert(input.len == 1536);
    return input;
}

fn jsonLines() Text {
    comptime var input: Text = "";
    inline for (0..32) |_| input = input ++ "{\"n\":11}\r\n\n{\"n\":31}\n";
    return input;
}

const Sample = struct { ok: bool, cpu_us: i64, wall_ns: i64, rss: u64 };
const Context = struct { io: Io, raw: *Io.Writer, metrics: *Io.Writer, dir: Text };

fn run(ctx: Context, path: Text, case: Case, count: u32) !Sample {
    assert(count > 0);
    assert(count <= case.extra + 1);
    assert(case.expected.len > 0);
    assert(case.expected.len * count < 16384);
    var buf: [2048]u8 = undefined;
    var source = Io.Writer.fixed(&buf);
    const stream = case.stream_batch != null;
    const expected = if (count == 1) case.expected else case.stream_batch orelse case.expected;
    if (stream) {
        // A pipe has one cursor. Scale the number of records, not the number of passes.
        try source.print("{s}{s}", .{ case.setup, case.body });
    } else {
        try source.print("{s}for repeat in range({d}):\n", .{ case.setup, count });
        var lines = std.mem.splitScalar(u8, case.body, '\n');
        while (lines.next()) |line| try source.print("    {s}\n", .{line});
    }

    const start = Io.Timestamp.now(ctx.io, .awake);
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ path, "-c", source.buffered() },
        .cwd = .{ .path = ctx.dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(ctx.io);
    for (0..if (stream) count else 1) |_| try child.stdin.?.writeStreamingAll(ctx.io, case.input);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    var output: [16384]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, &.{});
    const len = try reader.interface.readSliceShort(&output);
    if (len == output.len) return error.OutputLimit;
    const term = try child.wait(ctx.io);
    const wall = Io.Timestamp.now(ctx.io, .awake).nanoseconds - start.nanoseconds;
    const usage = child.resource_usage_statistics.rusage orelse return error.MissingUsage;
    const user = usage.utime;
    const system = usage.stime;
    const repeats = if (stream) 1 else count;
    var ok = term == .exited and term.exited == 0 and len == expected.len * repeats;
    var chunks = std.mem.window(u8, output[0..len], expected.len, expected.len);
    while (chunks.next()) |line| ok = ok and std.mem.eql(u8, line, expected);
    if (!ok) std.debug.print("{s} {s}: {any}, stdout={s}\n", .{
        path, case.name, term, output[0..len],
    });
    return .{
        .ok = ok,
        .cpu_us = (user.sec + system.sec) * 1000000 + user.usec + system.usec,
        .wall_ns = @intCast(wall),
        .rss = child.resource_usage_statistics.getMaxRss() orelse return error.MissingUsage,
    };
}

fn report(ctx: Context, name: Text, case: Case, samples: [rounds][2]Sample) !bool {
    assert(rounds % 2 == 1);
    assert(case.extra > 0);
    var cold: [rounds]i64 = undefined;
    var wall: [rounds]i64 = undefined;
    var warm: [rounds]i64 = undefined;
    var peak: [rounds]u64 = undefined;
    var batch: [rounds]u64 = undefined;
    for (samples, 0..) |pair, i| {
        if (!pair[0].ok or !pair[1].ok) return false;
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
    const prefix = "{s}: py-{s}-";
    const cpu: f64 = @floatFromInt(cold[mid]);
    const ns: f64 = @floatFromInt(wall[mid]);
    const delta: f64 = @floatFromInt(warm[mid]);
    const extra: f64 = @floatFromInt(case.extra);
    try ctx.metrics.print(prefix ++ "cpu {d:.3}ms\n", .{ name, case.name, cpu / 1000 });
    try ctx.metrics.print(prefix ++ "wall {d:.6}ms\n", .{ name, case.name, ns / 1e6 });
    try ctx.metrics.print(prefix ++ "rss {d}B\n", .{ name, case.name, peak[mid] });
    try ctx.metrics.print(prefix ++ "batch-rss {d}B\n", .{ name, case.name, batch[mid] });
    if (delta > 0) {
        try ctx.metrics.print(prefix ++ "warm {d:.6}ms\n", .{
            name, case.name, delta / extra / 1000,
        });
    }
    return true;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const files = args.len == 5 and std.mem.eql(u8, args[4], "--files");
    if (!files and args.len != 4) return error.ExpectedAbsoluteCPythonRustPythonZembedPaths;
    const target = init.environ_map.get("UPHILL_METRICS") orelse return error.SetUphillMetrics;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const dir = try arena.print("py-{x}", .{nonce});
    try Io.Dir.cwd().createDir(io, dir, .default_dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var raw_buf: [4096]u8 = undefined;
    var raw = Io.File.stdout().writerStreaming(io, &raw_buf);
    var metrics: Io.Writer.Allocating = .init(arena);
    const ctx = Context{ .io = io, .raw = &raw.interface, .metrics = &metrics.writer, .dir = dir };
    try ctx.raw.writeAll("engine,case,round,count,cpu_us,wall_ns,rss_bytes,ok\n");
    for (engines, args[1..4]) |name, path| {
        if (std.mem.eql(u8, path, "-")) continue;
        if (!std.fs.path.isAbsolute(path)) return error.ExpectedAbsolutePath;
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (!files) try ctx.metrics.print("{s}: py-size {d}B\n", .{ name, stat.size });
    }
    var failed = false;
    for (cases) |case| {
        if (case.files != files) continue;
        var samples: [engines.len][rounds][2]Sample = undefined;
        for (0..rounds) |r| {
            for (0..engines.len) |j| {
                const i = (r + j) % engines.len;
                const path = args[i + 1];
                if (std.mem.eql(u8, path, "-")) continue;
                for (0..2) |k| {
                    const b = (k + r) % 2;
                    const count = if (b == 0) 1 else case.extra + 1;
                    const s = try run(ctx, path, case, count);
                    samples[i][r][b] = s;
                    try ctx.raw.print("{s},{s},{d},{d},{d},{d},{d},{any}\n", .{
                        engines[i], case.name, r + 1, count, s.cpu_us, s.wall_ns, s.rss, s.ok,
                    });
                    try ctx.raw.flush();
                }
            }
        }
        for (engines, args[1..4], 0..) |name, path, i| {
            if (std.mem.eql(u8, path, "-")) continue;
            if (!try report(ctx, name, case, samples[i])) failed = true;
        }
    }
    const file = try Io.Dir.cwd().createFile(io, target, .{ .truncate = false });
    defer file.close(io);
    var writer = file.writer(io, &raw_buf);
    try writer.seekTo(try file.length(io));
    try writer.interface.writeAll(metrics.written());
    try writer.interface.flush();
    if (failed) return error.BadReply;
}
