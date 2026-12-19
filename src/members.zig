//! Classes, accessors, and private names for `src/run.zig`: the opcodes that build a class,
//! define its members, run `super`, and read and write `#names`, and the getter and setter
//! calls that property reads and writes make. A getter or setter runs in a frame of its own,
//! so the instruction that reached it returns true: it moved the pc itself.
//!
//! A class constructor is a closure whose code carries `code_class`, and `code_derived` when
//! the class has a heritage. Its home object, which `super.name` starts from, is in the
//! closure's `value`. Its field initializer, a method that defines each instance field on
//! `this`, is in its `d`, and runs before the constructor body of a base class or right after
//! `super(...)` returns in a derived one.

const std = @import("std");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const run_mod = @import("run.zig");
const ops = @import("ops.zig");
const builtins = @import("builtins.zig");
const symbol = @import("symbol.zig");
const isConstructor = @import("proxy.zig").isConstructor;

const Op = bc.Op;
const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

fn constant(vm: *Vm, k: u16) Value {
    const c = vm.heap.code(vm.frame().code);
    return vm.heap.raw(Value, c.consts)[k];
}

/// Runs a class or private-name opcode. `u` is the `u16` operand and `extra` the `u8` one.
/// Returns true when it moved the pc itself.
pub fn op(vm: *Vm, end: u32, o: Op, u: u16, extra: u8, next: u32) Error!bool {
    switch (o) {
        .heritage => {
            const h = vm.stack[end - 1];
            if (h == .null) {
                vm.land(end, .null);
                return false;
            }
            if (!isConstructor(vm, h)) return vm.throwType("parent class must be constructor", .{});
            const k = try vm.key("prototype");
            return deliver(vm, try vm_mod.lookup(vm, h, k), h, k, end, next);
        },
        .make_class => try makeClass(vm, end, constant(vm, u), extra & 1 != 0),
        .name_property => {
            const f = vm.stack[end - 1];
            if (vm_mod.findOwn(vm, f.payload(), try vm.key("name")) == null)
                try nameMethod(vm, f, try vm_mod.toKey(vm, vm.stack[end - 2]), 0);
        },
        .define_member => {
            const k = constant(vm, u).payload();
            const method = vm.stack[end - 1];
            if (vm.heap.strLen(vm.heap.code(vm.obj(method).a).name) == 0)
                try nameMethod(vm, method, k, extra & 3);
            try defineMember(vm, vm.stack[end - 2], k, vm.stack[end - 1], extra);
            vm.sp = end - 1;
        },
        .define_member_elem => {
            const k = try vm_mod.toKey(vm, vm.stack[end - 2]);
            try nameMethod(vm, vm.stack[end - 1], k, extra & 3);
            try defineMember(vm, vm.stack[end - 3], k, vm.stack[end - 1], extra);
            vm.sp = end - 2;
        },
        .set_fields => {
            const init = try ops.makeClosure(vm, constant(vm, u));
            vm.objMut(init).value = vm.stack[end - 1];
            vm.objMut(vm.stack[end - 2]).d = init.payload();
        },
        .super_constructor => {
            const parent = vm.obj(constructor(vm).closure).proto;
            vm.land(end, if (parent == 0) .null else Value.object(parent));
        },
        .super_call => return superCall(vm, end, extra, next),
        .super_call_spread => return superSpread(vm, end, next),
        .super_done => return superDone(vm, end, next),
        .super_base => {
            const home = vm.heap.obj(vm.frame().closure).value;
            if (!home.isObject()) return vm.throwType("super is not available", .{});
            const proto = vm.obj(home).proto;
            vm.land(end, if (proto == 0) .null else Value.object(proto));
        },
        .get_super => return getSuper(vm, end, next),
        .set_super => {
            const strict = vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0;
            return ops.callSlow(vm, if (strict) "superSet" else "superSetLoose", vm.stack[end - 4 .. end], end - 4, next);
        },
        .delete_super => return vm.throwError(vm.realm.reference_error, "cannot delete super property"),
        .define_public => {
            const target = vm.stack[end - 3];
            const k = try vm_mod.toKey(vm, vm.stack[end - 2]);
            if (vm.obj(target).class != .plain or vm.obj(target).lock != 0 or
                vm_mod.findOwn(vm, target.payload(), k) != null)
            {
                return ops.callSlow(vm, "publicField", vm.stack[end - 3 .. end], end - 3, next);
            }
            try vm_mod.setOwn(vm, target, k, vm.stack[end - 1], 0);
            vm.sp = end - 2;
        },
        .get_private => return getPrivate(vm, end, privateKey(vm, end), next),
        .set_private => return setPrivate(vm, end, privateKey(vm, end), next),
        .define_private_accessor => {
            const k = privateKey(vm, end);
            const flags = vm_mod.prop_private | vm_mod.prop_hidden;
            const f = vm.stack[end - 2];
            // A getter and setter pair defines one name in two halves.
            const target = vm.stack[end - 3];
            if (vm.obj(target).lock & heap_mod.lock_closed != 0)
                return vm.throwType("object is not extensible", .{});
            if (vm_mod.findPrivate(vm, target.payload(), k)) |i| {
                const old = vm_mod.props(vm, target.payload())[i];
                if (extra == 0 or old.flags & vm_mod.prop_accessor == 0 or
                    (extra == 1 and vm.obj(old.value).value != .undefined) or
                    (extra == 2 and vm.obj(old.value).a != 0))
                    return vm.throwType("private method is already defined", .{});
            }
            switch (extra) {
                0 => try vm_mod.setOwn(vm, vm.stack[end - 3], k, f, flags | vm_mod.prop_readonly),
                1 => try vm_mod.defineAccessor(vm, vm.stack[end - 3], k, f, null, flags),
                else => try vm_mod.defineAccessor(vm, vm.stack[end - 3], k, null, f, flags),
            }
            vm.sp = end - 2;
        },
        .define_private => {
            const k = privateKey(vm, end);
            const flags = vm_mod.prop_private | vm_mod.prop_hidden;
            // PrivateFieldAdd (ECMA-262 7.3.31): a second definition on one object throws.
            if (vm.obj(vm.stack[end - 3]).lock & heap_mod.lock_closed != 0)
                return vm.throwType("object is not extensible", .{});
            if (findOwnPrivate(vm, vm.stack[end - 3], k)) {
                return vm.throwType("private class field is already defined", .{});
            }
            try vm_mod.setOwn(vm, vm.stack[end - 3], k, vm.stack[end - 2], flags);
            vm.sp = end - 2;
        },
        .has_private => {
            const v = vm.stack[end - 2];
            if (!v.isObject()) return vm.throwType("invalid 'in' operand", .{});
            const found = vm_mod.findPrivate(vm, v.payload(), privateKey(vm, end)) != null;
            vm.stack[end - 2] = Value.boolean(found);
            vm.sp = end - 1;
        },
        .new_private => vm.land(end, Value.symbol(try symbol.make(vm, constant(vm, u).payload()))),
        .set_home => {
            const f = vm.stack[end - 1];
            assert(f.isObject());
            vm.objMut(f).value = if (extra == 1) vm.stack[end - 3] else vm.stack[end - 2];
        },
        else => unreachable,
    }
    return false;
}

/// `[heritage?] -> [ctor, proto]`. Allocates the constructor, the prototype, and both links
/// before it changes the stack, so a collection can run the instruction again.
fn makeClass(vm: *Vm, end: u32, code: Value, has_heritage: bool) Error!void {
    var proto_parent: u32 = vm.realm.object;
    var ctor_parent: u32 = vm.realm.function;
    if (has_heritage) {
        const h = vm.stack[end - 2];
        if (h == .null) {
            proto_parent = 0;
        } else {
            const p = vm.stack[end - 1];
            if (p != .null and !p.isObject()) {
                return vm.throwType("parent prototype must be an object or null", .{});
            }
            proto_parent = if (p == .null) 0 else p.payload();
            ctor_parent = h.payload();
        }
    }
    const ctor = try ops.makeClosure(vm, code);
    const proto = try vm.newObject(proto_parent, .plain);
    try vm_mod.setOwn(vm, proto, try vm.key("constructor"), ctor, vm_mod.prop_hidden);
    const hidden = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    try vm_mod.setOwn(vm, ctor, try vm.key("prototype"), proto, hidden);
    vm.objMut(ctor).proto = ctor_parent;
    vm.objMut(ctor).value = proto;
    const dst = end - 2 * @as(u32, @intFromBool(has_heritage));
    vm.stack[dst] = ctor;
    vm.land(dst + 1, proto);
}

/// Defines a method, getter, or setter `fn` as `obj[k]`, with `obj` as its home object.
/// Gives a method with a computed key its name (ECMA-262 SetFunctionName): the key, a
/// symbol's description in brackets, and `get ` or `set ` before an accessor's.
fn nameMethod(vm: *Vm, f: Value, k: u32, kind: u8) Error!void {
    assert(f.isObject());
    assert(kind < 3);
    const h = &vm.heap;
    var name = k;
    if (h.isSym(k)) {
        name = try h.utf8("");
        if (h.header(k).flags & heap_mod.no_description == 0) {
            const text = try h.substring(k, 0, h.strLen(k));
            h.headerMut(text).flags &= ~heap_mod.symbol_flag;
            name = try h.concat(try h.concat(try vm.key("["), text), try vm.key("]"));
        }
    }
    if (kind != 0) name = try h.concat(try vm.key(if (kind == 1) "get " else "set "), name);
    const flags = vm_mod.prop_hidden | vm_mod.prop_readonly;
    try vm_mod.setOwn(vm, f, try vm.key("name"), Value.string(name), flags);
}

fn defineMember(vm: *Vm, obj: Value, k: u32, f: Value, kind: u8) Error!void {
    assert(obj.isObject());
    assert(f.isObject());
    const flags: u32 = if (kind & 4 != 0) 0 else vm_mod.prop_hidden;
    if (vm_mod.findOwn(vm, obj.payload(), k)) |i| {
        if (vm_mod.props(vm, obj.payload())[i].flags & vm_mod.prop_nonconfig != 0)
            return vm.throwType("property is not configurable", .{});
    }
    vm.objMut(f).value = obj;
    switch (kind & 3) {
        0 => try vm_mod.setOwn(vm, obj, k, f, flags),
        1 => try vm_mod.defineAccessor(vm, obj, k, f, null, flags),
        2 => try vm_mod.defineAccessor(vm, obj, k, null, f, flags),
        else => unreachable,
    }
}

const Constructor = struct { closure: Value, new_target: Value, this: Value };

fn constructor(vm: *Vm) Constructor {
    const f = vm.frame();
    const closure = Value.object(f.closure);
    if (vm.heap.code(f.code).flags & vm_mod.code_arrow == 0)
        return .{ .closure = closure, .new_target = f.new_target, .this = f.this };
    const context = vm.elements(Value.object(vm.obj(closure).d));
    assert(context.len == 3);
    assert(context[2].isObject());
    return .{ .closure = context[0], .new_target = context[1], .this = context[2] };
}

/// `super(args)`: constructs the parent class with the lexical `new.target`.
fn superCall(vm: *Vm, end: u32, argc: u32, next: u32) Error!bool {
    const f = constructor(vm);
    const at = end - argc;
    const p = vm.stack[at - 1];
    if (!p.isObject() or !isConstructor(vm, p)) {
        return vm.throwType("parent class must be constructor", .{});
    }
    if (vm.obj(p).class == .proxy or vm_mod.isProxy(vm, f.new_target)) {
        const args = try ops.literalArray(vm, vm.stack[at..end]);
        return ops.callSlow(vm, "constructParent", &.{ p, args, f.new_target }, at, next);
    }
    if (vm.obj(p).class == .native) {
        vm.from_super = true;
        defer vm.from_super = false;
        try builtins.callNative(vm, p, .undefined, at, at, argc, true, next);
        return true;
    }
    try run_mod.construct(vm, p, f.new_target, null, at, at, argc, next);
    return true;
}

fn superSpread(vm: *Vm, end: u32, next: u32) Error!bool {
    const list = vm.stack[end - 1];
    assert(list.isObject());
    const n = vm.obj(list).b;
    if (end + n + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    const base = end - 1;
    @memcpy(vm.stack[base..][0..n], vm.elements(list));
    vm.sp = base + n;
    // A collection runs the instruction again, so it must find the list where it left it.
    return superCall(vm, base + n, n, next) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.stack[base] = list;
            vm.sp = base + 1;
        }
        return err;
    };
}

/// Binds `this` to the object `super(...)` returned, gives an object a native parent made the
/// prototype `new.target` names, and runs the class's field initializer on it.
fn superDone(vm: *Vm, end: u32, next: u32) Error!bool {
    const obj = vm.stack[end - 1];
    const f = constructor(vm);
    const shared = vm.heap.code(vm.frame().code).flags & vm_mod.code_shared_this != 0;
    const binding = if (shared) &vm.objMut(f.this).value else &vm.frame().this;
    if (binding.* != .hole)
        return vm.throwError(vm.realm.reference_error, "this can be initialized only once");
    const closure = vm.obj(f.closure);
    const parent = vm.stack[end - 2];
    var proto: ?Value = null;
    if (vm.obj(parent).class == .native and obj.isObject() and !vm_mod.isProxy(vm, f.new_target)) {
        proto = try vm_mod.getProp(vm, f.new_target, try vm.key("prototype"));
    }
    if (proto) |p| {
        // Annex B disables legacy RegExp features at construction, independent of later
        // prototype changes. RegExp reserves c for this marker.
        if (vm.obj(obj).class == .regexp) vm.objMut(obj).c = 1;
        if (p.isObject()) vm.objMut(obj).proto = p.payload();
    }
    binding.* = obj;
    const init = closure.d;
    if (init == 0 or !obj.isObject()) return false;
    try run_mod.enter(vm, Value.object(init), obj, end, end, 0, vm_mod.flag_discard);
    vm.frames[vm.fp - 2].pc = next;
    return true;
}

/// `super.name`: reads `name` from the home object's prototype with `this` as the receiver.
fn getSuper(vm: *Vm, end: u32, next: u32) Error!bool {
    const base = vm.stack[end - 2];
    if (base == .null) return vm.throwType("super base is null", .{});
    const key = vm.stack[end - 3];
    if (key.isObject()) return ops.callSlow(vm, "superGet", vm.stack[end - 3 .. end], end - 3, next);
    const k = try vm_mod.toKey(vm, key);
    return deliver(vm, try vm_mod.lookup(vm, base, k), vm.stack[end - 1], k, end - 3, next);
}

/// Places what a lookup found at stack index `ret_sp`: its value, or the result of calling its
/// getter on `receiver`. Returns true when a getter frame now runs.
pub fn deliver(
    vm: *Vm,
    found: vm_mod.Found,
    receiver: Value,
    k: u32,
    ret_sp: u32,
    next: u32,
) Error!bool {
    switch (found) {
        .proxy => |p| {
            const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("proxyGet"));
            const args = [_]Value{ p, vm_mod.keyValue(vm, k), receiver };
            try run_mod.invoke(vm, f, .undefined, &args, ret_sp, next, 0);
            return true;
        },
        .value => |v| {
            vm.land(ret_sp, v);
            return false;
        },
        .accessor => |a| {
            const getter = vm.obj(a).value;
            if (getter == .undefined) {
                vm.land(ret_sp, .undefined);
                return false;
            }
            try run_mod.invoke(vm, getter, receiver, &.{}, ret_sp, next, 0);
            return true;
        },
    }
}

/// `base[k] = v` through a setter, for stack `[..., v]` at `vm.sp`: the setter runs with the
/// stack `[v]` below its frame, which keeps `v` as the assignment's value.
pub fn callSetter(vm: *Vm, acc: Value, base: Value, v: Value, ret_sp: u32, next: u32) Error!bool {
    const setter = vm.obj(acc).a;
    if (setter == 0) {
        if (vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0)
            return vm.throwType("no setter for property", .{});
        vm.land(ret_sp, v);
        return false;
    }
    // The assignment's result replaces the receiver. A call that needs a collection runs the
    // instruction again, which reads the receiver there (`zig build sim -Dseed=1047`).
    const receiver = vm.stack[ret_sp];
    vm.stack[ret_sp] = v;
    const flags = vm_mod.flag_discard;
    run_mod.invoke(vm, Value.object(setter), base, &.{v}, ret_sp + 1, next, flags) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.stack[ret_sp] = receiver;
        return err;
    };
    return true;
}

/// The private name on top of the stack: a symbol that `new_private` made.
fn privateKey(vm: *Vm, end: u32) u32 {
    const k = vm.stack[end - 1];
    assert(k.isSymbol());
    return k.payload();
}

/// Whether `obj` already holds private name `k`, which a definition must not repeat.
fn findOwnPrivate(vm: *Vm, obj: Value, k: u32) bool {
    assert(obj.isObject());
    return vm_mod.findPrivate(vm, obj.payload(), k) != null;
}

fn privateSlot(vm: *Vm, obj: Value, k: u32) Error!u32 {
    if (obj.isObject()) {
        if (vm_mod.findPrivate(vm, obj.payload(), k)) |i| return i;
    }
    var buf: [128]u8 = undefined;
    return vm.throwType("invalid brand on object {s}", .{vm_mod.keyText(vm, k, &buf)});
}

/// `[obj] -> [obj.#k]`: a field's or method's value, or its getter's result in a frame of its
/// own. Returns true when the getter runs.
fn getPrivate(vm: *Vm, end: u32, k: u32, next: u32) Error!bool {
    const obj = vm.stack[end - 2];
    const i = try privateSlot(vm, obj, k);
    const p = vm_mod.props(vm, obj.payload())[i];
    if (p.flags & vm_mod.prop_accessor == 0) {
        vm.stack[end - 2] = p.value;
        vm.sp = end - 1;
        return false;
    }
    const getter = vm.obj(p.value).value;
    // The engine reports a missing getter with its read-only message.
    if (getter == .undefined) return readOnly(vm, k);
    try run_mod.invoke(vm, getter, obj, &.{}, end - 2, next, 0);
    return true;
}

/// `[obj, v] -> [v]`: writes a field, or calls a setter in a frame of its own. A method and an
/// accessor without a setter are read-only. Returns true when the setter runs.
fn setPrivate(vm: *Vm, end: u32, k: u32, next: u32) Error!bool {
    const obj = vm.stack[end - 3];
    const v = vm.stack[end - 2];
    const i = try privateSlot(vm, obj, k);
    const p = vm_mod.props(vm, obj.payload())[i];
    if (p.flags & vm_mod.prop_accessor != 0) {
        if (vm.obj(p.value).a == 0) return readOnly(vm, k);
        return callSetter(vm, p.value, obj, v, end - 3, next);
    }
    if (p.flags & vm_mod.prop_readonly != 0) return readOnly(vm, k);
    vm_mod.propsMut(vm, obj.payload())[i].value = v;
    vm.land(end - 3, v);
    return false;
}

fn readOnly(vm: *Vm, k: u32) Error {
    var buf: [128]u8 = undefined;
    return vm.throwType("'{s}' is read-only", .{vm_mod.keyText(vm, k, &buf)});
}
