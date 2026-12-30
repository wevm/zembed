//! Natives of `object`, `type` and `super`, and the builtin functions that need the machine:
//! `print`, `len`, `isinstance`, `getattr`, `iter`, `next` and their relatives.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const capi = @import("capi/capi.zig");
const object = @import("object.zig");
const slots = @import("slots.zig");
const call_mod = @import("call.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const seq = @import("seq.zig");
const imports = @import("imports.zig");
const compiler = @import("compiler.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const K = vm_mod.K;
const F = vm_mod.F;
const C = vm_mod.C;

pub const entries = [_]Entry{
    .{ .owner = .{ .class = .object }, .name = "__new__", .func = objectNew, .kind = .static },
    .{ .owner = .{ .class = .object }, .name = "__init__", .func = objectInit },
    .{ .owner = .{ .class = .object }, .name = "__repr__", .func = objectRepr },
    .{ .owner = .{ .class = .object }, .name = "__str__", .func = objectStr },
    .{ .owner = .{ .class = .object }, .name = "__eq__", .func = objectEq },
    .{ .owner = .{ .class = .object }, .name = "__ne__", .func = objectNe },
    .{ .owner = .{ .class = .object }, .name = "__hash__", .func = objectHash },
    .{ .owner = .{ .class = .object }, .name = "__getattribute__", .func = objectGetattribute },
    .{ .owner = .{ .class = .object }, .name = "__setattr__", .func = objectSetattr },
    .{ .owner = .{ .class = .object }, .name = "__delattr__", .func = objectDelattr },
    .{ .owner = .{ .class = .object }, .name = "__init_subclass__", .func = objectInitSubclass, .kind = .classmethod },
    .{ .owner = .{ .class = .object }, .name = "__subclasshook__", .func = objectSubclasshook, .kind = .classmethod },
    .{ .owner = .{ .class = .object }, .name = "__format__", .func = objectFormat },
    .{ .owner = .{ .class = .object }, .name = "__class__", .func = objectClass, .kind = .property },
    .{ .owner = .{ .class = .object }, .name = "__class__", .func = objectSetClass, .kind = .setter },
    .{ .owner = .{ .class = .object }, .name = "__sizeof__", .func = objectSizeof },
    .{ .owner = .{ .class = .object }, .name = "__lt__", .func = notImplemented },
    .{ .owner = .{ .class = .object }, .name = "__le__", .func = notImplemented },
    .{ .owner = .{ .class = .object }, .name = "__gt__", .func = notImplemented },
    .{ .owner = .{ .class = .object }, .name = "__ge__", .func = notImplemented },
    .{ .owner = .{ .class = .type }, .name = "__new__", .func = typeNew, .kind = .static, .min = 1 },
    .{ .owner = .{ .class = .type }, .name = "__init__", .func = typeInit },
    .{ .owner = .{ .class = .type }, .name = "__call__", .func = typeCall },
    .{ .owner = .{ .class = .function }, .name = "__call__", .func = selfCall },
    .{ .owner = .{ .class = .method }, .name = "__call__", .func = selfCall },
    .{ .owner = .{ .class = .builtin_function }, .name = "__call__", .func = selfCall },
    .{ .owner = .{ .class = .method_descriptor }, .name = "__call__", .func = selfCall },
    .{ .owner = .{ .class = .type }, .name = "__repr__", .func = typeRepr },
    .{ .owner = .{ .class = .type }, .name = "mro", .func = typeMro },
    .{ .owner = .{ .class = .type }, .name = "__name__", .func = typeName, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__qualname__", .func = typeQualname, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__bases__", .func = typeBases, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__base__", .func = typeBase, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__mro__", .func = typeMroAttr, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__dict__", .func = typeDict, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__module__", .func = typeModule, .kind = .property },
    .{ .owner = .{ .class = .type }, .name = "__instancecheck__", .func = typeInstancecheck },
    .{ .owner = .{ .class = .type }, .name = "__subclasscheck__", .func = typeSubclasscheck },
    .{ .owner = .{ .class = .type }, .name = "__prepare__", .func = typePrepare, .kind = .classmethod },
    .{ .owner = .{ .class = .type }, .name = "__or__", .func = typeOr },
    .{ .owner = .{ .class = .type }, .name = "__ror__", .func = typeOr },
    .{ .owner = .{ .class = .super }, .name = "__new__", .func = superNew, .kind = .static },
    .{ .owner = .{ .class = .super }, .name = "__init__", .func = noop },
    .{ .owner = .{ .class = .super }, .name = "__getattribute__", .func = superGetattribute },
    .{
        .owner = .{ .class = .super },
        .name = "__thisclass__",
        .func = superThisclass,
        .kind = .property,
    },
    .{
        .owner = .{ .class = .super },
        .name = "__self__",
        .func = superSelf,
        .kind = .property,
    },
    .{
        .owner = .{ .class = .super },
        .name = "__self_class__",
        .func = superSelfClass,
        .kind = .property,
    },
    .{ .owner = .builtins, .name = "print", .func = print, .kind = .function },
    .{ .owner = .builtins, .name = "len", .func = len, .kind = .function },
    .{ .owner = .builtins, .name = "repr", .func = repr, .kind = .function },
    .{ .owner = .builtins, .name = "isinstance", .func = isinstance, .kind = .function },
    .{ .owner = .builtins, .name = "issubclass", .func = issubclass, .kind = .function },
    .{ .owner = .builtins, .name = "id", .func = id, .kind = .function },
    .{ .owner = .builtins, .name = "hash", .func = hash, .kind = .function },
    .{ .owner = .native, .name = "hash_call", .func = hashCall, .kind = .function },
    .{ .owner = .builtins, .name = "callable", .func = callable, .kind = .function },
    .{ .owner = .builtins, .name = "getattr", .func = getattr, .kind = .function },
    .{ .owner = .builtins, .name = "setattr", .func = setattr, .kind = .function },
    .{ .owner = .builtins, .name = "delattr", .func = delattr, .kind = .function },
    .{ .owner = .builtins, .name = "hasattr", .func = hasattr, .kind = .function },
    .{ .owner = .builtins, .name = "iter", .func = iter, .kind = .function },
    .{ .owner = .builtins, .name = "next", .func = next, .kind = .function },
    .{ .owner = .builtins, .name = "globals", .func = globals, .kind = .function },
    .{ .owner = .builtins, .name = "locals", .func = locals, .kind = .function },
    .{ .owner = .builtins, .name = "exec", .func = exec, .kind = .function },
    .{ .owner = .builtins, .name = "eval", .func = eval, .kind = .function },
    .{ .owner = .builtins, .name = "compile", .func = compile, .kind = .function },
    .{ .owner = .builtins, .name = "__import__", .func = import_, .kind = .function },
    .{ .owner = .native, .name = "write", .func = write, .kind = .function },
    .{ .owner = .native, .name = "read_stdin", .func = readStdin, .kind = .function },
    .{ .owner = .native, .name = "tool", .func = tool, .kind = .function },
    .{ .owner = .sys, .name = "_getframe", .func = getframe, .kind = .function },
    .{ .owner = .{ .class = .type }, .name = "__subclasses__", .func = typeSubclasses },
    .{ .owner = .native, .name = "fuel", .func = fuel, .kind = .function },
    .{ .owner = .native, .name = "lookup", .func = lookup, .kind = .function },
    .{ .owner = .native, .name = "class_dict_set", .func = classDictSet, .kind = .function },
    .{ .owner = .native, .name = "class_dict_del", .func = classDictDel, .kind = .function },
};

fn noop(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .none;
}

fn notImplemented(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .not_implemented;
}

/// A native's result from an operation outcome: a value, or a frame its caller enters.
pub fn tail(vm: *Vm, outcome: Vm.Outcome) Err!Value {
    switch (outcome) {
        .value => |v| return v,
        .none => return .none,
        .frame => |f| {
            vm.tail_frame = f;
            return error.TailCall;
        },
    }
}

// object

fn objectNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 0) return vm.typeError("object.__new__(): not enough arguments", .{});
    const cls = a.at(0);
    if (!object.isClass(vm, cls)) return vm.typeError("object.__new__(X): X is not a type object ({s})", .{object.typeName(vm, cls)});
    const mode = vm.new_mode;
    vm.new_mode = .direct;
    if (a.count() > 1 or a.names.len > 0) switch (mode) {
        .strict => return vm.typeError("{s}() takes no arguments", .{object.className(vm, cls.asRef())}),
        .lenient => {},
        // A direct call refuses arguments when the class overrides `__new__` or keeps
        // `object.__init__`, as CPython's `object_new`.
        .direct => {
            const base = vm.heap.field(vm.class(.object), K.dict).asRef();
            const new = try object.lookupClass(vm, cls.asRef(), vm.name(.__new__));
            if (new != try coll.dictGet(vm, base, vm.name(.__new__))) {
                return vm.typeError("object.__new__() takes exactly one argument (the type to instantiate)", .{});
            }
            const init = try object.lookupClass(vm, cls.asRef(), vm.name(.__init__));
            if (init == try coll.dictGet(vm, base, vm.name(.__init__))) {
                return vm.typeError("{s}() takes no arguments", .{object.className(vm, cls.asRef())});
            }
        },
    };
    if (object.layout(vm, cls.asRef()) & vm_mod.abstract_class != 0) {
        return vm.preludeTail("_abstract_error", &.{cls});
    }
    return newOf(vm, cls.asRef());
}

/// An empty instance of `cls` with the layout its builtin base needs.
pub fn newOf(vm: *Vm, cls: u32) Err!Value {
    return switch (object.layoutKind(vm, cls)) {
        .instance => object.newInstance(vm, cls),
        .exception => object.newException(vm, cls, &.{}),
        .list => coll.newListCls(vm, cls, &.{}, true),
        .dict => coll.newDictCls(vm, cls, 0, true),
        .set, .frozenset => coll.newSetCls(vm, cls, false, true),
        else => vm.typeError("object.__new__({s}) is not safe, use {s}.__new__()", .{ object.className(vm, cls), object.className(vm, cls) }),
    };
}

fn objectInit(vm: *Vm, a: Args) Err!Value {
    assert(a.count() >= 1);
    if (a.count() > 1 or a.names.len > 0) {
        // Extra arguments pass only when `__init__` is object's and `__new__` is not, as in
        // CPython's `object_init`.
        const cls = object.classOf(vm, a.at(0));
        const base = vm.heap.field(vm.class(.object), K.dict).asRef();
        const init = try object.lookupClass(vm, cls, vm.name(.__init__));
        const new = try object.lookupClass(vm, cls, vm.name(.__new__));
        if (init != try coll.dictGet(vm, base, vm.name(.__init__))) {
            return vm.typeError("object.__init__() takes exactly one argument (the instance to initialize)", .{});
        }
        if (new == try coll.dictGet(vm, base, vm.name(.__new__))) {
            return vm.typeError("{s}.__init__() takes exactly one argument (the instance to initialize)", .{object.className(vm, cls)});
        }
    }
    return .none;
}

pub fn objectRepr(vm: *Vm, a: Args) Err!Value {
    const self = a.at(0);
    const cls = object.classOf(vm, self);
    const mod = vm.heap.field(cls, K.module).*;
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.byte('<');
    if (text.isStr(vm, mod) and !std.mem.eql(u8, text.slice(vm, mod), "builtins")) {
        try b.add(text.slice(vm, mod));
        try b.byte('.');
    }
    try b.add(text.slice(vm, vm.heap.field(cls, K.qualname).*));
    const ident: u64 = if (self.isRef()) vm.heap.identity(self.asRef()) else @backingInt(self) & 0xffffff;
    try b.print(" object at 0x7f{x:0>10}>", .{ident * 16});
    return b.toStr();
}

fn objectStr(vm: *Vm, a: Args) Err!Value {
    const self = a.at(0);
    if (try ops.nativeRepr(vm, self)) |r| return r;
    return vm.preludeTail("repr", &.{self});
}

fn objectEq(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    if (a.count() < 2) return .not_implemented;
    return if (a.at(0) == a.at(1)) .true else .not_implemented;
}

fn objectNe(vm: *Vm, a: Args) Err!Value {
    if (a.count() < 2) return .not_implemented;
    const self = a.at(0);
    const other = a.at(1);
    const cls = object.classOf(vm, self);
    const eq = try object.lookupClass(vm, cls, vm.name(.__eq__));
    if (eq) |e| if (e.isRef() and vm.heap.kind(e.asRef()) == .function) return vm.preludeTail("_ne_from_eq", &.{ self, other });
    // A class whose own `__ne__` answers the reflected call must see NotImplemented, so a
    // native equality test settles the comparison only when that method is native.
    const other_ne = try object.lookupClass(vm, object.classOf(vm, other), vm.name(.__ne__));
    const plain = if (other_ne) |f| f.isRef() and vm.heap.kind(f.asRef()) == .native else true;
    if (plain) if (try ops.eqNative(vm, self, other)) |r| return .boolean(!r);
    return if (self == other) .false else .not_implemented;
}

fn objectHash(vm: *Vm, a: Args) Err!Value {
    const self = a.at(0);
    if (self.isRef() and vm.heap.kind(self.asRef()) != .boxed) {
        const ident: i64 = vm.heap.identity(self.asRef());
        return num.fromI64(vm, ident * 16 + 8);
    }
    const h = try ops.hashOf(vm, self) orelse 0;
    return num.fromI64(vm, h);
}

fn objectGetattribute(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__getattribute__", 2, 2);
    const key = a.at(1);
    if (!text.isStr(vm, key)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, key)});
    return tail(vm, try object.genericGetAttr(vm, a.at(0), key));
}

fn objectSetattr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__setattr__", 3, 3);
    const key = a.at(1);
    if (!text.isStr(vm, key)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, key)});
    if (object.isClass(vm, a.at(0))) {
        const cls = a.at(0).asRef();
        if (object.isImmutableClass(vm, cls)) {
            const what = .{ text.slice(vm, key), object.className(vm, cls) };
            return vm.typeError("cannot set '{s}' attribute of immutable type '{s}'", what);
        }
        return tail(vm, try object.typeSetAttr(vm, cls, key, a.at(2)));
    }
    return tail(vm, try object.genericSetAttr(vm, a.at(0), key, a.at(2)));
}

fn objectDelattr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__delattr__", 2, 2);
    const self = a.at(0);
    const key = a.at(1);
    if (object.isClass(vm, self) and text.isStr(vm, key)) {
        if (object.isImmutableClass(vm, self.asRef())) {
            const what = .{ text.slice(vm, key), object.className(vm, self.asRef()) };
            return vm.typeError("cannot delete '{s}' attribute of immutable type '{s}'", what);
        }
        const found = try object.instanceDelete(vm, self, key) orelse false;
        if (found) return .none;
        return object.classAttributeError(vm, self, key);
    }
    const fmt = "'{s}' object has no attribute '{s}'";
    const shown = .{ object.typeName(vm, self), text.slice(vm, key) };
    const found = try object.instanceDelete(vm, self, key) orelse
        return vm.raiseFmt(.AttributeError, fmt, shown);
    if (!found) return vm.raiseFmt(.AttributeError, fmt, shown);
    return .none;
}

fn objectInitSubclass(vm: *Vm, a: Args) Err!Value {
    if (a.names.len > 0) return vm.typeError("{s}.__init_subclass__() takes no keyword arguments", .{object.className(vm, a.at(0).asRef())});
    return .none;
}

fn objectFormat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__format__", 2, 2);
    const spec = a.at(1);
    if (!text.isStr(vm, spec)) return vm.typeError("argument to __format__ must be str", .{});
    if (text.slice(vm, spec).len != 0) {
        return vm.typeError("unsupported format string passed to {s}.__format__", .{object.typeName(vm, a.at(0))});
    }
    return vm.preludeTail("str", &.{a.at(0)});
}

/// `obj.__class__ = cls` between classes whose instances share a layout, as CPython allows
/// for instances of classes defined in Python and for modules.
fn objectSetClass(vm: *Vm, a: Args) Err!Value {
    const obj = a.at(0);
    const new = a.at(1);
    if (!object.isClass(vm, new)) return vm.typeError("__class__ must be set to a class, not '{s}' object", .{object.typeName(vm, new)});
    const old = object.classOf(vm, obj);
    const module = obj.isRef() and vm.heap.kind(obj.asRef()) == .module;
    // A module may take any ModuleType class, `module` itself included, as a lazy loader's
    // module takes `module` back at its first read (CPython's compatible_for_assignment).
    const modules = module and object.isSubclass(vm, new.asRef(), vm.class(.module));
    if (!obj.isRef() or (!modules and (object.isBuiltinClass(vm, old) or object.isBuiltinClass(vm, new.asRef())))) {
        return vm.typeError("__class__ assignment only supported for mutable types or ModuleType subclasses", .{});
    }
    const same_slots = try slots.sameLayout(vm, old, new.asRef());
    if (object.layoutKind(vm, old) != object.layoutKind(vm, new.asRef()) or !same_slots) {
        return vm.typeError("__class__ assignment: '{s}' object layout differs from '{s}'", .{ object.className(vm, new.asRef()), object.className(vm, old) });
    }
    try object.detachKeys(vm, obj);
    vm.heap.header(obj.asRef()).cls = new.asRef();
    assert(object.classOf(vm, obj) == new.asRef());
    return .none;
}

fn objectClass(vm: *Vm, a: Args) Err!Value {
    return .ref(object.classOf(vm, a.at(0)));
}

fn objectSizeof(vm: *Vm, a: Args) Err!Value {
    const self = a.at(0);
    if (!self.isRef()) return Value.small(24).?;
    const hd = vm.heap.header(self.asRef());
    // A string view reports the size of the string it equals, whatever buffer it shares.
    if (hd.link != 0) {
        const flat = @sizeOf(heap_mod.Str) + vm.heap.str(self.asRef()).len;
        return Value.small(std.mem.alignForward(u32, flat, 8)).?;
    }
    return Value.small(hd.size).?;
}

// type

fn typeNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 2) return .ref(object.classOf(vm, a.at(1)));
    if (a.count() != 4) return vm.typeError("type() takes 1 or 3 arguments", .{});
    const meta = a.at(0);
    const name = a.at(1);
    const bases = a.at(2);
    const ns = a.at(3);
    if (!text.isStr(vm, name)) return vm.typeError("type.__new__() argument 1 must be str, not {s}", .{object.typeName(vm, name)});
    if (!(bases.isRef() and vm.heap.kind(bases.asRef()) == .tuple)) return vm.typeError("type.__new__() argument 2 must be tuple, not {s}", .{object.typeName(vm, bases)});
    if (!(ns.isRef() and vm.heap.kind(ns.asRef()) == .dict)) return vm.typeError("type.__new__() argument 3 must be dict, not {s}", .{object.typeName(vm, ns)});
    // The most derived metaclass among the bases wins, as CPython's `_PyType_CalculateMetaclass`.
    var winner = meta.asRef();
    for (object.tupleItems(vm, bases.asRef())) |b| {
        if (!object.isClass(vm, b)) continue;
        const bm = object.classOf(vm, b);
        if (object.isSubclass(vm, winner, bm)) continue;
        if (object.isSubclass(vm, bm, winner)) {
            winner = bm;
            continue;
        }
        return vm.typeError("metaclass conflict: the metaclass of a derived class must be a (non-strict) subclass of the metaclasses of all its bases", .{});
    }
    // A winner with its own `__new__` builds the class, as CPython's `type_new` defers to it.
    if (winner != meta.asRef()) {
        const own = try object.lookupClass(vm, winner, vm.name(.__new__));
        const base = try object.lookupClass(vm, vm.class(.type), vm.name(.__new__));
        assert(base != null);
        if (own != null and own.? != base.?) {
            const kw = if (a.names.len > 0) try call_mod.kwDict(vm, a) else Value.none;
            return vm.preludeTail("_type_new_winner", &.{ .ref(winner), name, bases, ns, kw });
        }
    }
    if (try slots.needsTuple(vm, ns.asRef())) {
        const kw = if (a.names.len > 0) try call_mod.kwDict(vm, a) else Value.none;
        return vm.preludeTail("_type_new_slots", &.{ .ref(winner), name, bases, ns, kw });
    }
    const cls = try object.newClass(vm, winner, name, bases, ns.asRef());
    if (a.names.len > 0) return vm.preludeTail("_class_hooks_kw", &.{ cls, try call_mod.kwDict(vm, a) });
    return vm.preludeTail("_class_hooks", &.{cls});
}

fn typeInit(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .none;
}

fn typeCall(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 0) return vm.typeError("descriptor '__call__' of 'type' object needs an argument", .{});
    const cls = a.at(0);
    var buf: [64]Value = undefined;
    const n: u32 = @intCast(a.count() - 1);
    const pos = try call_mod.scratch(vm, &buf, n);
    for (pos, 0..) |*p, i| p.* = a.at(i + 1);
    return tail(vm, try call_mod.callClassDirect(vm, cls.asRef(), .{ .pos = pos, .names = a.names, .kw = a.kw }));
}

/// `__call__` of a function, method or builtin: call the receiver with the other arguments.
fn selfCall(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 0) return vm.typeError("descriptor '__call__' needs an argument", .{});
    var buf: [64]Value = undefined;
    const n: u32 = @intCast(a.count() - 1);
    const pos = try call_mod.scratch(vm, &buf, n);
    for (pos, 0..) |*p, i| p.* = a.at(i + 1);
    return tail(vm, try call_mod.prepareWith(vm, a.at(0), .empty, .{ .pos = pos, .names = a.names, .kw = a.kw }));
}

fn typeRepr(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls)) return vm.typeError("descriptor '__repr__' requires a 'type' object", .{});
    const off = cls.asRef();
    // A class of a user metaclass has the same form, which `writeRepr` leaves to the metaclass.
    const mod = vm.heap.field(off, K.module).*;
    const qual = vm.heap.field(off, K.qualname).*;
    assert(text.isStr(vm, qual));
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.add("<class '");
    if (text.isStr(vm, mod) and !std.mem.eql(u8, text.slice(vm, mod), "builtins")) {
        try b.add(text.slice(vm, mod));
        try b.byte('.');
    }
    try b.add(text.slice(vm, qual));
    try b.add("'>");
    return b.toStr();
}

fn typeMro(vm: *Vm, a: Args) Err!Value {
    return coll.newList(vm, object.mro(vm, a.at(0).asRef()));
}

fn typeName(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    const name = vm.heap.field(cls, K.name).*;
    if (!capi.enabled or object.layout(vm, cls) & vm_mod.dotted_name == 0) return name;
    const full = text.slice(vm, name);
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return name;
    return text.newStr(vm, full[dot + 1 ..]);
}

fn typeQualname(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), K.qualname).*;
}

fn typeBases(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), K.bases).*;
}

fn typeBase(vm: *Vm, a: Args) Err!Value {
    const bases = object.tupleItems(vm, vm.heap.field(a.at(0).asRef(), K.bases).asRef());
    return if (bases.len == 0) .none else bases[0];
}

fn typeMroAttr(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), K.mro).*;
}

fn typeDict(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("_mappingproxy", &.{vm.heap.field(a.at(0).asRef(), K.dict).*});
}

fn typeModule(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    // The dict of `type` holds this property under `__module__`, so `type` reads the field.
    if (try coll.dictGet(vm, vm.heap.field(cls, K.dict).asRef(), vm.name(.__module__))) |m| {
        if (!(m.isRef() and vm.heap.kind(m.asRef()) == .property)) return m;
    }
    return vm.heap.field(cls, K.module).*;
}

fn typeInstancecheck(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__instancecheck__", 2, 2);
    if (object.isInstance(vm, a.at(1), a.at(0).asRef())) return .true;
    if (try classOverridden(vm, a.at(1))) return vm.preludeTail("_isinstance_class", &.{ a.at(1), a.at(0) });
    return .false;
}

/// Whether `obj`'s class defines its own `__class__`, which `isinstance` then consults, as
/// CPython's `object_isinstance` reads the attribute when the type check fails.
fn classOverridden(vm: *Vm, obj: Value) Err!bool {
    const cls = object.classOf(vm, obj);
    if (object.isBuiltinClass(vm, cls)) return false;
    const key = try text.intern(vm, "__class__");
    const own = try object.lookupClass(vm, cls, key) orelse return false;
    const base = try object.lookupClass(vm, vm.class(.object), key);
    assert(!object.isBuiltinClass(vm, cls));
    return base == null or own != base.?;
}

fn typeSubclasscheck(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__subclasscheck__", 2, 2);
    if (!object.isClass(vm, a.at(1))) return vm.typeError("issubclass() arg 1 must be a class", .{});
    return .boolean(object.isSubclass(vm, a.at(1).asRef(), a.at(0).asRef()));
}

fn typePrepare(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return coll.newDict(vm, 0);
}

fn typeOr(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return .not_implemented;
    return vm.preludeTail("_union", &.{ a.at(0), a.at(1) });
}

// super

/// `super()` reads the class from the caller's `__class__` cell and the receiver from its
/// first argument. Super fields: the class to start after, the receiver and its type.
fn superNew(vm: *Vm, a: Args) Err!Value {
    var start: Value = .none;
    var obj: Value = .none;
    if (a.count() >= 3) {
        start = a.at(1);
        obj = a.at(2);
    } else if (a.count() == 2) {
        start = a.at(1);
        obj = .none;
    } else {
        const frame = vm.roots.frame;
        const c = vm.codeOf(frame);
        const nargs = vm.codeInt(c, C.argcount);
        const flags = vm.codeInt(c, C.flags);
        if (nargs == 0 and flags & @import("code.zig").flags.varargs == 0) return vm.raiseMsg(.RuntimeError, "super(): no arguments");
        obj = vm.heap.field(frame, vm.localsBase(c)).*;
        // A first argument captured in a cell lives there.
        const cells = object.tupleItems(vm, vm.heap.field(c, C.cellvars).asRef());
        const varnames = object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef());
        for (cells, 0..) |cn, i| {
            if (varnames.len > 0 and std.mem.eql(u8, text.slice(vm, cn), text.slice(vm, varnames[0]))) {
                obj = vm.heap.field(vm.heap.field(frame, vm.cellsBase(c) + @as(u32, @intCast(i))).asRef(), 0).*;
            }
        }
        if (flags & @import("code.zig").flags.varargs != 0 and nargs == 0) {
            const t = vm.heap.field(frame, vm.localsBase(c)).*;
            obj = if (t.isRef() and vm.heap.kind(t.asRef()) == .tuple and object.tupleLen(vm, t.asRef()) > 0) object.tupleItems(vm, t.asRef())[0] else .empty;
            if (obj == .empty) return vm.raiseMsg(.RuntimeError, "super(): no arguments");
        }
        const free = object.tupleItems(vm, vm.heap.field(c, C.freevars).asRef());
        for (free, 0..) |fname, i| {
            if (std.mem.eql(u8, text.slice(vm, fname), "__class__")) {
                const cell = vm.heap.field(frame, vm.cellsBase(c) + @as(u32, @intCast(cells.len + i))).asRef();
                start = vm.heap.field(cell, 0).*;
            }
        }
        if (start == .none) return vm.raiseMsg(.RuntimeError, "super(): __class__ cell not found");
        if (start == .empty) return vm.raiseMsg(.RuntimeError, "super(): empty __class__ cell");
        if (obj == .empty) return vm.raiseMsg(.RuntimeError, "super(): arg[0] deleted");
    }
    if (!object.isClass(vm, start)) return vm.typeError("super() argument 1 must be a type, not {s}", .{object.typeName(vm, start)});
    var obj_type: Value = .none;
    if (obj != .none) {
        if (object.isClass(vm, obj) and object.isSubclass(vm, obj.asRef(), start.asRef())) {
            obj_type = obj;
        } else if (object.isInstance(vm, obj, start.asRef())) {
            obj_type = .ref(object.classOf(vm, obj));
        } else {
            return vm.typeError("super(type, obj): obj ({s} object) is not an instance or subtype of type ({s}).", .{ object.typeName(vm, obj), object.className(vm, start.asRef()) });
        }
    }
    const s = try vm.heap.allocValues(.super, vm.class(.super), 3, .none);
    vm.heap.field(s, 0).* = start;
    vm.heap.field(s, 1).* = obj;
    vm.heap.field(s, 2).* = obj_type;
    return .ref(s);
}

fn superField(vm: *Vm, a: Args, field: u32) Value {
    const s = a.at(0).asRef();
    assert(vm.heap.kind(s) == .super);
    assert(field < 3);
    return vm.heap.field(s, field).*;
}

fn superThisclass(vm: *Vm, a: Args) Err!Value {
    return superField(vm, a, 0);
}

fn superSelf(vm: *Vm, a: Args) Err!Value {
    return superField(vm, a, 1);
}

fn superSelfClass(vm: *Vm, a: Args) Err!Value {
    return superField(vm, a, 2);
}

fn superGetattribute(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "__getattribute__", 2, 2);
    return tail(vm, try object.superGetAttr(vm, a.at(0), a.at(1)));
}

// Builtin functions.

fn print(vm: *Vm, a: Args) Err!Value {
    var sep: Value = .none;
    var end: Value = .none;
    var file: Value = .none;
    for (a.names, a.kw) |n, v| {
        const k = text.slice(vm, n);
        if (std.mem.eql(u8, k, "sep")) {
            sep = v;
        } else if (std.mem.eql(u8, k, "end")) {
            end = v;
        } else if (std.mem.eql(u8, k, "file")) {
            file = v;
        } else if (std.mem.eql(u8, k, "flush")) {} else return vm.typeError("print() got an unexpected keyword argument '{s}'", .{k});
    }
    if (sep != .none and !text.isStr(vm, sep)) return vm.typeError("sep must be None or a string, not {s}", .{object.typeName(vm, sep)});
    if (end != .none and !text.isStr(vm, end)) return vm.typeError("end must be None or a string, not {s}", .{object.typeName(vm, end)});
    // Without `file`, print writes to `sys.stdout`, which a program may replace.
    const fd: u8 = if (file == .none) blk: {
        const so = try coll.dictGet(vm, vm.roots.sys, try text.intern(vm, "stdout")) orelse break :blk 0;
        break :blk try stdFd(vm, so, 1);
    } else blk: {
        if (try coll.dictGet(vm, vm.roots.sys, try text.intern(vm, "stdout"))) |so| if (so == file) break :blk try stdFd(vm, so, 1);
        if (try coll.dictGet(vm, vm.roots.sys, try text.intern(vm, "stderr"))) |se| if (se == file) break :blk try stdFd(vm, se, 2);
        break :blk 0;
    };
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (fd != 0) {
        for (0..a.count()) |i| {
            if (i > 0) try b.add(if (sep == .none) " " else text.slice(vm, sep));
            const s = try ops.nativeStr(vm, a.at(i)) orelse {
                return printSlow(vm, a, sep, end, file);
            };
            try b.add(text.slice(vm, s));
        }
        try b.add(if (end == .none) "\n" else text.slice(vm, end));
        try vm.write(fd, b.items());
        return .none;
    }
    return printSlow(vm, a, sep, end, file);
}

// The file descriptor of `sys.stdout` or `sys.stderr` when it is the machine's own stream.
fn stdFd(vm: *Vm, stream: Value, fd: u8) Err!u8 {
    if (try object.getExcAttr(vm, stream, try text.intern(vm, "_fd"))) |v| if (v.isSmall()) return @intCast(v.asSmall());
    _ = fd;
    return 0;
}

fn printSlow(vm: *Vm, a: Args, sep: Value, end: Value, file: Value) Err!Value {
    var buf: [256]Value = undefined;
    const items = try call_mod.scratch(vm, &buf, @intCast(a.count()));
    for (items, 0..) |*item, i| item.* = a.at(i);
    const t = try object.newTuple(vm, items);
    return vm.preludeTail("_print", &.{ t, sep, end, file });
}

fn len(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "len", 1, 1);
    const v = a.at(0);
    if (ops.len(vm, v)) |n| return num.fromU64(vm, n);
    return vm.preludeTail("_len", &.{v});
}

fn repr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "repr", 1, 1);
    if (try ops.nativeRepr(vm, a.at(0))) |r| return r;
    return vm.preludeTail("_repr", &.{a.at(0)});
}

fn isinstance(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "isinstance", 2, 2);
    const obj = a.at(0);
    const spec = a.at(1);
    if (object.isClass(vm, spec)) {
        const meta = object.classOf(vm, spec);
        if (meta == vm.class(.type)) {
            if (object.isInstance(vm, obj, spec.asRef())) return .true;
            if (try classOverridden(vm, obj)) return vm.preludeTail("_isinstance_class", &.{ obj, spec });
            return .false;
        }
    } else if (spec.isRef() and vm.heap.kind(spec.asRef()) == .tuple) {
        var simple = true;
        for (object.tupleItems(vm, spec.asRef())) |c| {
            if (!object.isClass(vm, c) or object.classOf(vm, c) != vm.class(.type)) simple = false;
        }
        if (simple) {
            for (object.tupleItems(vm, spec.asRef())) |c| if (object.isInstance(vm, obj, c.asRef())) return .true;
            if (try classOverridden(vm, obj)) return vm.preludeTail("_isinstance", &.{ obj, spec });
            return .false;
        }
    }
    return vm.preludeTail("_isinstance", &.{ obj, spec });
}

fn issubclass(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "issubclass", 2, 2);
    const c = a.at(0);
    const spec = a.at(1);
    if (object.isClass(vm, spec) and object.classOf(vm, spec) == vm.class(.type)) {
        if (!object.isClass(vm, c)) return vm.typeError("issubclass() arg 1 must be a class", .{});
        return .boolean(object.isSubclass(vm, c.asRef(), spec.asRef()));
    }
    return vm.preludeTail("_issubclass", &.{ c, spec });
}

fn id(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "id", 1, 1);
    const v = a.at(0);
    if (v.isRef()) return num.fromI64(vm, @as(i64, vm.heap.identity(v.asRef())) * 16 + 0x7f0000000000);
    return num.fromI64(vm, @intCast(@backingInt(v) & 0xffffffffffff));
}

fn hash(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hash", 1, 1);
    if (try ops.hashOf(vm, a.at(0))) |h| return num.fromI64(vm, h);
    return vm.preludeTail("_hash_slow", &.{a.at(0)});
}

/// The prelude's `_hash(v)`: the hash `hashOf` computes, or a call of the class's `__hash__`
/// when it is a Python function, in a `hash` frame that pushes the hash of its result, as
/// `_hash_slow` computes it. Any other `__hash__` takes `_hash_slow`. Only prelude code calls
/// it, through call instructions, which keep the frame's mode.
fn hashCall(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "_hash", 1, 1);
    const v = a.at(0);
    if (try ops.hashOf(vm, v)) |h| return num.fromI64(vm, h);
    const f = try object.lookupClass(vm, object.classOf(vm, v), vm.name(.__hash__)) orelse .none;
    if (f.isRef() and vm.heap.kind(f.asRef()) == .function) {
        const outcome = try call_mod.prepare(vm, f, .empty, &.{v}, .none);
        if (outcome == .frame) {
            vm.setFrameInt(outcome.frame, F.mode, @backingInt(vm_mod.Mode.hash));
            vm.tail_frame = outcome.frame;
            return error.TailCall;
        }
        assert(outcome == .value);
        return vm.preludeTail("_hash_result", &.{outcome.value});
    }
    return vm.preludeTail("_hash_slow", &.{v});
}

fn callable(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "callable", 1, 1);
    return .boolean(try object.isCallable(vm, a.at(0)));
}

/// An attribute name as an exact str when its class hashes and compares as `str` does, as
/// a `StrEnum` member does. Such a name finds the same entries, and the natives that look it
/// up need no Python hash.
fn attrName(vm: *Vm, key: Value) Err!Value {
    assert(text.isStr(vm, key));
    if (text.isExactStr(vm, key)) return key;
    const cls = object.classOf(vm, key);
    const str_cls = vm.class(.str);
    for ([_]Value{ vm.name(.__hash__), vm.name(.__eq__) }) |name| {
        const own = try object.lookupClass(vm, str_cls, name);
        if (try object.lookupClass(vm, cls, name) != own) return key;
    }
    const exact = try text.newStr(vm, text.slice(vm, key));
    assert(text.isExactStr(vm, exact));
    return exact;
}

fn getattr(vm: *Vm, a: Args) Err!Value {
    if (a.count() < 2 or a.count() > 3) return vm.typeError("getattr expected at least 2 arguments, got {d}", .{a.count()});
    const raw = a.at(1);
    if (!text.isStr(vm, raw)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, raw)});
    const key = try attrName(vm, raw);
    if (a.count() == 2) return tail(vm, try object.getAttr(vm, a.at(0), key));
    const outcome = object.getAttr(vm, a.at(0), key) catch |err| {
        if (err == error.Raise and object.isInstance(vm, vm.roots.exc, vm.class(.AttributeError))) {
            vm.roots.exc = .none;
            return a.at(2);
        }
        if (err == error.TailCall) return vm.preludeTail("_getattr_default", &.{ a.at(0), key, a.at(2) });
        return err;
    };
    switch (outcome) {
        .value => |v| return v,
        else => return vm.preludeTail("_getattr_default", &.{ a.at(0), key, a.at(2) }),
    }
}

fn setattr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "setattr", 3, 3);
    const raw = a.at(1);
    if (!text.isStr(vm, raw)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, raw)});
    const key = try attrName(vm, raw);
    const outcome = try object.setAttr(vm, a.at(0), try text.internValue(vm, key), a.at(2));
    _ = try tail(vm, outcome);
    return .none;
}

fn delattr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "delattr", 2, 2);
    const raw = a.at(1);
    if (!text.isStr(vm, raw)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, raw)});
    const key = try attrName(vm, raw);
    _ = try tail(vm, try object.delAttr(vm, a.at(0), key));
    return .none;
}

fn hasattr(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hasattr", 2, 2);
    const raw = a.at(1);
    if (!text.isStr(vm, raw)) return vm.typeError("attribute name must be string, not '{s}'", .{object.typeName(vm, raw)});
    const key = try attrName(vm, raw);
    const outcome = object.getAttr(vm, a.at(0), key) catch |err| {
        if (err == error.Raise and object.isInstance(vm, vm.roots.exc, vm.class(.AttributeError))) {
            vm.roots.exc = .none;
            return .false;
        }
        if (err == error.TailCall) return vm.preludeTail("_hasattr", &.{ a.at(0), key });
        return err;
    };
    return switch (outcome) {
        .value => .true,
        else => vm.preludeTail("_hasattr", &.{ a.at(0), key }),
    };
}

fn iter(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 2) return vm.preludeTail("_callable_iterator", &.{ a.at(0), a.at(1) });
    try natives.arity(vm, a, "iter", 1, 2);
    if (try ops.nativeIter(vm, a.at(0))) |it| return it;
    return vm.preludeTail("_iter", &.{a.at(0)});
}

fn next(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "next", 1, 2);
    const it = a.at(0);
    if (a.count() == 2) return vm.preludeTail("_next_default", &.{ it, a.at(1) });
    if (it.isRef() and vm.heap.kind(it.asRef()) == .iterator) {
        if (try ops.nativeNext(vm, it.asRef())) |v| {
            if (v == .empty) return vm.raiseWith(.StopIteration, &.{});
            return v;
        }
    }
    if (it.isRef() and vm.heap.kind(it.asRef()) == .generator and object.classOf(vm, it) == vm.class(.generator)) {
        const frame = try call_mod.resumeGen(vm, it.asRef(), .none) orelse return vm.raiseWith(.StopIteration, &.{});
        vm.tail_frame = frame;
        return error.TailCall;
    }
    return vm.preludeTail("_next", &.{it});
}

fn globals(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "globals", 0, 0);
    return globalsOf(vm, vm.heap.field(callerFrame(vm), F.globals).asRef());
}

const module_flag = @import("code.zig").flags.module;

/// The frame whose names a builtin such as `globals` reads: the innermost one outside the
/// prelude, since CPython runs the prelude's functions in C, which leaves no frame. The
/// prelude's own module code reads its own.
fn callerFrame(vm: *Vm) u32 {
    var frame = vm.roots.frame;
    while (vm.heap.field(frame, F.globals).asRef() == vm.roots.prelude) {
        if (vm.codeInt(vm.codeOf(frame), C.flags) & module_flag != 0) return frame;
        const back = vm.heap.field(frame, F.back).*;
        if (back == .none) break;
        frame = back.asRef();
    }
    assert(vm.heap.kind(frame) == .frame);
    return frame;
}

/// What a guest receives for the globals dict `d`: `d` itself, or for the prelude's a copy
/// of its public names. Natives call the prelude's helpers by name and rely on what they
/// return, so a guest never holds the dict.
pub fn globalsOf(vm: *Vm, d: u32) Err!Value {
    if (d != vm.roots.prelude) return .ref(d);
    const c = vm.codeOf(vm.roots.frame);
    const own = vm.heap.field(vm.roots.frame, F.globals).asRef() == d;
    if (own and vm.codeInt(c, C.flags) & module_flag != 0) return .ref(d);
    try vm.charge(coll.dictLen(vm, d) / 16 + 1);
    const out = try coll.newDict(vm, 0);
    var it = coll.DictIter.init(vm, d);
    while (it.next(vm)) |e| {
        const name = if (text.isStr(vm, e.key)) text.slice(vm, e.key) else continue;
        if (std.mem.startsWith(u8, name, "_") and !std.mem.startsWith(u8, name, "__")) continue;
        try coll.dictSetHashed(vm, out.asRef(), e.key, e.value, e.hash);
    }
    assert(out.asRef() != d);
    return out;
}

fn locals(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "locals", 0, 0);
    return localsOf(vm, callerFrame(vm));
}

/// A frame's locals: its names dict, its globals for module code, or a snapshot of a
/// function's bound locals and cells.
pub fn localsOf(vm: *Vm, frame: u32) Err!Value {
    const l = vm.heap.field(frame, F.locals).*;
    const c = vm.codeOf(frame);
    if (l != .none) return withHidden(vm, frame, l);
    if (vm.codeInt(c, C.flags) & @import("code.zig").flags.optimized == 0) {
        return withHidden(vm, frame, try globalsOf(vm, vm.heap.field(frame, F.globals).asRef()));
    }
    // A function's locals snapshot: its bound locals and cells.
    const d = try coll.newDict(vm, 0);
    const names = object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef());
    for (names, 0..) |n, i| {
        const v = vm.heap.field(frame, vm.localsBase(c) + @as(u32, @intCast(i))).*;
        if (v != .empty) try coll.dictSet(vm, d.asRef(), n, v);
    }
    const cells = object.tupleItems(vm, vm.heap.field(c, C.cellvars).asRef());
    const free = object.tupleItems(vm, vm.heap.field(c, C.freevars).asRef());
    for (cells, 0..) |n, i| {
        const cell = vm.heap.field(frame, vm.cellsBase(c) + @as(u32, @intCast(i))).asRef();
        const v = vm.heap.field(cell, 0).*;
        if (v != .empty) try coll.dictSet(vm, d.asRef(), n, v);
    }
    for (free, 0..) |n, i| {
        const cell = vm.heap.field(frame, vm.cellsBase(c) + @as(u32, @intCast(cells.len + i))).asRef();
        const v = vm.heap.field(cell, 0).*;
        if (v != .empty) try coll.dictSet(vm, d.asRef(), n, v);
    }
    return d;
}

/// The `names` of a module's or class's frame, or, while an inlined comprehension binds
/// variables in the frame, a dict of just those variables, as CPython 3.13 returns from the
/// frame's locals proxy.
fn withHidden(vm: *Vm, frame: u32, names: Value) Err!Value {
    const c = vm.codeOf(frame);
    if (vm.codeInt(c, C.flags) & @import("code.zig").flags.optimized != 0) return names;
    const vars = object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef());
    const base = vm.localsBase(c);
    var live = false;
    for (0..vars.len) |i| {
        if (vm.heap.field(frame, base + @as(u32, @intCast(i))).* != .empty) live = true;
    }
    if (!live) return names;
    const d = try coll.newDict(vm, 0);
    for (vars, 0..) |n, i| {
        const v = vm.heap.field(frame, base + @as(u32, @intCast(i))).*;
        if (v != .empty) try coll.dictSet(vm, d.asRef(), n, v);
    }
    assert(d.isRef());
    return d;
}

fn exec(vm: *Vm, a: Args) Err!Value {
    return execOrEval(vm, a, false);
}

fn eval(vm: *Vm, a: Args) Err!Value {
    return execOrEval(vm, a, true);
}

/// `PyCF_ONLY_AST`: return the tree, not code.
const only_ast: i64 = 0x400;
/// `PyCF_ALLOW_TOP_LEVEL_AWAIT`.
const top_level_await: i64 = 0x2000;

fn compile(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "compile", &.{ "source", "filename", "mode", "flags", "dont_inherit", "optimize", "_feature_version", "module" });
    if (a.count() > 6) return vm.typeError("compile() takes at most 6 arguments ({d} given)", .{a.count()});
    const src = natives.opt(vm, a, 0, "source", .empty);
    const filename = natives.opt(vm, a, 1, "filename", .empty);
    const mode = natives.opt(vm, a, 2, "mode", .empty);
    if (src == .empty or filename == .empty or mode == .empty) return vm.typeError("compile() missing required argument", .{});
    const flags_v = natives.opt(vm, a, 3, "flags", Value.small(0).?);
    const flags = num.toI64(vm, flags_v) orelse return vm.typeError("compile() argument 'flags' must be int", .{});
    if (!text.isStr(vm, mode)) return vm.typeError("compile() argument 'mode' must be str, not {s}", .{object.typeName(vm, mode)});
    // A tree, or a source with `PyCF_ONLY_AST`, compiles through `_ast._compile`.
    const is_text = text.isStr(vm, src) or (src.isRef() and (vm.heap.kind(src.asRef()) == .bytes or vm.heap.kind(src.asRef()) == .bytearray));
    const m = std.meta.stringToEnum(imports.Mode, text.slice(vm, mode)) orelse {
        if (std.mem.eql(u8, text.slice(vm, mode), "func_type")) {
            if (flags & only_ast == 0) return vm.raiseMsg(.ValueError, "compile() mode 'func_type' requires flag PyCF_ONLY_AST");
        } else if (flags & only_ast != 0) {
            return vm.raiseMsg(.ValueError, "compile() mode must be 'exec', 'eval', 'single' or 'func_type'");
        } else return vm.raiseMsg(.ValueError, "compile() mode must be 'exec', 'eval' or 'single'");
        return astCompile(vm, a, src, flags_v);
    };
    const fname: []const u8 = if (text.isStr(vm, filename)) text.slice(vm, filename) else if (filename.isRef() and vm.heap.kind(filename.asRef()) == .bytes) seq.bytesOf(vm, filename) else {
        return vm.typeError("compile() argument 'filename' must be str, bytes or os.PathLike, not {s}", .{object.typeName(vm, filename)});
    };
    if (flags & only_ast != 0 or !is_text) return astCompile(vm, a, src, flags_v);
    const source: []const u8 = if (text.isStr(vm, src)) text.slice(vm, src) else if (src.isRef() and (vm.heap.kind(src.asRef()) == .bytes or vm.heap.kind(src.asRef()) == .bytearray)) seq.bytesOf(vm, src) else {
        return vm.typeError("compile() arg 1 must be a string, bytes or AST object", .{});
    };
    // Bytes that declare an encoding decode in the prelude, which compiles the text.
    if (!text.isStr(vm, src) and compiler.declaresEncoding(source)) {
        const dont_inherit = natives.opt(vm, a, 4, "dont_inherit", .false);
        const optimize = natives.opt(vm, a, 5, "optimize", Value.small(-1).?);
        return vm.preludeTail("_compile_bytes", &.{ src, filename, mode, flags_v, dont_inherit, optimize });
    }
    if (std.mem.indexOfScalar(u8, source, 0) != null) return vm.raiseMsg(.SyntaxError, "source code string cannot contain null bytes");
    const trimmed = if (m == .eval) std.mem.trimStart(u8, source, " \t") else source;
    try imports.chargeSource(vm, source.len);
    return .ref(try imports.compileMode(vm, trimmed, fname, m, flags & top_level_await != 0));
}

/// Tail-calls the prelude's `_ast_compile` with the arguments of `compile`.
fn astCompile(vm: *Vm, a: Args, src: Value, flags: Value) Err!Value {
    const filename = natives.opt(vm, a, 1, "filename", .empty);
    const mode = natives.opt(vm, a, 2, "mode", .empty);
    const optimize = natives.opt(vm, a, 5, "optimize", Value.small(-1).?);
    const feature = natives.opt(vm, a, 6, "_feature_version", Value.small(-1).?);
    return vm.preludeTail("_ast_compile", &.{ src, filename, mode, flags, optimize, feature });
}

fn execOrEval(vm: *Vm, a: Args, is_eval: bool) Err!Value {
    const name: []const u8 = if (is_eval) "eval" else "exec";
    if (a.count() < 1 or a.count() > 3) return vm.typeError("{s} expected at least 1 argument, got {d}", .{ name, a.count() });
    const src = a.at(0);
    var g = natives.opt(vm, a, 1, "globals", .none);
    var l = natives.opt(vm, a, 2, "locals", .none);
    const frame = callerFrame(vm);
    if (g == .none) {
        g = try globalsOf(vm, vm.heap.field(frame, F.globals).asRef());
        if (l == .none) {
            const fl = vm.heap.field(frame, F.locals).*;
            l = if (fl != .none) fl else if (vm.codeInt(vm.codeOf(frame), C.flags) & @import("code.zig").flags.optimized != 0) try locals(vm, .{}) else .none;
        }
    }
    if (!(g.isRef() and vm.heap.kind(g.asRef()) == .dict)) return vm.typeError("{s}() globals must be a dict, not {s}", .{ name, object.typeName(vm, g) });
    // The locals must be a mapping, a class with `__getitem__`, as `PyMapping_Check` decides.
    if (l != .none and try object.lookupClass(vm, object.classOf(vm, l), vm.name(.__getitem__)) == null) {
        return vm.typeError("locals must be a mapping", .{});
    }
    if (try coll.dictGet(vm, g.asRef(), vm.name(.__builtins__)) == null) {
        try coll.dictSet(vm, g.asRef(), vm.name(.__builtins__), try coll.dictGet(vm, vm.roots.modules, try text.intern(vm, "builtins")) orelse .none);
    }
    var code_obj: u32 = 0;
    if (src.isRef() and vm.heap.kind(src.asRef()) == .code) {
        code_obj = src.asRef();
    } else {
        const source: []const u8 = if (text.isStr(vm, src)) text.slice(vm, src) else if (src.isRef() and (vm.heap.kind(src.asRef()) == .bytes or vm.heap.kind(src.asRef()) == .bytearray)) seq.bytesOf(vm, src) else {
            // A memoryview reaches the compiler as the bytes it views, and the prelude refuses
            // any other source.
            return vm.preludeTail("_exec_buffer", &.{ src, g, l, .boolean(is_eval) });
        };
        if (!text.isStr(vm, src) and compiler.declaresEncoding(source)) {
            return vm.preludeTail("_exec_buffer", &.{ src, g, l, .boolean(is_eval) });
        }
        if (std.mem.indexOfScalar(u8, source, 0) != null) {
            return vm.raiseMsg(.SyntaxError, "source code string cannot contain null bytes");
        }
        const trimmed = if (is_eval) std.mem.trimStart(u8, source, " \t") else source;
        try imports.chargeSource(vm, source.len);
        code_obj = try imports.compileSource(vm, trimmed, if (is_eval) "<string>" else "<string>", is_eval);
    }
    const f = try call_mod.newFrame(vm, code_obj, g.asRef(), if (l == .none or l == g) .none else l);
    const nfree = object.tupleLen(vm, vm.heap.field(code_obj, C.freevars).asRef());
    const closure = if (is_eval) Value.none else natives.opt(vm, a, 3, "closure", .none);
    if (closure != .none) {
        if (nfree == 0) return vm.typeError("cannot use a closure with this code object", .{});
        if (!(closure.isRef() and vm.heap.kind(closure.asRef()) == .tuple) or object.tupleLen(vm, closure.asRef()) != nfree) {
            return vm.typeError("code object requires a closure of exactly length {d}", .{nfree});
        }
        for (object.tupleItems(vm, closure.asRef())) |cell| {
            if (!(cell.isRef() and vm.heap.kind(cell.asRef()) == .cell)) return vm.typeError("closure can only contain cells", .{});
        }
    } else if (nfree != 0) {
        return vm.typeError("code object requires a closure of exactly length {d}", .{nfree});
    }
    try call_mod.fillCells(vm, code_obj, f, closure);
    // The code of a generator function runs only when its generator does.
    const names = [_]Value{ vm.heap.field(code_obj, C.name).*, vm.heap.field(code_obj, C.qualname).* };
    if (try call_mod.lazyResult(vm, f, names)) |lazy| return if (is_eval) lazy else .none;
    if (!is_eval) {
        // `exec` returns None whatever the code returns, as an import pushes `extra`.
        vm.setFrameInt(f, F.mode, @backingInt(vm_mod.Mode.import));
        vm.heap.field(f, F.extra).* = .none;
    }
    vm.tail_frame = f;
    return error.TailCall;
}

fn import_(vm: *Vm, a: Args) Err!Value {
    if (a.count() < 1) return vm.typeError("__import__() missing required argument 'name' (pos 1)", .{});
    const name = a.at(0);
    const globals_v = natives.opt(vm, a, 1, "globals", .none);
    const fromlist = natives.opt(vm, a, 3, "fromlist", .none);
    const level = natives.opt(vm, a, 4, "level", Value.small(0).?);
    const is_dict = globals_v.isRef() and vm.heap.kind(globals_v.asRef()) == .dict;
    // A relative import reads its package from `globals`, which must then be a dict.
    if (!is_dict and globals_v != .none and level.isSmall() and level.asSmall() > 0) {
        return vm.typeError("globals must be a dict", .{});
    }
    const g = if (globals_v.isRef() and vm.heap.kind(globals_v.asRef()) == .dict) globals_v.asRef() else vm.heap.field(vm.roots.frame, F.globals).asRef();
    return tail(vm, try imports.importModule(vm, g, name, fromlist, level));
}

// Helpers for the prelude.

fn write(vm: *Vm, a: Args) Err!Value {
    const fd = a.at(0);
    const s = a.at(1);
    if (fd.asSmall() != 1 and fd.asSmall() != 2) {
        return vm.raiseMsg(.ValueError, "write() takes stdout or stderr");
    }
    const data: []const u8 = if (text.isStr(vm, s)) text.slice(vm, s) else seq.bytesOf(vm, s);
    try vm.write(@intCast(fd.asSmall()), data);
    return num.fromU64(vm, if (text.isStr(vm, s)) text.len(vm, s) else data.len);
}

/// `tool(name, input)`: call the host's tool with a str, or None for no argument. A third
/// argument marks `input` as JSON. A text result returns as a str, any other as JSON bytes.
/// Without arguments, `tool()` reports whether the machine has a tool host.
fn tool(vm: *Vm, a: Args) Err!Value {
    if (a.count() == 0) return .boolean(vm.tools != null);
    const tools = vm.tools orelse return vm.raiseMsg(.RuntimeError, "No tool host");
    // Law X5: a tool call waits on the host, which a C frame on the stack cannot do.
    if (capi.enabled and capi.inC(vm)) return vm.raiseMsg(.RuntimeError, "a tool call cannot run inside a C extension");
    // A nested interpreter runs inside one instruction of its parent, which cannot pause.
    if (vm.nest > 0 and tools.waiting != null) return vm.raiseMsg(.RuntimeError, "a tool call cannot run inside a Python subprocess");
    if (a.count() < 2 or a.count() > 3 or !text.isStr(vm, a.at(0))) return vm.typeError("Invalid tool", .{});
    const arg = a.at(1);
    if (arg != .none and !text.isStr(vm, arg)) return vm.typeError("Expected text", .{});
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    if (vm.answer == null) {
        const input = if (arg == .none) "" else if (a.count() == 3) text.slice(vm, arg) else encoded: {
            const plain = text.slice(vm, arg);
            if (!std.unicode.utf8ValidateSlice(plain)) return vm.raiseMsg(.ValueError, "a tool takes text without lone surrogates");
            break :encoded std.json.Stringify.valueAlloc(gpa, plain, .{}) catch return vm.raiseMsg(.MemoryError, "");
        };
        var failed = false;
        const result = tools.call(tools.context, text.slice(vm, a.at(0)), input, &failed) orelse {
            if (tools.waiting) |waiting| if (waiting.*) {
                // The instruction reruns from its start, as after a collection.
                vm.asking = true;
                return error.NeedGc;
            };
            vm.done = .{ .status = 0 };
            return .none;
        };
        vm.answer = .{ .text = result, .failed = failed };
    }
    // A collection below reruns the call, which must not reach the host again.
    const answer = vm.answer.?;
    if (answer.failed) {
        const err = vm.raiseMsg(.RuntimeError, answer.text);
        if (err != error.NeedGc) vm.answer = null;
        return err;
    }
    const json = std.mem.trim(u8, answer.text, " \t\r\n");
    assert(json.len > 0);
    const value = if (json[0] != '"') try seq.newBytes(vm, json) else value: {
        const plain = std.json.parseFromSliceLeaky([]const u8, gpa, json, .{}) catch {
            vm.answer = null;
            return vm.raiseMsg(.MemoryError, "");
        };
        break :value try text.newStr(vm, plain);
    };
    vm.answer = null;
    return value;
}

fn readStdin(vm: *Vm, a: Args) Err!Value {
    // The rest of stdin, or one line when the first argument is true, cut to the count of code
    // points the second names when it is not negative, as a text stream counts. A true third
    // argument returns the rest as bytes, since stdin need not be UTF-8.
    const line = a.count() > 0 and a.at(0) == .true;
    if (a.count() > 2 and a.at(2) == .true) {
        const data = try seq.newBytes(vm, vm.stdin[vm.stdin_pos..]);
        vm.stdin_pos = @intCast(vm.stdin.len);
        assert(vm.stdin_pos == vm.stdin.len);
        return data;
    }
    const size: i64 = if (a.count() > 1 and a.at(1).isSmall()) a.at(1).asSmall() else -1;
    const rest = vm.stdin[vm.stdin_pos..];
    var n = rest.len;
    if (line) {
        if (std.mem.indexOfScalar(u8, rest, '\n')) |i| n = i + 1;
    }
    if (size >= 0) {
        var end: usize = 0;
        var points: i64 = 0;
        while (end < n and points < size) : (points += 1) {
            end += 1;
            while (end < n and rest[end] & 0xC0 == 0x80) end += 1;
        }
        assert(end <= n);
        n = end;
    }
    // A collection reruns the call, so the position moves only once the string exists.
    const result = try text.newStr(vm, rest[0..n]);
    vm.stdin_pos += @intCast(n);
    assert(vm.stdin_pos <= vm.stdin.len);
    return result;
}

fn objectSubclasshook(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .not_implemented;
}

fn typeSubclasses(vm: *Vm, a: Args) Err!Value {
    if (!object.isClass(vm, a.at(0))) return vm.typeError("descriptor '__subclasses__' requires a 'type' object", .{});
    return object.subclasses(vm, a.at(0).asRef());
}

/// `sys._getframe(depth=0)`: the frame `depth` calls above the caller. A native runs in its
/// caller's frame, so depth 0 is the current frame. The frame escapes its return.
fn getframe(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "_getframe", 0, 1);
    const n = if (a.count() > 0) a.at(0) else Value.small(0).?;
    if (!n.isBool() and !num.isInt(vm, n)) {
        const got = object.typeName(vm, n);
        return vm.typeError("'{s}' object cannot be interpreted as an integer", .{got});
    }
    var depth = try seq.indexArg(vm, n) orelse 0;
    var f: Value = .ref(vm.roots.frame);
    while (depth > 0 and f != .none) : (depth -= 1) f = vm.heap.field(f.asRef(), F.back).*;
    if (f == .none) return vm.raiseMsg(.ValueError, "call stack is not deep enough");
    assert(vm.heap.kind(f.asRef()) == .frame);
    vm.heap.header(f.asRef()).flags |= heap_mod.escaped;
    return f;
}

fn fuel(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return num.fromU64(vm, vm.fuel);
}

/// `lookup(cls, name)`: the raw class attribute along the MRO, or a missing marker.
fn lookup(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls)) return a.at(2);
    return try object.lookupClass(vm, cls.asRef(), a.at(1)) orelse a.at(2);
}

/// Removes a key from a class's own dict and returns whether it was there.
fn classDictDel(vm: *Vm, a: Args) Err!Value {
    assert(object.isClass(vm, a.at(0)));
    assert(text.isStr(vm, a.at(1)));
    const cls = a.at(0).asRef();
    const found = try coll.dictDelete(vm, vm.heap.field(cls, K.dict).asRef(), a.at(1));
    object.noteSpecialPublic(vm, cls, a.at(1));
    return .boolean(found);
}

fn classDictSet(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    // A prelude helper installed as a method takes the method's name, so it pickles, reprs
    // and introspects as the builtin method it stands for.
    const wrapped = a.at(2).isRef() and (vm.heap.kind(a.at(2).asRef()) == .classmethod or vm.heap.kind(a.at(2).asRef()) == .staticmethod);
    const f = if (wrapped) vm.heap.field(a.at(2).asRef(), 0).* else a.at(2);
    if (f.isRef() and vm.heap.kind(f.asRef()) == .function and a.at(1).isRef() and vm.heap.kind(a.at(1).asRef()) == .str) {
        const old = vm.heap.field(f.asRef(), vm_mod.Fn.name).*;
        const was = if (old.isRef() and vm.heap.kind(old.asRef()) == .str) text.slice(vm, old) else "";
        const key = text.slice(vm, a.at(1));
        if (was.len > 0 and (was[0] == '_' or was[0] == '<') and !std.mem.eql(u8, was, key)) {
            var buf: [256]u8 = undefined;
            const q = std.fmt.bufPrint(&buf, "{s}.{s}", .{ object.className(vm, cls), key }) catch key;
            const qs = try text.newStr(vm, q);
            vm.heap.field(f.asRef(), vm_mod.Fn.name).* = a.at(1);
            vm.heap.field(f.asRef(), vm_mod.Fn.qualname).* = qs;
        }
    }
    try coll.dictSet(vm, vm.heap.field(cls, K.dict).asRef(), a.at(1), a.at(2));
    // A builtin class that refuses hashing keeps its native equality, and so do its subclasses.
    if (a.at(2) != .none or !object.isBuiltinClass(vm, cls)) object.noteSpecialPublic(vm, cls, a.at(1));
    return .none;
}
