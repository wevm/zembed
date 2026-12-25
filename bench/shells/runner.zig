//! `zig build bench-shells` compares sandboxed shells on the workloads in `cases.txt`. Each
//! sample starts a fresh process, which runs one script and exits. The runner times it from
//! spawn to exit and reads its CPU and peak RSS from `wait4`. A result counts only when its
//! stdout and status match the bash 5.3 result in `expected.txt`.
//!
//! bench-shells --zembed HOST [--bash PATH] [--dash PATH] [--psh PATH] [--node PATH]
//!   [--bun PATH] [--host-mjs PATH] [--psh-checkout DIR] [--rounds N] [--filter TEXT]
//!   [--samples CSV] [--scratch DIR] [--record]
//!
//! Native rows run `PATH SCRIPT` in a fresh copy of the fixture, except Zembed, whose host
//! seeds a runtime from the fixture. `--node` and `--bun` add Zembed's TypeScript SDK,
//! just-bash and psh's Wasm module through `host.mjs`. `--record` runs bash twice per case,
//! requires equal results, and rewrites `expected.txt`.
//!
//! `--metrics` runs only Zembed's native host on the cases marked `metric` and writes metric
//! lines for Uphill's shells category to `$UPHILL_METRICS`, or stdout without it.
const std = @import("std");
const assert = std.debug.assert;
const fixture = @import("fixture.zig");

const cases_text = @embedFile("cases.txt");
const expected_text = @embedFile("expected.txt");
const max_cases = 256;
const max_engines = 16;
const max_output = 64 << 20;
/// A run that takes longer stops with SIGKILL and counts as failed.
const timeout_ns: u64 = 60 * std.time.ns_per_s;

const Case = struct {
    name: []const u8,
    title: []const u8 = "",
    group: []const u8 = "",
    from: []const u8 = "",
    repo: bool = false,
    runs: u32 = 1,
    metric: bool = false,
    posix: bool = false,
    script: []const u8,
};

/// How a row runs a script: `argv` before the script for native shells, or a host program.
const Engine = struct {
    shell: []const u8,
    host: []const u8,
    argv: []const []const u8,
    /// A host seeds its own runtime and writes a report. A native shell runs in a copy.
    hosted: bool,
};

const Expected = struct { status: u8, digest: [64]u8, bytes: u64 };

const Sample = struct {
    ok: bool,
    timed_out: bool,
    status: u8,
    wall_ms: f64,
    cpu_ms: f64,
    rss_kib: f64,
    /// The first run's creation and script, and the median of later runs, for hosts.
    create_ms: f64 = 0,
    exec_ms: f64 = 0,
    warm_ms: f64 = 0,
};

const Ctx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    scratch: []const u8,
    env: *std.process.Environ.Map,
    expected: std.StringHashMapUnmanaged(Expected) = .empty,
};

const Options = struct {
    engines: std.ArrayList(Engine) = .empty,
    rounds: u32 = 1,
    filter: []const u8 = "",
    samples: ?[]const u8 = null,
    scratch: []const u8 = "/tmp/zembed-shells",
    record: ?[]const u8 = null,
    metrics: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const options = try parseArgs(arena, try init.minimal.args.toSlice(arena));
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", init.environ_map.get("PATH") orelse "/usr/bin:/bin");
    try env.put("LC_ALL", "C");
    try env.put("TZ", "UTC");
    try env.put("HOME", try std.fs.path.join(arena, &.{ options.scratch, "home" }));
    for ([_][]const u8{ "ZEMBED_BENCH_PSH", "ZEMBED_BENCH_TS" }) |name| {
        if (init.environ_map.get(name)) |dir| try env.put(name, dir);
    }
    var ctx: Ctx = .{
        .io = init.io,
        .gpa = init.gpa,
        .arena = arena,
        .scratch = options.scratch,
        .env = &env,
    };
    const cases = try parseCases(arena, cases_text);
    try parseExpected(&ctx, expected_text);
    try prepare(&ctx);
    if (options.record) |bash| return record(&ctx, cases, bash);
    if (options.metrics) return metrics(&ctx, init.environ_map, cases, options);
    try compare(&ctx, cases, options);
}

fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) !Options {
    var o: Options = .{};
    var psh_checkout: ?[]const u8 = null;
    var hosts: std.ArrayList([2][]const u8) = .empty;
    var host_mjs: []const u8 = "bench/shells/host.mjs";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (std.mem.eql(u8, flag, "--metrics")) {
            o.metrics = true;
            continue;
        }
        if (i + 1 == args.len) return usage();
        i += 1;
        const value = args[i];
        if (std.mem.eql(u8, flag, "--rounds")) {
            o.rounds = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--filter")) {
            o.filter = value;
        } else if (std.mem.eql(u8, flag, "--samples")) {
            o.samples = value;
        } else if (std.mem.eql(u8, flag, "--scratch")) {
            o.scratch = value;
        } else if (std.mem.eql(u8, flag, "--record")) {
            o.record = value;
        } else if (std.mem.eql(u8, flag, "--host-mjs")) {
            host_mjs = value;
        } else if (std.mem.eql(u8, flag, "--psh-checkout")) {
            psh_checkout = value;
        } else if (std.mem.eql(u8, flag, "--zembed")) {
            try o.engines.append(arena, try engineOf(arena, "zembed", "native", &.{value}, true));
        } else if (std.mem.eql(u8, flag, "--node") or std.mem.eql(u8, flag, "--bun")) {
            try hosts.append(arena, .{ flag[2..], value });
        } else if (native(flag)) |shell| {
            try o.engines.append(arena, try engineOf(arena, shell, "native", &.{value}, false));
        } else return usage();
    }
    for (hosts.items) |h| try jsEngines(arena, &o, h, host_mjs, psh_checkout != null);
    if (o.rounds == 0 or o.rounds > 1000 or o.engines.items.len > max_engines) return usage();
    assert(o.engines.items.len <= max_engines);
    return o;
}

fn native(flag: []const u8) ?[]const u8 {
    assert(flag.len > 0);
    for ([_][]const u8{ "bash", "dash", "psh" }) |shell| {
        if (flag.len == shell.len + 2 and std.mem.eql(u8, flag[2..], shell)) return shell;
    }
    return null;
}

/// Zembed's TypeScript SDK, just-bash and, with a psh checkout, psh's Wasm module on one host.
fn jsEngines(
    arena: std.mem.Allocator,
    o: *Options,
    h: [2][]const u8,
    mjs: []const u8,
    psh: bool,
) !void {
    assert(h[0].len > 0);
    assert(mjs.len > 0);
    for ([_][]const u8{ "zembed", "just-bash", "psh" }) |shell| {
        if (std.mem.eql(u8, shell, "psh") and !psh) continue;
        const argv: []const []const u8 = if (std.mem.eql(u8, h[0], "node"))
            &.{ h[1], "--no-warnings", mjs, shell }
        else
            &.{ h[1], mjs, shell };
        try o.engines.append(arena, try engineOf(arena, shell, h[0], argv, true));
    }
}

/// An engine whose argv the arena owns, since callers pass temporary slices.
fn engineOf(
    arena: std.mem.Allocator,
    shell: []const u8,
    host: []const u8,
    argv: []const []const u8,
    hosted: bool,
) !Engine {
    assert(argv.len > 0);
    assert(shell.len > 0);
    const owned = try arena.dupe([]const u8, argv);
    return .{ .shell = shell, .host = host, .argv = owned, .hosted = hosted };
}

fn usage() error{Usage} {
    std.debug.print("usage: bench-shells --zembed HOST [--bash PATH] [--dash PATH] [--psh PATH] " ++
        "[--node PATH] [--bun PATH] [--psh-checkout DIR] [--rounds N] [--filter TEXT] " ++
        "[--samples CSV] [--scratch DIR] [--record BASH] [--metrics]\n", .{});
    return error.Usage;
}

fn parseCases(arena: std.mem.Allocator, text: []const u8) ![]const Case {
    var cases: std.ArrayList(Case) = .empty;
    var blocks = std.mem.splitSequence(u8, text, "## case: ");
    _ = blocks.next();
    while (blocks.next()) |block| {
        var lines = std.mem.splitScalar(u8, block, '\n');
        var case: Case = .{ .name = lines.first(), .script = "" };
        var repeat: u32 = 1;
        while (lines.peek()) |line| {
            if (!std.mem.startsWith(u8, line, "## ")) break;
            _ = lines.next();
            const colon = std.mem.indexOf(u8, line, ": ") orelse return error.BadCase;
            const key = line[3..colon];
            const value = line[colon + 2 ..];
            if (std.mem.eql(u8, key, "title")) case.title = value;
            if (std.mem.eql(u8, key, "group")) case.group = value;
            if (std.mem.eql(u8, key, "from")) case.from = value;
            if (std.mem.eql(u8, key, "fixture")) case.repo = std.mem.eql(u8, value, "repo");
            if (std.mem.eql(u8, key, "runs")) case.runs = try std.fmt.parseInt(u32, value, 10);
            if (std.mem.eql(u8, key, "repeat")) repeat = try std.fmt.parseInt(u32, value, 10);
            if (std.mem.eql(u8, key, "metric")) case.metric = true;
            if (std.mem.eql(u8, key, "posix")) case.posix = true;
        }
        const body = std.mem.trimEnd(u8, lines.rest(), "\n");
        case.script = try script(arena, body, repeat);
        if (case.title.len == 0 or case.group.len == 0 or case.runs == 0) return error.BadCase;
        try cases.append(arena, case);
    }
    if (cases.items.len == 0 or cases.items.len > max_cases) return error.BadCase;
    assert(cases.items.len <= max_cases);
    return cases.items;
}

/// The script's bytes: `body` written `repeat` times on one line, and a final newline.
fn script(arena: std.mem.Allocator, body: []const u8, repeat: u32) ![]const u8 {
    assert(repeat > 0);
    assert(body.len > 0);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (0..repeat) |_| try out.writer.writeAll(body);
    try out.writer.writeByte('\n');
    return out.written();
}

fn parseExpected(ctx: *Ctx, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next() orelse return error.BadExpected;
        const status = try std.fmt.parseInt(u8, fields.next() orelse return error.BadExpected, 10);
        const bytes = try std.fmt.parseInt(u64, fields.next() orelse return error.BadExpected, 10);
        const digest = fields.next() orelse return error.BadExpected;
        if (digest.len != 64) return error.BadExpected;
        const want: Expected = .{ .status = status, .bytes = bytes, .digest = digest[0..64].* };
        try ctx.expected.put(ctx.arena, name, want);
    }
    assert(ctx.expected.count() <= max_cases);
}

/// Writes the fixture and the scripts below the scratch directory.
fn prepare(ctx: *Ctx) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(ctx.io, ctx.scratch) catch {};
    for ([_][]const u8{ "fixture", "home", "scripts", "out", "run", "empty" }) |sub| {
        try cwd.createDirPath(ctx.io, try std.fs.path.join(ctx.arena, &.{ ctx.scratch, sub }));
    }
    try fixture.write(ctx.io, ctx.gpa, try path(ctx, "fixture"));
    assert(ctx.scratch.len > 0);
}

fn path(ctx: *Ctx, sub: []const u8) ![]const u8 {
    assert(sub.len > 0);
    return std.fs.path.join(ctx.arena, &.{ ctx.scratch, sub });
}

fn scriptPath(ctx: *Ctx, case: Case) ![]const u8 {
    const file = try std.fs.path.join(ctx.arena, &.{ ctx.scratch, "scripts", case.name });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = file, .data = case.script });
    assert(case.script.len > 0);
    return file;
}

/// Replaces `dst` with a copy of the fixture, or with an empty directory.
fn freshDir(ctx: *Ctx, repo: bool) ![]const u8 {
    const dst = try path(ctx, "run/work");
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(ctx.io, dst) catch {};
    try cwd.createDirPath(ctx.io, dst);
    if (!repo) return dst;
    var src = try cwd.openDir(ctx.io, try path(ctx, "fixture"), .{ .iterate = true });
    defer src.close(ctx.io);
    var out = try cwd.openDir(ctx.io, dst, .{});
    defer out.close(ctx.io);
    var walker = try src.walk(ctx.gpa);
    defer walker.deinit();
    var count: u32 = 0;
    while (try walker.next(ctx.io)) |entry| : (count += 1) {
        switch (entry.kind) {
            .directory => try out.createDirPath(ctx.io, entry.path),
            .file => try src.copyFile(entry.path, out, entry.path, ctx.io, .{}),
            else => return error.UnexpectedFile,
        }
    }
    assert(count > 0);
    return dst;
}

const Watch = struct {
    io: std.Io,
    pid: std.posix.pid_t,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),

    fn run(w: *Watch) void {
        var waited: u64 = 0;
        while (waited < timeout_ns) : (waited += 50 * std.time.ns_per_ms) {
            if (w.done.load(.acquire)) return;
            w.io.sleep(.fromMilliseconds(50), .awake) catch return;
        }
        if (w.done.load(.acquire)) return;
        w.fired.store(true, .release);
        std.posix.kill(w.pid, .KILL) catch {};
    }
};

/// Runs `case` once on `engine` from spawn to exit and checks its result.
fn sample(ctx: *Ctx, case: Case, engine: Engine, label: []const u8) !Sample {
    const f = try spawnCase(ctx, case, engine);
    defer if (f.stdout.len > 0) ctx.gpa.free(f.stdout);
    return finish(ctx, case, engine, label, f);
}

/// Runs `case` once on `engine`. The caller frees the returned stdout with `ctx.gpa`.
fn spawnCase(ctx: *Ctx, case: Case, engine: Engine) !Finished {
    const script_file = try scriptPath(ctx, case);
    const report = try path(ctx, "report");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, engine.argv);
    const cwd = if (engine.hosted) blk: {
        const files = if (case.repo) try path(ctx, "fixture") else "-";
        try argv.appendSlice(ctx.arena, &.{ files, script_file, report });
        if (case.runs > 1) try argv.append(ctx.arena, try ctx.arena.print("{d}", .{case.runs}));
        break :blk try std.process.currentPathAlloc(ctx.io, ctx.arena);
    } else blk: {
        // A file, since one argument holds at most 128 KiB on Linux.
        try argv.append(ctx.arena, script_file);
        break :blk try freshDir(ctx, case.repo);
    };
    const start = now(ctx.io);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = ctx.env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    var watch: Watch = .{ .io = ctx.io, .pid = child.id.? };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, &buffer);
    const stdout = reader.interface.allocRemaining(ctx.gpa, .limited(max_output)) catch "";
    const term = try child.wait(ctx.io);
    const wall = now(ctx.io) - start;
    watch.done.store(true, .release);
    thread.join();
    assert(argv.items.len > engine.argv.len);
    return .{
        .term = term,
        .stdout = stdout,
        .wall = wall,
        .child = child,
        .timed_out = watch.fired.load(.acquire),
        .report = if (engine.hosted) report else null,
    };
}

const Finished = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    wall: u64,
    child: std.process.Child,
    timed_out: bool,
    report: ?[]const u8,
};

fn finish(ctx: *Ctx, case: Case, engine: Engine, label: []const u8, f: Finished) !Sample {
    const status: ?u8 = switch (f.term) {
        .exited => |code| code,
        else => null,
    };
    const ru = f.child.resource_usage_statistics.rusage;
    const cpu_us = if (ru) |r|
        (r.utime.sec + r.stime.sec) * 1000000 + r.utime.usec + r.stime.usec
    else
        0;
    const rss = f.child.resource_usage_statistics.getMaxRss() orelse 0;
    const want = ctx.expected.get(case.name);
    var digest: [64]u8 = undefined;
    hex(f.stdout, &digest);
    const ok = !f.timed_out and status != null and want != null and want.?.status == status.? and
        want.?.bytes == f.stdout.len and std.mem.eql(u8, &want.?.digest, &digest);
    if (!ok) try keepOutput(ctx, case, engine, label, f.stdout);
    var s: Sample = .{
        .ok = ok,
        .timed_out = f.timed_out,
        .status = status orelse 255,
        .wall_ms = ms(f.wall),
        .cpu_ms = @as(f64, @floatFromInt(cpu_us)) / 1000,
        .rss_kib = @as(f64, @floatFromInt(rss)) / 1024,
    };
    if (f.report) |file| if (ok) try readReport(ctx, file, &s);
    if (!engine.hosted) s.exec_ms = s.wall_ms;
    assert(s.wall_ms >= 0);
    return s;
}

fn keepOutput(ctx: *Ctx, case: Case, engine: Engine, label: []const u8, stdout: []const u8) !void {
    assert(label.len > 0);
    const name = try ctx.arena.print("out/{s}.{s}.{s}", .{ case.name, engine.shell, label });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try path(ctx, name), .data = stdout });
}

/// Reads a host's report: creation and script nanoseconds, one line per run.
fn readReport(ctx: *Ctx, file: []const u8, s: *Sample) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.arena, .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var later: std.ArrayList(f64) = .empty;
    var first = true;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const create = ms(try std.fmt.parseInt(u64, fields.next() orelse "", 10));
        const exec = ms(try std.fmt.parseInt(u64, fields.next() orelse "", 10));
        if (first) {
            s.create_ms = create;
            s.exec_ms = exec;
        } else try later.append(ctx.arena, create + exec);
        first = false;
    }
    if (first) return error.BadReport;
    if (later.items.len > 0) s.warm_ms = median(later.items);
    assert(s.exec_ms >= 0);
}

fn hex(data: []const u8, out: *[64]u8) void {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
    const chars = "0123456789abcdef";
    for (sum, 0..) |b, i| {
        out[2 * i] = chars[b >> 4];
        out[2 * i + 1] = chars[b & 15];
    }
    assert(out.len == 64);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn now(io: std.Io) u64 {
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

/// Runs each case twice on bash, requires equal results, and rewrites `expected.txt`.
fn record(ctx: *Ctx, cases: []const Case, bash: []const u8) !void {
    const engine = try engineOf(ctx.arena, "bash", "native", &.{bash}, false);
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    try out.writer.writeAll("# bash 5.3's result per case: name, status, stdout bytes, sha256.\n");
    try out.writer.writeAll("# `zig build bench-shells -- --record BASH` rewrites this file.\n");
    for (cases) |case| {
        var results: [2]Finished = undefined;
        for (&results) |*r| r.* = try spawnCase(ctx, case, engine);
        defer for (results) |r| if (r.stdout.len > 0) ctx.gpa.free(r.stdout);
        const status = switch (results[0].term) {
            .exited => |code| code,
            else => return error.BashFailed,
        };
        const stable = std.meta.eql(results[0].term, results[1].term) and
            std.mem.eql(u8, results[0].stdout, results[1].stdout);
        if (!stable or results[0].timed_out) {
            std.debug.print("bench-shells: bash differs between two runs of {s}\n", .{case.name});
            return error.Unstable;
        }
        var digest: [64]u8 = undefined;
        hex(results[0].stdout, &digest);
        const stdout = results[0].stdout;
        try out.writer.print("{s} {d} {d} {s}\n", .{ case.name, status, stdout.len, &digest });
        const name = try path(ctx, try ctx.arena.print("out/{s}.expected", .{case.name}));
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = name, .data = stdout });
    }
    const file = "bench/shells/expected.txt";
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = file, .data = out.written() });
    assert(cases.len > 0);
}

fn selected(case: Case, filter: []const u8) bool {
    assert(case.name.len > 0);
    return filter.len == 0 or std.mem.indexOf(u8, case.name, filter) != null or
        std.mem.eql(u8, case.group, filter);
}

/// Runs every selected case on every engine for `rounds` rounds, rotating the first engine.
fn compare(ctx: *Ctx, cases: []const Case, o: Options) !void {
    const engines = o.engines.items;
    if (engines.len == 0) return usage();
    var csv: std.Io.Writer.Allocating = .init(ctx.arena);
    const header = "case,shell,host,round,ok,status,wall_ms,cpu_ms,rss_kib," ++
        "create_ms,exec_ms,warm_ms\n";
    var exec = try ctx.arena.alloc(std.ArrayList(f64), cases.len * engines.len);
    var failed = try ctx.arena.alloc(u32, cases.len * engines.len);
    for (exec, failed) |*e, *f| {
        e.* = .empty;
        f.* = 0;
    }
    for (0..o.rounds) |round| {
        for (cases, 0..) |case, c| {
            if (!selected(case, o.filter)) continue;
            for (0..engines.len) |k| {
                const e = (k + round + c) % engines.len;
                const engine = engines[e];
                // A shell that failed a case once is not timed on it again.
                if (failed[c * engines.len + e] > 0) continue;
                // dash runs only POSIX scripts, and a process per script has no warm start.
                if (std.mem.eql(u8, engine.shell, "dash") and !case.posix) continue;
                if (!engine.hosted and case.runs > 1) continue;
                const s = try sample(ctx, case, engine, engine.host);
                try row(&csv.writer, case, engine, round, s);
                const slot = c * engines.len + e;
                if (s.ok) try exec[slot].append(ctx.arena, s.exec_ms) else failed[slot] += 1;
            }
            std.debug.print("bench-shells: round {d} {s}\n", .{ round + 1, case.name });
        }
    }
    if (o.samples) |file| try appendCsv(ctx, file, header, csv.written());
    try summary(ctx, cases, engines, exec, failed, o.filter);
}

fn row(w: *std.Io.Writer, case: Case, engine: Engine, round: usize, s: Sample) !void {
    assert(case.name.len > 0);
    assert(s.wall_ms >= 0);
    try w.print("{s},{s},{s},{d},{d},{d},", .{
        case.name, engine.shell, engine.host, round, @intFromBool(s.ok), s.status,
    });
    try w.print("{d:.3},{d:.3},{d:.0},{d:.3},{d:.3},{d:.3}\n", .{
        s.wall_ms, s.cpu_ms, s.rss_kib, s.create_ms, s.exec_ms, s.warm_ms,
    });
}

fn appendCsv(ctx: *Ctx, file: []const u8, header: []const u8, rows: []const u8) !void {
    assert(header.len > 0);
    const cwd = std.Io.Dir.cwd();
    const old = cwd.readFileAlloc(ctx.io, file, ctx.arena, .limited(256 << 20)) catch "";
    const head = if (old.len == 0) header else "";
    const data = try std.mem.concat(ctx.arena, u8, &.{ old, head, rows });
    try cwd.writeFile(ctx.io, .{ .sub_path = file, .data = data });
}

/// Prints the median script time per case and engine, or the failures.
fn summary(
    ctx: *Ctx,
    cases: []const Case,
    engines: []const Engine,
    exec: []std.ArrayList(f64),
    failed: []const u32,
    filter: []const u8,
) !void {
    var buffer: [4096]u8 = undefined;
    var stream = std.Io.File.stdout().writerStreaming(ctx.io, &buffer);
    const w = &stream.interface;
    try w.writeAll("| Case |");
    for (engines) |e| try w.print(" {s} ({s}) |", .{ e.shell, e.host });
    try w.writeAll("\n| :--- |");
    for (engines) |_| try w.writeAll(" ---: |");
    try w.writeAll("\n");
    for (cases, 0..) |case, c| {
        if (!selected(case, filter)) continue;
        try w.print("| {s} |", .{case.name});
        for (0..engines.len) |e| {
            const values = exec[c * engines.len + e].items;
            if (failed[c * engines.len + e] > 0) {
                try w.writeAll(" fails |");
            } else if (values.len == 0) {
                try w.writeAll(" - |");
            } else try w.print(" {d:.3} |", .{median(values)});
        }
        try w.writeAll("\n");
    }
    try w.flush();
    assert(engines.len > 0);
}

/// Zembed's native host on the metric cases, as Uphill metric lines.
fn metrics(
    ctx: *Ctx,
    environ: *const std.process.Environ.Map,
    cases: []const Case,
    o: Options,
) !void {
    const engine = for (o.engines.items) |e| {
        if (std.mem.eql(u8, e.shell, "zembed") and std.mem.eql(u8, e.host, "native")) break e;
    } else return usage();
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    for (cases) |case| {
        if (!case.metric) continue;
        const exec = try ctx.arena.alloc(f64, o.rounds);
        const wall = try ctx.arena.alloc(f64, o.rounds);
        const rss = try ctx.arena.alloc(f64, o.rounds);
        const ok = for (0..o.rounds) |r| {
            const s = try sample(ctx, case, engine, "metric");
            if (!s.ok) break false;
            // A warm case reports later runs, and a cold case creation and its script.
            exec[r] = if (case.runs > 1) s.warm_ms else s.create_ms + s.exec_ms;
            wall[r] = s.wall_ms;
            rss[r] = s.rss_kib * 1024;
        } else true;
        if (!ok) {
            std.debug.print("bench-shells: {s} differs from bash 5.3\n", .{case.name});
            continue;
        }
        try out.writer.print("shell-exec {s} {d:.3}ms\n", .{ case.name, median(exec) });
        try out.writer.print("shell-wall {s} {d:.3}ms\n", .{ case.name, median(wall) });
        try out.writer.print("shell-rss {s} {d:.0}B\n", .{ case.name, median(rss) });
    }
    try emit(ctx.io, environ, out.written());
}

/// Appends `text` to `$UPHILL_METRICS`, or writes it to stdout.
fn emit(io: std.Io, environ: *const std.process.Environ.Map, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    if (environ.get("UPHILL_METRICS")) |file_path| {
        const file = try std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = false });
        defer file.close(io);
        var writer = file.writer(io, &buffer);
        try writer.seekTo(try file.length(io));
        try writer.interface.writeAll(text);
        return writer.interface.flush();
    }
    var stream = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stream.interface.writeAll(text);
    try stream.interface.flush();
}
