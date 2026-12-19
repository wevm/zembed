//! Generators. Calling a generator function runs its parameters, then `gen_start` saves the
//! frame into an activation, as `await` does, and returns the generator object. `next`,
//! `return`, and `throw` push the frame back above their caller, and `yield` saves it again
//! with the value it yields. The generator object keeps the activation in `value` and its
//! state in `c`. Natives never call JavaScript, so the three methods are specials of the call
//! path (`builtins.Special`) that push a frame instead of running.
//!
//! A `return` resumes the frame at its code's final `ret`
//! instruction, so `finally` blocks and open iterators run as a `return` statement runs them.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const frames = @import("activation.zig");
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
    const async_gen = vm.heap.code(f.code).flags & vm_mod.code_async_gen != 0;
    const fallback = if (async_gen) vm.realm.async_generator else vm.realm.generator;
    const proto = if (proto_v.isObject()) proto_v.payload() else fallback;
    const gen = try vm.newObject(proto, .generator);
    const act = try frames.suspendFrame(vm, f, next, vm.sp);
    vm.objMut(gen).value = act;
    vm.objMut(gen).c = state_start;
    run_mod.finishFrame(vm, gen);
    assert(vm.obj(gen).class == .generator);
}

/// `yield`: saves the frame to resume at `next` and returns `{ value, done: false }` from it.
pub fn yieldValue(vm: *Vm, next: u32, dst: u32) Error!void {
    const result = try iterResult(vm, vm.stack[dst], false);
    try saveYield(vm, next, dst);
    return finish(vm, result);
}

/// Suspend before publishing a value to either a direct consumer or an iterator result.
pub fn saveYield(vm: *Vm, next: u32, dst: u32) Error!void {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    const gen = Value.object(f.derived);
    const act = vm.obj(gen).value;
    const n = dst - f.base;
    // A generator owns its suspension. With the same frame size and no handlers, only
    // the resume pc and slots change between yields.
    if (act.isObject() and f.handlers == vm.nh and
        vm.heap.raw(u32, vm.obj(act).b)[1] == n)
    {
        const a = vm.obj(act);
        const m = vm.heap.rawMut(u32, a.b);
        assert(m[2] == 0);
        m[0] = next;
        @memcpy(vm.heap.rawMut(Value, a.a)[5..][0..n], vm.stack[f.base..][0..n]);
    } else vm.objMut(gen).value = try frames.suspendFrame(vm, f, next, dst);
    vm.objMut(gen).c = state_yield;
}

/// `yield*` yields `result`, the inner iterator's own result object, from the record and slot
/// on top of the stack, then moves record `r` to `ready`. The frame resumes at `pc`.
pub fn yieldRaw(vm: *Vm, pc: u32, r: Value, ready: u32) Error!void {
    const f = vm.frame();
    assert(f.flags & vm_mod.flag_generator != 0);
    const result = vm.stack[vm.sp - 1];
    const act = try frames.suspendFrame(vm, f, pc, vm.sp);
    const gen = Value.object(f.derived);
    vm.objMut(gen).value = act;
    vm.objMut(gen).c = state_delegating;
    vm.objMut(r).c = ready;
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
    if (rethrow) return vm.throwValue(run_mod.takeException(vm));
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
    const o = vm.objMut(gen);
    o.value = .undefined;
    o.c = state_done;
    assert(o.class == .generator);
}

/// `{ value, done }`.
fn iterResult(vm: *Vm, value: Value, done: bool) Error!Value {
    const r = try vm.newPlainObject(vm.realm.object, 2);
    vm.objMut(r).count = 2;
    const props = vm_mod.propsMut(vm, r.payload());
    props[0] = .{ .key = vm.realm.result_value, .value = value, .flags = 0 };
    props[1] = .{ .key = vm.realm.result_done, .value = Value.boolean(done), .flags = 0 };
    return r;
}

/// A suspended yield with room for its frame cannot allocate or throw on `next`.
/// Other states need the call path's native error context and retry handling.
pub fn nextFrame(vm: *Vm, this: Value, x: Value, at: Return) bool {
    if (!this.isObject()) return false;
    const o = vm.objMut(this);
    if (o.class != .generator or o.c != state_yield) return false;
    const act = vm.obj(o.value);
    const meta = vm.heap.raw(u32, act.b);
    const n = meta[1];
    const vs = vm.heap.rawMut(Value, act.a);
    if (meta[2] != 0 or vm.fp >= vm.frames.len or !frames.fits(vm, at.sp, vs, n)) return false;
    assert(!vm.in_native);
    // Move the live registers and clear the suspension in one pass. A collection in the
    // resumed body must not see an extra reference to a dead local in the activation.
    for (vs[5..][0..n], vm.stack[at.sp..][0..n]) |*saved, *slot| {
        slot.* = saved.*;
        saved.* = .undefined;
    }
    const via = vm.via;
    if (at.listed) vm.pushVia(@backingInt(builtins.Special.gen_next));
    vm.frame().pc = at.next;
    vm.frames[vm.fp] = .{
        .closure = vs[0].payload(),
        .code = vs[1].payload(),
        .pc = meta[0],
        .base = at.sp,
        .ret_sp = at.sp,
        .this = vs[2],
        .rest = vs[3],
        .promise = if (vs[4] == .undefined) 0 else vs[4].payload(),
        .derived = this.payload(),
        .handlers = vm.nh,
        .via = vm.via,
        .flags = vm_mod.flag_generator,
    };
    vm.via = via;
    vm.fp += 1;
    vm.land(at.sp + n, x);
    o.c = state_running;
    return true;
}

/// `gen.next(x)`, `gen.return(x)`, or `gen.throw(x)` with the result landing at `ret_sp` and
/// the caller resuming at `next`. A resumed frame takes `flags` besides `flag_generator`. A
/// call from JavaScript lists the method in stack traces, and one from the iteration protocol
/// does not.
pub fn resumeGen(vm: *Vm, this: Value, mode: Mode, x: Value, at: Return, flags: u8) Error!void {
    const ret_sp = at.sp;
    const next = at.next;
    if (!this.isObject() or vm.obj(this).class != .generator) {
        return vm.throwType("not a generator", .{});
    }
    const o = vm.objMut(this);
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
    try frames.resumeFrame(vm, o.value, vm_mod.flag_generator | flags, this.payload());
    vm.frames[vm.fp - 2].pc = next;
    if (vm.frame().handlers == vm.nh) {
        // The resumed stack now owns these references. Do not pin dead locals until yield.
        @memset(vm.heap.rawMut(Value, vm.obj(o.value).a)[5..], .undefined);
    } else o.value = .undefined;
    vm.objMut(this).c = state_running;
    if (was == state_start) return;
    if (was == state_delegating) {
        const r = vm.stack[vm.sp - 2];
        vm.stack[vm.sp - 1] = x;
        vm.objMut(r).b = switch (mode) {
            .next => 0,
            .@"return" => 1,
            .throw => 2,
        };
        return;
    }
    if (mode == .throw) return vm.throwValue(x);
    if (mode == .@"return") vm.frame().pc = finalRet(vm);
    vm.land(vm.sp, x);
}

/// Puts a result that no frame computed where the caller expects it.
fn land(vm: *Vm, result: Value, ret_sp: u32, next: u32, flags: u8) Error!void {
    vm.sp = ret_sp;
    if (flags & vm_mod.flag_discard == 0) vm.land(ret_sp, result);
    if (vm.fp > 0) vm.frame().pc = next;
    assert(vm.sp >= ret_sp);
}
