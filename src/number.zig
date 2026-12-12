//! Number conversions for the engine, exact to ECMA-262: Number::toString (6.1.6.1.20) in base 10
//! and in radix 2 to 36, Number.prototype.toFixed (21.1.3.3), toExponential (21.1.3.2), and
//! toPrecision (21.1.3.5), StringToNumber (7.1.4.1.1), the global parseFloat (19.2.4) and
//! parseInt (19.2.5), and ToInt32 and ToUint32 (7.1.6, 7.1.7).
//!
//! The base 10 shortest digits come from Ryu in `std.fmt.float.binaryToDecimal`, which returns the
//! shortest digits that round-trip and the closest of them, as 6.1.6.1.20 step 5 asks. toFixed,
//! toExponential, and toPrecision round the exact decimal expansion of the double, computed with
//! a bounded big integer, half away from zero, as the spec's "larger n" tie rule asks.
//!
//! The oracle is quickjs-ng at `a71d444b` (`vendor/quickjs-ng/quickjs.c`, `js_dtoa` in
//! `dtoa.c`). Two outputs follow V8 instead, since the spec leaves them to the implementation and
//! Node is the reference the checks compare against. A radix string with a fraction uses V8's
//! `DoubleToRadixCString` (src/numbers/conversions.cc), which stops once the digits identify the
//! double. parseInt with a radix that is not 2, 4, 8, 10, 16, or 32 accumulates as V8's
//! `NumberParseIntHelper::HandleGenericCase` does, in 32-bit parts, which may round twice. The
//! radixes the spec names round once, correctly.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

/// A string as the engine stores it: Latin-1 bytes or UTF-16 code units.
pub const Input = union(enum) { narrow: []const u8, wide: []const u16 };

const limb_cap = 96;
const exact_cap = 1100;
const round_cap = 128;
const parse_cap = 780;
const overflow_limbs = 36;
const digit_chars = "0123456789abcdefghijklmnopqrstuvwxyz";

/// A bounded unsigned big integer, little-endian in 32-bit limbs, with no leading zero limb.
const Big = struct {
    limbs: [limb_cap]u32,
    len: u32,

    fn init(v: u64) Big {
        var b: Big = .{ .limbs = undefined, .len = 0 };
        var rest = v;
        while (rest != 0) : (rest >>= 32) {
            b.limbs[b.len] = @truncate(rest);
            b.len += 1;
        }
        assert(b.len <= 2);
        assert(b.normalized());
        return b;
    }

    fn normalized(b: *const Big) bool {
        if (b.len == 0) return true;
        return b.limbs[b.len - 1] != 0;
    }

    fn mulAdd(b: *Big, factor: u32, addend: u32) void {
        assert(factor != 0);
        assert(b.normalized());
        var carry: u64 = addend;
        for (b.limbs[0..b.len]) |*limb| {
            const p = @as(u64, limb.*) * factor + carry;
            limb.* = @truncate(p);
            carry = p >> 32;
        }
        if (carry != 0) {
            assert(b.len < limb_cap);
            b.limbs[b.len] = @truncate(carry);
            b.len += 1;
        }
        assert(b.normalized());
    }

    fn shl(b: *Big, bits: u32) void {
        assert(b.normalized());
        if (b.len == 0) return;
        const whole = bits / 32;
        const part: u5 = @intCast(bits % 32);
        assert(b.len + whole + 1 <= limb_cap);
        var i: u32 = b.len + whole + 1;
        while (i > 0) {
            i -= 1;
            var v: u32 = 0;
            if (i >= whole) {
                const src = i - whole;
                if (src < b.len) v = b.limbs[src] << part;
                if (part != 0 and src >= 1 and src - 1 < b.len) {
                    v |= b.limbs[src - 1] >> @intCast(@as(u6, 32) - part);
                }
            }
            b.limbs[i] = v;
        }
        b.len += whole + 1;
        while (b.len > 0 and b.limbs[b.len - 1] == 0) b.len -= 1;
        assert(b.normalized());
    }

    fn divSmall(b: *Big, divisor: u32) u32 {
        assert(divisor != 0);
        assert(b.normalized());
        var rem: u64 = 0;
        var i: u32 = b.len;
        while (i > 0) {
            i -= 1;
            const cur = (rem << 32) | b.limbs[i];
            b.limbs[i] = @intCast(cur / divisor);
            rem = cur % divisor;
        }
        while (b.len > 0 and b.limbs[b.len - 1] == 0) b.len -= 1;
        assert(rem < divisor);
        return @intCast(rem);
    }

    /// Returns the value rounded to the nearest double, ties to even.
    fn toF64(b: *const Big) f64 {
        assert(b.normalized());
        if (b.len <= 2) {
            var v: u64 = 0;
            if (b.len >= 1) v = b.limbs[0];
            if (b.len == 2) v |= @as(u64, b.limbs[1]) << 32;
            return @floatFromInt(v);
        }
        const top = b.limbs[b.len - 1];
        const lead: u32 = @clz(top);
        const bit_len: u32 = b.len * 32 - lead;
        const shift: u32 = bit_len - 64;
        assert(shift > 0);
        var v: u64 = 0;
        var sticky = false;
        var i: u32 = 0;
        while (i < b.len) : (i += 1) {
            const limb_lo: u32 = i * 32;
            if (limb_lo + 32 <= shift) {
                if (b.limbs[i] != 0) sticky = true;
                continue;
            }
            if (limb_lo >= shift) {
                v |= @as(u64, b.limbs[i]) << @intCast(limb_lo - shift);
            } else {
                const cut: u5 = @intCast(shift - limb_lo);
                if (b.limbs[i] & ((@as(u32, 1) << cut) - 1) != 0) sticky = true;
                v |= @as(u64, b.limbs[i] >> cut);
            }
        }
        if (sticky) v |= 1;
        const f: f64 = @floatFromInt(v);
        return std.math.ldexp(f, @intCast(shift));
    }
};

/// The shortest round-trip digits `digits[0..k]` of a positive double, read as
/// `digits × 10^(n - k)` in the notation of 6.1.6.1.20.
const Shortest = struct { digits: [20]u8, k: u32, n: i32 };

fn shortest(v: f64) Shortest {
    assert(v > 0);
    assert(std.math.isFinite(v));
    const tables = if (builtin.mode == .small)
        &std.fmt.float.Backend64_TablesSmall
    else
        &std.fmt.float.Backend64_TablesFull;
    const bits: u64 = @bitCast(v);
    const d = std.fmt.float.binaryToDecimal(u64, bits, 52, 11, false, tables);
    var m = d.mantissa;
    var e: i32 = d.exponent;
    assert(m != 0);
    while (m % 10 == 0) : (m /= 10) e += 1;
    var tmp: [20]u8 = undefined;
    var k: u32 = 0;
    while (m != 0) : (m /= 10) {
        tmp[19 - k] = @intCast('0' + m % 10);
        k += 1;
    }
    var s: Shortest = .{ .digits = undefined, .k = k, .n = e + @as(i32, @intCast(k)) };
    @memcpy(s.digits[0..k], tmp[20 - k ..]);
    assert(k <= 17);
    return s;
}

/// The exact decimal expansion of a positive double: `digits` with no leading zero, read as
/// `0.digits × 10^point`. The slice points into `storage`.
const Exact = struct { storage: [exact_cap]u8, start: u32, point: i32 };

fn exactDigits(x: f64, out: *Exact) []const u8 {
    assert(x > 0);
    assert(std.math.isFinite(x));
    const bits: u64 = @bitCast(x);
    const biased: u32 = @intCast(bits >> 52);
    var m: u64 = bits & ((@as(u64, 1) << 52) - 1);
    var e: i32 = -1074;
    if (biased != 0) {
        m |= @as(u64, 1) << 52;
        e = @as(i32, @intCast(biased)) - 1075;
    }
    while (m & 1 == 0) : (m >>= 1) e += 1;
    var big = Big.init(m);
    var scale: i32 = 0;
    if (e >= 0) {
        big.shl(@intCast(e));
    } else {
        var left: u32 = @intCast(-e);
        while (left >= 13) : (left -= 13) big.mulAdd(1220703125, 0);
        while (left > 0) : (left -= 1) big.mulAdd(5, 0);
        scale = e;
    }
    var pos: u32 = exact_cap;
    while (big.len != 0) {
        var chunk = big.divSmall(1_000_000_000);
        var i: u32 = 0;
        while (i < 9) : (i += 1) {
            pos -= 1;
            out.storage[pos] = @intCast('0' + chunk % 10);
            chunk /= 10;
        }
    }
    while (out.storage[pos] == '0') pos += 1;
    out.start = pos;
    out.point = @as(i32, @intCast(exact_cap - pos)) + scale;
    assert(pos < exact_cap);
    return out.storage[pos..];
}

/// Digits rounded half away from zero: `digits[0..len]` read as `0.digits × 10^point`.
const Rounded = struct { digits: [round_cap]u8, len: u32, point: i32 };

/// Keeps the first `keep` digits of `exact`, rounding half up. A carry adds a digit, so the
/// count of digits after the point stays `keep - point`. A result of zero has no digits.
fn roundTo(exact: []const u8, point: i32, keep: i32, out: *Rounded) void {
    assert(exact.len > 0);
    assert(keep < round_cap - 1);
    out.point = point;
    out.len = 0;
    if (keep < 0) return;
    if (keep == 0) {
        if (exact[0] >= '5') {
            out.digits[0] = '1';
            out.len = 1;
            out.point = point + 1;
        }
        return;
    }
    const k: u32 = @intCast(keep);
    var i: u32 = 0;
    while (i < k) : (i += 1) out.digits[i] = if (i < exact.len) exact[i] else '0';
    out.len = k;
    if (k >= exact.len or exact[k] < '5') return;
    i = k;
    while (i > 0) {
        i -= 1;
        if (out.digits[i] != '9') {
            out.digits[i] += 1;
            return;
        }
        out.digits[i] = '0';
    }
    out.digits[0] = '1';
    out.digits[k] = '0';
    out.len = k + 1;
    out.point = point + 1;
    assert(out.len <= round_cap);
}

fn copy(buf: []u8, text: []const u8) []const u8 {
    assert(buf.len >= text.len);
    assert(text.len > 0);
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

/// Writes `e` as a sign and decimal digits at `buf[pos..]` and returns the new end.
fn writeExponent(buf: []u8, pos: u32, e: i32) u32 {
    assert(e > -1000);
    assert(e < 1000);
    var p = pos;
    buf[p] = 'e';
    buf[p + 1] = if (e < 0) '-' else '+';
    p += 2;
    const mag: u32 = @abs(e);
    if (mag >= 100) {
        buf[p] = @intCast('0' + mag / 100);
        p += 1;
    }
    if (mag >= 10) {
        buf[p] = @intCast('0' + mag / 10 % 10);
        p += 1;
    }
    buf[p] = @intCast('0' + mag % 10);
    return p + 1;
}

/// Writes `d[.rest]e±x` for digits `digits` and exponent `e` at `buf[pos..]`.
fn writeScientific(buf: []u8, pos: u32, digits: []const u8, e: i32) u32 {
    assert(digits.len >= 1);
    assert(buf.len >= pos + digits.len + 7);
    var p = pos;
    buf[p] = digits[0];
    p += 1;
    if (digits.len > 1) {
        buf[p] = '.';
        p += 1;
        @memcpy(buf[p..][0 .. digits.len - 1], digits[1..]);
        p += @intCast(digits.len - 1);
    }
    return writeExponent(buf, p, e);
}

fn special(x: f64, buf: []u8) ?[]const u8 {
    assert(buf.len >= 9);
    if (std.math.isNan(x)) return copy(buf, "NaN");
    if (x == 0) return copy(buf, "0");
    if (std.math.isInf(x)) return copy(buf, if (x < 0) "-Infinity" else "Infinity");
    assert(std.math.isFinite(x));
    return null;
}

/// The digits of a nonzero integer below 2^53 in magnitude, which are its shortest round-trip
/// digits with no exponent, written without the shortest-digits search.
fn integerText(x: f64, buf: *[40]u8) ?[]const u8 {
    assert(x != 0);
    const a = @abs(x);
    if (a >= 9007199254740992.0 or @trunc(a) != a) return null;
    var m: u64 = @intFromFloat(a);
    var p: u32 = 40;
    while (m != 0) : (m /= 10) {
        p -= 1;
        buf[p] = @intCast('0' + m % 10);
    }
    if (x < 0) {
        p -= 1;
        buf[p] = '-';
    }
    assert(p > 20);
    return buf[p..];
}

/// Number::toString(x, 10), the shortest round-trip digits formatted per ECMA-262
/// Number::toString (exponent form at >= 1e21 and < 1e-6, "-0" prints "0", "NaN", "Infinity",
/// "-Infinity").
pub fn toString(x: f64, buf: *[40]u8) []const u8 {
    if (special(x, buf)) |text| return text;
    if (integerText(x, buf)) |text| return text;
    var p: u32 = 0;
    if (x < 0) {
        buf[0] = '-';
        p = 1;
    }
    const s = shortest(@abs(x));
    const k: i32 = @intCast(s.k);
    const digits = s.digits[0..s.k];
    if (k <= s.n and s.n <= 21) {
        @memcpy(buf[p..][0..s.k], digits);
        p += s.k;
        const zeros: u32 = @intCast(s.n - k);
        @memset(buf[p..][0..zeros], '0');
        return buf[0 .. p + zeros];
    }
    if (0 < s.n and s.n <= 21) {
        const n: u32 = @intCast(s.n);
        @memcpy(buf[p..][0..n], digits[0..n]);
        buf[p + n] = '.';
        @memcpy(buf[p + n + 1 ..][0 .. s.k - n], digits[n..]);
        return buf[0 .. p + s.k + 1];
    }
    if (-6 < s.n and s.n <= 0) {
        const zeros: u32 = @intCast(-s.n);
        buf[p] = '0';
        buf[p + 1] = '.';
        @memset(buf[p + 2 ..][0..zeros], '0');
        @memcpy(buf[p + 2 + zeros ..][0..s.k], digits);
        return buf[0 .. p + 2 + zeros + s.k];
    }
    const end = writeScientific(buf, p, digits, s.n - 1);
    assert(end <= buf.len);
    return buf[0..end];
}

fn binaryExponent(d: f64) i32 {
    const bits: u64 = @bitCast(d);
    const biased: i32 = @intCast((bits >> 52) & 0x7ff);
    assert(biased != 0x7ff);
    assert(d >= 0);
    if (biased == 0) return -1074;
    return biased - 1075;
}

fn nextUp(d: f64) f64 {
    assert(d >= 0);
    assert(std.math.isFinite(d));
    const bits: u64 = @bitCast(d);
    return @bitCast(bits + 1);
}

/// Writes the fraction digits of V8's `DoubleToRadixCString` after `tmp[mid]` and returns the
/// end and the carry into the integer part.
const Fraction = struct { end: u32, carry: bool };

fn radixFraction(value: f64, fraction_in: f64, radix: u8, tmp: *[2200]u8) Fraction {
    assert(fraction_in > 0);
    assert(fraction_in < 1);
    const r: f64 = @floatFromInt(radix);
    const mid: u32 = 1100;
    var fraction = fraction_in;
    var delta = @max(nextUp(0.0), 0.5 * (nextUp(value) - value));
    var cur: u32 = mid;
    tmp[cur] = '.';
    cur += 1;
    while (fraction >= delta) {
        assert(cur < tmp.len);
        fraction *= r;
        delta *= r;
        const digit: u32 = @intFromFloat(fraction);
        tmp[cur] = digit_chars[digit];
        cur += 1;
        fraction -= @floatFromInt(digit);
        const up = fraction > 0.5 or (fraction == 0.5 and digit & 1 == 1);
        if (!up or fraction + delta <= 1) continue;
        while (true) {
            cur -= 1;
            if (cur == mid) return .{ .end = cur, .carry = true };
            const c = tmp[cur];
            const back: u32 = if (c > '9') c - 'a' + 10 else c - '0';
            if (back + 1 < radix) {
                tmp[cur] = digit_chars[back + 1];
                return .{ .end = cur + 1, .carry = false };
            }
        }
    }
    return .{ .end = cur, .carry = false };
}

/// Number.prototype.toString(radix) for radix 2..36 (non-10), matching V8 output including
/// fractions: V8 prints the shortest digits that round-trip for fractions. `buf` holds at least
/// 1100 bytes.
pub fn toStringRadix(x: f64, radix: u8, buf: []u8) []const u8 {
    assert(radix >= 2);
    assert(radix <= 36);
    assert(buf.len >= 1100);
    if (special(x, buf)) |text| return text;
    var tmp: [2200]u8 = undefined;
    const mid: u32 = 1100;
    const r: f64 = @floatFromInt(radix);
    const value = @abs(x);
    var integer = @floor(value);
    const fraction = value - integer;
    var end: u32 = mid;
    if (fraction > 0) {
        const f = radixFraction(value, fraction, radix, &tmp);
        end = f.end;
        if (f.carry) integer += 1;
    }
    var start: u32 = mid;
    while (binaryExponent(integer / r) > 0) {
        integer /= r;
        start -= 1;
        tmp[start] = '0';
    }
    while (true) {
        const rem = @rem(integer, r);
        start -= 1;
        tmp[start] = digit_chars[@intFromFloat(rem)];
        integer = (integer - rem) / r;
        if (!(integer > 0)) break;
    }
    if (x < 0) {
        start -= 1;
        tmp[start] = '-';
    }
    assert(end - start <= buf.len);
    return copy(buf, tmp[start..end]);
}

/// Number.prototype.toFixed(digits) for digits 0..100, from the exact decimal expansion. A
/// magnitude of 1e21 or more prints as toString. `buf` holds at least 128 bytes.
pub fn toFixed(x: f64, digits: u8, buf: []u8) []const u8 {
    assert(digits <= 100);
    assert(buf.len >= round_cap);
    if (std.math.isNan(x)) return copy(buf, "NaN");
    if (@abs(x) >= 1e21) {
        var tmp: [40]u8 = undefined;
        return copy(buf, toString(x, &tmp));
    }
    var p: u32 = 0;
    if (x < 0) {
        buf[0] = '-';
        p = 1;
    }
    var r: Rounded = undefined;
    r.len = 0;
    if (x != 0) {
        var exact: Exact = undefined;
        const d = exactDigits(@abs(x), &exact);
        roundTo(d, exact.point, exact.point + digits, &r);
    }
    const total: u32 = @max(r.len, @as(u32, digits) + 1);
    const zeros = total - r.len;
    var n: [round_cap]u8 = undefined;
    @memset(n[0..zeros], '0');
    @memcpy(n[zeros..total], r.digits[0..r.len]);
    const whole = total - digits;
    @memcpy(buf[p..][0..whole], n[0..whole]);
    p += whole;
    if (digits > 0) {
        buf[p] = '.';
        @memcpy(buf[p + 1 ..][0..digits], n[whole..total]);
        p += 1 + digits;
    }
    assert(p <= buf.len);
    return buf[0..p];
}

/// Rounds `|x|` to `keep` significant digits into `out` and returns the decimal exponent of the
/// first digit. Zero gives `keep` zeros and exponent 0.
fn significant(x: f64, keep: u32, out: *Rounded) i32 {
    assert(keep >= 1);
    assert(keep <= 101);
    if (x == 0) {
        @memset(out.digits[0..keep], '0');
        out.len = keep;
        return 0;
    }
    var exact: Exact = undefined;
    const d = exactDigits(@abs(x), &exact);
    roundTo(d, exact.point, @intCast(keep), out);
    out.len = keep;
    return out.point - 1;
}

/// Number.prototype.toPrecision(precision) for precision 1..100. `buf` holds at least 128 bytes.
pub fn toPrecision(x: f64, precision: u8, buf: []u8) []const u8 {
    assert(precision >= 1);
    assert(precision <= 100);
    assert(buf.len >= round_cap);
    if (!std.math.isFinite(x)) return special(x, buf).?;
    var p: u32 = 0;
    if (x < 0) {
        buf[0] = '-';
        p = 1;
    }
    var r: Rounded = undefined;
    const e = significant(x, precision, &r);
    const digits = r.digits[0..precision];
    if (e < -6 or e >= precision) return buf[0..writeScientific(buf, p, digits, e)];
    if (e >= 0) {
        const lead: u32 = @intCast(e + 1);
        @memcpy(buf[p..][0..lead], digits[0..lead]);
        p += lead;
        if (lead < precision) {
            buf[p] = '.';
            @memcpy(buf[p + 1 ..][0 .. precision - lead], digits[lead..]);
            p += 1 + precision - lead;
        }
        return buf[0..p];
    }
    const zeros: u32 = @intCast(-(e + 1));
    buf[p] = '0';
    buf[p + 1] = '.';
    @memset(buf[p + 2 ..][0..zeros], '0');
    @memcpy(buf[p + 2 + zeros ..][0..precision], digits);
    p += 2 + zeros + precision;
    assert(p <= buf.len);
    return buf[0..p];
}

/// Number.prototype.toExponential(digits) for digits 0..100, or null for as many digits as the
/// shortest round-trip form needs. `buf` holds at least 128 bytes.
pub fn toExponential(x: f64, digits: ?u8, buf: []u8) []const u8 {
    assert(buf.len >= round_cap);
    if (digits) |f| assert(f <= 100);
    if (!std.math.isFinite(x)) return special(x, buf).?;
    var p: u32 = 0;
    if (x < 0) {
        buf[0] = '-';
        p = 1;
    }
    if (digits) |f| {
        var r: Rounded = undefined;
        const e = significant(x, @as(u32, f) + 1, &r);
        return buf[0..writeScientific(buf, p, r.digits[0 .. @as(u32, f) + 1], e)];
    }
    if (x == 0) return buf[0..writeScientific(buf, p, "0", 0)];
    const s = shortest(@abs(x));
    return buf[0..writeScientific(buf, p, s.digits[0..s.k], s.n - 1)];
}

fn length(text: Input) u32 {
    const n = switch (text) {
        .narrow => |s| s.len,
        .wide => |s| s.len,
    };
    assert(n <= std.math.maxInt(u32));
    return @intCast(n);
}

fn unit(text: Input, i: u32) u16 {
    assert(i < length(text));
    return switch (text) {
        .narrow => |s| s[i],
        .wide => |s| s[i],
    };
}

/// Reports whether `c` is ECMAScript WhiteSpace or a LineTerminator (12.2, 12.3).
pub fn isSpace(c: u16) bool {
    return switch (c) {
        0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A => true,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// Returns the value of `c` as a digit in base 36, or 36 or more when it is no digit.
fn digitValue(c: u16) u8 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'z' => @intCast(c - 'a' + 10),
        'A'...'Z' => @intCast(c - 'A' + 10),
        else => 255,
    };
}

/// Decimal digits collected for `std.fmt.parseFloat`: up to `parse_cap` significant digits, a
/// sticky flag for nonzero digits past them, and the point, read as `0.digits × 10^point`.
const Decimal = struct {
    digits: [parse_cap]u8 = undefined,
    len: u32 = 0,
    sticky: bool = false,
    point: i64 = 0,

    fn push(self: *Decimal, d: u8) void {
        assert(d < 10);
        if (self.len < parse_cap) {
            self.digits[self.len] = '0' + d;
            self.len += 1;
        } else if (d != 0) {
            self.sticky = true;
        }
        assert(self.len <= parse_cap);
    }

    fn intDigit(self: *Decimal, d: u8) void {
        assert(d < 10);
        if (self.len == 0 and d == 0) return;
        self.point += 1;
        self.push(d);
        assert(self.len > 0);
    }

    fn fracDigit(self: *Decimal, d: u8) void {
        assert(d < 10);
        if (self.len == 0 and d == 0) {
            self.point -= 1;
            return;
        }
        self.push(d);
        assert(self.len > 0);
    }

    fn value(self: *const Decimal, exponent: i64) f64 {
        assert(self.len <= parse_cap);
        if (self.len == 0) return 0;
        var text: [parse_cap + 32]u8 = undefined;
        text[0] = '0';
        text[1] = '.';
        @memcpy(text[2..][0..self.len], self.digits[0..self.len]);
        var p: u32 = 2 + self.len;
        if (self.sticky) {
            text[p] = '1';
            p += 1;
        }
        const e = std.math.clamp(self.point + exponent, -100_000, 100_000);
        const tail = std.fmt.bufPrint(text[p..], "e{d}", .{e}) catch unreachable;
        p += @intCast(tail.len);
        const v = std.fmt.parseFloat(f64, text[0..p]) catch unreachable;
        assert(!std.math.isNan(v));
        return v;
    }
};

const Scan = struct { end: u32, value: f64 };

fn matchInfinity(text: Input, start: u32) bool {
    const word = "Infinity";
    assert(word.len == 8);
    if (length(text) - start < word.len) return false;
    for (word, 0..) |c, i| {
        if (unit(text, start + @as(u32, @intCast(i))) != c) return false;
    }
    return true;
}

/// Scans the longest StrDecimalLiteral (7.1.4.1) at `start` and returns its end and value, or
/// null when no prefix matches.
fn scanDecimal(text: Input, start: u32) ?Scan {
    const n = length(text);
    assert(start <= n);
    var i = start;
    var negative = false;
    if (i < n and (unit(text, i) == '+' or unit(text, i) == '-')) {
        negative = unit(text, i) == '-';
        i += 1;
    }
    if (matchInfinity(text, i)) {
        return .{ .end = i + 8, .value = if (negative) -std.math.inf(f64) else std.math.inf(f64) };
    }
    var dec: Decimal = .{};
    var count: u32 = 0;
    while (i < n and digitValue(unit(text, i)) < 10) : (i += 1) {
        dec.intDigit(digitValue(unit(text, i)));
        count += 1;
    }
    if (i < n and unit(text, i) == '.') {
        const next_digit = i + 1 < n and digitValue(unit(text, i + 1)) < 10;
        if (count > 0 or next_digit) {
            i += 1;
            while (i < n and digitValue(unit(text, i)) < 10) : (i += 1) {
                dec.fracDigit(digitValue(unit(text, i)));
                count += 1;
            }
        }
    }
    if (count == 0) return null;
    var exponent: i64 = 0;
    if (i < n and (unit(text, i) == 'e' or unit(text, i) == 'E')) {
        var j = i + 1;
        var exp_negative = false;
        if (j < n and (unit(text, j) == '+' or unit(text, j) == '-')) {
            exp_negative = unit(text, j) == '-';
            j += 1;
        }
        const first = j;
        while (j < n and digitValue(unit(text, j)) < 10) : (j += 1) {
            exponent = @min(exponent * 10 + digitValue(unit(text, j)), 1_000_000_000);
        }
        if (j > first) {
            i = j;
            if (exp_negative) exponent = -exponent;
        } else {
            exponent = 0;
        }
    }
    const v = dec.value(exponent);
    assert(i > start);
    return .{ .end = i, .value = if (negative) -v else v };
}

fn trimStart(text: Input, start: u32) u32 {
    const n = length(text);
    var i = start;
    while (i < n and isSpace(unit(text, i))) i += 1;
    assert(i <= n);
    assert(i >= start);
    return i;
}

/// Returns the end of the run of digits in `radix` at `start`.
fn digitRunEnd(text: Input, start: u32, radix: u32) u32 {
    assert(radix >= 2);
    assert(radix <= 36);
    const n = length(text);
    var i = start;
    while (i < n and digitValue(unit(text, i)) < radix) i += 1;
    return i;
}

/// Returns the value of the digits in `text[start..end]`, correctly rounded, for a radix that
/// is a power of two.
fn powerOfTwoValue(text: Input, start: u32, end: u32, radix: u32) f64 {
    assert(radix & (radix - 1) == 0);
    assert(start <= end);
    var big = Big.init(0);
    var i = start;
    while (i < end) : (i += 1) {
        if (big.len > overflow_limbs) return std.math.inf(f64);
        big.mulAdd(radix, digitValue(unit(text, i)));
    }
    return big.toF64();
}

fn decimalValue(text: Input, start: u32, end: u32) f64 {
    assert(start <= end);
    var dec: Decimal = .{};
    var i = start;
    while (i < end) : (i += 1) dec.intDigit(digitValue(unit(text, i)));
    assert(dec.len <= parse_cap);
    return dec.value(0);
}

/// Accumulates as V8's `NumberParseIntHelper::HandleGenericCase` does: in parts whose
/// multiplier stays within 32 bits, each folded into the double result.
fn genericValue(text: Input, start: u32, end: u32, radix: u32) f64 {
    assert(radix >= 2);
    assert(radix <= 36);
    const max_multiplier: u32 = 0xFFFF_FFFF / 36;
    var result: f64 = 0;
    var i = start;
    while (i < end) {
        var part: u32 = 0;
        var multiplier: u32 = 1;
        while (i < end) : (i += 1) {
            const m = multiplier * radix;
            if (m > max_multiplier) break;
            part = part * radix + digitValue(unit(text, i));
            multiplier = m;
        }
        result = result * @as(f64, @floatFromInt(multiplier)) + @as(f64, @floatFromInt(part));
    }
    return result;
}

/// StringToNumber (7.1.4.1.1) on UTF-16 units or Latin-1 bytes: trims whitespace and line
/// terminators, reads "" as 0, accepts 0x, 0o, and 0b without a sign, Infinity with a sign, and
/// decimals with an exponent, and returns NaN for anything else. The result is correctly rounded.
pub fn fromString(text: Input) f64 {
    const n = length(text);
    const start = trimStart(text, 0);
    var end = n;
    while (end > start and isSpace(unit(text, end - 1))) end -= 1;
    if (start == end) return 0;
    if (end - start >= 2 and unit(text, start) == '0') {
        const radix: u32 = switch (unit(text, start + 1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (radix != 0) {
            const run = digitRunEnd(text, start + 2, radix);
            if (run == start + 2 or run != end) return std.math.nan(f64);
            return powerOfTwoValue(text, start + 2, end, radix);
        }
    }
    const scan = scanDecimal(text, start) orelse return std.math.nan(f64);
    if (scan.end != end) return std.math.nan(f64);
    assert(scan.end > start);
    return scan.value;
}

/// The global parseFloat (19.2.4): the value of the longest StrDecimalLiteral prefix after
/// leading whitespace, or NaN.
pub fn parseFloat(text: Input) f64 {
    const start = trimStart(text, 0);
    assert(start <= length(text));
    const scan = scanDecimal(text, start) orelse return std.math.nan(f64);
    assert(scan.end > start);
    return scan.value;
}

/// The global parseInt (19.2.5) with `radix` already converted by ToInt32. Radix 0 reads base
/// 10, or base 16 after a 0x prefix.
pub fn parseInt(text: Input, radix: i32) f64 {
    const n = length(text);
    var i = trimStart(text, 0);
    var negative = false;
    if (i < n and (unit(text, i) == '+' or unit(text, i) == '-')) {
        negative = unit(text, i) == '-';
        i += 1;
    }
    var r: u32 = 10;
    var strip = true;
    if (radix != 0) {
        if (radix < 2 or radix > 36) return std.math.nan(f64);
        if (radix != 16) strip = false;
        r = @intCast(radix);
    }
    const prefixed = i + 1 < n and unit(text, i) == '0' and
        (unit(text, i + 1) == 'x' or unit(text, i + 1) == 'X');
    if (strip and prefixed) {
        i += 2;
        r = 16;
    }
    const end = digitRunEnd(text, i, r);
    if (end == i) return std.math.nan(f64);
    const v = switch (r) {
        2, 4, 8, 16, 32 => powerOfTwoValue(text, i, end, r),
        10 => decimalValue(text, i, end),
        else => genericValue(text, i, end, r),
    };
    assert(v >= 0);
    return if (negative) -v else v;
}

/// ToUint32 (7.1.7): the integer part of `x` modulo 2^32, with NaN and infinities as 0.
pub fn toUint32(x: f64) u32 {
    if (!std.math.isFinite(x)) return 0;
    const m = @mod(@trunc(x), 4294967296.0);
    assert(m >= 0);
    assert(m < 4294967296.0);
    return @intFromFloat(m);
}

/// ToInt32 (7.1.6): ToUint32 read as a two's complement 32-bit integer.
pub fn toInt32(x: f64) i32 {
    const u = toUint32(x);
    const i: i32 = @bitCast(u);
    assert(@as(u32, @bitCast(i)) == u);
    return i;
}
