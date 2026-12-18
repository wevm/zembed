//! The hot loop's arithmetic on immediates: small ints and floats read and built from their
//! NaN-boxed bits with no allocation and no lookup. Each function returns null where the
//! instruction's slow path must decide, such as a result past the small range, a zero divisor
//! or a heap operand, and its result equals the slow path's for every case it answers. The
//! slow path of each operator it answers charges the fuel its loop instruction charges, so
//! answering more cases here leaves fuel unchanged. The hot loop inlines the operators where
//! its dispatch is threaded.
const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const ops = @import("ops.zig");
const num = @import("num.zig");

const Value = heap_mod.Value;

/// Bits 44 to 63 of every small int: the tagged prefix and the int tag.
const small_prefix: u64 = @backingInt(Value.small(0).?) >> 44;
const payload_mask: u64 = (1 << 44) - 1;

comptime {
    assert(smallOf(Value.small(-5).?).? == -5);
    assert(smallOf(Value.small(heap_mod.max_small).?).? == heap_mod.max_small);
    assert(makeSmall(heap_mod.min_small).? == Value.small(heap_mod.min_small).?);
    assert(makeSmall(heap_mod.max_small + 1) == null);
}

/// The small int a value holds, or null for any other value.
pub inline fn smallOf(v: Value) ?i64 {
    const bits = @backingInt(v);
    if (bits >> 44 != small_prefix) return null;
    return @as(i64, @bitCast(bits << 20)) >> 20;
}

/// The small int `i`, or null past the small range.
pub inline fn makeSmall(i: i64) ?Value {
    if (i < heap_mod.min_small or i > heap_mod.max_small) return null;
    return @fromBackingInt((small_prefix << 44) | (@as(u64, @bitCast(i)) & payload_mask));
}

/// The float `x`, with a NaN that collides with the tagged prefix moved off it, as
/// `Value.float` does.
inline fn makeFloat(x: f64) Value {
    const raw: u64 = @bitCast(x);
    const collides = raw >> 48 == 0xFFF9;
    return @fromBackingInt(if (collides) raw & ~(@as(u64, 1) << 48) else raw);
}

inline fn floatOf(v: Value) f64 {
    return @bitCast(@backingInt(v));
}

/// A binary operator on two small ints, on two floats, or on a float and a small int or
/// bool, else `ops.quickBinary`'s answer.
pub fn binary(op: code.BinOp, a: Value, b: Value) ?Value {
    if (smallOf(a)) |x| if (smallOf(b)) |y| return smallBinary(op, x, y);
    if (a.isFloat() and b.isFloat()) return floatBinary(op, floatOf(a), floatOf(b));
    if (op == .floordiv or op == .mod) {
        // A float with an int or a bool converts the int exactly, as `num.toFloat` does.
        if (!a.isFloat() and !b.isFloat()) return null;
        const x = if (a.isFloat()) floatOf(a) else @as(f64, @floatFromInt(intOf(a) orelse return null));
        const y = if (b.isFloat()) floatOf(b) else @as(f64, @floatFromInt(intOf(b) orelse return null));
        return floatBinary(op, x, y);
    }
    return ops.quickBinary(op, a, b);
}

/// A small int or a bool as an `i64`, which float arithmetic treats alike.
inline fn intOf(v: Value) ?i64 {
    if (smallOf(v)) |i| return i;
    if (v == .true) return 1;
    if (v == .false) return 0;
    return null;
}

/// `int` arithmetic within the small range, as `ops.quickBinary` computes it.
inline fn smallBinary(op: code.BinOp, x: i64, y: i64) ?Value {
    assert(x >= heap_mod.min_small);
    assert(y <= heap_mod.max_small);
    return switch (op) {
        .add => makeSmall(x + y),
        .sub => makeSmall(x - y),
        .mul => blk: {
            const p = @mulWithOverflow(x, y);
            break :blk if (p[1] != 0) null else makeSmall(p[0]);
        },
        .floordiv => if (y == 0) null else makeSmall(@divFloor(x, y)),
        .mod => if (y == 0) null else makeSmall(@mod(x, y)),
        .@"and" => makeSmall(x & y),
        .@"or" => makeSmall(x | y),
        .xor => makeSmall(x ^ y),
        .rshift => if (y < 0) null else makeSmall(x >> @intCast(@min(y, 63))),
        .truediv => if (y == 0) null else makeFloat(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y))),
        else => null,
    };
}

/// `float` arithmetic with Python's semantics, as `ops.floatBinary` computes it, leaving a
/// zero divisor's ZeroDivisionError and `**` to the slow path.
inline fn floatBinary(op: code.BinOp, x: f64, y: f64) ?Value {
    return switch (op) {
        .add => makeFloat(x + y),
        .sub => makeFloat(x - y),
        .mul => makeFloat(x * y),
        .truediv => if (y == 0) null else makeFloat(x / y),
        .floordiv => if (y == 0) null else makeFloat(num.floatFloorDiv(x, y)),
        .mod => if (y == 0) null else makeFloat(num.floatMod(x, y)),
        else => null,
    };
}

/// A comparison of two small ints or two floats, else `ops.quickCompare`'s answer.
pub fn compare(op: code.CmpOp, a: Value, b: Value) ?Value {
    if (smallOf(a)) |x| if (smallOf(b)) |y| return .boolean(switch (op) {
        .lt => x < y,
        .le => x <= y,
        .eq => x == y,
        .ne => x != y,
        .gt => x > y,
        .ge => x >= y,
    });
    if (a.isFloat() and b.isFloat()) {
        const x = floatOf(a);
        const y = floatOf(b);
        return .boolean(switch (op) {
            .lt => x < y,
            .le => x <= y,
            .eq => x == y,
            .ne => x != y,
            .gt => x > y,
            .ge => x >= y,
        });
    }
    return ops.quickCompare(op, a, b);
}

/// A unary operator on a small int or a float, and `not` on any value whose truth needs no
/// lookup, as `ops.unary` computes them.
pub fn unary(op: code.UnaryOp, v: Value) ?Value {
    if (op == .not) return .boolean(!(truth(v) orelse return null));
    if (smallOf(v)) |i| return switch (op) {
        .neg => makeSmall(-i),
        .pos => v,
        .invert => makeSmall(~i),
        .not => unreachable,
    };
    if (!v.isFloat()) return null;
    return switch (op) {
        .neg => makeFloat(-floatOf(v)),
        .pos => v,
        .invert, .not => null,
    };
}

/// The truth of a value whose truth needs no lookup: a bool, None, a small int or a float.
pub inline fn truth(v: Value) ?bool {
    if (v == .true) return true;
    if (v == .false or v == .none) return false;
    if (smallOf(v)) |i| return i != 0;
    if (v.isFloat()) return floatOf(v) != 0;
    return null;
}
