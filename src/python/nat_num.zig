//! Natives of `int`, `float`, `bool` and `complex`, the numeric builtins (`abs`, `divmod`,
//! `pow`, `round`, `chr`, `ord`, `hex`, `oct`, `bin`), and the operator dunders that builtin
//! classes share, generated from the native operators.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const natives = @import("natives.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const big = @import("bigint.zig");
const ops = @import("ops.zig");
const seq = @import("seq.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const BinOp = code.BinOp;
const CmpOp = code.CmpOp;
const Cls = vm_mod.Cls;

const binops = [_]struct { []const u8, []const u8, []const u8, BinOp }{
    .{ "__add__", "__radd__", "__iadd__", .add },
    .{ "__sub__", "__rsub__", "__isub__", .sub },
    .{ "__mul__", "__rmul__", "__imul__", .mul },
    .{ "__truediv__", "__rtruediv__", "__itruediv__", .truediv },
    .{ "__floordiv__", "__rfloordiv__", "__ifloordiv__", .floordiv },
    .{ "__mod__", "__rmod__", "__imod__", .mod },
    .{ "__pow__", "__rpow__", "__ipow__", .pow },
    .{ "__lshift__", "__rlshift__", "__ilshift__", .lshift },
    .{ "__rshift__", "__rrshift__", "__irshift__", .rshift },
    .{ "__and__", "__rand__", "__iand__", .@"and" },
    .{ "__or__", "__ror__", "__ior__", .@"or" },
    .{ "__xor__", "__rxor__", "__ixor__", .xor },
};

const cmpops = [_]struct { []const u8, CmpOp }{
    .{ "__lt__", .lt }, .{ "__le__", .le }, .{ "__eq__", .eq },
    .{ "__ne__", .ne }, .{ "__gt__", .gt }, .{ "__ge__", .ge },
};

pub fn binDunder(comptime op: BinOp, comptime reflected: bool) natives.Fn {
    return struct {
        fn f(vm: *Vm, a: Args) Err!Value {
            // `__pow__` takes an optional modulus, as `pow(base, exp, mod)` passes it.
            if (op == .pow and a.count() == 3 and a.at(2) != .none) {
                const x = if (reflected) a.at(1) else a.at(0);
                const y = if (reflected) a.at(0) else a.at(1);
                if (!num.isInt(vm, unboxed(vm, x)) or !num.isInt(vm, unboxed(vm, y))) return .not_implemented;
                if (!num.isInt(vm, unboxed(vm, a.at(2)))) return .not_implemented;
                return vm.preludeTail("_int_pow_mod", &.{ x, y, a.at(2) });
            }
            const max_args: usize = if (op == .pow) 3 else 2;
            if (a.count() < 2 or a.count() > max_args) {
                const want: []const u8 = if (op == .pow) "1 or 2 arguments" else "1 argument";
                return vm.typeError("expected {s}, got {d}", .{ want, a.count() -| 1 });
            }
            const x = if (reflected) a.at(1) else a.at(0);
            const y = if (reflected) a.at(0) else a.at(1);
            if (op == .mod and text.isStr(vm, x) and !reflected) {
                if (try @import("nat_str.zig").percentFast(vm, x, y)) |r| return r;
                return vm.preludeTail("_str_mod", &.{ x, y });
            }
            const set_op = op == .@"or" or op == .@"and" or op == .sub or op == .xor;
            if (set_op and ops.pythonSets(vm, x, y)) {
                return vm.preludeTail("_set_binop", &.{ x, y, Value.small(@backingInt(op)).?, .false });
            }
            if (try ops.nativeBinary(vm, op, x, y)) |r| return r;
            // `bytes + x` concatenates any `x` that exports a buffer, as an array does.
            const kx = if (x.isRef()) vm.heap.kind(x.asRef()) else null;
            const y_instance = y.isRef() and vm.heap.kind(y.asRef()) == .instance;
            if (op == .add and !reflected and (kx == .bytes or kx == .bytearray) and y_instance) {
                return vm.preludeTail("_bytes_add_buffer", &.{ x, y });
            }
            return .not_implemented;
        }
    }.f;
}

pub fn cmpDunder(comptime op: CmpOp) natives.Fn {
    return struct {
        fn f(vm: *Vm, a: Args) Err!Value {
            if (a.count() != 2) return vm.typeError("expected 1 argument, got {d}", .{a.count() -| 1});
            const x = a.at(0);
            const y = a.at(1);
            if (try ops.nativeCompare(vm, op, unboxed(vm, x), unboxed(vm, y))) |r| return r;
            if (bytesLike(vm, unboxed(vm, x)) and bytesLike(vm, unboxed(vm, y))) {
                // An instance of a bytes or bytearray subclass compares by its bytes.
                const bx = seq.bytesOf(vm, unboxed(vm, x));
                const by = seq.bytesOf(vm, unboxed(vm, y));
                return .boolean(ops.cmpResult(op, ops.fromOrder(std.mem.order(u8, bx, by))));
            }
            if (ops.pythonSets(vm, x, y)) return vm.preludeTail("_set_compare", &.{ x, y, Value.small(@backingInt(op)).? });
            const kx = if (x.isRef()) vm.heap.kind(x.asRef()) else null;
            const ky = if (y.isRef()) vm.heap.kind(y.asRef()) else null;
            // A set subclass's instance orders against any set by its keys.
            if ((kx == .set or kx == .frozenset) and (ky == .set or ky == .frozenset)) {
                if (try ops.setCompare(vm, op, x, y)) |r| return r;
            }
            if ((kx == .list or kx == .tuple) and kx == ky) return vm.preludeTail("_seq_compare", &.{ x, y, Value.small(@backingInt(op)).? });
            const sx = kx == .set or kx == .frozenset;
            const sy = ky == .set or ky == .frozenset;
            if (sx and sy) if (try ops.setCompare(vm, op, x, y)) |r| return r;
            if ((op == .eq or op == .ne) and kx != null and kx == ky and (kx == .dict or kx == .set or kx == .frozenset)) {
                if (try ops.eqNative(vm, unboxed(vm, x), unboxed(vm, y))) |r| return .boolean(r == (op == .eq));
                return vm.preludeTail("_container_eq", &.{ x, y, Value.small(@backingInt(op)).? });
            }
            return .not_implemented;
        }
    }.f;
}

fn bytesLike(vm: *const Vm, v: Value) bool {
    if (!v.isRef()) return false;
    const k = vm.heap.kind(v.asRef());
    return k == .bytes or k == .bytearray;
}

fn unboxed(vm: *const Vm, v: Value) Value {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .boxed) return vm.heap.field(v.asRef(), 0).*;
    return v;
}

/// The operator dunders for one class: the binary operators named in `which`, with their
/// reflected forms when `reflect` is set, and the comparisons.
fn operatorEntries(comptime cls: Cls, comptime which: []const BinOp, comptime reflect: bool, comptime inplace: bool) []const Entry {
    comptime {
        var out: []const Entry = &.{};
        for (binops) |b| {
            for (which) |w| if (w == b[3]) {
                out = out ++ [_]Entry{.{ .owner = .{ .class = cls }, .name = b[0], .func = binDunder(b[3], false) }};
                if (reflect) out = out ++ [_]Entry{.{ .owner = .{ .class = cls }, .name = b[1], .func = binDunder(b[3], true) }};
                if (inplace) out = out ++ [_]Entry{.{ .owner = .{ .class = cls }, .name = b[2], .func = inplaceDunder(b[3]) }};
            };
        }
        for (cmpops) |c| out = out ++ [_]Entry{.{ .owner = .{ .class = cls }, .name = c[0], .func = cmpDunder(c[1]) }};
        return out;
    }
}

fn inplaceDunder(comptime op: BinOp) natives.Fn {
    return struct {
        fn f(vm: *Vm, a: Args) Err!Value {
            if (a.count() != 2) return vm.typeError("expected 1 argument, got {d}", .{a.count() -| 1});
            const outcome = try ops.binary(vm, op, a.at(0), a.at(1), true);
            return switch (outcome) {
                .value => |v| v,
                else => .not_implemented,
            };
        }
    }.f;
}

const all_ops = [_]BinOp{ .add, .sub, .mul, .truediv, .floordiv, .mod, .pow, .lshift, .rshift, .@"and", .@"or", .xor };
const float_ops = [_]BinOp{ .add, .sub, .mul, .truediv, .floordiv, .mod, .pow };
const complex_ops = [_]BinOp{ .add, .sub, .mul, .truediv, .pow };

pub const entries = [_]Entry{
    .{ .owner = .{ .class = .int }, .name = "__new__", .func = intNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .int }, .name = "__repr__", .func = numRepr },
    .{ .owner = .{ .class = .int }, .name = "__hash__", .func = numHash },
    .{ .owner = .{ .class = .int }, .name = "__bool__", .func = numBool },
    .{ .owner = .{ .class = .int }, .name = "__index__", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "__int__", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "__float__", .func = numFloat },
    .{ .owner = .{ .class = .int }, .name = "__trunc__", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "__floor__", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "__ceil__", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "__round__", .func = intRound },
    .{ .owner = .{ .class = .int }, .name = "__abs__", .func = numAbs },
    .{ .owner = .{ .class = .int }, .name = "__neg__", .func = numNeg },
    .{ .owner = .{ .class = .int }, .name = "__pos__", .func = numPos },
    .{ .owner = .{ .class = .int }, .name = "__invert__", .func = numInvert },
    .{ .owner = .{ .class = .int }, .name = "__format__", .func = numFormat },
    .{ .owner = .{ .class = .int }, .name = "__divmod__", .func = divmodDunder },
    .{ .owner = .{ .class = .int }, .name = "__rdivmod__", .func = rdivmodDunder },
    .{ .owner = .{ .class = .int }, .name = "__getnewargs__", .func = getnewargs },
    .{ .owner = .{ .class = .int }, .name = "bit_length", .func = bitLength },
    .{ .owner = .{ .class = .int }, .name = "bit_count", .func = bitCount },
    .{ .owner = .{ .class = .int }, .name = "__sizeof__", .func = intSizeof },
    .{ .owner = .{ .class = .int }, .name = "to_bytes", .func = toBytes },
    .{ .owner = .{ .class = .int }, .name = "from_bytes", .func = fromBytes, .kind = .classmethod },
    .{ .owner = .{ .class = .int }, .name = "as_integer_ratio", .func = intRatio },
    .{ .owner = .{ .class = .int }, .name = "conjugate", .func = intInt },
    .{ .owner = .{ .class = .int }, .name = "is_integer", .func = alwaysTrue },
    .{ .owner = .{ .class = .int }, .name = "real", .func = intInt, .kind = .property },
    .{ .owner = .{ .class = .int }, .name = "imag", .func = zero, .kind = .property },
    .{ .owner = .{ .class = .int }, .name = "numerator", .func = intInt, .kind = .property },
    .{ .owner = .{ .class = .int }, .name = "denominator", .func = one, .kind = .property },
    .{ .owner = .{ .class = .bool }, .name = "__new__", .func = boolNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .bool }, .name = "__repr__", .func = numRepr },
    .{ .owner = .{ .class = .bool }, .name = "__and__", .func = boolAnd, .min = 2 },
    .{ .owner = .{ .class = .bool }, .name = "__rand__", .func = boolAnd, .min = 2 },
    .{ .owner = .{ .class = .bool }, .name = "__or__", .func = boolOr, .min = 2 },
    .{ .owner = .{ .class = .bool }, .name = "__ror__", .func = boolOr, .min = 2 },
    .{ .owner = .{ .class = .bool }, .name = "__xor__", .func = boolXor, .min = 2 },
    .{ .owner = .{ .class = .bool }, .name = "__rxor__", .func = boolXor, .min = 2 },
    .{ .owner = .{ .class = .float }, .name = "__new__", .func = floatNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .float }, .name = "__repr__", .func = numRepr },
    .{ .owner = .{ .class = .float }, .name = "__hash__", .func = numHash },
    .{ .owner = .{ .class = .float }, .name = "__bool__", .func = numBool },
    .{ .owner = .{ .class = .float }, .name = "__int__", .func = floatInt },
    .{ .owner = .{ .class = .float }, .name = "__float__", .func = numFloat },
    .{ .owner = .{ .class = .float }, .name = "__trunc__", .func = floatInt },
    .{ .owner = .{ .class = .float }, .name = "__floor__", .func = floatFloor },
    .{ .owner = .{ .class = .float }, .name = "__ceil__", .func = floatCeil },
    .{ .owner = .{ .class = .float }, .name = "__round__", .func = floatRound },
    .{ .owner = .{ .class = .float }, .name = "__abs__", .func = numAbs },
    .{ .owner = .{ .class = .float }, .name = "__neg__", .func = numNeg },
    .{ .owner = .{ .class = .float }, .name = "__pos__", .func = numPos },
    .{ .owner = .{ .class = .float }, .name = "__format__", .func = numFormat },
    .{ .owner = .{ .class = .float }, .name = "__divmod__", .func = divmodDunder },
    .{ .owner = .{ .class = .float }, .name = "__rdivmod__", .func = rdivmodDunder },
    .{ .owner = .{ .class = .float }, .name = "is_integer", .func = floatIsInteger },
    .{ .owner = .{ .class = .float }, .name = "as_integer_ratio", .func = floatRatio },
    .{ .owner = .{ .class = .float }, .name = "conjugate", .func = numFloat },
    .{ .owner = .{ .class = .float }, .name = "hex", .func = floatHex },
    .{ .owner = .{ .class = .float }, .name = "real", .func = numFloat, .kind = .property },
    .{ .owner = .{ .class = .float }, .name = "imag", .func = zeroFloat, .kind = .property },
    .{ .owner = .{ .class = .complex }, .name = "__new__", .func = complexNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .complex }, .name = "__repr__", .func = numRepr },
    .{ .owner = .{ .class = .complex }, .name = "__hash__", .func = numHash },
    .{ .owner = .{ .class = .complex }, .name = "__bool__", .func = numBool },
    .{ .owner = .{ .class = .complex }, .name = "__abs__", .func = numAbs },
    .{ .owner = .{ .class = .complex }, .name = "__neg__", .func = numNeg },
    .{ .owner = .{ .class = .complex }, .name = "__pos__", .func = numPos },
    .{ .owner = .{ .class = .complex }, .name = "__format__", .func = complexFormat, .min = 2 },
    .{ .owner = .{ .class = .complex }, .name = "conjugate", .func = complexConjugate },
    .{ .owner = .{ .class = .complex }, .name = "real", .func = complexReal, .kind = .property },
    .{ .owner = .{ .class = .complex }, .name = "imag", .func = complexImag, .kind = .property },
    .{ .owner = .builtins, .name = "abs", .func = abs, .kind = .function },
    .{ .owner = .builtins, .name = "divmod", .func = divmod, .kind = .function },
    .{ .owner = .builtins, .name = "pow", .func = pow, .kind = .function },
    .{ .owner = .builtins, .name = "round", .func = round, .kind = .function },
    .{ .owner = .builtins, .name = "chr", .func = chr, .kind = .function },
    .{ .owner = .builtins, .name = "ord", .func = ord, .kind = .function },
    .{ .owner = .builtins, .name = "hex", .func = hex, .kind = .function },
    .{ .owner = .builtins, .name = "oct", .func = oct, .kind = .function },
    .{ .owner = .builtins, .name = "bin", .func = bin, .kind = .function },
    .{ .owner = .builtins, .name = "format", .func = format, .kind = .function },
    .{ .owner = .native, .name = "int_from_str", .func = intFromStr, .kind = .function },
    .{ .owner = .native, .name = "float_from_str", .func = floatFromStr, .kind = .function },
    .{ .owner = .native, .name = "box", .func = box, .kind = .function },
    .{ .owner = .native, .name = "hash_int", .func = hashInt, .kind = .function },
    .{ .owner = .native, .name = "unbox", .func = unboxNative, .kind = .function },
} ++ operatorEntries(.int, &all_ops, true, false) ++ operatorEntries(.float, &float_ops, true, false) ++
    operatorEntries(.complex, &complex_ops, true, false);

fn zero(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return Value.small(0).?;
}

fn one(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return Value.small(1).?;
}

fn zeroFloat(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return Value.float(0);
}

fn alwaysTrue(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .true;
}

/// A value of builtin `v` as an instance of `cls`: the value itself for the builtin class,
/// else a boxed cell with a dict.
pub fn boxAs(vm: *Vm, cls: u32, v: Value) Err!Value {
    const c = object.classOf(vm, v);
    if (c == cls) return v;
    // The second slot holds the subclass instance's `__dict__`, made on its first attribute.
    const b = try vm.heap.allocValues(.boxed, cls, 2, .none);
    vm.heap.header(b).flags |= heap_mod.has_dict;
    vm.heap.field(b, 0).* = v;
    return .ref(b);
}

/// `hash_int(r)`: the hash a `__hash__` result `r` gives when it is an exact int, as
/// CPython's `slot_tp_hash` takes it: the value when it fits a machine word, else the int's
/// own hash, with -1 replaced by -2. Returns None for any other result.
fn hashInt(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hash_int", 1, 1);
    return try ops.hashResult(vm, a.at(0)) orelse .none;
}

fn box(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    const inner = object.classOf(vm, a.at(1));
    // A boxed cell holds a value of the builtin class that its own class extends.
    const builtin = object.isBuiltinClass(vm, inner) and inner != vm.class(.object);
    const extends = object.layoutKind(vm, cls) == .boxed and object.isSubclass(vm, cls, inner);
    if (inner != cls and !(builtin and extends)) return vm.typeError("box() needs a value of the class's base", .{});
    return boxAs(vm, cls, a.at(1));
}

fn unboxNative(vm: *Vm, a: Args) Err!Value {
    return unboxed(vm, a.at(0));
}

fn clsArg(vm: *Vm, a: Args, builtin: Cls) Err!u32 {
    const cls = a.at(0);
    if (!object.isClass(vm, cls) or !object.isSubclass(vm, cls.asRef(), vm.class(builtin))) {
        return vm.typeError("{s}.__new__(X): X is not a subtype of {s}", .{ object.className(vm, vm.class(builtin)), object.className(vm, vm.class(builtin)) });
    }
    return cls.asRef();
}

// int

fn intNew(vm: *Vm, a: Args) Err!Value {
    const cls = try clsArg(vm, a, .int);
    const n = a.count() - 1;
    const x: Value = if (n >= 1) a.at(1) else .empty;
    var base: Value = if (n >= 2) a.at(2) else .empty;
    for (a.names, a.kw) |k, v| {
        const key = text.slice(vm, k);
        if (std.mem.eql(u8, key, "base")) base = v else return vm.typeError("int() got an unexpected keyword argument '{s}'", .{key});
    }
    if (n > 2) return vm.typeError("int() takes at most 2 arguments ({d} given)", .{n});
    if (x == .empty) {
        if (base != .empty) return vm.typeError("int() missing string argument", .{});
        return boxAs(vm, cls, Value.small(0).?);
    }
    const result = try intOf(vm, x, base) orelse return vm.preludeTail("_int_slow", &.{ .ref(cls), x, if (base == .empty) Value.none else base });
    return boxAs(vm, cls, result);
}

/// `int(x, base)` natively, or null when `x` needs a dunder in Python.
fn intOf(vm: *Vm, x0: Value, base_v: Value) Err!?Value {
    const x = unboxed(vm, x0);
    if (base_v == .empty and ops.isBuiltin(vm, x0)) {
        if (x.isBool()) return Value.small(@intFromBool(x == .true)).?;
        if (num.isInt(vm, x)) return x;
        if (x.isFloat()) return try num.fromFloat(vm, x.asFloat());
    }
    const is_text = text.isStr(vm, x) or (x.isRef() and (vm.heap.kind(x.asRef()) == .bytes or vm.heap.kind(x.asRef()) == .bytearray));
    if (!is_text and base_v == .empty) return null;
    // CPython checks the base before the type of `x`, so `int(None, 1)` raises ValueError.
    var base: i64 = 10;
    if (base_v != .empty) {
        base = num.toI64(vm, unboxed(vm, base_v)) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, base_v)});
        if (base != 0 and (base < 2 or base > 36)) return vm.raiseMsg(.ValueError, "int() base must be >= 2 and <= 36, or 0");
    }
    if (!is_text) return vm.typeError("int() can't convert non-string with explicit base", .{});
    const s: []const u8 = if (text.isStr(vm, x)) text.slice(vm, x) else seq.bytesOf(vm, x);
    const ascii = try asciiDigits(vm, s, text.isStr(vm, x));
    defer if (ascii.owned) vm.gpa.free(ascii.text);
    if (try num.parseInt(vm, ascii.text, @intCast(base))) |v| return v;
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("invalid literal for int() with base {d}: ", .{base});
    if (text.isStr(vm, x)) try text.writeRepr(&b, s, false) else try seq.writeBytesRepr(&b, s);
    return vm.raiseMsg(.ValueError, b.items());
}

const Ascii = struct { text: []const u8, owned: bool };

// Decimal digits from other scripts and Unicode spaces read as ASCII, as CPython reads them.
// Bytes are not text, so each of their bytes past ASCII reads as an invalid character.
fn asciiDigits(vm: *Vm, s: []const u8, is_str: bool) Err!Ascii {
    var plain = true;
    for (s) |c| if (c >= 0x80) {
        plain = false;
    };
    if (plain) return .{ .text = s, .owned = false };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp: u21 = if (is_str) text.nextCp(s, &i) else blk: {
            i += 1;
            break :blk if (s[i - 1] < 0x80) s[i - 1] else '?';
        };
        const c: u8 = if (cp < 0x80) @intCast(cp) else if (text.digitValue(cp)) |d| '0' + d else if (text.isSpace(cp)) ' ' else '?';
        out.append(vm.gpa, c) catch {
            out.deinit(vm.gpa);
            return vm.raiseMsg(.MemoryError, "");
        };
    }
    const owned = out.toOwnedSlice(vm.gpa) catch {
        out.deinit(vm.gpa);
        return vm.raiseMsg(.MemoryError, "");
    };
    return .{ .text = owned, .owned = true };
}

fn intFromStr(vm: *Vm, a: Args) Err!Value {
    return try intOf(vm, a.at(0), a.at(1)) orelse .none;
}

fn intInt(vm: *Vm, a: Args) Err!Value {
    const v = unboxed(vm, a.at(0));
    if (v.isBool()) return Value.small(@intFromBool(v == .true)).?;
    if (!num.isInt(vm, v)) return vm.typeError("descriptor requires an 'int' object but received '{s}'", .{object.typeName(vm, v)});
    return v;
}

fn numRepr(vm: *Vm, a: Args) Err!Value {
    const v = unboxed(vm, a.at(0));
    if (try ops.nativeRepr(vm, v)) |r| return r;
    return vm.typeError("descriptor '__repr__' requires a number", .{});
}

fn numHash(vm: *Vm, a: Args) Err!Value {
    return num.fromI64(vm, (try ops.hashOf(vm, unboxed(vm, a.at(0)))).?);
}

fn numBool(vm: *Vm, a: Args) Err!Value {
    return .boolean(ops.fastTruth(vm, unboxed(vm, a.at(0))).?);
}

fn numFloat(vm: *Vm, a: Args) Err!Value {
    const v = unboxed(vm, a.at(0));
    if (v.isFloat()) return v;
    return Value.float(try num.toFloat(vm, if (v.isBool()) Value.small(@intFromBool(v == .true)).? else v));
}

fn numAbs(vm: *Vm, a: Args) Err!Value {
    const v = unboxed(vm, a.at(0));
    if (v.isFloat()) return Value.float(@abs(v.asFloat()));
    if (v.isRef() and vm.heap.kind(v.asRef()) == .complex) {
        const re = vm.heap.field(v.asRef(), 0).asFloat();
        const im = vm.heap.field(v.asRef(), 1).asFloat();
        const r = std.math.hypot(re, im);
        if (std.math.isInf(r) and std.math.isFinite(re) and std.math.isFinite(im)) return vm.raiseMsg(.OverflowError, "absolute value too large");
        return Value.float(r);
    }
    if (num.isNegative(vm, v)) return (try ops.nativeUnary(vm, .neg, v)).?;
    if (v.isBool()) return Value.small(@intFromBool(v == .true)).?;
    return v;
}

fn numNeg(vm: *Vm, a: Args) Err!Value {
    return (try ops.nativeUnary(vm, .neg, unboxed(vm, a.at(0)))).?;
}

fn numPos(vm: *Vm, a: Args) Err!Value {
    return (try ops.nativeUnary(vm, .pos, unboxed(vm, a.at(0)))).?;
}

fn numInvert(vm: *Vm, a: Args) Err!Value {
    return (try ops.nativeUnary(vm, .invert, unboxed(vm, a.at(0)))).?;
}

fn numFormat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__format__", 2, 2);
    const spec = a.at(1);
    if (!text.isStr(vm, spec)) return vm.typeError("format() argument 2 must be str, not {s}", .{object.typeName(vm, spec)});
    // An empty spec formats a subclass's instance as `str` does, through its own `__str__`.
    if (text.slice(vm, spec).len == 0 and unboxed(vm, a.at(0)) != a.at(0)) {
        return vm.preludeTail("str", &.{a.at(0)});
    }
    var v = unboxed(vm, a.at(0));
    if (v.isBool()) {
        if (text.slice(vm, spec).len == 0) return text.newStr(vm, if (v == .true) "True" else "False");
        v = Value.small(@intFromBool(v == .true)).?;
    }
    return try num.format(vm, v, text.slice(vm, spec)) orelse vm.typeError("unsupported format", .{});
}

fn divmodDunder(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("expected 1 argument, got {d}", .{a.count() -| 1});
    return try divmodNative(vm, a.at(0), a.at(1)) orelse .not_implemented;
}

fn rdivmodDunder(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("expected 1 argument, got {d}", .{a.count() -| 1});
    return try divmodNative(vm, a.at(1), a.at(0)) orelse .not_implemented;
}

fn divmodNative(vm: *Vm, x0: Value, y0: Value) Err!?Value {
    const x = unboxed(vm, x0);
    const y = unboxed(vm, y0);
    if (!ops.isNumber(vm, x) or !ops.isNumber(vm, y)) return null;
    if ((x.isRef() and vm.heap.kind(x.asRef()) == .complex) or (y.isRef() and vm.heap.kind(y.asRef()) == .complex)) return null;
    if (x.isFloat() or y.isFloat()) {
        const fx = if (x.isFloat()) x.asFloat() else try num.toFloat(vm, x);
        const fy = if (y.isFloat()) y.asFloat() else try num.toFloat(vm, y);
        if (fy == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
        return try object.newTuple(vm, &.{ Value.float(num.floatFloorDiv(fx, fy)), Value.float(num.floatMod(fx, fy)) });
    }
    if (num.toI64(vm, y) == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
    var bx: num.Small = undefined;
    var by: num.Small = undefined;
    const dm = try num.divmod(vm, num.view(vm, x, &bx).?, num.view(vm, y, &by).?);
    return try object.newTuple(vm, &.{ dm.q, dm.r });
}

fn getnewargs(vm: *Vm, a: Args) Err!Value {
    return object.newTuple(vm, &.{unboxed(vm, a.at(0))});
}

fn intRound(vm: *Vm, a: Args) Err!Value {
    const v = unboxed(vm, a.at(0));
    const nd = natives.opt(vm, a, 1, "ndigits", .none);
    if (nd == .none) return v;
    const n = num.toI64(vm, unboxed(vm, nd)) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, nd)});
    if (n >= 0) return v;
    // Round to a multiple of 10^-n, half to even.
    const p = try num.pow(vm, Value.small(10).?, @intCast(-n));
    var bv: num.Small = undefined;
    var bp: num.Small = undefined;
    const dm = try num.divmod(vm, num.view(vm, v, &bv).?, num.view(vm, p, &bp).?);
    var b1: num.Small = undefined;
    var b2: num.Small = undefined;
    const twice = try num.add(vm, num.view(vm, dm.r, &b1).?, num.view(vm, dm.r, &b2).?);
    var b3: num.Small = undefined;
    var b4: num.Small = undefined;
    const order = num.cmp(num.view(vm, twice, &b3).?, num.view(vm, p, &b4).?);
    var q = dm.q;
    var bq: num.Small = undefined;
    const q_odd = num.view(vm, q, &bq).?.mag[0] & 1 == 1;
    if (order == .gt or (order == .eq and q_odd)) {
        var b5: num.Small = undefined;
        const one_v = [_]u64{1};
        q = try num.add(vm, num.view(vm, q, &b5).?, .{ .neg = false, .mag = &one_v });
    }
    var b6: num.Small = undefined;
    var b7: num.Small = undefined;
    return num.mul(vm, num.view(vm, q, &b6).?, num.view(vm, p, &b7).?);
}

fn bitLength(vm: *Vm, a: Args) Err!Value {
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse return vm.typeError("descriptor 'bit_length' requires an 'int' object", .{});
    return num.fromU64(vm, big.bitLen(i.mag));
}

fn bitCount(vm: *Vm, a: Args) Err!Value {
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse return vm.typeError("descriptor 'bit_count' requires an 'int' object", .{});
    try num.chargePass(vm, i.mag.len, 1);
    var n: u64 = 0;
    for (i.mag) |l| n += @popCount(l);
    return num.fromU64(vm, n);
}

/// `int.__sizeof__()`: the bytes CPython's integer of this magnitude takes, a 24-byte header
/// and one 4-byte digit per 30 bits, with at least one digit.
fn intSizeof(vm: *Vm, a: Args) Err!Value {
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse
        return vm.typeError("descriptor '__sizeof__' requires an 'int' object", .{});
    const digits: u64 = @max(1, (big.bitLen(i.mag) + 29) / 30);
    assert(digits >= 1);
    return num.fromU64(vm, 24 + 4 * digits);
}

fn byteorderArg(vm: *Vm, a: Args, pos: usize) Err!bool {
    const bo = natives.opt(vm, a, pos, "byteorder", .none);
    if (bo == .none) return false;
    if (!text.isStr(vm, bo)) return vm.typeError("to_bytes() argument 'byteorder' must be str, not {s}", .{object.typeName(vm, bo)});
    const s = text.slice(vm, bo);
    if (std.mem.eql(u8, s, "little")) return true;
    if (std.mem.eql(u8, s, "big")) return false;
    return vm.raiseMsg(.ValueError, "byteorder must be either 'little' or 'big'");
}

fn toBytes(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "to_bytes", &.{ "length", "byteorder", "signed" });
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse return vm.typeError("descriptor 'to_bytes' requires an 'int' object", .{});
    const length_v = natives.opt(vm, a, 1, "length", Value.small(1).?);
    const length = num.toI64(vm, unboxed(vm, length_v)) orelse return vm.raiseMsg(.OverflowError, "length too large");
    if (length < 0) return vm.raiseMsg(.ValueError, "length argument must be non-negative");
    const little = try byteorderArg(vm, a, 2);
    const signed = natives.opt(vm, a, 99, "signed", .false) == .true;
    if (i.neg and !signed and big.trimmed(i.mag) != 0) return vm.raiseMsg(.OverflowError, "can't convert negative int to unsigned");
    const n: usize = @intCast(length);
    const out = try seq.newBytesLen(vm, n);
    try num.chargePass(vm, @max(n / 8, i.mag.len), 8);
    const d = vm.heap.data(out.asRef());
    // Two's complement bytes, least significant first, then the overflow check.
    var carry: u16 = 1;
    var k: usize = 0;
    const mag_bytes = big.trimmed(i.mag) * 8;
    while (k < n) : (k += 1) {
        const limb: u64 = if (k / 8 < i.mag.len) i.mag[k / 8] else 0;
        var byte: u8 = @truncate(limb >> @intCast((k % 8) * 8));
        if (i.neg) {
            const t: u16 = @as(u16, ~byte) + carry;
            byte = @truncate(t);
            carry = t >> 8;
        }
        d[if (little) k else n - 1 - k] = byte;
    }
    // Check that no magnitude bits were dropped and the sign bit fits.
    var overflow = false;
    var kk = n;
    while (kk < mag_bytes) : (kk += 1) {
        const limb: u64 = i.mag[kk / 8];
        if (@as(u8, @truncate(limb >> @intCast((kk % 8) * 8))) != 0) {
            if (!(i.neg and kk == n)) overflow = true;
        }
    }
    if (big.bitLen(i.mag) > n * 8) overflow = true;
    if (signed and n > 0 and !overflow and big.trimmed(i.mag) != 0) {
        const top = d[if (little) n - 1 else 0];
        if ((top & 0x80 != 0) != i.neg) {
            // A negative power of two such as -128 fits exactly.
            overflow = true;
        }
    }
    if (n == 0 and big.trimmed(i.mag) != 0) overflow = true;
    if (overflow) return vm.raiseMsg(.OverflowError, "int too big to convert");
    return out;
}

fn fromBytes(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "from_bytes", &.{ "bytes", "byteorder", "signed" });
    const cls = a.at(0);
    const src = natives.opt(vm, a, 1, "bytes", .none);
    const little = try byteorderArg(vm, a, 2);
    const signed = natives.opt(vm, a, 99, "signed", .false) == .true;
    if (!(src.isRef() and (vm.heap.kind(src.asRef()) == .bytes or vm.heap.kind(src.asRef()) == .bytearray))) {
        return vm.preludeTail("_int_from_iterable_bytes", &.{ cls, src, .boolean(little), .boolean(signed) });
    }
    const data = seq.bytesOf(vm, src);
    const n = data.len;
    try num.chargePass(vm, n / 8, 8);
    const off = try vm.heap.newBig(vm.class(.int), @intCast(n / 8 + 2), false);
    const l = vm.heap.limbs(off);
    @memset(l, 0);
    const d = seq.bytesOf(vm, src);
    for (0..n) |k| {
        const byte = d[if (little) k else n - 1 - k];
        l[k / 8] |= @as(u64, byte) << @intCast((k % 8) * 8);
    }
    const negative = signed and n > 0 and d[if (little) n - 1 else 0] & 0x80 != 0;
    if (negative) {
        // Subtract 2^(8n): the magnitude is 2^(8n) - value.
        var carry: u1 = 1;
        for (l, 0..) |*x, k| {
            if (k * 8 >= n) {
                x.* = 0;
                continue;
            }
            const t = @addWithOverflow(~x.*, carry);
            x.* = t[0];
            carry = t[1];
            if ((k + 1) * 8 > n) {
                const keep: u6 = @intCast((n - k * 8) * 8);
                x.* &= (@as(u64, 1) << keep) -% 1;
            }
        }
        vm.heap.big(off).negative = 1;
    }
    const v = num.finish(vm, off);
    if (cls.asRef() == vm.class(.int)) return v;
    return vm.preludeTail("_call", &.{ cls, v });
}

fn intRatio(vm: *Vm, a: Args) Err!Value {
    return object.newTuple(vm, &.{ try intInt(vm, a), Value.small(1).? });
}

fn boolNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() > 2) return vm.typeError("bool expected at most 1 argument, got {d}", .{a.count() - 1});
    if (a.names.len > 0) return vm.typeError("bool() takes no keyword arguments", .{});
    if (a.count() == 1) return .false;
    const v = a.at(1);
    if (ops.fastTruth(vm, v)) |t| return .boolean(t);
    return vm.preludeTail("_truth", &.{v});
}

fn boolAnd(vm: *Vm, a: Args) Err!Value {
    if (a.at(0).isBool() and a.at(1).isBool()) return .boolean(a.at(0) == .true and a.at(1) == .true);
    return try ops.nativeBinary(vm, .@"and", a.at(0), a.at(1)) orelse .not_implemented;
}

fn boolOr(vm: *Vm, a: Args) Err!Value {
    if (a.at(0).isBool() and a.at(1).isBool()) return .boolean(a.at(0) == .true or a.at(1) == .true);
    return try ops.nativeBinary(vm, .@"or", a.at(0), a.at(1)) orelse .not_implemented;
}

fn boolXor(vm: *Vm, a: Args) Err!Value {
    if (a.at(0).isBool() and a.at(1).isBool()) return .boolean((a.at(0) == .true) != (a.at(1) == .true));
    return try ops.nativeBinary(vm, .xor, a.at(0), a.at(1)) orelse .not_implemented;
}

// float

fn floatNew(vm: *Vm, a: Args) Err!Value {
    const cls = try clsArg(vm, a, .float);
    if (a.names.len > 0) return vm.typeError("float() takes no keyword arguments", .{});
    if (a.count() > 2) return vm.typeError("float expected at most 1 argument, got {d}", .{a.count() - 1});
    if (a.count() == 1) return boxAs(vm, cls, Value.float(0));
    const x0 = a.at(1);
    const x = unboxed(vm, x0);
    if (ops.isBuiltin(vm, x0) or x0 != x) {
        if (x.isFloat()) return boxAs(vm, cls, x);
        if (num.isInt(vm, x)) return boxAs(vm, cls, Value.float(try num.toFloat(vm, if (x.isBool()) Value.small(@intFromBool(x == .true)).? else x)));
    }
    if (text.isStr(vm, x) or (x.isRef() and (vm.heap.kind(x.asRef()) == .bytes or vm.heap.kind(x.asRef()) == .bytearray))) {
        return boxAs(vm, cls, try floatFromText(vm, x));
    }
    return vm.preludeTail("_float_slow", &.{ .ref(cls), x0 });
}

pub fn floatFromText(vm: *Vm, x: Value) Err!Value {
    const s: []const u8 = if (text.isStr(vm, x)) text.slice(vm, x) else seq.bytesOf(vm, x);
    const ascii = try asciiDigits(vm, s, text.isStr(vm, x));
    defer if (ascii.owned) vm.gpa.free(ascii.text);
    if (try num.parseFloat(vm, ascii.text)) |f| return Value.float(f);
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.add("could not convert string to float: ");
    if (text.isStr(vm, x)) try text.writeRepr(&b, s, false) else try seq.writeBytesRepr(&b, s);
    return vm.raiseMsg(.ValueError, b.items());
}

fn floatFromStr(vm: *Vm, a: Args) Err!Value {
    return floatFromText(vm, a.at(0));
}

fn floatOfSelf(vm: *Vm, a: Args) Err!f64 {
    const v = unboxed(vm, a.at(0));
    if (!v.isFloat()) return vm.typeError("descriptor requires a 'float' object but received '{s}'", .{object.typeName(vm, v)});
    return v.asFloat();
}

fn floatInt(vm: *Vm, a: Args) Err!Value {
    return num.fromFloat(vm, try floatOfSelf(vm, a));
}

fn floatFloor(vm: *Vm, a: Args) Err!Value {
    return num.fromFloat(vm, @floor(try floatOfSelf(vm, a)));
}

fn floatCeil(vm: *Vm, a: Args) Err!Value {
    return num.fromFloat(vm, @ceil(try floatOfSelf(vm, a)));
}

fn floatRound(vm: *Vm, a: Args) Err!Value {
    const x = try floatOfSelf(vm, a);
    const nd = natives.opt(vm, a, 1, "ndigits", .none);
    if (nd == .none) {
        if (std.math.isNan(x)) return vm.raiseMsg(.ValueError, "cannot convert float NaN to integer");
        if (std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "cannot convert float infinity to integer");
        var r = @round(x);
        if (@abs(x - @trunc(x)) == 0.5) r = 2.0 * @round(x / 2.0);
        return num.fromFloat(vm, r);
    }
    const n = num.toI64(vm, unboxed(vm, nd)) orelse (if (num.isNegative(vm, unboxed(vm, nd))) @as(i64, -1000) else 1000);
    return Value.float(try num.roundFloat(vm, x, n));
}

fn floatIsInteger(vm: *Vm, a: Args) Err!Value {
    const x = try floatOfSelf(vm, a);
    return .boolean(std.math.isFinite(x) and @trunc(x) == x);
}

fn floatRatio(vm: *Vm, a: Args) Err!Value {
    const x = try floatOfSelf(vm, a);
    if (std.math.isNan(x)) return vm.raiseMsg(.ValueError, "cannot convert NaN to integer ratio");
    if (std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "cannot convert Infinity to integer ratio");
    const fr = std.math.frexp(x);
    var m = fr.significand;
    var e = fr.exponent;
    var i: u32 = 0;
    while (i < 300 and m != @floor(m)) : (i += 1) {
        m *= 2.0;
        e -= 1;
    }
    var numer = try num.fromFloat(vm, m);
    var denom: Value = Value.small(1).?;
    var bn: num.Small = undefined;
    if (e > 0) {
        numer = try num.shl(vm, num.view(vm, numer, &bn).?, @intCast(e));
    } else if (e < 0) {
        const one_v = [_]u64{1};
        denom = try num.shl(vm, .{ .neg = false, .mag = &one_v }, @intCast(-e));
    }
    return object.newTuple(vm, &.{ numer, denom });
}

fn floatHex(vm: *Vm, a: Args) Err!Value {
    const x = try floatOfSelf(vm, a);
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (std.math.isNan(x)) return text.newStr(vm, "nan");
    if (std.math.isInf(x)) return text.newStr(vm, if (x < 0) "-inf" else "inf");
    if (std.math.signbit(x)) try b.byte('-');
    const ax = @abs(x);
    if (ax == 0) {
        try b.add("0x0.0p+0");
        return b.toStr();
    }
    const bits: u64 = @bitCast(ax);
    const raw_exp: i32 = @intCast(bits >> 52);
    const frac = bits & ((1 << 52) - 1);
    const lead: u8 = if (raw_exp == 0) '0' else '1';
    const e: i32 = if (raw_exp == 0) -1022 else raw_exp - 1023;
    try b.print("0x{c}.{x:0>13}p{c}{d}", .{ lead, frac, @as(u8, if (e < 0) '-' else '+'), @abs(e) });
    return b.toStr();
}

// complex

fn complexNew(vm: *Vm, a: Args) Err!Value {
    const cls = try clsArg(vm, a, .complex);
    var re: Value = if (a.count() > 1) a.at(1) else .empty;
    var im: Value = if (a.count() > 2) a.at(2) else .empty;
    for (a.names, a.kw) |k, v| {
        const key = text.slice(vm, k);
        if (std.mem.eql(u8, key, "real")) re = v else if (std.mem.eql(u8, key, "imag")) im = v else return vm.typeError("complex() got an unexpected keyword argument '{s}'", .{key});
    }
    if (re == .empty and im == .empty) return ops.newComplex(vm, 0, 0);
    // Two floats build an exact complex here, which ends the prelude's own `complex(x, 0.0)`.
    if (re.isFloat() and (im == .empty or im.isFloat())) {
        assert(re != .empty);
        const z = try ops.newComplex(vm, re.asFloat(), if (im == .empty) 0 else im.asFloat());
        return boxAs(vm, cls, z);
    }
    return vm.preludeTail("_complex_new", &.{ a.at(0), if (re == .empty) Value.none else re, if (im == .empty) Value.none else im, .boolean(re != .empty), .boolean(im != .empty) });
}

fn complexParts(vm: *Vm, a: Args) Err![2]f64 {
    const v = unboxed(vm, a.at(0));
    if (!(v.isRef() and vm.heap.kind(v.asRef()) == .complex)) return vm.typeError("descriptor requires a 'complex' object", .{});
    return .{ vm.heap.field(v.asRef(), 0).asFloat(), vm.heap.field(v.asRef(), 1).asFloat() };
}

fn complexReal(vm: *Vm, a: Args) Err!Value {
    return Value.float((try complexParts(vm, a))[0]);
}

fn complexImag(vm: *Vm, a: Args) Err!Value {
    return Value.float((try complexParts(vm, a))[1]);
}

fn complexConjugate(vm: *Vm, a: Args) Err!Value {
    const p = try complexParts(vm, a);
    return ops.newComplex(vm, p[0], -p[1]);
}

fn complexFormat(vm: *Vm, a: Args) Err!Value {
    const spec = a.at(1);
    if (text.slice(vm, spec).len == 0) return numRepr(vm, a);
    return vm.preludeTail("_complex_format", &.{ a.at(0), spec });
}

// Builtin functions.

fn abs(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "abs", 1, 1);
    const v = a.at(0);
    if (ops.isNumber(vm, v) and ops.isBuiltin(vm, v)) return numAbs(vm, a);
    return vm.preludeTail("_abs", &.{v});
}

fn divmod(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "divmod", 2, 2);
    if (ops.isBuiltin(vm, a.at(0)) and ops.isBuiltin(vm, a.at(1))) {
        if (try divmodNative(vm, a.at(0), a.at(1))) |r| return r;
    }
    return vm.preludeTail("_divmod", &.{ a.at(0), a.at(1) });
}

fn pow(vm: *Vm, a: Args) Err!Value {
    if (a.count() < 2 or a.count() > 3) return vm.typeError("pow expected at least 2 arguments, got {d}", .{a.count()});
    const base = a.at(0);
    const exp = a.at(1);
    const mod = natives.opt(vm, a, 2, "mod", .none);
    if (mod == .none) {
        if (ops.isBuiltin(vm, base) and ops.isBuiltin(vm, exp)) {
            if (try ops.nativeBinary(vm, .pow, base, exp)) |r| return r;
        }
        return vm.preludeTail("_pow2", &.{ base, exp });
    }
    return vm.preludeTail("_pow3", &.{ base, exp, mod });
}

fn round(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "round", &.{ "number", "ndigits" });
    if (a.count() > 2) return vm.typeError("round() takes at most 2 arguments ({d} given)", .{a.count()});
    const x = natives.opt(vm, a, 0, "number", .empty);
    if (x == .empty) return vm.typeError("round() missing required argument 'number' (pos 1)", .{});
    const nd = natives.opt(vm, a, 1, "ndigits", .none);
    if (ops.isBuiltin(vm, x)) {
        const u = unboxed(vm, x);
        if (u.isFloat()) return floatRound(vm, .{ .pos = &.{ u, nd } });
        if (num.isInt(vm, u)) return intRound(vm, .{ .pos = &.{ if (u.isBool()) Value.small(@intFromBool(u == .true)).? else u, nd } });
    }
    return vm.preludeTail("_round", &.{ x, nd });
}

fn chr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "chr", 1, 1);
    const v = unboxed(vm, a.at(0));
    if (!num.isInt(vm, v)) {
        if (v.isFloat()) return vm.typeError("'float' object cannot be interpreted as an integer", .{});
        return vm.preludeTail("_chr", &.{a.at(0)});
    }
    const i = num.toI64(vm, v) orelse return vm.raiseMsg(.OverflowError, "Python int too large to convert to C int");
    if (i < 0 or i > 0x10ffff) return vm.raiseMsg(.ValueError, "chr() arg not in range(0x110000)");
    var tmp: [4]u8 = undefined;
    const n = text.encodeCp(@intCast(i), &tmp);
    return text.newStrChars(vm, tmp[0..n], 1);
}

fn ord(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "ord", 1, 1);
    const v = a.at(0);
    if (text.isStr(vm, v)) {
        const n = text.len(vm, v);
        if (n != 1) return vm.typeError("ord() expected a character, but string of length {d} found", .{n});
        var i: usize = 0;
        return Value.small(text.nextCp(text.slice(vm, v), &i)).?;
    }
    if (v.isRef() and (vm.heap.kind(v.asRef()) == .bytes or vm.heap.kind(v.asRef()) == .bytearray)) {
        const d = seq.bytesOf(vm, v);
        if (d.len != 1) return vm.typeError("ord() expected a character, but string of length {d} found", .{d.len});
        return Value.small(d[0]).?;
    }
    return vm.typeError("ord() expected string of length 1, but {s} found", .{object.typeName(vm, v)});
}

fn baseText(vm: *Vm, a: Args, name: []const u8, base: u8, prefix: []const u8) Err!Value {
    try natives.arity(vm, a, name, 1, 1);
    const v = unboxed(vm, a.at(0));
    if (!num.isInt(vm, v)) return vm.preludeTail("_index_text", &.{ a.at(0), Value.small(base).? });
    const iv = if (v.isBool()) Value.small(@intFromBool(v == .true)).? else v;
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (num.isNegative(vm, iv)) try b.byte('-');
    try b.add(prefix);
    try num.writeBase(vm, &b, iv, base);
    return b.toStr();
}

fn hex(vm: *Vm, a: Args) Err!Value {
    return baseText(vm, a, "hex", 16, "0x");
}

fn oct(vm: *Vm, a: Args) Err!Value {
    return baseText(vm, a, "oct", 8, "0o");
}

fn bin(vm: *Vm, a: Args) Err!Value {
    return baseText(vm, a, "bin", 2, "0b");
}

fn format(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "format", 1, 2);
    const v = a.at(0);
    const spec = if (a.count() > 1) a.at(1) else try text.newStr(vm, "");
    if (!text.isStr(vm, spec)) return vm.typeError("format() argument 2 must be str, not {s}", .{object.typeName(vm, spec)});
    if (ops.isBuiltin(vm, v)) {
        if (text.isExactStr(vm, v)) return text.formatStr(vm, text.slice(vm, v), text.slice(vm, spec));
        if (!v.isBool() and (v.isSmall() or v.isFloat() or (v.isRef() and vm.heap.kind(v.asRef()) == .bigint))) {
            if (try num.format(vm, v, text.slice(vm, spec))) |s| return s;
        }
    }
    return vm.preludeTail("_format", &.{ v, spec });
}
