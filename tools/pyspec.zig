//! Runs the Python conformance corpus on Zembed's Python: `zig build test:python:conformance`.
//!
//! `tests/python/micropython` vendors MicroPython's tests (README.md there names the source
//! and license), and `tests/python/goldens` holds what CPython 3.15.0rc2 printed for each case.
//! Each case runs in a fresh machine whose files are the case's suite directory under
//! `/work/<suite>`, with an empty stdin, as the recorder ran CPython in a fresh copy of that
//! directory. A case passes when its exit status and stdout equal the golden. The last line of
//! stderr, the exception CPython reported, counts as its own score.
//!
//! `tests/python/groups.txt` names the cases left out, each with its reason: cases CPython
//! skips, cases whose CPython output is not reproducible, and cases that need what a sandbox
//! never offers. Every other case counts toward the headline, "matches CPython 3.15: N/M".
//! Workers run the cases in child processes, so a crash fails one case and the run goes on.
//! `tests/python/expected-failures.txt` lists every failing case. The run fails when a case
//! outside the list fails or a listed case passes. `--update` rewrites the list and
//! `tests/python/score.md`, the recorded score.
//!
//! `--kcov DIR` starts each worker under kcov, which writes its share's line coverage of `src`
//! to `DIR/worker-K`, and merges them into `DIR/all`. kcov follows no exec, so the parent cannot
//! trace its workers.
//!
//! pyspec ROOT [--update] [--only PREFIX] [--jobs N] [--shard K/N] [--kcov DIR]
//! pyspec --worker ROOT LIST OUT
//! pyspec --case ROOT ID
const std = @import("std");
const assert = std.debug.assert;
const python = @import("python");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The longest slice a case holds: offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
/// Each case's heap, collector mark stack and fuel.
const heap_bytes = 64 << 20;
const mark_slots = 1 << 16;
const case_fuel = 400_000_000;
/// A worker that writes nothing for this many polls of 100 ms is hung: 30 s, or 300 s under
/// kcov, which traces every line a case runs.
const stall_ticks = 300;
const stall_ticks_kcov = 3000;

const Case = struct {
    id: Bytes,
    suite: Bytes,
    name: Bytes,
    status: u8,
    stdout: Bytes,
    stderr_last: Bytes,
    flaky: bool,
};

const Result = struct { pass: bool = false, stderr: bool = false, detail: Bytes = "not run" };

/// Reads every golden file under `ROOT/goldens`, in name order.
fn loadCases(io: std.Io, arena: Allocator, root: Bytes) ![]Case {
    var names: std.ArrayList(Bytes) = .empty;
    const dir_path = try std.fs.path.join(arena, &.{ root, "goldens" });
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".golden")) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort(Bytes, names.items, {}, lessBytes);
    var cases: std.ArrayList(Case) = .empty;
    for (names.items) |name| {
        const path = try std.fs.path.join(arena, &.{ dir_path, name });
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20));
        try parseGolden(arena, data, &cases);
    }
    return cases.items;
}

fn lessBytes(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A record: `@@ <id> status=<n> out=<bytes> err=<bytes> flaky=<0|1>`, then the stdout bytes,
/// the last stderr line and a newline.
fn parseGolden(arena: Allocator, data: Bytes, out: *std.ArrayList(Case)) !void {
    var i: usize = 0;
    var records: u32 = 0;
    while (i < data.len and records < max_len) : (records += 1) {
        const eol = std.mem.indexOfScalarPos(u8, data, i, '\n') orelse return error.BadGolden;
        var fields = std.mem.tokenizeScalar(u8, data[i..eol], ' ');
        if (!std.mem.eql(u8, fields.next() orelse "", "@@")) return error.BadGolden;
        const id = fields.next() orelse return error.BadGolden;
        const status = try field(&fields, "status=");
        const out_len = try field(&fields, "out=");
        const err_len = try field(&fields, "err=");
        const flaky = try field(&fields, "flaky=");
        const body = eol + 1;
        if (body + out_len + err_len + 1 > data.len) return error.BadGolden;
        const slash = std.mem.indexOfScalar(u8, id, '/') orelse return error.BadGolden;
        try out.append(arena, .{
            .id = id,
            .suite = id[0..slash],
            .name = id[slash + 1 ..],
            .status = @intCast(status),
            .stdout = data[body .. body + out_len],
            .stderr_last = data[body + out_len .. body + out_len + err_len],
            .flaky = flaky != 0,
        });
        i = body + out_len + err_len + 1;
    }
    assert(i <= data.len);
}

fn field(fields: *std.mem.TokenIterator(u8, .scalar), prefix: Bytes) !u32 {
    const text = fields.next() orelse return error.BadGolden;
    if (!std.mem.startsWith(u8, text, prefix)) return error.BadGolden;
    return std.fmt.parseInt(u32, text[prefix.len..], 10);
}

/// The excluded cases: `id<TAB>reason` lines, `#` comments.
fn loadGroups(io: std.Io, arena: Allocator, root: Bytes) !std.StringHashMapUnmanaged(Bytes) {
    var map: std.StringHashMapUnmanaged(Bytes) = .empty;
    const path = try std.fs.path.join(arena, &.{ root, "groups.txt" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch return map;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.BadGroups;
        try map.put(arena, line[0..tab], line[tab + 1 ..]);
    }
    return map;
}

/// The files of one case: the suite directory, read once, under `/work/<suite>`. Writes land
/// in an overlay that each case starts empty.
const Volume = struct {
    gpa: Allocator,
    base: std.StringHashMapUnmanaged(Bytes) = .empty,
    dirs: std.StringHashMapUnmanaged(void) = .empty,
    overlay: std.StringHashMapUnmanaged(?Bytes) = .empty,

    fn load(v: *Volume, io: std.Io, arena: Allocator, root: Bytes, suite: Bytes) !void {
        const src = try std.fs.path.join(arena, &.{ root, "micropython", suite });
        var dir = try std.Io.Dir.cwd().openDir(io, src, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        try v.dirs.put(arena, "/work", {});
        try v.dirs.put(arena, try arena.print("/work/{s}", .{suite}), {});
        while (try walker.next(io)) |entry| {
            const path = try arena.print("/work/{s}/{s}", .{ suite, entry.path });
            switch (entry.kind) {
                .directory => try v.dirs.put(arena, path, {}),
                .file => {
                    const full = try std.fs.path.join(arena, &.{ src, entry.path });
                    const data = try std.Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(16 << 20));
                    try v.base.put(arena, path, data);
                },
                else => {},
            }
        }
    }

    fn deinit(v: *Volume) void {
        v.reset();
        v.overlay.deinit(v.gpa);
    }

    fn reset(v: *Volume) void {
        var it = v.overlay.iterator();
        while (it.next()) |e| {
            v.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |d| v.gpa.free(d);
        }
        v.overlay.clearRetainingCapacity();
    }

    fn lookup(v: *Volume, path: Bytes) ?Bytes {
        if (v.overlay.get(path)) |o| return o;
        return v.base.get(path);
    }

    fn files(v: *Volume) python.Files {
        return .{ .context = v, .read = read, .write = write, .stat = stat, .list = list, .remove = remove, .mkdir = mkdir, .rename = rename };
    }

    fn self(context: *anyopaque) *Volume {
        return @ptrCast(@alignCast(context));
    }

    fn read(context: *anyopaque, path: Bytes, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const v = self(context);
        if (v.dirs.contains(path)) return error.IsDirectory;
        const data = v.lookup(path) orelse return error.NotFound;
        out.appendSlice(gpa, data) catch return error.OutOfMemory;
    }

    fn put(v: *Volume, path: Bytes, data: ?Bytes) python.FileError!void {
        const owned = if (data) |d| v.gpa.dupe(u8, d) catch return error.OutOfMemory else null;
        const gop = v.overlay.getOrPut(v.gpa, path) catch return error.OutOfMemory;
        if (gop.found_existing) {
            if (gop.value_ptr.*) |old| v.gpa.free(old);
        } else {
            gop.key_ptr.* = v.gpa.dupe(u8, path) catch return error.OutOfMemory;
        }
        gop.value_ptr.* = owned;
    }

    fn write(context: *anyopaque, path: Bytes, data: Bytes, append: bool) python.FileError!void {
        const v = self(context);
        if (v.dirs.contains(path)) return error.IsDirectory;
        if (!v.dirs.contains(std.fs.path.dirnamePosix(path) orelse "/")) return error.NotFound;
        if (!append) return v.put(path, data);
        const old = v.lookup(path) orelse "";
        const joined = std.mem.concat(v.gpa, u8, &.{ old, data }) catch return error.OutOfMemory;
        defer v.gpa.free(joined);
        return v.put(path, joined);
    }

    fn stat(context: *anyopaque, path: Bytes) python.FileError!python.Stat {
        const v = self(context);
        if (v.dirs.contains(path)) return .{ .directory = true, .size = 0, .mode = 0o755 };
        const data = v.lookup(path) orelse return error.NotFound;
        return .{ .directory = false, .size = data.len };
    }

    fn list(context: *anyopaque, path: Bytes, out: *std.ArrayList(Bytes), gpa: Allocator) python.FileError!void {
        const v = self(context);
        if (!v.dirs.contains(path)) return error.NotFound;
        var names: std.ArrayList(Bytes) = .empty;
        defer names.deinit(gpa);
        var keys: std.ArrayList(Bytes) = .empty;
        defer keys.deinit(gpa);
        var base = v.base.keyIterator();
        while (base.next()) |k| if (v.lookup(k.*) != null) keys.append(gpa, k.*) catch return error.OutOfMemory;
        var over = v.overlay.iterator();
        while (over.next()) |e| if (e.value_ptr.* != null) keys.append(gpa, e.key_ptr.*) catch return error.OutOfMemory;
        var dirs = v.dirs.keyIterator();
        while (dirs.next()) |k| keys.append(gpa, k.*) catch return error.OutOfMemory;
        for (keys.items) |p| {
            if (std.mem.eql(u8, std.fs.path.dirnamePosix(p) orelse "", path)) {
                names.append(gpa, std.fs.path.basenamePosix(p)) catch return error.OutOfMemory;
            }
        }
        std.mem.sort(Bytes, names.items, {}, lessBytes);
        var prev: Bytes = "";
        for (names.items) |n| {
            if (std.mem.eql(u8, n, prev)) continue;
            prev = n;
            const owned = gpa.dupe(u8, n) catch return error.OutOfMemory;
            out.append(gpa, owned) catch {
                gpa.free(owned);
                return error.OutOfMemory;
            };
        }
    }

    fn remove(context: *anyopaque, path: Bytes, directory: bool) python.FileError!void {
        const v = self(context);
        if (directory) return error.Denied;
        if (v.lookup(path) == null) return error.NotFound;
        return v.put(path, null);
    }

    fn mkdir(context: *anyopaque, path: Bytes) python.FileError!void {
        _ = context;
        _ = path;
        return error.Denied;
    }

    fn rename(context: *anyopaque, from: Bytes, to: Bytes) python.FileError!void {
        const v = self(context);
        const data = v.lookup(from) orelse return error.NotFound;
        const copy = v.gpa.dupe(u8, data) catch return error.OutOfMemory;
        defer v.gpa.free(copy);
        try v.put(to, copy);
        return v.put(from, null);
    }
};

const Run = struct { status: u8, stdout: Bytes, stderr: Bytes };

/// A case's host: entropy from a stream seeded by the case's id, so a case draws the same
/// bytes on every run, as CPython's cases draw fresh ones from the system. The clocks read as
/// a machine without a host reads them: the wall clock 0, the others 1 µs more per read.
const CaseHost = struct {
    rng: std.Random.DefaultPrng,
    ticks: i64 = 0,

    fn self(context: *anyopaque) *CaseHost {
        return @ptrCast(@alignCast(context));
    }

    fn clock(context: *anyopaque, which: python.Clock) i64 {
        if (which == .realtime) return 0;
        const h = self(context);
        h.ticks += std.time.ns_per_us;
        assert(h.ticks > 0);
        return h.ticks;
    }

    fn entropy(context: *anyopaque, out: []u8) bool {
        self(context).rng.random().bytes(out);
        return true;
    }
};

/// Runs one case in a fresh machine. The output borrows from `arena`.
fn runCase(gpa: Allocator, arena: Allocator, vol: *Volume, case: Case, memory: []align(8) u8, marks: []u32) !Run {
    vol.reset();
    const path = try arena.print("/work/{s}/{s}", .{ case.suite, case.name });
    const source = vol.lookup(path) orelse return error.MissingCase;
    var host: CaseHost = .{ .rng = .init(std.hash.Wyhash.hash(0, case.id)) };
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    try machine.init(.{
        .memory = memory,
        .marks = marks,
        .gpa = gpa,
        .fuel = case_fuel,
        .files = vol.files(),
        .argv = &.{case.name},
        .cwd = try arena.print("/work/{s}", .{case.suite}),
        .host = .{ .context = &host, .clock = CaseHost.clock, .entropy = CaseHost.entropy },
    });
    defer machine.deinit();
    try machine.start(source, case.name);
    const stop = machine.run(std.math.maxInt(u64));
    const status: u8 = switch (stop) {
        .paused => 125,
        .done => |r| if (r.limited) |l| switch (l) {
            .fuel => 124,
            .memory => 137,
        } else r.status,
    };
    return .{ .status = status, .stdout = try arena.dupe(u8, machine.stdout()), .stderr = try arena.dupe(u8, machine.stderr()) };
}

fn lastLine(text: Bytes) Bytes {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const i = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[i + 1 ..];
}

/// The verdict line a worker writes: `P|F<TAB>stderr-match<TAB>detail`.
fn judge(arena: Allocator, case: Case, run: Run) !Bytes {
    const pass = run.status == case.status and std.mem.eql(u8, run.stdout, case.stdout);
    const stderr_ok = std.mem.eql(u8, lastLine(run.stderr), case.stderr_last);
    if (pass) return arena.print("P\t{d}\t", .{@intFromBool(stderr_ok)});
    const detail = blk: {
        if (run.status != case.status) break :blk try arena.print("status {d}, want {d}: {s}", .{ run.status, case.status, lastLine(run.stderr) });
        const at = std.mem.indexOfDiff(u8, run.stdout, case.stdout) orelse 0;
        const line = std.mem.count(u8, run.stdout[0..at], "\n") + 1;
        break :blk try arena.print("stdout differs at line {d}", .{line});
    };
    return arena.print("F\t{d}\t{s}", .{ @intFromBool(stderr_ok), clean(arena, detail) });
}

/// One line of printable text, at most 160 bytes.
fn clean(arena: Allocator, text: Bytes) Bytes {
    const out = arena.dupe(u8, text[0..@min(text.len, 160)]) catch return "";
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

fn worker(io: std.Io, gpa: Allocator, root: Bytes, list_path: Bytes, out_path: Bytes) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = try loadCases(io, arena, root);
    const list = try std.Io.Dir.cwd().readFileAlloc(io, list_path, arena, .limited(16 << 20));
    const memory = try gpa.alignedAlloc(u8, .@"8", heap_bytes);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fw = file.writer(io, &buf);
    var volumes: std.StringHashMapUnmanaged(*Volume) = .empty;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const index = try std.fmt.parseInt(u32, line, 10);
        const case = cases[index];
        const vol = volumes.get(case.suite) orelse blk: {
            const v = try arena.create(Volume);
            v.* = .{ .gpa = gpa };
            try v.load(io, arena, root, case.suite);
            try volumes.put(arena, case.suite, v);
            break :blk v;
        };
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const verdict = if (runCase(gpa, scratch.allocator(), vol, case, memory, marks)) |run|
            try judge(scratch.allocator(), case, run)
        else |err|
            try scratch.allocator().print("F\t0\trunner error {s}", .{@errorName(err)});
        try fw.interface.print("{s}\n", .{verdict});
        try fw.interface.flush();
    }
    var loaded = volumes.valueIterator();
    while (loaded.next()) |v| v.*.deinit();
}

const Share = struct {
    index: u32,
    ids: []const u32,
    done: u32 = 0,
    pid: std.posix.pid_t = 0,
    list: Bytes = "",
    out: Bytes = "",
    starts: u32 = 0,
    size: u64 = 0,
    stalled: u32 = 0,
    limit: u32 = stall_ticks,
};

fn startWorker(io: std.Io, arena: Allocator, options: Options, work: Bytes, s: *Share) !void {
    assert(s.done < s.ids.len);
    var text: std.ArrayList(u8) = .empty;
    for (s.ids[s.done..]) |id| try text.print(arena, "{d}\n", .{id});
    s.list = try arena.print("{s}/list-{d}", .{ work, s.index });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = s.list, .data = text.items });
    s.out = try arena.print("{s}/out-{d}-{d}", .{ work, s.index, s.starts });
    s.starts += 1;
    var argv: std.ArrayList(Bytes) = .empty;
    // kcov follows no exec, so each worker runs under its own kcov, which a restart extends.
    if (options.kcov.len != 0) {
        const src = try std.Io.Dir.cwd().realPathFileAlloc(io, "src", arena);
        try argv.appendSlice(arena, &.{
            "kcov",
            try arena.print("--include-path={s}", .{src}),
            "--exclude-pattern=.test.zig,test_host.zig",
            try arena.print("{s}/worker-{d}", .{ options.kcov, s.index }),
        });
    }
    try argv.appendSlice(arena, &.{ options.self, "--worker", options.root, s.list, s.out });
    assert(argv.items.len >= 5);
    // Its own process group, so a kill reaches the worker under kcov as well as kcov.
    const child = try std.process.spawn(io, .{ .argv = argv.items, .pgid = 0 });
    s.pid = child.id.?;
    assert(s.pid > 0);
    s.size = 0;
    s.stalled = 0;
    s.limit = if (options.kcov.len != 0) stall_ticks_kcov else stall_ticks;
}

/// Merges the workers' kcov reports into `DIR/all`, which the coverage job merges again.
fn mergeCoverage(io: std.Io, arena: Allocator, options: Options, jobs: u32) !void {
    assert(options.kcov.len != 0);
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{ "kcov", "--merge", try arena.print("{s}/all", .{options.kcov}) });
    var k: u32 = 0;
    while (k < jobs) : (k += 1) {
        const dir = try arena.print("{s}/worker-{d}", .{ options.kcov, k });
        std.Io.Dir.cwd().access(io, dir, .{}) catch continue;
        try argv.append(arena, dir);
    }
    assert(argv.items.len >= 3);
    if (argv.items.len == 3) return error.NoCoverage;
    const result = try std.process.run(arena, io, .{ .argv = argv.items });
    if (!result.term.success()) return error.CoverageMergeFailed;
}

/// Returns why a worker ended, or null while it runs and makes progress.
fn poll(io: std.Io, s: *Share) ?Bytes {
    assert(s.pid != 0);
    var status: c_int = 0;
    if (std.c.waitpid(s.pid, &status, 1) == s.pid) {
        s.pid = 0;
        return "crashed";
    }
    const size = (std.Io.Dir.cwd().statFile(io, s.out, .{}) catch return null).size;
    if (size != s.size) {
        s.size = size;
        s.stalled = 0;
        return null;
    }
    s.stalled += 1;
    if (s.stalled < s.limit) return null;
    std.posix.kill(-s.pid, .KILL) catch {};
    _ = std.c.waitpid(s.pid, &status, 0);
    s.pid = 0;
    return "hung";
}

/// Reads a worker's verdicts. The case after the last one crashed or hung.
fn collect(io: std.Io, arena: Allocator, s: *Share, results: []Result, reason: Bytes) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, s.out, arena, .limited(64 << 20)) catch "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len < 3 or s.done >= s.ids.len) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const verdict = parts.next().?;
        const stderr = parts.next() orelse "0";
        results[s.ids[s.done]] = .{ .pass = verdict[0] == 'P', .stderr = stderr[0] == '1', .detail = try arena.dupe(u8, parts.rest()) };
        s.done += 1;
    }
    if (s.done < s.ids.len) {
        results[s.ids[s.done]] = .{ .detail = reason };
        s.done += 1;
    }
}

const Options = struct {
    self: Bytes,
    root: Bytes,
    /// The directory of each worker's kcov report, or empty to run workers directly.
    kcov: Bytes = "",
    update: bool = false,
    only: Bytes = "",
    jobs: u32 = 2,
    shard: u32 = 0,
    shards: u32 = 1,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 5 and std.mem.eql(u8, args[1], "--worker")) return worker(io, gpa, args[2], args[3], args[4]);
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--case")) return showCase(io, gpa, arena, args[2], args[3]);
    if (args.len < 2) return error.Usage;
    var options: Options = .{ .self = args[0], .root = args[1] };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--update")) {
            options.update = true;
        } else if (std.mem.eql(u8, a, "--only") and i + 1 < args.len) {
            i += 1;
            options.only = args[i];
        } else if (std.mem.eql(u8, a, "--jobs") and i + 1 < args.len) {
            i += 1;
            options.jobs = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--kcov") and i + 1 < args.len) {
            i += 1;
            options.kcov = args[i];
        } else if (std.mem.eql(u8, a, "--shard") and i + 1 < args.len) {
            i += 1;
            const slash = std.mem.indexOfScalar(u8, args[i], '/') orelse return error.Usage;
            options.shard = try std.fmt.parseInt(u32, args[i][0..slash], 10);
            options.shards = try std.fmt.parseInt(u32, args[i][slash + 1 ..], 10);
        } else return error.Usage;
    }
    if (options.jobs == 0 or options.shards == 0 or options.shard >= options.shards) return error.Usage;
    try conform(io, arena, options);
}

fn conform(io: std.Io, arena: Allocator, options: Options) !void {
    const cases = try loadCases(io, arena, options.root);
    const groups = try loadGroups(io, arena, options.root);
    var counted: std.ArrayList(u32) = .empty;
    for (cases, 0..) |case, index| {
        if (groups.contains(case.id)) continue;
        if (!std.mem.startsWith(u8, case.id, options.only)) continue;
        if (index % options.shards != options.shard) continue;
        try counted.append(arena, @intCast(index));
    }
    var group_ids = groups.keyIterator();
    while (group_ids.next()) |key| {
        const id = key.*;
        var found = false;
        for (cases) |c| found = found or std.mem.eql(u8, c.id, id);
        if (!found) {
            std.debug.print("pyspec: groups.txt names {s}, which has no golden\n", .{id});
            std.process.exit(1);
        }
    }
    const results = try arena.alloc(Result, cases.len);
    @memset(results, .{});
    const work = try arena.print("/tmp/zembed-pyspec-{d}", .{std.c.getpid()});
    try std.Io.Dir.cwd().createDirPath(io, work);
    const jobs = @min(options.jobs, @max(1, counted.items.len));
    const shares = try arena.alloc(Share, jobs);
    for (shares, 0..) |*s, k| {
        var ids: std.ArrayList(u32) = .empty;
        var j = k;
        while (j < counted.items.len) : (j += jobs) try ids.append(arena, counted.items[j]);
        s.* = .{ .index = @intCast(k), .ids = ids.items };
        if (s.ids.len > 0) try startWorker(io, arena, options, work, s);
    }
    var running: u32 = 0;
    for (shares) |s| running += @intFromBool(s.pid != 0);
    while (running > 0) {
        try io.sleep(.fromMilliseconds(100), .awake);
        for (shares) |*s| {
            if (s.pid == 0) continue;
            const reason = poll(io, s) orelse continue;
            try collect(io, arena, s, results, reason);
            if (s.done < s.ids.len) try startWorker(io, arena, options, work, s) else running -= 1;
        }
    }
    std.Io.Dir.cwd().deleteTree(io, work) catch {};
    if (options.kcov.len != 0) try mergeCoverage(io, arena, options, jobs);
    try report(io, arena, cases, counted.items, results, options);
}

fn report(io: std.Io, arena: Allocator, cases: []const Case, counted: []const u32, results: []const Result, options: Options) !void {
    var pass: u32 = 0;
    var stderr_pass: u32 = 0;
    for (counted) |index| {
        pass += @intFromBool(results[index].pass);
        stderr_pass += @intFromBool(results[index].pass and results[index].stderr);
    }
    std.debug.print("matches CPython 3.15: {d}/{d} ({d} with the same exception line)\n", .{ pass, counted.len, stderr_pass });
    const expected_path = try std.fs.path.join(arena, &.{ options.root, "expected-failures.txt" });
    const whole = options.only.len == 0 and options.shards == 1;
    if (options.update) {
        if (!whole) return error.UpdateNeedsTheWholeCorpus;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "# Failing cases and what differed. Regenerate with -Dpython-update.\n");
        for (counted) |index| if (!results[index].pass) {
            try text.print(arena, "{s}\t{s}\n", .{ cases[index].id, results[index].detail });
        };
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = expected_path, .data = text.items });
        try writeScore(io, arena, cases, counted, results, options.root);
        return;
    }
    const expected = std.Io.Dir.cwd().readFileAlloc(io, expected_path, arena, .limited(16 << 20)) catch "";
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
        try listed.put(arena, line[0..tab], {});
    }
    var problems: u32 = 0;
    for (counted) |index| {
        const id = cases[index].id;
        const is_listed = listed.contains(id);
        if (!results[index].pass and !is_listed) {
            std.debug.print("new failure: {s}: {s}\n", .{ id, results[index].detail });
            problems += 1;
        } else if (results[index].pass and is_listed) {
            std.debug.print("now passes, remove from expected-failures.txt: {s}\n", .{id});
            problems += 1;
        }
    }
    if (problems != 0) std.process.exit(1);
}

fn writeScore(io: std.Io, arena: Allocator, cases: []const Case, counted: []const u32, results: []const Result, root: Bytes) !void {
    var text: std.ArrayList(u8) = .empty;
    var pass: u32 = 0;
    var stderr_pass: u32 = 0;
    for (counted) |index| {
        pass += @intFromBool(results[index].pass);
        stderr_pass += @intFromBool(results[index].pass and results[index].stderr);
    }
    try text.print(arena, "# Python conformance score\n\nMatches CPython 3.15: {d}/{d}. The exception line also matches in {d}.\n\n", .{ pass, counted.len, stderr_pass });
    try text.appendSlice(arena, "| Suite | Passing | Cases |\n| --- | ---: | ---: |\n");
    var suite: Bytes = "";
    var suite_pass: u32 = 0;
    var suite_total: u32 = 0;
    for (counted, 0..) |index, k| {
        const case = cases[index];
        if (!std.mem.eql(u8, case.suite, suite)) {
            if (suite_total > 0) try text.print(arena, "| `{s}` | {d} | {d} |\n", .{ suite, suite_pass, suite_total });
            suite = case.suite;
            suite_pass = 0;
            suite_total = 0;
        }
        suite_pass += @intFromBool(results[index].pass);
        suite_total += 1;
        if (k + 1 == counted.len) try text.print(arena, "| `{s}` | {d} | {d} |\n", .{ suite, suite_pass, suite_total });
    }
    const path = try std.fs.path.join(arena, &.{ root, "score.md" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items });
}

/// Runs one case in this process and prints its output beside the golden.
fn showCase(io: std.Io, gpa: Allocator, arena: Allocator, root: Bytes, id: Bytes) !void {
    const cases = try loadCases(io, arena, root);
    for (cases) |case| {
        if (!std.mem.eql(u8, case.id, id)) continue;
        var vol: Volume = .{ .gpa = gpa };
        try vol.load(io, arena, root, case.suite);
        const memory = try gpa.alignedAlloc(u8, .@"8", heap_bytes);
        defer gpa.free(memory);
        const marks = try gpa.alloc(u32, mark_slots);
        defer gpa.free(marks);
        defer vol.deinit();
        const run = try runCase(gpa, arena, &vol, case, memory, marks);
        std.debug.print("== status {d}, CPython {d}\n== stdout\n{s}== CPython stdout\n{s}== stderr\n{s}== CPython's last stderr line\n{s}\n", .{ run.status, case.status, run.stdout, case.stdout, run.stderr, case.stderr_last });
        return;
    }
    return error.NoSuchCase;
}
