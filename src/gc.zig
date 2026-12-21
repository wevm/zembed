//! Mark-compact collection of the heap (LISP2 sliding): mark from the roots, give each live
//! cell its new offset in `Header.forward`, rewrite every reference, then slide the cells down
//! in order. A typed array retry can leave one gap before a live store. New buffers can use
//! that space until the next collection. The live cells keep their relative order.
//!
//! It runs only between instructions, where every live value is in a root: the stack, the
//! frames, the realm, the job queue, the pending exception, and `extra_roots`. The mark stack is
//! the caller's fixed `marks` buffer. When it overflows, marking finishes by rescanning the heap
//! for cells marked but not traced, so no input makes it allocate.
//!
//! A WeakMap or WeakSet holds its entries as ephemerons. Marking keeps an entry's value only
//! once its key is live otherwise, repeating until no entry marks more, and then clears the
//! entries whose keys died. A registry uses the same weak table for unregister tokens.
//!
//! `verify` checks the heap's shape: every cell has a known kind and an aligned size inside the
//! heap, and every reference lands on the start of a cell. Stress runs call it after each
//! collection.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const liveness = @import("liveness.zig");
const vm_mod = @import("vm.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Heap = heap_mod.Heap;
const Class = heap_mod.Class;

comptime {
    // `cellShape` reads an object's class as the byte after its header.
    assert(@offsetOf(heap_mod.Object, "class") == 16);
}

const unmarked: u8 = 0;
const marked: u8 = 1;
const traced: u8 = 2;

const Mode = enum { mark, update, check, taint };

/// At image build time, partition a compact heap by reachability from code and strings.
/// Returns how many reached cells stay mutable because they reach an object, which the
/// linked images refuse.
pub fn partitionImage(vm: *Vm, scratch: []u8) u32 {
    const heap = &vm.heap;
    assert(vm.pinned == 0);
    assert(scratch.len == heap.top);
    var ctx: Ctx = .{ .vm = vm, .mode = .mark };
    var at: u32 = 16;
    while (at < heap.top) : (at += heap.header(at).size) {
        const kind = heap.header(at).kind;
        if (kind == .code or kind == .string) ref(&ctx, &at);
    }
    finish(&ctx);
    const mutable = demoteMutable(&ctx);
    var next: u32 = 16;
    // Keep like payloads inside the image codec's 64 KiB search window. Code follows
    // its raw line tables so the image filter can delta encode their positions.
    for ([_]heap_mod.Kind{ .string, .raw, .code, .object }) |group| {
        at = 16;
        while (at < heap.top) : (at += heap.header(at).size) {
            const h = heap.headerMut(at);
            if ((if (h.mark == traced) h.kind else heap_mod.Kind.object) != group) continue;
            h.forward = next;
            next += h.size;
        }
        if (group == .code) std.mem.writeInt(u32, scratch[0..4], next, .little);
    }
    assert(next == heap.top);
    @memset(scratch[4..16], 0);
    ctx.mode = .update;
    roots(&ctx);
    at = 16;
    while (at < heap.top) : (at += heap.header(at).size) {
        const h = heap.headerMut(at);
        fields(&ctx, at);
        h.mark = unmarked;
        @memcpy(scratch[h.forward..][0..h.size], heap.bytes[at..][0..h.size]);
    }
    @memcpy(heap.bytes[0..heap.top], scratch);
    assert(verify(vm));
    return mutable;
}

const Ctx = struct {
    vm: *Vm,
    mode: Mode,
    top: u32 = 0,
    overflow: bool = false,
    bad: u32 = 0,
    /// The first weak table marking met, each linking to the next through its `d`, or 0.
    weak: u32 = 0,
    /// The first Map or Set with enough deleted entries to compact, linked the same way.
    sparse: u32 = 0,
    /// In a check, one bit per 16 bytes of heap, set where a cell starts, when `Vm.marks` has
    /// room for it. Without it a check takes a `traced` mark byte as a cell's start.
    starts: ?[]const u32 = null,
};

pub fn collect(vm: *Vm) void {
    const need = vm.heap.need;
    vm.heap.need = 0;
    // A growable heap under its collection budget grows in place of a collection, so it
    // collects when a heap of its ceiling would. That keeps `collections` and the reuse
    // that depends on it.
    if (need != 0 and vm.heap.top - vm.pinned +| need <= vm.collect_after and
        vm.heap.expand(vm.heap.top +| need)) return;
    compactHeap(vm);
    // After a collection, a growable heap makes room for the failed allocation. It grows
    // toward the next collection's budget only as the cell allocates.
    _ = vm.heap.expand(vm.heap.top +| need);
    assert(vm.heap.need == 0);
    // An out-of-memory error and its stack can stay live in the reserve past `limit`.
    assert(vm.heap.top <= vm.heap.bytes.len);
}

/// One retry loop after failed allocations. A retry can allocate more than once and run
/// short again, so each round asks for room for what the last retry allocated as well.
pub const Retry = struct {
    /// The heap's top when the last retry started, or null before the first collection.
    top: ?u32 = null,

    /// Collects after a failed allocation and returns whether a growable heap now has room
    /// for the retry. The room a retry asks for grows with each round that runs short, and
    /// stops at the heap's ceiling, so a loop that retries while this holds is bounded.
    pub fn round(retry: *Retry, vm: *Vm) bool {
        // A nested collection can lower the top during a retry, so what it allocated
        // saturates at zero.
        if (retry.top) |top| vm.heap.need +|= vm.heap.top -| top;
        const need = vm.heap.need;
        collect(vm);
        retry.top = vm.heap.top;
        assert(vm.heap.need == 0);
        return vm.heap.growth.grow != null and @as(u64, vm.heap.top) + need <= vm.heap.limit;
    }
};

fn compactHeap(vm: *Vm) void {
    var ctx: Ctx = .{ .vm = vm, .mode = .mark };
    vm.mark_top = 0;
    for (vm.frames[0..vm.fp]) |f| {
        liveness.prune(&vm.heap, f.code, f.pc, vm.stack[f.base..vm.sp], vm.marks);
    }
    roots(&ctx);
    finish(&ctx);
    // Each round marks at least one cell or ends, so the rounds are bounded by the heap.
    while (ephemerons(&ctx)) finish(&ctx);
    clearDead(&ctx);
    if (ctx.sparse != 0) compact(&ctx);
    const before = vm.heap.top - vm.pinned;
    vm.buffer_gap = 0;
    const live = forward(vm);
    vm.buffer_request = 0;
    ctx.mode = .update;
    roots(&ctx);
    updateCells(&ctx);
    slide(vm);
    assert(vm.heap.top == live);
    // A rotating live set can keep just over half the heap. Budget one replacement
    // plus a quarter for temporaries. Grow faster only if less than a fifth died.
    const gap = if (vm.buffer_gap == 0) 0 else vm.heap.header(vm.buffer_gap).size;
    const kept = live - vm.pinned - gap;
    const growth = if (kept > before - before / 5) kept *| 4 else kept +| kept / 4;
    vm.collect_after = kept +| @max(growth, Vm.collection_window);
    vm.collections += 1;
    vm.heap.inject_hold = true;
    if (vm.verify_heap) assert(verify(vm));
}

/// Visits every root reference.
fn traceFrames(ctx: *Ctx, frames: []vm_mod.Frame) void {
    for (frames) |*f| {
        ref(ctx, &f.closure);
        ref(ctx, &f.code);
        value(ctx, &f.this);
        value(ctx, &f.rest);
        value(ctx, &f.args);
        value(ctx, &f.new_target);
        ref(ctx, &f.promise);
        ref(ctx, &f.derived);
    }
}

fn roots(ctx: *Ctx) void {
    const vm = ctx.vm;
    for (vm.stack[0..vm.sp]) |*v| value(ctx, v);
    traceFrames(ctx, vm.frames[0..vm.fp]);
    for (vm.agents) |*agent| {
        for (agent.stack) |*v| value(ctx, v);
        traceFrames(ctx, agent.frames);
        value(ctx, &agent.exception);
    }
    value(ctx, &vm.entry);
    inline for (@typeInfo(vm_mod.Realm).@"struct".field_names) |name|
        ref(ctx, &@field(vm.realm, name));
    ref(ctx, &vm.jobs);
    ref(ctx, &vm.pending_derived);
    value(ctx, &vm.exception);
    value(ctx, &vm.current_native);
    for (&vm.extra_roots) |*v| value(ctx, v);
}

fn value(ctx: *Ctx, v: *Value) void {
    // A value from a snapshot may carry any bits, which `tag` asserts against.
    const raw_tag: u16 = @truncate(@backingInt(v.*) >> 32);
    if (ctx.mode == .check and !v.isNumber() and raw_tag > @backingInt(heap_mod.Tag.bigint)) {
        ctx.bad += 1;
        return;
    }
    const t = v.tag() orelse return;
    if (t != .string and t != .object and t != .symbol and t != .bigint) return;
    var at = v.payload();
    // A string, an object, and a symbol always name a cell (`Value.object` asserts it).
    if (ctx.mode == .check and at == 0) {
        ctx.bad += 1;
        return;
    }
    const bad = ctx.bad;
    ref(ctx, &at);
    // A string or a symbol is a string cell, and a BigInt a raw bytes cell. An object value may
    // also hold an engine's own raw or code cell, such as a closure's code in a constant.
    if (ctx.mode == .check and ctx.bad == bad and at != 0 and t == .bigint) {
        const h = ctx.vm.heap.header(at);
        const bytes = @backingInt(heap_mod.RawKind.bytes);
        if (h.kind != .raw or h.flags != bytes or h.len % 4 != 0 or h.pad > 1) ctx.bad += 1;
    } else if (ctx.mode == .check and ctx.bad == bad and at != 0 and t != .object) {
        if (ctx.vm.heap.header(at).kind != .string) ctx.bad += 1;
    }
    if (ctx.mode == .update) v.* = switch (t) {
        .string => Value.string(at),
        .symbol => Value.symbol(at),
        .bigint => Value.bigint(at),
        else => Value.object(at),
    };
}

fn ref(ctx: *Ctx, at: *u32) void {
    if (at.* == 0) return;
    const heap = &ctx.vm.heap;
    switch (ctx.mode) {
        .mark => {
            if (at.* < heap.frozen) return;
            const h = heap.headerMut(at.*);
            if (h.mark != unmarked) return;
            // Only symbols can act as weak keys among leaves. Keep those on the stack
            // so ephemerons detects progress when a value makes another key live.
            if ((h.kind == .string and h.flags & heap_mod.symbol_flag == 0) or
                (h.kind == .raw and h.flags == @backingInt(heap_mod.RawKind.bytes)))
            {
                h.mark = traced;
                return;
            }
            h.mark = marked;
            if (ctx.top < ctx.vm.marks.len) {
                ctx.vm.marks[ctx.top] = at.*;
                ctx.top += 1;
            } else ctx.overflow = true;
        },
        .update => at.* = heap.header(at.*).forward,
        .check => {
            const ok = at.* % 16 == 0 and at.* >= 16 and at.* < heap.top and cellStart(ctx, at.*);
            if (!ok) ctx.bad += 1;
        },
        .taint => if (heap.header(at.*).mark != traced) {
            ctx.bad += 1;
        },
    }
}

/// Unmarks each object that code reaches, such as a tagged template's site, then each traced
/// cell that refers to an unmarked one, directly or through others. No collection traces the
/// frozen region, so a frozen cell must never refer to a mutable one. Returns the count.
fn demoteMutable(ctx: *Ctx) u32 {
    assert(ctx.mode == .mark);
    assert(ctx.top == 0);
    const heap = &ctx.vm.heap;
    ctx.mode = .taint;
    defer ctx.mode = .mark;
    var changed = true;
    var passes: u32 = 0;
    var count: u32 = 0;
    // Every pass but the last unmarks a cell, so the passes stay within the cell count.
    while (changed) : (passes += 1) {
        assert(passes <= heap.top / 16);
        changed = false;
        var at: u32 = 16;
        while (at < heap.top) : (at += heap.header(at).size) {
            const h = heap.headerMut(at);
            if (h.mark != traced) continue;
            ctx.bad = 0;
            if (h.kind != .object) fields(ctx, at);
            if (h.kind != .object and ctx.bad == 0) continue;
            h.mark = unmarked;
            changed = true;
            count += 1;
        }
    }
    ctx.bad = 0;
    return count;
}

/// Traces every marked cell, rescanning the heap after the mark stack overflowed.
fn finish(ctx: *Ctx) void {
    assert(ctx.mode == .mark);
    drain(ctx);
    while (ctx.overflow) {
        ctx.overflow = false;
        rescan(ctx);
        drain(ctx);
    }
    assert(ctx.top == 0);
}

/// Whether the key at `v`, an object or a symbol, is marked.
fn keyLive(ctx: *Ctx, v: Value) bool {
    assert(ctx.mode == .mark);
    assert(v != .hole);
    const t = v.tag() orelse return true;
    if (t != .object and t != .symbol) return true;
    return v.payload() < ctx.vm.heap.frozen or ctx.vm.heap.header(v.payload()).mark != unmarked;
}

/// Marks the value of each weak entry whose key is marked. Whether it marked any cell.
fn ephemerons(ctx: *Ctx) bool {
    assert(ctx.mode == .mark);
    assert(ctx.top == 0);
    var at = ctx.weak;
    var progress = false;
    while (at != 0) : (at = ctx.vm.heap.obj(at).d) {
        const o = ctx.vm.heap.obj(at);
        if (o.a == 0) continue;
        const entries = ctx.vm.heap.rawMut(Value, o.a);
        var i: u32 = 0;
        while (i < o.b) : (i += 1) {
            const k = entries[i * 2];
            if (k == .hole or !keyLive(ctx, k)) continue;
            value(ctx, &entries[i * 2 + 1]);
            if (ctx.top > 0 or ctx.overflow) progress = true;
        }
    }
    return progress;
}

/// Drops the weak entries whose keys died and packs the rest at the front, since a weak
/// table's order is never observable. Ends each table's link, as `d` holds no index now.
fn clearDead(ctx: *Ctx) void {
    assert(ctx.mode == .mark);
    assert(ctx.top == 0);
    var at = ctx.weak;
    var tables: u32 = 0;
    while (at != 0) : (tables += 1) {
        const o = ctx.vm.heap.objMut(at);
        const next = o.d;
        o.d = 0;
        if (o.a != 0) {
            const entries = ctx.vm.heap.rawMut(Value, o.a);
            var kept: u32 = 0;
            var i: u32 = 0;
            while (i < o.b) : (i += 1) {
                const k = entries[i * 2];
                if (k == .hole or !keyLive(ctx, k)) continue;
                entries[kept * 2] = k;
                entries[kept * 2 + 1] = entries[i * 2 + 1];
                kept += 1;
            }
            for (entries[kept * 2 .. o.b * 2]) |*e| e.* = .undefined;
            o.b = kept;
            o.c = kept;
        }
        at = next;
    }
    assert(tables <= ctx.vm.heap.top / @sizeOf(heap_mod.Object));
    ctx.weak = 0;
}

/// Whether Map or Set `o` holds enough deleted entries to compact: at least 16, and at least
/// as many as live ones, so a collection pays for each compaction with the deletes before it.
fn sparse(o: *const heap_mod.Object) bool {
    if (o.class != .map) assert(o.class == .set);
    assert(o.c <= o.b);
    return o.a != 0 and o.b - o.c >= 16 and o.b - o.c >= o.c;
}

/// Drops the deleted entries of each sparse Map and Set, keeping insertion order. Each live
/// iterator over one first moves its position past the same live entries. Every position
/// into a collection's entries is an iterator's (`iter.start`), and natives hold one only
/// within an instruction, so none is missed.
fn compact(ctx: *Ctx) void {
    assert(ctx.mode == .mark);
    const heap = &ctx.vm.heap;
    var at: u32 = 16;
    while (at < heap.top) : (at += heap.header(at).size) {
        const h = heap.header(at);
        if (h.mark == unmarked or h.kind != .object or heap.obj(at).class != .iter) continue;
        const it = heap.objMut(at);
        // Modes 0 to 2 are built-in iterators, whose `b` is a position. A user record's mode
        // starts at `protocol.user_min`.
        if (it.c > 2 or !it.value.isObject()) continue;
        const src = heap.obj(it.value.payload());
        if ((src.class != .map and src.class != .set) or !sparse(src)) continue;
        const entries = heap.raw(Value, src.a);
        var kept: u32 = 0;
        for (0..@min(it.b, src.b)) |i| kept += @intFromBool(entries[i * 2] != .hole);
        it.b = kept;
    }
    assert(at == heap.top);
    var c = ctx.sparse;
    while (c != 0) {
        const o = heap.objMut(c);
        const next = o.d;
        o.d = 0;
        const entries = heap.rawMut(Value, o.a);
        var kept: u32 = 0;
        for (0..o.b) |i| {
            if (entries[i * 2] == .hole) continue;
            entries[kept * 2] = entries[i * 2];
            entries[kept * 2 + 1] = entries[i * 2 + 1];
            kept += 1;
        }
        assert(kept == o.c);
        for (entries[kept * 2 .. o.b * 2]) |*e| e.* = .undefined;
        o.b = kept;
        c = next;
    }
    ctx.sparse = 0;
}

fn drain(ctx: *Ctx) void {
    while (ctx.top > 0) {
        ctx.top -= 1;
        const at = ctx.vm.marks[ctx.top];
        ctx.vm.heap.headerMut(at).mark = traced;
        fields(ctx, at);
    }
    assert(ctx.top == 0);
}

fn rescan(ctx: *Ctx) void {
    var at: u32 = 16;
    const heap = &ctx.vm.heap;
    while (at < heap.top) {
        const h = heap.headerMut(at);
        const size = h.size;
        if (h.mark == marked) {
            h.mark = traced;
            fields(ctx, at);
        }
        at += size;
    }
    assert(at == heap.top);
}

/// Visits the references a cell holds.
fn fields(ctx: *Ctx, at: u32) void {
    const heap = &ctx.vm.heap;
    switch (heap.header(at).kind) {
        .string => {},
        .raw => switch (@as(heap_mod.RawKind, @fromBackingInt(heap.header(at).flags))) {
            .bytes => {},
            .values => for (heap.rawMut(Value, at)) |*v| value(ctx, v),
            .props => for (heap.rawMut(heap_mod.Prop, at)) |*p| {
                ref(ctx, &p.key);
                value(ctx, &p.value);
            },
        },
        .code => {
            const c = heap.codeMut(at);
            ref(ctx, &c.code);
            ref(ctx, &c.consts);
            ref(ctx, &c.caps);
            ref(ctx, &c.lines);
            ref(ctx, &c.name);
            ref(ctx, &c.names);
            ref(ctx, &c.text);
        },
        .object => objectFields(ctx, at),
    }
}

fn objectFields(ctx: *Ctx, at: u32) void {
    const o = ctx.vm.heap.objMut(at);
    if (o.class == .closure or o.class == .native or o.class == .regexp) ref(ctx, &o.pad2);
    ref(ctx, &o.proto);
    if (o.props != 0 and o.props == at + heap_mod.inline_props) return inlineProps(ctx, at);
    ref(ctx, &o.props);
    // `vm.props` reads `count` entries past `props` without the cell's header, so a checked
    // heap keeps them inside a props cell.
    if (ctx.mode == .check and o.props != 0 and !propsFit(ctx.vm, o)) ctx.bad += 1;
    // A collection's `b` entries, `c` of them live, index its entries cell (`natives.zig`), and
    // marking and lookups read them without checks.
    const table = switch (o.class) {
        .map, .set, .weakmap, .weakset, .registry => true,
        else => false,
    };
    if (ctx.mode == .check and table and !entriesFit(ctx.vm, o)) ctx.bad += 1;
    value(ctx, &o.value);
    switch (o.class) {
        // Slots at and past an array's length are dead, though shrinking left their values:
        // marking clears them and traces the rest, so a popped value can die.
        .array => if (ctx.mode == .mark and o.a != 0) {
            const h = ctx.vm.heap.headerMut(o.a);
            assert(h.mark == unmarked);
            h.mark = traced;
            const elems = ctx.vm.heap.rawMut(Value, o.a);
            assert(o.c <= elems.len);
            for (elems[o.buffered()..]) |*e| e.* = .hole;
            for (elems[0..o.buffered()]) |*e| value(ctx, e);
        } else ref(ctx, &o.a),
        .accessor, .dom_exception, .array_buffer => ref(ctx, &o.a),
        // Marking keeps a weak table's entries cell without tracing it (`ephemerons`).
        .weakmap, .weakset, .registry => if (ctx.mode == .mark) {
            if (o.a != 0) ctx.vm.heap.headerMut(o.a).mark = traced;
            o.d = ctx.weak;
            ctx.weak = at;
        } else {
            ref(ctx, &o.a);
            if (ctx.mode == .update) o.d = 0;
        },
        .map, .set => {
            ref(ctx, &o.a);
            if (ctx.mode == .mark and sparse(o)) {
                o.d = ctx.sparse;
                ctx.sparse = at;
            }
            // The hash index (`natives.zig`, `index_min`) is never marked, so it is garbage
            // after this collection, and the moved keys hash anew: the next lookup builds it.
            if (ctx.mode == .update) o.d = 0;
        },
        .promise => {
            ref(ctx, &o.a);
            ref(ctx, &o.d);
        },
        .closure => {
            ref(ctx, &o.a);
            ref(ctx, &o.b);
            ref(ctx, &o.d);
        },
        .proxy, .activation, .regexp => {
            if (ctx.mode == .mark and o.class == .activation) {
                const h = &ctx.vm.heap;
                const values = h.rawMut(Value, o.a);
                const meta = h.raw(u32, o.b);
                liveness.prune(
                    h,
                    values[1].payload(),
                    meta[0],
                    values[5..][0..meta[1]],
                    ctx.vm.marks[ctx.top..],
                );
            }
            ref(ctx, &o.a);
            ref(ctx, &o.b);
        },
        // An async generator's request queue (`__intrinsics.asyncState`).
        .generator => ref(ctx, &o.d),
        .iter => {
            ref(ctx, &o.a);
            ref(ctx, &o.d);
            if (o.bits & heap_mod.b_cell != 0) ref(ctx, &o.b);
        },
        .plain, .native, .box, .err, .date, .weakref, .disposable, .typed, .data_view => {},
    }
}

/// Visits a plain object's inline property table (`heap.inline_props`), which moves with the
/// object, so updating points `props` at the object's new offset. A table that overruns its
/// cell, as a forged snapshot could hold, fails the check and is not read.
fn inlineProps(ctx: *Ctx, at: u32) void {
    const heap = &ctx.vm.heap;
    const o = heap.objMut(at);
    const fits = o.class == .plain and o.count <= o.cap and
        @as(u64, o.cap) * @sizeOf(heap_mod.Prop) + 48 <= heap.header(at).size;
    if (!fits) {
        assert(ctx.mode == .check);
        ctx.bad += 1;
        return;
    }
    const base: [*]heap_mod.Prop = @ptrCast(@alignCast(&heap.bytes[at + 48]));
    for (base[0..o.count]) |*p| {
        ref(ctx, &p.key);
        value(ctx, &p.value);
    }
    if (ctx.mode == .update) o.props = heap.header(at).forward + heap_mod.inline_props;
    assert(o.props % 16 == 0);
}

/// Whether a cell starts at `at`, below the heap's top, during a check.
fn cellStart(ctx: *const Ctx, at: u32) bool {
    assert(ctx.mode == .check);
    assert(at < ctx.vm.heap.top);
    const bits = ctx.starts orelse return ctx.vm.heap.header(at).mark == traced;
    return bits[at / 16 / 32] & (@as(u32, 1) << @intCast(at / 16 % 32)) != 0;
}

fn entriesFit(vm: *Vm, o: *const heap_mod.Object) bool {
    const heap = &vm.heap;
    if (o.c > o.b) return false;
    if (o.a == 0) return o.b == 0;
    if (o.a % 16 != 0 or o.a < 16 or o.a >= heap.top) return false;
    const h = heap.header(o.a);
    if (h.kind != .raw or h.flags != @backingInt(heap_mod.RawKind.values) or h.size < 16)
        return false;
    return @as(u64, o.b) * 16 <= h.size - 16;
}

fn propsFit(vm: *Vm, o: *const heap_mod.Object) bool {
    const heap = &vm.heap;
    if (o.props % 16 != 0 or o.props < 16 or o.props >= heap.top) return false;
    const h = heap.header(o.props);
    if (h.kind != .raw or h.flags != @backingInt(heap_mod.RawKind.props)) return false;
    if (h.size < 16) return false;
    return o.count <= o.cap and @as(u64, o.cap) * @sizeOf(heap_mod.Prop) <= h.size - 16;
}

/// Gives each live cell its offset after sliding. Returns the new top. A live cell below
/// `pinned` keeps its offset, and sliding starts at `pinned`.
fn forward(vm: *Vm) u32 {
    const heap = &vm.heap;
    assert(vm.pinned <= heap.top);
    var at: u32 = @max(16, heap.frozen);
    while (at < vm.pinned) : (at += heap.header(at).size) {
        const h = heap.headerMut(at);
        if (h.mark != unmarked) h.forward = at;
    }
    assert(at == @max(vm.pinned, 16));
    var to: u32 = at;
    while (at < heap.top) {
        const h = heap.headerMut(at);
        if (h.mark == unmarked) {
            // Update and slide can skip a whole discarded batch in one step.
            const start = at;
            at += h.size;
            while (at < heap.top and heap.header(at).mark == unmarked) at += heap.header(at).size;
            h.size = at - start;
            continue;
        }
        // A gap smaller than the live store forces another collection as sizes ramp up.
        if (vm.buffer_request != 0 and vm.buffer_gap == 0 and
            at - to >= @max(h.size, vm.buffer_request) and
            h.size >= Vm.collection_window and h.kind == .raw and
            h.flags == @backingInt(heap_mod.RawKind.bytes))
        {
            vm.buffer_gap = to;
            to = at;
        }
        h.forward = to;
        to += h.size;
        at += h.size;
    }
    assert(to <= heap.top);
    return to;
}

fn updateCells(ctx: *Ctx) void {
    const heap = &ctx.vm.heap;
    var at: u32 = @max(16, heap.frozen);
    while (at < heap.top) {
        const size = heap.header(at).size;
        if (heap.header(at).mark != unmarked) fields(ctx, at);
        at += size;
    }
    assert(at == heap.top);
}

/// Slides the live cells above `pinned` down in order. A dead cell below `pinned` stays where
/// it is as a bytes cell, which holds no reference, so the heap stays walkable.
fn slide(vm: *Vm) void {
    const heap = &vm.heap;
    var at: u32 = @max(16, heap.frozen);
    while (at < vm.pinned) : (at += heap.header(at).size) {
        const h = heap.headerMut(at);
        if (h.mark != unmarked) {
            assert(h.forward == at);
            h.mark = unmarked;
            continue;
        }
        h.kind = .raw;
        h.flags = @backingInt(heap_mod.RawKind.bytes);
        h.len = 0;
    }
    assert(at == @max(vm.pinned, 16));
    var to: u32 = at;
    while (at < heap.top) {
        const h = heap.header(at);
        const size = h.size;
        const live = h.mark != unmarked;
        if (live) {
            if (h.forward > to) {
                assert(to == vm.buffer_gap);
                assert(h.forward == at);
                heap.gap(to, at - to);
                to = at;
            }
            assert(h.forward == to);
            if (at != to) @memmove(heap.bytes[to..][0..size], heap.bytes[at..][0..size]);
            heap.headerMut(to).mark = unmarked;
            to += size;
        }
        at += size;
    }
    heap.top = to;
    assert(heap.top % 16 == 0);
}

/// Whether the heap is well formed: every cell sound and every reference on a cell's start.
/// Whether a cell's own fields fit its kind: an object or a code cell has room for its
/// struct, and every tag the collector and the engine switch on is one they know. `cell` is
/// the whole cell, its header first.
fn cellShape(h: *const heap_mod.Header, cell: []const u8) bool {
    assert(cell.len == h.size);
    assert(cell.len >= 16);
    const payload = cell.len - 16;
    return switch (h.kind) {
        .string => h.len <= (if (h.flags & heap_mod.wide != 0) payload / 2 else payload),
        .raw => h.flags <= @backingInt(heap_mod.RawKind.props) and h.len <= payload,
        .object => cell.len >= @sizeOf(heap_mod.Object) and
            cell[16] < @typeInfo(Class).@"enum".field_names.len,
        .code => cell.len >= @sizeOf(heap_mod.Code),
    };
}

pub fn verify(vm: *Vm) bool {
    return verifyHeap(vm, null);
}

/// Decode each payload after checking its extent, before checking its shape. The decoder
/// records code and suspensions for a later pass once all references name cell starts.
pub fn verifyHeap(vm: *Vm, decoder: anytype) bool {
    const heap = &vm.heap;
    var at: u32 = 16;
    // A reference into a cell's payload can find a byte there that reads as `traced`, so a
    // bitmap of the cell starts decides, where the mark buffer holds one.
    const words = (heap.top / 16 + 31) / 32;
    const starts: ?[]u32 = if (words <= vm.marks.len) vm.marks[0..words] else null;
    if (starts == null and heap.frozen != 0) return false;
    if (starts) |bits| @memset(bits, 0);
    while (at < heap.top) {
        const h = heap.headerMut(at);
        if (h.size < 16 or h.size % 16 != 0 or h.size > heap.top - at) return false;
        if (@backingInt(h.kind) < 1 or @backingInt(h.kind) > 4) return false;
        if (comptime @TypeOf(decoder) != @TypeOf(null)) {
            if (!decoder.decode(vm, at)) return false;
        }
        if (!cellShape(h, heap.region(at)[at..][0..h.size])) return false;
        if (starts) |bits| {
            // With a bitmap the verifier need not dirty every heap page or walk it again.
            if (h.mark != unmarked) return false;
            bits[at / 16 / 32] |= @as(u32, 1) << @intCast(at / 16 % 32);
        } else h.mark = traced;
        at += h.size;
    }
    var ctx: Ctx = .{ .vm = vm, .mode = .check, .starts = starts };
    roots(&ctx);
    at = 16;
    while (at < heap.top) : (at += heap.header(at).size) fields(&ctx, at);
    if (starts == null) {
        at = 16;
        while (at < heap.top) : (at += heap.header(at).size) heap.headerMut(at).mark = unmarked;
    }
    return ctx.bad == 0;
}
