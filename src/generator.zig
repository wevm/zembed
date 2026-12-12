//! Generators. Calling a generator function runs its parameters, then `gen_start` saves the
//! frame into an activation, as `await` does, and returns the generator object. `next`,
//! `return`, and `throw` push the frame back above their caller, and `yield` saves it again
//! with the value it yields. The generator object keeps the activation in `value` and its
//! state in `c`. Natives never call JavaScript, so the three methods are specials of the call
//! path (`builtins.Special`) that push a frame instead of running.
//!
//! Behavior and error texts follow quickjs-ng 0.18.0 (`js_generator_next`, `async_func_init`,
//! and `OP_yield` in `quickjs.c`). A `return` resumes the frame at its code's final `ret`
//! instruction, so `finally` blocks and open iterators run as a `return` statement runs them.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const promise = @import("promise.zig");
const run_mod = @import("run.zig");
const bc = @import("bytecode.zig");
const builtins = @import("builtins.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

const state_start: u32 = 0;
const state_yield: u32 = 1;
const state_running: u32 = 2;
const state_done: u32 = 3;
/// Suspended in `yield*`: a resume writes the value into the record's slot and the method's
/// number into the record's `b`, and `delegate` runs again.
const state_delegating: u32 = 4;

/// Where a resumed generator's result goes: stack index `sp`, with the caller resuming at
/// `next`. `listed` puts the method in stack traces.
pub const Return = struct { sp: u32, next: u32, listed: bool };

/// Which method resumes a generator.
pub const Mode = enum { next, @"return", throw };

/// `gen_start`: saves the frame, which ran its parameters, and returns a new generator whose
/// prototype is the function's `prototype` object.
pub fn start(vm: *Vm, next: u32) Error!void {
    const f = vm.frame();
    const proto_v = try vm_mod.getProp(vm, Value.object(f.closure), try vm.key("prototype"));
    const proto = if (proto_v.isObject()) proto_v.payload() else vm.realm.generator;
    const gen = try vm.newObject(proto, .generator);
    // `suspendFrame` leaves out the value on top of the stack, here the generator.
    vm.push(gen);
    const act = promise.suspendFrame(vm, f, next) catch |err| {
        vm.sp -= 1;
        return err;
    };
    vm.obj(gen).value = act;
    vm.obj(gen).c = state_start;
    run_mod.finishFrame(vm, gen);
    assert(vm.obj(gen).class == .generator);
}

/// `yield`: saves the frame to resume at `next` and returns `{ value, done: false }` from it.
pub fn yieldValue(vm: *Vm, next: u32) Error!void {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    const gen = Value.object(f.derived);
    const act = try promise.suspendFrame(vm, f, next);
    const result = try iterResult(vm, vm.peek(0), false);
    vm.obj(gen).value = act;
    vm.obj(gen).c = state_yield;
    return finish(vm, result);
}

/// `yield*` yields `result`, the inner iterator's own result object, from the record and slot
/// on top of the stack, then moves record `r` to `ready`. The frame resumes at `pc`.
pub fn yieldRaw(vm: *Vm, pc: u32, r: Value, ready: u32) Error!void {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    const result = vm.peek(0);
    // `suspendFrame` leaves out the top of the stack, so a copy keeps the slot.
    vm.push(result);
    const act = promise.suspendFrame(vm, f, pc) catch |err| {
        vm.sp -= 1;
        return err;
    };
    const gen = Value.object(f.derived);
    vm.obj(gen).value = act;
    vm.obj(gen).c = state_delegating;
    vm.obj(r).c = ready;
    return finish(vm, result);
}

/// The offset of the frame's final instruction, a `ret`.
pub fn finalRet(vm: *Vm) u32 {
    const code = run_mod.code(vm);
    assert(code[code.len - 1] == @backingInt(bc.Op.ret));
    return @intCast(code.len - 1);
}

/// Ends the generator frame with `result`. A frame that ran the iterator `return` of an
/// unwind throws the saved exception after it.
fn finish(vm: *Vm, result: Value) Error!void {
    const rethrow = vm.frame().flags & vm_mod.flag_rethrow != 0;
    run_mod.finishFrame(vm, result);
    if (rethrow) return vm.throwValue(vm.pop());
}

/// The generator frame returned `value`: marks the generator done and returns the result
/// object the frame completes with.
pub fn complete(vm: *Vm, value: Value) Error!Value {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    const result = try iterResult(vm, value, true);
    markDone(vm, Value.object(f.derived));
    return result;
}

/// Marks the generator of a frame that threw done.
pub fn abandon(vm: *Vm) void {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    markDone(vm, Value.object(f.derived));
}

fn markDone(vm: *Vm, gen: Value) void {
    const o = vm.obj(gen);
    o.value = .undefined;
    o.c = state_done;
    assert(o.class == .generator);
}

/// `{ value, done }`.
pub fn iterResult(vm: *Vm, value: Value, done: bool) Error!Value {
    const k_value = try vm.key("value");
    const k_done = try vm.key("done");
    const r = try vm.newObject(vm.realm.object, .plain);
    try vm_mod.setOwn(vm, r, k_value, value, 0);
    try vm_mod.setOwn(vm, r, k_done, Value.boolean(done), 0);
    assert(vm.obj(r).count == 2);
    return r;
}

/// `gen.next(x)`, `gen.return(x)`, or `gen.throw(x)` with the result landing at `ret_sp` and
/// the caller resuming at `next`. A resumed frame takes `flags` besides `flag_generator`. A
/// call from JavaScript lists the method in stack traces, and one from the iteration protocol
/// does not, as in quickjs-ng.
pub fn resumeGen(vm: *Vm, this: Value, mode: Mode, x: Value, at: Return, flags: u8) Error!void {
    const ret_sp = at.sp;
    const next = at.next;
    if (!this.isObject() or vm.obj(this).class != .generator) {
        return vm.throwType("not a generator", .{});
    }
    const o = vm.obj(this);
    if (o.c == state_running) return vm.throwType("cannot invoke a running generator", .{});
    const was = o.c;
    if (was == state_done or (was == state_start and mode != .next)) {
        if (mode == .throw) {
            markDone(vm, this);
            return vm.throwValue(x);
        }
        const result = try iterResult(vm, if (mode == .@"return") x else .undefined, true);
        markDone(vm, this);
        return land(vm, result, ret_sp, next, flags);
    }
    vm.sp = ret_sp;
    const via = vm.via;
    defer vm.via = via;
    const special: builtins.Special = switch (mode) {
        .next => .gen_next,
        .@"return" => .gen_return,
        .throw => .gen_throw,
    };
    if (at.listed) vm.pushVia(@backingInt(special));
    vm.in_native = false;
    try promise.resumeFrame(vm, o.value, vm_mod.flag_generator | flags, this.payload());
    vm.frames[vm.fp - 2].pc = next;
    vm.obj(this).value = .undefined;
    vm.obj(this).c = state_running;
    if (was == state_start) return;
    if (was == state_delegating) {
        const r = vm.stack[vm.sp - 2];
        vm.stack[vm.sp - 1] = x;
        vm.obj(r).b = switch (mode) {
            .next => 0,
            .@"return" => 1,
            .throw => 2,
        };
        return;
    }
    switch (mode) {
        .next => vm.push(x),
        .throw => return vm.throwValue(x),
        .@"return" => {
            // The code's final instruction is a `ret`, which returns through `finally` blocks.
            vm.frame().pc = finalRet(vm);
            vm.push(x);
        },
    }
}

/// Puts a result that no frame computed where the caller expects it.
fn land(vm: *Vm, result: Value, ret_sp: u32, next: u32, flags: u8) Error!void {
    vm.sp = ret_sp;
    if (flags & vm_mod.flag_discard == 0) vm.push(result);
    if (vm.fp > 0) vm.frame().pc = next;
    assert(vm.sp >= ret_sp);
}
