//! Numbers: integers of any size, floats and their conversions, all with CPython's results.
//! An integer is an immediate up to 44 bits or a cell of `u64` limbs, so arithmetic takes a
//! fast path on immediates and builds a cell only when the result needs one. Division floors,
//! true division and conversion to float round correctly, and float repr is the shortest
//! string that reads back as the same float.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const big = @import("bigint.zig");
const text = @import("text.zig");
const object = @import("object.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;

/// The largest count of decimal digits `int` and `str` convert, as CPython's default limit.
pub const max_str_digits = 4300;

/// The longest integer in bits the machine builds, 2 MiB of limbs. A larger result raises
/// MemoryError, as a JavaScript BigInt past its own bound throws a RangeError.
const max_bits: u64 = 1 << 24;

/// Charges fuel for limb work that runs inside one instruction: one unit per 8 products of
/// 64-bit limbs in a multiplication or division, and one per 32 limbs a linear pass touches.
/// A schoolbook product of two 125,000-limb numbers then costs about 2 billion units.
fn chargeLimbs(vm: *Vm, products: u64) Err!void {
    assert(products <= max_bits * max_bits);
    try vm.charge(products / 8);
}

fn chargeLinear(vm: *Vm, limbs: u64) Err!void {
    assert(limbs <= std.math.maxInt(u32));
    try vm.charge(limbs / 32);
}

/// Charges a pass over `limbs` limbs that takes `weight` times as long as a copy. An int below
/// 2,048 bits costs nothing here, so its instruction alone pays for it.
pub fn chargePass(vm: *Vm, limbs: u64, weight: u32) Err!void {
    assert(limbs <= std.math.maxInt(u32));
    assert(weight > 0);
    try vm.charge(limbs / 32 * weight);
}

/// An integer as a sign and a magnitude. The magnitude may point into the heap.
pub const Int = struct {
    neg: bool,
    mag: []const u64,

    fn isZero(i: Int) bool {
        return big.trimmed(i.mag) == 0;
    }
};

/// A scratch buffer for the magnitude of an immediate.
pub const Small = [1]u64;

fn unbox(vm: *const Vm, v: Value) Value {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .boxed) return vm.heap.field(v.asRef(), 0).*;
    return v;
}

/// True for an `int`, a `bool`, or an instance of a subclass of `int`.
pub fn isInt(vm: *const Vm, v0: Value) bool {
    const v = unbox(vm, v0);
    if (v.isSmall() or v.isBool()) return true;
    return v.isRef() and vm.heap.kind(v.asRef()) == .bigint;
}

pub fn isFloat(vm: *const Vm, v0: Value) bool {
    return unbox(vm, v0).isFloat();
}

/// The float value of a `float` or a subclass instance.
pub fn floatOf(vm: *const Vm, v: Value) f64 {
    return unbox(vm, v).asFloat();
}

/// The integer as a view, or null when `v` is no integer.
pub fn view(vm: *const Vm, v0: Value, buf: *Small) ?Int {
    const v = unbox(vm, v0);
    if (v.isBool()) {
        buf[0] = @intFromBool(v == .true);
        return .{ .neg = false, .mag = buf[0..1] };
    }
    if (v.isSmall()) {
        const i = v.asSmall();
        buf[0] = @abs(i);
        return .{ .neg = i < 0, .mag = buf[0..1] };
    }
    if (v.isRef() and vm.heap.kind(v.asRef()) == .bigint) {
        return .{ .neg = vm.heap.big(v.asRef()).negative != 0, .mag = vm.heap.limbs(v.asRef()) };
    }
    return null;
}

/// The integer as an `i64`, or null when it does not fit or is no integer.
pub fn toI64(vm: *const Vm, v0: Value) ?i64 {
    const v = unbox(vm, v0);
    if (v.isSmall()) return v.asSmall();
    if (v.isBool()) return @intFromBool(v == .true);
    var buf: Small = undefined;
    const i = view(vm, v, &buf) orelse return null;
    const n = big.trimmed(i.mag);
    if (n > 1) return null;
    const m: u64 = if (n > 0) i.mag[0] else 0;
    if (i.neg) {
        if (m > @as(u64, 1) << 63) return null;
        return @bitCast(0 -% m);
    }
    if (m >= @as(u64, 1) << 63) return null;
    return @intCast(m);
}

pub fn fromI64(vm: *Vm, i: i64) Err!Value {
    if (Value.small(i)) |v| return v;
    const m: u64 = @abs(i);
    const off = try vm.heap.newBig(vm.class(.int), 1, i < 0);
    vm.heap.limbs(off)[0] = m;
    return finish(vm, off);
}

pub fn fromU64(vm: *Vm, m: u64) Err!Value {
    if (m <= @as(u64, @intCast(heap_mod.max_small))) return Value.small(m).?;
    const off = try vm.heap.newBig(vm.class(.int), 1, false);
    vm.heap.limbs(off)[0] = m;
    return finish(vm, off);
}

pub fn fromI128(vm: *Vm, i: i128) Err!Value {
    if (i >= std.math.minInt(i64) and i <= std.math.maxInt(i64)) return fromI64(vm, @intCast(i));
    const m: u128 = @abs(i);
    const off = try vm.heap.newBig(vm.class(.int), 2, i < 0);
    const l = vm.heap.limbs(off);
    for (0..2) |k| l[k] = @truncate(m >> @intCast(64 * k));
    return finish(vm, off);
}

/// Trims an integer cell the caller filled, and returns an immediate when the value fits.
pub fn finish(vm: *Vm, off: u32) Value {
    const b = vm.heap.big(off);
    const n = big.trimmed(vm.heap.limbs(off));
    b.len = n;
    if (n == 0) return Value.small(0).?;
    if (n == 1) {
        const m: u64 = vm.heap.limbs(off)[0];
        if (m <= @as(u64, @intCast(heap_mod.max_small))) {
            const i: i64 = @intCast(m);
            return Value.small(if (b.negative != 0) -i else i).?;
        }
    }
    return .ref(off);
}

fn newMag(vm: *Vm, count: usize, negative: bool) Err!u32 {
    if (count > max_bits / big.limb_bits) return vm.raiseMsg(.MemoryError, "");
    return vm.heap.newBig(vm.class(.int), @intCast(@max(count, 1)), negative);
}

/// A cell of `count` limbs that the caller fills completely before the next allocation.
fn newMagUninit(vm: *Vm, count: usize, negative: bool) Err!u32 {
    if (count > max_bits / big.limb_bits) return vm.raiseMsg(.MemoryError, "");
    const n: u32 = @intCast(@max(count, 1));
    const off = try vm.heap.newBigUninit(vm.class(.int), n, negative);
    assert(vm.heap.limbs(off).len == n);
    return off;
}

/// A copy of `mag` with sign `neg`.
pub fn fromMag(vm: *Vm, mag: []const u64, negative: bool) Err!Value {
    const n = big.trimmed(mag);
    try chargeLinear(vm, n);
    const off = try newMag(vm, n, negative);
    @memcpy(vm.heap.limbs(off)[0..n], mag[0..n]);
    return finish(vm, off);
}

// Arithmetic on views. Each builds its result in a fresh cell and returns it normalized.

pub fn add(vm: *Vm, a: Int, b: Int) Err!Value {
    try chargeLinear(vm, @max(a.mag.len, b.mag.len));
    if (a.neg == b.neg) {
        const off = try newMagUninit(vm, @max(a.mag.len, b.mag.len) + 1, a.neg);
        big.add(vm.heap.limbs(off), a.mag, b.mag);
        return finish(vm, off);
    }
    const order = big.cmp(a.mag, b.mag);
    if (order == .eq) return Value.small(0).?;
    const larger = if (order == .gt) a else b;
    const smaller = if (order == .gt) b else a;
    const off = try newMagUninit(vm, larger.mag.len, larger.neg);
    big.sub(vm.heap.limbs(off), larger.mag, smaller.mag);
    return finish(vm, off);
}

pub fn sub(vm: *Vm, a: Int, b: Int) Err!Value {
    return add(vm, a, .{ .neg = !b.neg, .mag = b.mag });
}

pub fn mul(vm: *Vm, a: Int, b: Int) Err!Value {
    const na = big.trimmed(a.mag);
    const nb = big.trimmed(b.mag);
    if (na == 0 or nb == 0) return Value.small(0).?;
    if (@as(u64, na) + nb > max_bits / big.limb_bits) return vm.raiseMsg(.MemoryError, "");
    try chargeLimbs(vm, @as(u64, na) * nb);
    const off = try newMagUninit(vm, na + nb, a.neg != b.neg);
    big.mul(vm.heap.limbs(off), a.mag[0..na], b.mag[0..nb]);
    return finish(vm, off);
}

pub const DivMod = struct { q: Value, r: Value };

/// The results of a floor division that the caller keeps. The others go to scratch limbs.
const Keep = enum { q, r, both };

/// Floor division and modulo. The divisor must be nonzero.
pub fn divmod(vm: *Vm, a: Int, b: Int) Err!DivMod {
    return floorDivmod(vm, a, b, .both);
}

/// `a // b`. The divisor must be nonzero.
pub fn floorDiv(vm: *Vm, a: Int, b: Int) Err!Value {
    return (try floorDivmod(vm, a, b, .q)).q;
}

/// `a % b` with the sign of `b`. The divisor must be nonzero.
pub fn mod(vm: *Vm, a: Int, b: Int) Err!Value {
    return (try floorDivmod(vm, a, b, .r)).r;
}

/// Limbs in the free space above the heap's top, or in a fresh raw cell when the space is too
/// small. They stay valid until the next allocation, which may reuse their bytes.
fn scratchLimbs(vm: *Vm, count: usize) Err![]u64 {
    const bytes = count * 8;
    if (bytes <= vm.heap.free()) {
        assert(vm.heap.top % 8 == 0);
        const p: [*]u64 = @ptrCast(@alignCast(&vm.heap.bytes[vm.heap.top]));
        return p[0..count];
    }
    if (bytes > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    const off = try vm.heap.newRaw(.raw, 0, @intCast(bytes));
    const out = limbsOfRaw(vm, off);
    assert(out.len == count);
    return out;
}

fn floorDivmod(vm: *Vm, a: Int, b: Int, keep: Keep) Err!DivMod {
    const na = big.trimmed(a.mag);
    const nb = big.trimmed(b.mag);
    assert(nb > 0);
    const qn = if (na >= nb) na - nb + 1 else 1;
    try chargeLimbs(vm, @as(u64, qn) * nb + na);
    const q = if (keep != .r) try newMagUninit(vm, qn + 1, a.neg != b.neg) else 0;
    const r = if (keep != .q) try newMagUninit(vm, nb + 1, b.neg) else 0;
    // Scratch holds the results the caller drops, then algorithm D's working copies.
    const s = try scratchLimbs(vm, qn + nb + na + nb + 3);
    const ql = if (q != 0) vm.heap.limbs(q) else s[0 .. qn + 1];
    const rl = if (r != 0) vm.heap.limbs(r) else s[qn + 1 ..][0 .. nb + 1];
    const work = s[qn + nb + 2 ..];
    big.divmod(ql[0..qn], rl[0..nb], a.mag[0..na], b.mag[0..nb], work);
    ql[qn] = 0;
    rl[nb] = 0;
    if (a.neg != b.neg and big.trimmed(rl) != 0) {
        // Round toward negative infinity: q + 1, and the remainder is |b| - r.
        _ = big.mulAddSmall(ql, 1, 1);
        big.sub(work[0..nb], b.mag[0..nb], rl[0..nb]);
        @memcpy(rl[0..nb], work[0..nb]);
    }
    const zero = Value.small(0).?;
    return .{
        .q = if (q != 0) finish(vm, q) else zero,
        .r = if (r != 0) finish(vm, r) else zero,
    };
}

pub fn neg(vm: *Vm, a: Int) Err!Value {
    return fromMag(vm, a.mag, !a.neg);
}

/// `a << n` for n >= 0.
pub fn shl(vm: *Vm, a: Int, n: u64) Err!Value {
    if (a.isZero()) return Value.small(0).?;
    if (n > max_bits or big.bitLen(a.mag) + n > max_bits) return vm.raiseMsg(.MemoryError, "");
    try chargeLinear(vm, a.mag.len + n / big.limb_bits);
    const off = try newMagUninit(vm, a.mag.len + @as(usize, @intCast(n / big.limb_bits)) + 1, a.neg);
    big.shl(vm.heap.limbs(off), a.mag, n);
    return finish(vm, off);
}

/// `a >> n` for n >= 0, rounding toward negative infinity.
pub fn shr(vm: *Vm, a: Int, n: u64) Err!Value {
    if (n >= big.bitLen(a.mag)) return Value.small(@as(i64, if (a.neg and !a.isZero()) -1 else 0)).?;
    // The result drops `n / 64` whole limbs, so a huge integer shifted far stays small. A
    // negative one rounds toward negative infinity, and that carry can need one more limb.
    const kept = big.trimmed(a.mag) - @as(usize, @intCast(n / 64));
    assert(kept >= 1);
    const len = kept + @intFromBool(a.neg);
    // The scan for lost bits reads every limb, so the charge follows the input.
    try chargeLinear(vm, a.mag.len);
    const off = try newMagUninit(vm, len, a.neg);
    const lost = big.shr(vm.heap.limbs(off), a.mag, n);
    if (a.neg and lost) _ = big.mulAddSmall(vm.heap.limbs(off), 1, 1);
    return finish(vm, off);
}

pub const BitOp = enum { @"and", @"or", xor };

/// Bitwise operations on two's complement forms of any width.
pub fn bitwise(vm: *Vm, op: BitOp, a: Int, b: Int) Err!Value {
    const la = big.trimmed(a.mag);
    const lb = big.trimmed(b.mag);
    // A result known to be non-negative needs no sign limb, and `&` with a non-negative
    // operand fits in that operand, so a mask of a huge integer stays small, as in CPython.
    const nonneg = (!a.neg and !b.neg) or (op == .@"and" and (!a.neg or !b.neg));
    if (nonneg) return bitwiseNonneg(vm, op, a, b, la, lb);
    const n = @max(la, lb) + 1;
    try chargeLinear(vm, n);
    const off = try newMagUninit(vm, n, false);
    const out = vm.heap.limbs(off);
    var ca: u1 = 1;
    var cb: u1 = 1;
    var cr: u1 = 1;
    var i: usize = 0;
    // Compute the result in two's complement, then convert it back to sign and magnitude.
    var res_neg = false;
    while (i < n) : (i += 1) {
        const x = twos(a, i, &ca);
        const y = twos(b, i, &cb);
        out[i] = switch (op) {
            .@"and" => x & y,
            .@"or" => x | y,
            .xor => x ^ y,
        };
    }
    res_neg = out[n - 1] >> 63 != 0;
    if (res_neg) {
        i = 0;
        while (i < n) : (i += 1) {
            const t = @addWithOverflow(~out[i], cr);
            out[i] = t[0];
            cr = t[1];
        }
    }
    vm.heap.big(off).negative = @intFromBool(res_neg);
    return finish(vm, off);
}

fn bitwiseNonneg(vm: *Vm, op: BitOp, a: Int, b: Int, la: usize, lb: usize) Err!Value {
    const n: usize = switch (op) {
        .@"and" => if (!a.neg and !b.neg) @min(la, lb) else if (!a.neg) la else lb,
        .@"or", .xor => @max(la, lb),
    };
    assert(n <= @max(la, lb));
    if (n == 0) return Value.small(0).?;
    try chargeLinear(vm, n);
    const off = try newMagUninit(vm, n, false);
    const out = vm.heap.limbs(off);
    assert(out.len == n);
    var ca: u1 = 1;
    var cb: u1 = 1;
    for (out, 0..) |*limb, i| {
        const x = twos(a, i, &ca);
        const y = twos(b, i, &cb);
        limb.* = switch (op) {
            .@"and" => x & y,
            .@"or" => x | y,
            .xor => x ^ y,
        };
    }
    vm.heap.big(off).negative = 0;
    return finish(vm, off);
}

fn twos(a: Int, i: usize, carry: *u1) u64 {
    const limb: u64 = if (i < a.mag.len) a.mag[i] else 0;
    if (!a.neg) return limb;
    const t = @addWithOverflow(~limb, carry.*);
    carry.* = t[1];
    return t[0];
}

pub fn invert(vm: *Vm, a: Int) Err!Value {
    // ~a == -(a + 1)
    const one = [_]u64{1};
    const sum = try add(vm, a, .{ .neg = false, .mag = &one });
    var buf: Small = undefined;
    const s = view(vm, sum, &buf).?;
    return neg(vm, s);
}

pub fn cmp(a: Int, b: Int) std.math.Order {
    const za = a.isZero();
    const zb = b.isZero();
    if (za and zb) return .eq;
    const an = a.neg and !za;
    const bn = b.neg and !zb;
    if (an != bn) return if (an) .lt else .gt;
    const o = big.cmp(a.mag, b.mag);
    return if (an) o.invert() else o;
}

/// `a ** e` for e >= 0.
pub fn pow(vm: *Vm, base: Value, e: u64) Err!Value {
    var buf: Small = undefined;
    const b = view(vm, base, &buf).?;
    const bits = big.bitLen(b.mag);
    if (bits <= 1) {
        if (bits == 0) return Value.small(@as(i64, if (e == 0) 1 else 0)).?;
        return Value.small(@as(i64, if (b.neg and e % 2 == 1) -1 else 1)).?;
    }
    if (e > max_bits or (bits - 1) * e > max_bits) return vm.raiseMsg(.MemoryError, "");
    var result: Value = Value.small(1).?;
    var sq = base;
    var k = e;
    while (k > 0) {
        var b1: Small = undefined;
        var b2: Small = undefined;
        if (k & 1 == 1) result = try mul(vm, view(vm, result, &b1).?, view(vm, sq, &b2).?);
        k >>= 1;
        if (k > 0) sq = try mul(vm, view(vm, sq, &b1).?, view(vm, sq, &b2).?);
    }
    return result;
}

/// The integer nearest to `a / b`, correctly rounded to a float, as CPython's true division.
pub fn trueDiv(vm: *Vm, a: Int, b: Int) Err!f64 {
    const na = big.bitLen(a.mag);
    const nb = big.bitLen(b.mag);
    assert(nb > 0);
    // A zero dividend keeps the sign of the quotient, as 0 / -5 == -0.0 in CPython.
    const negative = a.neg != b.neg;
    if (na == 0) return if (negative) -0.0 else 0.0;
    if (na <= 53 and nb <= 53) {
        const x = big.toFloat(a.mag) / big.toFloat(b.mag);
        return if (negative) -x else x;
    }
    // Scale so the quotient has 55 or 56 bits, divide, and keep a sticky bit.
    const shift: i64 = 55 - (@as(i64, @intCast(na)) - @as(i64, @intCast(nb)));
    const num_mag = if (shift > 0) try vm.heap.newRaw(.raw, 0, @intCast((a.mag.len + @as(usize, @intCast(shift)) / 64 + 2) * 8)) else 0;
    const den_mag = if (shift < 0) try vm.heap.newRaw(.raw, 0, @intCast((b.mag.len + @as(usize, @intCast(-shift)) / 64 + 2) * 8)) else 0;
    const numer: []const u64 = if (shift > 0) blk: {
        const s = limbsOfRaw(vm, num_mag);
        big.shl(s, a.mag, @intCast(shift));
        break :blk s;
    } else a.mag;
    const denom: []const u64 = if (shift < 0) blk: {
        const s = limbsOfRaw(vm, den_mag);
        big.shl(s, b.mag, @intCast(-shift));
        break :blk s;
    } else b.mag;
    const nn = big.trimmed(numer);
    const dn = big.trimmed(denom);
    try chargeLimbs(vm, @as(u64, nn - dn + 1) * dn + nn);
    const qcell = try vm.heap.newRaw(.raw, 0, @intCast((nn + 2) * 8));
    const rcell = try vm.heap.newRaw(.raw, 0, @intCast((dn + 1) * 8));
    const scell = try vm.heap.newRaw(.raw, 0, @intCast((nn + dn + 2) * 8));
    const q = limbsOfRaw(vm, qcell);
    const r = limbsOfRaw(vm, rcell);
    big.divmod(q[0 .. nn - dn + 1], r[0..dn], numer[0..nn], denom[0..dn], limbsOfRaw(vm, scell));
    const sticky = big.trimmed(r) != 0;
    const qv: u64 = q[0];
    const qbits: i64 = 64 - @clz(qv);
    // The value is qv * 2^-shift. Its leading bit has exponent qbits - 1 - shift.
    const lead = qbits - 1 - shift;
    if (lead > 1023) return vm.raiseMsg(.OverflowError, "integer division result too large for a float");
    const keep: i64 = if (lead >= -1022) 53 else @max(0, 53 - (-1022 - lead));
    assert(qbits - keep >= 2);
    assert(qbits - keep <= 56);
    const drop: u6 = @intCast(qbits - keep);
    var mant = qv >> drop;
    const half: u64 = @as(u64, 1) << (drop - 1);
    const rest = qv & ((@as(u64, 1) << drop) - 1);
    if (rest > half or (rest == half and (sticky or mant & 1 == 1))) mant += 1;
    const exp: i32 = @intCast(@as(i64, drop) - shift);
    const x = std.math.ldexp(@as(f64, @floatFromInt(mant)), exp);
    if (std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "integer division result too large for a float");
    return if (negative) -x else x;
}

fn limbsOfRaw(vm: *Vm, off: u32) []u64 {
    const bytes = vm.heap.data(off);
    const p: [*]u64 = @ptrCast(@alignCast(bytes.ptr));
    return p[0 .. bytes.len / 8];
}

/// The integer as a float, correctly rounded. Raises OverflowError when it is too large.
pub fn toFloat(vm: *Vm, v: Value) Err!f64 {
    if (v.isSmall()) return @floatFromInt(v.asSmall());
    var buf: Small = undefined;
    const i = view(vm, v, &buf).?;
    const x = big.toFloat(i.mag);
    if (std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "int too large to convert to float");
    return if (i.neg) -x else x;
}

/// The integer part of a float, toward zero.
pub fn fromFloat(vm: *Vm, x: f64) Err!Value {
    if (std.math.isNan(x)) return vm.raiseMsg(.ValueError, "cannot convert float NaN to integer");
    if (std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "cannot convert float infinity to integer");
    const t = @trunc(x);
    if (@abs(t) < 9.2e18) return fromI64(vm, @intFromFloat(t));
    const bits: u64 = @bitCast(t);
    const exp: i64 = @as(i64, @intCast((bits >> 52) & 0x7ff)) - 1075;
    const mant: u64 = (bits & ((1 << 52) - 1)) | (1 << 52);
    assert(exp > 0);
    const m = [_]u64{mant};
    return shl(vm, .{ .neg = t < 0, .mag = &m }, @intCast(exp));
}

/// CPython's hash of an integer: its value modulo 2^61 - 1, with the sign kept.
pub fn hashInt(vm: *const Vm, v: Value) i64 {
    if (v.isSmall()) {
        const i = v.asSmall();
        const p: i64 = (1 << 61) - 1;
        const r = @rem(i, p);
        return if (r == -1) -2 else r;
    }
    var buf: Small = undefined;
    const iv = view(vm, v, &buf).?;
    const p: u128 = (1 << 61) - 1;
    var h: u128 = 0;
    var k = big.trimmed(iv.mag);
    while (k > 0) {
        k -= 1;
        h = ((h << 64) | iv.mag[k]) % p;
    }
    const s: i64 = @intCast(h);
    const r = if (iv.neg) -s else s;
    return if (r == -1) -2 else r;
}

/// CPython's `_Py_HashDouble`, with NaN hashing to 0.
pub fn hashFloat(x: f64) i64 {
    if (std.math.isInf(x)) return if (x > 0) 314159 else -314159;
    if (std.math.isNan(x)) return 0;
    const p: u64 = (1 << 61) - 1;
    const fr = std.math.frexp(x);
    var m = fr.significand;
    var e: i64 = fr.exponent;
    var sign: i64 = 1;
    if (m < 0) {
        sign = -1;
        m = -m;
    }
    var h: u64 = 0;
    while (m != 0) {
        h = ((h << 28) & p) | (h >> (61 - 28));
        m *= 268435456.0;
        e -= 28;
        const y: u64 = @intFromFloat(m);
        m -= @floatFromInt(y);
        h += y;
        if (h >= p) h -= p;
    }
    const ee: u6 = @intCast(if (e >= 0) @mod(e, 61) else 61 - 1 - @mod(-1 - e, 61));
    h = ((h << ee) & p) | (h >> @intCast(61 - @as(u7, ee)));
    const r = @as(i64, @intCast(h)) * sign;
    return if (r == -1) -2 else r;
}

// Integer text.

/// Decimal digits of an integer, without a sign, into `b`. Raises ValueError past the limit.
pub fn writeDecimal(vm: *Vm, b: *text.Buf, v: Value) Err!void {
    var short: [20]u8 = undefined;
    if (v.isSmall()) {
        const m: u64 = @abs(v.asSmall());
        return b.add(short[0..std.fmt.printInt(&short, m, 10, .lower, .{})]);
    }
    var buf: Small = undefined;
    const i = view(vm, v, &buf).?;
    const n = big.trimmed(i.mag);
    if (n <= 1) {
        const m: u64 = i.mag[0];
        return b.add(short[0..std.fmt.printInt(&short, m, 10, .lower, .{})]);
    }
    // 2^64 < 10^19.27, so each limb adds at most 20 digits.
    if (@as(u64, n) * 64 * 30103 / 100000 > max_str_digits + 1) {
        if (big.bitLen(i.mag) * 30103 / 100000 > max_str_digits) {
            return vm.raiseMsg(.ValueError, "Exceeds the limit (4300 digits) for integer string conversion; use sys.set_int_max_str_digits() to increase the limit");
        }
    }
    const work = vm.gpa.alloc(u64, n) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(work);
    @memcpy(work, i.mag[0..n]);
    const out = vm.gpa.alloc(u8, n * 20 + 1) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(out);
    const digits = big.toDecimal(out, work);
    if (digits.len > max_str_digits) return vm.raiseMsg(.ValueError, "Exceeds the limit (4300 digits) for integer string conversion; use sys.set_int_max_str_digits() to increase the limit");
    try b.add(digits);
}

pub fn isNegative(vm: *const Vm, v: Value) bool {
    var buf: Small = undefined;
    const i = view(vm, v, &buf) orelse return false;
    return i.neg and !i.isZero();
}

/// `str(i)`.
pub fn intStr(vm: *Vm, v: Value) Err!Value {
    if (v.isSmall()) {
        var tmp: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v.asSmall()}) catch unreachable;
        return text.newStrChars(vm, s, @intCast(s.len));
    }
    if (v.isBool()) return text.newStr(vm, if (v == .true) "True" else "False");
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (isNegative(vm, v)) try b.byte('-');
    try writeDecimal(vm, &b, v);
    return b.toStr();
}

/// Digits in base 2, 8 or 16 without a prefix or sign.
pub fn writeBase(vm: *Vm, b: *text.Buf, v: Value, base: u8) Err!void {
    var buf: Small = undefined;
    const i = view(vm, v, &buf).?;
    const bits: u3 = switch (base) {
        2 => 1,
        8 => 3,
        16 => 4,
        else => unreachable,
    };
    const n: usize = @intCast(big.bitLen(i.mag) / bits + 2);
    // A 64-bit magnitude fits the stack, and longer ones take the scratch allocator.
    var small: [66]u8 = undefined;
    if (n <= small.len) return b.add(big.toBase2k(small[0..n], i.mag, bits));
    // 16 digits take as long as a limb would at this weight.
    try chargePass(vm, n / 16, 64);
    const out = vm.gpa.alloc(u8, n) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(out);
    try b.add(big.toBase2k(out, i.mag, bits));
}

/// The value of a base-10 literal of at most 18 ASCII digits with an optional sign and ASCII
/// whitespace around it, or null for any other text, which `parseInt` reads instead. No
/// such value leaves the small ints, so it needs no cell.
pub fn smallDecimal(s0: []const u8) ?i64 {
    var s = s0;
    while (s.len > 0 and isAsciiSpace(s[0])) s = s[1..];
    while (s.len > 0 and isAsciiSpace(s[s.len - 1])) s = s[0 .. s.len - 1];
    if (s.len == 0 or s.len > 19) return null;
    const negative = s[0] == '-';
    const digits = if (negative or s[0] == '+') s[1..] else s;
    if (digits.len == 0 or digits.len > 18) return null;
    var n: i64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    assert(n >= 0);
    assert(n < 1_000_000_000_000_000_000);
    return if (negative) -n else n;
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// Parses an integer literal as `int(text, base)` does. Returns null when it is malformed.
pub fn parseInt(vm: *Vm, s0: []const u8, base0: u32) Err!?Value {
    try vm.chargePass(s0.len);
    if (base0 == 10) if (smallDecimal(s0)) |n| if (Value.small(n)) |v| return v;
    var s = std.mem.trim(u8, s0, " \t\n\r\x0b\x0c");
    var negative = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        negative = s[0] == '-';
        s = s[1..];
    }
    var base = base0;
    if (s.len >= 2 and s[0] == '0') {
        const p = std.ascii.toLower(s[1]);
        const prefix: u32 = switch (p) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 0,
        };
        if (prefix != 0 and (base == 0 or base == prefix)) {
            base = prefix;
            s = s[2..];
            if (s.len > 0 and s[0] == '_') s = s[1..];
        }
    }
    if (base == 0) {
        base = 10;
        if (s.len > 1 and s[0] == '0') {
            for (s) |c| if (c != '0' and c != '_') return null;
        }
    }
    if (s.len == 0 or s[0] == '_' or s[s.len - 1] == '_') return null;
    var digits: usize = 0;
    var prev_us = false;
    for (s) |c| {
        if (c == '_') {
            if (prev_us) return null;
            prev_us = true;
            continue;
        }
        prev_us = false;
        const d = std.fmt.charToDigit(c, 36) catch return null;
        if (d >= base) return null;
        digits += 1;
    }
    if (base == 10 and digits > max_str_digits) {
        return vm.raiseFmt(.ValueError, "Exceeds the limit (4300 digits) for integer string conversion: value has {d} digits; use sys.set_int_max_str_digits() to increase the limit", .{digits});
    }
    // Accumulate into a cell sized for the digits: each digit adds at most 6 bits.
    const limbs = digits * 6 / 64 + 2;
    const off = try newMag(vm, limbs, negative);
    if (std.math.isPowerOfTwo(base)) {
        try chargePass(vm, digits / 16, 32);
        packDigits(vm.heap.limbs(off), s, std.math.log2_int(u32, base));
        return finish(vm, off);
    }
    // Each chunk below folds into every limb so far, so the work grows with the square.
    const filled = @as(u64, digits) * std.math.log2_int_ceil(u32, base) / big.limb_bits;
    try chargeLimbs(vm, filled * filled / 2);
    const l = vm.heap.limbs(off);
    @memset(l, 0);
    var used: usize = 1;
    // Gather digits into one limb while base^k fits, then fold the chunk in with one pass.
    var chunk: u64 = 0;
    var scale: u64 = 1;
    for (s) |c| {
        if (c == '_') continue;
        const d: u32 = std.fmt.charToDigit(c, 36) catch unreachable;
        if (scale > std.math.maxInt(u64) / @as(u64, base)) {
            used = foldChunk(l, used, scale, chunk);
            chunk = 0;
            scale = 1;
        }
        chunk = chunk * base + d;
        scale *= base;
    }
    _ = foldChunk(l, used, scale, chunk);
    return finish(vm, off);
}

/// Writes checked digits of `bits` bits each into `l`, from the last digit up.
fn packDigits(l: []u64, s: []const u8, bits: u6) void {
    assert(bits >= 1);
    assert(bits <= 5);
    @memset(l, 0);
    var at: usize = 0;
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == '_') continue;
        const d: u64 = std.fmt.charToDigit(s[i], 36) catch unreachable;
        const low: u6 = @intCast(at % 64);
        l[at / 64] |= d << low;
        // A digit that crosses a limb leaves its high bits in the next one.
        if (@as(u32, low) + bits > 64) l[at / 64 + 1] |= d >> @intCast(64 - @as(u32, low));
        at += bits;
    }
}

/// l = l * scale + chunk over the `used` low limbs. Returns the new count of used limbs.
fn foldChunk(l: []u64, used: usize, scale: u64, chunk: u64) usize {
    assert(used < l.len);
    assert(chunk < scale);
    const carry = big.mulAddSmall(l[0..used], scale, chunk);
    if (carry == 0) return used;
    l[used] = carry;
    return used + 1;
}

// Float text.

/// Writes `repr(x)`: the shortest digits that read back as `x`, in fixed notation when the
/// decimal exponent lies in -4 to 15 and in scientific notation otherwise.
pub fn writeFloatRepr(b: *text.Buf, x: f64) Err!void {
    return writeShortest(b, x, true);
}

fn writeShortest(b: *text.Buf, x: f64, add_dot_0: bool) Err!void {
    if (std.math.isNan(x)) return b.add("nan");
    if (std.math.isInf(x)) return b.add(if (x < 0) "-inf" else "inf");
    if (std.math.signbit(x)) try b.byte('-');
    const ax = @abs(x);
    if (ax == 0) return b.add(if (add_dot_0) "0.0" else "0");
    var tmp: [64]u8 = undefined;
    const sh = shortest(&tmp, ax);
    try layout(b, sh.digits, sh.decpt, 16, add_dot_0, false, 'e');
}

const Digits = struct { digits: []const u8, decpt: i32 };

/// The shortest round-trip digits of a positive finite float, and the position of the
/// decimal point: the value is 0.d1d2... times 10^decpt.
fn shortest(buf: *[64]u8, ax: f64) Digits {
    var tmp: [64]u8 = undefined;
    const s = std.fmt.float.render(&tmp, ax, .{}) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, s, 'e').?;
    const exp = std.fmt.parseInt(i32, s[e_at + 1 ..], 10) catch unreachable;
    var n: usize = 0;
    for (s[0..e_at]) |c| {
        if (c == '.') continue;
        buf[n] = c;
        n += 1;
    }
    while (n > 1 and buf[n - 1] == '0') n -= 1;
    return .{ .digits = buf[0..n], .decpt = exp + 1 };
}

/// Lays out digits with a decimal point position, in fixed notation when
/// -4 < decpt <= threshold and scientific otherwise.
fn layout(b: *text.Buf, digits: []const u8, decpt: i32, threshold: i32, add_dot_0: bool, alternate: bool, e_char: u8) Err!void {
    if (decpt > -4 and decpt <= threshold) {
        if (decpt <= 0) {
            try b.add("0.");
            try b.repeat('0', @intCast(-decpt));
            try b.add(digits);
        } else if (decpt >= digits.len) {
            try b.add(digits);
            try b.repeat('0', @as(usize, @intCast(decpt)) - digits.len);
            if (add_dot_0) try b.add(".0") else if (alternate) try b.byte('.');
        } else {
            const d: usize = @intCast(decpt);
            try b.add(digits[0..d]);
            try b.byte('.');
            try b.add(digits[d..]);
        }
        return;
    }
    try b.byte(digits[0]);
    if (digits.len > 1) {
        try b.byte('.');
        try b.add(digits[1..]);
    } else if (alternate) try b.byte('.');
    const e = decpt - 1;
    try b.print("{c}{c}{d:0>2}", .{ e_char, @as(u8, if (e < 0) '-' else '+'), @abs(e) });
}

pub fn floatRepr(vm: *Vm, x: f64) Err!Value {
    var b = text.Buf.init(vm);
    defer b.deinit();
    try writeFloatRepr(&b, x);
    return b.toStr();
}

/// The most decimals of a finite float that are not zero, since each is a multiple of 2^-1074.
const max_decimals = 1074;

/// Digits of round-half-even(ax * 10^s) for a positive finite float, exactly.
fn roundScaled(vm: *Vm, ax: f64, s: i32) Err![]u8 {
    if (s <= max_decimals) return scaleExact(vm, ax, s);
    const zeros: u32 = @intCast(s - max_decimals);
    const digits = try scaleExact(vm, ax, max_decimals);
    defer vm.gpa.free(digits);
    const out = vm.gpa.alloc(u8, digits.len + zeros) catch return vm.raiseMsg(.MemoryError, "");
    @memcpy(out[0..digits.len], digits);
    @memset(out[digits.len..], '0');
    return out;
}

/// `roundScaled` for a scale the digits need, in time that grows with its square.
fn scaleExact(vm: *Vm, ax: f64, s: i32) Err![]u8 {
    assert(ax > 0);
    assert(s <= max_decimals);
    // Most `%g` and `repr`-sized scales fit 128 bits and skip the big-number division.
    if (s >= 0) {
        var small: [20]u8 = undefined;
        if (roundScaledSmall(ax, @intCast(s), &small)) |d| {
            return vm.gpa.dupe(u8, d) catch return vm.raiseMsg(.MemoryError, "");
        }
    }
    const bits: u64 = @bitCast(ax);
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7ff);
    var mant: u64 = bits & ((1 << 52) - 1);
    var e: i32 = undefined;
    if (raw_exp == 0) {
        e = -1074;
    } else {
        mant |= 1 << 52;
        e = raw_exp - 1075;
    }
    const gpa = vm.gpa;
    var numer: std.ArrayList(u64) = .empty;
    defer numer.deinit(gpa);
    var denom: std.ArrayList(u64) = .empty;
    defer denom.deinit(gpa);
    numer.append(gpa, mant) catch return vm.raiseMsg(.MemoryError, "");
    denom.append(gpa, 1) catch return vm.raiseMsg(.MemoryError, "");
    if (s > 0) try mulPow10(vm, &numer, @intCast(s)) else if (s < 0) try mulPow10(vm, &denom, @intCast(-s));
    if (e > 0) try shlNat(vm, &numer, @intCast(e)) else if (e < 0) try shlNat(vm, &denom, @intCast(-e));
    const nn = big.trimmed(numer.items);
    const dn = big.trimmed(denom.items);
    const qlen = if (nn >= dn) nn - dn + 1 else 1;
    const q = gpa.alloc(u64, qlen + 1) catch return vm.raiseMsg(.MemoryError, "");
    defer gpa.free(q);
    const r = gpa.alloc(u64, dn + 1) catch return vm.raiseMsg(.MemoryError, "");
    defer gpa.free(r);
    const scratch = gpa.alloc(u64, nn + dn + 2) catch return vm.raiseMsg(.MemoryError, "");
    defer gpa.free(scratch);
    @memset(q, 0);
    @memset(r, 0);
    if (nn == 0) {} else big.divmod(q[0..qlen], r[0..dn], numer.items[0..nn], denom.items[0..dn], scratch);
    // Round half to even: compare twice the remainder with the divisor.
    _ = big.mulAddSmall(r, 2, 0);
    const order = big.cmp(r, denom.items[0..dn]);
    if (order == .gt or (order == .eq and q[0] & 1 == 1)) _ = big.mulAddSmall(q, 1, 1);
    const out = gpa.alloc(u8, (qlen + 1) * 20 + 1) catch return vm.raiseMsg(.MemoryError, "");
    defer gpa.free(out);
    const digits = big.toDecimal(out, q);
    return gpa.dupe(u8, digits) catch return vm.raiseMsg(.MemoryError, "");
}

fn mulPow10(vm: *Vm, n: *std.ArrayList(u64), count: u32) Err!void {
    var left = count;
    while (left > 0) {
        const step: u32 = @min(left, 19);
        const f = std.math.pow(u64, 10, step);
        const carry = big.mulAddSmall(n.items, f, 0);
        if (carry != 0) n.append(vm.gpa, carry) catch return vm.raiseMsg(.MemoryError, "");
        left -= step;
    }
}

fn shlNat(vm: *Vm, n: *std.ArrayList(u64), count: u32) Err!void {
    const extra = count / 64 + 1;
    const old = n.items.len;
    n.appendNTimes(vm.gpa, 0, extra) catch return vm.raiseMsg(.MemoryError, "");
    const tmp = vm.gpa.alloc(u64, old + extra) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(tmp);
    big.shl(tmp, n.items[0..old], count);
    @memcpy(n.items, tmp);
}

/// Digits and decimal exponent of a positive float rounded to `sig` significant digits:
/// the value is d1.d2... times 10^exp.
fn roundSig(vm: *Vm, ax: f64, sig: u32) Err!struct { digits: []u8, exp: i32 } {
    var k: i32 = @intFromFloat(@floor(std.math.log10(ax)));
    var tries: u32 = 0;
    while (tries < 4) : (tries += 1) {
        const s = @as(i32, @intCast(sig)) - 1 - k;
        const d = try roundScaled(vm, ax, s);
        if (d.len > sig) {
            vm.gpa.free(d);
            k += 1;
            continue;
        }
        if (d.len < sig) {
            vm.gpa.free(d);
            k -= 1;
            continue;
        }
        return .{ .digits = d, .exp = k };
    }
    unreachable;
}

/// Writes the digits of a value scaled by 10^p as a fixed-point number with `p` decimals.
fn writeFixed(b: *text.Buf, d: []const u8, p: u32, alternate: bool) Err!void {
    assert(d.len > 0);
    if (d.len <= p) {
        try b.byte('0');
        if (p > 0 or alternate) try b.byte('.');
        try b.repeat('0', p - d.len);
        return b.add(d);
    }
    try b.add(d[0 .. d.len - p]);
    if (p > 0 or alternate) try b.byte('.');
    try b.add(d[d.len - p ..]);
}

/// The digits of round-half-even(ax * 10^s) for a positive finite float, as `roundScaled`
/// computes them, when the exact product fits 128 bits and the result 64: s at most 19 and
/// a binary exponent from -119 to 10. Otherwise null. The mantissa has 53 bits and 10^19 fewer than 64, so
/// the product has at most 117 bits, and a shift of 10 more stays below 128.
fn roundScaledSmall(ax: f64, s: u32, out: *[20]u8) ?[]const u8 {
    assert(ax > 0);
    if (s > 19) return null;
    const bits: u64 = @bitCast(ax);
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((1 << 52) - 1);
    const mant: u64 = if (raw_exp == 0) frac else frac | (1 << 52);
    const e: i32 = if (raw_exp == 0) -1074 else raw_exp - 1075;
    if (e > 10 or e < -119) return null;
    const prod = @as(u128, mant) * std.math.pow(u64, 10, s);
    var q: u128 = undefined;
    if (e >= 0) {
        q = prod << @intCast(e);
    } else {
        const k: u7 = @intCast(-e);
        q = prod >> k;
        const rem = prod & ((@as(u128, 1) << k) - 1);
        const half = @as(u128, 1) << (k - 1);
        if (rem > half or (rem == half and q & 1 == 1)) q += 1;
    }
    // A result past 64 bits takes the exact path, which keeps 128-bit division out.
    const digits = std.math.cast(u64, q) orelse return null;
    return out[0..std.fmt.printInt(out, digits, 10, .lower, .{})];
}

fn freeDigits(vm: *Vm, d: []u8) void {
    vm.gpa.free(d);
}

/// Formats a float for a spec kind of e, f, g, %, r or 0 (no kind). Writes no sign.
fn formatAbs(vm: *Vm, b: *text.Buf, ax: f64, kind: u8, precision: ?usize, alternate: bool) Err!void {
    const upper = kind == 'E' or kind == 'F' or kind == 'G';
    const lower = std.ascii.toLower(kind);
    if (!std.math.isFinite(ax)) {
        const nan = std.math.isNan(ax);
        try b.add(if (nan) (if (upper) "NAN" else "nan") else if (upper) "INF" else "inf");
        // CPython keeps the percent sign after nan and inf.
        if (lower == '%') try b.byte('%');
        return;
    }
    if (precision) |p| if (p > 1_000_000) return vm.raiseMsg(.ValueError, "precision too big");
    switch (lower) {
        'f', '%' => {
            const p: u32 = @intCast(precision orelse 6);
            const v = if (lower == '%') ax * 100 else ax;
            if (v == 0) {
                try b.byte('0');
                if (p > 0 or alternate) try b.byte('.');
                try b.repeat('0', p);
            } else {
                var small: [20]u8 = undefined;
                if (roundScaledSmall(v, p, &small)) |d| {
                    try writeFixed(b, d, p, alternate);
                } else {
                    const d = try roundScaled(vm, v, @intCast(p));
                    defer freeDigits(vm, d);
                    try writeFixed(b, d, p, alternate);
                }
            }
            if (lower == '%') try b.byte('%');
        },
        'e' => {
            const p: u32 = @intCast(precision orelse 6);
            const e_char: u8 = if (upper) 'E' else 'e';
            if (ax == 0) {
                try b.byte('0');
                if (p > 0 or alternate) try b.byte('.');
                try b.repeat('0', p);
                return b.print("{c}+00", .{e_char});
            }
            const r = try roundSig(vm, ax, p + 1);
            defer freeDigits(vm, r.digits);
            try b.byte(r.digits[0]);
            if (p > 0 or alternate) try b.byte('.');
            try b.add(r.digits[1..]);
            try b.print("{c}{c}{d:0>2}", .{ e_char, @as(u8, if (r.exp < 0) '-' else '+'), @abs(r.exp) });
        },
        'g', 'n', 0 => {
            if (lower == 0 and precision == null) return writeShortestAbs(b, ax);
            var p: u32 = @intCast(precision orelse 6);
            if (p == 0) p = 1;
            const e_char: u8 = if (upper) 'E' else 'e';
            const add_dot_0 = lower == 0;
            if (ax == 0) {
                if (alternate) {
                    try b.byte('0');
                    try b.byte('.');
                    try b.repeat('0', p - 1);
                    return;
                }
                return b.add(if (add_dot_0) "0.0" else "0");
            }
            const r = try roundSig(vm, ax, p);
            defer freeDigits(vm, r.digits);
            var digits: []const u8 = r.digits;
            if (!alternate) {
                var n = digits.len;
                while (n > 1 and digits[n - 1] == '0') n -= 1;
                digits = digits[0..n];
            }
            const decpt = r.exp + 1;
            if (decpt > -4 and decpt <= @as(i32, @intCast(p))) {
                try layout(b, digits, decpt, @intCast(p), add_dot_0, alternate, e_char);
                if (alternate and decpt > 0 and decpt < digits.len) {} // Digits already hold the trailing zeros.
            } else {
                try layout(b, digits, decpt, -100, false, alternate, e_char);
            }
        },
        'r' => return writeShortestAbs(b, ax),
        else => unreachable,
    }
}

fn writeShortestAbs(b: *text.Buf, ax: f64) Err!void {
    if (ax == 0) return b.add("0.0");
    var tmp: [64]u8 = undefined;
    const sh = shortest(&tmp, ax);
    try layout(b, sh.digits, sh.decpt, 16, true, false, 'e');
}

/// `format(x, spec)` for an int or float, or null when another type must handle it.
pub fn format(vm: *Vm, v: Value, spec_text: []const u8) Err!?Value {
    const spec = try text.parseSpec(vm, spec_text);
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (isFloat(vm, v)) {
        try formatFloat(vm, &b, floatOf(vm, v), spec, spec_text.len == 0);
        return try b.toStr();
    }
    if (!isInt(vm, v)) return null;
    try formatInt(vm, &b, v, spec);
    return try b.toStr();
}

pub fn formatFloat(vm: *Vm, b: *text.Buf, x: f64, spec: text.Spec, empty: bool) Err!void {
    if (empty) return writeShortest(b, x, true);
    switch (spec.kind) {
        0, 'e', 'E', 'f', 'F', 'g', 'G', '%', 'n' => {},
        else => return vm.raiseFmt(.ValueError, "Unknown format code '{c}' for object of type 'float'", .{spec.kind}),
    }
    if (spec.kind == 'n' and spec.grouping != 0) return vm.raiseFmt(.ValueError, "Cannot specify '{c}' with 'n'.", .{spec.grouping});
    var body = text.Buf.init(vm);
    defer body.deinit();
    try formatAbs(vm, &body, @abs(x), spec.kind, spec.precision, spec.alternate);
    var negative = std.math.signbit(x) and !std.math.isNan(x);
    if (negative and spec.no_neg_zero) {
        var all_zero = true;
        for (body.items()) |c| if (c >= '1' and c <= '9') {
            all_zero = false;
        };
        if (all_zero) negative = false;
    }
    try writeNumber(vm, b, spec, negative, "", body.items(), std.math.isFinite(x));
}

pub fn formatInt(vm: *Vm, b: *text.Buf, v: Value, spec: text.Spec) Err!void {
    switch (spec.kind) {
        'e', 'E', 'f', 'F', 'g', 'G', '%' => return formatFloat(vm, b, try toFloat(vm, v), spec, false),
        0, 'd', 'n', 'b', 'o', 'x', 'X', 'c' => {},
        else => return vm.raiseFmt(.ValueError, "Unknown format code '{c}' for object of type 'int'", .{spec.kind}),
    }
    if (spec.precision != null) return vm.raiseMsg(.ValueError, "Precision not allowed in integer format specifier");
    var body = text.Buf.init(vm);
    defer body.deinit();
    const negative = isNegative(vm, v);
    var prefix: []const u8 = "";
    switch (spec.kind) {
        'c' => {
            if (spec.sign != 0) return vm.raiseMsg(.ValueError, "Sign not allowed with integer format specifier 'c'");
            if (spec.alternate) return vm.raiseMsg(.ValueError, "Alternate form (#) not allowed with integer format specifier 'c'");
            const cp = toI64(vm, v) orelse -1;
            if (cp < 0 or cp > 0x10ffff) return vm.raiseMsg(.OverflowError, "%c arg not in range(0x110000)");
            try body.cp(@intCast(cp));
            return writeNumber(vm, b, spec, false, "", body.items(), false);
        },
        'b', 'o', 'x', 'X' => {
            const base: u8 = switch (spec.kind) {
                'b' => 2,
                'o' => 8,
                else => 16,
            };
            try writeBase(vm, &body, v, base);
            if (spec.kind == 'X') {
                for (body.list.items) |*c| c.* = std.ascii.toUpper(c.*);
            }
            if (spec.alternate) prefix = switch (spec.kind) {
                'b' => "0b",
                'o' => "0o",
                'x' => "0x",
                else => "0X",
            };
        },
        else => try writeDecimal(vm, &body, v),
    }
    try writeNumber(vm, b, spec, negative, prefix, body.items(), true);
}

/// Writes a number with its sign, prefix, grouping and padding.
fn writeNumber(vm: *Vm, b: *text.Buf, spec: text.Spec, negative: bool, prefix: []const u8, body: []const u8, digits_body: bool) Err!void {
    const sign: []const u8 = if (negative) "-" else switch (spec.sign) {
        '+' => "+",
        ' ' => " ",
        else => "",
    };
    var fill = spec.fill;
    var alignment = spec.alignment;
    // A `0` before the width fills with zeros unless the spec names a fill, as in Python 3.10.
    if (spec.zero and !spec.fill_set) fill = '0';
    if (spec.zero and spec.alignment == 0) alignment = '=';
    if (alignment == 0) alignment = '>';
    // Split the integer digits from the rest, for grouping.
    const by_four = spec.kind == 'b' or spec.kind == 'o' or spec.kind == 'x' or spec.kind == 'X';
    const group: usize = if (by_four) 4 else 3;
    // Hexadecimal digits include letters, which group as digits do.
    var int_end: usize = 0;
    while (int_end < body.len) : (int_end += 1) {
        const d = body[int_end];
        if (!std.ascii.isDigit(d) and !(by_four and std.ascii.isHex(d))) break;
    }
    if (!digits_body) int_end = 0;
    var grouped = text.Buf.init(vm);
    defer grouped.deinit();
    const width = spec.width orelse 0;
    if (spec.grouping != 0 and int_end > 0) {
        if (spec.grouping == ',' and group == 4) return vm.raiseFmt(.ValueError, "Cannot specify ',' with '{c}'.", .{spec.kind});
        var digits = body[0..int_end];
        var padded = text.Buf.init(vm);
        defer padded.deinit();
        if (fill == '0' and alignment == '=') {
            // Zero padding joins the grouping: pad the digits so the grouped text fills the width.
            const fixed = sign.len + prefix.len + (body.len - int_end);
            var n = digits.len;
            while (n + (n - 1) / group + fixed < width) n += 1;
            try padded.repeat('0', n - digits.len);
            try padded.add(digits);
            digits = padded.items();
        }
        var i: usize = 0;
        while (i < digits.len) : (i += 1) {
            if (i > 0 and (digits.len - i) % group == 0) try grouped.byte(spec.grouping);
            try grouped.byte(digits[i]);
        }
        try grouped.add(body[int_end..]);
    } else try grouped.add(body);
    const content_len = sign.len + prefix.len + text.countChars(grouped.items());
    const extra = if (width > content_len) width - content_len else 0;
    switch (alignment) {
        '=' => {
            try b.add(sign);
            try b.add(prefix);
            try b.repeat(fill, extra);
            try b.add(grouped.items());
        },
        '<' => {
            try b.add(sign);
            try b.add(prefix);
            try b.add(grouped.items());
            try b.repeat(fill, extra);
        },
        '^' => {
            try b.repeat(fill, extra / 2);
            try b.add(sign);
            try b.add(prefix);
            try b.add(grouped.items());
            try b.repeat(fill, extra - extra / 2);
        },
        else => {
            try b.repeat(fill, extra);
            try b.add(sign);
            try b.add(prefix);
            try b.add(grouped.items());
        },
    }
}

/// `round(x, ndigits)` for a float, rounding the exact value half to even.
pub fn roundFloat(vm: *Vm, x: f64, ndigits: i64) Err!f64 {
    if (!std.math.isFinite(x) or x == 0) return x;
    if (ndigits > 330) return x;
    if (ndigits < -330) return std.math.copysign(@as(f64, 0), x);
    const n: i32 = @intCast(ndigits);
    const d = try roundScaled(vm, @abs(x), n);
    defer freeDigits(vm, d);
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.add(d);
    try b.print("e{d}", .{-n});
    const r = std.fmt.parseFloat(f64, b.items()) catch unreachable;
    if (std.math.isInf(r)) return vm.raiseMsg(.OverflowError, "rounded value too large to represent");
    return std.math.copysign(r, x);
}

/// Parses `float(text)`. Returns null when it is malformed.
pub fn parseFloat(vm: *Vm, s0: []const u8) Err!?f64 {
    // Rounding a long text reads its digits more than once.
    try vm.chargePass(s0.len *| 8);
    const s = std.mem.trim(u8, s0, " \t\n\r\x0b\x0c");
    var i: usize = 0;
    var negative = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        negative = s[i] == '-';
        i += 1;
    }
    const rest = s[i..];
    var lower: [16]u8 = undefined;
    if (rest.len <= lower.len) {
        const l = std.ascii.lowerString(&lower, rest);
        if (std.mem.eql(u8, l, "inf") or std.mem.eql(u8, l, "infinity")) return if (negative) -std.math.inf(f64) else std.math.inf(f64);
        if (std.mem.eql(u8, l, "nan")) return if (negative) -std.math.nan(f64) else std.math.nan(f64);
    }
    // Digits with underscores only between digits, an optional fraction and exponent.
    var b = text.Buf.init(vm);
    defer b.deinit();
    var digits: u32 = 0;
    var j: usize = 0;
    var state: u8 = 0;
    while (j < rest.len) : (j += 1) {
        const c = rest[j];
        if (std.ascii.isDigit(c)) {
            try b.byte(c);
            if (state != 2) digits += 1;
            continue;
        }
        if (c == '_') {
            if (j == 0 or j + 1 >= rest.len or !std.ascii.isDigit(rest[j - 1]) or !std.ascii.isDigit(rest[j + 1])) return null;
            continue;
        }
        if (c == '.' and state == 0) {
            state = 1;
            try b.byte(c);
            continue;
        }
        if ((c == 'e' or c == 'E') and state < 2 and digits > 0) {
            state = 2;
            try b.byte('e');
            if (j + 1 < rest.len and (rest[j + 1] == '+' or rest[j + 1] == '-')) {
                j += 1;
                try b.byte(rest[j]);
            }
            if (j + 1 >= rest.len or !std.ascii.isDigit(rest[j + 1])) return null;
            continue;
        }
        return null;
    }
    if (digits == 0) return null;
    const x = std.fmt.parseFloat(f64, b.items()) catch return null;
    return if (negative) -x else x;
}

// Float arithmetic with Python's semantics.

pub fn floatMod(x: f64, y: f64) f64 {
    var m = @rem(x, y);
    if (m != 0) {
        if ((y < 0) != (m < 0)) m += y;
    } else m = std.math.copysign(@as(f64, 0), y);
    return m;
}

pub fn floatFloorDiv(x: f64, y: f64) f64 {
    const m = @rem(x, y);
    var div = (x - m) / y;
    if (m != 0 and ((y < 0) != (m < 0))) div -= 1.0;
    if (div == 0) return std.math.copysign(@as(f64, 0), x / y);
    const floordiv = @floor(div);
    if (div - floordiv > 0.5) return floordiv + 1.0;
    return floordiv;
}
