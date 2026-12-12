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
//! the loop or pattern closes the iterator, as ECMA-262 IteratorClose does. Behavior and error
//! texts follow quickjs-ng 0.18.0 (`js_for_of_start`, `JS_IteratorNext`, `JS_IteratorClose` in
//! `quickjs.c`). A JavaScript getter of a result's `done` or `value` runs in a frame, as any
//! call does. Three differences: such a getter on a `yield*` result, or an accessor on the
//! iterator's `return` while an exception unwinds, is not called, and the result of a `return`
//! called by a `return` statement is not checked to be an object.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const run_mod = @import("run.zig");
const generator = @import("generator.zig");
const builtins = @import("builtins.zig");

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

/// `[iterable]` to `[record, slot]` with a handler, and calls the iterable's `method`, its
/// result landing in the slot. The caller resumes at `next`.
pub fn start(vm: *Vm, method: Value, next: u32) Error!void {
    const v = vm.peek(0);
    assert(vm_mod.isCallable(vm, method));
    if (vm.nh >= vm.handlers.len) {
        return vm.throwError(vm.realm.range_error, "too many nested try blocks");
    }
    const r = try vm.newObject(vm.realm.iterator, .iter);
    const o = vm.obj(r);
    o.value = v;
    o.a = method.payload();
    o.c = user_opening;
    vm.stack[vm.sp - 1] = r;
    vm.push(Value.number(0));
    vm.handlers[vm.nh] = .{ .kind = .iter, .pc = 0, .sp = vm.sp - 2 };
    vm.nh += 1;
    run_mod.invoke(vm, method, v, &.{}, vm.sp - 1, next, 0) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            // Restore `[iterable]` so the instruction runs again from the start.
            vm.nh -= 1;
            vm.sp -= 1;
            vm.stack[vm.sp - 1] = v;
        }
        return err;
    };
}

/// Takes the iterator from the slot once `Symbol.iterator`'s method returned it.
fn settleOpening(vm: *Vm, r: Value) Error!void {
    if (vm.obj(r).c != user_opening) return;
    const it = vm.peek(0);
    if (!it.isObject()) {
        return fail(vm, r, "not an object");
    }
    const next_fn = try vm_mod.getProp(vm, it, try vm.key("next"));
    const o = vm.obj(r);
    o.value = it;
    o.a = if (vm_mod.isCallable(vm, next_fn)) next_fn.payload() else 0;
    o.c = user_ready;
    vm.stack[vm.sp - 1] = Value.number(0);
    assert(isUser(vm, r));
}

/// Advances the record at `vm.sp - 2` by one value. A call resumes at `pc`, the instruction
/// itself. A value goes onto `list` instead when one is given, before the state changes, so a
/// collection that interrupts the push repeats nothing.
pub fn step(vm: *Vm, pc: u32, list: ?Value) Error!Step {
    const r = vm.stack[vm.sp - 2];
    assert(isUser(vm, r));
    try settleOpening(vm, r);
    const o = vm.obj(r);
    switch (o.c) {
        user_ready => {
            if (o.a == 0) {
                return fail(vm, r, "not a function");
            }
            try callInto(vm, r, Value.object(o.a), pc, user_stepping);
            return .called;
        },
        user_stepping, user_getting_done, user_getting_value => return finishStep(vm, r, list, pc),
        else => {
            assert(o.c == user_done);
            return .done;
        },
    }
}

/// Calls `f` on the record's iterator with no arguments, its result landing in the slot, and
/// moves the record to `state`. A collection that interrupts the call leaves the state as it
/// was.
fn callInto(vm: *Vm, r: Value, f: Value, pc: u32, state: u32) Error!void {
    const before = vm.obj(r).c;
    assert(state > before);
    vm.obj(r).c = state;
    run_mod.invoke(vm, f, vm.obj(r).value, &.{}, vm.sp - 1, pc, 0) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.obj(r).c = before;
        return err;
    };
}

/// Throws a TypeError with `msg` and ends the record. A collection that interrupts the throw
/// leaves the record as it was, so the step that runs again throws once more.
fn fail(vm: *Vm, r: Value, comptime msg: []const u8) Error {
    assert(isUser(vm, r));
    assert(msg.len > 0);
    const err = vm.throwType(msg, .{});
    if (err == error.Throw) vm.obj(r).c = user_done;
    return err;
}

/// Reads `done` and `value` from the result of `next` in the slot. A JavaScript getter of
/// either runs in a frame, and the step resumes at `pc` with its value in the slot.
fn finishStep(vm: *Vm, r: Value, list: ?Value, pc: u32) Error!Step {
    const state = vm.obj(r).c;
    if (state == user_stepping) {
        const res = vm.peek(0);
        if (!res.isObject()) {
            return fail(vm, r, "iterator must return an object");
        }
        const done = try readOrCall(vm, r, res, "done", pc, user_getting_done) orelse return .called;
        return afterDone(vm, r, res, done, list, pc);
    }
    const got = vm.peek(0);
    const res = Value.object(vm.obj(r).b);
    assert(vm.obj(r).bits & heap_mod.b_cell != 0);
    const out = (if (state == user_getting_done)
        afterDone(vm, r, res, got, list, pc)
    else
        takeValue(vm, r, got, list)) catch |err| {
        // The step runs again from the getter's value, so put the record back as it was.
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.obj(r).c = state;
            vm.obj(r).b = res.payload();
            vm.obj(r).bits |= heap_mod.b_cell;
        }
        return err;
    };
    // A `value` getter that started holds the result in `b` again.
    if (vm.obj(r).c != user_getting_value) {
        vm.obj(r).b = 0;
        vm.obj(r).bits &= ~heap_mod.b_cell;
    }
    return out;
}

fn afterDone(vm: *Vm, r: Value, res: Value, done: Value, list: ?Value, pc: u32) Error!Step {
    assert(res.isObject());
    if (vm_mod.toBool(vm, done)) {
        vm.obj(r).c = user_done;
        vm.stack[vm.sp - 1] = Value.number(0);
        return .done;
    }
    vm.obj(r).c = user_stepping;
    const v = try readOrCall(vm, r, res, "value", pc, user_getting_value) orelse return .called;
    return takeValue(vm, r, v, list);
}

fn takeValue(vm: *Vm, r: Value, v: Value, list: ?Value) Error!Step {
    assert(isUser(vm, r));
    if (list) |l| try vm.arrayPush(l, v);
    vm.obj(r).c = user_ready;
    vm.stack[vm.sp - 1] = Value.number(0);
    return .{ .value = v };
}

/// `res[name]`, or null while its JavaScript getter runs in a frame that returns into the slot
/// and moves the record to `state`. A collection that interrupts the call leaves the record as
/// it was.
fn readOrCall(vm: *Vm, r: Value, res: Value, comptime name: []const u8, pc: u32, state: u32) Error!?Value {
    assert(res.isObject());
    assert(vm.obj(r).c == user_stepping);
    const found = try vm_mod.lookup(vm, res, try vm.key(name));
    const getter: Value = switch (found) {
        .accessor => |a| vm.obj(a).value,
        .value, .proxy => return try readResult(vm, r, res, name),
    };
    if (getter == .undefined or vm.obj(getter).class == .native) return try readResult(vm, r, res, name);
    vm.obj(r).c = state;
    vm.obj(r).b = res.payload();
    vm.obj(r).bits |= heap_mod.b_cell;
    run_mod.invoke(vm, getter, res, &.{}, vm.sp - 1, pc, 0) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.obj(r).c = user_stepping;
            vm.obj(r).b = 0;
            vm.obj(r).bits &= ~heap_mod.b_cell;
        }
        return err;
    };
    return null;
}

/// `res[name]`. A throw ends the iteration, so no handler closes the iterator for it.
fn readResult(vm: *Vm, r: Value, res: Value, comptime name: []const u8) Error!Value {
    assert(res.isObject());
    const k = try vm.key(name);
    return vm_mod.getProp(vm, res, k) catch |err| {
        if (err == error.Throw) vm.obj(r).c = user_done;
        return err;
    };
}

/// Appends the rest of the record's values to its rest list, then leaves the list on the
/// stack. Returns true while a call runs.
pub fn rest(vm: *Vm, pc: u32) Error!bool {
    const r = vm.stack[vm.sp - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).d == 0) vm.obj(r).d = (try vm.newArray(0)).payload();
    const list = Value.object(vm.obj(r).d);
    var guard: u32 = 0;
    while (guard < std.math.maxInt(u32)) : (guard += 1) {
        switch (try step(vm, pc, list)) {
            .called => return true,
            .value => continue,
            .done => break,
        }
    }
    vm.obj(r).d = 0;
    vm.push(list);
    return false;
}

/// `iter_close` on a user record: drops its handler and calls the iterator's `return` unless
/// the iteration ended. Returns true while `return` runs.
pub fn close(vm: *Vm, pc: u32) Error!bool {
    const r = vm.stack[vm.sp - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).c == user_closing) {
        if (!vm.peek(0).isObject()) {
            return fail(vm, r, "not an object");
        }
        vm.obj(r).c = user_done;
        vm.sp -= 2;
        return false;
    }
    try settleOpening(vm, r);
    const m: Value = if (vm.obj(r).c == user_ready)
        try vm_mod.getProp(vm, vm.obj(r).value, try vm.key("return"))
    else
        .undefined;
    dropHandler(vm, vm.sp - 2);
    if (m.isNullish()) {
        vm.obj(r).c = user_done;
        vm.sp -= 2;
        return false;
    }
    if (!vm_mod.isCallable(vm, m)) {
        return fail(vm, r, "not a function");
    }
    try callInto(vm, r, m, pc, user_closing);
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
    const m = try vm_mod.getProp(vm, vm.obj(r).value, try vm.key("return"));
    return if (vm_mod.isCallable(vm, m)) m else .undefined;
}

/// Calls `m`, the iterator's `return`, for the record at stack index `at` while a `return`
/// statement runs, discarding its result. The frame resumes at `pc`.
pub fn closeForReturn(vm: *Vm, at: u32, m: Value, pc: u32) Error!void {
    const r = vm.stack[at];
    assert(isUser(vm, r));
    vm.obj(r).c = user_done;
    run_mod.invoke(vm, m, vm.obj(r).value, &.{}, vm.sp, pc, vm_mod.flag_discard) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.obj(r).c = user_ready;
        return err;
    };
}

/// Closes the record at stack index `at` while `exception` unwinds: calls the iterator's
/// `return` in a frame that throws `exception` again when it ends. Returns true when that
/// frame runs, and false when the unwind goes on at once.
pub fn closeForThrow(vm: *Vm, at: u32, exception: Value) bool {
    const r = vm.stack[at];
    if (!isUser(vm, r) or vm.obj(r).c != user_ready) return false;
    vm.obj(r).c = user_done;
    const it = vm.obj(r).value;
    const found = vm_mod.lookup(vm, it, vm.realm.str_return) catch return false;
    const m = switch (found) {
        .value => |v| v,
        .accessor, .proxy => return false,
    };
    if (!vm_mod.isCallable(vm, m)) return false;
    vm.sp = at;
    vm.push(exception);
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
/// value it finished with, as quickjs-ng's `yield*` (`js_parse_assign_expr2`) does.
pub fn delegate(vm: *Vm, pc: u32) Error!bool {
    const r = vm.stack[vm.sp - 2];
    assert(isUser(vm, r));
    if (vm.obj(r).c == user_opening) {
        try settleOpening(vm, r);
        vm.stack[vm.sp - 1] = .undefined;
    }
    return switch (vm.obj(r).c) {
        user_ready => delegateCall(vm, r, pc),
        user_stepping => delegateResult(vm, r, pc),
        else => unreachable,
    };
}

fn delegateCall(vm: *Vm, r: Value, pc: u32) Error!bool {
    const mode = vm.obj(r).b;
    const received = vm.peek(0);
    const it = vm.obj(r).value;
    const m: Value = switch (mode) {
        0 => if (vm.obj(r).a == 0) .undefined else Value.object(vm.obj(r).a),
        1 => try vm_mod.getProp(vm, it, try vm.key("return")),
        else => try vm_mod.getProp(vm, it, try vm.key("throw")),
    };
    if (mode == 1 and m.isNullish()) {
        vm.obj(r).c = user_done;
        return returnFrom(vm, received);
    }
    // The record stays open, so the unwind closes the iterator before this error leaves.
    if (mode == 2 and m.isNullish()) return vm.throwType("iterator does not have a throw method", .{});
    if (!vm_mod.isCallable(vm, m)) {
        return fail(vm, r, "not a function");
    }
    vm.obj(r).c = user_stepping;
    const called = if (genMethod(vm, m)) |gen_mode| blk: {
        // quickjs-ng lists a generator method that `yield*` calls in stack traces.
        const at: generator.Return = .{ .sp = vm.sp - 1, .next = pc, .listed = true };
        break :blk generator.resumeGen(vm, it, gen_mode, received, at, 0);
    } else run_mod.invoke(vm, m, it, &.{received}, vm.sp - 1, pc, 0);
    called catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.obj(r).c = user_ready;
        return err;
    };
    return true;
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

fn delegateResult(vm: *Vm, r: Value, pc: u32) Error!bool {
    const res = vm.peek(0);
    if (!res.isObject()) {
        return fail(vm, r, "not an object");
    }
    const done = vm_mod.toBool(vm, try readResult(vm, r, res, "done"));
    if (!done) {
        try generator.yieldRaw(vm, pc, r, user_ready);
        return true;
    }
    const v = try readResult(vm, r, res, "value");
    vm.obj(r).c = user_done;
    if (vm.obj(r).b == 1) return returnFrom(vm, v);
    dropHandler(vm, vm.sp - 2);
    vm.stack[vm.sp - 2] = v;
    vm.sp -= 1;
    return false;
}

/// Returns `v` from the generator, through its `finally` blocks, from its final `ret`.
fn returnFrom(vm: *Vm, v: Value) bool {
    vm.stack[vm.sp - 2] = v;
    vm.sp -= 1;
    vm.frame().pc = generator.finalRet(vm);
    assert(vm.peek(0) == v);
    return true;
}
