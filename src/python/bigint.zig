//! Magnitudes as little-endian `u64` limbs. Every function takes its buffers from the caller
//! and allocates nothing. Multiplication is schoolbook with a linear path for a one-limb
//! factor, division is Knuth's algorithm D, and a division by one limb multiplies by a
//! precomputed reciprocal, as Moller and Granlund describe. Wasm has no 64-bit high multiply,
//! so there a product of two limbs comes from four 32-bit products, with the same result.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

/// One digit of a magnitude in base 2^64.
pub const Limb = u64;

/// The bits in a limb.
pub const limb_bits: u32 = 64;

/// The two limbs of a product or a sum that passes one limb.
const Wide = struct { hi: u64, lo: u64 };

/// `a * b + c + d`, which never passes two limbs.
inline fn mulAdd(a: u64, b: u64, c: u64, d: u64) Wide {
    if (comptime builtin.cpu.arch.isWasm()) return mulAddHalves(a, b, c, d);
    const t = @as(u128, a) * b + c + d;
    return .{ .hi = @intCast(t >> 64), .lo = @truncate(t) };
}

/// `a * b + c + d` from 32-bit products, for targets without a wide multiply.
inline fn mulAddHalves(a: u64, b: u64, c: u64, d: u64) Wide {
    const a0 = a & 0xFFFF_FFFF;
    const a1 = a >> 32;
    const b0 = b & 0xFFFF_FFFF;
    const b1 = b >> 32;
    const p00 = a0 * b0;
    const p01 = a0 * b1;
    const p10 = a1 * b0;
    const p11 = a1 * b1;
    // Each middle sum stays below 2^64: three terms of at most 2^32 - 1 times 2^32 or less.
    const mid = (p00 >> 32) + (p01 & 0xFFFF_FFFF) + (p10 & 0xFFFF_FFFF);
    var lo = (p00 & 0xFFFF_FFFF) | (mid << 32);
    var hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    const s1 = @addWithOverflow(lo, c);
    lo = s1[0];
    hi += s1[1];
    const s2 = @addWithOverflow(lo, d);
    hi += s2[1];
    return .{ .hi = hi, .lo = s2[0] };
}

/// The count of limbs below the highest nonzero one, inclusive.
pub fn trimmed(m: []const u64) u32 {
    assert(m.len <= std.math.maxInt(u32));
    var n: u32 = @intCast(m.len);
    while (n > 0 and m[n - 1] == 0) n -= 1;
    assert(n == 0 or m[n - 1] != 0);
    return n;
}

/// The count of bits up to the highest set one.
pub fn bitLen(m: []const u64) u64 {
    const n = trimmed(m);
    if (n == 0) return 0;
    const bits = @as(u64, n - 1) * 64 + (64 - @clz(m[n - 1]));
    assert(bits > @as(u64, n - 1) * 64);
    return bits;
}

/// The order of two magnitudes, which may carry high zero limbs.
pub fn cmp(a: []const u64, b: []const u64) std.math.Order {
    const na = trimmed(a);
    const nb = trimmed(b);
    if (na != nb) return std.math.order(na, nb);
    assert(na <= a.len);
    var i = na;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return .eq;
}

/// out = a + b. `out` holds max(len) + 1 limbs and may alias the longer input.
pub fn add(out: []u64, a: []const u64, b: []const u64) void {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    assert(out.len >= long.len + 1);
    assert(short.len <= long.len);
    var carry: u1 = 0;
    for (short, long[0..short.len], out[0..short.len]) |y, x, *o| {
        const s1 = @addWithOverflow(x, y);
        const s2 = @addWithOverflow(s1[0], carry);
        o.* = s2[0];
        carry = s1[1] | s2[1];
    }
    for (long[short.len..], out[short.len..long.len]) |x, *o| {
        const s = @addWithOverflow(x, carry);
        o.* = s[0];
        carry = s[1];
    }
    out[long.len] = carry;
    @memset(out[long.len + 1 ..], 0);
}

/// out = a - b, with a >= b. `out` holds len(a) limbs and may alias `a`.
pub fn sub(out: []u64, a: []const u64, b: []const u64) void {
    assert(out.len >= a.len);
    assert(b.len <= a.len or trimmed(b) <= a.len);
    const nb = @min(b.len, a.len);
    var borrow: u1 = 0;
    for (b[0..nb], a[0..nb], out[0..nb]) |y, x, *o| {
        const d1 = @subWithOverflow(x, y);
        const d2 = @subWithOverflow(d1[0], borrow);
        o.* = d2[0];
        borrow = d1[1] | d2[1];
    }
    for (a[nb..], out[nb..a.len]) |x, *o| {
        const d = @subWithOverflow(x, borrow);
        o.* = d[0];
        borrow = d[1];
    }
    assert(borrow == 0);
    @memset(out[a.len..], 0);
}

/// out = a * f. `out` holds len(a) + 1 limbs, and its limbs past that are zeroed.
pub fn mulSmall(out: []u64, a: []const u64, f: u64) void {
    assert(out.len >= a.len + 1);
    var carry: u64 = 0;
    for (a, out[0..a.len]) |x, *o| {
        const t = mulAdd(x, f, carry, 0);
        o.* = t.lo;
        carry = t.hi;
    }
    out[a.len] = carry;
    @memset(out[a.len + 1 ..], 0);
    assert(out[a.len] <= f);
}

/// acc += a * f over len(a) limbs. Returns the limb that carries out.
fn mulAddRow(acc: []u64, a: []const u64, f: u64) u64 {
    assert(acc.len == a.len);
    assert(f != 0);
    var carry: u64 = 0;
    for (a, acc) |x, *o| {
        const t = mulAdd(x, f, o.*, carry);
        o.* = t.lo;
        carry = t.hi;
    }
    return carry;
}

/// out = a * b. `out` holds len(a) + len(b) limbs and must not alias either input.
pub fn mul(out: []u64, a: []const u64, b: []const u64) void {
    assert(out.len >= a.len + b.len);
    // The longer factor runs in the inner loop, so a one-limb factor costs one pass.
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    assert(short.len <= long.len);
    if (short.len == 0) return @memset(out, 0);
    mulSmall(out, long, short[0]);
    for (short[1..], 1..) |x, i| {
        if (x == 0) continue;
        out[i + long.len] = mulAddRow(out[i..][0..long.len], long, x);
    }
}

/// Multiply in place by a factor and add a term. Returns the carry out.
pub fn mulAddSmall(m: []u64, factor: u64, term: u64) u64 {
    var carry: u64 = term;
    for (m) |*x| {
        const t = mulAdd(x.*, factor, carry, 0);
        x.* = t.lo;
        carry = t.hi;
    }
    assert(m.len == 0 or carry <= factor);
    return carry;
}

/// The reciprocal of a normalized divisor: floor((2^128 - 1) / d) - 2^64.
fn reciprocal(d: u64) u64 {
    assert(d >> 63 == 1);
    const v: u128 = std.math.maxInt(u128) / @as(u128, d);
    assert(v >> 64 == 1);
    return @truncate(v);
}

/// The quotient and remainder of (hi, lo) by a normalized divisor `d` with reciprocal `v`.
/// hi < d, so the quotient fits one limb.
inline fn div2by1(hi: u64, lo: u64, d: u64, v: u64) Wide {
    assert(hi < d);
    const p = mulAdd(v, hi, lo, 0);
    var q1 = p.hi +% hi +% 1;
    const q0 = p.lo;
    var r = lo -% q1 *% d;
    if (r > q0) {
        q1 -%= 1;
        r +%= d;
    }
    if (r >= d) {
        q1 += 1;
        r -= d;
    }
    return .{ .hi = q1, .lo = r };
}

/// Divide in place by a nonzero divisor. Returns the remainder.
pub fn divSmall(m: []u64, d: u64) u64 {
    assert(d != 0);
    const s: u6 = @intCast(@clz(d));
    const dn = d << s;
    const v = reciprocal(dn);
    var i = m.len;
    if (s == 0) {
        var r: u64 = 0;
        while (i > 0) {
            i -= 1;
            const t = div2by1(r, m[i], dn, v);
            m[i] = t.hi;
            r = t.lo;
        }
        return r;
    }
    if (i == 0) return 0;
    const back: u6 = @intCast(@as(u7, 64) - s);
    // Shift the dividend left by `s` on the fly, so the remainder carries `s` zero bits.
    var r: u64 = m[i - 1] >> back;
    while (i > 0) {
        i -= 1;
        const below: u64 = if (i > 0) m[i - 1] >> back else 0;
        const t = div2by1(r, (m[i] << s) | below, dn, v);
        m[i] = t.hi;
        r = t.lo;
    }
    assert(r & ((@as(u64, 1) << s) - 1) == 0);
    return r >> s;
}

/// out = m << shift. `out` holds len(m) + shift / 64 + 1 limbs.
pub fn shl(out: []u64, m: []const u64, shift: u64) void {
    const limbs: usize = @intCast(shift / 64);
    const bits: u6 = @intCast(shift % 64);
    assert(out.len >= m.len + limbs + 1);
    assert(limbs <= out.len);
    @memset(out, 0);
    if (bits == 0) {
        @memcpy(out[limbs..][0..m.len], m);
        return;
    }
    const back: u6 = @intCast(@as(u7, 64) - bits);
    for (m, 0..) |x, i| {
        out[i + limbs] |= x << bits;
        out[i + limbs + 1] = x >> back;
    }
}

/// out = m >> shift, truncating. Returns whether any shifted-out bit was set.
pub fn shr(out: []u64, m: []const u64, shift: u64) bool {
    const limbs: usize = @intCast(@min(shift / 64, m.len));
    const bits: u6 = @intCast(shift % 64);
    assert(limbs <= m.len);
    assert(out.len + limbs >= trimmed(m) or shift / 64 >= m.len);
    @memset(out, 0);
    var lost = false;
    for (m[0..limbs]) |x| if (x != 0) {
        lost = true;
    };
    if (limbs < m.len and bits != 0 and (m[limbs] & ((@as(u64, 1) << bits) - 1)) != 0) lost = true;
    if (shift / 64 >= m.len) return lost or trimmed(m) != 0;
    const back: u6 = @truncate(@as(u7, 64) - bits);
    var i: usize = limbs;
    while (i < m.len) : (i += 1) {
        const lo = m[i] >> bits;
        const hi: u64 = if (bits != 0 and i + 1 < m.len) m[i + 1] << back else 0;
        if (i - limbs < out.len) out[i - limbs] = lo | hi;
    }
    return lost;
}

/// dst = src << s, for 0 <= s < 64. Returns the bits shifted out of the top limb.
fn shlLimbs(dst: []u64, src: []const u64, s: u6) u64 {
    assert(dst.len >= src.len);
    if (s == 0) {
        @memcpy(dst[0..src.len], src);
        return 0;
    }
    const back: u6 = @intCast(@as(u7, 64) - s);
    var carry: u64 = 0;
    for (src, dst[0..src.len]) |x, *o| {
        o.* = (x << s) | carry;
        carry = x >> back;
    }
    return carry;
}

/// u -= qhat * v, where u holds len(v) + 1 limbs. Returns whether the difference went negative.
fn subMul(u: []u64, v: []const u64, qhat: u64) bool {
    assert(u.len == v.len + 1);
    assert(v.len > 0);
    var carry: u64 = 0;
    for (v, u[0..v.len]) |y, *o| {
        // The product plus the carry is at most 2^64 (2^64 - 1), so its high limb plus a
        // borrow never passes one limb.
        const p = mulAdd(qhat, y, carry, 0);
        const d = @subWithOverflow(o.*, p.lo);
        o.* = d[0];
        carry = p.hi + d[1];
    }
    const top = @subWithOverflow(u[v.len], carry);
    u[v.len] = top[0];
    return top[1] == 1;
}

/// u += v, where u holds len(v) + 1 limbs, dropping the carry out of the top limb.
fn addBack(u: []u64, v: []const u64) void {
    assert(u.len == v.len + 1);
    assert(v.len > 0);
    var carry: u1 = 0;
    for (v, u[0..v.len]) |y, *o| {
        const s1 = @addWithOverflow(o.*, y);
        const s2 = @addWithOverflow(s1[0], carry);
        o.* = s2[0];
        carry = s1[1] | s2[1];
    }
    u[v.len] +%= carry;
}

/// The estimate of the next quotient limb from the top limbs of the remainder, refined with
/// the divisor's second limb so it exceeds the true limb by at most one.
fn estimate(top: [3]u64, vtop: u64, vnext: u64, recip: u64) u64 {
    assert(top[2] <= vtop);
    assert(vtop >> 63 == 1);
    var qhat: u64 = std.math.maxInt(u64);
    var rhat: u64 = undefined;
    if (top[2] == vtop) {
        // The remainder of the top limbs by B - 1 copies of `vtop` is top[1] + vtop.
        const s = @addWithOverflow(top[1], vtop);
        if (s[1] == 1) return qhat;
        rhat = s[0];
    } else {
        const t = div2by1(top[2], top[1], vtop, recip);
        qhat = t.hi;
        rhat = t.lo;
    }
    var round: u32 = 0;
    while (round < 2) : (round += 1) {
        const p = mulAdd(qhat, vnext, 0, 0);
        if (p.hi < rhat or (p.hi == rhat and p.lo <= top[0])) break;
        qhat -= 1;
        const s = @addWithOverflow(rhat, vtop);
        if (s[1] == 1) break;
        rhat = s[0];
    }
    return qhat;
}

/// Limb `i` of `x << s`, where limbs past `x` read as zero.
fn normLimb(x: []const u64, i: usize, s: u6) u64 {
    assert(i <= x.len);
    const cur: u64 = if (i < x.len) x[i] else 0;
    if (s == 0) return cur;
    assert(x.len > 0);
    const below: u64 = if (i > 0) x[i - 1] >> @intCast(@as(u7, 64) - s) else 0;
    return (cur << s) | below;
}

/// Algorithm D for a quotient of one limb: len(b) >= 2 and a < b * 2^64. It estimates the
/// quotient from the normalized top limbs and subtracts its multiple of `b` from `a` itself,
/// so neither operand is shifted or copied.
fn divOneLimb(q: []u64, r: []u64, a: []const u64, b: []const u64) void {
    const nb = b.len;
    assert(nb >= 2);
    assert(a.len == nb or a.len == nb + 1);
    const s: u6 = @intCast(@clz(b[nb - 1]));
    const top = [3]u64{ normLimb(a, nb - 2, s), normLimb(a, nb - 1, s), normLimb(a, nb, s) };
    const vtop = normLimb(b, nb - 1, s);
    var qhat = estimate(top, vtop, normLimb(b, nb - 2, s), reciprocal(vtop));
    var carry: u64 = 0;
    for (b, a[0..nb], r[0..nb]) |y, x, *o| {
        const p = mulAdd(qhat, y, carry, 0);
        const d = @subWithOverflow(x, p.lo);
        o.* = d[0];
        carry = p.hi + d[1];
    }
    const a_top: u64 = if (a.len > nb) a[nb] else 0;
    const t = @subWithOverflow(a_top, carry);
    var rest = t[0];
    if (t[1] == 1) {
        // The estimate was one too large: add `b` back once.
        qhat -= 1;
        var c: u1 = 0;
        for (b, r[0..nb]) |y, *o| {
            const s1 = @addWithOverflow(o.*, y);
            const s2 = @addWithOverflow(s1[0], c);
            o.* = s2[0];
            c = s1[1] | s2[1];
        }
        rest +%= c;
    }
    assert(rest == 0);
    q[0] = qhat;
}

/// Knuth's algorithm D: q = a / b, r = a % b. `q` holds len(a) - len(b) + 1 limbs, `r` holds
/// len(b) limbs, and `scratch` holds len(a) + len(b) + 1 limbs. b must be nonzero.
pub fn divmod(q: []u64, r: []u64, a_in: []const u64, b_in: []const u64, scratch: []u64) void {
    const na = trimmed(a_in);
    const nb = trimmed(b_in);
    assert(nb > 0);
    @memset(q, 0);
    @memset(r, 0);
    if (cmp(a_in[0..na], b_in[0..nb]) == .lt) {
        @memcpy(r[0..na], a_in[0..na]);
        return;
    }
    if (nb == 1) {
        @memcpy(q[0..na], a_in[0..na]);
        r[0] = divSmall(q[0..na], b_in[0]);
        return;
    }
    if (na == nb or (na == nb + 1 and a_in[na - 1] < b_in[nb - 1])) {
        return divOneLimb(q, r, a_in[0..na], b_in[0..nb]);
    }
    assert(scratch.len >= na + nb + 1);
    const s: u6 = @intCast(@clz(b_in[nb - 1]));
    const u = scratch[0 .. na + 1];
    const v = scratch[na + 1 .. na + 1 + nb];
    // Normalize so the divisor's top limb has its high bit set.
    _ = shlLimbs(v, b_in[0..nb], s);
    u[na] = shlLimbs(u, a_in[0..na], s);
    const recip = reciprocal(v[nb - 1]);
    var j: usize = na - nb + 1;
    while (j > 0) {
        j -= 1;
        const top = [3]u64{ u[j + nb - 2], u[j + nb - 1], u[j + nb] };
        var qhat = estimate(top, v[nb - 1], v[nb - 2], recip);
        if (subMul(u[j..][0 .. nb + 1], v, qhat)) {
            qhat -= 1;
            addBack(u[j..][0 .. nb + 1], v);
        }
        q[j] = qhat;
    }
    // Unnormalize the remainder.
    const back: u6 = @truncate(@as(u7, 64) - s);
    for (0..nb) |i| {
        const hi: u64 = if (s != 0) u[i + 1] << back else 0;
        r[i] = if (s == 0) u[i] else (u[i] >> s) | hi;
    }
}

/// Write the decimal digits of `m` into `out`, most significant first, and return them.
/// `m` is destroyed. `out` holds at least 20 * len(m) + 1 bytes.
pub fn toDecimal(out: []u8, m: []u64) []u8 {
    var n = trimmed(m);
    assert(out.len >= 20 * @as(usize, n) + 1);
    if (n == 0) {
        out[0] = '0';
        return out[0..1];
    }
    var pos = out.len;
    while (n > 0) {
        var rem = divSmall(m[0..n], 10_000_000_000_000_000_000);
        n = trimmed(m[0..n]);
        var k: u32 = 0;
        while (k < 19) : (k += 1) {
            if (n == 0 and rem == 0) break;
            pos -= 1;
            out[pos] = '0' + @as(u8, @intCast(rem % 10));
            rem /= 10;
        }
    }
    assert(pos < out.len);
    return out[pos..];
}

/// Write `m` in a power-of-two base, most significant digit first.
pub fn toBase2k(out: []u8, m: []const u64, bits: u3) []u8 {
    const total = bitLen(m);
    if (total == 0) {
        out[0] = '0';
        return out[0..1];
    }
    const digits = (total + bits - 1) / bits;
    assert(out.len >= digits);
    var i: u64 = 0;
    while (i < digits) : (i += 1) {
        const start = (digits - 1 - i) * bits;
        var d: u32 = 0;
        var b: u32 = 0;
        while (b < bits) : (b += 1) {
            const bit = start + b;
            const limb = bit / 64;
            if (limb < m.len and (m[@intCast(limb)] >> @intCast(bit % 64)) & 1 != 0) d |= @as(u32, 1) << @intCast(b);
        }
        out[@intCast(i)] = "0123456789abcdef"[d];
    }
    return out[0..@intCast(digits)];
}

/// The value of `m` as a double, rounded half to even.
pub fn toFloat(m: []const u64) f64 {
    const n = trimmed(m);
    if (n == 0) return 0;
    const bits = bitLen(m);
    assert(bits > 0);
    if (bits <= 64) return @floatFromInt(m[0]);
    if (bits > 1024) return std.math.inf(f64);
    // Take the top 55 bits, then round half to even with the sticky bits below.
    const shift = bits - 55;
    var top: u64 = 0;
    var b: u64 = 0;
    while (b < 55) : (b += 1) {
        const bit = shift + b;
        if ((m[@intCast(bit / 64)] >> @intCast(bit % 64)) & 1 != 0) top |= @as(u64, 1) << @intCast(b);
    }
    var sticky = false;
    var i: u64 = 0;
    while (i < shift) : (i += 1) {
        if ((m[@intCast(i / 64)] >> @intCast(i % 64)) & 1 != 0) {
            sticky = true;
            break;
        }
    }
    // `top` has 55 bits: 53 kept, a guard bit, and one more for the half test.
    var mant = top >> 2;
    const guard = (top >> 1) & 1;
    const low = top & 1;
    if (guard == 1 and (low == 1 or sticky or mant & 1 == 1)) mant += 1;
    var exp: i32 = @intCast(shift + 2);
    if (mant == (1 << 53)) {
        mant >>= 1;
        exp += 1;
    }
    if (exp + 53 > 1024) return std.math.inf(f64);
    return std.math.ldexp(@as(f64, @floatFromInt(mant)), exp);
}
