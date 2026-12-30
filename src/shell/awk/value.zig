//! Awk values and their conversions, as POSIX.1-2024 awk ("Expressions in awk") and
//! gawk 5.3 define them: numbers, strings, and strnums, the strings from input that look
//! numeric and so compare as numbers.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const lex = @import("lex.zig");
const format = @import("format.zig");

pub const Tag = enum(u8) { uninit, num, str, strnum };

pub const Value = struct {
    tag: Tag = .uninit,
    n: f64 = 0,
    s: Bytes = "",

    pub fn num(n: f64) Value {
        return .{ .tag = .num, .n = n };
    }

    pub fn str(s: Bytes) Value {
        assert(s.len <= max_len);
        return .{ .tag = .str, .s = s };
    }

    /// A string from input: a strnum when it looks numeric.
    pub fn input(s: Bytes) Value {
        assert(s.len <= max_len);
        const n = lex.wholeNumber(s) orelse return .{ .tag = .str, .s = s };
        return .{ .tag = .strnum, .s = s, .n = n };
    }

    pub fn toNum(v: Value) f64 {
        assert(v.s.len <= max_len);
        return switch (v.tag) {
            .uninit => 0,
            .num, .strnum => v.n,
            .str => lex.prefixNumber(v.s),
        };
    }

    pub fn truthy(v: Value) bool {
        assert(v.s.len <= max_len);
        return switch (v.tag) {
            .uninit => false,
            .num => v.n != 0,
            .strnum => v.n != 0,
            .str => v.s.len > 0,
        };
    }

    /// Whether the value compares as a number.
    pub fn numeric(v: Value) bool {
        assert(v.s.len <= max_len);
        return v.tag != .str;
    }
};

/// Converts a value to a string. A number with an integral value prints as an integer,
/// and any other with `fmt` (CONVFMT, or OFMT for output).
pub fn toStr(a: Allocator, v: Value, fmt: Bytes) Allocator.Error!Bytes {
    assert(v.s.len <= max_len);
    assert(fmt.len <= max_len);
    return switch (v.tag) {
        .uninit => "",
        .str, .strnum => v.s,
        .num => numStr(a, v.n, fmt),
    };
}

/// The decimal names of the whole numbers below `index_names.len`, which keys and output
/// use without formatting or a copy.
pub const index_names = blk: {
    @setEvalBranchQuota(200_000);
    var names: [256][]const u8 = undefined;
    for (&names, 0..) |*name, k| name.* = std.fmt.comptimePrint("{d}", .{k});
    break :blk names;
};

pub fn numStr(a: Allocator, n: f64, fmt: Bytes) Allocator.Error!Bytes {
    assert(fmt.len <= max_len);
    if (n >= 0 and n < index_names.len and n == @trunc(n)) return index_names[@intFromFloat(n)];
    if (std.math.isNan(n)) return if (std.math.signbit(n)) "-nan" else "+nan";
    if (std.math.isInf(n)) return if (n < 0) "-inf" else "+inf";
    if (n == @trunc(n)) {
        if (@abs(n) < 1e18) return a.print("{d}", .{@as(i64, @intFromFloat(n))});
        if (@abs(n) < 1.7e38) {
            const mag: u128 = @intFromFloat(@abs(n));
            return a.print("{s}{d}", .{ if (n < 0) "-" else "", mag });
        }
        return a.print("{d:.0}", .{n});
    }
    return format.sprintf(a, fmt, &.{Value.num(n)}, .{});
}

/// What `compare` returns for a NaN, which is not less than, equal to or greater than a value.
pub const unordered: i32 = 2;

/// Compares two values as awk does: numerically when both are numeric, else as strings
/// converted with CONVFMT. Returns -1, 0 or 1, or `unordered` when a number is NaN.
pub fn compare(a: Allocator, x: Value, y: Value, convfmt: Bytes) Allocator.Error!i32 {
    assert(x.s.len <= max_len);
    assert(convfmt.len <= max_len);
    if (x.numeric() and y.numeric()) {
        const p = x.toNum();
        const q = y.toNum();
        if (p < q) return -1;
        if (p > q) return 1;
        return if (p == q) 0 else unordered;
    }
    const s = try toStr(a, x, convfmt);
    const t = try toStr(a, y, convfmt);
    return switch (std.mem.order(u8, s, t)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}
