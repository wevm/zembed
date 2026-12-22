//! The C API's core functions as C symbols: reference counts, memory, the error indicator,
//! objects C allocates, modules and extension init. Every function charges one unit of
//! fuel (PY-001, Fuel). The protocols on numbers, sequences, mappings and strings live in
//! the other `api_*.zig` files.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const object = @import("../object.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const abi = @import("abi.zig");
const cast = @import("cast.zig");
const cheap = @import("cheap.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const types = @import("types.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;
const Ssize = abi.Ssize;
const s = convert.s;

comptime {
    _ = @import("api_object.zig");
    _ = @import("api_num.zig");
    _ = @import("api_seq.zig");
    _ = @import("api_str.zig");
    _ = @import("api_buffer.zig");
}

/// The current bridge, after one unit of fuel for the call.
pub fn enter() *Bridge {
    const b = bridge.get();
    b.charge(1);
    return b;
}

/// Raise `cls(msg)` into the error indicator.
pub fn raise(b: *Bridge, cls: vm_mod.Cls, msg: []const u8) void {
    const Ctx = struct { cls: vm_mod.Cls, msg: []const u8 };
    _ = bridge.guest(b, Ctx{ .cls = cls, .msg = msg }, struct {
        fn f(ctx: Ctx, br: *Bridge) Err!void {
            return br.vm.raiseMsg(ctx.cls, ctx.msg);
        }
    }.f);
}

/// Raise with a formatted message.
pub fn raiseFmt(b: *Bridge, cls: vm_mod.Cls, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    raise(b, cls, msg);
}

/// The guest value of `o` inside C, or null with the error indicator set.
pub fn value(b: *Bridge, o: *Object) ?Value {
    return bridge.guest(b, o, struct {
        fn f(p: *Object, br: *Bridge) Err!Value {
            return convert.fromC(br, p);
        }
    }.f);
}

pub export fn Zembed_Charge(n: c_long) void {
    const b = bridge.get();
    b.charge(@intCast(@max(n, 0)));
}

pub export fn _Py_Dealloc(o: *Object) void {
    convert.dealloc(o);
}

pub export fn Py_IncRef(o: ?*Object) void {
    if (o) |p| convert.incref(p);
}

pub export fn Py_DecRef(o: ?*Object) void {
    if (o) |p| convert.decref(p);
}

pub export fn _Py_IncRef(o: *Object) void {
    convert.incref(o);
}

pub export fn _Py_DecRef(o: *Object) void {
    convert.decref(o);
}

/// `zembed_mirror_dealloc`: the deallocator of mirrors and of objects C built.
pub export fn zembed_mirror_dealloc(o: *Object) void {
    convert.deallocMirror(bridge.get(), o);
}

/// The deallocator a C type without its own takes: free the object through its type.
pub export fn zembed_instance_dealloc(o: *Object) void {
    const ty = o.ty.?;
    if (ty.free) |f| cast.call(@TypeOf(f), f, .{o}) else PyObject_Free(o);
    if (ty.flags & abi.tpflags_heaptype != 0) convert.decref(@ptrCast(ty));
}

fn alloc(n: usize, zero: bool) ?*anyopaque {
    const b = bridge.get();
    const p = b.heap.alloc(@max(n, 1)) orelse return null;
    if (zero) @memset(p[0..n], 0);
    return p;
}

fn realloc(p: ?*anyopaque, n: usize) ?*anyopaque {
    const b = bridge.get();
    const old = p orelse return alloc(n, false);
    return @ptrCast(b.heap.realloc(old, @max(n, 1)));
}

/// Free C memory. A C instance with a twin leaves the mirror table too (law X3).
fn free(p: ?*anyopaque) void {
    const old = p orelse return;
    const b = bridge.get();
    const hd = b.heap.header(old);
    if (hd.kind == .instance and hd.handle != 0) {
        b.freeHandle(hd.handle);
        hd.handle = 0;
    }
    b.heap.free(old);
}

/// The heap of C that runs outside every machine: constructors of C++ globals, which a
/// native host runs as it loads and a wasm host as it instantiates, and their destructors
/// at exit. It belongs to the process, so a spin lock serializes it: a machine on another
/// thread may free a global's block.
const Process = struct {
    const size = 1 << 20;
    var buffer: [size]u8 align(16) = @splat(0);
    var heap: ?cheap.Heap = null;
    var lock: std.atomic.Value(bool) = .init(false);

    fn acquire() *cheap.Heap {
        while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        if (heap == null) heap = .init(&buffer);
        assert(lock.load(.monotonic));
        return &heap.?;
    }

    fn release() void {
        assert(lock.load(.monotonic));
        lock.store(false, .release);
    }

    fn owns(p: *const anyopaque) bool {
        const a = @intFromPtr(p);
        const base = @intFromPtr(&buffer);
        return a >= base and a < base + size;
    }
};

pub export fn zembed_rt_alloc(size: usize, alignment: usize) ?*anyopaque {
    const b = bridge.running() orelse {
        const h = Process.acquire();
        defer Process.release();
        return h.allocAligned(@max(size, 1), @max(alignment, 1));
    };
    return b.heap.allocAligned(@max(size, 1), @max(alignment, 1));
}

pub export fn zembed_rt_realloc(p: ?*anyopaque, size: usize) ?*anyopaque {
    const old = p orelse return zembed_rt_alloc(size, 16);
    if (Process.owns(old)) {
        const h = Process.acquire();
        defer Process.release();
        return @ptrCast(h.realloc(old, @max(size, 1)));
    }
    if (bridge.running() == null) return null;
    return realloc(p, size);
}

/// Free a block of either heap. A machine's block freed outside its C calls, by a global's
/// destructor at exit, leaks with its machine's buffer.
pub export fn zembed_rt_free(p: ?*anyopaque) void {
    const old = p orelse return;
    if (Process.owns(old)) {
        const h = Process.acquire();
        defer Process.release();
        return h.free(old);
    }
    if (bridge.running() == null) return;
    free(old);
}

pub export fn PyMem_Malloc(n: usize) ?*anyopaque {
    return alloc(n, false);
}

pub export fn PyMem_Calloc(count: usize, size: usize) ?*anyopaque {
    const n = std.math.mul(usize, count, size) catch return null;
    return alloc(n, true);
}

pub export fn PyMem_Realloc(p: ?*anyopaque, n: usize) ?*anyopaque {
    return realloc(p, n);
}

pub export fn PyMem_Free(p: ?*anyopaque) void {
    free(p);
}

pub export fn PyMem_RawMalloc(n: usize) ?*anyopaque {
    return alloc(n, false);
}

pub export fn PyMem_RawCalloc(count: usize, size: usize) ?*anyopaque {
    return PyMem_Calloc(count, size);
}

pub export fn PyMem_RawRealloc(p: ?*anyopaque, n: usize) ?*anyopaque {
    return realloc(p, n);
}

pub export fn PyMem_RawFree(p: ?*anyopaque) void {
    free(p);
}

pub export fn PyObject_Malloc(n: usize) ?*anyopaque {
    return alloc(n, false);
}

pub export fn PyObject_Calloc(count: usize, size: usize) ?*anyopaque {
    return PyMem_Calloc(count, size);
}

pub export fn PyObject_Realloc(p: ?*anyopaque, n: usize) ?*anyopaque {
    return realloc(p, n);
}

pub export fn PyObject_Free(p: ?*anyopaque) void {
    free(p);
}

pub export fn PyObject_GC_Del(p: ?*anyopaque) void {
    free(p);
}

pub export fn PyObject_GC_Track(p: ?*anyopaque) void {
    _ = p;
}

pub export fn PyObject_GC_UnTrack(p: ?*anyopaque) void {
    _ = p;
}

pub export fn PyObject_GC_IsTracked(p: ?*anyopaque) c_int {
    _ = p;
    return 0;
}

pub export fn PyTraceMalloc_Track(domain: c_uint, ptr: usize, size: usize) c_int {
    _ = domain;
    _ = ptr;
    _ = size;
    return 0;
}

pub export fn PyTraceMalloc_Untrack(domain: c_uint, ptr: usize) c_int {
    _ = domain;
    _ = ptr;
    return 0;
}

/// Mark C memory as an instance of `ty`, whose twin the first crossing makes.
fn initObject(o: *Object, ty: *abi.Type) void {
    o.refcnt = 1;
    o.ty = ty;
    if (ty.flags & abi.tpflags_heaptype != 0) convert.incref(@ptrCast(ty));
    const b = bridge.get();
    if (b.heap.contains(o)) {
        const hd = b.heap.header(o);
        hd.kind = .instance;
        hd.handle = 0;
    }
}

pub export fn PyObject_Init(o: ?*Object, ty: *abi.Type) ?*Object {
    const p = o orelse return PyErr_NoMemory();
    initObject(p, ty);
    return p;
}

pub export fn PyObject_InitVar(o: ?*abi.VarObject, ty: *abi.Type, n: Ssize) ?*abi.VarObject {
    const p = o orelse return @ptrCast(PyErr_NoMemory());
    initObject(&p.base, ty);
    p.size = n;
    return p;
}

pub export fn _PyObject_New(ty: *abi.Type) ?*Object {
    const p: ?*Object = @ptrCast(@alignCast(alloc(@intCast(ty.basicsize), false)));
    return PyObject_Init(p, ty);
}

pub export fn _PyObject_NewVar(ty: *abi.Type, n: Ssize) ?*abi.VarObject {
    const size: usize = @intCast(ty.basicsize + n * ty.itemsize);
    const p: ?*abi.VarObject = @ptrCast(@alignCast(alloc(size, false)));
    return PyObject_InitVar(p, ty, n);
}

pub export fn _PyObject_GC_New(ty: *abi.Type) ?*Object {
    return _PyObject_New(ty);
}

pub export fn _PyObject_GC_NewVar(ty: *abi.Type, n: Ssize) ?*abi.VarObject {
    return _PyObject_NewVar(ty, n);
}

pub export fn PyType_GenericAlloc(ty: *abi.Type, n: Ssize) ?*Object {
    const size: usize = @intCast(ty.basicsize + (n + 1) * ty.itemsize);
    const p: *Object = @ptrCast(@alignCast(alloc(size, true) orelse return PyErr_NoMemory()));
    initObject(p, ty);
    if (ty.itemsize != 0) @as(*abi.VarObject, @ptrCast(p)).size = n;
    return p;
}

pub export fn PyType_GenericNew(ty: *abi.Type, args: ?*Object, kwargs: ?*Object) ?*Object {
    _ = args;
    _ = kwargs;
    const f = ty.alloc orelse return PyType_GenericAlloc(ty, 0);
    return cast.call(@TypeOf(f), f, .{ ty, @as(abi.Ssize, 0) });
}

pub export fn PyType_Ready(ty: *abi.Type) c_int {
    return types.ready(enter(), ty);
}

pub export fn PyType_GetFlags(ty: *abi.Type) c_ulong {
    return ty.flags;
}

pub export fn PyType_Modified(ty: *abi.Type) void {
    _ = ty;
}

pub export fn PyType_IsSubtype(a: *abi.Type, t: *abi.Type) c_int {
    var at: ?*abi.Type = a;
    var steps: u32 = 0;
    while (at) |cur| : (steps += 1) {
        if (cur == t) return 1;
        if (steps > 64) break;
        at = cur.base_type;
    }
    const b = bridge.get();
    const x = types.classValue(b, a) orelse return 0;
    const y = types.classValue(b, t) orelse return 0;
    return @intFromBool(object.isSubclass(b.vm, x.asRef(), y.asRef()));
}

// The error indicator.

pub export fn PyErr_Occurred() ?*Object {
    const b = bridge.get();
    const e = b.value(bridge.error_slot);
    if (e == .none) return null;
    return @ptrCast(types.typeOf(b, b.vm.heap.header(e.asRef()).cls));
}

pub export fn PyErr_Clear() void {
    bridge.setError(bridge.get(), .none);
}

pub export fn PyErr_NoMemory() ?*Object {
    const b = bridge.get();
    bridge.setError(b, b.vm.roots.memory_error);
    return null;
}

pub export fn PyErr_SetString(ty: *Object, msg: [*:0]const u8) void {
    const b = enter();
    const arg = PyUnicode_FromString(msg) orelse return;
    defer convert.decref(arg);
    setObject(b, ty, arg);
}

pub export fn PyErr_SetObject(ty: *Object, v: ?*Object) void {
    setObject(enter(), ty, v orelse convert.none());
}

pub export fn PyErr_SetNone(ty: *Object) void {
    setObject(enter(), ty, convert.none());
}

/// Set the indicator to `ty(v)`, or to `ty(*v)` for a tuple, as CPython creates it, or to `v`
/// when it already is an instance of `ty`.
fn setObject(b: *Bridge, ty: *Object, v: *Object) void {
    const vm = b.vm;
    const cls = value(b, ty) orelse return;
    const inst = value(b, v) orelse return;
    if (object.isClass(vm, cls) and object.isInstance(vm, inst, cls.asRef())) return bridge.setError(b, inst);
    const tuple = b.heap.contains(v) and convert.shapeOf(b.heap.header(v)) == .tuple;
    if (tuple) for (convert.tupleItems(v)) |item| assert(item != null);
    const args: []const *Object = if (v == convert.none())
        &.{}
    else if (tuple)
        @ptrCast(convert.tupleItems(v))
    else
        &.{v};
    const made = bridge.callPython(b, ty, args, null) orelse return;
    defer convert.decref(made);
    const e = value(b, made) orelse return;
    if (!object.isException(vm, e)) return raise(b, .TypeError, "exceptions must derive from BaseException");
    bridge.setError(b, e);
}

/// The indicator's exception as a new reference, cleared, or null.
fn takeError(b: *Bridge) ?*Object {
    const e = b.value(bridge.error_slot);
    if (e == .none) return null;
    b.setValue(bridge.error_slot, .none);
    return convert.toC(b, e);
}

pub export fn PyErr_Fetch(ty: *?*Object, v: *?*Object, tb: *?*Object) void {
    const b = enter();
    const e = takeError(b);
    v.* = e;
    tb.* = null;
    ty.* = null;
    if (e) |p| {
        ty.* = @ptrCast(p.ty);
        convert.incref(@ptrCast(p.ty.?));
    }
}

pub export fn PyErr_Restore(ty: ?*Object, v: ?*Object, tb: ?*Object) void {
    const b = enter();
    if (tb) |t| convert.decref(t);
    const t = ty orelse {
        if (v) |p| convert.decref(p);
        return PyErr_Clear();
    };
    setObject(b, t, v orelse convert.none());
    convert.decref(t);
    if (v) |p| convert.decref(p);
}

pub export fn PyErr_NormalizeException(ty: *?*Object, v: *?*Object, tb: *?*Object) void {
    _ = tb;
    const b = enter();
    const t = ty.* orelse return;
    if (v.*) |p| if (value(b, p)) |e| if (object.isException(b.vm, e)) return;
    const arg = v.* orelse convert.none();
    const made = bridge.callPython(b, t, if (arg == convert.none()) &.{} else &.{arg}, null) orelse return;
    if (v.*) |p| convert.decref(p);
    v.* = made;
}

pub export fn PyErr_GetRaisedException() ?*Object {
    return takeError(enter());
}

pub export fn PyErr_SetRaisedException(e: ?*Object) void {
    const b = enter();
    const p = e orelse return PyErr_Clear();
    defer convert.decref(p);
    bridge.setError(b, value(b, p) orelse return);
}

pub export fn PyErr_GetHandledException() ?*Object {
    const b = enter();
    const h = b.vm.roots.handled;
    if (h == .none) return null;
    return convert.toC(b, h);
}

/// Make `exc`, or none, the exception that `sys.exc_info` reports, as an `except` block
/// does. The guest's root holds the exception, so C keeps its reference.
pub export fn PyErr_SetHandledException(exc: ?*Object) void {
    const b = enter();
    const e = exc orelse {
        b.vm.roots.handled = .none;
        return;
    };
    const v = value(b, e) orelse return;
    b.vm.roots.handled = if (v == .none) .none else v;
}

pub export fn PyErr_GetExcInfo(ty: *?*Object, v: *?*Object, tb: *?*Object) void {
    const e = PyErr_GetHandledException();
    v.* = e;
    ty.* = null;
    tb.* = null;
    const p = e orelse return;
    const t: *Object = @ptrCast(p.ty.?);
    convert.incref(t);
    ty.* = t;
    tb.* = PyException_GetTraceback(p);
}

/// Set the handled exception from its value, as CPython 3.11 and later do. The type and
/// traceback follow from the value, and the call steals all three references.
pub export fn PyErr_SetExcInfo(ty: ?*Object, v: ?*Object, tb: ?*Object) void {
    PyErr_SetHandledException(v);
    if (ty) |t| convert.decref(t);
    if (v) |e| convert.decref(e);
    if (tb) |t| convert.decref(t);
}

/// Prepend an entry for `frame` to the raised exception's traceback, as CPython does. Cython's
/// limited API passes the frame of its `_getframe()` code, named after the C function and
/// its line. Its `__Pyx_GetException` then reads the traceback and releases it unchecked.
pub export fn PyTraceBack_Here(frame: ?*Object) c_int {
    const b = enter();
    const f = frame orelse return 0;
    bridge.guest(b, f, tracebackHere) orelse return -1;
    return 0;
}

fn tracebackHere(frame: *Object, b: *Bridge) Err!void {
    const vm = b.vm;
    const e = b.value(bridge.error_slot);
    if (e == .none or !object.isException(vm, e)) return;
    const f = value(b, frame) orelse return;
    if (!f.isRef() or vm.heap.kind(f.asRef()) != .frame) return;
    assert(e.isRef());
    assert(f.asRef() != 0);
    try object.addTraceback(vm, e, f.asRef());
}

pub export fn PyException_GetTraceback(e: *Object) ?*Object {
    const b = enter();
    const tb = getAttrString(b, e, "__traceback__") orelse return null;
    if (tb == convert.none()) {
        convert.decref(tb);
        return null;
    }
    return tb;
}

pub export fn PyErr_GivenExceptionMatches(given: ?*Object, exc: ?*Object) c_int {
    const b = enter();
    const g = given orelse return 0;
    const e = exc orelse return 0;
    const gv = value(b, g) orelse return 0;
    const ev = value(b, e) orelse return 0;
    return @intFromBool(matches(b.vm, gv, ev));
}

fn matches(vm: *Vm, given: Value, exc: Value) bool {
    const cls = if (object.isClass(vm, given)) given.asRef() else object.classOf(vm, given);
    if (exc.isRef() and vm.heap.kind(exc.asRef()) == .tuple) {
        for (object.tupleItems(vm, exc.asRef())) |item| {
            if (object.isClass(vm, item) and object.isSubclass(vm, cls, item.asRef())) return true;
        }
        return false;
    }
    if (!object.isClass(vm, exc)) return false;
    return object.isSubclass(vm, cls, exc.asRef());
}

pub export fn PyErr_ExceptionMatches(exc: ?*Object) c_int {
    const b = enter();
    const e = b.value(bridge.error_slot);
    if (e == .none) return 0;
    const ev = value(b, exc orelse return 0) orelse return 0;
    return @intFromBool(matches(b.vm, e, ev));
}

pub export fn PyErr_BadInternalCall() void {
    raise(enter(), .SystemError, "bad argument to internal function");
}

pub export fn _PyErr_BadInternalCall(file: [*:0]const u8, line: c_int) void {
    raiseFmt(enter(), .SystemError, "{s}:{d}: bad argument to internal function", .{ file, line });
}

pub export fn PyErr_BadArgument() c_int {
    raise(enter(), .TypeError, "bad argument type for built-in operation");
    return 0;
}

pub export fn PyErr_CheckSignals() c_int {
    const b = enter();
    return if (b.fuel_out) -1 else 0;
}

pub export fn PyErr_NewException(name: [*:0]const u8, base: ?*Object, dict: ?*Object) ?*Object {
    const b = enter();
    const n = PyUnicode_FromString(name) orelse return null;
    defer convert.decref(n);
    const bs = base orelse @as(*Object, @ptrCast(types.typeOf(b, b.vm.class(.Exception)).?));
    const d = dict orelse convert.none();
    return bridge.callHelper(b, "new_exception", &.{ n, bs, d });
}

pub export fn PyErr_NewExceptionWithDoc(name: [*:0]const u8, doc: ?[*:0]const u8, base: ?*Object, dict: ?*Object) ?*Object {
    _ = doc;
    return PyErr_NewException(name, base, dict);
}

pub export fn PyErr_WarnEx(category: ?*Object, msg: [*:0]const u8, level: Ssize) c_int {
    const b = enter();
    _ = level;
    const m = PyUnicode_FromString(msg) orelse return -1;
    defer convert.decref(m);
    const c = category orelse @as(*Object, @ptrCast(types.typeOf(b, b.vm.class(.RuntimeWarning)).?));
    const r = bridge.callHelper(b, "warn", &.{ m, c }) orelse return -1;
    convert.decref(r);
    return 0;
}

pub export fn PyErr_Print() void {
    PyErr_PrintEx(0);
}

pub export fn PyErr_PrintEx(set_sys: c_int) void {
    _ = set_sys;
    const b = enter();
    const e = takeError(b) orelse return;
    defer convert.decref(e);
    const r = bridge.callHelper(b, "print_exception", &.{e}) orelse return PyErr_Clear();
    convert.decref(r);
}

pub export fn PyErr_WriteUnraisable(obj: ?*Object) void {
    const b = enter();
    const e = takeError(b) orelse return;
    defer convert.decref(e);
    const r = bridge.callHelper(b, "unraisable", &.{ e, obj orelse convert.none() }) orelse return PyErr_Clear();
    convert.decref(r);
}

fn setExcField(e: ?*Object, attr: []const u8, v: ?*Object) void {
    const b = enter();
    const p = e orelse return;
    const n = PyUnicode_FromStringAndSize(attr.ptr, @intCast(attr.len)) orelse return;
    defer convert.decref(n);
    const r = bridge.callHelper(b, "setattr", &.{ p, n, v orelse convert.none() }) orelse return PyErr_Clear();
    convert.decref(r);
}

pub export fn PyException_SetCause(e: ?*Object, cause: ?*Object) void {
    setExcField(e, "__cause__", cause);
    if (cause) |c| convert.decref(c);
}

pub export fn PyException_SetContext(e: ?*Object, ctx: ?*Object) void {
    setExcField(e, "__context__", ctx);
    if (ctx) |c| convert.decref(c);
}

pub export fn PyException_SetTraceback(e: ?*Object, tb: ?*Object) c_int {
    setExcField(e, "__traceback__", tb);
    return 0;
}

// Modules.

/// The C state behind the init of extension `ext`: single-phase init returns its module,
/// and multi-phase init returns a definition that becomes a module here.
pub fn initModule(b: *Bridge, ext: bridge.Extension) ?*Object {
    const init = ext.init orelse return null;
    const result = cast.call(@TypeOf(init), init, .{}) orelse return null;
    if (result.ty != &s.PyModuleDef_Type) return result;
    const def: *abi.ModuleDef = @ptrCast(result);
    const name = PyUnicode_FromString(std.mem.span(ext.name.?)) orelse return null;
    defer convert.decref(name);
    const spec = bridge.callHelper(b, "spec", &.{name}) orelse return null;
    defer convert.decref(spec);
    const m = PyModule_FromDefAndSpec2(def, spec, 1013) orelse return null;
    if (PyModule_ExecDef(m, def) < 0) {
        convert.decref(m);
        return null;
    }
    return m;
}

pub export fn PyModuleDef_Init(def: *abi.ModuleDef) ?*Object {
    def.base.base.ty = &s.PyModuleDef_Type;
    def.base.base.refcnt = abi.immortal;
    return @ptrCast(def);
}

const ModuleCtx = struct { name: []const u8, doc: ?[*:0]const u8 };

fn newModule(ctx: ModuleCtx, b: *Bridge) Err!Value {
    const vm = b.vm;
    const d = (try coll.newDict(vm, 16)).asRef();
    const m = try vm.heap.allocValues(.module, vm.class(.module), 1, .none);
    vm.heap.field(m, 0).* = .ref(d);
    try coll.dictSet(vm, d, vm.name(.__name__), try text.newStr(vm, ctx.name));
    const doc: Value = if (ctx.doc) |dc| try text.newStr(vm, std.mem.span(dc)) else .none;
    try coll.dictSet(vm, d, vm.name(.__doc__), doc);
    try coll.dictSet(vm, d, vm.name(.__package__), .none);
    try coll.dictSet(vm, d, vm.name(.__spec__), .none);
    try coll.dictSet(vm, d, vm.name(.__loader__), .none);
    return .ref(m);
}

/// A new module of `name` as an immortal mirror, with `def`'s state.
fn makeModule(b: *Bridge, name: []const u8, def: ?*abi.ModuleDef) ?*Object {
    const doc = if (def) |d| d.doc else null;
    const v = bridge.guest(b, ModuleCtx{ .name = name, .doc = doc }, newModule) orelse return null;
    const m = convert.toC(b, v) orelse return null;
    const extra = convert.moduleExtra(m);
    extra.def = def;
    if (def) |d| if (d.size > 0) {
        extra.state = PyMem_Calloc(1, @intCast(d.size)) orelse return PyErr_NoMemory();
    };
    return m;
}

pub export fn PyModule_New(name: [*:0]const u8) ?*Object {
    return makeModule(enter(), std.mem.span(name), null);
}

pub export fn PyModule_NewObject(name: *Object) ?*Object {
    const b = enter();
    const n = PyUnicode_AsUTF8(name) orelse return null;
    return makeModule(b, std.mem.span(n), null);
}

pub export fn PyModule_Create2(def: *abi.ModuleDef, api_version: c_int) ?*Object {
    _ = api_version;
    const b = enter();
    _ = PyModuleDef_Init(def);
    const m = makeModule(b, std.mem.span(def.name), def) orelse return null;
    if (def.methods) |methods| if (PyModule_AddFunctions(m, methods) < 0) return null;
    return m;
}

pub export fn PyModule_FromDefAndSpec2(def: *abi.ModuleDef, spec: *Object, api_version: c_int) ?*Object {
    _ = api_version;
    const b = enter();
    _ = PyModuleDef_Init(def);
    if (def.slots) |slots| {
        var i: usize = 0;
        while (slots[i].slot != 0) : (i += 1) {
            if (slots[i].slot != abi.mod_create) continue;
            const Create = *const fn (*Object, *abi.ModuleDef) callconv(.c) ?*Object;
            return cast.call(Create, slots[i].value.?, .{ spec, def });
        }
    }
    const n = getAttrString(b, spec, "name") orelse return null;
    defer convert.decref(n);
    const name = PyUnicode_AsUTF8(n) orelse return null;
    const m = makeModule(b, std.mem.span(name), def) orelse return null;
    if (def.methods) |methods| if (PyModule_AddFunctions(m, methods) < 0) return null;
    return m;
}

pub export fn PyModule_ExecDef(m: *Object, def: *abi.ModuleDef) c_int {
    _ = enter();
    const slots = def.slots orelse return 0;
    var i: usize = 0;
    while (slots[i].slot != 0) : (i += 1) {
        if (slots[i].slot != abi.mod_exec) continue;
        const Exec = *const fn (*Object) callconv(.c) c_int;
        if (cast.call(Exec, slots[i].value.?, .{m}) < 0) return -1;
    }
    return 0;
}

fn getAttrString(b: *Bridge, o: *Object, name: []const u8) ?*Object {
    const n = PyUnicode_FromStringAndSize(name.ptr, @intCast(name.len)) orelse return null;
    defer convert.decref(n);
    return bridge.callHelper(b, "getattr", &.{ o, n });
}

const FunctionCtx = struct { index: u32, name: []const u8, module: *Object };

fn moduleFunction(ctx: FunctionCtx, b: *Bridge) Err!Value {
    const vm = b.vm;
    const f = try types.nativeCell(vm, ctx.index, ctx.name, .builtin_function);
    vm.heap.field(f.asRef(), 1).* = try convert.fromC(b, ctx.module);
    const d = object.moduleDict(vm, (try convert.fromC(b, ctx.module)).asRef());
    try coll.dictSet(vm, d, try text.intern(vm, ctx.name), f);
    return f;
}

const BoundCtx = struct { index: u32, name: []const u8, self: ?*Object };

fn boundFunction(ctx: BoundCtx, b: *Bridge) Err!Value {
    const vm = b.vm;
    const f = try types.nativeCell(vm, ctx.index, ctx.name, .builtin_function);
    // A function without a receiver passes None as its self, where CPython passes NULL.
    const self: Value = if (ctx.self) |o| try convert.fromC(b, o) else .none;
    vm.heap.field(f.asRef(), 1).* = self;
    return f;
}

/// A builtin function of the definition `ml` bound to `self`, whose `__module__` names
/// `module`. A class for METH_METHOD has no effect, since the bridge passes none.
pub export fn PyCMethod_New(ml: *abi.MethodDef, self: ?*Object, module: ?*Object, cls: ?*Object) ?*Object {
    _ = cls;
    const b = enter();
    const name = ml.name orelse {
        raise(b, .SystemError, "PyCMethod_New needs a named definition");
        return null;
    };
    const index = b.addCallable(.{ .kind = .function, .flags = ml.flags, .func = ml.meth, .def = ml, .name = name }) orelse
        return PyErr_NoMemory();
    const ctx: BoundCtx = .{ .index = index, .name = std.mem.span(name), .self = self };
    const f = convert.toC(b, bridge.guest(b, ctx, boundFunction) orelse return null) orelse return null;
    const m = module orelse return f;
    const set = bridge.callHelper(b, "set_builtin_module", &.{ f, m }) orelse {
        convert.decref(f);
        return null;
    };
    convert.decref(set);
    return f;
}

pub export fn PyCFunction_NewEx(ml: *abi.MethodDef, self: ?*Object, module: ?*Object) ?*Object {
    return PyCMethod_New(ml, self, module, null);
}

pub export fn PyModule_AddFunctions(m: *Object, methods: [*]abi.MethodDef) c_int {
    const b = enter();
    const module = std.mem.span(PyModule_GetName(m) orelse return -1);
    const module_name = PyModule_GetNameObject(m) orelse return -1;
    defer convert.decref(module_name);
    var i: usize = 0;
    while (methods[i].name) |name| : (i += 1) {
        const def = methods[i];
        const index = b.addCallable(.{ .kind = .function, .flags = def.flags, .func = def.meth, .def = &methods[i], .name = name }) orelse {
            _ = PyErr_NoMemory();
            return -1;
        };
        const ctx: FunctionCtx = .{ .index = index, .name = std.mem.span(name), .module = m };
        const f = convert.toC(b, bridge.guest(b, ctx, moduleFunction) orelse return -1) orelse return -1;
        defer convert.decref(f);
        // A C function names its module in `__module__`, as CPython's `m_module` does.
        const set = bridge.callHelper(b, "set_builtin_module", &.{ f, module_name }) orelse return -1;
        convert.decref(set);
        if (def.doc) |doc| {
            if (registerDoc(b, module, std.mem.span(name), doc) < 0) return -1;
        }
    }
    return 0;
}

/// Record the doc of a C callable under `owner.name` in the builtin doc table, which
/// answers `__doc__` for native functions. Returns -1 with the error indicator set.
pub fn registerDoc(b: *Bridge, owner: []const u8, name: []const u8, doc: [*:0]const u8) c_int {
    var buf: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}.{s}", .{ owner, name }) catch return 0;
    const k = PyUnicode_FromStringAndSize(key.ptr, @intCast(key.len)) orelse return -1;
    defer convert.decref(k);
    const d = PyUnicode_FromString(doc) orelse return -1;
    defer convert.decref(d);
    const r = bridge.callHelper(b, "register_doc", &.{ k, d }) orelse return -1;
    convert.decref(r);
    return 0;
}

pub export fn PyModule_GetDict(m: *Object) ?*Object {
    const b = enter();
    const v = value(b, m) orelse return null;
    if (!v.isRef() or b.vm.heap.kind(v.asRef()) != .module) {
        raise(b, .SystemError, "PyModule_GetDict needs a module");
        return null;
    }
    const d = convert.toC(b, .ref(object.moduleDict(b.vm, v.asRef()))) orelse return null;
    // The module holds its dict, so the result is borrowed: the module's mirror keeps it.
    if (!keepBorrowed(b, m, d)) return null;
    return d;
}

/// Hold `item` for as long as the immortal or container `owner`, for a borrowed result.
fn keepBorrowed(b: *Bridge, owner: *Object, item: *Object) bool {
    if (b.heap.contains(owner) and b.heap.header(owner).flags & cheap.immortal != 0) {
        if (b.heap.contains(item)) {
            const hd = b.heap.header(item);
            if (hd.flags & cheap.borrowed == 0) {
                hd.flags |= cheap.borrowed;
                return true;
            }
        }
        convert.decref(item);
        return true;
    }
    return convert.lend(b, owner, item);
}

pub fn borrowFrom(b: *Bridge, owner: *Object, item: *Object) ?*Object {
    if (!keepBorrowed(b, owner, item)) return PyErr_NoMemory();
    return item;
}

pub export fn PyModule_GetState(m: *Object) ?*anyopaque {
    const b = bridge.get();
    if (!b.heap.contains(m) or convert.shapeOf(b.heap.header(m)) != .module) return null;
    return convert.moduleExtra(m).state;
}

pub export fn PyModule_GetDef(m: *Object) ?*abi.ModuleDef {
    const b = bridge.get();
    if (!b.heap.contains(m) or convert.shapeOf(b.heap.header(m)) != .module) return null;
    return convert.moduleExtra(m).def;
}

pub export fn PyModule_GetNameObject(m: *Object) ?*Object {
    return getAttrString(enter(), m, "__name__");
}

pub export fn PyModule_GetName(m: *Object) ?[*:0]const u8 {
    const b = enter();
    const n = getAttrString(b, m, "__name__") orelse return null;
    // The module's dict keeps its name alive.
    const out = PyUnicode_AsUTF8(n);
    _ = keepBorrowed(b, m, n);
    return out;
}

pub export fn PyModule_AddObjectRef(m: *Object, name: [*:0]const u8, v: ?*Object) c_int {
    const b = enter();
    const o = v orelse {
        if (b.value(bridge.error_slot) == .none) raise(b, .SystemError, "PyModule_AddObjectRef() needs a value");
        return -1;
    };
    const n = PyUnicode_FromString(name) orelse return -1;
    defer convert.decref(n);
    const r = bridge.callHelper(b, "setattr", &.{ m, n, o }) orelse return -1;
    convert.decref(r);
    return 0;
}

pub export fn PyModule_AddObject(m: *Object, name: [*:0]const u8, v: ?*Object) c_int {
    const r = PyModule_AddObjectRef(m, name, v);
    if (r == 0) if (v) |o| convert.decref(o);
    return r;
}

pub export fn PyModule_Add(m: *Object, name: [*:0]const u8, v: ?*Object) c_int {
    const r = PyModule_AddObjectRef(m, name, v);
    if (v) |o| convert.decref(o);
    return r;
}

pub export fn PyModule_AddIntConstant(m: *Object, name: [*:0]const u8, v: c_long) c_int {
    return PyModule_Add(m, name, PyLong_FromLong(v));
}

pub export fn PyModule_AddStringConstant(m: *Object, name: [*:0]const u8, v: [*:0]const u8) c_int {
    return PyModule_Add(m, name, PyUnicode_FromString(v));
}

pub export fn PyModule_AddType(m: *Object, ty: *abi.Type) c_int {
    const b = enter();
    if (types.classValue(b, ty) == null and types.ready(b, ty) < 0) return -1;
    const full = std.mem.span(ty.name);
    const short = if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| full[i + 1 ..] else full;
    const n = PyUnicode_FromStringAndSize(short.ptr, @intCast(short.len)) orelse return -1;
    defer convert.decref(n);
    const r = bridge.callHelper(b, "setattr", &.{ m, n, @ptrCast(ty) }) orelse return -1;
    convert.decref(r);
    return 0;
}

pub export fn PyImport_ImportModule(name: [*:0]const u8) ?*Object {
    const b = enter();
    const n = PyUnicode_FromString(name) orelse return null;
    defer convert.decref(n);
    return bridge.callHelper(b, "import_module", &.{n});
}

pub export fn PyImport_Import(name: *Object) ?*Object {
    return bridge.callHelper(enter(), "import_module", &.{name});
}

// Members of C instances, which the member callables read and write.

fn field(comptime T: type, o: *Object, m: *const abi.MemberDef) *align(1) T {
    const base: [*]u8 = @ptrCast(o);
    return @ptrCast(base + @as(usize, @intCast(m.offset)));
}

pub fn memberGet(b: *Bridge, o: *Object, m: *const abi.MemberDef) ?*Object {
    return switch (m.kind) {
        abi.t_short => PyLong_FromLong(field(c_short, o, m).*),
        abi.t_int => PyLong_FromLong(field(c_int, o, m).*),
        abi.t_long => PyLong_FromLong(field(c_long, o, m).*),
        abi.t_longlong => PyLong_FromLongLong(field(c_longlong, o, m).*),
        abi.t_pyssizet => PyLong_FromSsize_t(field(Ssize, o, m).*),
        abi.t_ushort => PyLong_FromLong(field(c_ushort, o, m).*),
        abi.t_uint => PyLong_FromLongLong(field(c_uint, o, m).*),
        abi.t_ulong => PyLong_FromUnsignedLong(field(c_ulong, o, m).*),
        abi.t_ulonglong => PyLong_FromUnsignedLongLong(field(c_ulonglong, o, m).*),
        abi.t_byte => PyLong_FromLong(field(i8, o, m).*),
        abi.t_ubyte => PyLong_FromLong(field(u8, o, m).*),
        abi.t_bool => PyBool_FromLong(field(u8, o, m).*),
        abi.t_float => PyFloat_FromDouble(field(f32, o, m).*),
        abi.t_double => PyFloat_FromDouble(field(f64, o, m).*),
        abi.t_char => PyUnicode_FromStringAndSize(@ptrCast(field(u8, o, m)), 1),
        abi.t_string => if (field(?[*:0]const u8, o, m).*) |p| PyUnicode_FromString(p) else retNone(),
        abi.t_string_inplace => PyUnicode_FromString(@ptrCast(field(u8, o, m))),
        abi.t_none => retNone(),
        abi.t_object, abi.t_object_ex => blk: {
            if (field(?*Object, o, m).*) |v| {
                convert.incref(v);
                break :blk v;
            }
            if (m.kind == abi.t_object) break :blk retNone();
            raiseFmt(b, .AttributeError, "'{s}' object has no attribute '{s}'", .{ o.ty.?.name, m.name.? });
            break :blk null;
        },
        else => blk: {
            raise(b, .SystemError, "a member has a type the bridge does not support");
            break :blk null;
        },
    };
}

fn retNone() *Object {
    return convert.none();
}

pub fn memberSet(b: *Bridge, o: *Object, m: *const abi.MemberDef, v: ?*Object) c_int {
    if (m.flags & abi.readonly != 0) {
        raise(b, .AttributeError, "readonly attribute");
        return -1;
    }
    if (m.kind == abi.t_object or m.kind == abi.t_object_ex) {
        const slot = field(?*Object, o, m);
        const old = slot.*;
        if (v) |p| convert.incref(p);
        slot.* = v;
        if (old) |p| convert.decref(p);
        return 0;
    }
    const p = v orelse {
        raise(b, .TypeError, "can't delete numeric/char attribute");
        return -1;
    };
    switch (m.kind) {
        abi.t_double, abi.t_float => {
            const x = PyFloat_AsDouble(p);
            if (x == -1 and PyErr_Occurred() != null) return -1;
            if (m.kind == abi.t_double) field(f64, o, m).* = x else field(f32, o, m).* = @floatCast(x);
        },
        abi.t_bool => field(u8, o, m).* = @intFromBool(p == convert.boolean(true)),
        else => {
            const x = PyLong_AsLongLong(p);
            if (x == -1 and PyErr_Occurred() != null) return -1;
            switch (m.kind) {
                abi.t_short => field(c_short, o, m).* = @truncate(x),
                abi.t_int => field(c_int, o, m).* = @truncate(x),
                abi.t_long => field(c_long, o, m).* = @truncate(x),
                abi.t_longlong => field(c_longlong, o, m).* = x,
                abi.t_pyssizet => field(Ssize, o, m).* = @truncate(x),
                abi.t_ushort => field(c_ushort, o, m).* = @truncate(@as(u64, @bitCast(x))),
                abi.t_uint => field(c_uint, o, m).* = @truncate(@as(u64, @bitCast(x))),
                abi.t_ulong => field(c_ulong, o, m).* = @truncate(@as(u64, @bitCast(x))),
                abi.t_ulonglong => field(c_ulonglong, o, m).* = @bitCast(x),
                abi.t_byte => field(i8, o, m).* = @truncate(x),
                abi.t_ubyte => field(u8, o, m).* = @truncate(@as(u64, @bitCast(x))),
                else => {
                    raise(b, .SystemError, "a member has a type the bridge does not support");
                    return -1;
                },
            }
        },
    }
    return 0;
}

/// The twin with identity `twin` died: drop its reference and its entry, so the next crossing
/// makes a new twin (law X3).
pub fn dropTwin(b: *Bridge, o: *Object, twin: u32) void {
    assert(twin != 0);
    b.mirrors.remove(twin);
    if (b.heap.contains(o)) {
        const hd = b.heap.header(o);
        if (hd.kind == .instance and hd.handle != 0) {
            // A collection can queue a twin's finalizer after C returned its instance again,
            // which then took a new twin. The instance keeps the handle of the new one.
            const t = b.vm.heap.field(b.value(hd.handle).asRef(), 0).*;
            if (!t.isRef() or b.vm.heap.identity(t.asRef()) == twin) {
                b.freeHandle(hd.handle);
                hd.handle = 0;
            }
        }
    }
    convert.decref(o);
}

const api_str = @import("api_str.zig");
const api_num = @import("api_num.zig");
const PyUnicode_FromString = api_str.PyUnicode_FromString;
const PyUnicode_FromStringAndSize = api_str.PyUnicode_FromStringAndSize;
const PyUnicode_AsUTF8 = api_str.PyUnicode_AsUTF8;
const PyLong_FromLong = api_num.PyLong_FromLong;
const PyLong_FromLongLong = api_num.PyLong_FromLongLong;
const PyLong_FromSsize_t = api_num.PyLong_FromSsize_t;
const PyLong_FromUnsignedLong = api_num.PyLong_FromUnsignedLong;
const PyLong_FromUnsignedLongLong = api_num.PyLong_FromUnsignedLongLong;
const PyLong_AsLongLong = api_num.PyLong_AsLongLong;
const PyBool_FromLong = api_num.PyBool_FromLong;
const PyFloat_FromDouble = api_num.PyFloat_FromDouble;
const PyFloat_AsDouble = api_num.PyFloat_AsDouble;
