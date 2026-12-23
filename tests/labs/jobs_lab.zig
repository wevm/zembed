//! Conformance lab for the promises and job queue of `src/promise.zig` against
//! `specs/javascript/011-promises/tla/Jobs.tla`.
//!
//! Usage: jobs_lab <graph.dot> <N> <R>
//!
//! Walks the real engine along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! engine's state with the model's through `refines`. Each model action is a script the engine
//! runs: `Then(p)` registers a reaction that logs its number and handler, `Settle(p, s)` calls
//! the promise's resolve or reject function, and `Drain` runs the job queue (`js.runJobs`). At
//! every state the lab also settles each settled promise again in a copy of the engine and
//! requires that nothing changes (J1). A mismatch prints the path and exits 1.
//!
//! Each replay restores one realm image the lab records at start, with the promises made, so a
//! walk costs a heap copy rather than running `builtins.js`.
const std = @import("std");
const assert = std.debug.assert;
const js = @import("jobs");
const graph = @import("graph");

const Value = js.heap.Value;
const Vm = js.vm.Vm;

const max_n = 3;
const max_r = 5;

/// Script source index for the lab's scripts.
const source = 3;

const Engine = struct {
    vm: *Vm,
    buffers: js.Buffers,
    image: []const u8,
    /// Reactions registered so far, the model's `next` minus one.
    reactions: u32 = 0,

    fn script(e: *Engine, src: []const u8) void {
        const gpa = std.heap.page_allocator;
        const out = js.evaluate(e.vm, gpa, src, .script, source);
        if (out != .value) std.debug.panic("lab script failed: {s}", .{src});
    }

    fn global(e: *Engine, name: []const u8) Value {
        const k = e.vm.key(name) catch @panic("OOM");
        return js.vm.getProp(e.vm, Value.object(e.vm.realm.global), k) catch @panic("getProp");
    }

    fn number(e: *Engine, v: Value, name: []const u8) u32 {
        const k = e.vm.key(name) catch @panic("OOM");
        const x = js.vm.getProp(e.vm, v, k) catch @panic("getProp");
        assert(x.isNumber());
        return @intFromFloat(x.asNumber());
    }

    fn promise(e: *Engine, p: u32) Value {
        var buf: [8]u8 = undefined;
        const v = e.global(std.fmt.bufPrint(&buf, "p{d}", .{p}) catch unreachable);
        assert(js.promise.isPromise(e.vm, v));
        return v;
    }

    /// The numbers the reactions logged: `2r` for a fulfill handler, `2r + 1` for a reject one.
    fn log(e: *Engine, out: *[max_r]u32) []u32 {
        const arr = e.global("log");
        const n = e.number(arr, "length");
        assert(n <= max_r);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var buf: [4]u8 = undefined;
            out[i] = e.number(arr, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
        }
        return out[0..n];
    }

    fn reset(e: *Engine) void {
        js.restore(e.vm, e.buffers, e.image, null) catch @panic("restore");
        e.reactions = 0;
    }

    /// Applies one model action. Returns false for an action the lab does not know.
    fn apply(e: *Engine, label: []const u8) bool {
        var buf: [160]u8 = undefined;
        if (std.mem.eql(u8, label, "Rest")) return true;
        if (std.mem.eql(u8, label, "Drain")) {
            return js.runJobs(e.vm) == .done;
        }
        if (std.mem.startsWith(u8, label, "Then(")) {
            const p = std.fmt.parseInt(u32, label[5 .. label.len - 1], 10) catch return false;
            e.reactions += 1;
            const r = e.reactions;
            const fmt = "p{d}.then(() => log.push({d}), () => log.push({d}))";
            e.script(std.fmt.bufPrint(&buf, fmt, .{ p, 2 * r, 2 * r + 1 }) catch unreachable);
            return true;
        }
        if (std.mem.startsWith(u8, label, "Settle(")) {
            const p = label[7] - '0';
            const fulfill = std.mem.indexOf(u8, label, "fulfilled") != null;
            const name = if (fulfill) "res" else "rej";
            e.script(std.fmt.bufPrint(&buf, "{s}{d}({d})", .{ name, p, p }) catch unreachable);
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

/// The model's `regs` lengths, from a value such as `<<<<1, 3>>, <<>>>>`.
fn regsLengths(value: []const u8, out: *[max_n]u32) []u32 {
    assert(std.mem.startsWith(u8, value, "<<<<"));
    var it = std.mem.splitSequence(u8, value[4 .. value.len - 4], ">>, <<");
    var n: u32 = 0;
    while (it.next()) |item| : (n += 1) {
        out[n] = if (item.len == 0) 0 else @intCast(std.mem.count(u8, item, ", ") + 1);
    }
    return out[0..n];
}

fn tupleInt(value: []const u8, k: usize) u32 {
    const text = graph.element(value, k);
    return std.fmt.parseInt(u32, text, 10) catch std.debug.panic("{s}", .{value});
}

/// The refinement mapping. `state` and `regs` are each promise's own fields, the queue's
/// length is the engine's, and `ran` and `handler` are what the reactions logged.
fn refines(e: *Engine, node: graph.Node) ?[]const u8 {
    const engine = e.vm;
    const states = node.get("state");
    const n = graph.tupleLen(states);
    var lens: [max_n]u32 = undefined;
    const regs = regsLengths(node.get("regs"), &lens);
    if (regs.len != n) return "regs";
    for (0..n) |k| {
        const o = engine.obj(e.promise(@intCast(k + 1)));
        const want: u32 = blk: {
            const s = graph.element(states, k);
            if (std.mem.eql(u8, s, "pending")) break :blk 0;
            if (std.mem.eql(u8, s, "fulfilled")) break :blk 1;
            break :blk 2;
        };
        if (o.b != want) return "state";
        if (o.c != regs[k]) return "regs";
    }
    if (engine.job_len - engine.job_head != graph.tupleLen(node.get("queue"))) return "queue";
    if (e.reactions + 1 != node.int("next")) return "next";
    var buf: [max_r]u32 = undefined;
    const logged = e.log(&buf);
    const ran = node.get("ran");
    if (logged.len != graph.tupleLen(ran)) return "ran";
    const handlers = node.get("handler");
    for (logged, 0..) |x, i| {
        const r = x / 2;
        if (r != tupleInt(ran, i)) return "ran";
        const h: []const u8 = if (x % 2 == 0) "f" else "r";
        if (!std.mem.eql(u8, h, graph.element(handlers, r - 1))) return "handler";
    }
    return null;
}

/// J1: settling a settled promise again changes nothing: its state, its result, and the queue.
fn probe(e: *Engine, n: u32) ?[]const u8 {
    var p: u32 = 1;
    while (p <= n) : (p += 1) {
        const o = e.vm.obj(e.promise(p));
        if (o.b == 0) continue;
        const before = .{ o.b, o.value, e.vm.job_len, e.vm.job_head };
        var buf: [32]u8 = undefined;
        e.script(std.fmt.bufPrint(&buf, "res{d}(7); rej{d}(8)", .{ p, p }) catch unreachable);
        const after = e.vm.obj(e.promise(p));
        if (before[0] != after.b or before[1] != after.value) return "settled again";
        const queued = "queued on a settled promise";
        if (before[2] != e.vm.job_len or before[3] != e.vm.job_head) return queued;
    }
    return null;
}

const Failure = error{Mismatch};

fn replay(e: *Engine, g: graph.Graph, path: []const usize) Failure!void {
    e.reset();
    const n: u32 = @intCast(graph.tupleLen(g.nodes[g.initials[0]].get("state")));
    if (refines(e, g.nodes[g.initials[0]])) |field| return report(g, path, 0, field);
    for (path, 1..) |edge_index, i| {
        const edge = g.edges[edge_index];
        if (!e.apply(edge.label)) return report(g, path, i, "plan");
        if (refines(e, g.nodes[edge.to])) |field| return report(g, path, i, field);
        if (probe(e, n)) |what| return report(g, path, i, what);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n", .{});
    return error.Mismatch;
}

fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !void {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |e| : (at = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

/// Builds a realm, makes `n` promises with their resolve and reject functions and the log, and
/// records the image each replay restores.
fn record(gpa: std.mem.Allocator, n: u32) !Engine {
    const memory = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    const buffers: js.Buffers = .{
        .memory = memory,
        .stack = try gpa.alloc(Value, 1 << 12),
        .frames = try gpa.alloc(js.vm.Frame, 256),
        .handlers = try gpa.alloc(js.vm.Handler, 256),
        .marks = try gpa.alloc(u32, @intCast(js.gc.markWords(8 << 20, 1 << 16))),
        .regexp = try gpa.alloc(u8, 1 << 16),
    };
    const vm = try gpa.create(Vm);
    try js.init(vm, gpa, buffers);
    var e: Engine = .{ .vm = vm, .buffers = buffers, .image = &.{} };
    e.script("globalThis.log = []");
    var p: u32 = 1;
    while (p <= n) : (p += 1) {
        var buf: [128]u8 = undefined;
        const fmt = "globalThis.p{d} = new Promise((a, b) => " ++
            "{{ globalThis.res{d} = a; globalThis.rej{d} = b }})";
        e.script(std.fmt.bufPrint(&buf, fmt, .{ p, p, p }) catch unreachable);
    }
    assert(js.runJobs(vm) == .done);
    js.gc.collect(vm);
    var out: std.Io.Writer.Allocating = .init(gpa);
    try js.writeImage(vm, gpa, &out.writer, false);
    e.image = out.written();
    assert(e.image.len > 0);
    return e;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: jobs_lab <graph.dot> <N> <R>\n", .{});
        std.process.exit(2);
    }
    const n = try std.fmt.parseInt(u32, args[2], 10);
    const r = try std.fmt.parseInt(u32, args[3], 10);
    if (n > max_n or r > max_r) return error.BoundsTooLarge;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    var e = try record(arena, n);

    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, i| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, i);
        replay(&e, g, path.items) catch std.process.exit(1);
        walked += 1;
    }

    var rng: std.Random.DefaultPrng = .init(20261208);
    const random = rng.random();
    var walks: usize = 0;
    while (walks < 300) : (walks += 1) {
        path.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..40) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            const chosen = out[random.uintLessThan(usize, out.len)];
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(&e, g, path.items) catch std.process.exit(1);
    }
    assert(walked == g.edges.len);
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 40 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
