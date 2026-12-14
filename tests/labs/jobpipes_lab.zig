//! Walk every Jobpipes edge from reset, then replay seeded paths through the byte ring.
const std = @import("std");
const graph = @import("graph");
const Pipe = @import("jobpipes").Pipe;
const eql = std.mem.eql;

fn byte(tuple: []const u8, index: u32) !u8 {
    return std.fmt.parseInt(u8, graph.element(tuple, index), 10);
}

fn compare(pipe: *const Pipe, node: graph.Node) !void {
    const queue = node.get("queue");
    if (pipe.capacity != node.int("cap")) return error.Capacity;
    if (pipe.reader_closed != node.boolean("readerClosed")) return error.Reader;
    if (pipe.writer_closed != node.boolean("writerClosed")) return error.Writer;
    if (pipe.len != graph.tupleLen(queue)) return error.Length;
    for (0..pipe.len) |i| {
        const actual = pipe.storage[(pipe.head + i) % pipe.capacity];
        if (actual != try byte(queue, @intCast(i))) return error.Queue;
    }
}

// Each successor records the complete request, even on a refusal or an empty transfer.
fn apply(pipe: *Pipe, node: graph.Node) !void {
    const op = node.get("op");
    const status = node.get("status");
    var buf: [2]u8 = @splat(42);
    const result: error{ WouldBlock, BrokenPipe }!u32 = action: {
        if (eql(u8, op, "write")) {
            const data = node.get("input");
            const bytes = buf[0..graph.tupleLen(data)];
            for (bytes, 0..) |*b, i| b.* = try byte(data, @intCast(i));
            break :action pipe.write(bytes);
        }
        if (eql(u8, op, "read")) break :action pipe.read(buf[0..node.int("size")]);
        if (eql(u8, op, "writer")) {
            pipe.closeWriter();
        } else if (eql(u8, op, "reader")) {
            pipe.closeReader();
        } else return error.UnknownAction;
        break :action 0;
    };
    if (result) |n| {
        if (!eql(u8, status, "ok") or n != node.int("count")) return error.Result;
    } else |err| {
        const expected = if (err == error.WouldBlock) "wait" else "broken";
        if (!eql(u8, status, expected)) return error.Refusal;
    }
    if (eql(u8, op, "read")) {
        const output = node.get("output");
        for (buf, 0..) |b, i| {
            const want = if (i < graph.tupleLen(output)) try byte(output, @intCast(i)) else 42;
            if (b != want) return error.Output;
        }
    }
    try compare(pipe, node);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(32 << 20));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1 or g.edges.len == 0) return error.InvalidGraph;
    const start = g.initials[0];
    const initial: Pipe = .{ .capacity = g.nodes[start].int("cap") };
    try compare(&initial, g.nodes[start]);
    for (g.edges, 0..) |edge, index| {
        errdefer std.debug.print("edge {d}: {s}\n", .{ index, edge.label });
        var pipe = initial;
        for (try g.pathTo(arena, edge.from)) |e| try apply(&pipe, g.nodes[g.edges[e].to]);
        try apply(&pipe, g.nodes[edge.to]);
    }

    var rng: std.Random.DefaultPrng = .init(20261214);
    for (0..1000) |walk| {
        var pipe = initial;
        var at = start;
        for (0..60) |step| {
            errdefer std.debug.print("walk {d}, step {d}\n", .{ walk, step });
            const edges = g.outgoing[at];
            if (edges.len != 12) return error.MissingAction;
            at = g.edges[edges[rng.random().uintLessThan(u32, @intCast(edges.len))]].to;
            try apply(&pipe, g.nodes[at]);
        }
    }
    std.debug.print("capacity {d}: {d} states, {d} edges, 1000 walks of 60 steps\n", .{
        initial.capacity, g.nodes.len, g.edges.len,
    });
}
