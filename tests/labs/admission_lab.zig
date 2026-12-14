//! Compare every decision in SH-002 with the pure gate, then walk repeated admissions.
const std = @import("std");
const admission = @import("admission");
const graph = @import("graph");
const assert = std.debug.assert;

/// Admission keeps no history. Each edge's source supplies the entire input.
fn walk(g: graph.Graph, edge: graph.Edge) !void {
    const from = g.nodes[edge.from];
    const to = g.nodes[edge.to];
    const pending = std.mem.eql(u8, to.get("plan"), "pending");
    if (std.mem.eql(u8, edge.label, "Preflight")) {
        assert(from.initial);
        assert(to.boolean("checked"));
        assert(pending);
        return;
    }
    if (std.mem.eql(u8, edge.label, "Reset")) {
        assert(!std.mem.eql(u8, from.get("plan"), "pending"));
        assert(to.initial);
        return;
    }
    if (!std.mem.eql(u8, edge.label, "Decide")) return error.UnknownAction;
    assert(from.boolean("checked"));
    assert(std.mem.eql(u8, from.get("plan"), "pending"));
    const supported = from.boolean("supported");
    const denied = from.boolean("denied");
    const execute = from.boolean("execute");
    const actual = admission.decide(supported, denied, execute);
    if (!std.mem.eql(u8, @tagName(actual), to.get("plan"))) {
        std.debug.print("decide({}, {}, {}): expected {s}, found {s}\n", .{
            supported, denied, execute, to.get("plan"), @tagName(actual),
        });
        return error.Mismatch;
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const g = try graph.Graph.parse(arena, text);
    // One initial state and a preflight, decision and reset for each Boolean triple.
    if (g.initials.len != 1 or g.nodes.len != 17 or g.edges.len != 24) return error.IncompleteGraph;
    for (g.edges) |edge| try walk(g, edge);

    var rng = std.Random.DefaultPrng.init(20261214);
    const random = rng.random();
    for (0..1000) |_| {
        var at = g.initials[0];
        for (0..60) |_| {
            const out = g.outgoing[at];
            const edge = g.edges[out[random.uintLessThan(u32, @intCast(out.len))]];
            try walk(g, edge);
            at = edge.to;
        }
        assert(at == g.initials[0]);
    }
    std.debug.print("conformance: {d} states, {d} edges, 1000 random walks of 60 steps\n", .{
        g.nodes.len, g.edges.len,
    });
}
