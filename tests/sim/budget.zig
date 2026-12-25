//! A simulation of one budget across a call tree of JavaScript, shell and Python
//! (specs/core/011-budget), through the public Zig SDK. Each seed draws one schedule:
//! - Fan: a root cell runs shell and Python loops in turn and as siblings, and starts child
//!   cells that run more. Each loop answers its name once it ends.
//! - Chain: a chain of cells 12 to 16 levels deep runs a shell or Python script at its end,
//!   or calls a handler that runs a shell script.
//! - Shell: a manual shell runs `python -c` loops in turn and shell loops in the background.
//!
//! Every schedule must end as the model says:
//! - The loops that ended cost less in total than the root's fuel (B1). Each loop's cost is at
//!   least its floor, the most fuel with which it fails alone on the host, measured at start.
//! - The first loop of a fan ends, since half the root's fuel exceeds its ceiling, the least
//!   fuel with which it ends alone. A lender that keeps more than half fails this.
//! - A script at level 16 runs, and one at level 17 never does (B2). A cell at 16 stops at
//!   its first call, and a handler's script past 16 rejects with `Limit`.
//!
//! Usage: budget_sim <first seed> <count> [--trace]
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Runtime = sdk.Runtime;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Language = enum { sh, py };

/// One loop size, and its cost bounds that `calibrate` measures on the host.
const Size = struct {
    language: Language,
    rounds: u32,
    /// The most fuel with which the loop fails alone.
    floor: u64 = 0,
    /// The least fuel with which the loop ends alone.
    ceiling: u64 = 0,
};

/// The loop sizes, each between about 100,000 and 800,000 fuel.
const sizes_template = [_]Size{
    .{ .language = .sh, .rounds = 10_000 },
    .{ .language = .sh, .rounds = 25_000 },
    .{ .language = .sh, .rounds = 60_000 },
    .{ .language = .py, .rounds = 25_000 },
    .{ .language = .py, .rounds = 70_000 },
    .{ .language = .py, .rounds = 180_000 },
};

const Kind = enum { fan, chain, shell };

const Totals = struct { kinds: [3]u32 = @splat(0), ended: u32 = 0, refused: u32 = 0 };

const Sim = struct {
    gpa: Allocator,
    io: std.Io,
    trace: bool,
    sizes: []const Size,
    totals: *Totals,
};

/// The loop's source.
fn loop(out: *Writer, size: Size) Writer.Error!void {
    assert(size.rounds > 0);
    switch (size.language) {
        .sh => try out.print("i=0; while [ $i -lt {d} ]; do i=$((i+1)); done", .{size.rounds}),
        .py => try out.print("for i in range({d}): pass", .{size.rounds}),
    }
    assert(out.end > 0);
}

/// Whether `size` ends alone on a view granted `fuel`.
fn endsAlone(box: *Runtime, size: Size, fuel: u64) !bool {
    assert(fuel > 0);
    var buf: [128]u8 = undefined;
    var source = Writer.fixed(&buf);
    try loop(&source, size);
    const view = try box.scope(.{ .limits = .{ .fuel = fuel } });
    defer view.revoke();
    const ran = switch (size.language) {
        .sh => view.sh.exec(source.buffered()),
        .py => view.py.exec(source.buffered(), .{}),
    };
    var result = ran catch |err| switch (err) {
        error.Limit => return false,
        else => return err,
    };
    defer result.deinit();
    if (result.exit_code != 0) {
        std.debug.print("budget sim: {s} ended with {d}: {s}\n", .{ source.buffered(), result.exit_code, result.stderr });
        return error.Uncalibrated;
    }
    return true;
}

/// Measure each size's floor and ceiling to within 1% by bisection.
fn calibrate(box: *Runtime, sizes: []Size) !void {
    assert(sizes.len > 0);
    for (sizes) |*size| {
        var low: u64 = 1_000;
        var high: u64 = 4_000_000;
        if (try endsAlone(box, size.*, low) or !try endsAlone(box, size.*, high)) {
            std.debug.print("budget sim: {t} {d} is outside its fuel range\n", .{ size.language, size.rounds });
            return error.Uncalibrated;
        }
        for (0..32) |_| {
            if (high - low <= low / 100) break;
            const mid = low + (high - low) / 2;
            if (try endsAlone(box, size.*, mid)) high = mid else low = mid;
        }
        size.* = .{ .language = size.language, .rounds = size.rounds, .floor = low, .ceiling = high };
        assert(size.floor < size.ceiling);
    }
}

/// The JavaScript call of loop `id`, which answers `L<id>` once the loop ends.
fn call(out: *Writer, sizes: []const Size, id: usize) Writer.Error!void {
    assert(id < 1024);
    var buf: [128]u8 = undefined;
    var source = Writer.fixed(&buf);
    const size = sizes[id % sizes.len];
    loop(&source, size) catch unreachable;
    try out.print("tools.{t}.exec({f}).then(() => 'L{d}', () => '')", .{
        size.language, std.json.fmt(source.buffered(), .{}), id,
    });
    assert(out.end > 0);
}

/// A child cell that runs `count` loops from `first` in turn and answers their names.
fn child(out: *Writer, sizes: []const Size, first: usize, count: usize) Writer.Error!void {
    assert(count > 0);
    var buf: [2048]u8 = undefined;
    var source = Writer.fixed(&buf);
    for (first..first + count) |id| {
        source.writeAll("text(await ") catch unreachable;
        call(&source, sizes, id) catch unreachable;
        source.writeAll(")\n") catch unreachable;
    }
    try out.print("tools.js.exec({f}).then(r => r.status === 'ok' ? " ++
        "r.output.map(o => o.text).join() : '', () => '')", .{std.json.fmt(source.buffered(), .{})});
    assert(out.end > 0);
}

/// The loops a fan draws, and the source of its root cell.
const Fan = struct { loops: usize, source: []const u8 };

fn drawFan(arena: Allocator, sizes: []const Size, random: std.Random) !Fan {
    var source: Writer.Allocating = .init(arena);
    const out = &source.writer;
    try out.writeAll("const out = r => { for (const name of r.split(',')) if (name) text(name) }\n");
    // The first loop is the smallest, which half the root's fuel always covers.
    try out.writeAll("out(await ");
    try call(out, sizes, 0);
    try out.writeAll(")\n");
    var next: usize = sizes.len;
    for (0..random.intRangeAtMost(usize, 2, 5)) |_| {
        const count = random.intRangeAtMost(usize, 1, 3);
        switch (random.enumValue(enum { turn, siblings, child })) {
            .turn => for (0..count) |_| {
                try out.writeAll("out(await ");
                try call(out, sizes, next + random.uintLessThan(usize, sizes.len));
                try out.writeAll(")\n");
                next += sizes.len;
            },
            .siblings => {
                try out.writeAll("for (const r of await Promise.all([");
                for (0..count + 1) |_| {
                    try call(out, sizes, next + random.uintLessThan(usize, sizes.len));
                    try out.writeAll(",");
                    next += sizes.len;
                }
                try out.writeAll("])) out(r)\n");
            },
            .child => {
                try out.writeAll("out(await ");
                try child(out, sizes, next, count);
                try out.writeAll(")\n");
                next += sizes.len * count;
            },
        }
    }
    assert(next < 1024);
    return .{ .loops = next, .source = source.written() };
}

/// Sum the floors of the loops a fan's output names, and check B1 and B2.
fn checkEnded(sim: *Sim, output: []const sdk.Output, fuel: u64) !void {
    var spent: u64 = 0;
    var first = false;
    for (output) |item| {
        if (item != .text) return error.Broken;
        const name = item.text;
        if (name.len < 2 or name[0] != 'L') return error.Broken;
        const id = std.fmt.parseInt(usize, name[1..], 10) catch return error.Broken;
        spent += sim.sizes[id % sim.sizes.len].floor;
        first = first or id == 0;
        sim.totals.ended += 1;
    }
    if (sim.trace) std.debug.print("  {d} loops ended, floors {d} of {d}\n", .{ output.len, spent, fuel });
    // B1: what the ended loops cost came out of the root's fuel.
    if (spent >= fuel) return error.Broken;
    // A loop that half the root's fuel covers is never refused.
    if (!first) return error.Broken;
}

fn fan(sim: *Sim, box: *Runtime, random: std.Random) !void {
    var arena_state = std.heap.ArenaAllocator.init(sim.gpa);
    defer arena_state.deinit();
    const drawn = try drawFan(arena_state.allocator(), sim.sizes, random);
    // The first loop's ceiling is at most a quarter of the fuel, which covers the root's start.
    const fuel = sim.sizes[0].ceiling * random.intRangeAtMost(u64, 4, 12);
    if (sim.trace) std.debug.print("  fan of {d} loops, fuel {d}\n{s}\n", .{ drawn.loops, fuel, drawn.source });
    const view = try box.scope(.{ .limits = .{ .fuel = fuel } });
    defer view.revoke();
    var diag = sdk.Diagnostics.init(sim.gpa);
    defer diag.deinit();
    var run = view.js.exec(drawn.source, .{ .diagnostics = &diag }) catch |err| switch (err) {
        error.Limited => return checkEnded(sim, diag.output, fuel),
        else => return err,
    };
    defer run.deinit();
    try checkEnded(sim, run.output, fuel);
}

/// The source of each cell in a chain, as a JavaScript string literal. The cell at `n`
/// starts a copy of itself at `n - 1`, and the cell at 0 runs the leaf script.
const chain_source =
    \\`import * as cell from 'zembed:cell'
    \\const c = cell.context
    \\const why = e => e.message
    \\if (c.n > 0) {
    \\  const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
    \\  text(r.status === 'ok' ? r.output[0].text : r.status)
    \\} else if (c.leaf === 'sh') text(await tools.sh.exec('echo ran').then(r => r.stdout.trim(), why))
    \\else if (c.leaf === 'py') text(await tools.py.exec('print("ran")').then(r => r.stdout.trim(), why))
    \\else text(await tools.hop.run().then(String, why))`
;

/// The script at the end of a chain: the leaf cell's own, or a handler's that the leaf calls.
const Leaf = enum { sh, py, hop };

/// Runs `echo ran` on the handler's view, one level below the handler, and answers its text
/// or its refusal.
fn hop(_: ?*anyopaque, _: std.Io, invocation: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    assert(invocation.name.len > 0);
    var result = invocation.runtime.sh.exec("echo ran") catch |err| return .{ .message = @errorName(err) };
    defer result.deinit();
    assert(result.exit_code == 0);
    return .{ .value = "\"ran\"" };
}

fn chain(sim: *Sim, box: *Runtime, random: std.Random) !void {
    const depth = random.intRangeAtMost(u32, 12, 16);
    const leaf = random.enumValue(Leaf);
    var buf: [1024]u8 = undefined;
    var source = Writer.fixed(&buf);
    try source.print("const chain = {s}\n", .{chain_source});
    try source.print("const r = await tools.js.exec(chain, {{ context: {{ chain, n: {d}, leaf: '{t}' }} }})\n", .{ depth - 1, leaf });
    try source.writeAll("text(r.status === 'ok' ? r.output[0].text : r.status)");
    // B2: the leaf cell at 16 stops at its first call, as at a `js.exec`. Below it, a script
    // sits one level below the cell, and a handler's script two levels below.
    const levels: u32 = if (leaf == .hop) 2 else 1;
    const expected = if (depth == 16) "limited" else if (depth + levels <= 16) "ran" else "Limit";
    if (sim.trace) std.debug.print("  chain of {d} cells, {t} leaf, expects {s}\n", .{ depth, leaf, expected });
    var run = try box.js.exec(source.buffered(), .{});
    defer run.deinit();
    if (run.output.len != 1) return error.Broken;
    if (!std.mem.eql(u8, run.output[0].text, expected)) return error.Broken;
    if (depth + levels > 16) sim.totals.refused += 1;
}

fn shell(sim: *Sim, box: *Runtime, random: std.Random) !void {
    var buf: [1024]u8 = undefined;
    var source = Writer.fixed(&buf);
    var spent: u64 = 0;
    var line: [128]u8 = undefined;
    var lines = Writer.fixed(&line);
    for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
        const size = sim.sizes[3 + random.uintLessThan(usize, 3)];
        lines.end = 0;
        try loop(&lines, size);
        try source.print("python -c '{s}'; ", .{lines.buffered()});
        spent += size.floor;
    }
    const jobs = random.uintLessThan(usize, 3);
    const background = sim.sizes[random.uintLessThan(usize, 3)];
    lines.end = 0;
    try loop(&lines, background);
    for (0..jobs) |_| try source.print("({s}) & ", .{lines.buffered()});
    spent += background.floor * jobs;
    try source.writeAll("wait; echo ended");
    const fuel = random.intRangeAtMost(u64, 600_000, 2_400_000);
    if (sim.trace) std.debug.print("  shell, fuel {d}, floors {d}\n{s}\n", .{ fuel, spent, source.buffered() });
    // Only an owner spawns a manual script, so the shell gets its own runtime.
    _ = box;
    var owner = try Runtime.create(sim.gpa, sim.io, .{
        .limits = .{ .fuel = fuel },
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer owner.deinit();
    var cell = owner.sh.spawn(source.buffered(), .{}) catch |err| switch (err) {
        // A bound ended the script, which any schedule allows.
        error.Limit => return,
        else => return err,
    };
    defer cell.deinit();
    if (try cell.next() != null) return error.Broken;
    // B1: a `python -c` and a background job pay from the shell's fuel.
    if (spent >= fuel) return error.Broken;
    if (std.mem.indexOf(u8, cell.state().value.?, "ended") == null) return error.Broken;
    sim.totals.ended += 1;
}

fn schedule(sim: *Sim, box: *Runtime, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const kind: Kind = @fromBackingInt(@intCast(seed % 3));
    sim.totals.kinds[@backingInt(kind)] += 1;
    if (sim.trace) std.debug.print("seed {d}: {t}\n", .{ seed, kind });
    switch (kind) {
        .fan => try fan(sim, box, random),
        .chain => try chain(sim, box, random),
        .shell => try shell(sim, box, random),
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: budget_sim <first seed> <count> [--trace]\n", .{});
        std.process.exit(2);
    }
    const first = try std.fmt.parseInt(u64, args[1], 10);
    const count = try std.fmt.parseInt(u64, args[2], 10);
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    const gpa = init.gpa;
    var box = try Runtime.create(gpa, init.io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python(), sdk.tool(.{
            .name = "hop",
            .actions = &.{.{ .name = "run", .run = hop }},
        }) },
    });
    defer box.deinit();
    var sizes = sizes_template;
    try calibrate(&box, &sizes);
    if (trace) for (sizes) |size| {
        std.debug.print("{t} {d}: floor {d}, ceiling {d}\n", .{ size.language, size.rounds, size.floor, size.ceiling });
    };
    var totals: Totals = .{};
    var sim: Sim = .{ .gpa = gpa, .io = init.io, .trace = trace, .sizes = &sizes, .totals = &totals };
    for (first..first + count) |seed| {
        schedule(&sim, &box, seed) catch |err| {
            std.debug.print("budget sim: seed {d} failed with {t}. Replay: zig build sim-budget -Dseed={d}\n", .{ seed, err, seed });
            std.process.exit(1);
        };
    }
    const t = totals;
    std.debug.print("budget sim: {d} seeds from {d}: fan {d}, chain {d}, shell {d}; {d} loops ended, " ++
        "{d} level-17 scripts refused\n", .{ count, first, t.kinds[0], t.kinds[1], t.kinds[2], t.ended, t.refused });
}
