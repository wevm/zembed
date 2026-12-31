//! Writes the vectors of `blood/libm/libm_tests.blood`: for each function, a hash of its results
//! over seeded inputs.
//!
//! usage: zig run -OReleaseSafe blood/tools/pyprobe/mathprobe.zig [-- FUNCTION INDEX]
//!
//! With an index it writes the inputs and the result of that one step, which finds a difference.
const std = @import("std");

pub const steps = 200_000;

fn next(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

/// A float of one of four kinds: any bits, a moderate number, a small integer, or a half.
fn draw(state: *u64) f64 {
    const bits = next(state);
    const pick = next(state);
    const n: f64 = @floatFromInt(@as(i64, @intCast(pick >> 8 & 0xFFF)) - 2048);
    return switch (pick & 3) {
        0 => @bitCast(bits),
        1 => @bitCast(bits & 0x803F_FFFF_FFFF_FFFF | 0x3FC0_0000_0000_0000),
        2 => n,
        else => n / 16,
    };
}

const names = [_][]const u8{ "pow", "hypot", "atan2", "exp", "atan", "ldexp", "sin", "cos", "log", "exp2" };

fn apply(f: usize, x: f64, y: f64) f64 {
    return switch (f) {
        0 => std.math.pow(f64, x, y),
        1 => std.math.hypot(x, y),
        2 => std.math.atan2(y, x),
        3 => @exp(x),
        4 => std.math.atan(x),
        // Zig scales a zero to an infinity or a power of two, and no caller passes one.
        5 => if (x == 0) x else std.math.scalbn(x, @as(i32, @intCast(@as(u64, @bitCast(y)) % 4400)) - 2200),
        6 => @sin(x),
        7 => @cos(x),
        8 => @log(x),
        else => @exp2(x),
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (names, 0..) |name, f| {
        var state: u64 = f;
        var hash: u64 = 0;
        for (0..steps) |i| {
            const x = draw(&state);
            const y = draw(&state);
            const r = apply(f, x, y);
            // Any NaN counts as one, since Python shows no payload.
            const bits: u64 = if (r != r) 1 else @bitCast(r);
            if (args.len == 3 and std.mem.eql(u8, args[1], name) and i == try std.fmt.parseInt(u64, args[2], 10)) {
                std.debug.print("{x} {x} -> {x} ({e} {e} {e})\n", .{ @as(u64, @bitCast(x)), @as(u64, @bitCast(y)), bits, x, y, r });
            }
            hash = (hash ^ bits) *% 0x9E3779B97F4A7C15;
            hash ^= hash >> 32;
            if (args.len == 2 and std.mem.eql(u8, args[1], name) and (i + 1) % 1000 == 0) std.debug.print("{d} {x}\n", .{ i + 1, hash });
        }
        if (args.len == 1) std.debug.print("{s} 0x{x:0>16}\n", .{ name, hash });
    }
}
