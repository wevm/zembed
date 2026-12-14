//! Numeric functions and statistics for lists and ranges, compared with CPython 3.13.5.
//! Integers stop at i64 and arithmetic rejects nonfinite values. Mean uses a bounded
//! expansion instead of an unbounded rational sum. Empty lists raise ValueError.

const std = @import("std");
const value = @import("../value.zig");
const Value = value.Value;
const Error = value.Error;

const Op = enum {
    acos,
    asin,
    atan,
    atan2,
    ceil,
    cos,
    degrees,
    exp,
    fabs,
    factorial,
    floor,
    gcd,
    isfinite,
    log,
    log10,
    log2,
    radians,
    sin,
    sqrt,
    tan,
    trunc,
};

/// Dispatch a positional call. Only median needs a temporary copy of its input.
pub fn call(ctx: anytype, module: []const u8, name: []const u8, args: []const Value) Error!Value {
    try ctx.charge(1);
    if (std.mem.eql(u8, module, "statistics")) {
        const median = std.mem.eql(u8, name, "median");
        if (!median and !std.mem.eql(u8, name, "mean")) return error.AttributeError;
        if (args.len != 1) return error.TypeError;
        if (args[0] == .range) return midpoint(args[0].range, median);
        if (args[0] != .list) return error.TypeError;
        const items = args[0].list;
        if (items.len == 0) return error.ValueError;
        try ctx.charge(items.len);
        if (!median) return mean(ctx, items);
        return middle(ctx, items);
    }
    if (!std.mem.eql(u8, module, "math")) return error.AttributeError;
    const op = std.meta.stringToEnum(Op, name) orelse return error.AttributeError;
    if (op == .gcd) {
        try ctx.charge(args.len);
        var result: u64 = 0;
        for (args) |arg| {
            const n = @abs(try integer(arg));
            if (n != 0) result = std.math.gcd(result, n);
        }
        return .{ .int = std.math.cast(i64, result) orelse return error.OverflowError };
    }
    if (args.len == 2 and op == .atan2) {
        return checked(std.math.atan2(try finite(args[0]), try finite(args[1])));
    }
    if (args.len == 2 and op == .log) {
        const x = try finite(args[0]);
        const base = try finite(args[1]);
        if (x <= 0 or base <= 0) return error.ValueError;
        if (base == 1) return error.ZeroDivisionError;
        return checked(@log(x) / @log(base));
    }
    if (args.len != 1 or op == .atan2) return error.TypeError;
    const arg = args[0];
    if (op == .factorial) {
        var n = try integer(arg);
        if (n < 0) return error.ValueError;
        if (n > 20) return error.OverflowError;
        try ctx.charge(@intCast(n));
        var result: i64 = 1;
        while (n > 1) : (n -= 1) result *= n;
        return .{ .int = result };
    }
    if (op == .isfinite and arg == .float) return .{ .boolean = std.math.isFinite(arg.float) };
    return unary(op, arg);
}

fn integer(arg: Value) Error!i64 {
    return switch (arg) {
        .boolean => @intFromBool(arg.boolean),
        .int => arg.int,
        else => error.TypeError,
    };
}

fn finite(arg: Value) Error!f64 {
    if (arg != .float) return @floatFromInt(try integer(arg));
    if (!std.math.isFinite(arg.float)) return error.ValueError;
    return arg.float;
}

fn checked(x: f64) Error!Value {
    if (std.math.isNan(x)) return error.ValueError;
    if (!std.math.isFinite(x)) return error.OverflowError;
    return .{ .float = x };
}

fn unary(op: Op, arg: Value) Error!Value {
    const x = try finite(arg);
    return checked(switch (op) {
        .atan2, .factorial, .gcd => unreachable,
        .isfinite => return .{ .boolean = true },
        .ceil, .floor, .trunc => {
            if (arg != .float) return .{ .int = try integer(arg) };
            if (x < -0x1p63 or x >= 0x1p63) return error.OverflowError;
            const rounded = switch (op) {
                .ceil => @ceil(x),
                .floor => @floor(x),
                else => @trunc(x),
            };
            return .{ .int = @intFromFloat(rounded) };
        },
        .log => if (x > 0) @log(x) else return error.ValueError,
        .log2, .log10 => blk: {
            if (x <= 0) return error.ValueError;
            // Normalize subnormal mantissas before extracting the exponent.
            const shift: f64 = if (x < std.math.floatMin(f64)) 54 else 0;
            const normal = if (shift == 0) x else x * 0x1p54;
            if (op == .log2) break :blk @log2(normal) - shift;
            break :blk @log10(normal) - shift * @log10(@as(f64, 2));
        },
        .acos => std.math.acos(x),
        .asin => std.math.asin(x),
        .atan => std.math.atan(x),
        .cos => @cos(x),
        .degrees => std.math.radiansToDegrees(x),
        .exp => @exp(x),
        .fabs => @abs(x),
        .radians => std.math.degreesToRadians(x),
        .sin => @sin(x),
        .sqrt => if (x >= 0) @sqrt(x) else return error.ValueError,
        .tan => @tan(x),
    });
}

// The endpoints determine both statistics, even for a descending range.
fn midpoint(range: value.Range, median: bool) Error!Value {
    const start: i128 = range.start;
    const distance = range.stop - start;
    if (range.step == 0 or distance == 0) return error.ValueError;
    if ((distance > 0) != (range.step > 0)) return error.ValueError;
    const steps = @divTrunc(distance - std.math.sign(distance), range.step);
    std.debug.assert(steps >= 0);
    const last = start + steps * range.step;
    std.debug.assert(last != range.stop);
    const total = start + last;
    if (if (median) @rem(steps, 2) == 0 else @rem(total, 2) == 0) {
        return .{ .int = @intCast(@divExact(total, 2)) };
    }
    return checked(@as(f64, @floatFromInt(total)) / 2);
}

fn mean(ctx: anytype, items: []const Value) Error!Value {
    std.debug.assert(items.len != 0);
    var integers: i128 = 0;
    var floating = false;
    for (items) |item| {
        if (item == .float) {
            floating = true;
        } else integers += try integer(item);
    }
    const count: i128 = items.len;
    if (!floating and @rem(integers, count) == 0) {
        return .{ .int = @intCast(@divExact(integers, count)) };
    }

    // Each non-overlapping partial retains the rounding error of a larger term. A single
    // compensation term can lose a small residual when two different scales cancel.
    var partials: [128]f128 = undefined;
    partials[0] = @floatFromInt(integers);
    var used: u32 = 1;
    for (items) |item| {
        if (item != .float) continue;
        try ctx.charge(used);
        var x: f128 = try finite(item);
        var keep: u32 = 0;
        for (partials[0..used]) |term| {
            var y = term;
            if (@abs(x) < @abs(y)) std.mem.swap(f128, &x, &y);
            const high = x + y;
            const low = y - (high - x);
            if (low != 0) {
                partials[keep] = low;
                keep += 1;
            }
            x = high;
        }
        if (keep == partials.len) return error.LimitExceeded;
        partials[keep] = x;
        used = keep + 1;
    }
    var sum: f128 = 0;
    for (partials[0..used]) |term| sum += term;
    return checked(@floatCast(sum / @as(f128, @floatFromInt(count))));
}

fn orderedNumber(item: Value) f128 {
    if (item == .float) return item.float;
    return @floatFromInt(integer(item) catch unreachable);
}

fn less(_: void, a: Value, b: Value) bool {
    return orderedNumber(a) < orderedNumber(b);
}

fn middle(ctx: anytype, items: []const Value) Error!Value {
    std.debug.assert(items.len != 0);
    const levels = 1 + @as(u64, std.math.log2_int(u64, items.len));
    try ctx.charge(items.len *| levels);
    for (items) |item| _ = try finite(item);
    const copy = try ctx.alloc.dupe(Value, items);
    defer ctx.alloc.free(copy);
    std.mem.sort(Value, copy, {}, less);
    const mid = items.len / 2;
    if (items.len % 2 != 0) return copy[mid];
    std.debug.assert(mid > 0);
    const a = copy[mid - 1];
    const b = copy[mid];
    if (a == .float or b == .float) return checked((try finite(a) + try finite(b)) / 2);
    return checked(@floatCast((orderedNumber(a) + orderedNumber(b)) / 2));
}
