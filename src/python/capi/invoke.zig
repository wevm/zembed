//! Calls from guest native cells into C: the callable kinds (`PyMethodDef` conventions,
//! getsets, members, type slots), the conversion of a call's arguments into mirrors before C
//! runs, the call itself, and the conversion of its result after. `bridge.call` orders the
//! three so a rerun of the instruction never calls C twice (law X4).
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const call_mod = @import("../call.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const num = @import("../num.zig");
const object = @import("../object.zig");
const abi = @import("abi.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const api = @import("api.zig");
const cast = @import("cast.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Args = call_mod.Args;
const Bridge = bridge.Bridge;

pub const Kind = enum(u8) { function, getter, setter, member_get, member_set, new, init, finalize, slot };

/// The type slots guest dunders call, each with its C signature.
pub const Slot = enum(u8) {
    /// `f(self)` returning an object: `tp_repr`, `tp_str`, `tp_iter`, `nb_negative` and kin.
    unary,
    /// `tp_iternext`: NULL with no exception set ends the iteration.
    next,
    hash,
    call,
    richcompare,
    length,
    /// `f(self, other)` returning an object: `mp_subscript`, `nb_add` and kin.
    binary,
    /// A reflected operator: `f(other, self)`.
    binary_r,
    ternary,
    ternary_r,
    /// `sq_item` with a guest index, made positive by `sq_length` as CPython's wrapper does.
    item,
    setitem,
    delitem,
    set_seq_item,
    del_seq_item,
    contains,
    inquiry,
    setattr,
    delattr,
    descr_get,
    descr_set,
    descr_delete,
    /// `bf_getbuffer` behind `__buffer__`: the bridge's export returns a memoryview.
    buffer,
    /// `bf_releasebuffer` behind `__release_buffer__`, which releases that memoryview's export.
    release_buffer,
};

pub const Callable = struct {
    kind: Kind,
    slot: Slot = .unary,
    /// A rich comparison's operator.
    op: c_int = 0,
    flags: c_int = 0,
    func: ?*const anyopaque = null,
    /// The type that defines the callable, or null for a module function.
    ty: ?*abi.Type = null,
    /// A getset's closure or a member's definition.
    data: ?*anyopaque = null,
    /// The second function of a slot that needs two, such as `sq_length` for `sq_item`.
    aux: ?*const anyopaque = null,
    /// The definition C registered, a `PyMethodDef` or a `PyGetSetDef`, which the mirror of
    /// the function or descriptor lends C.
    def: ?*anyopaque = null,
    name: [*:0]const u8,
};

/// What C returned: an object, or an integer for the slots that return one. `err` marks a
/// failure by the slot's convention.
pub const Ret = struct {
    obj: ?*Object = null,
    int: isize = 0,
    is_int: bool = false,
    err: bool = false,

    pub fn failed(r: Ret) bool {
        return r.err or (!r.is_int and r.obj == null);
    }
};

const max_owned = 8;
const inline_args = 16;

/// The arguments of one C call, as mirrors the bridge owns until the call returns.
pub const Frame = struct {
    self: ?*Object = null,
    /// The arguments tuple, or the single argument of `METH_O` and of slots.
    args: ?*Object = null,
    kwargs: ?*Object = null,
    /// A slot's second argument, such as the value of `__setitem__`.
    extra: ?*Object = null,
    index: isize = 0,
    vec: [inline_args]?*Object = @splat(null),
    heap_vec: ?[*]?*Object = null,
    nargs: usize = 0,
    kwnames: ?*Object = null,
    /// The identity of the twin whose finalizer runs.
    twin: u32 = 0,
    owned: [max_owned]?*Object = @splat(null),
    owned_len: u32 = 0,

    fn own(f: *Frame, o: *Object) *Object {
        assert(f.owned_len < max_owned);
        f.owned[f.owned_len] = o;
        f.owned_len += 1;
        return o;
    }

    fn vector(f: *Frame) [*]?*Object {
        return f.heap_vec orelse &f.vec;
    }
};

/// Throw the error the indicator holds after a C heap failure.
fn failC(b: *Bridge) Err {
    const e = b.value(bridge.error_slot);
    b.setValue(bridge.error_slot, .none);
    return b.vm.throw(if (e == .none) b.vm.roots.memory_error else e);
}

fn mirror(b: *Bridge, f: *Frame, v: Value) Err!*Object {
    const o = convert.toC(b, v) orelse return failC(b);
    return f.own(o);
}

/// Convert a call's arguments to mirrors. Guest allocations come first, so a collection
/// they need happens before C runs. Wrong arguments raise here, before C runs.
pub fn prepare(b: *Bridge, c: Callable, a: Args, f: *Frame) Err!void {
    const vm = b.vm;
    switch (c.kind) {
        .function => return prepareFunction(b, c, a, f),
        .getter, .member_get => {
            if (a.count() != 1) return vm.typeError("{s} expects one object", .{std.mem.span(c.name)});
            f.self = try mirror(b, f, a.at(0));
        },
        .finalize => {
            if (a.count() != 1) return vm.typeError("{s} expects one object", .{std.mem.span(c.name)});
            // The twin's own entry in the mirror table names the instance it holds. A twin
            // without one holds no reference, and a new mirror would give C a struct that
            // lacks the instance's fields.
            const twin = a.at(0);
            if (!twin.isRef()) return;
            const id = vm.heap.identity(twin.asRef());
            const addr = b.mirrors.get(id) orelse return;
            const o: *Object = @ptrFromInt(@as(usize, @intCast(addr)));
            convert.incref(o);
            f.self = f.own(o);
            f.twin = id;
        },
        .setter, .member_set => {
            if (a.count() < 1 or a.count() > 2) return vm.typeError("{s} expects an object and a value", .{std.mem.span(c.name)});
            f.self = try mirror(b, f, a.at(0));
            if (a.count() == 2) f.extra = try mirror(b, f, a.at(1));
        },
        .new, .init => {
            if (a.count() < 1) return vm.typeError("{s} needs an argument", .{std.mem.span(c.name)});
            const kw = try kwargsDict(b, a);
            f.self = try mirror(b, f, a.at(0));
            f.args = try argsTuple(b, f, a, 1);
            if (kw != .none) f.kwargs = try mirror(b, f, kw);
        },
        .slot => return prepareSlot(b, c, a, f),
    }
}

/// The keyword arguments as a new guest dict, or None.
fn kwargsDict(b: *Bridge, a: Args) Err!Value {
    if (a.names.len == 0) return .none;
    const vm = b.vm;
    const d = try coll.newDict(vm, @intCast(a.names.len));
    for (a.names, a.kw) |n, v| try coll.dictSet(vm, d.asRef(), n, v);
    return d;
}

/// The positional arguments from `first` on as a tuple C holds.
fn argsTuple(b: *Bridge, f: *Frame, a: Args, first: usize) Err!*Object {
    const n = a.count() - first;
    const t = convert.newTuple(b, @intCast(n), &convert.s.PyTuple_Type, .pending) orelse return failC(b);
    _ = f.own(t);
    for (convert.tupleItems(t), first..) |*slot, i| {
        slot.* = convert.toC(b, a.at(i)) orelse return failC(b);
    }
    return t;
}

fn prepareFunction(b: *Bridge, c: Callable, a: Args, f: *Frame) Err!void {
    const vm = b.vm;
    const name = std.mem.span(c.name);
    const static = c.flags & abi.meth_static != 0;
    if (!static and a.count() == 0) return vm.typeError("{s}() needs an argument", .{name});
    const first: usize = if (static) 0 else 1;
    const n = a.count() - first;
    const conv = c.flags & (abi.meth_varargs | abi.meth_fastcall | abi.meth_noargs | abi.meth_o | abi.meth_keywords);
    if (a.names.len > 0 and c.flags & abi.meth_keywords == 0) {
        return vm.typeError("{s}() takes no keyword arguments", .{name});
    }
    const kw = if (conv == abi.meth_varargs | abi.meth_keywords) try kwargsDict(b, a) else .none;
    if (!static) f.self = try mirror(b, f, a.at(0));
    switch (conv) {
        abi.meth_noargs => if (n != 0) {
            var buf: [256]u8 = undefined;
            return vm.typeError("{s}() takes no arguments ({d} given)", .{ qualName(b, c, a, &buf), n });
        },
        abi.meth_o => {
            var buf: [256]u8 = undefined;
            if (n != 1) return vm.typeError("{s}() takes exactly one argument ({d} given)", .{ qualName(b, c, a, &buf), n });
            f.args = try mirror(b, f, a.at(first));
        },
        abi.meth_varargs, abi.meth_varargs | abi.meth_keywords => {
            f.args = try argsTuple(b, f, a, first);
            if (kw != .none) f.kwargs = try mirror(b, f, kw);
        },
        abi.meth_fastcall, abi.meth_fastcall | abi.meth_keywords => try fastArgs(b, a, first, f),
        else => return vm.raiseMsg(.SystemError, "a C method has flags the bridge does not support"),
    }
}

/// The name CPython's arity errors print: the type's short name or the module's name, a
/// dot, and the callable's name.
fn qualName(b: *Bridge, c: Callable, a: Args, buf: []u8) []const u8 {
    const name = std.mem.span(c.name);
    const prefix = blk: {
        if (c.ty) |ty| {
            const full = std.mem.span(ty.name);
            const dot = std.mem.lastIndexOfScalar(u8, full, '.');
            break :blk if (dot) |i| full[i + 1 ..] else full;
        }
        const vm = b.vm;
        if (a.count() == 0 or !a.at(0).isRef() or vm.heap.kind(a.at(0).asRef()) != .module) return name;
        const d = object.moduleDict(vm, a.at(0).asRef());
        const m = coll.dictGetAny(vm, d, vm.name(.__name__)) catch return name;
        const v = m orelse return name;
        if (!text.isStr(vm, v)) return name;
        break :blk text.slice(vm, v);
    };
    return std.fmt.bufPrint(buf, "{s}.{s}", .{ prefix, name }) catch name;
}

/// The positional and keyword values of a fastcall in one vector, and the keyword names.
fn fastArgs(b: *Bridge, a: Args, first: usize, f: *Frame) Err!void {
    const n = a.count() - first;
    const total = n + a.names.len;
    if (total > inline_args) {
        const raw = b.heap.alloc(total * @sizeOf(usize)) orelse return failC(b);
        f.heap_vec = @ptrCast(raw);
        @memset(f.heap_vec.?[0..total], null);
    }
    const vec = f.vector();
    f.nargs = n;
    for (0..n) |i| vec[i] = convert.toC(b, a.at(first + i)) orelse return failC(b);
    if (a.names.len == 0) return;
    for (a.kw, 0..) |v, i| vec[n + i] = convert.toC(b, v) orelse return failC(b);
    const names = convert.newTuple(b, @intCast(a.names.len), &convert.s.PyTuple_Type, .pending) orelse
        return failC(b);
    f.kwnames = f.own(names);
    for (convert.tupleItems(names), a.names) |*slot, nv| {
        slot.* = convert.toC(b, nv) orelse return failC(b);
    }
}

/// The count of arguments after the receiver each slot takes, as a range.
fn slotArity(s: Slot) [2]usize {
    return switch (s) {
        .unary, .next, .hash, .length, .inquiry => .{ 0, 0 },
        .call => .{ 0, std.math.maxInt(usize) },
        .binary, .binary_r, .richcompare, .item, .delitem, .del_seq_item, .contains, .delattr, .descr_delete => .{ 1, 1 },
        .buffer, .release_buffer => .{ 1, 1 },
        .setitem, .set_seq_item, .setattr, .descr_set => .{ 2, 2 },
        .ternary, .ternary_r => .{ 1, 2 },
        .descr_get => .{ 1, 2 },
    };
}

fn prepareSlot(b: *Bridge, c: Callable, a: Args, f: *Frame) Err!void {
    const vm = b.vm;
    if (a.count() == 0) return vm.typeError("{s} needs an argument", .{std.mem.span(c.name)});
    const n = a.count() - 1;
    const arity = slotArity(c.slot);
    if (c.slot != .call and (n < arity[0] or n > arity[1])) {
        return vm.typeError("expected {d} argument{s}, got {d}", .{ arity[0], if (arity[0] == 1) "" else "s", n });
    }
    if (c.slot == .call) {
        const kw = try kwargsDict(b, a);
        f.self = try mirror(b, f, a.at(0));
        f.args = try argsTuple(b, f, a, 1);
        if (kw != .none) f.kwargs = try mirror(b, f, kw);
        return;
    }
    if (c.slot == .item or c.slot == .set_seq_item or c.slot == .del_seq_item) {
        const i = num.toI64(vm, a.at(1)) orelse
            return vm.typeError("sequence index must be integer, not '{s}'", .{@import("../object.zig").typeName(vm, a.at(1))});
        f.index = std.math.cast(isize, i) orelse
            return vm.raiseMsg(.IndexError, "cannot fit 'int' into an index-sized integer");
    }
    f.self = try mirror(b, f, a.at(0));
    if (n >= 1) f.args = try mirror(b, f, a.at(1));
    if (n >= 2) f.extra = try mirror(b, f, a.at(2));
}

pub fn release(b: *Bridge, f: *Frame) void {
    // The keyword names are among the owned objects, so their count comes first.
    const count = f.nargs + kwCount(f);
    for (f.owned[0..f.owned_len]) |o| convert.decref(o.?);
    const vec = f.vector();
    for (vec[0..count]) |o| if (o) |p| convert.decref(p);
    if (f.heap_vec) |v| b.heap.free(@ptrCast(v));
    f.* = .{};
}

fn kwCount(f: *const Frame) usize {
    const names = f.kwnames orelse return 0;
    return convert.tupleItems(names).len;
}

extern fn zembed_buffer_export(exporter: *Object, flags: *Object) callconv(.c) ?*Object;
extern fn zembed_buffer_release(exporter: *Object, view: *Object) callconv(.c) ?*Object;

const ObjFn1 = *const fn (?*Object) callconv(.c) ?*Object;
const ObjFn2 = *const fn (?*Object, ?*Object) callconv(.c) ?*Object;
const ObjFn3 = *const fn (?*Object, ?*Object, ?*Object) callconv(.c) ?*Object;
const IntFn1 = *const fn (?*Object) callconv(.c) isize;
const CIntFn1 = *const fn (?*Object) callconv(.c) c_int;
const CIntFn2 = *const fn (?*Object, ?*Object) callconv(.c) c_int;
const CIntFn3 = *const fn (?*Object, ?*Object, ?*Object) callconv(.c) c_int;

fn orNull(o: ?*Object) ?*Object {
    return if (o == convert.none()) null else o;
}

fn obj(o: ?*Object) Ret {
    return .{ .obj = o };
}

fn int(i: isize) Ret {
    return .{ .int = i, .is_int = true, .err = i < 0 };
}

/// The tp_new that makes an instance of `sub`: its solid base's, the nearest type in its chain
/// of bases that no Python class mirrors. CPython's type call takes the tp_new a class
/// inherits from that base, whichever C base's `__new__` comes first in its MRO. pandas'
/// MultiIndexUIntEngine lists BaseMultiIndexCodesEngine first and takes UInt64Engine's layout,
/// whose tp_new alone sets the vtable that its `__init__` calls through.
fn newOf(b: *Bridge, c: Callable, sub: *Object) *const anyopaque {
    const meta = sub.ty orelse return c.func.?;
    if (meta.flags & abi.tpflags_type_subclass == 0) return c.func.?;
    var t: *abi.Type = @ptrCast(@alignCast(sub));
    var steps: u32 = 0;
    while (b.heap.contains(t) and b.heap.header(t).kind == .mirror) : (steps += 1) {
        assert(steps < 1024);
        t = t.base_type orelse return c.func.?;
    }
    if (t == &convert.s.PyBaseObject_Type) return c.func.?;
    const new = t.new orelse return c.func.?;
    assert(c.kind == .new);
    return @ptrCast(new);
}

/// Call C once with the prepared frame.
pub fn run(b: *Bridge, c: Callable, f: *Frame) Ret {
    return switch (c.kind) {
        .function => runFunction(c, f),
        .getter => obj(cast.call(*const fn (?*Object, ?*anyopaque) callconv(.c) ?*Object, c.func.?, .{ f.self, c.data })),
        .setter => int(cast.call(*const fn (?*Object, ?*Object, ?*anyopaque) callconv(.c) c_int, c.func.?, .{ f.self, f.extra, c.data })),
        .member_get => obj(api.memberGet(b, f.self.?, @ptrCast(@alignCast(c.data.?)))),
        .member_set => int(api.memberSet(b, f.self.?, @ptrCast(@alignCast(c.data.?)), f.extra)),
        .new => obj(cast.call(ObjFn3, newOf(b, c, f.self.?), .{ f.self, f.args, f.kwargs })),
        .init => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, f.kwargs })),
        .finalize => blk: {
            if (f.self) |o| api.dropTwin(b, o, f.twin);
            break :blk .{ .obj = convert.none() };
        },
        .slot => runSlot(c, f),
    };
}

fn runFunction(c: Callable, f: *Frame) Ret {
    const vec = f.vector();
    const conv = c.flags & (abi.meth_varargs | abi.meth_fastcall | abi.meth_noargs | abi.meth_o | abi.meth_keywords);
    return obj(switch (conv) {
        abi.meth_noargs, abi.meth_o, abi.meth_varargs => cast.call(ObjFn2, c.func.?, .{ f.self, f.args }),
        abi.meth_varargs | abi.meth_keywords => cast.call(ObjFn3, c.func.?, .{ f.self, f.args, f.kwargs }),
        abi.meth_fastcall => cast.call(*const fn (?*Object, [*]?*Object, isize) callconv(.c) ?*Object, c.func.?, .{ f.self, vec, @as(isize, @intCast(f.nargs)) }),
        abi.meth_fastcall | abi.meth_keywords => cast.call(*const fn (?*Object, [*]?*Object, isize, ?*Object) callconv(.c) ?*Object, c.func.?, .{ f.self, vec, @as(isize, @intCast(f.nargs)), f.kwnames }),
        else => unreachable,
    });
}

fn runSlot(c: Callable, f: *Frame) Ret {
    return switch (c.slot) {
        .unary, .next => obj(cast.call(ObjFn1, c.func.?, .{f.self})),
        .hash => blk: {
            const h = cast.call(IntFn1, c.func.?, .{f.self});
            break :blk .{ .int = h, .is_int = true, .err = h == -1 };
        },
        .length => int(cast.call(IntFn1, c.func.?, .{f.self})),
        .call => obj(cast.call(ObjFn3, c.func.?, .{ f.self, f.args, f.kwargs })),
        .richcompare => obj(cast.call(*const fn (?*Object, ?*Object, c_int) callconv(.c) ?*Object, c.func.?, .{ f.self, f.args, c.op })),
        .binary => obj(cast.call(ObjFn2, c.func.?, .{ f.self, f.args })),
        .binary_r => obj(cast.call(ObjFn2, c.func.?, .{ f.args, f.self })),
        .ternary => obj(cast.call(ObjFn3, c.func.?, .{ f.self, f.args, f.extra orelse convert.none() })),
        .ternary_r => obj(cast.call(ObjFn3, c.func.?, .{ f.args, f.self, f.extra orelse convert.none() })),
        .item => blk: {
            var i = f.index;
            if (i < 0 and c.aux != null) {
                const n = cast.call(IntFn1, c.aux.?, .{f.self});
                if (n < 0) break :blk .{ .err = true };
                i += n;
            }
            break :blk obj(cast.call(*const fn (?*Object, isize) callconv(.c) ?*Object, c.func.?, .{ f.self, i }));
        },
        .setitem => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, f.extra })),
        .delitem => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, null })),
        .set_seq_item => int(cast.call(*const fn (?*Object, isize, ?*Object) callconv(.c) c_int, c.func.?, .{ f.self, f.index, f.extra })),
        .del_seq_item => int(cast.call(*const fn (?*Object, isize, ?*Object) callconv(.c) c_int, c.func.?, .{ f.self, f.index, null })),
        .contains => int(cast.call(CIntFn2, c.func.?, .{ f.self, f.args })),
        .inquiry => int(cast.call(CIntFn1, c.func.?, .{f.self})),
        .setattr => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, f.extra })),
        .delattr => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, null })),
        // `__get__` passes None as NULL, as CPython's wrapper does for `tp_descr_get`.
        .descr_get => obj(cast.call(ObjFn3, c.func.?, .{ f.self, orNull(f.args), orNull(f.extra) })),
        .descr_set => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, f.extra })),
        .descr_delete => int(cast.call(CIntFn3, c.func.?, .{ f.self, f.args, null })),
        .buffer => obj(zembed_buffer_export(f.self.?, f.args.?)),
        .release_buffer => obj(zembed_buffer_release(f.self.?, f.args.?)),
    };
}

/// The guest value of a C call's result, for the callable `k` (an extension's init when
/// `k` is past the callables).
pub fn toGuest(b: *Bridge, k: u32, r: Ret) Err!Value {
    if (k >= b.callable_len) return convert.fromC(b, r.obj.?);
    const c = b.callables[k];
    return switch (c.kind) {
        .function, .getter, .member_get, .new => convert.fromC(b, r.obj.?),
        .setter, .member_set, .init, .finalize => .none,
        .slot => switch (c.slot) {
            .hash, .length => num.fromI64(b.vm, r.int),
            .contains, .inquiry => .boolean(r.int != 0),
            .setitem, .delitem, .set_seq_item, .del_seq_item, .setattr, .delattr, .descr_set, .descr_delete => .none,
            else => convert.fromC(b, r.obj.?),
        },
    };
}

comptime {
    assert(@sizeOf(Frame) < 512);
    _ = text;
}
