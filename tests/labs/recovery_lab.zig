//! Compare R1 to R7 with every attempt in Recovery.tla, including refusals.
const std = @import("std");
const graph = @import("graph");
const recovery = @import("recovery");
const assert = std.debug.assert;

const receipts = [_]u32{ 3, 1, 2 };
const Job = struct {
    phase: recovery.State = .idle,
    recorded: bool = false,
    cursor: u32 = 0,
    files: bool = false,
    pending: ?u32 = null,
    paid: u32 = 0,
    lost: u32 = 0,
    sent: u32 = 0,
    closed: u32 = 0,
    failed: bool = false,
};

fn fileStep(state: Job, node: graph.Node) !Job {
    assert(state.files);
    assert((state.pending orelse 0) == node.int("previous"));
    const id = node.int("supplied");
    const Attempt = enum { pay, run, approve, settle, replace };
    const attempt = std.meta.stringToEnum(Attempt, node.get("event")) orelse return error.UnknownAttempt;
    const plan = recovery.file(state.phase, state.pending, switch (attempt) {
        .pay => .reserve,
        .run => .advance,
        .approve => .{ .approve = id },
        .settle => .{ .settle = id },
        .replace => .takeover,
    });
    if ((plan != null) != node.boolean("accepted")) return error.BadApproval;
    const name = if (plan) |p| @tagName(p) else "none";
    if (!std.mem.eql(u8, name, node.get("plan"))) return error.BadPlan;
    var next = state;
    const event: recovery.Event = switch (plan orelse return state) {
        .reserve, .dispatch => blk: {
            next.paid += 1;
            if (plan == .dispatch) next.sent += 1;
            break :blk .reserve;
        },
        .advance => blk: {
            next.pending = state.sent + 1;
            break :blk .checkpoint;
        },
        .claim => blk: {
            if (state.phase == .reserved) next.lost += 1;
            break :blk .takeover;
        },
        .settle, .uncertain => blk: {
            next.pending = null;
            next.closed += 1;
            next.failed = plan == .uncertain;
            break :blk if (next.failed or next.closed == 2) .finish else .checkpoint;
        },
    };
    next.phase = recovery.step(state.phase, event) orelse return error.BadComposition;
    return next;
}

fn advance(state: Job, node: graph.Node) !Job {
    assert(!node.initial);
    assert(std.mem.eql(u8, @tagName(state.phase), node.get("prior")));
    assert(state.cursor == node.int("before"));
    const name = node.get("event");
    var next = state;
    if (state.files) {
        next = try fileStep(state, node);
    } else if (std.mem.eql(u8, name, "files")) {
        next.files = true;
        next.phase = recovery.step(state.phase, .spawn) orelse return error.NoSpawn;
    } else if (std.mem.eql(u8, name, "record")) {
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
    if (next.files != node.boolean("files") or (next.pending orelse 0) != node.int("request") or
        next.sent != node.int("sent") or next.closed != node.int("closed") or
        next.paid != node.int("paid") or next.lost != node.int("lost") or
        next.failed != node.boolean("failed")) return error.FileMismatch;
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
    var ordinary: u32 = 0;
    for (g.outgoing, 0..) |out, source| {
        var state: Job = .{};
        for (try g.pathTo(arena, source)) |e| state = try advance(state, g.nodes[g.edges[e].to]);
        assert(std.mem.eql(u8, @tagName(state.phase), g.nodes[source].get("phase")));
        if (state.files) {
            // The fifth charge rules out only the next valid payment.
            const capped = state.paid == 5 and state.phase == .ready;
            if (out.len != 7 - @as(u32, @intFromBool(capped))) return error.MissingFileAttempt;
        } else {
            ordinary += 1;
            const extra = state.phase == .accepted or state.phase == .idle;
            const attempts = events.len + @as(u32, @intFromBool(extra));
            if (out.len != (if (state.recorded) width else attempts)) return error.MissingAttempt;
        }
        for (out) |e| {
            assert(g.edges[e].from == source);
            _ = try advance(state, g.nodes[g.edges[e].to]);
        }
    }

    if (ordinary != protocol_nodes + 1 + width * width) return error.IncompleteGraph;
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
