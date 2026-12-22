//! Scores numpy's and pandas' own tests on a native core built with `-Dpy-ext`:
//! `zig build test:python:ext -Dpy-ext=DIR -Dpyext-site=SITE -Dpyext-tests=TESTS`.
//!
//! DIR holds the extensions' build directories, SITE the pure-Python packages (numpy, pandas,
//! dateutil, tzdata and six), and TESTS the upstream trees of numpy and pandas, whose test
//! directories the packages in SITE lack. The tool seeds one sandbox with those files and
//! `tests/python/ext/runner.py`, then runs each test module of `modules.txt` in a fresh
//! Python run, which prints one line per test.
//!
//! The score counts the tests in `cpython-passing.txt` that pass here. That list holds the
//! tests that pass when the same runner runs under CPython 3.15 with the same numpy and
//! pandas. `expected-failures.txt` lists the rest. The run fails when a listed test passes or
//! an unlisted one fails, and `--update` rewrites the entries of the modules it ran and
//! `score.md`.
//!
//! pyext ROOT SITE TESTS [--update] [--only PREFIX,...] [--shard K/N]
//!
//! A venv of CPython 3.15 with numpy 2.5.5 and pandas 3.1.1 records `cpython-passing.txt`,
//! since their wheels hold the same tests as the tags:
//!
//! venv/bin/python tests/python/ext/runner.py venv/lib/python3.15/site-packages \
//!     $(cat tests/python/ext/modules.txt) | sed -n 's/^\x1ePASS //p' | cut -f1 | sort
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Buf = extern struct { ptr: ?[*]u8 = null, len: usize = 0 };
const Sandbox = opaque {};
const Job = opaque {};
const Host = extern struct {
    size: u32,
    context: ?*anyopaque = null,
    wall: ?*const anyopaque = null,
    monotonic: ?*const anyopaque = null,
    number: ?*const anyopaque = null,
    bytes: ?*const anyopaque = null,
    sync_tool: ?*const anyopaque = null,
    backend: ?*const anyopaque = null,
};
extern fn zembed_sandbox_create(options: Str, host: *const Host, out: *?*Sandbox) i32;
extern fn zembed_sandbox_py(view: *Sandbox, source: Str, options: Str, out: *?*Job) i32;
extern fn zembed_sandbox_fs(view: *Sandbox, action: Str, input: Str, out: *Buf) i32;
extern fn zembed_sandbox_fs_bytes(view: *Sandbox, action: Str, input: Str, data: Str, out: *Buf) i32;
extern fn zembed_job_step(job: *Job, out: *Buf) i32;
extern fn zembed_job_result(job: *Job, out: *Buf) i32;
extern fn zembed_free(buf: Buf) void;

/// Each module's fuel, the C ABI's bound. It ends a module at the same instruction on every
/// machine, so the ratchet does not depend on speed.
const options_json =
    \\{"tools":[{"type":"fs"},{"type":"py"}],"limits":{"fuel":10000000000}}
;
/// The packages of SITE that the tests import.
const packages = [_]Bytes{ "numpy", "pandas", "dateutil", "tzdata", "six.py" };
/// The most steps one module's run takes before the tool gives up on it.
const max_steps = 1 << 40;

fn str(b: Bytes) Str {
    return .{ .ptr = b.ptr, .len = b.len };
}

const Seeder = struct {
    io: std.Io,
    arena: Allocator,
    sandbox: *Sandbox,
    made: std.StringHashMapUnmanaged(void) = .empty,

    /// Write `data` at `/work/site/rel`, making its directory once.
    fn put(s: *Seeder, rel: Bytes, data: Bytes) !void {
        assert(rel.len > 0);
        const dir = std.fs.path.dirnamePosix(rel) orelse ".";
        if (!s.made.contains(dir)) {
            try s.made.put(s.arena, try s.arena.dupe(u8, dir), {});
            const input = try s.arena.print("{{\"path\":\"/work/site/{s}\",\"recursive\":true}}", .{dir});
            var out: Buf = .{};
            _ = zembed_sandbox_fs(s.sandbox, str("mkdir"), str(input), &out);
            zembed_free(out);
        }
        const input = try s.arena.print("{{\"path\":\"/work/site/{s}\"}}", .{rel});
        var out: Buf = .{};
        const code = zembed_sandbox_fs_bytes(s.sandbox, str("writeFile"), str(input), str(data), &out);
        zembed_free(out);
        if (code != 0) return error.Seed;
    }

    /// Seed each file under `root/sub` for which `keep` holds, at its path under `root`.
    fn tree(s: *Seeder, root: Bytes, sub: Bytes, keep: *const fn (Bytes) bool) !u32 {
        var dir = std.Io.Dir.cwd().openDir(s.io, try std.fs.path.join(s.arena, &.{ root, sub }), .{ .iterate = true }) catch |e| switch (e) {
            error.NotDir => {
                try s.put(sub, try std.Io.Dir.cwd().readFileAlloc(s.io, try std.fs.path.join(s.arena, &.{ root, sub }), s.arena, .limited(64 << 20)));
                return 1;
            },
            else => return e,
        };
        defer dir.close(s.io);
        var walker = try dir.walk(s.arena);
        defer walker.deinit();
        var n: u32 = 0;
        while (try walker.next(s.io)) |entry| {
            if (entry.kind != .file) continue;
            const rel = try s.arena.print("{s}/{s}", .{ sub, entry.path });
            if (!keep(rel)) continue;
            try s.put(rel, try dir.readFileAlloc(s.io, entry.path, s.arena, .limited(64 << 20)));
            n += 1;
        }
        return n;
    }
};

fn anyFile(_: Bytes) bool {
    return true;
}

/// A file of an upstream test directory, or a conftest above one.
fn testFile(rel: Bytes) bool {
    if (std.mem.endsWith(u8, rel, "/conftest.py")) return true;
    return std.mem.indexOf(u8, rel, "/tests/") != null;
}

/// The outcome of each test that ran, by id.
const Outcome = struct {
    passed: std.StringHashMapUnmanaged(void) = .empty,
    errors: std.ArrayList(Bytes) = .empty,
};

/// Run one test module in a fresh Python run and return what it printed, with a closing
/// line that names its exit code.
fn runModule(arena: Allocator, sandbox: *Sandbox, module: Bytes) !Bytes {
    assert(module.len > 0);
    const source = try arena.print(
        \\import sys
        \\sys.argv = ["runner.py", "/work/site", "{s}"]
        \\exec(compile(open("/work/runner.py").read(), "/work/runner.py", "exec"), {{"__name__": "__main__", "lines_path": "/work/lines.txt"}})
    , .{module});
    var job: ?*Job = null;
    if (zembed_sandbox_py(sandbox, str(source), str(""), &job) != 0) return error.Py;
    var steps: u64 = 0;
    while (steps < max_steps) : (steps += 1) {
        var progress: Buf = .{};
        const code = zembed_job_step(job.?, &progress);
        defer zembed_free(progress);
        if (code != 0) break;
        const text = (progress.ptr orelse break)[0..progress.len];
        if (std.mem.indexOf(u8, text, "\"result\"") != null) break;
    }
    var result: Buf = .{};
    if (zembed_job_result(job.?, &result) != 0 or result.ptr == null) {
        // A run that hit its fuel or memory limit returns no output, so the lines the runner
        // also wrote to a file score the tests that finished before it.
        var lines: Buf = .{};
        const code = zembed_sandbox_fs_bytes(sandbox, str("readFile"), str("{\"path\":\"/work/lines.txt\"}"), str(""), &lines);
        defer zembed_free(lines);
        const text = if (code == 0 and lines.ptr != null) try arena.dupe(u8, lines.ptr.?[0..lines.len]) else "";
        return arena.print("{s}\n\x1eDONE no result, a limit stopped the run\n", .{text});
    }
    const Result = struct { exitCode: i32 = 0, stdout: Bytes = "", stderr: Bytes = "" };
    const parsed = try std.json.parseFromSliceLeaky(Result, arena, result.ptr.?[0..result.len], .{ .ignore_unknown_fields = true });
    const tail = parsed.stderr[parsed.stderr.len -| 300..];
    const flat = try arena.dupe(u8, tail);
    for (flat) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    return arena.print("{s}\n\x1eDONE exit {d} {s}\n", .{ parsed.stdout, parsed.exitCode, flat });
}

/// The child's side: seed a sandbox, run one module and write its lines to `out_path`.
/// numpy's extension initializes once per process, so each module runs in its own process.
fn childMain(io: std.Io, arena: Allocator, root: Bytes, site: Bytes, trees: Bytes, module: Bytes, out_path: Bytes) !void {
    const host: Host = .{ .size = @sizeOf(Host) };
    var sandbox: ?*Sandbox = null;
    if (zembed_sandbox_create(str(options_json), &host, &sandbox) != 0) return error.Create;
    var seeder: Seeder = .{ .io = io, .arena = arena, .sandbox = sandbox.? };
    var seeded: u32 = 0;
    for (packages) |p| seeded += try seeder.tree(site, p, &anyFile);
    for ([_]Bytes{ "numpy", "pandas" }) |p| seeded += try seeder.tree(trees, p, &testFile);
    assert(seeded > 0);
    const runner = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ root, "runner.py" }), arena, .limited(1 << 20));
    var out_buf: Buf = .{};
    const code = zembed_sandbox_fs_bytes(sandbox.?, str("writeFile"), str("{\"path\":\"/work/runner.py\"}"), str(runner), &out_buf);
    zembed_free(out_buf);
    if (code != 0) return error.Seed;
    const text = try runModule(arena, sandbox.?, module);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = text });
}

/// A module still running after this is killed, and none of its tests pass.
const module_timeout_ms = 600_000;
const poll_ms = 100;

/// Run `module` in a child process and record each test that passed.
fn runChild(io: std.Io, arena: Allocator, self_path: Bytes, o: Options, module: Bytes, work: Bytes, out: *Outcome) !void {
    const file = try arena.print("{s}/{x}", .{ work, std.hash.Wyhash.hash(0, module) });
    const child = try std.process.spawn(io, .{
        .argv = &.{ self_path, "--module", o.root, o.site, o.tests, module, file },
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;
    var status: c_int = 0;
    var ticks: u32 = 0;
    while (std.c.waitpid(pid, &status, 1) != pid) : (ticks += 1) {
        if (ticks * poll_ms >= module_timeout_ms) {
            std.posix.kill(-pid, .KILL) catch {};
            _ = std.c.waitpid(pid, &status, 0);
            try out.errors.append(arena, try arena.print("{s}: timed out", .{module}));
            return;
        }
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 26)) catch "";
    var done = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 2 or line[0] != 0x1e) continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const kind = line[1..space];
        const rest = line[space + 1 ..];
        const id = rest[0 .. std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len];
        if (std.mem.eql(u8, kind, "PASS") or std.mem.eql(u8, kind, "XPASS")) try out.passed.put(arena, id, {});
        if (std.mem.eql(u8, kind, "DONE")) {
            done = true;
            if (!std.mem.startsWith(u8, rest, "exit 0")) try out.errors.append(arena, try arena.print("{s}: {s}", .{ module, rest }));
        }
    }
    if (!done) try out.errors.append(arena, try arena.print("{s}: crashed with status {d}", .{ module, status }));
    std.debug.print("{s}: {d} ms\n", .{ module, ticks * poll_ms });
}

fn readLines(io: std.Io, arena: Allocator, path: Bytes) ![]const Bytes {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    var lines: std.ArrayList(Bytes) = .empty;
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \r");
        if (t.len == 0 or t[0] == '#') continue;
        try lines.append(arena, t);
    }
    return lines.items;
}

/// The test module of a test id, the path before its first `::`.
fn moduleOf(id: Bytes) Bytes {
    const end = std.mem.indexOf(u8, id, "::") orelse id.len;
    assert(end <= id.len);
    return id[0..end];
}

const Options = struct {
    root: Bytes,
    site: Bytes,
    tests: Bytes,
    update: bool = false,
    only: Bytes = "",
    shard_k: u32 = 0,
    shard_n: u32 = 1,
};

fn parseArgs(args: []const [:0]const u8) !Options {
    if (args.len < 4) return error.Usage;
    var o: Options = .{ .root = args[1], .site = args[2], .tests = args[3] };
    var i: usize = 4;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--update")) {
            o.update = true;
        } else if (std.mem.eql(u8, a, "--only") and i + 1 < args.len) {
            i += 1;
            o.only = args[i];
        } else if (std.mem.eql(u8, a, "--shard") and i + 1 < args.len) {
            i += 1;
            const slash = std.mem.indexOfScalar(u8, args[i], '/') orelse return error.Usage;
            o.shard_k = try std.fmt.parseInt(u32, args[i][0..slash], 10);
            o.shard_n = try std.fmt.parseInt(u32, args[i][slash + 1 ..], 10);
        } else return error.Usage;
    }
    if (o.shard_k >= o.shard_n) return error.Usage;
    return o;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 7 and std.mem.eql(u8, args[1], "--module")) return childMain(io, arena, args[2], args[3], args[4], args[5], args[6]);
    const o = try parseArgs(args);
    var names: std.ArrayList(Bytes) = .empty;
    const all = try readLines(io, arena, try std.fs.path.join(arena, &.{ o.root, "modules.txt" }));
    for (all, 0..) |m, n| {
        if (n % o.shard_n != o.shard_k) continue;
        var prefixes = std.mem.splitScalar(u8, o.only, ',');
        while (prefixes.next()) |prefix| {
            if (!std.mem.startsWith(u8, m, prefix)) continue;
            try names.append(arena, m);
            break;
        }
    }
    const self_path = try std.process.executablePathAlloc(io, arena);
    // Each run owns its output directory, so two runs on one machine keep their results.
    const work = try arena.print("/tmp/zembed-pyext-out-{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, work) catch {};
    try std.Io.Dir.cwd().createDirPath(io, work);
    defer std.Io.Dir.cwd().deleteTree(io, work) catch {};
    var out: Outcome = .{};
    for (names.items) |m| try runChild(io, arena, self_path, o, m, work, &out);
    try report(io, arena, o, names.items, &out);
}

fn lessThan(_: void, x: Bytes, y: Bytes) bool {
    return std.mem.lessThan(u8, x, y);
}

fn report(io: std.Io, arena: Allocator, o: Options, names: []const Bytes, out: *const Outcome) !void {
    var ran: std.StringHashMapUnmanaged(void) = .empty;
    for (names) |n| try ran.put(arena, n, {});
    const target = try readLines(io, arena, try std.fs.path.join(arena, &.{ o.root, "cpython-passing.txt" }));
    const listed = try readLines(io, arena, try std.fs.path.join(arena, &.{ o.root, "expected-failures.txt" }));
    var listed_set: std.StringHashMapUnmanaged(void) = .empty;
    for (listed) |l| try listed_set.put(arena, l, {});
    var failing: std.ArrayList(Bytes) = .empty;
    var pass: u32 = 0;
    var total: u32 = 0;
    var surprises: u32 = 0;
    for (target) |id| {
        if (!ran.contains(moduleOf(id))) continue;
        total += 1;
        if (out.passed.contains(id)) {
            pass += 1;
            if (listed_set.contains(id) and !o.update) {
                surprises += 1;
                std.debug.print("now passes, remove from expected-failures.txt: {s}\n", .{id});
            }
        } else {
            try failing.append(arena, id);
            if (!listed_set.contains(id) and !o.update) {
                surprises += 1;
                std.debug.print("regressed: {s}\n", .{id});
            }
        }
    }
    for (out.errors.items) |e| std.debug.print("module error: {s}\n", .{e});
    std.debug.print("passes {d} of {d} tests that CPython 3.15 passes\n", .{ pass, total });
    if (o.update) return update(io, arena, o, &ran, listed, failing.items, target.len);
    if (surprises > 0) return error.Surprises;
}

/// Rewrite the expected failures of the modules that ran, keeping the others, and the score.
fn update(io: std.Io, arena: Allocator, o: Options, ran: *const std.StringHashMapUnmanaged(void), listed: []const Bytes, failing: []const Bytes, total: usize) !void {
    var kept: std.ArrayList(Bytes) = .empty;
    for (listed) |id| if (!ran.contains(moduleOf(id))) try kept.append(arena, id);
    try kept.appendSlice(arena, failing);
    std.mem.sort(Bytes, kept.items, {}, lessThan);
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(arena, "# CPython-passing tests that fail on Zembed (tools/pyext.zig).\n");
    for (kept.items) |id| try list.print(arena, "{s}\n", .{id});
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ o.root, "expected-failures.txt" }), .data = list.items });
    assert(kept.items.len <= total);
    const score = try arena.print(
        \\# numpy and pandas tests
        \\
        \\Zembed passes {d} of the {d} numpy 2.5.5 and pandas 3.1.1 tests that CPython 3.15 passes.
        \\
    , .{ total - kept.items.len, total });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ o.root, "score.md" }), .data = score });
}
