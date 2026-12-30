//! The registry of native functions. Each entry names its owner (the builtins module, a
//! class, or the sys module), its attribute name and its kind, and `builtins.zig` installs
//! every entry at init. A native receives `Args` and returns a value or raises, and one that
//! needs Python code returns `error.TailCall` with the callee in the machine's tail roots.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const call_mod = @import("call.zig");
const object = @import("object.zig");
const text = @import("text.zig");

const nat_args = @import("nat_args.zig");
const nat_core = @import("nat_core.zig");
const nat_num = @import("nat_num.zig");
const nat_str = @import("nat_str.zig");
const nat_coll = @import("nat_coll.zig");
const nat_misc = @import("nat_misc.zig");
const nat_lib = @import("nat_lib.zig");
const nat_sre = @import("nat_sre.zig");
const nat_codecs = @import("nat_codecs.zig");
const nat_ucd = @import("nat_ucd.zig");
const nat_hash = @import("nat_hash.zig");
const nat_bin = @import("nat_bin.zig");
const nat_struct = @import("nat_struct.zig");
const nat_rand = @import("nat_rand.zig");
const nat_zlib = @import("nat_zlib.zig");
const nat_lzma = @import("nat_lzma.zig");
const nat_bz2 = @import("nat_bz2.zig");
const nat_ast = @import("nat_ast.zig");
const nat_array = @import("nat_array.zig");
const nat_io = @import("nat_io.zig");
const nat_csv = @import("nat_csv.zig");
const slots = @import("slots.zig");
const capi = @import("capi/capi.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
pub const Args = call_mod.Args;

pub const Fn = *const fn (vm: *Vm, a: Args) Err!Value;

pub const Owner = union(enum) {
    builtins,
    sys,
    /// A module that only library modules import, for helpers Python code calls. `nat_args.zig`
    /// checks the arguments of each.
    native,
    class: vm_mod.Cls,
};

/// A `setter` entry supplies the `fset` of the property entry with the same name.
pub const Kind = enum { method, static, classmethod, property, setter, deleter, function };

pub const Entry = struct {
    owner: Owner,
    name: []const u8,
    func: Fn,
    kind: Kind = .method,
    /// The fewest arguments the function reads, counting a method's receiver.
    min: u8 = 0,
};

/// Whether each entry is a class's `__new__`.
const comptime_new = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [all.len]bool = undefined;
    for (all, 0..) |e, i| out[i] = std.mem.eql(u8, e.name, "__new__");
    break :blk out;
};

/// `e` with its fewest arguments set to `min`.
pub fn atLeast(e: Entry, min: u8) Entry {
    var out = e;
    out.min = min;
    return out;
}

pub const all = nat_core.entries ++ nat_num.entries ++ nat_str.entries ++ nat_coll.entries ++ nat_misc.entries ++ nat_lib.entries ++ nat_sre.entries ++ nat_codecs.entries ++ nat_ucd.entries ++ nat_hash.entries ++ nat_bin.entries ++ nat_struct.entries ++ nat_rand.entries ++ nat_zlib.entries ++ nat_lzma.entries ++ nat_bz2.entries ++ nat_ast.entries ++ nat_array.entries ++ nat_io.entries ++ nat_csv.entries ++ slots.entries;

pub const count = all.len;

/// The index of the entry for `object.__init__`, which a class call skips.
const object_init = blk: {
    for (all, 0..) |e, i| {
        if (e.owner == .class and e.owner.class == .object and std.mem.eql(u8, e.name, "__init__")) break :blk i;
    }
    @compileError("object.__init__ is not registered");
};

/// The special methods CPython implements as slot wrappers, from `slotdefs` in typeobject.c.
const slot_names = [_][]const u8{
    "__getattribute__", "__getattr__",   "__setattr__",        "__delattr__",
    "__repr__",         "__hash__",      "__call__",           "__str__",
    "__lt__",           "__le__",        "__eq__",             "__ne__",
    "__gt__",           "__ge__",        "__iter__",           "__next__",
    "__get__",          "__set__",       "__delete__",         "__init__",
    "__del__",          "__buffer__",    "__release_buffer__", "__await__",
    "__aiter__",        "__anext__",     "__add__",            "__radd__",
    "__sub__",          "__rsub__",      "__mul__",            "__rmul__",
    "__mod__",          "__rmod__",      "__divmod__",         "__rdivmod__",
    "__pow__",          "__rpow__",      "__neg__",            "__pos__",
    "__abs__",          "__bool__",      "__invert__",         "__lshift__",
    "__rlshift__",      "__rshift__",    "__rrshift__",        "__and__",
    "__rand__",         "__xor__",       "__rxor__",           "__or__",
    "__ror__",          "__int__",       "__float__",          "__iadd__",
    "__isub__",         "__imul__",      "__imod__",           "__ipow__",
    "__ilshift__",      "__irshift__",   "__iand__",           "__ixor__",
    "__ior__",          "__floordiv__",  "__rfloordiv__",      "__truediv__",
    "__rtruediv__",     "__ifloordiv__", "__itruediv__",       "__index__",
    "__matmul__",       "__rmatmul__",   "__imatmul__",        "__len__",
    "__getitem__",      "__setitem__",   "__delitem__",        "__contains__",
};

pub fn call(vm: *Vm, index: u32, a: Args) Err!Value {
    if (capi.enabled and capi.isC(index)) {
        try vm.charge(1);
        return capi.call(vm, index, a);
    }
    assert(index < all.len);
    try vm.charge(1);
    const e = all[index];
    // Each method reads its receiver as argument 0, so an unbound call without one stops here.
    if (e.kind == .method and e.owner == .class and a.count() == 0) {
        const owner = object.className(vm, vm.class(e.owner.class));
        return vm.typeError("unbound method {s}.{s}() needs an argument", .{ owner, e.name });
    }
    if (a.count() < e.min) return tooFew(vm, e, a.count());
    if (e.owner == .native) try nat_args.check(vm, index, a);
    // The accessors of a property read a receiver, and a setter a value. A guest reaches them
    // without the property's checks through its `fget`, `fset` and `fdel`.
    const accessor = e.kind == .property or e.kind == .setter or e.kind == .deleter;
    if (accessor and a.count() < @as(u8, if (e.kind == .setter) 2 else 1)) {
        return vm.typeError("descriptor '{s}' needs more arguments", .{e.name});
    }
    if ((e.kind == .method or accessor) and e.owner == .class and !object.isInstance(vm, a.at(0), vm.class(e.owner.class))) {
        // A method reads its receiver's layout, so a receiver of another class stops here.
        const owner = object.className(vm, vm.class(e.owner.class));
        const shown = object.typeName(vm, a.at(0));
        // A slot wrapper words it as CPython's `wrapperdescr_call`, a method as `descr_check`.
        for (slot_names) |n| if (std.mem.eql(u8, n, e.name)) {
            return vm.typeError("descriptor '{s}' requires a '{s}' object but received a '{s}'", .{ e.name, owner, shown });
        };
        return vm.typeError("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{ e.name, owner, shown });
    }
    if (e.kind == .static and e.owner == .class and a.count() > 0 and comptime_new[index]) {
        // Each `__new__` reads argument 0 as a class it may instantiate.
        const base = vm.class(e.owner.class);
        const owner = object.className(vm, base);
        const cls = a.at(0);
        if (!object.isClass(vm, cls)) {
            return vm.typeError("{s}.__new__(X): X is not a type object ({s})", .{ owner, object.typeName(vm, cls) });
        }
        if (!object.isSubclass(vm, cls.asRef(), base)) {
            const sub = object.className(vm, cls.asRef());
            return vm.typeError("{s}.__new__({s}): {s} is not a subtype of {s}", .{ owner, sub, sub, owner });
        }
    }
    return e.func(vm, a);
}

fn tooFew(vm: *Vm, e: Entry, n: usize) Err!Value {
    assert(n < e.min);
    const owner = if (e.owner == .class) object.className(vm, vm.class(e.owner.class)) else "";
    if (e.kind == .static) return vm.typeError("{s}.{s}(): not enough arguments", .{ owner, e.name });
    const want = e.min - 1;
    const plural: []const u8 = if (want == 1) "" else "s";
    return vm.typeError("{s}() takes at least {d} argument{s} ({d} given)", .{ e.name, want, plural, n -| 1 });
}

pub fn isObjectInit(index: u32) bool {
    return index == object_init;
}

/// The index of the entry for `object.__new__`, which a quick class call runs inline.
const object_new = blk: {
    for (all, 0..) |e, i| {
        if (e.owner == .class and e.owner.class == .object and std.mem.eql(u8, e.name, "__new__")) break :blk i;
    }
    @compileError("object.__new__ is not registered");
};

pub fn isObjectNew(index: u32) bool {
    return index == object_new;
}

/// The index of the builtin `len`, which a quick call answers for builtin containers.
const builtin_len = blk: {
    @setEvalBranchQuota(1_000_000);
    for (all, 0..) |e, i| {
        if (e.owner == .builtins and std.mem.eql(u8, e.name, "len")) break :blk i;
    }
    @compileError("len is not registered");
};

/// Whether the native at `index` is the builtin `len`.
pub fn isLen(index: u32) bool {
    return index == builtin_len;
}

/// Runs a native `__new__` for a class call: `new(cls, *args)`. When the class keeps
/// `object.__init__`, `object.__new__` refuses arguments as CPython does.
pub fn construct(vm: *Vm, new_fn: Value, cls: u32, a: Args, init_is_object: bool) Err!Value {
    const index: u32 = @intCast(vm.heap.field(new_fn.asRef(), 0).asSmall());
    vm.new_mode = if (init_is_object) .strict else .lenient;
    defer vm.new_mode = .direct;
    var buf: [64]Value = undefined;
    const pos = try call_mod.prepend(vm, &buf, .ref(cls), a.pos);
    return call(vm, index, .{ .pos = pos, .names = a.names, .kw = a.kw });
}

// Argument helpers shared by the native files.

/// Raises TypeError unless the call passed between `min` and `max` positional arguments,
/// counting the receiver, and no keywords.
pub fn arity(vm: *Vm, a: Args, name: []const u8, min: usize, max: usize) Err!void {
    const n = a.count();
    if (a.names.len != 0) return vm.typeError("{s}() takes no keyword arguments", .{name});
    if (n >= min and n <= max) return;
    if (min == max) {
        if (min == 1) return vm.typeError("{s}() takes exactly one argument ({d} given)", .{ name, n });
        if (min == 0) return vm.typeError("{s}() takes no arguments ({d} given)", .{ name, n });
        return vm.typeError("{s} expected {d} arguments, got {d}", .{ name, min, n });
    }
    if (n < min) return vm.typeError("{s} expected at least {d} argument{s}, got {d}", .{ name, min, if (min == 1) "" else "s", n });
    return vm.typeError("{s} expected at most {d} argument{s}, got {d}", .{ name, max, if (max == 1) "" else "s", n });
}

/// The same check for a method, whose receiver does not count in the message.
pub fn methodArity(vm: *Vm, a: Args, name: []const u8, min: usize, max: usize) Err!void {
    if (a.count() == 0) return vm.typeError("descriptor '{s}' needs an argument", .{name});
    const n = a.count() - 1;
    if (a.names.len != 0) return vm.typeError("{s}() takes no keyword arguments", .{name});
    if (n >= min and n <= max) return;
    if (min == max) {
        if (min == 0) return vm.typeError("{s}() takes no arguments ({d} given)", .{ name, n });
        if (min == 1) return vm.typeError("{s}() takes exactly one argument ({d} given)", .{ name, n });
        return vm.typeError("{s} expected {d} arguments, got {d}", .{ name, min, n });
    }
    if (n < min) return vm.typeError("{s} expected at least {d} argument{s}, got {d}", .{ name, min, if (min == 1) "" else "s", n });
    return vm.typeError("{s} expected at most {d} argument{s}, got {d}", .{ name, max, if (max == 1) "" else "s", n });
}

/// Raises TypeError unless the receiver is an instance of `cls`.
pub fn receiver(vm: *Vm, a: Args, cls: vm_mod.Cls, name: []const u8) Err!Value {
    if (a.count() == 0) return vm.typeError("unbound method {s}() needs an argument", .{name});
    const self = a.at(0);
    if (!object.isInstance(vm, self, vm.class(cls))) {
        return vm.typeError("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{ name, object.className(vm, vm.class(cls)), object.typeName(vm, self) });
    }
    return self;
}

/// The positional argument `i`, the keyword `key`, or `default`.
pub fn opt(vm: *Vm, a: Args, i: usize, key: []const u8, default: Value) Value {
    if (i < a.count()) return a.at(i);
    if (key.len > 0) if (a.kwarg(vm, key)) |v| return v;
    return default;
}

/// Raises TypeError for keywords outside `allowed`.
pub fn keywords(vm: *Vm, a: Args, name: []const u8, allowed: []const []const u8) Err!void {
    outer: for (a.names) |n| {
        const k = text.slice(vm, n);
        for (allowed) |ok| if (std.mem.eql(u8, ok, k)) continue :outer;
        return vm.typeError("{s}() got an unexpected keyword argument '{s}'", .{ name, k });
    }
}

comptime {
    assert(all.len < 1 << 20);
}
