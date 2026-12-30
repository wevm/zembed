//! `zig build bench` compares local workloads on fresh engines in rotating order. It reports
//! elapsed time for scripts, process CPU for sessions and peak RSS for both after checking
//! each result. `cell-metrics` keeps the Uphill subset and
//! writes the measurements as metric lines for Uphill, one subject per engine: `zembed` (the
//! zembed engine, `zembed-cell`), `djs` (Earendil's `djs` CLI at
//! the revision `-Dcell-metrics-djs=` names), and `ibex` (Expo's `ibex` CLI, which
//! `-Dcell-metrics-ibex=` names). The cells category of `.agents/uphill/uphill.yaml` scores
//! them.
//!
//! cell-metrics --zembed PATH --snap PATH [--djs PATH] [--ibex PATH] [--wasm ID=PATH]...
//!   [--rounds N]
//! cell-metrics --zembed PATH --snap PATH --execution MODULE runs the benchmark suite once.
//!
//! Each workload runs from spawn to exit. File engines use `djs run --body`,
//! `ibex run --bundler native` or `qjs -m` with `text` defined through `console.log`.
//! A wrong result fails the command. The tool-call and warm-cell rows exist only
//! for `zembed`: the file CLIs answer their calls in process and run one cell per process, so
//! their rows would measure something else. ibex snapshots a realm, not a cell stopped on a
//! call, so its snapshot rows are absent.
//!
//! Each metric is the median of `--rounds` runs, 1 by default, since Uphill repeats the command
//! and takes the median. Lines go to the file at `$UPHILL_METRICS`, appended, or to stdout
//! without it.
const std = @import("std");
const assert = std.debug.assert;
const sessions = @import("sessions.zig");
const suite = @import("workloads.zig");
const Workload = suite.Workload;

const workloads = [_]Workload{
    .{
        .name = "cpu-loop",
        .source =
        \\let s = 0
        \\for (let i = 0; i < 3000000; i++) s = (s + i * i) % 1000003
        \\text(s)
        ,
        .expect = "999718",
    },
    .{
        .name = "cpu-calls",
        .source =
        \\function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) }
        \\text(fib(25))
        ,
        .expect = "75025",
    },
    .{
        .name = "cpu-json",
        .source =
        \\const rows = []
        \\for (let i = 0; i < 2000; i++)
        \\  rows.push({ id: i, name: 'row ' + i, tags: ['a', String(i % 7)], score: i / 3 })
        \\let n = 0
        \\for (let k = 0; k < 20; k++) n += JSON.parse(JSON.stringify(rows)).length
        \\text(n)
        ,
        .expect = "40000",
    },
    .{
        .name = "cpu-regexp",
        .source =
        \\const words = []
        \\for (let i = 0; i < 20000; i++)
        \\  words.push(i % 5 === 0 ? 'user' + i + '@example.com' : 'word' + i)
        \\const s = words.join(' ')
        \\const m = s.match(/\b[a-z]+\d+@[a-z]+\.com\b/g)
        \\text(m.length + ':' + s.replace(/\d+/g, '#').length)
        ,
        .expect = "4000:167999",
    },
    .{
        .name = "cpu-strings",
        .source =
        \\const parts = []
        \\for (let i = 0; i < 50000; i++) parts.push(String(i).padStart(6, '0'))
        \\const joined = parts.join(',')
        \\let c = 0
        \\for (const p of joined.split(',')) if (p.includes('77')) c++
        \\text(c + ':' + joined.toUpperCase().length + ':' + joined.indexOf('049999'))
        ,
        .expect = "1400:349999:349993",
    },
    .{
        .name = "cpu-objects",
        .source =
        \\const m = new Map()
        \\for (let i = 0; i < 100000; i++) m.set('k' + i, { i, sq: i * i, s: 'v' + (i % 100) })
        \\const arr = [...m.values()].sort((a, b) => (b.sq % 977) - (a.sq % 977) || a.i - b.i)
        \\text(arr[0].i + ':' + arr.length)
        ,
        .expect = "252:100000",
    },
    .{
        .name = "cpu-promises",
        .source =
        \\let s = 0
        \\for (let i = 0; i < 50000; i++) s += await Promise.resolve(i)
        \\text(s)
        ,
        .expect = "1249975000",
    },
};

/// The workload whose peak resident set is `work-rss`: the one that holds the most live data.
const rss_workload = "cpu-objects";
const empty_cell = "text(1)";
const startup = Workload{ .name = "cell-start", .source = empty_cell, .expect = "1" };
const tool_calls = 200;
const tool_cell = std.fmt.comptimePrint(
    "let s = 0\nfor (let i = 0; i < {d}; i++) s += await tools.echo(i)\ntext(s)",
    .{tool_calls},
);
const warm_cells = 21;
/// A cell that holds 20,000 objects when it stops on a call, so its snapshot carries a heap.
const snap_cell =
    \\const data = []
    \\for (let i = 0; i < 20000; i++) data.push({ i, s: 'item ' + i })
    \\const v = await tools.wait(1)
    \\text(data.length + v)
;
const snap_text = "20001";
/// `djs run` answers `tools.wait` from this file, as `cell-snap resume` settles call 1.
const djs_answers = "{\"tools.wait\":[{\"value\":1}]}";
const file_prelude = "const text = (v) => console.log(String(v))\n";

/// An engine and how it runs a cell: over the `zembed-cell` protocol when `file_args` is null, or
/// as a file after `file_args`, one process per cell.
const Engine = struct { id: []const u8, path: []const u8, file_args: ?[]const []const u8 };

const Ctx = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    rounds: u32,
    out: *std.Io.Writer,
    samples: ?*std.Io.Writer = null,
};

/// One process: spawn to exit, peak resident set, and what each cell printed.
const Outcome = struct {
    ok: bool,
    cpu_ms: f64,
    wall_ms: f64,
    rss_bytes: f64,
    /// The text each cell printed, in request order.
    texts: []const []const u8,
    /// Each cell's time from its request to its final reply, for cell-process engines.
    cell_ms: []const f64,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var engines: std.ArrayList(Engine) = .empty;
    var wasm: std.ArrayList([2][]const u8) = .empty;
    var snap: []const u8 = "";
    var execution: ?[]const u8 = null;
    var rounds: u32 = 1;
    var bench = false;
    var markdown = false;
    var baseline: ?[]const u8 = null;
    var filter: []const u8 = "";
    var i: u32 = 1;
    while (i + 1 < args.len) : (i += 2) {
        const flag = args[i];
        const value = args[i + 1];
        if (std.mem.eql(u8, flag, "--zembed")) {
            try engines.append(arena, .{ .id = "zembed", .path = value, .file_args = null });
        } else if (std.mem.eql(u8, flag, "--djs")) {
            const djs: Engine = .{ .id = "djs", .path = value, .file_args = &.{ "run", "--body" } };
            if (value.len > 0) try engines.append(arena, djs);
        } else if (std.mem.eql(u8, flag, "--ibex")) {
            const ibex_args = &.{ "run", "--bundler", "native" };
            const ibex: Engine = .{ .id = "ibex", .path = value, .file_args = ibex_args };
            if (value.len > 0) try engines.append(arena, ibex);
        } else if (std.mem.eql(u8, flag, "--qjs")) {
            try engines.append(arena, .{ .id = "quickjs", .path = value, .file_args = &.{"-m"} });
        } else if (std.mem.eql(u8, flag, "--filter")) {
            filter = value;
        } else if (std.mem.eql(u8, flag, "--format")) {
            if (!std.mem.eql(u8, value, "markdown")) usage();
            markdown = true;
        } else if (std.mem.eql(u8, flag, "--session-baseline")) {
            baseline = value;
        } else if (std.mem.eql(u8, flag, "--bench")) {
            bench = true;
            rounds = std.fmt.parseInt(u32, value, 10) catch usage();
        } else if (std.mem.eql(u8, flag, "--snap")) {
            snap = value;
        } else if (std.mem.eql(u8, flag, "--execution")) {
            execution = value;
        } else if (std.mem.eql(u8, flag, "--wasm")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse usage();
            if (eq + 1 < value.len) try wasm.append(arena, .{ value[0..eq], value[eq + 1 ..] });
        } else if (std.mem.eql(u8, flag, "--rounds")) {
            rounds = std.fmt.parseInt(u32, value, 10) catch usage();
        } else usage();
    }
    if (i != args.len or engines.items.len == 0 or snap.len == 0 or rounds == 0) usage();
    if (rounds > 1000 or engines.items.len > 4) usage();
    validateEngines(engines.items);

    var nonce: [6]u8 = undefined;
    io.random(&nonce);
    const dir = try arena.print("/tmp/zembed-cell-metrics-{x}", .{nonce});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var lines: std.Io.Writer.Allocating = .init(arena);
    const writer = &lines.writer;
    var ctx: Ctx = .{ .io = io, .arena = arena, .dir = dir, .rounds = rounds, .out = writer };
    if (execution) |module| {
        if (rounds != 1) usage();
        const host = try writeScratch(&ctx, "execution.mjs", @embedFile("execution.mjs"));
        const argv = [_][]const u8{ "node", "--no-warnings", host, module };
        // CI measures the isolated processes on a separate runner within the job budget.
        const pass = init.environ_map.get("METRIC_PASS") orelse "all";
        if (!std.mem.eql(u8, pass, "isolated")) {
            try nativeMetrics(&ctx, engines.items[0], snap);
            try wasmRow(&ctx, &(argv ++ .{ "shared", snap_cell, snap_text }), null);
        }
        if (!std.mem.eql(u8, pass, "shared")) try isolatedMetrics(&ctx, argv);
        return emit(io, init.environ_map, lines.written());
    }
    if (markdown) {
        if (!bench or filter.len != 0 or baseline != null) usage();
        try readme(&ctx, engines.items, snap);
        return printTable(io, lines.written());
    }
    if (bench) {
        if (init.environ_map.get("ZEMBED_HEAPS")) |file| {
            if (engines.items.len != 1 or baseline != null or filter.len != 0) usage();
            try sweep(&ctx, engines.items[0]);
            return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = lines.written() });
        }
        var samples: std.Io.Writer.Allocating = .init(arena);
        const path = init.environ_map.get("ZEMBED_SAMPLES");
        if (path != null) {
            ctx.samples = &samples.writer;
            try samples.writer.writeAll("case,engine,round,cells,cpu_ms,peak_mib,wall_ms\n");
        }
        const result = try benchmark(&ctx, engines.items, snap, baseline, filter);
        if (path) |file| try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = file,
            .data = samples.written(),
        });
        try printTable(io, lines.written());
        if (result.regressed) return error.SessionRegression;
        return;
    }
    for (engines.items) |engine| {
        try measureWorkloads(&ctx, engine);
        try lifecycle(&ctx, engine, snap);
    }
    for (wasm.items) |entry| {
        try ctx.out.print("{s}: wasm-size {d}B\n", .{ entry[0], try gzipBytes(&ctx, entry[1]) });
    }
    try emit(io, init.environ_map, lines.written());
}

fn benchmark(
    ctx: *Ctx,
    engines: []const Engine,
    snap: []const u8,
    baseline: ?[]const u8,
    filter: []const u8,
) !SessionResult {
    assert(engines.len > 0);
    assert(ctx.rounds > 0);
    if (engines[0].file_args != null) usage();
    if (baseline != null and (ctx.rounds < 9 or engines.len != 1)) usage();
    const result = try compareSessions(ctx, engines[0].path, baseline, filter);
    const local = baseline == null and try compare(ctx, engines, filter);
    if (!local and !result.matched) return error.NoMatchingWorkload;
    if (local and filter.len == 0) {
        try ctx.out.writeAll("\nCell lifecycle\n");
        for (engines) |engine| try lifecycle(ctx, engine, snap);
    }
    return result;
}

fn validateEngines(engines: []const Engine) void {
    for (engines, 0..) |engine, index| {
        if (engine.path.len == 0) usage();
        for (engines[0..index]) |previous| if (std.mem.eql(u8, previous.id, engine.id)) usage();
    }
}

fn lifecycle(ctx: *Ctx, engine: Engine, snap: []const u8) !void {
    const result = if (engine.file_args == null) blk: {
        try measureWarm(ctx, engine);
        try measureTools(ctx, engine);
        break :blk try measureSnapZembed(ctx, snap);
    } else if (std.mem.eql(u8, engine.id, "djs")) try measureSnapDjs(ctx, engine) else return;
    try ctx.out.print("{s}: snapshot-size {d}B\n", .{ engine.id, result.size });
    try ctx.out.print("{s}: thaw {d:.3}ms\n", .{ engine.id, result.ms });
}

fn usage() noreturn {
    std.debug.print(
        "usage: cell-metrics --zembed PATH --snap PATH [--djs PATH] [--ibex PATH] " ++
            "[--wasm ID=PATH]... [--rounds N]\n" ++
            "zig build bench -- [--rounds N] [--filter TEXT] " ++
            "[--djs PATH] [--ibex PATH] [--qjs PATH]\n" ++
            "zig build bench -- --format markdown --djs PATH --ibex PATH --qjs PATH [--rounds N]\n" ++
            "zig build bench -- --session-baseline PATH --rounds N (at least 9)\n",
        .{},
    );
    std.process.exit(2);
}

/// Appends `text` to `$UPHILL_METRICS`, or writes it to stdout.
fn emit(io: std.Io, environ: *const std.process.Environ.Map, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    if (environ.get("UPHILL_METRICS")) |path| {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer file.close(io);
        var writer = file.writer(io, &buffer);
        try writer.seekTo(try file.length(io));
        try writer.interface.writeAll(text);
        return writer.interface.flush();
    }
    try printTable(io, text);
}

fn printTable(io: std.Io, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var stream = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stream.interface.writeAll(text);
    try stream.interface.flush();
}

const tracked = [_]Workload{startup} ++ workloads;
/// Every script, which `blood/tools/order` runs too.
pub const scripts = tracked ++ suite.extra;

// Keep the historical scores. The process metrics also cover rows that Cells scores.
fn nativeMetrics(ctx: *Ctx, engine: Engine, snap: []const u8) !void {
    assert(ctx.rounds == 1);
    assert(engine.file_args == null);
    for (&scripts, 0..) |*w, i| {
        const got = try runEngine(ctx, engine, &.{w.source});
        if (!check(engine, w.name, got, w.expect)) return error.WrongResult;
        if (i >= tracked.len) try ctx.out.print("native {s} {d:.3}ms\n", .{ w.name, got.wall_ms });
        try processMetrics(ctx.out, "native", w.name, got.wall_ms, got.rss_bytes);
    }
    for (sessions.rows) |row| {
        const got = try sessions.run(ctx.io, &.{engine.path}, row);
        try ctx.out.print("native {s} {d:.3}ms\n", .{ row.name, got.cpu_ms });
        try processMetrics(ctx.out, "native", row.name, got.wall_ms, got.rss_bytes);
    }
    const source = try writeScratch(ctx, "snap.js", snap_cell);
    const image = try std.fs.path.join(ctx.arena, &.{ ctx.dir, "zembed.snapshot" });
    const pair = try snapshotRound(ctx, snap, source, image);
    try ctx.out.print("native snapshot-write {d:.3}ms\n", .{pair.write.wall_ms});
    const write = pair.write;
    try processMetrics(ctx.out, "native", "snapshot-write", write.wall_ms, write.rss_bytes);
    try processMetrics(ctx.out, "native", "snapshot-thaw", pair.thaw.wall_ms, pair.thaw.rss_bytes);
}

fn isolatedMetrics(ctx: *Ctx, argv: [4][]const u8) !void {
    for (&scripts) |*w| try wasmRow(ctx, &argv, .{ .script = w });
    for (sessions.rows) |row| try wasmRow(ctx, &argv, .{ .session = row });
    const file = try std.fs.path.join(ctx.arena, &.{ ctx.dir, "wasm.snapshot" });
    try wasmRow(ctx, &(argv ++ .{ "write", file, snap_cell }), .{ .snapshot = "snapshot-write" });
    try wasmRow(ctx, &(argv ++ .{ "thaw", file, snap_text }), .{ .snapshot = "snapshot-thaw" });
}

fn processMetrics(
    out: *std.Io.Writer,
    host: []const u8,
    name: []const u8,
    ms: f64,
    rss: f64,
) !void {
    if (ms <= 0 or rss <= 0) return error.MissingUsage;
    try out.print("{s}-wall {s} {d:.3}ms\n", .{ host, name, ms });
    try out.print("{s}-rss {s} {d:.0}B\n", .{ host, name, rss });
}

const WasmRow = union(enum) {
    script: *const Workload,
    session: sessions.Row,
    snapshot: []const u8,
};

// Peak RSS belongs to a process. A shared reactor would charge earlier peaks to later rows.
fn wasmRow(ctx: *Ctx, argv: []const []const u8, row: ?WasmRow) !void {
    const start = nowNs(ctx.io);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(ctx.io);
    var input: [8192]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, &input);
    var writer = child.stdin.?.writerStreaming(ctx.io, &output);
    const in = &reader.interface;
    const out = &writer.interface;
    if (row) |single| {
        const name = try driveRow(ctx, in, out, single);
        child.stdin.?.close(ctx.io);
        child.stdin = null;
        if (try in.takeDelimiter('\n') != null) return error.ExtraReply;
        const term = try child.wait(ctx.io);
        const wall = nowNs(ctx.io) - start;
        if (term != .exited or term.exited != 0) return error.CellFailed;
        const rss = child.resource_usage_statistics.getMaxRss() orelse return error.MissingPeakRss;
        const ms = @as(f64, @floatFromInt(wall)) / 1e6;
        return processMetrics(ctx.out, "wasm", name, ms, @floatFromInt(rss));
    }
    // Preserve the original execution series with one shared reactor per round.
    for (0..scripts.len + sessions.rows.len) |i| {
        const workload: WasmRow = if (i < scripts.len)
            .{ .script = &scripts[i] }
        else
            .{ .session = sessions.rows[i - scripts.len] };
        const name = try driveRow(ctx, in, out, workload);
        try out.writeAll("\n");
        try out.flush();
        try wasmTime(ctx, in, name);
    }
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    try wasmTime(ctx, in, "snapshot-write");
    try wasmTime(ctx, in, "snapshot-thaw");
    if (try in.takeDelimiter('\n') != null) return error.ExtraReply;
    const term = try child.wait(ctx.io);
    if (term != .exited or term.exited != 0) return error.CellFailed;
}

fn driveRow(ctx: *Ctx, in: *std.Io.Reader, out: *std.Io.Writer, row: WasmRow) ![]const u8 {
    return switch (row) {
        .script => |w| blk: {
            const text = try runCell(ctx, in, out, w.source, 0);
            if (!std.mem.eql(u8, text, w.expect)) return error.WrongResult;
            break :blk w.name;
        },
        .session => |session| blk: {
            try sessions.drive(in, out, session);
            break :blk session.name;
        },
        .snapshot => |label| label,
    };
}

fn wasmTime(ctx: *Ctx, in: *std.Io.Reader, name: []const u8) !void {
    const bytes = try in.takeDelimiter('\n') orelse return error.Closed;
    const ns = try std.fmt.parseInt(u64, bytes, 10);
    if (ns == 0) return error.MissingUsage;
    try ctx.out.print("wasm-exec {s} {d}ns\n", .{ name, ns });
}

fn sweep(ctx: *Ctx, engine: Engine) !void {
    assert(engine.file_args == null);
    assert(ctx.rounds > 0);
    const limits = [_]u32{ 4, 8, 16, 20, 24, 32, 64, 128 };
    const rows = sessions.rows ++ sessions.soak;
    try ctx.out.writeAll("case,heap_mib,round,status,cpu_ms,peak_mib\n");
    for (0..scripts.len + rows.len) |i| {
        const name = if (i < scripts.len) scripts[i].name else rows[i - scripts.len].name;
        for (0..ctx.rounds) |round| {
            for (0..limits.len) |slot| {
                const mib = limits[(slot + round) % limits.len];
                var buf: [16]u8 = undefined;
                const bytes = try std.fmt.bufPrint(&buf, "{d}", .{mib << 20});
                const argv = &.{ engine.path, "--memory-bytes", bytes };
                try ctx.out.print("{s},{d},{d},", .{ name, mib, round + 1 });
                if (i < scripts.len) {
                    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
                    defer scratch.deinit();
                    var inner = ctx.*;
                    inner.arena = scratch.allocator();
                    const w = scripts[i];
                    const got = runCells(&inner, argv, &.{w.source}) catch |err| switch (err) {
                        error.HeapLimit => {
                            try ctx.out.writeAll("oom,,\n");
                            continue;
                        },
                        else => return err,
                    };
                    if (!check(engine, name, got, w.expect)) return error.WrongResult;
                    if (got.rss_bytes == 0) return error.MissingPeakRss;
                    try ctx.out.print("ok,{d:.3},{d:.6}\n", .{
                        got.cpu_ms, got.rss_bytes / (1 << 20),
                    });
                } else {
                    const got = try sessions.run(ctx.io, argv, rows[i - scripts.len]);
                    try ctx.out.print("ok,{d:.3},{d:.6}\n", .{
                        got.cpu_ms, got.rss_bytes / (1 << 20),
                    });
                }
            }
        }
    }
}

const Snapshot = struct { size: u64, ms: f64 };

/// Compare the lowest competing median with zembed before rounding either value.
fn readmeRow(out: *std.Io.Writer, label: []const u8, values: []const f64, unit: []const u8) !void {
    assert(values.len >= 2);
    if (values[0] == 0) return error.MissingBaseline;
    const ratio = std.mem.min(f64, values[1..]) / values[0];
    try out.print("| {s}", .{label});
    for (values) |value| {
        assert(value >= 0);
        if (std.mem.eql(u8, unit, "bytes")) {
            try out.print(" | {d:.0} bytes", .{value});
        } else try out.print(" | {d:.2} {s}", .{ value, unit });
    }
    try out.print(" | {d:.2}× |\n", .{ratio});
}

fn readme(ctx: *Ctx, engines: []const Engine, snap: []const u8) !void {
    const ids = [_][]const u8{ "zembed", "djs", "ibex", "quickjs" };
    if (engines.len != ids.len) usage();
    var ordered: [ids.len]Engine = undefined;
    for (ids, &ordered) |id, *slot| {
        for (engines) |engine| {
            if (!std.mem.eql(u8, engine.id, id)) continue;
            slot.* = engine;
            break;
        } else usage();
    }
    const all = tracked ++ suite.extra;
    const walls = try ctx.arena.alloc(f64, ctx.rounds * engines.len);
    const rss = try ctx.arena.alloc(f64, walls.len);
    var times: [all.len][ids.len]f64 = undefined;
    var memory: [all.len][ids.len]f64 = undefined;
    for (&all, &times, &memory) |*w, *ms, *mib| {
        try sample(ctx, &ordered, w, walls, rss);
        for (0..ids.len) |i| {
            const from = i * ctx.rounds;
            ms[i] = median(walls[from..][0..ctx.rounds]);
            mib[i] = median(rss[from..][0..ctx.rounds]) / (1 << 20);
        }
    }
    const out = ctx.out;
    try out.writeAll("| Workload | zembed | djs | Ibex | QuickJS | Zembed vs best |\n" ++
        "| :--- | ---: | ---: | ---: | ---: | ---: |\n");
    const rows = [_][3][]const u8{
        .{ "cell-start", "Cell startup", "ms" },
        .{ "cpu-loop", "Numeric loop", "ms" },
        .{ "cpu-calls", "Function calls", "ms" },
        .{ "cpu-json", "JSON", "ms" },
        .{ "app-schema", "Schema validation", "ms" },
        .{ "app-generator", "Generators", "ms" },
        .{ "array-pipeline", "Array pipeline", "ms" },
        .{ "memory-map-churn", "Map churn", "ms" },
        .{ "memory-u8-16MiB", "16 MiB buffer", "ms" },
        .{ "cell-start", "Empty cell memory", "MiB" },
        .{ "memory-map-churn", "Map churn memory", "MiB" },
        .{ "memory-live-100000", "100,000 live objects", "MiB" },
    };
    for (rows) |row| {
        for (&all, 0..) |*w, j| {
            if (!std.mem.eql(u8, w.name, row[0])) continue;
            const mem = std.mem.eql(u8, row[2], "MiB");
            try readmeRow(out, row[1], if (mem) &memory[j] else &times[j], row[2]);
            break;
        } else return error.NoMatchingWorkload;
    }
    const z = try measureSnapZembed(ctx, snap);
    const d = try measureSnapDjs(ctx, ordered[1]);
    try out.writeAll("\n| Operation | zembed | djs | Zembed vs best |\n| :--- | ---: | ---: | ---: |\n");
    try readmeRow(out, "Snapshot size", &.{ @floatFromInt(z.size), @floatFromInt(d.size) }, "bytes");
    try readmeRow(out, "Restore and finish", &.{ z.ms, d.ms }, "ms");
}

fn compare(ctx: *Ctx, engines: []const Engine, filter: []const u8) !bool {
    const out = ctx.out;
    var matched = false;
    const walls = try ctx.arena.alloc(f64, ctx.rounds * engines.len);
    const rss = try ctx.arena.alloc(f64, walls.len);
    for (&scripts) |*w| {
        if (std.mem.indexOf(u8, w.name, filter) == null) continue;
        if (!matched) {
            try out.print("\nMedian of {d} runs, including startup and compile\n", .{ctx.rounds});
            try out.print("{s:<21}", .{"Workload"});
            for (engines) |engine| try out.print(" | {s:>18}", .{engine.id});
            try out.print("\n{s:<21}", .{""});
            for (engines) |_| try out.writeAll(" |        ms  RSS MiB");
            try out.writeByte('\n');
            matched = true;
        }
        try sample(ctx, engines, w, walls, rss);
        try out.print("{s:<21}", .{w.name});
        for (0..engines.len) |i| {
            const from = i * ctx.rounds;
            const ms = median(walls[from..][0..ctx.rounds]);
            const mib = median(rss[from..][0..ctx.rounds]) / (1 << 20);
            try out.print(" | {d:9.3} {d:8.2}", .{ ms, mib });
        }
        try out.writeByte('\n');
    }
    return matched;
}

const SessionResult = struct { matched: bool = false, regressed: bool = false };

fn compareSessions(
    ctx: *Ctx,
    path: []const u8,
    baseline: ?[]const u8,
    filter: []const u8,
) !SessionResult {
    assert(ctx.rounds <= 1000);
    assert(path.len > 0);
    const out = ctx.out;
    var result: SessionResult = .{};
    const paths = [_][]const u8{ path, baseline orelse "" };
    const count: u32 = if (baseline == null) 1 else 2;
    const cpu = try ctx.arena.alloc(f64, ctx.rounds * count);
    const rss = try ctx.arena.alloc(f64, cpu.len);
    const rows = if (std.mem.startsWith(u8, filter, "soak")) &sessions.soak else &sessions.rows;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row.name, filter) == null) continue;
        if (!result.matched) {
            try out.print("Code Mode: medians over {d} runs per build\n", .{ctx.rounds});
            try out.print("{s:<19} | cells |  CPU ms RSS MiB", .{"Session"});
            if (baseline != null) try out.writeAll(" | baseline ms  MiB");
            try out.writeByte('\n');
            result.matched = true;
        }
        // One noisy stretch on a shared runner can push a millisecond row past the bound, so a
        // flagged row measures again and regresses only when both measurements do.
        var slow = false;
        var large = false;
        for (0..2) |attempt| {
            try measureSession(ctx, &paths, count, row, cpu, rss);
            if (baseline == null) break;
            const ms = median(cpu[0..ctx.rounds]);
            const mib = median(rss[0..ctx.rounds]);
            const base_ms = median(cpu[ctx.rounds..]);
            const base_mib = median(rss[ctx.rounds..]);
            // Absolute floors protect sub-millisecond starts and page placement noise.
            slow = ms - base_ms > @max(0.25, base_ms * 0.2);
            large = mib - base_mib > @max(0.5, base_mib * 0.2);
            if (!slow and !large) break;
            if (attempt == 0) std.debug.print("{s}: past the bound, measuring again\n", .{row.name});
        }
        const ms = median(cpu[0..ctx.rounds]);
        const mib = median(rss[0..ctx.rounds]);
        try out.print("{s:<19} | {d:5} | {d:7.3} {d:7.2}", .{ row.name, row.cells, ms, mib });
        if (baseline != null) {
            const base_ms = median(cpu[ctx.rounds..]);
            const base_mib = median(rss[ctx.rounds..]);
            try out.print(" | {d:8.3} {d:7.2}", .{ base_ms, base_mib });
            if (slow) try out.writeAll(" CPU regression");
            if (large) try out.writeAll(" RSS regression");
            result.regressed = result.regressed or slow or large;
        }
        try out.writeByte('\n');
    }
    return result;
}

/// Run one session row on each build, alternating which goes first, into `cpu` and `rss`.
fn measureSession(
    ctx: *Ctx,
    paths: []const []const u8,
    count: u32,
    row: sessions.Row,
    cpu: []f64,
    rss: []f64,
) !void {
    assert(cpu.len == ctx.rounds * count);
    assert(rss.len == cpu.len);
    for (0..ctx.rounds) |round| {
        for (0..count) |slot| {
            const i = (round + slot) % count;
            const got = sessions.run(ctx.io, &.{paths[i]}, row) catch |err| {
                std.debug.print("{s}: {s}, round {d}\n", .{ row.name, paths[i], round + 1 });
                return err;
            };
            cpu[i * ctx.rounds + round] = got.cpu_ms;
            const peak = got.rss_bytes / (1 << 20);
            rss[i * ctx.rounds + round] = peak;
            if (ctx.samples) |csv| try csv.print("{s},{s},{d},{d},{d:.3},{d:.6},{d:.3}\n", .{
                row.name,    if (i == 0) "zembed" else "baseline", round + 1,
                row.cells,   got.cpu_ms,                           peak,
                got.wall_ms,
            });
        }
    }
}

/// Rotate first place. Release each sample's buffers before the next child inherits them.
fn sample(ctx: *Ctx, engines: []const Engine, w: *const Workload, walls: []f64, rss: []f64) !void {
    assert(walls.len == ctx.rounds * engines.len);
    assert(rss.len == walls.len);
    for (0..ctx.rounds) |round| {
        for (0..engines.len) |slot| {
            const i = (slot + round) % engines.len;
            const engine = engines[i];
            var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer scratch.deinit();
            var inner = ctx.*;
            inner.arena = scratch.allocator();
            const got = try runScratch(&inner, engine, &.{w.source});
            if (!check(engine, w.name, got, w.expect)) return error.WrongResult;
            if (got.rss_bytes == 0) return error.MissingPeakRss;
            if (ctx.samples) |csv| try csv.print("{s},{s},{d},1,{d:.3},{d:.6},{d:.6}\n", .{
                w.name, engine.id, round + 1, got.cpu_ms, got.rss_bytes / (1 << 20), got.wall_ms,
            });
            walls[i * ctx.rounds + round] = got.wall_ms;
            rss[i * ctx.rounds + round] = got.rss_bytes;
        }
    }
}

/// `warm-cell`: a later empty cell in a process that already ran one.
fn measureWarm(ctx: *Ctx, engine: Engine) !void {
    assert(engine.file_args == null);
    const sources = try ctx.arena.alloc([]const u8, warm_cells);
    @memset(sources, empty_cell);
    const got = try runEngine(ctx, engine, sources);
    if (!got.ok or got.cell_ms.len != warm_cells) return error.WarmCellFailed;
    for (got.texts) |text| if (!std.mem.eql(u8, text, startup.expect)) return error.WrongResult;
    const later = try ctx.arena.dupe(f64, got.cell_ms[1..]);
    try ctx.out.print("{s}: warm-cell {d:.3}ms\n", .{ engine.id, median(later) });
}

/// `tool-call`: one awaited nested call, from the cell's request to the host through its
/// settlement, averaged over `tool_calls` calls in a row.
fn measureTools(ctx: *Ctx, engine: Engine) !void {
    assert(engine.file_args == null);
    const each = try ctx.arena.alloc(f64, ctx.rounds);
    const want = std.fmt.comptimePrint("{d}", .{tool_calls * (tool_calls - 1) / 2});
    for (each) |*e| {
        const got = try runEngine(ctx, engine, &.{tool_cell});
        if (!check(engine, "tool-call", got, want)) return error.WrongResult;
        e.* = got.cell_ms[0] / tool_calls;
    }
    try ctx.out.print("{s}: tool-call {d:.4}ms\n", .{ engine.id, median(each) });
}

/// One metric per workload, and `work-rss` from `rss_workload`.
fn measureWorkloads(ctx: *Ctx, engine: Engine) !void {
    const walls = try ctx.arena.alloc(f64, ctx.rounds);
    const rss = try ctx.arena.alloc(f64, ctx.rounds);
    for (&tracked) |*w| {
        try sample(ctx, &.{engine}, w, walls, rss);
        try ctx.out.print("{s}: {s} {d:.3}ms\n", .{ engine.id, w.name, median(walls) });
        if (std.mem.eql(u8, w.name, startup.name)) {
            try ctx.out.print("{s}: idle-rss {d:.0}B\n", .{ engine.id, median(rss) });
        } else if (std.mem.eql(u8, w.name, rss_workload)) {
            try ctx.out.print("{s}: work-rss {d:.0}B\n", .{ engine.id, median(rss) });
        }
    }
}

/// `snapshot-size` and `thaw` on zembed: `cell-snap write`, then spawn to exit of `cell-snap
/// resume`, which thaws the cell, settles its call, and runs it to its end.
fn measureSnapZembed(ctx: *Ctx, snap: []const u8) !Snapshot {
    const source = try writeScratch(ctx, "snap.js", snap_cell);
    const image = try std.fs.path.join(ctx.arena, &.{ ctx.dir, "zembed.snapshot" });
    const walls = try ctx.arena.alloc(f64, ctx.rounds);
    for (walls, 1..) |*w, round| {
        const pair = try snapshotRound(ctx, snap, source, image);
        w.* = pair.thaw.wall_ms;
        if (ctx.samples) |csv| try snapshotSamples(csv, "zembed", round, pair.write, pair.thaw);
    }
    return .{ .size = try fileSize(ctx, image), .ms = median(walls) };
}

const SnapshotRound = struct { write: Plain, thaw: Plain };

fn snapshotRound(
    ctx: *Ctx,
    snap: []const u8,
    source: []const u8,
    image: []const u8,
) !SnapshotRound {
    const wrote = try runArgv(ctx, &.{ snap, "write", source, image });
    if (!wrote.ok) return error.SnapshotFailed;
    const got = try runArgv(ctx, &.{ snap, "resume", image });
    const text = reportText(ctx.arena, got.stdout) orelse "";
    if (!got.ok or !std.mem.eql(u8, text, snap_text)) {
        std.debug.print("cell-metrics: zembed: thaw printed {s}\n", .{got.stdout});
        return error.WrongResult;
    }
    return .{ .write = wrote, .thaw = got };
}

/// `snapshot-size` and `thaw` on djs: `djs run --snapshot-after 1`, then spawn to exit of
/// `djs resume` with the same answers.
fn measureSnapDjs(ctx: *Ctx, engine: Engine) !Snapshot {
    assert(std.mem.eql(u8, engine.id, "djs"));
    const source = try writeScratch(ctx, "snap-djs.js", file_prelude ++ snap_cell);
    const answers = try writeScratch(ctx, "answers.json", djs_answers);
    const image = try std.fs.path.join(ctx.arena, &.{ ctx.dir, "djs.snapshot" });
    const argv = [_][]const u8{
        engine.path, "run", "--body", "--tools", answers, "--snapshot-after", "1", image, source,
    };
    const walls = try ctx.arena.alloc(f64, ctx.rounds);
    for (walls, 1..) |*w, round| {
        const wrote = try runArgv(ctx, &argv);
        if (!wrote.ok) return error.SnapshotFailed;
        const got = try runArgv(ctx, &.{ engine.path, "resume", "--tools", answers, image });
        const text = std.mem.trim(u8, got.stdout, " \r\n");
        if (!got.ok or !std.mem.eql(u8, text, snap_text)) {
            std.debug.print("cell-metrics: djs: resume printed {s}\n", .{got.stdout});
            return error.WrongResult;
        }
        w.* = got.wall_ms;
        if (ctx.samples) |csv| try snapshotSamples(csv, engine.id, round, wrote, got);
    }
    return .{ .size = try fileSize(ctx, image), .ms = median(walls) };
}

fn snapshotSamples(
    csv: *std.Io.Writer,
    id: []const u8,
    round: u64,
    write: Plain,
    thaw: Plain,
) !void {
    assert(write.ok);
    assert(thaw.ok);
    for ([_][]const u8{ "write", "thaw" }, [_]Plain{ write, thaw }) |action, got| {
        try csv.print("snapshot-{s},{s},{d},1,{d:.3},{d:.6},{d:.6}\n", .{
            action, id, round, got.cpu_ms, got.rss_bytes / (1 << 20), got.wall_ms,
        });
    }
}

/// Whether a run printed `want` from its one cell, printing why not.
fn check(engine: Engine, metric: []const u8, got: Outcome, want: []const u8) bool {
    if (got.ok and got.texts.len == 1 and std.mem.eql(u8, got.texts[0], want)) return true;
    failed(engine, metric, got);
    if (got.texts.len == 1) std.debug.print("  want {s}\n  got  {s}\n", .{ want, got.texts[0] });
    return false;
}

fn failed(engine: Engine, metric: []const u8, got: Outcome) void {
    std.debug.print("cell-metrics: {s}: {s} failed (ok {}, {d} outputs)\n", .{
        engine.id, metric, got.ok, got.texts.len,
    });
}

/// Runs `sources` as cells, all in one process for a cell-process engine, or one file after the
/// engine's `file_args`.
fn runEngine(ctx: *Ctx, engine: Engine, sources: []const []const u8) !Outcome {
    // A forked child starts with the parent's resident pages, so each run's buffers live in a
    // scratch arena unmapped after it, and only its texts and times outlive it.
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var inner = ctx.*;
    inner.arena = scratch.allocator();
    const got = try runScratch(&inner, engine, sources);
    if (!got.ok) return error.CellFailed;
    const texts = try ctx.arena.alloc([]const u8, got.texts.len);
    for (texts, got.texts) |*t, g| t.* = try ctx.arena.dupe(u8, g);
    var kept = got;
    kept.texts = texts;
    kept.cell_ms = try ctx.arena.dupe(f64, got.cell_ms);
    return kept;
}

fn runScratch(ctx: *Ctx, engine: Engine, sources: []const []const u8) !Outcome {
    const file_args = engine.file_args orelse return runCells(ctx, &.{engine.path}, sources);
    assert(sources.len == 1);
    const text = try std.mem.concat(ctx.arena, u8, &.{ file_prelude, sources[0] });
    const file = try writeScratch(ctx, "cell.js", text);
    const parts = [_][]const []const u8{ &.{engine.path}, file_args, &.{file} };
    const argv = try std.mem.concat(ctx.arena, []const u8, &parts);
    const got = try runArgv(ctx, argv);
    const texts = try ctx.arena.alloc([]const u8, 1);
    texts[0] = std.mem.trim(u8, got.stdout, " \r\n");
    return .{
        .ok = got.ok,
        .cpu_ms = got.cpu_ms,
        .wall_ms = got.wall_ms,
        .rss_bytes = got.rss_bytes,
        .texts = texts,
        .cell_ms = &.{},
    };
}

const Plain = struct { ok: bool, cpu_ms: f64, wall_ms: f64, rss_bytes: f64, stdout: []const u8 };

/// Runs `argv` to its end and returns what it wrote to stdout.
fn runArgv(ctx: *Ctx, argv: []const []const u8) !Plain {
    assert(argv.len > 0);
    assert(argv[0].len > 0);
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var got = try runArgvIn(scratch.allocator(), ctx.io, argv);
    got.stdout = try ctx.arena.dupe(u8, got.stdout);
    return got;
}

fn runArgvIn(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) !Plain {
    const spawn_ns = nowNs(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    var buffer: [16 * 1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const stdout = try reader.interface.allocRemaining(arena, .limited(16 << 20));
    const term = try child.wait(io);
    const wall = nowNs(io) - spawn_ns;
    const rss = child.resource_usage_statistics.getMaxRss() orelse 0;
    return .{
        .ok = term == .exited and term.exited == 0,
        .cpu_ms = try sessions.cpuMs(child),
        .wall_ms = @as(f64, @floatFromInt(wall)) / 1e6,
        .rss_bytes = @floatFromInt(rss),
        .stdout = stdout,
    };
}

/// Runs each source as a cell in one cell process, settling every nested call with its
/// input, then closes stdin and waits for the exit.
fn runCells(ctx: *Ctx, argv: []const []const u8, sources: []const []const u8) !Outcome {
    assert(sources.len > 0);
    const spawn_ns = nowNs(ctx.io);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    const in_buf = try ctx.arena.alloc(u8, 1 << 20);
    var out_buf: [64 * 1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, in_buf);
    var writer = child.stdin.?.writerStreaming(ctx.io, &out_buf);
    const texts = try ctx.arena.alloc([]const u8, sources.len);
    const cell_ms = try ctx.arena.alloc(f64, sources.len);
    var heap_limit = false;
    var ok = true;
    for (sources, texts, cell_ms, 0..) |source, *text, *ms, n| {
        const start_ns = nowNs(ctx.io);
        text.* = runCell(ctx, &reader.interface, &writer.interface, source, n) catch |err| blk: {
            heap_limit = err == error.HeapLimit;
            if (!heap_limit) std.debug.print("cell-metrics: {s}: {s}\n", .{
                argv[0], @errorName(err),
            });
            ok = false;
            break :blk "";
        };
        ms.* = @as(f64, @floatFromInt(nowNs(ctx.io) - start_ns)) / 1e6;
        if (!ok) break;
    }
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    const term = try child.wait(ctx.io);
    if (heap_limit and term == .exited and term.exited == 0) return error.HeapLimit;
    const wall = nowNs(ctx.io) - spawn_ns;
    const rss = child.resource_usage_statistics.getMaxRss() orelse 0;
    return .{
        .ok = ok and term == .exited and term.exited == 0,
        .cpu_ms = try sessions.cpuMs(child),
        .wall_ms = @as(f64, @floatFromInt(wall)) / 1e6,
        .rss_bytes = @floatFromInt(rss),
        .texts = texts,
        .cell_ms = cell_ms,
    };
}

/// Sends one cell and its settlements until a final reply, and returns the text it printed.
fn runCell(
    ctx: *Ctx,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    source: []const u8,
    n: u64,
) ![]const u8 {
    try w.print("{{\"id\":\"c{d}\",\"source\":{f}}}\n", .{ n, std.json.fmt(source, .{}) });
    try w.flush();
    var guard: u32 = 0;
    while (guard <= tool_calls + 1) : (guard += 1) {
        const line = try r.takeDelimiter('\n') orelse return error.Closed;
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, line, .{});
        const status = reply.object.get("status").?.integer;
        const report = reply.object.get("report") orelse return error.NoReport;
        if (status == 1) return outputText(ctx.arena, report);
        if (status == 2) {
            const message = (report.object.get("error") orelse return error.CellFailed).string;
            const reason = std.mem.sliceTo(message, '\n');
            if (std.mem.eql(u8, reason, "out of memory") or
                std.mem.eql(u8, reason, "InternalError: out of memory")) return error.HeapLimit;
        }
        if (status != 0) return error.CellFailed;
        const calls = (report.object.get("calls") orelse return error.Stuck).array.items;
        if (calls.len == 0) return error.Stuck;
        for (calls) |call| try w.print(
            "{{\"id\":\"c{d}\",\"call\":{d},\"value\":{s},\"failed\":false}}\n",
            .{ n, call.object.get("id").?.integer, call.object.get("input").?.string },
        );
        try w.flush();
        // Each settlement answers with one reply, and only the last can be final.
        var k: u32 = 1;
        while (k < calls.len) : (k += 1) _ = try r.takeDelimiter('\n') orelse return error.Closed;
    }
    return error.Stuck;
}

/// The cell's printed texts, joined by newlines.
fn outputText(arena: std.mem.Allocator, report: std.json.Value) ![]const u8 {
    const output = (report.object.get("output") orelse return "").array.items;
    var out: std.Io.Writer.Allocating = .init(arena);
    for (output, 0..) |item, k| {
        if (k > 0) try out.writer.writeByte('\n');
        const text = item.object.get("text") orelse continue;
        try out.writer.writeAll(text.string);
    }
    return out.written();
}

/// The text of the report line `cell-snap resume` prints.
fn reportText(arena: std.mem.Allocator, stdout: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, stdout, " \r\n");
    const report = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return null;
    return outputText(arena, report) catch null;
}

fn writeScratch(ctx: *Ctx, name: []const u8, data: []const u8) ![]const u8 {
    const path = try std.fs.path.join(ctx.arena, &.{ ctx.dir, name });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
    return path;
}

fn fileSize(ctx: *Ctx, path: []const u8) !u64 {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    return file.length(ctx.io);
}

/// The bytes of a file after gzip at level 9, as the harness metrics count `wasm-size`.
fn gzipBytes(ctx: *Ctx, path: []const u8) !u64 {
    const data = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20));
    var sink_buffer: [64 * 1024]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buffer);
    const window = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
    var compress = try std.compress.flate.Compress.init(&sink.writer, window, .gzip, .level_9);
    try compress.writer.writeAll(data);
    try compress.finish();
    try sink.writer.flush();
    return sink.fullCount();
}

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

/// The median of `values`, which it sorts.
fn median(values: []f64) f64 {
    assert(values.len > 0);
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    const mid = values.len / 2;
    if (values.len % 2 == 0) return (values[mid - 1] + values[mid]) / 2;
    return values[mid];
}
