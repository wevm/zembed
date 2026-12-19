//! Property attributes, extensibility, and prototypes: `Object.defineProperty` and its
//! descriptor, `freeze`, `seal`, `preventExtensions`, and `setPrototypeOf`. A property keeps
//! its attributes in `Prop.flags` (`prop_hidden`, `prop_readonly`, `prop_nonconfig`), and an
//! object its extensibility in `Object.lock`. Array elements have no flags of their own, so
//! `lock_sealed` and `lock_frozen` stand for the attributes of all of them.
//!
//! ECMA-262's ValidateAndApplyPropertyDescriptor governs changes to descriptors.
//! The virtual properties of functions, arrays, and
//! boxed strings (`length`, `name`, indices) report their attributes but cannot be
//! redefined.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const typed = @import("typed.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "Object.setPrototypeOf", .len = 2, .f = setPrototypeOf },
    .{ .path = "Object.defineProperty", .len = 3, .f = defineProperty },
    .{ .path = "Object.isExtensible", .len = 1, .f = isExtensible },
    .{ .path = "Object.preventExtensions", .len = 1, .f = preventExtensions },
    .{ .path = "Object.getOwnPropertyDescriptor", .len = 2, .f = descriptor },
    .{ .path = "Object.seal", .len = 1, .f = seal },
    .{ .path = "Object.freeze", .len = 1, .f = freeze },
    .{ .path = "Object.isSealed", .len = 1, .f = isSealed },
    .{ .path = "Object.isFrozen", .len = 1, .f = isFrozen },
    .{ .path = "Object.prototype.isPrototypeOf", .len = 1, .f = isPrototypeOf },
    .{ .path = "Object.prototype.get __proto__", .len = 0, .f = getProto },
    .{ .path = "Object.prototype.set __proto__", .len = 1, .f = setProto },
    .{ .path = "Object.prototype.__defineGetter__", .len = 2, .f = defineGetter(false) },
    .{ .path = "Object.prototype.__defineSetter__", .len = 2, .f = defineGetter(true) },
    .{ .path = "Object.prototype.__lookupGetter__", .len = 1, .f = lookupGetter(false) },
    .{ .path = "Object.prototype.__lookupSetter__", .len = 1, .f = lookupGetter(true) },
    .{ .path = "Object.prototype.propertyIsEnumerable", .len = 1, .f = propertyIsEnumerable },
    .{ .path = "__intrinsics.createData", .len = 3, .f = createData },
};

/// What one own property is: its value or accessor, and its flags. Virtual properties come
/// with their property flags.
const Own = struct { value: Value, flags: u32 };

/// Whether object `v` has own property `k`, real or virtual.
pub fn hasOwn(vm: *Vm, v: Value, k: u32) Error!bool {
    assert(v.isObject());
    return (try own(vm, v, k)) != null;
}

/// Own property `k` of object `v`, real or virtual, or null.
pub fn own(vm: *Vm, v: Value, k: u32) Error!?Own {
    assert(v.isObject());
    const o = vm.obj(v);
    const nonconfig = vm_mod.prop_nonconfig;
    // A typed array's element is writable, enumerable, and configurable, unless its buffer is
    // immutable, and another numeric key names no property at all.
    if (o.class == .typed) if (typed.numericKey(vm, k)) |x| {
        const i = typed.validIndex(vm, v, x) orelse return null;
        const e = try typed.load(vm, typed.kindOf(vm, v), typed.span(vm, v).?.bytes, i);
        const fixed = if (typed.isImmutable(vm, v)) vm_mod.prop_readonly | nonconfig else 0;
        return .{ .value = e, .flags = fixed };
    };
    if (o.class == .array) {
        // A hole is no element, and an attributed element sits in the property table.
        if (vm_mod.arrayIndex(vm, k)) |i| if (i < o.buffered() and vm.elements(v)[i] != .hole) {
            return .{ .value = vm.elements(v)[i], .flags = elementFlags(o.lock) };
        };
        if (vm.heap.strIs(k, "length")) {
            const fixed = o.lock & heap_mod.lock_frozen != 0 or o.bits & heap_mod.length_readonly != 0;
            const ro: u32 = if (fixed) vm_mod.prop_readonly else 0;
            return .{ .value = Value.number(@floatFromInt(o.b)), .flags = vm_mod.prop_hidden | nonconfig | ro };
        }
    }
    if (vm_mod.findOwn(vm, v.payload(), k)) |i| {
        const p = vm_mod.props(vm, v.payload())[i];
        if (p.flags & vm_mod.prop_private != 0) return null;
        return .{ .value = vm_mod.dataValue(vm, p), .flags = p.flags };
    }
    return virtual(vm, v, k);
}

/// Every array element has these flags.
fn elementFlags(lock: u8) u32 {
    var flags: u32 = 0;
    if (lock & heap_mod.lock_sealed != 0) flags |= vm_mod.prop_nonconfig;
    if (lock & heap_mod.lock_frozen != 0) flags |= vm_mod.prop_readonly;
    return flags;
}

/// The `length` and `name` of a function, the `prototype` a constructor makes on first read,
/// and a boxed string's `length` and indices.
fn virtual(vm: *Vm, v: Value, k: u32) Error!?Own {
    const o = vm.obj(v);
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly;
    switch (o.class) {
        .closure, .native => {
            const is_meta = vm_mod.metaBit(vm, k) != 0 and !vm_mod.metaDeleted(vm, v, k);
            const is_proto = o.class == .closure and vm.heap.strIs(k, "prototype");
            if (!is_meta and !is_proto) return null;
            const value = try vm_mod.getProp(vm, v, k);
            if (value == .undefined and is_proto) return null;
            // A constructor's own `prototype` now exists, writable and not configurable.
            if (is_proto) return own(vm, v, k);
            const sealed = o.lock & heap_mod.lock_sealed != 0;
            return .{ .value = value, .flags = if (sealed) fixed | vm_mod.prop_nonconfig else fixed };
        },
        .box => if (o.value.isString()) {
            const s = o.value.payload();
            const nonconfig = vm_mod.prop_nonconfig;
            if (vm.heap.strIs(k, "length")) {
                const n = Value.number(@floatFromInt(vm.heap.strLen(s)));
                return .{ .value = n, .flags = fixed | nonconfig };
            }
            if (vm_mod.arrayIndex(vm, k)) |i| {
                if (i >= vm.heap.strLen(s)) return null;
                const unit = try vm_mod.stringAt(vm, s, i);
                return .{ .value = unit, .flags = vm_mod.prop_readonly | nonconfig };
            }
        },
        else => {},
    }
    return null;
}

/// `Object.getOwnPropertyDescriptor(o, k)`.
fn descriptor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (v.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const k = try vm_mod.toKey(vm, arg(args, 1));
    if (v.isString()) {
        const p = try own(vm, try vm_mod.box(vm, v), k) orelse return .undefined;
        return fromOwn(vm, p);
    }
    if (!v.isObject()) return .undefined;
    const p = try own(vm, v, k) orelse return .undefined;
    return fromOwn(vm, p);
}

/// The descriptor object for `p`.
pub fn fromOwn(vm: *Vm, p: Own) Error!Value {
    const d = try vm.newObject(vm.realm.object, .plain);
    if (p.flags & vm_mod.prop_accessor != 0) {
        const acc = vm.obj(p.value);
        const set: Value = if (acc.a == 0) .undefined else Value.object(acc.a);
        try vm_mod.setOwn(vm, d, try vm.key("get"), acc.value, 0);
        try vm_mod.setOwn(vm, d, try vm.key("set"), set, 0);
    } else {
        try vm_mod.setOwn(vm, d, try vm.key("value"), p.value, 0);
        const writable = Value.boolean(p.flags & vm_mod.prop_readonly == 0);
        try vm_mod.setOwn(vm, d, try vm.key("writable"), writable, 0);
    }
    const enumerable = Value.boolean(p.flags & vm_mod.prop_hidden == 0);
    try vm_mod.setOwn(vm, d, try vm.key("enumerable"), enumerable, 0);
    const configurable = Value.boolean(p.flags & vm_mod.prop_nonconfig == 0);
    try vm_mod.setOwn(vm, d, try vm.key("configurable"), configurable, 0);
    assert(vm.obj(d).count == 4);
    return d;
}

/// A property descriptor as `defineProperty` reads it: each field, when present.
const Desc = struct {
    value: ?Value = null,
    writable: ?bool = null,
    get: ?Value = null,
    set: ?Value = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    fn isAccessor(d: Desc) bool {
        return d.get != null or d.set != null;
    }
};

/// ToPropertyDescriptor.
fn readDesc(vm: *Vm, obj: Value) Error!Desc {
    if (!obj.isObject()) return vm.throwType("not an object", .{});
    var d: Desc = .{};
    if (try field(vm, obj, "enumerable")) |v| d.enumerable = vm_mod.toBool(vm, v);
    if (try field(vm, obj, "configurable")) |v| d.configurable = vm_mod.toBool(vm, v);
    if (try field(vm, obj, "value")) |v| d.value = v;
    if (try field(vm, obj, "writable")) |v| d.writable = vm_mod.toBool(vm, v);
    if (try field(vm, obj, "get")) |v| {
        if (v != .undefined and !vm_mod.isCallable(vm, v)) return vm.throwType("Getter must be a function", .{});
        d.get = v;
    }
    if (try field(vm, obj, "set")) |v| {
        if (v != .undefined and !vm_mod.isCallable(vm, v)) return vm.throwType("Setter must be a function", .{});
        d.set = v;
    }
    if (d.isAccessor() and (d.value != null or d.writable != null)) {
        return vm.throwType("Invalid property descriptor. Cannot both specify accessors and a value or writable attribute", .{});
    }
    return d;
}

fn field(vm: *Vm, obj: Value, comptime name: []const u8) Error!?Value {
    const k = try vm.key(name);
    if (!try builtins.hasProperty(vm, obj, k)) return null;
    return try vm_mod.getProp(vm, obj, k);
}

fn defineProperty(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const target = arg(args, 0);
    if (!target.isObject()) return vm.throwType("not an object", .{});
    if (!try plainChain(vm, arg(args, 2))) return vm.slowPath("definePlain");
    const k = try vm_mod.toKey(vm, arg(args, 1));
    var d = try readDesc(vm, arg(args, 2));
    if (typed.isTyped(vm, target) and d.value != null and try vm_mod.needsJs(vm, d.value.?)) {
        if (typed.numericKey(vm, k)) |x| {
            // Check the index and flags before JavaScript converts the value.
            d.value = null;
            try defineTyped(vm, target, x, d);
            return vm.slowPath("defineTyped");
        }
    }
    try define(vm, target, k, d);
    return target;
}

/// `__intrinsics.createData(o, k, v)`: CreateDataPropertyOrThrow (ECMA-262 7.3.7), which
/// `builtins.js` calls for each element an Array method creates, without a descriptor object.
/// It returns false for a proxy, whose trap only JavaScript calls.
fn createData(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const target = arg(args, 0);
    if (!target.isObject()) return vm.throwType("not an object", .{});
    if (vm.obj(target).class == .proxy) return .false;
    // An integer index on an array with no indexed own properties and no lock takes the
    // default descriptor straight into the buffer, as `defineElement` would, without turning
    // the index into a key string.
    if (vm.obj(target).class == .array and arg(args, 1).isNumber()) {
        const o = vm.obj(target);
        const x = arg(args, 1).asNumber();
        const plain = o.bits & heap_mod.indexed == 0 and o.lock == 0;
        if (plain and x >= 0 and x < 4294967295.0 and x == @trunc(x)) {
            const i: u32 = @intFromFloat(x);
            assert(@as(f64, @floatFromInt(i)) == x);
            if (i < o.b or o.bits & heap_mod.length_readonly == 0) {
                try vm_mod.setIndex(vm, target, i, arg(args, 2));
                return .true;
            }
        }
    }
    const k = try vm_mod.toKey(vm, arg(args, 1));
    const d: Desc = .{ .value = arg(args, 2), .writable = true, .enumerable = true, .configurable = true };
    try define(vm, target, k, d);
    return .true;
}

/// Whether a native can read descriptor `v`'s fields: none is a JavaScript getter and no proxy
/// is on its chain, since `getProp` runs only native getters.
fn plainChain(vm: *Vm, v: Value) Error!bool {
    if (!v.isObject()) return true;
    const names = [_][]const u8{ "enumerable", "configurable", "value", "writable", "get", "set" };
    for (names) |name| switch (try vm_mod.lookup(vm, v, try vm.key(name))) {
        .value => {},
        .accessor => |a| {
            const g = vm.obj(a).value;
            if (g != .undefined and vm.obj(g).class != .native) return false;
        },
        .proxy => return false,
    };
    return true;
}

/// ValidateAndApplyPropertyDescriptor on `target[k]`, throwing where it fails.
fn define(vm: *Vm, target: Value, k: u32, d: Desc) Error!void {
    const o = vm.obj(target);
    if (o.class == .typed) if (typed.numericKey(vm, k)) |x| return defineTyped(vm, target, x, d);
    if (o.class == .array and vm_mod.arrayIndex(vm, k) != null) return defineElement(vm, target, k, d);
    if (o.class == .array and vm.heap.strIs(k, "length")) return defineLength(vm, target, d);
    return ordinary(vm, target, k, d, try own(vm, target, k));
}

/// ArraySetLength (ECMA-262 10.4.2.4) through a descriptor: the length stays a data property
/// that is not enumerable or configurable, and a non-writable one stays fixed.
fn defineLength(vm: *Vm, target: Value, d: Desc) Error!void {
    assert(vm.obj(target).class == .array);
    // ArraySetLength converts the value before it validates the descriptor, so a bad length
    // throws its RangeError even on a descriptor that is refused.
    const new_len = if (d.value) |v| try vm_mod.arrayLength(vm, v) else null;
    const o = vm.obj(target);
    assert(o.class == .array);
    if (d.isAccessor() or d.configurable == true or d.enumerable == true) return refuse(vm);
    const fixed = o.bits & heap_mod.length_readonly != 0 or o.lock & heap_mod.lock_frozen != 0;
    if (fixed and d.writable == true) return refuse(vm);
    if (new_len) |len| {
        if (fixed and len != vm.obj(target).b) return refuse(vm);
        if (!fixed) vm_mod.setArrayLength(vm, target, len, true) catch |err| {
            // A shrink that stopped at a fixed element still applies writable: false.
            if (err == error.Throw and d.writable == false) vm.objMut(target).bits |= heap_mod.length_readonly;
            return err;
        };
    }
    if (d.writable == false) vm.objMut(target).bits |= heap_mod.length_readonly;
}

/// ValidateAndApplyPropertyDescriptor on ordinary property `k` of `target`, which `current`
/// describes or which does not exist.
fn ordinary(vm: *Vm, target: Value, k: u32, d: Desc, current: ?Own) Error!void {
    const o = vm.obj(target);
    if (current == null and o.lock & heap_mod.lock_closed != 0) {
        return vm.throwType("object is not extensible", .{});
    }
    const old: Own = current orelse .{ .value = .undefined, .flags = defaults };
    if (current != null) try validate(vm, old, d);
    const was_accessor = old.flags & vm_mod.prop_accessor != 0;
    var flags = old.flags & ~(vm_mod.prop_hidden | vm_mod.prop_nonconfig);
    const enumerable = d.enumerable orelse (old.flags & vm_mod.prop_hidden == 0);
    const configurable = d.configurable orelse (old.flags & vm_mod.prop_nonconfig == 0);
    if (!enumerable) flags |= vm_mod.prop_hidden;
    if (!configurable) flags |= vm_mod.prop_nonconfig;
    if (d.isAccessor()) {
        flags &= ~(vm_mod.prop_readonly | vm_mod.prop_accessor | vm_mod.prop_mapped);
        return vm_mod.defineAccessor(vm, target, k, d.get, d.set, flags);
    }
    if (was_accessor and d.value == null and d.writable == null) {
        return vm_mod.setOwn(vm, target, k, old.value, flags);
    }
    flags &= ~vm_mod.prop_accessor;
    const writable = d.writable orelse (!was_accessor and old.flags & vm_mod.prop_readonly == 0);
    if (writable) flags &= ~vm_mod.prop_readonly else flags |= vm_mod.prop_readonly;
    const value = d.value orelse (if (was_accessor) .undefined else old.value);
    if (flags & vm_mod.prop_mapped != 0) {
        const index = vm_mod.findOwn(vm, target.payload(), k).?;
        const p = &vm_mod.propsMut(vm, target.payload())[index];
        vm.objMut(p.value).value = value;
        if (writable) {
            p.flags = flags;
            return;
        }
        flags &= ~vm_mod.prop_mapped;
    }
    try vm_mod.setOwn(vm, target, k, value, flags);
}

/// The flags of a property that a descriptor creates: not enumerable, writable, or
/// configurable unless it says so.
const defaults: u32 = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;

/// The changes a non-configurable property refuses.
fn validate(vm: *Vm, old: Own, d: Desc) Error!void {
    if (old.flags & vm_mod.prop_nonconfig == 0) return;
    if (d.configurable == true) return refuse(vm);
    if (d.enumerable) |e| if (e == (old.flags & vm_mod.prop_hidden != 0)) return refuse(vm);
    const was_accessor = old.flags & vm_mod.prop_accessor != 0;
    if (d.isAccessor() != was_accessor and (d.isAccessor() or d.value != null or d.writable != null)) {
        return refuse(vm);
    }
    if (was_accessor) {
        const acc = vm.obj(old.value);
        if (d.get) |g| if (g != acc.value) return refuse(vm);
        if (d.set) |s| if (s != (if (acc.a == 0) Value.undefined else Value.object(acc.a))) return refuse(vm);
        return;
    }
    if (old.flags & vm_mod.prop_readonly == 0) return;
    if (d.writable == true) return refuse(vm);
    if (d.value) |v| if (!vm_mod.sameValue(vm, v, old.value)) return refuse(vm);
}

fn refuse(vm: *Vm) Error {
    return vm.throwType("property is not configurable", .{});
}

/// `defineProperty` on an array index. An element that keeps the default attributes stays in
/// the element buffer. Any other moves to the property table and leaves a hole.
fn defineElement(vm: *Vm, target: Value, k: u32, d: Desc) Error!void {
    const o = vm.objMut(target);
    const i = vm_mod.arrayIndex(vm, k).?;
    if (o.bits & heap_mod.indexed != 0 and vm_mod.findOwn(vm, target.payload(), k) != null) {
        return ordinary(vm, target, k, d, try own(vm, target, k));
    }
    const present = i < o.buffered() and vm.elements(target)[i] != .hole;
    if (!present and o.lock & heap_mod.lock_closed != 0) return vm.throwType("object is not extensible", .{});
    if (i >= o.b and o.bits & heap_mod.length_readonly != 0) return refuse(vm);
    const old: ?Own = if (present) .{ .value = vm.elements(target)[i], .flags = elementFlags(o.lock) } else null;
    if (old) |cur| try validate(vm, cur, d);
    const was_default = if (old) |cur| cur.flags == 0 else false;
    const default = !d.isAccessor() and (d.writable orelse was_default) and
        (d.enumerable orelse was_default) and (d.configurable orelse was_default);
    if (default and o.lock == 0) {
        const v = d.value orelse if (old) |cur| cur.value else .undefined;
        return vm_mod.setIndex(vm, target, i, v);
    }
    // Publish the length and clear any buffer slot only once the descriptor fits.
    try ordinary(vm, target, k, d, old);
    if (i >= o.b) vm.setLength(target, i + 1);
    if (present) vm.elementsMut(target)[i] = .hole;
    o.bits |= heap_mod.indexed;
}

/// [[DefineOwnProperty]] of a typed array for a numeric key (ECMA-262 10.4.5.3): the element
/// must exist, and the descriptor may only keep it a writable, enumerable, configurable value.
fn defineTyped(vm: *Vm, target: Value, x: f64, d: Desc) Error!void {
    const i = typed.validIndex(vm, target, x) orelse {
        return vm.throwType("out-of-bound index in typed array", .{});
    };
    const refused = d.configurable == false or d.enumerable == false or d.isAccessor() or d.writable == false;
    if (refused) return vm.throwType("invalid descriptor flags", .{});
    const v = d.value orelse return;
    try typed.setNumeric(vm, target, @floatFromInt(i), v);
}

fn setLock(vm: *Vm, args: []const Value, lock: u8, prop_flags: u32) Error!Value {
    const v = arg(args, 0);
    if (!v.isObject()) return v;
    // Sealing or freezing makes each element non-configurable, which a typed array refuses.
    if (typed.isTyped(vm, v)) {
        const view = vm.obj(v);
        const fixed_shared = view.d & typed.view_tracking == 0 and typed.shared(vm, view.value);
        if (!fixed_shared and vm.obj(view.value).d & typed.buffer_resizable != 0)
            return vm.throwType("resizable typed array", .{});
    }
    const elements = typed.isTyped(vm, v) and typed.length(vm, v) > 0;
    // SetIntegrityLevel prevents extensions before it tries to change any descriptors.
    vm.objMut(v).lock |= heap_mod.lock_closed;
    if (elements and prop_flags != 0) return vm.throwType("invalid descriptor flags", .{});
    for (vm_mod.propsMut(vm, v.payload())) |*p| {
        if (p.flags & vm_mod.prop_private != 0) continue;
        if (prop_flags & vm_mod.prop_readonly != 0 and p.flags & vm_mod.prop_mapped != 0) {
            p.value = vm_mod.dataValue(vm, p.*);
            p.flags &= ~vm_mod.prop_mapped;
        }
        p.flags |= prop_flags & vm_mod.prop_nonconfig;
        if (p.flags & vm_mod.prop_accessor == 0) p.flags |= prop_flags & vm_mod.prop_readonly;
    }
    vm.objMut(v).lock |= lock;
    assert(vm.obj(v).lock & heap_mod.lock_closed != 0);
    return v;
}

fn preventExtensions(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return setLock(vm, args, heap_mod.lock_closed, 0);
}

fn seal(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return setLock(vm, args, heap_mod.lock_closed | heap_mod.lock_sealed, vm_mod.prop_nonconfig);
}

fn freeze(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const all = heap_mod.lock_closed | heap_mod.lock_sealed | heap_mod.lock_frozen;
    return setLock(vm, args, all, vm_mod.prop_nonconfig | vm_mod.prop_readonly);
}

fn isExtensible(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    return Value.boolean(v.isObject() and vm.obj(v).lock & heap_mod.lock_closed == 0);
}

/// Whether `v` is closed and every own property has `flags`: `prop_nonconfig` for sealed,
/// and `prop_readonly` too for frozen, which an accessor needs not have.
fn locked(vm: *Vm, v: Value, flags: u32) bool {
    if (!v.isObject()) return true;
    const o = vm.obj(v);
    if (o.lock & heap_mod.lock_closed == 0) return false;
    if (o.class == .array and o.b > 0 and elementFlags(o.lock) & flags != flags) return false;
    if (o.class == .typed and typed.length(vm, v) > 0) return false;
    for (vm_mod.props(vm, v.payload())) |p| {
        if (p.flags & vm_mod.prop_private != 0) continue;
        const need = if (p.flags & vm_mod.prop_accessor != 0) flags & ~vm_mod.prop_readonly else flags;
        if (p.flags & need != need) return false;
    }
    return true;
}

fn isSealed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(locked(vm, arg(args, 0), vm_mod.prop_nonconfig));
}

fn isFrozen(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(locked(vm, arg(args, 0), vm_mod.prop_nonconfig | vm_mod.prop_readonly));
}

fn setPrototypeOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    const proto = arg(args, 1);
    if (v.isNullish()) return vm.throwType("not an object", .{});
    if (!proto.isObject() and proto != .null) return vm.throwType("not an object", .{});
    if (!v.isObject()) return v;
    try setProtoOf(vm, v, proto);
    return v;
}

/// Sets the prototype of object `v` to `proto`, an object or null (ECMA-262 OrdinarySetPrototypeOf).
fn setProtoOf(vm: *Vm, v: Value, proto: Value) Error!void {
    assert(v.isObject());
    if (!proto.isObject()) assert(proto == .null);
    const p: u32 = if (proto.isObject()) proto.payload() else 0;
    if (vm.obj(v).proto == p) return;
    if (v.payload() == vm.realm.object) {
        return vm.throwType("'Immutable prototype object 'Object.prototype' cannot have their prototype set'", .{});
    }
    if (vm.obj(v).lock & heap_mod.lock_closed != 0) return vm.throwType("object is not extensible", .{});
    var at = p;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        if (at == v.payload()) return vm.throwType("circular prototype chain", .{});
        at = vm.heap.obj(at).proto;
    }
    vm.objMut(v).proto = p;
}

fn getProto(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    if (this.isObject() and vm.obj(this).class == .proxy) return vm.slowPath("getProto");
    return @import("natives.zig").protoOf(vm, this);
}

fn setProto(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const proto = arg(args, 0);
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    if (!this.isObject() or (!proto.isObject() and proto != .null)) return .undefined;
    if (vm.obj(this).class == .proxy) return vm.slowPath("setProto");
    try setProtoOf(vm, this, proto);
    return .undefined;
}

/// `__defineGetter__` and `__defineSetter__` (ECMA-262 B.2.2.2): an enumerable, configurable
/// accessor half on `this`.
fn defineGetter(comptime setter: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
            const fn_value = arg(args, 1);
            if (!vm_mod.isCallable(vm, fn_value)) {
                return vm.throwType(if (setter) "Setter must be a function" else "Getter must be a function", .{});
            }
            if (!this.isObject()) return .undefined;
            if (vm_mod.isProxy(vm, this)) return vm.slowPath(if (setter) "defineSetter" else "defineGetter");
            const k = try vm_mod.toKey(vm, arg(args, 0));
            const d: Desc = if (setter) .{ .set = fn_value, .enumerable = true, .configurable = true } else .{ .get = fn_value, .enumerable = true, .configurable = true };
            try define(vm, this, k, d);
            return .undefined;
        }
    }.f;
}

/// `__lookupGetter__` and `__lookupSetter__` (ECMA-262 B.2.2.4): the accessor half that `this`
/// or its prototypes hold for the key, or undefined.
fn lookupGetter(comptime setter: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
            if (vm_mod.chainProxy(vm, this) != null)
                return vm.slowPath(if (setter) "lookupSetter" else "lookupGetter");
            const k = try vm_mod.toKey(vm, arg(args, 0));
            var at = @import("natives.zig").protoOf(vm, this);
            if (this.isObject()) at = this;
            var depth: u32 = 0;
            while (at.isObject() and depth < 10_000) : (depth += 1) {
                if (try own(vm, at, k)) |p| {
                    if (p.flags & vm_mod.prop_accessor == 0) return .undefined;
                    const acc = vm.obj(p.value);
                    if (setter) return if (acc.a == 0) .undefined else Value.object(acc.a);
                    return acc.value;
                }
                at = if (vm.obj(at).proto == 0) .null else Value.object(vm.obj(at).proto);
            }
            return .undefined;
        }
    }.f;
}

fn isPrototypeOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    if (!v.isObject()) return .false;
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    if (!this.isObject()) return .false;
    var at = vm.obj(v).proto;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        if (at == this.payload()) return .true;
        at = vm.heap.obj(at).proto;
    }
    return .false;
}

fn propertyIsEnumerable(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isObject()) return vm.slowPath("propertyIsEnumerable");
    const k = try vm_mod.toKey(vm, arg(args, 0));
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const receiver = if (this.isString()) try vm_mod.box(vm, this) else this;
    if (!receiver.isObject()) return .false;
    const p = try own(vm, receiver, k) orelse return .false;
    return Value.boolean(p.flags & vm_mod.prop_hidden == 0);
}
