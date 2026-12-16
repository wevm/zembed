//! Awk's `printf` and `sprintf` formats, as gawk 5.3 prints them ("Format-Control
//! Letters" and "Modifiers for printf Formats" in the gawk manual). Each conversion takes
//! its value from the arguments in order, and a missing argument reads as empty.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const value = @import("value.zig");
const builtins = @import("../builtins.zig");
const Value = value.Value;

pub const Options = struct { convfmt: Bytes = "%.6g" };

const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: u32 = 0,
    precision: ?u32 = null,
};

/// Formats `args` with `fmt`. The result lives in `a`.
pub fn sprintf(
    a: Allocator,
    fmt: Bytes,
    args: []const Value,
    options: Options,
) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    var next: u32 = 0;
    var i: u32 = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        if (c != '%') {
            try out.append(a, c);
            assert(out.items.len > 0);
            i += 1;
            continue;
        }
        if (i + 1 < fmt.len and fmt[i + 1] == '%') {
            try out.append(a, '%');
            i += 2;
            continue;
        }
        const end = try conversion(a, &out, fmt, i, args, &next, options);
        assert(end > i);
        i = end;
    }
    assert(next <= args.len + fmt.len);
    return out.items;
}

fn takeArg(args: []const Value, next: *u32) Value {
    assert(args.len <= max_len);
    defer next.* += 1;
    return if (next.* < args.len) args[next.*] else .{};
}

fn conversion(
    a: Allocator,
    out: *std.ArrayList(u8),
    fmt: Bytes,
    at: u32,
    args: []const Value,
    next: *u32,
    options: Options,
) Allocator.Error!u32 {
    assert(fmt.len <= max_len);
    assert(args.len <= max_len);
    var spec: Spec = .{};
    var i = at + 1;
    while (i < fmt.len) : (i += 1) switch (fmt[i]) {
        '-' => spec.left = true,
        '+' => spec.plus = true,
        ' ' => spec.space = true,
        '#' => spec.alt = true,
        '0' => spec.zero = true,
        '\'' => {},
        else => break,
    };
    if (i < fmt.len and fmt[i] == '*') {
        const w = takeArg(args, next).toNum();
        if (w < 0) spec.left = true;
        spec.width = @intFromFloat(@min(@abs(w), 4096));
        i += 1;
    } else i = digits(fmt, i, &spec.width);
    if (i < fmt.len and fmt[i] == '.') {
        i += 1;
        var p: u32 = 0;
        if (i < fmt.len and fmt[i] == '*') {
            const w = takeArg(args, next).toNum();
            p = if (w < 0) 0 else @intFromFloat(@min(w, 4096));
            i += 1;
        } else i = digits(fmt, i, &p);
        spec.precision = p;
    }
    while (i < fmt.len and std.mem.findScalar(u8, "hlLqjzt", fmt[i]) != null) i += 1;
    assert(i <= fmt.len);
    if (i >= fmt.len) {
        try out.appendSlice(a, fmt[at..]);
        return @intCast(fmt.len);
    }
    const conv = fmt[i];
    if (std.mem.findScalar(u8, "cdiouxXeEfFgGs", conv) == null) {
        try out.appendSlice(a, fmt[at .. i + 1]);
        return i + 1;
    }
    const arg = takeArg(args, next);
    const body = try convert(a, spec, conv, arg, options);
    try pad(a, out, spec, conv, body);
    return i + 1;
}

fn digits(fmt: Bytes, from: u32, n: *u32) u32 {
    assert(fmt.len <= max_len);
    var i = from;
    while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
        n.* = @min(n.* *% 10 +% (fmt[i] - '0'), 4096);
    assert(i >= from);
    return i;
}

fn convert(a: Allocator, spec: Spec, conv: u8, arg: Value, options: Options) Allocator.Error!Bytes {
    assert(arg.s.len <= max_len);
    switch (conv) {
        's' => {
            const s = try value.toStr(a, arg, options.convfmt);
            const p = spec.precision orelse return s;
            return s[0..charPrefix(s, p)];
        },
        'c' => {
            if (arg.tag == .num or arg.tag == .strnum) {
                const code: u21 = @intFromFloat(@min(@max(@trunc(arg.toNum()), 0), 0x10ffff));
                if (code < 128) return a.dupe(u8, &.{@intCast(code)});
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(code, &buf) catch return a.dupe(u8, "?");
                return a.dupe(u8, buf[0..n]);
            }
            const s = try value.toStr(a, arg, options.convfmt);
            return s[0..charPrefix(s, 1)];
        },
        'd', 'i' => return integer(a, spec, arg.toNum()),
        'o', 'u', 'x', 'X' => return unsigned(a, spec, conv, arg.toNum()),
        else => return float(a, spec, conv, arg.toNum()),
    }
}

/// The length of the first `n` UTF-8 characters of `s`.
fn charPrefix(s: Bytes, n: u32) u32 {
    assert(s.len <= max_len);
    var i: u32 = 0;
    var k: u32 = 0;
    while (i < s.len and k < n) : (k += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
    }
    assert(i <= s.len);
    return i;
}

fn sign(spec: Spec, negative: bool) Bytes {
    if (negative) return "-";
    if (spec.plus) return "+";
    if (spec.space) return " ";
    return "";
}

fn integer(a: Allocator, spec: Spec, n: f64) Allocator.Error!Bytes {
    if (std.math.isNan(n) or std.math.isInf(n)) return float(a, spec, 'f', n);
    const t = @trunc(n);
    const mag = @abs(t);
    const digits_text = if (mag < 1e18)
        try a.print("{d}", .{@as(u64, @intFromFloat(mag))})
    else if (mag < 1.7e38)
        try a.print("{d}", .{@as(u128, @intFromFloat(mag))})
    else
        try a.print("{d:.0}", .{mag});
    const body = try precise(a, spec, digits_text);
    return std.mem.concat(a, u8, &.{ sign(spec, t < 0), body });
}

/// Pads digits with zeros to the precision. A zero precision prints zero as nothing.
fn precise(a: Allocator, spec: Spec, text: Bytes) Allocator.Error!Bytes {
    assert(text.len <= max_len);
    const p = spec.precision orelse return text;
    if (p == 0 and std.mem.eql(u8, text, "0")) return "";
    if (text.len >= p) return text;
    assert(text.len < p);
    const zeros = try a.alloc(u8, p - text.len);
    @memset(zeros, '0');
    return std.mem.concat(a, u8, &.{ zeros, text });
}

fn unsigned(a: Allocator, spec: Spec, conv: u8, n: f64) Allocator.Error!Bytes {
    if (std.math.isNan(n) or std.math.isInf(n)) return float(a, spec, 'f', n);
    const t = @trunc(n);
    // A negative value prints as gawk's: its two's complement in 64 bits.
    const bits: u64 = if (t < 0)
        @bitCast(@as(i64, @intFromFloat(@max(t, -9.2e18))))
    else if (t >= 1.8e19) std.math.maxInt(u64) else @intFromFloat(t);
    const text = switch (conv) {
        'o' => try a.print("{o}", .{bits}),
        'x' => try a.print("{x}", .{bits}),
        'X' => try a.print("{X}", .{bits}),
        else => try a.print("{d}", .{bits}),
    };
    const body = try precise(a, spec, text);
    if (!spec.alt or bits == 0) return body;
    if (conv == 'o') return if (body[0] == '0') body else std.mem.concat(a, u8, &.{ "0", body });
    if (conv == 'x') return std.mem.concat(a, u8, &.{ "0x", body });
    if (conv == 'X') return std.mem.concat(a, u8, &.{ "0X", body });
    return body;
}

fn float(a: Allocator, spec: Spec, conv: u8, n: f64) Allocator.Error!Bytes {
    const p = spec.precision orelse 6;
    const negative = std.math.signbit(n) and !std.math.isNan(n);
    const body = try builtins.formatFloat(a, @abs(n), conv, p, spec.alt);
    if (std.math.isNan(n)) {
        const upper = std.ascii.isUpper(conv);
        const s = if (negative) "-" else if (spec.plus) "+" else if (spec.space) " " else "";
        return std.mem.concat(a, u8, &.{ s, if (upper) "NAN" else "nan" });
    }
    return std.mem.concat(a, u8, &.{ sign(spec, negative), body });
}

fn pad(
    a: Allocator,
    out: *std.ArrayList(u8),
    spec: Spec,
    conv: u8,
    body: Bytes,
) Allocator.Error!void {
    assert(body.len <= max_len);
    const len = if (conv == 's' or conv == 'c')
        std.unicode.utf8CountCodepoints(body) catch body.len
    else
        body.len;
    if (len >= spec.width) return out.appendSlice(a, body);
    assert(len < spec.width);
    assert(len < spec.width);
    const fill = spec.width - len;
    if (spec.left) {
        try out.appendSlice(a, body);
        return out.appendNTimes(a, ' ', fill);
    }
    const numeric = conv != 's' and conv != 'c';
    const int_prec = spec.precision != null and std.mem.findScalar(u8, "diouxX", conv) != null;
    const finite = std.mem.findAny(u8, body, "ni") == null or conv == 'x';
    if (spec.zero and numeric and !int_prec and finite) {
        const s: u32 = if (body.len > 0 and (body[0] == '-' or body[0] == '+' or
            body[0] == ' ')) 1 else 0;
        const x: u32 = if (body.len > s + 1 and body[s] == '0' and
            (body[s + 1] == 'x' or body[s + 1] == 'X')) 2 else 0;
        try out.appendSlice(a, body[0 .. s + x]);
        try out.appendNTimes(a, '0', fill);
        return out.appendSlice(a, body[s + x ..]);
    }
    try out.appendNTimes(a, ' ', fill);
    try out.appendSlice(a, body);
}
