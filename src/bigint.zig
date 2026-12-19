//! BigInt values use a sign and a magnitude of little-endian `u32` limbs. Operations use
//! schoolbook multiplication, Knuth's algorithm D for division, square and multiply for powers, and
//! quadratic radix conversion. Limbs are `u32` so every product fits a `u64`, which wasm has.
//!
//! A BigInt lives in a raw bytes cell. Its header's `len` counts the bytes of the limbs in use,
//! with no high zero limb. Its `pad` byte marks negative values. Zero has no limbs or sign.
//! A magnitude of 2^`max_bits` or more throws "BigInt is too large".
//!
//! The functions over limb slices take every buffer from their caller and allocate nothing. A
//! VM operation allocates its result and scratch cells first, then computes, so a collection
//! that an allocation requests reruns the instruction before it changes anything.

const std = @import("std");
const assert = std.debug.assert;

/// The largest magnitude in bits.
pub const max_bits: u64 = (1 << 20) - 1;
/// The limbs of the largest magnitude.
pub const max_limbs: u32 = @intCast((max_bits + 31) / 32);

/// The number of limbs below the highest nonzero one, plus one: the trimmed length.
pub fn trimmed(m: []const u32) u32 {
    var n: u32 = @intCast(m.len);
    while (n > 0 and m[n - 1] == 0) n -= 1;
    assert(n <= m.len);
    return n;
}

/// The bit length of a trimmed magnitude.
pub fn bitLen(m: []const u32) u64 {
    if (m.len == 0) return 0;
    assert(m[m.len - 1] != 0);
    return @as(u64, m.len - 1) * 32 + (32 - @clz(m[m.len - 1]));
}

/// Compares two trimmed magnitudes.
pub fn cmpMag(a: []const u32, b: []const u32) std.math.Order {
    if (a.len != 0) assert(a[a.len - 1] != 0);
    if (b.len != 0) assert(b[b.len - 1] != 0);
    if (a.len != b.len) return std.math.order(a.len, b.len);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return .eq;
}

/// `out = a + b`. `out` holds at least `max(a.len, b.len) + 1` limbs and may alias neither.
pub fn addMag(out: []u32, a: []const u32, b: []const u32) u32 {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    assert(out.len > long.len);
    var carry: u64 = 0;
    for (long, 0..) |x, i| {
        const y: u64 = if (i < short.len) short[i] else 0;
        const s = @as(u64, x) + y + carry;
        out[i] = @truncate(s);
        carry = s >> 32;
    }
    out[long.len] = @intCast(carry);
    return trimmed(out[0 .. long.len + 1]);
}

/// `out = a - b` for `a >= b`. `out` holds at least `a.len` limbs and may alias `a`.
pub fn subMag(out: []u32, a: []const u32, b: []const u32) u32 {
    assert(cmpMag(a, b) != .lt);
    assert(out.len >= a.len);
    var borrow: u64 = 0;
    for (a, 0..) |x, i| {
        const y: u64 = if (i < b.len) b[i] else 0;
        const d = @as(u64, x) -% y -% borrow;
        out[i] = @truncate(d);
        borrow = (d >> 32) & 1;
    }
    assert(borrow == 0);
    return trimmed(out[0..a.len]);
}

/// `out = a * b`. `out` holds `a.len + b.len` limbs and may alias neither.
pub fn mulMag(out: []u32, a: []const u32, b: []const u32) u32 {
    assert(out.len >= a.len + b.len);
    @memset(out[0 .. a.len + b.len], 0);
    for (a, 0..) |x, i| {
        if (x == 0) continue;
        var carry: u64 = 0;
        for (b, 0..) |y, j| {
            const t = @as(u64, x) * y + out[i + j] + carry;
            out[i + j] = @truncate(t);
            carry = t >> 32;
        }
        out[i + b.len] = @intCast(carry);
    }
    return trimmed(out[0 .. a.len + b.len]);
}

/// `q = a / d` and returns `a % d` for one nonzero limb `d`. `q` holds `a.len` limbs and may
/// alias `a`.
pub fn divSmall(q: []u32, a: []const u32, d: u32) u32 {
    assert(d != 0);
    assert(q.len >= a.len);
    var rem: u64 = 0;
    var i = a.len;
    while (i > 0) {
        i -= 1;
        const cur = (rem << 32) | a[i];
        q[i] = @intCast(cur / d);
        rem = cur % d;
    }
    return @intCast(rem);
}

/// Knuth's algorithm D, as Hacker's Delight's `divmnu` lays it out: `q = a / b` and
/// `r = a % b` for trimmed `a >= b` with `b.len >= 2`. `q` holds `a.len - b.len + 1` limbs,
/// `r` holds `b.len`, `un` holds `a.len + 1`, and `vn` holds `b.len`. None may alias.
pub fn divMag(q: []u32, r: []u32, a: []const u32, b: []const u32, un: []u32, vn: []u32) void {
    const m = a.len;
    const n = b.len;
    assert(n >= 2);
    assert(m >= n);
    assert(q.len >= m - n + 1);
    assert(r.len >= n);
    assert(un.len >= m + 1);
    assert(vn.len >= n);
    const s: u5 = @intCast(@clz(b[n - 1]));
    shlInto(vn[0..n], b, s);
    un[m] = if (s == 0) 0 else a[m - 1] >> @intCast(@as(u6, 32) - s);
    shlInto(un[0..m], a, s);
    const base: u64 = 1 << 32;
    var j = m - n + 1;
    while (j > 0) {
        j -= 1;
        const num = (@as(u64, un[j + n]) << 32) | un[j + n - 1];
        var qhat = num / vn[n - 1];
        var rhat = num % vn[n - 1];
        while (qhat >= base or qhat * vn[n - 2] > ((rhat << 32) | un[j + n - 2])) {
            qhat -= 1;
            rhat += vn[n - 1];
            if (rhat >= base) break;
        }
        var k: i64 = 0;
        for (0..n) |i| {
            const p = qhat * vn[i];
            const t = @as(i64, un[i + j]) - k - @as(i64, @intCast(p & 0xFFFF_FFFF));
            un[i + j] = @truncate(@as(u64, @bitCast(t)));
            k = @as(i64, @intCast(p >> 32)) - (t >> 32);
        }
        const t = @as(i64, un[j + n]) - k;
        un[j + n] = @truncate(@as(u64, @bitCast(t)));
        q[j] = @intCast(qhat & 0xFFFF_FFFF);
        if (t < 0) {
            q[j] -%= 1;
            var c: u64 = 0;
            for (0..n) |i| {
                const sum = @as(u64, un[i + j]) + vn[i] + c;
                un[i + j] = @truncate(sum);
                c = sum >> 32;
            }
            un[j + n] = @truncate(@as(u64, un[j + n]) + c);
        }
    }
    for (0..n) |i| {
        const hi: u32 = if (s == 0) 0 else un[i + 1] << @intCast(@as(u6, 32) - s);
        r[i] = (un[i] >> s) | hi;
    }
}

/// `out = m << s` for `s < 32`, dropping the bits shifted past `out`. `out.len == m.len`.
fn shlInto(out: []u32, m: []const u32, s: u5) void {
    assert(out.len == m.len);
    var i = m.len;
    while (i > 0) {
        i -= 1;
        const lo: u32 = if (s == 0 or i == 0) 0 else m[i - 1] >> @intCast(@as(u6, 32) - s);
        out[i] = (m[i] << s) | lo;
    }
}

/// `out = m << bits`. `out` holds `m.len + bits / 32 + 1` limbs and may not alias `m`.
pub fn shlMag(out: []u32, m: []const u32, bits: u64) u32 {
    const whole: usize = @intCast(bits / 32);
    const s: u5 = @intCast(bits % 32);
    assert(out.len >= m.len + whole + 1);
    @memset(out[0..whole], 0);
    out[whole + m.len] = if (s == 0 or m.len == 0) 0 else m[m.len - 1] >> @intCast(@as(u6, 32) - s);
    shlInto(out[whole .. whole + m.len], m, s);
    return trimmed(out[0 .. whole + m.len + 1]);
}

/// `out = m >> bits` and returns whether any bit shifted out was set. `out` holds `m.len`
/// limbs and may alias `m`.
pub fn shrMag(out: []u32, m: []const u32, bits: u64) struct { len: u32, lost: bool } {
    assert(out.len >= m.len);
    if (bits >= @as(u64, m.len) * 32) return .{ .len = 0, .lost = trimmed(m) > 0 };
    const whole: usize = @intCast(bits / 32);
    const s: u5 = @intCast(bits % 32);
    var lost = false;
    for (m[0..whole]) |x| lost = lost or x != 0;
    if (s != 0) lost = lost or (m[whole] & ((@as(u32, 1) << s) - 1)) != 0;
    const n = m.len - whole;
    for (0..n) |i| {
        const hi: u32 = if (s == 0 or whole + i + 1 >= m.len)
            0
        else
            m[whole + i + 1] << @intCast(@as(u6, 32) - s);
        out[i] = (m[whole + i] >> s) | hi;
    }
    return .{ .len = trimmed(out[0..n]), .lost = lost };
}

/// Adds one to a magnitude in place, which holds a spare high limb.
pub fn incMag(m: []u32, len: u32) u32 {
    assert(m.len > len);
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        m[i] +%= 1;
        if (m[i] != 0) return len;
    }
    m[len] = 1;
    return len + 1;
}

/// Limb `i` of `mag` as an infinite two's complement word, negated when `neg`. `borrow` carries
/// the subtraction of one across limbs, starting true for a negative value.
fn twos(mag: []const u32, neg: bool, i: usize, borrow: *bool) u32 {
    const x: u32 = if (i < mag.len) mag[i] else 0;
    if (!neg) return x;
    const d = if (borrow.*) x -% 1 else x;
    borrow.* = borrow.* and x == 0;
    return ~d;
}

pub const BitOp = enum { band, bor, bxor };

/// `out = a op b` over two's complement, as ECMA-262's BigInt::bitwiseOp defines it, and
/// returns the length and sign. `out` holds `max(a.len, b.len) + 1` limbs.
pub fn bitwise(
    out: []u32,
    op: BitOp,
    a: []const u32,
    a_neg: bool,
    b: []const u32,
    b_neg: bool,
) struct { len: u32, neg: bool } {
    const n = @max(a.len, b.len) + 1;
    assert(out.len >= n);
    var ba = a_neg;
    var bb = b_neg;
    for (0..n) |i| {
        const x = twos(a, a_neg, i, &ba);
        const y = twos(b, b_neg, i, &bb);
        out[i] = switch (op) {
            .band => x & y,
            .bor => x | y,
            .bxor => x ^ y,
        };
    }
    const neg = switch (op) {
        .band => a_neg and b_neg,
        .bor => a_neg or b_neg,
        .bxor => a_neg != b_neg,
    };
    if (!neg) return .{ .len = trimmed(out[0..n]), .neg = false };
    // The magnitude of a negative result is the two's complement of its words.
    var carry: u64 = 1;
    for (out[0..n]) |*w| {
        const s = @as(u64, ~w.*) + carry;
        w.* = @truncate(s);
        carry = s >> 32;
    }
    return .{ .len = trimmed(out[0..n]), .neg = true };
}

/// The low `bits` bits of `mag`, negated in two's complement when `neg`, into `out`, which
/// holds `ceil(bits / 32)` limbs. This is BigInt.asUintN.
pub fn lowBits(out: []u32, mag: []const u32, neg: bool, bits: u64) u32 {
    const n: usize = @intCast((bits + 31) / 32);
    assert(out.len >= n);
    var borrow = neg;
    for (0..n) |i| out[i] = twos(mag, neg, i, &borrow);
    const s: u5 = @intCast(bits % 32);
    if (n > 0 and s != 0) out[n - 1] &= (@as(u32, 1) << s) - 1;
    return trimmed(out[0..n]);
}

/// The value of a trimmed magnitude as the nearest double, ties to even, as ECMA-262's
/// Number(bigint) rounds.
pub fn toF64(mag: []const u32) f64 {
    const len = bitLen(mag);
    if (len == 0) return 0;
    if (len > 1024) return std.math.inf(f64);
    // The top 64 bits, and whether any bit below them is set.
    const low: u64 = if (len > 64) len - 64 else 0;
    var top: u64 = 0;
    var sticky = false;
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        const bit = (mag[@intCast(i / 32)] >> @intCast(i % 32)) & 1;
        if (i < low) {
            sticky = sticky or bit != 0;
        } else top |= @as(u64, bit) << @intCast(i - low);
    }
    const width: u64 = len - low;
    if (width <= 53) return std.math.ldexp(@as(f64, @floatFromInt(top)), @intCast(low));
    // Keep 53 bits, and round on the bits below them and the sticky bit.
    const drop: u6 = @intCast(width - 53);
    var mant = top >> drop;
    const rest = top & ((@as(u64, 1) << drop) - 1);
    const half = @as(u64, 1) << (drop - 1);
    if (rest > half or (rest == half and (sticky or mant & 1 == 1))) mant += 1;
    const e: i32 = @intCast(low + drop);
    const r = std.math.ldexp(@as(f64, @floatFromInt(mant)), e);
    assert(!std.math.isNan(r));
    return r;
}

/// The magnitude of an integral double into `out`, which holds 33 limbs, and its length.
pub fn fromF64(out: []u32, x: f64) u32 {
    assert(out.len >= 33);
    assert(x == @trunc(x));
    assert(!std.math.isInf(x));
    const a = @abs(x);
    if (a < 1) return 0;
    const bits: u64 = @bitCast(a);
    const exp: i32 = @intCast((bits >> 52) & 0x7FF);
    const mant: u64 = (bits & ((@as(u64, 1) << 52) - 1)) | (@as(u64, 1) << 52);
    const sh = exp - 1075;
    @memset(out[0..33], 0);
    if (sh < 0) {
        const v = mant >> @intCast(-sh);
        out[0] = @truncate(v);
        out[1] = @truncate(v >> 32);
        return trimmed(out[0..2]);
    }
    const m = [2]u32{ @truncate(mant), @truncate(mant >> 32) };
    return shlMag(out, m[0..trimmed(&m)], @intCast(sh));
}

/// The digit characters of radixes up to 36.
const digit_chars = "0123456789abcdefghijklmnopqrstuvwxyz";

/// The most digits a magnitude of `bits` bits writes in `radix`, as an upper bound.
pub fn maxDigits(bits: u64, radix: u8) u64 {
    assert(radix >= 2);
    assert(radix <= 36);
    // Rounding the bits per digit down makes the digit count an upper bound.
    const per: u64 = std.math.log2_int(u8, radix);
    return bits / per + 1;
}

/// Writes the digits of `work`, a copy of a trimmed magnitude that this destroys, in `radix`,
/// at the end of `buf`, and returns them. Zero writes "0".
pub fn toDigits(buf: []u8, work: []u32, radix: u8) []u8 {
    assert(radix >= 2);
    assert(radix <= 36);
    var len = trimmed(work);
    var at = buf.len;
    if (len == 0) {
        at -= 1;
        buf[at] = '0';
        return buf[at..];
    }
    // A power of two reads its digits straight from the bits.
    if (std.math.isPowerOfTwo(radix)) {
        const w: u6 = std.math.log2_int(u8, radix);
        const total = bitLen(work[0..len]);
        var bit: u64 = 0;
        while (bit < total) : (bit += w) {
            var d: u32 = 0;
            var k: u6 = 0;
            while (k < w) : (k += 1) {
                const i = bit + k;
                if (i < total)
                    d |= ((work[@intCast(i / 32)] >> @intCast(i % 32)) & 1) << @intCast(k);
            }
            at -= 1;
            buf[at] = digit_chars[d];
        }
        return buf[at..];
    }
    // Radix 10 divides by a constant, which compiles to a multiplication.
    if (radix == 10) return decimalDigits(buf, work[0..len]);
    // Divide by the largest power of `radix` that fits a limb, and write each remainder's
    // digits, padded with zeros below the top chunk.
    var chunk: u32 = radix;
    var per: u32 = 1;
    while (@as(u64, chunk) * radix <= std.math.maxInt(u32)) {
        chunk *= radix;
        per += 1;
    }
    while (len > 0) {
        var rem = divSmall(work[0..len], work[0..len], chunk);
        len = trimmed(work[0..len]);
        var k: u32 = 0;
        while (k < per and (len > 0 or rem > 0)) : (k += 1) {
            at -= 1;
            buf[at] = digit_chars[rem % radix];
            rem /= radix;
        }
    }
    assert(at < buf.len);
    return buf[at..];
}

/// `toDigits` for radix 10, dividing by 10^9 per pass.
fn decimalDigits(buf: []u8, work: []u32) []u8 {
    var len: u32 = @intCast(work.len);
    var at = buf.len;
    assert(len > 0);
    while (len > 0) {
        var rem: u64 = 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            const cur = (rem << 32) | work[i];
            work[i] = @intCast(cur / 1_000_000_000);
            rem = cur % 1_000_000_000;
        }
        len = trimmed(work[0..len]);
        var r: u32 = @intCast(rem);
        var k: u32 = 0;
        while (k < 9 and (len > 0 or r > 0)) : (k += 1) {
            at -= 1;
            buf[at] = @intCast('0' + r % 10);
            r /= 10;
        }
    }
    assert(at < buf.len);
    return buf[at..];
}

/// The value of a digit in radixes up to 36, or null.
fn digitValue(ch: u16) ?u8 {
    if (ch >= '0' and ch <= '9') return @intCast(ch - '0');
    if (ch >= 'a' and ch <= 'z') return @intCast(ch - 'a' + 10);
    if (ch >= 'A' and ch <= 'Z') return @intCast(ch - 'A' + 10);
    return null;
}

/// Accumulates the digits `text` in `radix` into `out`, which holds `limbsFor(text.len,
/// radix)` limbs, and returns the length, or null when a character is not a digit.
pub fn fromDigits(out: []u32, text: []const u16, radix: u8) ?u32 {
    var len: u32 = 0;
    for (text) |ch| {
        const d = digitValue(ch) orelse return null;
        if (d >= radix) return null;
        var carry: u64 = d;
        for (out[0..len]) |*w| {
            const t = @as(u64, w.*) * radix + carry;
            w.* = @truncate(t);
            carry = t >> 32;
        }
        if (carry != 0) {
            assert(len < out.len);
            out[len] = @intCast(carry);
            len += 1;
        }
    }
    return len;
}

/// The limbs that `digits` digits in `radix` need, as an upper bound.
pub fn limbsFor(count: usize, radix: u8) u32 {
    const per: u64 = std.math.log2_int_ceil(u8, radix);
    return @intCast((@as(u64, count) * per) / 32 + 2);
}

const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const bc = @import("bytecode.zig");
const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

/// The limbs of BigInt `v`, in use.
pub fn limbs(vm: *Vm, v: Value) []u32 {
    assert(v.isBigInt());
    const at = v.payload();
    const n = vm.heap.header(at).len / 4;
    return vm.heap.rawMut(u32, at)[0..n];
}

pub fn isNeg(vm: *Vm, v: Value) bool {
    assert(v.isBigInt());
    return vm.heap.header(v.payload()).pad == 1;
}

pub fn isZero(vm: *Vm, v: Value) bool {
    return limbs(vm, v).len == 0;
}

fn tooLarge(vm: *Vm) Error {
    return vm.throwError(vm.realm.range_error, "BigInt is too large to allocate");
}

/// A cell with room for `n` limbs, zeroed. Its value is set by `seal`.
fn cell(vm: *Vm, n: u64) Error!u32 {
    if (n > 2 * @as(u64, max_limbs) + 4) return tooLarge(vm);
    return vm.heap.rawCell(.bytes, @intCast(@max(n, 1) * 4));
}

fn room(vm: *Vm, at: u32) []u32 {
    return vm.heap.rawMut(u32, at);
}

/// Makes cell `at` the BigInt of its first `len` limbs, negative when `neg` and nonzero.
fn seal(vm: *Vm, at: u32, len: u32, neg: bool) Error!Value {
    const m = room(vm, at);
    assert(len <= m.len);
    const n = trimmed(m[0..len]);
    if (bitLen(m[0..n]) > max_bits) return tooLarge(vm);
    const h = vm.heap.headerMut(at);
    h.len = n * 4;
    h.pad = @intFromBool(neg and n > 0);
    return Value.bigint(at);
}

/// Charges `cost` units of fuel for an operation that cannot stop midway, from the overdraft
/// past a slice's fuel as a regular expression match does. The caller charges after its last
/// allocation, so a collection's retry never charges twice.
pub fn charge(vm: *Vm, cost: u64) Error!void {
    const allowed = vm.fuel +| vm.fuel_overdraft;
    if (cost > allowed) {
        vm.fuel = 0;
        vm.fuel_overdraft = 0;
        return vm.throwError(vm.realm.range_error, "the cell ran past its step budget");
    }
    const from_overdraft = cost -| vm.fuel;
    vm.fuel -|= cost;
    vm.fuel_overdraft -|= from_overdraft;
    vm.fuel_charged +|= cost;
    assert(vm.fuel_overdraft <= allowed);
}

/// The BigInt of a magnitude and a sign, copied from `mag`, which may lie in the heap.
pub fn fromMag(vm: *Vm, mag: []const u32, neg: bool) Error!Value {
    const n = mag.len;
    const at = try cell(vm, n);
    // An allocation moves no cell, so `mag` still holds its limbs.
    @memcpy(room(vm, at)[0..n], mag);
    return seal(vm, at, @intCast(n), neg);
}

pub fn fromInt(vm: *Vm, x: i64) Error!Value {
    const a: u64 = @abs(x);
    const m = [2]u32{ @truncate(a), @truncate(a >> 32) };
    return fromMag(vm, m[0..trimmed(&m)], x < 0);
}

/// NumberToBigInt: an integral double's BigInt.
pub fn fromNumber(vm: *Vm, x: f64) Error!Value {
    if (std.math.isNan(x) or std.math.isInf(x)) {
        return vm.throwError(vm.realm.range_error, "cannot convert NaN or Infinity to BigInt");
    }
    if (x != @trunc(x))
        return vm.throwError(vm.realm.range_error, "cannot convert to BigInt: not an integer");
    const at = try cell(vm, 33);
    const n = fromF64(room(vm, at), x);
    return seal(vm, at, n, x < 0);
}

pub fn toNumber(vm: *Vm, v: Value) f64 {
    const x = toF64(limbs(vm, v));
    return if (isNeg(vm, v)) -x else x;
}

/// StringToBigInt over code units: whitespace around an optional sign and decimal digits, or a
/// `0x`, `0o`, or `0b` prefix and its digits. Empty text is 0n. Returns null for any other text.
pub fn parse(vm: *Vm, units: []const u16) Error!?Value {
    var lo: usize = 0;
    var hi: usize = units.len;
    while (lo < hi and isSpace(units[lo])) lo += 1;
    while (hi > lo and isSpace(units[hi - 1])) hi -= 1;
    var text = units[lo..hi];
    if (text.len == 0) return try fromInt(vm, 0);
    var radix: u8 = 10;
    var neg = false;
    if (text.len > 2 and text[0] == '0' and (text[1] | 0x20) == 'x') {
        radix = 16;
        text = text[2..];
    } else if (text.len > 2 and text[0] == '0' and (text[1] | 0x20) == 'o') {
        radix = 8;
        text = text[2..];
    } else if (text.len > 2 and text[0] == '0' and (text[1] | 0x20) == 'b') {
        radix = 2;
        text = text[2..];
    } else if (text[0] == '+' or text[0] == '-') {
        neg = text[0] == '-';
        text = text[1..];
    }
    if (text.len == 0) return null;
    return digits(vm, text, radix, neg);
}

/// The BigInt of digits in `radix`, or null when one is not a digit.
pub fn digits(vm: *Vm, text: []const u16, radix: u8, neg: bool) Error!?Value {
    const n = limbsFor(text.len, radix);
    if (n > max_limbs + 2) {
        for (text) |ch| if ((digitValue(ch) orelse return null) >= radix) return null;
        return tooLarge(vm);
    }
    const at = try cell(vm, n);
    try charge(vm, text.len * n / 64 + 1);
    const len = fromDigits(room(vm, at)[0..n], text, radix) orelse return null;
    return try seal(vm, at, len, neg);
}

fn isSpace(u: u16) bool {
    return switch (u) {
        0x09,
        0x0A,
        0x0B,
        0x0C,
        0x0D,
        0x20,
        0xA0,
        0x1680,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        0xFEFF,
        => true,
        0x2000...0x200A => true,
        else => false,
    };
}

/// The digits of `v` in `radix` as a string, with a leading `-` when negative.
pub fn toString(vm: *Vm, v: Value, radix: u8) Error!u32 {
    const n = limbs(vm, v).len;
    const most: u32 = @intCast(maxDigits(bitLen(limbs(vm, v)), radix) + 1);
    const work = try cell(vm, n);
    const buf = try vm.heap.rawCell(.bytes, most);
    const w = room(vm, work)[0..n];
    @memcpy(w, limbs(vm, v));
    const bytes = vm.heap.rawMut(u8, buf)[0..most];
    const text = toDigits(bytes, w, radix);
    const neg = isNeg(vm, v);
    const start = @intFromPtr(text.ptr) - @intFromPtr(bytes.ptr);
    if (neg) bytes[start - 1] = '-';
    const out = bytes[start - @intFromBool(neg) ..];
    // An allocation moves no cell, so `out` still holds the digits. The charge follows the
    // last allocation, so a collection's retry charges once.
    const s = try vm.heap.latin1(out);
    try charge(vm, n * n / 256 + 1);
    return s;
}

pub fn eql(vm: *Vm, a: Value, b: Value) bool {
    if (isNeg(vm, a) != isNeg(vm, b)) return false;
    return std.mem.eql(u32, limbs(vm, a), limbs(vm, b));
}

pub fn order(vm: *Vm, a: Value, b: Value) std.math.Order {
    const na = isNeg(vm, a);
    const nb = isNeg(vm, b);
    if (na != nb) return if (na) .lt else .gt;
    const o = cmpMag(limbs(vm, a), limbs(vm, b));
    return if (na) o.invert() else o;
}

/// Compares BigInt `a` with number `x`, exactly, or null when `x` is NaN.
pub fn orderNumber(vm: *Vm, a: Value, x: f64) ?std.math.Order {
    if (std.math.isNan(x)) return null;
    if (std.math.isInf(x)) return if (x > 0) .lt else .gt;
    const na = isNeg(vm, a);
    if (isZero(vm, a)) return std.math.order(@as(f64, 0), x);
    if (na and x >= 0) return .lt;
    if (!na and x <= 0) return .gt;
    // Compare magnitudes: the integer part of |x| exactly, then any fraction.
    const ax = @abs(x);
    const whole = @floor(ax);
    var buf: [33]u32 = undefined;
    const n = fromF64(&buf, whole);
    var o = cmpMag(limbs(vm, a), buf[0..n]);
    if (o == .eq and ax != whole) o = .lt;
    return if (na) o.invert() else o;
}

/// A hash of `v` by its value, for Map and Set keys.
pub fn hash(vm: *Vm, v: Value) u64 {
    var h: u64 = if (isNeg(vm, v)) 0x5bd1e995 else 0x27d4eb2f;
    for (limbs(vm, v)) |w| h = (h ^ w) *% 0x100000001b3;
    return h;
}

/// `-v`.
pub fn negate(vm: *Vm, v: Value) Error!Value {
    const n = limbs(vm, v).len;
    const at = try cell(vm, n);
    @memcpy(room(vm, at)[0..n], limbs(vm, v));
    return seal(vm, at, @intCast(n), !isNeg(vm, v));
}

/// `v + delta` for a delta of 1 or -1, as `++` and `--` step.
pub fn step(vm: *Vm, v: Value, delta: i8) Error!Value {
    const one = [1]u32{1};
    return addSigned(vm, v, &one, delta < 0);
}

/// `~v`, which is `-v - 1`.
pub fn bitNot(vm: *Vm, v: Value) Error!Value {
    const one = [1]u32{1};
    const n = limbs(vm, v).len;
    const at = try cell(vm, n + 1);
    const out = room(vm, at);
    const m = limbs(vm, v);
    // -v - 1: a nonnegative v gives -(v + 1), and a negative v gives |v| - 1.
    if (!isNeg(vm, v)) return seal(vm, at, addMag(out, m, &one), true);
    return seal(vm, at, subMag(out, m, &one), false);
}

/// `a + b` where `b` is a magnitude and its sign, which may lie outside the heap.
fn addSigned(vm: *Vm, a: Value, b: []const u32, b_neg: bool) Error!Value {
    const n = @max(limbs(vm, a).len, b.len) + 1;
    const at = try cell(vm, n);
    try charge(vm, n / 64 + 1);
    const out = room(vm, at);
    const m = limbs(vm, a);
    const a_neg = isNeg(vm, a);
    if (a_neg == b_neg) return seal(vm, at, addMag(out, m, b), a_neg);
    if (cmpMag(m, b) != .lt) return seal(vm, at, subMag(out, m, b), a_neg);
    return seal(vm, at, subMag(out, b, m), b_neg);
}

/// The BigInt operators of ECMA-262 6.1.6.2 on two BigInts.
pub fn binary(vm: *Vm, o: bc.Op, a: Value, b: Value) Error!Value {
    assert(a.isBigInt());
    assert(b.isBigInt());
    return switch (o) {
        .add => addSigned(vm, a, limbs(vm, b), isNeg(vm, b)),
        .sub => addSigned(vm, a, limbs(vm, b), !isNeg(vm, b)),
        .mul => multiply(vm, a, b),
        .div, .mod => divide(vm, a, b, o == .mod),
        .pow => power(vm, a, b),
        .band, .bor, .bxor => bitwiseOp(vm, o, a, b),
        .shl, .sar => shift(vm, a, b, o == .sar),
        .shr => vm.throwType("BigInt operands are forbidden for >>>", .{}),
        else => unreachable,
    };
}

fn multiply(vm: *Vm, a: Value, b: Value) Error!Value {
    const na = limbs(vm, a).len;
    const nb = limbs(vm, b).len;
    if (na == 0 or nb == 0) return fromInt(vm, 0);
    if (bitLen(limbs(vm, a)) + bitLen(limbs(vm, b)) > max_bits + 1) return tooLarge(vm);
    const at = try cell(vm, na + nb);
    try charge(vm, na * nb / 256 + 1);
    const len = mulMag(room(vm, at), limbs(vm, a), limbs(vm, b));
    return seal(vm, at, len, isNeg(vm, a) != isNeg(vm, b));
}

fn divide(vm: *Vm, a: Value, b: Value, want_rem: bool) Error!Value {
    if (isZero(vm, b)) return vm.throwError(vm.realm.range_error, "BigInt division by zero");
    const m = limbs(vm, a).len;
    const n = limbs(vm, b).len;
    if (cmpMag(limbs(vm, a), limbs(vm, b)) == .lt) {
        if (want_rem) return a;
        return fromInt(vm, 0);
    }
    const neg = if (want_rem) isNeg(vm, a) else isNeg(vm, a) != isNeg(vm, b);
    if (n == 1) {
        const q = try cell(vm, m);
        const r = try cell(vm, 1);
        try charge(vm, m / 64 + 1);
        room(vm, r)[0] = divSmall(room(vm, q)[0..m], limbs(vm, a), limbs(vm, b)[0]);
        if (want_rem) return seal(vm, r, 1, neg);
        return seal(vm, q, @intCast(m), neg);
    }
    const q = try cell(vm, m - n + 1);
    const r = try cell(vm, n);
    const un = try cell(vm, m + 1);
    const vn = try cell(vm, n);
    try charge(vm, (m - n + 1) * n / 256 + 1);
    divMag(room(vm, q), room(vm, r), limbs(vm, a), limbs(vm, b), room(vm, un), room(vm, vn));
    if (want_rem) return seal(vm, r, @intCast(n), neg);
    return seal(vm, q, @intCast(m - n + 1), neg);
}

fn power(vm: *Vm, a: Value, b: Value) Error!Value {
    if (isNeg(vm, b)) return vm.throwError(vm.realm.range_error, "BigInt negative exponent");
    const eb = limbs(vm, b);
    if (eb.len == 0) return fromInt(vm, 1);
    const base = limbs(vm, a);
    if (base.len == 0) return fromInt(vm, 0);
    const odd = eb[0] & 1 == 1;
    if (base.len == 1 and base[0] == 1) return fromInt(vm, if (isNeg(vm, a) and odd) -1 else 1);
    if (eb.len > 1 or eb[0] > max_bits)
        return vm.throwError(vm.realm.range_error, "BigInt is too large");
    const e: u64 = eb[0];
    const blen = bitLen(base);
    if ((blen - 1) * e >= max_bits) return tooLarge(vm);
    // A product needs the limbs of both factors before trimming. Each partial power stays
    // below the limit, which the loop checks, so twice the largest magnitude bounds it.
    const cap: u32 = @intCast(@min(2 * ((blen * e) / 32 + 2), 2 * @as(u64, max_limbs) + 2));
    const acc = try cell(vm, cap);
    const tmp = try cell(vm, cap);
    try charge(vm, @as(u64, cap) * cap / 1024 + 1);
    var x = room(vm, acc)[0..cap];
    var y = room(vm, tmp)[0..cap];
    x[0] = 1;
    var len: u32 = 1;
    const b2 = limbs(vm, a);
    var bit: u6 = @intCast(63 - @clz(e));
    while (true) : (bit -= 1) {
        len = mulMag(y, x[0..len], x[0..len]);
        std.mem.swap([]u32, &x, &y);
        if (bitLen(x[0..len]) > max_bits) return tooLarge(vm);
        if ((e >> bit) & 1 == 1) {
            len = mulMag(y, x[0..len], b2);
            std.mem.swap([]u32, &x, &y);
            if (bitLen(x[0..len]) > max_bits) return tooLarge(vm);
        }
        if (bit == 0) break;
    }
    const at = if (x.ptr == room(vm, acc).ptr) acc else tmp;
    return seal(vm, at, len, isNeg(vm, a) and odd);
}

fn bitwiseOp(vm: *Vm, o: bc.Op, a: Value, b: Value) Error!Value {
    const n = @max(limbs(vm, a).len, limbs(vm, b).len) + 1;
    const at = try cell(vm, n);
    try charge(vm, n / 64 + 1);
    const op: BitOp = switch (o) {
        .band => .band,
        .bor => .bor,
        else => .bxor,
    };
    const r = bitwise(room(vm, at), op, limbs(vm, a), isNeg(vm, a), limbs(vm, b), isNeg(vm, b));
    return seal(vm, at, r.len, r.neg);
}

/// `a << b`, or `a >> b` when `right`, where a negative count shifts the other way and a right
/// shift of a negative value rounds toward negative infinity.
fn shift(vm: *Vm, a: Value, b: Value, right: bool) Error!Value {
    const count = limbs(vm, b);
    const toward_right = right != isNeg(vm, b);
    if (isZero(vm, a)) return a;
    if (!toward_right) {
        if (count.len > 1) return tooLarge(vm);
        const s: u64 = if (count.len == 0) 0 else count[0];
        if (bitLen(limbs(vm, a)) + s > max_bits) return tooLarge(vm);
        const n = limbs(vm, a).len + s / 32 + 1;
        const at = try cell(vm, n);
        try charge(vm, n / 64 + 1);
        return seal(vm, at, shlMag(room(vm, at), limbs(vm, a), s), isNeg(vm, a));
    }
    const m = limbs(vm, a).len;
    const s: u64 = switch (count.len) {
        0 => 0,
        1 => count[0],
        2 => (@as(u64, count[1]) << 32) | count[0],
        else => std.math.maxInt(u64),
    };
    const at = try cell(vm, m + 1);
    try charge(vm, m / 64 + 1);
    const r = shrMag(room(vm, at), limbs(vm, a), s);
    const neg = isNeg(vm, a);
    // Flooring a negative value adds one to the magnitude when a set bit fell off.
    const len = if (neg and r.lost) incMag(room(vm, at), r.len) else r.len;
    if (neg and len == 0) return fromInt(vm, -1);
    return seal(vm, at, len, neg);
}

/// BigInt.asUintN and BigInt.asIntN for `n` bits, at most 2^53 - 1.
pub fn asBits(vm: *Vm, v: Value, n: u64, signed: bool) Error!Value {
    if (n == 0) return fromInt(vm, 0);
    const m = limbs(vm, v);
    // A nonnegative value with fewer bits than `n` keeps them all, and so does asIntN's.
    if (!isNeg(vm, v) and bitLen(m) < n) return v;
    if (!isNeg(vm, v) and !signed and bitLen(m) == n) return v;
    if (n > max_bits + 1) {
        if (signed) return v;
        return tooLarge(vm);
    }
    const len_limbs: u32 = @intCast((n + 31) / 32);
    const at = try cell(vm, len_limbs + 1);
    try charge(vm, len_limbs / 64 + 1);
    const out = room(vm, at);
    var len = lowBits(out, limbs(vm, v), isNeg(vm, v), n);
    // In asIntN, a set bit `n - 1` makes the value negative, `low - 2^n`.
    const top_set = len > 0 and bitLen(out[0..len]) == n;
    if (!signed or !top_set) return seal(vm, at, len, false);
    // 2^n - low in place: the two's complement of the low `n` bits.
    var borrow: u64 = 0;
    for (0..len_limbs) |i| {
        const x: u64 = if (i < len) out[i] else 0;
        const d = 0 -% x -% borrow;
        out[i] = @truncate(d);
        borrow = (d >> 32) & 1;
    }
    const s: u5 = @intCast(n % 32);
    if (s != 0) out[len_limbs - 1] &= (@as(u32, 1) << s) - 1;
    len = trimmed(out[0..len_limbs]);
    return seal(vm, at, len, true);
}

const builtins = @import("builtins.zig");
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "BigInt", .len = 1, .f = ctor },
    .{ .path = "BigInt.asIntN", .len = 2, .f = asIntN },
    .{ .path = "BigInt.asUintN", .len = 2, .f = asUintN },
    .{ .path = "BigInt.prototype.toString", .len = 0, .f = toStringFn },
    .{ .path = "BigInt.prototype.toLocaleString", .len = 0, .f = toLocaleStringFn },
    .{ .path = "BigInt.prototype.valueOf", .len = 0, .f = valueOfFn },
};

/// ToPrimitive with hint number for an object whose conversion runs no JavaScript: a boxed
/// primitive's value, a Date's time, and any other object's string.
fn primitiveNumber(vm: *Vm, v: Value) Error!Value {
    if (!v.isObject()) return v;
    const o = vm.obj(v);
    if (o.class == .box) return o.value;
    if (o.class == .date) return o.value;
    return Value.string(try vm_mod.toStr(vm, v));
}

/// The BigInt of a primitive as ToBigInt converts it (ECMA-262 7.1.13), with `message` for
/// the values it refuses, since the constructor and ToBigInt word it differently.
fn fromPrimitive(vm: *Vm, p: Value, message: []const u8) Error!Value {
    if (p.isBigInt()) return p;
    if (p.isString()) {
        const units = try vm_mod.stringUnits(vm, p.payload());
        return try parse(vm, units) orelse vm.throwError(
            vm.realm.syntax_error,
            "invalid BigInt literal",
        );
    }
    if (p == .true or p == .false) return fromInt(vm, @intFromBool(p == .true));
    return vm.throwType("{s}", .{message});
}

/// `BigInt(value)`, ECMA-262 21.2.1.1: a number converts when it is an integer. `new` throws.
fn ctor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (vm.constructing) return vm.throwType("not a constructor", .{});
    const v = arg(args, 0);
    if (try vm_mod.needsJs(vm, v)) return vm.slowPath("BigInt");
    const p = try primitiveNumber(vm, v);
    if (p.isNumber()) return fromNumber(vm, p.asNumber());
    return fromPrimitive(vm, p, "cannot convert to BigInt");
}

/// ToBigInt for the natives: a number throws.
pub fn toBigInt(vm: *Vm, v: Value) Error!Value {
    const p = try primitiveNumber(vm, v);
    return fromPrimitive(vm, p, "cannot convert to bigint");
}

/// ToIndex for a bit count.
fn bitCount(vm: *Vm, v: Value) Error!u64 {
    const x = if (v == .undefined) 0 else try vm_mod.toNumber(vm, v);
    const t = if (std.math.isNan(x)) 0 else @trunc(x);
    if (t < 0 or t > 9007199254740991)
        return vm.throwError(vm.realm.range_error, "invalid array index");
    return @intFromFloat(t);
}

fn asIntN(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (try vm_mod.needsJs(vm, arg(args, 0)) or try vm_mod.needsJs(vm, arg(args, 1)))
        return vm.slowPath("asIntN");
    const n = try bitCount(vm, arg(args, 0));
    return asBits(vm, try toBigInt(vm, arg(args, 1)), n, true);
}

fn asUintN(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (try vm_mod.needsJs(vm, arg(args, 0)) or try vm_mod.needsJs(vm, arg(args, 1)))
        return vm.slowPath("asUintN");
    const n = try bitCount(vm, arg(args, 0));
    return asBits(vm, try toBigInt(vm, arg(args, 1)), n, false);
}

/// thisBigIntValue: a BigInt or a BigInt object's value.
fn thisValue(vm: *Vm, this: Value) Error!Value {
    if (this.isBigInt()) return this;
    if (this.isObject() and vm.obj(this).class == .box and vm.obj(this).value.isBigInt())
        return vm.obj(this).value;
    return vm.throwType("not a BigInt", .{});
}

fn toStringFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = try thisValue(vm, this);
    const r = arg(args, 0);
    const radix: f64 = if (r == .undefined) 10 else @trunc(try vm_mod.toNumber(vm, r));
    if (!(radix >= 2 and radix <= 36)) {
        return vm.throwError(
            vm.realm.range_error,
            "toString() radix argument must be between 2 and 36",
        );
    }
    return Value.string(try toString(vm, v, @intFromFloat(radix)));
}

fn toLocaleStringFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return Value.string(try toString(vm, try thisValue(vm, this), 10));
}

fn valueOfFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return thisValue(vm, this);
}
