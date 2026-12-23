//! Conformance lab for the module evaluation of `src/modules.js` against
//! `specs/javascript/012-modules/tla/Modules.tla`.
//!
//! Usage: modules_lab <graph.dot> <N>
//!
//! Each initial state of TLC's graph is a module graph: the requests of N modules and the kind
//! of each body. The lab writes the modules' sources from it and loads them through
//! `js.module`. A "sync" body logs its number, a "throw" body logs it and throws `Error('mN')`,
//! and a "tla" body logs it, awaits its gate `gN`, and logs 10 more. Each model action is a
//! host call: `Evaluate(m)` calls `js.module.evaluate` and keeps the promise, `Gate(m, s)`
//! resolves or rejects the gate, and `Drain` runs the job queue (`js.runJobs`).
//!
//! The lab walks every edge of the graph (the shortest path to the edge's source, then the
//! edge) and seeded random walks. After each step it compares the log, the job queue's length,
//! each kept promise's state and error, and which calls returned the same promise with the
//! model through `refines`. A mismatch prints the path and exits 1.
const std = @import("std");
const assert = std.debug.assert;
const js = @import("modules");
const graph = @import("graph");

/// The lab loads modules through zembed's linker (`src/compiler.zig`, `modules`).
pub const zembed_modules = true;

const Value = js.heap.Value;
const Vm = js.vm.Vm;

const max_n = 3;
const max_deps = 2;
const max_calls = 3;
const max_log = 2 * max_n;

/// Script source index for the lab's scripts.
const source = 3;

const prelude =
    \\globalThis.log = []
    \\globalThis.ps = []
    \\globalThis.keep = (p) => { ps.push(p) }
    \\for (let i = 1; i <= 3; i++) {
    \\  const g = globalThis
    \\  g['g' + i] = new Promise((a, b) => { g['res' + i] = a; g['rej' + i] = b })
    \\}
;

const Kind = enum { sync, throw, tla };

/// One initial state's module graph.
const Modules = struct {
    n: u32,
    deps: [max_n][max_deps]u32 = undefined,
    ndeps: [max_n]u32 = .{ 0, 0, 0 },
    kind: [max_n]Kind = undefined,
    /// Each module's source, written by `write`.
    text: [max_n][256]u8 = undefined,
    len: [max_n]u32 = .{ 0, 0, 0 },

    fn fromNode(node: graph.Node) Modules {
        const kinds = node.get("kind");
        var m: Modules = .{ .n = @intCast(graph.tupleLen(kinds)) };
        assert(m.n >= 1);
        assert(m.n <= max_n);
        for (0..m.n) |i| {
            const k = graph.element(kinds, i);
            m.kind[i] = std.meta.stringToEnum(Kind, k) orelse std.debug.panic("kind {s}", .{k});
        }
        parseDeps(node.get("deps"), &m);
        for (0..m.n) |i| m.write(@intCast(i));
        return m;
    }

    fn write(m: *Modules, i: u32) void {
        var w: std.Io.Writer = .fixed(&m.text[i]);
        for (m.deps[i][0..m.ndeps[i]]) |d| w.print("import './m{d}.js'\n", .{d}) catch unreachable;
        const n = i + 1;
        const body = switch (m.kind[i]) {
            .sync => w.print("log.push({d})\n", .{n}),
            .throw => w.print("log.push({d})\nthrow new Error('m{d}')\n", .{ n, n }),
            .tla => w.print("log.push({d})\nawait g{d}\nlog.push({d})\n", .{ n, n, 10 + n }),
        };
        body catch unreachable;
        m.len[i] = @intCast(w.buffered().len);
        assert(m.len[i] > 0);
    }

    fn resolve(ctx: *anyopaque, specifier: []const u8, referrer: ?[]const u8) ?[]const u8 {
        _ = ctx;
        _ = referrer;
        return if (std.mem.startsWith(u8, specifier, "./")) specifier[2..] else specifier;
    }

    fn load(ctx: *anyopaque, key: []const u8) ?[]const u8 {
        const m: *Modules = @ptrCast(@alignCast(ctx));
        assert(key.len == 5);
        const i = key[1] - '1';
        if (i >= m.n) return null;
        return m.text[i][0..m.len[i]];
    }
};

/// The requests in a value such as `<<<<2>>, <<1, 2>>>>`.
fn parseDeps(value: []const u8, m: *Modules) void {
    if (!std.mem.startsWith(u8, value, "<<<<")) assert(std.mem.eql(u8, value, "<<>>"));
    var i: u32 = 0;
    var at: usize = 2;
    while (i < m.n) : (i += 1) {
        const open = std.mem.indexOfPos(u8, value, at, "<<").?;
        const close = std.mem.indexOfPos(u8, value, open, ">>").?;
        var it = std.mem.tokenizeAny(u8, value[open + 2 .. close], ", ");
        while (it.next()) |d| : (m.ndeps[i] += 1) {
            m.deps[i][m.ndeps[i]] = std.fmt.parseInt(u32, d, 10) catch unreachable;
        }
        assert(m.ndeps[i] <= max_deps);
        at = close + 2;
    }
}

const Engine = struct {
    vm: *Vm,
    buffers: js.Buffers,
    image: []const u8,
    modules: Modules = .{ .n = 0 },
    loader: js.module.Loader = undefined,
    /// The engine and its heap after `fresh` loaded a graph, which `back` copies back. The
    /// buffers stay the same, so the copy restores the state a replay starts from.
    saved: Vm = undefined,
    saved_heap: []u8,
    /// The initial state `saved` belongs to.
    started_from: usize = std.math.maxInt(usize),

    fn script(e: *Engine, src: []const u8) void {
        const out = js.evaluate(e.vm, std.heap.page_allocator, src, .script, source);
        if (out != .value) std.debug.panic("lab script failed: {s}", .{src});
    }

    fn global(e: *Engine, name: []const u8) Value {
        const k = e.vm.key(name) catch @panic("OOM");
        return js.vm.getProp(e.vm, Value.object(e.vm.realm.global), k) catch @panic("getProp");
    }

    fn item(e: *Engine, arr: Value, i: u32) Value {
        var buf: [4]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        const k = e.vm.key(name) catch @panic("OOM");
        return js.vm.getProp(e.vm, arr, k) catch @panic("getProp");
    }

    fn length(e: *Engine, arr: Value) u32 {
        const k = e.vm.key("length") catch @panic("OOM");
        const x = js.vm.getProp(e.vm, arr, k) catch @panic("getProp");
        assert(x.isNumber());
        return @intFromFloat(x.asNumber());
    }

    /// Restores the recorded realm, loads the modules of the initial state `node`, and saves
    /// the result for `back`.
    fn fresh(e: *Engine, node: graph.Node) void {
        js.restore(e.vm, e.buffers, e.image, null) catch @panic("restore");
        e.vm.fuel = std.math.maxInt(u64);
        e.modules = Modules.fromNode(node);
        e.loader = .{ .ctx = &e.modules, .resolve = Modules.resolve, .load = Modules.load };
        var i: u32 = 1;
        while (i <= e.modules.n) : (i += 1) {
            var buf: [8]u8 = undefined;
            const key = std.fmt.bufPrint(&buf, "m{d}.js", .{i}) catch unreachable;
            const out = js.module.load(e.vm, std.heap.page_allocator, &e.loader, key);
            if (out != .value) std.debug.panic("load {s} failed", .{key});
        }
        assert(e.vm.job_len == e.vm.job_head);
        e.saved = e.vm.*;
        @memcpy(e.saved_heap[0..e.vm.heap.top], e.vm.heap.bytes[0..e.vm.heap.top]);
    }

    /// Returns the engine to the state `fresh` saved.
    fn back(e: *Engine) void {
        e.vm.* = e.saved;
        @memcpy(e.vm.heap.bytes[0..e.saved.heap.top], e.saved_heap[0..e.saved.heap.top]);
        assert(e.vm.heap.top == e.saved.heap.top);
    }

    /// Applies one model action.
    fn apply(e: *Engine, label: []const u8) bool {
        var buf: [64]u8 = undefined;
        if (std.mem.eql(u8, label, "Rest")) return true;
        if (std.mem.eql(u8, label, "Drain")) return js.runJobs(e.vm) == .done;
        if (std.mem.startsWith(u8, label, "Evaluate(")) {
            const key = std.fmt.bufPrint(&buf, "m{c}.js", .{label[9]}) catch unreachable;
            const out = js.module.evaluate(e.vm, std.heap.page_allocator, key);
            if (out != .value) return false;
            assert(js.promise.isPromise(e.vm, out.value));
            e.vm.extra_roots[0] = out.value;
            const keep = e.global("keep");
            return js.call(e.vm, keep, .undefined, &.{e.vm.extra_roots[0]}) == .value;
        }
        if (std.mem.startsWith(u8, label, "Gate(")) {
            const m = label[5];
            const src = if (std.mem.indexOf(u8, label, "ok") != null)
                std.fmt.bufPrint(&buf, "res{c}()", .{m}) catch unreachable
            else
                std.fmt.bufPrint(&buf, "rej{c}(new Error('m{c}'))", .{ m, m }) catch unreachable;
            e.script(src);
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }

    /// The `message` of error `v` as `mN`'s N, or 0 when it has no such message.
    fn errorOf(e: *Engine, v: Value) u32 {
        if (!v.isObject()) return 0;
        const k = e.vm.key("message") catch @panic("OOM");
        const msg = js.vm.getProp(e.vm, v, k) catch return 0;
        if (!msg.isString()) return 0;
        var buf: [8]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        e.vm.heap.writeUtf8(msg.payload(), &w) catch return 0;
        const text = w.buffered();
        if (text.len != 2 or text[0] != 'm') return 0;
        return text[1] - '0';
    }
};

fn tupleInt(value: []const u8, k: usize) u32 {
    const text = graph.element(value, k);
    return std.fmt.parseInt(u32, text, 10) catch std.debug.panic("{s}", .{value});
}

/// The refinement mapping: the log, the queue's length, and each kept promise against the
/// model's promise of the same call.
fn refines(e: *Engine, node: graph.Node) ?[]const u8 {
    const log = e.global("log");
    const want_log = node.get("log");
    const n = e.length(log);
    if (n != graph.tupleLen(want_log)) return "log";
    assert(n <= max_log);
    for (0..n) |i| {
        const x = e.item(log, @intCast(i));
        if (@as(u32, @intFromFloat(x.asNumber())) != tupleInt(want_log, i)) return "log";
    }
    const queued = e.vm.job_len - e.vm.job_head;
    // Each queued job is a pair, so the queue holds one `<<` per job and its own.
    if (queued + 1 != std.mem.count(u8, node.get("queue"), "<<")) return "queue";
    return promises(e, node);
}

fn promises(e: *Engine, node: graph.Node) ?[]const u8 {
    const ps = e.global("ps");
    const calls = node.get("calls");
    const n = e.length(ps);
    if (n != graph.tupleLen(calls)) return "calls";
    assert(n <= max_calls);
    const states = node.get("pstate");
    const errs = node.get("perr");
    var kept: [max_calls]Value = undefined;
    for (0..n) |i| {
        kept[i] = e.item(ps, @intCast(i));
        const k = tupleInt(calls, i) - 1;
        const o = e.vm.obj(kept[i]);
        const s = graph.element(states, k);
        // A promise's state is 0 while pending, 1 fulfilled, and 2 rejected.
        const want: u32 = blk: {
            if (std.mem.eql(u8, s, "pending")) break :blk 0;
            if (std.mem.eql(u8, s, "ok")) break :blk 1;
            break :blk 2;
        };
        if (o.b != want) return "promise state";
        if (want == 2 and e.errorOf(o.value) != tupleInt(errs, k)) return "promise error";
        for (0..i) |j| {
            const same = tupleInt(calls, i) == tupleInt(calls, j);
            if (same != (kept[i] == kept[j])) return "promise identity";
        }
    }
    return null;
}

const Failure = error{Mismatch};

fn replay(e: *Engine, g: graph.Graph, start: usize, path: []const usize) Failure!void {
    if (e.started_from == start) e.back() else e.fresh(g.nodes[start]);
    e.started_from = start;
    if (refines(e, g.nodes[start])) |field| return report(g, path, 0, field);
    for (path, 1..) |edge_index, i| {
        const edge = g.edges[edge_index];
        if (!e.apply(edge.label)) return report(g, path, i, "plan");
        if (refines(e, g.nodes[edge.to])) |field| return report(g, path, i, field);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8) Failure {
    const first = if (path.len > 0) g.edges[path[0]].from else 0;
    std.debug.print("MISMATCH on {s} after {d} steps from deps {s} kind {s}:", .{
        field,
        at,
        g.nodes[first].get("deps"),
        g.nodes[first].get("kind"),
    });
    for (path[0..at]) |edge| std.debug.print(" {s}", .{g.edges[edge].label});
    std.debug.print("\n", .{});
    return error.Mismatch;
}

/// The shortest path from an initial state to `target`, and the state it starts from.
fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !usize {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |edge| : (at = g.edges[edge].from) try out.append(arena, edge);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
    return at;
}

/// Builds a realm with modules and the prelude, and records the image each replay restores.
fn record(gpa: std.mem.Allocator) !Engine {
    const memory = try gpa.alignedAlloc(u8, .@"16", 16 << 20);
    const buffers: js.Buffers = .{
        .memory = memory,
        .stack = try gpa.alloc(Value, 1 << 12),
        .frames = try gpa.alloc(js.vm.Frame, 256),
        .handlers = try gpa.alloc(js.vm.Handler, 256),
        .marks = try gpa.alloc(u32, @intCast(js.gc.markWords(16 << 20, 1 << 16))),
        .regexp = try gpa.alloc(u8, 1 << 16),
    };
    const vm = try gpa.create(Vm);
    try js.init(vm, gpa, buffers);
    vm.fuel = std.math.maxInt(u64);
    if (js.module.enable(vm, gpa) != .value) return error.ModulesFailed;
    const saved_heap = try gpa.alloc(u8, memory.len);
    var e: Engine = .{ .vm = vm, .buffers = buffers, .image = &.{}, .saved_heap = saved_heap };
    e.script(prelude);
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
    if (args.len != 3) {
        std.debug.print("usage: modules_lab <graph.dot> <N>\n", .{});
        std.process.exit(2);
    }
    const n = try std.fmt.parseInt(u32, args[2], 10);
    if (n > max_n) return error.BoundsTooLarge;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    var e = try record(arena);

    // The edges in order of the initial state they start from, so each graph loads once.
    var path: std.ArrayList(usize) = .empty;
    const starts = try arena.alloc(usize, g.edges.len);
    const order = try arena.alloc(usize, g.edges.len);
    for (g.edges, starts, order, 0..) |edge, *start, *o, i| {
        start.* = try pathInto(g, &path, arena, edge.from);
        o.* = i;
    }
    std.sort.pdq(usize, order, starts, struct {
        fn lt(s: []const usize, a: usize, b: usize) bool {
            return s[a] < s[b];
        }
    }.lt);
    var walked: usize = 0;
    for (order) |i| {
        _ = try pathInto(g, &path, arena, g.edges[i].from);
        try path.append(arena, i);
        replay(&e, g, starts[i], path.items) catch std.process.exit(1);
        walked += 1;
    }

    var rng: std.Random.DefaultPrng = .init(20261209);
    const random = rng.random();
    var walks: usize = 0;
    while (walks < 300) : (walks += 1) {
        path.clearRetainingCapacity();
        const start = g.initials[random.uintLessThan(usize, g.initials.len)];
        var at = start;
        for (0..40) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            const chosen = out[random.uintLessThan(usize, out.len)];
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(&e, g, start, path.items) catch std.process.exit(1);
    }
    assert(walked == g.edges.len);
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 40 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
