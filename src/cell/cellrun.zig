//! The run protocol of a Code Mode cell on the zembed engine (`src/cell/cell.zig`):
//! when a run gets fuel and how much, whether a run that stopped on its fuel pauses or fails,
//! which stage a paused cell continues, and which host calls each stop allows. The cell reports
//! an event, `step` answers with a `Plan`, and the cell carries out the plan on the engine. Pure:
//! no I/O, no clock, no allocation.
//!
//! Model: `specs/javascript/018-cells/tla/Cellrun.tla`.
//! Each rule names its law in `specs/javascript/018-cells/README.md` (C1 to C7).
//!
//! A run is one engine call: the cell's module, the prelude's `resolve` for a settled nested
//! call, or the job queue. The engine stops a run between two instructions when its fuel is
//! spent (`js.proceed`), so a cell runs its budget in slices and a host may write a snapshot at
//! any stop (`js.snapshot`), including a wait for a host call.
//!
//! Fuel: the cell's budget is `left`, the fuel the engine holds plus its overdraft. A slice gives
//! a run `min(slice, left)` as fuel and the rest as overdraft, which only a regular expression
//! match spends, since a match cannot stop midway (`strings.zig`). So a sliced run spends exactly
//! what an unsliced run spends, and fails on its budget at the same step.
const std = @import("std");
const assert = std.debug.assert;

pub const Phase = enum(u8) {
    /// Not started.
    idle,
    /// A run is on the engine.
    running,
    /// The last run stopped on its slice's fuel, with budget left.
    paused,
    /// The module waits on nested calls the host settles.
    waiting,
    done,
    failed,
    /// A run stopped inside a synchronous host call, which waits on its answer. The stage
    /// stays, and the answer continues it (C5).
    blocked,
};

/// What a run is, and so what a paused cell continues.
pub const Stage = enum(u8) { none, module, resolve, jobs };

/// How an engine call returned.
pub const Outcome = enum(u8) {
    value,
    threw,
    exited,
    out_of_fuel,
    out_of_memory,
    /// The prelude's `resolve` found no waiting call with the id the host named.
    unknown_call,
    /// A synchronous host call blocked between two instructions with its fuel unspent.
    blocked,
};

/// The state of the cell's module promise after the jobs drained.
pub const Settled = enum(u8) { pending, fulfilled, rejected };

pub const State = struct {
    phase: Phase = .idle,
    stage: Stage = .none,
    /// Fuel per run, or 0 for one run with the whole budget.
    slice: u64,
};

pub const Event = union(enum) {
    /// The host starts the cell. `left` is its budget.
    start: u64,
    /// The engine returned from the run of the current stage. `left` is the fuel it holds plus
    /// its overdraft. `settled` is the module's state, read only after the jobs drained.
    ran: struct { outcome: Outcome, left: u64, settled: Settled = .pending },
    /// The host continues a paused cell, with the budget left.
    proceed: u64,
    /// The host settles a nested call of a waiting cell, or answers the call a blocked cell
    /// waits on, with the budget left.
    resolve: u64,
    /// The host asks to write a snapshot.
    snapshot,
};

/// Fuel for one run: `fuel` now, and `overdraft` that only a match may spend past it.
pub const Fuel = struct { fuel: u64, overdraft: u64 };

pub const Plan = union(enum) {
    /// Run `stage` on the engine with this fuel. A run of the jobs after a module or resolve run
    /// keeps the fuel that run left, so its fuel is null.
    run: struct { stage: Stage, fuel: ?Fuel },
    /// The cell stopped: `paused`, `waiting`, `done`, or `failed`.
    stop: Stop,
    /// Write the snapshot now, between two instructions.
    write,
    /// The event does not apply in this phase. Nothing changed.
    refused,
};

pub const Stop = struct {
    phase: Phase,
    reason: Reason = .none,

    pub const Reason = enum(u8) {
        none,
        /// The cell failed because its budget ran out, so it reports the budget's error.
        budget,
        /// The host named a call the cell does not wait on. The cell waits as before.
        unknown_call,
    };
};

/// The fuel of the next run (C1, C2): one slice of `left`, or all of it, and the rest as the
/// overdraft, so the two sum to `left`.
pub fn refuel(slice: u64, left: u64) Fuel {
    const now = if (slice == 0) left else @min(slice, left);
    const out: Fuel = .{ .fuel = now, .overdraft = left - now };
    assert(out.fuel +| out.overdraft == left);
    assert(slice == 0 or out.fuel <= slice);
    return out;
}

pub fn step(state: *State, event: Event) Plan {
    const before = state.*;
    const plan = decide(state, event);
    // C4: a refused event changes nothing.
    if (plan == .refused) assert(std.meta.eql(before, state.*));
    // C6: an ended cell stays ended.
    if (before.phase == .done or before.phase == .failed) {
        if (plan != .refused) assert(plan == .write);
    }
    return plan;
}

fn decide(state: *State, event: Event) Plan {
    switch (event) {
        .start => |left| {
            if (state.phase != .idle) return .refused;
            return begin(state, .module, left);
        },
        // C4: proceed only on a paused cell, which continues the stage it stopped in (C5).
        .proceed => |left| {
            if (state.phase != .paused) return .refused;
            return continueStage(state, left);
        },
        // C4: a nested call settles only while the cell waits, never on a paused cell. A
        // blocked cell's answer continues the stage the call blocked in (C5).
        .resolve => |left| {
            if (state.phase == .blocked) return continueStage(state, left);
            if (state.phase != .waiting) return .refused;
            return begin(state, .resolve, left);
        },
        // C4: a snapshot only between runs, at a stop. An ended cell may still write one.
        .snapshot => return switch (state.phase) {
            .paused, .waiting, .blocked, .done, .failed => .write,
            .idle, .running => .refused,
        },
        .ran => |r| {
            if (state.phase != .running) return .refused;
            return ran(state, r.outcome, r.left, r.settled);
        },
    }
}

/// Continues the stage a paused or blocked cell stopped in, as the engine holds it (C5).
fn continueStage(state: *State, left: u64) Plan {
    assert(state.phase == .paused or state.phase == .blocked);
    assert(state.stage != .none);
    return begin(state, state.stage, left);
}

fn begin(state: *State, stage: Stage, left: u64) Plan {
    assert(stage != .none);
    state.phase = .running;
    state.stage = stage;
    return .{ .run = .{ .stage = stage, .fuel = refuel(state.slice, left) } };
}

fn ran(state: *State, outcome: Outcome, left: u64, settled: Settled) Plan {
    assert(state.stage != .none);
    switch (outcome) {
        .value => {
            // The module or a resolve returned: the jobs run next on the fuel it left.
            if (state.stage != .jobs) {
                state.stage = .jobs;
                return .{ .run = .{ .stage = .jobs, .fuel = null } };
            }
            return switch (settled) {
                .pending => stop(state, .{ .phase = .waiting }),
                .fulfilled => stop(state, .{ .phase = .done }),
                .rejected => stop(state, .{ .phase = .failed }),
            };
        },
        // C3: a run that stopped on its fuel pauses while budget is left, and fails once none
        // is. The stage stays, so `proceed` continues it (C5).
        .out_of_fuel => {
            if (left == 0) return stop(state, .{ .phase = .failed, .reason = .budget });
            assert(state.slice != 0);
            state.phase = .paused;
            return .{ .stop = .{ .phase = .paused } };
        },
        // The engine kept the fuel of the blocked call, so the budget left is the run's.
        .blocked => {
            state.phase = .blocked;
            return .{ .stop = .{ .phase = .blocked } };
        },
        .exited => return stop(state, .{ .phase = .done }),
        .unknown_call => {
            assert(state.stage == .resolve);
            return stop(state, .{ .phase = .waiting, .reason = .unknown_call });
        },
        .threw, .out_of_memory => return stop(state, .{ .phase = .failed }),
    }
}

fn stop(state: *State, s: Stop) Plan {
    assert(s.phase != .paused);
    assert(s.phase != .running);
    state.phase = s.phase;
    state.stage = .none;
    return .{ .stop = s };
}
