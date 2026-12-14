//! Compare the pure journal decision with each request edge of Mounts.tla.
//! Reset returns to the only idle state. No decision carries state across requests.
const std = @import("std");
const graph = @import("graph");
const mounts = @import("mounts");

fn walk(g: graph.Graph, edge: graph.Edge) !void {
    const node = g.nodes[edge.to];
    if (std.mem.eql(u8, edge.label, "Reset")) {
        if (!node.initial) return error.InvalidReset;
        return;
    }
    if (!std.mem.eql(u8, edge.label, "Request")) return error.UnknownAction;
    if (!g.nodes[edge.from].initial) return error.InvalidRequest;

    const record = std.meta.stringToEnum(mounts.Record, node.get("record")) orelse
        return error.InvalidRecord;
    const op = std.meta.stringToEnum(mounts.Op, node.get("op")) orelse
        return error.InvalidOp;
    const action = mounts.decide(
        node.boolean("binding"),
        node.boolean("epoch"),
        node.boolean("exact"),
        record,
        node.boolean("revision"),
        op,
        node.boolean("present"),
    );
    if (!std.mem.eql(u8, @tagName(action), node.get("result"))) {
        for (node.vars) |v| std.debug.print("{s}={s} ", .{ v.name, v.value });
        std.debug.print("decision={s}\n", .{@tagName(action)});
        return error.DecisionMismatch;
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.MissingGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const g = try graph.Graph.parse(arena, text);

    // Five flags, three journal states and three operations, each with a return to idle.
    const requests = (1 << 5) * 3 * 3;
    if (g.initials.len != 1 or g.nodes.len != requests + 1) return error.IncompleteGraph;
    if (g.edges.len != requests * 2) return error.IncompleteGraph;
    for (g.edges) |edge| try walk(g, edge);

    var rng: std.Random.DefaultPrng = .init(20261214);
    const random = rng.random();
    var at = g.initials[0];
    for (0..1000) |_| {
        const out = g.outgoing[at];
        if (out.len == 0) return error.DeadEnd;
        const edge = g.edges[out[random.uintLessThan(usize, out.len)]];
        try walk(g, edge);
        at = edge.to;
    }
    std.debug.assert(at == g.initials[0]);
    std.debug.assert(g.outgoing[at].len == requests);
    std.debug.print("mounts: {d} states, {d} edges, 1000 seeded steps\n", .{
        g.nodes.len, g.edges.len,
    });
}
