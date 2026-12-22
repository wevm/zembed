//! Crossings of values between the guest heap and C. `toC` returns a new reference to the
//! mirror of a guest value, creating it in the C heap with CPython's layout, and `fromC`
//! returns the guest value of any `PyObject*`. One guest object has one mirror while the
//! mirror lives (the mirror table), and a mirror's handle roots its object (law X1). An
//! object C built (`Kind.pending`) becomes a guest value when it first crosses back.
//!
//! Containers convert with an explicit work stack in the C heap, so nesting depth costs heap,
//! not native stack.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const object = @import("../object.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const seq = @import("../seq.zig");
const num = @import("../num.zig");
const nat_num = @import("../nat_num.zig");
const abi = @import("abi.zig");
const cast = @import("cast.zig");
const cheap = @import("cheap.zig");
const bridge = @import("bridge.zig");
const types = @import("types.zig");
const datetime = @import("datetime.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;

/// The static objects `c/statics.c` defines.
pub const s = struct {
    pub extern var _Py_NoneStruct: Object;
    pub extern var _Py_EllipsisObject: Object;
    pub extern var _Py_NotImplementedStruct: Object;
    pub extern var _Py_TrueStruct: abi.Long;
    pub extern var _Py_FalseStruct: abi.Long;
    pub extern var PyType_Type: abi.Type;
    pub extern var PyBaseObject_Type: abi.Type;
    pub extern var PyLong_Type: abi.Type;
    pub extern var PyBool_Type: abi.Type;
    pub extern var PyFloat_Type: abi.Type;
    pub extern var PyComplex_Type: abi.Type;
    pub extern var PyUnicode_Type: abi.Type;
    pub extern var PyBytes_Type: abi.Type;
    pub extern var PyTuple_Type: abi.Type;
    pub extern var PyList_Type: abi.Type;
    pub extern var PyDict_Type: abi.Type;
    pub extern var PyModule_Type: abi.Type;
    pub extern var PyModuleDef_Type: abi.Type;
    pub extern var PyCapsule_Type: abi.Type;
    pub extern var PyMethodDescr_Type: abi.Type;
    pub extern var PyGetSetDescr_Type: abi.Type;
    pub extern var PyMemberDescr_Type: abi.Type;
    pub extern var PyWrapperDescr_Type: abi.Type;
};

pub fn none() *Object {
    return &s._Py_NoneStruct;
}

pub fn boolean(b: bool) *Object {
    return if (b) @ptrCast(&s._Py_TrueStruct) else @ptrCast(&s._Py_FalseStruct);
}

/// What a mirror holds after its CPython struct, in `Header.flags` bits 4 to 6.
pub const Shape = enum(u3) { plain, tuple, list, dict, module, native, bytearray };

/// A flag: a container mirror whose items the fill loop has yet to set.
const unfilled: u8 = 8;

pub fn shapeOf(hd: *const cheap.Header) Shape {
    return @fromBackingInt(@as(u3, @truncate(hd.flags >> 4)));
}

fn setShape(hd: *cheap.Header, shape: Shape) void {
    hd.flags = (hd.flags & 0x8F) | (@as(u8, @backingInt(shape)) << 4);
}

/// The fields a dict mirror keeps after its `PyDictObject`: the values it lent C through
/// `PyDict_GetItem`, each holding one reference until the dict mirror dies.
pub const DictExtra = extern struct {
    lent: ?[*]?*Object = null,
    lent_len: u32 = 0,
    lent_cap: u32 = 0,
};

/// The fields a module mirror keeps after its `PyObject`: its definition and its state.
pub const ModuleExtra = extern struct {
    def: ?*abi.ModuleDef = null,
    state: ?*anyopaque = null,
};

/// The five words the mirror of a C function or descriptor keeps after its `PyObject`. A
/// builtin function reads them as `PyCFunctionObject` (`m_ml` first). A descriptor reads
/// them as `PyDescr_COMMON` (`d_type` first) and its definition (`d_method`, `d_getset` or
/// `d_member` fourth). The definitions are those C registered, and null for objects the
/// interpreter defines. The names, self and module stay null, which departs from CPython,
/// so C reads those through calls.
const native_words = 5;

/// The callable that the native cell `cell` names, or null for an interpreter native.
fn callableOf(b: *Bridge, cell: Value) ?bridge.Callable {
    if (!cell.isRef() or b.vm.heap.kind(cell.asRef()) != .native) return null;
    const index_value = b.vm.heap.field(cell.asRef(), 0).*;
    assert(index_value.isSmall());
    const index = index_value.asSmall();
    if (index < bridge.first_index or index - bridge.first_index >= b.callable_len) return null;
    return b.callables[@intCast(index - bridge.first_index)];
}

/// The mirror of a native function or of a getset descriptor, whose getter names the C
/// definition. A descriptor of a member reads as `member_descriptor`, as in CPython.
fn nativeMirror(b: *Bridge, v: Value, ty: *abi.Type) ?*Object {
    const off = v.asRef();
    const descr = b.vm.heap.kind(off) == .property;
    const c = callableOf(b, if (descr) b.vm.heap.field(off, 0).* else v);
    const member = if (c) |k| k.kind == .member_get else false;
    // A type slot's descriptor reads as `wrapper_descriptor`, as in CPython.
    const slot = if (c) |k| k.kind != .function and ty == &s.PyMethodDescr_Type else false;
    const shown = if (member) &s.PyMemberDescr_Type else if (slot) &s.PyWrapperDescr_Type else ty;
    const size = @sizeOf(Object) + native_words * @sizeOf(usize);
    const o = newObject(b, size, shown, .mirror) orelse return null;
    const base: [*]u8 = @ptrCast(o);
    const words: *[native_words]?*anyopaque = @ptrCast(@alignCast(base + @sizeOf(Object)));
    words.* = @splat(null);
    setShape(b.heap.header(o), .native);
    const k = c orelse return o;
    if (!descr and ty != &s.PyMethodDescr_Type) {
        words[0] = k.def;
        return o;
    }
    words[0] = k.ty;
    if (!slot) words[3] = if (member) k.data else k.def;
    return o;
}

pub fn dictExtra(o: *Object) *DictExtra {
    const base: [*]u8 = @ptrCast(o);
    return @ptrCast(@alignCast(base + @sizeOf(abi.Dict)));
}

pub fn moduleExtra(o: *Object) *ModuleExtra {
    const base: [*]u8 = @ptrCast(o);
    return @ptrCast(@alignCast(base + @sizeOf(Object)));
}

pub fn isImmortal(o: *const Object) bool {
    if (@sizeOf(usize) == 8) return @as(i32, @truncate(o.refcnt)) < 0;
    return o.refcnt == abi.immortal;
}

pub fn incref(o: *Object) void {
    if (isImmortal(o)) return;
    o.refcnt += 1;
}

pub fn decref(o: *Object) void {
    if (isImmortal(o)) return;
    assert(o.refcnt > 0);
    o.refcnt -= 1;
    if (o.refcnt == 0) dealloc(o);
}

/// Free an object whose count reached zero, through its type's deallocator (law X3).
pub fn dealloc(o: *Object) void {
    const ty = o.ty orelse return;
    if (ty.dealloc) |d| return cast.call(@TypeOf(d), d, .{o});
    const b = bridge.get();
    if (b.heap.contains(o)) b.heap.free(o);
}

/// A new object of `size` bytes in the C heap with its count at one and the type `ty`, or
/// null when the heap is full.
pub fn newObject(b: *Bridge, size: usize, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    assert(size >= @sizeOf(Object));
    const raw = b.heap.alloc(size) orelse return null;
    const o: *Object = @ptrCast(raw);
    o.* = .{ .refcnt = 1, .ty = ty };
    const hd = b.heap.header(o);
    hd.kind = kind;
    hd.handle = 0;
    hd.flags = 0;
    return o;
}

/// A new reference to the mirror of `v`, or null with the error indicator set when the C
/// heap is full.
pub fn toC(b: *Bridge, v: Value) ?*Object {
    const root = single(b, v) orelse return noMemory(b);
    if (!b.heap.contains(root)) return root;
    const hd = b.heap.header(root);
    // A list mirror reads its items again at each crossing, since the guest may change them.
    if (hd.flags & unfilled == 0 and hd.kind == .mirror and shapeOf(hd) == .list) {
        if (syncList(b, root)) return root;
        decref(root);
        return noMemory(b);
    }
    // A bytearray mirror copies its bytes again at each crossing, as a list reads its items.
    if (hd.kind == .mirror and shapeOf(hd) == .bytearray) {
        if (syncByteArray(b, root)) return root;
        decref(root);
        return noMemory(b);
    }
    if (hd.flags & unfilled == 0) return root;
    if (!fill(b, root)) {
        decref(root);
        return noMemory(b);
    }
    return root;
}

fn noMemory(b: *Bridge) ?*Object {
    bridge.setError(b, b.vm.roots.memory_error);
    return null;
}

/// The mirror of `v` without its container items, which `fill` sets.
fn single(b: *Bridge, v: Value) ?*Object {
    switch (v) {
        .none => return none(),
        .true => return boolean(true),
        .false => return boolean(false),
        .ellipsis => return &s._Py_EllipsisObject,
        .not_implemented => return &s._Py_NotImplementedStruct,
        else => {},
    }
    if (v.isSmall()) return newLong(b, v.asSmall());
    if (v.isFloat()) return newFloat(b, v.asFloat());
    if (!v.isRef()) return null;
    const vm = b.vm;
    const off = v.asRef();
    const id = vm.heap.identity(off);
    if (b.mirrors.get(id)) |addr| {
        const o: *Object = @ptrFromInt(@as(usize, @intCast(addr)));
        incref(o);
        return o;
    }
    if (vm.heap.kind(off) == .class) return @ptrCast(types.typeOf(b, off));
    return newMirror(b, v, id);
}

fn newMirror(b: *Bridge, v: Value, id: u32) ?*Object {
    const vm = b.vm;
    const off = v.asRef();
    const ty = types.typeOf(b, vm.heap.header(off).cls) orelse return null;
    const o = switch (vm.heap.kind(off)) {
        .str => strMirror(b, text.slice(vm, v), text.len(vm, v), ty),
        .bytes => bytesMirror(b, seq.bytesOf(vm, v), ty),
        .bigint => bigMirror(b, v, ty),
        .tuple => tupleMirror(b, @intCast(object.tupleItems(vm, off).len), ty),
        .list => listMirror(b, coll.listLen(vm, off), ty),
        .dict => dictMirror(b, coll.dictLen(vm, off), ty),
        .complex => complexMirror(b, v, ty),
        .native => nativeMirror(b, v, ty),
        .property => if (ty == &s.PyGetSetDescr_Type) nativeMirror(b, v, ty) else newObject(b, @sizeOf(Object), ty, .mirror),
        .bytearray => blk: {
            const m = newObject(b, @sizeOf(abi.ByteArray), ty, .mirror) orelse break :blk null;
            const ba: *abi.ByteArray = @ptrCast(m);
            ba.* = .{ .base = ba.base, .alloc = 0, .bytes = null, .start = null, .exports = 0 };
            ba.base.size = 0;
            setShape(b.heap.header(m), .bytearray);
            break :blk m;
        },
        .module => blk: {
            const m = newObject(b, @sizeOf(Object) + @sizeOf(ModuleExtra), ty, .mirror) orelse break :blk null;
            moduleExtra(m).* = .{};
            setShape(b.heap.header(m), .module);
            break :blk m;
        },
        else => if (datetime.kindOf(b, ty)) |kind|
            datetime.mirror(b, v, ty, kind)
        else
            plainMirror(b, v, ty),
    } orelse return null;
    const hd = b.heap.header(o);
    hd.kind = .mirror;
    hd.handle = b.newHandle(v);
    if (hd.handle == 0 or !b.mirrors.put(&b.heap, id, @intFromPtr(o))) {
        if (hd.handle != 0) b.freeHandle(hd.handle);
        hd.handle = 0;
        b.heap.free(o);
        return null;
    }
    // A module lives as long as its machine, as CPython keeps it in `sys.modules`.
    if (shapeOf(hd) == .module) {
        o.refcnt = abi.immortal;
        hd.flags |= cheap.immortal;
    }
    return o;
}

/// A mirror with no fields past the object's header. An instance of a class whose C base
/// has a larger struct stands for C memory and crosses only as its twin, so in checking
/// mode the bridge stops there before C reads fields that this block lacks.
fn plainMirror(b: *Bridge, v: Value, ty: *abi.Type) ?*Object {
    if (cheap.checked) if (cBase(b, ty)) |base| if (base.basicsize > @sizeOf(Object)) {
        const finalized = b.vm.heap.header(v.asRef()).flags & heap_mod.finalized != 0;
        std.debug.panic("C API: an instance of {s} crossed without its C struct " ++
            "(its finalizer queued: {})", .{ ty.name, finalized });
    };
    return newObject(b, @sizeOf(Object), ty, .mirror);
}

/// The first C type among `ty` and its bases, or null.
fn cBase(b: *Bridge, ty: *abi.Type) ?*abi.Type {
    var t: ?*abi.Type = ty;
    var depth: u32 = 0;
    while (t) |cur| : (t = cur.base_type) {
        depth += 1;
        assert(depth <= 64);
        if (types.isCType(b, cur)) return cur;
    }
    return null;
}

fn tupleMirror(b: *Bridge, n: u32, ty: *abi.Type) ?*Object {
    const o = newTuple(b, n, ty, .mirror) orelse return null;
    const hd = b.heap.header(o);
    if (n > 0) hd.flags |= unfilled;
    return o;
}

/// A tuple of `n` NULL items, which C fills before it crosses.
pub fn newTuple(b: *Bridge, n: u32, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    const size = @offsetOf(abi.Tuple, "items") + @as(usize, @max(n, 1)) * @sizeOf(usize);
    const o = newObject(b, size, ty, kind) orelse return null;
    const t: *abi.Tuple = @ptrCast(o);
    t.base.size = @intCast(n);
    const items: [*]?*Object = &t.items;
    @memset(items[0..@max(n, 1)], null);
    setShape(b.heap.header(o), .tuple);
    return o;
}

pub fn tupleItems(o: *Object) []?*Object {
    const t: *abi.Tuple = @ptrCast(o);
    const items: [*]?*Object = &t.items;
    return items[0..@intCast(t.base.size)];
}

fn listMirror(b: *Bridge, n: u32, ty: *abi.Type) ?*Object {
    const o = newList(b, n, ty, .mirror) orelse return null;
    if (n > 0) b.heap.header(o).flags |= unfilled;
    return o;
}

/// A list of `n` NULL items.
pub fn newList(b: *Bridge, n: u32, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    const o = newObject(b, @sizeOf(abi.List), ty, kind) orelse return null;
    const l: *abi.List = @ptrCast(o);
    l.base.size = @intCast(n);
    l.allocated = @intCast(n);
    l.items = null;
    setShape(b.heap.header(o), .list);
    if (n == 0) return o;
    const raw = b.heap.alloc(@as(usize, n) * @sizeOf(usize)) orelse {
        b.heap.free(o);
        return null;
    };
    const items: [*]?*Object = @ptrCast(raw);
    @memset(items[0..n], null);
    l.items = items;
    return o;
}

/// Read the items of a list mirror again from its guest list. Returns false when the C heap
/// is full.
pub fn syncList(b: *Bridge, o: *Object) bool {
    const hd = b.heap.header(o);
    assert(hd.kind == .mirror);
    assert(shapeOf(hd) == .list);
    const l: *abi.List = @ptrCast(o);
    const v = b.value(hd.handle);
    const n = coll.listLen(b.vm, v.asRef());
    for (listItems(o)) |item| if (item) |i| decref(i);
    l.base.size = 0;
    if (n > l.allocated or l.items == null) {
        const size = @as(usize, @max(n, 1)) * @sizeOf(usize);
        const raw = if (l.items) |old| b.heap.realloc(@ptrCast(old), size) else b.heap.alloc(size);
        l.items = @ptrCast(@alignCast(raw orelse return false));
        l.allocated = @intCast(@max(n, 1));
    }
    l.base.size = @intCast(n);
    @memset(l.items.?[0..n], null);
    if (n == 0) return true;
    hd.flags |= unfilled;
    return fill(b, o);
}

pub fn listItems(o: *Object) []?*Object {
    const l: *abi.List = @ptrCast(o);
    const items = l.items orelse return &.{};
    return items[0..@intCast(l.base.size)];
}

fn dictMirror(b: *Bridge, n: u32, ty: *abi.Type) ?*Object {
    const o = newObject(b, @sizeOf(abi.Dict) + @sizeOf(DictExtra), ty, .mirror) orelse return null;
    const d: *abi.Dict = @ptrCast(@alignCast(o));
    d.used = @intCast(n);
    d.watcher_tag = 0;
    d.keys = null;
    d.values = null;
    dictExtra(o).* = .{};
    setShape(b.heap.header(o), .dict);
    return o;
}

/// Set the items of `root` and of every container mirror below it, without recursion.
fn fill(b: *Bridge, root: *Object) bool {
    var work: Stack = .{};
    defer work.deinit(b);
    if (!work.push(b, root)) return false;
    while (work.pop()) |c| {
        const hd = b.heap.header(c);
        // A new mirror that a container holds twice enters the stack twice, and a second
        // fill would overwrite the references the first one took.
        if (hd.flags & unfilled == 0) continue;
        hd.flags &= ~unfilled;
        const v = b.value(hd.handle);
        const items = guestItems(b.vm, v);
        const slots = if (shapeOf(hd) == .tuple) tupleItems(c) else listItems(c);
        assert(items.len == slots.len);
        for (items, slots) |item, *slot| {
            const p = single(b, item) orelse return false;
            slot.* = p;
            if (b.heap.contains(p) and b.heap.header(p).flags & unfilled != 0) {
                if (!work.push(b, p)) return false;
            }
        }
    }
    return true;
}

fn guestItems(vm: *Vm, v: Value) []Value {
    const off = v.asRef();
    return switch (vm.heap.kind(off)) {
        .tuple => object.tupleItems(vm, off),
        .list => coll.listItems(vm, off),
        else => &.{},
    };
}

/// A work stack of objects in the C heap.
const Stack = struct {
    items: ?[*]*Object = null,
    len: u32 = 0,
    cap: u32 = 0,

    fn push(st: *Stack, b: *Bridge, o: *Object) bool {
        if (st.len == st.cap) {
            const cap: u32 = if (st.cap == 0) 16 else st.cap * 2;
            const size = @as(usize, cap) * @sizeOf(usize);
            const raw = if (st.items) |old| b.heap.realloc(@ptrCast(old), size) else b.heap.alloc(size);
            st.items = @ptrCast(@alignCast(raw orelse return false));
            st.cap = cap;
        }
        st.items.?[st.len] = o;
        st.len += 1;
        return true;
    }

    fn pop(st: *Stack) ?*Object {
        if (st.len == 0) return null;
        st.len -= 1;
        return st.items.?[st.len];
    }

    fn deinit(st: *Stack, b: *Bridge) void {
        if (st.items) |items| b.heap.free(@ptrCast(items));
        st.* = .{};
    }
};

/// A new int holding `i`, as a value with no guest twin.
pub fn newLong(b: *Bridge, i: i64) ?*Object {
    const mag: u64 = @abs(i);
    return longFromMag(b, &.{mag}, i < 0, &s.PyLong_Type, .value);
}

/// An int of the magnitude `mag` (little-endian 64-bit limbs) and sign `negative`.
pub fn longFromMag(b: *Bridge, mag: []const u64, negative: bool, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    var bits: usize = 0;
    var top = mag.len;
    while (top > 0 and mag[top - 1] == 0) top -= 1;
    if (top > 0) bits = (top - 1) * 64 + (64 - @clz(mag[top - 1]));
    const ndigits = (bits + abi.digit_bits - 1) / abi.digit_bits;
    const size = @offsetOf(abi.Long, "digits") + @max(ndigits, 1) * 4;
    const o = newObject(b, size, ty, kind) orelse return null;
    const l: *abi.Long = @ptrCast(o);
    const digits: [*]u32 = &l.digits;
    digits[0] = 0;
    for (0..ndigits) |d| digits[d] = extractDigit(mag[0..top], d * abi.digit_bits);
    const sign: usize = if (ndigits == 0) abi.sign_zero else if (negative) abi.sign_negative else 0;
    l.tag = (ndigits << abi.non_size_bits) | sign;
    return o;
}

fn extractDigit(mag: []const u64, bit: usize) u32 {
    const limb = bit / 64;
    const shift: u6 = @intCast(bit % 64);
    var word = mag[limb] >> shift;
    if (shift > 64 - abi.digit_bits and limb + 1 < mag.len) {
        word |= mag[limb + 1] << @intCast(64 - @as(u7, shift));
    }
    return @as(u32, @truncate(word)) & abi.digit_mask;
}

fn bigMirror(b: *Bridge, v: Value, ty: *abi.Type) ?*Object {
    const vm = b.vm;
    var buf: num.Small = undefined;
    const int = num.view(vm, v, &buf).?;
    return longFromMag(b, int.mag, int.neg, ty, .mirror);
}

pub fn newFloat(b: *Bridge, x: f64) ?*Object {
    const o = newObject(b, @sizeOf(abi.Float), &s.PyFloat_Type, .value) orelse return null;
    @as(*abi.Float, @ptrCast(@alignCast(o))).value = x;
    return o;
}

fn complexMirror(b: *Bridge, v: Value, ty: *abi.Type) ?*Object {
    const vm = b.vm;
    const o = newObject(b, @sizeOf(abi.Complex), ty, .mirror) orelse return null;
    const c: *abi.Complex = @ptrCast(@alignCast(o));
    c.real = vm.heap.field(v.asRef(), 0).asFloat();
    c.imag = vm.heap.field(v.asRef(), 1).asFloat();
    return o;
}

pub fn bytesMirror(b: *Bridge, data: []const u8, ty: *abi.Type) ?*Object {
    const o = newBytes(b, data.len, ty, .mirror) orelse return null;
    @memcpy(bytesData(o)[0..data.len], data);
    return o;
}

/// Bytes of length `n` with a NUL after them, for C to fill.
pub fn newBytes(b: *Bridge, n: usize, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    const o = newObject(b, @offsetOf(abi.Bytes, "data") + n + 1, ty, kind) orelse return null;
    const by: *abi.Bytes = @ptrCast(o);
    by.base.size = @intCast(n);
    by.hash = -1;
    bytesData(o)[n] = 0;
    return o;
}

pub fn bytesData(o: *Object) [*]u8 {
    const by: *abi.Bytes = @ptrCast(o);
    return &by.data;
}

/// A compact string of the UTF-8 `bytes`, which hold `chars` code points.
pub fn strMirror(b: *Bridge, bytes: []const u8, chars: u32, ty: *abi.Type) ?*Object {
    var max: u21 = 0;
    var i: usize = 0;
    while (i < bytes.len) max = @max(max, text.nextCp(bytes, &i));
    const o = newStr(b, chars, max, bytes.len, ty, .mirror) orelse return null;
    const data = strData(o);
    const kind = strKind(o);
    i = 0;
    var at: usize = 0;
    while (i < bytes.len) : (at += 1) {
        const cp = text.nextCp(bytes, &i);
        switch (kind) {
            1 => data[at] = @intCast(cp),
            2 => @as([*]u16, @ptrCast(@alignCast(data)))[at] = @intCast(cp),
            else => @as([*]u32, @ptrCast(@alignCast(data)))[at] = cp,
        }
    }
    assert(at == chars);
    if (kind != 1 or max >= 0x80) {
        const c: *abi.Compact = @ptrCast(o);
        @memcpy(c.utf8.?[0..bytes.len], bytes);
    }
    return o;
}

/// A compact string of `chars` code points up to `max`, with room for `utf8_len` bytes of
/// UTF-8 when it is not ASCII.
pub fn newStr(b: *Bridge, chars: usize, max: u21, utf8_len: usize, ty: *abi.Type, kind: cheap.Kind) ?*Object {
    const char_kind: u32 = if (max < 0x100) 1 else if (max < 0x10000) 2 else 4;
    const ascii = max < 0x80;
    const head: usize = if (ascii) @sizeOf(abi.Ascii) else @sizeOf(abi.Compact);
    const data_len = (chars + 1) * char_kind;
    const utf8_room: usize = if (ascii) 0 else utf8_len + 1;
    const o = newObject(b, head + data_len + utf8_room, ty, kind) orelse return null;
    const a: *abi.Ascii = @ptrCast(o);
    a.length = @intCast(chars);
    a.hash = -1;
    a.state = abi.stringState(char_kind, ascii);
    const base: [*]u8 = @ptrCast(o);
    @memset(base[head + chars * char_kind ..][0..char_kind], 0);
    if (!ascii) {
        const c: *abi.Compact = @ptrCast(o);
        c.utf8_length = @intCast(utf8_len);
        const utf8: [*]u8 = base + head + data_len;
        utf8[utf8_len] = 0;
        c.utf8 = @ptrCast(utf8);
    }
    return o;
}

pub fn strKind(o: *Object) u32 {
    const a: *abi.Ascii = @ptrCast(o);
    return (a.state >> 2) & 7;
}

pub fn strData(o: *Object) [*]u8 {
    const a: *abi.Ascii = @ptrCast(o);
    if (!compact(a)) return @as(*abi.Unicode, @ptrCast(o)).data.?;
    const ascii = (a.state >> 6) & 1 == 1;
    const base: [*]u8 = @ptrCast(o);
    const head: usize = if (ascii) @sizeOf(abi.Ascii) else @sizeOf(abi.Compact);
    return base + head;
}

/// Whether a string holds its characters after its header. A C subclass's instance holds
/// them in a separate compact string, which `strData` reads.
fn compact(a: *const abi.Ascii) bool {
    return a.state == 0 or (a.state >> 5) & 1 == 1;
}

/// Fill the `PyUnicodeObject` fields of `o`, an instance of a C subclass of str, with the
/// string `bytes` of `chars` code points, kept in a separate compact string as CPython keeps
/// a subclass's characters apart. `deallocMirror` frees it. Returns false when the C heap
/// is full.
pub fn fillStr(b: *Bridge, o: *Object, bytes: []const u8, chars: u32) bool {
    assert(o.ty.?.basicsize >= @sizeOf(abi.Unicode));
    const holder = strMirror(b, bytes, chars, &s.PyUnicode_Type) orelse return false;
    b.heap.header(holder).kind = .raw;
    const h: *abi.Compact = @ptrCast(holder);
    const u: *abi.Unicode = @ptrCast(o);
    u.data = strData(holder);
    u.base.base.length = h.base.length;
    u.base.base.hash = -1;
    u.base.base.state = h.base.state & ~@as(u32, 1 << 5);
    const ascii = (h.base.state >> 6) & 1 == 1;
    u.base.utf8_length = if (ascii) h.base.length else h.utf8_length;
    u.base.utf8 = if (ascii) @ptrCast(u.data.?) else h.utf8;
    assert(!compact(&u.base.base));
    return true;
}

/// Free the separate characters of a C subclass instance of str, which `fillStr` made.
fn freeStr(b: *Bridge, o: *Object) void {
    const a: *abi.Ascii = @ptrCast(o);
    if (compact(a)) return;
    const data = @as(*abi.Unicode, @ptrCast(o)).data orelse return;
    const ascii = (a.state >> 6) & 1 == 1;
    const head: usize = if (ascii) @sizeOf(abi.Ascii) else @sizeOf(abi.Compact);
    const holder: *Object = @ptrCast(@alignCast(data - head));
    assert(b.heap.contains(holder));
    b.heap.free(holder);
}

/// Code point `i` of a compact string.
pub fn strChar(o: *Object, i: usize) u21 {
    const data = strData(o);
    return switch (strKind(o)) {
        1 => data[i],
        2 => @intCast(@as([*]const u16, @ptrCast(@alignCast(data)))[i]),
        else => @intCast(@as([*]const u32, @ptrCast(@alignCast(data)))[i]),
    };
}

pub fn strLen(o: *Object) usize {
    return @intCast(@as(*abi.Ascii, @ptrCast(o)).length);
}

/// A flag: `commit` has queued this object's items.
const visiting: u8 = 4;
/// Foreign handles with this bit name a weak cell of a static object's twin.
const weak_bit: u64 = 1 << 32;

fn memoryError(b: *Bridge) Err {
    return b.vm.raiseMsg(.MemoryError, "the C heap is full");
}

/// The guest value of `o`, which C lends. An object C built becomes a guest value here,
/// which may need a collection: the caller then repeats the call and finds the work done.
pub fn fromC(b: *Bridge, o: *Object) Err!Value {
    if (o == none()) return .none;
    if (o == boolean(true)) return .true;
    if (o == boolean(false)) return .false;
    if (o == &s._Py_EllipsisObject) return .ellipsis;
    if (o == &s._Py_NotImplementedStruct) return .not_implemented;
    if (b.heap.contains(o)) {
        const hd = b.heap.header(o);
        switch (hd.kind) {
            .mirror, .ctype => return b.value(hd.handle),
            .value => return valueOf(b, o),
            .pending => {
                try commit(b, o);
                return b.value(b.heap.header(o).handle);
            },
            .instance => return twin(b, o),
            .raw => if (o.ty != null and types.isCType(b, o.ty.?)) {
                hd.kind = .instance;
                return twin(b, o);
            } else if (o.ty == &s.PyType_Type) {
                return types.classOfReady(b, @ptrCast(o));
            },
            .aligned => {},
        }
        return b.vm.raiseMsg(.SystemError, "an object of unknown layout crossed from C");
    }
    if (b.foreign.get(@intFromPtr(o))) |entry| {
        if (entry & weak_bit == 0) return b.value(@intCast(entry & 0xFFFF_FFFF));
        return staticTwin(b, o);
    }
    const ty = o.ty orelse return b.vm.raiseMsg(.SystemError, "an object without a type crossed from C");
    if (ty == &s.PyType_Type) return types.classOfReady(b, @ptrCast(o));
    if (types.isCType(b, ty)) return staticTwin(b, o);
    return b.vm.raiseMsg(.SystemError, "an object the bridge does not know crossed from C");
}

/// The guest value of an object with no twin: an int, a float or a complex C made.
fn valueOf(b: *Bridge, o: *Object) Err!Value {
    if (o.ty == &s.PyFloat_Type or o.ty == &s.PyComplex_Type) return payloadOf(b, o, o.ty.?);
    return longValue(b, o);
}

/// The guest float or complex that `o` holds in the layout of `base`, `PyFloat_Type` or
/// `PyComplex_Type`.
fn payloadOf(b: *Bridge, o: *Object, base: *abi.Type) Err!Value {
    const vm = b.vm;
    if (base == &s.PyFloat_Type) return Value.float(@as(*abi.Float, @ptrCast(@alignCast(o))).value);
    assert(base == &s.PyComplex_Type);
    const c: *abi.Complex = @ptrCast(@alignCast(o));
    const cell = try vm.heap.allocValues(.complex, vm.class(.complex), 2, .none);
    vm.heap.field(cell, 0).* = Value.float(c.real);
    vm.heap.field(cell, 1).* = Value.float(c.imag);
    return .ref(cell);
}

/// The guest int of a `PyLongObject`.
pub fn longValue(b: *Bridge, o: *Object) Err!Value {
    const vm = b.vm;
    const l: *abi.Long = @ptrCast(o);
    const ndigits = l.tag >> abi.non_size_bits;
    const negative = l.tag & 3 == abi.sign_negative;
    const digits: [*]const u32 = &l.digits;
    if (ndigits <= 2) {
        var m: i64 = 0;
        var d = ndigits;
        while (d > 0) {
            d -= 1;
            m = (m << abi.digit_bits) | digits[d];
        }
        return num.fromI64(vm, if (negative) -m else m);
    }
    const limbs = (ndigits * abi.digit_bits + 63) / 64;
    const off = try vm.heap.newBig(vm.class(.int), @intCast(limbs), negative);
    const out = vm.heap.limbs(off);
    @memset(out, 0);
    for (0..ndigits) |d| {
        const bit = d * abi.digit_bits;
        const word: u64 = digits[d];
        out[bit / 64] |= word << @intCast(bit % 64);
        if (bit % 64 > 64 - abi.digit_bits) out[bit / 64 + 1] |= word >> @intCast(64 - bit % 64);
    }
    return num.finish(vm, off);
}

/// Whether `o` reads as a guest value with no allocation once `materialize` ran on it.
fn needsCell(b: *Bridge, o: *Object) bool {
    if (!b.heap.contains(o)) return b.foreign.get(@intFromPtr(o)) == null;
    const hd = b.heap.header(o);
    return switch (hd.kind) {
        .value => o.ty == &s.PyComplex_Type or (o.ty == &s.PyLong_Type and
            @as(*abi.Long, @ptrCast(o)).tag >> abi.non_size_bits > 1),
        .instance, .raw => true,
        else => false,
    };
}

/// Give `o` a handle when reading it would allocate, so `peek` reads it without allocating.
fn materialize(b: *Bridge, o: *Object) Err!void {
    if (!needsCell(b, o)) return;
    const v = try fromC(b, o);
    if (!b.heap.contains(o)) return;
    const hd = b.heap.header(o);
    if (hd.kind != .value) return;
    const h = b.newHandle(v);
    if (h == 0) return memoryError(b);
    hd.kind = .mirror;
    hd.handle = h;
    if (v.isRef() and !b.mirrors.put(&b.heap, b.vm.heap.identity(v.asRef()), @intFromPtr(o))) {
        return memoryError(b);
    }
}

/// The guest value of `o` after `materialize`, which allocates nothing.
fn peek(b: *Bridge, o: *Object) Value {
    if (o == none()) return .none;
    if (o == boolean(true)) return .true;
    if (o == boolean(false)) return .false;
    if (o == &s._Py_EllipsisObject) return .ellipsis;
    if (o == &s._Py_NotImplementedStruct) return .not_implemented;
    if (!b.heap.contains(o)) {
        const entry = b.foreign.get(@intFromPtr(o)).?;
        if (entry & weak_bit == 0) return b.value(@intCast(entry & 0xFFFF_FFFF));
        return b.vm.heap.field(b.value(@intCast(entry & 0xFFFF_FFFF)).asRef(), 0).*;
    }
    const hd = b.heap.header(o);
    return switch (hd.kind) {
        .mirror, .ctype => b.value(hd.handle),
        .instance => b.vm.heap.field(b.value(hd.handle).asRef(), 0).*,
        .value => if (o.ty == &s.PyFloat_Type)
            Value.float(@as(*abi.Float, @ptrCast(@alignCast(o))).value)
        else
            smallLong(o),
        else => unreachable,
    };
}

fn smallLong(o: *Object) Value {
    const l: *abi.Long = @ptrCast(o);
    const ndigits = l.tag >> abi.non_size_bits;
    assert(ndigits <= 1);
    const m: i64 = if (ndigits == 1) l.digits[0] else 0;
    return Value.small(if (l.tag & 3 == abi.sign_negative) -m else m).?;
}

/// The items of a pending tuple or list.
fn children(b: *Bridge, o: *Object) []?*Object {
    return switch (shapeOf(b.heap.header(o))) {
        .tuple => tupleItems(o),
        .list => listItems(o),
        else => &.{},
    };
}

/// Turn the pending object `root` and the pending objects below it into guest values,
/// children first, without recursion. A collection midway leaves the finished ones done.
fn commit(b: *Bridge, root: *Object) Err!void {
    var work: Stack = .{};
    defer work.deinit(b);
    // The stack has items once its first push succeeds, which the cleanup below reads.
    if (!work.push(b, root)) return memoryError(b);
    errdefer for (work.items.?[0..work.len]) |c| {
        b.heap.header(c).flags &= ~visiting;
    };
    while (work.len > 0) {
        const c = work.items.?[work.len - 1];
        const hd = b.heap.header(c);
        if (hd.kind != .pending) {
            _ = work.pop();
            continue;
        }
        if (hd.flags & visiting == 0) {
            hd.flags |= visiting;
            for (children(b, c)) |child| {
                const ch = child orelse return b.vm.raiseMsg(.SystemError, "a container C built holds NULL");
                if (!b.heap.contains(ch) or b.heap.header(ch).kind != .pending) continue;
                if (b.heap.header(ch).flags & visiting != 0) {
                    return b.vm.raiseMsg(.SystemError, "a container C built contains itself");
                }
                if (!work.push(b, ch)) return memoryError(b);
            }
            continue;
        }
        _ = work.pop();
        hd.flags &= ~visiting;
        for (children(b, c)) |child| try materialize(b, child.?);
        try commitOne(b, c);
    }
}

/// Build the guest value of one pending object whose children read without allocating.
fn commitOne(b: *Bridge, o: *Object) Err!void {
    const vm = b.vm;
    const hd = b.heap.header(o);
    assert(hd.kind == .pending);
    const v: Value = switch (shapeOf(hd)) {
        .tuple, .list => blk: {
            const items = children(b, o);
            const raw = b.heap.alloc(@max(items.len, 1) * @sizeOf(Value)) orelse return memoryError(b);
            defer b.heap.free(raw);
            const vals: [*]Value = @ptrCast(raw);
            for (items, 0..) |item, i| vals[i] = peek(b, item.?);
            if (shapeOf(hd) == .tuple) break :blk try object.newTuple(vm, vals[0..items.len]);
            break :blk try coll.newList(vm, vals[0..items.len]);
        },
        else => if (o.ty == &s.PyBytes_Type)
            try seq.newBytes(vm, bytesData(o)[0..@intCast(@as(*abi.Bytes, @ptrCast(o)).base.size)])
        else
            try strValue(b, o),
    };
    const h = b.newHandle(v);
    if (h == 0) return memoryError(b);
    if (v.isRef() and !b.mirrors.put(&b.heap, vm.heap.identity(v.asRef()), @intFromPtr(o))) {
        b.freeHandle(h);
        return memoryError(b);
    }
    hd.kind = .mirror;
    hd.handle = h;
}

/// The guest str of a compact string C wrote.
fn strValue(b: *Bridge, o: *Object) Err!Value {
    const n = strLen(o);
    var len: usize = 0;
    var scratch: [4]u8 = undefined;
    for (0..n) |i| len += text.encodeCp(strChar(o, i), &scratch);
    const raw = b.heap.alloc(@max(len, 1)) orelse return memoryError(b);
    defer b.heap.free(raw);
    var at: usize = 0;
    for (0..n) |i| at += text.encodeCp(strChar(o, i), raw[at..][0..4]);
    assert(at == len);
    return text.newStrChars(b.vm, raw[0..len], @intCast(n));
}

/// The twin of the C instance `o`: the guest instance that stands for it and holds one
/// reference to it, made on its first crossing and again after the last one died. A twin in
/// the finalizer queue counts as dead, since its finalizer drops its reference whatever runs
/// before it.
fn twin(b: *Bridge, o: *Object) Err!Value {
    const vm = b.vm;
    const hd = b.heap.header(o);
    if (hd.handle != 0) {
        const t = vm.heap.field(b.value(hd.handle).asRef(), 0).*;
        if (t.isRef() and vm.heap.header(t.asRef()).flags & heap_mod.finalized == 0) return t;
    }
    const obj = try newTwin(b, o);
    try bindTwin(b, o, obj);
    return obj;
}

/// Whether the guest cell at `off` is a twin whose entry still names its instance: one in
/// the C heap, or a static object outside it.
pub fn isTwin(b: *Bridge, off: u32) bool {
    const id = b.vm.heap.header(off).id;
    if (id == 0) return false;
    const addr = b.mirrors.get(id) orelse return false;
    const o: *Object = @ptrFromInt(@as(usize, @intCast(addr)));
    if (b.heap.contains(o)) return b.heap.header(o).kind == .instance;
    const entry = b.foreign.get(addr) orelse return false;
    return entry & weak_bit != 0;
}

/// Make the guest instance `obj` the twin of the C instance `o`, which holds one reference
/// to `o` from then on.
pub fn bindTwin(b: *Bridge, o: *Object, obj: Value) Err!void {
    const vm = b.vm;
    const hd = b.heap.header(o);
    assert(obj.isRef());
    const weak = try vm.heap.allocValues(.weakcell, 0, 1, .none);
    vm.heap.field(weak, 0).* = obj;
    if (hd.handle == 0) {
        hd.handle = b.newHandle(.ref(weak));
        if (hd.handle == 0) return memoryError(b);
    } else b.setValue(hd.handle, .ref(weak));
    if (!b.mirrors.put(&b.heap, vm.heap.identity(obj.asRef()), @intFromPtr(o))) return memoryError(b);
    incref(o);
}

fn newTwin(b: *Bridge, o: *Object) Err!Value {
    const cls = try types.classOfReady(b, o.ty.?);
    if (object.layoutKind(b.vm, cls.asRef()) == .instance) return object.newInstance(b.vm, cls.asRef());
    // A C subclass of float or complex boxes the value its struct holds, as a Python
    // subclass boxes the value its `__new__` received.
    var t: ?*abi.Type = o.ty;
    var depth: u32 = 0;
    while (t) |cur| : (t = cur.base_type) {
        depth += 1;
        assert(depth <= 64);
        if (cur == &s.PyFloat_Type or cur == &s.PyComplex_Type) {
            return nat_num.boxAs(b.vm, cls.asRef(), try payloadOf(b, o, cur));
        }
    }
    return object.newInstance(b.vm, cls.asRef());
}

/// The twin of a C instance outside the C heap, such as a static object of an extension.
fn staticTwin(b: *Bridge, o: *Object) Err!Value {
    const vm = b.vm;
    const addr = @intFromPtr(o);
    if (b.foreign.get(addr)) |entry| {
        const t = vm.heap.field(b.value(@intCast(entry & 0xFFFF_FFFF)).asRef(), 0).*;
        if (t.isRef() and vm.heap.header(t.asRef()).flags & heap_mod.finalized == 0) return t;
    }
    const obj = try newTwin(b, o);
    const weak = try vm.heap.allocValues(.weakcell, 0, 1, .none);
    vm.heap.field(weak, 0).* = obj;
    const h = if (b.foreign.get(addr)) |entry| @as(u32, @intCast(entry & 0xFFFF_FFFF)) else b.newHandle(.ref(weak));
    if (h == 0) return memoryError(b);
    b.setValue(h, .ref(weak));
    if (!b.foreign.put(&b.heap, addr, h | weak_bit)) return memoryError(b);
    if (!b.mirrors.put(&b.heap, vm.heap.identity(obj.asRef()), addr)) return memoryError(b);
    incref(o);
    return obj;
}

/// Release a mirror or an object C built whose count reached zero (law X3). The bridge's
/// static types and type mirrors name it as their deallocator.
pub fn deallocMirror(b: *Bridge, o: *Object) void {
    assert(b.heap.contains(o));
    const hd = b.heap.header(o);
    // A mirror the cycle pass freed has no handle (cycles.zig).
    if (hd.kind == .mirror and hd.handle != 0) {
        const v = b.value(hd.handle);
        if (v.isRef()) b.mirrors.remove(b.vm.heap.identity(v.asRef()));
        b.freeHandle(hd.handle);
        hd.handle = 0;
    }
    switch (shapeOf(hd)) {
        .tuple => for (tupleItems(o)) |item| if (item) |i| decref(i),
        .list => {
            for (listItems(o)) |item| if (item) |i| decref(i);
            const l: *abi.List = @ptrCast(o);
            if (l.items) |items| b.heap.free(@ptrCast(items));
        },
        .dict => {
            const extra = dictExtra(o);
            if (extra.lent) |lent| {
                for (lent[0..extra.lent_len]) |item| if (item) |i| decref(i);
                b.heap.free(@ptrCast(lent));
            }
        },
        .bytearray => {
            const ba: *abi.ByteArray = @ptrCast(o);
            if (ba.bytes) |bytes| b.heap.free(@ptrCast(bytes));
        },
        .plain, .module, .native => {},
    }
    if (o.ty) |ty| if (ty.flags & abi.tpflags_unicode_subclass != 0) freeStr(b, o);
    b.heap.free(o);
}

/// Copy the guest bytearray's bytes into the C copy its mirror owns, which the mirror frees
/// when it dies. A guest bytearray moves with each collection, so C reads and exports the
/// copy, and C's writes to it never reach the guest. While an export holds the copy, it
/// keeps its address, so a longer bytearray refreshes nothing. Returns false when the C
/// heap is full.
pub fn syncByteArray(b: *Bridge, o: *Object) bool {
    const hd = b.heap.header(o);
    assert(hd.kind == .mirror);
    assert(shapeOf(hd) == .bytearray);
    const ba: *abi.ByteArray = @ptrCast(o);
    const data = seq.bytesOf(b.vm, b.value(hd.handle));
    const n: abi.Ssize = @intCast(data.len);
    if (n + 1 > ba.alloc) {
        if (ba.exports > 0) return true;
        const raw = if (ba.bytes) |old| b.heap.realloc(@ptrCast(old), data.len + 1) else b.heap.alloc(data.len + 1);
        const fresh: [*]u8 = @ptrCast(raw orelse return false);
        ba.bytes = fresh;
        ba.start = fresh;
        ba.alloc = n + 1;
    }
    const bytes = ba.bytes.?;
    @memcpy(bytes[0..data.len], data);
    bytes[data.len] = 0;
    ba.base.size = n;
    return true;
}

/// Keep one reference to `item` in the dict mirror `d` until `d` dies, so a borrowed result
/// of `PyDict_GetItem` stays valid while C holds the dict.
pub fn lend(b: *Bridge, d: *Object, item: *Object) bool {
    if (!b.heap.contains(d) or shapeOf(b.heap.header(d)) != .dict) return true;
    const extra = dictExtra(d);
    if (extra.lent) |lent| for (lent[0..extra.lent_len]) |held| {
        if (held == item) {
            decref(item);
            return true;
        }
    };
    if (extra.lent_len == extra.lent_cap) {
        const cap: u32 = if (extra.lent_cap == 0) 8 else extra.lent_cap * 2;
        const size = @as(usize, cap) * @sizeOf(usize);
        const raw = if (extra.lent) |old| b.heap.realloc(@ptrCast(old), size) else b.heap.alloc(size);
        extra.lent = @ptrCast(@alignCast(raw orelse return false));
        extra.lent_cap = cap;
    }
    extra.lent.?[extra.lent_len] = item;
    extra.lent_len += 1;
    return true;
}
