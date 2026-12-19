//! Iteration without `Symbol.iterator`: arrays, strings by code point, Maps, Sets, and the
//! iterator objects their `keys`, `values`, and `entries` return. `get_iter` leaves an object
//! and a position on the stack, and `iter_next` reads the next value or jumps out. An iterator
//! object keeps its source in `value`, its position in `b`, and its mode in `c`: 0 keys,
//! 1 values, 2 entries. An iterable whose `Symbol.iterator` is not the built-in one goes
//! through the protocol in `protocol.zig`.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const protocol = @import("protocol.zig");
const run_mod = @import("run.zig");
const typed = @import("typed.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;

/// `[v]` to `[source, position]`, or to a user record whose first call runs. Returns true
/// while that call runs, and the frame resumes at `resume_at`.
pub fn start(vm: *Vm, end: u32, resume_at: u32) Error!bool {
    const v = vm.stack[end - 1];
    if (iterable(vm, v)) {
        // A Map or Set walks through an iterator object, so every position into a
        // collection's entries sits where the collector can move it (`gc.zig`, `compact`).
        if (v.isObject() and (vm.obj(v).class == .map or vm.obj(v).class == .set)) {
            const it = try newIter(vm, v, if (vm.obj(v).class == .map) 2 else 1);
            vm.stack[end - 1] = it;
        }
        vm.land(end, Value.number(0));
        return false;
    }
    if (v.isNullish()) return notIterable(vm, v);
    const method = try iteratorMethod(vm, v);
    if (!vm_mod.isCallable(vm, method)) return notIterable(vm, v);
    try protocol.start(vm, end, method, resume_at);
    return true;
}

/// `v[Symbol.iterator]`, or for a value whose chain holds a proxy or whose method is behind a
/// getter, `builtins.js`'s `proxyIterator`, which reads it in JavaScript when the protocol
/// calls it.
fn iteratorMethod(vm: *Vm, v: Value) Error!Value {
    const found = try vm_mod.lookup(vm, v, vm.realm.sym_iterator);
    assert(!v.isNullish());
    return switch (found) {
        .value => |m| m,
        .accessor, .proxy => vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("proxyIterator")),
    };
}

/// `[v]` to a user record for any iterable, built-in or not, whose first call runs. The frame
/// resumes at `resume_at`.
pub fn startProtocol(vm: *Vm, end: u32, resume_at: u32) Error!bool {
    const v = vm.stack[end - 1];
    if (v.isNullish()) return notIterable(vm, v);
    const method = try iteratorMethod(vm, v);
    if (!vm_mod.isCallable(vm, method)) return notIterable(vm, v);
    try protocol.start(vm, end, method, resume_at);
    return true;
}

/// Whether iterating `v` needs the protocol: it has a `Symbol.iterator` method that is not
/// the built-in one. A native that iterates takes its slow path then.
pub fn needsProtocol(vm: *Vm, v: Value) Error!bool {
    if (v.isNullish() or iterable(vm, v)) return false;
    return switch (try vm_mod.lookup(vm, v, vm.realm.sym_iterator)) {
        .value => |m| vm_mod.isCallable(vm, m),
        // A getter or a trap runs in JavaScript, so the slow path reads the method.
        .accessor, .proxy => true,
    };
}

/// Whether `v` iterates natively: a string, array, Map, Set, or built-in iterator whose
/// `Symbol.iterator` is still the built-in one.
pub fn iterable(vm: *Vm, v: Value) bool {
    const id: u32 = if (v.isString()) builtins.nativeId("String.prototype.@@iterator") else blk: {
        if (!v.isObject()) return false;
        break :blk switch (vm.obj(v).class) {
            // An accessor element runs only in JavaScript.
            .array => if (vm.obj(v).bits & heap_mod.has_accessor != 0) return false else builtins.nativeId("Array.prototype.values"),
            .typed => builtins.nativeId("TypedArray.prototype.values"),
            .map => builtins.nativeId("Map.prototype.entries"),
            .set => builtins.nativeId("Set.prototype.values"),
            .iter => if (protocol.isUser(vm, v)) return false else builtins.nativeId("Iterator.prototype.@@iterator"),
            else => return false,
        };
    };
    const found = vm_mod.lookup(vm, v, vm.realm.sym_iterator) catch return false;
    const m = switch (found) {
        .value => |m| m,
        .accessor, .proxy => return false,
    };
    return m.isObject() and vm.obj(m).class == .native and vm.obj(m).a == id;
}

/// `[keys, 0]` for `for-in`: the enumerable own keys of an object, none for null or undefined.
pub fn forIn(vm: *Vm, end: u32, resume_at: u32) Error!bool {
    const v = vm.stack[end - 1];
    if (try forInNeedsJs(vm, v)) {
        const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("forInKeys"));
        try run_mod.invoke(vm, f, .undefined, &.{v}, end - 1, resume_at, 0);
        return true;
    }
    const keys = if (v.isObject()) try ownKeys(vm, v) else try vm.newArray(0);
    // Keep the source alive to skip keys deleted before their turn.
    if (v.isObject()) vm.objMut(keys).value = v;
    vm.stack[end - 1] = keys;
    return false;
}

/// Whether `for-in` over `v` needs `builtins.js`'s `forInKeys`: a string's indices, a proxy's
/// traps, or an enumerable property on the prototype chain, which the native walk leaves out.
fn forInNeedsJs(vm: *Vm, v: Value) Error!bool {
    if (v.isString()) return true;
    if (!v.isObject()) return false;
    var at = vm.obj(v).proto;
    if (vm.obj(v).class == .proxy) return true;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        const o = vm.heap.obj(at);
        if (o.class == .proxy or o.class == .array and o.b > 0) return true;
        if (o.class == .typed and typed.length(vm, Value.object(at)) > 0) return true;
        if (o.class == .box and o.value.isString()) return true;
        for (vm_mod.props(vm, at)) |p| {
            if (p.flags & (vm_mod.prop_hidden | vm_mod.prop_private) == 0 and !vm.heap.isSym(p.key))
                return true;
        }
        at = o.proto;
    }
    assert(depth <= 10_000);
    return false;
}

/// The enumerable own string keys of `v` in property order: array indices, integer keys in
/// ascending order, then the rest in insertion order.
pub fn ownKeys(vm: *Vm, v: Value) Error!Value {
    return keysOf(vm, v, false);
}

/// Every own string key of `v`, hidden ones too, as `Object.getOwnPropertyNames` lists them.
/// Private names stay out.
pub fn ownNames(vm: *Vm, v: Value) Error!Value {
    return keysOf(vm, v, true);
}

fn keysOf(vm: *Vm, v: Value, hidden: bool) Error!Value {
    const skip: u32 = if (hidden) vm_mod.prop_private else vm_mod.prop_hidden;
    const o = vm.obj(v);
    var n: u32 = 0;
    if (o.class == .array) n = o.buffered();
    if (o.class == .typed) n = typed.length(vm, v);
    if (o.class == .box and o.value.isString()) n = vm.heap.strLen(o.value.payload());
    const list = try vm.newArray(0);
    const is_fn = o.class == .closure or o.class == .native;
    const is_closure = is_fn and o.class == .closure;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (o.class == .array and vm.heap.raw(Value, vm.obj(v).a)[i] == .hole) continue;
        try vm.arrayPush(list, Value.string(try vm_mod.numberString(vm, @floatFromInt(i))));
    }
    const dense: u32 = vm.obj(list).b;
    var ints: u32 = 0;
    for (vm_mod.props(vm, v.payload())) |p| {
        if (p.flags & skip != 0) continue;
        if (vm_mod.arrayIndex(vm, p.key) == null) continue;
        try vm.arrayPush(list, Value.string(p.key));
        ints += 1;
    }
    sortIndexKeys(vm, vm.elementsMut(list)[dense..][0..ints]);
    // An array's attributed elements fill holes between its other indices.
    if (o.class == .array and ints > 0 and dense > 0) try mergeIndexKeys(vm, list, dense);
    // A function's own names follow its integer keys, as every object's integer keys come first.
    if (is_fn) try functionNames(vm, v, list, hidden);
    // An array's or string box's `length` follows its indices and precedes its other keys.
    const has_length = o.class == .array or (o.class == .box and o.value.isString());
    if (hidden and has_length) try vm.arrayPush(list, Value.string(try vm.key("length")));
    var j: u32 = 0;
    while (j < vm_mod.props(vm, v.payload()).len) : (j += 1) {
        const p = vm_mod.props(vm, v.payload())[j];
        if (p.flags & skip != 0 or vm.heap.isSym(p.key)) continue;
        if (vm_mod.arrayIndex(vm, p.key) != null) continue;
        // A function lists its `length` and `name` first, unless it deleted them.
        if (is_fn and vm_mod.metaBit(vm, p.key) != 0 and !vm_mod.metaDeleted(vm, v, p.key)) continue;
        if (is_closure and vm.heap.strIs(p.key, "prototype")) continue;
        try vm.arrayPush(list, Value.string(p.key));
    }
    assert(vm.obj(list).class == .array);
    return list;
}

/// The names a function lists first: `length`, `name`,
/// and a closure's `prototype`, which a constructor or generator makes on first read.
fn functionNames(vm: *Vm, f: Value, list: Value, hidden: bool) Error!void {
    const o = vm.obj(f);
    // A deleted `length` or `name` is gone, and one redefined in place keeps its position.
    for ([_][]const u8{ "length", "name" }) |name| {
        const key = try vm.key(name);
        if (vm_mod.metaDeleted(vm, f, key)) continue;
        if (!hidden) {
            const i = vm_mod.findOwn(vm, f.payload(), key) orelse continue;
            if (vm_mod.props(vm, f.payload())[i].flags & vm_mod.prop_hidden != 0) continue;
        }
        try vm.arrayPush(list, Value.string(key));
    }
    if (!hidden) return;
    if (o.class != .closure) return;
    const k = try vm.key("prototype");
    const has = vm_mod.hasPrototype(vm.heap.code(o.a).flags) or
        vm_mod.findOwn(vm, f.payload(), k) != null;
    if (has) try vm.arrayPush(list, Value.string(k));
    assert(vm.obj(list).class == .array);
}

/// Merges the two ascending runs of index keys in `list`, before and from `mid`, into one.
fn mergeIndexKeys(vm: *Vm, list: Value, mid: u32) Error!void {
    const total = vm.obj(list).b;
    assert(mid <= total);
    const merged = try vm.newArray(total);
    const keys = vm.elementsMut(list);
    const out = vm.elementsMut(merged);
    var a: u32 = 0;
    var b: u32 = mid;
    var k: u32 = 0;
    while (k < total) : (k += 1) {
        const take_a = b >= total or (a < mid and
            vm_mod.arrayIndex(vm, keys[a].payload()).? < vm_mod.arrayIndex(vm, keys[b].payload()).?);
        if (take_a) {
            out[k] = keys[a];
            a += 1;
        } else {
            out[k] = keys[b];
            b += 1;
        }
    }
    assert(a == mid);
    assert(b == total);
    @memcpy(keys, out);
}

fn sortIndexKeys(vm: *Vm, keys: []Value) void {
    // Insertion sort: integer-keyed objects in cells hold few such keys.
    var i: u32 = 1;
    while (i < keys.len) : (i += 1) {
        var j = i;
        while (j > 0 and vm_mod.arrayIndex(vm, keys[j - 1].payload()).? > vm_mod.arrayIndex(vm, keys[j].payload()).?) : (j -= 1) {
            std.mem.swap(Value, &keys[j - 1], &keys[j]);
        }
    }
    assert(i >= keys.len);
}

/// The next value of `source` at `*position`, advancing it, or null at the end.
pub fn next(vm: *Vm, source: Value, position: *Value) Error!?Value {
    const at: u32 = @intFromFloat(position.asNumber());
    if (source.isString()) {
        const s = source.payload();
        const n = vm.heap.strLen(s);
        if (at >= n) return null;
        const u = vm.heap.unit(s, at);
        var width: u32 = 1;
        if (u >= 0xD800 and u < 0xDC00 and at + 1 < n) {
            const low = vm.heap.unit(s, at + 1);
            if (low >= 0xDC00 and low < 0xE000) width = 2;
        }
        const piece = try vm.heap.substring(s, at, at + width);
        position.* = Value.number(@floatFromInt(at + width));
        return Value.string(piece);
    }
    const o = vm.obj(source);
    switch (o.class) {
        .array => {
            var i = at;
            while (i < o.b) : (i += 1) {
                const v = try vm_mod.readElement(vm, source, i);
                if (o.value.isObject() and v.isString() and
                    !try @import("object.zig").hasOwn(vm, o.value, v.payload())) continue;
                position.* = Value.number(@floatFromInt(i + 1));
                return v;
            }
            return null;
        },
        .map, .set => return collectionNext(vm, source, position, if (o.class == .map) 2 else 1),
        .iter => return iterNext(vm, source),
        .typed => {
            const s = typed.span(vm, source) orelse return vm.throwType(
                "ArrayBuffer is detached or resized",
                .{},
            );
            if (at >= s.len) return null;
            const v = try typed.load(vm, typed.kindOf(vm, source), s.bytes, at);
            position.* = Value.number(@floatFromInt(at + 1));
            return v;
        },
        else => return null,
    }
}

/// The next live entry of a Map or Set at `*position`, as `mode` gives it.
fn collectionNext(vm: *Vm, source: Value, position: *Value, mode: u32) Error!?Value {
    var at: u32 = @intFromFloat(position.asNumber());
    while (true) {
        const o = vm.obj(source);
        if (at >= o.b) return null;
        const entry = vm.heap.raw(Value, o.a)[at * 2 ..][0..2];
        at += 1;
        if (entry[0] == .hole) continue;
        const k = entry[0];
        const v = entry[1];
        const result: Value = switch (mode) {
            0 => k,
            1 => if (o.class == .set) k else v,
            else => blk: {
                const pair = try vm.newArray(2);
                vm.elementsMut(pair)[0] = k;
                vm.elementsMut(pair)[1] = if (o.class == .set) k else v;
                break :blk pair;
            },
        };
        position.* = Value.number(@floatFromInt(at));
        return result;
    }
}

/// The next value of iterator `it`. An iterator that returned null drops its source and stays
/// done, also when its source grows later (ECMA-262, 23.1.5.1 and 24.1.5.1).
fn iterNext(vm: *Vm, it: Value) Error!?Value {
    const r = try iterStep(vm, it);
    if (r == null) vm.objMut(it).value = .undefined;
    return r;
}

fn iterStep(vm: *Vm, it: Value) Error!?Value {
    const o = vm.obj(it);
    const source = o.value;
    if (source == .undefined) return null;
    const mode = o.c;
    var position = Value.number(@floatFromInt(o.b));
    if (source.isObject() and vm.obj(source).class == .array) {
        const a = vm.obj(source);
        const at = o.b;
        if (at >= a.b) return null;
        const v = if (mode == 0) Value.undefined else try vm_mod.readElement(vm, source, at);
        const result: Value = switch (mode) {
            0 => Value.number(@floatFromInt(at)),
            1 => v,
            else => blk: {
                const pair = try vm.newArray(2);
                vm.elementsMut(pair)[0] = Value.number(@floatFromInt(at));
                vm.elementsMut(pair)[1] = v;
                break :blk pair;
            },
        };
        vm.objMut(it).b = at + 1;
        return result;
    }
    if (typed.isTyped(vm, source)) return typedStep(vm, it, source, mode);
    if (source.isString()) {
        const r = try next(vm, source, &position);
        vm.objMut(it).b = @intFromFloat(position.asNumber());
        return r;
    }
    const r = try collectionNext(vm, source, &position, mode);
    vm.objMut(it).b = @intFromFloat(position.asNumber());
    return r;
}

/// The next step of an array iterator over a typed array, which throws once the array is out
/// of bounds, as %ArrayIteratorPrototype%.next does (ECMA-262 23.1.5.1).
fn typedStep(vm: *Vm, it: Value, source: Value, mode: u32) Error!?Value {
    const s = typed.span(vm, source) orelse return vm.throwType(
        "ArrayBuffer is detached or resized",
        .{},
    );
    const at = vm.obj(it).b;
    if (at >= s.len) return null;
    const index = Value.number(@floatFromInt(at));
    const result: Value = switch (mode) {
        0 => index,
        1 => try typed.load(vm, typed.kindOf(vm, source), s.bytes, at),
        else => blk: {
            const v = try typed.load(vm, typed.kindOf(vm, source), s.bytes, at);
            const pair = try vm.newArray(2);
            vm.elementsMut(pair)[0] = index;
            vm.elementsMut(pair)[1] = v;
            break :blk pair;
        },
    };
    vm.objMut(it).b = at + 1;
    return result;
}

/// A new iterator over `source` in `mode`.
pub fn newIter(vm: *Vm, source: Value, mode: u32) Error!Value {
    const proto = if (source.isObject()) switch (vm.obj(source).class) {
        .map => vm.realm.map_iterator,
        .set => vm.realm.set_iterator,
        else => vm.realm.iterator,
    } else vm.realm.iterator;
    const it = try vm.newObject(proto, .iter);
    const o = vm.objMut(it);
    // Keep the brand after exhaustion or a change to the public prototype.
    o.a = proto;
    // The brand must compare equal across realms, unlike the prototype pointer.
    o.pad2 = if (proto == vm.realm.map_iterator) 1 else if (proto == vm.realm.set_iterator) 2 else 0;
    o.value = source;
    o.c = mode;
    return it;
}

/// Appends every value `source` yields to array `list`.
pub fn appendAll(vm: *Vm, list: Value, source: Value) Error!void {
    if (!iterable(vm, source)) return notIterable(vm, source);
    var position = Value.number(0);
    try appendRest(vm, list, source, &position);
}

/// Appends what is left of `source` from `position` to `list`, and moves `position` to the
/// end. A failure leaves the list, the position, and an iterator's own state as they were.
pub fn appendRest(vm: *Vm, list: Value, source: Value, from: *Value) Error!void {
    // Copy an iterator's position so a retry after a collection starts from the same place.
    var position = from.*;
    defer from.* = position;
    errdefer position = from.*;
    const before = vm.obj(list).b;
    errdefer vm.objMut(list).b = before;
    const saved_b: u32 = if (source.isObject() and vm.obj(source).class == .iter) vm.obj(source).b else 0;
    errdefer if (source.isObject() and vm.obj(source).class == .iter) {
        vm.objMut(source).b = saved_b;
    };
    // An array, a Map, a Set, or an iterator over one says how many values remain at most, so
    // the list grows once instead of doubling.
    const room = remaining(vm, source, position);
    if (room > 0)
        try vm.reserve(list, @intCast(@min(@as(u64, before) + room, vm_mod.max_elements)));
    while (try next(vm, source, &position)) |v| try vm.arrayPush(list, v);
}

/// At most how many values `source` yields from `position`, or 0 when it is not known.
fn remaining(vm: *Vm, source: Value, position: Value) u32 {
    if (!source.isObject()) return 0;
    const o = vm.obj(source);
    const at: u32 = @intFromFloat(position.asNumber());
    const inner: Value, const from: u32 = switch (o.class) {
        .array, .map, .set => .{ source, at },
        .iter => .{ o.value, o.b },
        else => return 0,
    };
    if (!inner.isObject()) return 0;
    const s = vm.obj(inner);
    return switch (s.class) {
        .array => if (from < s.b) s.b - from else 0,
        // A collection's live count bounds what is left of it.
        .map, .set => s.c,
        else => 0,
    };
}

/// The diagnostic for iterating `v`: reading `Symbol.iterator` of null or undefined fails
/// first, and any other value has no iterator.
fn notIterable(vm: *Vm, v: Value) vm_mod.Error {
    if (!v.isNullish()) assert(!vm_mod.isCallable(vm, vm_mod.getProp(vm, v, vm.realm.sym_iterator) catch .undefined));
    if (v == .null) return vm.throwType("cannot read property 'Symbol.iterator' of null", .{});
    if (v == .undefined)
        return vm.throwType("cannot read property 'Symbol.iterator' of undefined", .{});
    return vm.throwType("value is not iterable", .{});
}
