//! Double-precision Math functions that return the same bits as quickjs-ng's `qjs-cell` on
//! x86_64 Linux, which calls glibc 2.41 for these functions.
//!
//! On a CPU with FMA, glibc selects builds of exp, log, pow, expm1, log1p, atan, atan2, and
//! asin compiled with `-mfma`, so GCC fuses `a * b + c` into one operation. Each port writes
//! `@mulAdd` where that build fuses, read from GCC 14's output for the same source. A fused
//! result does not depend on the target, so native and wasm engines return the same bits.
//!
//! `qjs-cell` takes exp, log, log2, log10, sin, cos, tan, and sqrt from Zig's compiler-rt, not
//! glibc, so `natives.zig` keeps Zig's builtins for them. glibc's sinh, cosh, asinh, and acosh
//! call glibc's own exp and log, which the private `exp` and `log` here reproduce.
//!
//! Provenance, each checked against glibc 2.41 (`sysdeps/ieee754/dbl-64`) by its results:
//!
//! - `pow`, `exp`, and `log` port ARM optimized-routines `math/scalar/ha/pow.c`, `exp.c`, and
//!   `log.c`, with the data of `pow_log_data.c`, `log_data.c`, and `math/scalar/exp_data.c`,
//!   at revision 414526d7a12976a70f882082ed25d8c8752fea35, under MIT OR Apache-2.0 WITH
//!   LLVM-exception (`LICENSE-optimized-routines`). glibc ships the same algorithms and data.
//! - `expm1`, `log1p`, `sinh`, `cosh`, `tanh`, `asinh`, `acosh`, and `atanh` port Sun's fdlibm
//!   from FreeBSD `lib/msun/src` at revision 06fbb0b84ae9e2084c83c0537198b26e452bb10c, under
//!   Sun's notice (`LICENSE-fdlibm`). They take the branch bounds and the polynomial order of
//!   glibc's copies of these files, which carry the same notice.
//! - `hypot` implements MyHypot3 of Carlos F. Borges, "An Improved Algorithm for hypot(a,b)",
//!   arXiv:1904.09481, with the scaling bounds glibc's `e_hypot.c` uses.
//! - `atan`, `atan2`, `asin`, and `acos` are zembed's own. They evaluate in double-double
//!   arithmetic to about 2^-84 relative error and round once, so they return the correctly
//!   rounded result. glibc's IBM routines (LGPL) round 1 in 1,300 to 4,000 random inputs the
//!   other way, and those inputs still differ.
//!
//! Zig's `std.math.cbrt` stays in use: glibc's `s_cbrt.c` is LGPL only and errs by up to 1 ulp,
//! so neither a port nor a correctly rounded cube root matches it.

const std = @import("std");
const assert = std.debug.assert;

fn bits(x: f64) u64 {
    return @bitCast(x);
}

fn float(u: u64) f64 {
    return @bitCast(u);
}

/// Returns the sign and exponent bits of `x`.
fn top12(x: f64) u32 {
    const r: u32 = @intCast(bits(x) >> 52);
    assert(r <= 0xfff);
    return r;
}

/// Returns the high 32 bits of `x`, as fdlibm's `GET_HIGH_WORD` does.
fn high(x: f64) u32 {
    return @intCast(bits(x) >> 32);
}

/// Returns `x` with its high 32 bits replaced, as fdlibm's `SET_HIGH_WORD` does.
fn withHigh(x: f64, h: u32) f64 {
    const r = float((bits(x) & 0xffffffff) | (@as(u64, h) << 32));
    assert(high(r) == h);
    return r;
}

fn fma(a: f64, b: f64, c: f64) f64 {
    return @mulAdd(f64, a, b, c);
}

/// Returns an infinity with the sign that `sign` selects, as optimized-routines' `__math_oflow`.
fn overflow(sign: u64) f64 {
    const y: f64 = if (sign != 0) -0x1p769 else 0x1p769;
    assert(@abs(y) == 0x1p769);
    assert((y < 0.0) == (sign != 0));
    return y * 0x1p769;
}

/// Returns a zero with the sign that `sign` selects, as optimized-routines' `__math_uflow`.
fn underflow(sign: u64) f64 {
    const y: f64 = if (sign != 0) -0x1p-767 else 0x1p-767;
    assert(@abs(y) == 0x1p-767);
    assert((y < 0.0) == (sign != 0));
    return y * 0x1p-767;
}

const pow_ln2hi: f64 = 0x1.62e42fefa3800p-1;
const pow_ln2lo: f64 = 0x1.ef35793c76730p-45;
const pow_poly = [7]f64{
    -0x1p-1,
    0x1.555555555556p-2 * -2.0,
    -0x1.0000000000006p-2 * -2.0,
    0x1.999999959554ep-3 * 4.0,
    -0x1.555555529a47ap-3 * 4.0,
    0x1.2495b9b4845e9p-3 * -8.0,
    -0x1.0002b8b263fc3p-3 * -8.0,
};

const exp_invln2n: f64 = 0x1.71547652b82fep0 * 128.0;
const exp_negln2hin: f64 = -0x1.62e42fefa0000p-8;
const exp_negln2lon: f64 = -0x1.cf79abc9e3b3ap-47;
const exp_shift: f64 = 0x1.8p52;
const exp_poly = [4]f64{
    0x1.ffffffffffdbdp-2,
    0x1.555555555543cp-3,
    0x1.55555cf172b91p-5,
    0x1.1111167a4d017p-7,
};
const sign_bias: u64 = 0x800 << 7;

const LogPair = struct { hi: f64, lo: f64 };

/// Returns log(x) as hi + lo with about 15 bits beyond hi, for `ix` the bits of a positive
/// normal x or of a subnormal x normalized with a negative exponent field.
fn powLog(ix: u64) LogPair {
    const off: u64 = 0x3fe6955500000000;
    const tmp = ix -% off;
    const i: u32 = @intCast((tmp >> (52 - 7)) % 128);
    const k: i64 = @as(i64, @bitCast(tmp)) >> 52;
    const z = float(ix -% (tmp & (@as(u64, 0xfff) << 52)));
    const kd: f64 = @floatFromInt(k);
    assert(z >= 0x1.6p-1);
    assert(z < 0x1.7p0);
    assert(k >= -1075);
    assert(k <= 1024);
    const e = pow_log_tab[i];
    // The table makes 1/c a short number, so this fused product has no rounding error.
    const r = fma(z, e[0], -1.0);
    assert(@abs(r) < 0x1p-6);
    const t1 = fma(kd, pow_ln2hi, e[1]);
    const t2 = t1 + r;
    const lo1 = fma(kd, pow_ln2lo, e[2]);
    const lo2 = t1 - t2 + r;
    const a = pow_poly;
    const ar = a[0] * r;
    const ar2 = r * ar;
    const ar3 = r * ar2;
    const hi = t2 + ar2;
    const lo3 = fma(ar, r, -ar2);
    const lo4 = t2 - hi + ar2;
    const inner = fma(ar2, fma(r, a[6], a[5]), fma(r, a[4], a[3]));
    const q = fma(ar2, inner, fma(r, a[2], a[1]));
    const lo = fma(ar3, q, lo1 + lo2 + lo3 + lo4);
    const y = hi + lo;
    return .{ .hi = y, .lo = hi - y + lo };
}

/// Returns scale * (1 + tmp) where the scale exponent in `sbits` may have wrapped, for the
/// results that overflow or reach the subnormal range.
fn expSpecial(tmp: f64, sbits: u64, ki: u64) f64 {
    assert(@abs(tmp) < 0x1p-6);
    assert(!std.math.isNan(tmp));
    if (ki & 0x80000000 == 0) {
        // The exponent of the scale may exceed the range by up to 460.
        const scale = float(sbits -% (@as(u64, 1009) << 52));
        return 0x1p1009 * fma(scale, tmp, scale);
    }
    const sb = sbits +% (@as(u64, 1022) << 52);
    const scale = float(sb);
    const st = scale * tmp;
    var y = scale + st;
    if (@abs(y) < 1.0) {
        // Round y to 53 bits before the scaling into the subnormal range: this avoids a double
        // rounding.
        const one: f64 = if (y < 0.0) -1.0 else 1.0;
        var lo = scale - y + st;
        const hi = one + y;
        lo = one - hi + y + lo;
        y = (hi + lo) - one;
        if (y == 0.0) y = float(sb & 0x8000000000000000);
    }
    return 0x1p-1022 * y;
}

/// Returns ±exp(x + xtail), with the sign negative when `bias` is `sign_bias`.
fn expInline(x: f64, xtail: f64, bias: u64) f64 {
    assert(bias & ~sign_bias == 0);
    assert(!std.math.isNan(x));
    var abstop = top12(x) & 0x7ff;
    if (abstop -% top12(0x1p-54) >= top12(512.0) - top12(0x1p-54)) {
        if (abstop -% top12(0x1p-54) >= 0x80000000) {
            // Tiny x, including zero, rounds to one.
            const one = 1.0 + x;
            return if (bias != 0) -one else one;
        }
        if (abstop >= top12(1024.0)) {
            if (bits(x) >> 63 != 0) return underflow(bias);
            return overflow(bias);
        }
        // Large x takes the special case below.
        abstop = 0;
    }
    const kd0 = fma(exp_invln2n, x, exp_shift);
    const ki = bits(kd0);
    const kd = kd0 - exp_shift;
    var r = fma(kd, exp_negln2lon, fma(kd, exp_negln2hin, x));
    r += xtail;
    const idx: u32 = @intCast(2 * (ki % 128));
    assert(idx + 1 < exp_tab.len);
    const top = (ki +% bias) << (52 - 7);
    const tail = float(exp_tab[idx]);
    const sbits = exp_tab[idx + 1] +% top;
    const r2 = r * r;
    const c = exp_poly;
    const tmp = fma(r2 * r2, fma(r, c[3], c[2]), fma(r2, fma(r, c[1], c[0]), tail + r));
    if (abstop == 0) return expSpecial(tmp, sbits, ki);
    const scale = float(sbits);
    return fma(scale, tmp, scale);
}

/// Returns e^x for finite x as glibc's FMA build of `exp` does. The Math functions that glibc
/// builds on its own `exp` call this, since Zig's `@exp` rounds some results differently.
fn exp(x: f64) f64 {
    assert(std.math.isFinite(x));
    assert(x < 1024.0);
    const r = expInline(x, 0.0, 0);
    assert(r >= 0.0);
    return r;
}

const log_ln2hi: f64 = 0x1.62e42fefa3800p-1;
const log_ln2lo: f64 = 0x1.ef35793c76730p-45;
const log_poly = [5]f64{
    -0x1.0000000000001p-1,
    0x1.555555551305bp-2,
    -0x1.fffffffeb459p-3,
    0x1.999b324f10111p-3,
    -0x1.55575e506c89fp-3,
};

/// Returns log(x) for finite x >= 2 as glibc's FMA build of `log` does, which `asinh` and
/// `acosh` call. Arguments near 1 take another path in glibc, which these callers never reach.
fn log(x: f64) f64 {
    assert(x >= 2.0);
    assert(std.math.isFinite(x));
    const ix = bits(x);
    const off: u64 = 0x3fe6000000000000;
    const tmp = ix -% off;
    const i: u32 = @intCast((tmp >> (52 - 7)) % 128);
    const k: i64 = @as(i64, @bitCast(tmp)) >> 52;
    const z = float(ix -% (tmp & (@as(u64, 0xfff) << 52)));
    const e = log_tab[i];
    const r = fma(z, e[0], -1.0);
    assert(@abs(r) < 0x1p-6);
    const kd: f64 = @floatFromInt(k);
    const w = fma(kd, log_ln2hi, e[1]);
    const hi = w + r;
    const lo = fma(kd, log_ln2lo, w - hi + r);
    const r2 = r * r;
    const a = log_poly;
    const p = fma(r2, fma(r, a[4], a[3]), fma(r, a[2], a[1]));
    const y = fma(r * r2, p, fma(r2, a[0], lo)) + hi;
    assert(y > 0.5);
    return y;
}

/// Returns 0 when `iy` is not an integer, 1 when odd, and 2 when even, for the bits of a
/// nonzero finite double.
fn checkInt(iy: u64) u32 {
    const e: u32 = @intCast(iy >> 52 & 0x7ff);
    assert(e != 0x7ff);
    assert(iy << 1 != 0);
    if (e < 0x3ff) return 0;
    if (e > 0x3ff + 52) return 2;
    const shift: u6 = @intCast(0x3ff + 52 - e);
    if (iy & ((@as(u64, 1) << shift) - 1) != 0) return 0;
    if (iy & (@as(u64, 1) << shift) != 0) return 1;
    return 2;
}

/// Reports whether `i` holds the bits of a zero, an infinity, or a NaN.
fn zeroInfNan(i: u64) bool {
    return (i *% 2) -% 1 >= (bits(std.math.inf(f64)) *% 2) -% 1;
}

/// Returns x^y as C's `pow` does, with glibc's FMA build's bits.
pub fn pow(x: f64, y: f64) f64 {
    var ix = bits(x);
    const iy = bits(y);
    var topx = top12(x);
    const topy = top12(y);
    var bias: u64 = 0;
    assert(topx <= 0xfff);
    assert(topy <= 0xfff);
    if (topx -% 0x001 >= 0x7ff - 0x001 or (topy & 0x7ff) -% 0x3be >= 0x43e - 0x3be) {
        // Here x is tiny, infinite, or NaN, or |y| is below 2^-65, at least 2^63, or NaN.
        if (zeroInfNan(iy)) return powSpecialY(x, y);
        if (zeroInfNan(ix)) {
            var x2 = x * x;
            if (ix >> 63 != 0 and checkInt(iy) == 1) x2 = -x2;
            return if (iy >> 63 != 0) 1.0 / x2 else x2;
        }
        // Here x and y are nonzero and finite.
        if (ix >> 63 != 0) {
            const yint = checkInt(iy);
            if (yint == 0) return (x - x) / (x - x);
            if (yint == 1) bias = sign_bias;
            ix &= 0x7fffffffffffffff;
            topx &= 0x7ff;
        }
        if ((topy & 0x7ff) -% 0x3be >= 0x43e - 0x3be) {
            // The sign bias is zero here because y is not odd.
            if (ix == bits(1.0)) return 1.0;
            if ((topy & 0x7ff) < 0x3be) return if (ix > bits(1.0)) 1.0 + y else 1.0 - y;
            if ((ix > bits(1.0)) == (topy < 0x800)) return overflow(0);
            return underflow(0);
        }
        if (topx == 0) {
            // Normalize a subnormal x so its exponent field turns negative.
            ix = bits(float(ix) * 0x1p52) & 0x7fffffffffffffff;
            ix -%= @as(u64, 52) << 52;
        }
    }
    const l = powLog(ix);
    const ehi = y * l.hi;
    assert(std.math.isFinite(ehi));
    const elo = fma(y, l.lo, fma(y, l.hi, -ehi));
    return expInline(ehi, elo, bias);
}

/// Returns pow(x, y) for y zero, infinite, or NaN.
fn powSpecialY(x: f64, y: f64) f64 {
    const ix = bits(x);
    const iy = bits(y);
    assert(zeroInfNan(iy));
    assert(ix == bits(x));
    if (iy *% 2 == 0) return 1.0;
    if (ix == bits(1.0)) return 1.0;
    const inf2 = bits(std.math.inf(f64)) *% 2;
    if (ix *% 2 > inf2 or iy *% 2 > inf2) return x + y;
    if (ix *% 2 == bits(1.0) *% 2) return 1.0;
    // Here |x| < 1 with y = +inf, or |x| > 1 with y = -inf, returns zero.
    if ((ix *% 2 < bits(1.0) *% 2) == (iy >> 63 == 0)) return 0.0;
    return y * y;
}

// Generated from optimized-routines `math/scalar/ha/pow_log_data.c`: for each subinterval i,
// 1/c, round(2^43 * log(c)) / 2^43, and the rest of log(c).
const pow_log_tab = [128][3]f64{
    .{ 0x1.6a00000000000p+0, -0x1.62c82f2b9c800p-2, 0x1.ab42428375680p-48 },
    .{ 0x1.6800000000000p+0, -0x1.5d1bdbf580800p-2, -0x1.ca508d8e0f720p-46 },
    .{ 0x1.6600000000000p+0, -0x1.5767717455800p-2, -0x1.362a4d5b6506dp-45 },
    .{ 0x1.6400000000000p+0, -0x1.51aad872df800p-2, -0x1.684e49eb067d5p-49 },
    .{ 0x1.6200000000000p+0, -0x1.4be5f95777800p-2, -0x1.41b6993293ee0p-47 },
    .{ 0x1.6000000000000p+0, -0x1.4618bc21c6000p-2, 0x1.3d82f484c84ccp-46 },
    .{ 0x1.5e00000000000p+0, -0x1.404308686a800p-2, 0x1.c42f3ed820b3ap-50 },
    .{ 0x1.5c00000000000p+0, -0x1.3a64c55694800p-2, 0x1.0b1c686519460p-45 },
    .{ 0x1.5a00000000000p+0, -0x1.347dd9a988000p-2, 0x1.5594dd4c58092p-45 },
    .{ 0x1.5800000000000p+0, -0x1.2e8e2bae12000p-2, 0x1.67b1e99b72bd8p-45 },
    .{ 0x1.5600000000000p+0, -0x1.2895a13de8800p-2, 0x1.5ca14b6cfb03fp-46 },
    .{ 0x1.5600000000000p+0, -0x1.2895a13de8800p-2, 0x1.5ca14b6cfb03fp-46 },
    .{ 0x1.5400000000000p+0, -0x1.22941fbcf7800p-2, -0x1.65a242853da76p-46 },
    .{ 0x1.5200000000000p+0, -0x1.1c898c1699800p-2, -0x1.fafbc68e75404p-46 },
    .{ 0x1.5000000000000p+0, -0x1.1675cababa800p-2, 0x1.f1fc63382a8f0p-46 },
    .{ 0x1.4e00000000000p+0, -0x1.1058bf9ae4800p-2, -0x1.6a8c4fd055a66p-45 },
    .{ 0x1.4c00000000000p+0, -0x1.0a324e2739000p-2, -0x1.c6bee7ef4030ep-47 },
    .{ 0x1.4a00000000000p+0, -0x1.0402594b4d000p-2, -0x1.036b89ef42d7fp-48 },
    .{ 0x1.4a00000000000p+0, -0x1.0402594b4d000p-2, -0x1.036b89ef42d7fp-48 },
    .{ 0x1.4800000000000p+0, -0x1.fb9186d5e4000p-3, 0x1.d572aab993c87p-47 },
    .{ 0x1.4600000000000p+0, -0x1.ef0adcbdc6000p-3, 0x1.b26b79c86af24p-45 },
    .{ 0x1.4400000000000p+0, -0x1.e27076e2af000p-3, -0x1.72f4f543fff10p-46 },
    .{ 0x1.4200000000000p+0, -0x1.d5c216b4fc000p-3, 0x1.1ba91bbca681bp-45 },
    .{ 0x1.4000000000000p+0, -0x1.c8ff7c79aa000p-3, 0x1.7794f689f8434p-45 },
    .{ 0x1.4000000000000p+0, -0x1.c8ff7c79aa000p-3, 0x1.7794f689f8434p-45 },
    .{ 0x1.3e00000000000p+0, -0x1.bc286742d9000p-3, 0x1.94eb0318bb78fp-46 },
    .{ 0x1.3c00000000000p+0, -0x1.af3c94e80c000p-3, 0x1.a4e633fcd9066p-52 },
    .{ 0x1.3a00000000000p+0, -0x1.a23bc1fe2b000p-3, -0x1.58c64dc46c1eap-45 },
    .{ 0x1.3a00000000000p+0, -0x1.a23bc1fe2b000p-3, -0x1.58c64dc46c1eap-45 },
    .{ 0x1.3800000000000p+0, -0x1.9525a9cf45000p-3, -0x1.ad1d904c1d4e3p-45 },
    .{ 0x1.3600000000000p+0, -0x1.87fa06520d000p-3, 0x1.bbdbf7fdbfa09p-45 },
    .{ 0x1.3400000000000p+0, -0x1.7ab890210e000p-3, 0x1.bdb9072534a58p-45 },
    .{ 0x1.3400000000000p+0, -0x1.7ab890210e000p-3, 0x1.bdb9072534a58p-45 },
    .{ 0x1.3200000000000p+0, -0x1.6d60fe719d000p-3, -0x1.0e46aa3b2e266p-46 },
    .{ 0x1.3000000000000p+0, -0x1.5ff3070a79000p-3, -0x1.e9e439f105039p-46 },
    .{ 0x1.3000000000000p+0, -0x1.5ff3070a79000p-3, -0x1.e9e439f105039p-46 },
    .{ 0x1.2e00000000000p+0, -0x1.526e5e3a1b000p-3, -0x1.0de8b90075b8fp-45 },
    .{ 0x1.2c00000000000p+0, -0x1.44d2b6ccb8000p-3, 0x1.70cc16135783cp-46 },
    .{ 0x1.2c00000000000p+0, -0x1.44d2b6ccb8000p-3, 0x1.70cc16135783cp-46 },
    .{ 0x1.2a00000000000p+0, -0x1.371fc201e9000p-3, 0x1.178864d27543ap-48 },
    .{ 0x1.2800000000000p+0, -0x1.29552f81ff000p-3, -0x1.48d301771c408p-45 },
    .{ 0x1.2600000000000p+0, -0x1.1b72ad52f6000p-3, -0x1.e80a41811a396p-45 },
    .{ 0x1.2600000000000p+0, -0x1.1b72ad52f6000p-3, -0x1.e80a41811a396p-45 },
    .{ 0x1.2400000000000p+0, -0x1.0d77e7cd09000p-3, 0x1.a699688e85bf4p-47 },
    .{ 0x1.2400000000000p+0, -0x1.0d77e7cd09000p-3, 0x1.a699688e85bf4p-47 },
    .{ 0x1.2200000000000p+0, -0x1.fec9131dbe000p-4, -0x1.575545ca333f2p-45 },
    .{ 0x1.2000000000000p+0, -0x1.e27076e2b0000p-4, 0x1.a342c2af0003cp-45 },
    .{ 0x1.2000000000000p+0, -0x1.e27076e2b0000p-4, 0x1.a342c2af0003cp-45 },
    .{ 0x1.1e00000000000p+0, -0x1.c5e548f5bc000p-4, -0x1.d0c57585fbe06p-46 },
    .{ 0x1.1c00000000000p+0, -0x1.a926d3a4ae000p-4, 0x1.53935e85baac8p-45 },
    .{ 0x1.1c00000000000p+0, -0x1.a926d3a4ae000p-4, 0x1.53935e85baac8p-45 },
    .{ 0x1.1a00000000000p+0, -0x1.8c345d631a000p-4, 0x1.37c294d2f5668p-46 },
    .{ 0x1.1a00000000000p+0, -0x1.8c345d631a000p-4, 0x1.37c294d2f5668p-46 },
    .{ 0x1.1800000000000p+0, -0x1.6f0d28ae56000p-4, -0x1.69737c93373dap-45 },
    .{ 0x1.1600000000000p+0, -0x1.51b073f062000p-4, 0x1.f025b61c65e57p-46 },
    .{ 0x1.1600000000000p+0, -0x1.51b073f062000p-4, 0x1.f025b61c65e57p-46 },
    .{ 0x1.1400000000000p+0, -0x1.341d7961be000p-4, 0x1.c5edaccf913dfp-45 },
    .{ 0x1.1400000000000p+0, -0x1.341d7961be000p-4, 0x1.c5edaccf913dfp-45 },
    .{ 0x1.1200000000000p+0, -0x1.16536eea38000p-4, 0x1.47c5e768fa309p-46 },
    .{ 0x1.1000000000000p+0, -0x1.f0a30c0118000p-5, 0x1.d599e83368e91p-45 },
    .{ 0x1.1000000000000p+0, -0x1.f0a30c0118000p-5, 0x1.d599e83368e91p-45 },
    .{ 0x1.0e00000000000p+0, -0x1.b42dd71198000p-5, 0x1.c827ae5d6704cp-46 },
    .{ 0x1.0e00000000000p+0, -0x1.b42dd71198000p-5, 0x1.c827ae5d6704cp-46 },
    .{ 0x1.0c00000000000p+0, -0x1.77458f632c000p-5, -0x1.cfc4634f2a1eep-45 },
    .{ 0x1.0c00000000000p+0, -0x1.77458f632c000p-5, -0x1.cfc4634f2a1eep-45 },
    .{ 0x1.0a00000000000p+0, -0x1.39e87b9fec000p-5, 0x1.502b7f526feaap-48 },
    .{ 0x1.0a00000000000p+0, -0x1.39e87b9fec000p-5, 0x1.502b7f526feaap-48 },
    .{ 0x1.0800000000000p+0, -0x1.f829b0e780000p-6, -0x1.980267c7e09e4p-45 },
    .{ 0x1.0800000000000p+0, -0x1.f829b0e780000p-6, -0x1.980267c7e09e4p-45 },
    .{ 0x1.0600000000000p+0, -0x1.7b91b07d58000p-6, -0x1.88d5493faa639p-45 },
    .{ 0x1.0400000000000p+0, -0x1.fc0a8b0fc0000p-7, -0x1.f1e7cf6d3a69cp-50 },
    .{ 0x1.0400000000000p+0, -0x1.fc0a8b0fc0000p-7, -0x1.f1e7cf6d3a69cp-50 },
    .{ 0x1.0200000000000p+0, -0x1.fe02a6b100000p-8, -0x1.9e23f0dda40e4p-46 },
    .{ 0x1.0200000000000p+0, -0x1.fe02a6b100000p-8, -0x1.9e23f0dda40e4p-46 },
    .{ 0x1.0000000000000p+0, 0x0.0000000000000p+0, 0x0.0000000000000p+0 },
    .{ 0x1.0000000000000p+0, 0x0.0000000000000p+0, 0x0.0000000000000p+0 },
    .{ 0x1.fc00000000000p-1, 0x1.0101575890000p-7, -0x1.0c76b999d2be8p-46 },
    .{ 0x1.f800000000000p-1, 0x1.0205658938000p-6, -0x1.3dc5b06e2f7d2p-45 },
    .{ 0x1.f400000000000p-1, 0x1.8492528c90000p-6, -0x1.aa0ba325a0c34p-45 },
    .{ 0x1.f000000000000p-1, 0x1.0415d89e74000p-5, 0x1.111c05cf1d753p-47 },
    .{ 0x1.ec00000000000p-1, 0x1.466aed42e0000p-5, -0x1.c167375bdfd28p-45 },
    .{ 0x1.e800000000000p-1, 0x1.894aa149fc000p-5, -0x1.97995d05a267dp-46 },
    .{ 0x1.e400000000000p-1, 0x1.ccb73cdddc000p-5, -0x1.a68f247d82807p-46 },
    .{ 0x1.e200000000000p-1, 0x1.eea31c006c000p-5, -0x1.e113e4fc93b7bp-47 },
    .{ 0x1.de00000000000p-1, 0x1.1973bd1466000p-4, -0x1.5325d560d9e9bp-45 },
    .{ 0x1.da00000000000p-1, 0x1.3bdf5a7d1e000p-4, 0x1.cc85ea5db4ed7p-45 },
    .{ 0x1.d600000000000p-1, 0x1.5e95a4d97a000p-4, -0x1.c69063c5d1d1ep-45 },
    .{ 0x1.d400000000000p-1, 0x1.700d30aeac000p-4, 0x1.c1e8da99ded32p-49 },
    .{ 0x1.d000000000000p-1, 0x1.9335e5d594000p-4, 0x1.3115c3abd47dap-45 },
    .{ 0x1.cc00000000000p-1, 0x1.b6ac88dad6000p-4, -0x1.390802bf768e5p-46 },
    .{ 0x1.ca00000000000p-1, 0x1.c885801bc4000p-4, 0x1.646d1c65aacd3p-45 },
    .{ 0x1.c600000000000p-1, 0x1.ec739830a2000p-4, -0x1.dc068afe645e0p-45 },
    .{ 0x1.c400000000000p-1, 0x1.fe89139dbe000p-4, -0x1.534d64fa10afdp-45 },
    .{ 0x1.c000000000000p-1, 0x1.1178e8227e000p-3, 0x1.1ef78ce2d07f2p-45 },
    .{ 0x1.be00000000000p-1, 0x1.1aa2b7e23f000p-3, 0x1.ca78e44389934p-45 },
    .{ 0x1.ba00000000000p-1, 0x1.2d1610c868000p-3, 0x1.39d6ccb81b4a1p-47 },
    .{ 0x1.b800000000000p-1, 0x1.365fcb0159000p-3, 0x1.62fa8234b7289p-51 },
    .{ 0x1.b400000000000p-1, 0x1.4913d8333b000p-3, 0x1.5837954fdb678p-45 },
    .{ 0x1.b200000000000p-1, 0x1.527e5e4a1b000p-3, 0x1.633e8e5697dc7p-45 },
    .{ 0x1.ae00000000000p-1, 0x1.6574ebe8c1000p-3, 0x1.9cf8b2c3c2e78p-46 },
    .{ 0x1.ac00000000000p-1, 0x1.6f0128b757000p-3, -0x1.5118de59c21e1p-45 },
    .{ 0x1.aa00000000000p-1, 0x1.7898d85445000p-3, -0x1.c661070914305p-46 },
    .{ 0x1.a600000000000p-1, 0x1.8beafeb390000p-3, -0x1.73d54aae92cd1p-47 },
    .{ 0x1.a400000000000p-1, 0x1.95a5adcf70000p-3, 0x1.7f22858a0ff6fp-47 },
    .{ 0x1.a000000000000p-1, 0x1.a93ed3c8ae000p-3, -0x1.8724350562169p-45 },
    .{ 0x1.9e00000000000p-1, 0x1.b31d8575bd000p-3, -0x1.c358d4eace1aap-47 },
    .{ 0x1.9c00000000000p-1, 0x1.bd087383be000p-3, -0x1.d4bc4595412b6p-45 },
    .{ 0x1.9a00000000000p-1, 0x1.c6ffbc6f01000p-3, -0x1.1ec72c5962bd2p-48 },
    .{ 0x1.9600000000000p-1, 0x1.db13db0d49000p-3, -0x1.aff2af715b035p-45 },
    .{ 0x1.9400000000000p-1, 0x1.e530effe71000p-3, 0x1.212276041f430p-51 },
    .{ 0x1.9200000000000p-1, 0x1.ef5ade4dd0000p-3, -0x1.a211565bb8e11p-51 },
    .{ 0x1.9000000000000p-1, 0x1.f991c6cb3b000p-3, 0x1.bcbecca0cdf30p-46 },
    .{ 0x1.8c00000000000p-1, 0x1.07138604d5800p-2, 0x1.89cdb16ed4e91p-48 },
    .{ 0x1.8a00000000000p-1, 0x1.0c42d67616000p-2, 0x1.7188b163ceae9p-45 },
    .{ 0x1.8800000000000p-1, 0x1.1178e8227e800p-2, -0x1.c210e63a5f01cp-45 },
    .{ 0x1.8600000000000p-1, 0x1.16b5ccbacf800p-2, 0x1.b9acdf7a51681p-45 },
    .{ 0x1.8400000000000p-1, 0x1.1bf99635a6800p-2, 0x1.ca6ed5147bdb7p-45 },
    .{ 0x1.8200000000000p-1, 0x1.214456d0eb800p-2, 0x1.a87deba46baeap-47 },
    .{ 0x1.7e00000000000p-1, 0x1.2bef07cdc9000p-2, 0x1.a9cfa4a5004f4p-45 },
    .{ 0x1.7c00000000000p-1, 0x1.314f1e1d36000p-2, -0x1.8e27ad3213cb8p-45 },
    .{ 0x1.7a00000000000p-1, 0x1.36b6776be1000p-2, 0x1.16ecdb0f177c8p-46 },
    .{ 0x1.7800000000000p-1, 0x1.3c25277333000p-2, 0x1.83b54b606bd5cp-46 },
    .{ 0x1.7600000000000p-1, 0x1.419b423d5e800p-2, 0x1.8e436ec90e09dp-47 },
    .{ 0x1.7400000000000p-1, 0x1.4718dc271c800p-2, -0x1.f27ce0967d675p-45 },
    .{ 0x1.7200000000000p-1, 0x1.4c9e09e173000p-2, -0x1.e20891b0ad8a4p-45 },
    .{ 0x1.7000000000000p-1, 0x1.522ae0738a000p-2, 0x1.ebe708164c759p-45 },
    .{ 0x1.6e00000000000p-1, 0x1.57bf753c8d000p-2, 0x1.fadedee5d40efp-46 },
    .{ 0x1.6c00000000000p-1, 0x1.5d5bddf596000p-2, -0x1.a0b2a08a465dcp-47 },
};

// Generated from optimized-routines `math/scalar/exp_data.c` (N = 128): for each k, the bits of
// T[k] and of H[k] - (k << 52) / N, where 2^(k/N) is about H[k] * (1 + T[k]).
const exp_tab = [256]u64{
    0x0000000000000000, 0x3ff0000000000000, 0x3c9b3b4f1a88bf6e, 0x3feff63da9fb3335,
    0xbc7160139cd8dc5d, 0x3fefec9a3e778061, 0xbc905e7a108766d1, 0x3fefe315e86e7f85,
    0x3c8cd2523567f613, 0x3fefd9b0d3158574, 0xbc8bce8023f98efa, 0x3fefd06b29ddf6de,
    0x3c60f74e61e6c861, 0x3fefc74518759bc8, 0x3c90a3e45b33d399, 0x3fefbe3ecac6f383,
    0x3c979aa65d837b6d, 0x3fefb5586cf9890f, 0x3c8eb51a92fdeffc, 0x3fefac922b7247f7,
    0x3c3ebe3d702f9cd1, 0x3fefa3ec32d3d1a2, 0xbc6a033489906e0b, 0x3fef9b66affed31b,
    0xbc9556522a2fbd0e, 0x3fef9301d0125b51, 0xbc5080ef8c4eea55, 0x3fef8abdc06c31cc,
    0xbc91c923b9d5f416, 0x3fef829aaea92de0, 0x3c80d3e3e95c55af, 0x3fef7a98c8a58e51,
    0xbc801b15eaa59348, 0x3fef72b83c7d517b, 0xbc8f1ff055de323d, 0x3fef6af9388c8dea,
    0x3c8b898c3f1353bf, 0x3fef635beb6fcb75, 0xbc96d99c7611eb26, 0x3fef5be084045cd4,
    0x3c9aecf73e3a2f60, 0x3fef54873168b9aa, 0xbc8fe782cb86389d, 0x3fef4d5022fcd91d,
    0x3c8a6f4144a6c38d, 0x3fef463b88628cd6, 0x3c807a05b0e4047d, 0x3fef3f49917ddc96,
    0x3c968efde3a8a894, 0x3fef387a6e756238, 0x3c875e18f274487d, 0x3fef31ce4fb2a63f,
    0x3c80472b981fe7f2, 0x3fef2b4565e27cdd, 0xbc96b87b3f71085e, 0x3fef24dfe1f56381,
    0x3c82f7e16d09ab31, 0x3fef1e9df51fdee1, 0xbc3d219b1a6fbffa, 0x3fef187fd0dad990,
    0x3c8b3782720c0ab4, 0x3fef1285a6e4030b, 0x3c6e149289cecb8f, 0x3fef0cafa93e2f56,
    0x3c834d754db0abb6, 0x3fef06fe0a31b715, 0x3c864201e2ac744c, 0x3fef0170fc4cd831,
    0x3c8fdd395dd3f84a, 0x3feefc08b26416ff, 0xbc86a3803b8e5b04, 0x3feef6c55f929ff1,
    0xbc924aedcc4b5068, 0x3feef1a7373aa9cb, 0xbc9907f81b512d8e, 0x3feeecae6d05d866,
    0xbc71d1e83e9436d2, 0x3feee7db34e59ff7, 0xbc991919b3ce1b15, 0x3feee32dc313a8e5,
    0x3c859f48a72a4c6d, 0x3feedea64c123422, 0xbc9312607a28698a, 0x3feeda4504ac801c,
    0xbc58a78f4817895b, 0x3feed60a21f72e2a, 0xbc7c2c9b67499a1b, 0x3feed1f5d950a897,
    0x3c4363ed60c2ac11, 0x3feece086061892d, 0x3c9666093b0664ef, 0x3feeca41ed1d0057,
    0x3c6ecce1daa10379, 0x3feec6a2b5c13cd0, 0x3c93ff8e3f0f1230, 0x3feec32af0d7d3de,
    0x3c7690cebb7aafb0, 0x3feebfdad5362a27, 0x3c931dbdeb54e077, 0x3feebcb299fddd0d,
    0xbc8f94340071a38e, 0x3feeb9b2769d2ca7, 0xbc87deccdc93a349, 0x3feeb6daa2cf6642,
    0xbc78dec6bd0f385f, 0x3feeb42b569d4f82, 0xbc861246ec7b5cf6, 0x3feeb1a4ca5d920f,
    0x3c93350518fdd78e, 0x3feeaf4736b527da, 0x3c7b98b72f8a9b05, 0x3feead12d497c7fd,
    0x3c9063e1e21c5409, 0x3feeab07dd485429, 0x3c34c7855019c6ea, 0x3feea9268a5946b7,
    0x3c9432e62b64c035, 0x3feea76f15ad2148, 0xbc8ce44a6199769f, 0x3feea5e1b976dc09,
    0xbc8c33c53bef4da8, 0x3feea47eb03a5585, 0xbc845378892be9ae, 0x3feea34634ccc320,
    0xbc93cedd78565858, 0x3feea23882552225, 0x3c5710aa807e1964, 0x3feea155d44ca973,
    0xbc93b3efbf5e2228, 0x3feea09e667f3bcd, 0xbc6a12ad8734b982, 0x3feea012750bdabf,
    0xbc6367efb86da9ee, 0x3fee9fb23c651a2f, 0xbc80dc3d54e08851, 0x3fee9f7df9519484,
    0xbc781f647e5a3ecf, 0x3fee9f75e8ec5f74, 0xbc86ee4ac08b7db0, 0x3fee9f9a48a58174,
    0xbc8619321e55e68a, 0x3fee9feb564267c9, 0x3c909ccb5e09d4d3, 0x3feea0694fde5d3f,
    0xbc7b32dcb94da51d, 0x3feea11473eb0187, 0x3c94ecfd5467c06b, 0x3feea1ed0130c132,
    0x3c65ebe1abd66c55, 0x3feea2f336cf4e62, 0xbc88a1c52fb3cf42, 0x3feea427543e1a12,
    0xbc9369b6f13b3734, 0x3feea589994cce13, 0xbc805e843a19ff1e, 0x3feea71a4623c7ad,
    0xbc94d450d872576e, 0x3feea8d99b4492ed, 0x3c90ad675b0e8a00, 0x3feeaac7d98a6699,
    0x3c8db72fc1f0eab4, 0x3feeace5422aa0db, 0xbc65b6609cc5e7ff, 0x3feeaf3216b5448c,
    0x3c7bf68359f35f44, 0x3feeb1ae99157736, 0xbc93091fa71e3d83, 0x3feeb45b0b91ffc6,
    0xbc5da9b88b6c1e29, 0x3feeb737b0cdc5e5, 0xbc6c23f97c90b959, 0x3feeba44cbc8520f,
    0xbc92434322f4f9aa, 0x3feebd829fde4e50, 0xbc85ca6cd7668e4b, 0x3feec0f170ca07ba,
    0x3c71affc2b91ce27, 0x3feec49182a3f090, 0x3c6dd235e10a73bb, 0x3feec86319e32323,
    0xbc87c50422622263, 0x3feecc667b5de565, 0x3c8b1c86e3e231d5, 0x3feed09bec4a2d33,
    0xbc91bbd1d3bcbb15, 0x3feed503b23e255d, 0x3c90cc319cee31d2, 0x3feed99e1330b358,
    0x3c8469846e735ab3, 0x3feede6b5579fdbf, 0xbc82dfcd978e9db4, 0x3feee36bbfd3f37a,
    0x3c8c1a7792cb3387, 0x3feee89f995ad3ad, 0xbc907b8f4ad1d9fa, 0x3feeee07298db666,
    0xbc55c3d956dcaeba, 0x3feef3a2b84f15fb, 0xbc90a40e3da6f640, 0x3feef9728de5593a,
    0xbc68d6f438ad9334, 0x3feeff76f2fb5e47, 0xbc91eee26b588a35, 0x3fef05b030a1064a,
    0x3c74ffd70a5fddcd, 0x3fef0c1e904bc1d2, 0xbc91bdfbfa9298ac, 0x3fef12c25bd71e09,
    0x3c736eae30af0cb3, 0x3fef199bdd85529c, 0x3c8ee3325c9ffd94, 0x3fef20ab5fffd07a,
    0x3c84e08fd10959ac, 0x3fef27f12e57d14b, 0x3c63cdaf384e1a67, 0x3fef2f6d9406e7b5,
    0x3c676b2c6c921968, 0x3fef3720dcef9069, 0xbc808a1883ccb5d2, 0x3fef3f0b555dc3fa,
    0xbc8fad5d3ffffa6f, 0x3fef472d4a07897c, 0xbc900dae3875a949, 0x3fef4f87080d89f2,
    0x3c74a385a63d07a7, 0x3fef5818dcfba487, 0xbc82919e2040220f, 0x3fef60e316c98398,
    0x3c8e5a50d5c192ac, 0x3fef69e603db3285, 0x3c843a59ac016b4b, 0x3fef7321f301b460,
    0xbc82d52107b43e1f, 0x3fef7c97337b9b5f, 0xbc892ab93b470dc9, 0x3fef864614f5a129,
    0x3c74b604603a88d3, 0x3fef902ee78b3ff6, 0x3c83c5ec519d7271, 0x3fef9a51fbc74c83,
    0xbc8ff7128fd391f0, 0x3fefa4afa2a490da, 0xbc8dae98e223747d, 0x3fefaf482d8e67f1,
    0x3c8ec3bc41aa2008, 0x3fefba1bee615a27, 0x3c842b94c3a9eb32, 0x3fefc52b376bba97,
    0x3c8a64a931d185ee, 0x3fefd0765b6e4540, 0xbc8e37bae43be3ed, 0x3fefdbfdad9cbe14,
    0x3c77893b4d91cd9d, 0x3fefe7c1819e90d8, 0x3c5305c14160cc89, 0x3feff3c22b8f71f1,
};

const ln2_hi: f64 = 6.93147180369123816490e-01;
const ln2_lo: f64 = 1.90821492927058770002e-10;
const ln2: f64 = 6.93147180559945286227e-01;
const expm1_q = [5]f64{
    -3.33333333333331316428e-02,
    1.58730158725481460165e-03,
    -7.93650757867487942473e-05,
    4.00821782732936239552e-06,
    -2.01099218183624371326e-07,
};

/// Returns e^x - 1 with the bits of glibc's FMA build of fdlibm's `expm1`.
pub fn expm1(x: f64) f64 {
    const hx_signed = high(x);
    const negative = hx_signed >> 31 != 0;
    const hx = hx_signed & 0x7fffffff;
    assert(hx <= 0x7fffffff);
    assert(negative == (bits(x) >> 63 != 0));
    if (hx >= 0x4043687A) {
        // Here |x| >= 56 * ln2.
        if (hx >= 0x40862E42) {
            if (hx >= 0x7ff00000) {
                if (std.math.isNan(x)) return x + x;
                return if (negative) -1.0 else x;
            }
            if (x > 7.09782712893383973096e+02) return std.math.inf(f64);
        }
        if (negative) return 1.0e-300 - 1.0;
    }
    if (hx < 0x3c900000) return x;
    if (hx <= 0x3fd62e42) return expm1Reduced(x, 0.0, 0);
    // Here |x| > 0.5 * ln2, and the reduction writes x = k * ln2 + hi - lo.
    var hi: f64 = undefined;
    var lo: f64 = undefined;
    var k: i32 = undefined;
    if (hx < 0x3FF0A2B2) {
        hi = if (negative) x + ln2_hi else x - ln2_hi;
        lo = if (negative) -ln2_lo else ln2_lo;
        k = if (negative) -1 else 1;
    } else {
        // GCC does not fuse this product with the sum, which sits in another basic block.
        const prod = 1.44269504088896338700e+00 * x;
        k = @intFromFloat(prod + @as(f64, if (negative) -0.5 else 0.5));
        const t: f64 = @floatFromInt(k);
        hi = fma(-t, ln2_hi, x);
        lo = t * ln2_lo;
    }
    const r = hi - lo;
    return expm1Reduced(r, (hi - r) - lo, k);
}

/// Returns 2^k * (1 + expm1(x + c)) - 1 for |x| <= 0.5 * ln2 and the correction `c`.
fn expm1Reduced(x: f64, c: f64, k: i32) f64 {
    assert(@abs(x) <= 0.35);
    assert(k >= -1100);
    assert(k <= 1100);
    const q = expm1_q;
    const hfx = 0.5 * x;
    const hxs = x * hfx;
    const r1_ = fma(hxs, q[0], 1.0);
    const h2 = hxs * hxs;
    const r2_ = fma(hxs, q[2], q[1]);
    const h4 = h2 * h2;
    const r3_ = fma(hxs, q[4], q[3]);
    const r1 = fma(h4, r3_, fma(h2, r2_, r1_));
    const t = fma(-r1, hfx, 3.0);
    var e = hxs * ((r1 - t) / fma(-x, t, 6.0));
    assert(!std.math.isNan(e));
    if (k == 0) return x - fma(x, e, -hxs);
    e = fma(x, e - c, -c);
    e -= hxs;
    if (k == -1) return fma(0.5, x - e, -0.5);
    if (k == 1) {
        if (x < -0.25) return -2.0 * (e - (x + 0.5));
        return fma(2.0, x - e, 1.0);
    }
    const kk: u32 = @bitCast(k);
    if (k <= -2 or k > 56) {
        const y = 1.0 - (e - x);
        return withHigh(y, high(y) +% (kk << 20)) - 1.0;
    }
    if (k < 20) {
        const t1 = withHigh(1.0, 0x3ff00000 - (@as(u32, 0x200000) >> @intCast(kk)));
        const y = t1 - (e - x);
        return withHigh(y, high(y) +% (kk << 20));
    }
    const t2 = withHigh(1.0, (0x3ff - kk) << 20);
    var y = x - (e + t2);
    y += 1.0;
    return withHigh(y, high(y) +% (kk << 20));
}

const log1p_lp = [7]f64{
    6.666666666666735130e-01,
    3.999999999940941908e-01,
    2.857142874366239149e-01,
    2.222219843214978396e-01,
    1.818357216161805012e-01,
    1.531383769920937332e-01,
    1.479819860511658591e-01,
};

/// Returns log(1 + x) with the bits of glibc's FMA build of fdlibm's `log1p`.
pub fn log1p(x: f64) f64 {
    const hx: i32 = @bitCast(high(x));
    const ax = hx & 0x7fffffff;
    assert(ax >= 0);
    assert((hx < 0) == (bits(x) >> 63 != 0));
    if (hx < 0x3FDA827A) {
        // Here x < 0.41422.
        if (ax >= 0x3ff00000) {
            if (x == -1.0) return -std.math.inf(f64);
            return (x - x) / (x - x);
        }
        if (ax < 0x3e200000) {
            if (ax < 0x3c900000) return x;
            return fma(-(x * x), 0.5, x);
        }
        if (hx > 0 or hx <= @as(i32, @bitCast(@as(u32, 0xbfd2bec3)))) {
            // Here -0.2929 < x < 0.41422, so no reduction applies.
            return log1pReduced(x, 0.0, 0, 1);
        }
    } else if (hx >= 0x7ff00000) return x + x;
    var u: f64 = undefined;
    var c: f64 = 0.0;
    if (hx < 0x43400000) {
        u = 1.0 + x;
        const k0: i32 = @as(i32, @bitCast(high(u) >> 20)) - 1023;
        c = if (k0 > 0) 1.0 - (u - x) else x - (u - 1.0);
        c /= u;
    } else u = x;
    var hu: u32 = high(u);
    var k: i32 = @as(i32, @bitCast(hu >> 20)) - 1023;
    hu &= 0x000fffff;
    if (hu < 0x6a09e) {
        u = withHigh(u, hu | 0x3ff00000);
    } else {
        k += 1;
        u = withHigh(u, hu | 0x3fe00000);
        hu = (0x00100000 - hu) >> 2;
    }
    assert(hu <= 0x000fffff);
    return log1pReduced(u - 1.0, c, k, hu);
}

/// Returns k * ln2 + log(1 + f) + c, where `hu` is zero when |f| < 2^-20.
fn log1pReduced(f: f64, c: f64, k: i32, hu: u32) f64 {
    assert(@abs(f) < 0.42);
    assert(k >= -1100);
    assert(k <= 1100);
    const kd: f64 = @floatFromInt(k);
    const hfsq = (0.5 * f) * f;
    if (hu == 0) {
        if (f == 0.0) {
            if (k == 0) return 0.0;
            return fma(kd, ln2_hi, fma(kd, ln2_lo, c));
        }
        const r = hfsq * fma(-0.66666666666666666, f, 1.0);
        if (k == 0) return f - r;
        return fma(kd, ln2_hi, -((r - fma(kd, ln2_lo, c)) - f));
    }
    const p = log1p_lp;
    const s = f / (2.0 + f);
    const z = s * s;
    const r2_ = fma(z, p[2], p[1]);
    const r3_ = fma(z, p[4], p[3]);
    const r4_ = fma(z, p[6], p[5]);
    const z2 = z * z;
    const z4 = z2 * z2;
    const z6 = z4 * z2;
    const r = fma(z6, r4_, fma(z4, r3_, fma(z, p[0], z2 * r2_)));
    const sr = s * (hfsq + r);
    if (k == 0) return f - (hfsq - sr);
    return fma(kd, ln2_hi, -((hfsq - (sr + fma(kd, ln2_lo, c))) - f));
}

/// Returns sinh(x) as glibc's fdlibm `sinh` does, on its `expm1` and `exp`.
pub fn sinh(x: f64) f64 {
    const jx = high(x);
    const ix = jx & 0x7fffffff;
    assert(ix <= 0x7fffffff);
    assert((jx >> 31 != 0) == (bits(x) >> 63 != 0));
    if (ix >= 0x7ff00000) return x + x;
    const h: f64 = if (jx >> 31 != 0) -0.5 else 0.5;
    if (ix < 0x40360000) {
        // Here |x| < 22, and below 2^-28 sinh(x) rounds to x.
        if (ix < 0x3e300000) return x;
        const t = expm1(@abs(x));
        if (ix < 0x3ff00000) return h * (2.0 * t - t * t / (t + 1.0));
        return h * (t + t / (t + 1.0));
    }
    if (ix < 0x40862e42) return h * exp(@abs(x));
    // Near the overflow threshold, exp(|x| / 2) squared keeps the result finite.
    if (bits(@abs(x)) <= 0x408633ce8fb9f87d) {
        const w = exp(0.5 * @abs(x));
        const t = h * w;
        return t * w;
    }
    return x * 1.0e307;
}

/// Returns cosh(x) as glibc's fdlibm `cosh` does, on its `expm1` and `exp`.
pub fn cosh(x: f64) f64 {
    const ix = high(x) & 0x7fffffff;
    assert(ix <= 0x7fffffff);
    assert(ix == high(@abs(x)));
    if (ix < 0x40360000) {
        if (ix < 0x3fd62e43) {
            // Here |x| < ln2 / 2.
            if (ix < 0x3c800000) return 1.0;
            const t = expm1(@abs(x));
            const w = 1.0 + t;
            return 1.0 + (t * t) / (w + w);
        }
        const t = exp(@abs(x));
        return 0.5 * t + 0.5 / t;
    }
    if (ix < 0x40862e42) return 0.5 * exp(@abs(x));
    if (bits(@abs(x)) <= 0x408633ce8fb9f87d) {
        const w = exp(0.5 * @abs(x));
        const t = 0.5 * w;
        return t * w;
    }
    if (ix >= 0x7ff00000) return x * x;
    return std.math.inf(f64);
}

/// Returns tanh(x) as glibc's fdlibm `tanh` does, on its `expm1`.
pub fn tanh(x: f64) f64 {
    const jx = high(x);
    const ix = jx & 0x7fffffff;
    const positive = jx >> 31 == 0;
    assert(ix <= 0x7fffffff);
    assert(positive == (bits(x) >> 63 == 0));
    if (ix >= 0x7ff00000) {
        if (positive) return 1.0 / x + 1.0;
        return 1.0 / x - 1.0;
    }
    const z = if (ix < 0x40360000) blk: {
        if (bits(x) << 1 == 0) return x;
        if (ix < 0x3c800000) return x * (1.0 + x);
        if (ix >= 0x3ff00000) {
            const t = expm1(2.0 * @abs(x));
            break :blk 1.0 - 2.0 / (t + 2.0);
        }
        const t = expm1(-2.0 * @abs(x));
        break :blk -t / (t + 2.0);
    } else 1.0 - 1.0e-300;
    return if (positive) z else -z;
}

/// Returns asinh(x) as glibc's fdlibm `asinh` does, on its `log` and `log1p`.
pub fn asinh(x: f64) f64 {
    const ix = high(x) & 0x7fffffff;
    assert(ix <= 0x7fffffff);
    assert(ix == high(@abs(x)));
    if (ix < 0x3e300000) return x;
    const xa = @abs(x);
    const w = if (ix > 0x41b00000) blk: {
        // Here |x| > 2^28.
        if (ix >= 0x7ff00000) return x + x;
        break :blk log(xa) + ln2;
    } else if (ix > 0x40000000)
        log(2.0 * xa + 1.0 / (@sqrt(xa * xa + 1.0) + xa))
    else
        log1p(xa + xa * xa / (1.0 + @sqrt(1.0 + xa * xa)));
    return std.math.copysign(w, x);
}

/// Returns acosh(x) as glibc's fdlibm `acosh` does, on its `log` and `log1p`.
pub fn acosh(x: f64) f64 {
    const hx: i64 = @bitCast(bits(x));
    assert((hx < 0) == (bits(x) >> 63 != 0));
    assert(hx == @as(i64, @bitCast(bits(x))));
    if (hx > 0x4000000000000000) {
        if (hx >= 0x41b0000000000000) {
            // Here x > 2^28, or x is infinite or NaN.
            if (hx >= 0x7ff0000000000000) return x + x;
            return log(x) + ln2;
        }
        const t = x * x;
        return log(2.0 * x - 1.0 / (x + @sqrt(t - 1.0)));
    }
    if (hx > 0x3ff0000000000000) {
        const t = x - 1.0;
        return log1p(t + @sqrt(2.0 * t + t * t));
    }
    if (hx == 0x3ff0000000000000) return 0.0;
    return (x - x) / (x - x);
}

/// Returns atanh(x) as glibc's `atanh` does, on its `log1p`.
pub fn atanh(x: f64) f64 {
    const xa = @abs(x);
    assert(!(xa < 0.0));
    assert(std.math.isNan(x) or xa == @abs(x));
    const t = if (xa < 0.5) blk: {
        if (xa < 0x1.0p-28) return x;
        const t2 = xa + xa;
        break :blk 0.5 * log1p(t2 + t2 * xa / (1.0 - xa));
    } else if (xa < 1.0)
        0.5 * log1p((xa + xa) / (1.0 - xa))
    else {
        if (xa > 1.0 or std.math.isNan(xa)) return (x - x) / (x - x);
        return x / 0.0;
    };
    return std.math.copysign(t, x);
}

/// Returns sqrt(ax^2 + ay^2) for ax >= ay >= 0 with no overflow or underflow in the squares,
/// with the correction step of Borges's MyHypot3.
fn hypotKernel(ax: f64, ay: f64) f64 {
    assert(ax >= ay);
    assert(ay >= 0.0);
    var h = @sqrt(ax * ax + ay * ay);
    var t1: f64 = undefined;
    var t2: f64 = undefined;
    if (h <= 2.0 * ay) {
        const delta = h - ay;
        t1 = ax * (2.0 * delta - ax);
        t2 = (delta - 2.0 * (ax - ay)) * delta;
    } else {
        const delta = h - ax;
        t1 = 2.0 * delta * (ax - 2.0 * ay);
        t2 = (4.0 * delta - ay) * ay + delta * delta;
    }
    h -= (t1 + t2) / (2.0 * h);
    assert(h > 0.0);
    return h;
}

/// Returns sqrt(x^2 + y^2) as C's `hypot` does, with glibc's bits.
pub fn hypot(x: f64, y: f64) f64 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
        if (std.math.isInf(x) or std.math.isInf(y)) return std.math.inf(f64);
        return x + y;
    }
    const ax = @max(@abs(x), @abs(y));
    const ay = @min(@abs(x), @abs(y));
    assert(ax >= ay);
    assert(ay >= 0.0);
    const scale: f64 = 0x1p-600;
    const eps: f64 = 0x1p-54;
    if (ax > 0x1p511) {
        // Scale huge inputs down, unless ay is too small to matter.
        if (ay <= ax * eps) return ax + ay;
        return hypotKernel(ax * scale, ay * scale) / scale;
    }
    if (ay < 0x1p-459) {
        // Scale tiny inputs up, unless ay is too small to matter.
        if (ax >= ay / eps) return ax + ay;
        return hypotKernel(ax / scale, ay / scale) * scale;
    }
    if (ay <= ax * eps) return ax + ay;
    return hypotKernel(ax, ay);
}

/// A double-double: the unevaluated sum hi + lo with |lo| at most half an ulp of hi.
const Dd = struct { hi: f64, lo: f64 };

const dd_pi = Dd{ .hi = 0x1.921fb54442d18p+1, .lo = 0x1.1a62633145c07p-53 };
const dd_pi_2 = Dd{ .hi = 0x1.921fb54442d18p+0, .lo = 0x1.1a62633145c07p-54 };
const dd_third = Dd{ .hi = 0x1.5555555555555p-2, .lo = 0x1.5555555555555p-56 };

fn fastTwoSum(a: f64, b: f64) Dd {
    const s = a + b;
    return .{ .hi = s, .lo = b - (s - a) };
}

fn twoSum(a: f64, b: f64) Dd {
    const s = a + b;
    const bb = s - a;
    return .{ .hi = s, .lo = (a - (s - bb)) + (b - bb) };
}

fn ddAdd(x: Dd, y: Dd) Dd {
    const s = twoSum(x.hi, y.hi);
    const t = twoSum(x.lo, y.lo);
    const u = fastTwoSum(s.hi, s.lo + t.hi);
    return fastTwoSum(u.hi, u.lo + t.lo);
}

fn ddSub(x: Dd, y: Dd) Dd {
    return ddAdd(x, .{ .hi = -y.hi, .lo = -y.lo });
}

fn ddMul(x: Dd, y: Dd) Dd {
    const p = x.hi * y.hi;
    const e = fma(x.hi, y.hi, -p);
    return fastTwoSum(p, e + (x.hi * y.lo + x.lo * y.hi));
}

/// Returns x / y for y > 0, to about 2^-104 relative.
fn ddDiv(x: Dd, y: Dd) Dd {
    assert(y.hi > 0.0);
    assert(std.math.isFinite(y.hi));
    const q1 = x.hi / y.hi;
    const p = q1 * y.hi;
    const pe = fma(q1, y.hi, -p);
    const r = (((x.hi - p) - pe) + x.lo) - q1 * y.lo;
    return fastTwoSum(q1, r / y.hi);
}

/// Returns sqrt(x) for x > 0, to about 2^-104 relative.
fn ddSqrt(x: Dd) Dd {
    assert(x.hi > 0.0);
    assert(std.math.isFinite(x.hi));
    const s = @sqrt(x.hi);
    const r = fma(-s, s, x.hi) + x.lo;
    return fastTwoSum(s, r / (2.0 * s));
}

/// Returns atan(t) for 0 <= t <= 1, to about 2^-84 relative, from atan(j/64) and the series
/// of atan(d) for d = (t - j/64) / (1 + t * j/64), with |d| <= 2^-7.
fn atanUnit(t: Dd) Dd {
    assert(t.hi >= 0.0);
    assert(t.hi <= 1.0);
    const j: u32 = @intFromFloat(@round(t.hi * 64.0));
    const c = @as(f64, @floatFromInt(j)) / 64.0;
    // Here t.hi - c is exact: c = 0, or c and t.hi lie within a factor of two.
    const num = fastTwoSum(t.hi - c, t.lo);
    const tc = Dd{ .hi = t.hi * c, .lo = fma(t.hi, c, -(t.hi * c)) + t.lo * c };
    const den = ddAdd(.{ .hi = 1.0, .lo = 0.0 }, tc);
    const d = ddDiv(num, den);
    assert(@abs(d.hi) <= 0x1.01p-7);
    const s = ddMul(d, d);
    const sh = s.hi;
    const r = 1.0 / 5.0 + sh * (-1.0 / 7.0 + sh * (1.0 / 9.0 + sh * (-1.0 / 11.0 +
        sh * (1.0 / 13.0 - sh * (1.0 / 15.0)))));
    const b = ddSub(twoSum(0.0, sh * r), dd_third);
    const series = ddAdd(d, ddMul(ddMul(d, s), b));
    const e = atan_tab[j];
    const y = ddAdd(.{ .hi = e[0], .lo = e[1] }, series);
    assert(y.hi >= 0.0);
    assert(y.hi <= 0x1.921fb54442d19p-1);
    return y;
}

/// Returns atan(n / d) in [0, pi/2] for n, d >= 0, not both zero, with no overflow or
/// underflow in their quotient's double-double.
fn atanRatio(n: Dd, d: Dd) Dd {
    assert(n.hi >= 0.0);
    assert(d.hi >= 0.0);
    const y = if (n.hi <= d.hi) atanUnit(ddDiv(n, d)) else ddSub(dd_pi_2, atanUnit(ddDiv(d, n)));
    assert(y.hi >= 0.0);
    assert(y.hi <= dd_pi_2.hi);
    return y;
}

/// Returns the correctly rounded atan(x), except on inputs no 2^-84 bound decides.
pub fn atan(x: f64) f64 {
    const a = @abs(x);
    assert(std.math.isNan(x) or a >= 0.0);
    assert(std.math.isNan(x) or std.math.copysign(a, x) == x);
    if (std.math.isNan(x)) return x + x;
    // Below 2^-27, x^3 / 3 is less than half an ulp of x, and above 2^60, 1 / x is less than
    // half an ulp of pi/2.
    if (a < 0x1p-27) return x;
    if (a > 0x1p60) return std.math.copysign(dd_pi_2.hi, x);
    const y = atanRatio(.{ .hi = a, .lo = 0.0 }, .{ .hi = 1.0, .lo = 0.0 });
    const r = y.hi + y.lo;
    assert(r <= dd_pi_2.hi);
    return std.math.copysign(r, x);
}

/// Returns the correctly rounded atan2(y, x), with C99 Annex F's special cases.
pub fn atan2(y: f64, x: f64) f64 {
    if (std.math.isNan(x) or std.math.isNan(y)) return x + y;
    const ay = @abs(y);
    const ax = @abs(x);
    const negx = std.math.signbit(x);
    assert(ay >= 0.0);
    assert(ax >= 0.0);
    const r = atan2Special(ay, ax, negx) orelse atan2Finite(ay, ax, negx);
    return std.math.copysign(r, y);
}

/// Returns atan2(ay, ±ax) for positive finite ay and ax.
fn atan2Finite(ay: f64, ax: f64, negx: bool) f64 {
    assert(ay > 0.0);
    assert(ax > 0.0);
    // Scale both so the larger lies in [1, 2), which keeps the quotient's remainder exact
    // whenever the smaller stays above 2^-900.
    const pre: f64 = if (@max(ay, ax) > 0x1p1000) 0x1p-600 else if (@max(ay, ax) < 0x1p-1000)
        0x1p600
    else
        1.0;
    const e: i32 = @as(i32, @intCast(bits(@max(ay, ax) * pre) >> 52)) - 1023;
    assert(e > -1023);
    assert(e < 1023);
    const f = float(@as(u64, @intCast(1023 - e)) << 52);
    const sy = (ay * pre) * f;
    const sx = (ax * pre) * f;
    if (@min(sy, sx) < 0x1p-900) {
        // Here the quotient lies below 2^-899, so atan of it rounds to the quotient itself, and
        // pi or pi/2 absorbs it.
        if (sx < sy) return dd_pi_2.hi;
        if (negx) return dd_pi.hi;
        return ay / ax;
    }
    const base = atanRatio(.{ .hi = sy, .lo = 0.0 }, .{ .hi = sx, .lo = 0.0 });
    if (!negx) return base.hi + base.lo;
    const v = ddSub(dd_pi, base);
    return v.hi + v.lo;
}

/// Returns atan2(|y|, x) for a zero or an infinity among the operands, or null otherwise.
fn atan2Special(ay: f64, ax: f64, negx: bool) ?f64 {
    assert(ay >= 0.0);
    assert(ax >= 0.0);
    if (std.math.isInf(ax)) {
        if (std.math.isInf(ay)) return if (negx) 0x1.2d97c7f3321d2p1 else 0x1.921fb54442d18p-1;
        return if (negx) dd_pi.hi else 0.0;
    }
    if (std.math.isInf(ay) or ax == 0.0) {
        if (ay == 0.0) return if (negx) dd_pi.hi else 0.0;
        return dd_pi_2.hi;
    }
    if (ay == 0.0) return if (negx) dd_pi.hi else 0.0;
    return null;
}

/// Returns 1 - x^2 for |x| < 1 as a double-double, exact to about 2^-104 relative.
fn oneMinusSquare(x: f64) Dd {
    const p = x * x;
    const pe = fma(x, x, -p);
    assert(p <= 1.0);
    assert(p >= 0.0);
    const y = ddAdd(twoSum(1.0, -p), .{ .hi = -pe, .lo = 0.0 });
    assert(y.hi > 0.0);
    return y;
}

/// Returns the correctly rounded asin(x), except on inputs no 2^-84 bound decides.
pub fn asin(x: f64) f64 {
    const a = @abs(x);
    assert(std.math.isNan(x) or a >= 0.0);
    assert(std.math.isNan(x) or std.math.copysign(a, x) == x);
    if (std.math.isNan(x)) return x + x;
    if (a > 1.0) return (x - x) / (x - x);
    if (a == 1.0) return std.math.copysign(dd_pi_2.hi, x);
    // Below 2^-27, x^3 / 6 is less than half an ulp of x.
    if (a < 0x1p-27) return x;
    const y = atanRatio(.{ .hi = a, .lo = 0.0 }, ddSqrt(oneMinusSquare(a)));
    const r = y.hi + y.lo;
    assert(r <= dd_pi_2.hi);
    return std.math.copysign(r, x);
}

/// Returns the correctly rounded acos(x), except on inputs no 2^-84 bound decides.
pub fn acos(x: f64) f64 {
    const a = @abs(x);
    assert(std.math.isNan(x) or a >= 0.0);
    assert(std.math.isNan(x) or std.math.copysign(a, x) == x);
    if (std.math.isNan(x)) return x + x;
    if (a > 1.0) return (x - x) / (x - x);
    if (x == 1.0) return 0.0;
    if (x == -1.0) return dd_pi.hi;
    // Below 2^-60, acos(x) rounds to pi/2.
    if (a < 0x1p-60) return dd_pi_2.hi;
    const base = atanRatio(ddSqrt(oneMinusSquare(a)), .{ .hi = a, .lo = 0.0 });
    const y = if (x > 0.0) base else ddSub(dd_pi, base);
    assert(y.hi >= 0.0);
    return y.hi + y.lo;
}

// Generated with mpmath at 300 bits: atan(j / 64) for j = 0..64 as double-doubles.
const atan_tab = [65][2]f64{
    .{ 0.0, 0.0 },
    .{ 0x1.fff555bbb729bp-7, -0x1.220c39d4dff50p-61 },
    .{ 0x1.ffd55bba97625p-6, -0x1.5ec431444912cp-60 },
    .{ 0x1.7fb818430da2ap-5, -0x1.86ef8f794f105p-63 },
    .{ 0x1.ff55bb72cfdeap-5, -0x1.c934d86d23f1dp-60 },
    .{ 0x1.3f59f0e7c559dp-4, 0x1.ac4ce285df847p-58 },
    .{ 0x1.7ee182602f10fp-4, -0x1.cfb654c0c3d98p-58 },
    .{ 0x1.be39ebe6f07c3p-4, 0x1.f7b8f29a05987p-58 },
    .{ 0x1.fd5ba9aac2f6ep-4, -0x1.cd37686760c17p-59 },
    .{ 0x1.1e1fafb043727p-3, -0x1.b485914dacf8cp-59 },
    .{ 0x1.3d6eee8c6626cp-3, 0x1.61a3b0ce9281bp-57 },
    .{ 0x1.5c9811e3ec26ap-3, -0x1.054ab2c010f3dp-58 },
    .{ 0x1.7b97b4bce5b02p-3, 0x1.347b0b4f881cap-58 },
    .{ 0x1.9a6a8e96c8626p-3, 0x1.cf601e7b4348ep-59 },
    .{ 0x1.b90d7529260a2p-3, 0x1.17b10d2e0e5abp-61 },
    .{ 0x1.d77d5df205736p-3, 0x1.c648d1534597ep-57 },
    .{ 0x1.f5b75f92c80ddp-3, 0x1.8ab6e3cf7afbdp-57 },
    .{ 0x1.09dc597d86362p-2, 0x1.62e47390cb865p-56 },
    .{ 0x1.18bf5a30bf178p-2, 0x1.30ca4748b1bf9p-57 },
    .{ 0x1.278372057ef46p-2, -0x1.077cdd36dfc81p-56 },
    .{ 0x1.362773707ebccp-2, -0x1.963a544b672d8p-57 },
    .{ 0x1.44aa436c2af0ap-2, -0x1.5d5e43c55b3bap-56 },
    .{ 0x1.530ad9951cd4ap-2, -0x1.2566480884082p-57 },
    .{ 0x1.614840309cfe2p-2, -0x1.a725715711f00p-56 },
    .{ 0x1.6f61941e4def1p-2, -0x1.c63aae6f6e918p-56 },
    .{ 0x1.7d5604b63b3f7p-2, 0x1.69c885c2b249ap-56 },
    .{ 0x1.8b24d394a1b25p-2, 0x1.b6d0ba3748fa8p-56 },
    .{ 0x1.98cd5454d6b18p-2, 0x1.9e6c988fd0a77p-56 },
    .{ 0x1.a64eec3cc23fdp-2, -0x1.24dec1b50b7ffp-56 },
    .{ 0x1.b3a911da65c6cp-2, 0x1.ae187b1ca5040p-56 },
    .{ 0x1.c0db4c94ec9f0p-2, -0x1.cc1ce70934c34p-56 },
    .{ 0x1.cde53432c1351p-2, -0x1.a2cfa4418f1adp-56 },
    .{ 0x1.dac670561bb4fp-2, 0x1.a2b7f222f65e2p-56 },
    .{ 0x1.e77eb7f175a34p-2, 0x1.0e53dc1bf3435p-56 },
    .{ 0x1.f40dd0b541418p-2, -0x1.a3992dc382a23p-57 },
    .{ 0x1.0039c73c1a40cp-1, -0x1.b32c949c9d593p-55 },
    .{ 0x1.0657e94db30d0p-1, -0x1.d5b495f6349e6p-56 },
    .{ 0x1.0c6145b5b43dap-1, 0x1.974fa13b5404fp-58 },
    .{ 0x1.1255d9bfbd2a9p-1, -0x1.2bdaee1c0ee35p-58 },
    .{ 0x1.1835a88be7c13p-1, 0x1.c621cec00c301p-55 },
    .{ 0x1.1e00babdefeb4p-1, -0x1.928df287a668fp-58 },
    .{ 0x1.23b71e2cc9e6ap-1, 0x1.c421c9f38224ep-57 },
    .{ 0x1.2958e59308e31p-1, -0x1.09e73b0c6c087p-56 },
    .{ 0x1.2ee628406cbcap-1, 0x1.c5d5e9ff0cf8dp-55 },
    .{ 0x1.345f01cce37bbp-1, 0x1.1021137c71102p-55 },
    .{ 0x1.39c391cd4171ap-1, -0x1.2304331d8bf46p-55 },
    .{ 0x1.3f13fb89e96f4p-1, 0x1.ecf8b492644f0p-56 },
    .{ 0x1.445065b795b56p-1, -0x1.f76d0163f79c8p-56 },
    .{ 0x1.4978fa3269ee1p-1, 0x1.2419a87f2a458p-56 },
    .{ 0x1.4e8de5bb6ec04p-1, 0x1.4a33dbeb3796cp-55 },
    .{ 0x1.538f57b89061fp-1, -0x1.1bb74abda520cp-55 },
    .{ 0x1.587d81f732fbbp-1, -0x1.5e5c9d8c5a950p-56 },
    .{ 0x1.5d58987169b18p-1, 0x1.0028e4bc5e7cap-57 },
    .{ 0x1.6220d115d7b8ep-1, -0x1.2b785350ee8c1p-57 },
    .{ 0x1.66d663923e087p-1, -0x1.6ea6febe8bbbap-56 },
    .{ 0x1.6b798920b3d99p-1, -0x1.a80386188c50ep-55 },
    .{ 0x1.700a7c5784634p-1, -0x1.8c34d25aadef6p-56 },
    .{ 0x1.748978fba8e0fp-1, 0x1.7b2a6165884a1p-59 },
    .{ 0x1.78f6bbd5d315ep-1, 0x1.406a089803740p-55 },
    .{ 0x1.7d528289fa093p-1, 0x1.560821e2f3aa9p-55 },
    .{ 0x1.819d0b7158a4dp-1, -0x1.bf76229d3b917p-56 },
    .{ 0x1.85d69576cc2c5p-1, 0x1.6b66e7fc8b8c3p-57 },
    .{ 0x1.89ff5ff57f1f8p-1, -0x1.55b9a5e177a1bp-55 },
    .{ 0x1.8e17aa99cc05ep-1, -0x1.ec182ab042f61p-56 },
    .{ 0x1.921fb54442d18p-1, 0x1.1a62633145c07p-55 },
};

// Copied from optimized-routines `math/scalar/ha/log_data.c` (N = 128): 1/c and log(c).
const log_tab = [128][2]f64{
    .{ 0x1.734f0c3e0de9fp+0, -0x1.7cc7f79e69000p-2 },
    .{ 0x1.713786a2ce91fp+0, -0x1.76feec20d0000p-2 },
    .{ 0x1.6f26008fab5a0p+0, -0x1.713e31351e000p-2 },
    .{ 0x1.6d1a61f138c7dp+0, -0x1.6b85b38287800p-2 },
    .{ 0x1.6b1490bc5b4d1p+0, -0x1.65d5590807800p-2 },
    .{ 0x1.69147332f0cbap+0, -0x1.602d076180000p-2 },
    .{ 0x1.6719f18224223p+0, -0x1.5a8ca86909000p-2 },
    .{ 0x1.6524f99a51ed9p+0, -0x1.54f4356035000p-2 },
    .{ 0x1.63356aa8f24c4p+0, -0x1.4f637c36b4000p-2 },
    .{ 0x1.614b36b9ddc14p+0, -0x1.49da7fda85000p-2 },
    .{ 0x1.5f66452c65c4cp+0, -0x1.445923989a800p-2 },
    .{ 0x1.5d867b5912c4fp+0, -0x1.3edf439b0b800p-2 },
    .{ 0x1.5babccb5b90dep+0, -0x1.396ce448f7000p-2 },
    .{ 0x1.59d61f2d91a78p+0, -0x1.3401e17bda000p-2 },
    .{ 0x1.5805612465687p+0, -0x1.2e9e2ef468000p-2 },
    .{ 0x1.56397cee76bd3p+0, -0x1.2941b3830e000p-2 },
    .{ 0x1.54725e2a77f93p+0, -0x1.23ec58cda8800p-2 },
    .{ 0x1.52aff42064583p+0, -0x1.1e9e129279000p-2 },
    .{ 0x1.50f22dbb2bddfp+0, -0x1.1956d2b48f800p-2 },
    .{ 0x1.4f38f4734ded7p+0, -0x1.141679ab9f800p-2 },
    .{ 0x1.4d843cfde2840p+0, -0x1.0edd094ef9800p-2 },
    .{ 0x1.4bd3ec078a3c8p+0, -0x1.09aa518db1000p-2 },
    .{ 0x1.4a27fc3e0258ap+0, -0x1.047e65263b800p-2 },
    .{ 0x1.4880524d48434p+0, -0x1.feb224586f000p-3 },
    .{ 0x1.46dce1b192d0bp+0, -0x1.f474a7517b000p-3 },
    .{ 0x1.453d9d3391854p+0, -0x1.ea4443d103000p-3 },
    .{ 0x1.43a2744b4845ap+0, -0x1.e020d44e9b000p-3 },
    .{ 0x1.420b54115f8fbp+0, -0x1.d60a22977f000p-3 },
    .{ 0x1.40782da3ef4b1p+0, -0x1.cc00104959000p-3 },
    .{ 0x1.3ee8f5d57fe8fp+0, -0x1.c202956891000p-3 },
    .{ 0x1.3d5d9a00b4ce9p+0, -0x1.b81178d811000p-3 },
    .{ 0x1.3bd60c010c12bp+0, -0x1.ae2c9ccd3d000p-3 },
    .{ 0x1.3a5242b75dab8p+0, -0x1.a45402e129000p-3 },
    .{ 0x1.38d22cd9fd002p+0, -0x1.9a877681df000p-3 },
    .{ 0x1.3755bc5847a1cp+0, -0x1.90c6d69483000p-3 },
    .{ 0x1.35dce49ad36e2p+0, -0x1.87120a645c000p-3 },
    .{ 0x1.34679984dd440p+0, -0x1.7d68fb4143000p-3 },
    .{ 0x1.32f5cceffcb24p+0, -0x1.73cb83c627000p-3 },
    .{ 0x1.3187775a10d49p+0, -0x1.6a39a9b376000p-3 },
    .{ 0x1.301c8373e3990p+0, -0x1.60b3154b7a000p-3 },
    .{ 0x1.2eb4ebb95f841p+0, -0x1.5737d76243000p-3 },
    .{ 0x1.2d50a0219a9d1p+0, -0x1.4dc7b8fc23000p-3 },
    .{ 0x1.2bef9a8b7fd2ap+0, -0x1.4462c51d20000p-3 },
    .{ 0x1.2a91c7a0c1babp+0, -0x1.3b08abc830000p-3 },
    .{ 0x1.293726014b530p+0, -0x1.31b996b490000p-3 },
    .{ 0x1.27dfa5757a1f5p+0, -0x1.2875490a44000p-3 },
    .{ 0x1.268b39b1d3bbfp+0, -0x1.1f3b9f879a000p-3 },
    .{ 0x1.2539d838ff5bdp+0, -0x1.160c8252ca000p-3 },
    .{ 0x1.23eb7aac9083bp+0, -0x1.0ce7f57f72000p-3 },
    .{ 0x1.22a012ba940b6p+0, -0x1.03cdc49fea000p-3 },
    .{ 0x1.2157996cc4132p+0, -0x1.f57bdbc4b8000p-4 },
    .{ 0x1.201201dd2fc9bp+0, -0x1.e370896404000p-4 },
    .{ 0x1.1ecf4494d480bp+0, -0x1.d17983ef94000p-4 },
    .{ 0x1.1d8f5528f6569p+0, -0x1.bf9674ed8a000p-4 },
    .{ 0x1.1c52311577e7cp+0, -0x1.adc79202f6000p-4 },
    .{ 0x1.1b17c74cb26e9p+0, -0x1.9c0c3e7288000p-4 },
    .{ 0x1.19e010c2c1ab6p+0, -0x1.8a646b372c000p-4 },
    .{ 0x1.18ab07bb670bdp+0, -0x1.78d01b3ac0000p-4 },
    .{ 0x1.1778a25efbcb6p+0, -0x1.674f145380000p-4 },
    .{ 0x1.1648d354c31dap+0, -0x1.55e0e6d878000p-4 },
    .{ 0x1.151b990275fddp+0, -0x1.4485cdea1e000p-4 },
    .{ 0x1.13f0ea432d24cp+0, -0x1.333d94d6aa000p-4 },
    .{ 0x1.12c8b7210f9dap+0, -0x1.22079f8c56000p-4 },
    .{ 0x1.11a3028ecb531p+0, -0x1.10e4698622000p-4 },
    .{ 0x1.107fbda8434afp+0, -0x1.ffa6c6ad20000p-5 },
    .{ 0x1.0f5ee0f4e6bb3p+0, -0x1.dda8d4a774000p-5 },
    .{ 0x1.0e4065d2a9fcep+0, -0x1.bbcece4850000p-5 },
    .{ 0x1.0d244632ca521p+0, -0x1.9a1894012c000p-5 },
    .{ 0x1.0c0a77ce2981ap+0, -0x1.788583302c000p-5 },
    .{ 0x1.0af2f83c636d1p+0, -0x1.5715e67d68000p-5 },
    .{ 0x1.09ddb98a01339p+0, -0x1.35c8a49658000p-5 },
    .{ 0x1.08cabaf52e7dfp+0, -0x1.149e364154000p-5 },
    .{ 0x1.07b9f2f4e28fbp+0, -0x1.e72c082eb8000p-6 },
    .{ 0x1.06ab58c358f19p+0, -0x1.a55f152528000p-6 },
    .{ 0x1.059eea5ecf92cp+0, -0x1.63d62cf818000p-6 },
    .{ 0x1.04949cdd12c90p+0, -0x1.228fb8caa0000p-6 },
    .{ 0x1.038c6c6f0ada9p+0, -0x1.c317b20f90000p-7 },
    .{ 0x1.02865137932a9p+0, -0x1.419355daa0000p-7 },
    .{ 0x1.0182427ea7348p+0, -0x1.81203c2ec0000p-8 },
    .{ 0x1.008040614b195p+0, -0x1.0040979240000p-9 },
    .{ 0x1.fe01ff726fa1ap-1, 0x1.feff384900000p-9 },
    .{ 0x1.fa11cc261ea74p-1, 0x1.7dc41353d0000p-7 },
    .{ 0x1.f6310b081992ep-1, 0x1.3cea3c4c28000p-6 },
    .{ 0x1.f25f63ceeadcdp-1, 0x1.b9fc114890000p-6 },
    .{ 0x1.ee9c8039113e7p-1, 0x1.1b0d8ce110000p-5 },
    .{ 0x1.eae8078cbb1abp-1, 0x1.58a5bd001c000p-5 },
    .{ 0x1.e741aa29d0c9bp-1, 0x1.95c8340d88000p-5 },
    .{ 0x1.e3a91830a99b5p-1, 0x1.d276aef578000p-5 },
    .{ 0x1.e01e009609a56p-1, 0x1.07598e598c000p-4 },
    .{ 0x1.dca01e577bb98p-1, 0x1.253f5e30d2000p-4 },
    .{ 0x1.d92f20b7c9103p-1, 0x1.42edd8b380000p-4 },
    .{ 0x1.d5cac66fb5ccep-1, 0x1.606598757c000p-4 },
    .{ 0x1.d272caa5ede9dp-1, 0x1.7da76356a0000p-4 },
    .{ 0x1.cf26e3e6b2ccdp-1, 0x1.9ab434e1c6000p-4 },
    .{ 0x1.cbe6da2a77902p-1, 0x1.b78c7bb0d6000p-4 },
    .{ 0x1.c8b266d37086dp-1, 0x1.d431332e72000p-4 },
    .{ 0x1.c5894bd5d5804p-1, 0x1.f0a3171de6000p-4 },
    .{ 0x1.c26b533bb9f8cp-1, 0x1.067152b914000p-3 },
    .{ 0x1.bf583eeece73fp-1, 0x1.147858292b000p-3 },
    .{ 0x1.bc4fd75db96c1p-1, 0x1.2266ecdca3000p-3 },
    .{ 0x1.b951e0c864a28p-1, 0x1.303d7a6c55000p-3 },
    .{ 0x1.b65e2c5ef3e2cp-1, 0x1.3dfc33c331000p-3 },
    .{ 0x1.b374867c9888bp-1, 0x1.4ba366b7a8000p-3 },
    .{ 0x1.b094b211d304ap-1, 0x1.5933928d1f000p-3 },
    .{ 0x1.adbe885f2ef7ep-1, 0x1.66acd2418f000p-3 },
    .{ 0x1.aaf1d31603da2p-1, 0x1.740f8ec669000p-3 },
    .{ 0x1.a82e63fd358a7p-1, 0x1.815c0f51af000p-3 },
    .{ 0x1.a5740ef09738bp-1, 0x1.8e92954f68000p-3 },
    .{ 0x1.a2c2a90ab4b27p-1, 0x1.9bb3602f84000p-3 },
    .{ 0x1.a01a01393f2d1p-1, 0x1.a8bed1c2c0000p-3 },
    .{ 0x1.9d79f24db3c1bp-1, 0x1.b5b515c01d000p-3 },
    .{ 0x1.9ae2505c7b190p-1, 0x1.c2967ccbcc000p-3 },
    .{ 0x1.9852ef297ce2fp-1, 0x1.cf635d5486000p-3 },
    .{ 0x1.95cbaeea44b75p-1, 0x1.dc1bd3446c000p-3 },
    .{ 0x1.934c69de74838p-1, 0x1.e8c01b8cfe000p-3 },
    .{ 0x1.90d4f2f6752e6p-1, 0x1.f5509c0179000p-3 },
    .{ 0x1.8e6528effd79dp-1, 0x1.00e6c121fb800p-2 },
    .{ 0x1.8bfce9fcc007cp-1, 0x1.071b80e93d000p-2 },
    .{ 0x1.899c0dabec30ep-1, 0x1.0d46b9e867000p-2 },
    .{ 0x1.87427aa2317fbp-1, 0x1.13687334bd000p-2 },
    .{ 0x1.84f00acb39a08p-1, 0x1.1980d67234800p-2 },
    .{ 0x1.82a49e8653e55p-1, 0x1.1f8ffe0cc8000p-2 },
    .{ 0x1.8060195f40260p-1, 0x1.2595fd7636800p-2 },
    .{ 0x1.7e22563e0a329p-1, 0x1.2b9300914a800p-2 },
    .{ 0x1.7beb377dcb5adp-1, 0x1.3187210436000p-2 },
    .{ 0x1.79baa679725c2p-1, 0x1.377266dec1800p-2 },
    .{ 0x1.77907f2170657p-1, 0x1.3d54ffbaf3000p-2 },
    .{ 0x1.756cadbd6130cp-1, 0x1.432eee32fe000p-2 },
};
