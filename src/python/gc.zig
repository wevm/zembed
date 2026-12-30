//! The collector: mark from the machine's roots, assign each live cell its new offset, update
//! every reference, then slide live cells down in heap order. A collection runs only between
//! instructions, so no native holds an offset across it.
//!
//! Only the first pass, the sweep, reads every cell. It links each run of dead cells to the
//! live cell after it, so the later passes read live cells and one header per run of garbage.
//!
//! A minor collection treats the cells below `Heap.old` as live roots that keep their
//! offsets. It reads them once in heap order, marks the young cells they refer to and records
//! those slots, then marks, sweeps and slides only the young cells. A cell becomes old when it
//! survives its second collection, so a temporary that is live at one collection dies young.
//! A full collection runs when a retry follows a collection, when `gc.collect()` asks for
//! one, and when old cells fill half the room the last full collection left, so an old cell
//! that dies lives at most until the next full collection.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");

const object = @import("object.zig");
const coll = @import("coll.zig");
const call_mod = @import("call.zig");
const capi = @import("capi/capi.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Heap = heap_mod.Heap;

/// The mark stack grows up from the start of `stack`, and the slots a minor collection
/// records grow down from its end.
const Marker = struct {
    heap: *Heap,
    stack: []u32,
    /// Cells below it are old: a minor collection neither marks nor moves them.
    floor: u32 = Heap.first,
    len: u32 = 0,
    overflow: bool = false,
    /// Recorded slots at the end of `stack`, each the byte offset of an old value that refers
    /// to a young cell, with `weak_slot` set for a weak cell's referent. With `class_slot`
    /// set, it is an old cell whose class is young, as `__class__` assignment can leave it.
    /// With `link_slot` set, it is an old string view whose buffer is young.
    slots: u32 = 0,
    /// A slot found no room, so the fix pass reads every old cell instead.
    slots_lost: bool = false,

    fn mark(m: *Marker, offset: u32) void {
        if (offset < m.floor) return;
        const hd = m.heap.header(offset);
        if (hd.mark != 0) return;
        hd.mark = 1;
        if (m.len + m.slots == m.stack.len) {
            m.overflow = true;
            return;
        }
        m.stack[m.len] = offset;
        m.len += 1;
    }

    fn record(m: *Marker, slot: u32, tag: u32) void {
        assert(slot % 8 == 0);
        assert(tag <= link_slot);
        // Slots take at most half the stack, so marking keeps room to make progress.
        if (m.len + m.slots == m.stack.len or m.slots >= m.stack.len / 2) {
            m.slots_lost = true;
            return;
        }
        m.slots += 1;
        m.stack[m.stack.len - m.slots] = slot | tag;
        assert(m.len + m.slots <= m.stack.len);
    }

    fn markValue(m: *Marker, v: Value) void {
        if (v.isRef()) m.mark(v.asRef());
    }

    fn scan(m: *Marker, offset: u32) void {
        const hd = m.heap.header(offset);
        m.mark(hd.cls);
        // A string view keeps its buffer, and every other cell's link is 0.
        m.mark(hd.link);
        if (!hd.kind.traced() or hd.kind == .weakcell) return;
        const all = m.heap.values(offset);
        for (all[0..liveCount(hd, all)]) |v| m.markValue(v);
    }

    fn drain(m: *Marker) void {
        while (m.len > 0) {
            m.len -= 1;
            m.scan(m.stack[m.len]);
        }
    }
};

fn eachRoot(vm: *Vm, context: anytype, comptime visit: fn (@TypeOf(context), *u32) void, comptime visit_value: fn (@TypeOf(context), *Value) void) void {
    const r = &vm.roots;
    inline for (.{ "frame", "builtins", "modules", "interned", "prelude", "empty_tuple", "sys", "empty_str" }) |f| visit(context, &@field(r, f));
    inline for (.{ "native", "exc", "handled", "tail_callee", "tail_args", "tail_kwargs", "memory_error", "recursion_error", "switch_save", "switch_load", "preempt_fn", "preempt_globals", "alarm_fn" }) |f| visit_value(context, &@field(r, f));
    for (&r.classes) |*c| visit(context, c);
    for (&r.names) |*n| visit(context, n);
    for (&r.chars) |*c| visit(context, c);
    for (&r.scratch) |*s| visit_value(context, s);
    for (vm.extra_roots) |*s| visit_value(context, s);
    for (vm.final_queue[0..vm.final_len]) |*f| visit(context, f);
}

fn markRoot(m: *Marker, offset: *u32) void {
    m.mark(offset.*);
}

fn markRootValue(m: *Marker, v: *Value) void {
    m.markValue(v.*);
}

fn markCell(m: *Marker, offset: u32) void {
    assert(offset != 0);
    m.mark(offset);
}

fn markReached(m: *Marker) void {
    markAll(m.heap, m);
}

/// The count of a traced cell's values that hold live data. A frame's slots above its stack
/// pointer hold popped values, which are garbage.
fn liveCount(hd: *const heap_mod.Header, all: []const Value) usize {
    assert(hd.kind.traced());
    if (hd.kind != .frame) return all.len;
    const sp: usize = @intCast(all[vm_mod.F.sp].asSmall());
    assert(sp <= all.len);
    return sp;
}

const weak_slot: u32 = 1;
const class_slot: u32 = 2;
const link_slot: u32 = 4;

/// The outcome of the sweep. Every cell below `fixed` is live and keeps its offset, so a
/// reference below it needs no lookup, and the slide starts there. The passes start at
/// `start`, the first young cell.
const Plan = struct {
    heap: *Heap,
    vm: *Vm,
    start: u32,
    to: u32,
    /// The new offset of the first cell allocated after the last collection: the cells below
    /// it have survived two collections and become old.
    old: u32,
    fixed: u32,
    skips: bool,
};

fn forward(p: *const Plan, offset: u32) u32 {
    if (offset < p.fixed) return offset;
    return p.heap.header(offset).forward;
}

fn fixRoot(p: *const Plan, offset: *u32) void {
    if (offset.* != 0) offset.* = forward(p, offset.*);
}

fn fixRootValue(p: *const Plan, v: *Value) void {
    if (v.isRef()) v.* = .ref(forward(p, v.asRef()));
}

/// Clear a live weak cell whose referent no mark reached. Marks are complete by then, and
/// the cells below `fixed` are live though their marks are already cleared. The twin of a C
/// instance that waits for its finalizer counts as dead too, below `fixed` as well, since
/// the cycle pass queues it unknown to the sweep. Its finalizer releases the instance, as
/// CPython clears an object's weak references before its finalizer runs.
fn clearDead(p: *const Plan, cell: u32) void {
    const v = p.heap.field(cell, 0);
    assert(p.heap.kind(cell) == .weakcell);
    if (!v.isRef()) return;
    const hd = p.heap.header(v.asRef());
    if (capi.enabled and hd.flags & heap_mod.finalized != 0 and capi.isTwin(p.vm, v.asRef())) {
        v.* = .none;
        return;
    }
    if (v.asRef() < p.fixed) return;
    if (hd.mark == 0) v.* = .none;
}

/// The offset of the cell after a dead cell at `off`. After a sweep that resurrected
/// nothing, the first dead cell of each run of dead cells holds in `forward` the offset of
/// the next live cell, so the later passes step over a whole run of garbage at once.
inline fn skipDead(h: *const Heap, off: u32, skips: bool) u32 {
    const hd = h.header(off);
    assert(hd.mark == 0);
    const next = if (skips) hd.forward else off + hd.size;
    assert(next > off);
    return next;
}

/// Collect at an allocation failure. `pressure` asks for a full collection: a retry that
/// failed after a collection, or a call of `gc.collect()`.
pub fn collectFor(vm: *Vm, pressure: bool) void {
    const h = &vm.heap;
    // A minor collection cannot make room for an allocation of half the room.
    if (pressure or h.full_due or h.old <= Heap.first or h.wanted > h.room / 2) return collect(vm);
    collectCells(vm, true);
    h.minor = true;
    // A minor collection that left too little room for the refused allocation gives way to a
    // full one, so the retry finds the room that a full collection alone leaves.
    if (h.free() < h.wanted) return collect(vm);
    h.wanted = 0;
    // Survivors that fill half the room of the last full collection call for the next one.
    h.full_due = h.free() < h.room / 2;
    assert(h.old <= h.top);
}

/// A full collection, which moves and frees every cell.
pub fn collect(vm: *Vm) void {
    const h = &vm.heap;
    collectCells(vm, false);
    h.minor = false;
    h.old = h.top;
    h.relimit();
    h.room = h.free();
    h.full_due = false;
    assert(h.old == h.top);
}

fn collectCells(vm: *Vm, minor: bool) void {
    const h = &vm.heap;
    if (capi.enabled) capi.beforeCollect(vm, minor);
    // Cells move, so cached class lookups name stale offsets.
    vm.attr_epoch +%= 1;
    vm.move_epoch +%= 1;
    vm.tail_frame = 0;
    // The kept frames are garbage, which this collection frees or, below `old`, keeps dead.
    h.frames = @splat(0);
    var m: Marker = .{ .heap = h, .stack = vm.marks };
    if (minor) m.floor = scanOld(h, &m);
    // A full collection frees cycles through C API mirrors and C objects (law X3).
    const cycles = capi.enabled and !minor and capi.beginCycles(vm);
    eachRoot(vm, &m, markRoot, markRootValue);
    markAll(h, &m);
    if (cycles) capi.markCycles(vm, &m, markCell, markReached) else if (capi.enabled) {
        capi.keepTwins(vm, &m, markCell, markReached);
    }
    var plan = sweep(vm, &m);
    // A resurrection can mark cells the sweep passed as dead, so offsets are assigned again
    // and the later passes walk every cell.
    if (!plan.skips) plan.to = assignForward(h, plan.start);
    if (minor and m.slots_lost) fixOld(&plan) else fixSlots(&plan, &m);
    fixReferences(&plan);
    eachRoot(vm, &plan, fixRoot, fixRootValue);
    const old_top = h.top;
    slide(&plan);
    h.top = plan.to;
    h.old = plan.old;
    h.aged = plan.to;
    assert(h.top <= old_top);
    // Lookups during the collection cached offsets from before the slide.
    vm.attr_epoch +%= 1;
    vm.move_epoch +%= 1;
    if (cycles) capi.endCycles(vm);
}

/// Read each old cell once as a root: mark the young cells it refers to and record their
/// slots. A weak cell's referent is recorded, not marked. Popped frame slots are emptied, as
/// the fix pass empties them in a full collection. Returns the first young offset, which a
/// cell allocated over a reclaimed frame can push past `Heap.old`.
fn scanOld(h: *Heap, m: *Marker) u32 {
    m.floor = h.old;
    var off: u32 = Heap.first;
    while (off < m.floor and off < h.top) {
        const hd = h.header(off);
        if (hd.cls >= m.floor) {
            m.mark(hd.cls);
            m.record(off, class_slot);
        }
        // A string view's buffer can be younger than the view.
        if (hd.link >= m.floor) {
            m.mark(hd.link);
            m.record(off, link_slot);
        }
        if (hd.kind.traced()) {
            const all = h.values(off);
            const live = liveCount(hd, all);
            @memset(all[live..], .empty);
            const weak = hd.kind == .weakcell;
            for (all[0..live], 0..) |v, i| {
                if (!v.isRef() or v.asRef() < m.floor) continue;
                if (!weak) m.mark(v.asRef());
                const slot = off + @sizeOf(heap_mod.Header) + @as(u32, @intCast(i)) * 8;
                m.record(slot, if (weak) weak_slot else 0);
            }
        }
        off += hd.size;
    }
    assert(off >= Heap.first);
    assert(off <= h.top);
    return off;
}

/// Point each recorded old slot at its young referent's new offset, or clear a weak one
/// whose referent died.
fn fixSlots(p: *const Plan, m: *const Marker) void {
    const h = p.heap;
    for (m.stack[m.stack.len - m.slots ..]) |slot| {
        const at = slot & ~(weak_slot | class_slot | link_slot);
        if (slot & class_slot != 0) {
            const hd = h.header(at);
            assert(hd.cls >= p.start);
            hd.cls = forward(p, hd.cls);
            continue;
        }
        if (slot & link_slot != 0) {
            const hd = h.header(at);
            assert(hd.link >= p.start);
            hd.link = forward(p, hd.link);
            continue;
        }
        const v: *Value = @ptrCast(@alignCast(&h.bytes[at]));
        const target = v.asRef();
        assert(target >= p.start);
        if (slot & weak_slot != 0 and h.header(target).mark == 0) {
            v.* = .none;
        } else v.* = .ref(forward(p, target));
    }
}

/// Fix every young reference of the old cells, when the recorded slots overflowed.
fn fixOld(p: *const Plan) void {
    const h = p.heap;
    var off: u32 = Heap.first;
    while (off < p.start) {
        const hd = h.header(off);
        if (hd.cls >= p.start) hd.cls = forward(p, hd.cls);
        if (hd.link >= p.start) hd.link = forward(p, hd.link);
        if (hd.kind.traced()) {
            const all = h.values(off);
            const live = liveCount(hd, all);
            const weak = hd.kind == .weakcell;
            for (all[0..live]) |*v| if (v.isRef() and v.asRef() >= p.start) {
                if (weak and h.header(v.asRef()).mark == 0) {
                    v.* = .none;
                } else v.* = .ref(forward(p, v.asRef()));
            };
        }
        off += hd.size;
    }
    assert(off == p.start);
}

/// Walk every cell once in heap order: queue each unreachable object that needs a finalizer
/// and keep it alive with all it reaches, assign each live cell its new offset, and link
/// each run of dead cells to the live cell after it. A full queue leaves the rest for a
/// later collection.
fn sweep(vm: *Vm, m: *Marker) Plan {
    const h = &vm.heap;
    const start = m.floor;
    var finder: Finder = .{};
    vm.final_deferred = false;
    var resurrected = false;
    var to: u32 = start;
    var run: u32 = 0;
    var fixed: ?u32 = null;
    var old: ?u32 = null;
    var off: u32 = start;
    while (off < h.top) {
        if (old == null and off >= h.aged) old = to;
        const hd = h.header(off);
        const size = hd.size;
        assert(size >= @sizeOf(heap_mod.Header));
        if (hd.mark == 0 and finder.needs(vm, off)) {
            // A full queue keeps the object alive unqueued, as CPython never frees an object
            // before its finalizer runs.
            if (vm.final_len < vm.final_queue.len) {
                hd.flags |= heap_mod.finalized;
                vm.final_queue[vm.final_len] = off;
                vm.final_len += 1;
            } else vm.final_deferred = true;
            m.mark(off);
            markAll(h, m);
            resurrected = true;
        }
        if (hd.mark != 0) {
            if (run != 0) h.header(run).forward = off;
            run = 0;
            hd.forward = to;
            to += size;
        } else if (run == 0) {
            run = off;
            if (fixed == null) fixed = off;
        }
        off += size;
    }
    if (run != 0) h.header(run).forward = h.top;
    assert(off == h.top);
    assert(to <= h.top);
    // Offsets change when a resurrection assigns them again, so no cell becomes old then.
    var plan: Plan = .{
        .heap = h,
        .vm = vm,
        .start = start,
        .to = to,
        .old = start,
        .fixed = start,
        .skips = false,
    };
    if (resurrected) return plan;
    plan.old = old orelse to;
    plan.fixed = fixed orelse h.top;
    plan.skips = true;
    return plan;
}

/// Assign new offsets in heap order to the marked cells from `start`, and return the new top.
fn assignForward(h: *Heap, start: u32) u32 {
    var to: u32 = start;
    var off: u32 = start;
    while (off < h.top) {
        const hd = h.header(off);
        if (hd.mark != 0) {
            hd.forward = to;
            to += hd.size;
        }
        off += hd.size;
    }
    assert(off == h.top);
    assert(to <= h.top);
    return to;
}

/// Point every reference of each live cell at its referent's new offset, clear dead weak
/// referents, and empty the popped slots of frames. A cell below `fixed` stays where it is,
/// so its mark clears here and the slide skips it.
fn fixReferences(p: *const Plan) void {
    const h = p.heap;
    var off: u32 = p.start;
    while (off < h.top) {
        const hd = h.header(off);
        if (hd.mark == 0) {
            off = skipDead(h, off, p.skips);
            continue;
        }
        if (hd.cls != 0) hd.cls = forward(p, hd.cls);
        if (hd.link != 0) hd.link = forward(p, hd.link);
        if (hd.kind == .weakcell) clearDead(p, off);
        if (hd.kind.traced()) {
            const all = h.values(off);
            const live = liveCount(hd, all);
            for (all[0..live]) |*v| if (v.isRef()) {
                v.* = .ref(forward(p, v.asRef()));
            };
            @memset(all[live..], .empty);
        }
        if (off < p.fixed) {
            assert(hd.forward == off);
            hd.mark = 0;
            hd.forward = 0;
        }
        off += hd.size;
    }
    assert(off == h.top);
}

/// Slide each live cell down to its new offset in heap order and clear its mark. A cell
/// never moves up, so a copy never overwrites a cell the walk has not reached.
fn slide(p: *const Plan) void {
    const h = p.heap;
    var off: u32 = p.fixed;
    const top = h.top;
    // Live cells that sit next to each other move together, so each run of them costs one
    // `@memmove`. A run keeps the distance between its old and new offsets.
    var run_from: u32 = off;
    var run_to: u32 = off;
    var run_len: u32 = 0;
    while (off < top) {
        const hd = h.header(off);
        if (hd.mark == 0) {
            off = skipDead(h, off, p.skips);
            continue;
        }
        const size = hd.size;
        const dest = hd.forward;
        assert(dest <= off);
        hd.mark = 0;
        hd.forward = 0;
        if (run_len != 0 and run_from + run_len == off) {
            // Cells that sat next to each other land next to each other.
            assert(run_to + run_len == dest);
            run_len += size;
        } else {
            moveRun(h, run_to, run_from, run_len);
            run_from = off;
            run_to = dest;
            run_len = size;
        }
        off += size;
    }
    moveRun(h, run_to, run_from, run_len);
    assert(off == top);
}

/// Moves `len` bytes from `from` down to `to`, where the ranges may overlap.
fn moveRun(h: *Heap, to: u32, from: u32, len: u32) void {
    assert(to <= from);
    assert(from + len <= h.top);
    if (len == 0 or to == from) return;
    @memmove(h.bytes[to..][0..len], h.bytes[from..][0..len]);
}

/// Drain the mark stack, and after an overflow rescan marked cells until no mark is lost.
fn markAll(h: *Heap, m: *Marker) void {
    m.drain();
    var rounds: u32 = 0;
    while (m.overflow and rounds < 1 << 20) : (rounds += 1) {
        m.overflow = false;
        var off: u32 = m.floor;
        while (off < h.top) : (off += h.header(off).size) {
            if (h.header(off).mark != 0) {
                m.scan(off);
                m.drain();
            }
        }
    }
    assert(!m.overflow);
    assert(m.len == 0);
}

/// Decides whether an unreachable cell needs a finalizer, with a memo of recent classes.
const Finder = struct {
    memo: [16]Entry = undefined,
    len: u32 = 0,

    const Entry = struct { cls: u32, del: bool };

    fn needs(f: *Finder, vm: *Vm, off: u32) bool {
        const hd = vm.heap.header(off);
        assert(hd.mark == 0);
        if (hd.flags & heap_mod.finalized != 0 or hd.cls == 0) return false;
        if (hd.kind == .generator) return suspendedInTry(vm, off) or hookedOpen(vm, off) or unawaited(vm, off);
        if (object.isBuiltinClass(vm, hd.cls)) return false;
        for (f.memo[0..f.len]) |e| if (e.cls == hd.cls) return e.del;
        const del = definesDel(vm, hd.cls);
        if (f.len < f.memo.len) {
            f.memo[f.len] = .{ .cls = hd.cls, .del = del };
            f.len += 1;
        }
        assert(f.len <= f.memo.len);
        return del;
    }
};

/// Whether a class's MRO defines `__del__`. A lookup that would run Python finds none.
fn definesDel(vm: *Vm, cls: u32) bool {
    if (vm.heap.kind(cls) != .class) return false;
    for (object.mro(vm, cls)) |c| {
        const d = vm.heap.field(c.asRef(), vm_mod.K.dict).asRef();
        const found = coll.dictGet(vm, d, .ref(vm.roots.names[@backingInt(vm_mod.Name.__del__)])) catch return false;
        if (found != null) return true;
    }
    return false;
}

/// Whether a coroutine never started, so its finalizer warns that it was never awaited.
fn unawaited(vm: *Vm, g: u32) bool {
    if (vm.heap.header(g).cls != vm.class(.coroutine)) return false;
    return vm.heap.field(g, call_mod.G.state).* == Value.small(call_mod.created).?;
}

/// Whether an async generator that ran its firstiter hook has not finished.
fn hookedOpen(vm: *Vm, g: u32) bool {
    if (vm.heap.header(g).flags & heap_mod.hooked == 0) return false;
    return vm.heap.field(g, call_mod.G.state).* != Value.small(call_mod.closed).?;
}

/// Whether a generator is suspended inside a `try` or `with` block, so closing it runs code.
fn suspendedInTry(vm: *Vm, g: u32) bool {
    if (vm.heap.field(g, call_mod.G.state).* != Value.small(call_mod.suspended).?) return false;
    const frame = vm.heap.field(g, call_mod.G.frame).*;
    if (!frame.isRef()) return false;
    return vm.frameInt(frame.asRef(), vm_mod.F.bp) > 0;
}

/// Check the heap's structure: cells tile the heap and every live reference points at a cell.
/// A frame's slots above its stack pointer hold popped values, which a collection neither
/// traces nor moves (`liveCount`). Returns false on the first broken cell. For the simulation
/// and tests.
pub fn verify(vm: *Vm) bool {
    const h = &vm.heap;
    var off: u32 = Heap.first;
    var cells: u32 = 0;
    while (off < h.top) {
        const hd = h.header(off);
        if (hd.size < @sizeOf(heap_mod.Header) or hd.size % 8 != 0 or off + hd.size > h.top) return false;
        if (hd.mark != 0 or hd.forward != 0) return false;
        off += hd.size;
        cells += 1;
    }
    if (off != h.top) return false;
    off = Heap.first;
    while (off < h.top) : (off += h.header(off).size) {
        const hd = h.header(off);
        if (hd.cls != 0 and !inHeap(h, hd.cls)) return false;
        if (hd.link != 0 and (hd.kind != .str or !inHeap(h, hd.link))) return false;
        if (hd.link != 0 and h.kind(hd.link) != .raw) return false;
        if (!hd.kind.traced()) continue;
        const all = h.values(off);
        for (all[0..liveCount(hd, all)]) |v| if (v.isRef() and !inHeap(h, v.asRef())) return false;
    }
    return cells > 0;
}

fn inHeap(h: *const Heap, offset: u32) bool {
    return offset >= Heap.first and offset < h.top and offset % 8 == 0;
}
