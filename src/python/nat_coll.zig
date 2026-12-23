//! Natives of `list`, `tuple`, `dict`, `set`, `frozenset`, `range`, `slice`, the dict views
//! and the builtin iterators. Each takes the native path for builtin arguments and hands
//! iterables and user objects to the prelude.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const nat_num = @import("nat_num.zig");
const nat_core = @import("nat_core.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const seq = @import("seq.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Cls = vm_mod.Cls;

fn m(comptime cls: Cls, comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = cls }, .name = name, .func = f };
}

fn containerDunders(comptime cls: Cls) []const Entry {
    return &[_]Entry{
        m(cls, "__len__", lenDunder),
        m(cls, "__getitem__", getitemDunder),
        m(cls, "__contains__", containsDunder),
        m(cls, "__iter__", iterDunder),
        m(cls, "__repr__", reprDunder),
        m(cls, "__lt__", nat_num.cmpDunder(.lt)),
        m(cls, "__le__", nat_num.cmpDunder(.le)),
        m(cls, "__eq__", nat_num.cmpDunder(.eq)),
        m(cls, "__ne__", nat_num.cmpDunder(.ne)),
        m(cls, "__gt__", nat_num.cmpDunder(.gt)),
        m(cls, "__ge__", nat_num.cmpDunder(.ge)),
    };
}

fn iteratorDunders(comptime cls: Cls) []const Entry {
    return &[_]Entry{
        m(cls, "__iter__", iterSelf),
        m(cls, "__next__", iterNext),
        m(cls, "__length_hint__", iterLengthHint),
    };
}

pub const entries = [_]Entry{
    .{ .owner = .{ .class = .list }, .name = "__new__", .func = listNew, .kind = .static, .min = 1 },
    m(.list, "__init__", listInit),
    m(.list, "__setitem__", setitemDunder),
    m(.list, "__delitem__", delitemDunder),
    m(.list, "__add__", nat_num.binDunder(.add, false)),
    m(.list, "__mul__", nat_num.binDunder(.mul, false)),
    m(.list, "__rmul__", nat_num.binDunder(.mul, true)),
    m(.list, "__iadd__", listIadd),
    natives.atLeast(m(.list, "__imul__", listImul), 2),
    m(.list, "__reversed__", listReversed),
    m(.list, "append", listAppend),
    m(.list, "extend", listExtend),
    m(.list, "insert", listInsert),
    m(.list, "pop", listPop),
    m(.list, "remove", listRemove),
    m(.list, "index", seqIndex),
    m(.list, "count", seqCount),
    m(.list, "reverse", listReverse),
    m(.list, "copy", listCopy),
    m(.list, "clear", listClear),
    m(.list, "sort", listSort),
    .{ .owner = .{ .class = .tuple }, .name = "__new__", .func = tupleNew, .kind = .static, .min = 1 },
    m(.tuple, "__hash__", hashDunder),
    m(.tuple, "__add__", nat_num.binDunder(.add, false)),
    m(.tuple, "__mul__", nat_num.binDunder(.mul, false)),
    m(.tuple, "__rmul__", nat_num.binDunder(.mul, true)),
    m(.tuple, "__getnewargs__", tupleGetnewargs),
    m(.tuple, "index", seqIndex),
    m(.tuple, "count", seqCount),
    .{ .owner = .{ .class = .dict }, .name = "__new__", .func = dictNew, .kind = .static, .min = 1 },
    m(.dict, "__init__", dictInit),
    m(.dict, "__getitem__", dictGetitem),
    m(.dict, "__setitem__", setitemDunder),
    m(.dict, "__delitem__", delitemDunder),
    m(.dict, "__or__", nat_num.binDunder(.@"or", false)),
    natives.atLeast(m(.dict, "__ior__", dictIor), 2),
    m(.dict, "get", dictGetMethod),
    m(.dict, "setdefault", dictSetdefault),
    m(.dict, "pop", dictPop),
    m(.dict, "popitem", dictPopitem),
    m(.dict, "keys", dictKeys),
    m(.dict, "values", dictValues),
    m(.dict, "items", dictItems),
    m(.dict, "update", dictUpdate),
    m(.dict, "copy", dictCopy),
    m(.dict, "clear", dictClear),
    .{ .owner = .{ .class = .set }, .name = "__new__", .func = setNew, .kind = .static, .min = 1 },
    m(.set, "__init__", setInit),
    m(.set, "add", setAdd),
    m(.set, "discard", setDiscard),
    m(.set, "remove", setRemove),
    m(.set, "pop", setPop),
    m(.set, "clear", setClear),
    m(.set, "copy", setCopy),
    natives.atLeast(m(.set, "isdisjoint", setIsdisjoint), 2),
    m(.set, "__or__", nat_num.binDunder(.@"or", false)),
    m(.set, "__and__", nat_num.binDunder(.@"and", false)),
    m(.set, "__sub__", nat_num.binDunder(.sub, false)),
    m(.set, "__xor__", nat_num.binDunder(.xor, false)),
    m(.set, "__ior__", setIop(.@"or")),
    m(.set, "__iand__", setIop(.@"and")),
    m(.set, "__isub__", setIop(.sub)),
    m(.set, "__ixor__", setIop(.xor)),
    .{ .owner = .{ .class = .frozenset }, .name = "__new__", .func = frozensetNew, .kind = .static, .min = 1 },
    m(.frozenset, "__hash__", hashDunder),
    m(.frozenset, "copy", setCopy),
    natives.atLeast(m(.frozenset, "isdisjoint", setIsdisjoint), 2),
    m(.frozenset, "__or__", nat_num.binDunder(.@"or", false)),
    m(.frozenset, "__and__", nat_num.binDunder(.@"and", false)),
    m(.frozenset, "__sub__", nat_num.binDunder(.sub, false)),
    m(.frozenset, "__xor__", nat_num.binDunder(.xor, false)),
    .{ .owner = .{ .class = .range }, .name = "__new__", .func = rangeNew, .kind = .static, .min = 1 },
    m(.range, "__hash__", hashDunder),
    m(.range, "__bool__", boolDunder),
    .{ .owner = .{ .class = .range }, .name = "start", .func = rangeStart, .kind = .property },
    .{ .owner = .{ .class = .range }, .name = "stop", .func = rangeStop, .kind = .property },
    .{ .owner = .{ .class = .range }, .name = "step", .func = rangeStep, .kind = .property },
    .{ .owner = .{ .class = .slice }, .name = "__new__", .func = sliceNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .slice }, .name = "start", .func = sliceStart, .kind = .property },
    .{ .owner = .{ .class = .slice }, .name = "stop", .func = sliceStop, .kind = .property },
    .{ .owner = .{ .class = .slice }, .name = "step", .func = sliceStep, .kind = .property },
    m(.slice, "indices", sliceIndicesMethod),
    m(.slice, "__eq__", nat_num.cmpDunder(.eq)),
    m(.slice, "__hash__", hashDunder),
    m(.dict_keys, "__len__", lenDunder),
    m(.dict_keys, "__iter__", iterDunder),
    m(.dict_keys, "__contains__", containsDunder),
    m(.dict_values, "__len__", lenDunder),
    m(.dict_values, "__iter__", iterDunder),
    m(.dict_items, "__len__", lenDunder),
    m(.dict_items, "__iter__", iterDunder),
    .{ .owner = .native, .name = "sort", .func = sortNative, .kind = .function },
    .{ .owner = .native, .name = "count_elements", .func = countElements, .kind = .function },
    .{ .owner = .native, .name = "dict_view", .func = dictViewNative, .kind = .function },
    .{ .owner = .native, .name = "list_set_items", .func = listSetItems, .kind = .function },
    .{ .owner = .native, .name = "set_add_hashed", .func = setAddHashedNative, .kind = .function },
    .{ .owner = .native, .name = "set_merge", .func = setMergeNative, .kind = .function },
    .{ .owner = .native, .name = "set_op", .func = setOpNative, .kind = .function },
    .{ .owner = .native, .name = "dict_set_hashed", .func = dictSetHashedNative, .kind = .function },
    .{ .owner = .native, .name = "iter_state", .func = iterState, .kind = .function },
    .{ .owner = .native, .name = "iter_set_index", .func = iterSetIndex, .kind = .function },
} ++ containerDunders(.list) ++ containerDunders(.tuple) ++ containerDunders(.dict) ++
    containerDunders(.set) ++ containerDunders(.frozenset) ++ containerDunders(.range) ++
    iteratorDunders(.list_iterator) ++ iteratorDunders(.tuple_iterator) ++ iteratorDunders(.str_iterator) ++
    iteratorDunders(.bytes_iterator) ++ iteratorDunders(.range_iterator) ++ iteratorDunders(.dict_keyiterator) ++
    iteratorDunders(.dict_valueiterator) ++ iteratorDunders(.dict_itemiterator) ++ iteratorDunders(.set_iterator) ++
    iteratorDunders(.list_reverseiterator) ++ [_]Entry{
    .{
        .owner = .{ .class = .enumerate },
        .name = "__new__",
        .func = enumerateNew,
        .kind = .static,
        .min = 1,
    },
    m(.enumerate, "__iter__", iterSelf),
    m(.enumerate, "__next__", enumerateNext),
    m(.enumerate, "__reduce__", enumerateReduce),
    .{ .owner = .native, .name = "enumerate_make", .func = enumerateMake, .kind = .function },
    .{ .owner = .native, .name = "enumerate_take", .func = enumerateTake, .kind = .function },
};

fn unbox(vm: *const Vm, v: Value) Value {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .boxed) return vm.heap.field(v.asRef(), 0).*;
    return v;
}

// Generic container dunders over the native operators.

fn lenDunder(vm: *Vm, a: Args) Err!Value {
    const v = a.at(0);
    if (v.isRef()) {
        const off = v.asRef();
        const n: ?u64 = switch (vm.heap.kind(off)) {
            .list => coll.listLen(vm, off),
            .tuple => object.tupleLen(vm, off),
            .dict => coll.dictLen(vm, off),
            .set, .frozenset => coll.setLen(vm, off),
            .view => coll.dictLen(vm, vm.heap.field(off, 0).asRef()),
            else => ops.len(vm, v),
        };
        if (n) |c| return num.fromU64(vm, c);
    }
    return vm.raiseMsg(.OverflowError, "Python int too large to convert to C ssize_t");
}

/// The container as its builtin base would see it: subclass instances share the cell.
fn base(vm: *Vm, v: Value) Value {
    return unbox(vm, v);
}

fn getitemDunder(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__getitem__", 1, 1);
    // A dict's miss goes through `__missing__`, which only `dictGetitem` knows.
    const b = base(vm, a.at(0));
    if (b.isRef() and vm.heap.kind(b.asRef()) == .dict) return dictGetitem(vm, a);
    return try seq.nativeGetItem(vm, b, a.at(1)) orelse vm.preludeTail("_index_getitem", &.{ a.at(0), a.at(1) });
}

fn setitemDunder(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__setitem__", 2, 2);
    if (try seq.nativeSetItem(vm, base(vm, a.at(0)), a.at(1), a.at(2))) return .none;
    return vm.preludeTail("_index_setitem", &.{ a.at(0), a.at(1), a.at(2) });
}

fn delitemDunder(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__delitem__", 1, 1);
    if (try seq.nativeDelItem(vm, base(vm, a.at(0)), a.at(1))) return .none;
    return vm.preludeTail("_index_delitem", &.{ a.at(0), a.at(1) });
}

fn containsDunder(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__contains__", 1, 1);
    const b = base(vm, a.at(0));
    if (try seq.nativeContains(vm, b, a.at(1))) |r| return .boolean(r);
    // A keys view looks the key up in its dict, by its hash.
    const keys = b.isRef() and vm.heap.kind(b.asRef()) == .view and vm.heap.field(b.asRef(), 1).asSmall() == 0;
    const target = if (keys) vm.heap.field(b.asRef(), 0).* else a.at(0);
    return vm.preludeTail("_contains_slow", &.{ target, a.at(1) });
}

fn iterDunder(vm: *Vm, a: Args) Err!Value {
    const v = base(vm, a.at(0));
    if (try ops.nativeIterOf(vm, v)) |it| return it;
    return vm.preludeTail("_range_iter", &.{v});
}

fn reprDunder(vm: *Vm, a: Args) Err!Value {
    const v = a.at(0);
    if (ops.isBuiltin(vm, v)) if (try ops.nativeRepr(vm, v)) |r| return r;
    return vm.preludeTail("_repr_container", &.{v});
}

fn hashDunder(vm: *Vm, a: Args) Err!Value {
    if (try ops.hashOf(vm, base(vm, a.at(0)))) |h| return num.fromI64(vm, h);
    return vm.preludeTail("_hash_tuple", &.{a.at(0)});
}

fn boolDunder(vm: *Vm, a: Args) Err!Value {
    return .boolean(ops.fastTruth(vm, a.at(0)) orelse true);
}

fn iterSelf(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    return a.at(0);
}

fn iterNext(vm: *Vm, a: Args) Err!Value {
    const it = a.at(0);
    if (!(it.isRef() and vm.heap.kind(it.asRef()) == .iterator)) return vm.typeError("descriptor '__next__' requires an iterator", .{});
    const v = try ops.nativeNext(vm, it.asRef()) orelse return vm.raiseWith(.StopIteration, &.{});
    if (v == .empty) return vm.raiseWith(.StopIteration, &.{});
    return v;
}

/// The cell of a list, tuple, str or bytes iterator, whose index counts items from the
/// start, or a TypeError for any other value.
fn seqIterator(vm: *Vm, v: Value) Err!u32 {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .iterator) {
        const cls = object.classOf(vm, v);
        inline for (.{ .list_iterator, .tuple_iterator, .str_iterator, .bytes_iterator }) |c| {
            if (cls == vm.class(c)) return v.asRef();
        }
    }
    return vm.typeError("expected a sequence iterator", .{});
}

/// `_native.iter_state(it)`: `(sequence, index)` for a sequence iterator that has not
/// ended, with the index counted in characters for a str, or None once it has ended. The
/// iterators' `__reduce__` builds CPython's `(iter, (sequence,), index)` from it.
fn iterState(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "iter_state", 1, 1);
    const it = try seqIterator(vm, a.at(0));
    const src = vm.heap.field(it, ops.I.source).*;
    if (src == .none) return .none;
    const i = vm.heap.field(it, ops.I.index).*;
    assert(i.isSmall());
    const n: usize = @intCast(i.asSmall());
    const index: usize = if (object.classOf(vm, a.at(0)) != vm.class(.str_iterator)) n else blk: {
        const bytes = text.slice(vm, src);
        try vm.charge(@min(n, bytes.len) / 16 + 1);
        break :blk text.countChars(bytes[0..@min(n, bytes.len)]);
    };
    return object.newTuple(vm, &.{ src, Value.small(index).? });
}

/// `_native.iter_set_index(it, index)`: moves a sequence iterator that has not ended to
/// `index`, clamped to the sequence as CPython's `__setstate__` clamps it.
fn iterSetIndex(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "iter_set_index", 2, 2);
    const it = try seqIterator(vm, a.at(0));
    if (!num.isInt(vm, a.at(1))) return vm.typeError("an integer is required", .{});
    const src = vm.heap.field(it, ops.I.source).*;
    if (src == .none) return .none;
    const len: u64 = ops.len(vm, src) orelse return .none;
    const want = num.toI64(vm, a.at(1)) orelse std.math.maxInt(i64);
    // CPython ends a list or bytearray iterator at a negative index, and starts the others
    // at 0.
    const kind = vm.heap.kind(src.asRef());
    const ends = kind == .list or kind == .bytearray;
    const index: u64 = if (want >= 0) @min(len, @as(u64, @intCast(want))) else if (ends) len else 0;
    const at: u64 = if (object.classOf(vm, a.at(0)) != vm.class(.str_iterator)) index else blk: {
        const bytes = text.slice(vm, src);
        try vm.charge(bytes.len / 16 + 1);
        break :blk text.offsetIn(bytes, @intCast(index));
    };
    vm.heap.field(it, ops.I.index).* = Value.small(at).?;
    assert(at >= index);
    return .none;
}

// enumerate. The cell is an iterator whose source is the underlying iterator and whose
// index is the count, an int of any size. A subclass instance adds a dict cell.

/// The arguments of `enumerate(iterable, start=0)`, as CPython's `enum_vectorcall` reads
/// them, with its messages. A missing start is null.
const EnumerateArgs = struct { iterable: Value, start: ?Value };

fn keywordIs(vm: *Vm, a: Args, i: usize, name: []const u8) Err!void {
    assert(i < a.names.len);
    const k = text.slice(vm, a.names[i]);
    if (std.mem.eql(u8, k, name)) return;
    return vm.typeError("'{s}' is an invalid keyword argument for enumerate()", .{k});
}

fn enumerateArgs(vm: *Vm, a: Args) Err!EnumerateArgs {
    assert(a.count() >= 1);
    const npos = a.count() - 1;
    const nkw = a.names.len;
    if (npos + nkw == 2) {
        if (nkw == 2 and std.mem.eql(u8, text.slice(vm, a.names[0]), "start")) {
            try keywordIs(vm, a, 1, "iterable");
            return .{ .iterable = a.kw[1], .start = a.kw[0] };
        }
        if (nkw == 2) try keywordIs(vm, a, 0, "iterable");
        if (nkw >= 1) try keywordIs(vm, a, nkw - 1, "start");
        const iterable = if (npos >= 1) a.at(1) else a.kw[0];
        return .{ .iterable = iterable, .start = if (npos == 2) a.at(2) else a.kw[nkw - 1] };
    }
    if (npos + nkw == 1) {
        if (nkw == 1) try keywordIs(vm, a, 0, "iterable");
        return .{ .iterable = if (npos == 1) a.at(1) else a.kw[0], .start = null };
    }
    if (npos == 0) return vm.typeError("enumerate() missing required argument 'iterable'", .{});
    return vm.typeError("enumerate() takes at most 2 arguments ({d} given)", .{npos + nkw});
}

/// A new enumerate of class `cls` over the iterator `it`, counting from the int `start`.
fn newEnumerate(vm: *Vm, cls: u32, it: Value, start: Value) Err!Value {
    assert(num.isInt(vm, start));
    const extra = cls != vm.class(.enumerate);
    const size: u32 = if (extra) ops.I.count + 1 else ops.I.count;
    const e = try vm.heap.allocValues(.iterator, cls, size, .none);
    if (extra) vm.heap.header(e).flags |= heap_mod.has_dict;
    vm.heap.field(e, ops.I.source).* = it;
    vm.heap.field(e, ops.I.index).* = start;
    return .ref(e);
}

/// `enumerate.__new__(cls, iterable, start=0)`. A start that is not an exact int, or an
/// iterable without a native iterator, takes `_enumerate_new`, which converts the start
/// first and then calls `iter`, in CPython's order.
fn enumerateNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    const args = try enumerateArgs(vm, a);
    const s = args.start orelse Value.small(0).?;
    const start: ?Value = if (s.isSmall()) s else if (s.isBool())
        Value.small(@intFromBool(s == .true)).?
    else if (s.isRef() and vm.heap.kind(s.asRef()) == .bigint) s else null;
    const it = try ops.nativeIter(vm, args.iterable);
    if (start == null or it == null) {
        return vm.preludeTail("_enumerate_new", &.{ .ref(cls), args.iterable, s });
    }
    return newEnumerate(vm, cls, it.?, start.?);
}

/// `enumerate_make(cls, it, start)`: the enumerate `_enumerate_new` builds.
fn enumerateMake(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "enumerate_make", 3, 3);
    assert(object.isClass(vm, a.at(0)));
    return newEnumerate(vm, a.at(0).asRef(), a.at(1), a.at(2));
}

fn enumerateNext(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__next__", 0, 0);
    const e = a.at(0);
    const v = try ops.enumerateStep(vm, e.asRef()) orelse {
        return vm.preludeTail("_enumerate_next", &.{ e, vm.heap.field(e.asRef(), ops.I.source).* });
    };
    if (v == .empty) return vm.raiseWith(.StopIteration, &.{});
    return v;
}

/// `enumerate_take(e, item)`: the pair of the count and `item`, and the count's increment,
/// after `_enumerate_next` drew the item in Python. Both cells exist before the change.
fn enumerateTake(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "enumerate_take", 2, 2);
    const e = a.at(0).asRef();
    assert(vm.heap.kind(e) == .iterator);
    const n = vm.heap.field(e, ops.I.index).*;
    const after = try ops.nativeBinary(vm, .add, n, Value.small(1).?) orelse unreachable;
    const pair = try object.newTuple(vm, &.{ n, a.at(1) });
    vm.heap.field(e, ops.I.index).* = after;
    assert(num.isInt(vm, after));
    return pair;
}

fn enumerateReduce(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__reduce__", 0, 0);
    const e = a.at(0);
    const f = vm.heap.values(e.asRef());
    const state = try object.newTuple(vm, &.{ f[ops.I.source], f[ops.I.index] });
    return object.newTuple(vm, &.{ .ref(object.classOf(vm, e)), state });
}

fn iterLengthHint(vm: *Vm, a: Args) Err!Value {
    const it = a.at(0).asRef();
    const src = vm.heap.field(it, ops.I.source).*;
    if (src == .none) return Value.small(0).?;
    if (ops.len(vm, src)) |n| {
        const i = vm.heap.field(it, ops.I.index).*;
        if (i.isSmall()) return num.fromI64(vm, @max(0, @as(i64, @intCast(n)) - i.asSmall()));
    }
    return Value.small(0).?;
}

// list

fn listNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    return coll.newListCls(vm, cls, &.{}, cls != vm.class(.list));
}

fn listInit(vm: *Vm, a: Args) Err!Value {
    if (a.names.len > 0) return vm.typeError("list() takes no keyword arguments", .{});
    if (a.count() > 2) return vm.typeError("list expected at most 1 argument, got {d}", .{a.count() - 1});
    const l = a.at(0);
    coll.listSetLen(vm, l.asRef(), 0);
    if (a.count() == 1) return .none;
    const it = a.at(1);
    if (try coll.extendsNatively(vm, it)) {
        _ = try coll.listExtendValue(vm, l, it);
        return .none;
    }
    return vm.preludeTail("_list_extend", &.{ l, it });
}

fn listSelf(vm: *Vm, a: Args, name: []const u8) Err!u32 {
    const v = try natives.receiver(vm, a, .list, name);
    return v.asRef();
}

fn listAppend(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "append");
    try natives.methodArity(vm, a, "append", 1, 1);
    try coll.listAppend(vm, l, a.at(1));
    return .none;
}

fn listExtend(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "extend");
    try natives.methodArity(vm, a, "extend", 1, 1);
    const it = a.at(1);
    if (try coll.extendsNatively(vm, it)) {
        _ = try coll.listExtendValue(vm, .ref(l), it);
        return .none;
    }
    return vm.preludeTail("_list_extend", &.{ .ref(l), it });
}

fn listIadd(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "__iadd__");
    try natives.methodArity(vm, a, "__iadd__", 1, 1);
    if (!try coll.extendsNatively(vm, a.at(1))) return vm.preludeTail("_list_iadd", &.{ a.at(0), a.at(1) });
    _ = try coll.listExtendValue(vm, .ref(l), a.at(1));
    return a.at(0);
}

fn listImul(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "__imul__");
    const n = num.toI64(vm, unbox(vm, a.at(1))) orelse return .not_implemented;
    try seq.listRepeatInPlace(vm, l, n);
    return a.at(0);
}

fn listReversed(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "__reversed__");
    const it = try vm.heap.allocValues(.iterator, vm.class(.list_reverseiterator), ops.I.count, .none);
    vm.heap.field(it, ops.I.source).* = .ref(l);
    vm.heap.field(it, ops.I.index).* = Value.small(@as(i64, coll.listLen(vm, l)) - 1).?;
    return .ref(it);
}

fn listInsert(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "insert");
    try natives.methodArity(vm, a, "insert", 2, 2);
    const idx = try seq.indexArg(vm, unbox(vm, a.at(1))) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, a.at(1))});
    const n = coll.listLen(vm, l);
    try coll.listReserve(vm, l, n + 1);
    var i: i64 = idx;
    if (i < 0) i = @max(0, i + n);
    const at: u32 = @intCast(@min(i, n));
    const arr = vm.heap.values(vm.heap.field(l, coll.L.items).asRef());
    std.mem.copyBackwards(Value, arr[at + 1 .. n + 1], arr[at..n]);
    arr[at] = a.at(2);
    vm.heap.field(l, coll.L.len).* = Value.small(n + 1).?;
    return .none;
}

fn listPop(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "pop");
    try natives.methodArity(vm, a, "pop", 0, 1);
    const n = coll.listLen(vm, l);
    if (n == 0) return vm.raiseMsg(.IndexError, "pop from empty list");
    var i: i64 = n - 1;
    if (a.count() > 1) i = try seq.indexArg(vm, unbox(vm, a.at(1))) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, a.at(1))});
    if (i < 0) i += n;
    if (i < 0 or i >= n) return vm.raiseMsg(.IndexError, "pop index out of range");
    const at: u32 = @intCast(i);
    const arr = coll.listItems(vm, l);
    const v = arr[at];
    std.mem.copyForwards(Value, arr[at .. n - 1], arr[at + 1 .. n]);
    coll.listSetLen(vm, l, n - 1);
    return v;
}

fn listRemove(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "remove");
    try natives.methodArity(vm, a, "remove", 1, 1);
    const x = a.at(1);
    var i: u32 = 0;
    while (i < coll.listLen(vm, l)) : (i += 1) {
        const item = coll.listItems(vm, l)[i];
        const eq = if (item == x) true else try ops.eqNative(vm, item, x) orelse return vm.preludeTail("_list_remove", &.{ .ref(l), x, Value.small(i).? });
        if (eq) {
            const n = coll.listLen(vm, l);
            const arr = coll.listItems(vm, l);
            std.mem.copyForwards(Value, arr[i .. n - 1], arr[i + 1 .. n]);
            coll.listSetLen(vm, l, n - 1);
            return .none;
        }
    }
    return vm.raiseMsg(.ValueError, "list.remove(x): x not in list");
}

fn seqIndex(vm: *Vm, a: Args) Err!Value {
    const s = a.at(0);
    if (a.count() < 2) return vm.typeError("index expected at least 1 argument, got 0", .{});
    const x = a.at(1);
    const items0 = try coll.fastItems(vm, base(vm, s)) orelse return vm.typeError("descriptor 'index' requires a sequence", .{});
    const n: i64 = @intCast(items0.len);
    var start: i64 = 0;
    var stop: i64 = n;
    if (a.count() > 2) start = num.toI64(vm, unbox(vm, a.at(2))) orelse 0;
    if (a.count() > 3) stop = num.toI64(vm, unbox(vm, a.at(3))) orelse n;
    if (start < 0) start = @max(0, start + n);
    if (stop < 0) stop = @max(0, stop + n);
    var i: i64 = start;
    while (i < stop) : (i += 1) {
        const items = (try coll.fastItems(vm, base(vm, s))).?;
        if (i >= items.len) break;
        const item = items[@intCast(i)];
        const eq = if (item == x) true else try ops.eqNative(vm, item, x) orelse return vm.preludeTail("_seq_index", &.{ s, x, try num.fromI64(vm, i), try num.fromI64(vm, stop) });
        if (eq) return num.fromI64(vm, i);
    }
    const what: []const u8 = if (vm.heap.kind(base(vm, s).asRef()) == .list) "list.index(x): x not in list" else "tuple.index(x): x not in tuple";
    return vm.raiseMsg(.ValueError, what);
}

fn seqCount(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "count", 1, 1);
    const s = a.at(0);
    const x = a.at(1);
    var n: i64 = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const items = (try coll.fastItems(vm, base(vm, s))).?;
        if (i >= items.len) break;
        const eq = if (items[i] == x) true else try ops.eqNative(vm, items[i], x) orelse return vm.preludeTail("_seq_count", &.{ s, x });
        if (eq) n += 1;
    }
    return Value.small(n).?;
}

fn listReverse(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "reverse");
    std.mem.reverse(Value, coll.listItems(vm, l));
    return .none;
}

fn listCopy(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "copy");
    return coll.newList(vm, coll.listItems(vm, l));
}

fn listClear(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "clear");
    coll.listSetLen(vm, l, 0);
    return .none;
}

fn listSort(vm: *Vm, a: Args) Err!Value {
    const l = try listSelf(vm, a, "sort");
    if (a.count() > 1) return vm.typeError("sort() takes no positional arguments", .{});
    try natives.keywords(vm, a, "sort", &.{ "key", "reverse" });
    const key = a.kwarg(vm, "key") orelse .none;
    const reverse_v = a.kwarg(vm, "reverse") orelse .false;
    const reverse = ops.fastTruth(vm, reverse_v) orelse false;
    if (key == .none and try sortValues(vm, coll.listItems(vm, l), null, reverse)) return .none;
    return vm.preludeTail("_list_sort", &.{ .ref(l), key, .boolean(reverse) });
}

const SortKind = enum { float, str, tuple };

/// The longest tuple key the native sort orders. A longer key takes the Python sort.
const max_tuple_key = 16;

/// The kind of a sort key, or null when it needs Python comparisons.
fn sortKind(vm: *const Vm, k: Value) ?SortKind {
    if (k.isSmall() or k.isBool() or (k.isFloat() and !std.math.isNan(k.asFloat()))) return .float;
    if (text.isExactStr(vm, k)) return .str;
    if (seq.isExactTuple(vm, k)) return .tuple;
    return null;
}

/// Whether `seq.tupleLess` orders every pair of the tuple keys `ks` without Python: each
/// position holds scalars of one `seq.ScalarKind` in every key that reaches it.
fn tupleKeysNative(vm: *const Vm, ks: []const Value) bool {
    var kinds: [max_tuple_key]?seq.ScalarKind = @splat(null);
    for (ks) |k| {
        assert(seq.isExactTuple(vm, k));
        const items = object.tupleItems(vm, k.asRef());
        if (items.len > max_tuple_key) return false;
        for (items, 0..) |v, i| {
            const kind = seq.scalarKind(vm, v) orelse return false;
            if (kinds[i]) |seen| {
                if (seen != kind) return false;
            } else kinds[i] = kind;
        }
    }
    return true;
}

/// Sorts `items` in place, by `keys` when given, if every key is a small int or float, every
/// key is a str, or every key is an exact tuple whose positions each hold one kind of those
/// scalars. Returns false when the keys need Python comparisons. A tuple sort charges fuel
/// in proportion to its comparisons, `n * log2(n) / 16 + 1`, as `sum_items` charges `n / 16
/// + 1` for its additions.
fn sortValues(vm: *Vm, items: []Value, keys: ?[]Value, reverse: bool) Err!bool {
    const ks = keys orelse items;
    if (ks.len < 2) return true;
    var kind: ?SortKind = null;
    for (ks) |k| {
        const this = sortKind(vm, k) orelse return false;
        if (kind) |kk| {
            if (kk != this) return false;
        } else kind = this;
    }
    if (kind == .tuple) {
        if (!tupleKeysNative(vm, ks)) return false;
        const depth: u64 = std.math.log2_int_ceil(usize, ks.len);
        try vm.charge(ks.len * depth / 16 + 1);
    }
    if (kind != .float) return sortEntries(vm, items, ks, kind.?, reverse);
    if (keys != null) {
        // Sort an index permutation, then apply it.
        const perm = vm.gpa.alloc(u32, ks.len) catch return vm.raiseMsg(.MemoryError, "");
        defer vm.gpa.free(perm);
        for (perm, 0..) |*p, i| p.* = @intCast(i);
        const ctx: KeyCtx = .{ .vm = vm, .keys = ks, .kind = kind.?, .reverse = reverse };
        const spare = vm.gpa.alloc(u32, ks.len) catch return vm.raiseMsg(.MemoryError, "");
        defer vm.gpa.free(spare);
        mergeSort(u32, perm, spare, ctx, KeyCtx.less);
        const tmp = vm.gpa.alloc(Value, items.len) catch return vm.raiseMsg(.MemoryError, "");
        defer vm.gpa.free(tmp);
        for (perm, 0..) |p, i| tmp[i] = items[p];
        @memcpy(items, tmp);
        return true;
    }
    const ctx: ValCtx = .{ .vm = vm, .kind = kind.?, .reverse = reverse };
    const spare = vm.gpa.alloc(Value, items.len) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(spare);
    mergeSort(Value, items, spare, ctx, ValCtx.less);
    return true;
}

/// A str or tuple key in `sortEntries`: order-preserving prefixes of the key, or of a tuple
/// key's first two items, beside the key's index.
const SortEntry = struct { pre: u64, pre2: u64, at: u32 };

/// Sorts `items` by the str or tuple keys `ks`, which may be `items` itself, through entries
/// that hold prefixes of each key, so a comparison reads the heap only when they tie. A
/// smaller prefix means a smaller key. A tuple key's second prefix decides only when equal
/// first prefixes prove the first items equal, and keys whose prefixes all tie compare in full.
fn sortEntries(vm: *Vm, items: []Value, ks: []const Value, kind: SortKind, reverse: bool) Err!bool {
    assert(kind != .float);
    assert(items.len == ks.len);
    const sorted_keys = vm.gpa.alloc(SortEntry, 2 * ks.len) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(sorted_keys);
    const tmp = vm.gpa.alloc(Value, items.len) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(tmp);
    // Every first item has one kind, which `tupleKeysNative` checked.
    var first_str = kind == .str;
    for (sorted_keys[0..ks.len], ks, 0..) |*e, k, i| {
        if (kind == .str) {
            e.* = .{ .pre = sortPrefix(vm, k), .pre2 = 0, .at = @intCast(i) };
            continue;
        }
        const kv = object.tupleItems(vm, k.asRef());
        // An absent item's prefix of 0 is the least, and a tie compares in full.
        const first = if (kv.len > 0) kv[0] else Value.empty;
        if (first.isRef()) first_str = true;
        e.* = .{
            .pre = sortPrefix(vm, first),
            .pre2 = sortPrefix(vm, if (kv.len > 1) kv[1] else Value.empty),
            .at = @intCast(i),
        };
    }
    const ctx: EntryCtx = .{ .vm = vm, .keys = ks, .kind = kind, .reverse = reverse, .first_str = first_str };
    mergeSort(SortEntry, sorted_keys[0..ks.len], sorted_keys[ks.len..], ctx, EntryCtx.less);
    for (sorted_keys[0..ks.len], tmp) |e, *t| t.* = items[e.at];
    @memcpy(items, tmp);
    return true;
}

/// An order-preserving 64-bit prefix of a scalar key item, or 0 for `empty`. A str's prefix
/// holds its first seven bytes, big-endian, above its length capped at 8, so two prefixes that
/// tie below 8 belong to equal strs. A number's prefix holds the bits of its `f64` in the
/// order of its value, and small ints convert exactly, so equal numbers alone share one.
fn sortPrefix(vm: *const Vm, v: Value) u64 {
    if (v == .empty) return 0;
    if (v.isRef()) {
        const t = vm.heap.text(v.asRef());
        var b: [8]u8 = @splat(0);
        const n = @min(t.len, 7);
        @memcpy(b[0..n], t[0..n]);
        b[7] = @intCast(@min(t.len, 8));
        return std.mem.readInt(u64, &b, .big);
    }
    const f = seq.scalarNum(v);
    assert(!std.math.isNan(f));
    const bits: u64 = @bitCast(if (f == 0) @as(f64, 0) else f);
    return if (bits >> 63 != 0) ~bits else bits | (1 << 63);
}

const EntryCtx = struct {
    vm: *Vm,
    keys: []const Value,
    kind: SortKind,
    reverse: bool,
    /// The first items are strs, whose prefixes prove equality only below a length of 8.
    first_str: bool,
    fn less(c: EntryCtx, x: SortEntry, y: SortEntry) bool {
        const a, const b = if (c.reverse) .{ y, x } else .{ x, y };
        if (a.pre != b.pre) return a.pre < b.pre;
        const exact = !c.first_str or a.pre & 0xff < 8;
        if (exact and a.pre2 != b.pre2) return a.pre2 < b.pre2;
        return keyLess(c.vm, c.kind, c.keys[a.at], c.keys[b.at]);
    }
};

/// The items each insertion sort of `mergeSort` orders before the merges.
const sort_run = 16;

/// A stable sort of `items` through `spare`, a buffer of the same length: insertion sorts of
/// `sort_run` items, then rounds that merge pairs of sorted runs into the other buffer. A pair
/// already in order copies without comparisons, as a merge sort on runs skips it.
fn mergeSort(comptime T: type, items: []T, spare: []T, ctx: anytype, comptime less: fn (@TypeOf(ctx), T, T) bool) void {
    assert(spare.len == items.len);
    var start: usize = 0;
    while (start < items.len) : (start += sort_run) {
        std.sort.insertion(T, items[start..@min(start + sort_run, items.len)], ctx, less);
    }
    var src = items;
    var dst = spare;
    var width: usize = sort_run;
    while (width < items.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < items.len) : (lo += 2 * width) {
            const mid = @min(lo + width, items.len);
            const hi = @min(lo + 2 * width, items.len);
            mergeRuns(T, src[lo..mid], src[mid..hi], dst[lo..hi], ctx, less);
        }
        std.mem.swap([]T, &src, &dst);
    }
    if (src.ptr != items.ptr) @memcpy(items, src);
}

/// Merges the sorted runs `a` and `b` into `out`, taking from `a` while `b`'s item is not
/// less, so equal items keep their order.
fn mergeRuns(comptime T: type, a: []const T, b: []const T, out: []T, ctx: anytype, comptime less: fn (@TypeOf(ctx), T, T) bool) void {
    assert(out.len == a.len + b.len);
    if (a.len == 0 or b.len == 0 or !less(ctx, b[0], a[a.len - 1])) {
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        return;
    }
    var i: usize = 0;
    var j: usize = 0;
    var k: usize = 0;
    while (i < a.len and j < b.len) : (k += 1) {
        if (less(ctx, b[j], a[i])) {
            out[k] = b[j];
            j += 1;
        } else {
            out[k] = a[i];
            i += 1;
        }
    }
    @memcpy(out[k..][0 .. a.len - i], a[i..]);
    @memcpy(out[k + a.len - i ..], b[j..]);
}

fn keyLess(vm: *const Vm, kind: SortKind, x: Value, y: Value) bool {
    switch (kind) {
        .float => {
            if ((x.isSmall() or x.isBool()) and (y.isSmall() or y.isBool())) {
                const ix: i64 = if (x.isBool()) @intFromBool(x == .true) else x.asSmall();
                const iy: i64 = if (y.isBool()) @intFromBool(y == .true) else y.asSmall();
                return ix < iy;
            }
            const fx: f64 = if (x.isFloat()) x.asFloat() else if (x.isBool()) @floatFromInt(@intFromBool(x == .true)) else @floatFromInt(x.asSmall());
            const fy: f64 = if (y.isFloat()) y.asFloat() else if (y.isBool()) @floatFromInt(@intFromBool(y == .true)) else @floatFromInt(y.asSmall());
            return fx < fy;
        },
        .str => return std.mem.order(u8, vm.heap.text(x.asRef()), vm.heap.text(y.asRef())) == .lt,
        .tuple => return tupleKeyLess(vm, x, y),
    }
}

/// `seq.tupleLess` for keys that `tupleKeysNative` admitted, whose items at each position
/// are all numbers or all exact strs, none a NaN, so no pair needs its kinds checked again.
/// Identical items compare equal, as `==` finds them.
fn tupleKeyLess(vm: *const Vm, x: Value, y: Value) bool {
    const xs = object.tupleItems(vm, x.asRef());
    const ys = object.tupleItems(vm, y.asRef());
    const n = @min(xs.len, ys.len);
    for (xs[0..n], ys[0..n]) |a, b| {
        if (a == b) continue;
        if (a.isSmall() and b.isSmall()) return a.asSmall() < b.asSmall();
        if (a.isRef()) {
            assert(b.isRef());
            const o = std.mem.order(u8, vm.heap.text(a.asRef()), vm.heap.text(b.asRef()));
            if (o != .eq) return o == .lt;
            continue;
        }
        const fa = seq.scalarNum(a);
        const fb = seq.scalarNum(b);
        if (fa != fb) return fa < fb;
    }
    return xs.len < ys.len;
}

const ValCtx = struct {
    vm: *Vm,
    kind: SortKind,
    reverse: bool,
    fn less(c: ValCtx, x: Value, y: Value) bool {
        return if (c.reverse) keyLess(c.vm, c.kind, y, x) else keyLess(c.vm, c.kind, x, y);
    }
};

const KeyCtx = struct {
    vm: *Vm,
    keys: []Value,
    kind: SortKind,
    reverse: bool,
    fn less(c: KeyCtx, i: u32, j: u32) bool {
        const x = c.keys[i];
        const y = c.keys[j];
        return if (c.reverse) keyLess(c.vm, c.kind, y, x) else keyLess(c.vm, c.kind, x, y);
    }
};

fn sortNative(vm: *Vm, a: Args) Err!Value {
    // `sort(list, keys, reverse)`: true when the native sort handled it.
    const l = a.at(0).asRef();
    const keys = if (a.at(1) == .none) null else coll.listItems(vm, a.at(1).asRef());
    return .boolean(try sortValues(vm, coll.listItems(vm, l), keys, a.at(2) == .true));
}

fn listSetItems(vm: *Vm, a: Args) Err!Value {
    // `list_set_items(list, items)`: replace the contents with the items of a list.
    const l = a.at(0).asRef();
    const src = a.at(1);
    const n: u32 = @intCast((try coll.fastItems(vm, src)).?.len);
    // An empty list may have no items buffer, and a reserve of zero does not make one.
    if (n > 0) {
        try coll.listReserve(vm, l, n);
        const arr = vm.heap.values(vm.heap.field(l, coll.L.items).asRef());
        @memcpy(arr[0..n], (try coll.fastItems(vm, src)).?);
    }
    vm.heap.field(l, coll.L.len).* = Value.small(n).?;
    assert(coll.listLen(vm, l) == n);
    return .none;
}

// tuple

fn tupleNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    if (a.names.len > 0) return vm.typeError("tuple() takes no keyword arguments", .{});
    if (a.count() > 2) return vm.typeError("tuple expected at most 1 argument, got {d}", .{a.count() - 1});
    const exact = cls == vm.class(.tuple);
    if (a.count() == 1) return if (exact) object.newTuple(vm, &.{}) else newTupleCls(vm, cls, &.{});
    const it = a.at(1);
    if (exact and it.isRef() and vm.heap.kind(it.asRef()) == .tuple and object.classOf(vm, it) == vm.class(.tuple)) return it;
    if (try coll.iterItems(vm, it)) |items| return if (exact) object.newTuple(vm, items) else newTupleCls(vm, cls, items);
    return vm.preludeTail("_tuple_new", &.{ .ref(cls), it });
}

/// A tuple of a subclass: the items and a dict slot.
pub fn newTupleCls(vm: *Vm, cls: u32, items: []const Value) Err!Value {
    const t = try vm.heap.allocValues(.tuple, cls, @intCast(items.len + 1), .none);
    vm.heap.header(t).flags |= heap_mod.has_dict;
    @memcpy(vm.heap.values(t)[0..items.len], items);
    return .ref(t);
}

fn tupleGetnewargs(vm: *Vm, a: Args) Err!Value {
    return object.newTuple(vm, &.{try object.newTuple(vm, object.tupleItems(vm, a.at(0).asRef()))});
}

// dict

fn dictNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    return coll.newDictCls(vm, cls, 0, cls != vm.class(.dict));
}

fn dictInit(vm: *Vm, a: Args) Err!Value {
    if (a.count() > 2) return vm.typeError("dict expected at most 1 argument, got {d}", .{a.count() - 1});
    return dictUpdate(vm, a);
}

fn dictSelf(vm: *Vm, a: Args, name: []const u8) Err!u32 {
    return (try natives.receiver(vm, a, .dict, name)).asRef();
}

fn dictGetitem(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "__getitem__");
    try natives.methodArity(vm, a, "__getitem__", 1, 1);
    const k = a.at(1);
    const h = try ops.hashOf(vm, k) orelse return vm.preludeTail("_dict_getitem_slow", &.{ .ref(d), k });
    vm.eq_deferred = false;
    if (try coll.dictGetHashed(vm, d, k, h)) |v| return v;
    if (vm.eq_deferred) return vm.preludeTail("_dict_getitem_slow", &.{ a.at(0), k });
    // The receiver, not the dict it wraps, names the subclass that may define `__missing__`.
    const cls = object.classOf(vm, a.at(0));
    if (cls != vm.class(.dict)) {
        if (try object.lookupClass(vm, cls, vm.name(.__missing__))) |missing| {
            return vm.tailCall(missing, &.{ a.at(0), k }, .none);
        }
    }
    return vm.raiseWith(.KeyError, &.{k});
}

/// Whether `_count_elements` may count into `mapping` with dict operations, as CPython's C
/// version decides: a dict whose class inherits `get` and `__setitem__` from dict.
fn countsAsDict(vm: *Vm, mapping: Value) Err!bool {
    if (!mapping.isRef() or vm.heap.kind(mapping.asRef()) != .dict) return false;
    const cls = object.classOf(vm, mapping);
    if (cls == vm.class(.dict)) return true;
    const dict = vm.class(.dict);
    for ([_]Value{ try text.intern(vm, "get"), vm.name(.__setitem__) }) |key| {
        const mine = try object.lookupClass(vm, cls, key);
        if (mine == null or mine != try object.lookupClass(vm, dict, key)) return false;
    }
    return true;
}

/// Counts the item `key` into the dict `d` when its hash, its comparisons and the addition
/// to its count need no Python. Returns false before any change otherwise.
fn countOne(vm: *Vm, d: u32, key: Value) Err!bool {
    const h = try ops.hashOf(vm, key) orelse return false;
    vm.eq_deferred = false;
    const old = try coll.dictGetHashed(vm, d, key, h);
    if (vm.eq_deferred) return false;
    const count: Value = if (old) |o| blk: {
        if (!o.isSmall()) return false;
        break :blk Value.small(o.asSmall() + 1) orelse return false;
    } else Value.small(1).?;
    try coll.dictSetHashed(vm, d, key, count, h);
    assert(count.isSmall());
    assert(count.asSmall() >= 1);
    return true;
}

/// `count_elements(mapping, items, start)`: CPython's `_count_elements` fast path over the
/// exact list or tuple `items` from position `start`. It returns the position of the first
/// item it left uncounted, or the length when it counted all. That item needs Python, or
/// its count could not allocate after earlier items committed theirs. Returns None when
/// the mapping or the items need the generic path. Each call charges `n / 16 + 1` units of
/// fuel for the `n` items after `start`, as `sum_items` charges for its additions.
fn countElements(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "count_elements", 3, 3);
    const mapping = a.at(0);
    const src = a.at(1);
    const start = num.toI64(vm, a.at(2)) orelse return .none;
    if (start < 0) return .none;
    const cls = if (src.isRef()) object.classOf(vm, src) else return .none;
    if (cls != vm.class(.list) and cls != vm.class(.tuple)) return .none;
    if (!try countsAsDict(vm, mapping)) return .none;
    const d = mapping.asRef();
    const n0 = (try coll.fastItems(vm, src)).?.len;
    if (start >= n0) return num.fromI64(vm, start);
    try vm.charge((n0 - @as(u64, @intCast(start))) / 16 + 1);
    var i: usize = @intCast(start);
    // A key's `__eq__` cannot run here, so the length changes only between calls.
    while (i < n0) : (i += 1) {
        const key = (try coll.fastItems(vm, src)).?[i];
        const counted = countOne(vm, d, key) catch |err| switch (err) {
            // Earlier items committed their counts, so the call returns and the caller
            // counts this item in Python, where the collection can run.
            error.NeedGc => if (i > start) break else return err,
            else => return err,
        };
        if (!counted) break;
    }
    assert(i <= n0);
    assert(i >= start);
    return num.fromI64(vm, @intCast(i));
}

fn dictGetMethod(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "get");
    try natives.methodArity(vm, a, "get", 1, 2);
    const k = a.at(1);
    const default = if (a.count() > 2) a.at(2) else Value.none;
    const h = try ops.hashOf(vm, k) orelse return vm.preludeTail("_dict_get_slow", &.{ .ref(d), k, default });
    vm.eq_deferred = false;
    if (try coll.dictGetHashed(vm, d, k, h)) |v| return v;
    if (vm.eq_deferred) return vm.preludeTail("_dict_get_slow", &.{ .ref(d), k, default });
    return default;
}

fn dictSetdefault(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "setdefault");
    try natives.methodArity(vm, a, "setdefault", 1, 2);
    const k = a.at(1);
    const default = if (a.count() > 2) a.at(2) else Value.none;
    const h = try ops.hashOf(vm, k) orelse return vm.preludeTail("_dict_setdefault_slow", &.{ .ref(d), k, default });
    vm.eq_deferred = false;
    if (try coll.dictGetHashed(vm, d, k, h)) |v| return v;
    if (vm.eq_deferred) return vm.preludeTail("_dict_setdefault_slow", &.{ .ref(d), k, default });
    try coll.dictSetHashed(vm, d, k, default, h);
    return default;
}

fn dictPop(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "pop");
    try natives.methodArity(vm, a, "pop", 1, 2);
    const k = a.at(1);
    const h = try ops.hashOf(vm, k) orelse return vm.preludeTail("_dict_pop_slow", &.{ .ref(d), k, if (a.count() > 2) a.at(2) else Value.none, .boolean(a.count() > 2) });
    vm.eq_deferred = false;
    if (try coll.dictGetHashed(vm, d, k, h)) |v| {
        _ = try coll.dictDeleteHashed(vm, d, k, h);
        return v;
    }
    if (vm.eq_deferred) return vm.preludeTail("_dict_pop_slow", &.{ .ref(d), k, if (a.count() > 2) a.at(2) else Value.none, .boolean(a.count() > 2) });
    if (a.count() > 2) return a.at(2);
    return vm.raiseWith(.KeyError, &.{k});
}

fn dictPopitem(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "popitem");
    if (coll.dictLen(vm, d) == 0) return vm.raiseMsg(.KeyError, "popitem(): dictionary is empty");
    const last = coll.dictLastEntry(vm, d).?;
    const t = try object.newTuple(vm, &.{ last.key, last.value });
    _ = try coll.dictDeleteHashed(vm, d, last.key, last.hash);
    return t;
}

fn newView(vm: *Vm, d: u32, which: i64) Err!Value {
    const cls: Cls = switch (which) {
        0 => .dict_keys,
        1 => .dict_values,
        else => .dict_items,
    };
    const v = try vm.heap.allocValues(.view, vm.class(cls), 2, .none);
    vm.heap.field(v, 0).* = .ref(d);
    vm.heap.field(v, 1).* = Value.small(which).?;
    return .ref(v);
}

fn dictKeys(vm: *Vm, a: Args) Err!Value {
    return newView(vm, try dictSelf(vm, a, "keys"), 0);
}

fn dictValues(vm: *Vm, a: Args) Err!Value {
    return newView(vm, try dictSelf(vm, a, "values"), 1);
}

fn dictItems(vm: *Vm, a: Args) Err!Value {
    return newView(vm, try dictSelf(vm, a, "items"), 2);
}

fn dictViewNative(vm: *Vm, a: Args) Err!Value {
    return newView(vm, a.at(0).asRef(), a.at(1).asSmall());
}

fn dictUpdate(vm: *Vm, a: Args) Err!Value {
    const d = try dictSelf(vm, a, "update");
    if (a.count() > 2) return vm.typeError("update expected at most 1 argument, got {d}", .{a.count() - 1});
    if (a.count() == 2) {
        const other = a.at(1);
        if (other.isRef() and vm.heap.kind(other.asRef()) == .dict and object.classOf(vm, other) == vm.class(.dict)) {
            _ = try coll.dictUpdateValue(vm, .ref(d), other);
        } else {
            return vm.preludeTail("_dict_update_kw", &.{ .ref(d), other, try kwargsDict(vm, a) });
        }
    }
    for (a.names, a.kw) |k, v| try coll.dictSet(vm, d, k, v);
    return .none;
}

fn kwargsDict(vm: *Vm, a: Args) Err!Value {
    const d = try coll.newDict(vm, @intCast(a.names.len));
    for (a.names, a.kw) |k, v| try coll.dictSet(vm, d.asRef(), k, v);
    return d;
}

fn dictIor(vm: *Vm, a: Args) Err!Value {
    _ = try dictUpdate(vm, .{ .pos = &.{ a.at(0), a.at(1) } });
    return a.at(0);
}

fn dictCopy(vm: *Vm, a: Args) Err!Value {
    return coll.copyDict(vm, try dictSelf(vm, a, "copy"));
}

fn dictClear(vm: *Vm, a: Args) Err!Value {
    coll.dictClear(vm, try dictSelf(vm, a, "clear"));
    return .none;
}

fn dictSetHashedNative(vm: *Vm, a: Args) Err!Value {
    try coll.dictSetHashed(vm, a.at(0).asRef(), a.at(1), a.at(2), num.toI64(vm, a.at(3)).?);
    return .none;
}

// set and frozenset

fn setNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    return coll.newSetCls(vm, cls, false, cls != vm.class(.set));
}

fn setInit(vm: *Vm, a: Args) Err!Value {
    if (a.names.len > 0) return vm.typeError("set() takes no keyword arguments", .{});
    if (a.count() > 2) return vm.typeError("set expected at most 1 argument, got {d}", .{a.count() - 1});
    const s = a.at(0);
    try coll.setClear(vm, s.asRef());
    if (a.count() == 1) return .none;
    return nat_core.tail(vm, try coll.setUpdateValue(vm, s, a.at(1)));
}

fn frozensetNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    if (a.names.len > 0) return vm.typeError("frozenset() takes no keyword arguments", .{});
    const exact = cls == vm.class(.frozenset);
    if (a.count() == 2 and exact) {
        const it = a.at(1);
        if (it.isRef() and vm.heap.kind(it.asRef()) == .frozenset and object.classOf(vm, it) == vm.class(.frozenset)) return it;
    }
    const s = try coll.newSetCls(vm, cls, true, !exact);
    if (a.count() == 1) return s;
    const it = a.at(1);
    if (it.isRef() and (vm.heap.kind(it.asRef()) == .set or vm.heap.kind(it.asRef()) == .frozenset)) {
        try coll.setMerge(vm, s.asRef(), it.asRef());
        return s;
    }
    if (try coll.iterItems(vm, it)) |items| {
        var ok = true;
        for (items) |item| if (try ops.hashOf(vm, item) == null) {
            ok = false;
        };
        if (ok) {
            _ = try coll.setUpdateValue(vm, s, it);
            return s;
        }
    }
    return vm.preludeTail("_frozenset_fill", &.{ s, it });
}

fn setSelf(vm: *Vm, a: Args, name: []const u8) Err!u32 {
    if (a.count() == 0) return vm.typeError("descriptor '{s}' needs an argument", .{name});
    const v = a.at(0);
    if (!(v.isRef() and (vm.heap.kind(v.asRef()) == .set or vm.heap.kind(v.asRef()) == .frozenset))) {
        return vm.typeError("descriptor '{s}' for 'set' objects doesn't apply to a '{s}' object", .{ name, object.typeName(vm, v) });
    }
    return v.asRef();
}

fn hashKey(vm: *Vm, k: Value) Err!?struct { Value, i64 } {
    const h = ops.hashOf(vm, k) catch |err| {
        if (err == error.Raise and k.isRef() and vm.heap.kind(k.asRef()) == .set) {
            vm.roots.exc = .none;
            const fs = try seq.frozenCopy(vm, k.asRef());
            return .{ fs, (try ops.hashOf(vm, fs)).? };
        }
        return err;
    };
    return .{ k, h orelse return null };
}

fn setAdd(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "add");
    try natives.methodArity(vm, a, "add", 1, 1);
    const h = try ops.hashOf(vm, a.at(1)) orelse return vm.preludeTail("_set_add_slow", &.{ .ref(s), a.at(1) });
    if (coll.setPythonKeys(vm, s)) return vm.preludeTail("_set_add_slow", &.{ .ref(s), a.at(1) });
    try coll.setAddHashed(vm, s, a.at(1), h);
    return .none;
}

fn setDiscard(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "discard");
    try natives.methodArity(vm, a, "discard", 1, 1);
    const kh = try hashKey(vm, a.at(1)) orelse return vm.preludeTail("_set_discard_slow", &.{ .ref(s), a.at(1), .false });
    if (coll.setPythonKeys(vm, s)) return vm.preludeTail("_set_discard_slow", &.{ .ref(s), kh[0], .false });
    _ = try coll.setDiscardHashed(vm, s, kh[0], kh[1]);
    return .none;
}

fn setRemove(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "remove");
    try natives.methodArity(vm, a, "remove", 1, 1);
    const kh = try hashKey(vm, a.at(1)) orelse return vm.preludeTail("_set_discard_slow", &.{ .ref(s), a.at(1), .true });
    if (coll.setPythonKeys(vm, s)) return vm.preludeTail("_set_discard_slow", &.{ .ref(s), kh[0], .true });
    if (!try coll.setDiscardHashed(vm, s, kh[0], kh[1])) return vm.raiseWith(.KeyError, &.{a.at(1)});
    return .none;
}

fn setPop(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "pop");
    if (coll.setLen(vm, s) == 0) return vm.raiseMsg(.KeyError, "pop from an empty set");
    return coll.setPop(vm, s);
}

fn setClear(vm: *Vm, a: Args) Err!Value {
    try coll.setClear(vm, try setSelf(vm, a, "clear"));
    return .none;
}

fn setCopy(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "copy");
    if (vm.heap.kind(s) == .frozenset and object.classOf(vm, .ref(s)) == vm.class(.frozenset)) return .ref(s);
    const frozen = vm.heap.kind(s) == .frozenset;
    const out = try coll.newSetCls(vm, vm.class(if (frozen) .frozenset else .set), frozen, false);
    try coll.setMerge(vm, out.asRef(), s);
    return out;
}

fn setIsdisjoint(vm: *Vm, a: Args) Err!Value {
    const s = try setSelf(vm, a, "isdisjoint");
    const other = a.at(1);
    if (!(other.isRef() and (vm.heap.kind(other.asRef()) == .set or vm.heap.kind(other.asRef()) == .frozenset))) {
        return vm.preludeTail("_set_isdisjoint", &.{ .ref(s), other });
    }
    if (!coll.setsNative(vm, s, other.asRef())) return vm.preludeTail("_set_isdisjoint", &.{ .ref(s), other });
    var it: coll.SetIter = .{ .s = s };
    while (it.next(vm)) |e| if (try coll.setFind(vm, other.asRef(), e.key, e.hash) != null) return .false;
    return .true;
}

fn setIop(comptime op: @import("code.zig").BinOp) natives.Fn {
    const name = switch (op) {
        .@"or" => "__ior__",
        .@"and" => "__iand__",
        .sub => "__isub__",
        .xor => "__ixor__",
        else => @compileError("not a set operator"),
    };
    return struct {
        fn f(vm: *Vm, a: Args) Err!Value {
            const s = try setSelf(vm, a, name);
            try natives.methodArity(vm, a, name, 1, 1);
            const other = a.at(1);
            const k = if (other.isRef()) vm.heap.kind(other.asRef()) else null;
            if (k != .set and k != .frozenset) return .not_implemented;
            const args = [_]Value{ .ref(s), other, Value.small(@backingInt(op)).?, .true };
            if (!coll.setsNative(vm, s, other.asRef())) return vm.preludeTail("_set_binop", &args);
            switch (op) {
                .@"or" => try coll.setMerge(vm, s, other.asRef()),
                .@"and" => try seq.setIntersectInPlace(vm, s, other.asRef()),
                .sub => try seq.setDifferenceInPlace(vm, s, other.asRef()),
                .xor => try seq.setSymmetricInPlace(vm, s, other.asRef()),
                else => comptime unreachable,
            }
            return .ref(s);
        }
    }.f;
}

fn setAddHashedNative(vm: *Vm, a: Args) Err!Value {
    try coll.setAddHashed(vm, a.at(0).asRef(), a.at(1), num.toI64(vm, a.at(2)).?);
    return .none;
}

fn setMergeNative(vm: *Vm, a: Args) Err!Value {
    if (!coll.setsNative(vm, a.at(0).asRef(), a.at(1).asRef())) return vm.preludeTail("_set_update", &.{ a.at(0), a.at(1) });
    try coll.setMerge(vm, a.at(0).asRef(), a.at(1).asRef());
    return .none;
}

fn setOpNative(vm: *Vm, a: Args) Err!Value {
    // `set_op(a, b, op, inplace)` with sets `a` and `b` and `op` a binary operator index.
    const op: @import("code.zig").BinOp = @fromBackingInt(@as(u8, @intCast(a.at(2).asSmall())));
    if (!coll.setsNative(vm, a.at(0).asRef(), a.at(1).asRef())) return vm.preludeTail("_set_binop", &.{ a.at(0), a.at(1), a.at(2), a.at(3) });
    if (a.at(3) == .true) {
        switch (op) {
            .@"or" => try coll.setMerge(vm, a.at(0).asRef(), a.at(1).asRef()),
            .@"and" => try seq.setIntersectInPlace(vm, a.at(0).asRef(), a.at(1).asRef()),
            .sub => try seq.setDifferenceInPlace(vm, a.at(0).asRef(), a.at(1).asRef()),
            .xor => try seq.setSymmetricInPlace(vm, a.at(0).asRef(), a.at(1).asRef()),
            else => {},
        }
        return a.at(0);
    }
    return (try seq.setOp(vm, op, a.at(0), a.at(1))).?;
}

// range and slice

fn rangeNew(vm: *Vm, a: Args) Err!Value {
    if (a.names.len > 0) return vm.typeError("range() takes no keyword arguments", .{});
    const n = a.count() - 1;
    if (n < 1 or n > 3) {
        if (n == 0) return vm.typeError("range expected at least 1 argument, got 0", .{});
        return vm.typeError("range expected at most 3 arguments, got {d}", .{n});
    }
    var vals: [3]i64 = .{ 0, 0, 1 };
    for (0..n) |i| {
        const v = unbox(vm, a.at(i + 1));
        if (!num.isInt(vm, v)) {
            if (ops.isBuiltin(vm, a.at(i + 1))) return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, v)});
            return vm.preludeTail("_range_new", &.{try object.newTuple(vm, a.pos[0..])});
        }
        const iv = num.toI64(vm, v) orelse return vm.preludeTail("_range_big", &.{try object.newTuple(vm, a.pos[0..])});
        vals[i] = iv;
    }
    if (n == 1) {
        vals[1] = vals[0];
        vals[0] = 0;
    }
    if (vals[2] == 0) return vm.raiseMsg(.ValueError, "range() arg 3 must not be zero");
    return seq.newRange(vm, vals[0], vals[1], vals[2]);
}

fn rangeStart(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn rangeStop(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 1).*;
}

fn rangeStep(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 2).*;
}

fn sliceNew(vm: *Vm, a: Args) Err!Value {
    const n = a.count() - 1;
    if (n < 1 or n > 3) return vm.typeError("slice expected at least 1 argument, got {d}", .{n});
    if (n == 1) return object.newSlice(vm, .none, a.at(1), .none);
    return object.newSlice(vm, a.at(1), a.at(2), if (n == 3) a.at(3) else .none);
}

fn sliceStart(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn sliceStop(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 1).*;
}

fn sliceStep(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 2).*;
}

fn sliceIndicesMethod(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "indices", 1, 1);
    const n = num.toI64(vm, unbox(vm, a.at(1))) orelse return vm.preludeTail("_slice_indices_big", &.{ a.at(0), a.at(1) });
    if (n < 0) return vm.raiseMsg(.ValueError, "length should not be negative");
    const r = try seq.sliceIndices(vm, a.at(0).asRef(), @intCast(n));
    return object.newTuple(vm, &.{ try num.fromI64(vm, r.start), try num.fromI64(vm, r.stop), try num.fromI64(vm, r.step) });
}
