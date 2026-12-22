//! Slots: the member descriptors that a class's `__slots__` defines, and the storage of
//! their values. An instance of the plain object layout keeps each slot in a value cell after
//! its dict cell. Other layouts keep slot values in a dict that `__dict__` leaves out: an
//! exception's attribute dict, or the dict cell of a class without instance dicts.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const nat_ucd = @import("nat_ucd.zig");
const natives = @import("natives.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const EX = object.EX;

/// Member descriptor fields. Field 0 is the dict cell of the instance layout, always empty.
const M = struct {
    const name = 1;
    const objclass = 2;
    /// The value cell of the slot in an instance, or 0 for a slot kept in a dict.
    const index = 3;
    const doc = 4;
    const count = 5;
};

/// The most slots one class statement may declare.
const max_slots = 256;

fn m(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = .member_descriptor }, .name = name, .func = f };
}

fn prop(comptime name: []const u8, comptime f: natives.Fn) Entry {
    const owner: natives.Owner = .{ .class = .member_descriptor };
    return .{ .owner = owner, .name = name, .func = f, .kind = .property };
}

/// The natives of `member_descriptor`.
pub const entries = [_]Entry{
    .{
        .owner = .{ .class = .member_descriptor },
        .name = "__new__",
        .func = memberNew,
        .kind = .static,
    },
    m("__get__", memberGet),
    m("__set__", memberSet),
    m("__delete__", memberDelete),
    m("__repr__", memberRepr),
    prop("__name__", memberName),
    prop("__qualname__", memberQualname),
    prop("__objclass__", memberObjclass),
    prop("__doc__", memberDoc),
    .{ .owner = .native, .name = "weakrefable", .func = weakrefable, .kind = .function },
    .{ .owner = .native, .name = "tp_name", .func = tpName, .kind = .function },
};

/// `tp_name(cls)`: the name messages print for `cls`, which is a C type's dotted name and
/// otherwise its `__name__`.
fn tpName(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls)) return vm.typeError("tp_name() needs a class", .{});
    return vm.heap.field(cls.asRef(), vm_mod.K.name).*;
}

/// `weakrefable(cls)`: whether instances of `cls` accept weak references. A class whose
/// `__slots__` leaves out `__weakref__` refuses them, and so does `object`.
fn weakrefable(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls)) return vm.typeError("weakrefable() needs a class", .{});
    if (cls.asRef() == vm.class(.object)) return .false;
    const l = object.layout(vm, cls.asRef());
    return .boolean(l & vm_mod.builtin_class != 0 or l & vm_mod.weakrefable != 0);
}

/// Whether `v` is a member descriptor.
pub fn isMember(vm: *const Vm, v: Value) bool {
    if (!v.isRef()) return false;
    if (vm.heap.kind(v.asRef()) != .instance) return false;
    return vm.heap.header(v.asRef()).cls == vm.class(.member_descriptor);
}

/// The number of slot cells an instance of `cls` keeps after its dict cell.
pub fn slotCount(vm: *const Vm, cls: u32) u32 {
    const l: u64 = @bitCast(object.layout(vm, cls));
    const n: u32 = @intCast((l >> vm_mod.slot_shift) & 0xffff);
    assert(n <= 0xffff);
    return n;
}

/// Whether instances of `a` and `b` share a layout: the same slot cells under the same names,
/// and both or neither with instance dicts, as `__class__` assignment requires.
pub fn sameLayout(vm: *Vm, a: u32, b: u32) Err!bool {
    const la = object.layout(vm, a);
    const lb = object.layout(vm, b);
    if ((la ^ lb) & vm_mod.instance_dict != 0) return false;
    if (slotCount(vm, a) != slotCount(vm, b)) return false;
    // Equal counts make a match of every member of `a` a one-to-one map onto those of `b`.
    for (object.mro(vm, a)) |c| {
        var it = coll.DictIter.init(vm, vm.heap.field(c.asRef(), vm_mod.K.dict).asRef());
        while (it.next(vm)) |entry| {
            if (!isMember(vm, entry.value)) continue;
            const index = vm.heap.field(entry.value.asRef(), M.index).*;
            if (index == Value.small(0).?) continue;
            const other = try object.lookupClass(vm, b, entry.key) orelse return false;
            if (!isMember(vm, other)) return false;
            if (vm.heap.field(other.asRef(), M.index).* != index) return false;
        }
    }
    return true;
}

fn memberName(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    return vm.heap.field(d, M.name).*;
}

fn memberObjclass(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    return vm.heap.field(d, M.objclass).*;
}

fn memberDoc(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    return vm.heap.field(d, M.doc).*;
}

fn memberQualname(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    const cls = vm.heap.field(d, M.objclass).asRef();
    const qual = text.slice(vm, vm.heap.field(cls, vm_mod.K.qualname).*);
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("{s}.{s}", .{ qual, text.slice(vm, vm.heap.field(d, M.name).*) });
    return b.toStr();
}

fn memberRepr(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    const cls = vm.heap.field(d, M.objclass).asRef();
    var b = text.Buf.init(vm);
    defer b.deinit();
    const name = text.slice(vm, vm.heap.field(d, M.name).*);
    try b.print("<member '{s}' of '{s}' objects>", .{ name, object.className(vm, cls) });
    return b.toStr();
}

fn memberNew(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return vm.typeError("cannot create 'member_descriptor' instances", .{});
}

/// `member.__get__(obj, type=None)`: the slot's value, or the descriptor for a class.
fn memberGet(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    if (a.count() < 2) {
        return vm.typeError("__get__ expected at least 1 argument, got {d}", .{a.count() - 1});
    }
    const obj = a.at(1);
    if (obj == .none) {
        const owner = if (a.count() > 2) a.at(2) else Value.none;
        if (owner == .none) return vm.typeError("__get__(None, None) is invalid", .{});
        return .ref(d);
    }
    return get(vm, d, obj);
}

fn memberSet(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    if (a.count() != 3) {
        return vm.typeError("expected 2 arguments, got {d}", .{a.count() -| 1});
    }
    try set(vm, d, a.at(1), a.at(2));
    return .none;
}

fn memberDelete(vm: *Vm, a: Args) Err!Value {
    const d = try receiver(vm, a);
    if (a.count() != 2) {
        return vm.typeError("expected 1 argument, got {d}", .{a.count() -| 1});
    }
    try set(vm, d, a.at(1), .empty);
    return .none;
}

/// The member descriptor a native receives as its first argument.
fn receiver(vm: *Vm, a: Args) Err!u32 {
    if (a.count() == 0) return vm.typeError("descriptor needs an argument", .{});
    const self = a.at(0);
    if (!isMember(vm, self)) {
        const shown = object.typeName(vm, self);
        return vm.typeError(
            "descriptor for 'member_descriptor' objects doesn't apply to a '{s}' object",
            .{shown},
        );
    }
    assert(isMember(vm, self));
    return self.asRef();
}

/// Rejects an object that is not an instance of the class that defines the member.
fn check(vm: *Vm, d: u32, obj: Value) Err!void {
    const cls = vm.heap.field(d, M.objclass).asRef();
    if (object.isInstance(vm, obj, cls) and obj.isRef()) return;
    const name = text.slice(vm, vm.heap.field(d, M.name).*);
    return vm.typeError("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{
        name, object.className(vm, cls), object.typeName(vm, obj),
    });
}

/// The value cell that member `d` reads and writes in instances of `cls`, or null when the
/// member keeps its value in a dict or does not apply to `cls`. Attribute caches keyed by
/// `cls` read the cell without the member's checks.
pub fn cellIndex(vm: *const Vm, d: u32, cls: u32) ?u32 {
    assert(isMember(vm, .ref(d)));
    const owner = vm.heap.field(d, M.objclass).*;
    if (!owner.isRef() or !object.isSubclass(vm, cls, owner.asRef())) return null;
    const index: u32 = @intCast(vm.heap.field(d, M.index).asSmall());
    if (index == 0 or index > slotCount(vm, cls)) return null;
    assert(index < object.inlineBase(vm, cls));
    return index;
}

/// The dict that holds the slot values of an object of a layout without slot cells. Creates
/// it when `create` is set, and returns null when it does not exist yet.
fn hiddenDict(vm: *Vm, obj: u32, create: bool) Err!?u32 {
    const hd = vm.heap.header(obj);
    if (hd.kind == .exception) {
        if (create) return try object.excAttrs(vm, obj);
        const v = vm.heap.field(obj, EX.attrs).*;
        return if (v.isRef()) v.asRef() else null;
    }
    if (hd.flags & heap_mod.has_dict == 0) return null;
    const all = vm.heap.values(obj);
    const v = all[all.len - 1];
    if (v.isRef()) return v.asRef();
    if (!create) return null;
    const fresh = try coll.newDict(vm, 0);
    const again = vm.heap.values(obj);
    again[again.len - 1] = fresh;
    assert(fresh.isRef());
    return fresh.asRef();
}

/// The value of the member's slot in `obj`, or empty when it is unset.
fn load(vm: *Vm, d: u32, obj: u32) Err!Value {
    const index: u32 = @intCast(vm.heap.field(d, M.index).asSmall());
    if (index > 0) {
        const all = vm.heap.values(obj);
        assert(vm.heap.kind(obj) == .instance);
        if (index >= all.len) return .empty;
        return all[index];
    }
    const dict = try hiddenDict(vm, obj, false) orelse return .empty;
    return try coll.dictGet(vm, dict, vm.heap.field(d, M.name).*) orelse .empty;
}

/// The member's value in `obj`, as `obj.name` reads it.
pub fn get(vm: *Vm, d: u32, obj: Value) Err!Value {
    assert(isMember(vm, .ref(d)));
    try check(vm, d, obj);
    const v = try load(vm, d, obj.asRef());
    if (v != .empty) return v;
    const name = text.slice(vm, vm.heap.field(d, M.name).*);
    // CPython names the type in full, its module first unless that is `builtins` or
    // `__main__`, as its `%T` format does.
    const cls = object.classOf(vm, obj);
    const K = vm_mod.K;
    const qual = vm.heap.field(cls, K.qualname).*;
    const shown = if (text.isStr(vm, qual)) text.slice(vm, qual) else object.className(vm, cls);
    const module = try coll.dictGet(vm, vm.heap.field(cls, K.dict).asRef(), vm.name(.__module__)) orelse Value.none;
    if (text.isStr(vm, module)) {
        const mod_name = text.slice(vm, module);
        if (!std.mem.eql(u8, mod_name, "builtins") and !std.mem.eql(u8, mod_name, "__main__")) {
            return vm.raiseFmt(.AttributeError, "'{s}.{s}' object has no attribute '{s}'", .{ mod_name, shown, name });
        }
    }
    return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '{s}'", .{ shown, name });
}

/// Stores `value` in the member's slot of `obj`, or clears the slot when `value` is empty.
pub fn set(vm: *Vm, d: u32, obj: Value, value: Value) Err!void {
    assert(isMember(vm, .ref(d)));
    try check(vm, d, obj);
    const off = obj.asRef();
    const name = vm.heap.field(d, M.name).*;
    if (value == .empty and try load(vm, d, off) == .empty) {
        return vm.raiseMsg(.AttributeError, text.slice(vm, name));
    }
    const index: u32 = @intCast(vm.heap.field(d, M.index).asSmall());
    if (index > 0) {
        const all = vm.heap.values(off);
        if (index >= all.len) return vm.typeError("slot layout mismatch", .{});
        all[index] = value;
        return;
    }
    const dict = try hiddenDict(vm, off, true) orelse {
        return vm.typeError("slot layout mismatch", .{});
    };
    if (value == .empty) {
        _ = try coll.dictDelete(vm, dict, name);
    } else try coll.dictSet(vm, dict, name, value);
}

/// What a class inherits from its bases: instance dicts, weak references and slot cells.
const Inherited = struct {
    dict: bool = false,
    weak: bool = false,
    /// The slot cells of the base that declares the most, `solid`.
    count: u32 = 0,
    solid: u32 = 0,
};

fn inherit(vm: *Vm, bases: []const Value) Err!Inherited {
    var out: Inherited = .{};
    for (bases) |b| {
        const cls = b.asRef();
        const l = object.layout(vm, cls);
        out.dict = out.dict or l & vm_mod.instance_dict != 0;
        out.weak = out.weak or l & vm_mod.weakrefable != 0;
        const n = slotCount(vm, cls);
        if (n == 0) continue;
        const solid = solidBase(vm, cls);
        // Two bases conflict unless the solid base of one derives from that of the other.
        if (out.count == 0 or object.isSubclass(vm, solid, out.solid)) {
            out.count = n;
            out.solid = solid;
        } else if (!object.isSubclass(vm, out.solid, solid)) {
            return vm.typeError("multiple bases have instance lay-out conflict", .{});
        }
    }
    assert(out.count == 0 or out.solid != 0);
    return out;
}

/// The nearest ancestor of `cls` that added its last slot cells, as CPython's `solid_base`:
/// classes with empty `__slots__` below it share its layout.
fn solidBase(vm: *Vm, cls: u32) u32 {
    const n = slotCount(vm, cls);
    var solid = cls;
    for (object.mro(vm, cls)) |c| {
        if (slotCount(vm, c.asRef()) == n and object.isSubclass(vm, solid, c.asRef())) {
            solid = c.asRef();
        }
    }
    assert(slotCount(vm, solid) == n);
    return solid;
}

fn flagsOf(dict: bool, weak: bool, count: u32) i64 {
    var flags: i64 = @as(i64, count) << vm_mod.slot_shift;
    if (dict) flags |= vm_mod.instance_dict;
    if (weak) flags |= vm_mod.weakrefable;
    assert(flags >= 0);
    return flags;
}

/// Whether `type.__new__` must first turn the namespace's `__slots__` into a tuple, as for
/// a generator or a set.
pub fn needsTuple(vm: *Vm, ns: u32) Err!bool {
    const spec = try coll.dictGet(vm, ns, vm.name(.__slots__)) orelse return false;
    if (text.isStr(vm, spec) or !spec.isRef()) return !text.isStr(vm, spec);
    return switch (vm.heap.kind(spec.asRef())) {
        .tuple, .list, .dict => false,
        else => true,
    };
}

/// The layout flags of a new class `cls` named `name`: instance dicts, weak references and
/// slot cells. Installs a member descriptor in `d` for each name in its `__slots__`.
pub fn classLayout(
    vm: *Vm,
    cls: u32,
    name: Value,
    bases: []const Value,
    d: u32,
    kind: heap_mod.Kind,
) Err!i64 {
    const info = try inherit(vm, bases);
    if (info.count > 0 and kind != .instance) {
        return vm.typeError("multiple bases have instance lay-out conflict", .{});
    }
    const spec = try coll.dictGet(vm, d, vm.name(.__slots__)) orelse {
        // A base that already holds a dict or weak references keeps its descriptor, as
        // exceptions and modules do, and a var-sized base takes no weak references.
        const no_dict = kind == .exception or kind == .module or kind == .class;
        const no_weak = kind == .module or kind == .class or try varSized(vm, bases);
        try addDescriptors(vm, d, !info.dict and !no_dict, !info.weak and !no_weak);
        return flagsOf(true, true, info.count);
    };
    var buf: [max_slots]Value = undefined;
    const names = try collect(vm, spec, &buf);
    var add_dict = false;
    var add_weak = false;
    var real: u32 = 0;
    for (names) |n| {
        if (!text.isStr(vm, n)) {
            const shown = object.typeName(vm, n);
            return vm.typeError("__slots__ items must be strings, not '{s}'", .{shown});
        }
        const s = text.slice(vm, n);
        if (!nat_ucd.isIdentifier(s)) return vm.typeError("__slots__ must be identifiers", .{});
        if (std.mem.eql(u8, s, "__dict__")) {
            if (info.dict or add_dict) {
                return vm.typeError("__dict__ slot disallowed: we already got one", .{});
            }
            add_dict = true;
        } else if (std.mem.eql(u8, s, "__weakref__")) {
            if (info.weak or add_weak) {
                return vm.typeError("__weakref__ slot disallowed: we already got one", .{});
            }
            add_weak = true;
        } else real += 1;
    }
    if (real > 0) try checkVarSized(vm, bases);
    const first: u32 = if (kind == .instance) 1 + info.count else 0;
    const added = try install(vm, .{
        .cls = cls,
        .d = d,
        .name = name,
        .names = names,
        .first = first,
    });
    const count = info.count + if (kind == .instance) added else 0;
    try addDescriptors(vm, d, add_dict, add_weak);
    return flagsOf(info.dict or add_dict, info.weak or add_weak, count);
}

/// Puts the shared `__dict__` and `__weakref__` descriptors in a new class's dict, as
/// `type.__new__` does for a class that adds an instance dict or weak references. Classes
/// that the prelude builds before it defines the descriptors go without them.
fn addDescriptors(vm: *Vm, d: u32, dict: bool, weak: bool) Err!void {
    const pairs = [_]struct { add: bool, key: []const u8, name: []const u8 }{
        .{ .add = dict, .key = "_dict_descr", .name = "__dict__" },
        .{ .add = weak, .key = "_weakref_descr", .name = "__weakref__" },
    };
    for (pairs) |pair| {
        if (!pair.add) continue;
        const found = try coll.dictGet(vm, vm.roots.prelude, try text.intern(vm, pair.key));
        const descr = found orelse continue;
        assert(descr.isRef());
        // A namespace's own `__dict__` or `__weakref__` stays, as `type_add_getset` keeps it.
        const name = try text.intern(vm, pair.name);
        if (try coll.dictGet(vm, d, name) != null) continue;
        try coll.dictSet(vm, d, name, descr);
    }
}

/// Whether a base's instances vary in size, as an int, tuple or bytes subclass's do.
fn varSized(vm: *Vm, bases: []const Value) Err!bool {
    for (bases) |b| {
        const cls = b.asRef();
        if (object.isSubclass(vm, cls, vm.class(.int))) return true;
        if (object.isSubclass(vm, cls, vm.class(.tuple))) return true;
        if (object.isSubclass(vm, cls, vm.class(.bytes))) return true;
    }
    assert(bases.len > 0);
    return false;
}

/// Rejects named slots on a subclass of a type whose instances vary in size.
fn checkVarSized(vm: *Vm, bases: []const Value) Err!void {
    for (bases) |b| {
        const cls = b.asRef();
        const varsized = object.isSubclass(vm, cls, vm.class(.int)) or
            object.isSubclass(vm, cls, vm.class(.bytes));
        if (!varsized) continue;
        const shown = object.className(vm, cls);
        return vm.typeError("arbitrary __slots__ not supported for subtype of '{s}'", .{shown});
    }
}

/// The names of a `__slots__` value, copied into `buf`.
fn collect(vm: *Vm, spec: Value, buf: *[max_slots]Value) Err![]const Value {
    if (text.isStr(vm, spec)) {
        buf[0] = spec;
        return buf[0..1];
    }
    if (!spec.isRef()) return vm.typeError("'{s}' object is not iterable", .{
        object.typeName(vm, spec),
    });
    var n: u32 = 0;
    switch (vm.heap.kind(spec.asRef())) {
        .tuple, .list => {
            const items = (try coll.fastItems(vm, spec)).?;
            if (items.len > max_slots) return vm.typeError("too many __slots__", .{});
            @memcpy(buf[0..items.len], items);
            n = @intCast(items.len);
        },
        .dict => {
            var it = coll.DictIter.init(vm, spec.asRef());
            while (it.next(vm)) |entry| {
                if (n == max_slots) return vm.typeError("too many __slots__", .{});
                buf[n] = entry.key;
                n += 1;
            }
        },
        else => return vm.typeError("'{s}' object is not iterable", .{object.typeName(vm, spec)}),
    }
    assert(n <= max_slots);
    return buf[0..n];
}

/// `__x` in class `C` becomes `_C__x`, as the compiler mangles private names.
fn mangle(vm: *Vm, class_name: Value, n: Value) Err!Value {
    const s = text.slice(vm, n);
    const private = std.mem.startsWith(u8, s, "__") and !std.mem.endsWith(u8, s, "__") and
        std.mem.indexOfScalar(u8, s, '.') == null;
    const stripped = std.mem.trimStart(u8, text.slice(vm, class_name), "_");
    if (!private or stripped.len == 0) return text.internValue(vm, n);
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("_{s}{s}", .{ stripped, s });
    const out = try b.toStr();
    assert(text.isStr(vm, out));
    return text.internValue(vm, out);
}

const Install = struct {
    cls: u32,
    /// The new class's dict.
    d: u32,
    /// The value cell of the first new slot, or 0 when slot values live in a dict.
    first: u32,
    name: Value,
    names: []const Value,
};

/// Adds a member descriptor for each slot name, in sorted order as CPython assigns slot
/// cells, and returns how many it added.
fn install(vm: *Vm, options: Install) Err!u32 {
    var mangled: [max_slots]Value = undefined;
    var n: u32 = 0;
    for (options.names) |raw| {
        const s = text.slice(vm, raw);
        if (std.mem.eql(u8, s, "__dict__") or std.mem.eql(u8, s, "__weakref__")) continue;
        const key = try mangle(vm, options.name, raw);
        // Insertion sort keeps the names ordered, which `max_slots` bounds.
        var at = n;
        while (at > 0) : (at -= 1) {
            const prev = text.slice(vm, mangled[at - 1]);
            if (std.mem.order(u8, prev, text.slice(vm, key)) != .gt) break;
            mangled[at] = mangled[at - 1];
        }
        mangled[at] = key;
        n += 1;
    }
    const d = options.d;
    for (mangled[0..n]) |key| if (try coll.dictGet(vm, d, key) != null) {
        const shown = text.slice(vm, key);
        const fmt = "'{s}' in __slots__ conflicts with class variable";
        return vm.raiseFmt(.ValueError, fmt, .{shown});
    };
    const base = options.first;
    for (mangled[0..n], 0..) |key, i| {
        const cls = vm.class(.member_descriptor);
        const member = try vm.heap.allocValues(.instance, cls, M.count, .none);
        const f = vm.heap.values(member);
        f[0] = .empty;
        f[M.name] = key;
        f[M.objclass] = .ref(options.cls);
        f[M.index] = Value.small(if (base == 0) 0 else base + @as(u32, @intCast(i))).?;
        // CPython 3.15 reports no doc for a member, even from a `__slots__` dict.
        f[M.doc] = .none;
        try coll.dictSet(vm, d, key, .ref(member));
    }
    return n;
}
