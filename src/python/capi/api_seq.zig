//! The container protocols of the C API: tuples, lists, dicts, slices and the abstract
//! sequence and mapping functions. A tuple or list that C builds lives in the C heap until
//! it crosses, and a write to the mirror of a guest list writes the guest list too, so both
//! sides read the same items. Dicts live in the guest, and C reads them through mirrors.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const coll = @import("../coll.zig");
const ops = @import("../ops.zig");
const abi = @import("abi.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const api = @import("api.zig");
const api_object = @import("api_object.zig");
const api_num = @import("api_num.zig");
const api_str = @import("api_str.zig");
const types = @import("types.zig");

const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;
const Ssize = abi.Ssize;
const s = convert.s;
const helper = api_object.helper;
const helperBool = api_object.helperBool;
const helperVoid = api_object.helperVoid;

fn noMemory(b: *Bridge) ?*Object {
    bridge.setError(b, b.vm.roots.memory_error);
    return null;
}

fn badCall(b: *Bridge) void {
    api.raise(b, .SystemError, "bad argument to internal function");
}

fn isShape(b: *Bridge, o: *Object, shape: convert.Shape) bool {
    if (!b.heap.contains(o)) return false;
    return convert.shapeOf(b.heap.header(o)) == shape;
}

pub export fn PyTuple_New(n: Ssize) ?*Object {
    const b = api.enter();
    if (n < 0) {
        badCall(b);
        return null;
    }
    return convert.newTuple(b, @intCast(n), &s.PyTuple_Type, .pending) orelse noMemory(b);
}

pub export fn PyTuple_Size(o: *Object) Ssize {
    const b = api.enter();
    if (!isShape(b, o, .tuple)) {
        badCall(b);
        return -1;
    }
    return @as(*abi.Tuple, @ptrCast(o)).base.size;
}

/// The item at `i`, which the tuple lends, or null with IndexError set.
fn itemAt(b: *Bridge, items: []?*Object, i: Ssize, what: []const u8) ?*Object {
    if (i < 0 or i >= items.len) {
        api.raiseFmt(b, .IndexError, "{s} index out of range", .{what});
        return null;
    }
    return items[@intCast(i)];
}

pub export fn PyTuple_GetItem(o: *Object, i: Ssize) ?*Object {
    const b = api.enter();
    if (!isShape(b, o, .tuple)) {
        badCall(b);
        return null;
    }
    return itemAt(b, convert.tupleItems(o), i, "tuple");
}

/// Store `v` at `i` of a tuple C builds, stealing the reference, as CPython does.
pub export fn PyTuple_SetItem(o: *Object, i: Ssize, v: ?*Object) c_int {
    const b = api.enter();
    if (!isShape(b, o, .tuple) or b.heap.header(o).kind != .pending) {
        if (v) |p| convert.decref(p);
        badCall(b);
        return -1;
    }
    const items = convert.tupleItems(o);
    if (i < 0 or i >= items.len) {
        if (v) |p| convert.decref(p);
        api.raise(b, .IndexError, "tuple assignment index out of range");
        return -1;
    }
    const slot = &items[@intCast(i)];
    if (slot.*) |old| convert.decref(old);
    slot.* = v;
    return 0;
}

pub export fn PyTuple_GetSlice(o: *Object, low: Ssize, high: Ssize) ?*Object {
    const b = api.enter();
    if (!isShape(b, o, .tuple)) {
        badCall(b);
        return null;
    }
    const items = convert.tupleItems(o);
    const n: Ssize = @intCast(items.len);
    const lo: usize = @intCast(std.math.clamp(low, 0, n));
    const hi: usize = @intCast(std.math.clamp(high, @as(Ssize, @intCast(lo)), n));
    const t = convert.newTuple(b, @intCast(hi - lo), &s.PyTuple_Type, .pending) orelse
        return noMemory(b);
    for (convert.tupleItems(t), items[lo..hi]) |*slot, item| {
        convert.incref(item.?);
        slot.* = item;
    }
    return t;
}

pub export fn PyList_New(n: Ssize) ?*Object {
    const b = api.enter();
    if (n < 0) {
        badCall(b);
        return null;
    }
    return convert.newList(b, @intCast(n), &s.PyList_Type, .pending) orelse noMemory(b);
}

/// The list `o`, its items read again from the guest when it mirrors one, or null.
fn list(b: *Bridge, o: *Object) ?*Object {
    if (!isShape(b, o, .list)) {
        badCall(b);
        return null;
    }
    if (b.heap.header(o).kind == .mirror and !convert.syncList(b, o)) return noMemory(b);
    return o;
}

pub export fn PyList_Size(o: *Object) Ssize {
    const b = api.enter();
    const l = list(b, o) orelse return -1;
    return @as(*abi.List, @ptrCast(l)).base.size;
}

pub export fn PyList_GetItem(o: *Object, i: Ssize) ?*Object {
    const b = api.enter();
    const l = list(b, o) orelse return null;
    return itemAt(b, convert.listItems(l), i, "list");
}

pub export fn PyList_GetItemRef(o: *Object, i: Ssize) ?*Object {
    const item = PyList_GetItem(o, i) orelse return null;
    convert.incref(item);
    return item;
}

/// Store `v` at `i`, stealing the reference. A guest list takes the value first.
pub export fn PyList_SetItem(o: *Object, i: Ssize, v: *Object) c_int {
    const b = api.enter();
    const l = list(b, o) orelse {
        convert.decref(v);
        return -1;
    };
    const items = convert.listItems(l);
    if (i < 0 or i >= items.len) {
        convert.decref(v);
        api.raise(b, .IndexError, "list assignment index out of range");
        return -1;
    }
    if (b.heap.header(l).kind == .mirror) {
        const at = api_num.PyLong_FromSsize_t(i) orelse return -1;
        defer convert.decref(at);
        if (helperVoid("setitem", &.{ l, at, v }) < 0) {
            convert.decref(v);
            return -1;
        }
    }
    const slot = &items[@intCast(i)];
    if (slot.*) |old| convert.decref(old);
    slot.* = v;
    return 0;
}

/// Grow the item array of a list C builds by one slot, or return false.
fn grow(b: *Bridge, l: *abi.List) bool {
    const n: usize = @intCast(l.base.size);
    if (n < l.allocated) return true;
    const cap: usize = @max(8, n * 2);
    const size = cap * @sizeOf(usize);
    const raw = if (l.items) |old| b.heap.realloc(@ptrCast(old), size) else b.heap.alloc(size);
    l.items = @ptrCast(@alignCast(raw orelse return false));
    l.allocated = @intCast(cap);
    assert(n < l.allocated);
    return true;
}

pub export fn PyList_Append(o: *Object, v: *Object) c_int {
    const b = api.enter();
    if (!isShape(b, o, .list)) {
        badCall(b);
        return -1;
    }
    if (b.heap.header(o).kind == .mirror) {
        if (helperVoid("list_append", &.{ o, v }) < 0) return -1;
        return if (convert.syncList(b, o)) 0 else -1;
    }
    const l: *abi.List = @ptrCast(o);
    if (!grow(b, l)) {
        _ = noMemory(b);
        return -1;
    }
    convert.incref(v);
    l.items.?[@intCast(l.base.size)] = v;
    l.base.size += 1;
    return 0;
}

/// Run a list method of the guest on `o`, which crosses first, then read the items again.
fn listMethod(o: *Object, name: []const u8, extra: []const *Object) c_int {
    const b = api.enter();
    if (!isShape(b, o, .list)) {
        badCall(b);
        return -1;
    }
    var args: [3]*Object = undefined;
    args[0] = o;
    for (extra, 1..) |e, i| args[i] = e;
    if (helperVoid(name, args[0 .. 1 + extra.len]) < 0) return -1;
    if (b.heap.header(o).kind != .mirror) return 0;
    return if (convert.syncList(b, o)) 0 else -1;
}

pub export fn PyList_Insert(o: *Object, i: Ssize, v: *Object) c_int {
    const at = api_num.PyLong_FromSsize_t(i) orelse return -1;
    defer convert.decref(at);
    return listMethod(o, "list_insert", &.{ at, v });
}

pub export fn PyList_Sort(o: *Object) c_int {
    return listMethod(o, "list_sort", &.{});
}

pub export fn PyList_Reverse(o: *Object) c_int {
    return listMethod(o, "list_reverse", &.{});
}

pub export fn PyList_Extend(o: *Object, iterable: *Object) c_int {
    return listMethod(o, "list_extend", &.{iterable});
}

pub export fn PyList_Clear(o: *Object) c_int {
    return listMethod(o, "list_clear", &.{});
}

pub export fn PyList_GetSlice(o: *Object, low: Ssize, high: Ssize) ?*Object {
    const lo = api_num.PyLong_FromSsize_t(low) orelse return null;
    defer convert.decref(lo);
    const hi = api_num.PyLong_FromSsize_t(high) orelse return null;
    defer convert.decref(hi);
    return helper("get_slice", &.{ o, lo, hi });
}

pub export fn PyList_SetSlice(o: *Object, low: Ssize, high: Ssize, v: ?*Object) c_int {
    const lo = api_num.PyLong_FromSsize_t(low) orelse return -1;
    defer convert.decref(lo);
    const hi = api_num.PyLong_FromSsize_t(high) orelse return -1;
    defer convert.decref(hi);
    return listMethod(o, "set_slice", &.{ lo, hi, v orelse convert.none() });
}

pub export fn PyList_AsTuple(o: *Object) ?*Object {
    return helper("tuple", &.{o});
}

/// A new guest dict, through its mirror.
pub export fn PyDict_New() ?*Object {
    const b = api.enter();
    const d = bridge.guest(b, {}, struct {
        fn f(_: void, br: *Bridge) Err!Value {
            return coll.newDict(br.vm, 0);
        }
    }.f) orelse return null;
    return convert.toC(b, d);
}

/// Store `v` under `key`. The dict holds the mirror of `v` from then on, as CPython's dict
/// holds its value, so C may keep the pointer after its own reference ends.
pub export fn PyDict_SetItem(d: *Object, key: *Object, v: *Object) c_int {
    if (helperVoid("setitem", &.{ d, key, v }) < 0) return -1;
    return hold(d, v);
}

/// Keep the mirror `v` alive while the dict mirror `d` lives, as the dict holds the value:
/// 0, or -1 with MemoryError set.
fn hold(d: *Object, v: *Object) c_int {
    const b = bridge.get();
    if (!b.heap.contains(v) or b.heap.header(v).kind != .mirror) return 0;
    convert.incref(v);
    if (!convert.lend(b, d, v)) {
        convert.decref(v);
        _ = noMemory(b);
        return -1;
    }
    return 0;
}

pub export fn PyDict_SetItemString(d: *Object, key: [*:0]const u8, v: *Object) c_int {
    const k = api_str.PyUnicode_FromString(key) orelse return -1;
    defer convert.decref(k);
    return PyDict_SetItem(d, k, v);
}

pub export fn PyDict_DelItem(d: *Object, key: *Object) c_int {
    return helperVoid("delitem", &.{ d, key });
}

pub export fn PyDict_DelItemString(d: *Object, key: [*:0]const u8) c_int {
    const k = api_str.PyUnicode_FromString(key) orelse return -1;
    defer convert.decref(k);
    return PyDict_DelItem(d, k);
}

/// 1 and a new reference to the value of `key`, 0 when it is missing, or -1 with the
/// error indicator set.
pub export fn PyDict_GetItemRef(d: *Object, key: *Object, result: *?*Object) c_int {
    result.* = null;
    const r = helper("dict_get", &.{ d, key }) orelse return -1;
    const b = bridge.get();
    if (isMissing(b, r)) {
        convert.decref(r);
        return 0;
    }
    result.* = r;
    return 1;
}

fn isMissing(b: *Bridge, o: *Object) bool {
    const missing = bridge.guest(b, {}, struct {
        fn f(_: void, br: *Bridge) Err!Value {
            return bridge.helperValue(br, "missing");
        }
    }.f) orelse return false;
    const v = api.value(b, o) orelse return false;
    return v == missing;
}

pub export fn PyDict_GetItemStringRef(d: *Object, key: [*:0]const u8, result: *?*Object) c_int {
    result.* = null;
    const k = api_str.PyUnicode_FromString(key) orelse return -1;
    defer convert.decref(k);
    return PyDict_GetItemRef(d, k, result);
}

/// The value of `key`, which the dict lends, or null with an exception set.
pub export fn PyDict_GetItemWithError(d: *Object, key: *Object) ?*Object {
    var r: ?*Object = null;
    if (PyDict_GetItemRef(d, key, &r) <= 0) return null;
    const b = bridge.get();
    if (!convert.lend(b, d, r.?)) return noMemory(b);
    return r;
}

/// The value of `key`, which the dict lends, or null with no exception set.
pub export fn PyDict_GetItem(d: *Object, key: *Object) ?*Object {
    const r = PyDict_GetItemWithError(d, key);
    if (r == null) api.PyErr_Clear();
    return r;
}

pub export fn PyDict_GetItemString(d: *Object, key: [*:0]const u8) ?*Object {
    const k = api_str.PyUnicode_FromString(key) orelse {
        api.PyErr_Clear();
        return null;
    };
    defer convert.decref(k);
    return PyDict_GetItem(d, k);
}

pub export fn PyDict_Contains(d: *Object, key: *Object) c_int {
    return helperBool("contains", &.{ d, key });
}

pub export fn PyDict_ContainsString(d: *Object, key: [*:0]const u8) c_int {
    const k = api_str.PyUnicode_FromString(key) orelse return -1;
    defer convert.decref(k);
    return PyDict_Contains(d, k);
}

pub export fn PyDict_Size(d: *Object) Ssize {
    return api_object.PyObject_Size(d);
}

pub export fn PyDict_Copy(d: *Object) ?*Object {
    return helper("dict", &.{d});
}

pub export fn PyDict_Clear(d: *Object) void {
    _ = helperVoid("dict_clear", &.{d});
}

pub export fn PyDict_Keys(d: *Object) ?*Object {
    return helper("dict_keys", &.{d});
}

pub export fn PyDict_Values(d: *Object) ?*Object {
    return helper("dict_values", &.{d});
}

pub export fn PyDict_Items(d: *Object) ?*Object {
    return helper("dict_items", &.{d});
}

pub export fn PyDict_Update(d: *Object, other: *Object) c_int {
    return helperVoid("dict_update", &.{ d, other });
}

pub export fn PyDict_Merge(d: *Object, other: *Object, override: c_int) c_int {
    const o = convert.boolean(override != 0);
    return helperVoid("dict_merge", &.{ d, other, o });
}

pub export fn PyDict_SetDefault(d: *Object, key: *Object, v: *Object) ?*Object {
    const r = helper("setdefault", &.{ d, key, v }) orelse return null;
    const b = bridge.get();
    if (!convert.lend(b, d, r)) return noMemory(b);
    return r;
}

pub export fn PyDict_SetDefaultRef(d: *Object, key: *Object, v: *Object, result: ?*?*Object) c_int {
    const had = PyDict_Contains(d, key);
    if (had < 0) return -1;
    const r = helper("setdefault", &.{ d, key, v }) orelse return -1;
    if (hold(d, r) < 0) {
        convert.decref(r);
        return -1;
    }
    if (result) |out| out.* = r else convert.decref(r);
    return had;
}

/// The entry at `pos` or later, whose key and value the dict lends.
const NextCtx = struct { d: *Object, pos: u32 };
const Found = struct { key: Value, value: Value, next: u32 };

fn nextEntry(ctx: NextCtx, b: *Bridge) Err!?Found {
    const v = try convert.fromC(b, ctx.d);
    if (!v.isRef() or b.vm.heap.kind(v.asRef()) != .dict) return null;
    const e = coll.dictEntryAt(b.vm, v.asRef(), ctx.pos) orelse return null;
    return .{ .key = e[0].key, .value = e[0].value, .next = e[1] };
}

pub export fn PyDict_Next(d: *Object, pos: *Ssize, key: ?*?*Object, value: ?*?*Object) c_int {
    const b = api.enter();
    if (pos.* < 0) return 0;
    const found = bridge.guest(b, NextCtx{ .d = d, .pos = @intCast(pos.*) }, nextEntry) orelse {
        api.PyErr_Clear();
        return 0;
    };
    const f = found orelse return 0;
    const k = convert.toC(b, f.key) orelse return 0;
    if (!convert.lend(b, d, k)) return 0;
    const v = convert.toC(b, f.value) orelse return 0;
    if (!convert.lend(b, d, v)) return 0;
    if (key) |out| out.* = k;
    if (value) |out| out.* = v;
    pos.* = @intCast(f.next);
    return 1;
}

const SetAddCtx = struct { s: *Object, key: *Object };

fn frozensetAdd(ctx: SetAddCtx, b: *Bridge) Err!void {
    const set = try convert.fromC(b, ctx.s);
    assert(set.isRef());
    assert(b.vm.heap.kind(set.asRef()) == .frozenset);
    const key = try convert.fromC(b, ctx.key);
    // A key whose class defines __hash__ in Python takes a call that C cannot make here.
    const hash = try ops.hashOf(b.vm, key) orelse
        return b.vm.typeError("frozenset item needs a built-in hash", .{});
    try coll.setAddHashed(b.vm, set.asRef(), key, hash);
}

/// Add `key` to the frozenset `s` in place: 0, or -1 with the error set. C builds a
/// frozenset this way before any other code sees it, as CPython's PySet_Add allows.
pub export fn zembed_frozenset_add(set: *Object, key: *Object) c_int {
    const b = api.enter();
    bridge.guest(b, SetAddCtx{ .s = set, .key = key }, frozensetAdd) orelse return -1;
    return 0;
}

pub export fn PyDictProxy_New(d: *Object) ?*Object {
    return helper("mappingproxy", &.{d});
}

pub export fn PySequence_Check(o: *Object) c_int {
    if (o.ty == &s.PyDict_Type) return 0;
    // A C type is a sequence by its `sq_item` slot alone, so numpy reads a dtype, which has
    // only `mp_subscript`, as a scalar, as CPython does.
    if (cSlots(o)) |ty| return @intFromBool(if (ty.as_sequence) |q| q.item != null else false);
    const r = helperBool("is_sequence", &.{o});
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

/// The type of `o` when C defined it, whose slots then answer the protocol checks.
fn cSlots(o: *Object) ?*abi.Type {
    const ty = o.ty orelse return null;
    if (!types.isCType(bridge.get(), ty)) return null;
    assert(ty != &s.PyDict_Type);
    return ty;
}

pub export fn PySequence_Size(o: *Object) Ssize {
    return api_object.PyObject_Size(o);
}

pub export fn PySequence_Length(o: *Object) Ssize {
    return api_object.PyObject_Size(o);
}

/// A new int of `i`, for helpers that index.
fn index(i: Ssize) ?*Object {
    return api_num.PyLong_FromSsize_t(i);
}

pub export fn PySequence_GetItem(o: *Object, i: Ssize) ?*Object {
    const at = index(i) orelse return null;
    defer convert.decref(at);
    return helper("getitem", &.{ o, at });
}

pub export fn PySequence_SetItem(o: *Object, i: Ssize, v: *Object) c_int {
    const at = index(i) orelse return -1;
    defer convert.decref(at);
    if (helperVoid("setitem", &.{ o, at, v }) < 0) return -1;
    return resync(o);
}

pub export fn PySequence_DelItem(o: *Object, i: Ssize) c_int {
    const at = index(i) orelse return -1;
    defer convert.decref(at);
    if (helperVoid("delitem", &.{ o, at }) < 0) return -1;
    return resync(o);
}

/// Read a list mirror's items again after the guest changed them.
fn resync(o: *Object) c_int {
    const b = bridge.get();
    if (!isShape(b, o, .list) or b.heap.header(o).kind != .mirror) return 0;
    return if (convert.syncList(b, o)) 0 else -1;
}

pub export fn PySequence_GetSlice(o: *Object, low: Ssize, high: Ssize) ?*Object {
    const lo = index(low) orelse return null;
    defer convert.decref(lo);
    const hi = index(high) orelse return null;
    defer convert.decref(hi);
    return helper("get_slice", &.{ o, lo, hi });
}

pub export fn PySequence_Concat(a: *Object, b: *Object) ?*Object {
    return helper("concat", &.{ a, b });
}

pub export fn PySequence_InPlaceConcat(a: *Object, b: *Object) ?*Object {
    const r = helper("iadd", &.{ a, b }) orelse return null;
    if (resync(a) < 0) return null;
    return r;
}

pub export fn PySequence_Repeat(o: *Object, n: Ssize) ?*Object {
    const k = index(n) orelse return null;
    defer convert.decref(k);
    return helper("repeat", &.{ o, k });
}

pub export fn PySequence_InPlaceRepeat(o: *Object, n: Ssize) ?*Object {
    const k = index(n) orelse return null;
    defer convert.decref(k);
    const r = helper("imul", &.{ o, k }) orelse return null;
    if (resync(o) < 0) return null;
    return r;
}

pub export fn PySequence_Contains(o: *Object, v: *Object) c_int {
    return helperBool("contains", &.{ o, v });
}

pub export fn PySequence_Index(o: *Object, v: *Object) Ssize {
    const r = helper("seq_index", &.{ o, v }) orelse return -1;
    defer convert.decref(r);
    return api_num.PyLong_AsSsize_t(r);
}

pub export fn PySequence_Count(o: *Object, v: *Object) Ssize {
    const r = helper("seq_count", &.{ o, v }) orelse return -1;
    defer convert.decref(r);
    return api_num.PyLong_AsSsize_t(r);
}

pub export fn PySequence_Tuple(o: *Object) ?*Object {
    if (o.ty == &s.PyTuple_Type) {
        convert.incref(o);
        return o;
    }
    return helper("tuple", &.{o});
}

pub export fn PySequence_List(o: *Object) ?*Object {
    return helper("list", &.{o});
}

/// The list or tuple `o`, or a new list of its items, so C may read `ob_item`.
pub export fn PySequence_Fast(o: *Object, msg: [*:0]const u8) ?*Object {
    if (o.ty == &s.PyTuple_Type or o.ty == &s.PyList_Type) {
        const b = api.enter();
        convert.incref(o);
        if (o.ty == &s.PyList_Type and b.heap.header(o).kind == .mirror and !convert.syncList(b, o)) {
            convert.decref(o);
            return noMemory(b);
        }
        return o;
    }
    const r = helper("list", &.{o});
    if (r == null) {
        const b = bridge.get();
        api.PyErr_Clear();
        api.raise(b, .TypeError, std.mem.span(msg));
    }
    return r;
}

/// An iterator over `o[0]`, `o[1]` and on. It never calls `__iter__`, since a type's
/// `tp_iter` may return this iterator.
pub export fn PySeqIter_New(o: *Object) ?*Object {
    return helper("seq_iter", &.{o});
}

pub export fn PyMapping_Check(o: *Object) c_int {
    if (cSlots(o)) |ty| return @intFromBool(if (ty.as_mapping) |m| m.subscript != null else false);
    const r = helperBool("is_mapping", &.{o});
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

pub export fn PyMapping_Size(o: *Object) Ssize {
    return api_object.PyObject_Size(o);
}

pub export fn PyMapping_Keys(o: *Object) ?*Object {
    return helper("dict_keys", &.{o});
}

pub export fn PyMapping_Values(o: *Object) ?*Object {
    return helper("dict_values", &.{o});
}

pub export fn PyMapping_Items(o: *Object) ?*Object {
    return helper("dict_items", &.{o});
}

pub export fn PyMapping_HasKey(o: *Object, key: *Object) c_int {
    const r = helperBool("contains", &.{ o, key });
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

pub export fn PySlice_New(start: ?*Object, stop: ?*Object, step: ?*Object) ?*Object {
    const n = convert.none();
    return helper("slice_", &.{ start orelse n, stop orelse n, step orelse n });
}

/// Read a slice's bounds as indices clamped to `Py_ssize_t`, as CPython's `PySlice_Unpack`.
pub export fn PySlice_Unpack(slice: *Object, start: *Ssize, stop: *Ssize, step: *Ssize) c_int {
    const t = helper("slice_unpack", &.{slice}) orelse return -1;
    defer convert.decref(t);
    const b = bridge.get();
    assert(isShape(b, t, .tuple));
    const items = convert.tupleItems(t);
    assert(items.len == 3);
    start.* = api_num.PyLong_AsSsize_t(items[0].?);
    stop.* = api_num.PyLong_AsSsize_t(items[1].?);
    step.* = api_num.PyLong_AsSsize_t(items[2].?);
    return 0;
}

/// Clamp unpacked bounds to a sequence of `length` and return the slice's length.
pub export fn PySlice_AdjustIndices(length: Ssize, start: *Ssize, stop: *Ssize, step: Ssize) Ssize {
    assert(step != 0);
    assert(length >= 0);
    const lower: Ssize = if (step < 0) -1 else 0;
    const upper: Ssize = if (step < 0) length - 1 else length;
    inline for (.{ start, stop }) |p| {
        if (p.* < 0) {
            p.* += length;
            if (p.* < 0) p.* = lower;
        } else if (p.* >= length) p.* = upper;
    }
    if (step < 0) {
        if (stop.* < start.*) return @divTrunc(start.* - stop.* - 1, -step) + 1;
        return 0;
    }
    if (start.* < stop.*) return @divTrunc(stop.* - start.* - 1, step) + 1;
    return 0;
}

pub export fn PySlice_GetIndicesEx(
    slice: *Object,
    length: Ssize,
    start: *Ssize,
    stop: *Ssize,
    step: *Ssize,
    slicelength: *Ssize,
) c_int {
    if (PySlice_Unpack(slice, start, stop, step) < 0) {
        slicelength.* = 0;
        return -1;
    }
    slicelength.* = PySlice_AdjustIndices(length, start, stop, step.*);
    return 0;
}
