//! The number protocol of the C API: ints, floats, complex numbers, bools and the
//! `PyNumber_*` operators. Constructors build values in the C heap with CPython's layouts,
//! readers read those layouts in place, and operators run in the guest through a helper of
//! `helpers.py`, so C sees the same semantics as Python code.
const std = @import("std");
const assert = std.debug.assert;
const abi = @import("abi.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const api = @import("api.zig");
const api_object = @import("api_object.zig");

const Object = abi.Object;
const Ssize = abi.Ssize;
const s = convert.s;
const helper = api_object.helper;

/// A new int, or null with the error indicator set.
fn long(i: i64) ?*Object {
    const b = api.enter();
    return convert.newLong(b, i) orelse noMemory(b);
}

fn noMemory(b: *bridge.Bridge) ?*Object {
    bridge.setError(b, b.vm.roots.memory_error);
    return null;
}

fn ulong(u: u64) ?*Object {
    const b = api.enter();
    return convert.longFromMag(b, &.{u}, false, &s.PyLong_Type, .value) orelse noMemory(b);
}

pub export fn PyLong_FromLong(v: c_long) ?*Object {
    return long(v);
}

pub export fn PyLong_FromLongLong(v: c_longlong) ?*Object {
    return long(v);
}

pub export fn PyLong_FromSsize_t(v: Ssize) ?*Object {
    return long(v);
}

pub export fn PyLong_FromSize_t(v: usize) ?*Object {
    return ulong(v);
}

pub export fn PyLong_FromUnsignedLong(v: c_ulong) ?*Object {
    return ulong(v);
}

pub export fn PyLong_FromUnsignedLongLong(v: c_ulonglong) ?*Object {
    return ulong(v);
}

pub export fn PyLong_FromInt32(v: i32) ?*Object {
    return long(v);
}

pub export fn PyLong_FromInt64(v: i64) ?*Object {
    return long(v);
}

pub export fn PyLong_FromUInt32(v: u32) ?*Object {
    return ulong(v);
}

pub export fn PyLong_FromUInt64(v: u64) ?*Object {
    return ulong(v);
}

pub export fn PyLong_FromDouble(x: f64) ?*Object {
    const f = PyFloat_FromDouble(x) orelse return null;
    defer convert.decref(f);
    return helper("int", &.{f});
}

pub export fn PyLong_FromString(str: [*:0]const u8, end: ?*[*:0]const u8, base: c_int) ?*Object {
    const text = @import("api_str.zig").PyUnicode_FromString(str) orelse return null;
    defer convert.decref(text);
    const n = PyLong_FromLong(base) orelse return null;
    defer convert.decref(n);
    if (end) |e| e.* = str + std.mem.len(str);
    return helper("int", &.{ text, n });
}

/// Whether `o` lays out as a `PyLongObject`, which its type's flags say.
fn isLong(o: *Object) bool {
    const ty = o.ty orelse return false;
    return ty.flags & abi.tpflags_long_subclass != 0;
}

/// The magnitude and sign of an int in place, or null past 128 bits.
const Read = struct { mag: u128, negative: bool };

fn readLong(o: *Object) ?Read {
    assert(isLong(o));
    const l: *abi.Long = @ptrCast(o);
    const ndigits = l.tag >> abi.non_size_bits;
    const digits: [*]const u32 = &l.digits;
    var mag: u128 = 0;
    var d = ndigits;
    while (d > 0) {
        d -= 1;
        if (mag >> (128 - abi.digit_bits) != 0) return null;
        mag = (mag << abi.digit_bits) | digits[d];
    }
    assert(ndigits > 0 or mag == 0);
    return .{ .mag = mag, .negative = l.tag & 3 == abi.sign_negative };
}

/// A new reference to an int that `o` stands for through `__index__`, or null.
fn asIndex(o: *Object) ?*Object {
    if (isLong(o)) {
        convert.incref(o);
        return o;
    }
    return helper("index", &.{o});
}

/// The value of `o` as a signed integer of `T`, or -1 with OverflowError set.
fn signed(comptime T: type, o: *Object) T {
    const i = asIndex(o) orelse return -1;
    defer convert.decref(i);
    const r = readLong(i) orelse return overflow(T);
    const max: u128 = std.math.maxInt(T);
    if (r.negative) {
        if (r.mag > max + 1) return overflow(T);
        return @intCast(-@as(i129, r.mag));
    }
    if (r.mag > max) return overflow(T);
    return @intCast(r.mag);
}

fn overflow(comptime T: type) T {
    const b = api.enter();
    api.raiseFmt(b, .OverflowError, "Python int too large to convert to C {s}", .{@typeName(T)});
    return -1;
}

/// The value of `o` as an unsigned integer of `T`, or `maxInt` with an exception set.
fn unsigned(comptime T: type, o: *Object) T {
    const b = api.enter();
    if (!isLong(o)) {
        api.raise(b, .TypeError, "an integer is required");
        return std.math.maxInt(T);
    }
    const r = readLong(o) orelse r: {
        break :r Read{ .mag = std.math.maxInt(u128), .negative = false };
    };
    if (r.negative) {
        api.raise(b, .OverflowError, "can't convert negative int to unsigned");
        return std.math.maxInt(T);
    }
    if (r.mag > std.math.maxInt(T)) {
        api.raiseFmt(b, .OverflowError, "Python int too large to convert to C {s}", .{@typeName(T)});
        return std.math.maxInt(T);
    }
    return @intCast(r.mag);
}

/// The low bits of `o` modulo 2 to the width of `T`, as CPython's mask readers return.
fn mask(comptime T: type, o: *Object) T {
    const i = asIndex(o) orelse return std.math.maxInt(T);
    defer convert.decref(i);
    const l: *abi.Long = @ptrCast(i);
    const ndigits = l.tag >> abi.non_size_bits;
    const digits: [*]const u32 = &l.digits;
    var low: u128 = 0;
    var d = ndigits;
    while (d > 0) {
        d -= 1;
        low = (low << abi.digit_bits) | digits[d];
    }
    const v: T = @truncate(low);
    return if (l.tag & 3 == abi.sign_negative) 0 -% v else v;
}

pub export fn PyLong_AsLong(o: *Object) c_long {
    return signed(c_long, o);
}

pub export fn PyLong_AsLongLong(o: *Object) c_longlong {
    return signed(c_longlong, o);
}

pub export fn PyLong_AsSsize_t(o: *Object) Ssize {
    return signed(Ssize, o);
}

pub export fn PyLong_AsInt(o: *Object) c_int {
    return signed(c_int, o);
}

pub export fn PyLong_AsSize_t(o: *Object) usize {
    return unsigned(usize, o);
}

pub export fn PyLong_AsUnsignedLong(o: *Object) c_ulong {
    return unsigned(c_ulong, o);
}

pub export fn PyLong_AsUnsignedLongLong(o: *Object) c_ulonglong {
    return unsigned(c_ulonglong, o);
}

pub export fn PyLong_AsUnsignedLongMask(o: *Object) c_ulong {
    return mask(c_ulong, o);
}

pub export fn PyLong_AsUnsignedLongLongMask(o: *Object) c_ulonglong {
    return mask(c_ulonglong, o);
}

/// The value of `o`, or -1 with `overflow` set to the sign of a value past the type.
fn withOverflow(comptime T: type, o: *Object, flag: *c_int) T {
    flag.* = 0;
    const i = asIndex(o) orelse return -1;
    defer convert.decref(i);
    const r = readLong(i) orelse {
        flag.* = if (@as(*abi.Long, @ptrCast(i)).tag & 3 == abi.sign_negative) -1 else 1;
        return -1;
    };
    const max: u128 = std.math.maxInt(T);
    if (r.mag > max + @intFromBool(r.negative)) {
        flag.* = if (r.negative) -1 else 1;
        return -1;
    }
    return if (r.negative) @intCast(-@as(i129, r.mag)) else @intCast(r.mag);
}

pub export fn PyLong_AsLongAndOverflow(o: *Object, flag: *c_int) c_long {
    return withOverflow(c_long, o, flag);
}

pub export fn PyLong_AsLongLongAndOverflow(o: *Object, flag: *c_int) c_longlong {
    return withOverflow(c_longlong, o, flag);
}

pub export fn PyLong_AsDouble(o: *Object) f64 {
    const f = helper("float", &.{o}) orelse return -1.0;
    defer convert.decref(f);
    return PyFloat_AsDouble(f);
}

pub export fn PyLong_AsVoidPtr(o: *Object) ?*anyopaque {
    return @ptrFromInt(unsigned(usize, o));
}

pub export fn PyLong_FromVoidPtr(p: ?*anyopaque) ?*Object {
    return ulong(@intFromPtr(p));
}

pub export fn PyLong_GetInfo() ?*Object {
    return api_object.PySys_GetObject("int_info");
}

pub export fn PyBool_FromLong(v: c_long) ?*Object {
    return convert.boolean(v != 0);
}

pub export fn PyFloat_FromDouble(x: f64) ?*Object {
    const b = api.enter();
    return convert.newFloat(b, x) orelse noMemory(b);
}

pub export fn PyFloat_AsDouble(o: *Object) f64 {
    const ty = o.ty orelse return -1.0;
    if (ty == &s.PyFloat_Type) return @as(*abi.Float, @ptrCast(@alignCast(o))).value;
    const f = helper("as_double", &.{o}) orelse return -1.0;
    defer convert.decref(f);
    assert(f.ty == &s.PyFloat_Type);
    return @as(*abi.Float, @ptrCast(@alignCast(f))).value;
}

pub export fn PyFloat_FromString(o: *Object) ?*Object {
    return helper("float", &.{o});
}

pub export fn PyFloat_GetMax() f64 {
    return std.math.floatMax(f64);
}

pub export fn PyFloat_GetMin() f64 {
    return std.math.floatMin(f64);
}

pub export fn PyComplex_FromDoubles(real: f64, imag: f64) ?*Object {
    const b = api.enter();
    const o = convert.newObject(b, @sizeOf(abi.Complex), &s.PyComplex_Type, .value) orelse
        return noMemory(b);
    const c: *abi.Complex = @ptrCast(@alignCast(o));
    c.real = real;
    c.imag = imag;
    return o;
}

/// A new reference to the complex number `o` stands for.
fn asComplex(o: *Object) ?*Object {
    if (o.ty == &s.PyComplex_Type) {
        convert.incref(o);
        return o;
    }
    return helper("complex", &.{o});
}

pub export fn PyComplex_RealAsDouble(o: *Object) f64 {
    const c = asComplex(o) orelse return -1.0;
    defer convert.decref(c);
    return @as(*abi.Complex, @ptrCast(@alignCast(c))).real;
}

pub export fn PyComplex_ImagAsDouble(o: *Object) f64 {
    const c = asComplex(o) orelse return -1.0;
    defer convert.decref(c);
    return @as(*abi.Complex, @ptrCast(@alignCast(c))).imag;
}

/// The guest's binary operator `name` on two objects.
fn binary(comptime name: []const u8) fn (*Object, *Object) callconv(.c) ?*Object {
    return struct {
        fn f(a: *Object, b: *Object) callconv(.c) ?*Object {
            return helper(name, &.{ a, b });
        }
    }.f;
}

fn unary(comptime name: []const u8) fn (*Object) callconv(.c) ?*Object {
    return struct {
        fn f(a: *Object) callconv(.c) ?*Object {
            return helper(name, &.{a});
        }
    }.f;
}

const binary_ops = [_][2][]const u8{
    .{ "PyNumber_Add", "add" },                       .{ "PyNumber_Subtract", "sub" },
    .{ "PyNumber_Multiply", "mul" },                  .{ "PyNumber_MatrixMultiply", "matmul" },
    .{ "PyNumber_TrueDivide", "truediv" },            .{ "PyNumber_FloorDivide", "floordiv" },
    .{ "PyNumber_Remainder", "mod" },                 .{ "PyNumber_Divmod", "divmod_" },
    .{ "PyNumber_Lshift", "lshift" },                 .{ "PyNumber_Rshift", "rshift" },
    .{ "PyNumber_And", "and_" },                      .{ "PyNumber_Or", "or_" },
    .{ "PyNumber_Xor", "xor" },                       .{ "PyNumber_InPlaceAdd", "iadd" },
    .{ "PyNumber_InPlaceSubtract", "isub" },          .{ "PyNumber_InPlaceMultiply", "imul" },
    .{ "PyNumber_InPlaceTrueDivide", "itruediv" },    .{ "PyNumber_InPlaceFloorDivide", "ifloordiv" },
    .{ "PyNumber_InPlaceRemainder", "imod" },         .{ "PyNumber_InPlaceLshift", "ilshift" },
    .{ "PyNumber_InPlaceRshift", "irshift" },         .{ "PyNumber_InPlaceAnd", "iand" },
    .{ "PyNumber_InPlaceOr", "ior" },                 .{ "PyNumber_InPlaceXor", "ixor" },
    .{ "PyNumber_InPlaceMatrixMultiply", "imatmul" },
};

const unary_ops = [_][2][]const u8{
    .{ "PyNumber_Negative", "neg" },  .{ "PyNumber_Positive", "pos" },
    .{ "PyNumber_Absolute", "abs_" }, .{ "PyNumber_Invert", "invert" },
    .{ "PyNumber_Long", "int" },      .{ "PyNumber_Float", "float" },
    .{ "PyNumber_Index", "index" },
};

comptime {
    for (binary_ops) |op| @export(&binary(op[1]), .{ .name = op[0] });
    for (unary_ops) |op| @export(&unary(op[1]), .{ .name = op[0] });
}

pub export fn PyNumber_Power(a: *Object, b: *Object, c: ?*Object) ?*Object {
    return helper("pow_", &.{ a, b, c orelse convert.none() });
}

pub export fn PyNumber_InPlacePower(a: *Object, b: *Object, c: ?*Object) ?*Object {
    return helper("ipow", &.{ a, b, c orelse convert.none() });
}

pub export fn PyNumber_Check(o: *Object) c_int {
    if (isLong(o) or o.ty == &s.PyFloat_Type or o.ty == &s.PyComplex_Type) return 1;
    return api_object.helperBool("is_number", &.{o});
}

pub export fn PyIndex_Check(o: *Object) c_int {
    if (isLong(o)) return 1;
    return api_object.helperBool("is_index", &.{o});
}

/// The index `o` stands for as a `Py_ssize_t`. Past the range, it clamps when `exc` is
/// NULL and raises `exc` otherwise.
pub export fn PyNumber_AsSsize_t(o: *Object, exc: ?*Object) Ssize {
    const i = asIndex(o) orelse return -1;
    defer convert.decref(i);
    var flag: c_int = 0;
    const v = withOverflow(Ssize, i, &flag);
    if (flag == 0) return v;
    if (exc) |e| {
        api.PyErr_SetString(e, "cannot fit 'int' into an index-sized integer");
        return -1;
    }
    return if (flag < 0) std.math.minInt(Ssize) else std.math.maxInt(Ssize);
}

pub export fn PyNumber_ToBase(o: *Object, base: c_int) ?*Object {
    const n = PyLong_FromLong(base) orelse return null;
    defer convert.decref(n);
    return helper("to_base", &.{ o, n });
}
