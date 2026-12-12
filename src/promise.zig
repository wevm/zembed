//! Promises, the job queue, and the activations that hold suspended async frames. A promise
//! keeps its state in `b` (0 pending, 1 fulfilled, 2 rejected), its result in `value`, and its
//! reactions in the raw cell `a`, `c` of them, four values each: the fulfill handler, the reject
//! handler, the derived promise or activation, and the kind (0 for `then`, 1 for `await`).
//!
//! A job is four values in the queue: a handler, an argument, a target, and a tag. Tags 0 and 1
//! run a `then` handler for a fulfillment or a rejection and settle the derived promise with its
//! result. Tags 2 and 3 resume an activation with a value or an exception. Tag 4 resolves a
//! promise with a thenable by calling its `then`. Tag 5 does the same for a thenable whose
//! `then` only JavaScript can read, a getter or a proxy, and reads it in that job, where
//! ECMA-262 27.2.1.3.2 reads it during resolution. Deferring the getter by one job lets
//! the engine read it in a JavaScript frame without delaying the `then` call.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const run_mod = @import("run.zig");
const gc = @import("gc.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Frame = vm_mod.Frame;

pub fn create(vm: *Vm) Error!Value {
    const p = try vm.newObject(vm.realm.promise, .promise);
    assert(vm.obj(p).b == 0);
    return p;
}

/// Whether the resolving functions `new Promise` gave its executor already ran, which `p.d`
/// names. A promise from elsewhere has no such pair.
pub fn executorResolved(vm: *Vm, p: Value) bool {
    assert(isPromise(vm, p));
    const box = vm.obj(p).d;
    return box != 0 and vm.heap.obj(box).b != 0;
}

pub const table = [_]@import("builtins.zig").Native{
    .{ .path = "__intrinsics.fulfill", .len = 2, .f = fulfill },
};

/// `__intrinsics.fulfill(p, v)`: fulfills pending promise `p` with `v` without reading `then`.
fn fulfill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    assert(args.len == 2);
    assert(isPromise(vm, args[0]));
    if (vm.obj(args[0]).b == 0) try settle(vm, args[0], 1, args[1]);
    return .undefined;
}

pub fn isPromise(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .promise;
}

/// PromiseResolve: `v` when it is a promise, else a new promise resolved with it.
pub fn toPromise(vm: *Vm, v: Value) Error!Value {
    if (isPromise(vm, v)) return v;
    const p = try create(vm);
    try resolve(vm, p, v);
    return p;
}

/// Resolves `p` with `v`: adopts a thenable through a job, else fulfills.
pub fn resolve(vm: *Vm, p: Value, v: Value) Error!void {
    if (vm.obj(p).b != 0) return;
    if (v == p) {
        const e = try vm.newError(vm.realm.type_error, "promise self resolution");
        return reject(vm, p, e);
    }
    if (v.isObject()) {
        if (isPromise(vm, v)) return enqueue(vm, v, .undefined, p, 4);
        const then = switch (try vm_mod.lookup(vm, v, try vm.key("then"))) {
            .value => |t| t,
            .accessor => |a| blk: {
                const g = vm.obj(a).value;
                if (g != .undefined and vm.obj(g).class != .native) return enqueue(vm, v, .undefined, p, 5);
                break :blk try vm_mod.getProp(vm, v, try vm.key("then"));
            },
            .proxy => return enqueue(vm, v, .undefined, p, 5),
        };
        if (vm_mod.isCallable(vm, then)) return enqueue(vm, v, then, p, 4);
    }
    return settle(vm, p, 1, v);
}

pub fn reject(vm: *Vm, p: Value, reason: Value) Error!void {
    if (vm.obj(p).b != 0) return;
    return settle(vm, p, 2, reason);
}

/// Sets `p`'s state and queues its reactions. Allocates every job before it changes `p`.
fn settle(vm: *Vm, p: Value, state: u32, v: Value) Error!void {
    const o = vm.obj(p);
    assert(o.b == 0);
    const n = o.c;
    try reserveJobs(vm, n);
    const fresh = vm.obj(p);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const r = vm.heap.raw(Value, vm.obj(p).a)[i * 4 ..][0..4];
        const kind: u32 = @intFromFloat(r[3].asNumber());
        pushJob(vm, reactionHandler(r[0], r[1], state, kind), v, r[2], reactionTag(state, kind));
    }
    fresh.b = state;
    fresh.value = v;
    fresh.c = 0;
    fresh.a = 0;
}

/// Registers a reaction on promise `p`, or queues it when `p` has settled.
pub fn addReaction(vm: *Vm, p: Value, on_ok: Value, on_err: Value, target: Value, kind: u32) Error!void {
    const o = vm.obj(p);
    if (o.b != 0) {
        const state = o.b;
        return enqueue(vm, reactionHandler(on_ok, on_err, state, kind), o.value, target, reactionTag(state, kind));
    }
    const cap: u32 = if (o.a == 0) 0 else (vm.heap.header(o.a).size - 16) / 32;
    if (o.c == cap) {
        const cell = try vm.heap.rawCell(.values, @max(2, cap * 2) * 32);
        const fresh = vm.obj(p);
        if (fresh.a != 0) @memcpy(vm.heap.raw(Value, cell)[0 .. fresh.c * 4], vm.heap.raw(Value, fresh.a)[0 .. fresh.c * 4]);
        fresh.a = cell;
    }
    const fresh = vm.obj(p);
    const r = vm.heap.raw(Value, fresh.a)[fresh.c * 4 ..][0..4];
    r.* = .{ on_ok, on_err, target, Value.number(@floatFromInt(kind)) };
    fresh.c += 1;
}

/// The job tag for a reaction of `kind` (0 `then`, 1 `await`, 2 adoption) to `state`.
fn reactionTag(state: u32, kind: u32) u32 {
    assert(state == 1 or state == 2);
    assert(kind <= 2);
    return if (kind == 1) state + 1 else state - 1;
}

fn reactionHandler(on_ok: Value, on_err: Value, state: u32, kind: u32) Value {
    assert(state == 1 or state == 2);
    if (kind != 0) return .undefined;
    return if (state == 1) on_ok else on_err;
}

fn reserveJobs(vm: *Vm, n: u32) Error!void {
    const used = vm.job_len - vm.job_head;
    const cap: u32 = if (vm.jobs == 0) 0 else (vm.heap.header(vm.jobs).size - 16) / 32;
    if (vm.job_len + n <= cap) return;
    const fresh_cap = @max(16, (used + n) * 2);
    const cell = try vm.heap.rawCell(.values, fresh_cap * 32);
    if (used > 0) {
        @memcpy(vm.heap.raw(Value, cell)[0 .. used * 4], vm.heap.raw(Value, vm.jobs)[vm.job_head * 4 .. vm.job_len * 4]);
    }
    vm.jobs = cell;
    vm.job_head = 0;
    vm.job_len = used;
    assert(vm.job_len + n <= fresh_cap);
}

fn pushJob(vm: *Vm, handler: Value, arg: Value, target: Value, tag: u32) void {
    const j = vm.heap.raw(Value, vm.jobs)[vm.job_len * 4 ..][0..4];
    j.* = .{ handler, arg, target, Value.number(@floatFromInt(tag)) };
    vm.job_len += 1;
}

pub fn enqueue(vm: *Vm, handler: Value, arg: Value, target: Value, tag: u32) Error!void {
    try reserveJobs(vm, 1);
    pushJob(vm, handler, arg, target, tag);
}

/// Save registers below the resume destination. Delegation keeps both iterator registers.
pub fn suspendFrame(vm: *Vm, f: *const Frame, pc: u32, end: u32) Error!Value {
    assert(end <= vm.sp);
    assert(end >= f.base);
    const n = end - f.base;
    const nh = vm.nh - f.handlers;
    const values = try vm.heap.rawCell(.values, (5 + n) * 8);
    const meta = try vm.heap.rawCell(.bytes, (4 + nh * 3) * 4);
    const act = try vm.newObject(0, .activation);
    const vs = vm.heap.raw(Value, values);
    vs[0] = Value.object(f.closure);
    vs[1] = Value.object(f.code);
    vs[2] = f.this;
    vs[3] = f.rest;
    vs[4] = if (f.promise == 0) .undefined else Value.object(f.promise);
    @memcpy(vs[5..][0..n], vm.stack[f.base..][0..n]);
    const m = vm.heap.raw(u32, meta);
    m[0] = pc;
    m[1] = n;
    m[2] = nh;
    m[3] = 0;
    var i: u32 = 0;
    while (i < nh) : (i += 1) {
        const h = vm.handlers[f.handlers + i];
        m[4 + i * 3] = @backingInt(h.kind);
        m[5 + i * 3] = h.pc;
        m[6 + i * 3] = h.sp - f.base;
    }
    const o = vm.obj(act);
    o.a = values;
    o.b = meta;
    return act;
}

/// A different caller can resume the activation. Reserve its largest register window,
/// including the same scratch space as run.enter, even when few locals survived the pause.
pub fn fits(vm: *Vm, base: u32, values: []const Value, saved: u32) bool {
    const code = vm.heap.code(values[1].payload());
    assert(base <= vm.stack.len);
    assert(saved >= code.nslots);
    return @max(saved + 64, code.nslots + code.stack + 16) < vm.stack.len - base;
}

/// Pushes a frame from `activation` at the top of the stack, ready to step, with `flags` and
/// `derived` (a generator frame's generator object).
pub fn resumeFrame(vm: *Vm, activation: Value, flags: u8, derived: u32) Error!void {
    const o = vm.obj(activation);
    const vs = vm.heap.raw(Value, o.a);
    const m = vm.heap.raw(u32, o.b);
    const n = m[1];
    const nh = m[2];
    if (vm.fp >= vm.frames.len or !fits(vm, vm.sp, vs, n) or vm.nh + nh > vm.handlers.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    const base = vm.sp;
    @memcpy(vm.stack[base..][0..n], vs[5..][0..n]);
    vm.sp = base + n;
    vm.frames[vm.fp] = .{
        .closure = vs[0].payload(),
        .code = vs[1].payload(),
        .pc = m[0],
        .base = base,
        .ret_sp = base,
        .this = vs[2],
        .rest = vs[3],
        .promise = if (vs[4] == .undefined) 0 else vs[4].payload(),
        .derived = derived,
        .handlers = vm.nh,
        .via = vm.via,
        .flags = flags,
    };
    vm.fp += 1;
    var i: u32 = 0;
    while (i < nh) : (i += 1) {
        vm.handlers[vm.nh] = .{ .kind = @fromBackingInt(@as(u8, @intCast(m[4 + i * 3]))), .pc = m[5 + i * 3], .sp = base + m[6 + i * 3] };
        vm.nh += 1;
    }
}

/// Runs queued jobs until none is left. Returns early when the fuel runs out or `exit()` runs.
pub fn runJobs(vm: *Vm) vm_mod.Status {
    assert(vm.fp == 0);
    var retried = false;
    while (vm.job_head < vm.job_len) {
        // A job that needs a collection runs again after it, and spends its fuel once.
        const fuel = vm.fuel;
        const overdraft = vm.fuel_overdraft;
        const charged = vm.fuel_charged;
        const head = vm.job_head;
        const status = runJob(vm) catch |err| switch (err) {
            error.NeedGc => {
                if (retried) return .threw;
                vm.fuel = fuel;
                vm.fuel_overdraft = overdraft;
                vm.fuel_charged = charged;
                gc.collect(vm);
                retried = true;
                continue;
            },
            error.Throw, error.NeedJs => blk: {
                if (err == error.NeedJs) vm_mod.conversionError(vm);
                // A job that threw before it entered a frame is consumed, or the loop would
                // run it again without spending fuel.
                if (vm.fp == 0 and vm.job_head == head) {
                    vm.job_head += 1;
                    break :blk .threw;
                }
                break :blk run_mod.unwind(vm, 0) orelse run_mod.run(vm, 0);
            },
        };
        retried = false;
        if (status == .out_of_fuel or status == .exited) return status;
    }
    vm.job_head = 0;
    vm.job_len = 0;
    return .done;
}

fn runJob(vm: *Vm) Error!vm_mod.Status {
    const j = vm.heap.raw(Value, vm.jobs)[vm.job_head * 4 ..][0..4].*;
    const tag: u32 = @intFromFloat(j[3].asNumber());
    switch (tag) {
        0, 1 => {
            if (!vm_mod.isCallable(vm, j[0])) {
                if (tag == 0) try resolve(vm, j[2], j[1]) else try reject(vm, j[2], j[1]);
                vm.job_head += 1;
                return .done;
            }
            return callJob(vm, j[0], .undefined, &.{j[1]}, j[2]);
        },
        2, 3 => {
            try resumeFrame(vm, j[2], vm_mod.flag_resumed, 0);
            vm.job_head += 1;
            if (tag == 2) {
                vm.land(vm.sp, j[1]);
            } else {
                vm.exception = j[1];
                if (run_mod.unwind(vm, 0)) |status| return status;
            }
            return run_mod.run(vm, 0);
        },
        4 => {
            if (j[1] == .undefined) {
                try addReaction(vm, j[0], .undefined, .undefined, j[2], 2);
                vm.job_head += 1;
                return .done;
            }
            const fns = try @import("builtins.zig").resolvingFunctions(vm, j[2]);
            const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("thenableJob"));
            assert(vm_mod.isCallable(vm, f));
            const call_args = [_]Value{ j[0], fns[0], fns[1], j[2], j[1] };
            return callJob(vm, f, .undefined, &call_args, .undefined);
        },
        5 => {
            const fns = try @import("builtins.zig").resolvingFunctions(vm, j[2]);
            const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("thenableJob"));
            assert(vm_mod.isCallable(vm, f));
            return callJob(vm, f, .undefined, &.{ j[0], fns[0], fns[1], j[2] }, .undefined);
        },
        else => unreachable,
    }
}

/// Calls `handler` as a job whose completion settles `derived` (when it is a promise).
fn callJob(vm: *Vm, handler: Value, this: Value, args: []const Value, derived: Value) Error!vm_mod.Status {
    const o = vm.obj(handler);
    // A native other than a resolving function may redirect to a JavaScript path, as `String`
    // does for an object, and a special one, such as a bound function, needs the call path
    // `invokeNative` lacks. A JavaScript frame calls it, which settles `derived` as any
    // handler's frame does.
    const builtins = @import("builtins.zig");
    const special = if (o.class == .native) builtins.special(o.a) else null;
    const resolving = if (special) |s| s == .resolve_fn or s == .reject_fn else false;
    if (o.class == .native and !resolving) {
        assert(args.len <= 4);
        const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("applyHandler"));
        assert(vm_mod.isCallable(vm, f));
        var call_args: [6]Value = undefined;
        call_args[0] = handler;
        call_args[1] = this;
        @memcpy(call_args[2..][0..args.len], args);
        return callDirect(vm, f, .undefined, call_args[0 .. 2 + args.len], derived);
    }
    return callDirect(vm, handler, this, args, derived);
}

/// `callJob` for a handler `invokeNative` or a frame can run.
fn callDirect(vm: *Vm, handler: Value, this: Value, args: []const Value, derived: Value) Error!vm_mod.Status {
    const o = vm.obj(handler);
    if (o.class == .native) {
        // Only a resolving function reaches here, and a second call of one changes nothing, so
        // the job stays queued until `derived` settles: a settlement that needs a collection
        // runs the whole job again instead of leaving `derived` pending.
        const result = @import("builtins.zig").invokeNative(vm, handler, this, args) catch |err| {
            if (err == error.NeedJs) vm_mod.conversionError(vm);
            if (err == error.NeedGc) return err;
            // The derived promise rejects, as for a JavaScript handler.
            if (derived.isObject()) try reject(vm, derived, vm.exception);
            vm.job_head += 1;
            return .done;
        };
        assert(vm.redirect == .undefined);
        if (derived.isObject()) try resolve(vm, derived, result);
        vm.job_head += 1;
        return .done;
    }
    const base = vm.sp;
    vm.stack[base] = handler;
    @memcpy(vm.stack[base + 1 ..][0..args.len], args);
    vm.sp = base + 1 + @as(u32, @intCast(args.len));
    vm.pending_derived = if (derived.isObject()) derived.payload() else 0;
    run_mod.enter(vm, handler, this, base, base + 1, @intCast(args.len), vm_mod.flag_job) catch |err| {
        vm.sp = base;
        return err;
    };
    vm.job_head += 1;
    return run_mod.run(vm, 0);
}
