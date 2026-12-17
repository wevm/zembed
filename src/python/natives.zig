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

const nat_core = @import("nat_core.zig");
const nat_num = @import("nat_num.zig");
const nat_str = @import("nat_str.zig");
const nat_coll = @import("nat_coll.zig");
const nat_misc = @import("nat_misc.zig");
const nat_lib = @import("nat_lib.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
pub const Args = call_mod.Args;

pub const Fn = *const fn (vm: *Vm, a: Args) Err!Value;

pub const Owner = union(enum) {
    builtins,
    sys,
    /// A module the prelude imports as `_native`, for helpers Python code calls.
    native,
    class: vm_mod.Cls,
};

/// A `setter` entry supplies the `fset` of the property entry with the same name.
pub const Kind = enum { method, static, classmethod, property, setter, function };

pub const Entry = struct {
    owner: Owner,
    name: []const u8,
    func: Fn,
    kind: Kind = .method,
};

pub const all = nat_core.entries ++ nat_num.entries ++ nat_str.entries ++ nat_coll.entries ++ nat_misc.entries ++ nat_lib.entries;

pub const count = all.len;

/// The index of the entry for `object.__init__`, which a class call skips.
const object_init = blk: {
    for (all, 0..) |e, i| {
        if (e.owner == .class and e.owner.class == .object and std.mem.eql(u8, e.name, "__init__")) break :blk i;
    }
    @compileError("object.__init__ is not registered");
};

pub fn call(vm: *Vm, index: u32, a: Args) Err!Value {
    assert(index < all.len);
    try vm.charge(1);
    return all[index].func(vm, a);
}

pub fn isObjectInit(index: u32) bool {
    return index == object_init;
}

/// Runs a native `__new__` for a class call: `new(cls, *args)`. When the class keeps
/// `object.__init__`, `object.__new__` refuses arguments as CPython does.
pub fn construct(vm: *Vm, new_fn: Value, cls: u32, a: Args, init_is_object: bool) Err!Value {
    const index: u32 = @intCast(vm.heap.field(new_fn.asRef(), 0).asSmall());
    vm.strict_new = init_is_object;
    defer vm.strict_new = false;
    var buf: [64]Value = undefined;
    if (a.pos.len + 1 > buf.len) return vm.raiseMsg(.ValueError, "too many arguments");
    buf[0] = .ref(cls);
    @memcpy(buf[1 .. a.pos.len + 1], a.pos);
    return call(vm, index, .{ .pos = buf[0 .. a.pos.len + 1], .names = a.names, .kw = a.kw });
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
