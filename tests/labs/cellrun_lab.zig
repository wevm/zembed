//! Conformance lab for `src/cell/cellrun.zig` against `specs/javascript/018-cells/tla/Cellrun.tla`.
//!
//! Usage: cellrun_lab <graph.dot> <Budget> <Slice>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state with the model's through `refines`. At every state it also sends each event the
//! model has no edge for, such as a settlement of a paused cell, to a copy of the module, and
//! requires a refusal that changes nothing. A mismatch prints the path and exits 1. Same
//! mechanism as `queue_lab.zig`.
const std = @import("std");
const assert = std.debug.assert;
const cellrun = @import("cellrun");
const graph = @import("graph");

/// What a snapshot keeps: the module's state and the engine's fuel, spend, and stage.
const Saved = struct {
    state: cellrun.State,
    fuel: u64,
    overdraft: u64,
    spent: u64,
    engine_at: cellrun.Stage,
    resolves: u32,
};

/// What the lab keeps beside the module: the engine's fuel and the world the model records,
/// rebuilt from events and the plans `step` returns, since the cell acts on plans and nothing
/// else.
const Lab = struct {
    state: cellrun.State,
    fuel: u64,
    overdraft: u64 = 0,
    spent: u64 = 0,
    budget_failed: bool = false,
    engine_at: cellrun.Stage = .none,
    resumed: bool = true,
    answered: bool = true,
    last_kind: []const u8 = "none",
    last_at: cellrun.Phase = .idle,
    resolves: u32 = 0,
    crashes: u32 = 0,
    thawed: bool = false,
    saved: ?Saved = null,

    fn init() Lab {
        return .{ .state = .{ .slice = config_slice }, .fuel = config_budget };
    }

    fn left(lab: Lab) u64 {
        return lab.fuel + lab.overdraft;
    }

    /// A host call that runs a stage: the plan must name it, with fuel that sums to the budget
    /// left.
    fn begin(lab: *Lab, kind: []const u8, event: cellrun.Event) bool {
        const at = lab.state.phase;
        const total = lab.left();
        const plan = cellrun.step(&lab.state, event);
        if (plan != .run) return false;
        const fuel = plan.run.fuel orelse return false;
        if (fuel.fuel + fuel.overdraft != total) return false;
        lab.fuel = fuel.fuel;
        lab.overdraft = fuel.overdraft;
        lab.last_kind = kind;
        lab.last_at = at;
        return true;
    }

    /// The engine returned. Returns false when the plan is not the stop `want` names.
    fn ran(
        lab: *Lab,
        outcome: cellrun.Outcome,
        settled: cellrun.Settled,
        want: cellrun.Phase,
    ) bool {
        const event: cellrun.Event = .{ .ran = .{
            .outcome = outcome,
            .left = lab.left(),
            .settled = settled,
        } };
        const plan = cellrun.step(&lab.state, event);
        if (plan != .stop or plan.stop.phase != want) return false;
        lab.budget_failed = plan.stop.reason == .budget;
        return true;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (is(label, "Rest")) return true;
        if (is(label, "Start")) return lab.begin("start", .{ .start = lab.left() });
        if (is(label, "Proceed")) {
            if (!lab.begin("proceed", .{ .proceed = lab.left() })) return false;
            lab.resumed = lab.resumed and lab.state.stage == lab.engine_at;
            return true;
        }
        if (is(label, "Resolve")) {
            lab.resolves += 1;
            return lab.begin("resolve", .{ .resolve = lab.left() });
        }
        if (is(label, "Answer")) {
            lab.resolves += 1;
            if (!lab.begin("resolve", .{ .resolve = lab.left() })) return false;
            lab.answered = lab.answered and lab.state.stage == lab.engine_at;
            return true;
        }
        if (is(label, "Block")) {
            const stage = lab.state.stage;
            const plan = cellrun.step(
                &lab.state,
                .{ .ran = .{ .outcome = .blocked, .left = lab.left() } },
            );
            if (plan != .stop or plan.stop.phase != .blocked) return false;
            lab.engine_at = stage;
            return true;
        }
        if (is(label, "SpendFuel")) {
            lab.fuel -= 1;
            lab.spent += 1;
            return true;
        }
        if (is(label, "SpendOverdraft")) {
            lab.overdraft -= 1;
            lab.spent += 1;
            return true;
        }
        if (is(label, "ReturnValue")) {
            const plan = cellrun.step(
                &lab.state,
                .{ .ran = .{ .outcome = .value, .left = lab.left() } },
            );
            return plan == .run and plan.run.stage == .jobs and plan.run.fuel == null;
        }
        if (is(label, "DrainPending")) return lab.ran(.value, .pending, .waiting);
        if (is(label, "DrainFulfilled")) return lab.ran(.value, .fulfilled, .done);
        if (is(label, "DrainRejected")) return lab.ran(.value, .rejected, .failed);
        if (is(label, "Threw")) return lab.ran(.threw, .pending, .failed);
        if (is(label, "Exited")) return lab.ran(.exited, .pending, .done);
        if (is(label, "OutOfFuel")) {
            const stage = lab.state.stage;
            const plan = cellrun.step(
                &lab.state,
                .{ .ran = .{ .outcome = .out_of_fuel, .left = lab.left() } },
            );
            if (plan != .stop) return false;
            if (plan.stop.phase == .paused) {
                lab.engine_at = stage;
            } else {
                lab.budget_failed = plan.stop.reason == .budget;
            }
            return true;
        }
        return lab.persistence(label);
    }

    fn persistence(lab: *Lab, label: []const u8) bool {
        if (std.mem.eql(u8, label, "Snapshot")) {
            const at = lab.state.phase;
            if (cellrun.step(&lab.state, .snapshot) != .write) return false;
            lab.saved = .{
                .state = lab.state,
                .fuel = lab.fuel,
                .overdraft = lab.overdraft,
                .spent = lab.spent,
                .engine_at = lab.engine_at,
                .resolves = lab.resolves,
            };
            lab.last_kind = "snapshot";
            lab.last_at = at;
            return true;
        }
        if (std.mem.eql(u8, label, "Thaw")) {
            const s = lab.saved orelse return false;
            lab.state = s.state;
            lab.fuel = s.fuel;
            lab.overdraft = s.overdraft;
            lab.spent = s.spent;
            lab.engine_at = s.engine_at;
            lab.resolves = s.resolves;
            lab.last_kind = "thaw";
            lab.last_at = s.state.phase;
            lab.crashes += 1;
            lab.thawed = true;
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

/// The refinement mapping: `phase` and `stage` are the module's own fields, and the rest is the
/// engine and the world rebuilt from events and plans.
fn refines(lab: Lab, node: graph.Node, buf: []u8) ?[]const u8 {
    if (!std.mem.eql(u8, @tagName(lab.state.phase), node.get("phase"))) return "phase";
    if (!std.mem.eql(u8, @tagName(lab.state.stage), node.get("stage"))) return "stage";
    if (lab.fuel != node.int("fuel")) return "fuel";
    if (lab.overdraft != node.int("overdraft")) return "overdraft";
    if (lab.spent != node.int("spent")) return "spent";
    const reason: []const u8 = if (lab.budget_failed) "budget" else "none";
    if (!std.mem.eql(u8, reason, node.get("reason"))) return "reason";
    if (!std.mem.eql(u8, @tagName(lab.engine_at), node.get("engineAt"))) return "engineAt";
    if (lab.resumed != node.boolean("resumed")) return "resumed";
    if (lab.answered != node.boolean("answered")) return "answered";
    const host = std.fmt.bufPrint(
        buf,
        "[kind |-> \\\"{s}\\\", at |-> \\\"{s}\\\"]",
        .{ lab.last_kind, @tagName(lab.last_at) },
    ) catch unreachable;
    if (!std.mem.eql(u8, host, node.get("lastHost"))) return "lastHost";
    if (lab.resolves != node.int("resolves")) return "resolves";
    if (lab.crashes != node.int("crashes")) return "crashes";
    if (lab.thawed != node.boolean("thawed")) return "thawed";
    if ((lab.saved == null) != std.mem.eql(u8, node.get("saved"), "<<>>")) return "saved";
    return null;
}

/// Sends every event the model has no edge for in this state to a copy of the module, and
/// requires its refusal and an unchanged state (C4). Returns the event that failed.
fn probe(lab: Lab) ?[]const u8 {
    const s = lab.state;
    const left = lab.left();
    if (s.phase != .idle and !refused(s, .{ .start = left })) return "start";
    if (s.phase != .paused and !refused(s, .{ .proceed = left })) return "proceed";
    const settles = s.phase == .waiting or s.phase == .blocked;
    if (!settles and !refused(s, .{ .resolve = left })) return "resolve";
    if ((s.phase == .idle or s.phase == .running) and !refused(s, .snapshot)) return "snapshot";
    if (s.phase != .running and !refused(s, .{ .ran = .{ .outcome = .value, .left = left } }))
        return "ran";
    return null;
}

fn refused(before: cellrun.State, event: cellrun.Event) bool {
    var after = before;
    if (cellrun.step(&after, event) != .refused) return false;
    return std.meta.eql(before, after);
}

const Failure = error{Mismatch};

/// The config's `Budget` and `Slice`, from the command line.
var config_budget: u64 = 0;
var config_slice: u64 = 0;

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var lab = Lab.init();
    var buf: [128]u8 = undefined;
    if (refines(lab, g.nodes[g.initials[0]], &buf)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to], &buf)) |field| return report(g, path, i, field, lab);
        if (probe(lab)) |event| return report(g, path, i, event, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: phase={s} stage={s} fuel={d} overdraft={d}\n",
        .{ @tagName(lab.state.phase), @tagName(lab.state.stage), lab.fuel, lab.overdraft },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print("  model:  phase={s} stage={s} fuel={s} overdraft={s}\n", .{
            node.get("phase"), node.get("stage"), node.get("fuel"), node.get("overdraft"),
        });
    }
    return error.Mismatch;
}

/// The shortest path from the initial state to `target`, written into `out`.
fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !void {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |e| : (at = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: cellrun_lab <graph.dot> <Budget> <Slice>\n", .{});
        std.process.exit(2);
    }
    config_budget = try std.fmt.parseInt(u64, args[2], 10);
    config_slice = try std.fmt.parseInt(u64, args[3], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often, as fx's driver does.
    var rng: std.Random.DefaultPrng = .init(20261208);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..60) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            var total: f64 = 0;
            for (out) |e| total += 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
            var pick = random.float(f64) * total;
            const chosen = for (out) |e| {
                pick -= 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
                if (pick <= 0) break e;
            } else out[out.len - 1];
            taken[chosen] += 1;
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(g, path.items) catch std.process.exit(1);
    }
    assert(walked == g.edges.len);
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
