//! Deterministic simulation of Code Mode cells on the zembed engine
//! (`src/cell/cell.zig` over `src`), one seed per run.
//!
//! Each even seed generates a cell with `tools/jsgen.zig`. Each odd seed takes a case of `tests/js`, the corpus of `zig build
//! jsdiff`, read from the working directory.
//!
//! The sim runs the cell once without slices or a budget. Half the seeds then draw a budget at,
//! beside, or below the fuel that run spent, and run it again. That run is the reference, which
//! the sim repeats under several schedules. A schedule runs the cell in fuel slices of a drawn
//! size. At each pause or wait it may write a snapshot, close the cell, and thaw a new one from
//! the bytes, as a host that a crash killed would. It may also force a collection with the heap
//! check on. Half the schedules run on a small heap, which collects at other steps, and a
//! quarter fail allocations at random though the heap has room (`Heap.inject`), so the engine
//! collects and retries at every allocation a full heap could stop. A quarter mark with a mark
//! stack of at most 512 words, which overflows into the collector's pending bits. The
//! host settles each nested call as `zig build jsdiff` does: `tools.fail` fails
//! with its input and any other call resolves to it.
//!
//! Checks:
//! - **Equal runs.** Every schedule sees the reference's completions byte for byte: the same
//!   states, reports, and errors, including a budget failure at the same step. A schedule on
//!   a small heap or with injected failures is skipped when either run reports running out of
//!   memory, since how far a cell gets before that depends on the heap's size.
//! - **Equal fuel.** A schedule that ends done spent what the reference spent.
//! - **Fixed point.** A thawed cell writes the snapshot it was thawed from, byte for byte.
//! - **Heap.** Each forced collection passes `gc.verify`.
//! - **No phantom budget.** A run without a budget never fails on one.
//! - **Slices.** A cell whose runs spent many slices' worth of fuel on polled steps paused at
//!   least once. A match or a BigInt operation cannot stop midway, so its fuel does not count.
//! - **Refusals.** A cell refuses a settlement unless it waits, and a proceed unless it is
//!   paused, and either refusal changes nothing.
//!
//! The cells read a fixed clock, so a run's reports depend on its seed alone.
//!
//! Usage: zembed_sim [first_seed] [count] [--trace], as `src/sim/retry.zig`.
const std = @import("std");
const assert = std.debug.assert;
const js = @import("js");
const cell_mod = @import("cell");
const jsgen = @import("jsgen");

const Cell = cell_mod.Cell;
const State = cell_mod.State;

/// Schedules each seed runs against its reference.
const schedules = 3;
/// Completions plus pauses one run may take before the sim calls it stuck.
const max_steps = 200_000;
/// Snapshots and forced collections one run may take, so a long cell in tiny slices stays fast.
const max_chaos = 48;
/// Fuel the prelude may spend past a slice in the cells the sim runs, with room to spare.
const slack = 1024;
/// Pauses after which a run doubles its slice, as a host may change its slice at any stop.
const widen_every = 512;
/// Injected allocation failures one run may meet. Each costs a full collection, and seed 1857,
/// which allocates 600,000 objects on a small heap at high odds, took 823 s without the cap.
const max_injected = 1024;

const Plan = struct {
    language: cell_mod.Language = .js,
    budget: u64,
    slice: u64,
    /// Out of 8, the chance of a snapshot and thaw at each stop.
    thaw_odds: u32,
    /// Out of 8, the chance of a forced collection at each stop.
    gc_odds: u32,
    /// The heap's size, which decides when collections run.
    memory: u64 = default_memory,
    /// Out of 4096, the chance that an allocation fails though the heap has room, so the
    /// engine collects and retries the instruction (`Heap.inject`).
    inject_odds: u32 = 0,
    /// The collector's mark stack in words, or null for the cell's own. A short stack
    /// overflows, so marking traces the cells it could not queue from their pending bits.
    mark_stack: ?u32 = null,
};

const default_memory = 64 << 20;

const Totals = struct { pauses: u64 = 0, thaws: u64 = 0, collections: u64 = 0, waits: u64 = 0, out_of_memory: u64 = 0 };

const Run = struct {
    /// One line per completion: its state and report.
    lines: std.ArrayList([]const u8) = .empty,
    totals: Totals = .{},
    /// The fuel a run that ended done spent, or 0 for another end.
    spent: u64 = 0,
    /// The part of `spent` that natives which cannot stop midway spent (`Vm.fuel_charged`).
    charged: u64 = 0,
};

/// A budget at or one unit beside `spent`, or anywhere below it, or a random one when the run
/// spent nothing the sim can read.
fn budgetNear(rng: std.Random, spent: u64) u64 {
    if (spent < 2) return 100 + rng.uintLessThan(u64, 40_000);
    const budget = switch (rng.uintLessThan(u32, 4)) {
        0 => spent - 1,
        1 => spent,
        2 => spent + 1,
        else => 1 + rng.uintLessThan(u64, spent),
    };
    assert(budget > 0);
    return budget;
}

const Failure = error{ Diverged, Unthawable, Stuck, OutOfMemory, WriteFailed };

const Call = struct { id: u32, json: []const u8, failed: bool };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 100;
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    assert(seeds > 0);
    var corpus: std.ArrayList([]const u8) = .empty;
    try readCorpus(init.io, init.arena.allocator(), &corpus);
    var totals: Totals = .{};
    distinctSeeds() catch |err| {
        std.debug.print("zembed sim: fresh cells failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    try retryFuel();
    try retryClassCall();
    try retryAwait();
    try loopFuel();
    try recycledCalls();
    try rotatingHeap();
    try bufferResume();
    try elementPrototypes();
    for (first..first + seeds) |seed| {
        runSeed(init.gpa, seed, corpus.items, trace, &totals) catch |err| {
            std.debug.print("zembed sim: seed {d} failed: {s}\n", .{ seed, @errorName(err) });
            std.process.exit(1);
        };
    }
    std.debug.print(
        "zembed sim: {d} seeds from {d} over {d} corpus cases, 0 failures, {d} pauses, {d} thaws, " ++
            "{d} collections, {d} waits, {d} runs out of memory on a small heap\n",
        .{ seeds, first, corpus.items.len, totals.pauses, totals.thaws, totals.collections, totals.waits, totals.out_of_memory },
    );
}

/// The Linux host commits through the highest allocation, even after a collection.
/// Allow 20 MiB for two buffers of at most 8 MiB and 7 MiB for five batches of rows, which
/// hold about 2.7 MB: a window still filling must not take the fastest growth.
fn rotatingHeap() !void {
    const buffers =
        \\let last
        \\for (let i = 0; i < 32; i++) {
        \\  const next = new Uint8Array((1 + i % 8) << 20)
        \\  for (let j = 0; j < next.length; j += 4096) next[j] = i + 1
        \\  if (i && last[last.length - 4096] !== i) throw Error('lost buffer')
        \\  last = next
        \\}
    ;
    const batches =
        \\const ring = []
        \\for (let k = 0; k < 24; k++) {
        \\  const rows = []
        \\  for (let i = 0; i < 5000; i++) rows.push({i, k, label: 'item' + i})
        \\  if (k >= 4 && ring[k % 4][4999].k !== k - 4) throw Error('lost row')
        \\  ring[k % 4] = rows
        \\}
    ;
    for ([_][]const u8{ buffers, batches }, [_]u32{ 20, 7 }) |source, mib| {
        var cell = try Cell.open(.{});
        defer cell.close();
        if (cell.start(cell_mod.empty_context, source) != .done) return error.Diverged;
        // Allow one collection per allocation on the first ramp and four per ramp after it.
        if (std.mem.eql(u8, source, buffers) and cell.vm.collections > 8 + 3 * 4) {
            return error.ExcessCollections;
        }
        const heap = &cell.vm.heap;
        if (heap.populate != null and heap.populated - cell.vm.pinned > mib << 20) {
            return error.ExcessHeap;
        }
    }
}

/// Stop with two live views and unused space between them. A snapshot compacts that space.
fn bufferResume() !void {
    const source =
        \\let last
        \\for (let i = 1; i <= 9; i++) {
        \\  const next = new Uint8Array((1 << 20) + 3)
        \\  if (next[0] || next[4096] || next.at(-1)) throw Error('dirty store')
        \\  next.fill(i)
        \\  if (i === 6) await tools.echo(i)
        \\  if (i > 1 && last.at(-1) !== i - 1) throw Error('lost alias')
        \\  if (next[4096] !== i) throw Error('lost store')
        \\  last = next.subarray(1)
        \\}
    ;
    var cell = try Cell.open(.{});
    defer cell.close();
    cell.vm.verify_heap = true;
    if (cell.start(cell_mod.empty_context, source) != .waiting) return error.Diverged;
    if (cell.vm.buffer_gap == 0 or !js.gc.verify(cell.vm)) return error.MissingGap;
    var image: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer image.deinit();
    try cell.snapshot(&image.writer);
    var thawed = try Cell.thaw(.{}, image.written());
    defer thawed.close();
    for ([_]*Cell{ &cell, &thawed }) |run_cell| {
        if (run_cell.vm.buffer_gap != 0) return error.StaleGap;
        if (try run_cell.resolve(1, "6", false) != .done) return error.Diverged;
    }
    if (cell.vm.fuel != thawed.vm.fuel) return error.Diverged;
}

/// Collect while array elements alone hold their prototypes. The seeds reach no such graph.
fn elementPrototypes() !void {
    const source =
        \\const rows = [{ y: 1 }]
        \\Object.setPrototypeOf(rows[0], { x: 41 })
        \\for (let i = 0; i < 8; i++) rows.push({ __proto__: { x: 42 + i }, y: i })
        \\await tools.echo(1)
        \\if (!rows.every((row, i) => row.x === 41 + i)) throw Error('lost prototype')
    ;
    var cell = try Cell.open(.{});
    defer cell.close();
    if (cell.start(cell_mod.empty_context, source) != .waiting) return error.Diverged;
    js.gc.collect(cell.vm);
    if (!js.gc.verify(cell.vm)) return error.Diverged;
    if (try cell.resolve(1, "1", false) != .done) return error.Diverged;
}

/// Two fresh cells without a seed draw different `Math.random` sequences, as quickjs-ng's
/// cells do, so ids that cells make from it do not collide.
fn distinctSeeds() Failure!void {
    var texts: [2][]const u8 = undefined;
    var bufs: [2][256]u8 = undefined;
    for (&texts, &bufs) |*text, *buf| {
        var cell = Cell.open(.{}) catch return error.OutOfMemory;
        defer cell.close();
        const state = cell.start(cell_mod.empty_context, "text(String(Math.random()))");
        if (state != .done) return error.Diverged;
        const report = cell.report();
        if (report.len > buf.len) return error.Diverged;
        @memcpy(buf[0..report.len], report);
        text.* = buf[0..report.len];
    }
    if (std.mem.eql(u8, texts[0], texts[1])) return error.Diverged;
}

/// A repeated module starts with fresh prototypes, call ids and the current context.
/// A single poll per slice and a whole run must charge each call the same fuel.
fn recycledCalls() !void {
    const script =
        \\if ('leaked' in []) throw Error('shared prototype')
        \\Array.prototype.leaked = true
        \\let sum = load('x')
        \\for (let i = 3; i >= -1; i--) sum += i
        \\const rows = []
        \\for (let i = 1; i <= 120; i++) rows.push({x:i, label:'p'+i})
        \\for (const r of rows) sum += r.x + r.label.length
        \\for (let i = 1; i <= 3; i++) sum += (await tools.echo({i})).n
        \\store('answer', sum)
    ;
    // 5 + 7260 + 120 prefix characters + 252 digits + 3 * (-2) = 7631.
    const a = "{\"stored\":[{\"key\":\"x\",\"value\":\"1\"}],\"room\":100}";
    const b = "{\"stored\":[{\"key\":\"x\",\"value\":\"9\"}],\"room\":100}";
    var fuel: u64 = 0;
    for ([_]u32{ 1, 0 }) |slice| {
        var cell = try Cell.open(.{ .slice = slice });
        defer cell.close();
        for ([_][]const u8{ a, a, a, b }, 0..) |context, round| {
            if (round != 0) try cell.recycle();
            var state = cell.start(context, script);
            var id: u32 = 0;
            for (0..4096) |_| {
                if (state == .paused) {
                    state = try cell.proceed();
                    continue;
                }
                if (state != .waiting) break;
                id += 1;
                state = try cell.resolve(id, "{\"n\":7,\"n\":-2}", false);
            }
            if (state != .done or id != 3) return error.Diverged;
            const expected: []const u8 = if (round == 3) "7640" else "7632";
            if (std.mem.indexOf(u8, cell.report(), expected) == null) return error.WrongContext;
            const remaining = cell.vm.fuel +| cell.vm.fuel_overdraft;
            if (slice == 1 and round == 0) fuel = remaining;
            if (remaining != fuel) return error.Diverged;
        }
    }
}

/// A collection between thenable adoption and frame suspension must not repeat `then`.
fn retryAwait() Failure!void {
    var cell = Cell.open(.{ .seed = 1 }) catch return error.OutOfMemory;
    defer cell.close();
    cell.vm.heap.inject = 1993;
    cell.vm.heap.inject_odds = 512;
    cell.vm.heap.inject_left = 64;
    const source =
        \\let calls = 0
        \\const t = { then(resolve) { calls++; resolve() } }
        \\for (let i = 0; i < 32; i++) await t
        \\text(calls)
    ;
    if (cell.start(cell_mod.empty_context, source) != .done) return error.Diverged;
    if (std.mem.indexOf(u8, cell.report(), "\"text\":\"32\"") == null) return error.Diverged;
}

/// A class call enters the frame for its error stack. Force a collection while the
/// engine builds that error, even when the corpus order changes the seeded schedules.
fn retryClassCall() Failure!void {
    var cell = Cell.open(.{ .seed = 1, .slice = 1 }) catch return error.OutOfMemory;
    defer cell.close();
    const source = "class A {}\nfunction tick() {}\ntick()\nA()";
    var state = cell.start(cell_mod.empty_context, source);
    const before = cell.vm.collections;
    for (0..64) |_| {
        if (state != .paused) break;
        cell.vm.heap.inject = 1;
        cell.vm.heap.inject_odds = 4096;
        cell.vm.heap.inject_left = 1;
        state = cell.proceed() catch return error.Diverged;
    }
    if (state != .failed) return error.Diverged;
    if (std.mem.indexOf(u8, cell.report(), "class constructors must be invoked with 'new'") == null) {
        return error.Diverged;
    }
    assert(cell.vm.collections > before);
    assert(cell.vm.heap.inject_left == 0);
}

/// One poll per slice forces ordinary dispatch through each call and branch. Compare
/// the full report and fuel with runs that can keep whole iterations in registers.
fn loopFuel() Failure!void {
    const source =
        \\const xs = [], m = new Map(), stack = []
        \\let count = 0, sum = 3
        \\for (let i = 0; i < 189; i++) xs.push({n: i * 2 + 1})
        \\for (let i = 0; i < 381; i++) {
        \\  m.set(i, {x: i + 1})
        \\  if (m.delete(i - 20)) count++
        \\}
        \\for (let i = 0; i < 173; i++) { stack.push(i, i * 2); sum += stack.pop() - stack.pop() }
        \\const keys = ['a', 'b'], rules = {a: x => x > 2 && x < 8, b: s => s.length > 0}
        \\for (let i = 0; i < 191; i++) {
        \\  const obj = {a: i % 10, b: i % 3 ? 't' : ''}
        \\  if (keys.every(k => rules[k](obj[k]))) sum++
        \\}
        \\function* items() { for (let i = 0; i < 211; i++) yield {x: i, y: i * 4} }
        \\for (const item of items()) sum += item.y - item.x
        \\const a = xs.map(o => o.n).filter(x => x % 7).map(x => x * 5).sort((a,b) => a-b)
        \\text([sum, count, m.get(380).x, a[91], a.reduce((a,b) => a+b, 0)].join(':'))
        \\function checksum(start, end, m) {
        \\  let s = 17, j = start
        \\  for (; j < end; j++) s = (s + j * j) % m
        \\  return s + ':' + j
        \\}
        \\let scaled = 7
        \\for (let j = 11; j <= 730; j++) scaled += j * 19
        \\text([checksum(9, 703, 97), checksum(95000001, 95000500, 101), scaled].join(':'))
        \\function scan(values, s) {
        \\  for (let j = 3; j < values.length; j++) s += values[j]
        \\  return s
        \\}
        \\const values = Array(503).fill(3)
        \\Object.defineProperty(values, 411, { get() { values[412] = -5; return 9 } })
        \\const bytes = new Uint8Array(8317).fill(255)
        \\text([scan(values, 0), scan(bytes, 0), scan(bytes, 2 ** 53)].join(':'))
        \\let pos = 3, total = 2 ** 53, stride = 17
        \\for (; pos < bytes.length; pos += stride) total += bytes[pos]
        \\const view = bytes.subarray(6), value = 259.5
        \\let j = 4
        \\for (; j < view.length; j += stride) view[j] = 1 + value
        \\text([pos, total, j, scan(bytes, 0)].join(':'))
    ;
    var report: [256]u8 = undefined;
    var reference: []const u8 = &.{};
    var fuel: u64 = 0;
    for ([_]u32{ 1, 0, 503 }) |slice| {
        var cell = Cell.open(.{ .seed = 1, .slice = slice }) catch return error.OutOfMemory;
        defer cell.close();
        var status = cell.start(cell_mod.empty_context, source);
        for (0..100000) |_| {
            if (status != .paused) break;
            status = cell.proceed() catch return error.Diverged;
        }
        if (status != .done or cell.report().len > report.len) return error.Diverged;
        const remaining = cell.vm.fuel +| cell.vm.fuel_overdraft;
        if (slice == 1) {
            fuel = remaining;
            @memcpy(report[0..cell.report().len], cell.report());
            reference = report[0..cell.report().len];
        } else if (remaining != fuel or !std.mem.eql(u8, reference, cell.report())) {
            std.debug.print("slice {d}: {d} {s}, expected {d} {s}\n", .{ slice, remaining, cell.report(), fuel, reference });
            return error.Diverged;
        }
    }
}

/// A global match spends fuel before it allocates the next result. Force a retry on a
/// small heap regardless of which schedule the corpus order assigns to each regexp case.
fn retryFuel() Failure!void {
    const source =
        \\const s = 'ab'.repeat(512)
        \\let n = 0
        \\for (let i = 0; i < 40; i++) n += s.match(/b/g).length
        \\text(n)
    ;
    var remaining: u64 = 0;
    for ([_]u64{ default_memory, 1 << 20 }) |memory| {
        var cell = Cell.open(.{ .memory_bytes = memory, .seed = 1 }) catch return error.OutOfMemory;
        defer cell.close();
        // Force the allocation retry rather than a collection between loop iterations.
        // The control must finish without collecting on the same source.
        cell.vm.collect_after = std.math.maxInt(u32);
        const before = cell.vm.collections;
        if (cell.start(cell_mod.empty_context, source) != .done) return error.Diverged;
        if (cell.vm.fuel_charged == 0) return error.Diverged;
        if (memory == default_memory) {
            assert(cell.vm.collections == before);
            remaining = cell.vm.fuel;
        } else {
            assert(cell.vm.collections > before);
            if (cell.vm.fuel != remaining) return error.Diverged;
        }
    }
}

fn runSeed(gpa: std.mem.Allocator, seed: u64, corpus: []const []const u8, trace: bool, totals: *Totals) Failure!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try typedStops(arena, seed);
    const source = if (seed % 2 == 1 and corpus.len > 0) corpus[(seed / 2) % corpus.len] else blk: {
        var g: jsgen.Gen = .init(arena, seed);
        const n = 3 + g.rng.random().uintLessThan(u32, 10);
        break :blk try cellSource(arena, try g.program(arena, n));
    };
    var prng: std.Random.DefaultPrng = .init(seed *% 0x9e3779b97f4a7c15 +% 1);
    const rng = prng.random();
    if (trace) std.debug.print("seed {d}:\n{s}\n", .{ seed, source });
    const unlimited = std.math.maxInt(u64);
    const free = try run(arena, source, .{ .budget = unlimited, .slice = 0, .thaw_odds = 0, .gc_odds = 0 }, rng);
    // Without a budget no run may fail on one, so a bug in the fuel's accounting that every
    // schedule shares, the reference included, still shows.
    for (free.lines.items) |line| {
        if (std.mem.indexOf(u8, line, "step budget") != null) return error.Diverged;
    }
    // Half the seeds run on a budget near what the free run spent, on both sides of it.
    const budget = if (rng.boolean()) unlimited else budgetNear(rng, free.spent);
    if (trace) std.debug.print("spent {d}, budget {d}\n", .{ free.spent, budget });
    const reference = if (budget == unlimited) free else try run(arena, source, .{ .budget = budget, .slice = 0, .thaw_odds = 0, .gc_odds = 0 }, rng);
    assert(reference.totals.pauses == 0);
    if (trace) for (reference.lines.items) |line| std.debug.print("  ref {s}\n", .{line});
    var k: u32 = 0;
    while (k < schedules) : (k += 1) {
        const plan = schedule(rng, budget);
        const got = try run(arena, source, plan, rng);
        if (trace) std.debug.print(
            "  schedule {d}: slice {d}, thaw {d}/8, gc {d}/8, heap {d}, inject {d}/4096, {d} pauses\n",
            .{ k, plan.slice, plan.thaw_odds, plan.gc_odds, plan.memory, plan.inject_odds, got.totals.pauses },
        );
        totals.pauses += got.totals.pauses;
        totals.thaws += got.totals.thaws;
        totals.collections += got.totals.collections;
        totals.waits += got.totals.waits;
        if (try compare(reference.lines.items, got.lines.items, plan)) {
            totals.out_of_memory += 1;
            continue;
        }
        // Fuel depends on the cell alone, not on its slices, thaws, or collections.
        if (got.spent != reference.spent) {
            std.debug.print("spent {d}, want {d}, slice {d}\n", .{ got.spent, reference.spent, plan.slice });
            return error.Diverged;
        }
        // A cell whose runs spent many slices' worth on polled steps paused, as only the prelude
        // and a native that cannot stop midway run past a slice. The free run has no thaw, so
        // its count of charged fuel is whole.
        assert(free.charged <= free.spent);
        const polled = free.spent - free.charged;
        const runs = free.totals.waits + 1;
        if (@min(polled, budget) > plan.slice * runs * 2 + slack and got.totals.pauses == 0) {
            std.debug.print("spent {d} on polls in slices of {d} without a pause\n", .{ polled, plan.slice });
            return error.Diverged;
        }
    }
}

/// A separate draw keeps the schedules of the JavaScript corpus stable.
fn typedStops(arena: std.mem.Allocator, seed: u64) Failure!void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();
    const plain = "const f=x=>x; let n=0; for(let i=0;i<3;i++)n+=await tools.echo(f(i)); text(n)";
    const typed = "const f=<T>(x:T):T=>x; let n:number=0; for(let i:number=0;i<3;i++)" ++
        "n+=await tools.echo(f<number>(i)) as number; text(n!)";
    const base: Plan = .{ .budget = 100000, .slice = 0, .thaw_odds = 0, .gc_odds = 0 };
    const want = try run(arena, plain, base, rng);
    var plan = base;
    plan.language = .ts;
    plan.slice = 1 + rng.uintLessThan(u64, 128);
    plan.thaw_odds = 4;
    plan.gc_odds = 4;
    const got = try run(arena, typed, plan, rng);
    if (want.totals.waits != 3 or want.spent == 0 or want.spent != got.spent) return error.Diverged;
    _ = try compare(want.lines.items, got.lines.items, plan);
}

/// Whether `got` equals `want`. Returns true for a run on a smaller heap that it skipped, since
/// one of the two ran out of memory.
fn compare(want: []const []const u8, got: []const []const u8, plan: Plan) Failure!bool {
    assert(want.len > 0);
    const common = @min(want.len, got.len);
    // A cell that ran out of memory anywhere, even in a `try`, depends on the heap's size,
    // and so does the fuel it spent, so a smaller heap needs no equal run. An injected failure
    // during a retry runs out of memory too.
    const heap_bound = plan.memory < default_memory or plan.inject_odds > 0;
    if (heap_bound and (anyOutOfMemory(want) or anyOutOfMemory(got))) return true;
    for (want[0..common], got[0..common], 0..) |w, x, i| {
        if (std.mem.eql(u8, w, x)) continue;
        std.debug.print("completion {d} differs with slice {d}:\n  want {s}\n  got  {s}\n", .{ i, plan.slice, w, x });
        return error.Diverged;
    }
    if (want.len != got.len) {
        std.debug.print("{d} completions, want {d}, slice {d}\n", .{ got.len, want.len, plan.slice });
        return error.Diverged;
    }
    assert(common == want.len);
    return false;
}

fn anyOutOfMemory(lines: []const []const u8) bool {
    for (lines) |line| if (std.mem.indexOf(u8, line, "out of memory") != null) return true;
    return false;
}

/// Runs `source` under `plan`, settling calls as they come, and returns its completions.
fn run(arena: std.mem.Allocator, source: []const u8, plan: Plan, rng: std.Random) Failure!Run {
    // A fixed seed, so runs of one cell under different plans draw the same numbers.
    const limits: cell_mod.Limits = .{ .slice = plan.slice, .memory_bytes = plan.memory, .seed = 1 };
    var out: Run = .{};
    var cell = Cell.open(limits) catch return error.OutOfMemory;
    defer cell.close();
    cell.vm.fuel = plan.budget;
    cell.vm.heap.inject = if (plan.inject_odds > 0) rng.int(u64) | 1 else 0;
    cell.vm.heap.inject_odds = plan.inject_odds;
    cell.vm.heap.inject_left = max_injected;
    shrinkMarks(&cell, plan.mark_stack);
    fixClock(&cell);
    var state = cell.startWithLanguage(cell_mod.empty_context, source, plan.language);
    var queue: std.ArrayList(Call) = .empty;
    var steps: u32 = 0;
    while (steps < max_steps) : (steps += 1) {
        if (state != .paused) {
            try out.lines.append(arena, try arena.print("{s} {s}", .{ @tagName(state), cell.report() }));
        }
        if (state == .done) {
            out.spent = plan.budget - (cell.vm.fuel +| cell.vm.fuel_overdraft);
            out.charged = cell.vm.fuel_charged;
        }
        try refusals(&cell, state, rng);
        if (state == .done or state == .failed) return out;
        // The report goes with the cell a thaw closes, so its calls are read first.
        if (state == .waiting) try queueCalls(arena, cell.report(), &queue);
        try chaos(&cell, limits, plan, rng, &out.totals);
        if (state == .paused) {
            out.totals.pauses += 1;
            if (out.totals.pauses % widen_every == 0) cell.run.slice *|= 2;
            state = cell.proceed() catch |err| switch (err) {
                error.UnknownCall, error.NotPaused => return error.Diverged,
                error.OutOfMemory => return error.OutOfMemory,
            };
            continue;
        }
        out.totals.waits += 1;
        if (queue.items.len == 0) return error.Stuck;
        const call = queue.orderedRemove(0);
        state = cell.resolve(call.id, call.json, call.failed) catch |err| switch (err) {
            error.UnknownCall, error.NotPaused => return error.Diverged,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    return error.Stuck;
}

/// At a stop, maybe: each host call the stop does not allow, which the cell must refuse
/// without running anything. A paused cell takes no settlement, and only a paused one proceeds.
fn refusals(cell: *Cell, state: State, rng: std.Random) Failure!void {
    if (rng.uintLessThan(u32, 4) != 0) return;
    const before = cell.run;
    if (state != .paused) {
        if (cell.proceed()) |_| return error.Diverged else |err| if (err != error.NotPaused) return error.Diverged;
    }
    if (state != .waiting) {
        if (cell.resolve(1, "null", false)) |_| return error.Diverged else |err| if (err != error.UnknownCall) return error.Diverged;
    }
    if (!std.meta.eql(before, cell.run)) return error.Diverged;
}

/// At a stop: maybe a forced collection, and maybe a snapshot that a new cell thaws, after
/// which the old cell and the snapshot's bytes are gone.
fn chaos(cell: *Cell, limits: cell_mod.Limits, plan: Plan, rng: std.Random, totals: *Totals) Failure!void {
    if (totals.thaws + totals.collections >= max_chaos) return;
    if (rng.uintLessThan(u32, 8) < plan.gc_odds) {
        js.gc.collect(cell.vm);
        if (!js.gc.verify(cell.vm)) return error.Diverged;
        totals.collections += 1;
    }
    if (rng.uintLessThan(u32, 8) >= plan.thaw_odds) return;
    const gpa = std.heap.page_allocator;
    var first: std.Io.Writer.Allocating = .init(gpa);
    defer first.deinit();
    try cell.snapshot(&first.writer);
    const bytes = first.written();
    var thawed = Cell.thaw(limits, bytes) catch return error.Unthawable;
    errdefer thawed.close();
    fixClock(&thawed);
    // A thaw builds a new heap, which keeps the run's injected failures going.
    thawed.vm.heap.inject = cell.vm.heap.inject;
    thawed.vm.heap.inject_odds = cell.vm.heap.inject_odds;
    thawed.vm.heap.inject_left = cell.vm.heap.inject_left;
    shrinkMarks(&thawed, plan.mark_stack);
    var again: std.Io.Writer.Allocating = .init(gpa);
    defer again.deinit();
    try thawed.snapshot(&again.writer);
    if (!std.mem.eql(u8, bytes, again.written())) {
        std.debug.print("a thawed cell writes another snapshot ({d} bytes, then {d})\n", .{ bytes.len, again.written().len });
        return error.Diverged;
    }
    // Overwrite the bytes, so a cell that kept a pointer into them reads garbage.
    @memset(first.writer.buffer, 0xaa);
    cell.close();
    cell.* = thawed;
    totals.thaws += 1;
}

/// Appends a settlement for each call a waiting report names.
fn queueCalls(arena: std.mem.Allocator, report: []const u8, queue: *std.ArrayList(Call)) Failure!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, report, .{}) catch return error.Diverged;
    if (parsed != .object) return error.Diverged;
    const calls = parsed.object.get("calls") orelse return;
    if (calls != .array) return error.Diverged;
    for (calls.array.items) |item| {
        const id = item.object.get("id").?.integer;
        const tool = item.object.get("tool").?.string;
        const input = item.object.get("input").?.string;
        assert(id > 0);
        try queue.append(arena, .{ .id = @intCast(id), .json = try arena.dupe(u8, input), .failed = std.mem.eql(u8, tool, "fail") });
    }
}

fn cellSource(arena: std.mem.Allocator, statements: []const []const u8) Failure![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(jsgen.header);
    try out.writer.writeByte('\n');
    for (statements) |st| {
        try out.writer.writeAll(st);
        try out.writer.writeByte('\n');
    }
    try out.writer.writeAll(jsgen.footer);
    assert(out.written().len > jsgen.header.len);
    return out.written();
}

fn fixedClock() f64 {
    return 1_700_000_000_000;
}

/// Leaves the collector `stack` words of mark stack past its bitmap and offset table.
fn shrinkMarks(cell: *Cell, stack: ?u32) void {
    const words: usize = @intCast(js.gc.markWords(cell.vm.heap.bytes.len, stack orelse return));
    assert(words <= cell.vm.marks.len);
    cell.vm.marks = cell.vm.marks[0..words];
    assert(cell.vm.marks.len == words);
}

/// Sets the cell's clocks to one fixed time, and turns the heap check on.
fn fixClock(cell: *Cell) void {
    cell.vm.clock = fixedClock;
    cell.vm.monotonic = fixedClock;
    cell.vm.verify_heap = true;
    assert(cell.vm.clock != null);
    assert(cell.vm.monotonic != null);
}

/// Reads the cases of each `.js` file in `tests/js`, as `tools/jsdiff.zig` splits them: each
/// `//@ NAME` line starts a case, and the file's first lines join each case's first line.
fn readCorpus(io: std.Io, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, "tests/js", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".js")) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        const text = try dir.readFileAlloc(io, name, arena, .limited(16 << 20));
        var lines = std.mem.splitScalar(u8, text, '\n');
        var header: ?[]const u8 = null;
        var start: u32 = 0;
        var at: u32 = 0;
        while (lines.next()) |line| {
            const next = at + @as(u32, @intCast(line.len)) + 1;
            defer at = next;
            if (!std.mem.startsWith(u8, line, "//@ ")) continue;
            if (header) |h| try out.append(arena, try caseOf(arena, h, text[start..at]));
            if (header == null) header = std.mem.trim(u8, text[0..at], " \r\n");
            start = @min(next, text.len);
        }
        if (header) |h| try out.append(arena, try caseOf(arena, h, text[start..]));
    }
    assert(out.items.len >= names.items.len);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn caseOf(arena: std.mem.Allocator, header: []const u8, body: []const u8) ![]const u8 {
    if (header.len == 0) return body;
    const joined = try arena.dupe(u8, header);
    for (joined) |*ch| if (ch.* == '\n') {
        ch.* = ' ';
    };
    const out = try std.mem.concat(arena, u8, &.{ joined, "; ", body });
    assert(out.len > body.len);
    return out;
}

fn schedule(rng: std.Random, budget: u64) Plan {
    var plan: Plan = .{
        .budget = budget,
        .slice = switch (rng.uintLessThan(u32, 4)) {
            0 => 1 + rng.uintLessThan(u64, 8),
            1 => 1 + rng.uintLessThan(u64, 200),
            2 => 1 + rng.uintLessThan(u64, 5_000),
            else => 1 + rng.uintLessThan(u64, 100_000),
        },
        .thaw_odds = rng.uintLessThan(u32, 9),
        .gc_odds = rng.uintLessThan(u32, 5),
        // Half the schedules run on a small heap, which collects at other steps.
        .memory = if (rng.boolean()) default_memory else (1 + rng.uintLessThan(u64, 8)) << 20,
        // A quarter of the schedules fail allocations at random, which reaches each
        // collect-and-retry path that a full heap reaches only by chance.
        // Odds from 1 to 1024 in 4096, spread evenly over their logarithm, since a retry
        // meets no injected failure and so every rate finishes.
        .inject_odds = if (rng.uintLessThan(u32, 4) == 0) @as(u32, 1) << rng.uintLessThan(u5, 11) else 0,
    };
    // A quarter of the schedules, those whose slice is a multiple of 4, mark with a stack of
    // 64 to 512 words, without a draw that would change the other seeds' schedules.
    if (plan.slice % 4 == 0) plan.mark_stack = @as(u32, 64) << @intCast(plan.slice / 4 % 4);
    return plan;
}
