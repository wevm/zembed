//! Deterministic simulation of the shell's processes (`src/shell/jobs.zig`) and of the volume
//! it writes (`src/files/volume.zig`), one seed per generated script.
//!
//! Each seed generates a bash script from blocks whose output bash defines: background jobs
//! that write files, `wait` for chosen pids and `wait -n`, `kill` with a signal, `timeout`,
//! a trapped signal, jobs ordered by `sleep`, a pipeline and `PIPESTATUS`, a command
//! substitution that a job still writes, jobs that compute beside the main shell, a wait
//! for a job that already ended before a later sleep, and file commands. The generator
//! writes the output bash prints beside the script, and `shell_sim print` writes both, so a
//! run of bash 5.3.9 checks the expectation.
//!
//! The sim runs the script once in the shipped order, as the reference, then again under
//! seeded schedules: the root declares `shell_schedule`, so the kernel draws which ready
//! process runs and how many steps it takes before it yields. Then it runs the script under
//! a schedule and one volume fault: the root declares `volume_fault`, so the volume fails
//! one drawn call that writes with an I/O error or a refused permission. Last it runs the
//! script after a pipeline of a drawn size under a drawn memory of 8 to 24 MiB, whose pipes
//! each hold an eighth of it. Its writer is `seq` or a loop of 1 KiB lines.
//!
//! Checks:
//! - **Expected.** The reference prints what bash prints and exits 0.
//! - **Equal runs.** Each schedule prints the reference's output and errors, exits with its
//!   status, and leaves the same files with the same bytes.
//! - **Reported faults.** A faulted run whose output or files differ from the reference's
//!   writes the fault's `strerror` text on standard error, as bash reports a failed call.
//! - **Bounded.** The run with a drawn memory prints what bash prints, or ends at its memory
//!   bound with status 2, `out of memory` and `limited` set. It never prints a shorter count.
//!   A loop or `seq` whose reader takes each line as it comes (a `read` loop, `wc`, `grep`
//!   or `head`, directly or through `cat`) parks on the full pipe, so its count always
//!   prints, even when the script after it meets the bound.
//! - **No leaks.** Every run frees all it allocated (`std.heap.SafeAllocator`), leaves no
//!   job running (`jobs -rp`), and leaves a volume whose every listed entry answers `lstat`.
//!
//! Usage: shell_sim [first_seed] [count], or shell_sim print first_seed count.
const std = @import("std");
const shell = @import("shell");
const files = @import("files");
const assert = std.debug.assert;
const Bytes = []const u8;

/// Schedules each seed runs against its reference.
const schedules = 4;
/// Faulted runs each seed makes.
const faulted = 3;
const fuel = 20_000_000;
const memory = 64 << 20;
const max_blocks = 7;
const access: files.Access = .{ .cwd = "/work", .read = "/work", .write = "/work" };
const env = [_]shell.Entry{
    .{ .name = "PATH", .value = "/usr/local/bin:/usr/bin:/bin" },
    .{ .name = "HOME", .value = "/work" },
    .{ .name = "TZ", .value = "UTC" },
    .{ .name = "LC_ALL", .value = "C" },
};

/// The state the hooks read. The kernel and the volume call them from one thread.
const Chaos = struct {
    random: ?std.Random.DefaultPrng = null,
    limit: u32 = 4096,
    /// The write calls left before the fault, or null for none.
    fault_in: ?u32 = null,
    fault: files.Error = error.Storage,
    /// Write calls the volume met since the run started.
    writes: u32 = 0,
    armed: bool = false,
};

var chaos: Chaos = .{};

/// The schedule the kernel consults (`src/shell/jobs.zig`).
pub const shell_schedule = struct {
    /// Returns which of `n` ready processes runs next, and draws the steps it takes. Null
    /// keeps the shipped order, as the reference runs.
    pub fn pick(n: u32) ?u32 {
        assert(n > 0);
        const r = if (chaos.random) |*prng| prng else return null;
        chaos.limit = switch (r.random().uintLessThan(u32, 4)) {
            0 => 1 + r.random().uintLessThan(u32, 8),
            1 => 1 + r.random().uintLessThan(u32, 256),
            else => 1 + r.random().uintLessThan(u32, 4096),
        };
        const i = r.random().uintLessThan(u32, n);
        assert(i < n);
        return i;
    }

    /// Returns the steps the running process takes before it yields.
    pub fn quantum() u32 {
        assert(chaos.limit > 0);
        assert(chaos.limit <= 4096);
        return if (chaos.random == null) 4096 else chaos.limit;
    }
};

/// The fault the volume consults (`src/files/volume.zig`).
pub const volume_fault = struct {
    /// Returns the error a call fails with, or null to run it.
    pub fn hit(op: files.Operation) ?files.Error {
        if (!chaos.armed or !writes(op)) return null;
        chaos.writes += 1;
        const left = chaos.fault_in orelse return null;
        // A descriptor keeps the access it opened with, so only an open, a rename, or a
        // removal meets a mode that changed. Any call may meet a failing disk.
        if (chaos.fault == error.Denied and op == .append) return null;
        if (left > 0) {
            chaos.fault_in = left - 1;
            return null;
        }
        chaos.fault_in = null;
        assert(chaos.fault_in == null);
        return chaos.fault;
    }
};

fn writes(op: files.Operation) bool {
    return switch (op) {
        .scope, .read, .text, .stat, .lstat, .list, .readlink, .glob => false,
        else => true,
    };
}

/// A generated script and the output bash prints for it.
const Case = struct { script: Bytes, expected: Bytes };

/// The outcome of one run: what it printed, its status, and the files it left.
const Outcome = struct {
    stdout: Bytes,
    stderr: Bytes,
    status: u8,
    tree: Bytes,
    writes: u32,
    limited: bool,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const print = args.len > 1 and std.mem.eql(u8, args[1], "print");
    const at: u32 = @intFromBool(print);
    const first = if (args.len > 1 + at) try std.fmt.parseInt(u64, args[1 + at], 10) else 0;
    const seeds = if (args.len > 2 + at) try std.fmt.parseInt(u64, args[2 + at], 10) else 100;
    assert(seeds > 0);
    var totals: Totals = .{};
    for (first..first + seeds) |seed| {
        var case_arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer case_arena.deinit();
        const case = try generate(case_arena.allocator(), seed);
        if (print) {
            std.debug.print("#%%SEED {d}\n{s}#%%EXPECTED\n{s}#%%END\n", .{
                seed, case.script, case.expected,
            });
            continue;
        }
        runSeed(case_arena.allocator(), seed, case, &totals) catch |err| {
            std.debug.print("shell sim: seed {d} failed: {t}\n{s}", .{ seed, err, case.script });
            std.process.exit(1);
        };
    }
    if (print) return;
    std.debug.print(
        "shell sim: {d} seeds from {d}, 0 failures, {d} schedules, {d} faults, " ++
            "{d} faults that changed the outcome, {d} bounded runs, {d} at their bound\n",
        .{
            seeds,          first,          totals.schedules, totals.faults,
            totals.visible, totals.bounded, totals.limited,
        },
    );
}

const Totals = struct {
    schedules: u64 = 0,
    faults: u64 = 0,
    visible: u64 = 0,
    bounded: u64 = 0,
    limited: u64 = 0,
};

fn runSeed(a: std.mem.Allocator, seed: u64, case: Case, totals: *Totals) !void {
    assert(case.script.len > 0);
    assert(case.expected.len > 0);
    chaos = .{};
    const reference = try runOnce(a, case.script, memory);
    if (reference.status != 0 or !std.mem.eql(u8, reference.stdout, case.expected)) {
        std.debug.print("expected:\n{s}reference:\n{s}{s}status {d}\n", .{
            case.expected, reference.stdout, reference.stderr, reference.status,
        });
        return error.Expected;
    }
    for (0..schedules) |i| {
        chaos = .{ .random = .init(seed *% 0x9e3779b97f4a7c15 +% i) };
        const run = try runOnce(a, case.script, memory);
        totals.schedules += 1;
        if (!same(reference, run)) {
            std.debug.print("schedule {d}:\n{s}{s}status {d}\n", .{
                i, run.stdout, run.stderr, run.status,
            });
            return error.Schedule;
        }
    }
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed_fa17);
    for (0..faulted) |i| {
        const at = prng.random().uintLessThan(u32, @max(reference.writes, 1));
        const err: files.Error = if (prng.random().boolean()) error.Storage else error.Denied;
        chaos = .{ .random = .init(seed +% i), .fault_in = at, .fault = err };
        const run = try runOnce(a, case.script, memory);
        totals.faults += 1;
        if (same(reference, run)) continue;
        totals.visible += 1;
        const text = if (err == error.Storage) "Input/output error" else "Permission denied";
        if (std.mem.find(u8, run.stderr, text) == null) {
            std.debug.print("fault {t} at write {d}, unreported:\n{s}{s}\n", .{
                err, at, run.stdout, run.stderr,
            });
            return error.Unreported;
        }
    }
    try bounded(a, seed, case, totals);
}

/// Runs the script after a pipeline of a drawn size, under a drawn memory and schedule. The
/// pipeline's reader reads all its writer wrote, so its count shows whether a pipe dropped
/// the end of the stream.
fn bounded(a: std.mem.Allocator, seed: u64, case: Case, totals: *Totals) !void {
    var prng: std.Random.DefaultPrng = .init(seed ^ 0xb0_0d_ed);
    const r = prng.random();
    // A loop of 1 KiB lines and `seq` each run as a process that parks on a full pipe.
    const loop = r.boolean();
    const lines = 1 + r.uintLessThan(u32, if (loop) 4_000 else 500_000);
    const writer = if (loop)
        try a.print("l=$(printf %01023d 0); for ((i=1;i<={d};i++)); do echo $l; done", .{lines})
    else
        try a.print("seq {d}", .{lines});
    // `tac` and a `tail -c` window past the stream read all they receive before they write, so
    // SIGPIPE ends them with a wrong prefix. `command` keeps `tail` in the shell, so only the
    // check that follows a stage there fails its cut stream.
    const counter = "{ while read -r x; do n=$((n+1)); done; echo $n; }";
    const readers = [_]Bytes{
        "wc -l",
        "cat | wc -l",
        "tac | head -1",
        counter,
        "cat | " ++ counter,
        "grep -c .",
        "head -n 999999999 | grep -c ''",
        "cat | head -c 999999999 | wc -l",
        "tail -n 1",
        "tail -n +1 | wc -l",
        "command tail -c 999999999 | wc -l",
    };
    const reader = readers[r.uintLessThan(u32, readers.len)];
    const script = try a.print("{s} | {s}\n{s}", .{ writer, reader, case.script });
    const zeros = try a.alloc(u8, 1023);
    @memset(zeros, '0');
    const last = if (loop) zeros else try a.print("{d}", .{lines});
    // `tail -n 1` prints the last line as `tac | head -1` does, from a window in its pipe.
    const tac = reader.ptr == readers[2].ptr;
    const ends = tac or reader.ptr == readers[8].ptr;
    const expected = if (ends)
        try a.print("{s}\n{s}", .{ last, case.expected })
    else
        try a.print("{d}\n{s}", .{ lines, case.expected });
    // A reader that takes each line as it comes drains the pipe, so the writer never fills
    // it, and `cat` and `head` pass on what they read without waiting for the end.
    // `tail -c` with a window past the stream holds all of it, as `tac` does.
    const streams = !tac and reader.ptr != readers[10].ptr;
    // A utility reserves 4 MiB of scratch, so 8 MiB is the least that runs one.
    const small = (8 + r.uintLessThan(u32, 17)) << 20;
    chaos = .{ .random = .init(seed ^ 0x5ca1e) };
    const run = try runOnce(a, script, small);
    totals.bounded += 1;
    // The script after the pipeline can meet the bound on its own.
    const count = if (ends) try a.print("{s}\n", .{last}) else try a.print("{d}\n", .{lines});
    const counted = !streams or std.mem.startsWith(u8, run.stdout, count);
    if (run.limited and counted) {
        totals.limited += 1;
        const message = "out of memory\n";
        if (run.status == 2 and std.mem.endsWith(u8, run.stderr, message)) return;
    } else if (run.status == 0 and std.mem.eql(u8, run.stdout, expected)) return;
    std.debug.print("bounded at {d} bytes:\n{s}{s}status {d}\n", .{
        small, run.stdout, run.stderr, run.status,
    });
    return error.Bounded;
}

fn same(x: Outcome, y: Outcome) bool {
    assert(x.tree.len > 0);
    assert(y.tree.len > 0);
    return x.status == y.status and std.mem.eql(u8, x.stdout, y.stdout) and
        std.mem.eql(u8, x.stderr, y.stderr) and std.mem.eql(u8, x.tree, y.tree);
}

/// Runs `script` on a fresh volume and returns its outcome, copied into `a`.
fn runOnce(a: std.mem.Allocator, script: Bytes, bytes: u32) !Outcome {
    assert(script.len > 0);
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = safe.allocator();
    const outcome = outcome: {
        var volume = files.Volume.init(gpa);
        defer volume.deinit();
        volume.now = 1_767_225_600 * std.time.ns_per_s;
        _ = try volume.apply(access, .{ .op = .mkdir, .path = "/work/tmp", .whole = true });
        chaos.writes = 0;
        chaos.armed = true;
        defer chaos.armed = false;
        var result = try shell.process(gpa, .{
            .argv = &.{ "-c", script },
            .name = "bash",
            .stdin = "",
            .env = &env,
            .tree = &volume,
            .access = access,
            .tmp = "/work/tmp",
            .fuel = fuel,
            .memory = bytes,
        });
        defer result.deinit();
        break :outcome Outcome{
            .stdout = try a.dupe(u8, result.stdout),
            .stderr = try a.dupe(u8, result.stderr),
            .status = result.exit_code,
            .tree = try listing(a, &volume),
            .writes = chaos.writes,
            .limited = result.limited,
        };
    };
    if (safe.deinit() != 0) return error.Leak;
    assert(outcome.tree.len > 0);
    return outcome;
}

/// Returns every entry under `/work`, sorted, with its mode and a file's bytes. Each name a
/// directory lists must answer `lstat`, so a run that leaves a dangling name fails.
fn listing(a: std.mem.Allocator, volume: *files.Volume) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var pending: std.ArrayList(Bytes) = .empty;
    try pending.append(a, "/work");
    var seen: u32 = 0;
    while (pending.pop()) |dir| {
        const reply = try volume.apply(access, .{ .op = .list, .path = dir });
        var names: std.ArrayList(Bytes) = .empty;
        if (reply.count > 0) {
            var it = std.mem.splitScalar(u8, try a.dupe(u8, reply.data), 0);
            while (it.next()) |name| try names.append(a, name);
        }
        std.mem.sort(Bytes, names.items, {}, less);
        for (names.items) |name| {
            seen += 1;
            if (seen > 10_000) return error.TooManyEntries;
            const full = try a.print("{s}/{s}", .{ dir, name });
            const st = try volume.apply(access, .{ .op = .lstat, .path = full });
            try out.print(a, "{s} {o}\n", .{ full, st.meta.mode });
            if (st.meta.mode & files.mode_type == files.mode_directory) {
                try pending.append(a, full);
            } else if (st.meta.mode & files.mode_type == files.mode_file) {
                const data = try volume.apply(access, .{ .op = .read, .path = full, .end = 1 << 20 });
                try out.print(a, "{s}\n", .{data.data});
            }
        }
    }
    try out.appendSlice(a, "end\n");
    assert(out.items.len > 0);
    return out.items;
}

fn less(_: void, x: Bytes, y: Bytes) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// The script and the expected output under construction.
const Gen = struct {
    a: std.mem.Allocator,
    r: std.Random,
    script: std.ArrayList(u8) = .empty,
    expected: std.ArrayList(u8) = .empty,
    /// The block's number, which names its files and variables.
    b: u32 = 0,

    fn line(g: *Gen, comptime fmt: Bytes, args: anytype) !void {
        try g.script.print(g.a, fmt ++ "\n", args);
    }

    fn want(g: *Gen, comptime fmt: Bytes, args: anytype) !void {
        try g.expected.print(g.a, fmt ++ "\n", args);
    }

    fn below(g: *Gen, n: u32) u32 {
        assert(n > 0);
        return g.r.uintLessThan(u32, n);
    }
};

fn generate(a: std.mem.Allocator, seed: u64) !Case {
    var prng: std.Random.DefaultPrng = .init(seed);
    var g: Gen = .{ .a = a, .r = prng.random() };
    try g.line("mkdir -p d", .{});
    const exit_trap = g.below(2) == 0;
    if (exit_trap) try g.line("trap 'echo bye' EXIT", .{});
    const count = 2 + g.below(max_blocks - 1);
    for (0..count) |i| {
        g.b = @intCast(i);
        switch (g.below(11)) {
            0 => try writers(&g),
            1 => try statuses(&g),
            2 => try kills(&g),
            3 => try timeouts(&g),
            4 => try traps(&g),
            5 => try sleepers(&g),
            6 => try pipeline(&g),
            7 => try waitAny(&g),
            8 => try computes(&g),
            9 => try clock(&g),
            else => try fileCommands(&g),
        }
    }
    try g.line("jobs -rp > d/jobs; echo \"jobs=$(wc -l < d/jobs)\"", .{});
    try g.want("jobs=0", .{});
    if (exit_trap) try g.want("bye", .{});
    assert(g.script.items.len > 0);
    return .{ .script = g.script.items, .expected = g.expected.items };
}

/// Jobs that each write lines to a file of their own, then a `wait` for all.
fn writers(g: *Gen) !void {
    const jobs = 1 + g.below(4);
    var lines: [4]u32 = undefined;
    for (lines[0..jobs], 1..) |*n, i| {
        n.* = 1 + g.below(5);
        try g.line("(for j in $(seq {d}); do echo w{d}.{d}.$j; done > d/w{d}.{d}) &", .{
            n.*, g.b, i, g.b, i,
        });
    }
    try g.line("wait", .{});
    try g.script.appendSlice(g.a, "cat");
    for (1..jobs + 1) |i| try g.script.print(g.a, " d/w{d}.{d}", .{ g.b, i });
    try g.script.append(g.a, '\n');
    for (lines[0..jobs], 1..) |n, i| {
        for (1..n + 1) |j| try g.want("w{d}.{d}.{d}", .{ g.b, i, j });
    }
    assert(jobs > 0);
}

/// Jobs that end with drawn statuses after drawn sleeps, each waited for by pid.
fn statuses(g: *Gen) !void {
    const jobs = 1 + g.below(3);
    var codes: [3]u32 = undefined;
    for (codes[0..jobs], 0..) |*code, i| {
        code.* = g.below(256);
        // A job without a sleep may end before its wait starts, so the wait takes the
        // status at once, or after it starts, so the kernel completes the wait.
        const pause = g.below(3);
        if (pause == 0) {
            try g.line("(exit {d}) & p{d}x{d}=$!", .{ code.*, g.b, i });
        } else try g.line("(sleep 0.{d}; exit {d}) & p{d}x{d}=$!", .{ pause, code.*, g.b, i });
    }
    // The waits go in a drawn order, so a job may end before or after its wait starts.
    var order: [3]u32 = .{ 0, 1, 2 };
    g.r.shuffle(u32, order[0..jobs]);
    for (order[0..jobs]) |i| {
        try g.line("wait $p{d}x{d}; echo \"s{d}.{d}=$?\"", .{ g.b, i, g.b, i });
        try g.want("s{d}.{d}={d}", .{ g.b, i, codes[i] });
    }
    assert(jobs <= 3);
}

/// A sleeping job that a signal ends, and the status its `wait` returns.
fn kills(g: *Gen) !void {
    const Signal = struct { name: Bytes, number: u32 };
    const signals = [_]Signal{
        .{ .name = "TERM", .number = 15 }, .{ .name = "KILL", .number = 9 },
        .{ .name = "HUP", .number = 1 },   .{ .name = "USR1", .number = 10 },
        .{ .name = "USR2", .number = 12 }, .{ .name = "ALRM", .number = 14 },
    };
    const s = signals[g.below(signals.len)];
    const flag = if (g.below(2) == 0) "-s " else "-";
    // The pause lets bash's child start `sleep`: a signal before that reaches a copy of
    // the shell, which runs its EXIT trap.
    try g.line("sleep 9 & k{d}=$!; sleep 0.1; kill {s}{s} $k{d}; wait $k{d}; echo \"k{d}=$?\"", .{
        g.b, flag, s.name, g.b, g.b, g.b,
    });
    try g.want("k{d}={d}", .{ g.b, 128 + s.number });
    assert(s.number < 32);
}

/// `timeout` over a `sleep` that ends before or after it.
fn timeouts(g: *Gen) !void {
    const limits = [_]u32{ 1, 3, 5 };
    const limit = limits[g.below(3)];
    var length = limits[g.below(3)];
    if (length == limit) length += 1;
    try g.line("timeout 0.{d} sleep 0.{d}; echo \"t{d}=$?\"", .{ limit, length, g.b });
    try g.want("t{d}={d}", .{ g.b, @as(u32, if (limit < length) 124 else 0) });
    assert(limit != length);
}

/// A signal the shell traps and sends itself. A job that signals the shell while it waits
/// is left out: bash 5.3.9 then loops in a later `wait` with `pid N is not a child`.
fn traps(g: *Gen) !void {
    try g.line("trap 'echo trap{d}' USR1", .{g.b});
    try g.line("kill -USR1 $$", .{});
    try g.line("echo after{d}; trap - USR1", .{g.b});
    try g.want("trap{d}", .{g.b});
    try g.want("after{d}", .{g.b});
    assert(g.expected.items.len > 0);
}

/// Jobs whose distinct sleeps order the lines they append to one file.
fn sleepers(g: *Gen) !void {
    var times: [4]u32 = .{ 1, 2, 3, 4 };
    g.r.shuffle(u32, &times);
    const jobs = 2 + g.below(3);
    for (times[0..jobs]) |t| {
        try g.line("(sleep 0.{d}; echo o{d}.{d} >> d/o{d}) &", .{ t, g.b, t, g.b });
    }
    try g.line("wait; cat d/o{d}", .{g.b});
    std.mem.sort(u32, times[0..jobs], {}, std.sort.asc(u32));
    for (times[0..jobs]) |t| try g.want("o{d}.{d}", .{ g.b, t });
    assert(jobs >= 2);
}

/// A pipeline of utilities and the statuses of its stages.
fn pipeline(g: *Gen) !void {
    const n = 1 + g.below(50);
    const h = 1 + g.below(n);
    try g.line("seq {d} | sort -rn | head -{d} | tr '\\n' ' '; echo \"p{d}=${{PIPESTATUS[*]}}\"", .{
        n, h, g.b,
    });
    var i: u32 = n;
    while (i > n - h) : (i -= 1) try g.expected.print(g.a, "{d} ", .{i});
    try g.want("p{d}=0 0 0 0", .{g.b});
    assert(h <= n);
}

/// `wait -n` over two jobs whose sleeps order their ends.
fn waitAny(g: *Gen) !void {
    const first = g.below(256);
    const second = g.below(256);
    const short = 1 + g.below(2);
    try g.line("(sleep 0.{d}; exit {d}) & (sleep 0.{d}; exit {d}) &", .{
        short + 2, second, short, first,
    });
    // bash keeps an ended job listed after `wait` until `jobs` reports it, and `wait -n`
    // would return that job's status, so `jobs` clears the table first.
    try g.line("jobs >/dev/null; wait -n; echo \"n{d}=$?\"; wait", .{g.b});
    try g.want("n{d}={d}", .{ g.b, first });
    assert(short + 2 > short);
}

/// A job that counts beside the main shell, so each takes many quanta, and a substitution
/// that a job still writes when its command ends.
fn computes(g: *Gen) !void {
    const n = 50 + g.below(1500);
    const m = 50 + g.below(1500);
    try g.line("(i=0; while [ $i -lt {d} ]; do i=$((i+1)); done; echo $i > d/c{d}) &", .{
        n, g.b,
    });
    try g.line("j=0; while [ $j -lt {d} ]; do j=$((j+1)); done; wait", .{m});
    try g.line("echo \"c{d}=$(cat d/c{d}) $j\"", .{ g.b, g.b });
    try g.want("c{d}={d} {d}", .{ g.b, n, m });
    try g.line("v{d}=$( (sleep 0.1; echo late) & echo early ); echo \"$v{d}\"", .{ g.b, g.b });
    try g.want("early\nlate", .{});
    assert(n >= 50);
}

/// A wait for a job that already ended, which leaves the shell's clock where it was, so a
/// later sleep still ends after an older job's.
fn clock(g: *Gen) !void {
    try g.line("(sleep 0.3; echo late{d} >> d/t{d}) &", .{ g.b, g.b });
    try g.line("(exit 0) & q{d}=$!", .{g.b});
    try g.line("sleep 0.2; wait $q{d}; sleep 0.2; echo mid{d} >> d/t{d}", .{ g.b, g.b, g.b });
    try g.line("wait; cat d/t{d}", .{g.b});
    try g.want("late{d}", .{g.b});
    try g.want("mid{d}", .{g.b});
    assert(g.expected.items.len > 0);
}

/// File commands and their statuses, which a volume fault changes.
fn fileCommands(g: *Gen) !void {
    const b = g.b;
    try g.line("echo data{d} > d/f{d}; echo \"f{d}=$?\"", .{ b, b, b });
    try g.line("cp d/f{d} d/g{d}; echo \"cp{d}=$?\"; mv d/g{d} d/h{d}; echo \"mv{d}=$?\"", .{
        b, b, b, b, b, b,
    });
    try g.line("cat d/h{d}; echo more >> d/h{d}; rm d/h{d}; echo \"rm{d}=$?\"", .{ b, b, b, b });
    try g.line("mkdir d/m{d} && touch d/m{d}/t && ls d/m{d}", .{ b, b, b });
    for ([_]Bytes{ "f", "cp", "mv" }) |name| try g.want("{s}{d}=0", .{ name, b });
    try g.want("data{d}", .{b});
    try g.want("rm{d}=0", .{b});
    try g.want("t", .{});
    assert(g.expected.items.len > 0);
}
