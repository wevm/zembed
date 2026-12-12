//! Classes, accessors, and private names for `src/run.zig`: the opcodes that build a class,
//! define its members, run `super`, and read and write `#names`, and the getter and setter
//! calls that property reads and writes make. A getter or setter runs in a frame of its own,
//! as quickjs-ng runs them (`JS_GetPropertyInternal` and `JS_SetPropertyInternal` in
//! `quickjs.c`), so the instruction that reached it returns true: it moved the pc itself.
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
pub fn op(vm: *Vm, o: Op, u: u16, extra: u8, next: u32) Error!bool {
    switch (o) {
        .make_class => try makeClass(vm, constant(vm, u), extra & 1 != 0),
        .define_member => {
            const k = constant(vm, u).payload();
            try defineMember(vm, vm.peek(1), k, vm.peek(0), extra);
            _ = vm.pop();
        },
        .define_member_elem => {
            const k = try vm_mod.toKey(vm, vm.peek(1));
            try nameMethod(vm, vm.peek(0), k, extra & 3);
            try defineMember(vm, vm.peek(2), k, vm.peek(0), extra);
            vm.sp -= 2;
        },
        .set_fields => {
            const init = try ops.makeClosure(vm, constant(vm, u));
            vm.obj(init).value = vm.peek(0);
            vm.obj(vm.peek(1)).d = init.payload();
        },
        .super_call => return superCall(vm, extra, next),
        .super_call_spread => return superSpread(vm, next),
        .super_done => return superDone(vm, next),
        .get_super => return getSuper(vm, constant(vm, u).payload(), extra == 1, next),
        .get_private => return getPrivate(vm, privateKey(vm), next),
        .set_private => return setPrivate(vm, privateKey(vm), next),
        .define_private_accessor => {
            const k = privateKey(vm);
            const flags = vm_mod.prop_private | vm_mod.prop_hidden;
            const f = vm.peek(1);
            // A getter and setter pair defines one name in two halves.
            if (extra == 0 and findOwnPrivate(vm, vm.peek(2), k)) {
                return vm.throwType("private method is already defined", .{});
            }
            switch (extra) {
                0 => try vm_mod.setOwn(vm, vm.peek(2), k, f, flags | vm_mod.prop_readonly),
                1 => try vm_mod.defineAccessor(vm, vm.peek(2), k, f, null, flags),
                else => try vm_mod.defineAccessor(vm, vm.peek(2), k, null, f, flags),
            }
            vm.sp -= 2;
        },
        .define_private => {
            const k = privateKey(vm);
            const flags = vm_mod.prop_private | vm_mod.prop_hidden;
            // PrivateFieldAdd (ECMA-262 7.3.31): a second definition on one object throws.
            if (findOwnPrivate(vm, vm.peek(2), k)) {
                return vm.throwType("private class field is already defined", .{});
            }
            try vm_mod.setOwn(vm, vm.peek(2), k, vm.peek(1), flags);
            vm.sp -= 2;
        },
        .has_private => {
            const v = vm.peek(1);
            if (!v.isObject()) return vm.throwType("invalid 'in' operand", .{});
            const found = vm_mod.findPrivate(vm, v.payload(), privateKey(vm)) != null;
            vm.stack[vm.sp - 2] = Value.boolean(found);
            vm.sp -= 1;
        },
        .new_private => vm.push(Value.symbol(try symbol.make(vm, constant(vm, u).payload()))),
        .set_home => {
            const f = vm.peek(0);
            assert(f.isObject());
            vm.obj(f).value = if (extra == 1) vm.peek(2) else vm.peek(1);
        },
        else => unreachable,
    }
    return false;
}

/// `[heritage?] -> [ctor, proto]`. Allocates the constructor, the prototype, and both links
/// before it changes the stack, so a collection can run the instruction again.
fn makeClass(vm: *Vm, code: Value, has_heritage: bool) Error!void {
    var proto_parent: u32 = vm.realm.object;
    var ctor_parent: u32 = vm.realm.function;
    if (has_heritage) {
        const h = vm.peek(0);
        if (h == .null) {
            proto_parent = 0;
        } else {
            if (!isConstructor(vm, h)) return vm.throwType("parent class must be constructor", .{});
            const p = try vm_mod.getProp(vm, h, try vm.key("prototype"));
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
    vm.obj(ctor).proto = ctor_parent;
    vm.obj(ctor).value = proto;
    if (has_heritage) _ = vm.pop();
    vm.push(ctor);
    vm.push(proto);
}

/// Whether `v` can follow `extends` or `new`: a native, or a closure that constructs.
pub fn isConstructor(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    if (o.class == .native) return true;
    if (o.class != .closure) return false;
    return vm_mod.isConstructorCode(vm.heap.code(o.a).flags);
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
            h.header(text).flags &= ~heap_mod.symbol_flag;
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
    vm.obj(f).value = obj;
    switch (kind & 3) {
        0 => try vm_mod.setOwn(vm, obj, k, f, flags),
        1 => try vm_mod.defineAccessor(vm, obj, k, f, null, flags),
        2 => try vm_mod.defineAccessor(vm, obj, k, null, f, flags),
        else => unreachable,
    }
}

/// `super(args)`: constructs the parent class with this frame's `new.target`.
fn superCall(vm: *Vm, argc: u32, next: u32) Error!bool {
    const f = vm.frame();
    const parent = vm.obj(Value.object(f.closure)).proto;
    const at = vm.sp - argc;
    if (parent == 0 or !isConstructor(vm, Value.object(parent))) {
        return vm.throwType("parent class must be constructor", .{});
    }
    const p = Value.object(parent);
    if (vm.obj(p).class == .native) {
        vm.from_super = true;
        defer vm.from_super = false;
        try builtins.callNative(vm, p, .undefined, at, at, argc, true, next);
        return true;
    }
    try run_mod.construct(vm, p, f.new_target, at, at, argc, next);
    return true;
}

fn superSpread(vm: *Vm, next: u32) Error!bool {
    const list = vm.peek(0);
    assert(list.isObject());
    const n = vm.obj(list).b;
    if (vm.sp + n + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    _ = vm.pop();
    const base = vm.sp;
    @memcpy(vm.stack[base..][0..n], vm.elements(list));
    vm.sp += n;
    // A collection runs the instruction again, so it must find the list where it left it.
    return superCall(vm, n, next) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.stack[base] = list;
            vm.sp = base + 1;
        }
        return err;
    };
}

/// Binds `this` to the object `super(...)` returned, gives an object a native parent made the
/// prototype `new.target` names, and runs the class's field initializer on it.
fn superDone(vm: *Vm, next: u32) Error!bool {
    const obj = vm.peek(0);
    const f = vm.frame();
    if (f.this != .hole) return vm.throwError(vm.realm.reference_error, "this can be initialized only once");
    const closure = vm.obj(Value.object(f.closure));
    const parent = closure.proto;
    var proto: ?Value = null;
    if (parent != 0 and vm.heap.obj(parent).class == .native and obj.isObject()) {
        proto = try vm_mod.getProp(vm, f.new_target, try vm.key("prototype"));
    }
    if (proto) |p| {
        if (p.isObject()) vm.obj(obj).proto = p.payload();
    }
    const fresh = vm.frame();
    fresh.this = obj;
    const init = vm.obj(Value.object(fresh.closure)).d;
    if (init == 0 or !obj.isObject()) return false;
    try run_mod.enter(vm, Value.object(init), obj, vm.sp, vm.sp, 0, vm_mod.flag_discard);
    vm.frames[vm.fp - 2].pc = next;
    return true;
}

/// `super.name`: reads `name` from the home object's prototype with `this` as the receiver.
fn getSuper(vm: *Vm, k: u32, method: bool, next: u32) Error!bool {
    const f = vm.frame();
    const home = vm.obj(Value.object(f.closure)).value;
    if (!home.isObject()) return vm.throwType("super is not available", .{});
    const proto = vm.obj(home).proto;
    const this = vm.peek(0);
    if (proto == 0) {
        var buf: [128]u8 = undefined;
        return vm.throwType("cannot read property '{s}' of null", .{vm_mod.keyText(vm, k, &buf)});
    }
    const found = try vm_mod.lookup(vm, Value.object(proto), k);
    const ret_sp: u32 = if (method) vm.sp else vm.sp - 1;
    return deliver(vm, found, this, k, ret_sp, next);
}

/// Places what a lookup found at stack index `ret_sp`: its value, or the result of calling its
/// getter on `receiver`. Returns true when a getter frame now runs.
pub fn deliver(vm: *Vm, found: vm_mod.Found, receiver: Value, k: u32, ret_sp: u32, next: u32) Error!bool {
    switch (found) {
        .proxy => |p| {
            const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("proxyGet"));
            const args = [_]Value{ p, vm_mod.keyValue(vm, k), receiver };
            try run_mod.invoke(vm, f, .undefined, &args, ret_sp, next, 0);
            return true;
        },
        .value => |v| {
            vm.sp = ret_sp;
            vm.push(v);
            return false;
        },
        .accessor => |a| {
            const getter = vm.obj(a).value;
            if (getter == .undefined) {
                vm.sp = ret_sp;
                vm.push(.undefined);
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
    if (setter == 0) return vm.throwType("no setter for property", .{});
    // The assignment's result replaces the receiver. A call that needs a collection runs the
    // instruction again, which reads the receiver there (`zig build sim -Dsim=zjs`, seed 1047).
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
fn privateKey(vm: *Vm) u32 {
    const k = vm.peek(0);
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
fn getPrivate(vm: *Vm, k: u32, next: u32) Error!bool {
    const obj = vm.peek(1);
    const i = try privateSlot(vm, obj, k);
    const p = vm_mod.props(vm, obj.payload())[i];
    if (p.flags & vm_mod.prop_accessor == 0) {
        vm.stack[vm.sp - 2] = p.value;
        vm.sp -= 1;
        return false;
    }
    const getter = vm.obj(p.value).value;
    // quickjs-ng reports a missing getter with its read-only message.
    if (getter == .undefined) return readOnly(vm, k);
    try run_mod.invoke(vm, getter, obj, &.{}, vm.sp - 2, next, 0);
    return true;
}

/// `[obj, v] -> [v]`: writes a field, or calls a setter in a frame of its own. A method and an
/// accessor without a setter are read-only. Returns true when the setter runs.
fn setPrivate(vm: *Vm, k: u32, next: u32) Error!bool {
    const obj = vm.peek(2);
    const v = vm.peek(1);
    const i = try privateSlot(vm, obj, k);
    const p = vm_mod.props(vm, obj.payload())[i];
    if (p.flags & vm_mod.prop_accessor != 0) {
        if (vm.obj(p.value).a == 0) return readOnly(vm, k);
        return callSetter(vm, p.value, obj, v, vm.sp - 3, next);
    }
    if (p.flags & vm_mod.prop_readonly != 0) return readOnly(vm, k);
    vm_mod.props(vm, obj.payload())[i].value = v;
    vm.sp -= 3;
    vm.push(v);
    return false;
}

fn readOnly(vm: *Vm, k: u32) Error {
    var buf: [128]u8 = undefined;
    return vm.throwType("'{s}' is read-only", .{vm_mod.keyText(vm, k, &buf)});
}
