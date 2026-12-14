//! Walk Forks.tla with the real apply gate. The lab owns the abstract bytes and rights.
const std = @import("std");
const forks = @import("forks");
const graph = @import("graph");
const eql = std.mem.eql;

const Lab = struct {
    parent: []const u8 = "A",
    revision: u32 = 1,
    branch: []const u8 = "X",
    review: []const u8 = "none",
    allowed: bool = true,
    result: []const u8 = "pending",

    fn step(self: *Lab, label: []const u8) !void {
        if (eql(u8, label, "Freeze")) {
            self.review = self.branch;
        } else if (eql(u8, label, "Edit")) {
            self.branch = "Y";
        } else if (eql(u8, label, "Write")) {
            self.parent = if (self.revision == 1) "B" else "A";
            self.revision += 1;
        } else if (eql(u8, label, "Revoke")) {
            self.allowed = false;
        } else if (eql(u8, label, "Apply")) {
            const decision = forks.decide(1, self.revision, self.allowed);
            self.result = @tagName(decision);
            if (decision == .publish) {
                self.parent = self.review;
                self.revision += 1;
            }
        } else if (!eql(u8, label, "Rest")) return error.UnknownAction;
    }

    fn compare(self: Lab, node: graph.Node) !void {
        if (!eql(u8, self.result, node.get("result"))) return error.Decision;
        if (!eql(u8, self.parent, node.get("parent"))) return error.Parent;
        if (self.revision != node.int("revision")) return error.Revision;
        if (!eql(u8, self.branch, node.get("branch"))) return error.Branch;
        if (!eql(u8, self.review, node.get("review"))) return error.Review;
        if (self.allowed != node.boolean("allowed")) return error.Permission;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.ExpectedOneInitial;
    try (Lab{}).compare(g.nodes[g.initials[0]]);

    var applies: u32 = 0;
    for (g.edges) |edge| {
        var lab: Lab = .{};
        const path = try g.pathTo(arena, edge.from);
        for (path) |index| try lab.step(g.edges[index].label);
        try lab.compare(g.nodes[edge.from]);
        try lab.step(edge.label);
        try lab.compare(g.nodes[edge.to]);
        if (eql(u8, edge.label, "Apply")) applies += 1;
    }
    // Three parent revisions, two branch values and two permission states.
    if (applies != 3 * 2 * 2) return error.MissingDecision;

    var rng: std.Random.DefaultPrng = .init(20261214);
    const walks = 1000;
    for (0..walks) |_| {
        var lab: Lab = .{};
        var at = g.initials[0];
        // Freeze, edit, two writes, revoke and apply visit at most six edges before rest.
        for (0..6) |_| {
            const outgoing = g.outgoing[at];
            const edge = g.edges[outgoing[rng.random().uintLessThan(u32, @intCast(outgoing.len))]];
            try lab.step(edge.label);
            at = edge.to;
            try lab.compare(g.nodes[at]);
            if (!eql(u8, lab.result, "pending")) break;
        } else return error.NoDecision;
    }
    std.debug.print("forks: {d} states, {d} edges, {d} apply edges, {d} random walks\n", .{
        g.nodes.len, g.edges.len, applies, walks,
    });
}
