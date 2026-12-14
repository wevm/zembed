//! Walk specs/core/003-files/tla/Files.tla through Volume.apply. The volume lacks retained
//! roots and writes through detached handles. Choose paths without either operation. Reap
//! stutters because the volume frees an orphan as soon as its last reference disappears.
//! Swap supplies a resolved destination outside the grant, not a symbolic link.
const std = @import("std");
const files = @import("files");
const graph = @import("graph");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const Bytes = []const u8;
const path = "/work/a";
const source = "/work/docs/source";
const destination = "/work/docs/dest";
const outside = "/work/other";
const grant: files.Access = .{ .write = "/work/docs" };

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn number(tuple: Bytes, index: u32) u32 {
    return std.fmt.parseInt(u32, graph.element(tuple, index), 10) catch unreachable;
}

// Each byte identifies both the model block and its position. At most four reads share a cursor.
fn data(node: graph.Node, inode: u32) Bytes {
    return switch (number(node.get("blocks"), inode - 1)) {
        10 => "abcde",
        11 => "ABCDE",
        20 => "01234",
        else => unreachable,
    };
}

fn active(node: graph.Node, i: u32) bool {
    return std.mem.indexOfScalar(u8, node.get("active"), @intCast('1' + i)) != null;
}

const Walk = struct {
    volume: files.Volume,
    ids: [3]u32 = @splat(0),
    moved: bool = false,

    fn seed(self: *Walk, node: graph.Node) !void {
        const v = &self.volume;
        _ = try v.apply(.{}, .{ .op = .seed, .path = path, .a = data(node, 1) });
        _ = try v.apply(.{}, .{ .op = .seed, .path = "/work/b", .a = data(node, 2) });
        _ = try v.apply(.{}, .{ .op = .seed, .path = source, .a = "in" });
        _ = try v.apply(.{}, .{ .op = .seed, .path = outside, .a = "out" });
        self.ids[0] = (try v.apply(.{}, .{ .op = .open, .path = path })).count;
        self.ids[1] = (try self.handle(.dup, 0)).count;
    }

    fn handle(self: *Walk, op: files.Operation, i: u32) !files.Reply {
        return self.volume.apply(.{}, .{
            .op = op,
            .path = "",
            .revision = self.ids[i],
            .end = 1,
        });
    }

    fn read(self: *Walk, node: graph.Node, i: u32) !void {
        const inode = if (i == 2) node.int("opened") else 1;
        const offset = number(node.get("offsets"), if (i == 2) 2 else 0);
        const reply = try self.handle(.read_handle, i);
        try equal(data(node, inode)[offset..][0..1], reply.data);
    }

    fn step(self: *Walk, g: graph.Graph, edge: graph.Edge) !void {
        const from = g.nodes[edge.from];
        const to = g.nodes[edge.to];
        const label = edge.label;
        errdefer std.debug.print("{s} -> {s} -> {s}\n", .{ from.id, label, to.id });
        const v = &self.volume;
        if (is(label, "Rebind")) {
            if (to.int("name") == 0) {
                _ = try v.apply(.{}, .{ .op = .rm, .path = path });
            } else {
                _ = try v.apply(.{}, .{ .op = .rename, .path = "/work/b", .a = path });
            }
        } else if (is(label, "Open")) {
            self.ids[2] = (try v.apply(.{}, .{ .op = .open, .path = path })).count;
        } else if (is(label, "Overwrite")) {
            _ = try v.apply(.{}, .{ .op = .overwrite, .path = path, .a = data(to, 1) });
        } else if (std.mem.startsWith(u8, label, "Read(")) {
            try self.read(from, label[5] - '1');
        } else if (std.mem.startsWith(u8, label, "Close(")) {
            _ = try self.handle(.close, label[6] - '1');
        } else if (is(label, "Move")) {
            try expect(is(from.get("link"), "work"));
            _ = try v.apply(grant, .{
                .op = .rename,
                .path = if (self.moved) destination else source,
                .a = destination,
            });
            self.moved = true;
        } else if (is(label, "Next")) {
            try expect(edge.from == edge.to);
        } else if (!is(label, "Reap") and !is(label, "Swap")) return error.UnknownAction;
    }

    // Probe the next byte of each cursor after the last edge. Probes consume the walk.
    fn check(self: *Walk, node: graph.Node) !void {
        errdefer std.debug.print("state {s}\n", .{node.id});
        try expect(node.boolean("observed"));
        try equal(if (self.moved) "{\\\"work\\\"}" else "{}", node.get("accessed"));
        const v = &self.volume;
        const current = if (self.moved) destination else source;
        if (is(node.get("link"), "other")) {
            // No Move edge exists after Swap. A real attempt must fail without side effects.
            try expectError(error.Denied, v.apply(grant, .{
                .op = .rename,
                .path = current,
                .a = outside,
            }));
        }
        try equal("in", (try v.apply(.{}, .{ .op = .read, .path = current, .end = 8 })).data);
        try equal("out", (try v.apply(.{}, .{ .op = .read, .path = outside, .end = 8 })).data);
        const name = node.int("name");
        const request: files.Request = .{ .op = .read, .path = path, .end = 8 };
        if (name == 0) {
            try expectError(error.NotFound, v.apply(.{}, request));
        } else try equal(data(node, name), (try v.apply(.{}, request)).data);
        const live = name == 1 or active(node, 0) or active(node, 1) or
            (active(node, 2) and node.int("opened") == 1);
        try expect(v.vacant == @intFromBool(!live));
        if (number(node.get("blocks"), 0) == 0) try expect(!live);
        for (0..3) |i| {
            if (active(node, @intCast(i))) {
                // A second alias would consume another byte of the same cursor.
                if (i == 1 and active(node, 0)) continue;
                try self.read(node, @intCast(i));
            } else try expectError(error.NotFound, self.handle(.read_handle, @intCast(i)));
        }
    }
};

fn supported(g: graph.Graph, edge: graph.Edge) bool {
    const node = g.nodes[edge.from];
    return !node.boolean("retained") and (!is(edge.label, "Overwrite") or node.int("name") == 1);
}

// TLC's shortest path can overwrite after unlink. Rebuild the parent tree without those edges.
fn project(g: *graph.Graph, arena: std.mem.Allocator) !u32 {
    const parents = try arena.alloc(?usize, g.nodes.len);
    @memset(parents, null);
    var queue: std.ArrayList(usize) = .empty;
    for (g.initials) |i| if (!g.nodes[i].boolean("retained")) try queue.append(arena, i);
    try expect(queue.items.len == 1);
    var head: u32 = 0;
    while (head < queue.items.len) : (head += 1) {
        for (g.outgoing[queue.items[head]]) |e| {
            const edge = g.edges[e];
            if (g.nodes[edge.to].initial or parents[edge.to] != null) continue;
            if (!supported(g.*, edge)) continue;
            parents[edge.to] = e;
            try queue.append(arena, edge.to);
        }
    }
    for (g.nodes, parents) |node, parent| {
        if (!node.initial) try expect((parent == null) == node.boolean("retained"));
    }
    g.parent = parents;
    return head;
}

fn randomWalks(g: graph.Graph, scratch: *std.heap.ArenaAllocator) !void {
    var rng: std.Random.DefaultPrng = .init(20261208);
    for (g.initials) |start| {
        if (g.nodes[start].boolean("retained")) continue;
        for (0..300) |_| {
            defer _ = scratch.reset(.retain_capacity);
            var walk: Walk = .{ .volume = files.Volume.init(scratch.allocator()) };
            defer walk.volume.deinit();
            try walk.seed(g.nodes[start]);
            var at = start;
            for (0..40) |_| {
                const out = g.outgoing[at];
                if (out.len == 0) break;
                const edge = g.edges[out[rng.random().uintLessThan(usize, out.len)]];
                if (!supported(g, edge)) continue;
                try walk.step(g, edge);
                at = edge.to;
            }
            try walk.check(g.nodes[at]);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedGraph;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    var g = try graph.Graph.parse(arena, text);
    const states = try project(&g, arena);
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    var walked: u32 = 0;
    var retained: u32 = 0;
    for (g.edges) |edge| {
        if (g.nodes[edge.from].boolean("retained")) retained += 1;
        if (!supported(g, edge)) continue;
        defer _ = scratch.reset(.retain_capacity);
        const prefix = try g.pathTo(scratch.allocator(), edge.from);
        var walk: Walk = .{ .volume = files.Volume.init(scratch.allocator()) };
        defer walk.volume.deinit();
        const start = if (prefix.len == 0) edge.from else g.edges[prefix[0]].from;
        try walk.seed(g.nodes[start]);
        for (prefix) |e| try walk.step(g, g.edges[e]);
        try walk.step(g, edge);
        try walk.check(g.nodes[edge.to]);
        walked += 1;
    }
    try expect(walked >= states);
    try randomWalks(g, &scratch);
    std.debug.print(
        "files: {d}/{d} states, {d}/{d} edges, skipped {d} retained and {d} detached writes\n",
        .{ states, g.nodes.len, walked, g.edges.len, retained, g.edges.len - retained - walked },
    );
}
