//! The collector: mark from the machine's roots, assign each live cell its new offset, update
//! every reference, then slide live cells down in heap order. A collection runs only between
//! instructions, so no native holds an offset across it.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");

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
    inline for (.{ "exc", "handled", "tail_callee", "tail_args", "tail_kwargs", "memory_error", "recursion_error" }) |f| visit_value(context, &@field(r, f));
    for (&r.classes) |*c| visit(context, c);
    for (&r.names) |*n| visit(context, n);
    for (&r.chars) |*c| visit(context, c);
    for (&r.scratch) |*s| visit_value(context, s);
    for (vm.extra_roots) |*s| visit_value(context, s);
}

fn markRoot(m: *Marker, offset: *u32) void {
    m.mark(offset.*);
}

fn markRootValue(m: *Marker, v: *Value) void {
    m.markValue(v.*);
}

fn forward(h: *Heap, offset: u32) u32 {
    if (offset == 0) return 0;
    return h.header(offset).forward;
}

fn fixRoot(h: *Heap, offset: *u32) void {
    offset.* = forward(h, offset.*);
}

fn fixRootValue(h: *Heap, v: *Value) void {
    if (v.isRef()) v.* = .ref(forward(h, v.asRef()));
}

/// Clear a live weak cell whose referent no mark reached. Marks are complete by then.
fn clearDead(h: *Heap, cell: u32) void {
    const v = h.field(cell, 0);
    assert(h.kind(cell) == .weakcell);
    if (v.isRef() and h.header(v.asRef()).mark == 0) v.* = .none;
}

pub fn collect(vm: *Vm) void {
    const h = &vm.heap;
    vm.tail_frame = 0;
    var m: Marker = .{ .heap = h, .stack = vm.marks };
    eachRoot(vm, &m, markRoot, markRootValue);
    m.drain();
    // After an overflow, rescan marked cells until no mark is lost.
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
    // Assign new offsets in heap order.
    var to: u32 = Heap.first;
    var off: u32 = Heap.first;
    while (off < h.top) {
        const hd = h.header(off);
        const size = hd.size;
        assert(size >= @sizeOf(heap_mod.Header));
        if (hd.mark != 0) {
            hd.forward = to;
            to += size;
            if (hd.kind == .weakcell) clearDead(h, off);
        }
        off += size;
    }
    // Update references.
    off = Heap.first;
    while (off < h.top) {
        const hd = h.header(off);
        const size = hd.size;
        if (hd.mark != 0) {
            hd.cls = forward(h, hd.cls);
            if (hd.kind.traced()) {
                const all = h.values(off);
                const live: usize = if (hd.kind == .frame) @intCast(all[vm_mod.F.sp].asSmall()) else all.len;
                for (all[0..live]) |*v| if (v.isRef()) {
                    v.* = .ref(forward(h, v.asRef()));
                };
                @memset(all[live..], .empty);
            }
        }
        off += size;
    }
    eachRoot(vm, h, fixRoot, fixRootValue);
    // Slide live cells down.
    off = Heap.first;
    const old_top = h.top;
    while (off < old_top) {
        const hd = h.header(off);
        const size = hd.size;
        if (hd.mark != 0) {
            const dest = hd.forward;
            assert(dest <= off);
            hd.mark = 0;
            hd.forward = 0;
            if (dest != off) std.mem.copyForwards(u8, h.bytes[dest .. dest + size], h.bytes[off .. off + size]);
        }
        off += size;
    }
    h.top = to;
    assert(h.top <= old_top);
    h.relimit();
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
