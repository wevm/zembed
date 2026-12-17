//! Natives behind the library modules: the `math` functions on floats, the bit patterns of
//! floats that `struct`, `array` and `math.frexp` read and write, and the host's files that
//! `open` and `os` reach. The math natives take floats the module's Python code converted and
//! raise as CPython's `math` does. A file native takes an absolute path and returns an errno
//! as a small int on failure, which the prelude raises as the matching OSError.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const num = @import("num.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const object = @import("object.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("math1", math1),
    native("math2", math2),
    native("float_bits", floatBits),
    native("bits_float", bitsFloat),
    native("gc_collect", gcCollect),
    native("file_read", fileRead),
    native("file_write", fileWrite),
    native("file_stat", fileStat),
    native("file_list", fileList),
    native("file_remove", fileRemove),
    native("file_mkdir", fileMkdir),
    native("file_rename", fileRename),
    native("getcwd", getcwd),
};

/// The errno CPython reports for each failure of the host's files.
fn errno(err: vm_mod.FileError) Value {
    const code: i64 = switch (err) {
        error.NotFound => 2,
        error.Denied => 13,
        error.Exists => 17,
        error.NotDirectory => 20,
        error.IsDirectory => 21,
        error.Invalid => 22,
        error.NoSpace => 28,
        error.NotEmpty => 39,
        error.OutOfMemory => 12,
    };
    return Value.small(code).?;
}

/// A machine without files denies every path, as a sandbox without `fs` does.
fn filesOf(vm: *Vm) ?vm_mod.Files {
    return vm.files;
}

fn pathArg(vm: *Vm, v: Value) Err![]const u8 {
    if (!text.isStr(vm, v)) return vm.typeError("path must be str", .{});
    const p = text.slice(vm, v);
    assert(p.len == 0 or p[0] == '/');
    return p;
}

/// `file_read(path)`: the file's bytes, or an errno.
fn fileRead(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_read", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    files.read(files.context, path, &out, vm.gpa) catch |err| return errno(err);
    return seq.newBytes(vm, out.items);
}

/// `file_write(path, data, append)`: None, or an errno.
fn fileWrite(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_write", 3, 3);
    const path = try pathArg(vm, a.at(0));
    const data = seq.bytesOf(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.write(files.context, path, data, a.at(2) == .true) catch |err| return errno(err);
    return .none;
}

/// `file_stat(path)`: `(is_dir, size, mtime_ns, mode)`, or an errno.
fn fileStat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_stat", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const st = files.stat(files.context, path) catch |err| return errno(err);
    return object.newTuple(vm, &.{
        .boolean(st.directory),
        try num.fromI64(vm, @intCast(@min(st.size, std.math.maxInt(i64)))),
        try num.fromI64(vm, st.mtime_ns),
        try num.fromI64(vm, st.mode),
    });
}

/// `file_list(path)`: the names in a directory, sorted, or an errno.
fn fileList(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_list", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| vm.gpa.free(n);
        names.deinit(vm.gpa);
    }
    files.list(files.context, path, &names, vm.gpa) catch |err| return errno(err);
    std.mem.sort([]const u8, names.items, {}, lessThan);
    const list = try coll.newList(vm, &.{});
    for (names.items) |n| try coll.listAppend(vm, list.asRef(), try text.newStr(vm, n));
    return list;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// `file_remove(path, directory)`: None, or an errno.
fn fileRemove(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_remove", 2, 2);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.remove(files.context, path, a.at(1) == .true) catch |err| return errno(err);
    return .none;
}

/// `file_mkdir(path)`: None, or an errno.
fn fileMkdir(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_mkdir", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.mkdir(files.context, path) catch |err| return errno(err);
    return .none;
}

/// `file_rename(from, to)`: None, or an errno.
fn fileRename(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_rename", 2, 2);
    const from = try pathArg(vm, a.at(0));
    const to = try pathArg(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.rename(files.context, from, to) catch |err| return errno(err);
    return .none;
}

/// `getcwd()`: the directory the machine started in.
fn getcwd(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "getcwd", 0, 0);
    assert(vm.cwd.len > 0);
    return text.newStr(vm, vm.cwd);
}

/// `gc_collect()`: the first call asks the run loop for a collection, which reruns the call.
fn gcCollect(vm: *Vm, a: Args) Err!Value {
    _ = a;
    if (vm.gc_requested) {
        vm.gc_requested = false;
        return .none;
    }
    vm.gc_requested = true;
    return error.NeedGc;
}

/// The functions of one float, in the order `lib/math.py` numbers them.
const Op1 = enum(u8) {
    sqrt,
    exp,
    log,
    log2,
    log10,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    gamma,
    lgamma,
    expm1,
    log1p,
    cbrt,
    exp2,
    erf,
    erfc,
};

const Op2 = enum(u8) { atan2, pow, fmod, hypot, copysign, remainder, nextafter };

fn floatArg(vm: *Vm, v: Value) Err!f64 {
    if (!num.isFloat(vm, v)) return vm.typeError("must be real number, not {s}", .{"object"});
    return num.floatOf(vm, v);
}

fn opArg(vm: *Vm, v: Value, max: usize) Err!u8 {
    if (!v.isSmall()) return vm.typeError("math operation must be a small integer", .{});
    const i = v.asSmall();
    if (i < 0 or i >= max) return vm.raiseMsg(.ValueError, "unknown math operation");
    return @intCast(i);
}

fn math1(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "math1", 2, 2);
    const op: Op1 = @fromBackingInt(try opArg(vm, a.at(0), std.enums.values(Op1).len));
    const x = try floatArg(vm, a.at(1));
    const r: f64 = switch (op) {
        .sqrt => if (x < 0) return domain(vm) else @sqrt(x),
        .exp => @exp(x),
        .log => if (x <= 0) return domain(vm) else @log(x),
        .log2 => if (x <= 0) return domain(vm) else @log2(x),
        .log10 => if (x <= 0) return domain(vm) else @log10(x),
        .sin => if (std.math.isInf(x)) return domain(vm) else @sin(x),
        .cos => if (std.math.isInf(x)) return domain(vm) else @cos(x),
        .tan => if (std.math.isInf(x)) return domain(vm) else @tan(x),
        .asin => if (@abs(x) > 1) return domain(vm) else std.math.asin(x),
        .acos => if (@abs(x) > 1) return domain(vm) else std.math.acos(x),
        .atan => std.math.atan(x),
        .sinh => std.math.sinh(x),
        .cosh => std.math.cosh(x),
        .tanh => std.math.tanh(x),
        .asinh => std.math.asinh(x),
        .acosh => if (x < 1) return domain(vm) else std.math.acosh(x),
        .atanh => if (@abs(x) >= 1) return domain(vm) else std.math.atanh(x),
        .gamma => blk: {
            if (x == @floor(x) and x <= 0) return domain(vm);
            if (std.math.isInf(x) and x < 0) return domain(vm);
            break :blk std.math.gamma(f64, x);
        },
        .lgamma => blk: {
            if (x == @floor(x) and x <= 0) return domain(vm);
            break :blk std.math.lgamma(f64, x);
        },
        .expm1 => std.math.expm1(x),
        .log1p => if (x <= -1) return domain(vm) else std.math.log1p(x),
        .cbrt => std.math.cbrt(x),
        .exp2 => @exp2(x),
        .erf => erf(x),
        .erfc => 1 - erf(x),
    };
    if (std.math.isNan(r) and !std.math.isNan(x)) return domain(vm);
    if (std.math.isInf(r) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "math range error");
    return .float(r);
}

fn math2(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "math2", 3, 3);
    const op: Op2 = @fromBackingInt(try opArg(vm, a.at(0), std.enums.values(Op2).len));
    const x = try floatArg(vm, a.at(1));
    const y = try floatArg(vm, a.at(2));
    const r: f64 = switch (op) {
        .atan2 => std.math.atan2(x, y),
        .pow => blk: {
            if (x == 0 and y < 0) return domain(vm);
            if (x < 0 and y != @floor(y) and std.math.isFinite(y)) return domain(vm);
            break :blk std.math.pow(f64, x, y);
        },
        .fmod => blk: {
            if (std.math.isInf(x) or y == 0) {
                if (!std.math.isNan(y)) return domain(vm);
            }
            if (std.math.isInf(y) and std.math.isFinite(x)) break :blk x;
            break :blk @rem(x, y);
        },
        .hypot => std.math.hypot(x, y),
        .copysign => std.math.copysign(x, y),
        .remainder => blk: {
            if (std.math.isInf(x) or y == 0) {
                if (!std.math.isNan(x) and !std.math.isNan(y)) return domain(vm);
            }
            if (std.math.isInf(y) and std.math.isFinite(x)) break :blk x;
            const q = x / y;
            var n = @round(q);
            // Round half to even, as IEEE 754 remainder does.
            if (@abs(q - @trunc(q)) == 0.5) n = 2 * @round(q / 2);
            break :blk x - n * y;
        },
        .nextafter => std.math.nextAfter(f64, x, y),
    };
    const finite_in = std.math.isFinite(x) and std.math.isFinite(y);
    if (std.math.isNan(r) and !std.math.isNan(x) and !std.math.isNan(y)) return domain(vm);
    if (std.math.isInf(r) and finite_in) return vm.raiseMsg(.OverflowError, "math range error");
    return .float(r);
}

fn domain(vm: *Vm) Err {
    return vm.raiseMsg(.ValueError, "math domain error");
}

/// The error function: the series below 1.5 and the continued fraction for erfc above,
/// as CPython computed it before it called the platform's `erf`.
fn erf(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    const ax = @abs(x);
    if (ax < 1.5) {
        // The Taylor series: 2/sqrt(pi) * sum (-1)^n x^(2n+1) / (n! (2n+1)).
        var acc: f64 = 0;
        var fk: f64 = 25.5;
        var i: u32 = 0;
        const x2 = x * x;
        while (i < 25) : (i += 1) {
            acc = 2.0 + x2 * acc / fk;
            fk -= 1.0;
        }
        return acc * x * @exp(-x2) / @sqrt(std.math.pi);
    }
    if (ax >= 30) return if (x > 0) 1 else -1;
    // The continued fraction for erfc.
    const x2 = ax * ax;
    var acc: f64 = 0;
    var da: f64 = 0.5;
    var p: f64 = 1;
    var p_last: f64 = 0;
    var q: f64 = da + x2;
    var q_last: f64 = 1;
    var i: u32 = 0;
    while (i < 50) : (i += 1) {
        acc += da;
        da += 2.0;
        const b = da + x2;
        const tp = p;
        p = b * p - acc * p_last;
        p_last = tp;
        const tq = q;
        q = b * q - acc * q_last;
        q_last = tq;
    }
    const erfc = p / q * ax * @exp(-x2) / @sqrt(std.math.pi);
    return if (x > 0) 1 - erfc else erfc - 1;
}

/// `float_bits(x, size)`: the IEEE bit pattern of `x` in 2, 4 or 8 bytes, as an int.
fn floatBits(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "float_bits", 2, 2);
    const x = try floatArg(vm, a.at(0));
    const size = a.at(1);
    assert(size.isSmall());
    return switch (size.asSmall()) {
        2 => blk: {
            const h: f16 = @floatCast(x);
            if (std.math.isInf(h) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "float too large to pack with e format");
            break :blk num.fromI64(vm, @as(u16, @bitCast(h)));
        },
        4 => blk: {
            const f: f32 = @floatCast(x);
            if (std.math.isInf(f) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "float too large to pack with f format");
            break :blk num.fromI64(vm, @as(u32, @bitCast(f)));
        },
        8 => num.fromI64(vm, @bitCast(@as(u64, @bitCast(x)))),
        else => vm.raiseMsg(.ValueError, "float size must be 2, 4 or 8"),
    };
}

/// `bits_float(bits, size)`: the float whose IEEE pattern in `size` bytes is `bits`.
fn bitsFloat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bits_float", 2, 2);
    const size = a.at(1);
    assert(size.isSmall());
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse return vm.typeError("bits must be an int", .{});
    var u: u64 = 0;
    for (i.mag, 0..) |limb, k| {
        if (k >= 2) break;
        u |= @as(u64, limb) << @intCast(32 * k);
    }
    if (i.neg) u = 0 -% u;
    return switch (size.asSmall()) {
        2 => .float(@as(f16, @bitCast(@as(u16, @truncate(u))))),
        4 => .float(@as(f32, @bitCast(@as(u32, @truncate(u))))),
        8 => .float(@as(f64, @bitCast(u))),
        else => vm.raiseMsg(.ValueError, "float size must be 2, 4 or 8"),
    };
}
