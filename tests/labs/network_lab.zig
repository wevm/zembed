//! Replay Network.tla actions through the real decision and compare all seven state variables.
//! The lab rebuilds each claim from the request and the durable row, not from TLC's answer.
const std = @import("std");
const graph = @import("graph");
const network = @import("network");

const Phase = enum { idle, ready, sent };

const Lab = struct {
    request: []const u8 = "",
    saved: bool = false,
    pc: [2]Phase = @splat(.idle),
    sends: u32 = 0,
    prior: []const u8 = "",
    action: []const u8 = "",
    crashed: bool = false,

    fn claim(self: *Lab, request: []const u8) network.Claim {
        std.debug.assert(request.len == 1);
        std.debug.assert(self.sends <= 1);
        if (self.request.len == 0) {
            self.request = request;
            return .fresh;
        }
        if (!std.mem.eql(u8, request, self.request)) return .conflict;
        return if (self.saved) .saved else .uncertain;
    }

    fn apply(self: *Lab, label: []const u8) !void {
        // TLC escapes string arguments in DOT labels. Reject any action outside this alphabet.
        inline for (.{ "1", "2" }, 0..) |owner, i| {
            const pc = &self.pc[i];
            inline for (.{ "A", "B" }) |request| {
                const event = "Claim(" ++ owner ++ ",\\\"" ++ request ++ "\\\")";
                if (std.mem.eql(u8, label, event)) {
                    if (pc.* != .idle) return error.Busy;
                    const prior = self.claim(request);
                    const action = network.step(prior);
                    self.prior = @tagName(prior);
                    self.action = @tagName(action);
                    if (action == .dispatch) pc.* = .ready;
                    return;
                }
            }
            if (std.mem.eql(u8, label, "Dispatch(" ++ owner ++ ")")) {
                if (pc.* != .ready) return error.NoGrant;
                self.sends += 1;
                pc.* = .sent;
                return;
            }
            if (std.mem.eql(u8, label, "Save(" ++ owner ++ ")")) {
                if (pc.* != .sent) return error.NoDispatch;
                self.saved = true;
                pc.* = .idle;
                return;
            }
            if (std.mem.eql(u8, label, "Crash(" ++ owner ++ ")")) {
                if (pc.* == .idle) return error.NoOwner;
                pc.* = .idle;
                self.prior = "";
                self.action = "";
                self.crashed = true;
                return;
            }
        }
        return error.UnknownAction;
    }

    fn compare(self: Lab, node: graph.Node) !void {
        if (!std.mem.eql(u8, self.prior, node.get("prior"))) return error.Claim;
        if (!std.mem.eql(u8, self.action, node.get("action"))) return error.Decision;
        if (!std.mem.eql(u8, self.request, node.get("request"))) return error.Request;
        if (self.sends != node.int("sends")) return error.Sends;
        if (self.saved != node.boolean("saved")) return error.Saved;
        if (self.crashed != node.boolean("crashed")) return error.Crash;
        for (self.pc, 0..) |phase, i| {
            const expected = graph.element(node.get("pc"), i);
            if (!std.mem.eql(u8, @tagName(phase), expected)) return error.Owner;
        }
    }
};

fn replay(g: graph.Graph, path: []const usize) !void {
    var lab: Lab = .{};
    var at = g.initials[0];
    try lab.compare(g.nodes[at]);
    for (path, 1..) |index, count| {
        errdefer {
            for (path[0..count]) |e| std.debug.print(" {s}", .{g.edges[e].label});
            std.debug.print("\nclaim={s} action={s}\n", .{ lab.prior, lab.action });
        }
        const edge = g.edges[index];
        std.debug.assert(edge.from == at);
        try lab.apply(edge.label);
        at = edge.to;
        try lab.compare(g.nodes[at]);
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    // Both owners always have two moves: A or B when idle, advance or crash otherwise.
    for (g.outgoing) |out| if (out.len != 4) return error.IncompleteGraph;
    for (g.edges, 0..) |edge, index| {
        const prefix = try g.pathTo(arena, edge.from);
        const path = try std.mem.concat(arena, usize, &.{ prefix, &.{index} });
        try replay(g, path);
    }
    var rng: std.Random.DefaultPrng = .init(20261214);
    const random = rng.random();
    const walks = 1000;
    var path: [60]usize = undefined;
    for (0..walks) |_| {
        var at = g.initials[0];
        for (&path) |*e| {
            const out = g.outgoing[at];
            e.* = out[random.uintLessThan(u32, @intCast(out.len))];
            at = g.edges[e.*].to;
        }
        try replay(g, &path);
    }
    std.debug.print("network: {d} states, {d} edges, {d} walks of {d} steps\n", .{
        g.nodes.len, g.edges.len, walks, path.len,
    });
}
