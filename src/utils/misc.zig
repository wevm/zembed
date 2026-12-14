//! SH-019. Finite filters after Nano 3bd6e6f, psh-utils/src/{lines,small,realpath}.rs.
//! GNU coreutils 9.7 supplies the tsort queue order. No cwd, entropy device or PRNG.
const std = @import("std");
const c = @import("context.zig");
const mem = std.mem;
const Bytes = []const u8;
const max_bytes = 1 << 20;
const max_items = 65536;
pub const names = [_]Bytes{ "envsubst", "realpath", "shuf", "tsort", "uuidgen" };

fn eq(a: Bytes, b: Bytes) bool {
    return mem.eql(u8, a, b);
}

fn stdinOnly(args: c.Args) bool {
    return args.len == 0 or (args.len == 1 and eq(args[0], "-"));
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    if (args.len > max_items) return false;
    var left: u32 = max_bytes;
    for (args) |arg| {
        if (arg.len > left or mem.findScalar(u8, arg, 0) != null) return false;
        left -= @intCast(arg.len);
    }
    if (eq(name, "tsort")) return stdinOnly(args);
    if (eq(name, "shuf")) return shuffleOptions(args) != null;
    if (eq(name, "uuidgen")) return args.len == 0 or
        (args.len == 1 and (eq(args[0], "-r") or eq(args[0], "--random")));
    if (eq(name, "envsubst")) {
        if (args.len == 0) return true;
        if (args.len == 1) return !mem.startsWith(u8, args[0], "-");
        return args.len == 2 and (eq(args[0], "-v") or eq(args[0], "--variables")) and
            !mem.startsWith(u8, args[1], "-");
    }
    if (!eq(name, "realpath") or args.len < 2) return false;
    if (!eq(args[0], "-ms") and !eq(args[0], "-sm")) return false;
    for (args[1..]) |path| if (!mem.startsWith(u8, path, "/")) return false;
    return true;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    if (!accepts(name, ctx.args)) return error.Unsupported;
    if (eq(name, "uuidgen")) {
        if (ctx.entropy.len < 16) return error.Denied;
        var id = ctx.entropy[0..16].*;
        id[6] = (id[6] & 15) | 0x40;
        id[8] = (id[8] & 63) | 0x80;
        for (id, 0..) |byte, i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) try ctx.out.writeByte('-');
            try ctx.out.print("{x:0>2}", .{byte});
        }
        try ctx.out.writeByte('\n');
    } else if (eq(name, "realpath")) {
        try paths(ctx);
    } else if (eq(name, "shuf")) {
        return shuffle(ctx, shuffleOptions(ctx.args).?);
    } else if (eq(name, "envsubst")) {
        try substitute(ctx);
    } else return tsort(ctx);
    return 0;
}

fn paths(ctx: c.Context) c.Error!void {
    var longest: u32 = 0;
    for (ctx.args[1..]) |path| longest = @max(longest, @as(u32, @intCast(path.len)));
    const buf = try ctx.allocator.alloc(u8, longest);
    for (ctx.args[1..]) |path| {
        var end: u32 = 0;
        var parts = mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (eq(part, ".")) continue;
            if (eq(part, "..")) {
                end = @intCast(mem.findScalarLast(u8, buf[0..end], '/') orelse 0);
                continue;
            }
            std.debug.assert(end + 1 + part.len <= path.len);
            buf[end] = '/';
            @memcpy(buf[end + 1 ..][0..part.len], part);
            end += 1 + @as(u32, @intCast(part.len));
        }
        try ctx.out.writeAll(if (end == 0) "/" else buf[0..end]);
        try ctx.out.writeByte('\n');
    }
}

const Reference = struct { start: u32, end: u32, key: Bytes };

fn reference(text: Bytes, offset: u32) ?Reference {
    var i = offset;
    while (i < text.len) {
        const start = i;
        i += 1;
        if (text[start] != '$') continue;
        const braces = i < text.len and text[i] == '{';
        i += @intFromBool(braces);
        const first = i;
        if (i == text.len or std.ascii.isDigit(text[i])) continue;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        if (i == first or (braces and (i == text.len or text[i] != '}'))) continue;
        return .{ .start = start, .end = i + @intFromBool(braces), .key = text[first..i] };
    }
    return null;
}

fn substitute(ctx: c.Context) c.Error!void {
    var pos: u32 = 0;
    if (ctx.args.len == 2) {
        while (reference(ctx.args[1], pos)) |ref| {
            try ctx.out.print("{s}\n", .{ref.key});
            pos = ref.end;
        }
        return;
    }
    if (ctx.stdin.len > max_bytes or ctx.env.len > 1024) return error.Limit;
    var filter: [256]Bytes = undefined;
    var count: u32 = 0;
    if (ctx.args.len != 0) {
        while (reference(ctx.args[0], pos)) |ref| {
            if (count == filter.len) return error.Limit;
            filter[count] = ref.key;
            count += 1;
            pos = ref.end;
        }
    }
    pos = 0;
    while (reference(ctx.stdin, pos)) |ref| {
        try ctx.out.writeAll(ctx.stdin[pos..ref.start]);
        pos = ref.end;
        if (ctx.args.len != 0) {
            for (filter[0..count]) |key| {
                if (eq(key, ref.key)) break;
            } else {
                try ctx.out.writeAll(ctx.stdin[ref.start..pos]);
                continue;
            }
        }
        for (ctx.env) |entry| {
            if (!eq(entry.name, ref.key)) continue;
            try ctx.out.writeAll(entry.value);
            break;
        }
    }
    try ctx.out.writeAll(ctx.stdin[pos..]);
}

const Shuffle = struct {
    count: ?u32 = null,
    echo: ?c.Args = null,
    low: u32 = 0,
    range: u32 = 0,
    repeat: bool = false,
    delimiter: u8 = '\n',
};

fn decimal(s: Bytes) ?u32 {
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn shuffleOptions(args: c.Args) ?Shuffle {
    var o: Shuffle = .{};
    var echo = false;
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        if (eq(arg, "-e") and !echo) {
            echo = true;
        } else if (eq(arg, "-z") and o.delimiter != 0) {
            o.delimiter = 0;
        } else if (eq(arg, "-r") and !o.repeat) {
            o.repeat = true;
        } else if (eq(arg, "-n") and o.count == null and i + 1 < args.len) {
            i += 1;
            o.count = decimal(args[i]) orelse return null;
        } else if (eq(arg, "-i") and o.range == 0 and i + 1 < args.len) {
            i += 1;
            const dash = mem.findScalar(u8, args[i], '-') orelse return null;
            o.low = decimal(args[i][0..dash]) orelse return null;
            const high = decimal(args[i][dash + 1 ..]) orelse return null;
            if (high < o.low or high - o.low >= max_items) return null;
            o.range = high - o.low + 1;
        } else return null;
    }
    if (o.repeat and (o.count orelse return null) > max_items) return null;
    if (o.range != 0) {
        if (echo or i != args.len) return null;
    } else if (echo) {
        if (i == 0 or !eq(args[i - 1], "--")) {
            for (args[i..]) |s| if (s.len > 1 and s[0] == '-') return null;
        }
        o.echo = args[i..];
    } else if (!stdinOnly(args[i..])) return null;
    return o;
}

// Reject the incomplete last bucket. Each attempt consumes fresh bytes, even on rejection.
fn draw(bytes: *Bytes, bound: u32) c.Error!u32 {
    std.debug.assert(bound > 0);
    std.debug.assert(bound <= max_items);
    if (bound == 1) return 0;
    const width: u32 = if (bound <= 256) 1 else 2;
    const space: u32 = if (width == 1) 256 else 65536;
    while (bytes.len >= width) {
        const value: u32 = if (width == 1) bytes.*[0] else mem.readInt(u16, bytes.*[0..2], .little);
        bytes.* = bytes.*[width..];
        if (value < space - space % bound) return value % bound;
    }
    return error.Denied;
}

fn shuffle(ctx: c.Context, o: Shuffle) c.Error!u8 {
    if (ctx.entropy.len == 0) return error.Denied;
    var rows: c.Args = &.{};
    if (o.echo) |args| {
        rows = args;
    } else if (o.range == 0 and ctx.stdin.len != 0) {
        if (ctx.stdin.len > max_bytes) return error.Limit;
        const fragment = ctx.stdin[ctx.stdin.len - 1] != o.delimiter;
        const size = mem.countScalar(u8, ctx.stdin, o.delimiter) + @intFromBool(fragment);
        if (size > max_items) return error.Limit;
        const items = try ctx.allocator.alloc(Bytes, size);
        var parts = mem.splitScalar(u8, ctx.stdin, o.delimiter);
        for (items) |*item| item.* = parts.next().?;
        rows = items;
    }
    const n: u32 = if (o.range != 0) o.range else @intCast(rows.len);
    const count = if (o.repeat) o.count.? else @min(n, o.count orelse n);
    if (count == 0) return 0;
    if (n == 0) {
        try ctx.err.writeAll("shuf: no lines to repeat\n");
        return 1;
    }
    const order = try ctx.allocator.alloc(u32, if (o.repeat) count else n);
    if (!o.repeat) {
        for (order, 0..) |*item, index| item.* = @intCast(index);
    }
    var bytes = ctx.entropy[0..@min(ctx.entropy.len, max_bytes)];
    for (0..count) |index| {
        const i: u32 = @intCast(index);
        if (o.repeat) {
            order[i] = try draw(&bytes, n);
        } else {
            const j = i + try draw(&bytes, n - i);
            mem.swap(u32, &order[i], &order[j]);
        }
    }
    for (order[0..count]) |i| {
        if (o.range != 0) try ctx.out.print("{d}", .{o.low + i}) else try ctx.out.writeAll(rows[i]);
        try ctx.out.writeByte(o.delimiter);
    }
    return 0;
}

const Node = struct {
    name: Bytes,
    incoming: u32 = 0,
    done: bool = false,
    predecessor: ?u32 = null,
    successor: ?u32 = null,

    fn less(nodes: []Node, a: u32, b: u32) bool {
        return mem.lessThan(u8, nodes[a].name, nodes[b].name);
    }
};
const Edge = struct { from: u32, to: u32 };

fn intern(nodes: []Node, len: *u32, name: Bytes) u32 {
    for (nodes[0..len.*], 0..) |node, i| if (eq(name, node.name)) return @intCast(i);
    const id = len.*;
    std.debug.assert(id < nodes.len);
    nodes[id] = .{ .name = name };
    len.* += 1;
    return id;
}

// Every blocked node has a live predecessor. Following them repeats within nodes.len steps.
fn cycle(nodes: []Node, edges: []const Edge, err: *std.Io.Writer) c.Error!u32 {
    var first: ?u32 = null;
    for (nodes, 0..) |*node, i| {
        node.predecessor = null;
        node.successor = null;
        if (!node.done and (first == null or Node.less(nodes, @intCast(i), first.?))) {
            first = @intCast(i);
        }
    }
    for (edges) |edge| {
        if (edge.from == edge.to or nodes[edge.from].done) continue;
        if (nodes[edge.to].predecessor == null) nodes[edge.to].predecessor = edge.from;
    }
    var id = first.?;
    nodes[id].successor = id;
    for (0..nodes.len) |_| {
        const pred = nodes[id].predecessor.?;
        const seen = nodes[pred].successor != null;
        nodes[pred].successor = id;
        id = pred;
        if (seen) break;
    } else unreachable;
    try err.writeAll("tsort: -: input contains a loop:\n");
    var at = id;
    for (0..nodes.len) |_| {
        try err.print("tsort: {s}\n", .{nodes[at].name});
        at = nodes[at].successor.?;
        if (at == id) return id;
    }
    unreachable;
}

fn tsort(ctx: c.Context) c.Error!u8 {
    if (ctx.stdin.len > max_bytes) return error.Limit;
    if (mem.findScalar(u8, ctx.stdin, 0) != null) return error.Unsupported;
    var tokens = mem.tokenizeAny(u8, ctx.stdin, " \t\n");
    var count: u32 = 0;
    while (tokens.next() != null) {
        if (count == 2048) return error.Limit;
        count += 1;
    }
    if (count % 2 != 0) {
        try ctx.err.writeAll("tsort: -: input contains an odd number of tokens\n");
        return 1;
    }
    const storage = try ctx.allocator.alloc(Node, count);
    const edges = try ctx.allocator.alloc(Edge, count / 2);
    var len: u32 = 0;
    tokens.reset();
    for (edges) |*edge| {
        const from = intern(storage, &len, tokens.next().?);
        const to = intern(storage, &len, tokens.next().?);
        edge.* = .{ .from = from, .to = to };
        if (from != to) storage[to].incoming += 1;
    }
    const nodes = storage[0..len];
    const queue = try ctx.allocator.alloc(u32, len);
    var tail: u32 = 0;
    for (nodes, 0..) |node, i| {
        if (node.incoming != 0) continue;
        queue[tail] = @intCast(i);
        tail += 1;
    }
    mem.sort(u32, queue[0..tail], nodes, Node.less);
    var status: u8 = 0;
    for (0..len) |head| {
        if (head == tail) {
            status = 1;
            queue[tail] = try cycle(nodes, edges, ctx.err);
            tail += 1;
        }
        const id = queue[head];
        std.debug.assert(!nodes[id].done);
        nodes[id].done = true;
        try ctx.out.print("{s}\n", .{nodes[id].name});
        var i = edges.len;
        while (i != 0) {
            i -= 1;
            const edge = edges[i];
            if (edge.from != id or nodes[edge.to].done) continue;
            nodes[edge.to].incoming -= 1;
            if (nodes[edge.to].incoming != 0) continue;
            queue[tail] = edge.to;
            tail += 1;
        }
    }
    std.debug.assert(tail == len);
    return status;
}
