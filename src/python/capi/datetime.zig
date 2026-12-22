//! The guest's date, datetime, time and timedelta classes as CPython's C structs. Their type
//! mirrors take CPython's sizes, so Cython's import checks pass and C subclasses lay out
//! their fields after CPython's. A mirror of an instance holds the packed fields that the
//! `PyDateTime_GET_*` macros read, copied from the instance's slots, since the values never
//! change. A C subclass builds its instance through the guest class's `__new__`, and that
//! instance becomes the twin of the C struct (`zembed_datetime_new`).
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const object = @import("../object.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const slots = @import("../slots.zig");
const abi = @import("abi.zig");
const api = @import("api.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const types = @import("types.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;
const K = vm_mod.K;

/// The classes in the order of `zembed_datetime_size`'s kinds.
const class_names = [4][]const u8{ "date", "datetime", "time", "timedelta" };

/// The slots of each kind, in the order `zembed_datetime_pack` reads them. A tzinfo slot
/// comes last.
const fields = [4][]const []const u8{
    &.{ "_year", "_month", "_day" },
    &.{ "_year", "_month", "_day", "_hour", "_minute", "_second", "_microsecond", "_fold", "_tzinfo" },
    &.{ "_hour", "_minute", "_second", "_microsecond", "_fold", "_tzinfo" },
    &.{ "_days", "_seconds", "_microseconds" },
};

const max_fields = 9;

/// The type mirrors of the four classes, once they exist, and the value cell of each slot.
pub const Classes = struct {
    types: [4]?*abi.Type = @splat(null),
    cells: [4][max_fields]u32 = @splat(@splat(0)),
};

/// The values of one instance, as `zembed_datetime_pack` takes them.
const Fields = struct {
    values: [max_fields]i64 = @splat(0),
    tz: Value = .none,
};

extern fn zembed_datetime_size(kind: c_int) abi.Ssize;
extern fn zembed_datetime_pack(o: *Object, kind: c_int, values: *const [max_fields]i64, tz: ?*Object) void;
extern fn zembed_datetime_tzinfo(o: *Object, kind: c_int) ?*Object;
extern fn PyType_GenericAlloc(*abi.Type, abi.Ssize) callconv(.c) ?*Object;

/// Give the type mirror `t` of the guest class `cls` CPython's layout when `cls` is one of
/// the datetime module's four classes.
pub fn register(b: *Bridge, t: *abi.Type, cls: u32) void {
    const kind = kindOfClass(b.vm, cls) orelse return;
    assert(kind < class_names.len);
    b.datetime.types[kind] = t;
    for (fields[kind], 0..) |name, i| b.datetime.cells[kind][i] = cellOf(b.vm, cls, name);
    t.basicsize = zembed_datetime_size(kind);
    t.itemsize = 0;
    t.new = @ptrCast(&zembed_datetime_new);
    t.dealloc = @ptrCast(&zembed_datetime_dealloc);
    assert(t.basicsize > @sizeOf(Object));
}

/// The kind of `cls` when it is a class of `datetime` or `_pydatetime`.
fn kindOfClass(vm: *Vm, cls: u32) ?u2 {
    const name = object.className(vm, cls);
    const kind: u2 = for (class_names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) break @intCast(i);
    } else return null;
    const d = vm.heap.field(cls, K.dict).asRef();
    const module = (coll.dictGet(vm, d, vm.name(.__module__)) catch return null) orelse return null;
    if (!text.isStr(vm, module)) return null;
    const m = text.slice(vm, module);
    if (!std.mem.eql(u8, m, "datetime") and !std.mem.eql(u8, m, "_pydatetime")) return null;
    return kind;
}

/// The value cell of the slot `name` in instances of `cls`, or 0 when `cls` has none.
fn cellOf(vm: *Vm, cls: u32, name: []const u8) u32 {
    for (object.mro(vm, cls)) |c| {
        var it = coll.DictIter.init(vm, vm.heap.field(c.asRef(), K.dict).asRef());
        while (it.next(vm)) |e| {
            if (!text.isStr(vm, e.key) or !std.mem.eql(u8, text.slice(vm, e.key), name)) continue;
            if (!e.value.isRef() or !slots.isMember(vm, e.value)) return 0;
            return slots.cellIndex(vm, e.value.asRef(), cls) orelse 0;
        }
    }
    return 0;
}

/// The kind of the nearest datetime class among `ty` and its bases, or null.
pub fn kindOf(b: *const Bridge, ty: *abi.Type) ?u2 {
    for (b.datetime.types) |k| {
        if (k != null) break;
    } else return null;
    var t: ?*abi.Type = ty;
    var depth: u32 = 0;
    while (t) |cur| : (t = cur.base_type) {
        depth += 1;
        assert(depth <= 64);
        for (b.datetime.types, 0..) |k, i| if (k == cur) return @intCast(i);
    }
    return null;
}

/// The slot values of the guest instance `v`. An unset slot reads as 0.
fn read(b: *Bridge, kind: u2, v: Value) Fields {
    const vm = b.vm;
    var out: Fields = .{};
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .instance) return out;
    const all = vm.heap.values(v.asRef());
    const names = fields[kind];
    assert(names.len <= max_fields);
    for (names, 0..) |name, i| {
        const cell = b.datetime.cells[kind][i];
        if (cell == 0 or cell >= all.len) continue;
        const x = all[cell];
        if (std.mem.eql(u8, name, "_tzinfo")) {
            if (x.isRef()) out.tz = x;
        } else if (x.isSmall()) out.values[i] = x.asSmall();
    }
    return out;
}

/// Write the packed fields into `o`. Returns false with the error indicator set when the
/// tzinfo's mirror finds no room.
fn pack(b: *Bridge, o: *Object, kind: u2, f: Fields) bool {
    const tz: ?*Object = if (f.tz == .none) null else convert.toC(b, f.tz) orelse return false;
    zembed_datetime_pack(o, kind, &f.values, tz);
    return true;
}

/// A new mirror of the datetime instance `v`, or null when the C heap is full.
pub fn mirror(b: *Bridge, v: Value, ty: *abi.Type, kind: u2) ?*Object {
    assert(ty.basicsize >= zembed_datetime_size(kind));
    const o = convert.newObject(b, @intCast(ty.basicsize), ty, .mirror) orelse return null;
    if (!pack(b, o, kind, read(b, kind, v))) {
        b.heap.free(o);
        return null;
    }
    assert(o.ty == ty);
    return o;
}

/// Whether a C type stands between `ty` and the datetime class `base`, so its instances
/// keep C fields that only a twin's struct outlives the crossing with.
fn holdsC(b: *Bridge, ty: *abi.Type, base: *Object) bool {
    var t: ?*abi.Type = ty;
    var depth: u32 = 0;
    while (t) |cur| : (t = cur.base_type) {
        depth += 1;
        assert(depth <= 64);
        if (@as(*Object, @ptrCast(cur)) == base) return false;
        if (!b.heap.contains(cur) or b.heap.header(cur).kind != .mirror) return true;
    }
    return false;
}

const AdoptCtx = struct { o: *Object, kind: u2 };

/// Make the helper's result the twin of `o` and read its slots.
fn adopt(ctx: AdoptCtx, b: *Bridge) Err!Fields {
    const g = b.value(bridge.result_slot);
    assert(g.isRef());
    try convert.bindTwin(b, ctx.o, g);
    return read(b, ctx.kind, g);
}

fn notDatetime(_: void, b: *Bridge) Err!void {
    return b.vm.raiseMsg(.SystemError, "tp_new of a datetime class received an unrelated type");
}

/// `tp_new` of the four classes and their subclasses. A guest subclass's instance comes from
/// a call of the class. A C subclass's instance comes from the guest class's `__new__` and
/// becomes the twin of a struct its `tp_alloc` returns, so its C fields and the guest
/// object's slots stand for one value.
pub export fn zembed_datetime_new(subtype: *abi.Type, args: ?*Object, kwargs: ?*Object) ?*Object {
    const b = api.enter();
    const kind = kindOf(b, subtype) orelse {
        bridge.guest(b, {}, notDatetime) orelse return null;
        return null;
    };
    const base: *Object = @ptrCast(b.datetime.types[kind].?);
    const call_args = [_]*Object{ base, @ptrCast(subtype), args orelse convert.none(), kwargs orelse convert.none() };
    if (!holdsC(b, subtype, base)) return bridge.callHelper(b, "datetime_new", &call_args);
    if (!bridge.callHelperSlot(b, "datetime_new", &call_args)) return null;
    defer b.setValue(bridge.result_slot, .none);
    const cls = types.classValue(b, subtype) orelse return null;
    const made = b.value(bridge.result_slot);
    // A `__new__` that returns another class's object returns it as it is, as CPython does.
    if (!made.isRef() or object.classOf(b.vm, made) != cls.asRef()) return convert.toC(b, made);
    const alloc: *const fn (*abi.Type, abi.Ssize) callconv(.c) ?*Object = subtype.alloc orelse &PyType_GenericAlloc;
    const o = alloc(subtype, 0) orelse return null;
    const f = bridge.guest(b, AdoptCtx{ .o = o, .kind = kind }, adopt) orelse {
        convert.decref(o);
        return null;
    };
    if (!pack(b, o, kind, f)) {
        convert.decref(o);
        return null;
    }
    return o;
}

/// `tp_dealloc` of the four classes: release the tzinfo the struct holds, then the object.
pub export fn zembed_datetime_dealloc(o: *Object) void {
    const b = bridge.get();
    const kind = kindOf(b, o.ty.?) orelse return convert.deallocMirror(b, o);
    if (zembed_datetime_tzinfo(o, kind)) |tz| convert.decref(tz);
    convert.deallocMirror(b, o);
}
