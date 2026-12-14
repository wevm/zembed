//! Replay Python.tla edges and seeded request schedules against the VM delivery gate.
const std = @import("std");
const delivery = @import("python");
const graph = @import("graph");
const eql = std.mem.eql;

const Walk = struct {
    base: u32,
    state: delivery.State = .{},

    fn apply(self: *Walk, node: graph.Node) !void {
        if (self.state.id != self.base + node.int("prior")) return error.WrongSourceId;
        if (self.state.pending != node.boolean("waiting")) return error.WrongSourcePhase;
        const expected = node.get("result");
        const id = self.base + node.int("id");
        const op = node.get("op");
        const result: []const u8 = if (eql(u8, op, "issue")) blk: {
            const issued = self.state.issue() catch |err| break :blk @errorName(err);
            if (issued != id) return error.WrongReservation;
            break :blk "issued";
        } else if (eql(u8, op, "accept")) blk: {
            self.state.accept(self.base + node.int("reply")) catch |err| break :blk @errorName(err);
            break :blk "accepted";
        } else return error.UnknownOperation;

        if (!eql(u8, result, expected)) return error.WrongResult;
        if (self.state.id != id) return error.WrongId;
        if (self.state.pending != node.boolean("pending")) return error.WrongPhase;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedGraphAndBound;
    const bound = try std.fmt.parseInt(u32, args[2], 10);
    const base = std.math.maxInt(u32) - bound;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(16 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    const start: Walk = .{ .base = base, .state = .{ .id = base } };

    // Every source admits an issue and each possible reply, including refusals.
    for (g.outgoing) |out| if (out.len != bound + 2) return error.IncompleteGraph;
    for (g.edges, 0..) |edge, index| {
        errdefer std.debug.print("delivery edge {d}: {s}\n", .{ index, edge.label });
        const path = try g.pathTo(arena, edge.from);
        var walk = start;
        for (path) |step| try walk.apply(g.nodes[g.edges[step].to]);
        try walk.apply(g.nodes[edge.to]);
    }

    // Replay at both ends of the ID range until the low walk would diverge.
    for (0..1000) |seed| {
        var rng: std.Random.DefaultPrng = .init(seed);
        const random = rng.random();
        var at = g.initials[0];
        var low: Walk = .{ .base = 0 };
        var high = start;
        for (0..64) |step| {
            errdefer std.debug.print("delivery seed {d}, step {d}\n", .{ seed, step });
            const out = g.outgoing[at];
            at = g.edges[out[random.uintLessThan(u32, @intCast(out.len))]].to;
            const node = g.nodes[at];
            try high.apply(node);
            if (!eql(u8, node.get("result"), "LimitExceeded")) try low.apply(node);
        }
    }
    std.debug.print("delivery: {d} states, {d} edges, 1000 seeds x 64 steps\n", .{
        g.nodes.len, g.edges.len,
    });
}
