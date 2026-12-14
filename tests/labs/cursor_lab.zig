//! Replay Cursor.tla schedules against the utility offset and the count the host retains.
const std = @import("std");
const cursor = @import("cursor");
const graph = @import("graph");
const assert = std.debug.assert;

const Writer = struct {
    total: u32,
    sent: u32 = 0,
    due: u32 = 0,

    fn step(self: *Writer, g: graph.Graph, edge: graph.Edge) !void {
        const to = g.nodes[edge.to];
        const label = edge.label;
        if (std.mem.eql(u8, label, "Accept")) {
            assert(self.due == 0);
            self.due = to.int("due");
            assert(self.due > 0);
        } else if (std.mem.eql(u8, label, "Ack")) {
            self.sent = try cursor.advance(self.sent, self.total, self.due);
            self.due = 0;
        } else {
            // Neither a drain nor a restart consumes a pending acknowledgment.
            for ([_][]const u8{ "Drain", "Crash", "Resume", "Rest" }) |name| {
                if (std.mem.eql(u8, label, name)) break;
            } else return error.UnknownAction;
        }
        if (self.sent != to.int("sent") or self.due != to.int("due")) {
            std.debug.print("{s} {d}->{d}: sent={d} due={d}\n", .{
                label, edge.from, edge.to, self.sent, self.due,
            });
            return error.Mismatch;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(16 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    var total: u32 = 0;
    for (g.nodes) |node| total = @max(total, node.int("sent"));
    if (total < 2) return error.NoPartialWrite;

    var continued = false;
    for (g.edges) |edge| {
        var writer: Writer = .{ .total = total };
        for (try g.pathTo(arena, edge.from)) |e| try writer.step(g, g.edges[e]);
        try writer.step(g, edge);
        if (g.nodes[edge.to].boolean("cut") and writer.sent == total) continued = true;
    }
    if (!continued) return error.NoContinuation;

    var rng: std.Random.DefaultPrng = .init(20261214);
    for (0..1000) |_| {
        var writer: Writer = .{ .total = total };
        var at = g.initials[0];
        for (0..32) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            const edge = g.edges[out[rng.random().uintLessThan(u32, @intCast(out.len))]];
            assert(edge.from == at);
            try writer.step(g, edge);
            at = edge.to;
        }
    }

    // A wider sum checks refusal without depending on the cursor's subtraction.
    const max = std.math.maxInt(u32);
    const values = [_]u32{ 0, 1, 2, max - 1, max };
    for (values) |size| for (values) |sent| for (values) |count| {
        const sum = @as(u64, sent) + count;
        if (cursor.advance(sent, size, count)) |next| {
            if (count == 0 or sum > size or next != sum) return error.BadAdvance;
            assert(next > sent);
        } else |_| {
            if (count > 0 and sum <= size) return error.BadRefusal;
        }
    };
    std.debug.print("conformance: {d} states, {d} edges, 1000 walks, 125 boundary cases\n", .{
        g.nodes.len, g.edges.len,
    });
}
