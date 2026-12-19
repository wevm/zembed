//! The opcodes that read and write variables and properties, compute, and build values, for
//! `src/run.zig`. `op` returns true when it moved the pc itself, as an op that calls a
//! proxy trap does.

const std = @import("std");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const number = @import("number.zig");
const run_mod = @import("run.zig");
const builtins = @import("builtins.zig");
const iter = @import("iter.zig");
const protocol = @import("protocol.zig");
const members = @import("members.zig");
const bigint = @import("bigint.zig");
const typed = @import("typed.zig");
const object = @import("object.zig");

const Op = bc.Op;
const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

fn slot(vm: *Vm, i: u16) *Value {
    const f = vm.frame();
    assert(f.base + i < vm.stack.len);
    return &vm.stack[f.base + i];
}

fn constant(vm: *Vm, k: u16) Value {
    const c = vm.heap.code(vm.frame().code);
    return vm.heap.raw(Value, c.consts)[k];
}

fn slotCount(vm: *Vm) u16 {
    return vm.heap.code(vm.frame().code).nslots;
}

pub fn newBox(vm: *Vm, v: Value) Error!Value {
    const b = try vm.newObject(0, .box);
    vm.objMut(b).value = v;
    return b;
}

/// Throws the TDZ error for slot `index`, where indices past the slots name captures.
pub fn uninitialized(vm: *Vm, index: u32) Error {
    const c = vm.heap.code(vm.frame().code);
    const names = vm.heap.raw(Value, c.names);
    assert(index < names.len);
    const n = names[index];
    assert(n.isString());
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    vm.heap.writeUtf8(n.payload(), &w) catch {};
    w.writeAll(" is not initialized") catch {};
    return vm.throwError(vm.realm.reference_error, w.buffered());
}

pub fn capBox(vm: *Vm, i: u16) callconv(heap_mod.hot) Value {
    const closure = vm.heap.obj(vm.frame().closure);
    assert(i < closure.c);
    return vm.heap.raw(Value, closure.b)[i];
}

/// `iter_next`, `iter_value`, or `iter_rest` on a user record. A call leaves the frame at this
/// instruction, which runs again when it returns.
fn userStep(vm: *Vm, end: u32, o: Op, target: u32) Error!bool {
    const pc = vm.frame().pc;
    if (o == .iter_rest) return protocol.rest(vm, end, pc);
    switch (try protocol.step(vm, end, pc, null)) {
        .called => return true,
        .value => |v| vm.land(end, v),
        .done => {
            if (o == .iter_value) {
                vm.land(end, .undefined);
                return false;
            }
            vm.frame().pc = target;
            return true;
        },
    }
    return false;
}

/// `iter_next`, `iter_value`, or `iter_rest` on a built-in source and its position.
fn builtinStep(vm: *Vm, end: u32, o: Op, target: u32) Error!bool {
    assert(!protocol.isUser(vm, vm.stack[end - 2]));
    var position = vm.stack[end - 1];
    switch (o) {
        .iter_next => {
            const v = try iter.next(vm, vm.stack[end - 2], &position) orelse {
                vm.frame().pc = target;
                return true;
            };
            vm.stack[end - 1] = position;
            vm.land(end, v);
        },
        .iter_value => {
            const v = try iter.next(vm, vm.stack[end - 2], &position) orelse .undefined;
            vm.stack[end - 1] = position;
            vm.land(end, v);
        },
        .iter_rest => {
            const list = try vm.newArray(0);
            try iter.appendRest(vm, list, vm.stack[end - 2], &vm.stack[end - 1]);
            vm.land(end, list);
        },
        else => unreachable,
    }
    return false;
}

pub fn op(vm: *Vm, end: u32, o: Op, u: u16, target: u32, next: u32) Error!bool {
    switch (o) {
        .iter_next, .iter_value, .iter_rest => if (protocol.isUser(vm, vm.stack[end - 2])) {
            return userStep(vm, end, o, target);
        } else return builtinStep(vm, end, o, target),
        .to_object => if (vm.stack[end - 1].isNullish()) {
            return vm.throwType("Cannot convert undefined or null to object", .{});
        },
        .eval_environment => vm.land(end, try vm.newObject(0, .plain)),
        .with_object => return callSlow(vm, "withObject", vm.stack[end - 1 .. end], end - 1, next),
        .with_has => return callSlow(vm, "withHas", vm.stack[end - 2 .. end], end - 2, next),
        .strict_set => {
            const base = vm.stack[end - 3];
            return callSlow(vm, "superSet", &.{ vm.stack[end - 2], base, vm.stack[end - 1], base }, end - 3, next);
        },
        .with_get, .with_set => {
            const strict = Value.boolean(vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0);
            const base = vm.stack[end - 2];
            const key = vm.stack[end - 1];
            if (o == .with_get) return callSlow(vm, "withGet", &.{ base, key, strict }, end - 2, next);
            return callSlow(vm, "withSet", &.{ vm.stack[end - 3], base, key, strict }, end - 3, next);
        },
        .get_box => {
            const v = vm.obj(slot(vm, u).*).value;
            if (v == .hole) return uninitialized(vm, u);
            vm.land(end, v);
        },
        .set_box => {
            const b = vm.objMut(slot(vm, u).*);
            if (b.value == .hole) return uninitialized(vm, u);
            b.value = vm.stack[end - 1];
            vm.sp = end - 1;
        },
        .init_box => {
            vm.objMut(slot(vm, u).*).value = vm.stack[end - 1];
            vm.sp = end - 1;
        },
        .get_cap => {
            const v = vm.obj(capBox(vm, u)).value;
            if (v == .hole) return uninitialized(vm, @as(u32, slotCount(vm)) + u);
            vm.land(end, v);
        },
        .set_cap => {
            const b = vm.objMut(capBox(vm, u));
            if (b.value == .hole) return uninitialized(vm, @as(u32, slotCount(vm)) + u);
            b.value = vm.stack[end - 1];
            vm.sp = end - 1;
        },
        .new_box => slot(vm, u).* = try newBox(vm, .hole),
        .copy_box => slot(vm, u).* = try newBox(vm, vm.obj(slot(vm, u).*).value),
        .box_slot => slot(vm, u).* = try newBox(vm, slot(vm, u).*),
        .hole_slot => slot(vm, u).* = .hole,
        .env_box => slot(vm, u).* = capBox(vm, u),
        .init_this => slot(vm, u).* = vm.frame().this,
        .init_new_target => slot(vm, u).* = vm.frame().new_target,
        .rest_args => vm.land(end, vm.frame().rest),
        .get_args => vm.land(end, vm.frame().args),
        .mapped_args => {
            const frame = vm.frame();
            const args = frame.args;
            const props = vm_mod.propsMut(vm, args.payload());
            const count = @min(props.len - 3, vm.heap.code(frame.code).nparams);
            for (props[0..count], 0..) |*p, i| {
                const binding = vm.stack[frame.base + i];
                if (!binding.isObject() or vm.obj(binding).class != .box or vm.obj(binding).proto != 0) continue;
                p.flags |= vm_mod.prop_mapped;
                p.value = binding;
            }
            try vm_mod.setOwn(vm, args, try vm.key("callee"), Value.object(frame.closure), vm_mod.prop_hidden);
            vm.land(end, args);
        },
        .get_global, .typeof_global => return getGlobal(vm, end, constant(vm, u), o == .typeof_global, next),
        .delete_global => {
            const k = constant(vm, u).payload();
            const g = vm.realm.global;
            const removable = lexical(vm, k) == null and if (vm_mod.findOwn(vm, g, k)) |i|
                vm_mod.props(vm, g)[i].flags & vm_mod.prop_nonconfig == 0
            else
                true;
            if (removable) vm_mod.deleteOwn(vm, g, k);
            vm.land(end, Value.boolean(removable));
        },
        .set_global => return setGlobal(vm, end, constant(vm, u), next),
        .strict_eval => {
            const f = vm.stack[end - 1];
            if (f.isObject() and vm.obj(f).class == .native and vm.obj(f).pad2 == vm.realm.active and
                vm.obj(f).a == builtins.nativeId("eval"))
            {
                const eval = try builtins.newNative(vm, builtins.nativeId("%strictEval"));
                vm.objMut(eval).value = try makeClosure(vm, constant(vm, u));
                vm.stack[end - 1] = eval;
            }
        },
        .has_global => {
            const k = constant(vm, u).payload();
            const proto = vm.heap.obj(vm.realm.global).proto;
            if (proto != 0 and vm.heap.obj(proto).class == .proxy and lexical(vm, k) == null and
                vm_mod.findOwn(vm, vm.realm.global, k) == null)
                return callSlow(vm, "resolveGlobal", &.{ Value.object(proto), constant(vm, u) }, end, next);
            const found = lexical(vm, k) != null or try builtins.hasProperty(vm, Value.object(vm.realm.global), k);
            vm.land(end, if (found) .true else constant(vm, u));
        },
        .resolved_write => {
            const ref = vm.stack[end - 2];
            if (ref.isString()) return missingGlobal(vm, ref);
            vm.stack[end - 2] = vm.stack[end - 1];
        },
        .check_var, .check_function, .check_lexical => try checkGlobal(vm, constant(vm, u).payload(), o),
        .declare_let, .declare_const => {
            if (vm.realm.lexical == 0) vm.realm.lexical = (try vm.newObject(0, .plain)).payload();
            const flags: u32 = if (o == .declare_const) vm_mod.prop_readonly else 0;
            try vm_mod.setOwn(vm, Value.object(vm.realm.lexical), constant(vm, u).payload(), .hole, flags);
        },
        .init_lexical => {
            const p = lexical(vm, constant(vm, u).payload()) orelse return vm.throwType("missing binding", .{});
            if (p.value != .hole) return vm.throwType("binding already initialized", .{});
            p.value = vm.stack[end - 1];
            vm.sp = end - 1;
        },
        .declare_global => try declareGlobal(vm, constant(vm, u).payload()),
        .define_global => try defineGlobal(vm, end, constant(vm, u).payload()),
        .throw_call_target => return vm.throwError(vm.realm.reference_error, "invalid assignment target"),
        .throw_const_assign => {
            var buf: [128]u8 = undefined;
            return vm.throwType("'{s}' is read-only", .{vm_mod.keyText(vm, constant(vm, u).payload(), &buf)});
        },
        .get_field, .get_method => return getField(vm, end, constant(vm, u).payload(), o == .get_method, next),
        .get_elem, .get_method_elem => return getElem(vm, end, o == .get_method_elem, next),
        .set_field => {
            const v = vm.stack[end - 1];
            const base = vm.stack[end - 2];
            const k = constant(vm, u).payload();
            if (try typedPutNeedsJs(vm, base, Value.string(k), v)) {
                return callSlow(vm, "typedPut", &.{ base, Value.string(k), v }, end - 2, next);
            }
            if (vm_mod.findSetter(vm, base, k)) |acc| {
                if (acc == .undefined) {
                    vm.land(end - 2, v);
                    return false;
                }
                if (vm_mod.isProxy(vm, acc)) return setThroughProxy(vm, acc, base, k, v, end - 2, next);
                return members.callSetter(vm, acc, base, v, end - 2, next);
            }
            try vm_mod.writeProp(vm, base, k, v, vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0);
            vm.land(end - 2, v);
        },
        .set_elem => {
            const v = vm.stack[end - 1];
            const base = vm.stack[end - 3];
            if (base.isNullish() and vm.stack[end - 2].isObject())
                return vm.throwType("cannot set property", .{});
            if (try typedPutNeedsJs(vm, base, vm.stack[end - 2], v)) {
                return callSlow(vm, "typedPut", &.{ base, vm.stack[end - 2], v }, end - 3, next);
            }
            // Append directly when no inherited setter can observe the next index.
            const key = vm.stack[end - 2];
            if (key.isNumber() and vm_mod.denseArray(vm, base)) {
                const a = vm.obj(base);
                if (a.lock == 0 and a.proto == vm.realm.array and
                    key.asNumber() == @as(f64, @floatFromInt(a.b)) and vm_mod.plainAppend(vm))
                {
                    try vm.arrayPush(base, v);
                    vm.land(end - 3, v);
                    return false;
                }
            }
            const fast = base.isObject() and key.isNumber() and presentElement(vm, base, key);
            if (!fast) {
                const k = try vm_mod.toKey(vm, vm.stack[end - 2]);
                if (vm_mod.findSetter(vm, base, k)) |acc| {
                    if (acc == .undefined) {
                        vm.land(end - 3, v);
                        return false;
                    }
                    if (vm_mod.isProxy(vm, acc)) return setThroughProxy(vm, acc, base, k, v, end - 3, next);
                    return members.callSetter(vm, acc, base, v, end - 3, next);
                }
            }
            try vm_mod.setElem(vm, base, vm.stack[end - 2], v);
            vm.land(end - 3, v);
        },
        .delete_field => return delete(vm, end, Value.string(constant(vm, u).payload()), 1, next),
        .delete_elem => return delete(vm, end, vm.stack[end - 1], 2, next),
        else => return values(vm, end, o, u, next),
    }
    return false;
}

fn lexical(vm: *Vm, k: u32) ?*heap_mod.Prop {
    const env = vm.realm.lexical;
    if (env == 0) return null;
    const i = vm_mod.findOwn(vm, env, k) orelse return null;
    return &vm_mod.propsMut(vm, env)[i];
}

/// GlobalDeclarationInstantiation validates the entire list before it mutates the realm.
fn checkGlobal(vm: *Vm, k: u32, op_code: Op) Error!void {
    const g = vm.realm.global;
    const own = vm_mod.findOwn(vm, g, k);
    const flags = if (own) |i| vm_mod.props(vm, g)[i].flags else 0;
    const restricted = flags & vm_mod.prop_nonconfig != 0;
    if (lexical(vm, k) != null or (op_code == .check_lexical and restricted)) {
        return vm.throwError(vm.realm.syntax_error, "invalid redefinition of global identifier");
    }
    if (op_code == .check_lexical) return;
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_accessor;
    if ((own == null and vm.heap.obj(g).lock & heap_mod.lock_closed != 0) or
        (op_code == .check_function and restricted and flags & fixed != 0))
    {
        return vm.throwType("cannot declare global binding", .{});
    }
}

/// Only indirect eval creates deletable global bindings.
fn globalFlags(vm: *Vm) u32 {
    return if (vm.heap.code(vm.frame().code).flags & vm_mod.code_eval != 0) 0 else vm_mod.prop_nonconfig;
}

/// A global read. An accessor runs its getter as `get_field` does, with the global as receiver.
fn getGlobal(vm: *Vm, end: u32, name: Value, is_typeof: bool, next: u32) Error!bool {
    if (lexical(vm, name.payload())) |p| {
        if (p.value == .hole) return vm.throwError(vm.realm.reference_error, "uninitialized binding");
        vm.land(end, p.value);
        return false;
    }
    const g = vm.realm.global;
    if (vm_mod.findOwn(vm, g, name.payload())) |i| {
        const p = vm_mod.props(vm, g)[i];
        const found: vm_mod.Found = if (p.flags & vm_mod.prop_accessor != 0)
            .{ .accessor = p.value }
        else
            .{ .value = p.value };
        return members.deliver(vm, found, Value.object(g), name.payload(), end, next);
    }
    const proto = vm.heap.obj(g).proto;
    if (proto != 0 and vm.heap.obj(proto).class == .proxy)
        return callSlow(vm, "readGlobal", &.{ Value.object(proto), name, Value.boolean(is_typeof) }, end, next);
    if (proto != 0 and try builtins.hasProperty(vm, Value.object(proto), name.payload())) {
        const found = try vm_mod.lookup(vm, Value.object(proto), name.payload());
        return members.deliver(vm, found, Value.object(g), name.payload(), end, next);
    }
    if (is_typeof) {
        vm.land(end, .undefined);
        return false;
    }
    return missingGlobal(vm, name);
}

fn missingGlobal(vm: *Vm, name: Value) Error {
    var buf: [128]u8 = undefined;
    var msg: [192]u8 = undefined;
    const text = std.fmt.bufPrint(&msg, "{s} is not defined", .{vm_mod.keyText(vm, name.payload(), &buf)}) catch "not defined";
    return vm.throwError(vm.realm.reference_error, text);
}

/// A global write. A setter runs as `set_field` runs one, and its result is discarded, since
/// `set_global` pops the value.
fn setGlobal(vm: *Vm, end: u32, name: Value, next: u32) Error!bool {
    if (lexical(vm, name.payload())) |p| {
        if (p.value == .hole) return vm.throwError(vm.realm.reference_error, "uninitialized binding");
        if (p.flags & vm_mod.prop_readonly != 0) return vm.throwType("assignment to constant", .{});
        p.value = vm.stack[end - 1];
        vm.sp = end - 1;
        return false;
    }
    const g = vm.realm.global;
    const found = vm_mod.findOwn(vm, g, name.payload());
    if (found) |i| {
        const p = vm_mod.props(vm, g)[i];
        if (p.flags & vm_mod.prop_accessor != 0) {
            const setter = vm.obj(p.value).a;
            if (setter == 0) return vm.throwType("no setter for property", .{});
            const v = vm.stack[end - 1];
            const f = Value.object(setter);
            try run_mod.invoke(vm, f, Value.object(g), &.{v}, end - 1, next, vm_mod.flag_discard);
            return true;
        }
    }
    const strict = vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0;
    if (found == null) {
        if (vm_mod.findSetter(vm, Value.object(g), name.payload())) |acc| {
            if (vm_mod.isProxy(vm, acc)) {
                const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("writeGlobal"));
                const args = [_]Value{ acc, name, vm.stack[end - 1], Value.boolean(strict) };
                try run_mod.invoke(vm, f, .undefined, &args, end - 1, next, vm_mod.flag_discard);
                return true;
            }
            if (acc.isObject() and vm.obj(acc).a != 0) {
                const setter = Value.object(vm.obj(acc).a);
                try run_mod.invoke(vm, setter, Value.object(g), &.{vm.stack[end - 1]}, end - 1, next, vm_mod.flag_discard);
                return true;
            }
        }
        if (strict and !try builtins.hasProperty(vm, Value.object(g), name.payload())) return missingGlobal(vm, name);
    }
    try vm_mod.writeProp(vm, Value.object(g), name.payload(), vm.stack[end - 1], strict);
    vm.sp = end - 1;
    return false;
}

/// CreateGlobalVarBinding (ECMA-262 9.1.1.4.17): an absent global becomes a
/// new `undefined` property, and a present one keeps its value.
fn declareGlobal(vm: *Vm, k: u32) Error!void {
    const g = Value.object(vm.realm.global);
    assert(g.isObject());
    if (vm_mod.findOwn(vm, g.payload(), k) != null) return;
    try vm_mod.setOwn(vm, g, k, .undefined, globalFlags(vm));
    assert(vm_mod.findOwn(vm, g.payload(), k) != null);
}

/// CreateGlobalFunctionBinding preserves the attributes of a non-configurable property.
/// No user code runs between the declaration checks and the hoisted initializers.
fn defineGlobal(vm: *Vm, end: u32, k: u32) Error!void {
    const g = Value.object(vm.realm.global);
    assert(g.isObject());
    if (vm_mod.findOwn(vm, g.payload(), k)) |i| {
        const p = &vm_mod.propsMut(vm, g.payload())[i];
        if (p.flags & vm_mod.prop_nonconfig != 0) {
            p.value = vm.stack[end - 1];
            vm.sp = end - 1;
            return;
        }
    }
    try vm_mod.setOwn(vm, g, k, vm.stack[end - 1], globalFlags(vm));
    vm.sp = end - 1;
    assert(vm_mod.findOwn(vm, g.payload(), k) != null);
}

/// Reads `obj[k]`. For a method, keeps `obj` under the function.
fn getField(vm: *Vm, end: u32, k: u32, method: bool, next: u32) Error!bool {
    const base = vm.stack[end - 1];
    const found = try vm_mod.lookup(vm, base, k);
    return members.deliver(vm, found, base, k, if (method) end else end - 1, next);
}

fn getElem(vm: *Vm, end: u32, method: bool, next: u32) Error!bool {
    const base = vm.stack[end - 2];
    const k = vm.stack[end - 1];
    if (base.isNullish() and k.isObject()) return vm.throwType("cannot read property", .{});
    const ret_sp = if (method) end - 1 else end - 2;
    const indexed = k.isNumber() and (base.isString() or base.isObject() and
        (presentElement(vm, base, k) or vm.obj(base).class == .typed));
    if (!indexed) {
        const key = try vm_mod.toKey(vm, k);
        const found = try vm_mod.lookup(vm, base, key);
        return members.deliver(vm, found, base, key, ret_sp, next);
    }
    const v = try vm_mod.getElem(vm, base, k);
    vm.land(ret_sp, v);
    return false;
}

/// Whether number `k` names an element that array `base` holds in its buffer, which reads and
/// writes without the prototype chain. A hole or an attributed element takes the full lookup.
fn presentElement(vm: *Vm, base: Value, k: Value) bool {
    assert(k.isNumber());
    const o = vm.obj(base);
    if (o.class != .array) return false;
    const x = k.asNumber();
    if (!(x >= 0 and x < @as(f64, @floatFromInt(o.buffered())) and x == @trunc(x))) return false;
    return vm.heap.raw(Value, o.a)[@intFromFloat(x)] != .hole;
}

/// Whether `base[k] = v` stores an element of a typed array from a value whose conversion runs
/// JavaScript, which `builtins.js`'s `typedPut` converts first.
fn typedPutNeedsJs(vm: *Vm, base: Value, k: Value, v: Value) Error!bool {
    if (!v.isObject() or !typed.isTyped(vm, base)) return false;
    if (!k.isNumber() and (k.isSymbol() or typed.numericKey(vm, try vm_mod.toKey(vm, k)) == null)) return false;
    return vm_mod.needsJs(vm, v);
}

/// `base[k] = v` when a proxy on `base`'s chain decides it: its `set` trap runs with `base` as
/// the receiver, and the value lands at `ret_sp`.
fn setThroughProxy(vm: *Vm, p: Value, base: Value, k: u32, v: Value, ret_sp: u32, next: u32) Error!bool {
    assert(vm_mod.isProxy(vm, p));
    const strict = vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0;
    return callSlow(vm, if (strict) "proxySet" else "sloppySet", &.{ p, vm_mod.keyValue(vm, k), v, base }, ret_sp, next);
}

fn refusedDelete(vm: *Vm, result: u32) Error!bool {
    if (vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0)
        return vm.throwType("could not delete property", .{});
    vm.land(result, .false);
    return false;
}

/// `delete`: `n` is 1 for a field (key from a constant) and 2 for an element.
fn delete(vm: *Vm, end: u32, k: Value, n: u32, next: u32) Error!bool {
    const base = vm.stack[end - n];
    if (base.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const key = try vm_mod.toKey(vm, k);
    if (vm_mod.isProxy(vm, base)) {
        const strict = Value.boolean(vm.heap.code(vm.frame().code).flags & vm_mod.code_sloppy == 0);
        return callSlow(vm, "proxyDelete", &.{ base, vm_mod.keyValue(vm, key), strict }, end - n, next);
    }
    if (base.isString() and (vm.heap.strIs(key, "length") or
        (vm_mod.arrayIndex(vm, key) orelse std.math.maxInt(u32)) < vm.heap.strLen(base.payload())))
        return refusedDelete(vm, end - n);
    if (base.isObject()) {
        const o = vm.obj(base);
        // An element of a typed array is not configurable away, and another numeric key names
        // nothing to delete.
        if (o.class == .typed) if (typed.numericKey(vm, key)) |x| {
            if (typed.validIndex(vm, base, x) != null) return refusedDelete(vm, end - n);
            vm.land(end - n, .true);
            return false;
        };
        // A property the table lacks, such as an array's `length` or a boxed string's index,
        // can be as fixed as one it holds (`object.own`).
        if (try object.own(vm, base, key)) |p| {
            const fixed = p.flags & vm_mod.prop_nonconfig != 0;
            if (fixed) return refusedDelete(vm, end - n);
        }
        if (o.class == .array) {
            if (vm_mod.arrayIndex(vm, key)) |i| {
                const elems = vm.heap.rawMut(Value, vm.obj(base).a);
                if (i < o.buffered() and elems[i] != .hole) {
                    elems[i] = .hole;
                    vm.objMut(base).bits |= heap_mod.holey;
                }
            }
        }
        // A function's virtual `name` and `length` are configurable, and an own `name` that a
        // computed key defined hides the virtual one, which stays deleted with it.
        if (o.class == .closure or o.class == .native) vm.objMut(base).bits |= vm_mod.metaBit(vm, key);
        vm_mod.deleteOwn(vm, base.payload(), key);
    }
    vm.land(end - n, .true);
    return false;
}

fn values(vm: *Vm, end: u32, o: Op, u: u16, next: u32) Error!bool {
    switch (o) {
        .neg, .plus, .inc, .dec, .to_numeric => {
            if (try vm_mod.needsJs(vm, vm.stack[end - 1])) {
                const name = Value.string(try vm.key(@tagName(o)));
                return callSlow(vm, "unary", &.{ name, vm.stack[end - 1] }, end - 1, next);
            }
            const v = unbox(vm, vm.stack[end - 1]);
            if (v.isBigInt()) {
                vm.stack[end - 1] = switch (o) {
                    .neg => try bigint.negate(vm, v),
                    .inc => try bigint.step(vm, v, 1),
                    .dec => try bigint.step(vm, v, -1),
                    .plus => return vm.throwType("bigint argument with unary +", .{}),
                    else => v,
                };
                return false;
            }
            const x = try vm_mod.toNumber(vm, vm.stack[end - 1]);
            vm.stack[end - 1] = Value.number(switch (o) {
                .neg => -x,
                .inc => x + 1,
                .dec => x - 1,
                else => x,
            });
        },
        .not => vm.stack[end - 1] = Value.boolean(!vm_mod.toBool(vm, vm.stack[end - 1])),
        .bnot => {
            if (try vm_mod.needsJs(vm, vm.stack[end - 1])) {
                const name = Value.string(try vm.key("bnot"));
                return callSlow(vm, "unary", &.{ name, vm.stack[end - 1] }, end - 1, next);
            }
            const v = unbox(vm, vm.stack[end - 1]);
            if (v.isBigInt()) {
                vm.stack[end - 1] = try bigint.bitNot(vm, v);
                return false;
            }
            const x = try vm_mod.toNumber(vm, vm.stack[end - 1]);
            vm.stack[end - 1] = Value.number(@floatFromInt(~number.toInt32(x)));
        },
        .to_property_key => {
            const v = vm.stack[end - 1];
            if (v.isObject()) return callSlow(vm, "propertyKey", &.{v}, end - 1, next);
            if (!v.isString() and !v.isSymbol()) vm.stack[end - 1] = vm_mod.keyValue(vm, try vm_mod.toKey(vm, v));
        },
        .typeof => {
            const s = try vm.key(vm_mod.typeOf(vm, vm.stack[end - 1]));
            vm.stack[end - 1] = Value.string(s);
        },
        .to_string => {
            const v = vm.stack[end - 1];
            if (try vm_mod.needsJs(vm, v)) return callSlow(vm, "str", &.{v}, end - 1, next);
            if (!v.isString()) vm.stack[end - 1] = Value.string(try vm_mod.toStr(vm, v));
        },
        .add => {
            const a = vm.stack[end - 2];
            const b = vm.stack[end - 1];
            if (try vm_mod.needsJs(vm, a) or try vm_mod.needsJs(vm, b)) {
                return callSlow(vm, "add", &.{ a, b }, end - 2, next);
            }
            try add(vm, end);
        },
        .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .sar, .shr, .eq, .ne, .lt, .gt, .le, .ge => {
            const a = vm.stack[end - 2];
            const b = vm.stack[end - 1];
            if (try vm_mod.needsJs(vm, a) or try vm_mod.needsJs(vm, b)) {
                const name = Value.string(try vm.key(@tagName(o)));
                return callSlow(vm, "binary", &.{ name, a, b }, end - 2, next);
            }
            switch (o) {
                .eq, .ne, .lt, .gt, .le, .ge => try compare(vm, end, o),
                else => try arith(vm, end, o),
            }
        },
        .seq, .sne => try compare(vm, end, o),
        .in => return inOp(vm, end, next),
        .instanceof => return instanceOf(vm, end, next),
        else => return build(vm, end, o, u, next),
    }
    return false;
}

fn add(vm: *Vm, end: u32) Error!void {
    const a = vm.stack[end - 2];
    const b = vm.stack[end - 1];
    if (a.isNumber() and b.isNumber()) {
        return vm.land(end - 2, Value.number(a.asNumber() + b.asNumber()));
    }
    if (try concatInt(vm, end, a, b)) return;
    const pa = try primitive(vm, a);
    const pb = try primitive(vm, b);
    if (pa.isString() or pb.isString()) {
        const sa = try vm_mod.toStr(vm, pa);
        const sb = try vm_mod.toStr(vm, pb);
        // The engine caps a string at 2^30 - 1 code units.
        if (@as(u64, vm.heap.strLen(sa)) + vm.heap.strLen(sb) > (1 << 30) - 1) {
            return vm.throwError(vm.realm.internal_error, "string too long");
        }
        const s = try vm.heap.concat(sa, sb);
        return vm.land(end - 2, Value.string(s));
    }
    if (pa.isBigInt() or pb.isBigInt()) {
        const r = try bigArith(vm, .add, pa, pb);
        return vm.land(end - 2, r);
    }
    const x = try vm_mod.toNumber(vm, pa) + try vm_mod.toNumber(vm, pb);
    vm.land(end - 2, Value.number(x));
}

/// `s + x` or `x + s` for a narrow string `s` and an integer `x` of at most 2^53, written into
/// one cell, where `toStr` would first make a string of `x`'s digits. Returns false for any
/// other operands, which `add` converts as before.
fn concatInt(vm: *Vm, end: u32, a: Value, b: Value) Error!bool {
    const num_first = a.isNumber();
    const s = if (num_first) b else a;
    const n = if (num_first) a else b;
    if (!s.isString() or !n.isNumber()) return false;
    const x = n.asNumber();
    if (!(@abs(x) <= 9007199254740992.0) or x != @trunc(x)) return false;
    const k = s.payload();
    if (vm.heap.strWide(k)) return false;
    const len = vm.heap.strLen(k);
    if (len > (1 << 30) - 32) return false;
    var buf: [24]u8 = undefined;
    // An integer of at most 2^53 prints as its decimal digits, as Number::toString does.
    const digits = std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @intFromFloat(x))}) catch unreachable;
    assert(digits.len <= 17);
    const at = try vm.heap.newString(len + @as(u32, @intCast(digits.len)), false);
    const out = vm.heap.narrowMut(at);
    const str = vm.heap.narrow(k);
    if (num_first) {
        @memcpy(out[0..digits.len], digits);
        @memcpy(out[digits.len..], str);
    } else {
        @memcpy(out[0..len], str);
        @memcpy(out[len..], digits);
    }
    vm.land(end - 2, Value.string(at));
    return true;
}

/// The primitive inside a boxed primitive, or `v`.
fn unbox(vm: *Vm, v: Value) Value {
    if (v.isObject() and vm.obj(v).class == .box) return vm.obj(v).value;
    return v;
}

/// An operator with a BigInt operand: both must be BigInts (ECMA-262 13.15.3
/// ApplyStringOrNumericBinaryOperator), and a BigInt meets a number only to throw.
fn bigArith(vm: *Vm, o: Op, a: Value, b: Value) Error!Value {
    if (!a.isBigInt() or !b.isBigInt()) {
        // A symbol throws its own error, as ToNumeric reaches it first.
        if (a.isSymbol() or b.isSymbol()) return vm.throwType("cannot convert symbol to number", .{});
        return vm.throwType("cannot convert BigInt to number", .{});
    }
    return bigint.binary(vm, o, a, b);
}

/// ToPrimitive for `+`: a boxed primitive becomes its primitive, a Date or any other object
/// its string, and others stay.
fn primitive(vm: *Vm, v: Value) Error!Value {
    if (!v.isObject()) return v;
    if (vm.obj(v).class == .box) return vm.obj(v).value;
    return Value.string(try vm_mod.toStr(vm, v));
}

fn arith(vm: *Vm, end: u32, o: Op) Error!void {
    const ua = unbox(vm, vm.stack[end - 2]);
    const ub = unbox(vm, vm.stack[end - 1]);
    if (ua.isBigInt() or ub.isBigInt()) {
        const r = try bigArith(vm, o, ua, ub);
        return vm.land(end - 2, r);
    }
    const x = try vm_mod.toNumber(vm, vm.stack[end - 2]);
    const y = try vm_mod.toNumber(vm, vm.stack[end - 1]);
    const r = if (o == .pow) pow(x, y) else numeric(o, x, y);
    vm.land(end - 2, Value.number(r));
}

/// Number operator `o` on numbers, other than `**`, which the dispatch loop also runs without
/// leaving it.
pub fn numeric(o: Op, x: f64, y: f64) f64 {
    return switch (o) {
        .sub => x - y,
        .mul => x * y,
        .div => x / y,
        .mod => rem(x, y),
        .band => @floatFromInt(number.toInt32(x) & number.toInt32(y)),
        .bor => @floatFromInt(number.toInt32(x) | number.toInt32(y)),
        .bxor => @floatFromInt(number.toInt32(x) ^ number.toInt32(y)),
        .shl => @floatFromInt(number.toInt32(x) << @intCast(number.toUint32(y) & 31)),
        .sar => @floatFromInt(number.toInt32(x) >> @intCast(number.toUint32(y) & 31)),
        .shr => @floatFromInt(number.toUint32(x) >> @intCast(number.toUint32(y) & 31)),
        else => unreachable,
    };
}

/// The `%` of two numbers (ECMA-262 6.1.6.1.6 Number::remainder).
fn rem(x: f64, y: f64) f64 {
    const cpu = @import("builtin").cpu;
    if (comptime cpu.arch == .aarch64 or (cpu.arch == .x86_64 and cpu.has(.x86, .fma))) {
        // The division may round across an integer. With one rounding of the residual, a
        // quotient too large leaves a negative result, one too small at least the divisor.
        // The true remainder is representable exactly, even for subnormal operands.
        const a = @abs(x);
        const b = @abs(y);
        const r = @mulAdd(f64, -@trunc(a / b), b, a);
        if (r >= 0 and r < b) return std.math.copysign(r, x);
    }
    const safe = 9007199254740992.0;
    // Integers up to 2^53 take the exact integer remainder, which `fmod` reaches bit by bit.
    // The result keeps the dividend's sign, so a zero from a negative dividend is -0.
    if (@abs(x) <= safe and @abs(y) <= safe and y != 0 and @trunc(x) == x and @trunc(y) == y) {
        const r = @rem(@as(i64, @intFromFloat(x)), @as(i64, @intFromFloat(y)));
        if (r == 0 and std.math.signbit(x)) return -0.0;
        return @floatFromInt(r);
    }
    if (y == 0 or std.math.isInf(x) or std.math.isNan(x) or std.math.isNan(y)) {
        return std.math.nan(f64);
    }
    if (std.math.isInf(y)) return x;
    return @rem(x, y);
}

pub fn pow(x: f64, y: f64) f64 {
    if (std.math.isNan(y)) return std.math.nan(f64);
    if (@abs(x) == 1 and std.math.isInf(y)) return std.math.nan(f64);
    return @import("libm.zig").pow(x, y);
}

fn compare(vm: *Vm, end: u32, o: Op) Error!void {
    const a = vm.stack[end - 2];
    const b = vm.stack[end - 1];
    const r: bool = switch (o) {
        .seq => vm_mod.strictEquals(vm, a, b),
        .sne => !vm_mod.strictEquals(vm, a, b),
        .eq => try vm_mod.looseEquals(vm, a, b),
        .ne => !try vm_mod.looseEquals(vm, a, b),
        else => try relational(vm, o, a, b),
    };
    vm.land(end - 2, Value.boolean(r));
}

fn relational(vm: *Vm, o: Op, a: Value, b: Value) Error!bool {
    const pa = try primitive(vm, a);
    const pb = try primitive(vm, b);
    if (pa.isString() and pb.isString()) {
        const order = vm.heap.strOrder(pa.payload(), pb.payload());
        return switch (o) {
            .lt => order == .lt,
            .gt => order == .gt,
            .le => order != .gt,
            .ge => order != .lt,
            else => unreachable,
        };
    }
    if (pa.isBigInt() or pb.isBigInt()) return bigRelational(vm, o, pa, pb);
    const x = try vm_mod.toNumber(vm, pa);
    const y = try vm_mod.toNumber(vm, pb);
    return switch (o) {
        .lt => x < y,
        .gt => x > y,
        .le => x <= y,
        .ge => x >= y,
        else => unreachable,
    };
}

/// IsLessThan with a BigInt operand: a string converts with StringToBigInt, where text that
/// is no integer compares as undefined, and anything else by its number value, exactly.
fn bigRelational(vm: *Vm, o: Op, a: Value, b: Value) Error!bool {
    const ord: ?std.math.Order = blk: {
        if (a.isBigInt() and b.isBigInt()) break :blk bigint.order(vm, a, b);
        const big = if (a.isBigInt()) a else b;
        const other = if (a.isBigInt()) b else a;
        const r: ?std.math.Order = if (other.isString()) inner: {
            const units = try vm_mod.stringUnits(vm, other.payload());
            const parsed = try bigint.parse(vm, units) orelse break :inner null;
            break :inner bigint.order(vm, big, parsed);
        } else bigint.orderNumber(vm, big, try vm_mod.toNumber(vm, other));
        const flipped = if (r) |x| x.invert() else null;
        break :blk if (a.isBigInt()) r else flipped;
    };
    const r = ord orelse return false;
    return switch (o) {
        .lt => r == .lt,
        .gt => r == .gt,
        .le => r != .gt,
        .ge => r != .lt,
        else => unreachable,
    };
}

fn inOp(vm: *Vm, end: u32, next: u32) Error!bool {
    const base = vm.stack[end - 1];
    if (!base.isObject()) return vm.throwType("invalid 'in' operand", .{});
    // An index below an array's length that holds a value is an own element, so the answer
    // needs no key string. A hole or an index past the end may be on the prototype chain.
    const ki = vm.stack[end - 2];
    if (ki.isNumber() and vm.obj(base).class == .array) {
        const o = vm.obj(base);
        const x = ki.asNumber();
        if (x >= 0 and x < @as(f64, @floatFromInt(o.buffered())) and x == @trunc(x)) {
            const i: u32 = @intFromFloat(x);
            assert(i < o.b);
            if (vm.elements(base)[i] != .hole) {
                vm.land(end - 2, .true);
                return false;
            }
        }
    }
    const k = try vm_mod.toKey(vm, ki);
    if (vm_mod.chainProxy(vm, base) != null) {
        return callSlow(vm, "proxyHas", &.{ vm_mod.keyValue(vm, k), base }, end - 2, next);
    }
    const found = try builtins.hasProperty(vm, base, k);
    vm.land(end - 2, Value.boolean(found));
    return false;
}

/// `v instanceof ctor`: the prototype walk when `ctor` is a plain function that inherits
/// `Function.prototype[Symbol.hasInstance]`, and `builtins.js`'s `instanceOf` otherwise, which
/// runs a custom `Symbol.hasInstance`, a bound function's target, and a proxy's traps.
fn instanceOf(vm: *Vm, end: u32, next: u32) Error!bool {
    const v = vm.stack[end - 2];
    const ctor = vm.stack[end - 1];
    if (try instanceNeedsJs(vm, v, ctor)) return callSlow(vm, "instanceOf", &.{ v, ctor }, end - 2, next);
    const proto = try vm_mod.getProp(vm, ctor, try vm.key("prototype"));
    if (v.isObject() and !proto.isObject()) {
        return vm.throwType("operand 'prototype' property is not an object", .{});
    }
    const r = v.isObject() and vm_mod.protoChainHas(vm, v, proto.payload());
    vm.land(end - 2, Value.boolean(r));
    return false;
}

fn instanceNeedsJs(vm: *Vm, v: Value, ctor: Value) Error!bool {
    if (!vm_mod.isCallable(vm, ctor)) return true;
    const o = vm.obj(ctor);
    if (o.class == .proxy) return true;
    if (o.class == .native and builtins.special(o.a) == .bound) return true;
    if (vm_mod.chainProxy(vm, v) != null) return true;
    const found = try vm_mod.lookup(vm, ctor, vm.realm.sym_has_instance);
    const h = switch (found) {
        .value => |h| h,
        .accessor, .proxy => return true,
    };
    const default = builtins.nativeId("Function.prototype.@@hasInstance");
    const plain = h.isObject() and vm.obj(h).class == .native and vm.obj(h).a == default;
    if (!plain) return true;
    return switch (try vm_mod.lookup(vm, ctor, try vm.key("prototype"))) {
        .value => false,
        .accessor, .proxy => true,
    };
}

/// Calls slow path `name` of `builtins.js` with `args`, its result landing at `ret_sp`.
pub fn callSlow(vm: *Vm, name: []const u8, args: []const Value, ret_sp: u32, next: u32) Error!bool {
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key(name));
    assert(vm_mod.isCallable(vm, f));
    try run_mod.invoke(vm, f, .undefined, args, ret_sp, next, 0);
    return true;
}

/// The caller keeps each item live until the array and its backing storage both fit.
pub fn literalArray(vm: *Vm, items: []const Value) Error!Value {
    const a = try vm.newArray(@intCast(items.len));
    @memcpy(vm.elementsMut(a), items);
    if (std.mem.indexOfScalar(Value, items, .hole) != null) vm.objMut(a).bits |= heap_mod.holey;
    return a;
}

fn build(vm: *Vm, end: u32, o: Op, u: u16, next: u32) Error!bool {
    switch (o) {
        .make_array => {
            const a = try literalArray(vm, vm.stack[end - u .. end]);
            vm.land(end - u, a);
        },
        .array_append => {
            if (vm.stack[end - 1] == .hole) vm.objMut(vm.stack[end - 2]).bits |= heap_mod.holey;
            try vm.arrayPush(vm.stack[end - 2], vm.stack[end - 1]);
            vm.sp = end - 1;
        },
        .array_spread => {
            if (try iter.needsProtocol(vm, vm.stack[end - 1])) {
                return callSlow(vm, "spread", &.{ vm.stack[end - 2], vm.stack[end - 1] }, end - 2, next);
            }
            try iter.appendAll(vm, vm.stack[end - 2], vm.stack[end - 1]);
            vm.sp = end - 1;
        },
        .make_object => vm.land(end, try vm.newPlainObject(vm.realm.object, @min(u, heap_mod.max_inline))),
        .define_field, .init_field, .define_method => {
            const k = constant(vm, u).payload();
            try vm_mod.setOwn(vm, vm.stack[end - 2], k, vm.stack[end - 1], 0);
            vm.sp = end - 1;
        },
        .define_elem => {
            const k = try vm_mod.toKey(vm, vm.stack[end - 2]);
            try vm_mod.setOwn(vm, vm.stack[end - 3], k, vm.stack[end - 1], 0);
            vm.sp = end - 2;
        },
        .copy_props => {
            const src = vm.stack[end - 1];
            if (src.isObject() and vm.obj(src).bits & heap_mod.has_accessor != 0) {
                return callSlow(vm, "copyProps", &.{ vm.stack[end - 2], src }, end - 2, next);
            }
            try builtins.assign(vm, vm.stack[end - 2], src, &.{}, false);
            vm.sp = end - 1;
        },
        .async_iter => switch (u) {
            0 => return callSlow(vm, "asyncIter", &.{vm.stack[end - 1]}, end - 1, next),
            1 => return callSlow(vm, "asyncNext", &.{vm.stack[end - 1]}, end - 1, next),
            2 => return callSlow(vm, "asyncReturn", &.{vm.stack[end - 1]}, end - 1, next),
            3 => if (!vm.stack[end - 1].isObject()) return vm.throwType("iterator must return an object", .{}),
            5 => return callSlow(vm, "awaitMark", &.{vm.stack[end - 1]}, end - 1, next),
            6 => return callSlow(vm, "delegateMark", &.{vm.stack[end - 1]}, end - 1, next),
            else => if (!vm.stack[end - 1].isObject()) return vm.throwType("not an object", .{}),
        },
        .decorate => {
            const names = [_][]const u8{ "decStart", "decApply", "decInits", "decExtras" };
            if (u >= names.len) return vm.throwType("invalid decorator step", .{});
            return callSlow(vm, names[u], &.{vm.stack[end - 1]}, end - 1, next);
        },
        .import_call, .import_defer, .import_source => return @import("module_natives.zig").importCall(vm, end, next, o),
        .using_new => vm.land(end, try vm.newArray(0)),
        .using_add => {
            const args = [_]Value{ vm.stack[end - 2], vm.stack[end - 1], Value.boolean(u == 1) };
            return callSlow(vm, "usingAdd", &args, end - 2, next);
        },
        .using_dispose => {
            const name = if (u == 1) "usingDisposeAsync" else "usingDispose";
            return callSlow(vm, name, &.{ vm.stack[end - 3], vm.stack[end - 2], vm.stack[end - 1] }, end - 3, next);
        },
        .make_template => return callSlow(vm, "template", &.{ vm.stack[end - 2], vm.stack[end - 1] }, end - 2, next),
        .set_proto => {
            const v = vm.stack[end - 1];
            const obj = vm.stack[end - 2];
            if (v.isObject()) vm.objMut(obj).proto = v.payload();
            if (v == .null) vm.objMut(obj).proto = 0;
            vm.sp = end - 1;
        },
        .object_rest => return objectRest(vm, end, u & 0xff, u >> 8, next),
        .make_closure => vm.land(end, try makeClosure(vm, constant(vm, u))),
        .make_regexp => vm.land(end, try builtins.newRegExp(vm, constant(vm, u), constant(vm, u + 1), constant(vm, u + 2))),
        .get_iter => return iter.start(vm, end, next),
        .iter_open => if (protocol.isUser(vm, vm.stack[end - 2])) {
            return protocol.settleOpening(vm, end, vm.stack[end - 2]);
        },
        .get_iter_all => return iter.startProtocol(vm, end, next),
        .delegate => return protocol.delegate(vm, end, vm.frame().pc),
        .iter_close => if (protocol.isUser(vm, vm.stack[end - 2])) {
            return protocol.close(vm, end, vm.frame().pc);
        } else {
            vm.sp = end - 2;
        },
        .for_in => return iter.forIn(vm, end, next),
        else => return vm.throwType("unsupported operation", .{}),
    }
    return false;
}

/// `object_rest`: a copy of the source object without the `m` constant keys above it and the
/// `n` computed keys under the object the pattern destructures (`objectPattern`).
fn objectRest(vm: *Vm, end: u32, m: u32, n: u32, next: u32) Error!bool {
    assert(end >= m + n + 2);
    const at = end - m - 1;
    const list = try vm.newArray(m + n);
    @memcpy(vm.elementsMut(list)[0..m], vm.stack[at + 1 .. end]);
    @memcpy(vm.elementsMut(list)[m..], vm.stack[at - 1 - n .. at - 1]);
    var i: u32 = 0;
    while (i < m + n) : (i += 1) {
        const k = try vm_mod.toKey(vm, vm.elements(list)[i]);
        vm.elementsMut(list)[i] = vm_mod.keyValue(vm, k);
    }
    const src = vm.stack[at];
    if (src.isObject() and vm.obj(src).bits & heap_mod.has_accessor != 0) {
        return callSlow(vm, "objectRest", &.{ src, list }, at, next);
    }
    const rest = try vm.newObject(vm.realm.object, .plain);
    try builtins.assign(vm, rest, vm.stack[at], vm.elements(list), false);
    vm.land(at, rest);
    assert(vm.sp == at + 1);
    return false;
}

/// The prototype of a closure of code with `flags`: the realm's function, async function,
/// generator function, or async generator function prototype.
pub fn closureProto(vm: *Vm, flags: u16) u32 {
    if (flags & vm_mod.code_async_gen != 0) return vm.realm.async_generator_function;
    if (flags & vm_mod.code_generator != 0) return vm.realm.generator_function;
    if (flags & vm_mod.code_async != 0) return vm.realm.async_function;
    return vm.realm.function;
}

pub fn makeClosure(vm: *Vm, code_value: Value) Error!Value {
    const code_at = code_value.payload();
    const n: u32 = vm.heap.code(code_at).ncaps;
    const caps = try vm.heap.rawCell(.values, n * 8);
    const fn_value = try vm.newObject(closureProto(vm, vm.heap.code(code_at).flags), .closure);
    const descs = vm.heap.raw(u32, vm.heap.code(code_at).caps);
    const out = vm.heap.rawMut(Value, caps);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const d = descs[i];
        out[i] = if (d == std.math.maxInt(u32)) .undefined else if (d & 1 != 0) capBox(vm, @intCast(d >> 1)) else slot(vm, @intCast(d >> 1)).*;
        if (out[i] != .undefined) assert(out[i].isObject());
    }
    const o = vm.objMut(fn_value);
    o.a = code_at;
    o.b = caps;
    o.c = n;
    const code_flags = vm.heap.code(code_at).flags;
    if (code_flags & vm_mod.code_lexical_super != 0) {
        const frame = vm.frame();
        assert(frame.closure != 0);
        assert(frame.code != 0);
        const owner = vm.heap.obj(frame.closure);
        const flags = vm.heap.code(frame.code).flags;
        // Arrows inherit the home object, and may outlive the constructor that binds this.
        o.value = owner.value;
        if (code_flags & vm_mod.code_shared_this == 0) return fn_value;
        if (flags & vm_mod.code_arrow != 0) o.d = owner.d;
        if (flags & vm_mod.code_derived != 0) {
            const context = try literalArray(vm, &.{
                Value.object(frame.closure), frame.new_target, frame.this,
            });
            o.d = context.payload();
        }
    }
    return fn_value;
}
