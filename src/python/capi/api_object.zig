//! The object protocol of the C API: attributes, calls, comparison, items and iteration.
//! Each function runs the operation in the guest through a helper of `helpers.py`, so C
//! sees the same semantics as Python code.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const object = @import("../object.zig");
const abi = @import("abi.zig");
const cast = @import("cast.zig");
const cheap = @import("cheap.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const types = @import("types.zig");
const api = @import("api.zig");
const api_str = @import("api_str.zig");
const api_seq = @import("api_seq.zig");

const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;
const Ssize = abi.Ssize;

pub fn helper(name: []const u8, args: []const *Object) ?*Object {
    return bridge.callHelper(api.enter(), name, args);
}

/// The truth of a helper's result: 1, 0, or -1 with the error indicator set.
pub fn helperBool(name: []const u8, args: []const *Object) c_int {
    const r = helper(name, args) orelse return -1;
    defer convert.decref(r);
    return @intFromBool(r == convert.boolean(true));
}

/// A helper called for its effect: 0, or -1 with the error indicator set.
pub fn helperVoid(name: []const u8, args: []const *Object) c_int {
    const r = helper(name, args) orelse return -1;
    convert.decref(r);
    return 0;
}

fn cstr(p: [*:0]const u8) ?*Object {
    return api_str.PyUnicode_FromString(p);
}

pub export fn PyObject_GetAttr(o: *Object, name: *Object) ?*Object {
    return helper("getattr", &.{ o, name });
}

pub export fn PyObject_GetAttrString(o: *Object, name: [*:0]const u8) ?*Object {
    const n = cstr(name) orelse return null;
    defer convert.decref(n);
    return PyObject_GetAttr(o, n);
}

pub export fn PyObject_SetAttr(o: *Object, name: *Object, v: ?*Object) c_int {
    const p = v orelse return helperVoid("delattr", &.{ o, name });
    return helperVoid("setattr", &.{ o, name, p });
}

pub export fn PyObject_SetAttrString(o: *Object, name: [*:0]const u8, v: ?*Object) c_int {
    const n = cstr(name) orelse return -1;
    defer convert.decref(n);
    return PyObject_SetAttr(o, n, v);
}

pub export fn PyObject_DelAttr(o: *Object, name: *Object) c_int {
    return PyObject_SetAttr(o, name, null);
}

pub export fn PyObject_DelAttrString(o: *Object, name: [*:0]const u8) c_int {
    return PyObject_SetAttrString(o, name, null);
}

pub export fn PyObject_HasAttr(o: *Object, name: *Object) c_int {
    const r = helperBool("hasattr", &.{ o, name });
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

pub export fn PyObject_HasAttrString(o: *Object, name: [*:0]const u8) c_int {
    const n = cstr(name) orelse {
        api.PyErr_Clear();
        return 0;
    };
    defer convert.decref(n);
    return PyObject_HasAttr(o, n);
}

pub export fn PyObject_HasAttrWithError(o: *Object, name: *Object) c_int {
    return helperBool("hasattr", &.{ o, name });
}

/// 1 and the attribute, 0 and NULL when it is missing, or -1 with the indicator set.
pub export fn PyObject_GetOptionalAttr(o: *Object, name: *Object, result: *?*Object) c_int {
    result.* = PyObject_GetAttr(o, name);
    if (result.* != null) return 1;
    const b = bridge.get();
    const e = b.value(bridge.error_slot);
    if (object.isInstance(b.vm, e, b.vm.class(.AttributeError))) {
        api.PyErr_Clear();
        return 0;
    }
    return -1;
}

pub export fn PyObject_GetOptionalAttrString(o: *Object, name: [*:0]const u8, result: *?*Object) c_int {
    const n = cstr(name) orelse return -1;
    defer convert.decref(n);
    return PyObject_GetOptionalAttr(o, n, result);
}

pub export fn PyObject_GenericGetAttr(o: *Object, name: *Object) ?*Object {
    return helper("generic_getattr", &.{ o, name });
}

pub export fn PyObject_GenericSetAttr(o: *Object, name: *Object, v: ?*Object) c_int {
    const p = v orelse return helperVoid("generic_delattr", &.{ o, name });
    return helperVoid("generic_setattr", &.{ o, name, p });
}

/// The instance dict of `o`, created on first read. It reads the guest twin's dict without
/// a lookup, since a type's `__dict__` getset that calls this would otherwise call itself.
pub export fn PyObject_GenericGetDict(o: *Object, context: ?*anyopaque) ?*Object {
    _ = context;
    const b = api.enter();
    const d = bridge.guest(b, o, struct {
        fn f(c: *Object, br: *Bridge) vm_mod.Err!Value {
            const v = try convert.fromC(br, c);
            const dict = try object.ensureDict(br.vm, v) orelse {
                const shown = object.typeName(br.vm, v);
                return br.vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '__dict__'", .{shown});
            };
            assert(dict != 0);
            return .ref(dict);
        }
    }.f) orelse return null;
    return convert.toC(b, d);
}

pub export fn PyObject_Repr(o: *Object) ?*Object {
    return helper("repr", &.{o});
}

pub export fn PyObject_Str(o: *Object) ?*Object {
    return helper("str", &.{o});
}

pub export fn PyObject_ASCII(o: *Object) ?*Object {
    return helper("ascii", &.{o});
}

pub export fn PyObject_Bytes(o: *Object) ?*Object {
    return helper("bytes", &.{o});
}

pub export fn PyObject_Format(o: *Object, spec: ?*Object) ?*Object {
    const sp = spec orelse return helper("format", &.{o});
    return helper("format", &.{ o, sp });
}

pub export fn PyObject_Hash(o: *Object) Ssize {
    const r = helper("hash", &.{o}) orelse return -1;
    defer convert.decref(r);
    const full = @import("api_num.zig").PyLong_AsLongLong(r);
    if (full == -1 and api.PyErr_Occurred() != null) return -1;
    // The guest hashes in 64 bits. A 32-bit `Py_hash_t` keeps the low half, so every hash
    // C reads fits it, and -1 stays the error value.
    const h: Ssize = @truncate(full);
    return if (h == -1) -2 else h;
}

pub export fn PyObject_HashNotImplemented(o: *Object) Ssize {
    const b = api.enter();
    api.raiseFmt(b, .TypeError, "unhashable type: '{s}'", .{std.mem.span(o.ty.?.name)});
    return -1;
}

pub export fn PyObject_IsTrue(o: *Object) c_int {
    if (o == convert.boolean(true)) return 1;
    if (o == convert.boolean(false) or o == convert.none()) return 0;
    return helperBool("truth", &.{o});
}

pub export fn PyObject_Not(o: *Object) c_int {
    const t = PyObject_IsTrue(o);
    return if (t < 0) t else 1 - t;
}

pub export fn PyObject_RichCompare(a: *Object, b: *Object, op: c_int) ?*Object {
    const o = @import("api_num.zig").PyLong_FromLong(op) orelse return null;
    defer convert.decref(o);
    return helper("compare", &.{ a, b, o });
}

pub export fn PyObject_RichCompareBool(a: *Object, b: *Object, op: c_int) c_int {
    // Identity implies equality, as CPython assumes.
    if (a == b and op == abi.cmp_eq) return 1;
    if (a == b and op == abi.cmp_ne) return 0;
    const r = PyObject_RichCompare(a, b, op) orelse return -1;
    defer convert.decref(r);
    return PyObject_IsTrue(r);
}

pub export fn PyObject_Call(callable: *Object, args: ?*Object, kwargs: ?*Object) ?*Object {
    const b = api.enter();
    const items: []const *Object = if (args) |t| @ptrCast(convert.tupleItems(t)) else &.{};
    for (items) |item| _ = item;
    return bridge.callPython(b, callable, items, kwargs);
}

pub export fn PyObject_CallObject(callable: *Object, args: ?*Object) ?*Object {
    return PyObject_Call(callable, args, null);
}

pub export fn PyObject_CallNoArgs(callable: *Object) ?*Object {
    return bridge.callPython(api.enter(), callable, &.{}, null);
}

pub export fn PyObject_CallOneArg(callable: *Object, arg: *Object) ?*Object {
    return bridge.callPython(api.enter(), callable, &.{arg}, null);
}

const vectorcall_offset: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);

/// The keyword arguments of a vectorcall as a new dict, or null when it has none.
fn vectorKwargs(args: [*]const *Object, n: usize, kwnames: ?*Object, out: *?*Object) bool {
    const names = kwnames orelse return true;
    const d = api_seq.PyDict_New() orelse return false;
    for (convert.tupleItems(names), 0..) |name, i| {
        if (api_seq.PyDict_SetItem(d, name.?, args[n + i]) < 0) {
            convert.decref(d);
            return false;
        }
    }
    out.* = d;
    return true;
}

pub export fn PyObject_Vectorcall(callable: *Object, args: ?[*]const *Object, nargsf: usize, kwnames: ?*Object) ?*Object {
    const b = api.enter();
    const n = nargsf & ~vectorcall_offset;
    const argv: [*]const *Object = args orelse @ptrFromInt(@alignOf(*Object));
    var kw: ?*Object = null;
    if (!vectorKwargs(argv, n, kwnames, &kw)) return null;
    defer if (kw) |d| convert.decref(d);
    return bridge.callPython(b, callable, argv[0..n], kw);
}

pub export fn PyObject_VectorcallDict(callable: *Object, args: ?[*]const *Object, nargsf: usize, kwargs: ?*Object) ?*Object {
    const b = api.enter();
    const n = nargsf & ~vectorcall_offset;
    const argv: [*]const *Object = args orelse @ptrFromInt(@alignOf(*Object));
    return bridge.callPython(b, callable, argv[0..n], kwargs);
}

pub export fn PyObject_VectorcallMethod(name: *Object, args: [*]const *Object, nargsf: usize, kwnames: ?*Object) ?*Object {
    const n = nargsf & ~vectorcall_offset;
    assert(n >= 1);
    const method = PyObject_GetAttr(args[0], name) orelse return null;
    defer convert.decref(method);
    return PyObject_Vectorcall(method, args + 1, n - 1, kwnames);
}

const VectorcallFn = *const fn (*Object, [*]const *Object, usize, ?*Object) callconv(.c) ?*Object;

/// The widest call `PyVectorcall_Call` passes, positional and keyword arguments together.
const max_vector_args = 64;

/// Call the vectorcall function that `callable` stores at its type's offset, with the
/// arguments of a tuple and a dict. A type's `tp_call` is often this function, so it must
/// not call the object again through Python.
pub export fn PyVectorcall_Call(callable: *Object, tuple: *Object, kwargs: ?*Object) ?*Object {
    const b = api.enter();
    const ty = callable.ty.?;
    const offset = ty.vectorcall_offset;
    const base: [*]const u8 = @ptrCast(callable);
    const func: ?VectorcallFn = if (offset > 0)
        @as(*const ?VectorcallFn, @ptrCast(@alignCast(base + @as(usize, @intCast(offset))))).*
    else
        null;
    const f = func orelse {
        api.raise(b, .TypeError, "the object does not support vectorcall");
        return null;
    };
    const n: usize = @intCast(api_seq.PyTuple_Size(tuple));
    const nk: usize = if (kwargs) |d| @intCast(api_seq.PyDict_Size(d)) else 0;
    if (n + nk > max_vector_args) {
        api.raise(b, .SystemError, "a vectorcall passes too many arguments");
        return null;
    }
    var argv: [max_vector_args]*Object = undefined;
    for (argv[0..n], 0..) |*slot, i| slot.* = api_seq.PyTuple_GetItem(tuple, @intCast(i)) orelse return null;
    if (nk == 0) return cast.call(VectorcallFn, f, .{ callable, &argv, n, null });
    const names = api_seq.PyTuple_New(@intCast(nk)) orelse return null;
    defer convert.decref(names);
    var pos: Ssize = 0;
    var k: ?*Object = null;
    var v: ?*Object = null;
    var i: usize = 0;
    while (i < nk and api_seq.PyDict_Next(kwargs.?, &pos, &k, &v) != 0) : (i += 1) {
        convert.incref(k.?);
        _ = api_seq.PyTuple_SetItem(names, @intCast(i), k.?);
        argv[n + i] = v.?;
    }
    assert(i == nk);
    return cast.call(VectorcallFn, f, .{ callable, &argv, n, names });
}

pub export fn PyObject_Type(o: *Object) ?*Object {
    const t: *Object = @ptrCast(o.ty.?);
    convert.incref(t);
    return t;
}

pub export fn PyObject_Size(o: *Object) Ssize {
    const r = helper("len", &.{o}) orelse return -1;
    defer convert.decref(r);
    return @import("api_num.zig").PyLong_AsSsize_t(r);
}

pub export fn PyObject_Length(o: *Object) Ssize {
    return PyObject_Size(o);
}

pub export fn PyObject_LengthHint(o: *Object, default: Ssize) Ssize {
    const d = @import("api_num.zig").PyLong_FromSsize_t(default) orelse return -1;
    defer convert.decref(d);
    const r = helper("length_hint", &.{ o, d }) orelse return -1;
    defer convert.decref(r);
    return @import("api_num.zig").PyLong_AsSsize_t(r);
}

pub export fn PyObject_GetItem(o: *Object, key: *Object) ?*Object {
    return helper("getitem", &.{ o, key });
}

pub export fn PyObject_SetItem(o: *Object, key: *Object, v: *Object) c_int {
    return helperVoid("setitem", &.{ o, key, v });
}

pub export fn PyObject_DelItem(o: *Object, key: *Object) c_int {
    return helperVoid("delitem", &.{ o, key });
}

pub export fn PyMapping_GetItemString(o: *Object, key: [*:0]const u8) ?*Object {
    const k = cstr(key) orelse return null;
    defer convert.decref(k);
    return PyObject_GetItem(o, k);
}

pub export fn PyObject_GetIter(o: *Object) ?*Object {
    return helper("iter", &.{o});
}

pub export fn PyObject_SelfIter(o: *Object) ?*Object {
    convert.incref(o);
    return o;
}

/// The next item, or NULL with no exception set at the end of the iteration.
pub export fn PyIter_Next(it: *Object) ?*Object {
    const b = api.enter();
    const r = helper("next_or_missing", &.{it}) orelse return null;
    const missing = bridge.guest(b, {}, struct {
        fn f(_: void, br: *Bridge) vm_mod.Err!Value {
            return bridge.helperValue(br, "missing");
        }
    }.f) orelse return null;
    const v = api.value(b, r) orelse return null;
    if (v == missing) {
        convert.decref(r);
        return null;
    }
    return r;
}

pub export fn PyIter_Check(o: *Object) c_int {
    const ty = o.ty orelse return 0;
    return @intFromBool(ty.iternext != null);
}

pub export fn PyObject_IsInstance(o: *Object, cls: *Object) c_int {
    return helperBool("isinstance", &.{ o, cls });
}

pub export fn PyObject_IsSubclass(o: *Object, cls: *Object) c_int {
    return helperBool("issubclass", &.{ o, cls });
}

pub export fn PyCallable_Check(o: *Object) c_int {
    const r = helperBool("callable", &.{o});
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

pub export fn PyObject_Dir(o: ?*Object) ?*Object {
    return helper("dir", &.{o orelse return null});
}

pub export fn PyObject_ClearWeakRefs(o: *Object) void {
    _ = o;
}

pub export fn PyEval_GetBuiltins() ?*Object {
    const b = api.enter();
    const d = bridge.callHelper(b, "builtins", &.{}) orelse return null;
    // The builtins live as long as the machine, so the borrowed result stays valid.
    if (b.heap.contains(d)) {
        const hd = b.heap.header(d);
        if (hd.flags & cheap.immortal == 0) {
            hd.flags |= cheap.immortal;
            return d;
        }
    }
    convert.decref(d);
    return d;
}

pub export fn PySys_GetObject(name: [*:0]const u8) ?*Object {
    const n = cstr(name) orelse return null;
    defer convert.decref(n);
    const r = helper("sys_get", &.{n}) orelse return null;
    if (r == convert.none()) return null;
    // `sys` keeps its attributes, and the mirror table keeps one mirror per object, so the
    // borrowed result stays valid while `sys` holds it.
    const b = bridge.get();
    if (b.heap.contains(r)) {
        const hd = b.heap.header(r);
        if (hd.flags & cheap.borrowed == 0) {
            hd.flags |= cheap.borrowed;
            return r;
        }
    }
    convert.decref(r);
    return r;
}

pub export fn Py_EnterRecursiveCall(where: [*:0]const u8) c_int {
    _ = where;
    return 0;
}

pub export fn Py_LeaveRecursiveCall() void {}

pub export fn Py_IsInitialized() c_int {
    return 1;
}

pub export fn PyGILState_Ensure() c_int {
    return 1;
}

pub export fn PyGILState_Release(state: c_int) void {
    _ = state;
}

pub export fn PyGILState_Check() c_int {
    return 1;
}

/// The one interpreter's state, which C compares by address only.
var interp_state: [64]usize = @splat(0);

/// The one thread's state. C reads `interp` from it, as `PyThreadState_Get()->interp`, and
/// expects the main interpreter there.
const ThreadState = extern struct {
    prev: ?*anyopaque = null,
    next: ?*anyopaque = null,
    interp: *anyopaque,
    rest: [61]usize = @splat(0),
};

var thread_state: ThreadState = .{ .interp = &interp_state };

pub export fn PyEval_SaveThread() ?*anyopaque {
    return &thread_state;
}

pub export fn PyEval_RestoreThread(state: ?*anyopaque) void {
    _ = state;
}

pub export fn PyThreadState_Get() ?*anyopaque {
    return &thread_state;
}

pub export fn PyInterpreterState_Get() ?*anyopaque {
    return &interp_state;
}

pub export fn PyInterpreterState_Main() ?*anyopaque {
    return &interp_state;
}

pub export fn PyMutex_Lock(m: *u8) void {
    m.* = 1;
}

pub export fn PyMutex_Unlock(m: *u8) void {
    m.* = 0;
}

comptime {
    _ = types;
}
