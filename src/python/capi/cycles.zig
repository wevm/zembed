//! The C API bridge's cycle pass (PY-001, law X3). A list mirror holds references to its
//! items' mirrors, and each mirror's handle roots its guest object, so a cycle through
//! mirrors or C objects keeps itself alive after C drops its last reference from outside.
//! A full collection runs this pass around its mark, as CPython's collector subtracts the
//! references its containers hold from their counts:
//!
//! 1. `begin` tracks every mirror of a guest cell, every C instance and every container C
//!    builds. It subtracts each reference a tracked object holds on another (list, tuple and
//!    dict mirror items, `tp_traverse`, and the twin's reference to its C instance) from the
//!    target's count. An object whose count stays above zero has a reference from outside,
//!    such as C's stack or statics, and is reached. The rest are internal: the counts are
//!    restored, and each internal mirror's handle stops rooting its guest object.
//! 2. `mark` reaches internal objects from the guest's marks and the reached objects: a
//!    mirror whose guest cell is marked, an instance whose twin is marked, and each target of
//!    a reached object. A reached mirror roots its guest object again, and a reached
//!    instance marks its twin, so the twin lives while its instance does. When nothing more is
//!    reached, each unmarked twin of an unreached instance joins the finalizer queue, as the
//!    sweep would queue it, and keeps its instance with all that it reaches. Each mirror
//!    still unreached loses its handle and its entry, so its guest object dies with it.
//! 3. `end` runs after the cells moved. It holds each unreached object, clears its
//!    references (`tp_clear` for an instance), then drops the holds, which frees them.
//!
//! A twin's instance dies only through the twin's finalizer, so a cycle through a twin frees
//! over two collections: the first queues the finalizer, the next frees the rest. The pass
//! takes its arrays from the C heap, and skips the collection when the heap cannot hold them.
const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("../heap.zig");
const abi = @import("abi.zig");
const cast = @import("cast.zig");
const cheap = @import("cheap.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");

const Value = heap_mod.Value;
const Object = abi.Object;
const Bridge = bridge.Bridge;

/// What the pass knows of an object, in its block header's `pad`.
const untracked: u8 = 0;
const unreached: u8 = 1;
const reached: u8 = 2;

/// The pass's arrays in the C heap: every tracked object, and the reached objects whose
/// references wait to be followed.
pub const State = struct {
    tracked: [*]*Object = undefined,
    work: [*]*Object = undefined,
    len: u32 = 0,
    top: u32 = 0,
    /// A pass runs, from `begin` until `end` returns, so a collection inside it skips one.
    active: bool = false,
};

/// What a visit of one reference does to its target.
const Mode = enum { subtract, restore, reach };

/// The context of `visit`, which C's `tp_traverse` passes back unchanged.
const Visit = struct { b: *Bridge, mode: Mode };

const VisitProc = *const fn (?*Object, ?*anyopaque) callconv(.c) c_int;
const Traverse = *const fn (*Object, VisitProc, ?*anyopaque) callconv(.c) c_int;
const Clear = *const fn (*Object) callconv(.c) c_int;

/// The tracked kind of the object at `p`, a block of the C heap, or null for any other block.
fn trackable(b: *const Bridge, p: *anyopaque) ?cheap.Kind {
    assert(b.heap.contains(p));
    const hd = b.heap.header(p);
    assert(hd.used == 1);
    const o: *Object = @ptrCast(@alignCast(p));
    if (hd.flags & cheap.immortal != 0 or convert.isImmortal(o)) return null;
    // A dead instance that its type keeps in a freelist, as Cython's freelists do, has no
    // count, and the pass must not free it a second time.
    if (o.refcnt == 0) return null;
    switch (hd.kind) {
        .mirror => {
            if (hd.handle == 0 or hd.handle >= b.handle_top) return null;
            if (!b.handles[hd.handle].isRef()) return null;
            return .mirror;
        },
        .instance => {
            if (o.ty == null or hd.handle >= b.handle_top) return null;
            return .instance;
        },
        .pending => {
            const shape = convert.shapeOf(hd);
            return if (shape == .tuple or shape == .list) .pending else null;
        },
        else => return null,
    }
}

/// Start a pass before a full collection marks, and return whether it runs.
pub fn begin(b: *Bridge) bool {
    const st = &b.cycles;
    if (st.active) return false;
    var n: u32 = 0;
    var w: cheap.Heap.Walk = .{};
    while (b.heap.step(&w)) |p| {
        if (trackable(b, p) != null) n += 1;
    }
    if (n == 0) return false;
    const raw = b.heap.alloc(@as(usize, n) * 2 * @sizeOf(usize)) orelse return false;
    const all: [*]*Object = @ptrCast(@alignCast(raw));
    st.* = .{ .tracked = all, .work = all + n, .len = 0, .top = 0, .active = true };
    w = .{};
    while (b.heap.step(&w)) |p| {
        if (trackable(b, p) == null) continue;
        b.heap.header(p).pad = unreached;
        st.tracked[st.len] = @ptrCast(@alignCast(p));
        st.len += 1;
    }
    assert(st.len == n);
    const scope = bridge.Scope.enter(b, b.vm);
    defer scope.leave();
    for (st.tracked[0..n]) |o| references(b, o, .subtract);
    for (st.tracked[0..n]) |o| {
        if (o.refcnt > 0) reach(b, o);
    }
    for (st.tracked[0..n]) |o| references(b, o, .restore);
    for (st.tracked[0..n]) |o| unroot(b, o);
    return true;
}

/// Stop an internal mirror's handle from rooting its guest cell for the mark: the handle
/// holds the cell's offset as a small int, which the collector neither marks nor moves.
fn unroot(b: *Bridge, o: *Object) void {
    const hd = b.heap.header(o);
    if (hd.pad != unreached or hd.kind != .mirror) return;
    const v = b.handles[hd.handle];
    assert(v.isRef());
    b.handles[hd.handle] = Value.small(v.asRef()).?;
    assert(b.handles[hd.handle].isSmall());
}

/// The guest offset an internal mirror's handle holds.
fn guestOf(b: *const Bridge, o: *Object) u32 {
    const hd = b.heap.header(o);
    const v = b.handles[hd.handle];
    if (v.isRef()) return v.asRef();
    assert(v.isSmall());
    return @intCast(v.asSmall());
}

/// Reach `o`: a mirror's handle roots its guest cell again, and `o` waits on the work stack
/// for its guest cell to be marked and its references followed. Each object enters once.
fn reach(b: *Bridge, o: *Object) void {
    const st = &b.cycles;
    const hd = b.heap.header(o);
    assert(hd.pad == unreached);
    hd.pad = reached;
    if (hd.kind == .mirror) b.handles[hd.handle] = .ref(guestOf(b, o));
    assert(st.top < st.len);
    st.work[st.top] = o;
    st.top += 1;
}

/// Follow every reference `o` holds on a tracked object, as `mode` asks.
fn references(b: *Bridge, o: *Object, mode: Mode) void {
    var ctx: Visit = .{ .b = b, .mode = mode };
    const hd = b.heap.header(o);
    assert(hd.pad != untracked);
    switch (convert.shapeOf(hd)) {
        .tuple => for (convert.tupleItems(o)) |item| step(&ctx, item),
        .list => for (convert.listItems(o)) |item| step(&ctx, item),
        .dict => {
            const extra = convert.dictExtra(o);
            if (extra.lent) |lent| for (lent[0..extra.lent_len]) |item| step(&ctx, item);
        },
        .plain, .module, .native, .bytearray => {},
    }
    if (hd.kind != .instance) return;
    const ty = o.ty.?;
    if (ty.flags & abi.tpflags_have_gc != 0) if (ty.traverse) |t| {
        _ = cast.call(Traverse, t, .{ o, &visit, @as(?*anyopaque, @ptrCast(&ctx)) });
    };
    // The twin holds one reference to its instance, which the twin's finalizer drops.
    if (mode != .reach and twinOf(b, o) != null) step(&ctx, o);
}

/// The twin of the instance `o`, or null when it has none.
fn twinOf(b: *const Bridge, o: *Object) ?u32 {
    const hd = b.heap.header(o);
    assert(hd.kind == .instance);
    if (hd.handle == 0) return null;
    const weak = b.handles[hd.handle];
    if (!weak.isRef()) return null;
    const t = b.vm.heap.field(weak.asRef(), 0).*;
    return if (t.isRef()) t.asRef() else null;
}

fn visit(target: ?*Object, arg: ?*anyopaque) callconv(.c) c_int {
    const ctx: *Visit = @ptrCast(@alignCast(arg.?));
    step(ctx, target);
    return 0;
}

/// One reference to `target`, which counts only when `target` is tracked.
fn step(ctx: *Visit, target: ?*Object) void {
    const o = target orelse return;
    const b = ctx.b;
    if (!b.heap.contains(o)) return;
    const hd = b.heap.header(o);
    if (hd.pad == untracked) return;
    assert(hd.pad == unreached or hd.pad == reached);
    switch (ctx.mode) {
        .subtract => o.refcnt -= 1,
        .restore => o.refcnt += 1,
        .reach => if (hd.pad == unreached) reach(b, o),
    }
}

/// Reach every internal object that the guest's marks or a reached object keeps, and queue
/// the finalizers of twins that only garbage keeps. `mark` marks a guest cell and `drain`
/// marks all it reaches. Then free the handles of the mirrors left unreached.
pub fn mark(
    b: *Bridge,
    context: anytype,
    comptime markCell: anytype,
    comptime drain: anytype,
) void {
    const st = &b.cycles;
    assert(st.active);
    const scope = bridge.Scope.enter(b, b.vm);
    defer scope.leave();
    var resurrected = false;
    // Each round that goes on reaches at least one more object.
    var rounds: u32 = 0;
    while (rounds <= st.len + 1) : (rounds += 1) {
        follow(b, context, markCell);
        drain(context);
        if (scan(b) != 0) continue;
        if (resurrected) break;
        resurrected = true;
        if (resurrect(b, context, markCell) == 0) break;
    } else unreachable;
    assert(st.top == 0);
    condemn(b);
}

/// Mark the twin of each C instance that a reference besides its twin's holds, in a
/// collection without the pass. Only the pass can tell a reference from outside from one
/// that garbage holds, so until it runs a twin lives while its instance has another holder.
pub fn keepTwins(b: *Bridge, context: anytype, comptime markCell: anytype) void {
    assert(b.heap.top <= b.heap.bytes.len);
    var walk: cheap.Heap.Walk = .{};
    var n: u32 = 0;
    while (b.heap.step(&walk)) |p| : (n += 1) {
        assert(n < b.heap.bytes.len / 32);
        const hd = b.heap.header(p);
        if (hd.kind != .instance or hd.handle == 0) continue;
        const o: *Object = @ptrCast(@alignCast(p));
        if (convert.isImmortal(o) or o.refcnt <= 1) continue;
        if (twinOf(b, o)) |t| markCell(context, t);
    }
}

/// Pop the work stack: mark each reached mirror's guest cell and reach what each holds.
fn follow(b: *Bridge, context: anytype, comptime markCell: anytype) void {
    const st = &b.cycles;
    var steps: u32 = 0;
    while (st.top > 0) : (steps += 1) {
        assert(steps <= st.len);
        st.top -= 1;
        const o = st.work[st.top];
        const hd = b.heap.header(o);
        if (hd.kind == .mirror) markCell(context, b.handles[hd.handle].asRef());
        // A reached instance keeps its twin, since CPython's object stays one object while
        // any reference holds it.
        if (hd.kind == .instance) if (twinOf(b, o)) |t| markCell(context, t);
        references(b, o, .reach);
    }
}

/// Reach each internal mirror whose guest cell is marked and each instance whose twin is,
/// and return how many.
fn scan(b: *Bridge) u32 {
    const st = &b.cycles;
    var found: u32 = 0;
    for (st.tracked[0..st.len]) |o| {
        const hd = b.heap.header(o);
        if (hd.pad != unreached) continue;
        const cell: ?u32 = switch (hd.kind) {
            .mirror => guestOf(b, o),
            .instance => twinOf(b, o),
            else => null,
        };
        const off = cell orelse continue;
        if (b.vm.heap.header(off).mark == 0) continue;
        reach(b, o);
        found += 1;
    }
    assert(found <= st.len);
    return found;
}

/// Queue the finalizer of each unmarked twin of an unreached instance, as the sweep would,
/// and keep it with its instance. A full queue keeps the twin unqueued for a later
/// collection, which `Bridge.deferred` asks for. Returns how many instances it reached.
fn resurrect(b: *Bridge, context: anytype, comptime markCell: anytype) u32 {
    const st = &b.cycles;
    const vm = b.vm;
    var found: u32 = 0;
    for (st.tracked[0..st.len]) |o| {
        const hd = b.heap.header(o);
        if (hd.pad != unreached or hd.kind != .instance or hd.handle == 0) continue;
        if (twinOf(b, o)) |t| {
            const th = vm.heap.header(t);
            assert(th.mark == 0);
            if (th.flags & heap_mod.finalized == 0 and vm.final_len < vm.final_queue.len) {
                th.flags |= heap_mod.finalized;
                vm.final_queue[vm.final_len] = t;
                vm.final_len += 1;
            } else if (th.flags & heap_mod.finalized == 0) b.deferred = true;
            markCell(context, t);
        }
        // An instance with a handle dies only through its twin, so the pass never frees it.
        reach(b, o);
        found += 1;
    }
    assert(found <= st.len);
    return found;
}

/// Free the handle and the entry of each mirror left unreached, so its guest cell dies in
/// this collection. Its block waits for `end`.
fn condemn(b: *Bridge) void {
    const st = &b.cycles;
    for (st.tracked[0..st.len]) |o| {
        const hd = b.heap.header(o);
        if (hd.pad != unreached) continue;
        assert(hd.kind != .instance or hd.handle == 0);
        if (hd.kind != .mirror) continue;
        // A materialized value can share its guest cell with a mirror the table names.
        const id = b.vm.heap.identity(guestOf(b, o));
        if (b.mirrors.get(id) == @as(u64, @intFromPtr(o))) b.mirrors.remove(id);
        b.freeHandle(hd.handle);
        hd.handle = 0;
    }
    assert(st.top == 0);
}

/// End the pass after the cells moved: clear and free the objects it left unreached.
pub fn end(b: *Bridge) void {
    const st = &b.cycles;
    assert(st.active);
    var n: u32 = 0;
    for (st.tracked[0..st.len]) |o| {
        const hd = b.heap.header(o);
        if (hd.pad == unreached) {
            st.tracked[n] = o;
            n += 1;
        }
        hd.pad = untracked;
    }
    release(b, st.tracked[0..n]);
    b.heap.free(@ptrCast(st.tracked));
    st.* = .{};
    assert(!st.active);
}

/// Hold each garbage object, clear the references it holds, then drop the holds. Each
/// object keeps its hold until its own drop, so a free that a clear or a drop sets off never
/// reaches an object still in the list.
fn release(b: *Bridge, garbage: []const *Object) void {
    if (garbage.len == 0) return;
    const scope = bridge.Scope.enter(b, b.vm);
    defer scope.leave();
    const depth = b.depth;
    b.depth += 1;
    for (garbage) |o| convert.incref(o);
    for (garbage) |o| clear(b, o);
    for (garbage) |o| convert.decref(o);
    b.depth = depth;
    assert(b.depth == depth);
}

/// Drop the references `o` holds: a container's items, a dict mirror's lent values, or what
/// an instance's `tp_clear` clears.
fn clear(b: *Bridge, o: *Object) void {
    const hd = b.heap.header(o);
    assert(hd.pad == untracked);
    assert(o.refcnt > 0);
    switch (convert.shapeOf(hd)) {
        .tuple => for (convert.tupleItems(o)) |*item| drop(item),
        .list => {
            for (convert.listItems(o)) |*item| drop(item);
            @as(*abi.List, @ptrCast(o)).base.size = 0;
        },
        .dict => {
            const extra = convert.dictExtra(o);
            if (extra.lent) |lent| for (lent[0..extra.lent_len]) |*item| drop(item);
            extra.lent_len = 0;
        },
        .plain, .module, .native, .bytearray => {},
    }
    if (hd.kind != .instance) return;
    const ty = o.ty.?;
    if (ty.flags & abi.tpflags_have_gc == 0) return;
    const f = ty.clear orelse return;
    _ = cast.call(Clear, f, .{o});
}

fn drop(slot: *?*Object) void {
    const item = slot.* orelse return;
    assert(item.refcnt != 0);
    slot.* = null;
    convert.decref(item);
}
