//! Conformance of the run protocol's fuel (`src/cell/cellrun.zig`) with the executable model in
//! `specs/018-cells/lean/Fuel.lean`, whose theorem `sliced_matches_unsliced` proves that a sliced run
//! ends as an unsliced one. The lab enumerates every program of up to `max_len` steps over an
//! instruction and matches of 1 to 3 units, every budget up to `max_budget`, and every slice up
//! to `max_slice`, and drives each through `cellrun.step` on an engine model. Lean answers the
//! same cases, and each Zig result must equal both Lean's unsliced and sliced results. This
//! follows AWS's differential testing of Cedar against its Lean model (arXiv 2407.01688).
//!
//! The engine model is the fuel rule of `src/run.zig` and `src/strings.zig`: an instruction
//! polls, and stops the run before it runs when the fuel is spent. A match spends `k` units,
//! from the overdraft past the fuel, and stops the run with nothing left when the two hold less.
//!
//! fuel_lab LEAN FUEL_LEAN
const std = @import("std");
const assert = std.debug.assert;
const cellrun = @import("cellrun");

const max_len = 5;
const max_budget = 6;
const max_slice = 4;

/// A step: 0 is an instruction, and `k` above 0 is a match of `k` units.
const Program = []const u8;

/// How a run ends, in `Fuel.lean`'s words: done with the budget left, or failed with `n` steps
/// not yet run.
const Res = union(enum) { done: u64, failed: u64 };

/// Runs `program` with `budget` in slices of `slice` (0 for none) through the run protocol.
fn run(program: Program, budget: u64, slice: u64) Res {
    var state: cellrun.State = .{ .slice = slice };
    var plan = cellrun.step(&state, .{ .start = budget });
    var pc: u32 = 0;
    var fuel: u64 = 0;
    var over: u64 = 0;
    // Each pause takes at least one unit into the slice, so the runs are bounded.
    var runs: u32 = 0;
    while (runs < 4 * (max_budget + max_len) + 4) : (runs += 1) {
        switch (plan) {
            .run => |r| {
                if (r.fuel) |f| {
                    fuel = f.fuel;
                    over = f.overdraft;
                }
                if (r.stage == .jobs) {
                    plan = cellrun.step(&state, .{ .ran = .{
                        .outcome = .value,
                        .left = fuel + over,
                        .settled = .fulfilled,
                    } });
                    continue;
                }
                const outcome: cellrun.Outcome = while (pc < program.len) {
                    const k = program[pc];
                    if (k == 0) {
                        if (fuel == 0) break .out_of_fuel;
                        fuel -= 1;
                    } else {
                        if (fuel + over < k) {
                            fuel = 0;
                            over = 0;
                            break .out_of_fuel;
                        }
                        const from_over = k -| fuel;
                        fuel -|= k;
                        over -= from_over;
                    }
                    pc += 1;
                } else .value;
                plan = cellrun.step(&state, .{ .ran = .{
                    .outcome = outcome,
                    .left = fuel + over,
                } });
            },
            .stop => |s| switch (s.phase) {
                .paused => plan = cellrun.step(&state, .{ .proceed = fuel + over }),
                .done => return .{ .done = fuel + over },
                .failed => {
                    assert(s.reason == .budget);
                    return .{ .failed = program.len - pc };
                },
                else => unreachable,
            },
            .write, .refused => unreachable,
        }
    }
    unreachable;
}

fn render(w: *std.Io.Writer, res: Res) !void {
    switch (res) {
        .done => |left| try w.print("d{d}", .{left}),
        .failed => |n| try w.print("f{d}", .{n}),
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) {
        std.debug.print("usage: fuel_lab LEAN FUEL_LEAN\n", .{});
        std.process.exit(2);
    }

    // Every case once, with the Zig result each line must match.
    var cases: std.Io.Writer.Allocating = .init(gpa);
    var expected: std.Io.Writer.Allocating = .init(gpa);
    const count = try generate(&cases.writer, &expected.writer);
    const path = "/tmp/zembed-fuel-cases.txt";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = cases.written() });
    const result = try std.process.run(
        gpa,
        io,
        .{ .argv = &.{ args[1], "--run", args[2], path }, .stdout_limit = .limited(64 << 20) },
    );
    if (!result.term.success()) {
        std.debug.print("lean failed: {s}\n", .{result.stderr});
        std.process.exit(1);
    }

    // Each Zig line holds the unsliced and the sliced result, and Lean's must be equal.
    var want = std.mem.splitScalar(u8, expected.written(), '\n');
    var got = std.mem.splitScalar(u8, result.stdout, '\n');
    var case_lines = std.mem.splitScalar(u8, cases.written(), '\n');
    var mismatches: u32 = 0;
    while (want.next()) |w| {
        const g = got.next() orelse "";
        const c = case_lines.next() orelse "";
        if (!std.mem.eql(u8, w, g)) {
            mismatches += 1;
            if (mismatches <= 10) std.debug.print("case {s}: zig {s}, lean {s}\n", .{ c, w, g });
        }
    }
    std.debug.print("fuel lab: {d} cases, {d} mismatches\n", .{ count, mismatches });
    if (mismatches > 0) std.process.exit(1);
}

fn generate(cases: *std.Io.Writer, expected: *std.Io.Writer) !u32 {
    var program: [max_len]u8 = undefined;
    var count: u32 = 0;
    var len: u32 = 0;
    while (len <= max_len) : (len += 1) {
        // Programs of `len` steps, each step one of 4 kinds, counted in base 4.
        const total = std.math.pow(u32, 4, len);
        var code: u32 = 0;
        while (code < total) : (code += 1) {
            var rest = code;
            for (program[0..len]) |*s| {
                s.* = @intCast(rest % 4);
                rest /= 4;
            }
            var budget: u64 = 0;
            while (budget <= max_budget) : (budget += 1) {
                const unsliced = run(program[0..len], budget, 0);
                var slice: u64 = 0;
                while (slice <= max_slice) : (slice += 1) {
                    try cases.print("{d} {d}", .{ slice, budget });
                    for (program[0..len]) |s| {
                        if (s == 0) {
                            try cases.writeAll(" i");
                        } else {
                            try cases.print(" {d}", .{s});
                        }
                    }
                    try cases.writeByte('\n');
                    try render(expected, unsliced);
                    try expected.writeByte(' ');
                    if (slice == 0)
                        try expected.writeByte('-')
                    else
                        try render(expected, run(program[0..len], budget, slice));
                    try expected.writeByte('\n');
                    count += 1;
                }
            }
        }
    }
    return count;
}
