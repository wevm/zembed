//! Conformance lab for `src/files/takeover.zig` against
//! `specs/core/007-takeover/tla/Takeover.tla`.
//!
//! Usage: takeover_lab <graph.dot>
//!
//! The module decides and keeps no state, so the lab asks it at every edge of TLC's state graph
//! and requires the model's transition: a takeover's generation, a claim's decision, a finish
//! and a reconciliation the model allows. At every state it also asks each decision for the
//! head's owner and every effect, including those the model has no edge for, and requires the
//! model's guard. A mismatch prints the state and exits 1.
const std = @import("std");
const assert = std.debug.assert;
const takeover = @import("takeover");
const graph = @import("graph");

const Failure = error{Mismatch};

/// The value of `key |-> value` at the top level of a TLA+ record or function.
fn field(record: []const u8, key: []const u8) []const u8 {
    assert(record.len >= 2);
    assert(record[0] == '[');
    var depth: u32 = 0;
    var i: usize = 1;
    var start: usize = 1;
    while (i < record.len - 1) : (i += 1) {
        switch (record[i]) {
            '[', '{' => depth += 1,
            ']', '}' => depth -= 1,
            '<' => if (record[i + 1] == '<') {
                depth += 1;
                i += 1;
            },
            '>' => if (record[i + 1] == '>') {
                depth -= 1;
                i += 1;
            },
            ',' => if (depth == 0) {
                if (entry(record[start..i], key)) |value| return value;
                start = i + 1;
            },
            else => {},
        }
    }
    return entry(record[start .. record.len - 1], key) orelse
        std.debug.panic("{s} has no field {s}", .{ record, key });
}

fn entry(text: []const u8, key: []const u8) ?[]const u8 {
    const item = std.mem.trim(u8, text, " ");
    const arrow = std.mem.indexOf(u8, item, " |-> ") orelse return null;
    if (!std.mem.eql(u8, item[0..arrow], key)) return null;
    return unquote(item[arrow + 5 ..]);
}

fn unquote(value: []const u8) []const u8 {
    if (std.mem.startsWith(u8, value, "\\\"") and std.mem.endsWith(u8, value, "\\\""))
        return value[2 .. value.len - 2];
    return value;
}

fn number(value: []const u8) u64 {
    return std.fmt.parseInt(u64, value, 10) catch std.debug.panic("{s} is not a number", .{value});
}

/// The receipt the module reads for the model's `rc[e]`, or null for none.
fn receipt(node: graph.Node, e: []const u8) ?takeover.Receipt {
    const rc = field(node.get("rc"), e);
    const state = field(rc, "s");
    if (std.mem.eql(u8, state, "none")) return null;
    const out: takeover.Receipt = .{
        .matches = true,
        .saved = std.mem.eql(u8, state, "saved"),
        .released = std.mem.eql(u8, state, "released"),
        .claimant = number(field(rc, "by")),
    };
    assert(out.claimant != 0);
    return out;
}

fn generation(node: graph.Node, p: []const u8) u64 {
    return number(field(field(node.get("own"), p), "g"));
}

fn report(node: graph.Node, what: []const u8) Failure {
    std.debug.print("lab: {s} at state {s}\n", .{ what, node.id });
    for (node.vars) |v| std.debug.print("  {s} = {s}\n", .{ v.name, v.value });
    return error.Mismatch;
}

// Each edge replays the action the model's `last` names.
fn edge(g: graph.Graph, e: graph.Edge) Failure!void {
    const from = g.nodes[e.from];
    const to = g.nodes[e.to];
    const last = to.get("last");
    const action = graph.element(last, 0);
    const p = graph.element(last, 1);
    const effect = graph.element(last, 2);
    if (std.mem.eql(u8, action, "Takeover")) {
        const next = takeover.successor(number(from.get("gen"))) orelse return report(to, "wrap");
        if (next != number(to.get("gen"))) return report(to, "takeover generation");
        if (next != generation(to, p)) return report(to, "owner generation");
    } else if (std.mem.eql(u8, action, "Claim")) {
        const want = field(to.get("heard"), effect);
        const got = @tagName(takeover.claim(receipt(from, effect)));
        if (!std.mem.eql(u8, want, got)) return report(to, "claim decision");
    } else if (std.mem.eql(u8, action, "Finish")) {
        if (!takeover.finish(receipt(from, effect), generation(from, p)))
            return report(to, "finish refused");
    } else if (std.mem.eql(u8, action, "Reconcile")) {
        if (takeover.reconcile(receipt(from, effect), generation(from, p)) != .accepted)
            return report(to, "reconcile refused");
    }
}

// The model's guards for the head's owner, against the module's decisions on every effect.
fn guards(node: graph.Node, effects: []const []const u8, procs: []const []const u8) Failure!void {
    const head = number(node.get("gen"));
    if (takeover.successor(head) != head + 1) return report(node, "successor");
    for (procs) |p| {
        const mine = generation(node, p);
        if (mine != head) continue;
        for (effects) |e| {
            const found = receipt(node, e);
            const claimed = found != null and !found.?.saved and !found.?.released;
            const by: u64 = if (found) |r| r.claimant else 0;
            if (takeover.finish(found, mine) != (claimed and by == mine))
                return report(node, "finish guard");
            const settle: takeover.Settle = if (found == null)
                .missing
            else if (!claimed) .settled else if (by == mine) .live else .accepted;
            if (takeover.reconcile(found, mine) != settle) return report(node, "reconcile guard");
            const decide: takeover.Claim = if (claimed) .uncertain else if (found != null and
                found.?.saved) .saved else .fresh;
            if (takeover.claim(found) != decide) return report(node, "claim guard");
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: takeover_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    const effects: []const []const u8 = &.{"a"};
    const procs: []const []const u8 = &.{ "p", "q" };
    var claims: usize = 0;
    for (g.edges) |e| {
        edge(g, e) catch std.process.exit(1);
        if (std.mem.eql(u8, graph.element(g.nodes[e.to].get("last"), 0), "Claim")) claims += 1;
    }
    for (g.nodes) |node| guards(node, effects, procs) catch std.process.exit(1);
    assert(claims > 0);
    std.debug.print("conformance: {d} states, {d} edges, {d} claims\n", .{
        g.nodes.len,
        g.edges.len,
        claims,
    });
}
