//! The collector: mark from the machine's roots, assign each live cell its new offset, update
//! every reference, then slide live cells down in heap order. A collection runs only between
//! instructions, so no native holds an offset across it.
//!
//! Only the first pass, the sweep, reads every cell. It links each run of dead cells to the
//! live cell after it, so the later passes read live cells and one header per run of garbage.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");

const object = @import("object.zig");
const coll = @import("coll.zig");
const call_mod = @import("call.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Heap = heap_mod.Heap;

const Marker = struct {
    heap: *Heap,
    stack: []u32,
    len: u32 = 0,
    overflow: bool = false,

    fn mark(m: *Marker, offset: u32) void {
        if (offset == 0) return;
        const hd = m.heap.header(offset);
        if (hd.mark != 0) return;
        hd.mark = 1;
        if (m.len == m.stack.len) {
            m.overflow = true;
            return;
        }
        m.stack[m.len] = offset;
        m.len += 1;
    }

    fn markValue(m: *Marker, v: Value) void {
        if (v.isRef()) m.mark(v.asRef());
    }

    fn scan(m: *Marker, offset: u32) void {
        const hd = m.heap.header(offset);
        m.mark(hd.cls);
        if (!hd.kind.traced() or hd.kind == .weakcell) return;
        const all = m.heap.values(offset);
        // A frame's slots above its stack pointer hold popped values, which are garbage.
        const live = if (hd.kind == .frame) all[0..@intCast(all[vm_mod.F.sp].asSmall())] else all;
        for (live) |v| m.markValue(v);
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
    inline for (.{ "exc", "handled", "tail_callee", "tail_args", "tail_kwargs", "memory_error", "recursion_error", "switch_save", "switch_load", "preempt_fn", "preempt_globals", "alarm_fn" }) |f| visit_value(context, &@field(r, f));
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

/// The outcome of the sweep. Every cell below `fixed` is live and keeps its offset, so a
/// reference below it needs no lookup, and the slide starts there.
const Plan = struct {
    heap: *Heap,
    to: u32,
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
/// the cells below `fixed` are live though their marks are already cleared.
fn clearDead(p: *const Plan, cell: u32) void {
    const v = p.heap.field(cell, 0);
    assert(p.heap.kind(cell) == .weakcell);
    if (!v.isRef() or v.asRef() < p.fixed) return;
    if (p.heap.header(v.asRef()).mark == 0) v.* = .none;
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

pub fn collect(vm: *Vm) void {
    const h = &vm.heap;
    // Cells move, so cached class lookups name stale offsets.
    vm.attr_epoch +%= 1;
    vm.move_epoch +%= 1;
    vm.tail_frame = 0;
    var m: Marker = .{ .heap = h, .stack = vm.marks };
    eachRoot(vm, &m, markRoot, markRootValue);
    markAll(h, &m);
    var plan = sweep(vm, &m);
    // A resurrection can mark cells the sweep passed as dead, so offsets are assigned again
    // and the later passes walk every cell.
    if (!plan.skips) plan.to = assignForward(h);
    fixReferences(&plan);
    eachRoot(vm, &plan, fixRoot, fixRootValue);
    const old_top = h.top;
    slide(&plan);
    h.top = plan.to;
    assert(h.top <= old_top);
    h.relimit();
    // Lookups during the collection cached offsets from before the slide.
    vm.attr_epoch +%= 1;
    vm.move_epoch +%= 1;
}

/// Walk every cell once in heap order: queue each unreachable object that needs a finalizer
/// and keep it alive with all it reaches, assign each live cell its new offset, and link
/// each run of dead cells to the live cell after it. A full queue leaves the rest for a
/// later collection.
fn sweep(vm: *Vm, m: *Marker) Plan {
    const h = &vm.heap;
    var finder: Finder = .{};
    var resurrected = false;
    var to: u32 = Heap.first;
    var run: u32 = 0;
    var fixed: ?u32 = null;
    var off: u32 = Heap.first;
    while (off < h.top) {
        const hd = h.header(off);
        const size = hd.size;
        assert(size >= @sizeOf(heap_mod.Header));
        if (hd.mark == 0 and vm.final_len < vm.final_queue.len and finder.needs(vm, off)) {
            hd.flags |= heap_mod.finalized;
            vm.final_queue[vm.final_len] = off;
            vm.final_len += 1;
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
    if (resurrected) return .{ .heap = h, .to = to, .fixed = Heap.first, .skips = false };
    return .{ .heap = h, .to = to, .fixed = fixed orelse h.top, .skips = true };
}

/// Assign new offsets in heap order to the marked cells, and return the new top.
fn assignForward(h: *Heap) u32 {
    var to: u32 = Heap.first;
    var off: u32 = Heap.first;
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
    var off: u32 = Heap.first;
    while (off < h.top) {
        const hd = h.header(off);
        if (hd.mark == 0) {
            off = skipDead(h, off, p.skips);
            continue;
        }
        if (hd.cls != 0) hd.cls = forward(p, hd.cls);
        if (hd.kind == .weakcell) clearDead(p, off);
        if (hd.kind.traced()) {
            const all = h.values(off);
            const live: usize = if (hd.kind == .frame) @intCast(all[vm_mod.F.sp].asSmall()) else all.len;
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
        if (dest != off) std.mem.copyForwards(u8, h.bytes[dest .. dest + size], h.bytes[off .. off + size]);
        off += size;
    }
    assert(off == top);
}

/// Drain the mark stack, and after an overflow rescan marked cells until no mark is lost.
fn markAll(h: *Heap, m: *Marker) void {
    m.drain();
    var rounds: u32 = 0;
    while (m.overflow and rounds < 1 << 20) : (rounds += 1) {
        m.overflow = false;
        var off: u32 = Heap.first;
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
        if (hd.kind == .generator) return suspendedInTry(vm, off) or hookedOpen(vm, off);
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

/// Check the heap's structure: cells tile the heap and every reference points at a cell.
/// Returns false on the first broken cell. For the simulation and tests.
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
        if (!hd.kind.traced()) continue;
        for (h.values(off)) |v| if (v.isRef() and !inHeap(h, v.asRef())) return false;
    }
    return cells > 0;
}

fn inHeap(h: *const Heap, offset: u32) bool {
    return offset >= Heap.first and offset < h.top and offset % 8 == 0;
}
