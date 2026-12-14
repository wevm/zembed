//! Compare R1 to R6 with every attempt in Recovery.tla, including refusals.
const std = @import("std");
const graph = @import("graph");
const recovery = @import("recovery");
const assert = std.debug.assert;

const receipts = [_]u32{ 3, 1, 2 };
const Job = struct {
    phase: recovery.State = .idle,
    recorded: bool = false,
    cursor: u32 = 0,
};

fn advance(state: Job, node: graph.Node) !Job {
    assert(!node.initial);
    assert(std.mem.eql(u8, @tagName(state.phase), node.get("prior")));
    assert(state.cursor == node.int("before"));
    const name = node.get("event");
    var next = state;
    if (std.mem.eql(u8, name, "record")) {
        assert(state.phase == .accepted);
        next.recorded = true;
        if (!node.boolean("accepted")) return error.MissingRecord;
    } else if (std.mem.eql(u8, name, "resume")) {
        assert(state.recorded);
        if (node.boolean("accepted") != (state.phase == .accepted)) return error.BadResume;
    } else if (std.mem.eql(u8, name, "deliver")) {
        assert(state.recorded);
        const supplied = node.int("supplied");
        // Even a matching call must fail at the end of the journal.
        const call = if (state.cursor < receipts.len) receipts[state.cursor] else supplied;
        const cursor = recovery.deliver(call, supplied, state.cursor, receipts.len);
        if ((cursor != null) != node.boolean("accepted")) return error.BadDelivery;
        if (cursor) |n| {
            next.cursor = n;
            if (n == receipts.len)
                next.phase = recovery.step(state.phase, .seal_effect) orelse return error.NoSeal;
        }
    } else {
        const event = std.meta.stringToEnum(recovery.Event, name) orelse return error.UnknownEvent;
        const phase = recovery.step(state.phase, event);
        if ((phase != null) != node.boolean("accepted")) return error.BadTransition;
        next.phase = phase orelse state.phase;
    }
    if (next.cursor != node.int("cursor") or next.recorded != node.boolean("recorded") or
        !std.mem.eql(u8, @tagName(next.phase), node.get("phase"))) return error.Mismatch;
    return next;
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
    // Each recorded cursor adds one resume and every supplied call, even after completion.
    const width = receipts.len + 1;
    const protocol_nodes = 1 + events.len * states.len;
    if (g.nodes.len != protocol_nodes + 1 + width * width) return error.IncompleteGraph;
    for (g.outgoing, 0..) |out, source| {
        var state: Job = .{};
        for (try g.pathTo(arena, source)) |e| state = try advance(state, g.nodes[g.edges[e].to]);
        assert(std.mem.eql(u8, @tagName(state.phase), g.nodes[source].get("phase")));
        const attempts = events.len + @as(u32, @intFromBool(state.phase == .accepted));
        if (out.len != (if (state.recorded) width else attempts)) return error.MissingAttempt;
        for (out) |e| {
            assert(g.edges[e].from == source);
            _ = try advance(state, g.nodes[g.edges[e].to]);
        }
    }

    var rng: std.Random.DefaultPrng = .init(20261214);
    for (0..1000) |_| {
        var at = g.initials[0];
        var state: Job = .{};
        for (0..60) |_| {
            const out = g.outgoing[at];
            at = g.edges[out[rng.random().uintLessThan(u32, @intCast(out.len))]].to;
            state = try advance(state, g.nodes[at]);
        }
    }
    std.debug.print("recovery: {d} states, {d} edges, 1000 walks of 60 steps\n", .{
        g.nodes.len, g.edges.len,
    });
}
