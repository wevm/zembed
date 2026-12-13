//! Lower resolved expressions to frame-relative register windows. The input uses the
//! expression effects of bytecode.zig. At a join, temporary i always occupies register
//! nslots + i. No move can clobber another edge's arguments.
const std = @import("std");
const bc = @import("bytecode.zig");
const assert = std.debug.assert;
const unseen = std.math.maxInt(u32);

const Block = struct {
    depth: u32 = unseen,
};

const Graph = struct {
    nodes: []Block,
    pending: []u32,
    count: u32 = 0,

    fn edge(g: *Graph, pc: u32, depth: u32) !void {
        if (pc >= g.nodes.len) return error.InvalidCode;
        const n = &g.nodes[pc];
        if (n.depth != unseen) {
            if (depth != n.depth) return error.InvalidCode;
            return;
        }
        assert(g.count < g.pending.len);
        n.depth = depth;
        g.pending[g.count] = pc;
        g.count += 1;
    }

    fn solve(g: *Graph, bytes: []const u8) !void {
        try g.edge(0, 0);
        while (g.count > 0) {
            g.count -= 1;
            const pc = g.pending[g.count];
            const before = g.nodes[pc].depth;
            const op: bc.Op = @fromBackingInt(bytes[pc]);
            const next = pc + bc.size(op);
            if (next > bytes.len) return error.InvalidCode;
            const effect = bc.effect(op);
            const count: u32 = if (!effect.dynamic) 0 else if (op == .make_array)
                bc.readU16(bytes, pc + 1)
            else
                bytes[pc + 1];
            const inputs = count + effect.pop +
                @as(u32, @intFromBool(op == .make_class and bytes[pc + 3] != 0));
            if (before < inputs) return error.InvalidCode;
            const after = before - inputs + effect.push +
                @as(u32, @intFromBool(op == .get_super and bytes[pc + 3] != 0));
            if (bc.format(op) == .i32) {
                const depth = switch (op) {
                    .try_begin => before + 1,
                    .try_finally => before + 2,
                    .iter_next, .push_resume => before,
                    else => after,
                };
                try g.edge(target(bytes, pc), depth);
            }
            switch (op) {
                .ret, .throw, .throw_const_assign, .jump => {},
                else => try g.edge(next, after),
            }
        }
    }
};

fn target(bytes: []const u8, pc: u32) u32 {
    assert(pc + 5 <= bytes.len);
    return @intCast(@as(i64, pc) + 5 + bc.readI32(bytes, pc + 1));
}

/// Keep branch offsets and source locations independent of register width. The second
/// stream begins directly after the opcodes in the same heap cell. Wide functions
/// keep a third stream for instructions that cannot name their operands in a byte.
pub inline fn window(map: [*]const u8, pc: u32, len: u32) u32 {
    if (map[pc] != 255) {
        @branchHint(.likely);
        return map[pc];
    }
    return std.mem.readInt(u32, map[len + pc * 4 ..][0..4], .little);
}

pub fn size(len: u32, high: u32) u32 {
    if (high < 255) return len;
    return len * 5;
}

/// Write one frame-relative register bound per reachable PC.
pub fn lower(gpa: std.mem.Allocator, bytes: []const u8, map: []u8, slots: u32, high: u32) !void {
    const nodes = try gpa.alloc(Block, bytes.len);
    defer gpa.free(nodes);
    @memset(nodes, .{});
    const pending = try gpa.alloc(u32, bytes.len);
    defer gpa.free(pending);
    var g: Graph = .{ .nodes = nodes, .pending = pending };
    try g.solve(bytes);
    // An escape without a wide operand marks dead instructions and operand bytes.
    @memset(map[0..bytes.len], 255);
    var pc: u32 = 0;
    while (pc < bytes.len) {
        const depth = nodes[pc].depth;
        const op: bc.Op = @fromBackingInt(bytes[pc]);
        if (depth != unseen) {
            if (depth > high) return error.InvalidCode;
            const v = depth + slots;
            map[pc] = @intCast(@min(v, 255));
            if (v >= 255) std.mem.writeInt(u32, map[bytes.len + pc * 4 ..][0..4], v, .little);
        }
        pc += bc.size(op);
    }
    assert(pc == bytes.len);
    assert(window(map.ptr, 0, @intCast(bytes.len)) == slots);
}
