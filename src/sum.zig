//! The exact sum behind `Math.sumPrecise`, ported from quickjs-ng 0.18.0 (`sum_precise_add`
//! and `sum_precise_get_result` in `vendor/quickjs-ng/quickjs.c`). Every finite double is an
//! integer multiple of 2^-1074 below 2^1024, so a two's complement integer of 34 limbs holds
//! any sum of up to 2^63 of them exactly, and one rounding at the end gives the result.
//! `builtins.js` iterates the argument and passes this native an array of numbers.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "__intrinsics.sumExact", .len = 1, .f = sumExact },
};

const limbs = 34;

const State = enum { minus_zero, finite, infinity, minus_infinity, nan };

const Sum = struct {
    acc: [limbs]u64 = @splat(0),
    state: State = .minus_zero,

    fn add(s: *Sum, d: f64) void {
        const a: u64 = @bitCast(d);
        const negative = a >> 63 != 0;
        const e: u32 = @intCast((a >> 52) & 0x7ff);
        var m = a & ((@as(u64, 1) << 52) - 1);
        if (e == 0x7ff) {
            s.state = if (m != 0) .nan else infinity(s.state, negative);
            return;
        }
        if (e == 0 and m == 0) {
            if (s.state == .minus_zero and !negative) s.state = .finite;
            return;
        }
        if (s.state == .infinity or s.state == .minus_infinity or s.state == .nan) return;
        s.state = .finite;
        if (e != 0) m |= @as(u64, 1) << 52;
        const shift: u32 = if (e == 0) 0 else e - 1;
        const wide = @as(u128, m) << @intCast(shift % 64);
        const p = shift / 64;
        assert(p + 1 < limbs);
        var part: [limbs]u64 = @splat(0);
        part[p] = @truncate(wide);
        part[p + 1] = @truncate(wide >> 64);
        if (negative) s.subtract(&part) else s.plus(&part);
    }

    fn plus(s: *Sum, part: *const [limbs]u64) void {
        var carry: u1 = 0;
        for (&s.acc, part) |*x, y| {
            const r1 = @addWithOverflow(x.*, y);
            const r2 = @addWithOverflow(r1[0], carry);
            x.* = r2[0];
            carry = r1[1] | r2[1];
        }
    }

    fn subtract(s: *Sum, part: *const [limbs]u64) void {
        var borrow: u1 = 0;
        for (&s.acc, part) |*x, y| {
            const r1 = @subWithOverflow(x.*, y);
            const r2 = @subWithOverflow(r1[0], borrow);
            x.* = r2[0];
            borrow = r1[1] | r2[1];
        }
    }

    /// The sum rounded to the nearest double, ties to even.
    fn result(s: *const Sum) f64 {
        switch (s.state) {
            .minus_zero => return -0.0,
            .infinity => return std.math.inf(f64),
            .minus_infinity => return -std.math.inf(f64),
            .nan => return std.math.nan(f64),
            .finite => {},
        }
        var acc = s.acc;
        const negative = acc[limbs - 1] >> 63 != 0;
        if (negative) {
            var carry: u1 = 1;
            for (&acc) |*x| {
                const r = @addWithOverflow(~x.*, carry);
                x.* = r[0];
                carry = r[1];
            }
        }
        var n: u32 = limbs;
        while (n > 0 and acc[n - 1] == 0) n -= 1;
        // A finite sum of zero is +0, as the proposal specifies.
        if (n == 0) return 0.0;
        const sign = @as(u64, @intFromBool(negative)) << 63;
        if (n == 1 and acc[0] < (@as(u64, 1) << 52)) return @bitCast(sign | acc[0]);
        return @bitCast(sign | normal(&acc, n));
    }
};

fn infinity(state: State, negative: bool) State {
    if (state == .nan) return .nan;
    if (state == .minus_infinity and !negative) return .nan;
    if (state == .infinity and negative) return .nan;
    return if (negative) .minus_infinity else .infinity;
}

/// The exponent and mantissa bits of the magnitude in `acc[0..n]`, whose top limb is nonzero.
fn normal(acc: *const [limbs]u64, n: u32) u64 {
    assert(n > 0);
    assert(acc[n - 1] != 0);
    var p = n - 1;
    var m = acc[p];
    const shift: u32 = @clz(m);
    var e: i32 = @intCast(n * 64 - shift - 52);
    if (shift != 0) {
        m <<= @intCast(shift);
        if (p > 0) {
            p -= 1;
            const low: u6 = @intCast(64 - shift);
            const nz = acc[p] & ((@as(u64, 1) << low) - 1);
            m = m | (acc[p] >> low) | @intFromBool(nz != 0);
        }
    }
    if (m & ((1 << 10) - 1) == 0) {
        while (p > 0) {
            p -= 1;
            if (acc[p] != 0) {
                m |= 1;
                break;
            }
        }
    }
    const addend: u64 = (1 << 10) - 1 + ((m >> 11) & 1);
    const r = @addWithOverflow(m, addend);
    m = (r[0] >> 11) | (@as(u64, r[1]) << 53);
    if (m >> 53 != 0) {
        m >>= 1;
        e += 1;
    }
    if (e >= 2047) return @as(u64, 2047) << 52;
    return (@as(u64, @intCast(e)) << 52) | (m & ((@as(u64, 1) << 52) - 1));
}

/// `sumExact(list)`: the exact sum of an array of numbers, rounded once.
fn sumExact(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const list = arg(args, 0);
    assert(list.isObject() and vm.obj(list).class == .array);
    var s: Sum = .{};
    for (vm.elements(list)) |v| {
        if (!v.isNumber()) return vm.throwType("not a number", .{});
        s.add(v.asNumber());
    }
    const r = s.result();
    assert(s.state != .finite or !std.math.isNan(r));
    return Value.number(r);
}
