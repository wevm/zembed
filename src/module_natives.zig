//! Native module operations for `modules.js` and dynamic import. Only the host module
//! starts an evaluation. These operations run inside an existing call.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const compiler = @import("compiler.zig");
const ops = @import("ops.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Native = builtins.Native;
const arg = builtins.arg;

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

pub const names = [_][]const u8{
    "boxGet",
    "boxSet",
    "closure",
    "fetch",
    "lockNamespace",
    "newBox",
    "resolve",
    "source",
};

pub const table = if (compiler.modules) [_]Native{
    .{ .path = "%modules.boxGet", .len = 2, .f = boxGet },
    .{ .path = "%modules.boxSet", .len = 2, .f = boxSet },
    .{ .path = "%modules.closure", .len = 3, .f = closure },
    .{ .path = "%modules.fetch", .len = 1, .f = fetch },
    .{ .path = "%modules.lockNamespace", .len = 1, .f = lockNamespace },
    .{ .path = "%modules.newBox", .len = 1, .f = newBox },
    .{ .path = "%modules.resolve", .len = 2, .f = resolve },
    .{ .path = "%modules.source", .len = 1, .f = sourceOf },
} else [_]Native{};

comptime {
    if (compiler.modules) for (names, table) |n, t|
        assert(std.mem.eql(u8, t.path["%modules.".len..], n));
}

// Private fields attach to the namespace itself and bypass its proxy traps.
fn lockNamespace(vm: *Vm, _: Value, args: []const Value) Error!Value {
    assert(args.len == 1);
    assert(vm_mod.isProxy(vm, args[0]));
    vm.objMut(args[0]).lock |= heap_mod.lock_closed;
    return args[0];
}

/// `newBox(v)`: a box holding `v`, or an uninitialized one without an argument.
fn newBox(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const b = try vm.newObject(0, .box);
    vm.objMut(b).value = if (args.len == 0) .hole else args[0];
    return b;
}

fn isBox(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .box;
}

/// `boxGet(box, name)`: the box's value, or the ReferenceError for `name` while it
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
    vm.objMut(b).value = arg(args, 1);
    return .undefined;
}

/// `closure(template, env, k)`: the body of the module whose top function `template` runs,
/// capturing the boxes of array `env`, for `k` -1, or else the function that code constant
/// `k` of the top function holds, which captures the boxes its declarations name.
fn closure(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const top = vm.obj(arg(args, 0)).a;
    const k = arg(args, 2).asNumber();
    const code_at = if (k < 0)
        top
    else
        vm.heap.raw(Value, vm.heap.code(top).consts)[@intFromFloat(k)].payload();
    const n: u32 = if (k < 0) vm.heap.code(code_at).nslots else vm.heap.code(code_at).ncaps;
    const caps = try vm.heap.rawCell(.values, n * 8);
    const f = try vm.newObject(ops.closureProto(vm, vm.heap.code(code_at).flags), .closure);
    // A module's declaration slots can skip indices, so boxes can live outside the buffer.
    const env = arg(args, 1);
    const descs = vm.heap.raw(u32, vm.heap.code(code_at).caps);
    const out = vm.heap.rawMut(Value, caps)[0..n];
    for (out, 0..) |*cap, i| {
        // The top function captures nothing, so each function capture names a declaration.
        const d: u32 = if (k < 0) @intCast(i) else descs[i];
        if (!(k < 0) and d != std.math.maxInt(u32)) assert(d & 1 == 0);
        const at = if (k < 0) d else d >> 1;
        cap.* = .undefined;
        if (d == std.math.maxInt(u32) or at >= vm.obj(env).b) continue;
        const box = try vm_mod.readElement(vm, env, at);
        if (isBox(vm, box)) cap.* = box;
    }
    const o = vm.objMut(f);
    o.a = code_at;
    o.b = caps;
    o.c = n;
    return f;
}

fn currentLoader(vm: *Vm) Error!*const Loader {
    const loader = vm.module_loader orelse return vm.throwType("no module loader", .{});
    return @ptrCast(@alignCast(loader));
}

/// `resolve(specifier, referrer)`: the key the host's loader resolves, with a null referrer
/// for the entry.
fn resolve(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader = try currentLoader(vm);
    var spec_buf: [1024]u8 = undefined;
    var ref_buf: [1024]u8 = undefined;
    const specifier = try text(vm, arg(args, 0), &spec_buf);
    const referrer = if (arg(args, 1).isString()) try text(vm, arg(args, 1), &ref_buf) else null;
    const key = loader.resolve(loader.ctx, specifier, referrer) orelse {
        var buf: [1100]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buf,
            "could not resolve module '{s}'",
            .{specifier},
        ) catch "could not resolve module";
        return vm.throwError(vm.realm.reference_error, message);
    };
    return Value.string(try vm.heap.utf8(key));
}

/// `fetch(key)`: the loader's source of `key` compiled as a module, as the array of its top
/// function's closure and its entries' JSON (`compiler.compileModule`).
fn fetch(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader = try currentLoader(vm);
    const gpa = vm.compile_gpa orelse return vm.throwType("no module loader", .{});
    var key_buf: [1024]u8 = undefined;
    const key = try text(vm, arg(args, 0), &key_buf);
    const src = loader.load(loader.ctx, key) orelse return loadError(vm, key);
    const n: u32 = @intCast(src.len);
    const cell = try vm.heap.rawCell(.bytes, n);
    vm.heap.headerMut(cell).len = n;
    @memcpy(vm.heap.rawMut(u8, cell)[0..n], src);
    var meta: std.ArrayList(u8) = .empty;
    defer meta.deinit(gpa);
    var message: [256]u8 = undefined;
    var diag: compiler.Diagnostic = .{};
    const code = compiler.compileModule(
        gpa,
        &vm.heap,
        vm.heap.raw(u8, cell)[0..n],
        cell,
        key,
        &diag,
        &meta,
        &message,
    ) catch |err| switch (err) {
        error.NeedGc => return error.NeedGc,
        error.OutOfMemory => return vm.throwError(vm.realm.internal_error, "out of memory"),
        error.Syntax => return vm.throwError(vm.realm.syntax_error, diag.message),
    };
    const template = try ops.makeClosure(vm, Value.object(code));
    const meta_text = try vm.heap.utf8(meta.items);
    const out = try vm.newArray(2);
    vm.elementsMut(out)[0] = template;
    vm.elementsMut(out)[1] = Value.string(meta_text);
    return out;
}

/// `source(key)`: the loader's source of `key` as a string, for a JSON module.
fn sourceOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const loader = try currentLoader(vm);
    var key_buf: [1024]u8 = undefined;
    const key = try text(vm, arg(args, 0), &key_buf);
    const src = loader.load(loader.ctx, key) orelse return loadError(vm, key);
    if (arg(args, 1) == .true) {
        const typed = @import("typed.zig");
        const buffer = try typed.newBuffer(vm, src.len, null);
        @memcpy(typed.bufferBytes(vm, buffer), src);
        vm.objMut(buffer).d |= typed.buffer_immutable;
        return typed.viewOn(vm, .uint8, buffer, 0, src.len);
    }
    return Value.string(try vm.heap.utf8(src));
}

fn loadError(vm: *Vm, key: []const u8) Error {
    var buf: [1100]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buf,
        "could not load module '{s}'",
        .{key},
    ) catch "could not load module";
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
/// `modules.js` or the custom image's closed set of modules serves.
pub fn importCall(vm: *Vm, end: u32, next: u32, op: @import("bytecode.zig").Op) Error!bool {
    if (vm.realm.modules == 0) return vm.throwType("modules are not enabled", .{});
    const args = [_]Value{
        Value.number(switch (op) {
            .import_call => 3,
            .import_defer => 4,
            .import_source => 5,
            else => unreachable,
        }),
        vm.stack[end - 3],
        vm.stack[end - 2],
        vm.stack[end - 1],
    };
    const f = Value.object(vm.realm.modules);
    // The cell uses a true referrer for a synchronous static binding, null for import().
    const input = if (compiler.modules) &args else args[1..];
    try @import("run.zig").invoke(vm, f, .undefined, input, end - 3, next, 0);
    return true;
}
