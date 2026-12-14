//! Scalar and one-dimensional numeric operations. Lists represent arrays without dtype metadata.
//! Floating reductions run left to right, so rounding can differ from pairwise reductions.

const std = @import("std");
const value = @import("../value.zig");
const Value = value.Value;
const Error = value.Error;
const Op = enum { array, add, multiply, sum, dot };

/// The context owns result lists. Scalars need no allocation.
pub fn call(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    try ctx.charge(1);
    const op = std.meta.stringToEnum(Op, name) orelse return error.AttributeError;
    const unary = op == .array or op == .sum;
    if (args.len != @as(u32, if (unary) 1 else 2)) return error.TypeError;
    const a = if (args[0] == .list) args[0].list else args[0..1];
    const b = if (unary) args[0..0] else if (args[1] == .list) args[1].list else args[1..2];

    try ctx.charge(a.len + b.len);
    const dot = op == .dot and args[0] == .list and args[1] == .list;
    // Check both tags together. Empty vectors promote to float, and a type
    // miss keeps the general promotion rules and error order.
    if (dot and a.len == b.len and a.len != 0) {
        for (a, b) |x, y| {
            if (x != .int or y != .int) break;
        } else {
            try ctx.charge(a.len);
            var total: i64 = 0;
            for (a, b) |x, y| total +%= x.int *% y.int;
            return .{ .int = total };
        }
    }
    var floating = a.len == 0 or (!unary and b.len == 0);
    var integer = op == .sum;
    for ([_][]const Value{ a, b }) |items| {
        for (items) |item| switch (item) {
            .float => floating = true,
            .int => integer = true,
            .boolean => {},
            else => return error.TypeError,
        };
    }

    const scalar = args[0] != .list and (unary or args[1] != .list);
    if (dot and a.len != b.len) return error.ValueError;
    if (!unary and a.len != b.len and a.len != 1 and b.len != 1) return error.ValueError;
    const len = if (!unary and a.len == 1) b.len else a.len;
    if (len > std.math.maxInt(u32)) return error.LimitExceeded;
    try ctx.charge(len);
    const reduce = dot or op == .sum;
    const out = try ctx.alloc.alloc(Value, if (reduce or scalar) 0 else len);
    const work: Work = .{
        .op = op,
        .a = a,
        .b = b,
        .len = @intCast(len),
        .reduce = reduce,
        .out = out,
    };
    if (floating) return work.run(f64);
    if (integer) return work.run(i64);
    return work.run(bool);
}

const Work = struct {
    op: Op,
    a: []const Value,
    b: []const Value,
    len: u32,
    reduce: bool,
    out: []Value,

    fn run(self: Work, comptime T: type) Value {
        if (self.a.len != self.len) std.debug.assert(self.a.len == 1);
        if (self.out.len != 0) std.debug.assert(self.out.len == self.len);
        var total: T = if (T == bool) false else 0;
        for (0..self.len) |i| {
            const a = number(T, self.a[if (self.a.len == 1) 0 else i]);
            const result = switch (self.op) {
                .array, .sum => a,
                .add, .multiply, .dot => blk: {
                    const b = number(T, self.b[if (self.b.len == 1) 0 else i]);
                    if (self.op == .add) break :blk plus(T, a, b);
                    if (T == bool) break :blk a and b;
                    if (T == i64) break :blk a *% b;
                    break :blk a * b;
                },
            };
            if (self.reduce) {
                total = plus(T, total, result);
            } else if (self.out.len == 0) {
                return boxed(result);
            } else self.out[i] = boxed(result);
        }
        return if (self.reduce) boxed(total) else .{ .list = self.out };
    }
};

fn plus(comptime T: type, a: T, b: T) T {
    if (T == bool) return a or b;
    if (T == i64) return a +% b;
    return a + b;
}

fn number(comptime T: type, item: Value) T {
    if (T == bool) return item.boolean;
    if (item == .float) return if (T == f64) item.float else unreachable;
    const n = if (item == .int) item.int else @as(i64, @intFromBool(item.boolean));
    return if (T == f64) @floatFromInt(n) else n;
}

fn boxed(n: anytype) Value {
    return switch (@TypeOf(n)) {
        bool => .{ .boolean = n },
        i64 => .{ .int = n },
        f64 => .{ .float = n },
        else => unreachable,
    };
}
