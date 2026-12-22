//! Calls through function pointers that an extension supplies. Wasm traps when a call
//! through a pointer names a function of another type, and C extensions cast callbacks
//! freely, such as a `METH_NOARGS` function declared with one parameter. On wasm each call
//! reads the function's parameter count from `zembed_rt_arity` and passes that many words:
//! it drops the arguments past the count and passes zeros for the missing ones, as a native
//! C calling convention tolerates. Native targets call the pointer as typed.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const wasm = builtin.cpu.arch.isWasm();

/// The widest call the arity tables reshape. A wider function is called as typed.
const widest = 4;

extern fn zembed_rt_arity(function: *const anyopaque) c_int;

/// The return type of the function pointer type `F`.
pub fn Return(comptime F: type) type {
    const child = @typeInfo(F).pointer.child;
    return @typeInfo(child).@"fn".return_type.?;
}

/// Call `function` as the pointer type `F` with `args`, reshaped on wasm to the parameter
/// count the function declares.
pub fn call(comptime F: type, function: anytype, args: anytype) Return(F) {
    const typed: F = @ptrCast(@alignCast(function));
    if (!wasm) return @call(.auto, typed, args);
    const raw: *const anyopaque = @ptrCast(function);
    const count = zembed_rt_arity(raw);
    if (count < 0 or count == args.len or count > widest) return @call(.auto, typed, args);
    comptime assert(args.len <= widest);
    var words: [widest]usize = @splat(0);
    inline for (args, 0..) |a, i| words[i] = word(a);
    const R = Return(F);
    const n: u32 = @intCast(count);
    if (R == void) return widened(void, raw, n, words);
    return fromWord(R, widened(usize, raw, n, words));
}

/// An argument as a machine word: a pointer's address, or an integer's bits.
fn word(a: anytype) usize {
    const T = @TypeOf(a);
    return switch (@typeInfo(T)) {
        .null => 0,
        .optional => if (a) |p| @intFromPtr(p) else 0,
        .pointer => @intFromPtr(a),
        .int => |info| blk: {
            comptime assert(info.bits <= @bitSizeOf(usize));
            const U = @Int(.unsigned, info.bits);
            break :blk @as(U, @bitCast(a));
        },
        else => @compileError("a C argument of type " ++ @typeName(T)),
    };
}

/// A machine word as the return type `R`.
fn fromWord(comptime R: type, w: usize) R {
    return switch (@typeInfo(R)) {
        .optional, .pointer => @ptrFromInt(w),
        .int => |info| blk: {
            comptime assert(info.bits <= @bitSizeOf(usize));
            const U = @Int(.unsigned, info.bits);
            break :blk @bitCast(@as(U, @truncate(w)));
        },
        else => @compileError("a C result of type " ++ @typeName(R)),
    };
}

/// Call `function` with the first `n` words, as a function of `n` word parameters.
fn widened(comptime R: type, function: *const anyopaque, n: u32, w: [widest]usize) R {
    assert(n <= widest);
    const p = function;
    return switch (n) {
        0 => @as(*const fn () callconv(.c) R, @ptrCast(p))(),
        1 => @as(*const fn (usize) callconv(.c) R, @ptrCast(p))(w[0]),
        2 => @as(*const fn (usize, usize) callconv(.c) R, @ptrCast(p))(w[0], w[1]),
        3 => @as(*const fn (usize, usize, usize) callconv(.c) R, @ptrCast(p))(w[0], w[1], w[2]),
        else => @as(*const fn (usize, usize, usize, usize) callconv(.c) R, @ptrCast(p))(
            w[0],
            w[1],
            w[2],
            w[3],
        ),
    };
}
