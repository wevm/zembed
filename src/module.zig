//! ES modules for hosts that load them: the natives of `modules.js`, which links and
//! evaluates module graphs, and the host's surface, after djs's `crates/djs-core/src/vm/
//! module.rs` at `21eda41a`. A host supplies a `Loader`, which resolves specifiers to keys
//! and returns each key's source synchronously, so the engine does no I/O. The records live
//! in the realm, so a snapshot carries a loaded graph.
//!
//! Only a build whose root declares `zjs_modules` serves modules (`compiler.modules`). djs
//! serves them only to native embedders as well, behind its `embed` feature, which its wasm
//! leaves out (djs D3175), so Code Mode cells and the TypeScript package load no modules.
//! `import()` loads, links, and evaluates through the same loader, synchronously, as djs's
//! host answers it.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const compiler = @import("compiler.zig");
const ops = @import("ops.zig");
const gc = @import("gc.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Native = builtins.Native;
const arg = builtins.arg;

pub const source = @embedFile("modules.js");

/// The host side of module loading. Specifiers and keys are opaque strings: the engine gives
/// them no URL or path meaning, and loads each key once. A slice a function returns lives
/// until the next call into the loader.
pub const Loader = struct {
    ctx: *anyopaque,
    /// The key of the module `specifier` names when module `referrer` imports it, null for
    /// the entry. Null when nothing resolves.
    resolve: *const fn (ctx: *anyopaque, specifier: []const u8, referrer: ?[]const u8) ?[]const u8,
    /// The source of module `key`, or null when it has none.
    load: *const fn (ctx: *anyopaque, key: []const u8) ?[]const u8,
};

const names = [_][]const u8{ "boxGet", "boxSet", "closure", "fetch", "newBox", "resolve", "source" };

pub const table = if (compiler.modules) [_]Native{
    .{ .path = "%modules.boxGet", .len = 2, .f = boxGet },
    .{ .path = "%modules.boxSet", .len = 2, .f = boxSet },
    .{ .path = "%modules.closure", .len = 3, .f = closure },
    .{ .path = "%modules.fetch", .len = 1, .f = fetch },
    .{ .path = "%modules.newBox", .len = 1, .f = newBox },
    .{ .path = "%modules.resolve", .len = 2, .f = resolve },
    .{ .path = "%modules.source", .len = 1, .f = sourceOf },
} else [_]Native{};

comptime {
    if (compiler.modules) for (names, table) |n, t| assert(std.mem.eql(u8, t.path["%modules.".len..], n));
}

/// `newBox(v)`: a box holding `v`, or an uninitialized one without an argument.
fn newBox(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const b = try vm.newObject(0, .box);
    vm.obj(b).value = if (args.len == 0) .hole else args[0];
    return b;
}

fn isBox(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .box;
}

/// `boxGet(box, name)`: the box's value, or quickjs-ng's ReferenceError for `name` while it
/// is uninitialized.
fn boxGet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const b = arg(args, 0);
    assert(isBox(vm, b));
    const v = vm.obj(b).value;
    if (v != .hole) return v;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const name = arg(args, 1);
    if (name.isString()) vm.heap.writeUtf8(name.payload(), &w) catch {};
    w.writeAll(" is not initialized") catch {};
    return vm.throwError(vm.realm.reference_error, w.buffered());
}

/// `boxSet(box, v)`.
fn boxSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const b = arg(args, 0);
    assert(isBox(vm, b));
    vm.obj(b).value = arg(args, 1);
    return .undefined;
}

/// `closure(template, env, k)`: the body of the module whose top function `template` runs,
/// capturing the boxes of array `env`, for `k` -1, or else the function that code constant
/// `k` of the top function holds, which captures the boxes its declarations name.
fn closure(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const top = vm.obj(arg(args, 0)).a;
    const k = arg(args, 2).asNumber();
    const code_at = if (k < 0) top else vm.heap.raw(Value, vm.heap.code(top).consts)[@intFromFloat(k)].payload();
    const n: u32 = if (k < 0) vm.heap.code(code_at).nslots else vm.heap.code(code_at).ncaps;
    const caps = try vm.heap.rawCell(.values, n * 8);
    const f = try vm.newObject(ops.closureProto(vm, vm.heap.code(code_at).flags), .closure);
    const env = vm.elements(arg(args, 1));
    const descs = vm.heap.raw(u32, vm.heap.code(code_at).caps);
    const out = vm.heap.raw(Value, caps)[0..n];
    for (out, 0..) |*cap, i| {
        // The top function captures nothing, so each function capture names a declaration.
        const d: u32 = if (k < 0) @intCast(i) else descs[i];
        assert(k < 0 or d == std.math.maxInt(u32) or d & 1 == 0);
        const at = if (k < 0) d else d >> 1;
        const ok = d != std.math.maxInt(u32) and at < env.len and isBox(vm, env[at]);
        cap.* = if (ok) env[at] else .undefined;
    }
    const o = vm.obj(f);
    o.a = code_at;
    o.b = caps;
    o.c = n;
    return f;
}

/// `resolve(specifier, referrer)`: the key the host's loader resolves, with a null referrer
/// for the entry.
fn resolve(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader: *const Loader = @ptrCast(@alignCast(vm.module_loader orelse return vm.throwType("no module loader", .{})));
    var spec_buf: [1024]u8 = undefined;
    var ref_buf: [1024]u8 = undefined;
    const specifier = try text(vm, arg(args, 0), &spec_buf);
    const referrer = if (arg(args, 1).isString()) try text(vm, arg(args, 1), &ref_buf) else null;
    const key = loader.resolve(loader.ctx, specifier, referrer) orelse {
        var buf: [1100]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "could not resolve module '{s}'", .{specifier}) catch "could not resolve module";
        return vm.throwError(vm.realm.reference_error, message);
    };
    return Value.string(try vm.heap.utf8(key));
}

/// `fetch(key)`: the loader's source of `key` compiled as a module, as the array of its top
/// function's closure and its entries' JSON (`compiler.compileModule`).
fn fetch(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader: *const Loader = @ptrCast(@alignCast(vm.module_loader orelse return vm.throwType("no module loader", .{})));
    const gpa = vm.compile_gpa orelse return vm.throwType("no module loader", .{});
    var key_buf: [1024]u8 = undefined;
    const key = try text(vm, arg(args, 0), &key_buf);
    const src = loader.load(loader.ctx, key) orelse return loadError(vm, key);
    const n: u32 = @intCast(src.len);
    const cell = try vm.heap.rawCell(.bytes, n);
    vm.heap.header(cell).len = n;
    @memcpy(vm.heap.raw(u8, cell)[0..n], src);
    var meta: std.ArrayList(u8) = .empty;
    defer meta.deinit(gpa);
    var message: [256]u8 = undefined;
    var diag: compiler.Diagnostic = .{};
    const code = compiler.compileModule(gpa, &vm.heap, vm.heap.raw(u8, cell)[0..n], cell, key, &diag, &meta, &message) catch |err| switch (err) {
        error.NeedGc => return error.NeedGc,
        error.OutOfMemory => return vm.throwError(vm.realm.internal_error, "out of memory"),
        error.Syntax => return vm.throwError(vm.realm.syntax_error, diag.message),
    };
    const template = try ops.makeClosure(vm, Value.object(code));
    const meta_text = try vm.heap.utf8(meta.items);
    const out = try vm.newArray(2);
    vm.elements(out)[0] = template;
    vm.elements(out)[1] = Value.string(meta_text);
    return out;
}

/// `source(key)`: the loader's source of `key` as a string, for a JSON module.
fn sourceOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader: *const Loader = @ptrCast(@alignCast(vm.module_loader orelse return vm.throwType("no module loader", .{})));
    var key_buf: [1024]u8 = undefined;
    const key = try text(vm, arg(args, 0), &key_buf);
    const src = loader.load(loader.ctx, key) orelse return loadError(vm, key);
    return Value.string(try vm.heap.utf8(src));
}

fn loadError(vm: *Vm, key: []const u8) Error {
    var buf: [1100]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "could not load module '{s}'", .{key}) catch "could not load module";
    return vm.throwError(vm.realm.reference_error, message);
}

/// String `v` as UTF-8 in `buf`. An identifier longer than `buf` throws a RangeError, so
/// the loader never sees a cut key that could name another module.
fn text(vm: *Vm, v: Value, buf: []u8) Error![]const u8 {
    assert(buf.len > 0);
    if (!v.isString()) return "";
    var w: std.Io.Writer = .fixed(buf);
    vm.heap.writeUtf8(v.payload(), &w) catch {
        const message = "module identifier longer than 1024 bytes";
        return vm.throwError(vm.realm.range_error, message);
    };
    assert(w.buffered().len <= buf.len);
    return w.buffered();
}

/// The `import_call` instruction: `[specifier, options, referrer] -> [promise]`, which
/// `modules.js` serves. Only a build with modules compiles it.
pub fn importCall(vm: *Vm, next: u32) Error!bool {
    if (!compiler.modules) unreachable;
    if (vm.realm.modules == 0) return vm.throwType("modules are not enabled", .{});
    const args = [_]Value{ Value.number(3), vm.peek(2), vm.peek(1), vm.peek(0) };
    const f = Value.object(vm.realm.modules);
    try @import("run.zig").invoke(vm, f, .undefined, &args, vm.sp - 3, next, 0);
    return true;
}

/// What `enable` and the host calls return, as `js.Outcome` does.
pub const Outcome = @import("zembed.zig").Outcome;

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
    const js = @import("zembed.zig");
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
    try vm_mod.setOwn(engine, Value.object(engine.realm.global), try engine.key("__intrinsics"), I, vm_mod.prop_hidden);
    inline for (names) |n| {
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
pub fn load(engine: *Vm, gpa: std.mem.Allocator, loader: *const Loader, specifier: []const u8) Outcome {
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
    const js = @import("zembed.zig");
    const args = [_]Value{ Value.number(@floatFromInt(op)), Value.string(s) };
    return js.call(engine, Value.object(engine.realm.modules), .undefined, &args);
}
