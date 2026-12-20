//! Exact decimals for Intl.NumberFormat and Intl.PluralRules (ECMA-402 15.5.3,
//! ToIntlMathematicalValue, and 15.5.8 to 15.5.10, the rounding). A number arrives as its
//! shortest round-trip text, and a BigInt or string as its digits, so no value loses
//! precision before rounding.
//!
//! A value keeps at most `max_digits` significant digits. Digits past that only matter as a
//! nonzero tail, which `sticky` records, so every rounding mode still rounds correctly.
//!
//! Ported from djs's `number.rs` (nanocode 3696f9d0, MIT or Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;

pub const max_digits = 1200;

pub const Mode = enum(u8) { ceil, floor, expand, trunc, half_ceil, half_floor, half_expand, half_trunc, half_even };

pub const mode_names = [_][]const u8{ "ceil", "floor", "expand", "trunc", "halfCeil", "halfFloor", "halfExpand", "halfTrunc", "halfEven" };

pub fn modeOf(name: []const u8) Mode {
    for (mode_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @fromBackingInt(@intCast(i));
    return .half_expand;
}

/// The value digits × 10^(exp - len), with no leading or trailing zero digit. Zero has no digits.
pub const Dec = struct {
    neg: bool = false,
    len: u32 = 0,
    exp: i32 = 0,
    sticky: bool = false,
    d: [max_digits]u8 = undefined,

    pub fn isZero(x: *const Dec) bool {
        return x.len == 0;
    }

    pub fn digit(x: *const Dec, i: i64) u8 {
        if (i < 0 or i >= x.len) return 0;
        return x.d[@intCast(i)];
    }

    /// Drops trailing and leading zeros, so the digits stay canonical.
    pub fn trim(x: *Dec) void {
        while (x.len > 0 and x.d[x.len - 1] == 0) x.len -= 1;
        var lead: u32 = 0;
        while (lead < x.len and x.d[lead] == 0) lead += 1;
        if (lead > 0) {
            std.mem.copyForwards(u8, x.d[0 .. x.len - lead], x.d[lead..x.len]);
            x.len -= lead;
            x.exp -= @intCast(lead);
        }
        if (x.len == 0) x.exp = 0;
        assert(x.len == 0 or x.d[0] != 0);
        assert(x.len == 0 or x.d[x.len - 1] != 0);
    }

    fn push(x: *Dec, v: u8) void {
        assert(v < 10);
        if (x.len == max_digits) {
            if (v != 0) x.sticky = true;
            return;
        }
        x.d[x.len] = v;
        x.len += 1;
    }
};

pub const Num = union(enum) { nan, inf: bool, dec: Dec };

fn jsSpace(c: u21) bool {
    return switch (c) {
        '\t', '\n', 0xb, 0xc, '\r', ' ', 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        0x2000...0x200a => true,
        else => false,
    };
}

fn trimSpace(s: []const u8) []const u8 {
    var start: u32 = 0;
    var end: u32 = @intCast(s.len);
    while (start < end) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + n > end) break;
        const c = std.unicode.utf8Decode(s[start..][0..n]) catch break;
        if (!jsSpace(c)) break;
        start += n;
    }
    while (end > start) {
        var b = end - 1;
        while (b > start and s[b] & 0xc0 == 0x80) b -= 1;
        const c = std.unicode.utf8Decode(s[b..end]) catch break;
        if (!jsSpace(c)) break;
        end = b;
    }
    assert(start <= end);
    return s[start..end];
}

/// ToIntlMathematicalValue of a string as V8 reads it: a StringNumericLiteral (whitespace,
/// 0x, 0o and 0b integers, Infinity) whose decimal value stays exact, except that a value
/// past the double range is ±∞. A number arrives as its shortest text, and -0 as "-0".
pub fn parse(out: *Num, s: []const u8) void {
    const t = trimSpace(s);
    out.* = .{ .dec = .{} };
    if (t.len == 0) return;
    if (t.len > 2 and t[0] == '0') {
        const radix: u8 = switch (t[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (radix != 0) return parseRadix(out, t[2..], radix);
    }
    var body = t;
    var neg = false;
    if (body[0] == '-' or body[0] == '+') {
        neg = body[0] == '-';
        body = body[1..];
    }
    if (std.mem.eql(u8, body, "Infinity")) {
        out.* = .{ .inf = neg };
        return;
    }
    parseDecimal(out, body, neg);
}

fn parseRadix(out: *Num, digits: []const u8, radix: u8) void {
    // Exact integer: decimal digits, least significant first, then reversed.
    var x = &out.dec;
    for (digits) |c| {
        const v = std.fmt.charToDigit(c, radix) catch {
            out.* = .nan;
            return;
        };
        var carry: u32 = v;
        var i: u32 = 0;
        while (i < x.len) : (i += 1) {
            const y = @as(u32, x.d[i]) * radix + carry;
            x.d[i] = @intCast(y % 10);
            carry = y / 10;
        }
        while (carry > 0 and x.len < max_digits) {
            x.d[x.len] = @intCast(carry % 10);
            x.len += 1;
            carry /= 10;
        }
    }
    std.mem.reverse(u8, x.d[0..x.len]);
    x.exp = @intCast(x.len);
    x.trim();
    assert(!x.neg);
}

fn parseDecimal(out: *Num, body: []const u8, neg: bool) void {
    const e_at = std.mem.indexOfAny(u8, body, "eE");
    const mant = body[0 .. e_at orelse body.len];
    var e: i64 = 0;
    if (e_at) |at| {
        var x = body[at + 1 ..];
        var eneg = false;
        if (x.len > 0 and (x[0] == '-' or x[0] == '+')) {
            eneg = x[0] == '-';
            x = x[1..];
        }
        if (x.len == 0) return setNan(out);
        for (x) |c| {
            if (!std.ascii.isDigit(c)) return setNan(out);
            e = @min(e * 10 + (c - '0'), 1 << 40);
        }
        if (eneg) e = -e;
    }
    const dot = std.mem.indexOfScalar(u8, mant, '.');
    const ip = mant[0 .. dot orelse mant.len];
    const fp = if (dot) |d| mant[d + 1 ..] else "";
    if (ip.len == 0 and fp.len == 0) return setNan(out);
    var x = &out.dec;
    x.neg = neg;
    for ([_][]const u8{ ip, fp }) |part| for (part) |c| {
        if (!std.ascii.isDigit(c)) return setNan(out);
        x.push(c - '0');
    };
    // Leading zeros count in the exponent before trim removes them.
    x.exp = @intCast(std.math.clamp(@as(i64, @intCast(ip.len)) + e, -(1 << 30), 1 << 30));
    x.trim();
    if (!x.isZero() and x.exp > 309) out.* = .{ .inf = neg };
    if (!x.isZero() and x.exp == 309 and pastDoubleRange(x)) out.* = .{ .inf = neg };
}

fn setNan(out: *Num) void {
    out.* = .nan;
}

/// Whether a 309-digit integer part reaches past the largest double, read as the nearest one.
fn pastDoubleRange(x: *const Dec) bool {
    assert(x.exp == 309);
    var buf: [400]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll("0.") catch return false;
    var i: u32 = 0;
    while (i < x.len and i < 380) : (i += 1) w.writeByte('0' + x.d[i]) catch return false;
    w.writeAll("e309") catch return false;
    const v = std.fmt.parseFloat(f64, w.buffered()) catch return true;
    return std.math.isInf(v);
}

fn roundUp(x: *const Dec, keep: i64, mode: Mode) bool {
    const k: u32 = @intCast(@max(keep, 0));
    var nonzero = x.sticky;
    var i: u32 = k;
    while (i < x.len) : (i += 1) nonzero = nonzero or x.d[i] != 0;
    if (!nonzero) return false;
    const first = x.digit(k);
    var rest = x.sticky;
    i = k + 1;
    while (i < x.len) : (i += 1) rest = rest or x.d[i] != 0;
    const more = first > 5 or (first == 5 and rest);
    const half = first == 5 and !rest;
    const odd = k > 0 and x.digit(k - 1) % 2 == 1;
    return switch (mode) {
        .ceil => !x.neg,
        .floor => x.neg,
        .expand => true,
        .trunc => false,
        else => if (more) true else if (!half) false else switch (mode) {
            .half_ceil => !x.neg,
            .half_floor => x.neg,
            .half_trunc => false,
            .half_even => odd,
            else => true,
        },
    };
}

/// `x` rounded to its first `keep` significant digits (keep may be zero or negative).
pub fn roundAt(r: *Dec, x: *const Dec, keep_in: i64, mode: Mode) void {
    r.* = x.*;
    var keep = keep_in;
    if (keep < 0) {
        // Pad with leading zeros so the kept digits start before the value.
        const pad: u32 = @intCast(@min(-keep, max_digits));
        if (r.len + pad > max_digits) {
            r.sticky = r.sticky or r.len > 0;
            r.len = 0;
        } else {
            std.mem.copyBackwards(u8, r.d[pad .. pad + r.len], r.d[0..r.len]);
            @memset(r.d[0..pad], 0);
            r.len += pad;
        }
        r.exp += @intCast(pad);
        keep = 0;
    }
    if (keep >= r.len and !r.sticky) return r.trim();
    const up = roundUp(r, keep, mode);
    r.len = @intCast(@min(keep, r.len));
    r.sticky = false;
    if (up) increment(r);
    r.trim();
    assert(!r.sticky);
}

fn increment(r: *Dec) void {
    var i = r.len;
    while (true) {
        if (i == 0) {
            if (r.len == max_digits) r.len -= 1;
            std.mem.copyBackwards(u8, r.d[1 .. r.len + 1], r.d[0..r.len]);
            r.d[0] = 1;
            r.len += 1;
            r.exp += 1;
            return;
        }
        i -= 1;
        if (r.d[i] == 9) {
            r.d[i] = 0;
        } else {
            r.d[i] += 1;
            return;
        }
    }
}

/// x × k for a small k.
fn mulSmall(r: *Dec, x: *const Dec, k: u32) void {
    assert(k > 0);
    r.* = .{ .neg = x.neg, .exp = x.exp, .sticky = x.sticky };
    var tmp: [max_digits + 8]u8 = undefined;
    var n: u32 = 0;
    var carry: u32 = 0;
    var i = x.len;
    while (i > 0) {
        i -= 1;
        const v = @as(u32, x.d[i]) * k + carry;
        tmp[n] = @intCast(v % 10);
        n += 1;
        carry = v / 10;
    }
    while (carry > 0) {
        tmp[n] = @intCast(carry % 10);
        n += 1;
        carry /= 10;
        r.exp += 1;
    }
    std.mem.reverse(u8, tmp[0..n]);
    const keep = @min(n, max_digits);
    @memcpy(r.d[0..keep], tmp[0..keep]);
    r.len = keep;
    r.trim();
}

/// x rounded to a multiple of inc × 10^-fd (inc is 1, 2, 5, 10, 20, 25, 50, … 5000).
pub fn roundIncrement(r: *Dec, x: *const Dec, fd: i32, inc: u32, mode: Mode) void {
    if (x.isZero()) {
        r.* = x.*;
        return;
    }
    // x / inc = x × (10^z / inc) / 10^z, with 10^z / inc an integer for inc = a × 10^k.
    var a = inc;
    var k: i32 = 0;
    while (a % 10 == 0) : (k += 1) a /= 10;
    const mul: u32, const z: i32 = switch (a) {
        2 => .{ 5, 1 },
        5 => .{ 2, 1 },
        25 => .{ 4, 2 },
        else => .{ 1, 0 },
    };
    var q: Dec = undefined;
    mulSmall(&q, x, mul);
    q.exp += fd - z - k;
    var rounded: Dec = undefined;
    roundAt(&rounded, &q, q.exp, mode);
    if (rounded.isZero()) {
        r.* = rounded;
        return;
    }
    mulSmall(r, &rounded, inc);
    r.exp -= fd;
    assert(!r.isZero());
}

/// The digits and how many fraction digits ECMA-402's rounding settled on.
pub const Rounded = struct {
    dec: Dec = .{},
    min_frac: i32 = 0,
    min_int: i32 = 1,

    /// The count of fraction digits shown: the value's own, or the minimum.
    pub fn visible(r: *const Rounded) u32 {
        const own = @as(i64, r.dec.len) - r.dec.exp;
        return @intCast(@max(@max(own, r.min_frac), 0));
    }
};

pub const Digits = struct {
    min_int: u32 = 1,
    min_fd: u32 = 0,
    max_fd: u32 = 3,
    min_sd: u32 = 1,
    max_sd: u32 = 21,
    kind: Kind = .fraction,
    inc: u32 = 1,

    pub const Kind = enum { fraction, significant, more, less };
};

/// ECMA-402 FormatNumericToString's rounding of `x` (15.5.3).
pub fn round(out: *Rounded, x: *const Dec, g: Digits, mode: Mode, strip: bool) void {
    var by_fd: Rounded = .{ .min_int = @intCast(g.min_int) };
    var by_sd: Rounded = .{ .min_int = @intCast(g.min_int) };
    if (g.kind != .significant) {
        if (g.inc > 1) {
            roundIncrement(&by_fd.dec, x, @intCast(g.max_fd), g.inc, mode);
        } else roundAt(&by_fd.dec, x, @as(i64, x.exp) + g.max_fd, mode);
        by_fd.min_frac = @intCast(g.min_fd);
    }
    if (g.kind != .fraction) {
        roundAt(&by_sd.dec, x, g.max_sd, mode);
        const lead: i32 = if (by_sd.dec.isZero()) 1 else by_sd.dec.exp;
        by_sd.min_frac = @as(i32, @intCast(g.min_sd)) - lead;
    }
    const pick_sd = switch (g.kind) {
        .fraction => false,
        .significant => true,
        // ECMA-402 15.5.3 step 8 compares the rounding magnitudes: e - p + 1 for the
        // significant digits and -f for the fraction digits.
        .more, .less => blk: {
            const e: i64 = if (by_sd.dec.isZero()) 0 else @as(i64, by_sd.dec.exp) - 1;
            const sd_magnitude = e - @as(i64, g.max_sd) + 1;
            const fd_magnitude = -@as(i64, g.max_fd);
            break :blk (g.kind == .more) == (sd_magnitude <= fd_magnitude);
        },
    };
    out.* = if (pick_sd) by_sd else by_fd;
    if (strip and out.dec.len <= @max(out.dec.exp, 0)) out.min_frac = 0;
    out.min_frac = @max(out.min_frac, 0);
    assert(out.min_frac >= 0);
}
