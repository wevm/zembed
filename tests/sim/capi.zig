//! A simulation of the C API bridge (specs/python/001-c-api) on a Python core that links
//! the test extension of tests/python/capi/ext. Each seed generates a script of calls into
//! the extension: callbacks that allocate, objects C holds across collections, a C type, a
//! heap type, exceptions both ways, and a counter of C calls. It runs a reference, then
//! repeats the script under drawn schedules: fuel slices, collections between slices, a
//! small guest heap that collects inside nested runs, C heap allocation failures and a
//! small C heap. Every check is a property:
//! - Equal runs: a schedule with room and no fault prints what the reference printed, so an
//!   object C held across collections reads the same (law X1), and the counter of C calls
//!   reads the same however often an instruction reran (law X4).
//! - No run prints `recalled`: a callback inside C asks for a thread switch and collects, and
//!   the C call's count shows it ran once (law X4). Schedules draw the preemption slice too.
//! - The bridge verifies after every slice: each mirror has a C reference (X3) and a handle
//!   that names the guest cell of its identity (X1, X2), no C frame is open at a pause (X5),
//!   and the C heap stays in its buffer with its block links intact (X7).
//! - A run with room and no fault prints no `leaked`: a list that holds itself and nodes that
//!   hold each other, once C dropped them, die within three full collections (law X3).
//! - The guest heap verifies after each collection between slices.
//! - A machine that loaded the extension refuses its image (X6).
//! - A schedule with a fault ends with a status, never a crash.
//!
//! Usage: capi_sim <first seed> <count> [--trace]
const std = @import("std");
const python = @import("python");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Fuel for one run, far above what any script spends.
const run_fuel: u64 = 2_000_000_000;
/// Schedules per seed after the reference.
const schedules = 3;
/// The mark stack, in offsets.
const mark_slots = 1 << 16;

/// The snippets a script draws from, each with up to three integers `{0}` to `{2}`. Every snippet
/// prints, so a difference in its effect shows in the output.
const snippets = [_][]const u8{
    "print(t.add({0}, {1}))\n",
    "print(len(t.map_calls(lambda i: [i] * {0}, {1})), t.tick())\n",
    "t.hold([{0}, 'x' * {1}])\njunk = [bytes({2}) for _ in range(200)]\nprint(t.held())\n",
    "c = t.Counter({0}, step={1})\nprint(c, list(c), c + {2})\n",
    "p = t.Point({0}, {1})\nprint(p.norm2(), p == t.Point({2}, 0))\n",
    "print(t.catch_call(lambda: {0} // 0))\n",
    "import gc\nn0 = t.tick()\nt.map_calls(lambda i: (t.tick(), [0] * {0}, i % 5 or gc.collect())[0], {1})\nprint(t.tick() - n0 == {1} + 1)\n",
    "t.hold([str(i) * 2 for i in range(300 + {0})])\njunk = [bytes(64) for _ in range({1} * 50)]\nimport gc\ngc.collect()\nprint(len(t.held()), t.held()[-{2}])\n",
    "print(t.describe({{'a': {0}, 'b': {1}}}), t.describe([{2}]))\n",
    "print(t.greet('n{0}', times={1}), t.sum_fast(*range({2})))\n",
    "import gc\ngc.collect()\nprint(t.held(), t.tick())\n",
    "try:\n    t.call_with(lambda x: [x] * {0} + 1, {1})\nexcept TypeError as e:\n    print('TypeError', e)\n",
    "t.release()\nprint(t.held(), t.kw_fast({0}, a={1}))\n",
    "import weakref, gc\nclass P: pass\np = P()\nloop = [p, 'x' * {0}]\nloop.append(loop)\nt.hold((loop, {1}))\nt.release()\nr = weakref.ref(p)\ndel p, loop\nfor _ in range(3): gc.collect()\nprint('leaked' if r() is not None else 'freed')\n",
    "import weakref, gc\nclass P: pass\np = P()\na = t.Node()\nb = t.Node(a)\na.value = [b, p, {0}]\nb.value = (a, b) if {2} % 2 else a\nr = weakref.ref(p)\ndel a, b, p\nfor _ in range(3): gc.collect()\nprint('leaked' if r() is not None else 'freed')\n",
    "import threading, _thread, gc\nw = threading.Thread(target=lambda: sum(range({0} * 10)))\nw.start()\nn0 = t.tick()\nt.call_with(lambda x: (t.tick(), _thread._yield(), [0] * x, gc.collect()), {1})\nprint('once' if t.tick() - n0 == 2 else 'recalled')\nw.join()\n",
};

/// One schedule's draws.
const Schedule = struct {
    slice: u64,
    /// Collect between slices one time in this many, or never at 0.
    collect_every: u32,
    memory: usize,
    c_heap: usize,
    /// Fail C heap allocations after this many, or never at 0.
    fail_after: u64,
    /// The fuel between preemptions of Python threads, or the interpreter's own at 0.
    preempt: u32,

    /// Whether the run must print what the reference printed.
    fn clean(s: Schedule) bool {
        return s.fail_after == 0 and s.c_heap >= 4 << 20;
    }
};

const reference: Schedule = .{
    .slice = std.math.maxInt(u64),
    .collect_every = 0,
    .memory = 64 << 20,
    .c_heap = 4 << 20,
    .fail_after = 0,
    .preempt = 0,
};

/// What a run printed and how it ended.
const Outcome = struct { status: u8, limited: bool, stdout: []const u8, stderr: []const u8 };

fn script(out: *Writer, rng: std.Random) Writer.Error!void {
    try out.writeAll("import _capi_test as t\n");
    const count = rng.intRangeAtMost(u32, 3, 9);
    for (0..count) |_| {
        const s = snippets[rng.uintLessThan(usize, snippets.len)];
        const a = rng.intRangeAtMost(u32, 1, 400);
        const b = rng.intRangeAtMost(u32, 1, 40);
        const c = rng.intRangeAtMost(u32, 1, 9);
        try printSnippet(out, s, .{ a, b, c });
    }
    assert(out.end > 0);
}

/// Print `s` with `{0}`, `{1}` and `{2}` replaced by the integers, and `{{` and `}}` by
/// single braces.
fn printSnippet(out: *Writer, s: []const u8, args: [3]u32) Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        if (i + 2 < s.len and s[i] == '{' and s[i + 2] == '}' and s[i + 1] >= '0' and s[i + 1] <= '2') {
            try out.print("{d}", .{args[s[i + 1] - '0']});
            i += 3;
        } else if (std.mem.startsWith(u8, s[i..], "{{") or std.mem.startsWith(u8, s[i..], "}}")) {
            try out.writeByte(s[i]);
            i += 2;
        } else {
            try out.writeByte(s[i]);
            i += 1;
        }
    }
    assert(i == s.len);
}

fn draw(rng: std.Random) Schedule {
    const slices = [_]u64{ 1, 7, 100, 5_000, 200_000 };
    const heaps = [_]usize{ 64 << 10, 256 << 10, 4 << 20, 4 << 20, 16 << 20 };
    return .{
        .slice = slices[rng.uintLessThan(usize, slices.len)] + rng.uintLessThan(u64, 50),
        .collect_every = if (rng.boolean()) rng.intRangeAtMost(u32, 1, 20) else 0,
        .memory = if (rng.uintLessThan(u32, 3) == 0) 12 << 20 else 32 << 20,
        .c_heap = heaps[rng.uintLessThan(usize, heaps.len)],
        .fail_after = if (rng.uintLessThan(u32, 4) == 0) rng.intRangeAtMost(u64, 1, 3_000) else 0,
        // A slice below what a switch itself spends, about 300 units, leaves the threads no
        // fuel to progress, so the draw starts above it.
        .preempt = if (rng.boolean()) rng.intRangeAtMost(u32, 1_000, 5_000) else 0,
    };
}

const Failure = error{ Unverified, Unequal, Snapshot, Crash, Recalled, Leaked };

/// Run `source` under `schedule`, checking the bridge and the heap after every slice.
fn run(gpa: Allocator, arena: Allocator, source: []const u8, schedule: Schedule, rng: std.Random) !Outcome {
    const memory = try gpa.alignedAlloc(u8, .@"8", schedule.memory);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const c_heap = try gpa.alignedAlloc(u8, .@"16", schedule.c_heap);
    defer gpa.free(c_heap);
    const m = try gpa.create(python.Machine);
    defer gpa.destroy(m);
    try m.init(.{ .memory = memory, .marks = marks, .gpa = gpa, .fuel = run_fuel, .c_heap = c_heap });
    defer m.deinit();
    const b = python.capiBridge(&m.vm) orelse return error.Unverified;
    if (schedule.fail_after != 0) b.heap.fail_after = b.heap.allocations + schedule.fail_after;
    // A drawn preemption slice moves thread switches to other instructions, among them the
    // reruns that commit a C call's result.
    const text = if (schedule.preempt == 0) source else try arena.print("import _thread\n_thread._slice = {d}\n{s}", .{ schedule.preempt, source });
    try m.start(text, "<sim>");
    var slices: u64 = 0;
    const result = while (true) : (slices += 1) {
        switch (m.run(schedule.slice)) {
            .done => |r| break r,
            .paused => {},
        }
        // Law X5: a pause never finds a C frame on the stack.
        try check(m, b, slices, false);
        if (schedule.collect_every != 0 and rng.uintLessThan(u32, schedule.collect_every) == 0) {
            m.collect();
            try check(m, b, slices, true);
        }
    };
    m.collect();
    try check(m, b, slices, true);
    // Law X6: a machine that loaded an extension writes no image.
    if (b.loaded_any) {
        var buf: [64]u8 = undefined;
        var w = Writer.fixed(&buf);
        if (m.writeImage(&w)) |_| return error.Snapshot else |err| if (err != error.ExtensionLoaded) return error.Snapshot;
    }
    // Law X4: a script's count of C calls never shows a call the bridge repeated.
    if (std.mem.indexOf(u8, m.stdout(), "recalled") != null) {
        std.debug.print("capi sim: a C function ran twice for one instruction\n", .{});
        return error.Recalled;
    }
    return .{ .status = result.status, .limited = result.limited != null, .stdout = try arena.dupe(u8, m.stdout()), .stderr = try arena.dupe(u8, m.stderr()) };
}

/// Verify the bridge after slice `slice`, and the guest heap after a collection, since the
/// frames a run keeps for reuse hold stale values until one.
fn check(m: *python.Machine, b: anytype, slice: u64, collected: bool) Failure!void {
    if (b.verify()) |broken| {
        std.debug.print("capi sim: after slice {d}: {s}\n", .{ slice, broken });
        return error.Unverified;
    }
    if (collected and !m.verify()) {
        std.debug.print("capi sim: after slice {d}: the guest heap does not verify\n", .{slice});
        return error.Unverified;
    }
}

/// Law X3: a run with room and no fault freed every garbage cycle its script built. A fault
/// may skip the cycle pass, which needs room in the C heap.
fn freed(seed: u64, stdout: []const u8) Failure!void {
    if (std.mem.indexOf(u8, stdout, "leaked") == null) return;
    std.debug.print("capi sim: seed {d}: a garbage cycle outlived its collections\n", .{seed});
    return error.Leaked;
}

fn runSeed(gpa: Allocator, seed: u64, trace: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var buf: [8192]u8 = undefined;
    var out = Writer.fixed(&buf);
    try script(&out, rng);
    const source = out.buffered();
    if (trace) std.debug.print("seed {d}:\n{s}", .{ seed, source });
    const ref = try run(gpa, arena, source, reference, rng);
    if (trace) std.debug.print("reference:\n{s}", .{ref.stdout});
    try freed(seed, ref.stdout);
    if (ref.status != 0 or ref.limited) {
        std.debug.print("capi sim: seed {d}: the reference ended with {d}:\n{s}\n", .{ seed, ref.status, ref.stdout });
        return error.Crash;
    }
    for (0..schedules) |_| {
        const s = draw(rng);
        if (trace) std.debug.print("  schedule {any}\n", .{s});
        const o = try run(gpa, arena, source, s, rng);
        if (trace) std.debug.print("  ended {d}, {s}\n", .{ o.status, if (s.clean()) "compared" else "faulted" });
        if (!s.clean()) continue;
        try freed(seed, o.stdout);
        if (o.status != ref.status or !std.mem.eql(u8, o.stdout, ref.stdout)) {
            std.debug.print("capi sim: seed {d}: {any} ended {d} and printed\n{s}{s}instead of\n{s}\n", .{ seed, s, o.status, o.stdout, o.stderr, ref.stdout });
            return error.Unequal;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const first = try std.fmt.parseInt(u64, args[1], 10);
    const count = try std.fmt.parseInt(u64, args[2], 10);
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    var seed = first;
    while (seed < first + count) : (seed += 1) {
        runSeed(gpa, seed, trace) catch |err| {
            std.debug.print("capi sim: seed {d} failed: {t}\n", .{ seed, err });
            return err;
        };
    }
}
