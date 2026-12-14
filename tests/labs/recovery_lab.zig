//! Compare R1 to R4 with every attempt in Recovery.tla, including refusals.
const std = @import("std");
const graph = @import("graph");
const recovery = @import("recovery");
const assert = std.debug.assert;

fn advance(state: recovery.State, node: graph.Node) !recovery.State {
    const event = std.meta.stringToEnum(recovery.Event, node.get("event")) orelse
        return error.UnknownEvent;
    assert(!node.initial);
    assert(std.mem.eql(u8, @tagName(state), node.get("prior")));
    const next = recovery.step(state, event);
    const phase = node.get("phase");
    if ((next != null) != node.boolean("accepted") or
        !std.mem.eql(u8, @tagName(next orelse state), phase))
    {
        std.debug.print("{t} + {t}: found {?t}, model {s} accepted={s}\n", .{
            state, event, next, phase, node.get("accepted"),
        });
        return error.Mismatch;
    }
    return next orelse state;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    const events = std.enums.values(recovery.Event);
    const states = std.enums.values(recovery.State);
    // The initial node precedes one node for every possible state and event pair.
    if (g.nodes.len != 1 + events.len * states.len) return error.IncompleteGraph;
    for (g.outgoing, 0..) |out, source| {
        var state: recovery.State = .idle;
        for (try g.pathTo(arena, source)) |e| state = try advance(state, g.nodes[g.edges[e].to]);
        assert(std.mem.eql(u8, @tagName(state), g.nodes[source].get("phase")));
        if (out.len != events.len) return error.MissingAttempt;
        for (out) |e| {
            assert(g.edges[e].from == source);
            _ = try advance(state, g.nodes[g.edges[e].to]);
        }
    }

    var rng: std.Random.DefaultPrng = .init(20261214);
    for (0..1000) |_| {
        var at = g.initials[0];
        var state: recovery.State = .idle;
        for (0..60) |_| {
            const out = g.outgoing[at];
            at = g.edges[out[rng.random().uintLessThan(u32, events.len)]].to;
            state = try advance(state, g.nodes[at]);
        }
    }
    std.debug.print("recovery: {d} states, {d} edges, 1000 walks of 60 steps\n", .{
        g.nodes.len, g.edges.len,
    });
}
