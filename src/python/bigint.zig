//! Magnitudes as little-endian `u32` limbs. Every function takes its buffers from the caller
//! and allocates nothing. Multiplication is schoolbook, division is Knuth's algorithm D, and
//! radix conversion divides by 10^9 repeatedly.
const std = @import("std");
const assert = std.debug.assert;

pub fn trimmed(m: []const u32) u32 {
    var n: u32 = @intCast(m.len);
    while (n > 0 and m[n - 1] == 0) n -= 1;
    return n;
}

pub fn bitLen(m: []const u32) u64 {
    const n = trimmed(m);
    if (n == 0) return 0;
    return @as(u64, n - 1) * 32 + (32 - @clz(m[n - 1]));
}

pub fn cmp(a: []const u32, b: []const u32) std.math.Order {
    const na = trimmed(a);
    const nb = trimmed(b);
    if (na != nb) return std.math.order(na, nb);
    var i = na;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return .eq;
}

/// out = a + b. `out` holds max(len) + 1 limbs.
pub fn add(out: []u32, a: []const u32, b: []const u32) void {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    assert(out.len >= long.len + 1);
    var carry: u64 = 0;
    for (long, 0..) |x, i| {
        const y: u64 = if (i < short.len) short[i] else 0;
        const s = @as(u64, x) + y + carry;
        out[i] = @truncate(s);
        carry = s >> 32;
    }
    out[long.len] = @intCast(carry);
    @memset(out[long.len + 1 ..], 0);
}

/// out = a - b, with a >= b. `out` holds len(a) limbs.
pub fn sub(out: []u32, a: []const u32, b: []const u32) void {
    assert(out.len >= a.len);
    var borrow: i64 = 0;
    for (a, 0..) |x, i| {
        const y: i64 = if (i < b.len) b[i] else 0;
        var d = @as(i64, x) - y - borrow;
        borrow = 0;
        if (d < 0) {
            d += 1 << 32;
            borrow = 1;
        }
        out[i] = @intCast(d);
    }
    assert(borrow == 0);
    @memset(out[a.len..], 0);
}

/// out = a * b. `out` holds len(a) + len(b) limbs and must not alias either input.
pub fn mul(out: []u32, a: []const u32, b: []const u32) void {
    assert(out.len >= a.len + b.len);
    @memset(out, 0);
    for (a, 0..) |x, i| {
        if (x == 0) continue;
        var carry: u64 = 0;
        for (b, 0..) |y, j| {
            const t = @as(u64, x) * y + out[i + j] + carry;
            out[i + j] = @truncate(t);
            carry = t >> 32;
        }
        var k = i + b.len;
        while (carry != 0) : (k += 1) {
            const t = @as(u64, out[k]) + carry;
            out[k] = @truncate(t);
            carry = t >> 32;
        }
    }
}

/// Multiply in place by a small factor and add a small term. Returns the carry out.
pub fn mulAddSmall(m: []u32, factor: u32, term: u32) u32 {
    var carry: u64 = term;
    for (m) |*x| {
        const t = @as(u64, x.*) * factor + carry;
        x.* = @truncate(t);
        carry = t >> 32;
    }
    return @intCast(carry);
}

/// Divide in place by a small divisor. Returns the remainder.
pub fn divSmall(m: []u32, d: u32) u32 {
    assert(d != 0);
    var rem: u64 = 0;
    var i = m.len;
    while (i > 0) {
        i -= 1;
        const cur = (rem << 32) | m[i];
        m[i] = @intCast(cur / d);
        rem = cur % d;
    }
    return @intCast(rem);
}

/// out = m << shift. `out` holds len(m) + shift / 32 + 1 limbs.
pub fn shl(out: []u32, m: []const u32, shift: u64) void {
    const limbs: usize = @intCast(shift / 32);
    const bits: u5 = @intCast(shift % 32);
    assert(out.len >= m.len + limbs + 1);
    @memset(out, 0);
    for (m, 0..) |x, i| {
        if (bits == 0) {
            out[i + limbs] = x;
        } else {
            out[i + limbs] |= x << bits;
            out[i + limbs + 1] |= x >> @intCast(@as(u6, 32) - bits);
        }
    }
}

/// out = m >> shift, truncating. Returns whether any shifted-out bit was set.
pub fn shr(out: []u32, m: []const u32, shift: u64) bool {
    const limbs: usize = @intCast(@min(shift / 32, m.len));
    const bits: u5 = @intCast(shift % 32);
    @memset(out, 0);
    var lost = false;
    for (m[0..limbs]) |x| if (x != 0) {
        lost = true;
    };
    if (limbs < m.len and bits != 0 and (m[limbs] & ((@as(u32, 1) << bits) - 1)) != 0) lost = true;
    if (shift / 32 >= m.len) return lost or trimmed(m) != 0;
    var i: usize = limbs;
    while (i < m.len) : (i += 1) {
        const lo = m[i] >> bits;
        const hi: u32 = if (bits != 0 and i + 1 < m.len) m[i + 1] << @intCast(@as(u6, 32) - bits) else 0;
        if (i - limbs < out.len) out[i - limbs] = lo | hi;
    }
    return lost;
}

/// Knuth's algorithm D: q = a / b, r = a % b. `q` holds len(a) - len(b) + 1 limbs, `r` holds
/// len(b) limbs, and `scratch` holds len(a) + len(b) + 1 limbs. b must be nonzero.
pub fn divmod(q: []u32, r: []u32, a_in: []const u32, b_in: []const u32, scratch: []u32) void {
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
    const s: u5 = @intCast(@clz(b_in[nb - 1]));
    const u = scratch[0 .. na + 1];
    const v = scratch[na + 1 .. na + 1 + nb];
    // Normalize so the divisor's top limb has its high bit set.
    var carry: u32 = 0;
    for (0..nb) |i| {
        const x = b_in[i];
        v[i] = if (s == 0) x else (x << s) | carry;
        carry = if (s == 0) 0 else x >> @intCast(@as(u6, 32) - s);
    }
    carry = 0;
    for (0..na) |i| {
        const x = a_in[i];
        u[i] = if (s == 0) x else (x << s) | carry;
        carry = if (s == 0) 0 else x >> @intCast(@as(u6, 32) - s);
    }
    u[na] = carry;
    const vtop: u64 = v[nb - 1];
    const vnext: u64 = v[nb - 2];
    var j: usize = na - nb + 1;
    while (j > 0) {
        j -= 1;
        const num = (@as(u64, u[j + nb]) << 32) | u[j + nb - 1];
        var qhat = num / vtop;
        var rhat = num % vtop;
        while (qhat >= (1 << 32) or qhat * vnext > ((rhat << 32) | u[j + nb - 2])) {
            qhat -= 1;
            rhat += vtop;
            if (rhat >= (1 << 32)) break;
        }
        // Multiply and subtract.
        var borrow: i64 = 0;
        var mc: u64 = 0;
        for (0..nb) |i| {
            const p = qhat * v[i] + mc;
            mc = p >> 32;
            const t = @as(i64, u[i + j]) - borrow - @as(i64, @intCast(p & 0xFFFF_FFFF));
            u[i + j] = @truncate(@as(u64, @bitCast(t)));
            borrow = if (t < 0) 1 else 0;
        }
        const t = @as(i64, u[j + nb]) - borrow - @as(i64, @intCast(mc));
        u[j + nb] = @truncate(@as(u64, @bitCast(t)));
        if (t < 0) {
            qhat -= 1;
            var c: u64 = 0;
            for (0..nb) |i| {
                const sum = @as(u64, u[i + j]) + v[i] + c;
                u[i + j] = @truncate(sum);
                c = sum >> 32;
            }
            u[j + nb] = @truncate(@as(u64, u[j + nb]) + c);
        }
        q[j] = @intCast(qhat);
    }
    // Unnormalize the remainder.
    for (0..nb) |i| {
        const hi: u32 = if (s != 0 and i + 1 < nb + 1) u[i + 1] << @intCast(@as(u6, 32) - s) else 0;
        r[i] = if (s == 0) u[i] else (u[i] >> s) | hi;
    }
}

/// Write the decimal digits of `m` into `out`, most significant first, and return them.
/// `m` is destroyed. `out` holds at least 10 * len(m) + 1 bytes.
pub fn toDecimal(out: []u8, m: []u32) []u8 {
    var n = trimmed(m);
    if (n == 0) {
        out[0] = '0';
        return out[0..1];
    }
    var pos = out.len;
    while (n > 0) {
        var rem = divSmall(m[0..n], 1_000_000_000);
        n = trimmed(m[0..n]);
        var k: u32 = 0;
        while (k < 9) : (k += 1) {
            if (n == 0 and rem == 0) break;
            pos -= 1;
            out[pos] = '0' + @as(u8, @intCast(rem % 10));
            rem /= 10;
        }
    }
    return out[pos..];
}

/// Write `m` in a power-of-two base, most significant digit first.
pub fn toBase2k(out: []u8, m: []const u32, bits: u3) []u8 {
    const total = bitLen(m);
    if (total == 0) {
        out[0] = '0';
        return out[0..1];
    }
    const digits = (total + bits - 1) / bits;
    var i: u64 = 0;
    while (i < digits) : (i += 1) {
        const start = (digits - 1 - i) * bits;
        var d: u32 = 0;
        var b: u32 = 0;
        while (b < bits) : (b += 1) {
            const bit = start + b;
            const limb = bit / 32;
            if (limb < m.len and (m[@intCast(limb)] >> @intCast(bit % 32)) & 1 != 0) d |= @as(u32, 1) << @intCast(b);
        }
        out[@intCast(i)] = "0123456789abcdef"[d];
    }
    return out[0..@intCast(digits)];
}

/// The value of `m` as a double, rounded half to even.
pub fn toFloat(m: []const u32) f64 {
    const n = trimmed(m);
    if (n == 0) return 0;
    const bits = bitLen(m);
    if (bits <= 64) {
        var x: u64 = m[0];
        if (n > 1) x |= @as(u64, m[1]) << 32;
        return @floatFromInt(x);
    }
    if (bits > 1024) return std.math.inf(f64);
    // Take the top 54 bits, then round half to even with the sticky bits below.
    const shift = bits - 55;
    var top: u64 = 0;
    var b: u64 = 0;
    while (b < 55) : (b += 1) {
        const bit = shift + b;
        if ((m[@intCast(bit / 32)] >> @intCast(bit % 32)) & 1 != 0) top |= @as(u64, 1) << @intCast(b);
    }
    var sticky = false;
    var i: u64 = 0;
    while (i < shift) : (i += 1) {
        if ((m[@intCast(i / 32)] >> @intCast(i % 32)) & 1 != 0) {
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
