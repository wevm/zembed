//! The native builtins and the realm they live in. Each native has a path, such as
//! `Array.prototype.push`, and `setup` installs every one at its path, so the table is the whole
//! list of what the engine serves natively. Builtins that call functions are JavaScript, in
//! `builtins.js`, which `setup` compiles and runs once with the internals they need.
//!
//! A native allocates before it changes anything the caller can see, or rolls its change back
//! with `errdefer`, because the interpreter runs an instruction again after a collection.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const run_mod = @import("run.zig");
const promise = @import("promise.zig");
const iter = @import("iter.zig");
const bigint = @import("bigint.zig");
const lib = @import("natives.zig");
const strings = @import("strings.zig");
const json = @import("json.zig");
const uri = @import("uri.zig");
const symbol = @import("symbol.zig");
const generator = @import("generator.zig");
const object = @import("object.zig");
const errors = @import("errors.zig");
const web = @import("web.zig");
const sum = @import("sum.zig");
const proxy = @import("proxy.zig");
const typed = @import("typed.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

pub const Fn = *const fn (vm: *Vm, this: Value, args: []const Value) Error!Value;

pub const Native = struct { path: []const u8, len: u8, f: Fn };

/// Natives the call path treats specially, by their index in `table`.
pub const Special = enum(u32) {
    call,
    apply,
    bound,
    promise_ctor,
    resolve_fn,
    reject_fn,
    gen_next,
    gen_return,
    gen_throw,
    construct_with,
    all_element,
};

fn unreachableNative(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.throwType("not a function", .{});
}

pub const table = [_]Native{
    .{ .path = "Function.prototype.call", .len = 1, .f = unreachableNative },
    .{ .path = "Function.prototype.apply", .len = 2, .f = unreachableNative },
    .{ .path = "", .len = 0, .f = unreachableNative },
    .{ .path = "Promise", .len = 1, .f = unreachableNative },
    .{ .path = "", .len = 1, .f = resolveFn },
    .{ .path = "", .len = 1, .f = rejectFn },
    .{ .path = "Generator.prototype.next", .len = 1, .f = unreachableNative },
    .{ .path = "Generator.prototype.return", .len = 1, .f = unreachableNative },
    .{ .path = "Generator.prototype.throw", .len = 1, .f = unreachableNative },
    .{ .path = "__intrinsics.constructWith", .len = 3, .f = unreachableNative },
    .{ .path = "", .len = 1, .f = allElementFn },
    .{ .path = "__intrinsics.register", .len = 1, .f = registerFn },
    .{ .path = "__intrinsics.orderRealm", .len = 0, .f = orderRealm },
    .{ .path = "__intrinsics.closureKind", .len = 1, .f = closureKind },
    .{ .path = "__intrinsics.", .len = 0, .f = throwAccess },
    .{ .path = "%FunctionPrototype%", .len = 0, .f = functionPrototype },
    .{ .path = "Function.prototype.get fileName", .len = 0, .f = functionFileName },
    .{ .path = "Function.prototype.get lineNumber", .len = 0, .f = functionPosition(false) },
    .{ .path = "Function.prototype.get columnNumber", .len = 0, .f = functionPosition(true) },
} ++ bigint.table ++ lib.table ++ strings.table ++ json.table ++ uri.table ++ symbol.table ++ object.table ++
    errors.table ++ web.table ++ sum.table ++ proxy.table ++ promise.table ++ typed.table ++ [_]Native{
    .{ .path = "__intrinsics.cellCall", .len = 3, .f = cellCall },
    .{ .path = "__intrinsics.cellSettle", .len = 3, .f = cellSettle },
    .{ .path = "__intrinsics.cellHolds", .len = 1, .f = cellHolds },
    .{ .path = "%ImageSha256%", .len = 1, .f = imageSha256 },
    .{ .path = "%Sandbox%", .len = 1, .f = sandbox },
    .{ .path = "%ImageScript%", .len = 1, .f = imageScript },
    .{ .path = "%Intl%", .len = 6, .f = intlCall },
    // The module natives come last: only module builds have them, so every native an image
    // records keeps its id in a build that serves modules.
} ++ @import("module_natives.zig").table;

/// Calls the host's Intl formatter through `Vm.image_call`. Only an Intl image's host binds
/// one, through `intlBridge`, so other builds link the bridge's marshaling nowhere.
fn intlCall(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const call = vm.image_call orelse return vm.throwType("Intl data is not available", .{});
    return call(vm, .intl, args);
}

/// The Intl branch of a `Vm.image_call` hook over a pure formatter `call`, which reads the
/// host's `Vm.intl_source` and UTF-8 arguments and writes its reply to `out`, returning the
/// reply's length, or null when `out` is too small. The formatter is pure, so a collection
/// that repeats the call repeats nothing.
pub fn intlBridge(comptime call: fn (?*const anyopaque, []const []const u8, []u8) ?u32) fn (*Vm, []const Value) Error!Value {
    return struct {
        fn bridge(vm: *Vm, args: []const Value) Error!Value {
            const hook = call;
            if (args.len > 8) return vm.throwType("too many Intl arguments", .{});
            var total: u64 = 0;
            for (args) |a| {
                if (!a.isString()) return vm.throwType("Intl arguments are strings", .{});
                total += @as(u64, vm.heap.strLen(a.payload())) * 3;
            }
            assert(args.len <= 8);
            const bound = 4 << 20;
            if (total > bound) return vm.throwError(vm.realm.range_error, "Intl argument too long");
            var local_in: [4096]u8 = undefined;
            var local_out: [16384]u8 = undefined;
            const gpa = vm.compile_gpa;
            const input = if (total <= local_in.len) local_in[0..] else blk: {
                const a = gpa orelse return vm.throwError(vm.realm.range_error, "Intl argument too long");
                break :blk a.alloc(u8, @intCast(total)) catch return vm.throwError(vm.realm.range_error, "Intl out of memory");
            };
            defer if (input.ptr != &local_in) gpa.?.free(input);
            var writer = std.Io.Writer.fixed(input);
            var slices: [8][]const u8 = undefined;
            for (args, 0..) |a, i| {
                const start = writer.end;
                vm.heap.writeUtf8(a.payload(), &writer) catch return vm.throwType("Intl argument too long", .{});
                slices[i] = input[start..writer.end];
            }
            assert(writer.end <= total);
            if (hook(vm.intl_source, slices[0..args.len], &local_out)) |len| return .string(try vm.heap.utf8(local_out[0..len]));
            const a = gpa orelse return vm.throwError(vm.realm.range_error, "Intl result too long");
            const big = a.alloc(u8, 1 << 20) catch return vm.throwError(vm.realm.range_error, "Intl out of memory");
            defer a.free(big);
            const len = hook(vm.intl_source, slices[0..args.len], big) orelse return vm.throwError(vm.realm.range_error, "Intl result too long");
            assert(len <= big.len);
            return .string(try vm.heap.utf8(big[0..len]));
        }
    }.bridge;
}

fn imageScript(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const call = vm.image_call orelse return vm.throwType("no deferred scripts", .{});
    const closure = try call(vm, .script, args);
    assert(closure.isObject());
    assert(vm.redirect == .undefined);
    vm.redirect = closure;
    return .object(vm.realm.global);
}

fn sandbox(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const input = arg(args, 0);
    if (!input.isString()) return .undefined;
    // A deterministic cell draws crypto bytes from its seed, so a replay reads the same bytes.
    if (vm.deterministic) {
        if (try seededBytes(vm, input)) |reply| return reply;
    }
    const callback = vm.sync_call orelse return .undefined;
    const gpa = vm.compile_gpa orelse return .undefined;
    const slots = hostSlots(vm);
    // The answer to this call, once the host sent it. The step after a fast native call runs
    // a call that just blocked again, and it blocks again without asking the host.
    const answer: ?Value = if (slots) |slot| blk: {
        const state = slot[host_slot];
        if (state.isString()) return error.NeedHost;
        if (state == .undefined) break :blk null;
        if (!state.isObject() or vm.obj(state).class != .array) return .undefined;
        const held = vm.elements(state);
        if (held.len != 1 or !held[0].isString()) return .undefined;
        break :blk held[0];
    } else null;
    const bound = 1 << 20;
    const extra = if (answer) |a| vm.heap.strLen(a.payload()) + 16 else 0;
    const size = vm.heap.strLen(input.payload()) + extra;
    if (size > bound) return .undefined;
    var local: [512]u8 = undefined;
    const request = if (size <= local.len / 3) &local else gpa.alloc(u8, @min(bound, size * 3)) catch return .undefined;
    defer if (request.ptr != &local) gpa.free(request);
    var writer = std.Io.Writer.fixed(request);
    // An answered call reaches the host as `["resume",[answer,request]]`, which runs nothing
    // the answer settles.
    if (answer) |a| {
        writer.writeAll("[\"resume\",[") catch return .undefined;
        vm.heap.writeUtf8(a.payload(), &writer) catch return .undefined;
        writer.writeByte(',') catch return .undefined;
    }
    vm.heap.writeUtf8(input.payload(), &writer) catch return .undefined;
    if (answer != null) writer.writeAll("]]") catch return .undefined;
    const bytes = writer.buffered();
    // The answer is spent once the request holds it.
    if (answer != null) slots.?[host_slot] = .undefined;
    var small: [128]u8 = undefined;
    const scalar = std.mem.endsWith(u8, bytes, ",null]") and !std.mem.startsWith(u8, bytes, "[\"info\"");
    const reply = if (scalar) &small else gpa.alloc(u8, bound) catch return .undefined;
    defer if (!scalar) gpa.free(reply);
    const raw = callback(vm.sync_ctx, bytes.ptr, @intCast(bytes.len), reply.ptr, @intCast(reply.len));
    const len = raw & ~vm_mod.sync_blocked;
    if (len == 0 or len > reply.len) return .undefined;
    // A GC retry after dispatch would repeat a workspace mutation or entropy draw.
    const text: Value = .string(vm.heap.utf8(reply[0..len]) catch return .undefined);
    if (raw & vm_mod.sync_blocked == 0) return text;
    // A blocked call waits in the cell's slots, which a snapshot keeps.
    const slot = slots orelse return .undefined;
    slot[host_slot] = text;
    return error.NeedHost;
}

/// The cell's slot array, or null outside a cell.
fn hostSlots(vm: *Vm) ?[]Value {
    const shared = vm.extra_roots[3];
    if (!shared.isObject() or vm.obj(shared).class != .array) return null;
    const slot = vm.elementsMut(shared);
    if (slot.len != cell_slots) return null;
    return slot;
}

/// Answers a `["bytes",N]` request from the seed with the JSON array the host would send, or
/// returns null for any other request. More than 65,536 bytes is refused, as Web Crypto does.
fn seededBytes(vm: *Vm, input: Value) Error!?Value {
    assert(vm.deterministic);
    assert(input.isString());
    const prefix = "[\"bytes\",";
    if (vm.heap.strLen(input.payload()) > 32) return null;
    var local: [96]u8 = undefined;
    var writer = std.Io.Writer.fixed(&local);
    vm.heap.writeUtf8(input.payload(), &writer) catch return null;
    const request = writer.buffered();
    if (!std.mem.startsWith(u8, request, prefix) or !std.mem.endsWith(u8, request, "]")) return null;
    const count = std.fmt.parseInt(u32, request[prefix.len .. request.len - 1], 10) catch return .undefined;
    if (count > 65536) return .undefined;
    const gpa = vm.compile_gpa orelse return .undefined;
    const reply = gpa.alloc(u8, 2 + @as(usize, count) * 4) catch return .undefined;
    defer gpa.free(reply);
    var out = std.Io.Writer.fixed(reply);
    out.writeByte('[') catch unreachable;
    var x = vm.random_state;
    var word: u64 = 0;
    for (0..count) |i| {
        if (i % 8 == 0) {
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            word = x *% 0x2545F4914F6CDD1D;
        }
        if (i != 0) out.writeByte(',') catch unreachable;
        out.print("{d}", .{@as(u8, @truncate(word >> @intCast((i % 8) * 8)))}) catch unreachable;
    }
    out.writeByte(']') catch unreachable;
    vm.random_state = x;
    assert(vm.random_state != 0);
    return .string(vm.heap.utf8(out.buffered()) catch return .undefined);
}

fn imageSha256(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const host = @import("root");
    if (@hasDecl(host, "zembed_custom_image") and !host.zembed_custom_image)
        return vm.throwType("no custom image", .{});
    const input = arg(args, 0);
    if (!typed.isTyped(vm, input) or typed.kindOf(vm, input) != .uint8)
        return vm.throwType("expected a Uint8Array", .{});
    const view = typed.span(vm, input) orelse return vm.throwType("invalid input view", .{});
    const Hash = std.crypto.hash.sha2.Sha256;
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(view.bytes, &digest, .{});
    const result = try typed.newTyped(vm, .uint8, digest.len);
    @memcpy(typed.span(vm, result).?.bytes, &digest);
    return result;
}

// A contiguous run of calls to one tool shares the name and first id. Keep the
// input/promise pairs on the traced heap so a pause can snapshot the entire batch.
/// The entries of the array the cell prelude shares with the engine, `extra_roots[3]`.
pub const cell_slots = 17;

/// The prelude's function that reports a blocked synchronous call: it takes the call and
/// returns its ID.
pub const block_slot = 15;

/// A blocked synchronous call's state: undefined, the call the host reported while the run
/// stops, its ID while the cell waits on it, then a one-element array of the host's answer
/// until the call runs again.
pub const host_slot = 16;

pub const packed_calls = @hasDecl(@import("root"), "reuse_modules") and @import("root").reuse_modules;

fn cellCall(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const slot = vm.elementsMut(vm.extra_roots[3]);
    const more = slot[0] != .undefined;
    if (more and (!packed_calls or slot[4] == .true or slot[5] == .true or slot[1] != args[1] or
        slot[2] == .undefined or !slot[3].isObject())) return .undefined;
    if (more and args[0].asNumber() != slot[0].asNumber() + (if (slot[2].isNumber()) slot[2].asNumber() else 1)) return .undefined;
    // A preceding store must enter the ordered report before this call.
    if (slot[6] != .undefined) return .undefined;
    // Only a grouped report distinguishes an omitted argument from JSON null.
    const input = args[2];
    if (input == .undefined) return .undefined;
    // A promise in the input sends the call to the prelude, which waits for it.
    const options: json.Options = .{
        .gap = 0,
        .replacer_keys = .undefined,
        .stop_at_promise = true,
    };
    const text = try json.run(vm, input, options, 0) orelse return .undefined;
    if (!text.isString()) return .undefined;
    const p = try promise.create(vm);
    if (!more) {
        slot[0..5].* = .{ args[0], args[1], text, p, .false };
    } else if (vm.obj(slot[3]).class == .promise) {
        const pairs = try vm.newArray(4);
        vm.elementsMut(pairs)[0..4].* = .{ slot[2], slot[3], text, p };
        slot[2] = Value.number(2);
        slot[3] = pairs;
    } else {
        const pairs = slot[3];
        const n = vm.obj(pairs).b;
        try vm.reserve(pairs, n + 2);
        vm.objMut(pairs).b += 2;
        vm.elementsMut(pairs)[n..][0..2].* = .{ text, p };
        slot[2] = Value.number(@floatFromInt(n / 2 + 1));
    }
    return p;
}

/// The most levels `cellHolds` descends, past any tool input a script writes by hand.
const holds_depth = 64;
/// The most members `cellHolds` reads, so a subtree shared many times bounds the walk.
const holds_members: u32 = 1 << 24;

/// `__intrinsics.cellHolds(value)`: whether `value` is a promise or holds one in the arrays
/// and plain data objects under it, the containers the prelude copies to wait for it. A promise
/// deeper than `holds_depth` levels, past `holds_members` members, behind a getter, or in a
/// class instance is not found, and it crosses as `{}`, as `JSON.stringify` writes it.
fn cellHolds(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const Level = struct { v: Value, i: u32 };
    var levels: [holds_depth]Level = undefined;
    var depth: u32 = 0;
    var budget = holds_members;
    var next = arg(args, 0);
    while (true) {
        assert(depth <= holds_depth);
        if (next.isObject()) {
            const o = vm.obj(next);
            if (o.class == .promise) return .true;
            const plain = o.class == .plain and o.bits & heap_mod.has_accessor == 0 and
                (o.proto == 0 or o.proto == vm.realm.object);
            const fresh = for (levels[0..depth]) |l| {
                if (l.v == next) break false;
            } else true;
            if ((plain or o.class == .array) and fresh and depth < holds_depth) {
                levels[depth] = .{ .v = next, .i = 0 };
                depth += 1;
            }
        }
        next = member: while (depth > 0) {
            const level = &levels[depth - 1];
            const is_array = vm.obj(level.v).class == .array;
            // A hole past the buffered elements holds no promise.
            const count: u32 = if (is_array)
                @intCast(vm.elements(level.v).len)
            else
                vm.obj(level.v).count;
            if (level.i == count or budget == 0) {
                depth -= 1;
                continue;
            }
            budget -= 1;
            const i = level.i;
            level.i += 1;
            if (is_array) break :member vm.elements(level.v)[i];
            // JSON writes the visible string keys only.
            const p = vm_mod.props(vm, level.v.payload())[i];
            if (p.flags & (vm_mod.prop_hidden | vm_mod.prop_private) != 0) continue;
            if (vm.heap.isSym(p.key)) continue;
            assert(p.flags & vm_mod.prop_accessor == 0);
            break :member vm_mod.dataValue(vm, p);
        } else return .false;
    }
}

fn cellSettle(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (!promise.isPromise(vm, args[0])) return vm.throwType("invalid tool promise", .{});
    if (args[2] == .true) try promise.reject(vm, args[0], args[1]) else try promise.resolve(vm, args[0], args[1]);
    return .undefined;
}

/// The `%ThrowTypeError%` of a strict function's `arguments.callee`.
fn throwAccess(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.throwType("invalid property access", .{});
}

/// `Function.prototype` itself, which takes any arguments and returns undefined.
fn functionPrototype(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    assert(vm.realm.function != 0);
    if (vm.constructing) return vm.throwType("not a constructor", .{});
    return .undefined;
}

/// The source a closure of the cell's code comes from, or null for a native or a builtin
/// written in JavaScript that appear as native functions.
fn closureSource(vm: *Vm, f: Value) ?struct { src: vm_mod.Source, at: u32 } {
    if (!f.isObject() or vm.obj(f).class != .closure) return null;
    const code = vm.heap.code(vm.obj(f).a);
    const src = vm.sources[code.source];
    if (src.name.len == 0) return null;
    assert(code.text_start <= src.text.len);
    return .{ .src = src, .at = code.text_start };
}

/// `Function.prototype.fileName`: the source's name for a closure, else undefined.
fn functionFileName(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const found = closureSource(vm, this) orelse return .undefined;
    assert(found.src.name.len > 0);
    return Value.string(try vm.heap.utf8(found.src.name));
}

/// `Function.prototype.lineNumber` and `columnNumber`: where a closure's text starts, from 1.
fn functionPosition(comptime column: bool) Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            const found = closureSource(vm, this) orelse return .undefined;
            const before = found.src.text[0..found.at];
            const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
            const lines = std.mem.count(u8, before, "\n");
            assert(line_start <= before.len);
            // The engine counts a function's column from 0 on the first line, but never
            // below 1, and from 1 on later lines.
            const first = @max(before.len, 1);
            const n = if (!column) lines + 1 else if (lines == 0) first else before.len - line_start + 1;
            return Value.number(@floatFromInt(n));
        }
    }.f;
}

/// A strict function's `arguments` for `values`: the values at their indices, `length`,
/// `Symbol.iterator`, and a `callee` that throws.
pub fn argumentsObject(vm: *Vm, values: []const Value) Error!Value {
    const o = try vm.newObject(vm.realm.object, .plain);
    var i: u32 = 0;
    while (i < values.len) : (i += 1) {
        const k = try vm_mod.numberString(vm, @floatFromInt(i));
        try vm_mod.setOwn(vm, o, k, values[i], 0);
    }
    const hidden = vm_mod.prop_hidden;
    const n = Value.number(@floatFromInt(values.len));
    try vm_mod.setOwn(vm, o, try vm.key("length"), n, hidden);
    const iterate = Value.object(vm.realm.array_values);
    try vm_mod.setOwn(vm, o, vm.realm.sym_iterator, iterate, hidden);
    // One %ThrowTypeError% per realm guards `callee` and the `caller` and `arguments` of
    // Function.prototype (ECMA-262 10.2.4.1).
    const thrower = Value.object(vm.realm.thrower);
    assert(vm.realm.thrower != 0);
    try vm_mod.defineAccessor(vm, o, try vm.key("callee"), thrower, thrower, hidden | vm_mod.prop_nonconfig);
    vm.objMut(o).bits |= heap_mod.is_arguments;
    assert(vm.obj(o).count == values.len + 3);
    return o;
}

pub fn arg(args: []const Value, i: u32) Value {
    return if (i < args.len) args[i] else .undefined;
}

/// The generator method that special `s` is.
pub fn genMode(s: Special) generator.Mode {
    return switch (s) {
        .gen_next => .next,
        .gen_return => .@"return",
        .gen_throw => .throw,
        else => unreachable,
    };
}

pub fn special(id: u32) ?Special {
    if (id >= @typeInfo(Special).@"enum".field_names.len) return null;
    return @fromBackingInt(id);
}

/// Whether native `id` runs to its result inside `callNative`: no special that enters frames
/// and no proxy path that a proxy argument would take.
pub fn plainNative(id: u32) bool {
    assert(id < table.len);
    return special(id) == null and proxy_slots[id] == 0;
}

/// Calls native `callee`: its arguments start at stack index `args` and its result goes to
/// `ret_sp`. The caller's pc moves to `next` once the result is in place.
pub fn callNative(vm: *Vm, callee: Value, this: Value, ret_sp: u32, args: u32, argc: u32, construct: bool, next: u32) Error!void {
    const id = vm.obj(callee).a;
    if (construct and !proxy.isConstructor(vm, callee)) return vm.throwType("not a constructor", .{});
    if (special(id)) |s| switch (s) {
        .call, .apply, .bound => return redirect(vm, s, callee, this, ret_sp, args, argc, construct, next),
        .promise_ctor => return promiseConstructor(vm, ret_sp, args, argc, construct, next),
        .resolve_fn, .reject_fn => {
            if (construct) return vm.throwType("not a constructor", .{});
            const box = vm.obj(callee).value;
            const v = arg(vm.stack[args..][0..argc], 0);
            if (s == .resolve_fn and vm.obj(box).b == 0 and v != vm.obj(box).value and
                try promise.needsLookup(vm, v))
            {
                const target = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("resolveThen"));
                try slowCall(vm, target, vm.obj(box).value, ret_sp, args, argc, next);
                vm.objMut(box).b = 1;
                return;
            }
        },
        .construct_with => return constructWith(vm, callee, ret_sp, args, argc, next),
        .all_element => if (construct) return vm.throwType("not a constructor", .{}),
        .gen_next, .gen_return, .gen_throw => {
            vm.current_native = callee;
            vm.in_native = true;
            defer vm.in_native = false;
            const x = arg(vm.stack[args..][0..argc], 0);
            const at: generator.Return = .{ .sp = ret_sp, .next = next, .listed = true };
            return generator.resumeGen(vm, this, genMode(s), x, at, 0);
        },
    };
    return invoke(vm, callee, this, ret_sp, args, argc, construct, next, false);
}

/// The dispatch loop already checked `plainNative`, so it can skip both the special
/// dispatch and the proxy lookup. A native can still redirect to its JavaScript slow path.
pub fn invoke(
    vm: *Vm,
    callee: Value,
    this: Value,
    ret_sp: u32,
    args: u32,
    argc: u32,
    construct: bool,
    next: u32,
    comptime plain: bool,
) callconv(heap_mod.hot) Error!void {
    const id = vm.obj(callee).a;
    assert(id < table.len);
    if (plain) assert(plainNative(id));
    const previous = vm.realm.active;
    vm.selectRealm(vm.obj(callee).pad2);
    defer vm.selectRealm(previous);
    vm.constructing = construct;
    vm.current_native = callee;
    vm.in_native = true;
    defer vm.constructing = false;
    defer vm.in_native = false;
    if (!plain and proxy_slots[id] != 0 and
        meetsProxy(vm, proxy_slots[id], this, vm.stack[args..][0..argc]))
    {
        _ = try vm.slowPath(proxy_paths[proxy_slots[id] - 1].slow);
    }
    const result = if (vm.redirect != .undefined) Value.hole else try table[id].f(vm, this, vm.stack[args..][0..argc]);
    if (vm.redirect != .undefined) {
        const target = vm.redirect;
        vm.redirect = .undefined;
        // A collection constructor passes its branded object to the population loop.
        const receiver = if (result == .hole) this else result;
        return slowCall(vm, target, receiver, ret_sp, args, argc, next);
    }
    vm.land(ret_sp, result);
    if (vm.fp > 0) vm.frame().pc = next;
}

/// The natives that take their slow path in `builtins.js` when they meet a proxy, the name of
/// that path, and where the proxy would be: `this`, the first argument, or any argument.
const proxy_paths = [_]ProxyPath{
    .{ .path = "Object.keys", .slow = "keys", .where = .first },
    .{ .path = "Array.prototype.keys", .slow = "arrayKeys", .where = .this },
    .{ .path = "Array.prototype.values", .slow = "arrayValues", .where = .this },
    .{ .path = "Array.prototype.entries", .slow = "arrayEntries", .where = .this },
    .{ .path = "Object.values", .slow = "values", .where = .first },
    .{ .path = "Object.entries", .slow = "entries", .where = .first },
    .{ .path = "Object.assign", .slow = "assign", .where = .any },
    .{ .path = "Object.getPrototypeOf", .slow = "getPrototypeOf", .where = .first },
    .{ .path = "Object.setPrototypeOf", .slow = "setPrototypeOf", .where = .first },
    .{ .path = "Object.getOwnPropertyNames", .slow = "getOwnPropertyNames", .where = .first },
    .{ .path = "Object.getOwnPropertySymbols", .slow = "getOwnPropertySymbols", .where = .first },
    .{ .path = "Object.getOwnPropertyDescriptor", .slow = "getOwnPropertyDescriptor", .where = .first },
    .{ .path = "Object.defineProperty", .slow = "defineProperty", .where = .first },
    .{ .path = "Object.hasOwn", .slow = "hasOwn", .where = .first },
    .{ .path = "Object.isExtensible", .slow = "isExtensible", .where = .first },
    .{ .path = "Object.preventExtensions", .slow = "preventExtensions", .where = .first },
    .{ .path = "Object.seal", .slow = "seal", .where = .first },
    .{ .path = "Object.freeze", .slow = "freeze", .where = .first },
    .{ .path = "Object.isSealed", .slow = "isSealed", .where = .first },
    .{ .path = "Object.isFrozen", .slow = "isFrozen", .where = .first },
    .{ .path = "Object.prototype.hasOwnProperty", .slow = "hasOwnProperty", .where = .this },
    .{ .path = "Object.prototype.propertyIsEnumerable", .slow = "propertyIsEnumerable", .where = .this },
    .{ .path = "Object.prototype.toString", .slow = "objectToString", .where = .this },
    .{ .path = "Object.prototype.isPrototypeOf", .slow = "isPrototypeOf", .where = .chain },
};

const ProxyArg = enum { this, first, any, chain };
const ProxyPath = struct { path: []const u8, slow: []const u8, where: ProxyArg };

/// For each native, 1 plus its index in `proxy_paths`, or 0.
const proxy_slots: [table.len]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var slots: [table.len]u8 = @splat(0);
    for (proxy_paths, 1..) |entry, i| slots[nativeId(entry.path)] = i;
    break :blk slots;
};

/// Whether native slot `slot`'s argument of `proxy_paths` is a proxy.
fn meetsProxy(vm: *Vm, slot: u8, this: Value, args: []const Value) bool {
    assert(slot > 0);
    return switch (proxy_paths[slot - 1].where) {
        .this => vm_mod.isProxy(vm, this),
        .first => vm_mod.isProxy(vm, arg(args, 0)),
        .chain => vm_mod.chainProxy(vm, arg(args, 0)) != null,
        .any => for (args) |a| {
            if (vm_mod.isProxy(vm, a)) break true;
        } else false,
    };
}

/// Runs JavaScript function `target` in place of a native that asked for its slow path, with
/// the native's `this` and arguments.
fn slowCall(vm: *Vm, target: Value, this: Value, ret_sp: u32, args: u32, argc: u32, next: u32) Error!void {
    assert(vm.obj(target).class == .closure);
    if (ret_sp + argc + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    var saved: [max_saved]Value = undefined;
    const kept = try save(vm, ret_sp, &saved);
    @memmove(vm.stack[ret_sp + 2 ..][0..argc], vm.stack[args..][0..argc]);
    vm.stack[ret_sp] = this;
    vm.stack[ret_sp + 1] = target;
    vm.sp = ret_sp + 2 + argc;
    return callRewritten(vm, kept, ret_sp, argc, false, next);
}

/// The stack slots a rewritten call saves in the native stack: `this`, the callee, and 258
/// arguments.
const max_saved = 260;

/// The diagnostic for a call past `max_args`.
const too_many_args = "too many arguments in function call (only 65535 allowed)";

/// Copies the call's slots from `ret_sp` up into `buf`, or into a raw heap cell when they do
/// not fit. The cell needs no root: a collection runs only after `callRewritten` has put the
/// slots back in the stack.
fn save(vm: *Vm, ret_sp: u32, buf: *[max_saved]Value) Error![]const Value {
    assert(vm.sp >= ret_sp);
    const len = vm.sp - ret_sp;
    const out = if (len <= buf.len) buf[0..len] else blk: {
        const cell = try vm.heap.rawCell(.bytes, len * @sizeOf(Value));
        break :blk vm.heap.rawMut(Value, cell)[0..len];
    };
    @memcpy(out, vm.stack[ret_sp..vm.sp]);
    assert(out.len == len);
    return out;
}

/// Dispatches a call whose stack the caller rewrote from `saved`. A dispatch that needs a
/// collection puts the old slots back, since the run loop then runs the original instruction
/// again: without them it called the rewritten `this` (`zig build sim -Dseed=7`).
fn callRewritten(vm: *Vm, saved: []const Value, ret_sp: u32, n: u32, construct: bool, next: u32) Error!void {
    run_mod.call(vm, ret_sp + 1, n, true, construct, next) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            @memcpy(vm.stack[ret_sp..][0..saved.len], saved);
            vm.sp = ret_sp + @as(u32, @intCast(saved.len));
        }
        return err;
    };
}

/// Reflect.construct distinguishes native (0), base (1), and derived (2) constructors.
fn closureKind(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const f = arg(args, 0);
    if (!f.isObject() or vm.obj(f).class != .closure) return Value.number(0);
    return Value.number(if (vm.heap.code(vm.obj(f).a).flags & vm_mod.code_derived == 0) 1 else 2);
}

/// Child realms initialize at runtime instead of through the image builder.
fn orderRealm(vm: *Vm, _: Value, _: []const Value) Error!Value {
    @import("order.zig").apply(vm, root);
    return .undefined;
}

/// `__intrinsics.register(slow)`: adds the slow paths that `builtins.js` defines to the
/// realm's object of them. The first call's object becomes that object.
fn registerFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const o = arg(args, 0);
    if (!o.isObject()) return vm.throwType("not an object", .{});
    if (vm.realm.js == 0) {
        vm.realm.js = o.payload();
        return .undefined;
    }
    if (args.len == 2 and vm_mod.isCallable(vm, args[1])) vm.realm.modules = args[1].payload();
    try assign(vm, Value.object(vm.realm.js), o, &.{}, false);
    assert(vm.realm.js != o.payload());
    return .undefined;
}

/// Calls a native that runs no JavaScript and returns its result.
pub fn invokeNative(vm: *Vm, callee: Value, this: Value, args: []const Value) Error!Value {
    const previous = vm.realm.active;
    vm.selectRealm(vm.obj(callee).pad2);
    defer vm.selectRealm(previous);
    const id = vm.obj(callee).a;
    if (special(id)) |s| switch (s) {
        .resolve_fn, .reject_fn, .all_element => {},
        else => return vm.throwType("unsupported native callback", .{}),
    };
    vm.current_native = callee;
    vm.in_native = true;
    defer vm.in_native = false;
    return table[id].f(vm, this, args);
}

/// `fn.call(this, ...args)`, `fn.apply(this, list)`, and bound functions: rewrites the stack
/// as a call of the real target and dispatches it.
fn redirect(vm: *Vm, s: Special, callee: Value, this: Value, ret_sp: u32, args: u32, argc: u32, construct: bool, next: u32) Error!void {
    var target = this;
    var new_this = arg(vm.stack[args..][0..argc], 0);
    var list: []const Value = if (argc > 1) vm.stack[args + 1 ..][0 .. argc - 1] else &.{};
    var bound_args: []const Value = &.{};
    if (s == .apply) {
        const previous = vm.realm.active;
        vm.selectRealm(vm.obj(callee).pad2);
        defer vm.selectRealm(previous);
        if (!vm_mod.isCallable(vm, this)) return vm.throwType("not a function", .{});
        const a = arg(vm.stack[args..][0..argc], 1);
        if (a.isObject() and !vm_mod.denseArray(vm, a)) {
            const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("apply"));
            return slowCall(vm, f, this, ret_sp, args, argc, next);
        }
        // An error while reading the list names `apply` in its stack.
        vm.current_native = callee;
        vm.in_native = true;
        defer vm.in_native = false;
        list = try applyList(vm, a);
    } else if (s == .bound) {
        const data = vm.elements(vm.obj(callee).value);
        target = data[0];
        new_this = data[1];
        bound_args = data[2..];
        list = vm.stack[args..][0..argc];
    }
    const n: u32 = @intCast(bound_args.len + list.len);
    if (n > max_args) return vm.throwError(vm.realm.range_error, too_many_args);
    if (ret_sp + n + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    var saved: [max_saved]Value = undefined;
    const kept = try save(vm, ret_sp, &saved);
    // The list may lie in the stack above or below its place, so it moves first, and the
    // bound arguments, which lie in the heap, follow.
    @memmove(vm.stack[ret_sp + 2 + bound_args.len ..][0..list.len], list);
    @memcpy(vm.stack[ret_sp + 2 ..][0..bound_args.len], bound_args);
    vm.stack[ret_sp] = new_this;
    vm.stack[ret_sp + 1] = target;
    vm.sp = ret_sp + 2 + n;
    if (vm.fp == 0) return vm.throwType("unsupported native callback", .{});
    // Keep `call` and `apply` in the stack trace unless a builtin calls through them.
    const via = vm.via;
    defer vm.via = via;
    const from_builtin = vm.sources[vm.heap.code(vm.frame().code).source].name.len == 0;
    if (s != .bound and !from_builtin) vm.pushVia(@backingInt(s));
    return callRewritten(vm, kept, ret_sp, n, construct, next);
}

/// `__intrinsics.constructWith(F, list, newTarget)`, which `Reflect.construct` calls: constructs
/// closure `F` with `newTarget` as its `new.target`, or any other constructor as `new F`, whose
/// prototype `builtins.js` then replaces.
fn constructWith(vm: *Vm, callee: Value, ret_sp: u32, args: u32, argc: u32, next: u32) Error!void {
    const target = arg(vm.stack[args..][0..argc], 0);
    const new_target = arg(vm.stack[args..][0..argc], 2);
    const proto = arg(vm.stack[args..][0..argc], 3);
    assert(vm.fp > 0);
    const list = blk: {
        vm.current_native = callee;
        vm.in_native = true;
        defer vm.in_native = false;
        break :blk try applyList(vm, arg(vm.stack[args..][0..argc], 1));
    };
    const n: u32 = @intCast(list.len);
    if (ret_sp + n + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    var saved: [max_saved]Value = undefined;
    const kept = try save(vm, ret_sp, &saved);
    @memmove(vm.stack[ret_sp + 1 ..][0..n], list);
    vm.stack[ret_sp] = target;
    vm.sp = ret_sp + 1 + n;
    const closure = target.isObject() and vm.obj(target).class == .closure;
    const done = if (closure)
        run_mod.construct(vm, target, new_target, proto, ret_sp, ret_sp + 1, n, next)
    else
        run_mod.call(vm, ret_sp, n, false, true, next);
    done catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            @memcpy(vm.stack[ret_sp..][0..kept.len], kept);
            vm.sp = ret_sp + @as(u32, @intCast(kept.len));
        }
        return err;
    };
}

/// The most arguments a spread call passes.
const max_args = 65535;

/// Borrows the dense list. JavaScript reads other array-likes first, since each read may throw.
fn applyList(vm: *Vm, a: Value) Error![]const Value {
    if (a.isNullish()) return &.{};
    if (!a.isObject()) return vm.throwType("not a object", .{});
    assert(vm_mod.denseArray(vm, a));
    if (vm.elements(a).len > max_args) return vm.throwError(vm.realm.range_error, too_many_args);
    return vm.elements(a);
}

/// `new Promise(executor)`: runs the executor in a frame whose completion pushes the promise.
fn promiseConstructor(vm: *Vm, ret_sp: u32, args: u32, argc: u32, construct: bool, next: u32) Error!void {
    if (!construct) return vm.throwType("Promise constructor requires 'new'", .{});
    const executor = arg(vm.stack[args..][0..argc], 0);
    if (!vm_mod.isCallable(vm, executor)) return vm.throwType("executor is not a function", .{});
    const p = try promise.create(vm);
    const fns = try resolvingFunctions(vm, p);
    // An executor that throws rejects through its pair's record (`run.settleAbrupt`).
    vm.objMut(p).d = vm.obj(fns[0]).value.payload();
    if (vm.obj(executor).class == .native) {
        _ = try invokeNative(vm, executor, .undefined, &fns);
        vm.land(ret_sp, p);
        vm.frame().pc = next;
        return;
    }
    vm.stack[ret_sp] = executor;
    vm.stack[ret_sp + 1] = fns[0];
    vm.stack[ret_sp + 2] = fns[1];
    vm.sp = ret_sp + 3;
    vm.pending_derived = p.payload();
    vm.frame().pc = next;
    try run_mod.enter(vm, executor, .undefined, ret_sp, ret_sp + 1, 2, vm_mod.flag_executor);
}

/// The resolve and reject functions of promise `p`.
/// Both functions hold one box: its `value` is `p`, and its `b` is the pair's
/// `[[AlreadyResolved]]` record (ECMA-262, 27.2.1.3). Once either function ran, both do
/// nothing, also while `p` waits on a thenable it was resolved with.
pub fn resolvingFunctions(vm: *Vm, p: Value) Error![2]Value {
    const box = try vm.newObject(0, .box);
    const ok = try newNative(vm, @backingInt(Special.resolve_fn));
    const err = try newNative(vm, @backingInt(Special.reject_fn));
    vm.objMut(box).value = p;
    vm.objMut(ok).value = box;
    vm.objMut(err).value = box;
    assert(vm.obj(box).b == 0);
    return .{ ok, err };
}

fn resolveFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const box = vm.obj(vm.current_native).value;
    if (vm.obj(box).b != 0) return .undefined;
    // The flag goes up after the call: a call that needs a collection changed nothing and
    // runs again.
    try promise.resolve(vm, vm.obj(box).value, arg(args, 0));
    vm.objMut(box).b = 1;
    return .undefined;
}

fn rejectFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const box = vm.obj(vm.current_native).value;
    if (vm.obj(box).b != 0) return .undefined;
    try promise.reject(vm, vm.obj(box).value, arg(args, 0));
    vm.objMut(box).b = 1;
    return .undefined;
}

/// A `Promise.all` resolve element function (ECMA-262 27.2.4.1.3) that
/// `__intrinsics.promiseAllElement` made. Its `value` is the call's state array: the values,
/// the result's resolve function and the count of elements left. Its `b` is its index, and its
/// `c` is its `[[AlreadyCalled]]` flag.
fn allElementFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const f = vm.current_native;
    if (vm.obj(f).c != 0) return .undefined;
    const state = vm.obj(f).value;
    const index = vm.obj(f).b;
    const slots = vm.elements(state);
    assert(slots.len == 3);
    const values = slots[0];
    const resolve = slots[1];
    const left = slots[2].asNumber();
    assert(left >= 1);
    assert(index < vm.elements(values).len);
    // Each step can run again: a call that needs a collection changed nothing but this slot,
    // which takes the same value again, so the count and the flag change after the call.
    vm.elementsMut(values)[index] = arg(args, 0);
    if (left == 1) _ = try invokeNative(vm, resolve, .undefined, &.{values});
    vm.elementsMut(state)[2] = Value.number(left - 1);
    vm.objMut(f).c = 1;
    return .undefined;
}

/// The index in `table` of the native at `path`, found at compile time.
pub fn nativeId(comptime path: []const u8) u32 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (table, 0..) |n, id| if (std.mem.eql(u8, n.path, path)) break :blk id;
        @compileError("no native at " ++ path);
    };
}

pub fn newNative(vm: *Vm, id: u32) Error!Value {
    const f = try vm.newObject(vm.realm.function, .native);
    vm.objMut(f).a = id;
    return f;
}

/// Whether `k` is a property of `base` or its prototypes.
pub fn hasProperty(vm: *Vm, base: Value, k: u32) Error!bool {
    assert(base.isObject());
    var at = base.payload();
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        // Virtual properties count: an array's `length`, a function's `name`, and the rest.
        if (try object.hasOwn(vm, Value.object(at), k)) return true;
        if (vm.heap.obj(at).class == .typed and typed.numericKey(vm, k) != null) return false;
        at = vm.heap.obj(at).proto;
    }
    assert(depth < 10_000);
    return false;
}

/// Copies the enumerable own properties of `src` onto `target`, leaving out the keys in
/// `skip`. Object spread creates each property, and `Object.assign`, with `assignment`, sets it
/// as `target[k] = v` does, so a read-only property or a closed object throws.
pub fn assign(vm: *Vm, target: Value, src: Value, skip: []const Value, assignment: bool) Error!void {
    if (src.isNullish()) return;
    if (src.isString()) {
        var i: u32 = 0;
        while (i < vm.heap.strLen(src.payload())) : (i += 1) {
            const k = try vm_mod.numberString(vm, @floatFromInt(i));
            const v = try vm_mod.stringAt(vm, src.payload(), i);
            if (assignment) try vm_mod.setProp(vm, target, k, v) else try vm_mod.setOwn(vm, target, k, v, 0);
        }
        return;
    }
    if (!src.isObject()) return;
    const keys = try iter.ownKeys(vm, src);
    var i: u32 = 0;
    while (i < vm.obj(keys).b) : (i += 1) {
        const k = vm.elements(keys)[i];
        var skipped = false;
        for (skip) |s| skipped = skipped or vm.heap.strEql(s.payload(), k.payload());
        if (skipped) continue;
        const v = try vm_mod.getProp(vm, src, k.payload());
        if (assignment or vm.obj(target).class == .array) {
            try vm_mod.setProp(vm, target, k.payload(), v);
        } else try vm_mod.setOwn(vm, target, k.payload(), v, 0);
    }
    // Enumerable symbol keys follow the string keys, as OrdinaryOwnPropertyKeys lists them.
    var j: u32 = 0;
    while (j < vm_mod.props(vm, src.payload()).len) : (j += 1) {
        const p = vm_mod.props(vm, src.payload())[j];
        if (!vm.heap.isSym(p.key)) continue;
        if (p.flags & (vm_mod.prop_hidden | vm_mod.prop_private) != 0) continue;
        var skipped = false;
        for (skip) |s| skipped = skipped or vm.heap.strEql(s.payload(), p.key);
        if (skipped) continue;
        const v = try vm_mod.getProp(vm, src, p.key);
        if (assignment or vm.obj(target).class == .array) {
            try vm_mod.setProp(vm, target, p.key, v);
        } else try vm_mod.setOwn(vm, target, p.key, v, 0);
    }
    assert(j == vm_mod.props(vm, src.payload()).len);
}

/// A RegExp from a compiled program, its source, and its flags.
pub fn newRegExp(vm: *Vm, program: Value, source: Value, flags: Value) Error!Value {
    const r = try vm.newObject(vm.realm.regexp, .regexp);
    const o = vm.objMut(r);
    o.a = program.payload();
    o.b = flags.payload();
    o.value = source;
    // RegExpAlloc defines `lastIndex` writable, hidden, and fixed (ECMA-262 22.2.3.2).
    const flags_li = vm_mod.prop_hidden | vm_mod.prop_nonconfig;
    try vm_mod.setOwn(vm, r, try vm.key("lastIndex"), Value.number(0), flags_li);
    return r;
}

/// Builds the realm: prototypes, constructors, the global object, and every native.
pub fn setup(vm: *Vm) Error!void {
    const r = &vm.realm;
    r.object = (try vm.newObject(0, .plain)).payload();
    r.function = (try vm.newObject(r.object, .native)).payload();
    vm.heap.objMut(r.function).a = nativeId("%FunctionPrototype%");
    r.global = (try vm.newObject(r.object, .plain)).payload();
    inline for (.{ "array", "string", "number", "boolean", "promise", "map", "set", "weakmap", "weakset", "weakref", "registry", "regexp", "iterator", "date", "err", "symbol", "bigint", "array_buffer", "data_view", "typed_array" }) |name| {
        @field(r, name) = (try vm.newObject(r.object, .plain)).payload();
    }
    inline for (typed.proto_fields) |name| @field(r, name) = (try vm.newObject(r.object, .plain)).payload();
    try exoticPrototypes(vm);
    r.iterator_proto = (try vm.newObject(r.object, .plain)).payload();
    vm.heap.objMut(r.iterator).proto = r.iterator_proto;
    r.map_iterator = (try vm.newObject(r.iterator_proto, .plain)).payload();
    r.set_iterator = (try vm.newObject(r.iterator_proto, .plain)).payload();
    r.generator = (try vm.newObject(r.iterator_proto, .plain)).payload();
    r.result_done = try vm.key("done");
    r.result_value = try vm.key("value");
    r.async_iterator = (try vm.newObject(r.object, .plain)).payload();
    r.dom_exception = (try vm.newObject(r.err, .err)).payload();
    r.async_generator = (try vm.newObject(r.async_iterator, .plain)).payload();
    inline for (.{ "generator_function", "async_function", "async_generator_function" }) |name| {
        @field(r, name) = (try vm.newObject(r.function, .plain)).payload();
    }
    r.disposable = (try vm.newObject(r.object, .plain)).payload();
    r.async_disposable = (try vm.newObject(r.object, .plain)).payload();
    inline for (.{ "type_error", "range_error", "syntax_error", "reference_error", "eval_error", "uri_error", "internal_error", "aggregate_error", "suppressed_error" }) |name| {
        @field(r, name) = (try vm.newObject(r.err, .plain)).payload();
    }
    for (table, 0..) |n, id| {
        if (n.path.len == 0 or n.path[0] == '%') continue;
        if (std.mem.indexOf(u8, n.path, "@@") == null) try install(vm, n.path, @intCast(id));
    }
    const thrower = try newNative(vm, nativeId("__intrinsics."));
    r.thrower = thrower.payload();
    vm.objMut(thrower).lock = heap_mod.lock_closed | heap_mod.lock_sealed | heap_mod.lock_frozen;
    const strict = vm_mod.prop_hidden;
    inline for (.{ "caller", "arguments" }) |name| {
        try vm_mod.defineAccessor(vm, Value.object(r.function), try vm.key(name), thrower, thrower, strict);
    }
    // The well-known symbols come before `Symbol.prototype`.
    try symbol.setup(vm);
    try linkConstructors(vm);
    try linkFunctionKinds(vm);
    try lib.setupValues(vm);
    try iteratorSymbols(vm);
    try errors.setup(vm);
    try web.setup(vm);
    try proxy.setup(vm);
    try typed.setup(vm);
    r.oom = (try vm.newError(r.internal_error, "out of memory")).payload();
    r.exit_mark = (try vm.newObject(r.object, .plain)).payload();
}

/// Gives arrays, strings, Maps, Sets, and iterators their `Symbol.iterator` method: the
/// native that iterates them by default.
fn iteratorSymbols(vm: *Vm) Error!void {
    vm.realm.str_return = try vm.key("return");
    vm.realm.str_empty = try vm.key("");
    const r = vm.realm;
    const pairs = .{
        .{ r.array, "Array.prototype.values" },                 .{ r.string, "String.prototype.@@iterator" },
        .{ r.map, "Map.prototype.entries" },                    .{ r.set, "Set.prototype.values" },
        .{ r.iterator_proto, "Iterator.prototype.@@iterator" },
    };
    inline for (pairs) |pair| {
        // The method a prototype already names is the same function (ECMA-262 23.1.3.40).
        const name = comptime pair[1][std.mem.lastIndexOfScalar(u8, pair[1], '.').? + 1 ..];
        const named = comptime std.mem.indexOf(u8, name, "@@") == null;
        const f = if (named)
            try vm_mod.getProp(vm, Value.object(pair[0]), try vm.key(name))
        else
            try newNative(vm, nativeId(pair[1]));
        assert(vm_mod.isCallable(vm, f));
        if (pair[0] == r.array) vm.realm.array_values = f.payload();
        try vm_mod.setOwn(vm, Value.object(pair[0]), r.sym_iterator, f, vm_mod.prop_hidden);
    }
    // `Set.prototype.keys` is `Set.prototype.values` (ECMA-262 24.2.4.11).
    const set_values = try vm_mod.getProp(vm, Value.object(r.set), try vm.key("values"));
    try vm_mod.setOwn(vm, Value.object(r.set), try vm.key("keys"), set_values, vm_mod.prop_hidden);
    // `Object.prototype.toString` reads these, as ECMA-262 defines it.
    const tags = .{
        .{ Value.object(r.map), "Map" },                               .{ Value.object(r.set), "Set" },
        .{ Value.object(r.promise), "Promise" },                       .{ Value.object(r.symbol), "Symbol" },
        .{ Value.object(r.bigint), "BigInt" },                         .{ Value.object(r.generator), "Generator" },
        .{ Value.object(r.iterator), "Array Iterator" },               .{ Value.object(r.iterator_proto), "Iterator" },
        .{ Value.object(r.map_iterator), "Map Iterator" },             .{ Value.object(r.set_iterator), "Set Iterator" },
        .{ Value.object(r.async_generator), "AsyncGenerator" },        .{ Value.object(r.weakmap), "WeakMap" },
        .{ Value.object(r.weakset), "WeakSet" },                       .{ Value.object(r.weakref), "WeakRef" },
        .{ Value.object(r.registry), "FinalizationRegistry" },         .{ Value.object(r.disposable), "DisposableStack" },
        .{ Value.object(r.async_disposable), "AsyncDisposableStack" }, .{ try globalObject(vm, "Math"), "Math" },
        .{ try globalObject(vm, "JSON"), "JSON" },
    };
    const flags = vm_mod.prop_hidden | vm_mod.prop_readonly;
    inline for (tags) |t| {
        try vm_mod.setOwn(vm, t[0], r.sym_to_string_tag, Value.string(try vm.key(t[1])), flags);
    }
    assert(r.sym_iterator != 0);
}

/// The object a dotted path's first part names: a prototype for `X.prototype`, else a global.
pub fn root(vm: *Vm, name: []const u8) ?u32 {
    const r = vm.realm;
    const map = .{
        .{ "Object", r.object },                         .{ "Function", r.function },          .{ "Array", r.array },
        .{ "String", r.string },                         .{ "Number", r.number },              .{ "Boolean", r.boolean },
        .{ "Promise", r.promise },                       .{ "Map", r.map },                    .{ "Set", r.set },
        .{ "RegExp", r.regexp },                         .{ "Iterator", r.iterator_proto },    .{ "Date", r.date },
        .{ "ArrayIterator", r.iterator },                .{ "Error", r.err },                  .{ "Symbol", r.symbol },
        .{ "MapIterator", r.map_iterator },              .{ "SetIterator", r.set_iterator },   .{ "Generator", r.generator },
        .{ "WeakMap", r.weakmap },                       .{ "WeakSet", r.weakset },            .{ "WeakRef", r.weakref },
        .{ "FinalizationRegistry", r.registry },         .{ "DOMException", r.dom_exception }, .{ "DisposableStack", r.disposable },
        .{ "AsyncDisposableStack", r.async_disposable }, .{ "BigInt", r.bigint },              .{ "ArrayBuffer", r.array_buffer },
        .{ "DataView", r.data_view },                    .{ "TypedArray", r.typed_array },
    };
    inline for (typed.names, typed.proto_fields) |n, field| if (std.mem.eql(u8, name, n)) return @field(r, field);
    inline for (map) |entry| if (std.mem.eql(u8, name, entry[0])) return entry[1];
    return null;
}

/// Installs native `id` at `path`: `Name` on the global object, `Name.prototype.m` on a
/// prototype, and `Name.m` on the constructor `Name`.
fn install(vm: *Vm, path: []const u8, id: u32) Error!void {
    const f = try newNative(vm, id);
    var parts = std.mem.splitScalar(u8, path, '.');
    const first = parts.next().?;
    const second = parts.next() orelse {
        return vm_mod.setOwn(vm, Value.object(vm.realm.global), try vm.key(first), f, vm_mod.prop_hidden);
    };
    if (std.mem.eql(u8, second, "prototype")) {
        const name = parts.next().?;
        return installOn(vm, Value.object(root(vm, first).?), name, f);
    }
    const holder = try globalObject(vm, first);
    try installOn(vm, holder, second, f);
}

/// Installs function `f` on `target` as `name`, or as the getter or setter of an accessor
/// for `get name` and `set name`.
pub fn installOn(vm: *Vm, target: Value, name: []const u8, f: Value) Error!void {
    assert(target.isObject());
    assert(f.isObject());
    if (std.mem.startsWith(u8, name, "get ")) {
        return vm_mod.defineAccessor(vm, target, try vm.key(name[4..]), f, null, vm_mod.prop_hidden);
    }
    if (std.mem.startsWith(u8, name, "set ")) {
        return vm_mod.defineAccessor(vm, target, try vm.key(name[4..]), null, f, vm_mod.prop_hidden);
    }
    return vm_mod.setOwn(vm, target, try vm.key(name), f, vm_mod.prop_hidden);
}

/// The global named `name`, created as a plain object when missing, as `Math` and `JSON` are.
pub fn globalObject(vm: *Vm, name: []const u8) Error!Value {
    const g = Value.object(vm.realm.global);
    const k = try vm.key(name);
    if (vm_mod.findOwn(vm, g.payload(), k)) |i| return vm_mod.props(vm, g.payload())[i].value;
    const o = try vm.newObject(vm.realm.object, .plain);
    try vm_mod.setOwn(vm, g, try vm.key(name), o, vm_mod.prop_hidden);
    return o;
}

/// Sets each constructor's `prototype` and each prototype's `constructor` and `name`.
/// Makes `Array.prototype` an empty array, and `String.prototype`, `Number.prototype`, and
/// `Boolean.prototype` boxes of "", 0, and false, as ECMA-262 23.1.3, 22.1.3, 21.1.3, and
/// 20.3.3 define them.
fn exoticPrototypes(vm: *Vm) Error!void {
    const r = &vm.realm;
    const plain = r.array;
    const array = try vm.newArray(0);
    vm.objMut(array).proto = r.object;
    r.array = array.payload();
    vm.heap.objMut(plain).proto = 0;
    const empty = Value.string(try vm.key(""));
    const boxes = .{ .{ r.string, empty }, .{ r.number, Value.number(0) }, .{ r.boolean, Value.false } };
    inline for (boxes) |box| {
        const o = vm.heap.objMut(box[0]);
        o.class = .box;
        o.value = box[1];
    }
    assert(vm.obj(array).class == .array);
    assert(vm.heap.obj(r.string).class == .box);
}

/// Links the constructors and prototypes of generator, async, and async generator functions
/// as ECMA-262 27.3, 27.4, and 27.7 define them, which no global names.
fn linkFunctionKinds(vm: *Vm) Error!void {
    const r = vm.realm;
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    const config = vm_mod.prop_hidden | vm_mod.prop_readonly;
    const kinds = .{
        .{ "%GeneratorFunction", r.generator_function, r.generator, "GeneratorFunction" },
        .{ "%AsyncFunction", r.async_function, 0, "AsyncFunction" },
        .{ "%AsyncGeneratorFunction", r.async_generator_function, r.async_generator, "AsyncGeneratorFunction" },
    };
    const function_ctor = try globalObject(vm, "Function");
    inline for (kinds) |kind| {
        const ctor = try newNative(vm, nativeId(kind[0]));
        const proto = Value.object(kind[1]);
        vm.objMut(ctor).proto = function_ctor.payload();
        try vm_mod.setOwn(vm, ctor, try vm.key("prototype"), proto, fixed);
        try vm_mod.setOwn(vm, proto, try vm.key("constructor"), ctor, config);
        if (kind[2] != 0) {
            try vm_mod.setOwn(vm, proto, try vm.key("prototype"), Value.object(kind[2]), config);
            try vm_mod.setOwn(vm, Value.object(kind[2]), try vm.key("constructor"), proto, config);
        }
        const tag = Value.string(try vm.key(kind[3]));
        try vm_mod.setOwn(vm, proto, r.sym_to_string_tag, tag, config);
    }
    assert(r.generator_function != 0);
}

fn linkConstructors(vm: *Vm) Error!void {
    const names = .{ "Object", "Function", "Array", "String", "Number", "Boolean", "Promise", "Iterator", "Map", "Set", "WeakMap", "WeakSet", "WeakRef", "FinalizationRegistry", "RegExp", "Date", "Symbol", "Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError", "URIError", "InternalError", "AggregateError", "SuppressedError", "DOMException", "DisposableStack", "AsyncDisposableStack", "BigInt" };
    inline for (names) |name| {
        const ctor = try globalObject(vm, name);
        const proto: u32 = comptime_proto: {
            const r = vm.realm;
            if (std.mem.eql(u8, name, "TypeError")) break :comptime_proto r.type_error;
            if (std.mem.eql(u8, name, "RangeError")) break :comptime_proto r.range_error;
            if (std.mem.eql(u8, name, "SyntaxError")) break :comptime_proto r.syntax_error;
            if (std.mem.eql(u8, name, "ReferenceError")) break :comptime_proto r.reference_error;
            if (std.mem.eql(u8, name, "EvalError")) break :comptime_proto r.eval_error;
            if (std.mem.eql(u8, name, "URIError")) break :comptime_proto r.uri_error;
            if (std.mem.eql(u8, name, "InternalError")) break :comptime_proto r.internal_error;
            if (std.mem.eql(u8, name, "AggregateError")) break :comptime_proto r.aggregate_error;
            if (std.mem.eql(u8, name, "SuppressedError")) break :comptime_proto r.suppressed_error;
            break :comptime_proto root(vm, name).?;
        };
        const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
        try vm_mod.setOwn(vm, ctor, try vm.key("prototype"), Value.object(proto), fixed);
        try vm_mod.setOwn(vm, Value.object(proto), try vm.key("constructor"), ctor, vm_mod.prop_hidden);
        // NativeError constructors inherit from `Error` (ECMA-262 20.5.6.2).
        if (comptime std.mem.endsWith(u8, name, "Error") and !std.mem.eql(u8, name, "Error")) {
            vm.objMut(ctor).proto = (try globalObject(vm, "Error")).payload();
        }
        if (std.mem.endsWith(u8, name, "Error")) {
            try vm_mod.setOwn(vm, Value.object(proto), try vm.key("name"), Value.string(try vm.key(name)), vm_mod.prop_hidden);
            try vm_mod.setOwn(vm, Value.object(proto), try vm.key("message"), Value.string(try vm.key("")), vm_mod.prop_hidden);
        }
    }
}
