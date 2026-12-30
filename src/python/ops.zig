//! Operators on values: hashing, equality, arithmetic, comparison, subscripts, iteration,
//! truth and length. Each operation takes a native path when both operands are builtin and
//! otherwise calls a prelude helper, which runs Python's dunder protocol: reflected
//! operands, `NotImplemented` and the error messages CPython raises.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const call_mod = @import("call.zig");
const seq = @import("seq.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const BinOp = code.BinOp;
const CmpOp = code.CmpOp;
const K = vm_mod.K;

fn kindOf(vm: *const Vm, v: Value) ?heap_mod.Kind {
    if (!v.isRef()) return null;
    return vm.heap.kind(v.asRef());
}

/// True when the value's class is builtin, so its operators need no Python.
pub fn isBuiltin(vm: *const Vm, v: Value) bool {
    if (!v.isRef()) return true;
    return object.isBuiltinClass(vm, object.classOf(vm, v));
}

// Hashing.

const xx1: u64 = 11400714785074694791;
const xx2: u64 = 14029467366897019727;
const xx5: u64 = 2870177450012600261;

/// The hash of `v` when it needs no Python, null when a `__hash__` must run. Raises
/// TypeError for an unhashable builtin.
pub fn hashOf(vm: *Vm, v: Value) Err!?i64 {
    // A cell of kind str is an exact str, whose hash is cached after its first use.
    if (v.isRef() and vm.heap.kind(v.asRef()) == .str) {
        const s = vm.heap.str(v.asRef());
        if (vm.heap.header(v.asRef()).flags & heap_mod.hashed != 0) return s.hash;
        try vm.chargePass(s.len);
        return text.hashStr(vm, v.asRef());
    }
    if (v.isSmall()) return num.hashInt(vm, v);
    if (v.isFloat()) return num.hashFloat(v.asFloat());
    if (v.isBool()) return @intFromBool(v == .true);
    if (v == .none) return 0xFCA86420;
    if (!v.isRef()) return @as(i64, @intCast(@backingInt(v) & 0xffff)) + 1000;
    const off = v.asRef();
    const cls = object.classOf(vm, v);
    const builtin = object.isBuiltinClass(vm, cls);
    if (!builtin and object.layout(vm, cls) & vm_mod.custom_eq != 0) {
        const h = try object.lookupClass(vm, cls, vm.name(.__hash__));
        if (h) |hv| if (hv == .none) return unhashable(vm, v);
        return null;
    }
    switch (vm.heap.kind(off)) {
        .str => return text.hashStr(vm, off),
        .bytes => {
            const r = vm.heap.raw(off);
            if (vm.heap.header(off).flags & heap_mod.hashed != 0) return r.hash;
            try vm.chargePass(vm.heap.data(off).len);
            const hv = text.hashBytes(vm.heap.data(off));
            vm.heap.raw(off).hash = hv;
            vm.heap.header(off).flags |= heap_mod.hashed;
            return hv;
        },
        .bigint => {
            try num.chargePass(vm, vm.heap.limbs(off).len, 8);
            return num.hashInt(vm, v);
        },
        .boxed => {
            try vm.enterNested();
            defer vm.leaveNested();
            if (!builtin) return hashOf(vm, vm.heap.field(off, 0).*);
            return hashOf(vm, vm.heap.field(off, 0).*);
        },
        .tuple => {
            try vm.enterNested();
            defer vm.leaveNested();
            var acc: u64 = xx5;
            const n = object.tupleLen(vm, off);
            try vm.chargeItems(n);
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const item = object.tupleItems(vm, off)[i];
                const lane = try hashOf(vm, item) orelse return null;
                acc +%= @as(u64, @bitCast(lane)) *% xx2;
                acc = std.math.rotl(u64, acc, 31);
                acc *%= xx1;
            }
            acc +%= @as(u64, n) ^ (xx5 ^ 3527539);
            if (acc == std.math.maxInt(u64)) return 1546275796;
            return @bitCast(acc);
        },
        .frozenset => return frozensetHash(vm, off),
        .complex => {
            const re = vm.heap.field(off, 0).asFloat();
            const im = vm.heap.field(off, 1).asFloat();
            const hr: u64 = @bitCast(num.hashFloat(re));
            const hi: u64 = @bitCast(num.hashFloat(im));
            const c = hr +% 1000003 *% hi;
            const r: i64 = @bitCast(c);
            return if (r == -1) -2 else r;
        },
        .list, .dict, .set, .bytearray => return unhashable(vm, v),
        .slice => {
            try vm.enterNested();
            defer vm.leaveNested();
            for (vm.heap.values(off)[0..3]) |item| {
                if (try hashOf(vm, item) == null) return null;
            }
            const t = try object.newTuple(vm, vm.heap.values(off)[0..3]);
            return hashOf(vm, t);
        },
        .range => {
            const r = vm.heap.values(off);
            const t = try object.newTuple(vm, &.{ r[3], r[0], r[2] });
            return hashOf(vm, t);
        },
        .method, .native => {
            // Equal bound methods hash alike: the receiver's identity and the function's hash.
            try vm.enterNested();
            defer vm.leaveNested();
            const f = try hashOf(vm, vm.heap.field(off, 0).*) orelse return null;
            const self = vm.heap.field(off, 1).*;
            const s: i64 = if (self.isRef()) vm.heap.identity(self.asRef()) else 0;
            return f ^ (s * 16);
        },
        else => {
            if (try object.lookupClass(vm, cls, vm.name(.__hash__))) |hv| if (hv == .none) return unhashable(vm, v);
            const id: i64 = vm.heap.identity(off);
            return id * 16 + 8;
        },
    }
}

fn frozensetHash(vm: *Vm, off: u32) Err!?i64 {
    const cached = vm.heap.field(off, coll.S.hash).*;
    if (cached != .none) return cached.asSmall();
    try vm.chargeItems(coll.setLen(vm, off));
    var h: u64 = 0;
    var it: coll.SetIter = .{ .s = off };
    while (it.next(vm)) |e| h ^= shuffle(@bitCast(e.hash));
    h ^= (@as(u64, coll.setLen(vm, off)) + 1) *% 1927868237;
    h ^= (h >> 11) ^ (h >> 25);
    h = h *% 69069 +% 907133923;
    if (h == std.math.maxInt(u64)) h = 590923713;
    const r: i64 = @bitCast(h);
    if (Value.small(r)) |sv| vm.heap.field(off, coll.S.hash).* = sv;
    return r;
}

fn shuffle(h: u64) u64 {
    return ((h ^ 89869747) ^ (h << 16)) *% 3644798167;
}

fn unhashable(vm: *Vm, v: Value) Err {
    return vm.typeError("unhashable type: '{s}'", .{object.typeName(vm, v)});
}

// Equality.

fn eqBytes(vm: *Vm, a: []const u8, b: []const u8) Err!bool {
    if (a.len != b.len) return false;
    if (a.len >= vm_mod.free_pass) try vm.chargePass(std.mem.indexOfDiff(u8, a, b) orelse a.len);
    return std.mem.eql(u8, a, b);
}

fn orderBytes(vm: *Vm, a: []const u8, b: []const u8) Err!NumOrder {
    const short = @min(a.len, b.len);
    if (short >= vm_mod.free_pass) try vm.chargePass(std.mem.indexOfDiff(u8, a, b) orelse short);
    return fromOrder(std.mem.order(u8, a, b));
}

/// Native equality: null when an `__eq__` in Python must decide.
pub fn eqNative(vm: *Vm, a: Value, b: Value) Err!?bool {
    if (a == b) {
        if (a.isFloat() and std.math.isNan(a.asFloat())) return false;
        return true;
    }
    if (!isBuiltin(vm, a) or !isBuiltin(vm, b)) {
        const ca = object.classOf(vm, a);
        const cb = object.classOf(vm, b);
        if ((!object.isBuiltinClass(vm, ca) and object.layout(vm, ca) & vm_mod.custom_eq != 0) or
            (!object.isBuiltinClass(vm, cb) and object.layout(vm, cb) & vm_mod.custom_eq != 0)) return null;
        if (kindOf(vm, a) == .boxed or kindOf(vm, b) == .boxed) {
            try vm.enterNested();
            defer vm.leaveNested();
            const ua = if (kindOf(vm, a) == .boxed) vm.heap.field(a.asRef(), 0).* else a;
            const ub = if (kindOf(vm, b) == .boxed) vm.heap.field(b.asRef(), 0).* else b;
            return eqNative(vm, ua, ub);
        }
        // A user instance with no `__eq__` of a builtin container subclass compares as its base.
        const ka = kindOf(vm, a) orelse return false;
        const kb = kindOf(vm, b) orelse return false;
        if (ka == .instance or kb == .instance) return false;
    }
    if (isNumber(vm, a) and isNumber(vm, b)) return try numEq(vm, a, b);
    const ka = kindOf(vm, a) orelse return false;
    const kb = kindOf(vm, b) orelse return false;
    switch (ka) {
        .str => {
            if (kb != .str) return false;
            return try eqBytes(vm, vm.heap.text(a.asRef()), vm.heap.text(b.asRef()));
        },
        .bytes, .bytearray => {
            if (kb != .bytes and kb != .bytearray) return false;
            return try eqBytes(vm, seq.bytesOf(vm, a), seq.bytesOf(vm, b));
        },
        .tuple, .list => {
            if (kb != ka) return false;
            try vm.enterNested();
            defer vm.leaveNested();
            return seqEq(vm, a, b);
        },
        .dict => {
            if (kb != .dict) return false;
            try vm.enterNested();
            defer vm.leaveNested();
            return dictEq(vm, a.asRef(), b.asRef());
        },
        .set, .frozenset => {
            if (kb == .view) return null;
            if (kb != .set and kb != .frozenset) return false;
            if (coll.setLen(vm, a.asRef()) != coll.setLen(vm, b.asRef())) return false;
            if (!coll.setsNative(vm, a.asRef(), b.asRef())) return null;
            try vm.enterNested();
            defer vm.leaveNested();
            return try subset(vm, a.asRef(), b.asRef());
        },
        .range => {
            if (kb != .range) return false;
            return rangeEq(vm, a.asRef(), b.asRef());
        },
        // Keys and items views compare with sets and views in the prelude.
        .view => return null,
        .method => {
            // Bound methods compare their functions by equality and receivers by identity.
            if (kb != .method) return false;
            if (vm.heap.field(a.asRef(), 1).* != vm.heap.field(b.asRef(), 1).*) return false;
            try vm.enterNested();
            defer vm.leaveNested();
            return eqNative(vm, vm.heap.field(a.asRef(), 0).*, vm.heap.field(b.asRef(), 0).*);
        },
        .native => {
            if (kb != .native) return false;
            if (vm.heap.field(a.asRef(), 0).* != vm.heap.field(b.asRef(), 0).*) return false;
            return vm.heap.field(a.asRef(), 1).* == vm.heap.field(b.asRef(), 1).*;
        },
        .slice => {
            if (kb != .slice) return false;
            try vm.enterNested();
            defer vm.leaveNested();
            const ta = try object.newTuple(vm, vm.heap.values(a.asRef())[0..3]);
            const tb = try object.newTuple(vm, vm.heap.values(b.asRef())[0..3]);
            return seqEq(vm, ta, tb);
        },
        else => return false,
    }
}

fn seqEq(vm: *Vm, a: Value, b: Value) Err!?bool {
    const ia = (try coll.fastItems(vm, a)).?;
    const ib = (try coll.fastItems(vm, b)).?;
    if (ia.len != ib.len) return false;
    var i: usize = 0;
    while (i < ia.len) : (i += 1) {
        const x = (try coll.fastItems(vm, a)).?;
        const y = (try coll.fastItems(vm, b)).?;
        if (i >= x.len or i >= y.len) return false;
        try vm.chargeStep(i);
        // Identity implies equality here, as in CPython's `PyObject_RichCompare` callers, so
        // a NaN equals itself inside a container.
        if (x[i] == y[i]) continue;
        const r = try eqNative(vm, x[i], y[i]) orelse return null;
        if (!r) return false;
    }
    return true;
}

fn dictEq(vm: *Vm, a: u32, b: u32) Err!?bool {
    if (coll.dictLen(vm, a) != coll.dictLen(vm, b)) return false;
    try vm.chargeItems(coll.dictLen(vm, a));
    var it = coll.DictIter.init(vm, a);
    while (it.next(vm)) |e| {
        vm.eq_deferred = false;
        const found = try coll.dictGetHashed(vm, b, e.key, e.hash);
        // A key whose equality needs Python leaves the comparison to Python.
        if (found == null and vm.eq_deferred) return null;
        const other = found orelse return false;
        if (other == e.value) continue;
        const r = try eqNative(vm, e.value, other) orelse return null;
        if (!r) return false;
    }
    return true;
}

/// True when `a` and `b` are sets whose algebra must compare keys in Python.
pub fn pythonSets(vm: *const Vm, a: Value, b: Value) bool {
    const ka = kindOf(vm, a) orelse return false;
    const kb = kindOf(vm, b) orelse return false;
    if (ka != .set and ka != .frozenset) return false;
    if (kb != .set and kb != .frozenset) return false;
    return !coll.setsNative(vm, a.asRef(), b.asRef());
}

/// True when every key of the set `a` is in the set `b`.
pub fn subset(vm: *Vm, a: u32, b: u32) Err!bool {
    try vm.chargeItems(coll.setLen(vm, a));
    var it: coll.SetIter = .{ .s = a };
    while (it.next(vm)) |e| {
        if (try coll.setFind(vm, b, e.key, e.hash) == null) return false;
    }
    return true;
}

fn rangeEq(vm: *Vm, a: u32, b: u32) Err!?bool {
    const ra = vm.heap.values(a);
    const rb = vm.heap.values(b);
    const la = ra[3];
    const lb = rb[3];
    if (!(try numEq(vm, la, lb))) return false;
    if (la == Value.small(0).?) return true;
    if (!(try numEq(vm, ra[0], rb[0]))) return false;
    if (la == Value.small(1).?) return true;
    return try numEq(vm, ra[2], rb[2]);
}

// Numbers.

pub fn isNumber(vm: *const Vm, v: Value) bool {
    if (v.isSmall() or v.isFloat() or v.isBool()) return true;
    const k = kindOf(vm, v) orelse return false;
    if (k == .bigint or k == .complex) return true;
    if (k == .boxed) {
        const inner = vm.heap.field(v.asRef(), 0).*;
        return inner.isSmall() or inner.isFloat() or inner.isBool() or kindOf(vm, inner) == .bigint or kindOf(vm, inner) == .complex;
    }
    return false;
}

fn unbox(vm: *const Vm, v: Value) Value {
    if (kindOf(vm, v) == .boxed) return vm.heap.field(v.asRef(), 0).*;
    return v;
}

fn isComplex(vm: *const Vm, v: Value) bool {
    return kindOf(vm, unbox(vm, v)) == .complex;
}

fn complexParts(vm: *Vm, v0: Value) Err!struct { f64, f64 } {
    const v = unbox(vm, v0);
    if (kindOf(vm, v) == .complex) return .{ vm.heap.field(v.asRef(), 0).asFloat(), vm.heap.field(v.asRef(), 1).asFloat() };
    if (v.isFloat()) return .{ v.asFloat(), 0 };
    return .{ try num.toFloat(vm, v), 0 };
}

pub fn newComplex(vm: *Vm, re: f64, im: f64) Err!Value {
    const c = try vm.heap.allocValues(.complex, vm.class(.complex), 2, .none);
    vm.heap.field(c, 0).* = Value.float(re);
    vm.heap.field(c, 1).* = Value.float(im);
    return .ref(c);
}

fn numEq(vm: *Vm, a: Value, b: Value) Err!bool {
    return (try numCmp(vm, a, b)) == .eq;
}

/// Compares two numbers exactly. NaN compares as `null` order, reported as `.unordered`.
const NumOrder = enum { lt, eq, gt, unordered };

fn numCmp(vm: *Vm, a0: Value, b0: Value) Err!NumOrder {
    const a = unbox(vm, a0);
    const b = unbox(vm, b0);
    if (isComplex(vm, a) or isComplex(vm, b)) {
        const pa = try complexParts(vm, a);
        const pb = complexPartsNoRaise(vm, b) orelse return .unordered;
        if (pa[0] == pb[0] and pa[1] == pb[1]) return .eq;
        return .unordered;
    }
    if (a.isSmall() and b.isSmall()) return fromOrder(std.math.order(a.asSmall(), b.asSmall()));
    if (a.isFloat() and b.isFloat()) return floatOrder(a.asFloat(), b.asFloat());
    if (a.isFloat()) return invertOrder(try intFloatCmp(vm, b, a.asFloat()));
    if (b.isFloat()) return try intFloatCmp(vm, a, b.asFloat());
    var ba: num.Small = undefined;
    var bb: num.Small = undefined;
    const x = num.view(vm, a, &ba).?;
    const y = num.view(vm, b, &bb).?;
    try num.chargePass(vm, @min(x.mag.len, y.mag.len), 1);
    return fromOrder(num.cmp(x, y));
}

fn complexPartsNoRaise(vm: *Vm, v: Value) ?struct { f64, f64 } {
    return complexParts(vm, v) catch null;
}

pub fn fromOrder(o: std.math.Order) NumOrder {
    return switch (o) {
        .lt => .lt,
        .eq => .eq,
        .gt => .gt,
    };
}

fn invertOrder(o: NumOrder) NumOrder {
    return switch (o) {
        .lt => .gt,
        .gt => .lt,
        else => o,
    };
}

fn floatOrder(x: f64, y: f64) NumOrder {
    if (std.math.isNan(x) or std.math.isNan(y)) return .unordered;
    if (x < y) return .lt;
    if (x > y) return .gt;
    return .eq;
}

/// Compares an integer with a float exactly, as CPython's `float_richcompare` does.
fn intFloatCmp(vm: *Vm, i: Value, f: f64) Err!NumOrder {
    if (std.math.isNan(f)) return .unordered;
    if (std.math.isInf(f)) return if (f > 0) .lt else .gt;
    if (i.isSmall() or i.isBool()) {
        const iv: i64 = if (i.isBool()) @intFromBool(i == .true) else i.asSmall();
        if (@abs(iv) < (1 << 53)) return floatOrder(@floatFromInt(iv), f);
    }
    // Compare with the float's integer part, then its fraction.
    const t = @trunc(f);
    // A collection reruns the comparison, which changed nothing before this allocation.
    const iv = try num.fromFloat(vm, t);
    var ba: num.Small = undefined;
    var bb: num.Small = undefined;
    const o = num.cmp(num.view(vm, i, &ba).?, num.view(vm, iv, &bb).?);
    if (o != .eq) return fromOrder(o);
    if (f > t) return .lt;
    if (f < t) return .gt;
    return .eq;
}

// Arithmetic.

fn opSymbol(op: BinOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .matmul => "@",
        .truediv => "/",
        .floordiv => "//",
        .mod => "%",
        .pow => "** or pow()",
        .lshift => "<<",
        .rshift => ">>",
        .@"or" => "|",
        .xor => "^",
        .@"and" => "&",
    };
}

/// Whether the prelude's `_call_dunder` calls `f` as `f(obj, *args)`: a Python function or a
/// method descriptor. Other class attributes bind through their own protocol.
fn plainDunder(vm: *const Vm, f: Value) bool {
    if (!f.isRef()) return false;
    const off = f.asRef();
    return switch (vm.heap.kind(off)) {
        .function => true,
        .native => object.classOf(vm, f) == vm.class(.method_descriptor),
        else => false,
    };
}

/// Calls the special method `name` of `o`'s class as `f(o, *args)`, as the prelude's
/// `_getitem` and `_call_dunder` call it, when the method is plain. Returns null when the
/// prelude must bind it or raise.
fn callSpecial(vm: *Vm, o: Value, name: vm_mod.Name, args: []const Value) Err!?Outcome {
    assert(!isBuiltin(vm, o));
    const f = try object.lookupClass(vm, object.classOf(vm, o), vm.name(name)) orelse return null;
    if (!plainDunder(vm, f)) return null;
    assert(f.isRef());
    return try call_mod.prepare(vm, f, o, args, .none);
}

/// The special methods of each binary operator in `BinOp` order, as the prelude's `_BIN`
/// names them: the method, the reflected method and the inplace method.
pub const bin_names = [_][3][]const u8{
    .{ "__add__", "__radd__", "__iadd__" },
    .{ "__sub__", "__rsub__", "__isub__" },
    .{ "__mul__", "__rmul__", "__imul__" },
    .{ "__matmul__", "__rmatmul__", "__imatmul__" },
    .{ "__truediv__", "__rtruediv__", "__itruediv__" },
    .{ "__floordiv__", "__rfloordiv__", "__ifloordiv__" },
    .{ "__mod__", "__rmod__", "__imod__" },
    .{ "__pow__", "__rpow__", "__ipow__" },
    .{ "__lshift__", "__rlshift__", "__ilshift__" },
    .{ "__rshift__", "__rrshift__", "__irshift__" },
    .{ "__or__", "__ror__", "__ior__" },
    .{ "__xor__", "__rxor__", "__ixor__" },
    .{ "__and__", "__rand__", "__iand__" },
};

comptime {
    assert(bin_names.len == std.enums.values(BinOp).len);
}

/// A class attribute that the dunder protocol calls: present and not None.
fn usable(f: ?Value) ?Value {
    const v = f orelse return null;
    if (v == .none) return null;
    return v;
}

/// The prelude's `_binary` up to its first call, run natively: the first method the protocol
/// calls, through `_binary_first`, which resumes `_binary` after that stage when the method
/// returns NotImplemented. Stage 1 is the inplace method, 2 a subclass's reflected method
/// and 3 the left operand's method. Returns null when the protocol calls no plain method
/// first, and `_binary` then runs whole.
fn binaryFirst(vm: *Vm, op: BinOp, a: Value, b: Value, inplace: bool) Err!?Outcome {
    const names = bin_names[@backingInt(op)];
    const ta = object.classOf(vm, a);
    const tb = object.classOf(vm, b);
    if (inplace) {
        const fi = try object.lookupClass(vm, ta, try vm.staticName(names[2]));
        const rest = [_]Value{ a, b, Value.small(@backingInt(op)).?, .true, Value.small(1).? };
        if (usable(fi)) |f| return firstCall(vm, "_binary_first", .{ f, a, b }, &rest);
    }
    const fa = try object.lookupClass(vm, ta, try vm.staticName(names[0]));
    var fb: ?Value = null;
    if (tb != ta) {
        const rname = try vm.staticName(names[1]);
        fb = try object.lookupClass(vm, tb, rname);
        if (fb) |x| if (try object.lookupClass(vm, ta, rname)) |y| if (x == y) {
            fb = null;
        };
    }
    const rest = [_]Value{ a, b, Value.small(@backingInt(op)).?, .boolean(inplace) };
    if (usable(fb)) |f| if (object.isSubclass(vm, tb, ta)) {
        return firstCall(vm, "_binary_first", .{ f, b, a }, &(rest ++ stage(2)));
    };
    if (usable(fa)) |f| return firstCall(vm, "_binary_first", .{ f, a, b }, &(rest ++ stage(3)));
    return null;
}

/// The stage argument of `_binary_first` and `_compare_first`.
fn stage(comptime n: u8) [1]Value {
    return .{Value.small(n).?};
}

/// The `arg` of a `first` frame: whether the operator compares, its operator, whether it is
/// inplace, and the protocol's stage.
pub fn firstArg(compares: bool, op: u8, inplace: bool, at_stage: u8) u32 {
    assert(op < 16);
    assert(at_stage <= 3);
    return @as(u32, @intFromBool(compares)) << 8 | @as(u32, at_stage) << 5 |
        @as(u32, @intFromBool(inplace)) << 4 | op;
}

/// The frame of the prelude's `_binary` or `_compare` that resumes the protocol of `a op b`
/// after the stage a `first` frame with operand `arg` ran, when its method returned
/// NotImplemented, as `_binary_first` and `_compare_first` resume it.
pub fn resumeFirst(vm: *Vm, arg: u32, a: Value, b: Value) Err!u32 {
    assert(arg < 512);
    const op = Value.small(arg & 15).?;
    const at_stage = Value.small(arg >> 5 & 3).?;
    const outcome = if (arg >> 8 != 0)
        try vm.preludeCall("_compare", &.{ a, b, op, at_stage })
    else
        try vm.preludeCall("_binary", &.{ a, b, op, .boolean(arg & 16 != 0), at_stage });
    assert(outcome == .frame);
    return outcome.frame;
}

/// The hash a `__hash__` result `r` gives when it is an exact int, as CPython's
/// `slot_tp_hash` takes it: the value when it fits a machine word, else the int's own hash,
/// with -1 replaced by -2. Returns null for any other result, which the prelude's
/// `_hash_result` checks.
pub fn hashResult(vm: *Vm, r: Value) Err!?Value {
    if (r.isSmall()) return if (r.asSmall() == -1) Value.small(-2).? else r;
    if (!r.isRef() or vm.heap.kind(r.asRef()) != .bigint) return null;
    // An exact int that fits a machine word is its own hash, and -1 is small.
    const word = num.toI64(vm, r);
    if (word != null and vm.heap.header(r.asRef()).cls == vm.class(.int)) return r;
    const h = word orelse try hashOf(vm, r) orelse unreachable;
    assert(h != -1 or num.toI64(vm, r) != null);
    return try num.fromI64(vm, if (h == -1) -2 else h);
}

/// Calls the prelude helper `helper` as `helper(f, x, y, *rest)` for the call `f(x, y)` it
/// makes first, when `f` is a plain method. A Python function runs with no helper frame,
/// in a `first` frame. Returns null when `f` binds in another way.
fn firstCall(vm: *Vm, helper: []const u8, call: [3]Value, rest: []const Value) Err!?Outcome {
    if (!plainDunder(vm, call[0])) return null;
    assert(rest.len >= 4);
    assert(rest.len <= 5);
    if (vm.heap.kind(call[0].asRef()) == .function) {
        const outcome = try call_mod.prepare(vm, call[0], .empty, call[1..], .none);
        if (outcome != .frame) return outcome;
        const compares = rest.len == 4;
        const op: u8 = @intCast(rest[2].asSmall());
        const inplace = !compares and rest[3] == .true;
        const at_stage: u8 = @intCast(rest[rest.len - 1].asSmall());
        vm.setFrameInt(outcome.frame, vm_mod.F.mode, @backingInt(vm_mod.Mode.first));
        vm.setFrameInt(outcome.frame, vm_mod.F.arg, firstArg(compares, op, inplace, at_stage));
        return outcome;
    }
    var args: [8]Value = undefined;
    @memcpy(args[0..3], &call);
    @memcpy(args[3..][0..rest.len], rest);
    return try vm.preludeCall(helper, args[0 .. 3 + rest.len]);
}

/// `a op b`. Inplace operators mutate lists and sets, as `__iadd__` and `__ior__` do.
pub fn binary(vm: *Vm, op: BinOp, a: Value, b: Value, inplace: bool) Err!Outcome {
    try vm.charge(1);
    if (a.isSmall() and b.isSmall()) {
        if (try smallBinary(vm, op, a.asSmall(), b.asSmall())) |r| return .{ .value = r };
    }
    if (isBuiltin(vm, a) and isBuiltin(vm, b)) {
        if (pythonSets(vm, a, b)) return vm.preludeCall("_set_binop", &.{ a, b, Value.small(@backingInt(op)).?, .boolean(inplace) });
        if (inplace) {
            if (try inplaceNative(vm, op, a, b)) |r| return .{ .value = r };
            // `list += x` extends the list by any iterable, as `list.__iadd__` does.
            if (op == .add and kindOf(vm, a) == .list) return vm.preludeCall("_list_iadd", &.{ a, b });
        }
        if (try nativeBinary(vm, op, a, b)) |r| return .{ .value = r };
        const python = kindOf(vm, a) == .instance or kindOf(vm, b) == .instance or
            kindOf(vm, a) == .exception or kindOf(vm, b) == .exception or
            kindOf(vm, a) == .view or kindOf(vm, b) == .view or
            (op == .@"or" and (kindOf(vm, a) == .class or kindOf(vm, b) == .class));
        if (!python) {
            if (op == .mod and text.isStr(vm, a)) {
                if (try @import("nat_str.zig").percentFast(vm, a, b)) |r| return .{ .value = r };
                return vm.preludeCall("_str_mod", &.{ a, b });
            }
            if (op == .mod and kindOf(vm, a) == .bytes) return vm.preludeCall("_bytes_mod", &.{ a, b });
            if (op == .mod and kindOf(vm, a) == .bytearray) {
                return vm.preludeCall("_bytearray_mod", &.{ a, b });
            }
            return binaryTypeError(vm, op, a, b, inplace);
        }
    }
    if (try binaryFirst(vm, op, a, b, inplace)) |outcome| return outcome;
    return vm.preludeCall("_binary", &.{ a, b, Value.small(@backingInt(op)).?, .boolean(inplace) });
}

pub fn binaryTypeError(vm: *Vm, op: BinOp, a: Value, b: Value, inplace: bool) Err {
    if (op == .add and (text.isStr(vm, a) or kindOf(vm, a) == .list or kindOf(vm, a) == .tuple or kindOf(vm, a) == .bytes)) {
        const ta = object.typeName(vm, a);
        const kind: []const u8 = if (text.isStr(vm, a)) "str" else ta;
        if (!text.isStr(vm, a) or !inplace) return vm.typeError("can only concatenate {s} (not \"{s}\") to {s}", .{ kind, object.typeName(vm, b), kind });
        return vm.typeError("can only concatenate {s} (not \"{s}\") to {s}", .{ kind, object.typeName(vm, b), kind });
    }
    if (op == .mul and (isSequence(vm, a) or isSequence(vm, b))) {
        const other = if (isSequence(vm, a)) b else a;
        return vm.typeError("can't multiply sequence by non-int of type '{s}'", .{object.typeName(vm, other)});
    }
    var sym_buf: [16]u8 = undefined;
    const sym = if (inplace) std.fmt.bufPrint(&sym_buf, "{s}=", .{if (op == .pow) "**" else opSymbol(op)}) catch unreachable else opSymbol(op);
    return vm.typeError("unsupported operand type(s) for {s}: '{s}' and '{s}'", .{ sym, object.typeName(vm, a), object.typeName(vm, b) });
}

fn isSequence(vm: *const Vm, v: Value) bool {
    const k = kindOf(vm, unbox(vm, v)) orelse return false;
    return k == .str or k == .list or k == .tuple or k == .bytes or k == .bytearray;
}

/// The result of a binary operator on small integers or floats that needs no allocation and
/// raises nothing, or null. It agrees with `binary` wherever it returns a value.
pub fn quickBinary(op: BinOp, a: Value, b: Value) ?Value {
    if (quickInt(a)) |x| if (quickInt(b)) |y| {
        // Bitwise operators on two bools return a bool, which the slow path builds.
        if (a.isBool() and b.isBool()) return null;
        return switch (op) {
            .add => Value.small(x + y),
            .sub => Value.small(x - y),
            .mul => Value.small(@as(i128, x) * y),
            .floordiv => if (y == 0) null else Value.small(@divFloor(x, y)),
            .mod => if (y == 0) null else Value.small(@mod(x, y)),
            .@"and" => Value.small(x & y),
            .@"or" => Value.small(x | y),
            .xor => Value.small(x ^ y),
            .rshift => if (y < 0) null else Value.small(x >> @intCast(@min(y, 63))),
            .truediv => if (y == 0) null else Value.float(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y))),
            else => null,
        };
    };
    const x = quickFloat(a) orelse return null;
    const y = quickFloat(b) orelse return null;
    if (!a.isFloat() and !b.isFloat()) return null;
    return switch (op) {
        .add => Value.float(x + y),
        .sub => Value.float(x - y),
        .mul => Value.float(x * y),
        .truediv => if (y == 0) null else Value.float(x / y),
        else => null,
    };
}

/// A float, or a small integer or bool that a float holds exactly, as an `f64`.
fn quickFloat(v: Value) ?f64 {
    if (v.isFloat()) return v.asFloat();
    return @floatFromInt(quickInt(v) orelse return null);
}

/// A small integer or a bool as an `i64`, which arithmetic treats alike, or null.
fn quickInt(v: Value) ?i64 {
    if (v.isSmall()) return v.asSmall();
    if (v == .true) return 1;
    if (v == .false) return 0;
    return null;
}

/// The result of a comparison of small integers or floats, or null.
pub fn quickCompare(op: CmpOp, a: Value, b: Value) ?Value {
    if (a.isSmall() and b.isSmall()) return .boolean(cmpResult(op, fromOrder(std.math.order(a.asSmall(), b.asSmall()))));
    const x = quickFloat(a) orelse return null;
    const y = quickFloat(b) orelse return null;
    return .boolean(switch (op) {
        .lt => x < y,
        .le => x <= y,
        .eq => x == y,
        .ne => x != y,
        .gt => x > y,
        .ge => x >= y,
    });
}

fn smallBinary(vm: *Vm, op: BinOp, x: i64, y: i64) Err!?Value {
    switch (op) {
        .add => return try num.fromI64(vm, x + y),
        .sub => return try num.fromI64(vm, x - y),
        .mul => return try num.fromI128(vm, @as(i128, x) * y),
        .floordiv => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return try num.fromI64(vm, @divFloor(x, y));
        },
        .mod => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return try num.fromI64(vm, @mod(x, y));
        },
        .@"and" => return Value.small(x & y).?,
        .@"or" => return Value.small(x | y).?,
        .xor => return Value.small(x ^ y).?,
        .lshift => {
            if (y < 0) return vm.raiseMsg(.ValueError, "negative shift count");
            if (y < 19 and @abs(x) < (1 << 44)) return try num.fromI64(vm, x << @intCast(y));
            return null;
        },
        .rshift => {
            if (y < 0) return vm.raiseMsg(.ValueError, "negative shift count");
            return Value.small(x >> @intCast(@min(y, 63))).?;
        },
        .truediv => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            if (@abs(x) < (1 << 53) and @abs(y) < (1 << 53)) return Value.float(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y)));
            return null;
        },
        else => return null,
    }
}

fn inplaceNative(vm: *Vm, op: BinOp, a: Value, b: Value) Err!?Value {
    const ka = kindOf(vm, a) orelse return null;
    if (ka == .list and op == .add) {
        if (try coll.iterItems(vm, b) != null) {
            _ = try coll.listExtendValue(vm, a, b);
            return a;
        }
        return null;
    }
    if (ka == .list and op == .mul) {
        const n = num.toI64(vm, b) orelse return null;
        try seq.listRepeatInPlace(vm, a.asRef(), n);
        return a;
    }
    if (ka == .set) {
        const kb = kindOf(vm, b) orelse return null;
        if (kb != .set and kb != .frozenset) return null;
        if (!coll.setsNative(vm, a.asRef(), b.asRef())) return null;
        switch (op) {
            .@"or" => try coll.setMerge(vm, a.asRef(), b.asRef()),
            .@"and" => try seq.setIntersectInPlace(vm, a.asRef(), b.asRef()),
            .sub => try seq.setDifferenceInPlace(vm, a.asRef(), b.asRef()),
            .xor => try seq.setSymmetricInPlace(vm, a.asRef(), b.asRef()),
            else => return null,
        }
        return a;
    }
    if (ka == .dict and op == .@"or") {
        if (kindOf(vm, b) != .dict) return null;
        _ = try coll.dictUpdateValue(vm, a, b);
        return a;
    }
    if (ka == .bytearray and op == .mul) {
        const n = intArg(vm, b) orelse return null;
        try seq.bytearrayRepeatInPlace(vm, a.asRef(), n);
        return a;
    }
    if (ka == .bytearray and op == .add) {
        const kb = kindOf(vm, b) orelse return null;
        if (kb != .bytes and kb != .bytearray) return null;
        // CPython exports the right operand's buffer before it resizes the left, so
        // `b += b` finds its own export.
        if (a == b) return vm.raiseMsg(.BufferError, "Existing exports of data: object cannot be re-sized");
        try seq.bytearrayExtend(vm, a.asRef(), b);
        return a;
    }
    return null;
}

/// The native result of `a op b` for builtin operands, or null when neither type supports it.
pub fn nativeBinary(vm: *Vm, op: BinOp, a0: Value, b0: Value) Err!?Value {
    // `bool.__and__`, `__or__` and `__xor__` return a bool when both operands are bools.
    if (a0.isBool() and b0.isBool()) switch (op) {
        .@"and" => return .boolean(a0 == .true and b0 == .true),
        .@"or" => return .boolean(a0 == .true or b0 == .true),
        .xor => return .boolean(a0 != b0),
        else => {},
    };
    const a = unbox(vm, a0);
    const b = unbox(vm, b0);
    if (isNumber(vm, a) and isNumber(vm, b)) return numBinary(vm, op, a, b);
    const ka = kindOf(vm, a);
    const kb = kindOf(vm, b);
    if (ka == .str) {
        if (op == .add and kb == .str) return try text.concat(vm, a, b);
        if (op == .mul) if (intArg(vm, b)) |n| return try seq.repeatStr(vm, a, n);
        if (op == .mod) return null;
        return null;
    }
    if (kb == .str and op == .mul) if (intArg(vm, a)) |n| return try seq.repeatStr(vm, b, n);
    if (ka == .list or ka == .tuple) {
        if (op == .add and kb == ka) return try seq.concat(vm, a, b);
        if (op == .mul) if (intArg(vm, b)) |n| return try seq.repeat(vm, a, n);
        return null;
    }
    if ((kb == .list or kb == .tuple) and op == .mul) if (intArg(vm, a)) |n| return try seq.repeat(vm, b, n);
    if (ka == .bytes or ka == .bytearray) {
        if (op == .add and (kb == .bytes or kb == .bytearray)) return try seq.bytesConcat(vm, a, b);
        if (op == .mul) if (intArg(vm, b)) |n| return try seq.bytesRepeat(vm, a, n);
        return null;
    }
    if ((kb == .bytes or kb == .bytearray) and op == .mul) if (intArg(vm, a)) |n| return try seq.bytesRepeat(vm, b, n);
    if ((ka == .set or ka == .frozenset) and (kb == .set or kb == .frozenset)) {
        if (!coll.setsNative(vm, a.asRef(), b.asRef())) return null;
        return try seq.setOp(vm, op, a, b);
    }
    if ((ka == .view or kb == .view) and (op == .@"and" or op == .@"or" or op == .sub or op == .xor)) return null;
    if (ka == .dict and kb == .dict and op == .@"or") {
        const d = try coll.copyDict(vm, a.asRef());
        _ = try coll.dictUpdateValue(vm, d, b);
        return d;
    }
    return null;
}

fn intArg(vm: *const Vm, v: Value) ?i64 {
    const u = unbox(vm, v);
    if (!num.isInt(vm, u)) return null;
    return num.toI64(vm, u) orelse if (num.isNegative(vm, u)) @as(i64, -1) else std.math.maxInt(i64);
}

fn numBinary(vm: *Vm, op: BinOp, a: Value, b: Value) Err!?Value {
    if (isComplex(vm, a) or isComplex(vm, b)) return complexBinary(vm, op, a, b);
    if (a.isFloat() or b.isFloat()) {
        if (op == .lshift or op == .rshift or op == .@"and" or op == .@"or" or op == .xor or op == .matmul) return null;
        const x = if (a.isFloat()) a.asFloat() else try num.toFloat(vm, a);
        const y = if (b.isFloat()) b.asFloat() else try num.toFloat(vm, b);
        return try floatBinary(vm, op, x, y);
    }
    var ba: num.Small = undefined;
    var bb: num.Small = undefined;
    const x = num.view(vm, a, &ba).?;
    const y = num.view(vm, b, &bb).?;
    switch (op) {
        .add => return try num.add(vm, x, y),
        .sub => return try num.sub(vm, x, y),
        .mul => return try num.mul(vm, x, y),
        .floordiv, .mod => {
            if (num.toI64(vm, b) == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            if (op == .floordiv) return try num.floorDiv(vm, x, y);
            return try num.mod(vm, x, y);
        },
        .truediv => {
            if (num.toI64(vm, b) == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return Value.float(try num.trueDiv(vm, x, y));
        },
        .pow => return try intPow(vm, a, b),
        .lshift, .rshift => {
            if (y.neg and num.toI64(vm, b) != 0) return vm.raiseMsg(.ValueError, "negative shift count");
            const n = num.toI64(vm, b) orelse {
                if (op == .rshift) return Value.small(@as(i64, if (x.neg) -1 else 0)).?;
                if (num.toI64(vm, a) == 0) return Value.small(0).?;
                return vm.raiseMsg(.OverflowError, "too many digits in integer");
            };
            if (op == .lshift) return try num.shl(vm, x, @intCast(n));
            return try num.shr(vm, x, @intCast(n));
        },
        .@"and" => return try num.bitwise(vm, .@"and", x, y),
        .@"or" => return try num.bitwise(vm, .@"or", x, y),
        .xor => return try num.bitwise(vm, .xor, x, y),
        .matmul => return null,
    }
}

fn intPow(vm: *Vm, a: Value, b: Value) Err!Value {
    if (num.isNegative(vm, b)) {
        const x = try num.toFloat(vm, a);
        const y = try num.toFloat(vm, b);
        if (x == 0) return vm.raiseMsg(.ZeroDivisionError, "zero to a negative power");
        return floatBinary(vm, .pow, x, y);
    }
    const e = num.toI64(vm, b) orelse {
        const ai = num.toI64(vm, a);
        if (ai == 0 or ai == 1) return a;
        if (ai == -1) {
            var bb: num.Small = undefined;
            const y = num.view(vm, b, &bb).?;
            return Value.small(@as(i64, if (y.mag[0] & 1 == 1) -1 else 1)).?;
        }
        return vm.raiseMsg(.MemoryError, "");
    };
    // The powers of 0, 1 and -1 never pass the bound below, so `num.pow` reads their exponent.
    if (a.isSmall() and @abs(a.asSmall()) > 1) {
        const x = a.asSmall();
        var r: i128 = 1;
        var ok = true;
        var k: i64 = 0;
        while (k < e) : (k += 1) {
            assert(k < 64);
            r *= x;
            if (@abs(r) > (1 << 62)) {
                ok = false;
                break;
            }
        }
        if (ok) return num.fromI128(vm, r);
    }
    return num.pow(vm, a, @intCast(e));
}

pub fn floatBinary(vm: *Vm, op: BinOp, x: f64, y: f64) Err!Value {
    switch (op) {
        .add => return Value.float(x + y),
        .sub => return Value.float(x - y),
        .mul => return Value.float(x * y),
        .truediv => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return Value.float(x / y);
        },
        .floordiv => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return Value.float(num.floatFloorDiv(x, y));
        },
        .mod => {
            if (y == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            return Value.float(num.floatMod(x, y));
        },
        .pow => return floatPow(vm, x, y),
        else => unreachable,
    }
}

fn floatPow(vm: *Vm, x: f64, y: f64) Err!Value {
    if (y == 0) return Value.float(1.0);
    if (std.math.isNan(x)) return Value.float(if (y == 0) 1.0 else x);
    if (std.math.isNan(y)) return Value.float(if (x == 1.0) 1.0 else y);
    if (x == 0 and y < 0 and std.math.isFinite(y)) return vm.raiseMsg(.ZeroDivisionError, "zero to a negative power");
    if (x < 0 and std.math.isFinite(x) and std.math.isFinite(y) and @floor(y) != y) {
        // A negative base with a fractional exponent gives a complex result.
        const r = std.math.pow(f64, -x, y);
        const theta = std.math.pi * y;
        return newComplex(vm, r * @cos(theta), r * @sin(theta));
    }
    const r = std.math.pow(f64, x, y);
    if (std.math.isInf(r) and std.math.isFinite(x) and std.math.isFinite(y)) {
        return vm.raiseWith(.OverflowError, &.{ Value.small(34).?, try text.newStr(vm, "Numerical result out of range") });
    }
    return Value.float(r);
}

fn complexBinary(vm: *Vm, op: BinOp, a: Value, b: Value) Err!?Value {
    const pa = try complexParts(vm, a);
    const pb = try complexParts(vm, b);
    const ar = pa[0];
    const ai = pa[1];
    const br = pb[0];
    const bi = pb[1];
    switch (op) {
        .add => return try newComplex(vm, ar + br, ai + bi),
        .sub => return try newComplex(vm, ar - br, ai - bi),
        .mul => return try newComplex(vm, ar * br - ai * bi, ar * bi + ai * br),
        .truediv => {
            if (br == 0 and bi == 0) return vm.raiseMsg(.ZeroDivisionError, "division by zero");
            // Smith's algorithm, as CPython's `_Py_c_quot`.
            const abs_br = @abs(br);
            const abs_bi = @abs(bi);
            if (abs_br >= abs_bi) {
                const ratio = bi / br;
                const denom = br + bi * ratio;
                return try newComplex(vm, (ar + ai * ratio) / denom, (ai - ar * ratio) / denom);
            } else if (abs_bi >= abs_br) {
                const ratio = br / bi;
                const denom = br * ratio + bi;
                return try newComplex(vm, (ar * ratio + ai) / denom, (ai * ratio - ar) / denom);
            }
            return try newComplex(vm, std.math.nan(f64), std.math.nan(f64));
        },
        .pow => {
            if (br == 0 and bi == 0) return try newComplex(vm, 1, 0);
            if (ar == 0 and ai == 0) {
                if (bi != 0 or br < 0) return vm.raiseMsg(.ZeroDivisionError, "zero to a negative or complex power");
                return try newComplex(vm, 0, 0);
            }
            if (bi == 0 and br == @trunc(br) and @abs(br) <= 100) {
                // Integer powers by repeated multiplication, as CPython's `c_powi`.
                var n: i64 = @intFromFloat(br);
                const invert = n < 0;
                if (invert) n = -n;
                var rr: f64 = 1;
                var ri: f64 = 0;
                var xr = ar;
                var xi = ai;
                while (n > 0) {
                    if (n & 1 == 1) {
                        const t = rr * xr - ri * xi;
                        ri = rr * xi + ri * xr;
                        rr = t;
                    }
                    const t = xr * xr - xi * xi;
                    xi = 2 * xr * xi;
                    xr = t;
                    n >>= 1;
                }
                if (invert) {
                    const d = rr * rr + ri * ri;
                    return try newComplex(vm, rr / d, -ri / d);
                }
                return try newComplex(vm, rr, ri);
            }
            const vabs = std.math.hypot(ar, ai);
            var modulus = std.math.pow(f64, vabs, br);
            const at = std.math.atan2(ai, ar);
            var phase = at * br;
            if (bi != 0) {
                modulus /= @exp(at * bi);
                phase += bi * @log(vabs);
            }
            return try newComplex(vm, modulus * @cos(phase), modulus * @sin(phase));
        },
        .floordiv, .mod => return vm.typeError("unsupported operand type(s) for {s}: '{s}' and '{s}'", .{ opSymbol(op), object.typeName(vm, a), object.typeName(vm, b) }),
        else => return null,
    }
}

pub fn unary(vm: *Vm, op: code.UnaryOp, v: Value) Err!Outcome {
    try vm.charge(1);
    if (op == .not) {
        if (fastTruth(vm, v)) |t| return .{ .value = .boolean(!t) };
        return vm.preludeCall("_not", &.{v});
    }
    if (isBuiltin(vm, v)) if (try nativeUnary(vm, op, v)) |r| return .{ .value = r };
    if (isBuiltin(vm, v) and kindOf(vm, v) != .instance) {
        const sym: []const u8 = switch (op) {
            .neg => "-",
            .pos => "+",
            .invert => "~",
            .not => unreachable,
        };
        return vm.typeError("bad operand type for unary {s}: '{s}'", .{ sym, object.typeName(vm, v) });
    }
    return vm.preludeCall("_unary", &.{ v, Value.small(@backingInt(op)).? });
}

pub fn nativeUnary(vm: *Vm, op: code.UnaryOp, v0: Value) Err!?Value {
    const v = unbox(vm, v0);
    if (v.isSmall()) {
        const x = v.asSmall();
        return switch (op) {
            .neg => try num.fromI64(vm, -x),
            .pos => v,
            .invert => Value.small(~x).?,
            .not => unreachable,
        };
    }
    if (v.isBool()) {
        const x: i64 = @intFromBool(v == .true);
        return switch (op) {
            .neg => Value.small(-x).?,
            .pos => Value.small(x).?,
            .invert => Value.small(~x).?,
            .not => unreachable,
        };
    }
    if (v.isFloat()) {
        return switch (op) {
            .neg => Value.float(-v.asFloat()),
            .pos => v,
            else => null,
        };
    }
    const k = kindOf(vm, v) orelse return null;
    if (k == .bigint) {
        var buf: num.Small = undefined;
        const i = num.view(vm, v, &buf).?;
        return switch (op) {
            .neg => try num.neg(vm, i),
            .pos => v,
            .invert => try num.invert(vm, i),
            .not => unreachable,
        };
    }
    if (k == .complex) {
        const re = vm.heap.field(v.asRef(), 0).asFloat();
        const im = vm.heap.field(v.asRef(), 1).asFloat();
        return switch (op) {
            .neg => try newComplex(vm, -re, -im),
            .pos => try newComplex(vm, re, im),
            else => null,
        };
    }
    return null;
}

// Comparison.

pub fn compare(vm: *Vm, op: CmpOp, a: Value, b: Value) Err!Outcome {
    try vm.charge(1);
    if (a.isSmall() and b.isSmall()) return .{ .value = .boolean(cmpResult(op, fromOrder(std.math.order(a.asSmall(), b.asSmall())))) };
    if (try nativeCompare(vm, op, a, b)) |r| return .{ .value = r };
    if (isBuiltin(vm, a) and isBuiltin(vm, b) and kindOf(vm, a) != .instance and kindOf(vm, b) != .instance) {
        if (op == .eq or op == .ne) {
            if (try eqNative(vm, a, b)) |r| return .{ .value = .boolean(r == (op == .eq)) };
        } else if (!needsPythonCompare(vm, a) and !needsPythonCompare(vm, b)) {
            return compareTypeError(vm, op, a, b);
        }
    }
    if (try compareFirst(vm, op, a, b)) |outcome| return outcome;
    return vm.preludeCall("_compare", &.{ a, b, Value.small(@backingInt(op)).? });
}

/// The special methods of each comparison in `CmpOp` order and their reflections, as the
/// prelude's `_CMP` names them.
pub const cmp_names = [_][2]vm_mod.Name{
    .{ .__lt__, .__gt__ },
    .{ .__le__, .__ge__ },
    .{ .__eq__, .__eq__ },
    .{ .__ne__, .__ne__ },
    .{ .__gt__, .__lt__ },
    .{ .__ge__, .__le__ },
};

comptime {
    assert(cmp_names.len == std.enums.values(CmpOp).len);
}

/// The prelude's `_compare` up to its first call, run natively, as `binaryFirst` runs
/// `_binary`. Stage 1 is a subclass's reflected method, 2 the left operand's method and 3
/// the right operand's reflected method.
fn compareFirst(vm: *Vm, op: CmpOp, a: Value, b: Value) Err!?Outcome {
    const names = cmp_names[@backingInt(op)];
    const ta = object.classOf(vm, a);
    const tb = object.classOf(vm, b);
    const rest = [_]Value{ a, b, Value.small(@backingInt(op)).? };
    if (ta != tb and object.isSubclass(vm, tb, ta)) {
        if (usable(try object.lookupClass(vm, tb, vm.name(names[1])))) |f| {
            return firstCall(vm, "_compare_first", .{ f, b, a }, &(rest ++ stage(1)));
        }
    }
    if (usable(try object.lookupClass(vm, ta, vm.name(names[0])))) |f| {
        return firstCall(vm, "_compare_first", .{ f, a, b }, &(rest ++ stage(2)));
    }
    // No method of the subclass ran, so `_compare` has not checked the reflection yet.
    if (usable(try object.lookupClass(vm, tb, vm.name(names[1])))) |f| {
        return firstCall(vm, "_compare_first", .{ f, b, a }, &(rest ++ stage(3)));
    }
    return null;
}

fn needsPythonCompare(vm: *const Vm, v: Value) bool {
    const k = kindOf(vm, v) orelse return false;
    return k == .tuple or k == .list or k == .view or k == .set or k == .frozenset;
}

pub fn compareTypeError(vm: *Vm, op: CmpOp, a: Value, b: Value) Err {
    const sym: []const u8 = switch (op) {
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
        .eq => "==",
        .ne => "!=",
    };
    return vm.typeError("'{s}' not supported between instances of '{s}' and '{s}'", .{ sym, object.typeName(vm, a), object.typeName(vm, b) });
}

pub fn cmpResult(op: CmpOp, o: NumOrder) bool {
    return switch (op) {
        .lt => o == .lt,
        .le => o == .lt or o == .eq,
        .eq => o == .eq,
        .ne => o != .eq,
        .gt => o == .gt,
        .ge => o == .gt or o == .eq,
    };
}

/// The native result of a comparison, or null when Python must decide or no order exists.
pub fn nativeCompare(vm: *Vm, op: CmpOp, a0: Value, b0: Value) Err!?Value {
    if (!isBuiltin(vm, a0) or !isBuiltin(vm, b0)) return null;
    const a = unbox(vm, a0);
    const b = unbox(vm, b0);
    if (isNumber(vm, a) and isNumber(vm, b)) {
        if ((isComplex(vm, a) or isComplex(vm, b)) and op != .eq and op != .ne) return null;
        return .boolean(cmpResult(op, try numCmp(vm, a, b)));
    }
    const ka = kindOf(vm, a) orelse return null;
    const kb = kindOf(vm, b) orelse return null;
    if (ka == .str and kb == .str) {
        return .boolean(cmpResult(op, try orderBytes(vm, vm.heap.text(a.asRef()), vm.heap.text(b.asRef()))));
    }
    if ((ka == .bytes or ka == .bytearray) and (kb == .bytes or kb == .bytearray)) {
        return .boolean(cmpResult(op, try orderBytes(vm, seq.bytesOf(vm, a), seq.bytesOf(vm, b))));
    }
    if ((ka == .set or ka == .frozenset) and (kb == .set or kb == .frozenset)) {
        return setCompare(vm, op, a, b);
    }
    if ((ka == .tuple or ka == .list) and kb == ka) return seqCompare(vm, op, a, b);
    return null;
}

/// The comparison of two sets, of any class, whose keys need no Python, or null otherwise.
/// It reads only the keys, as CPython's `set_richcompare` does for any set subclass.
pub fn setCompare(vm: *Vm, op: CmpOp, a: Value, b: Value) Err!?Value {
    assert(a.isRef());
    assert(b.isRef());
    if (!coll.setsNative(vm, a.asRef(), b.asRef())) return null;
    const la = coll.setLen(vm, a.asRef());
    const lb = coll.setLen(vm, b.asRef());
    return .boolean(switch (op) {
        .eq => la == lb and try subset(vm, a.asRef(), b.asRef()),
        .ne => !(la == lb and try subset(vm, a.asRef(), b.asRef())),
        .le => la <= lb and try subset(vm, a.asRef(), b.asRef()),
        .lt => la < lb and try subset(vm, a.asRef(), b.asRef()),
        .ge => la >= lb and try subset(vm, b.asRef(), a.asRef()),
        .gt => la > lb and try subset(vm, b.asRef(), a.asRef()),
    });
}

fn seqCompare(vm: *Vm, op: CmpOp, a: Value, b: Value) Err!?Value {
    try vm.enterNested();
    defer vm.leaveNested();
    const la = (try coll.fastItems(vm, a)).?.len;
    const lb = (try coll.fastItems(vm, b)).?.len;
    if ((op == .eq or op == .ne) and la != lb) return .boolean(op == .ne);
    var i: usize = 0;
    while (i < la and i < lb) : (i += 1) {
        try vm.chargeStep(i);
        const x = (try coll.fastItems(vm, a)).?[i];
        const y = (try coll.fastItems(vm, b)).?[i];
        // Identity implies equality, as in `seqEq`.
        if (x == y) continue;
        const same = try eqNative(vm, x, y) orelse return null;
        if (same) continue;
        if (op == .eq) return .false;
        if (op == .ne) return .true;
        const r = try nativeCompare(vm, op, x, y) orelse return null;
        return r;
    }
    return .boolean(cmpResult(op, fromOrder(std.math.order(la, lb))));
}

pub fn identical(vm: *const Vm, a: Value, b: Value) bool {
    _ = vm;
    return a == b;
}

// Truth and length.

/// The truth of `v` when no `__bool__` or `__len__` in Python decides it.
pub fn fastTruth(vm: *const Vm, v: Value) ?bool {
    if (v == .true) return true;
    if (v == .false or v == .none) return false;
    if (v.isSmall()) return v.asSmall() != 0;
    if (v.isFloat()) return v.asFloat() != 0;
    if (!v.isRef()) return true;
    const off = v.asRef();
    const cls = object.classOf(vm, v);
    if (!object.isBuiltinClass(vm, cls)) return null;
    return switch (vm.heap.kind(off)) {
        .str => vm.heap.str(off).len != 0,
        .bytes => vm.heap.raw(off).len != 0,
        .bigint => true,
        .tuple => object.tupleLen(vm, off) != 0,
        .list => coll.listLen(vm, off) != 0,
        .dict => coll.dictLen(vm, off) != 0,
        .set, .frozenset => coll.setLen(vm, off) != 0,
        .bytearray => seq.bytesOf(vm, v).len != 0,
        .complex => vm.heap.field(off, 0).asFloat() != 0 or vm.heap.field(off, 1).asFloat() != 0,
        .range => vm.heap.field(off, 3).* != Value.small(0).?,
        .view => coll.dictLen(vm, vm.heap.field(off, 0).asRef()) != 0,
        else => true,
    };
}

/// The length of a builtin container, or null.
pub fn len(vm: *Vm, v: Value) ?u64 {
    if (!v.isRef()) return null;
    const off = v.asRef();
    if (!object.isBuiltinClass(vm, object.classOf(vm, v))) return null;
    return switch (vm.heap.kind(off)) {
        .str => vm.heap.str(off).chars,
        .bytes => vm.heap.raw(off).len,
        .tuple => object.tupleLen(vm, off),
        .list => coll.listLen(vm, off),
        .dict => coll.dictLen(vm, off),
        .set, .frozenset => coll.setLen(vm, off),
        .bytearray => seq.bytesOf(vm, v).len,
        .view => coll.dictLen(vm, vm.heap.field(off, 0).asRef()),
        .range => if (num.toI64(vm, vm.heap.field(off, 3).*)) |n| @intCast(n) else null,
        else => null,
    };
}

/// `get_len` for `match`: the length on top, as a new value pushed above it.
pub fn lenValue(vm: *Vm, v: Value) Err!Outcome {
    if (len(vm, v)) |n| return .{ .value = try num.fromU64(vm, n) };
    return vm.preludeCall("len", &.{v});
}

// Subscripts.

/// Whether `k` is a slice with a bound that converts through `__index__`, which a builtin
/// sequence's native subscript cannot call, so the prelude converts the slice first.
fn indexSlice(vm: *Vm, k: Value) bool {
    if (!k.isRef() or vm.heap.kind(k.asRef()) != .slice) return false;
    for (vm.heap.values(k.asRef())[0..3]) |b| {
        if (b == .none or b.isSmall() or b.isBool() or num.isInt(vm, b)) continue;
        return true;
    }
    return false;
}

pub fn getItem(vm: *Vm, o: Value, k: Value) Err!Outcome {
    try vm.charge(1);
    if (isBuiltin(vm, o) and indexSlice(vm, k)) return vm.preludeCall("_slice_getitem", &.{ o, k });
    if (isBuiltin(vm, o)) if (try seq.nativeGetItem(vm, o, k)) |r| return .{ .value = r };
    if (!isBuiltin(vm, o) and !object.isClass(vm, o)) {
        if (try callSpecial(vm, o, .__getitem__, &.{k})) |outcome| return outcome;
    }
    return vm.preludeCall("_getitem", &.{ o, k });
}

pub fn setItem(vm: *Vm, o: Value, k: Value, v: Value) Err!Outcome {
    try vm.charge(1);
    if (isBuiltin(vm, o) and indexSlice(vm, k)) return discard(try vm.preludeCall("_slice_setitem", &.{ o, k, v }));
    if (isBuiltin(vm, o)) if (try seq.nativeSetItem(vm, o, k, v)) return .none;
    if (!isBuiltin(vm, o)) {
        if (try callSpecial(vm, o, .__setitem__, &.{ k, v })) |outcome| return discard(outcome);
    }
    return discard(try vm.preludeCall("_setitem", &.{ o, k, v }));
}

pub fn delItem(vm: *Vm, o: Value, k: Value) Err!Outcome {
    try vm.charge(1);
    if (isBuiltin(vm, o) and indexSlice(vm, k)) return discard(try vm.preludeCall("_slice_delitem", &.{ o, k }));
    if (isBuiltin(vm, o)) if (try seq.nativeDelItem(vm, o, k)) return .none;
    if (!isBuiltin(vm, o)) {
        if (try callSpecial(vm, o, .__delitem__, &.{k})) |outcome| return discard(outcome);
    }
    return discard(try vm.preludeCall("_delitem", &.{ o, k }));
}

fn discard(outcome: Outcome) Outcome {
    return switch (outcome) {
        .value => .none,
        else => outcome,
    };
}

pub fn contains(vm: *Vm, container: Value, item: Value) Err!Outcome {
    try vm.charge(1);
    if (isBuiltin(vm, container)) if (try seq.nativeContains(vm, container, item)) |r| return .{ .value = .boolean(r) };
    return vm.preludeCall("_contains", &.{ container, item });
}

// Iteration.

/// Iterator fields: the source, the position, and for a range its step and stop.
pub const I = struct {
    pub const source = 0;
    pub const index = 1;
    pub const stop = 2;
    pub const step = 3;
    pub const count = 4;
};

fn newIterator(vm: *Vm, cls: vm_mod.Cls, source: Value, index: Value) Err!Value {
    const it = try vm.heap.allocValues(.iterator, vm.class(cls), I.count, .none);
    vm.heap.field(it, I.source).* = source;
    vm.heap.field(it, I.index).* = index;
    return .ref(it);
}

/// A native iterator for a builtin iterable, or null.
pub fn nativeIter(vm: *Vm, v: Value) Err!?Value {
    if (!v.isRef()) return null;
    if (!object.isBuiltinClass(vm, object.classOf(vm, v))) return null;
    return nativeIterOf(vm, v);
}

/// The native iterator over a builtin container's items, whatever its class. The base
/// `__iter__` of a subclass instance uses it.
pub fn nativeIterOf(vm: *Vm, v: Value) Err!?Value {
    if (!v.isRef()) return null;
    const off = v.asRef();
    const zero = Value.small(0).?;
    return switch (vm.heap.kind(off)) {
        .list => try newIterator(vm, .list_iterator, v, zero),
        .tuple => try newIterator(vm, .tuple_iterator, v, zero),
        .str => try newIterator(vm, .str_iterator, v, zero),
        .bytes, .bytearray => try newIterator(vm, .bytes_iterator, v, zero),
        .dict => try newIterator(vm, .dict_keyiterator, v, zero),
        .set, .frozenset => blk: {
            const it = try newIterator(vm, .set_iterator, v, zero);
            vm.heap.field(it.asRef(), I.stop).* = Value.small(coll.setLen(vm, off)).?;
            break :blk it;
        },
        .view => blk: {
            const which = vm.heap.field(off, 1).asSmall();
            const cls: vm_mod.Cls = switch (which) {
                0 => .dict_keyiterator,
                1 => .dict_valueiterator,
                else => .dict_itemiterator,
            };
            break :blk try newIterator(vm, cls, vm.heap.field(off, 0).*, zero);
        },
        .range => blk: {
            const r = vm.heap.values(off);
            const start = num.toI64(vm, r[0]) orelse break :blk null;
            const stop = num.toI64(vm, r[1]) orelse break :blk null;
            const step = num.toI64(vm, r[2]) orelse break :blk null;
            if (Value.small(start) == null or Value.small(stop) == null or Value.small(step) == null) break :blk null;
            const it = try newIterator(vm, .range_iterator, .none, Value.small(start).?);
            vm.heap.field(it.asRef(), I.stop).* = Value.small(stop).?;
            vm.heap.field(it.asRef(), I.step).* = Value.small(step).?;
            break :blk it;
        },
        .iterator, .generator => v,
        else => null,
    };
}

pub fn iter(vm: *Vm, v: Value) Err!Outcome {
    if (try nativeIter(vm, v)) |it| return .{ .value = it };
    return vm.preludeCall("iter", &.{v});
}

/// The next item of an iterator: a value, `.empty` when it is exhausted, or a frame.
pub fn next(vm: *Vm, it: Value) Err!Outcome {
    try vm.charge(1);
    if (!it.isRef()) return vm.preludeCall("_next", &.{it});
    const off = it.asRef();
    switch (vm.heap.kind(off)) {
        .iterator => {
            if (try nativeNext(vm, off)) |v| return .{ .value = v };
            if (object.classOf(vm, it) == vm.class(.enumerate)) {
                return vm.preludeCall("_enumerate_next", &.{ it, vm.heap.field(off, I.source).* });
            }
        },
        .generator => {
            if (object.classOf(vm, it) != vm.class(.generator)) return vm.preludeCall("_next", &.{it});
            const frame = try call_mod.resumeGen(vm, off, .none) orelse return .{ .value = .empty };
            return .{ .frame = frame };
        },
        else => {},
    }
    // A Python `__next__` runs in its own frame, so a StopIteration it raises ends a `for`
    // loop as `_next` would. A native one would raise in the loop's frame instead.
    if (!isBuiltin(vm, it)) {
        const f = try object.lookupClass(vm, object.classOf(vm, it), vm.name(.__next__));
        if (f) |m| if (m.isRef() and vm.heap.kind(m.asRef()) == .function) {
            return call_mod.prepare(vm, m, it, &.{}, .none);
        };
        if (f) |m| if (isNativeMethod(vm, m)) return nativeMethodNext(vm, m, it);
    }
    return vm.preludeCall("_next", &.{it});
}

/// Whether `m` is an unbound native method, as a library class takes one from `_native`.
fn isNativeMethod(vm: *Vm, m: Value) bool {
    if (!m.isRef()) return false;
    if (vm.heap.kind(m.asRef()) != .native) return false;
    if (vm.heap.field(m.asRef(), 1).* != .empty) return false;
    return object.classOf(vm, m) == vm.class(.method_descriptor);
}

/// Runs the native `__next__` method `m` of the instance `it` in the loop's frame. A
/// StopIteration it raises ends the loop, as CPython's `tp_iternext` ends one, so the loop
/// reads it as the end and clears it. A native that needs Python returns its tail call.
fn nativeMethodNext(vm: *Vm, m: Value, it: Value) Err!Outcome {
    assert(isNativeMethod(vm, m));
    assert(it.isRef());
    return call_mod.prepare(vm, m, it, &.{}, .none) catch |err| {
        if (err == error.Raise and object.isInstance(vm, vm.roots.exc, vm.class(.StopIteration))) {
            vm.roots.exc = .none;
            return .{ .value = .empty };
        }
        return err;
    };
}

/// Advances a native iterator. Returns `.empty` at its end, or null for an iterator whose
/// class is not native or an enumerate whose step needs Python (`enumerateStep`).
pub fn nativeNext(vm: *Vm, off: u32) Err!?Value {
    if (object.classOf(vm, .ref(off)) == vm.class(.enumerate)) return enumerateStep(vm, off);
    return builtinNext(vm, off);
}

/// The next pair of the enumerate `off`, as CPython's `enum_next` builds it: the count is
/// read after the iterator returns its item. Returns `.empty` at the end, or null when the
/// iterator is not a native one other than an enumerate, or the count leaves the small
/// ints, and `_enumerate_next` then takes the step in Python. The pair's tuple exists
/// before the iterator advances, so a failed allocation leaves both unchanged.
pub fn enumerateStep(vm: *Vm, off: u32) Err!?Value {
    assert(vm.heap.kind(off) == .iterator);
    const src = vm.heap.field(off, I.source).*;
    const n = vm.heap.field(off, I.index).*;
    if (!n.isSmall()) return null;
    const after = Value.small(n.asSmall() + 1) orelse return null;
    if (!src.isRef() or vm.heap.kind(src.asRef()) != .iterator) return null;
    if (object.classOf(vm, src) == vm.class(.enumerate)) return null;
    const pair = try vm.heap.allocValues(.tuple, vm.class(.tuple), 2, .none);
    const v = try builtinNext(vm, src.asRef()) orelse return null;
    if (v == .empty) return .empty;
    vm.heap.values(pair)[0] = n;
    vm.heap.values(pair)[1] = v;
    vm.heap.field(off, I.index).* = after;
    assert(object.tupleLen(vm, pair) == 2);
    return .ref(pair);
}

/// Advances an iterator of a builtin container or a range, or returns null for another
/// class.
fn builtinNext(vm: *Vm, off: u32) Err!?Value {
    const cls = object.classOf(vm, .ref(off));
    const f = vm.heap.values(off);
    const src = f[I.source];
    if (cls == vm.class(.range_iterator)) {
        const cur = f[I.index].asSmall();
        const stop = f[I.stop].asSmall();
        const step = f[I.step].asSmall();
        if ((step > 0 and cur >= stop) or (step < 0 and cur <= stop)) return .empty;
        const nxt = cur + step;
        f[I.index] = Value.small(nxt) orelse Value.small(stop).?;
        return Value.small(cur).?;
    }
    if (src == .none) return .empty;
    if (cls == vm.class(.list_reverseiterator)) {
        const items = coll.listItems(vm, src.asRef());
        const ri: i64 = f[I.index].asSmall();
        if (ri < 0 or ri >= items.len) {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        }
        vm.heap.field(off, I.index).* = Value.small(ri - 1).?;
        return items[@intCast(ri)];
    }
    const i: u32 = @intCast(f[I.index].asSmall());
    if (cls == vm.class(.list_iterator) or cls == vm.class(.tuple_iterator)) {
        const items = (try coll.fastItems(vm, src)).?;
        if (i >= items.len) {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        }
        vm.heap.field(off, I.index).* = Value.small(i + 1).?;
        return items[i];
    }
    if (cls == vm.class(.str_iterator)) {
        const bytes = text.slice(vm, src);
        if (i >= bytes.len) {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        }
        const n = text.cpLen(bytes[i]);
        const s = try text.newStrFromHeap(vm, src, i, i + n);
        vm.heap.field(off, I.index).* = Value.small(i + n).?;
        return s;
    }
    if (cls == vm.class(.bytes_iterator)) {
        const bytes = seq.bytesOf(vm, src);
        if (i >= bytes.len) {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        }
        vm.heap.field(off, I.index).* = Value.small(i + 1).?;
        return Value.small(bytes[i]).?;
    }
    if (cls == vm.class(.set_iterator)) {
        const want = vm.heap.field(off, I.stop).asSmall();
        if (coll.setLen(vm, src.asRef()) != want) {
            vm.heap.field(off, I.source).* = .none;
            return vm.raiseMsg(.RuntimeError, "Set changed size during iteration");
        }
        var si: coll.SetIter = .{ .s = src.asRef(), .i = i };
        const e = si.next(vm) orelse {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        };
        vm.heap.field(off, I.index).* = Value.small(si.i).?;
        return e.key;
    }
    if (cls == vm.class(.dict_keyiterator) or cls == vm.class(.dict_valueiterator) or cls == vm.class(.dict_itemiterator)) {
        const d = src.asRef();
        const want = vm.heap.field(off, I.stop).*;
        if (want == .none) {
            vm.heap.field(off, I.stop).* = Value.small(coll.dictLen(vm, d)).?;
        } else if (want.asSmall() != coll.dictLen(vm, d)) {
            vm.heap.field(off, I.source).* = .none;
            return vm.raiseMsg(.RuntimeError, "dictionary changed size during iteration");
        }
        const found = coll.dictEntryAt(vm, d, i) orelse {
            vm.heap.field(off, I.source).* = .none;
            return .empty;
        };
        const e = found[0];
        const result: Value = if (cls == vm.class(.dict_keyiterator))
            e.key
        else if (cls == vm.class(.dict_valueiterator))
            e.value
        else
            try object.newTuple(vm, &.{ e.key, e.value });
        vm.heap.field(off, I.index).* = Value.small(found[1]).?;
        return result;
    }
    return null;
}

pub fn yieldFromIter(vm: *Vm, v: Value) Err!Outcome {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .generator) return .{ .value = v };
    return iter(vm, v);
}

pub fn awaitable(vm: *Vm, v: Value) Err!Outcome {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .generator and object.classOf(vm, v) == vm.class(.coroutine)) return .{ .value = v };
    return vm.preludeCall("_awaitable", &.{v});
}

pub fn aiter(vm: *Vm, v: Value) Err!Outcome {
    return vm.preludeCall("aiter", &.{v});
}

/// `get_anext`: push the awaitable for the next item above the async iterator.
pub fn anext(vm: *Vm, v: Value) Err!Outcome {
    return vm.preludeCall("_anext_awaitable", &.{v});
}

// Text of values without Python.

/// `str(v)` when no `__str__` or `__repr__` in Python is involved, else null.
pub fn nativeStr(vm: *Vm, v: Value) Err!?Value {
    if (text.isExactStr(vm, v)) return v;
    if (v.isSmall() or v.isBool() or (kindOf(vm, v) == .bigint)) return try num.intStr(vm, v);
    if (v.isFloat()) return try num.floatRepr(vm, v.asFloat());
    if (v == .none) return try text.intern(vm, "None");
    if (kindOf(vm, v) == .exception) return null;
    if (kindOf(vm, v) == .str or kindOf(vm, v) == .bytes or kindOf(vm, v) == .boxed) return null;
    return nativeRepr(vm, v);
}

/// `repr(v)` for values whose repr needs no Python, else null.
pub fn nativeRepr(vm: *Vm, v: Value) Err!?Value {
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (!try writeRepr(vm, &b, v, 0)) return null;
    return try b.toStr();
}

/// Writes `repr(v)` into `b`, or returns false when some part needs Python.
pub fn writeRepr(vm: *Vm, b: *text.Buf, v: Value, depth: u32) Err!bool {
    if (depth > 200) return false;
    if (v.isSmall() or v.isBool() or kindOf(vm, v) == .bigint) {
        if (v.isBool()) {
            try b.add(if (v == .true) "True" else "False");
            return true;
        }
        if (num.isNegative(vm, v)) try b.byte('-');
        try num.writeDecimal(vm, b, v);
        return true;
    }
    if (v.isFloat()) {
        try num.writeFloatRepr(b, v.asFloat());
        return true;
    }
    switch (v) {
        .none => {
            try b.add("None");
            return true;
        },
        .ellipsis => {
            try b.add("Ellipsis");
            return true;
        },
        .not_implemented => {
            try b.add("NotImplemented");
            return true;
        },
        else => {},
    }
    if (!v.isRef()) return false;
    const off = v.asRef();
    const cls = object.classOf(vm, v);
    if (!object.isBuiltinClass(vm, cls)) return false;
    switch (vm.heap.kind(off)) {
        .str => try text.writeRepr(b, vm.heap.text(off), false),
        .bytes => try seq.writeBytesRepr(b, vm.heap.data(off)),
        .complex => try writeComplexRepr(b, vm.heap.field(off, 0).asFloat(), vm.heap.field(off, 1).asFloat()),
        .list, .tuple => {
            const is_list = vm.heap.kind(off) == .list;
            for (vm.repr_stack[0..vm.repr_depth]) |o| if (o == off) {
                try b.add(if (is_list) "[...]" else "(...)");
                return true;
            };
            if (vm.repr_depth == vm.repr_stack.len) return false;
            vm.repr_stack[vm.repr_depth] = off;
            vm.repr_depth += 1;
            defer vm.repr_depth -= 1;
            const mark = b.list.items.len;
            try b.byte(if (is_list) '[' else '(');
            const n = (try coll.fastItems(vm, v)).?.len;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i > 0) try b.add(", ");
                const items = (try coll.fastItems(vm, v)).?;
                if (i >= items.len) break;
                if (!try writeRepr(vm, b, items[i], depth + 1)) {
                    b.list.shrinkRetainingCapacity(mark);
                    return false;
                }
            }
            if (!is_list and n == 1) try b.byte(',');
            try b.byte(if (is_list) ']' else ')');
        },
        .dict => {
            for (vm.repr_stack[0..vm.repr_depth]) |o| if (o == off) {
                try b.add("{...}");
                return true;
            };
            if (vm.repr_depth == vm.repr_stack.len) return false;
            vm.repr_stack[vm.repr_depth] = off;
            vm.repr_depth += 1;
            defer vm.repr_depth -= 1;
            const mark = b.list.items.len;
            try b.byte('{');
            var it = coll.DictIter.init(vm, off);
            var first = true;
            while (it.next(vm)) |e| {
                if (!first) try b.add(", ");
                first = false;
                if (!try writeRepr(vm, b, e.key, depth + 1) or !blk: {
                    try b.add(": ");
                    break :blk try writeRepr(vm, b, e.value, depth + 1);
                }) {
                    b.list.shrinkRetainingCapacity(mark);
                    return false;
                }
            }
            try b.byte('}');
        },
        .set, .frozenset => {
            const frozen = vm.heap.kind(off) == .frozenset;
            const mark = b.list.items.len;
            if (coll.setLen(vm, off) == 0) {
                try b.add(if (frozen) "frozenset()" else "set()");
                return true;
            }
            if (frozen) try b.add("frozenset(");
            try b.byte('{');
            var it: coll.SetIter = .{ .s = off };
            var first = true;
            while (it.next(vm)) |e| {
                if (!first) try b.add(", ");
                first = false;
                if (!try writeRepr(vm, b, e.key, depth + 1)) {
                    b.list.shrinkRetainingCapacity(mark);
                    return false;
                }
            }
            try b.byte('}');
            if (frozen) try b.byte(')');
        },
        .range => {
            const r = vm.heap.values(off);
            try b.add("range(");
            if (!try writeRepr(vm, b, r[0], depth + 1)) return false;
            try b.add(", ");
            if (!try writeRepr(vm, b, r[1], depth + 1)) return false;
            if (r[2] != Value.small(1).?) {
                try b.add(", ");
                if (!try writeRepr(vm, b, r[2], depth + 1)) return false;
            }
            try b.byte(')');
        },
        .class => {
            const mod = vm.heap.field(off, K.module).*;
            const qual = vm.heap.field(off, K.qualname).*;
            try b.add("<class '");
            if (text.isStr(vm, mod) and !std.mem.eql(u8, text.slice(vm, mod), "builtins")) {
                try b.add(text.slice(vm, mod));
                try b.byte('.');
            }
            try b.add(text.slice(vm, qual));
            try b.add("'>");
        },
        else => return false,
    }
    return true;
}

pub fn writeComplexRepr(b: *text.Buf, re: f64, im: f64) Err!void {
    if (re == 0 and !std.math.signbit(re)) {
        try writeComplexPart(b, im, false);
        try b.byte('j');
        return;
    }
    try b.byte('(');
    try writeComplexPart(b, re, false);
    try writeComplexPart(b, im, true);
    try b.add("j)");
}

fn writeComplexPart(b: *text.Buf, x: f64, sign: bool) Err!void {
    if (sign and (!std.math.signbit(x) or std.math.isNan(x))) try b.byte('+');
    if (std.math.isNan(x)) return b.add("nan");
    if (std.math.isInf(x)) return b.add(if (x < 0) "-inf" else "inf");
    var tmp = text.Buf.init(b.vm);
    defer tmp.deinit();
    try num.writeFloatRepr(&tmp, x);
    const s = tmp.items();
    // A complex part drops the ".0" that float repr adds.
    if (std.mem.endsWith(u8, s, ".0")) return b.add(s[0 .. s.len - 2]);
    try b.add(s);
}
