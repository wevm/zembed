//! Python collection builders keep values in insertion order in the machine arena.

const std = @import("std");
const bc = @import("code.zig");
const v = @import("value.zig");
const assert = std.debug.assert;
const max_items = 1 << 16;

pub fn reads(ins: bc.Instruction, name: []const u8) bool {
    return (ins.op == .load or ins.op == .load_local) and std.mem.eql(u8, ins.text, name);
}

// Like array_loop.zig, decode only a pure body. On a type miss, overflow or short
// slice, leave the first unfinished item to dispatch. No partial item can suspend.
pub fn batch(ctx: anytype, it: *v.Iterator, floor: u64) v.Error!bool {
    const pc = ctx.pc;
    const code = ctx.code.instructions[0..ctx.code.len];
    if (pc < 2 or pc + 2 > code.len or ctx.sp + 3 > ctx.stack.len) return false;
    if (code[pc - 2].op != .begin_comp or code[pc].op != .bind_comp) return false;
    if (it.input != .list and it.input != .range) return false;
    const key = code[pc].text;
    const filter = code[pc + 1].op != .jump;
    const jump = pc + @as(u32, if (filter) 5 else 1);
    if (jump >= code.len or code[jump].op != .jump) return false;
    const body = code[jump].arg;
    if (body >= pc or !reads(code[body], key)) return false;
    const end = body + @as(u32, if (filter) 1 else 3);
    if (end >= pc or code[end].op != .collect_list or code[end].arg != pc - 1) return false;
    if (filter and (code[jump - 1].op != .jump_false or code[jump - 1].arg != pc - 1)) return false;
    const expr = if (filter) pc + 1 else body;
    if (!reads(code[expr], key) or code[expr + 2].op != .binary) return false;
    const rhs = code[expr + 1];
    const constant: ?i64 = if (reads(rhs, key)) null else if (rhs.op == .integer)
        std.fmt.parseInt(i64, rhs.text, 10) catch return false
    else
        return false;
    const op = code[expr + 2].text;
    if (op.len != 1) return false;
    const start = it.pos;
    const builder = &ctx.frames[ctx.depth].builder;
    // The caller debited the first next. Each append debits one more unit itself.
    var left = ctx.fuel - floor + 1;
    const cost: u64 = if (filter) 10 else 8;
    while (it.pos < it.len and it.pos - start < max_items and left >= cost) : (it.pos += 1) {
        const x = if (it.input == .range) blk: {
            const r = it.input.range;
            break :blk @as(i64, @intCast(r.start + @as(i128, it.pos) * r.step));
        } else blk: {
            const item = it.input.list[@intCast(it.pos)];
            if (item != .int) break;
            break :blk item.int;
        };
        const y = constant orelse x;
        const result = switch (op[0]) {
            '+' => std.math.add(i64, x, y) catch break,
            '-' => std.math.sub(i64, x, y) catch break,
            '*' => std.math.mul(i64, x, y) catch break,
            '%' => if (y > 0) @mod(x, y) else break,
            else => break,
        };
        if (filter and result == 0) {
            left -= 6;
            continue;
        }
        left -= cost;
        ctx.fuel = floor + left + 1;
        try builder.append(ctx, .{ .int = if (filter) x else result });
    }
    if (it.pos == start) return false;
    ctx.fuel = floor + left;
    return true;
}

pub const Builder = struct {
    values: std.ArrayList(v.Value) = .empty,
    entries: std.ArrayList(v.Entry) = .empty,
    distinct: bool = false,
    // Zero marks an empty slot. One-based indices survive entry buffer growth.
    slots: []u32 = &.{},

    // A range never repeats an integer and decimal conversion is injective. Reserve
    // only if the arena can hold even the longest spelling of every key.
    pub fn reserveRange(self: *Builder, ctx: anytype, len: i64) v.Error!void {
        assert(self.entries.items.len == 0);
        assert(len > 0);
        self.distinct = true;
        const remaining = ctx.heap.len - ctx.arena.end_index;
        if (len <= max_items and len <= remaining / (@sizeOf(v.Entry) + 20))
            try self.entries.ensureTotalCapacityPrecise(ctx.alloc, @intCast(len));
    }

    pub fn append(self: *Builder, ctx: anytype, value: v.Value) v.Error!void {
        assert(self.entries.items.len == 0);
        if (self.values.items.len == max_items) return error.LimitExceeded;
        try ctx.charge(1);
        try self.values.append(ctx.alloc, value);
        assert(self.values.items.len <= max_items);
    }

    pub fn put(self: *Builder, ctx: anytype, key: v.Value, value: v.Value) v.Error!void {
        assert(self.values.items.len == 0);
        if (key != .str) return error.TypeError;
        const n = self.entries.items.len;
        if (self.distinct) {
            if (n == max_items) return error.LimitExceeded;
            try ctx.charge(1);
            return self.entries.append(ctx.alloc, .{ .key = key.str, .value = value });
        }
        if (n < max_items and n * 2 == self.slots.len) {
            const slots = try ctx.alloc.alloc(u32, @max(16, n * 4));
            @memset(slots, 0);
            for (self.entries.items, 1..) |entry, i| {
                const slot = try self.probe(ctx, slots, entry.key);
                slot.* = @intCast(i);
            }
            self.slots = slots;
        }
        assert(n * 2 <= self.slots.len);
        const slot = try self.probe(ctx, self.slots, key.str);
        if (slot.* != 0) {
            self.entries.items[slot.* - 1].value = value;
            return;
        }
        if (n == max_items) return error.LimitExceeded;
        try ctx.charge(1);
        try self.entries.append(ctx.alloc, .{ .key = key.str, .value = value });
        slot.* = @intCast(n + 1);
    }

    fn probe(self: *Builder, ctx: anytype, slots: []u32, key: []const u8) v.Error!*u32 {
        assert(std.math.isPowerOfTwo(slots.len));
        assert(slots.len <= 2 * max_items);
        try ctx.charge(key.len);
        const mask: u32 = @intCast(slots.len - 1);
        var i: u32 = @intCast(std.hash.Wyhash.hash(0, key) & mask);
        for (0..slots.len) |_| {
            try ctx.charge(1);
            if (slots[i] == 0) return &slots[i];
            const other = self.entries.items[slots[i] - 1].key;
            if (other.len == key.len) {
                try ctx.charge(key.len);
                if (std.mem.eql(u8, key, other)) return &slots[i];
            }
            i = (i + 1) & mask;
        }
        unreachable;
    }

    /// The result borrows the machine arena. Do not mutate the builder after finish.
    pub fn finish(self: *Builder, alloc: std.mem.Allocator, dict: bool) v.Error!v.Value {
        // Identity compares backing pointers. Even an empty display needs its own address.
        if (dict) {
            assert(self.values.items.len == 0);
            if (self.entries.items.len == 0) return .{ .dict = (try alloc.alloc(v.Entry, 1))[0..0] };
            return .{ .dict = self.entries.items };
        }
        assert(self.entries.items.len == 0);
        if (self.values.items.len == 0) return .{ .list = (try alloc.alloc(v.Value, 1))[0..0] };
        return .{ .list = self.values.items };
    }
};
