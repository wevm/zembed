//! ES modules for hosts that load them: the host runs `modules.js` to link and
//! evaluate module graphs. A `Loader` resolves specifiers to keys
//! and returns each key's source synchronously, so the engine does no I/O. The records live
//! in the realm, so a snapshot carries a loaded graph.
//!
//! Only a build whose root declares `zembed_modules` serves modules (`compiler.modules`).
//! `import()` loads, links, and evaluates synchronously through the same loader.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const compiler = @import("compiler.zig");
const gc = @import("gc.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
pub const source = @embedFile("modules.js");

const natives = @import("module_natives.zig");
const js = @import("execution.zig");
pub const Loader = natives.Loader;
pub const table = natives.table;
pub const importCall = natives.importCall;

/// What `enable` and the host calls return, as `js.Outcome` does.
pub const Outcome = js.Outcome;

/// Runs `modules.js` in the realm, once, before any module loads. A host calls it after
/// `init` or `restore` and before any code that could change the realm's builtins runs.
pub fn enable(engine: *Vm, gpa: std.mem.Allocator) Outcome {
    comptime assert(compiler.modules);
    if (engine.realm.modules != 0) return .{ .value = .undefined };
    var attempt: u32 = 0;
    while (attempt < 2) : (attempt += 1) {
        intrinsics(engine) catch |err| switch (err) {
            error.NeedGc => {
                gc.collect(engine);
                continue;
            },
            else => return .{ .threw = engine.exception },
        };
        break;
    } else return .out_of_memory;
    const outcome = js.evaluate(engine, gpa, source, .script, 0);
    if (outcome != .value) return outcome;
    const g = Value.object(engine.realm.global);
    const k = engine.key("__intrinsics") catch return .out_of_memory;
    const I = vm_mod.getProp(engine, g, k) catch return .out_of_memory;
    const kf = engine.key("modules") catch return .out_of_memory;
    const f = vm_mod.getProp(engine, I, kf) catch return .out_of_memory;
    vm_mod.deleteOwn(engine, g.payload(), k);
    assert(vm_mod.isCallable(engine, f));
    engine.realm.modules = f.payload();
    return .{ .value = .undefined };
}

/// Sets the global `__intrinsics` that `modules.js` reads: its natives and the builtins'
/// `performThen`.
fn intrinsics(engine: *Vm) Error!void {
    const I = try engine.newObject(engine.realm.object, .plain);
    try vm_mod.setOwn(
        engine,
        Value.object(engine.realm.global),
        try engine.key("__intrinsics"),
        I,
        vm_mod.prop_hidden,
    );
    inline for (natives.names) |n| {
        const f = try builtins.newNative(engine, builtins.nativeId("%modules." ++ n));
        try vm_mod.setOwn(engine, I, try engine.key(n), f, 0);
    }
    const then = try builtins.newNative(engine, builtins.nativeId("__intrinsics.performThen"));
    try vm_mod.setOwn(engine, I, try engine.key("performThen"), then, 0);
}

/// Loads the module `specifier` names and every module it imports through `loader`, and
/// links the graph: the module's key, as a string. A module already loaded loads once. A
/// SyntaxError of a source, a link error, or a loader failure throws, and forgets the
/// modules this call loaded.
pub fn load(
    engine: *Vm,
    gpa: std.mem.Allocator,
    loader: *const Loader,
    specifier: []const u8,
) Outcome {
    setLoader(engine, loader);
    return dispatch(engine, gpa, 0, specifier);
}

/// Sets the loader that `load` and `import()` use, which must live as long as the engine
/// may load modules, or null to load none.
pub fn setLoader(engine: *Vm, loader: ?*const Loader) void {
    engine.module_loader = loader;
}

/// Evaluates loaded module `key`: the promise of its evaluation (ECMA-262 16.2.1.5.3).
pub fn evaluate(engine: *Vm, gpa: std.mem.Allocator, key: []const u8) Outcome {
    return dispatch(engine, gpa, 1, key);
}

/// The namespace object of loaded module `key`.
pub fn namespace(engine: *Vm, gpa: std.mem.Allocator, key: []const u8) Outcome {
    return dispatch(engine, gpa, 2, key);
}

/// Calls the function `modules.js` returned with operation `op` and string `operand`.
fn dispatch(engine: *Vm, gpa: std.mem.Allocator, op: u8, operand: []const u8) Outcome {
    assert(engine.realm.modules != 0);
    engine.compile_gpa = gpa;
    const s = engine.heap.utf8(operand) catch blk: {
        gc.collect(engine);
        break :blk engine.heap.utf8(operand) catch return .out_of_memory;
    };
    const args = [_]Value{ Value.number(@floatFromInt(op)), Value.string(s) };
    return js.call(engine, Value.object(engine.realm.modules), .undefined, &args);
}
