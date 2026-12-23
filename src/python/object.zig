//! The object model: classes and their method resolution order, attribute lookup with
//! descriptors, instances, functions, tuples and exceptions.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const call_mod = @import("call.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const natives = @import("natives.zig");
const slots = @import("slots.zig");
const code_flags = @import("code.zig").flags;
const capi = @import("capi/capi.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Kind = heap_mod.Kind;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const Cls = vm_mod.Cls;
const F = vm_mod.F;
const Fn = vm_mod.Fn;
const K = vm_mod.K;

/// Exception fields.
pub const EX = struct {
    pub const args = 0;
    pub const traceback = 1;
    pub const cause = 2;
    pub const context = 3;
    pub const suppress = 4;
    /// A dict of the attributes CPython keeps in slots, such as `errno` and `lineno`, which
    /// `__dict__` leaves out. None until the first is set.
    pub const attrs = 5;
    pub const dict = 6;
    pub const count = 7;
};

/// Traceback entries: a tuple of the frame, its line and the next entry.
pub const TB = struct {
    pub const frame = 0;
    pub const line = 1;
    pub const next = 2;
};

// Tuples.

pub inline fn tupleLen(vm: *const Vm, t: u32) u32 {
    const hd = vm.heap.header(t);
    assert(hd.kind == .tuple);
    const n: u32 = @intCast(vm.heap.values(t).len);
    return n - @intFromBool(hd.flags & heap_mod.has_dict != 0);
}

pub inline fn tupleItems(vm: *const Vm, t: u32) []Value {
    return vm.heap.values(t)[0..tupleLen(vm, t)];
}

pub fn newTuple(vm: *Vm, items: []const Value) Err!Value {
    if (items.len == 0 and vm.roots.empty_tuple != 0) return .ref(vm.roots.empty_tuple);
    const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(items.len), .none);
    @memcpy(vm.heap.values(t), items);
    return .ref(t);
}

pub fn newSlice(vm: *Vm, start: Value, stop: Value, step: Value) Err!Value {
    const s = try vm.heap.allocValues(.slice, vm.class(.slice), 3, .none);
    const v = vm.heap.values(s);
    v[0] = start;
    v[1] = stop;
    v[2] = step;
    return .ref(s);
}

pub inline fn moduleDict(vm: *const Vm, m: u32) u32 {
    return vm.heap.field(m, 0).asRef();
}

// Classes.

pub inline fn classOf(vm: *const Vm, v: Value) u32 {
    if (v.isFloat()) return vm.class(.float);
    return switch (v.tag().?) {
        .int => vm.class(.int),
        .boolean => vm.class(.bool),
        .special => switch (v) {
            .none => vm.class(.none_type),
            .not_implemented => vm.class(.not_implemented_type),
            .ellipsis => vm.class(.ellipsis),
            else => vm.class(.object),
        },
        .ref => vm.heap.header(v.asRef()).cls,
    };
}

pub fn className(vm: *const Vm, cls: u32) []const u8 {
    return text.slice(vm, vm.heap.field(cls, K.name).*);
}

pub fn typeName(vm: *const Vm, v: Value) []const u8 {
    return className(vm, classOf(vm, v));
}

pub fn layout(vm: *const Vm, cls: u32) i64 {
    return vm.heap.field(cls, K.layout).asSmall();
}

pub fn layoutKind(vm: *const Vm, cls: u32) Kind {
    return @fromBackingInt(@as(u8, @truncate(@as(u64, @bitCast(layout(vm, cls))))));
}

pub fn isBuiltinClass(vm: *const Vm, cls: u32) bool {
    return layout(vm, cls) & vm_mod.builtin_class != 0;
}

/// Whether assignment to the attributes of class `cls` fails: a builtin or frozen class.
pub fn isImmutableClass(vm: *const Vm, cls: u32) bool {
    return layout(vm, cls) & (vm_mod.builtin_class | vm_mod.immutable_class) != 0;
}

pub fn mro(vm: *const Vm, cls: u32) []Value {
    return tupleItems(vm, vm.heap.field(cls, K.mro).asRef());
}

pub fn isSubclass(vm: *const Vm, cls: u32, base: u32) bool {
    if (cls == base) return true;
    for (mro(vm, cls)) |c| if (c.asRef() == base) return true;
    return false;
}

pub fn isInstance(vm: *const Vm, v: Value, cls: u32) bool {
    return isSubclass(vm, classOf(vm, v), cls);
}

pub fn isClass(vm: *const Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .class;
}

/// Find `key` in the class's method resolution order, without descriptors.
pub fn lookupClass(vm: *Vm, cls: u32, key: Value) Err!?Value {
    const cached = key.isRef() and vm.heap.kind(key.asRef()) == .str and
        vm.heap.header(key.asRef()).flags & heap_mod.interned != 0;
    if (!cached) return lookupMro(vm, cls, key);
    const name = key.asRef();
    // Two ways per set: a hit in either answers, and a miss moves the first way's entry to
    // the second, so two lookups that share a set both stay.
    const at = vm_mod.cacheSlot(cls, name, vm_mod.attr_cache_len / 2) * 2;
    const ways = vm.attr_cache[at..][0..2];
    for (ways) |*e| if (e.epoch == vm.attr_epoch and e.cls == cls and e.name == name) {
        return if (e.value == .empty) null else e.value;
    };
    // A lookup can run `__eq__`, which may change a class dict, so the entry takes the epoch
    // from before it and lapses at once after such a change.
    const epoch = vm.attr_epoch;
    const found = try lookupMro(vm, cls, key);
    ways[1] = ways[0];
    ways[0] = .{ .epoch = epoch, .cls = cls, .name = name, .value = found orelse .empty };
    return found;
}

fn lookupMro(vm: *Vm, cls: u32, key: Value) Err!?Value {
    for (mro(vm, cls)) |c| {
        if (try coll.dictGet(vm, vm.heap.field(c.asRef(), K.dict).asRef(), key)) |v| return v;
    }
    return null;
}

// Inline values. An instance of a Python class with instance dicts starts with its
// attributes inline, after its slot cells, as CPython's inline values and V8's hidden
// classes keep them. Field 0 then holds the count `n` of attributes as a small integer,
// and attribute `i` is named by key `i` of the class's shared keys (`K.keys`), so the
// instance's insertion order is the keys' order. The instance materializes a dict, stored
// in field 0 for good, when code reads `__dict__`, deletes an attribute, adds a key out of
// the shared order or past its reserved values, uses a key that is not an exact string, or
// changes its class. Field 0 holds `.empty` for a class without instance dicts.

/// The most values an instance keeps inline.
const max_inline: u32 = 30;

/// The index of an instance's first inline value: after its dict cell and its slot cells.
pub fn inlineBase(vm: *const Vm, cls: u32) u32 {
    return 1 + slots.slotCount(vm, cls);
}

/// The attribute count of an instance whose attributes are inline, or null.
pub fn inlineCount(vm: *const Vm, off: u32) ?u32 {
    if (vm.heap.kind(off) != .instance) return null;
    const f0 = vm.heap.field(off, 0).*;
    if (!f0.isSmall()) return null;
    return @intCast(f0.asSmall());
}

/// The shared keys of a class's inline instances, oldest first.
pub fn sharedKeys(vm: *const Vm, cls: u32) []Value {
    const l = vm.heap.field(cls, K.keys).*;
    if (l == .none) return &.{};
    return coll.listItems(vm, l.asRef());
}

/// Whether the shared key `k`, an interned string, names the attribute `key`, an exact string.
fn sameKey(vm: *Vm, k: Value, key: Value) bool {
    if (k == key) return true;
    if (vm.heap.header(key.asRef()).flags & heap_mod.interned != 0) return false;
    if (text.hashStr(vm, k.asRef()) != text.hashStr(vm, key.asRef())) return false;
    return std.mem.eql(u8, text.slice(vm, k), text.slice(vm, key));
}

/// The position of `key`, an exact string, among the first `n` shared keys of `cls`.
fn keyIndex(vm: *Vm, cls: u32, n: u32, key: Value) ?u32 {
    const keys = sharedKeys(vm, cls);
    assert(n <= keys.len);
    assert(text.isExactStr(vm, key));
    for (keys[0..n], 0..) |k, i| if (k == key) return @intCast(i);
    if (vm.heap.header(key.asRef()).flags & heap_mod.interned != 0) return null;
    for (keys[0..n], 0..) |k, i| if (sameKey(vm, k, key)) return @intCast(i);
    return null;
}

/// The inline values a new instance of `cls` reserves: the `store_attr` names of each
/// `__init__` along its method resolution order, since an `__init__` usually calls its base's.
/// An instance that outgrows them raises the count for later instances.
fn inlineCap(vm: *Vm, cls: u32) Err!u32 {
    const known = vm.heap.field(cls, K.inline_cap).*;
    if (known.isSmall()) return @intCast(known.asSmall());
    var n: u32 = 0;
    for (mro(vm, cls)) |c| {
        const d = vm.heap.field(c.asRef(), K.dict).asRef();
        const init = try coll.dictGet(vm, d, vm.name(.__init__)) orelse continue;
        if (!isKind(vm, init, .function)) continue;
        n += storedNames(vm, vm.heap.field(init.asRef(), Fn.code_).asRef());
    }
    n = @min(n, max_inline);
    vm.heap.field(cls, K.inline_cap).* = Value.small(n).?;
    assert(n <= max_inline);
    return n;
}

/// The count of distinct names a code's `store_attr` instructions store, at most `max_inline`.
fn storedNames(vm: *Vm, c: u32) u32 {
    const code_mod = @import("code.zig");
    const bytes = vm.heap.data(vm.heap.field(c, vm_mod.C.bytecode).asRef());
    var seen: [max_inline]u32 = undefined;
    var n: u32 = 0;
    var pc: u32 = 0;
    while (pc < bytes.len and n < max_inline) {
        const op: code_mod.Op = @fromBackingInt(bytes[pc]);
        const size = op.size();
        assert(pc + size <= bytes.len);
        if (op == .store_attr) {
            const arg = code_mod.readArg(bytes, pc);
            if (std.mem.indexOfScalar(u32, seen[0..n], arg) == null) {
                seen[n] = arg;
                n += 1;
            }
        }
        pc += size;
    }
    assert(n <= max_inline);
    return n;
}

/// Raises the values that later instances of `cls` reserve, after one outgrew its own.
fn growCap(vm: *Vm, cls: u32, need: u32) void {
    const f = vm.heap.field(cls, K.inline_cap);
    const now: u32 = if (f.isSmall()) @intCast(f.asSmall()) else 0;
    f.* = Value.small(@min(@max(now, need), max_inline)).?;
    assert(f.isSmall());
}

/// Moves an inline instance's attributes into a new dict in field 0, in insertion order,
/// and clears the inline values. The allocation comes first, so a collection leaves the
/// instance unchanged.
fn materialize(vm: *Vm, off: u32) Err!u32 {
    const n = inlineCount(vm, off).?;
    const d = (try coll.newDict(vm, n)).asRef();
    const cls = vm.heap.header(off).cls;
    const base = inlineBase(vm, cls);
    const keys = sharedKeys(vm, cls);
    const all = vm.heap.values(off);
    assert(base + n <= all.len);
    for (keys[0..n], all[base..][0..n]) |k, v| try coll.dictSet(vm, d, k, v);
    @memset(all[base..], .empty);
    all[0] = .ref(d);
    assert(coll.dictLen(vm, d) == n);
    return d;
}

/// Appends `key` to the shared keys of `cls`, interned, and returns the stored key.
fn addSharedKey(vm: *Vm, cls: u32, key: Value) Err!Value {
    const k = try text.intern(vm, text.slice(vm, key));
    if (vm.heap.field(cls, K.keys).* == .none) {
        const l = try coll.newList(vm, &.{});
        vm.heap.field(cls, K.keys).* = l;
    }
    try coll.listAppend(vm, vm.heap.field(cls, K.keys).asRef(), k);
    assert(sharedKeys(vm, cls).len > 0);
    return k;
}

/// Stores `obj.key = value` in an inline instance, or returns false when the instance must
/// materialize its dict first. A new key extends the shared keys when the instance holds
/// all of them, or matches the next one.
fn inlineStore(vm: *Vm, off: u32, key: Value, value: Value) Err!bool {
    const n = inlineCount(vm, off).?;
    const cls = vm.heap.header(off).cls;
    if (!text.isExactStr(vm, key)) return false;
    const base = inlineBase(vm, cls);
    if (keyIndex(vm, cls, n, key)) |at| {
        vm.heap.field(off, base + at).* = value;
        return true;
    }
    const cap: u32 = @as(u32, @intCast(vm.heap.values(off).len)) - base;
    if (n >= cap) {
        growCap(vm, cls, n + 1);
        return false;
    }
    const keys = sharedKeys(vm, cls);
    if (n < keys.len) {
        if (!sameKey(vm, keys[n], key)) return false;
    } else {
        assert(n == keys.len);
        _ = try addSharedKey(vm, cls, key);
    }
    vm.heap.field(off, base + n).* = value;
    vm.heap.field(off, 0).* = Value.small(n + 1).?;
    return true;
}

/// `obj.key` from the instance's own attributes, inline or in its dict, or null.
pub fn instanceGet(vm: *Vm, obj: Value, key: Value) Err!?Value {
    if (!obj.isRef()) return null;
    const off = obj.asRef();
    if (inlineCount(vm, off)) |n| {
        if (text.isExactStr(vm, key)) {
            const cls = vm.heap.header(off).cls;
            const at = keyIndex(vm, cls, n, key) orelse return null;
            return vm.heap.field(off, inlineBase(vm, cls) + at).*;
        }
        _ = try materialize(vm, off);
    }
    const d = instanceDict(vm, obj) orelse return null;
    return try coll.dictGet(vm, d, key);
}

/// Deletes `obj.key` from the instance's own attributes. Returns null when the object keeps
/// no attributes, else whether the key was there.
pub fn instanceDelete(vm: *Vm, obj: Value, key: Value) Err!?bool {
    if (obj.isRef()) if (inlineCount(vm, obj.asRef())) |n| {
        const off = obj.asRef();
        const cls = vm.heap.header(off).cls;
        if (text.isExactStr(vm, key) and keyIndex(vm, cls, n, key) == null) return false;
        _ = try materialize(vm, off);
    };
    const d = instanceDict(vm, obj) orelse return null;
    return try coll.dictDelete(vm, d, key);
}

/// Gives an inline instance a dict before its class changes, since its shared keys belong
/// to the old class.
pub fn detachKeys(vm: *Vm, obj: Value) Err!void {
    if (!obj.isRef()) return;
    if (inlineCount(vm, obj.asRef()) == null) return;
    _ = try materialize(vm, obj.asRef());
    assert(inlineCount(vm, obj.asRef()) == null);
}

/// The instance dict of an object, or null when it has none or keeps its attributes inline.
pub fn instanceDict(vm: *const Vm, v: Value) ?u32 {
    if (!v.isRef()) return null;
    const off = v.asRef();
    const hd = vm.heap.header(off);
    const d: Value = switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0).*,
        .function => vm.heap.field(off, Fn.dict).*,
        .exception => vm.heap.field(off, EX.dict).*,
        .class => vm.heap.field(off, K.dict).*,
        else => if (hd.flags & heap_mod.has_dict != 0) blk: {
            if (dictHidden(vm, off)) return null;
            const all = vm.heap.values(off);
            break :blk all[all.len - 1];
        } else return null,
    };
    if (!d.isRef()) return null;
    return d.asRef();
}

/// Whether the dict cell of an object belongs to its slots: its class keeps no instance
/// dicts, as a class whose `__slots__` leaves out `__dict__`.
fn dictHidden(vm: *const Vm, off: u32) bool {
    const l = layout(vm, vm.heap.header(off).cls);
    assert(vm.heap.kind(off) != .class);
    return l & vm_mod.builtin_class == 0 and l & vm_mod.instance_dict == 0;
}

pub fn ensureDict(vm: *Vm, v: Value) Err!?u32 {
    if (instanceDict(vm, v)) |d| return d;
    if (!v.isRef()) return null;
    const off = v.asRef();
    if (inlineCount(vm, off) != null) return try materialize(vm, off);
    const hd = vm.heap.header(off);
    if (hd.kind != .class and dictHidden(vm, off)) return null;
    const slot: *Value = switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0),
        .function => vm.heap.field(off, Fn.dict),
        .exception => vm.heap.field(off, EX.dict),
        else => if (hd.flags & heap_mod.has_dict != 0) blk: {
            const all = vm.heap.values(off);
            break :blk &all[all.len - 1];
        } else return null,
    };
    if (slot.* == .empty and hd.kind == .instance) return null;
    const d = try coll.newDict(vm, 0);
    // Re-read the slot: the allocation does not move cells, but keep the order explicit.
    switch (hd.kind) {
        .instance, .module => vm.heap.field(off, 0).* = d,
        .function => vm.heap.field(off, Fn.dict).* = d,
        .exception => vm.heap.field(off, EX.dict).* = d,
        else => {
            const all = vm.heap.values(off);
            all[all.len - 1] = d;
        },
    }
    return d.asRef();
}

/// `obj.__dict__ = value`: replaces the instance dict. Returns false for an object without one.
pub fn setInstanceDict(vm: *Vm, obj: Value, value: Value) Err!bool {
    _ = try ensureDict(vm, obj) orelse return false;
    if (!isKind(vm, value, .dict)) {
        const shown = typeName(vm, value);
        return vm.typeError("__dict__ must be set to a dictionary, not a '{s}'", .{shown});
    }
    const off = obj.asRef();
    switch (vm.heap.kind(off)) {
        .instance, .module => vm.heap.field(off, 0).* = value,
        .function => vm.heap.field(off, Fn.dict).* = value,
        .exception => vm.heap.field(off, EX.dict).* = value,
        else => {
            const all = vm.heap.values(off);
            all[all.len - 1] = value;
        },
    }
    assert(instanceDict(vm, obj) == value.asRef());
    return true;
}

fn isKind(vm: *const Vm, v: Value, k: Kind) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == k;
}

/// True when the attribute is a data descriptor: a property, or a Python object whose class
/// defines `__set__` or `__delete__`.
fn isDataDescriptor(vm: *Vm, attr: Value) Err!bool {
    if (isKind(vm, attr, .property)) return true;
    if (!attr.isRef()) return false;
    if (slots.isMember(vm, attr)) return true;
    const cls = classOf(vm, attr);
    if (isBuiltinClass(vm, cls)) return false;
    if (try lookupClass(vm, cls, vm.name(.__set__)) != null) return true;
    return try lookupClass(vm, cls, vm.name(.__delete__)) != null;
}

fn hasGet(vm: *Vm, attr: Value) Err!bool {
    if (!attr.isRef()) return false;
    const cls = classOf(vm, attr);
    if (isBuiltinClass(vm, cls)) return false;
    return try lookupClass(vm, cls, vm.name(.__get__)) != null;
}

/// True for a function that binds its receiver when found on a class.
fn isMethodFunction(vm: *Vm, v: Value) bool {
    return isKind(vm, v, .function) and vm.heap.header(v.asRef()).flags & heap_mod.unbound == 0;
}

pub fn bindMethod(vm: *Vm, func: Value, self: Value) Err!Value {
    const m = try vm.heap.allocValues(.method, vm.class(.method), 2, .none);
    vm.heap.field(m, 0).* = func;
    vm.heap.field(m, 1).* = self;
    return .ref(m);
}

/// True for an unbound native of a class, a method descriptor that binds its receiver. A
/// builtin function stored on a class stays unbound, as in CPython.
fn isMethodNative(vm: *Vm, v: Value) bool {
    if (!isKind(vm, v, .native)) return false;
    if (vm.heap.field(v.asRef(), 1).* != .empty) return false;
    return classOf(vm, v) == vm.class(.method_descriptor);
}

/// A method descriptor bound to `self`, as a builtin method.
pub fn bindNative(vm: *Vm, native: Value, self: Value) Err!Value {
    const off = native.asRef();
    const n = try vm.heap.allocValues(.native, vm.class(.builtin_function), 3, .none);
    vm.heap.field(n, 0).* = vm.heap.field(off, 0).*;
    vm.heap.field(n, 1).* = self;
    vm.heap.field(n, 2).* = vm.heap.field(off, 2).*;
    return .ref(n);
}

/// Apply the descriptor protocol to a class attribute found for `obj` of class `cls`.
fn bind(vm: *Vm, attr: Value, obj: Value, cls: u32) Err!Outcome {
    if (!attr.isRef()) return .{ .value = attr };
    switch (vm.heap.kind(attr.asRef())) {
        .function => return .{ .value = if (!isMethodFunction(vm, attr)) attr else try bindMethod(vm, attr, obj) },
        .native => {
            if (!isMethodNative(vm, attr)) return .{ .value = attr };
            return .{ .value = try bindNative(vm, attr, obj) };
        },
        .classmethod => return .{ .value = try bindAny(vm, vm.heap.field(attr.asRef(), 0).*, .ref(cls)) },
        .staticmethod => return .{ .value = vm.heap.field(attr.asRef(), 0).* },
        .property => {
            const fget = vm.heap.field(attr.asRef(), 0).*;
            if (fget == .none) return vm.raiseMsg(.AttributeError, "property has no getter");
            return call_mod.prepare(vm, fget, .empty, &.{obj}, .none);
        },
        else => {
            if (slots.isMember(vm, attr)) return .{ .value = try slots.get(vm, attr.asRef(), obj) };
            if (try hasGet(vm, attr)) return vm.preludeCall("_descr_get", &.{ attr, obj, .ref(cls) });
            return .{ .value = attr };
        },
    }
}

fn bindAny(vm: *Vm, func: Value, self: Value) Err!Value {
    if (isKind(vm, func, .native) and vm.heap.field(func.asRef(), 1).* == .empty) return bindNative(vm, func, self);
    return bindMethod(vm, func, self);
}

/// Whether `v` can be called, as `callable` reports.
pub fn isCallable(vm: *Vm, v: Value) Err!bool {
    if (!v.isRef()) return false;
    return switch (vm.heap.kind(v.asRef())) {
        .function, .method, .native, .class => true,
        else => try lookupClass(vm, classOf(vm, v), vm.name(.__call__)) != null,
    };
}

pub fn getAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    try vm.charge(1);
    if (isClass(vm, obj)) return getClassAttr(vm, obj.asRef(), key);
    if (isKind(vm, obj, .super)) return superGetAttr(vm, obj, key);
    const cls = classOf(vm, obj);
    const module = isKind(vm, obj, .module);
    if (!isBuiltinClass(vm, cls)) {
        const ga = try lookupClass(vm, cls, vm.name(.__getattribute__));
        const custom = if (ga) |g| !isKind(vm, g, .native) else false;
        // An AttributeError from `__getattribute__` or a data descriptor falls back to
        // `__getattr__`, as CPython's `slot_tp_getattr_hook`. A ModuleType subclass's hook
        // follows the module's own lookup, which ends in its PEP 562 `__getattr__`.
        if (try lookupClass(vm, cls, vm.name(.__getattr__))) |hook| {
            const attr = if (custom or module) null else try lookupClass(vm, cls, key);
            const descriptor = if (attr) |a| try isDataDescriptor(vm, a) else false;
            if (custom or descriptor or module) {
                return vm.preludeCall("_getattr_hooked", &.{ obj, key, hook });
            }
        } else if (custom) return vm.preludeCall("_getattribute_call", &.{ obj, key, ga.? });
    }
    assert(!isClass(vm, obj));
    if (module) return getModuleAttr(vm, obj, key);
    return lookupAttr(vm, obj, key, true);
}

/// Where `obj.key` lives when attribute access reads it straight from the instance dict: the
/// object's class and the position of the key's entry in that dict. Null when anything else
/// could answer first or instead: a `__getattribute__` or `__getattr__` in Python, a data
/// descriptor of that name, or a key that is not the dict's own interned entry. The answer
/// holds while `vm.attr_epoch` stands, since class dicts and collections advance it.
pub const Plain = struct {
    cls: u32,
    /// The entry in the dict, the shared key of an inline value, or the field of a slot.
    at: u32,
    /// The field of the first inline value, for `where == .values`.
    base: u32 = 0,
    where: Where = .dict,
};

/// Where a plain attribute lives: an instance dict entry, an inline value, or a slot cell.
/// A `property` site records a class's property, whose getter a read calls.
pub const Where = enum(u8) { dict, values, slot, property };

/// The inline value or slot cell that holds `obj.key`, or null to look in the dict.
fn plainCell(vm: *Vm, obj: Value, key: Value, attr: ?Value) ?Plain {
    const off = obj.asRef();
    const cls = vm.heap.header(off).cls;
    assert(vm.heap.kind(off) == .instance);
    if (attr) |a| if (slots.isMember(vm, a)) {
        const at = slots.cellIndex(vm, a.asRef(), cls) orelse return null;
        return .{ .cls = cls, .at = at, .where = .slot };
    };
    const n = inlineCount(vm, off) orelse return null;
    if (!text.isExactStr(vm, key)) return null;
    const at = keyIndex(vm, cls, n, key) orelse return null;
    if (sharedKeys(vm, cls)[at] != key) return null;
    return .{ .cls = cls, .at = at, .base = inlineBase(vm, cls), .where = .values };
}

pub fn plainInstanceAttr(vm: *Vm, obj: Value, key: Value) Err!?Plain {
    if (!obj.isRef() or vm.heap.kind(obj.asRef()) != .instance) return null;
    const cls = classOf(vm, obj);
    if (isBuiltinClass(vm, cls)) return null;
    if (try lookupClass(vm, cls, vm.name(.__getattribute__))) |g| if (!isKind(vm, g, .native)) return null;
    if (try lookupClass(vm, cls, vm.name(.__getattr__)) != null) return null;
    const attr = try lookupClass(vm, cls, key);
    if (attr) |a| if (slots.isMember(vm, a)) return plainCell(vm, obj, key, a);
    if (attr) |a| if (try isDataDescriptor(vm, a)) return null;
    const name = text.slice(vm, key);
    if (std.mem.eql(u8, name, "__dict__") or std.mem.eql(u8, name, "__weakref__")) return null;
    if (inlineCount(vm, obj.asRef()) != null) return plainCell(vm, obj, key, null);
    const d = instanceDict(vm, obj) orelse return null;
    if (vm.heap.kind(d) != .dict) return null;
    const at = try coll.dictIndex(vm, d, key) orelse return null;
    if (coll.entries(vm, d)[at * 3 + 1] != key) return null;
    return .{ .cls = cls, .at = at };
}

/// The property that answers `obj.key` by calling its getter, a Python function, as
/// `getAttr` reaches it through `lookupAttr` and `bind`: an instance of a Python class with
/// no Python `__getattribute__` or `__getattr__`. Null otherwise. The answer depends on the
/// class alone, since a data descriptor wins over the instance dict, and holds while
/// `vm.attr_epoch` stands.
pub fn plainProperty(vm: *Vm, obj: Value, key: Value) Err!?Value {
    if (!obj.isRef() or vm.heap.kind(obj.asRef()) != .instance) return null;
    const cls = classOf(vm, obj);
    if (isBuiltinClass(vm, cls)) return null;
    const ga = try lookupClass(vm, cls, vm.name(.__getattribute__));
    if (ga) |g| if (!isKind(vm, g, .native)) return null;
    if (try lookupClass(vm, cls, vm.name(.__getattr__)) != null) return null;
    const attr = try lookupClass(vm, cls, key) orelse return null;
    if (!isKind(vm, attr, .property)) return null;
    if (!isKind(vm, vm.heap.field(attr.asRef(), 0).*, .function)) return null;
    return attr;
}

/// Where `obj.key = value` lands when attribute assignment writes an existing entry of the
/// instance dict: the object's class and the entry's position. Null when a `__setattr__` in
/// Python or a data descriptor of that name would take the store, or the dict lacks the key.
/// The answer holds while `vm.attr_epoch` stands.
pub fn plainInstanceStore(vm: *Vm, obj: Value, key: Value) Err!?Plain {
    if (!obj.isRef() or vm.heap.kind(obj.asRef()) != .instance) return null;
    const cls = classOf(vm, obj);
    if (isBuiltinClass(vm, cls)) return null;
    if (try lookupClass(vm, cls, vm.name(.__setattr__))) |h| if (!isKind(vm, h, .native)) return null;
    if (try lookupClass(vm, cls, key)) |a| {
        if (slots.isMember(vm, a)) return plainCell(vm, obj, key, a);
        if (isKind(vm, a, .property) or try isDataDescriptor(vm, a)) return null;
    }
    if (std.mem.eql(u8, text.slice(vm, key), "__dict__")) return null;
    if (inlineCount(vm, obj.asRef()) != null) return plainCell(vm, obj, key, null);
    const d = instanceDict(vm, obj) orelse return null;
    if (vm.heap.kind(d) != .dict) return null;
    const at = try coll.dictIndex(vm, d, key) orelse return null;
    if (coll.entries(vm, d)[at * 3 + 1] != key) return null;
    return .{ .cls = cls, .at = at };
}

/// `object.__getattribute__`: data descriptors, the instance dict, then other class
/// attributes. Unlike attribute access, it does not call `__getattr__`.
pub fn genericGetAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    return lookupAttr(vm, obj, key, false);
}

fn lookupAttr(vm: *Vm, obj: Value, key: Value, hooked: bool) Err!Outcome {
    if (isClass(vm, obj)) return getClassAttr(vm, obj.asRef(), key);
    if (isKind(vm, obj, .module)) return getModuleAttr(vm, obj, key);
    const cls = classOf(vm, obj);
    const attr = try lookupClass(vm, cls, key);
    if (attr) |a| if (try isDataDescriptor(vm, a)) {
        if (isKind(vm, a, .property)) return bind(vm, a, obj, cls);
        if (slots.isMember(vm, a)) return .{ .value = try slots.get(vm, a.asRef(), obj) };
        return vm.preludeCall("_descr_get", &.{ a, obj, .ref(cls) });
    };
    if (attr == null and std.mem.eql(u8, text.slice(vm, key), "__dict__")) {
        // The `__dict__` descriptor of every class whose instances carry a dict.
        if (try ensureDict(vm, obj)) |d| return .{ .value = .ref(d) };
    }
    // The `__weakref__` descriptor of a class whose instances accept weak references.
    if (attr == null and std.mem.eql(u8, text.slice(vm, key), "__weakref__")) {
        const l = layout(vm, cls);
        const weak = l & vm_mod.weakrefable != 0;
        if (l & vm_mod.builtin_class == 0 and weak) return .{ .value = .none };
    }
    if (try instanceGet(vm, obj, key)) |v| return .{ .value = v };
    if (attr) |a| return bind(vm, a, obj, cls);
    // A bound method forwards other attributes to its function, as CPython's
    // `method_getattro`, so `obj.method.__code__` reads the function's code.
    if (isKind(vm, obj, .method)) return getAttr(vm, vm.heap.field(obj.asRef(), 0).*, key);
    if (hooked and !isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__getattr__))) |hook| {
            return vm.preludeCall("_getattr_hook", &.{ obj, key, hook });
        }
    }
    return attributeError(vm, obj, key);
}

/// An attribute through `super`: the receiver type's MRO after the start class.
pub fn superGetAttr(vm: *Vm, sup: Value, key: Value) Err!Outcome {
    const f = vm.heap.values(sup.asRef());
    const obj = f[1];
    const obj_type = f[2];
    if (try superFind(vm, sup, key)) |a| {
        if (!a.isRef()) return .{ .value = a };
        // A class receiver binds class methods to itself and leaves functions plain.
        if (obj == obj_type) {
            return switch (vm.heap.kind(a.asRef())) {
                .classmethod => .{ .value = try bindAny(vm, vm.heap.field(a.asRef(), 0).*, obj) },
                .staticmethod => .{ .value = vm.heap.field(a.asRef(), 0).* },
                else => if (try hasGet(vm, a)) vm.preludeCall("_descr_get", &.{ a, .none, obj }) else .{ .value = a },
            };
        }
        return bind(vm, a, obj, obj_type.asRef());
    }
    const cls = classOf(vm, sup);
    if (try lookupClass(vm, cls, key)) |a| return bind(vm, a, sup, cls);
    return vm.raiseFmt(.AttributeError, "'super' object has no attribute '{s}'", .{text.slice(vm, key)});
}

/// The attribute `key` of the first class after the start class in the receiver type's
/// order, or null. A super object without a receiver, and `__class__`, find nothing there.
fn superFind(vm: *Vm, sup: Value, key: Value) Err!?Value {
    const f = vm.heap.values(sup.asRef());
    const start = f[0];
    const obj_type = f[2];
    assert(isKind(vm, sup, .super));
    if (obj_type == .none or std.mem.eql(u8, text.slice(vm, key), "__class__")) return null;
    const order = mro(vm, obj_type.asRef());
    var i: usize = (std.mem.indexOfScalar(Value, order, start) orelse order.len) + 1;
    while (i < mro(vm, obj_type.asRef()).len) : (i += 1) {
        const c = mro(vm, obj_type.asRef())[i].asRef();
        if (try coll.dictGet(vm, vm.heap.field(c, K.dict).asRef(), key)) |a| return a;
    }
    assert(i >= order.len);
    return null;
}

/// The function and receiver for `load_method` on a super object bound to an instance, when
/// the attribute `superFind` finds is a method function. Null sends the lookup through
/// `superGetAttr`, which would bind the same pair.
pub fn superMethod(vm: *Vm, sup: Value, key: Value) Err!?[2]Value {
    const f = vm.heap.values(sup.asRef());
    const obj = f[1];
    if (obj == f[2]) return null;
    const a = try superFind(vm, sup, key) orelse return null;
    if (!isMethodFunction(vm, a)) return null;
    assert(obj != .none);
    return .{ a, obj };
}

fn attributeError(vm: *Vm, obj: Value, key: Value) Err {
    const n = text.slice(vm, key);
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "'{s}' object has no attribute '{s}'", .{ typeName(vm, obj), n }) catch "attribute missing";
    return attributeErrorMsg(vm, obj, key, msg);
}

/// Raise AttributeError with `msg`, naming the attribute and the object for suggestions.
fn attributeErrorMsg(vm: *Vm, obj: Value, key: Value, msg: []const u8) Err {
    assert(msg.len > 0);
    const s = try text.newStr(vm, msg);
    const e = try newException(vm, vm.class(.AttributeError), &.{s});
    try setExcAttr(vm, e, vm.name(.name), key);
    try setExcAttr(vm, e, try text.intern(vm, "obj"), obj);
    return vm.throw(e);
}

/// A class's missing attribute, as CPython's `type_setattro` reports it, with the name and
/// the class for suggestions.
pub fn classAttributeError(vm: *Vm, obj: Value, key: Value) Err {
    assert(isClass(vm, obj));
    assert(key.isRef());
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "type object '{s}' has no attribute '{s}'", .{ className(vm, obj.asRef()), text.slice(vm, key) }) catch "attribute missing";
    return attributeErrorMsg(vm, obj, key, msg);
}

fn getModuleAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    const d = moduleDict(vm, obj.asRef());
    if (try coll.dictGet(vm, d, key)) |v| {
        // A lazy import the module binds imports on its first read from outside (PEP 810).
        if (try vm.isLazyImport(v)) return vm.preludeCall("_lazy_reify_attr", &.{ .ref(d), key, v });
        return .{ .value = v };
    }
    if (std.mem.eql(u8, text.slice(vm, key), "__dict__")) return .{ .value = .ref(d) };
    if (std.mem.eql(u8, text.slice(vm, key), "__class__")) return .{ .value = .ref(classOf(vm, obj)) };
    // A module's annotations come from its `__annotate__` on first read (PEP 649).
    if (key == vm.name(.__annotations__) or std.mem.eql(u8, text.slice(vm, key), "__annotations__")) {
        return vm.preludeCall("_module_annotations", &.{obj});
    }
    // The module type's attributes come next, as CPython's generic lookup finds `__dir__`.
    const cls = classOf(vm, obj);
    if (try lookupClass(vm, cls, key)) |a| return bind(vm, a, obj, cls);
    // A pending lazy submodule answers before the module's `__getattr__` (PEP 810).
    if (vm.lazy_imports) return vm.preludeCall("_lazy_module_getattr", &.{ obj, key });
    if (try coll.dictGet(vm, d, vm.name(.__getattr__))) |hook| return call_mod.prepare(vm, hook, .empty, &.{key}, .none);
    const mname = try coll.dictGet(vm, d, vm.name(.__name__)) orelse Value.none;
    // A module with a spec names the likely cause in its message, as CPython's module getattr.
    // The prelude's own start reads modules before it defines the helper.
    const helper = try vm.staticName("_module_getattr_error");
    if (text.isStr(vm, mname) and try coll.dictGet(vm, d, vm.name(.__spec__)) != null and
        try coll.dictGet(vm, vm.roots.prelude, helper) != null)
    {
        return vm.preludeCall("_module_getattr_error", &.{ obj, key });
    }
    const shown = if (text.isStr(vm, mname)) text.slice(vm, mname) else "?";
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "module '{s}' has no attribute '{s}'", .{ shown, text.slice(vm, key) }) catch "attribute missing";
    return attributeErrorMsg(vm, obj, key, msg);
}

fn getClassAttr(vm: *Vm, cls: u32, key: Value) Err!Outcome {
    const meta = classOf(vm, .ref(cls));
    const meta_attr = try lookupClass(vm, meta, key);
    if (meta_attr) |a| if (try isDataDescriptor(vm, a)) return bind(vm, a, .ref(cls), meta);
    if (try lookupClass(vm, cls, key)) |a| {
        if (!a.isRef()) return .{ .value = a };
        return switch (vm.heap.kind(a.asRef())) {
            .classmethod => .{ .value = try bindAny(vm, vm.heap.field(a.asRef(), 0).*, .ref(cls)) },
            .staticmethod => .{ .value = vm.heap.field(a.asRef(), 0).* },
            .function, .native, .property => .{ .value = a },
            else => if (try hasGet(vm, a)) vm.preludeCall("_descr_get", &.{ a, .none, .ref(cls) }) else .{ .value = a },
        };
    }
    if (meta_attr) |a| return bind(vm, a, .ref(cls), meta);
    if (!isBuiltinClass(vm, meta)) {
        if (try lookupClass(vm, meta, vm.name(.__getattr__))) |hook| {
            return call_mod.prepare(vm, hook, .empty, &.{ .ref(cls), key }, .none);
        }
    }
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "type object '{s}' has no attribute '{s}'", .{ className(vm, cls), text.slice(vm, key) }) catch "attribute missing";
    return attributeErrorMsg(vm, .ref(cls), key, msg);
}

/// The attribute for `load_method`: a function or native method found on the class and not
/// shadowed by the instance, to call with the receiver as its first argument. Null otherwise.
pub fn lookupMethod(vm: *Vm, receiver: Value, key: Value) Err!?Value {
    if (isClass(vm, receiver) or isKind(vm, receiver, .module)) return null;
    // A super object finds attributes along its receiver's order, not its own class.
    if (isKind(vm, receiver, .super)) return null;
    const cls = classOf(vm, receiver);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__getattribute__))) |ga| if (!isKind(vm, ga, .native)) return null;
    }
    const attr = try lookupClass(vm, cls, key) orelse return null;
    const is_method = isMethodFunction(vm, attr) or isMethodNative(vm, attr);
    if (!is_method) return null;
    if (try instanceGet(vm, receiver, key) != null) return null;
    return attr;
}

/// A special method looked up on the type, bound to `obj`, as CPython's `_PyObject_LookupSpecial`.
pub fn lookupSpecial(vm: *Vm, obj: Value, key: Value) Err!?Value {
    const cls = classOf(vm, obj);
    const attr = try lookupClass(vm, cls, key) orelse return null;
    if (!attr.isRef()) return attr;
    return switch (vm.heap.kind(attr.asRef())) {
        .function => if (isMethodFunction(vm, attr)) try bindMethod(vm, attr, obj) else attr,
        .native => if (isMethodNative(vm, attr)) try bindNative(vm, attr, obj) else attr,
        .classmethod => try bindAny(vm, vm.heap.field(attr.asRef(), 0).*, .ref(cls)),
        .staticmethod => vm.heap.field(attr.asRef(), 0).*,
        // Another descriptor binds when the call happens, through the prelude's `__get__` call.
        else => {
            if (!try hasGet(vm, attr)) return attr;
            const target = try newTuple(vm, &.{ attr, obj, .ref(cls) });
            return try bindMethod(vm, try vm.preludeValue("_special_bound"), target);
        },
    };
}

pub fn setAttr(vm: *Vm, obj: Value, key: Value, value: Value) Err!Outcome {
    try vm.charge(1);
    if (isClass(vm, obj)) {
        const cls = obj.asRef();
        if (isImmutableClass(vm, cls)) {
            return vm.typeError("cannot set '{s}' attribute of immutable type '{s}'", .{ text.slice(vm, key), className(vm, cls) });
        }
        const meta = classOf(vm, obj);
        if (!isBuiltinClass(vm, meta)) {
            if (try lookupClass(vm, meta, vm.name(.__setattr__))) |hook| if (!isKind(vm, hook, .native)) {
                return call_mod.prepare(vm, hook, .empty, &.{ obj, key, value }, .none);
            };
        }
        return typeSetAttr(vm, cls, key, value);
    }
    const cls = classOf(vm, obj);
    if (!isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__setattr__))) |hook| if (!isKind(vm, hook, .native)) {
            return call_mod.prepare(vm, hook, .empty, &.{ obj, key, value }, .none);
        };
    }
    return genericSetAttr(vm, obj, key, value);
}

/// `type.__setattr__` on a class that is not builtin, after any metaclass hook.
pub fn typeSetAttr(vm: *Vm, cls: u32, key: Value, value: Value) Err!Outcome {
    assert(!isBuiltinClass(vm, cls));
    assert(text.isStr(vm, key));
    // The class's abstract flag follows `__abstractmethods__`, which the prelude sets.
    if (std.mem.eql(u8, text.slice(vm, key), "__abstractmethods__")) {
        return discard(try vm.preludeCall("_type_abstract_set", &.{ .ref(cls), value }));
    }
    if (try setClassName(vm, cls, key, value)) return .none;
    // A data descriptor of the metaclass takes the store, as `type.__annotate__` does.
    const meta = classOf(vm, .ref(cls));
    if (try lookupClass(vm, meta, key)) |attr| {
        if (isKind(vm, attr, .property)) {
            const fset = vm.heap.field(attr.asRef(), 1).*;
            if (fset != .none) return discard(try call_mod.prepare(vm, fset, .empty, &.{ .ref(cls), value }, .none));
        } else if (!isBuiltinClass(vm, meta) and try isDataDescriptor(vm, attr)) {
            return discard(try vm.preludeCall("_descr_set", &.{ attr, .ref(cls), value }));
        }
    }
    try coll.dictSet(vm, vm.heap.field(cls, K.dict).asRef(), key, value);
    noteSpecial(vm, cls, key);
    return .none;
}

/// Stores a class's `__name__` or `__qualname__` in the class, as CPython's type setters
/// do, and keeps `__module__` in step with the dict. Returns false for other keys.
fn setClassName(vm: *Vm, cls: u32, key: Value, value: Value) Err!bool {
    const k = text.slice(vm, key);
    if (std.mem.eql(u8, k, "__dict__")) {
        return vm.raiseMsg(.AttributeError, "attribute '__dict__' of 'type' objects is not writable");
    }
    if (std.mem.eql(u8, k, "__module__")) {
        vm.heap.field(cls, K.module).* = value;
        return false;
    }
    const field: u32 = if (std.mem.eql(u8, k, "__name__"))
        K.name
    else if (std.mem.eql(u8, k, "__qualname__")) K.qualname else return false;
    if (!text.isStr(vm, value)) {
        return vm.typeError("can only assign string to {s}.{s}, not '{s}'", .{
            className(vm, cls), k, typeName(vm, value),
        });
    }
    if (field == K.name and std.mem.indexOfScalar(u8, text.slice(vm, value), 0) != null) {
        return vm.raiseMsg(.ValueError, "type name must not contain null characters");
    }
    vm.heap.field(cls, field).* = value;
    // A new `__name__` is the whole name, as CPython's setter replaces `tp_name` too.
    if (capi.enabled and field == K.name) {
        const l = vm.heap.field(cls, K.layout);
        l.* = Value.small(l.asSmall() & ~vm_mod.dotted_name).?;
    }
    assert(isClass(vm, .ref(cls)));
    return true;
}

/// `object.__setattr__`: data descriptors first, then the instance dict.
pub fn genericSetAttr(vm: *Vm, obj: Value, key: Value, value: Value) Err!Outcome {
    const cls = classOf(vm, obj);
    if (try lookupClass(vm, cls, key)) |attr| {
        if (isKind(vm, attr, .property)) {
            const fset = vm.heap.field(attr.asRef(), 1).*;
            if (fset == .none) return readOnly(vm, obj, key, attr);
            return discard(try call_mod.prepare(vm, fset, .empty, &.{ obj, value }, .none));
        }
        if (slots.isMember(vm, attr)) {
            try slots.set(vm, attr.asRef(), obj, value);
            return .none;
        }
        if (try isDataDescriptor(vm, attr)) {
            return discard(try vm.preludeCall("_descr_set", &.{ attr, obj, value }));
        }
    }
    if (std.mem.eql(u8, text.slice(vm, key), "__dict__")) {
        if (try setInstanceDict(vm, obj, value)) return .none;
        return noDict(vm, obj, key);
    }
    if (obj.isRef() and inlineCount(vm, obj.asRef()) != null) {
        if (try inlineStore(vm, obj.asRef(), key, value)) return .none;
    }
    const d = try ensureDict(vm, obj) orelse return noDict(vm, obj, key);
    try coll.dictSet(vm, d, key, value);
    return .none;
}

/// The error for setting or deleting an attribute of an object without an instance dict.
fn noDict(vm: *Vm, obj: Value, key: Value) Err {
    const fmt = "'{s}' object has no attribute '{s}' and no __dict__ for setting new attributes";
    assert(!isClass(vm, obj));
    return vm.raiseFmt(.AttributeError, fmt, .{ typeName(vm, obj), text.slice(vm, key) });
}

fn readOnly(vm: *Vm, obj: Value, key: Value, attr: Value) Err {
    _ = attr;
    return vm.raiseFmt(.AttributeError, "property '{s}' of '{s}' object has no setter", .{ text.slice(vm, key), typeName(vm, obj) });
}

/// A setter's frame: its result is dropped, as a statement's.
fn discard(outcome: Outcome) Outcome {
    return switch (outcome) {
        .value => .none,
        else => outcome,
    };
}

pub fn noteSpecialPublic(vm: *Vm, cls: u32, key: Value) void {
    noteSpecial(vm, cls, key);
}

fn noteSpecial(vm: *Vm, cls: u32, key: Value) void {
    const n = text.slice(vm, key);
    if (std.mem.eql(u8, n, "__eq__") or std.mem.eql(u8, n, "__hash__")) {
        const f = vm.heap.field(cls, K.layout);
        f.* = Value.small(f.asSmall() | vm_mod.custom_eq).?;
    }
}

pub fn delAttr(vm: *Vm, obj: Value, key: Value) Err!Outcome {
    try vm.charge(1);
    const cls = classOf(vm, obj);
    if (!isClass(vm, obj) and !isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__delattr__))) |hook| if (!isKind(vm, hook, .native)) {
            return discard(try call_mod.prepare(vm, hook, .empty, &.{ obj, key }, .none));
        };
    }
    // A metaclass's own `__delattr__` deletes a class's attributes, as `EnumType`'s guards
    // its members.
    if (isClass(vm, obj) and !isBuiltinClass(vm, cls)) {
        if (try lookupClass(vm, cls, vm.name(.__delattr__))) |hook| if (!isKind(vm, hook, .native)) {
            return discard(try call_mod.prepare(vm, hook, .empty, &.{ obj, key }, .none));
        };
    }
    // A property on a builtin class, which the prelude installs, deletes through its fdel too.
    if (!isClass(vm, obj)) {
        if (try lookupClass(vm, cls, key)) |attr| if (slots.isMember(vm, attr)) {
            try slots.set(vm, attr.asRef(), obj, .empty);
            return .none;
        };
        if (try lookupClass(vm, cls, key)) |attr| if (isKind(vm, attr, .property)) {
            const fdel = vm.heap.field(attr.asRef(), 2).*;
            if (fdel == .none) return vm.raiseFmt(.AttributeError, "property '{s}' of '{s}' object has no deleter", .{ text.slice(vm, key), typeName(vm, obj) });
            return discard(try call_mod.prepare(vm, fdel, .empty, &.{obj}, .none));
        };
        if (try lookupClass(vm, cls, key)) |attr| if (try isDataDescriptor(vm, attr)) {
            return discard(try vm.preludeCall("_descr_delete", &.{ attr, obj }));
        };
    }
    if (isClass(vm, obj) and isImmutableClass(vm, obj.asRef())) {
        return vm.typeError("cannot delete '{s}' attribute of immutable type '{s}'", .{ text.slice(vm, key), className(vm, obj.asRef()) });
    }
    if (isClass(vm, obj)) {
        const k = text.slice(vm, key);
        if (std.mem.eql(u8, k, "__name__") or std.mem.eql(u8, k, "__qualname__")) {
            const shown = className(vm, obj.asRef());
            return vm.typeError("cannot delete '{s}' attribute of type '{s}'", .{ k, shown });
        }
    }
    if (isClass(vm, obj) and std.mem.eql(u8, text.slice(vm, key), "__abstractmethods__")) {
        return discard(try vm.preludeCall("_type_abstract_del", &.{obj}));
    }
    // Deleting `__dict__` leaves an empty one, as CPython creates on the next read.
    if (!isClass(vm, obj) and std.mem.eql(u8, text.slice(vm, key), "__dict__")) {
        if (try setInstanceDict(vm, obj, try coll.newDict(vm, 0))) return .none;
    }
    const found = try instanceDelete(vm, obj, key) orelse {
        if (isClass(vm, obj)) return classAttributeError(vm, obj, key);
        return noDict(vm, obj, key);
    };
    if (!found and isClass(vm, obj)) return classAttributeError(vm, obj, key);
    if (!found) return attributeError(vm, obj, key);
    return .none;
}

// Functions.

/// `make_function`: the code on top, then the closure, annotations, keyword defaults and
/// defaults the flags name.
pub fn makeFunction(vm: *Vm, frame: u32, flags: u32) Err!Value {
    const n = @popCount(flags) + 1;
    const items = vm.top(n);
    const c = items[n - 1];
    var i: u32 = 0;
    const defaults: Value = if (flags & 1 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const kwdefaults: Value = if (flags & 2 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const annotations: Value = if (flags & 4 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const closure: Value = if (flags & 8 != 0) blk: {
        i += 1;
        break :blk items[i - 1];
    } else .none;
    const f = try vm.heap.allocValues(.function, vm.class(.function), Fn.count, .none);
    const globals = vm.heap.field(frame, F.globals).*;
    const v = vm.heap.values(f);
    v[Fn.code_] = c;
    v[Fn.globals] = globals;
    v[Fn.defaults] = defaults;
    v[Fn.kwdefaults] = kwdefaults;
    v[Fn.closure] = closure;
    v[Fn.name] = vm.heap.field(c.asRef(), vm_mod.C.name).*;
    v[Fn.qualname] = vm.heap.field(c.asRef(), vm_mod.C.qualname).*;
    v[Fn.dict] = .none;
    v[Fn.annotations] = .none;
    v[Fn.annotate] = annotations;
    v[Fn.module] = try coll.dictGet(vm, globals.asRef(), vm.name(.__name__)) orelse .none;
    const consts = tupleItems(vm, vm.heap.field(c.asRef(), vm_mod.C.consts).asRef());
    const has_doc = vm.codeInt(c.asRef(), vm_mod.C.flags) & code_flags.has_docstring != 0;
    v[Fn.doc] = if (has_doc and consts.len > 0) consts[0] else .none;
    return .ref(f);
}

pub fn setupClass(vm: *Vm, cls: Value) Err!Outcome {
    _ = vm;
    _ = cls;
    return .none;
}

/// The C3 linearization of a new class with `bases`.
pub fn computeMro(vm: *Vm, cls: u32, bases: []const Value) Err!Value {
    var seqs: [32][]const Value = undefined;
    var starts: [32]u32 = @splat(0);
    if (bases.len + 1 > seqs.len) return vm.raiseMsg(.TypeError, "too many base classes");
    // A base listed twice is refused before any merge, as CPython's `check_duplicates`.
    for (bases, 0..) |b, i| for (bases[i + 1 ..]) |other| if (b == other) {
        return vm.raiseFmt(.TypeError, "duplicate base class {s}", .{className(vm, b.asRef())});
    };
    for (bases, 0..) |b, i| seqs[i] = mro(vm, b.asRef());
    seqs[bases.len] = bases;
    const nseq = bases.len + 1;
    var out: [128]Value = undefined;
    out[0] = .ref(cls);
    var n: u32 = 1;
    while (true) {
        var candidate: ?Value = null;
        for (0..nseq) |i| {
            if (starts[i] >= seqs[i].len) continue;
            const head = seqs[i][starts[i]];
            var in_tail = false;
            for (0..nseq) |j| {
                const tail = seqs[j][@min(starts[j] + 1, seqs[j].len)..];
                for (tail) |t| if (t == head) {
                    in_tail = true;
                };
            }
            if (!in_tail) {
                candidate = head;
                break;
            }
        }
        const head = candidate orelse {
            var remaining = false;
            for (0..nseq) |i| if (starts[i] < seqs[i].len) {
                remaining = true;
            };
            if (!remaining) break;
            return mroConflict(vm, bases);
        };
        if (n == out.len) return vm.raiseMsg(.TypeError, "class hierarchy too deep");
        out[n] = head;
        n += 1;
        for (0..nseq) |i| {
            if (starts[i] < seqs[i].len and seqs[i][starts[i]] == head) starts[i] += 1;
        }
    }
    return newTuple(vm, out[0..n]);
}

fn mroConflict(vm: *Vm, bases: []const Value) Err {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll("Cannot create a consistent method resolution order (MRO) for bases ") catch {};
    for (bases, 0..) |b, i| {
        if (i > 0) w.writeAll(", ") catch {};
        w.writeAll(className(vm, b.asRef())) catch {};
    }
    return vm.raiseMsg(.TypeError, w.buffered());
}

/// `type.__new__(meta, name, bases, namespace)`: build the class. The prelude runs the
/// `__set_name__` and `__init_subclass__` hooks after it.
pub fn newClass(vm: *Vm, meta: u32, name: Value, bases_in: Value, ns: u32) Err!Value {
    var bases_buf: [32]Value = undefined;
    var bases: []const Value = tupleItems(vm, bases_in.asRef());
    if (bases.len == 0) {
        bases_buf[0] = .ref(vm.class(.object));
        bases = bases_buf[0..1];
    }
    var kind: Kind = .instance;
    var flags: i64 = 0;
    for (bases) |b| {
        if (!isClass(vm, b)) return vm.typeError("bases must be types", .{});
        const bl = layout(vm, b.asRef());
        if (bl & vm_mod.final_class != 0) {
            return vm.typeError("type '{s}' is not an acceptable base type", .{className(vm, b.asRef())});
        }
        const bk = layoutKind(vm, b.asRef());
        if (bk != .instance) {
            if (kind != .instance and kind != bk) return vm.typeError("multiple bases have instance lay-out conflict", .{});
            kind = bk;
        }
        flags |= bl & (vm_mod.custom_eq);
    }
    const cls = try vm.heap.allocValues(.class, meta, K.count, .none);
    const d = try coll.copyDict(vm, ns);
    try defaultModule(vm, d.asRef());
    const qual = try coll.dictGet(vm, d.asRef(), vm.name(.__qualname__)) orelse name;
    _ = try coll.dictDelete(vm, d.asRef(), vm.name(.__qualname__));
    _ = try coll.dictDelete(vm, d.asRef(), vm.name(.__classcell__));
    const bases_tuple = try newTuple(vm, bases);
    if (try coll.dictGet(vm, d.asRef(), vm.name(.__eq__)) != null or try coll.dictGet(vm, d.asRef(), vm.name(.__hash__)) != null) {
        flags |= vm_mod.custom_eq;
    }
    flags |= try slots.classLayout(vm, cls, name, bases, d.asRef(), kind);
    if (try coll.dictGet(vm, d.asRef(), vm.name(.__doc__)) == null) {
        try coll.dictSet(vm, d.asRef(), vm.name(.__doc__), .none);
    }
    const v = vm.heap.values(cls);
    v[K.name] = name;
    v[K.qualname] = qual;
    v[K.bases] = bases_tuple;
    v[K.dict] = d;
    vm.heap.header(d.asRef()).flags |= heap_mod.class_dict;
    vm.attr_epoch +%= 1;
    v[K.layout] = Value.small(@as(i64, @backingInt(kind)) | flags).?;
    v[K.module] = try coll.dictGet(vm, d.asRef(), vm.name(.__module__)) orelse .none;
    v[K.mro] = try computeMro(vm, cls, bases);
    // A class that defines `__eq__` without `__hash__` is unhashable.
    if (try coll.dictGet(vm, d.asRef(), vm.name(.__eq__)) != null and try coll.dictGet(vm, d.asRef(), vm.name(.__hash__)) == null) {
        try coll.dictSet(vm, d.asRef(), vm.name(.__hash__), .none);
    }
    if (try coll.dictGet(vm, ns, vm.name(.__classcell__))) |cell| {
        if (cell.isRef() and vm.heap.kind(cell.asRef()) == .cell) vm.heap.field(cell.asRef(), 0).* = .ref(cls);
    }
    try wrapImplicit(vm, d.asRef());
    for (bases) |b| try addSubclass(vm, b.asRef(), cls);
    return .ref(cls);
}

/// A class namespace without `__module__` takes the `__name__` of the caller's globals, as
/// CPython's `type_new` does.
fn defaultModule(vm: *Vm, d: u32) Err!void {
    if (try coll.dictGet(vm, d, vm.name(.__module__)) != null) return;
    if (vm.roots.frame == 0) return;
    const globals = vm.heap.field(vm.roots.frame, F.globals).*;
    if (!globals.isRef() or vm.heap.kind(globals.asRef()) != .dict) return;
    const mod = try coll.dictGet(vm, globals.asRef(), vm.name(.__name__)) orelse return;
    try coll.dictSet(vm, d, vm.name(.__module__), mod);
    assert(vm.heap.kind(d) == .dict);
}

/// Record `cls` in its base's subclass list. A retry after a collection may record it twice,
/// and `__subclasses__` skips repeats and dead classes.
fn addSubclass(vm: *Vm, base: u32, cls: u32) Err!void {
    const cell = try vm.heap.allocValues(.weakcell, 0, 1, .none);
    vm.heap.field(cell, 0).* = .ref(cls);
    if (vm.heap.field(base, K.subclasses).* == .none) {
        const l = try coll.newList(vm, &.{});
        vm.heap.field(base, K.subclasses).* = l;
    }
    try coll.listAppend(vm, vm.heap.field(base, K.subclasses).asRef(), .ref(cell));
}

/// `type.__subclasses__()`: the live classes that name `cls` as a base, oldest first.
pub fn subclasses(vm: *Vm, cls: u32) Err!Value {
    const out = try coll.newList(vm, &.{});
    const l = vm.heap.field(cls, K.subclasses).*;
    if (l == .none) return out;
    var i: u32 = 0;
    while (i < coll.listLen(vm, l.asRef())) : (i += 1) {
        const sub = vm.heap.field(coll.listItems(vm, l.asRef())[i].asRef(), 0).*;
        if (sub == .none) continue;
        const seen = for (coll.listItems(vm, out.asRef())) |x| {
            if (x == sub) break true;
        } else false;
        if (!seen) try coll.listAppend(vm, out.asRef(), sub);
    }
    return out;
}

// `__new__` is a static method, and `__init_subclass__` and `__class_getitem__` are class
// methods, even when the class body defines them as plain functions.
fn wrapImplicit(vm: *Vm, d: u32) Err!void {
    if (try coll.dictGet(vm, d, vm.name(.__new__))) |f| if (isKind(vm, f, .function)) {
        const s = try vm.heap.allocValues(.staticmethod, vm.class(.staticmethod), 2, .none);
        vm.heap.header(s).flags |= heap_mod.has_dict;
        vm.heap.field(s, 0).* = f;
        try coll.dictSet(vm, d, vm.name(.__new__), .ref(s));
    };
    for ([_]vm_mod.Name{ .__init_subclass__, .__class_getitem__ }) |n| {
        if (try coll.dictGet(vm, d, vm.name(n))) |f| if (isKind(vm, f, .function)) {
            const s = try vm.heap.allocValues(.classmethod, vm.class(.classmethod), 2, .none);
            vm.heap.header(s).flags |= heap_mod.has_dict;
            vm.heap.field(s, 0).* = f;
            try coll.dictSet(vm, d, vm.name(n), .ref(s));
        };
    }
}

/// A new instance of `cls` with an empty dict, as `object.__new__` creates it.
pub fn newInstance(vm: *Vm, cls: u32) Err!Value {
    const kind = layoutKind(vm, cls);
    if (kind != .instance) return vm.typeError("object.__new__({s}) is not safe, use {s}.__new__()", .{ className(vm, cls), className(vm, cls) });
    // Slot cells follow the dict cell, which stays empty for a class without instance dicts.
    // A class with instance dicts reserves inline values after them, and the dict cell
    // counts the attributes kept there.
    const dict = layout(vm, cls) & vm_mod.instance_dict != 0;
    const cap: u32 = if (dict) try inlineCap(vm, cls) else 0;
    const o = try vm.heap.allocValues(.instance, cls, inlineBase(vm, cls) + cap, .empty);
    if (dict) vm.heap.field(o, 0).* = Value.small(0).?;
    assert(vm.heap.kind(o) == .instance);
    return .ref(o);
}

// Exceptions.

pub fn newException(vm: *Vm, cls: u32, args: []const Value) Err!Value {
    const t = try newTuple(vm, args);
    const e = try vm.heap.allocValues(.exception, cls, EX.count, .none);
    const v = vm.heap.values(e);
    v[EX.args] = t;
    v[EX.suppress] = .false;
    return .ref(e);
}

/// Sets an exception's slot attribute in `EX.attrs`, or an attribute of another object in
/// its `__dict__`.
pub fn setExcAttr(vm: *Vm, e: Value, key: Value, value: Value) Err!void {
    if (isKind(vm, e, .exception)) {
        const d = try excAttrs(vm, e.asRef());
        assert(vm.heap.kind(d) == .dict);
        return coll.dictSet(vm, d, key, value);
    }
    const d = try ensureDict(vm, e) orelse return;
    try coll.dictSet(vm, d, key, value);
}

pub fn getExcAttr(vm: *Vm, e: Value, key: Value) Err!?Value {
    if (isKind(vm, e, .exception)) {
        const d = vm.heap.field(e.asRef(), EX.attrs).*;
        if (d == .none) return null;
        return coll.dictGet(vm, d.asRef(), key);
    }
    return instanceGet(vm, e, key);
}

/// The dict of the exception's slot attributes, made on first use.
pub fn excAttrs(vm: *Vm, e: u32) Err!u32 {
    assert(vm.heap.kind(e) == .exception);
    if (vm.heap.field(e, EX.attrs).* == .none) {
        const d = try coll.newDict(vm, 0);
        vm.heap.field(e, EX.attrs).* = d;
    }
    const d = vm.heap.field(e, EX.attrs).*;
    assert(d.isRef());
    return d.asRef();
}

pub fn isException(vm: *const Vm, v: Value) bool {
    return isKind(vm, v, .exception);
}

/// The instance `raise` raises for `v`, or `.empty` when a class needs its Python constructor.
pub fn makeException(vm: *Vm, v: Value) Err!Value {
    if (isException(vm, v)) return v;
    if (isClass(vm, v) and isSubclass(vm, v.asRef(), vm.class(.BaseException))) {
        const init = try lookupClass(vm, v.asRef(), vm.name(.__init__));
        const new = try lookupClass(vm, v.asRef(), vm.name(.__new__));
        const plain_init = init == null or isKind(vm, init.?, .native);
        const plain_new = new == null or isKind(vm, new.?, .native) or
            (isKind(vm, new.?, .staticmethod) and isKind(vm, vm.heap.field(new.?.asRef(), 0).*, .native));
        if (plain_init and plain_new and layoutKind(vm, v.asRef()) == .exception) return newException(vm, v.asRef(), &.{});
        return .empty;
    }
    return vm.raiseMsg(.TypeError, "exceptions must derive from BaseException");
}

pub fn setCause(vm: *Vm, e: Value, cause: Value) Err!void {
    if (cause == .none) {
        vm.heap.field(e.asRef(), EX.cause).* = .none;
        vm.heap.field(e.asRef(), EX.suppress).* = .true;
        return;
    }
    const c = try makeException(vm, cause);
    if (c == .empty) return vm.raiseMsg(.TypeError, "exception causes must derive from BaseException");
    vm.heap.field(e.asRef(), EX.cause).* = c;
    vm.heap.field(e.asRef(), EX.suppress).* = .true;
}

/// Set `__context__` to the handled exception, breaking any cycle it would form.
pub fn setContext(vm: *Vm, e: Value, handled: Value) void {
    if (!isException(vm, e) or handled == .none or handled == e) return;
    if (!isException(vm, handled)) return;
    // Walk the handled exception's context chain and cut a link back to `e`.
    var o = handled;
    var steps: u32 = 0;
    while (steps < 1000) : (steps += 1) {
        const ctx = vm.heap.field(o.asRef(), EX.context).*;
        if (ctx == .none or !isException(vm, ctx)) break;
        if (ctx == e) {
            vm.heap.field(o.asRef(), EX.context).* = .none;
            break;
        }
        o = ctx;
    }
    vm.heap.field(e.asRef(), EX.context).* = handled;
}

/// Prepend a traceback entry for `frame`, as an exception passes through it.
pub fn addTraceback(vm: *Vm, e: Value, frame: u32) Err!void {
    if (!isException(vm, e)) return;
    // The prelude and the C API bridge's helpers stand for CPython's C code, whose calls
    // leave no traceback entry.
    const file = vm.heap.field(vm.codeOf(frame), vm_mod.C.filename).*;
    if (file.isRef() and vm.heap.kind(file.asRef()) == .str) {
        const name = vm.heap.text(file.asRef());
        if (std.mem.eql(u8, name, "<prelude>")) return;
        if (capi.enabled and std.mem.eql(u8, name, "<capi>")) return;
    }
    const entry = try vm.heap.allocValues(.tuple, vm.class(.traceback), 3, .none);
    vm.heap.header(frame).flags |= heap_mod.escaped;
    const v = vm.heap.values(entry);
    v[TB.frame] = .ref(frame);
    v[TB.line] = Value.small(vm.lineOf(frame)).?;
    v[TB.next] = vm.heap.field(e.asRef(), EX.traceback).*;
    vm.heap.field(e.asRef(), EX.traceback).* = .ref(entry);
}

/// `check_exc_match`: test the exception below the top against the class or tuple on top.
pub fn excMatchKeep(vm: *Vm, e: Value, spec: Value) Err!Outcome {
    if (isClass(vm, spec)) {
        if (!isSubclass(vm, spec.asRef(), vm.class(.BaseException))) {
            return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
        }
        return .{ .value = .boolean(isInstance(vm, e, spec.asRef())) };
    }
    if (isKind(vm, spec, .tuple)) {
        for (tupleItems(vm, spec.asRef())) |item| {
            if (!isClass(vm, item) or !isSubclass(vm, item.asRef(), vm.class(.BaseException))) {
                return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
            }
        }
        for (tupleItems(vm, spec.asRef())) |item| {
            if (isInstance(vm, e, item.asRef())) return .{ .value = .true };
        }
        return .{ .value = .false };
    }
    return vm.raiseMsg(.TypeError, "catching classes that do not inherit from BaseException is not allowed");
}

pub fn stopValue(vm: *Vm, e: Value) Value {
    const args = tupleItems(vm, vm.heap.field(e.asRef(), EX.args).asRef());
    if (getExcAttr(vm, e, vm.name(.value)) catch null) |v| return v;
    return if (args.len > 0) args[0] else .none;
}

pub fn exitCode(vm: *Vm, e: Value) Value {
    const args = tupleItems(vm, vm.heap.field(e.asRef(), EX.args).asRef());
    if (args.len == 0) return .none;
    if (args.len == 1) return args[0];
    return vm.heap.field(e.asRef(), EX.args).*;
}

// Protocol tests for `match`.

pub fn isMapping(vm: *Vm, v: Value) bool {
    const cls = classOf(vm, v);
    if (isSubclass(vm, cls, vm.class(.dict))) return true;
    const abc = coll.dictGet(vm, vm.roots.prelude, text.intern(vm, "_Mapping") catch return false) catch return false;
    if (abc) |m| if (isClass(vm, m)) return isSubclass(vm, cls, m.asRef());
    return false;
}

pub fn isSequence(vm: *Vm, v: Value) bool {
    const cls = classOf(vm, v);
    for ([_]Cls{ .str, .bytes, .bytearray }) |c| if (isSubclass(vm, cls, vm.class(c))) return false;
    for ([_]Cls{ .list, .tuple, .range, .memoryview }) |c| if (isSubclass(vm, cls, vm.class(c))) return true;
    const abc = coll.dictGet(vm, vm.roots.prelude, text.intern(vm, "_Sequence") catch return false) catch return false;
    if (abc) |m| if (isClass(vm, m)) return isSubclass(vm, cls, m.asRef());
    return false;
}

comptime {
    _ = natives;
}
