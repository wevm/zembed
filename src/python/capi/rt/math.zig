//! The C math functions that neither compiler-rt nor musl's remaining sources in Zig's tree
//! define, written on `std.math` as Zig's own libc writes them. The C runtime links this
//! object beside musl, so `<math.h>` resolves on every target.

const std = @import("std");
const math = std.math;
const ld = c_longdouble;

export fn acos(x: f64) f64 {
    return math.acos(x);
}

export fn acosf(x: f32) f32 {
    return math.acos(x);
}

export fn acoshf(x: f32) f32 {
    return math.acosh(x);
}

export fn asin(x: f64) f64 {
    return math.asin(x);
}

export fn atan(x: f64) f64 {
    return math.atan(x);
}

export fn atanf(x: f32) f32 {
    return math.atan(x);
}

/// Returns atan at double precision, since `std.math.atan` takes only f32 and f64.
export fn atanl(x: ld) ld {
    return math.atan(@as(f64, @floatCast(x)));
}

export fn cbrt(x: f64) f64 {
    return math.cbrt(x);
}

export fn cbrtf(x: f32) f32 {
    return math.cbrt(x);
}

export fn copysign(x: f64, y: f64) f64 {
    return math.copysign(x, y);
}

export fn copysignf(x: f32, y: f32) f32 {
    return math.copysign(x, y);
}

export fn copysignl(x: ld, y: ld) ld {
    return math.copysign(x, y);
}

export fn cosh(x: f64) f64 {
    return math.cosh(x);
}

export fn coshf(x: f32) f32 {
    return math.cosh(x);
}

export fn exp10(x: f64) f64 {
    return math.pow(f64, 10.0, x);
}

export fn exp10f(x: f32) f32 {
    return math.pow(f32, 10.0, x);
}

fn fdimOf(comptime T: type, x: T, y: T) T {
    if (math.isNan(x)) return x;
    if (math.isNan(y)) return y;
    return if (x > y) x - y else 0;
}

export fn fdim(x: f64, y: f64) f64 {
    return fdimOf(f64, x, y);
}

export fn fdimf(x: f32, y: f32) f32 {
    return fdimOf(f32, x, y);
}

export fn fdiml(x: ld, y: ld) ld {
    return fdimOf(ld, x, y);
}

/// Splits x into a significand in [0.5, 1) and a power of two. C leaves the exponent of a NaN
/// unspecified, and this stores 0 so the int is defined.
fn frexpOf(comptime T: type, x: T, e: *c_int) T {
    if (math.isNan(x)) {
        e.* = 0;
        return x;
    }
    const r = math.frexp(x);
    e.* = r.exponent;
    return r.significand;
}

export fn frexp(x: f64, e: *c_int) f64 {
    return frexpOf(f64, x, e);
}

export fn frexpf(x: f32, e: *c_int) f32 {
    return frexpOf(f32, x, e);
}

export fn frexpl(x: ld, e: *c_int) ld {
    return frexpOf(ld, x, e);
}

export fn hypot(x: f64, y: f64) f64 {
    return math.hypot(x, y);
}

export fn hypotf(x: f32, y: f32) f32 {
    return math.hypot(x, y);
}

export fn hypotl(x: ld, y: ld) ld {
    return math.hypot(x, y);
}

export fn log1p(x: f64) f64 {
    return math.log1p(x);
}

export fn log1pf(x: f32) f32 {
    return math.log1p(x);
}

export fn lrint(x: f64) c_long {
    return @intFromFloat(rint(x));
}

export fn lrintf(x: f32) c_long {
    return @intFromFloat(rintf(x));
}

export fn lrintl(x: ld) c_long {
    return @intFromFloat(rintl(x));
}

export fn lround(x: f64) c_long {
    return @intFromFloat(@round(x));
}

export fn lroundf(x: f32) c_long {
    return @intFromFloat(@round(x));
}

export fn lroundl(x: ld) c_long {
    return @intFromFloat(@round(x));
}

/// Splits x into its integer and fraction, both with x's sign, as C's modf does for
/// infinities, NaN and negative zero.
fn modfOf(comptime T: type, x: T, ipart: *T) T {
    if (math.isInf(x)) {
        ipart.* = x;
        return math.copysign(@as(T, 0.0), x);
    }
    if (math.isNan(x)) {
        ipart.* = x;
        return x;
    }
    const r = math.modf(x);
    ipart.* = r.ipart;
    return math.copysign(r.fpart, x);
}

export fn modf(x: f64, ipart: *f64) f64 {
    return modfOf(f64, x, ipart);
}

export fn modff(x: f32, ipart: *f32) f32 {
    return modfOf(f32, x, ipart);
}

export fn modfl(x: ld, ipart: *ld) ld {
    return modfOf(ld, x, ipart);
}

export fn nan(_: [*:0]const u8) f64 {
    return math.nan(f64);
}

export fn nanf(_: [*:0]const u8) f32 {
    return math.nan(f32);
}

export fn nanl(_: [*:0]const u8) ld {
    return math.nan(ld);
}

/// Rounds to the nearest integer, ties to even, which is the only rounding mode a cell has.
fn rintOf(comptime T: type, x: T) T {
    const toint: T = 1.0 / math.floatEps(T);
    if (!(@abs(x) < toint)) return x;
    const y = if (math.signbit(x)) x - toint + toint else x + toint - toint;
    return if (y == 0) math.copysign(@as(T, 0.0), x) else y;
}

export fn rint(x: f64) f64 {
    return rintOf(f64, x);
}

export fn rintf(x: f32) f32 {
    return rintOf(f32, x);
}

export fn rintl(x: ld) ld {
    return rintOf(ld, x);
}

export fn tanh(x: f64) f64 {
    return math.tanh(x);
}

export fn tanhf(x: f32) f32 {
    return math.tanh(x);
}
