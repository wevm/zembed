//! Types across the bridge. The static types of `c/statics.c` bind to the guest's builtin
//! classes when the bridge starts. A guest class C meets gets a type mirror whose slots
//! forward to the abstract API. A C type becomes a guest class in `ready`, whose methods,
//! getsets, members and slots are native cells that call C through `bridge.call`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const object = @import("../object.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const call_mod = @import("../call.zig");
const abi = @import("abi.zig");
const cheap = @import("cheap.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const invoke = @import("invoke.zig");
const api = @import("api.zig");
const api_str = @import("api_str.zig");
const datetime = @import("datetime.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;
const K = vm_mod.K;
const s = convert.s;

const Binding = extern struct {
    ty: ?*abi.Type,
    bind: ?[*:0]const u8,
};

extern const zembed_types: Binding;
extern fn zembed_float_new(ty: *abi.Type, args: ?*abi.Object, kwds: ?*abi.Object) callconv(.c) ?*abi.Object;
extern fn zembed_complex_new(ty: *abi.Type, args: ?*abi.Object, kwds: ?*abi.Object) callconv(.c) ?*abi.Object;
extern const zembed_exceptions: Binding;
extern const zembed_layout: abi.Ssize;
extern var zembed_number: abi.NumberMethods;
extern var zembed_sequence: abi.SequenceMethods;
extern var zembed_mapping: abi.MappingMethods;
extern const zembed_slots: [9]?*const anyopaque;

/// Foreign handles with this bit name the class of a C type, which `ready` made.
const ctype_bit: u64 = 1 << 33;
const handle_mask: u64 = 0xFFFF_FFFF;

/// Whether the C compiler's layouts equal the declarations in `abi.zig`.
pub fn layoutMatches() bool {
    const expected = [_]usize{
        @sizeOf(Object),
        @sizeOf(abi.Type),
        @offsetOf(abi.Type, "flags"),
        @offsetOf(abi.Type, "new"),
        @offsetOf(abi.Type, "versions_used"),
        @sizeOf(abi.NumberMethods),
        @sizeOf(abi.SequenceMethods),
        @sizeOf(abi.MappingMethods),
        @sizeOf(abi.MethodDef),
        @sizeOf(abi.MemberDef),
        @sizeOf(abi.GetSetDef),
        @sizeOf(abi.ModuleDef),
        @offsetOf(abi.ModuleDef, "methods"),
        @offsetOf(abi.Long, "digits"),
        @sizeOf(abi.Float),
        @sizeOf(abi.Complex),
        @offsetOf(abi.Bytes, "data"),
        @offsetOf(abi.Tuple, "items"),
        @sizeOf(abi.List),
        @offsetOf(abi.Dict, "used"),
        @sizeOf(abi.Ascii),
        @sizeOf(abi.Compact),
        @sizeOf(abi.Slice),
    };
    const got: [*]const abi.Ssize = @ptrCast(&zembed_layout);
    for (expected, 0..) |e, i| if (got[i] != @as(abi.Ssize, @intCast(e))) return false;
    return got[expected.len] == -1;
}

/// The most static types the bridge binds, which sizes the process's slot tables.
const max_static = 160;

/// Slot tables of the static types, shared by every machine in the process. Each holds the
/// forwarders of the methods its guest class defines, the same in every machine.
var static_numbers: [max_static]abi.NumberMethods = @splat(.{});
var static_sequences: [max_static]abi.SequenceMethods = @splat(.{});
var static_mappings: [max_static]abi.MappingMethods = @splat(.{});

/// Bind each static type and exception type to its guest class. Repeating it is harmless.
pub fn start(b: *Bridge) Err!void {
    const vm = b.vm;
    var at: u32 = 0;
    inline for (.{ &zembed_types, &zembed_exceptions }) |list_ptr| {
        const list: [*]const Binding = @ptrCast(list_ptr);
        var i: u32 = 0;
        while (list[i].ty) |ty| : (i += 1) {
            const name = std.mem.span(list[i].bind.?);
            const cls = try bindingClass(b, name) orelse continue;
            try bindStatic(b, ty, cls);
            assert(at < max_static);
            fillStatic(vm, ty, cls.asRef(), at);
            at += 1;
        }
    }
    // A C subclass of float or complex calls its base's `tp_new`.
    s.PyFloat_Type.new = @ptrCast(&zembed_float_new);
    s.PyComplex_Type.new = @ptrCast(&zembed_complex_new);
    s.PyUnicode_Type.new = @ptrCast(&api_str.zembed_str_new);
    // Bases after every binding, so each base type is known.
    inline for (.{ &zembed_types, &zembed_exceptions }) |list_ptr| {
        const list: [*]const Binding = @ptrCast(list_ptr);
        var i: u32 = 0;
        while (list[i].ty) |ty| : (i += 1) {
            const cls = classValue(b, ty) orelse continue;
            const bases = vm.heap.field(cls.asRef(), K.bases).*;
            const items = object.tupleItems(vm, bases.asRef());
            if (items.len > 0) ty.base_type = typeOf(b, items[0].asRef());
        }
    }
}

fn bindingClass(b: *Bridge, name: []const u8) Err!?Value {
    const vm = b.vm;
    if (name.len == 0) return null;
    if (std.mem.startsWith(u8, name, "helper:")) return try bridge.helperValue(b, name["helper:".len..]);
    // The builtins come first: the prelude replaces some classes, such as `memoryview`, and
    // guest code makes instances of the replacement.
    const builtins = vm.roots.builtins;
    if (try coll.dictGet(vm, builtins, try text.intern(vm, name))) |v| return v;
    if (std.meta.stringToEnum(vm_mod.Cls, name)) |c| return .ref(vm.class(c));
    return null;
}

fn bindStatic(b: *Bridge, ty: *abi.Type, cls: Value) Err!void {
    const vm = b.vm;
    const addr = @intFromPtr(ty);
    if (b.foreign.get(addr) == null) {
        const h = b.newHandle(cls);
        if (h == 0 or !b.foreign.put(&b.heap, addr, h)) return vm.raiseMsg(.MemoryError, "the C heap is full");
    }
    const id = vm.heap.identity(cls.asRef());
    if (b.mirrors.get(id) == null and !b.mirrors.put(&b.heap, id, addr)) {
        return vm.raiseMsg(.MemoryError, "the C heap is full");
    }
}

/// Whether the class `cls` or a base defines `name`, read without allocating.
pub fn hasDunder(vm: *Vm, cls: u32, name: []const u8) bool {
    const hash = text.hashText(name);
    for (object.mro(vm, cls)) |c| {
        const d = vm.heap.field(c.asRef(), K.dict).*;
        if (!d.isRef()) continue;
        if (coll.dictFindStr(vm, d.asRef(), name, hash)) |v| return v != .none;
    }
    return false;
}

const NumberEntry = struct { dunder: []const u8, field: []const u8 };
const number_entries = [_]NumberEntry{
    .{ .dunder = "__add__", .field = "add" },               .{ .dunder = "__sub__", .field = "subtract" },
    .{ .dunder = "__mul__", .field = "multiply" },          .{ .dunder = "__mod__", .field = "remainder" },
    .{ .dunder = "__divmod__", .field = "divmod" },         .{ .dunder = "__pow__", .field = "power" },
    .{ .dunder = "__neg__", .field = "negative" },          .{ .dunder = "__pos__", .field = "positive" },
    .{ .dunder = "__abs__", .field = "absolute" },          .{ .dunder = "__bool__", .field = "bool" },
    .{ .dunder = "__invert__", .field = "invert" },         .{ .dunder = "__lshift__", .field = "lshift" },
    .{ .dunder = "__rshift__", .field = "rshift" },         .{ .dunder = "__and__", .field = "and_" },
    .{ .dunder = "__xor__", .field = "xor" },               .{ .dunder = "__or__", .field = "or_" },
    .{ .dunder = "__int__", .field = "int" },               .{ .dunder = "__float__", .field = "float" },
    .{ .dunder = "__floordiv__", .field = "floor_divide" }, .{ .dunder = "__truediv__", .field = "true_divide" },
    .{ .dunder = "__index__", .field = "index" },           .{ .dunder = "__matmul__", .field = "matrix_multiply" },
};

/// Point the static type `ty` at forwarders for the methods its class `cls` defines.
fn fillStatic(vm: *Vm, ty: *abi.Type, cls: u32, at: u32) void {
    const n = &static_numbers[at];
    var any_number = false;
    inline for (number_entries) |e| {
        if (hasDunder(vm, cls, e.dunder)) {
            @field(n, e.field) = @field(zembed_number, e.field);
            any_number = true;
        }
    }
    if (any_number) ty.as_number = n;
    const length = hasDunder(vm, cls, "__len__");
    const item = hasDunder(vm, cls, "__getitem__");
    if (length or item) {
        const q = &static_sequences[at];
        const m = &static_mappings[at];
        if (length) q.length = zembed_sequence.length;
        if (length) m.length = zembed_mapping.length;
        if (item) q.item = zembed_sequence.item;
        if (item) m.subscript = zembed_mapping.subscript;
        if (hasDunder(vm, cls, "__setitem__")) m.ass_subscript = zembed_mapping.ass_subscript;
        if (hasDunder(vm, cls, "__contains__")) q.contains = zembed_sequence.contains;
        ty.as_sequence = q;
        ty.as_mapping = m;
    }
    fillGeneric(vm, ty, cls);
}

/// The type-level slots that forward to the abstract API, for each method `cls` defines.
fn fillGeneric(vm: *Vm, ty: *abi.Type, cls: u32) void {
    const names = [_][]const u8{ "__repr__", "__str__", "__hash__", "__call__", "__eq__", "__iter__", "__next__" };
    var present: [names.len]bool = undefined;
    for (names, &present) |n, *p| p.* = hasDunder(vm, cls, n);
    if (present[0]) ty.repr = @ptrCast(zembed_slots[0]);
    if (present[1]) ty.str = @ptrCast(zembed_slots[1]);
    if (present[2]) ty.hash = @ptrCast(zembed_slots[2]);
    if (present[3]) ty.call = @ptrCast(zembed_slots[3]);
    if (present[4]) ty.richcompare = @ptrCast(zembed_slots[4]);
    if (present[5]) ty.iter = @ptrCast(zembed_slots[5]);
    if (present[6]) ty.iternext = @ptrCast(zembed_slots[6]);
}

/// The guest class of the type `ty`, without allocating, or null for a type the bridge does
/// not know.
pub fn classValue(b: *Bridge, ty: *abi.Type) ?Value {
    if (b.heap.contains(ty)) {
        const hd = b.heap.header(ty);
        if (hd.kind != .mirror and hd.kind != .ctype) return null;
        return b.value(hd.handle);
    }
    const entry = b.foreign.get(@intFromPtr(ty)) orelse return null;
    return b.value(@intCast(entry & handle_mask));
}

/// The guest class of a ready type, or SystemError for a type `PyType_Ready` never saw.
pub fn classOfReady(b: *Bridge, ty: *abi.Type) Err!Value {
    return classValue(b, ty) orelse
        b.vm.raiseFmt(.SystemError, "the type {s} is not ready", .{std.mem.span(ty.name)});
}

/// Whether `ty` is a C type that `ready` made into a guest class.
pub fn isCType(b: *Bridge, ty: *abi.Type) bool {
    if (b.heap.contains(ty)) return b.heap.header(ty).kind == .ctype;
    const entry = b.foreign.get(@intFromPtr(ty)) orelse return false;
    return entry & ctype_bit != 0;
}

/// The type of the guest class `cls`: a static type, a C type, or a type mirror made now
/// for it and each base in its method resolution order. Uses only the C heap.
pub fn typeOf(b: *Bridge, cls: u32) ?*abi.Type {
    const vm = b.vm;
    if (b.mirrors.get(vm.heap.identity(cls))) |addr| return @ptrFromInt(@as(usize, @intCast(addr)));
    const order = object.mro(vm, cls);
    var i = order.len;
    while (i > 0) {
        i -= 1;
        const c = order[i].asRef();
        if (b.mirrors.get(vm.heap.identity(c)) != null) continue;
        _ = newTypeMirror(b, c) orelse return null;
    }
    const addr = b.mirrors.get(vm.heap.identity(cls)) orelse return null;
    return @ptrFromInt(@as(usize, @intCast(addr)));
}

fn newTypeMirror(b: *Bridge, cls: u32) ?*abi.Type {
    const vm = b.vm;
    const base = bestBase(b, cls) orelse return null;
    const name = object.className(vm, cls);
    const raw = b.heap.alloc(@sizeOf(abi.Type) + name.len + 1) orelse return null;
    const t: *abi.Type = @ptrCast(raw);
    @memset(raw[0..@sizeOf(abi.Type)], 0);
    const name_at: [*]u8 = raw + @sizeOf(abi.Type);
    @memcpy(name_at[0..name.len], name);
    name_at[name.len] = 0;
    t.base = .{ .base = .{ .refcnt = abi.immortal, .ty = &s.PyType_Type }, .size = 0 };
    t.name = @ptrCast(name_at);
    inherit(t, base);
    t.flags = (base.flags & inherited_flags) | abi.tpflags_heaptype | abi.tpflags_basetype | abi.tpflags_ready;
    t.base_type = base;
    datetime.register(b, t, cls);
    if (t.dealloc == null) t.dealloc = @ptrCast(&zembed_mirror_dealloc);
    fillMirror(b, t, cls);
    const hd = b.heap.header(t);
    hd.kind = .mirror;
    hd.flags |= cheap.immortal;
    hd.handle = b.newHandle(.ref(cls));
    if (hd.handle == 0) return null;
    if (!b.mirrors.put(&b.heap, vm.heap.identity(cls), @intFromPtr(t))) return null;
    // A metaclass, such as enum's `EnumType`, becomes the mirror's type, so C finds its
    // `__prepare__` as Cython's class creation does.
    const meta = vm.heap.header(cls).cls;
    if (meta != vm.class(.type)) t.base.base.ty = typeOf(b, meta) orelse return null;
    assert(t.base.base.ty != null);
    return t;
}

/// The base whose layout the class's instances extend: of its bases' mirrors, the one with
/// the largest instance, first on a tie, as CPython's `best_base` picks the solid base. A
/// class such as `class Block(PandasObject, libinternals.Block)` takes its C base's struct.
fn bestBase(b: *Bridge, cls: u32) ?*abi.Type {
    const vm = b.vm;
    const bases = object.tupleItems(vm, vm.heap.field(cls, K.bases).asRef());
    var best: *abi.Type = &s.PyBaseObject_Type;
    for (bases, 0..) |base, i| {
        const addr = b.mirrors.get(vm.heap.identity(base.asRef())) orelse return null;
        const t: *abi.Type = @ptrFromInt(@as(usize, @intCast(addr)));
        if (i == 0 or t.basicsize > best.basicsize) best = t;
    }
    assert(best.basicsize >= @sizeOf(Object));
    return best;
}

const inherited_flags = abi.tpflags_long_subclass | abi.tpflags_list_subclass |
    abi.tpflags_tuple_subclass | abi.tpflags_bytes_subclass | abi.tpflags_unicode_subclass |
    abi.tpflags_dict_subclass | abi.tpflags_base_exc_subclass | abi.tpflags_type_subclass;

/// Copy the layout and the allocation slots of a type's base.
fn inherit(t: *abi.Type, base: *abi.Type) void {
    if (t.basicsize == 0) t.basicsize = base.basicsize;
    if (t.itemsize == 0) t.itemsize = base.itemsize;
    if (t.alloc == null) t.alloc = base.alloc;
    if (t.free == null) t.free = base.free;
    if (t.dealloc == null) t.dealloc = base.dealloc;
    if (t.weaklistoffset == 0) t.weaklistoffset = base.weaklistoffset;
    if (t.dictoffset == 0) t.dictoffset = base.dictoffset;
    if (t.new == null) t.new = base.new;
    if (t.init == null) t.init = base.init;
}

/// Give a type mirror forwarders for the methods its class defines.
fn fillMirror(b: *Bridge, t: *abi.Type, cls: u32) void {
    const vm = b.vm;
    if (b.heap.alloc(@sizeOf(abi.NumberMethods) + @sizeOf(abi.SequenceMethods) + @sizeOf(abi.MappingMethods))) |raw| {
        const n: *abi.NumberMethods = @ptrCast(@alignCast(raw));
        const q: *abi.SequenceMethods = @ptrCast(@alignCast(raw + @sizeOf(abi.NumberMethods)));
        const m: *abi.MappingMethods = @ptrCast(@alignCast(raw + @sizeOf(abi.NumberMethods) + @sizeOf(abi.SequenceMethods)));
        n.* = .{};
        q.* = .{};
        m.* = .{};
        inline for (number_entries) |e| {
            if (hasDunder(vm, cls, e.dunder)) @field(n, e.field) = @field(zembed_number, e.field);
        }
        if (hasDunder(vm, cls, "__len__")) {
            q.length = zembed_sequence.length;
            m.length = zembed_mapping.length;
        }
        if (hasDunder(vm, cls, "__getitem__")) {
            q.item = zembed_sequence.item;
            m.subscript = zembed_mapping.subscript;
        }
        if (hasDunder(vm, cls, "__setitem__")) m.ass_subscript = zembed_mapping.ass_subscript;
        if (hasDunder(vm, cls, "__contains__")) q.contains = zembed_sequence.contains;
        t.as_number = n;
        t.as_sequence = q;
        t.as_mapping = m;
    }
    fillGeneric(vm, t, cls);
    t.getattro = @ptrCast(zembed_slots[7]);
    t.setattro = @ptrCast(zembed_slots[8]);
}

extern fn zembed_mirror_dealloc(*Object) callconv(.c) void;

/// `PyType_Ready`: make the C type `ty` and each unready C base a guest class. Returns 0, or
/// -1 with the error indicator set.
pub fn ready(b: *Bridge, ty: *abi.Type) c_int {
    var chain: [32]*abi.Type = undefined;
    var n: u32 = 0;
    var t: ?*abi.Type = ty;
    while (t) |cur| {
        if (classValue(b, cur) != null) break;
        if (n == chain.len) return failMsg(b, "a C type has too many unready bases");
        chain[n] = cur;
        n += 1;
        t = cur.base_type;
    }
    while (n > 0) {
        n -= 1;
        if (readyOne(b, chain[n]) < 0) return -1;
    }
    assert(classValue(b, ty) != null);
    return 0;
}

fn failMsg(b: *Bridge, msg: []const u8) c_int {
    const Ctx = struct { msg: []const u8 };
    _ = bridge.guest(b, Ctx{ .msg = msg }, struct {
        fn f(ctx: Ctx, br: *Bridge) Err!void {
            return br.vm.raiseMsg(.SystemError, ctx.msg);
        }
    }.f);
    return -1;
}

/// One entry of a C type's class dict: a name and how to build its value from callables.
const Entry = struct {
    name: [*:0]const u8,
    how: enum { method, classmethod, staticmethod, property, none, new },
    index: u32 = 0,
    /// A property's setter, or 0 for a read-only one.
    setter: u32 = 0,
};

/// The entries of one C type, in the C heap while its class is built.
const Entries = struct {
    items: ?[*]Entry = null,
    len: u32 = 0,
    cap: u32 = 0,

    fn add(e: *Entries, b: *Bridge, entry: Entry) bool {
        if (e.len == e.cap) {
            const cap: u32 = if (e.cap == 0) 32 else e.cap * 2;
            const size = @as(usize, cap) * @sizeOf(Entry);
            const raw = if (e.items) |old| b.heap.realloc(@ptrCast(old), size) else b.heap.alloc(size);
            e.items = @ptrCast(@alignCast(raw orelse return false));
            e.cap = cap;
        }
        e.items.?[e.len] = entry;
        e.len += 1;
        return true;
    }

    fn slice(e: *const Entries) []const Entry {
        const items = e.items orelse return &.{};
        return items[0..e.len];
    }

    fn deinit(e: *Entries, b: *Bridge) void {
        if (e.items) |items| b.heap.free(@ptrCast(items));
        e.* = .{};
    }
};

fn readyOne(b: *Bridge, t: *abi.Type) c_int {
    const base = t.base_type orelse &s.PyBaseObject_Type;
    t.base_type = base;
    // A type without a metatype takes its base's, as CPython's `type_ready` does.
    if (t.base.base.ty == null) t.base.base.ty = base.base.base.ty orelse &s.PyType_Type;
    t.base.base.refcnt = abi.immortal;
    const c_base = isCType(b, base);
    const heap_type = t.flags & abi.tpflags_heaptype != 0;
    if (c_base) inheritSlots(t, base);
    inherit(t, base);
    if (t.alloc == null) t.alloc = @ptrCast(&PyType_GenericAlloc);
    if (t.free == null) t.free = @ptrCast(&PyObject_Free);
    if (t.dealloc == null) t.dealloc = @ptrCast(&zembed_instance_dealloc);
    if (t.new == null and heap_type and base == &s.PyBaseObject_Type) t.new = @ptrCast(&PyType_GenericNew);
    t.flags |= base.flags & inherited_flags;
    // A static type is immutable, as CPython's `type_ready` marks it.
    if (!heap_type) t.flags |= abi.tpflags_immutabletype;
    var entries: Entries = .{};
    defer entries.deinit(b);
    if (!collect(b, t, &entries, !c_base)) return failMsg(b, "the C heap is full");
    const outcome = bridge.guest(b, ClassCtx{ .t = t, .base = base, .entries = entries.slice() }, prepareClass) orelse
        return -1;
    switch (outcome) {
        .frame => |frame| if (!bridge.runFrameValue(b, frame)) return -1,
        .value => |v| b.setValue(bridge.result_slot, v),
        .none => return failMsg(b, "the class of a C type was not made"),
    }
    return register(b, t);
}

/// Copy each slot table entry a C type leaves empty from its C base, as CPython inherits.
fn inheritSlots(t: *abi.Type, base: *abi.Type) void {
    inline for (.{ "as_number", "as_sequence", "as_mapping" }) |field| {
        if (@field(base, field)) |from| {
            if (@field(t, field)) |to| {
                inline for (@typeInfo(@TypeOf(from.*)).@"struct".field_names) |f| {
                    if (@field(to, f) == null) @field(to, f) = @field(from, f);
                }
            } else @field(t, field) = from;
        }
    }
    inline for (.{ "repr", "str", "hash", "call", "richcompare", "iter", "iternext", "getattro", "setattro", "descr_get", "descr_set" }) |f| {
        if (@field(t, f) == null) @field(t, f) = @field(base, f);
    }
}

fn register(b: *Bridge, t: *abi.Type) c_int {
    const vm = b.vm;
    const cls = b.value(bridge.result_slot);
    b.setValue(bridge.result_slot, .none);
    const h = b.newHandle(cls);
    if (h == 0) return failMsg(b, "the C heap is full");
    if (b.heap.contains(t)) {
        const hd = b.heap.header(t);
        hd.kind = .ctype;
        hd.handle = h;
        hd.flags |= cheap.immortal;
    } else if (!b.foreign.put(&b.heap, @intFromPtr(t), h | ctype_bit)) return failMsg(b, "the C heap is full");
    if (!b.mirrors.put(&b.heap, vm.heap.identity(cls.asRef()), @intFromPtr(t))) return failMsg(b, "the C heap is full");
    // Each getset descriptor names the class as its `__objclass__`, which its `__doc__` and
    // `__qualname__` read, now that the class exists.
    var it = coll.DictIter.init(vm, vm.heap.field(cls.asRef(), K.dict).asRef());
    while (it.next(vm)) |e| {
        if (!e.value.isRef() or vm.heap.kind(e.value.asRef()) != .property) continue;
        const owner = vm.heap.field(e.value.asRef(), 3);
        if (vm.heap.header(e.value.asRef()).cls == vm.class(.getset_descriptor) and owner.* == .none) owner.* = cls;
    }
    // A static type refuses new attributes, as CPython's do, and a type from a spec refuses
    // them only with Py_TPFLAGS_IMMUTABLETYPE.
    if (t.flags & abi.tpflags_immutabletype != 0) {
        const layout = vm.heap.field(cls.asRef(), K.layout);
        layout.* = Value.small(layout.asSmall() | vm_mod.immutable_class).?;
    }
    // Messages name a C type by its dotted `tp_name`, as CPython's do.
    if (std.mem.indexOfScalar(u8, std.mem.span(t.name), '.') != null) {
        const layout = vm.heap.field(cls.asRef(), K.layout);
        layout.* = Value.small(layout.asSmall() | vm_mod.dotted_name).?;
    }
    // A struct with a weak reference list accepts weak references, as CPython's type checks.
    if (t.weaklistoffset != 0) {
        const layout = vm.heap.field(cls.asRef(), K.layout);
        layout.* = Value.small(layout.asSmall() | vm_mod.weakrefable).?;
    }
    t.flags |= abi.tpflags_ready;
    t.dict = convert.toC(b, vm.heap.field(cls.asRef(), K.dict).*);
    // C reads `tp_bases` and `tp_mro` of a ready type, as Cython's vtable merge does. Each
    // conversion may collect, so the class comes from its handle again.
    t.bases = convert.toC(b, vm.heap.field(b.value(h).asRef(), K.bases).*) orelse return -1;
    t.mro = convert.toC(b, vm.heap.field(b.value(h).asRef(), K.mro).*) orelse return -1;
    // `__flags__` reports the struct's flags, so a static type lacks Py_TPFLAGS_HEAPTYPE.
    const flags = PyLong_FromUnsignedLong(t.flags) orelse return -1;
    defer convert.decref(flags);
    const set = bridge.callHelper(b, "set_type_flags", &.{ @ptrCast(t), flags }) orelse return -1;
    convert.decref(set);
    return 0;
}

const SlotDef = struct {
    dunder: [:0]const u8,
    slot: invoke.Slot,
    get: *const fn (*abi.Type) ?*const anyopaque,
    op: c_int = 0,
    /// Skip it when the type has this dunder from an earlier entry.
    unless: ?[:0]const u8 = null,
};

fn typeSlot(comptime field: []const u8) *const fn (*abi.Type) ?*const anyopaque {
    return struct {
        fn get(t: *abi.Type) ?*const anyopaque {
            return @ptrCast(@field(t, field));
        }
    }.get;
}

fn tableSlot(comptime table: []const u8, comptime field: []const u8) *const fn (*abi.Type) ?*const anyopaque {
    return struct {
        fn get(t: *abi.Type) ?*const anyopaque {
            const n = @field(t, table) orelse return null;
            return @ptrCast(@field(n, field));
        }
    }.get;
}

fn num(comptime field: []const u8) *const fn (*abi.Type) ?*const anyopaque {
    return tableSlot("as_number", field);
}

fn binary(comptime dunder: [:0]const u8, comptime reflected: [:0]const u8, comptime field: []const u8) [2]SlotDef {
    return .{
        .{ .dunder = dunder, .slot = .binary, .get = num(field) },
        .{ .dunder = reflected, .slot = .binary_r, .get = num(field) },
    };
}

const slot_defs = [_]SlotDef{
    .{ .dunder = "__repr__", .slot = .unary, .get = typeSlot("repr") },
    .{ .dunder = "__str__", .slot = .unary, .get = typeSlot("str") },
    .{ .dunder = "__hash__", .slot = .hash, .get = typeSlot("hash") },
    .{ .dunder = "__call__", .slot = .call, .get = typeSlot("call") },
    .{ .dunder = "__iter__", .slot = .unary, .get = typeSlot("iter") },
    .{ .dunder = "__next__", .slot = .next, .get = typeSlot("iternext") },
    .{ .dunder = "__lt__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_lt },
    .{ .dunder = "__le__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_le },
    .{ .dunder = "__eq__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_eq },
    .{ .dunder = "__ne__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_ne },
    .{ .dunder = "__gt__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_gt },
    .{ .dunder = "__ge__", .slot = .richcompare, .get = typeSlot("richcompare"), .op = abi.cmp_ge },
    .{ .dunder = "__get__", .slot = .descr_get, .get = typeSlot("descr_get") },
    .{ .dunder = "__set__", .slot = .descr_set, .get = typeSlot("descr_set") },
    .{ .dunder = "__delete__", .slot = .descr_delete, .get = typeSlot("descr_set") },
    .{ .dunder = "__len__", .slot = .length, .get = tableSlot("as_mapping", "length") },
    .{ .dunder = "__getitem__", .slot = .binary, .get = tableSlot("as_mapping", "subscript") },
    .{ .dunder = "__setitem__", .slot = .setitem, .get = tableSlot("as_mapping", "ass_subscript") },
    .{ .dunder = "__delitem__", .slot = .delitem, .get = tableSlot("as_mapping", "ass_subscript") },
    .{ .dunder = "__len__", .slot = .length, .get = tableSlot("as_sequence", "length"), .unless = "__len__" },
    .{ .dunder = "__getitem__", .slot = .item, .get = tableSlot("as_sequence", "item"), .unless = "__getitem__" },
    .{ .dunder = "__setitem__", .slot = .set_seq_item, .get = tableSlot("as_sequence", "ass_item"), .unless = "__setitem__" },
    .{ .dunder = "__delitem__", .slot = .del_seq_item, .get = tableSlot("as_sequence", "ass_item"), .unless = "__delitem__" },
    .{ .dunder = "__contains__", .slot = .contains, .get = tableSlot("as_sequence", "contains") },
    .{ .dunder = "__neg__", .slot = .unary, .get = num("negative") },
    .{ .dunder = "__pos__", .slot = .unary, .get = num("positive") },
    .{ .dunder = "__abs__", .slot = .unary, .get = num("absolute") },
    .{ .dunder = "__bool__", .slot = .inquiry, .get = num("bool") },
    .{ .dunder = "__invert__", .slot = .unary, .get = num("invert") },
    .{ .dunder = "__int__", .slot = .unary, .get = num("int") },
    .{ .dunder = "__float__", .slot = .unary, .get = num("float") },
    .{ .dunder = "__index__", .slot = .unary, .get = num("index") },
    .{ .dunder = "__pow__", .slot = .ternary, .get = num("power") },
    .{ .dunder = "__rpow__", .slot = .ternary_r, .get = num("power") },
    .{ .dunder = "__ipow__", .slot = .ternary, .get = num("inplace_power") },
    .{ .dunder = "__buffer__", .slot = .buffer, .get = tableSlot("as_buffer", "get") },
    .{ .dunder = "__release_buffer__", .slot = .release_buffer, .get = tableSlot("as_buffer", "release") },
} ++ binary("__add__", "__radd__", "add") ++ binary("__sub__", "__rsub__", "subtract") ++
    binary("__mul__", "__rmul__", "multiply") ++ binary("__mod__", "__rmod__", "remainder") ++
    binary("__divmod__", "__rdivmod__", "divmod") ++ binary("__lshift__", "__rlshift__", "lshift") ++
    binary("__rshift__", "__rrshift__", "rshift") ++ binary("__and__", "__rand__", "and_") ++
    binary("__xor__", "__rxor__", "xor") ++ binary("__or__", "__ror__", "or_") ++
    binary("__floordiv__", "__rfloordiv__", "floor_divide") ++
    binary("__truediv__", "__rtruediv__", "true_divide") ++
    binary("__matmul__", "__rmatmul__", "matrix_multiply") ++ [_]SlotDef{
    .{ .dunder = "__add__", .slot = .binary, .get = tableSlot("as_sequence", "concat"), .unless = "__add__" },
    .{ .dunder = "__iadd__", .slot = .binary, .get = num("inplace_add") },
    .{ .dunder = "__isub__", .slot = .binary, .get = num("inplace_subtract") },
    .{ .dunder = "__imul__", .slot = .binary, .get = num("inplace_multiply") },
    .{ .dunder = "__imod__", .slot = .binary, .get = num("inplace_remainder") },
    .{ .dunder = "__ilshift__", .slot = .binary, .get = num("inplace_lshift") },
    .{ .dunder = "__irshift__", .slot = .binary, .get = num("inplace_rshift") },
    .{ .dunder = "__iand__", .slot = .binary, .get = num("inplace_and") },
    .{ .dunder = "__ixor__", .slot = .binary, .get = num("inplace_xor") },
    .{ .dunder = "__ior__", .slot = .binary, .get = num("inplace_or") },
    .{ .dunder = "__ifloordiv__", .slot = .binary, .get = num("inplace_floor_divide") },
    .{ .dunder = "__itruediv__", .slot = .binary, .get = num("inplace_true_divide") },
    .{ .dunder = "__imatmul__", .slot = .binary, .get = num("inplace_matrix_multiply") },
};

/// The class dict key that marks a C type whose `__getitem__` serves mappings alone. The
/// prelude's `_iter` reads it.
const mapping_only = "__zembed_mapping__";

/// Whether `f` is one of the bridge's own forwarders, which a C type inherits from a static
/// type and which the guest class already provides.
fn isForwarder(f: ?*const anyopaque) bool {
    const p = f orelse return true;
    for (zembed_slots) |g| if (g == p) return true;
    inline for (@typeInfo(abi.NumberMethods).@"struct".field_names) |n| {
        if (@as(?*const anyopaque, @ptrCast(@field(zembed_number, n))) == p) return true;
    }
    inline for (@typeInfo(abi.SequenceMethods).@"struct".field_names) |n| {
        if (@as(?*const anyopaque, @ptrCast(@field(zembed_sequence, n))) == p) return true;
    }
    inline for (@typeInfo(abi.MappingMethods).@"struct".field_names) |n| {
        if (@as(?*const anyopaque, @ptrCast(@field(zembed_mapping, n))) == p) return true;
    }
    return p == @as(*const anyopaque, @ptrCast(&PyObject_GenericGetAttr)) or
        p == @as(*const anyopaque, @ptrCast(&PyObject_GenericSetAttr));
}

fn addCallable(b: *Bridge, entries: *Entries, name: [*:0]const u8, how: @FieldType(Entry, "how"), c: invoke.Callable) bool {
    const index = b.addCallable(c) orelse return false;
    return entries.add(b, .{ .name = name, .how = how, .index = index });
}

/// The callables of a C type's methods, getsets, members and slots, as entries.
fn collect(b: *Bridge, t: *abi.Type, entries: *Entries, own_finalizer: bool) bool {
    if (t.methods) |methods| {
        var i: usize = 0;
        while (methods[i].name) |name| : (i += 1) {
            const m = methods[i];
            const how: @FieldType(Entry, "how") = if (m.flags & abi.meth_class != 0)
                .classmethod
            else if (m.flags & abi.meth_static != 0) .staticmethod else .method;
            if (!addCallable(b, entries, name, how, .{ .kind = .function, .flags = m.flags, .func = m.meth, .ty = t, .def = &methods[i], .name = name })) return false;
            if (m.doc) |doc| {
                const full = std.mem.span(t.name);
                const short = if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full[dot + 1 ..] else full;
                if (api.registerDoc(b, short, std.mem.span(name), doc) < 0) return false;
            }
        }
    }
    if (!collectGetsets(b, t, entries)) return false;
    if (!collectMembers(b, t, entries)) return false;
    var seen: [slot_defs.len]bool = @splat(false);
    inline for (slot_defs, 0..) |d, i| {
        const f = d.get(t);
        const shadowed = if (d.unless) |u| for (slot_defs, 0..) |e, j| {
            if (seen[j] and std.mem.eql(u8, e.dunder, u)) break true;
        } else false else false;
        if (!isForwarder(f) and !shadowed) {
            seen[i] = true;
            var c: invoke.Callable = .{ .kind = .slot, .slot = d.slot, .op = d.op, .func = f, .ty = t, .name = d.dunder };
            if (d.slot == .item) c.aux = tableSlot("as_sequence", "length")(t);
            if (!addCallable(b, entries, d.dunder, .method, c)) return false;
        }
    }
    if (t.hash == @as(abi.Hash, @ptrCast(&PyObject_HashNotImplemented))) {
        if (!entries.add(b, .{ .name = "__hash__", .how = .none })) return false;
    }
    // A C type whose `__getitem__` is `mp_subscript` alone is no sequence, so iteration
    // never falls back to it, as numpy's scalars stay out of `tuple(x)` in CPython.
    const item = tableSlot("as_sequence", "item")(t);
    const subscript = tableSlot("as_mapping", "subscript")(t);
    if (t.iter == null and item == null and !isForwarder(subscript)) {
        if (!entries.add(b, .{ .name = mapping_only, .how = .none })) return false;
    }
    if (t.init) |f| if (!isForwarder(@ptrCast(f))) {
        if (!addCallable(b, entries, "__init__", .method, .{ .kind = .init, .func = @ptrCast(f), .ty = t, .name = "__init__" })) return false;
    };
    if (t.new) |f| {
        if (!addCallable(b, entries, "__new__", .new, .{ .kind = .new, .func = @ptrCast(f), .ty = t, .name = "__new__" })) return false;
    }
    if (own_finalizer) {
        if (!addCallable(b, entries, "__del__", .method, .{ .kind = .finalize, .ty = t, .name = "__del__" })) return false;
    }
    return true;
}

fn collectGetsets(b: *Bridge, t: *abi.Type, entries: *Entries) bool {
    const getsets = t.getset orelse return true;
    var i: usize = 0;
    while (getsets[i].name) |name| : (i += 1) {
        const g = getsets[i];
        const get = b.addCallable(.{ .kind = .getter, .func = @ptrCast(g.get), .ty = t, .data = g.closure, .def = &getsets[i], .name = name }) orelse return false;
        const set: u32 = if (g.set) |f|
            b.addCallable(.{ .kind = .setter, .func = @ptrCast(f), .ty = t, .data = g.closure, .name = name }) orelse return false
        else
            0;
        if (!entries.add(b, .{ .name = name, .how = .property, .index = get, .setter = set })) return false;
        // A getset's doc answers its `__doc__` under the class's name, as a method's does.
        if (g.doc) |doc| {
            const full = std.mem.span(t.name);
            const short = if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full[dot + 1 ..] else full;
            if (api.registerDoc(b, short, std.mem.span(name), doc) < 0) return false;
        }
    }
    return true;
}

fn collectMembers(b: *Bridge, t: *abi.Type, entries: *Entries) bool {
    const members = t.members orelse return true;
    var i: usize = 0;
    while (members[i].name) |name| : (i += 1) {
        const m = &members[i];
        const span = std.mem.span(name);
        if (std.mem.eql(u8, span, "__weaklistoffset__") or std.mem.eql(u8, span, "__dictoffset__") or
            std.mem.eql(u8, span, "__vectorcalloffset__")) continue;
        const get = b.addCallable(.{ .kind = .member_get, .ty = t, .data = m, .name = name }) orelse return false;
        const set: u32 = if (m.flags & abi.readonly == 0)
            b.addCallable(.{ .kind = .member_set, .ty = t, .data = m, .name = name }) orelse return false
        else
            0;
        if (!entries.add(b, .{ .name = name, .how = .property, .index = get, .setter = set })) return false;
    }
    return true;
}

const ClassCtx = struct { t: *abi.Type, base: *abi.Type, entries: []const Entry };

/// A native cell for the callable `index`, of class `cls`.
pub fn nativeCell(vm: *Vm, index: u32, name: []const u8, cls: vm_mod.Cls) Err!Value {
    const n = try text.intern(vm, name);
    const cell = try vm.heap.allocValues(.native, vm.class(cls), 3, .none);
    vm.heap.field(cell, 0).* = Value.small(index).?;
    vm.heap.field(cell, 1).* = .empty;
    vm.heap.field(cell, 2).* = n;
    return .ref(cell);
}

fn wrap(vm: *Vm, kind: heap_mod.Kind, cls: vm_mod.Cls, inner: Value) Err!Value {
    const w = try vm.heap.allocValues(kind, vm.class(cls), 2, .none);
    vm.heap.field(w, 0).* = inner;
    return .ref(w);
}

fn entryValue(vm: *Vm, owner: Value, e: Entry) Err!Value {
    const name = std.mem.span(e.name);
    return switch (e.how) {
        .method => nativeCell(vm, e.index, name, .method_descriptor),
        .classmethod => wrap(vm, .classmethod, .classmethod, try nativeCell(vm, e.index, name, .builtin_function)),
        .staticmethod, .new => wrap(vm, .staticmethod, .staticmethod, try nativeCell(vm, e.index, name, .builtin_function)),
        .none => .none,
        .property => blk: {
            const get = try nativeCell(vm, e.index, name, .builtin_function);
            const set: Value = if (e.setter != 0) try nativeCell(vm, e.setter, name, .builtin_function) else .none;
            const n = try text.intern(vm, name);
            const p = try vm.heap.allocValues(.property, vm.class(.getset_descriptor), 5, .none);
            vm.heap.field(p, 0).* = get;
            vm.heap.field(p, 1).* = set;
            vm.heap.field(p, 2).* = set;
            vm.heap.field(p, 3).* = owner;
            vm.heap.field(p, 4).* = n;
            break :blk .ref(p);
        },
    };
}

/// Build the class dict of a C type and prepare the helper call that makes its class.
fn prepareClass(ctx: ClassCtx, b: *Bridge) Err!vm_mod.Vm.Outcome {
    const vm = b.vm;
    const full = std.mem.span(ctx.t.name);
    const dot = std.mem.lastIndexOfScalar(u8, full, '.');
    const short = if (dot) |i| full[i + 1 ..] else full;
    const module = if (dot) |i| full[0..i] else "builtins";
    const d = (try coll.newDict(vm, @intCast(ctx.entries.len + 4))).asRef();
    for (ctx.entries) |e| try coll.dictSet(vm, d, try text.intern(vm, std.mem.span(e.name)), try entryValue(vm, .none, e));
    try coll.dictSet(vm, d, vm.name(.__module__), try text.newStr(vm, module));
    try coll.dictSet(vm, d, vm.name(.__qualname__), try text.newStr(vm, short));
    const doc: Value = if (ctx.t.doc) |dc| try text.newStr(vm, docText(std.mem.span(dc))) else .none;
    try coll.dictSet(vm, d, vm.name(.__doc__), doc);
    if (ctx.t.dictoffset == 0) try coll.dictSet(vm, d, try text.intern(vm, "__slots__"), try @import("../object.zig").newTuple(vm, &.{}));
    const base = try classOfReady(b, ctx.base);
    const helper = try bridge.helperValue(b, "make_class");
    // The class keeps the whole `tp_name` for messages, and `__name__` reads its last part.
    const name = try text.newStr(vm, full);
    // A C metatype, such as numpy's `_DTypeMeta`, becomes the class's metaclass.
    const meta_type = ctx.t.base.base.ty orelse &s.PyType_Type;
    const meta: Value = if (meta_type == &s.PyType_Type) .none else classValue(b, meta_type) orelse .none;
    return call_mod.prepare(vm, helper, .empty, &.{ name, base, .ref(d), meta }, .none);
}

/// A type's doc without the signature CPython's `__text_signature__` takes from its head.
fn docText(doc: []const u8) []const u8 {
    if (std.mem.indexOf(u8, doc, "\n--\n\n")) |i| return doc[i + 5 ..];
    return doc;
}

extern fn PyType_GenericAlloc(*abi.Type, abi.Ssize) callconv(.c) ?*Object;
extern fn PyType_GenericNew(*abi.Type, ?*Object, ?*Object) callconv(.c) ?*Object;
extern fn PyObject_Free(?*anyopaque) callconv(.c) void;
extern fn PyObject_GenericGetAttr(*Object, *Object) callconv(.c) ?*Object;
extern fn PyObject_GenericSetAttr(*Object, *Object, ?*Object) callconv(.c) c_int;
extern fn PyObject_HashNotImplemented(*Object) callconv(.c) abi.Ssize;
extern fn zembed_instance_dealloc(*Object) callconv(.c) void;
extern fn PyLong_FromUnsignedLong(c_ulong) callconv(.c) ?*Object;
