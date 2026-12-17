//! The object model: classes and their method resolution order, attribute lookup with
//! descriptors, instances, functions, tuples and exceptions.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const call_mod = @import("call.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const natives = @import("natives.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Kind = heap_mod.Kind;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const Cls = vm_mod.Cls;
const F = vm_mod.F;
const Fn = vm_mod.Fn;
const K = vm_mod.K;

/// Exception fields.
pub const EX = struct {
    pub const args = 0;
    pub const traceback = 1;
    pub const cause = 2;
    pub const context = 3;
    pub const suppress = 4;
    pub const notes = 5;
    pub const dict = 6;
    pub const count = 7;
};

/// Traceback entries: a tuple of the frame, its line and the next entry.
pub const TB = struct {
    pub const frame = 0;
    pub const line = 1;
    pub const next = 2;
};

// Tuples.

pub inline fn tupleLen(vm: *const Vm, t: u32) u32 {
    const hd = vm.heap.header(t);
    assert(hd.kind == .tuple);
    const n: u32 = @intCast(vm.heap.values(t).len);
    return n - @intFromBool(hd.flags & heap_mod.has_dict != 0);
}

pub inline fn tupleItems(vm: *const Vm, t: u32) []Value {
    return vm.heap.values(t)[0..tupleLen(vm, t)];
}

pub fn newTuple(vm: *Vm, items: []const Value) Err!Value {
    if (items.len == 0 and vm.roots.empty_tuple != 0) return .ref(vm.roots.empty_tuple);
    const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(items.len), .none);
    @memcpy(vm.heap.values(t), items);
    return .ref(t);
}

pub fn newSlice(vm: *Vm, start: Value, stop: Value, step: Value) Err!Value {
    const s = try vm.heap.allocValues(.slice, vm.class(.slice), 3, .none);
    const v = vm.heap.values(s);
    v[0] = start;
    v[1] = stop;
    v[2] = step;
    return .ref(s);
}

pub inline fn moduleDict(vm: *const Vm, m: u32) u32 {
    return vm.heap.field(m, 0).asRef();
}

// Classes.

pub inline fn classOf(vm: *const Vm, v: Value) u32 {
    if (v.isFloat()) return vm.class(.float);
    return switch (v.tag().?) {
        .int => vm.class(.int),
        .boolean => vm.class(.bool),
        .special => switch (v) {
            .none => vm.class(.none_type),
            .not_implemented => vm.class(.not_implemented_type),
            .ellipsis => vm.class(.ellipsis),
            else => vm.class(.object),
        },
        .ref => vm.heap.header(v.asRef()).cls,
    };
}

pub fn className(vm: *const Vm, cls: u32) []const u8 {
    return text.slice(vm, vm.heap.field(cls, K.name).*);
}

pub fn typeName(vm: *const Vm, v: Value) []const u8 {
    return className(vm, classOf(vm, v));
}

pub fn layout(vm: *const Vm, cls: u32) i64 {
    return vm.heap.field(cls, K.layout).asSmall();
}

pub fn layoutKind(vm: *const Vm, cls: u32) Kind {
    return @fromBackingInt(@as(u8, @truncate(@as(u64, @bitCast(layout(vm, cls))))));
}

pub fn isBuiltinClass(vm: *const Vm, cls: u32) bool {
    return layout(vm, cls) & vm_mod.builtin_class != 0;
}

pub fn mro(vm: *const Vm, cls: u32) []Value {
    return tupleItems(vm, vm.heap.field(cls, K.mro).asRef());
}

pub fn isSubclass(vm: *const Vm, cls: u32, base: u32) bool {
    if (cls == base) return true;
    for (mro(vm, cls)) |c| if (c.asRef() == base) return true;
    return false;
}

pub fn isInstance(vm: *const Vm, v: Value, cls: u32) bool {
    return isSubclass(vm, classOf(vm, v), cls);
}

pub fn isClass(vm: *const Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .class;
}

/// Find `key` in the class's method resolution order, without descriptors.
pub fn lookupClass(vm: *Vm, cls: u32, key: Value) Err!?Value {
    for (mro(vm, cls)) |c| {
        if (try coll.dictGet(vm, vm.heap.field(c.asRef(), K.dict).asRef(), key)) |v| return v;
    }
    return null;
}

/// The instance dict of an object, or null when it has none.
pub fn instanceDict(vm: *const Vm, v: Value) ?u32 {
    if (!v.isRef()) return null;
    const off = v.asRef();
    const hd = vm.heap.header(off);
    const d: Value = switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0).*,
        .function => vm.heap.field(off, Fn.dict).*,
        .exception => vm.heap.field(off, EX.dict).*,
        .class => vm.heap.field(off, K.dict).*,
        else => if (hd.flags & heap_mod.has_dict != 0) blk: {
            const all = vm.heap.values(off);
            break :blk all[all.len - 1];
        } else return null,
    };
    if (d == .none or d == .empty) return null;
    return d.asRef();
}

fn ensureDict(vm: *Vm, v: Value) Err!?u32 {
    if (instanceDict(vm, v)) |d| return d;
    if (!v.isRef()) return null;
    const off = v.asRef();
    const hd = vm.heap.header(off);
    const slot: *Value = switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0),
        .function => vm.heap.field(off, Fn.dict),
        .exception => vm.heap.field(off, EX.dict),
        else => if (hd.flags & heap_mod.has_dict != 0) blk: {
            const all = vm.heap.values(off);
            break :blk &all[all.len - 1];
        } else return null,
    };
    if (slot.* == .empty and hd.kind == .instance) return null;
    const d = try coll.newDict(vm, 0);
    // Re-read the slot: the allocation does not move cells, but keep the order explicit.
    switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0).* = d,
        .function => vm.heap.field(off, Fn.dict).* = d,
        .exception => vm.heap.field(off, EX.dict).* = d,
        else => {
            const all = vm.heap.values(off);
            all[all.len - 1] = d;
        },
    }
    return d.asRef();
}

fn isKind(vm: *const Vm, v: Value, k: Kind) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == k;
}

/// True when the attribute is a data descriptor: a property, or a Python object whose class
/// defines `__set__` or `__delete__`.
fn isDataDescriptor(vm: *Vm, attr: Value) Err!bool {
    if (isKind(vm, attr, .property)) return true;
    if (!attr.isRef()) return false;
    const cls = classOf(vm, attr);
    if (isBuiltinClass(vm, cls)) return false;
    if (try lookupClass(vm, cls, vm.name(.__set__)) != null) return true;
    return try lookupClass(vm, cls, vm.name(.__delete__)) != null;
}

fn hasGet(vm: *Vm, attr: Value) Err!bool {
    if (!attr.isRef()) return false;
    const cls = classOf(vm, attr);
    if (isBuiltinClass(vm, cls)) return false;
    return try lookupClass(vm, cls, vm.name(.__get__)) != null;
}

pub fn bindMethod(vm: *Vm, func: Value, self: Value) Err!Value {
    const m = try vm.heap.allocValues(.method, vm.class(.method), 2, .none);
    vm.heap.field(m, 0).* = func;
    vm.heap.field(m, 1).* = self;
    return .ref(m);
}

/// True for an unbound native of a class, a method descriptor that binds its receiver. A
/// builtin function stored on a class stays unbound, as in CPython.
fn isMethodNative(vm: *Vm, v: Value) bool {
    if (!isKind(vm, v, .native)) return false;
    if (vm.heap.field(v.asRef(), 1).* != .empty) return false;
    return classOf(vm, v) == vm.class(.method_descriptor);
}

fn bindNative(vm: *Vm, native: Value, self: Value) Err!Value {
    const off = native.asRef();
    const n = try vm.heap.allocValues(.native, vm.class(.builtin_function), 3, .none);
    vm.heap.field(n, 0).* = vm.heap.field(off, 0).*;
    vm.heap.field(n, 1).* = self;
    vm.heap.field(n, 2).* = vm.heap.field(off, 2).*;
    return .ref(n);
}

/// Apply the descriptor protocol to a class attribute found for `obj` of class `cls`.
fn bind(vm: *Vm, attr: Value, obj: Value, cls: u32) Err!Outcome {
    if (!attr.isRef()) return .{ .value = attr };
    switch (vm.heap.kind(attr.asRef())) {
        .function => return .{ .value = if (obj == .none and false) attr else try bindMethod(vm, attr, obj) },
        .native => {
            if (!isMethodNative(vm, attr)) return .{ .value = attr };
            return .{ .value = try bindNative(vm, attr, obj) };
        },
        .classmethod => return .{ .value = try bindAny(vm, vm.heap.field(attr.asRef(), 0).*, .ref(cls)) },
        .staticmethod => return .{ .value = vm.heap.field(attr.asRef(), 0).* },
        .property => {
            const fget = vm.heap.field(attr.asRef(), 0).*;
            if (fget == .none) return vm.raiseMsg(.AttributeError, "property has no getter");
            return call_mod.prepare(vm, fget, .empty, &.{obj}, .none);
        },
        else => {
            if (try hasGet(vm, attr)) return vm.preludeCall("_descr_get", &.{ attr, obj, .ref(cls) });
            return .{ .value = attr };
        },
    }
}

fn bindAny(vm: *Vm, func: Value, self: Value) Err!Value {
    if (isKind(vm, func, .native) and vm.heap.field(func.asRef(), 1).* == .empty) return bindNative(vm, func, self);
    return bindMethod(vm, func, self);
}

pub fn getAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    try vm.charge(1);
    if (isClass(vm, obj)) return getClassAttr(vm, obj.asRef(), key);
    if (isKind(vm, obj, .module)) return getModuleAttr(vm, obj, key);
    if (isKind(vm, obj, .super)) return superGetAttr(vm, obj, key);
    const cls = classOf(vm, obj);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__getattribute__))) |ga| {
            if (!isKind(vm, ga, .native)) return call_mod.prepare(vm, ga, .empty, &.{ obj, key }, .none);
        }
    }
    return genericGetAttr(vm, obj, key);
}

/// `object.__getattribute__`: data descriptors, the instance dict, then other class
/// attributes and `__getattr__`.
pub fn genericGetAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    if (isClass(vm, obj)) return getClassAttr(vm, obj.asRef(), key);
    if (isKind(vm, obj, .module)) return getModuleAttr(vm, obj, key);
    const cls = classOf(vm, obj);
    const attr = try lookupClass(vm, cls, key);
    if (attr) |a| if (try isDataDescriptor(vm, a)) {
        if (isKind(vm, a, .property)) return bind(vm, a, obj, cls);
        return vm.preludeCall("_descr_get", &.{ a, obj, .ref(cls) });
    };
    if (attr == null and std.mem.eql(u8, text.slice(vm, key), "__dict__")) {
        // The `__dict__` descriptor of every class whose instances carry a dict.
        if (try ensureDict(vm, obj)) |d| return .{ .value = .ref(d) };
    }
    if (instanceDict(vm, obj)) |d| {
        if (try coll.dictGet(vm, d, key)) |v| return .{ .value = v };
    }
    if (attr) |a| return bind(vm, a, obj, cls);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__getattr__))) |hook| {
            return call_mod.prepare(vm, hook, .empty, &.{ obj, key }, .none);
        }
    }
    return attributeError(vm, obj, key);
}

/// An attribute through `super`: the receiver type's MRO after the start class.
pub fn superGetAttr(vm: *Vm, sup: Value, key: Value) Err!Outcome {
    const f = vm.heap.values(sup.asRef());
    const start = f[0];
    const obj = f[1];
    const obj_type = f[2];
    if (obj_type != .none and !std.mem.eql(u8, text.slice(vm, key), "__class__")) {
        const order = mro(vm, obj_type.asRef());
        var i: usize = 0;
        while (i < order.len and order[i] != start) : (i += 1) {}
        i += 1;
        while (i < order.len) : (i += 1) {
            const c = mro(vm, obj_type.asRef())[i].asRef();
            if (try coll.dictGet(vm, vm.heap.field(c, K.dict).asRef(), key)) |a| {
                if (!a.isRef()) return .{ .value = a };
                // A class receiver binds class methods to itself and leaves functions plain.
                if (obj == obj_type) {
                    return switch (vm.heap.kind(a.asRef())) {
                        .classmethod => .{ .value = try bindAny(vm, vm.heap.field(a.asRef(), 0).*, obj) },
                        .staticmethod => .{ .value = vm.heap.field(a.asRef(), 0).* },
                        else => if (try hasGet(vm, a)) vm.preludeCall("_descr_get", &.{ a, .none, obj }) else .{ .value = a },
                    };
                }
                return bind(vm, a, obj, obj_type.asRef());
            }
        }
    }
    const cls = classOf(vm, sup);
    if (try lookupClass(vm, cls, key)) |a| return bind(vm, a, sup, cls);
    return vm.raiseFmt(.AttributeError, "'super' object has no attribute '{s}'", .{text.slice(vm, key)});
}

fn attributeError(vm: *Vm, obj: Value, key: Value) Err {
    const n = text.slice(vm, key);
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "'{s}' object has no attribute '{s}'", .{ typeName(vm, obj), n }) catch "attribute missing";
    const s = try text.newStr(vm, msg);
    const e = try newException(vm, vm.class(.AttributeError), &.{s});
    try setExcAttr(vm, e, vm.name(.name), key);
    try setExcAttr(vm, e, try text.intern(vm, "obj"), obj);
    return vm.throw(e);
}

fn getModuleAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    const d = moduleDict(vm, obj.asRef());
    if (try coll.dictGet(vm, d, key)) |v| return .{ .value = v };
    if (std.mem.eql(u8, text.slice(vm, key), "__dict__")) return .{ .value = .ref(d) };
    if (std.mem.eql(u8, text.slice(vm, key), "__class__")) return .{ .value = .ref(classOf(vm, obj)) };
    if (try coll.dictGet(vm, d, vm.name(.__getattr__))) |hook| return call_mod.prepare(vm, hook, .empty, &.{key}, .none);
    const mname = try coll.dictGet(vm, d, vm.name(.__name__)) orelse Value.none;
    const shown = if (text.isStr(vm, mname)) text.slice(vm, mname) else "?";
    return vm.raiseFmt(.AttributeError, "module '{s}' has no attribute '{s}'", .{ shown, text.slice(vm, key) });
}

fn getClassAttr(vm: *Vm, cls: u32, key: Value) Err!Outcome {
    const meta = classOf(vm, .ref(cls));
    const meta_attr = try lookupClass(vm, meta, key);
    if (meta_attr) |a| if (try isDataDescriptor(vm, a)) return bind(vm, a, .ref(cls), meta);
    if (try lookupClass(vm, cls, key)) |a| {
        if (!a.isRef()) return .{ .value = a };
        return switch (vm.heap.kind(a.asRef())) {
            .classmethod => .{ .value = try bindAny(vm, vm.heap.field(a.asRef(), 0).*, .ref(cls)) },
            .staticmethod => .{ .value = vm.heap.field(a.asRef(), 0).* },
            .function, .native, .property => .{ .value = a },
            else => if (try hasGet(vm, a)) vm.preludeCall("_descr_get", &.{ a, .none, .ref(cls) }) else .{ .value = a },
        };
    }
    if (meta_attr) |a| return bind(vm, a, .ref(cls), meta);
    if (!isBuiltinClass(vm, meta)) {
        if (try lookupClass(vm, meta, vm.name(.__getattr__))) |hook| {
            return call_mod.prepare(vm, hook, .empty, &.{ .ref(cls), key }, .none);
        }
    }
    return vm.raiseFmt(.AttributeError, "type object '{s}' has no attribute '{s}'", .{ className(vm, cls), text.slice(vm, key) });
}

/// The attribute for `load_method`: a function or native method found on the class and not
/// shadowed by the instance, to call with the receiver as its first argument. Null otherwise.
pub fn lookupMethod(vm: *Vm, receiver: Value, key: Value) Err!?Value {
    if (isClass(vm, receiver) or isKind(vm, receiver, .module)) return null;
    const cls = classOf(vm, receiver);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__getattribute__))) |ga| if (!isKind(vm, ga, .native)) return null;
    }
    const attr = try lookupClass(vm, cls, key) orelse return null;
    const is_method = isKind(vm, attr, .function) or isMethodNative(vm, attr);
    if (!is_method) return null;
    if (instanceDict(vm, receiver)) |d| {
        if (try coll.dictGet(vm, d, key) != null) return null;
    }
    return attr;
}

/// A special method looked up on the type, bound to `obj`, as CPython's `_PyObject_LookupSpecial`.
pub fn lookupSpecial(vm: *Vm, obj: Value, key: Value) Err!?Value {
    const cls = classOf(vm, obj);
    const attr = try lookupClass(vm, cls, key) orelse return null;
    if (!attr.isRef()) return attr;
    return switch (vm.heap.kind(attr.asRef())) {
        .function => try bindMethod(vm, attr, obj),
        .native => if (isMethodNative(vm, attr)) try bindNative(vm, attr, obj) else attr,
        .classmethod => try bindAny(vm, vm.heap.field(attr.asRef(), 0).*, .ref(cls)),
        .staticmethod => vm.heap.field(attr.asRef(), 0).*,
        else => attr,
    };
}

pub fn setAttr(vm: *Vm, obj: Value, key: Value, value: Value) Err!Outcome {
    try vm.charge(1);
    if (isClass(vm, obj)) {
        const cls = obj.asRef();
        if (isBuiltinClass(vm, cls)) {
            return vm.typeError("cannot set '{s}' attribute of immutable type '{s}'", .{ text.slice(vm, key), className(vm, cls) });
        }
        const meta = classOf(vm, obj);
        if (!isBuiltinClass(vm, meta)) {
            if (try lookupClass(vm, meta, vm.name(.__setattr__))) |hook| if (!isKind(vm, hook, .native)) {
                return call_mod.prepare(vm, hook, .empty, &.{ obj, key, value }, .none);
            };
        }
        try coll.dictSet(vm, vm.heap.field(cls, K.dict).asRef(), key, value);
        noteSpecial(vm, cls, key);
        return .none;
    }
    const cls = classOf(vm, obj);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__setattr__))) |hook| if (!isKind(vm, hook, .native)) {
            return call_mod.prepare(vm, hook, .empty, &.{ obj, key, value }, .none);
        };
    }
    return genericSetAttr(vm, obj, key, value);
}

/// `object.__setattr__`: data descriptors first, then the instance dict.
pub fn genericSetAttr(vm: *Vm, obj: Value, key: Value, value: Value) Err!Outcome {
    const cls = classOf(vm, obj);
    if (try lookupClass(vm, cls, key)) |attr| {
        if (isKind(vm, attr, .property)) {
            const fset = vm.heap.field(attr.asRef(), 1).*;
            if (fset == .none) return readOnly(vm, obj, key, attr);
            return discard(try call_mod.prepare(vm, fset, .empty, &.{ obj, value }, .none));
        }
        if (try isDataDescriptor(vm, attr)) {
            return discard(try vm.preludeCall("_descr_set", &.{ attr, obj, value }));
        }
    }
    const d = try ensureDict(vm, obj) orelse {
        if (isBuiltinClass(vm, cls)) {
            return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '{s}' and no __dict__ for setting new attributes", .{ typeName(vm, obj), text.slice(vm, key) });
        }
        return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '{s}'", .{ typeName(vm, obj), text.slice(vm, key) });
    };
    try coll.dictSet(vm, d, key, value);
    return .none;
}

fn readOnly(vm: *Vm, obj: Value, key: Value, attr: Value) Err {
    _ = attr;
    return vm.raiseFmt(.AttributeError, "property '{s}' of '{s}' object has no setter", .{ text.slice(vm, key), typeName(vm, obj) });
}

/// A setter's frame: its result is dropped, as a statement's.
fn discard(outcome: Outcome) Outcome {
    return switch (outcome) {
        .value => .none,
        else => outcome,
    };
}

pub fn noteSpecialPublic(vm: *Vm, cls: u32, key: Value) void {
    noteSpecial(vm, cls, key);
}

fn noteSpecial(vm: *Vm, cls: u32, key: Value) void {
    const n = text.slice(vm, key);
    if (std.mem.eql(u8, n, "__eq__") or std.mem.eql(u8, n, "__hash__")) {
        const f = vm.heap.field(cls, K.layout);
        f.* = Value.small(f.asSmall() | vm_mod.custom_eq).?;
    }
}

pub fn delAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    try vm.charge(1);
    const cls = classOf(vm, obj);
    if (!isClass(vm, obj) and !isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__delattr__))) |hook| if (!isKind(vm, hook, .native)) {
            return discard(try call_mod.prepare(vm, hook, .empty, &.{ obj, key }, .none));
        };
        if (try lookupClass(vm, cls, key)) |attr| if (isKind(vm, attr, .property)) {
            const fdel = vm.heap.field(attr.asRef(), 2).*;
            if (fdel == .none) return vm.raiseFmt(.AttributeError, "property '{s}' of '{s}' object has no deleter", .{ text.slice(vm, key), typeName(vm, obj) });
            return discard(try call_mod.prepare(vm, fdel, .empty, &.{obj}, .none));
        };
    }
    if (isClass(vm, obj) and isBuiltinClass(vm, obj.asRef())) {
        return vm.typeError("cannot delete '{s}' attribute of immutable type '{s}'", .{ text.slice(vm, key), className(vm, obj.asRef()) });
    }
    const d = instanceDict(vm, obj) orelse return attributeError(vm, obj, key);
    if (!try coll.dictDelete(vm, d, key)) return attributeError(vm, obj, key);
    return .none;
}

// Functions.

/// `make_function`: the code on top, then the closure, annotations, keyword defaults and
/// defaults the flags name.
pub fn makeFunction(vm: *Vm, frame: u32, flags: u32) Err!Value {
    const n = @popCount(flags) + 1;
    const items = vm.top(n);
    const c = items[n - 1];
    var i: u32 = 0;
    const defaults: Value = if (flags & 1 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const kwdefaults: Value = if (flags & 2 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const annotations: Value = if (flags & 4 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const closure: Value = if (flags & 8 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const f = try vm.heap.allocValues(.function, vm.class(.function), Fn.count, .none);
    const globals = vm.heap.field(frame, F.globals).*;
    const v = vm.heap.values(f);
    v[Fn.code_] = c;
    v[Fn.globals] = globals;
    v[Fn.defaults] = defaults;
    v[Fn.kwdefaults] = kwdefaults;
    v[Fn.closure] = closure;
    v[Fn.name] = vm.heap.field(c.asRef(), vm_mod.C.name).*;
    v[Fn.qualname] = vm.heap.field(c.asRef(), vm_mod.C.qualname).*;
    v[Fn.dict] = .none;
    v[Fn.annotations] = annotations;
    v[Fn.module] = try coll.dictGet(vm, globals.asRef(), vm.name(.__name__)) orelse .none;
    const consts = tupleItems(vm, vm.heap.field(c.asRef(), vm_mod.C.consts).asRef());
    const is_fn = vm.codeInt(c.asRef(), vm_mod.C.flags) & @import("code.zig").flags.optimized != 0;
    v[Fn.doc] = if (is_fn and consts.len > 0 and text.isStr(vm, consts[0])) consts[0] else .none;
    return .ref(f);
}

pub fn setupClass(vm: *Vm, cls: Value) Err!Outcome {
    _ = vm;
    _ = cls;
    return .none;
}

/// The C3 linearization of a new class with `bases`.
pub fn computeMro(vm: *Vm, cls: u32, bases: []const Value) Err!Value {
    var seqs: [32][]const Value = undefined;
    var starts: [32]u32 = @splat(0);
    if (bases.len + 1 > seqs.len) return vm.raiseMsg(.TypeError, "too many base classes");
    for (bases, 0..) |b, i| seqs[i] = mro(vm, b.asRef());
    seqs[bases.len] = bases;
    const nseq = bases.len + 1;
    var out: [128]Value = undefined;
    out[0] = .ref(cls);
    var n: u32 = 1;
    while (true) {
        var candidate: ?Value = null;
        for (0..nseq) |i| {
            if (starts[i] >= seqs[i].len) continue;
            const head = seqs[i][starts[i]];
            var in_tail = false;
            for (0..nseq) |j| {
                const tail = seqs[j][@min(starts[j] + 1, seqs[j].len)..];
                for (tail) |t| if (t == head) {
                    in_tail = true;
                };
            }
            if (!in_tail) {
                candidate = head;
                break;
            }
        }
        const head = candidate orelse {
            var remaining = false;
            for (0..nseq) |i| if (starts[i] < seqs[i].len) {
                remaining = true;
            };
            if (!remaining) break;
            return mroConflict(vm, bases);
        };
        if (n == out.len) return vm.raiseMsg(.TypeError, "class hierarchy too deep");
        out[n] = head;
        n += 1;
        for (0..nseq) |i| {
            if (starts[i] < seqs[i].len and seqs[i][starts[i]] == head) starts[i] += 1;
        }
    }
    return newTuple(vm, out[0..n]);
}

fn mroConflict(vm: *Vm, bases: []const Value) Err {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll("Cannot create a consistent method resolution order (MRO) for bases ") catch {};
    for (bases, 0..) |b, i| {
        if (i > 0) w.writeAll(", ") catch {};
        w.writeAll(className(vm, b.asRef())) catch {};
    }
    return vm.raiseMsg(.TypeError, w.buffered());
}

/// `type.__new__(meta, name, bases, namespace)`: build the class. The prelude runs the
/// `__set_name__` and `__init_subclass__` hooks after it.
pub fn newClass(vm: *Vm, meta: u32, name: Value, bases_in: Value, ns: u32) Err!Value {
    var bases_buf: [32]Value = undefined;
    var bases: []const Value = tupleItems(vm, bases_in.asRef());
    if (bases.len == 0) {
        bases_buf[0] = .ref(vm.class(.object));
        bases = bases_buf[0..1];
    }
    var kind: Kind = .instance;
    var flags: i64 = 0;
    for (bases) |b| {
        if (!isClass(vm, b)) return vm.typeError("bases must be types", .{});
        const bl = layout(vm, b.asRef());
        if (bl & vm_mod.final_class != 0) {
            return vm.typeError("type '{s}' is not an acceptable base type", .{className(vm, b.asRef())});
        }
        const bk = layoutKind(vm, b.asRef());
        if (bk != .instance) {
            if (kind != .instance and kind != bk) return vm.typeError("multiple bases have instance lay-out conflict", .{});
            kind = bk;
        }
        flags |= bl & (vm_mod.custom_eq);
    }
    const cls = try vm.heap.allocValues(.class, meta, K.count, .none);
    const d = try coll.copyDict(vm, ns);
    const qual = try coll.dictGet(vm, d.asRef(), vm.name(.__qualname__)) orelse name;
    _ = try coll.dictDelete(vm, d.asRef(), vm.name(.__qualname__));
    _ = try coll.dictDelete(vm, d.asRef(), vm.name(.__classcell__));
    const bases_tuple = try newTuple(vm, bases);
    if (try coll.dictGet(vm, d.asRef(), vm.name(.__eq__)) != null or try coll.dictGet(vm, d.asRef(), vm.name(.__hash__)) != null) {
        flags |= vm_mod.custom_eq;
    }
    flags |= vm_mod.instance_dict;
    const v = vm.heap.values(cls);
    v[K.name] = name;
    v[K.qualname] = qual;
    v[K.bases] = bases_tuple;
    v[K.dict] = d;
    v[K.layout] = Value.small(@as(i64, @backingInt(kind)) | flags).?;
    v[K.module] = try coll.dictGet(vm, d.asRef(), vm.name(.__module__)) orelse .none;
    v[K.mro] = try computeMro(vm, cls, bases);
    // A class that defines `__eq__` without `__hash__` is unhashable.
    if (try coll.dictGet(vm, d.asRef(), vm.name(.__eq__)) != null and try coll.dictGet(vm, d.asRef(), vm.name(.__hash__)) == null) {
        try coll.dictSet(vm, d.asRef(), vm.name(.__hash__), .none);
    }
    if (try coll.dictGet(vm, ns, vm.name(.__classcell__))) |cell| {
        if (cell.isRef() and vm.heap.kind(cell.asRef()) == .cell) vm.heap.field(cell.asRef(), 0).* = .ref(cls);
    }
    try wrapImplicit(vm, d.asRef());
    return .ref(cls);
}

// `__new__` is a static method, and `__init_subclass__` and `__class_getitem__` are class
// methods, even when the class body defines them as plain functions.
fn wrapImplicit(vm: *Vm, d: u32) Err!void {
    if (try coll.dictGet(vm, d, vm.name(.__new__))) |f| if (isKind(vm, f, .function)) {
        const s = try vm.heap.allocValues(.staticmethod, vm.class(.staticmethod), 2, .none);
        vm.heap.field(s, 0).* = f;
        try coll.dictSet(vm, d, vm.name(.__new__), .ref(s));
    };
    for ([_]vm_mod.Name{ .__init_subclass__, .__class_getitem__ }) |n| {
        if (try coll.dictGet(vm, d, vm.name(n))) |f| if (isKind(vm, f, .function)) {
            const s = try vm.heap.allocValues(.classmethod, vm.class(.classmethod), 2, .none);
            vm.heap.field(s, 0).* = f;
            try coll.dictSet(vm, d, vm.name(n), .ref(s));
        };
    }
}

/// A new instance of `cls` with an empty dict, as `object.__new__` creates it.
pub fn newInstance(vm: *Vm, cls: u32) Err!Value {
    const kind = layoutKind(vm, cls);
    if (kind != .instance) return vm.typeError("object.__new__({s}) is not safe, use {s}.__new__()", .{ className(vm, cls), className(vm, cls) });
    const o = try vm.heap.allocValues(.instance, cls, 1, .none);
    return .ref(o);
}

// Exceptions.

pub fn newException(vm: *Vm, cls: u32, args: []const Value) Err!Value {
    const t = try newTuple(vm, args);
    const e = try vm.heap.allocValues(.exception, cls, EX.count, .none);
    const v = vm.heap.values(e);
    v[EX.args] = t;
    v[EX.suppress] = .false;
    return .ref(e);
}

pub fn setExcAttr(vm: *Vm, e: Value, key: Value, value: Value) Err!void {
    const d = try ensureDict(vm, e) orelse return;
    try coll.dictSet(vm, d, key, value);
}

pub fn getExcAttr(vm: *Vm, e: Value, key: Value) Err!?Value {
    const d = instanceDict(vm, e) orelse return null;
    return coll.dictGet(vm, d, key);
}

pub fn isException(vm: *const Vm, v: Value) bool {
    return isKind(vm, v, .exception);
}

/// The instance `raise` raises for `v`, or `.empty` when a class needs its Python constructor.
pub fn makeException(vm: *Vm, v: Value) Err!Value {
    if (isException(vm, v)) return v;
    if (isClass(vm, v) and isSubclass(vm, v.asRef(), vm.class(.BaseException))) {
        const init = try lookupClass(vm, v.asRef(), vm.name(.__init__));
        const new = try lookupClass(vm, v.asRef(), vm.name(.__new__));
        const plain_init = init == null or isKind(vm, init.?, .native);
        const plain_new = new == null or isKind(vm, new.?, .native) or
            (isKind(vm, new.?, .staticmethod) and isKind(vm, vm.heap.field(new.?.asRef(), 0).*, .native));
        if (plain_init and plain_new and layoutKind(vm, v.asRef()) == .exception) return newException(vm, v.asRef(), &.{});
        return .empty;
    }
    return vm.raiseMsg(.TypeError, "exceptions must derive from BaseException");
}

pub fn setCause(vm: *Vm, e: Value, cause: Value) Err!void {
    if (cause == .none) {
        vm.heap.field(e.asRef(), EX.cause).* = .none;
        vm.heap.field(e.asRef(), EX.suppress).* = .true;
        return;
    }
    const c = try makeException(vm, cause);
    if (c == .empty) return vm.raiseMsg(.TypeError, "exception causes must derive from BaseException");
    vm.heap.field(e.asRef(), EX.cause).* = c;
    vm.heap.field(e.asRef(), EX.suppress).* = .true;
}

/// Set `__context__` to the handled exception, breaking any cycle it would form.
pub fn setContext(vm: *Vm, e: Value, handled: Value) void {
    if (!isException(vm, e) or handled == .none or handled == e) return;
    if (!isException(vm, handled)) return;
    // Walk the handled exception's context chain and cut a link back to `e`.
    var o = handled;
    var steps: u32 = 0;
    while (steps < 1000) : (steps += 1) {
        const ctx = vm.heap.field(o.asRef(), EX.context).*;
        if (ctx == .none or !isException(vm, ctx)) break;
        if (ctx == e) {
            vm.heap.field(o.asRef(), EX.context).* = .none;
            break;
        }
        o = ctx;
    }
    vm.heap.field(e.asRef(), EX.context).* = handled;
}

/// Prepend a traceback entry for `frame`, as an exception passes through it.
pub fn addTraceback(vm: *Vm, e: Value, frame: u32) Err!void {
    if (!isException(vm, e)) return;
    const entry = try vm.heap.allocValues(.tuple, vm.class(.traceback), 3, .none);
    vm.heap.header(frame).flags |= heap_mod.escaped;
    const v = vm.heap.values(entry);
    v[TB.frame] = .ref(frame);
    v[TB.line] = Value.small(vm.lineOf(frame)).?;
    v[TB.next] = vm.heap.field(e.asRef(), EX.traceback).*;
    vm.heap.field(e.asRef(), EX.traceback).* = .ref(entry);
}

/// `check_exc_match`: test the exception below the top against the class or tuple on top.
pub fn excMatchKeep(vm: *Vm, e: Value, spec: Value) Err!Outcome {
    if (isClass(vm, spec)) {
        if (!isSubclass(vm, spec.asRef(), vm.class(.BaseException))) {
            return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
        }
        return .{ .value = .boolean(isInstance(vm, e, spec.asRef())) };
    }
    if (isKind(vm, spec, .tuple)) {
        for (tupleItems(vm, spec.asRef())) |item| {
            if (!isClass(vm, item) or !isSubclass(vm, item.asRef(), vm.class(.BaseException))) {
                return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
            }
        }
        for (tupleItems(vm, spec.asRef())) |item| {
            if (isInstance(vm, e, item.asRef())) return .{ .value = .true };
        }
        return .{ .value = .false };
    }
    return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
}

pub fn stopValue(vm: *Vm, e: Value) Value {
    const args = tupleItems(vm, vm.heap.field(e.asRef(), EX.args).asRef());
    if (getExcAttr(vm, e, vm.name(.value)) catch null) |v| return v;
    return if (args.len > 0) args[0] else .none;
}

pub fn exitCode(vm: *Vm, e: Value) Value {
    const args = tupleItems(vm, vm.heap.field(e.asRef(), EX.args).asRef());
    if (args.len == 0) return .none;
    if (args.len == 1) return args[0];
    return vm.heap.field(e.asRef(), EX.args).*;
}

// Protocol tests for `match`.

pub fn isMapping(vm: *Vm, v: Value) bool {
    const cls = classOf(vm, v);
    if (isSubclass(vm, cls, vm.class(.dict))) return true;
    const abc = coll.dictGet(vm, vm.roots.prelude, text.intern(vm, "_Mapping") catch return false) catch return false;
    if (abc) |m| if (isClass(vm, m)) return isSubclass(vm, cls, m.asRef());
    return false;
}

pub fn isSequence(vm: *Vm, v: Value) bool {
    const cls = classOf(vm, v);
    for ([_]Cls{ .str, .bytes, .bytearray }) |c| if (isSubclass(vm, cls, vm.class(c))) return false;
    for ([_]Cls{ .list, .tuple, .range, .memoryview }) |c| if (isSubclass(vm, cls, vm.class(c))) return true;
    const abc = coll.dictGet(vm, vm.roots.prelude, text.intern(vm, "_Sequence") catch return false) catch return false;
    if (abc) |m| if (isClass(vm, m)) return isSubclass(vm, cls, m.asRef());
    return false;
}

comptime {
    _ = natives;
}
