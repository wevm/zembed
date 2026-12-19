//! The iteration protocol for user iterables: an object whose `Symbol.iterator` method returns
//! an iterator with `next`, and optionally `return`. Natives never call JavaScript, so each
//! call runs in a frame, and the instruction that asked for it runs again once it returns.
//!
//! `get_iter` replaces the iterable with a record, an `.iter` object in a user state, and keeps
//! the stack shape `[record, slot]` that the built-in iterables use. A call's result lands in
//! `slot`, and the record's state says which call it answers. The record keeps the iterable or
//! iterator in `value`, the method to call next in `a`, and a rest list in `d`.
//!
//! `get_iter` also pushes a handler of kind `iter`, so a `return` or an exception that leaves
//! the loop or pattern closes the iterator, as ECMA-262 IteratorClose requires.
//! Getters and proxy traps run in frames. The record keeps the result live across a read.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const run_mod = @import("run.zig");
const generator = @import("generator.zig");
const builtins = @import("builtins.zig");
const members = @import("members.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

/// The lowest user state. Built-in iterators keep their modes, 0 to 2, in the same field.
const user_min: u32 = 4;
/// The `Symbol.iterator` method's result, the iterator, is in the slot.
const user_opening: u32 = 4;
/// The iterator is in `value`, its `next` method in `a`, or 0 when it has none.
const user_ready: u32 = 5;
/// The result of `next` is in the slot.
const user_stepping: u32 = 6;
const user_done: u32 = 7;
/// The result of `return` is in the slot.
const user_closing: u32 = 8;
/// A JavaScript getter of the result's `done` or `value` ran, and its value is in the slot. The
/// record's `b` holds the result object, flagged `b_cell`.
const user_getting_done: u32 = 9;
const user_getting_value: u32 = 10;
const user_getting_next: u32 = 11;
const returning_done: u32 = 12;
const returning_value: u32 = 13;

/// What one step of a user iterator produced.
pub const Step = union(enum) {
    /// A call runs in a frame, and the instruction runs again when it returns.
    called,
    value: Value,
    done,
};

/// Whether `v` is a user iterator record.
pub fn isUser(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    return o.class == .iter and o.c >= user_min;
}

/// The caller consumes both properties of the fresh iterator result without exposing it.
pub fn directYield(vm: *Vm, next: u32, dst: u32) Error!bool {
    const f = vm.frame();
    const slot = f.ret_sp;
    if (slot == 0) return false;
    const r = vm.stack[slot - 1];
    if (!isUser(vm, r)) return false;
    const o = vm.objMut(r);
    if (o.c != user_stepping or o.value != Value.object(f.derived)) return false;
    const value = vm.stack[dst];
    try generator.saveYield(vm, next, dst);
    vm.nh = f.handlers;
    vm.fp -= 1;
    o.c = user_ready;
    vm.stack[slot] = Value.number(0);
    vm.stack[slot + 1] = value;
    return true;
}

/// Resume only the next method captured when the iterator opened. A delegated yield can
/// return an arbitrary result, so check its own data descriptors before consuming it.
pub fn advanceGenerator(vm: *Vm, end: u32, pc: u32) ?Step {
    const r = vm.stack[end - 2];
    if (!isUser(vm, r)) return null;
    const o = vm.objMut(r);
    if (o.c == user_ready) {
        if (o.a == 0 or vm.in_native) return null;
        const method = vm.heap.obj(o.a);
        if (method.class != .native or method.a != @backingInt(builtins.Special.gen_next))
            return null;
        const at = generator.Return{ .sp = end - 1, .next = pc, .listed = false };
        if (!generator.nextFrame(vm, o.value, .undefined, at)) return null;
        o.c = user_stepping;
        return .called;
    }
    if (o.c != user_stepping) return null;
    const result = vm.stack[end - 1];
    if (!result.isObject()) return null;
    const obj = vm.obj(result);
    if (obj.class != .plain or obj.bits != 0 or obj.count != 2) return null;
    const fields = vm_mod.props(vm, result.payload());
    if (fields[0].key != vm.realm.result_value or fields[1].key != vm.realm.result_done)
        return null;
    if (fields[0].flags != 0 or fields[1].flags != 0 or fields[1].value != .false) return null;
    o.c = user_ready;
    vm.stack[end - 1] = Value.number(0);
    return .{ .value = fields[0].value };
}

/// `[iterable]` to `[record, slot]` with a handler, and calls the iterable's `method`, its
/// result landing in the slot. The caller resumes at `next`.
pub fn start(vm: *Vm, end: u32, method: Value, next: u32) Error!void {
    const v = vm.stack[end - 1];
    assert(vm_mod.isCallable(vm, method));
    if (vm.nh >= vm.handlers.len) {
        return vm.throwError(vm.realm.range_error, "too many nested try blocks");
    }
    const r = try vm.newObject(vm.realm.iterator, .iter);
    const o = vm.objMut(r);
    o.value = v;
    o.a = method.payload();
    o.c = user_opening;
    vm.stack[end - 1] = r;
    vm.land(end, Value.number(0));
    vm.handlers[vm.nh] = .{ .kind = .iter, .pc = 0, .sp = end - 1 };
    vm.nh += 1;
    run_mod.invoke(vm, method, v, &.{}, end, next, 0) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            // Restore `[iterable]` so the instruction runs again from the start.
            vm.nh -= 1;
            vm.sp = end;
            vm.stack[end - 1] = v;
        }
        return err;
    };
}

/// Takes the iterator from the slot once `Symbol.iterator`'s method returned it.
pub fn settleOpening(vm: *Vm, end: u32, r: Value) Error!bool {
    const o = vm.objMut(r);
    if (o.c == user_opening) {
        const it = vm.stack[end - 1];
        if (!it.isObject()) return fail(vm, r, "not an object");
        const k = try vm.key("next");
        const found = try vm_mod.lookup(vm, it, k);
        const called = try members.deliver(vm, found, it, k, end - 1, vm.frame().pc);
        o.value = it;
        o.c = user_getting_next;
        if (called) return true;
    }
    if (o.c != user_getting_next) return false;
    const next_fn = vm.stack[end - 1];
    o.a = if (vm_mod.isCallable(vm, next_fn)) next_fn.payload() else 0;
    o.c = user_ready;
    vm.stack[end - 1] = Value.number(0);
    assert(isUser(vm, r));
    return false;
}

/// Advances the record at `vm.sp - 2` by one value. A call resumes at `pc`, the instruction
/// itself. A value goes onto `list` instead when one is given, before the state changes, so a
/// collection that interrupts the push repeats nothing.
pub fn step(vm: *Vm, end: u32, pc: u32, list: ?Value) Error!Step {
    const r = vm.stack[end - 2];
    assert(isUser(vm, r));
    if (try settleOpening(vm, end, r)) return .called;
    const o = vm.obj(r);
    switch (o.c) {
        user_ready => {
            if (o.a == 0) {
                return fail(vm, r, "not a function");
            }
            try callInto(vm, end, r, Value.object(o.a), pc, user_stepping);
            return .called;
        },
        user_stepping,
        user_getting_done,
        user_getting_value,
        => return finishStep(vm, end, r, list, pc),
        else => {
            assert(o.c == user_done);
            return .done;
        },
    }
}

/// Calls `f` on the record's iterator with no arguments, its result landing in the slot, and
/// moves the record to `state`. A collection that interrupts the call leaves the state as it
/// was.
fn callInto(vm: *Vm, end: u32, r: Value, f: Value, pc: u32, state: u32) Error!void {
    const before = vm.obj(r).c;
    assert(state > before);
    vm.objMut(r).c = state;
    run_mod.invoke(vm, f, vm.obj(r).value, &.{}, end - 1, pc, 0) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.objMut(r).c = before;
        return err;
    };
}

/// Throws a TypeError with `msg` and ends the record. A collection that interrupts the throw
/// leaves the record as it was, so the step that runs again throws once more.
fn fail(vm: *Vm, r: Value, comptime msg: []const u8) Error {
    assert(isUser(vm, r));
    assert(msg.len > 0);
    const err = vm.throwType(msg, .{});
    if (err == error.Throw) vm.objMut(r).c = user_done;
    return err;
}

/// Reads `done` and `value` from the result of `next` in the slot. A JavaScript getter of
/// either runs in a frame, and the step resumes at `pc` with its value in the slot.
fn finishStep(vm: *Vm, end: u32, r: Value, list: ?Value, pc: u32) Error!Step {
    const state = vm.obj(r).c;
    if (state == user_stepping) {
        const res = vm.stack[end - 1];
        if (!res.isObject()) {
            return fail(vm, r, "iterator must return an object");
        }
        const done = try readOrCall(vm, end, r, res, "done", pc, user_getting_done) orelse
            return .called;
        return afterDone(vm, end, r, res, done, list, pc);
    }
    const got = vm.stack[end - 1];
    const res = Value.object(vm.obj(r).b);
    assert(vm.obj(r).bits & heap_mod.b_cell != 0);
    const out = (if (state == user_getting_done)
        afterDone(vm, end, r, res, got, list, pc)
    else
        takeValue(vm, end, r, got, list)) catch |err| {
        // The step runs again from the getter's value, so put the record back as it was.
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.objMut(r).c = state;
            vm.objMut(r).b = res.payload();
            vm.objMut(r).bits |= heap_mod.b_cell;
        }
        return err;
    };
    // A `value` getter that started holds the result in `b` again.
    if (vm.obj(r).c != user_getting_value) {
        vm.objMut(r).b = 0;
        vm.objMut(r).bits &= ~heap_mod.b_cell;
    }
    return out;
}

fn afterDone(
    vm: *Vm,
    end: u32,
    r: Value,
    res: Value,
    done: Value,
    list: ?Value,
    pc: u32,
) Error!Step {
    assert(res.isObject());
    if (vm_mod.toBool(vm, done)) {
        vm.objMut(r).c = user_done;
        vm.stack[end - 1] = Value.number(0);
        return .done;
    }
    vm.objMut(r).c = user_stepping;
    const v = try readOrCall(vm, end, r, res, "value", pc, user_getting_value) orelse
        return .called;
    return takeValue(vm, end, r, v, list);
}

fn takeValue(vm: *Vm, end: u32, r: Value, v: Value, list: ?Value) Error!Step {
    assert(isUser(vm, r));
    if (list) |l| try vm.arrayPush(l, v);
    vm.objMut(r).c = user_ready;
    vm.stack[end - 1] = Value.number(0);
    return .{ .value = v };
}

/// `res[name]`, or null while its JavaScript getter runs in a frame that returns into the slot
/// and moves the record to `state`. A collection that interrupts the call leaves the record as
/// it was.
fn readOrCall(
    vm: *Vm,
    end: u32,
    r: Value,
    res: Value,
    comptime name: []const u8,
    pc: u32,
    state: u32,
) Error!?Value {
    assert(res.isObject());
    assert(vm.obj(r).c == user_stepping);
    const key = try vm.key(name);
    const found = try vm_mod.lookup(vm, res, key);
    if (found == .value) return found.value;
    if (found == .accessor and vm.obj(found.accessor).value == .undefined) return .undefined;
    const called = try members.deliver(vm, found, res, key, end - 1, pc);
    assert(called);
    vm.objMut(r).c = state;
    vm.objMut(r).b = res.payload();
    vm.objMut(r).bits |= heap_mod.b_cell;
    return null;
}

fn helper(vm: *Vm, comptime name: []const u8) Error!Value {
    return vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key(name));
}

/// Appends the rest of the record's values to its rest list, then leaves the list on the
/// stack. Returns true while a call runs.
pub fn rest(vm: *Vm, end: u32, pc: u32) Error!bool {
    const r = vm.stack[end - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).d == 0) vm.objMut(r).d = (try vm.newArray(0)).payload();
    const list = Value.object(vm.obj(r).d);
    var guard: u32 = 0;
    while (guard < std.math.maxInt(u32)) : (guard += 1) {
        switch (try step(vm, end, pc, list)) {
            .called => return true,
            .value => continue,
            .done => break,
        }
    }
    vm.objMut(r).d = 0;
    vm.land(end, list);
    return false;
}

/// `iter_close` on a user record: drops its handler and calls the iterator's `return` unless
/// the iteration ended. Returns true while `return` runs.
pub fn close(vm: *Vm, end: u32, pc: u32) Error!bool {
    const r = vm.stack[end - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).c == user_closing) {
        if (!vm.stack[end - 1].isObject()) {
            return fail(vm, r, "not an object");
        }
        vm.objMut(r).c = user_done;
        vm.sp = end - 2;
        return false;
    }
    if (try settleOpening(vm, end, r)) return true;
    const m: Value = if (vm.obj(r).c == user_ready)
        switch (try vm_mod.lookup(vm, vm.obj(r).value, vm.realm.str_return)) {
            .value => |v| v,
            .accessor, .proxy => try helper(vm, "iteratorClose"),
        }
    else
        .undefined;
    dropHandler(vm, end - 2);
    if (m.isNullish()) {
        vm.objMut(r).c = user_done;
        vm.sp = end - 2;
        return false;
    }
    if (!vm_mod.isCallable(vm, m)) {
        return fail(vm, r, "not a function");
    }
    try callInto(vm, end, r, m, pc, user_closing);
    return true;
}

/// Drops the `iter` handler of the record at stack index `at` when it is the innermost one.
/// Running this again after a collection finds it gone and does nothing.
fn dropHandler(vm: *Vm, at: u32) void {
    const f = vm.frame();
    if (vm.nh <= f.handlers) return;
    const h = vm.handlers[vm.nh - 1];
    if (h.kind != .iter or h.sp != at) return;
    vm.nh -= 1;
    assert(vm.nh >= f.handlers);
}

/// The `return` method a `return` statement calls for the record at stack index `at`, or
/// undefined when the iteration ended or the iterator has none.
pub fn returnMethod(vm: *Vm, at: u32) Error!Value {
    const r = vm.stack[at];
    if (!isUser(vm, r) or vm.obj(r).c != user_ready) return .undefined;
    const found = try vm_mod.lookup(vm, vm.obj(r).value, vm.realm.str_return);
    if (found == .value and found.value.isNullish()) return .undefined;
    return helper(vm, "iteratorClose");
}

/// Calls `m`, the iterator's `return`, for the record at stack index `at` while a `return`
/// statement runs, discarding its result. The frame resumes at `pc`.
pub fn closeForReturn(vm: *Vm, at: u32, m: Value, pc: u32) Error!void {
    const r = vm.stack[at];
    assert(isUser(vm, r));
    vm.objMut(r).c = user_done;
    run_mod.invoke(vm, m, vm.obj(r).value, &.{}, vm.sp, pc, vm_mod.flag_discard) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.objMut(r).c = user_ready;
        return err;
    };
}

/// Closes the record at stack index `at` while `exception` unwinds: calls the iterator's
/// `return` in a frame that throws `exception` again when it ends. Returns true when that
/// frame runs, and false when the unwind goes on at once.
pub fn closeForThrow(vm: *Vm, at: u32, exception: Value) bool {
    const r = vm.stack[at];
    if (!isUser(vm, r) or vm.obj(r).c != user_ready) return false;
    vm.objMut(r).c = user_done;
    const it = vm.obj(r).value;
    const found = vm_mod.lookup(vm, it, vm.realm.str_return) catch return false;
    const m = switch (found) {
        .value => |v| v,
        .accessor, .proxy => helper(vm, "iteratorClose") catch return false,
    };
    if (!vm_mod.isCallable(vm, m)) return false;
    vm.land(at, exception);
    const fp = vm.fp;
    const flags = vm_mod.flag_discard | vm_mod.flag_rethrow;
    run_mod.invoke(vm, m, it, &.{}, vm.sp, vm.frame().pc, flags) catch {
        vm.exception = exception;
        vm.sp = at;
        return false;
    };
    if (vm.fp > fp) return true;
    // A native `return` already ran, and its result went nowhere.
    vm.sp = at;
    assert(vm.fp == fp);
    return false;
}

/// One step of `yield*` on the record at `vm.sp - 2`, whose slot holds the value the
/// generator received and whose `b` holds how: 0 `next`, 1 `return`, 2 `throw`. Calls the
/// inner iterator's method of that name, yields its result object as it is, and runs again
/// when the generator resumes. Returns false once the inner iterator is done, leaving the
/// value it finished with.
pub fn delegate(vm: *Vm, end: u32, pc: u32) Error!bool {
    const r = vm.stack[end - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).c == user_opening or vm.obj(r).c == user_getting_next) {
        if (try settleOpening(vm, end, r)) return true;
        vm.stack[end - 1] = .undefined;
    }
    return switch (vm.obj(r).c) {
        user_ready => delegateCall(vm, end, r, pc),
        user_stepping, user_getting_done, returning_done, user_getting_value, returning_value => delegateResult(vm, end, r, pc),
        else => unreachable,
    };
}

fn delegateCall(vm: *Vm, end: u32, r: Value, pc: u32) Error!bool {
    const mode = vm.obj(r).b;
    const received = vm.stack[end - 1];
    const it = vm.obj(r).value;
    const m: Value = switch (mode) {
        0 => if (vm.obj(r).a == 0) .undefined else Value.object(vm.obj(r).a),
        1 => switch (try vm_mod.lookup(vm, it, vm.realm.str_return)) {
            .value => |v| v,
            else => try helper(vm, "delegateReturn"),
        },
        else => try throwMethod(vm, it, r),
    };
    if (mode == 1 and m.isNullish()) {
        vm.objMut(r).c = user_done;
        dropHandler(vm, end - 2);
        return returnFrom(vm, end, received);
    }
    if (!vm_mod.isCallable(vm, m)) {
        return fail(vm, r, "not a function");
    }
    vm.objMut(r).c = user_stepping;
    const called = if (genMethod(vm, m)) |gen_mode| blk: {
        // The engine lists a generator method that `yield*` calls in stack traces.
        const at: generator.Return = .{ .sp = end - 1, .next = pc, .listed = true };
        break :blk generator.resumeGen(vm, it, gen_mode, received, at, 0);
    } else run_mod.invoke(vm, m, it, &.{received}, end - 1, pc, 0);
    called catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.objMut(r).c = user_ready;
        return err;
    };
    return true;
}

/// A missing throw method closes the iterator before the TypeError. Without a close
/// method the error belongs to the delegating frame itself.
fn throwMethod(vm: *Vm, it: Value, r: Value) Error!Value {
    const found = try vm_mod.lookup(vm, it, try vm.key("throw"));
    if (found == .value) {
        if (!found.value.isNullish()) return found.value;
        const close_method = try vm_mod.lookup(vm, it, vm.realm.str_return);
        if (close_method == .value and close_method.value.isNullish()) {
            return fail(vm, r, "iterator does not have a throw method");
        }
    }
    return helper(vm, "delegateThrow");
}

/// The generator method that `m` is, if it is one.
fn genMethod(vm: *Vm, m: Value) ?generator.Mode {
    if (vm.obj(m).class != .native) return null;
    const s = builtins.special(vm.obj(m).a) orelse return null;
    return switch (s) {
        .gen_next, .gen_return, .gen_throw => builtins.genMode(s),
        else => null,
    };
}

fn delegateResult(vm: *Vm, end: u32, r: Value, pc: u32) Error!bool {
    const o = vm.objMut(r);
    const state = o.c;
    const slot = vm.stack[end - 1];
    const res = if (state == user_stepping) slot else Value.object(o.b);
    if (!res.isObject()) return fail(vm, r, "not an object");
    // A getter needs `b` for its receiver, so its continuation encodes the return mode.
    const returning = switch (state) {
        user_stepping => o.b == 1,
        returning_done, returning_value => true,
        else => false,
    };
    const got_value = state == user_getting_value or state == returning_value;
    const done_state = if (returning) returning_done else user_getting_done;
    const done = if (state == user_stepping)
        try readOrCall(vm, end, r, res, "done", pc, done_state) orelse return true
    else if (got_value) Value.true else slot;
    if (!vm_mod.toBool(vm, done)) {
        vm.stack[end - 1] = res;
        errdefer vm.stack[end - 1] = slot;
        try generator.yieldRaw(vm, pc, r, user_ready);
        o.bits &= ~heap_mod.b_cell;
        o.b = 0;
        return true;
    }
    o.c = user_stepping;
    errdefer o.c = state;
    const value_state = if (returning) returning_value else user_getting_value;
    const v = if (got_value) slot else try readOrCall(vm, end, r, res, "value", pc, value_state) orelse
        return true;
    o.bits &= ~heap_mod.b_cell;
    o.b = 0;
    o.c = user_done;
    dropHandler(vm, end - 2);
    if (returning) return returnFrom(vm, end, v);
    vm.stack[end - 2] = v;
    vm.sp = end - 1;
    return false;
}

/// Returns `v` from the generator, through its `finally` blocks, from its final `ret`.
fn returnFrom(vm: *Vm, end: u32, v: Value) bool {
    vm.stack[end - 2] = v;
    vm.sp = end - 1;
    vm.frame().pc = generator.finalRet(vm);
    assert(vm.stack[end - 2] == v);
    return true;
}
