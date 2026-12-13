//! Compute local roots at collection, outside dispatch and the serialized program. A pass
//! solves 32 registers over the CFG in registers.zig. Keep the entire temporary window:
//! its operands can belong to a retry, a pending completion or a suspended caller.
const std = @import("std");
const bc = @import("bytecode.zig");
const heap = @import("heap.zig");
const assert = std.debug.assert;

/// The collector lends its unused mark buffer. A short buffer or a deeply cyclic graph
/// leaves extra roots alive, never an incomplete solution.
pub fn prune(h: *heap.Heap, code: u32, resume_pc: u32, slots: []heap.Value, scratch: []u32) void {
    const c = h.code(code);
    const len = h.header(c.code).len;
    if (len > scratch.len / 2 or resume_pc >= len or c.nslots > slots.len) return;
    const bytes = h.raw(u8, c.code)[0..len];
    const order = scratch[0..len];
    const live = scratch[len..][0..len];
    var count: u32 = 0;
    var pc: u32 = 0;
    while (pc < len) {
        order[count] = pc;
        count += 1;
        pc += bc.size(@fromBackingInt(bytes[pc]));
    }
    assert(pc == len);
    assert(count <= len);
    var start: u32 = 0;
    while (start < c.nslots) : (start += 32) {
        const group = slots[start..@min(start + 32, c.nslots)];
        var candidates: u32 = 0;
        for (group, 0..) |v, i| {
            if (v.isNumber() or v == .hole) continue;
            // A closure reads boxes through its capture descriptors, not a get_loc.
            if (v.isObject() and h.header(v.payload()).kind == .object and
                h.obj(v.payload()).class == .box) continue;
            if (v.isObject() or v.isString() or v.isBigInt() or v.isSymbol())
                candidates |= bit(@intCast(i));
        }
        if (candidates == 0) continue;
        const keep = solve(bytes, order[0..count], live, start, resume_pc);
        for (group, 0..) |*v, i| {
            if (candidates & ~keep & bit(@intCast(i)) != 0) v.* = .undefined;
        }
    }
}

fn bit(i: u32) u32 {
    return @as(u32, 1) << @truncate(i);
}

fn solve(bytes: []const u8, order: []const u32, live: []u32, start: u32, resume_pc: u32) u32 {
    @memset(live, 0);
    var exceptional: u32 = 0;
    for (0..32) |_| {
        var changed = false;
        var i = order.len;
        while (i != 0) {
            i -= 1;
            const pc = order[i];
            const op: bc.Op = @fromBackingInt(bytes[pc]);
            const next = pc + bc.size(op);
            var mask: u32 = switch (op) {
                .ret, .throw, .throw_const_assign, .jump => 0,
                else => if (next < bytes.len) live[next] else 0,
            };
            if (bc.format(op) == .i32) {
                // Dead branches after an unconditional exit may name the end of the stream.
                const offset = @as(i64, next) + bc.readI32(bytes, pc + 1);
                if (offset < 0 or offset >= bytes.len) continue;
                const dst: u32 = @intCast(offset);
                mask |= live[dst];
                // A return, rejection or iterator close can take an implicit edge. Include
                // every handler and finally continuation, even if its try began before pc.
                switch (op) {
                    .try_begin, .try_finally, .push_resume => exceptional |= live[dst],
                    else => {},
                }
            }
            switch (op) {
                .get_loc, .reg_pair, .get_box, .copy_box, .box_slot, .init_box, .set_box => {
                    const n = bc.readU16(bytes, pc + 1);
                    if (n / 32 == start / 32) mask |= bit(n);
                },
                .reg_math => for (bytes[pc + 1 ..][0..2]) |n| {
                    if (n / 32 == start / 32) mask |= bit(n);
                },
                .set_loc, .hole_slot, .new_box, .init_new_target, .init_this => {
                    const n = bc.readU16(bytes, pc + 1);
                    if (n / 32 == start / 32) mask &= ~bit(n);
                },
                else => {},
            }
            if (live[pc] != mask) changed = true;
            live[pc] = mask;
        }
        if (!changed) return live[resume_pc] | exceptional;
    }
    return std.math.maxInt(u32);
}
