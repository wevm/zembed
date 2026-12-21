//! Host calls shared by script execution and the module loader. The caller owns the stack
//! below `base` and the frames below `floor` until a paused call finishes.

const std = @import("std");
const assert = std.debug.assert;
const Value = @import("heap.zig").Value;
const vm = @import("vm.zig");
const Vm = vm.Vm;
const compiler = @import("compiler.zig");
const run = @import("run.zig");
const builtins = @import("builtins.zig");
const gc = @import("gc.zig");

pub const Outcome = union(enum) {
    value: Value,
    threw: Value,
    syntax: compiler.Diagnostic,
    out_of_fuel,
    exited,
    out_of_memory,
};
/// Compiles `src` as source `source` and runs it to completion. A module's value is its
/// promise.
pub fn evaluate(
    engine: *Vm,
    gpa: std.mem.Allocator,
    src: []const u8,
    kind: compiler.Kind,
    source: u32,
) Outcome {
    const closure = switch (compile(engine, gpa, src, kind, source)) {
        .value => |f| f,
        else => |other| return other,
    };
    // A script's `this` is the global object, strict or not, and a module's is undefined
    // (ECMA-262 16.1.6, ScriptEvaluation, and 16.2.1.6.4, InitializeEnvironment).
    const this: Value = if (kind.isScript()) Value.object(engine.realm.global) else .undefined;
    return call(engine, closure, this, &.{});
}

/// Compiles `src` as source `source` into a function that runs it, without running it.
pub fn compile(
    engine: *Vm,
    gpa: std.mem.Allocator,
    src: []const u8,
    kind: compiler.Kind,
    source: u32,
) Outcome {
    // The Function constructors compile with the allocator the host compiles with.
    engine.compile_gpa = gpa;
    var diag: compiler.Diagnostic = .{};
    var attempt: u32 = 0;
    var retry: gc.Retry = .{};
    const code = while (attempt < 2) : (attempt += 1) {
        break compiler.compile(
            gpa,
            &engine.heap,
            src,
            kind,
            source,
            engine.realm.modules != 0,
            &diag,
        ) catch |err| switch (err) {
            error.Syntax => return .{ .syntax = diag },
            error.OutOfMemory => return .out_of_memory,
            error.NeedGc => {
                // A collection that made room on a growable heap spends no attempt.
                if (retry.round(engine) and attempt > 0) attempt -= 1;
                continue;
            },
        };
    } else return .out_of_memory;
    const closure = newClosure(engine, code) catch {
        gc.collect(engine);
        return .out_of_memory;
    };
    assert(closure.isObject());
    return .{ .value = closure };
}

/// Compile inside a native call. The interpreter owns collection and retries this instruction.
pub fn compileDeferred(engine: *Vm, src: []const u8) vm.Error!Value {
    assert(engine.compile_gpa != null);
    var diag: compiler.Diagnostic = .{};
    const code = compiler.compile(
        engine.compile_gpa.?,
        &engine.heap,
        src,
        .script,
        3,
        engine.realm.modules != 0,
        &diag,
    ) catch |err| switch (err) {
        error.Syntax => return engine.throwError(engine.realm.syntax_error, diag.message),
        error.OutOfMemory, error.NeedGc => return error.NeedGc,
    };
    assert(engine.heap.code(code).ncaps == 0);
    const closure = try newClosure(engine, code);
    // Match eval's per-byte cost after the last allocation, including on a GC retry.
    try @import("bigint.zig").charge(engine, src.len * 4);
    return closure;
}

fn newClosure(engine: *Vm, code: u32) vm.Error!Value {
    const f = try engine.newObject(engine.realm.function, .closure);
    const caps = try engine.heap.rawCell(.values, 0);
    const o = engine.objMut(f);
    o.a = code;
    o.b = caps;
    return f;
}

/// Calls `f` with `this` and `args` from the host and runs it until it returns.
pub fn call(engine: *Vm, f: Value, this: Value, args: []const Value) Outcome {
    const floor = engine.fp;
    const base = engine.sp;
    if (base + args.len + 2 >= engine.stack.len) return .{ .threw = .undefined };
    engine.stack[base] = this;
    engine.stack[base + 1] = f;
    @memcpy(engine.stack[base + 2 ..][0..args.len], args);
    engine.sp = base + 2 + @as(u32, @intCast(args.len));
    if (!vm.isCallable(engine, f)) {
        engine.sp = base;
        return .{ .threw = .undefined };
    }
    if (engine.obj(f).class == .native) {
        const result = builtins.invokeNative(engine, f, this, args) catch |err| {
            if (err == error.NeedJs) vm.conversionError(engine);
            if (err == error.NeedHost) vm.hostCallError(engine);
            engine.sp = base;
            return .{ .threw = engine.exception };
        };
        engine.sp = base;
        return .{ .value = result };
    }
    var retried = false;
    var retry: gc.Retry = .{};
    while (true) {
        // The stack is a root, so after a collection it holds the moved callee and `this`,
        // where the parameters still name the cells' old offsets.
        const callee = engine.stack[base + 1];
        const self = engine.stack[base];
        run.enter(
            engine,
            callee,
            self,
            base,
            base + 2,
            @intCast(args.len),
            vm.flag_host,
        ) catch |err| switch (err) {
            error.NeedGc => {
                if (retried and engine.heap.growth.grow == null) {
                    engine.sp = base;
                    return .out_of_memory;
                }
                // A collection that made room on a growable heap allows another retry.
                if (!retry.round(engine) and retried) {
                    engine.sp = base;
                    return .out_of_memory;
                }
                retried = true;
                continue;
            },
            error.Throw, error.NeedJs, error.NeedHost => {
                if (err == error.NeedJs) vm.conversionError(engine);
                if (err == error.NeedHost) vm.hostCallError(engine);
                engine.sp = base;
                return .{ .threw = engine.exception };
            },
        };
        break;
    }
    return finish(engine, floor, base);
}

pub fn finish(engine: *Vm, floor: u32, base: u32) Outcome {
    const status = run.run(engine, floor);
    switch (status) {
        .done => {
            assert(engine.sp == base + 1);
            engine.sp = base;
            return .{ .value = engine.stack[base] };
        },
        .threw => {
            engine.sp = base;
            return .{ .threw = engine.exception };
        },
        .out_of_fuel => {
            engine.paused = .{ .kind = .call, .floor = floor, .base = base };
            return .out_of_fuel;
        },
        .exited => {
            engine.sp = base;
            return .exited;
        },
    }
}
