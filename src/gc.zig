//! Mark-compact collection of the heap (sliding, with a mark bitmap): mark from the roots into
//! a bitmap that covers every 16 bytes of a live cell, sum the live bytes per bitmap word into
//! an offset table, then visit the live cells in address order once. That visit rewrites each
//! cell's references through the table and slides each run of adjacent live cells down with one
//! move. No pass reads a dead cell above the realm. A typed array retry can leave one gap
//! before a live store. New buffers can use that space until the next collection. The live
//! cells keep their relative order.
//!
//! It runs only between instructions, where every live value is in a root: the stack, the
//! frames, the realm, the job queue, the pending exception, and `extra_roots`. The caller's
//! fixed `marks` buffer holds the bitmap, the table, and the mark stack (`markWords`). When the
//! stack overflows, the table's words record each cell marked but not queued, and marking
//! finishes by tracing those, so no input makes it allocate. Marking writes no header.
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

/// A header's `mark`: `traced` only in a check without a starts bitmap, and in no collection.
/// The bitmap alone records which cells are live.
const unmarked: u8 = 0;
const traced: u8 = 2;

/// What a field visit does: mark the targets, rewrite them through the offset table, rewrite
/// them through `Header.forward` (an image's partition), check them, or taint the visiting cell.
const Mode = enum { mark, update, relink, check, taint };

/// The fewest mark stack words a collection keeps past its bitmap and offset table.
const min_stack = 64;

/// The `u32` words a heap of `len` bytes needs in `Vm.marks`: a bitmap word per 512 bytes, an
/// offset table word per bitmap word, and `stack` words of mark stack. A longer stack only
/// spares the collector rescans when it overflows.
pub fn markWords(len: u64, stack: u32) u64 {
    assert(stack >= min_stack);
    assert(len <= std.math.maxInt(u32));
    return 2 * ((len >> 9) + 1) + stack;
}

/// At image build time, partition a compact heap by reachability from code and strings.
/// Returns how many reached cells stay mutable because they reach an object, which the
/// linked images refuse.
pub fn partitionImage(vm: *Vm, scratch: []u8) u32 {
    const heap = &vm.heap;
    assert(vm.pinned == 0);
    assert(scratch.len == heap.top);
    var ctx = beginMark(vm);
    var at: u32 = 16;
    while (at < heap.top) : (at += heap.header(at).size) {
        const kind = heap.header(at).kind;
        if (kind == .code or kind == .string) ref(&ctx, .mark, &at);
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
            if ((if (ctx.marked(at)) h.kind else heap_mod.Kind.object) != group) continue;
            h.forward = next;
            next += h.size;
        }
        if (group == .code) std.mem.writeInt(u32, scratch[0..4], next, .little);
    }
    assert(next == heap.top);
    @memset(scratch[4..16], 0);
    roots(&ctx, .relink);
    at = 16;
    while (at < heap.top) : (at += heap.header(at).size) {
        const h = heap.headerMut(at);
        fields(&ctx, .relink, at);
        h.mark = unmarked;
        @memcpy(scratch[h.forward..][0..h.size], heap.bytes[at..][0..h.size]);
    }
    @memcpy(heap.bytes[0..heap.top], scratch);
    assert(verify(vm));
    return mutable;
}

const Ctx = struct {
    vm: *Vm,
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
    /// One bit per 16 bytes from offset 0, set over every 16 bytes of each marked cell, so a
    /// run of set bits is a run of adjacent live cells.
    bits: []u32 = &.{},
    /// For each bitmap word above `base`, the destination of the first 16 bytes it covers, less
    /// 16 for each live granule below `base` in the same word.
    table: []u32 = &.{},
    /// The mark stack, the rest of `Vm.marks`.
    stack: []u32 = &.{},
    /// Whether `table` holds the pending bits: one at the start of each cell marked while the
    /// stack was full, which marking traces before the table is built.
    pending: bool = false,
    frozen: u32 = 0,
    /// Where sliding starts: cells below it keep their offsets.
    base: u32 = 16,
    /// The end of the live cells from `base` on that precede the first dead one, which keep
    /// their offsets too.
    stable: u32 = 16,
    /// The live store that keeps its offset behind a free gap, and the gap's size.
    gap_cell: u32 = std.math.maxInt(u32),
    gap_extra: u32 = 0,
    /// Large live byte stores in marking order, the candidates for `gap_cell`.
    stores: [4]u32 = @splat(0),
    store_count: u32 = 0,

    fn marked(ctx: *const Ctx, at: u32) callconv(heap_mod.hot) bool {
        // Unchecked: `beginMark` asserted that the bitmap and table cover the heap, and `at` names
        // a cell below the top (`verify` checks thawed bytes with checks on).
        @setRuntimeSafety(false);
        return ctx.bits[at >> 9] >> @intCast((at >> 4) & 31) & 1 != 0;
    }

    /// The offset a live cell at `at` slides to.
    fn forward(ctx: *const Ctx, at: u32) callconv(heap_mod.hot) u32 {
        // Unchecked: `beginMark` asserted that the bitmap and table cover the heap, and `at` names
        // a live cell below the top.
        @setRuntimeSafety(false);
        if (at < ctx.stable) return at;
        const below = ctx.bits[at >> 9] & lowMask((at >> 4) & 31);
        const to = ctx.table[at >> 9] + 16 * @as(u32, @popCount(below));
        return if (at >= ctx.gap_cell) to + ctx.gap_extra else to;
    }

    /// The first live cell at or past `from`, a cell boundary, or the top when none is below
    /// it. A plain offset, not an optional, keeps the hot loops' result in a register.
    fn nextLive(ctx: *const Ctx, from: u32) u32 {
        // Unchecked: the scan stops at the word of the top, which the bitmap covers.
        @setRuntimeSafety(false);
        const top = ctx.vm.heap.top;
        if (from >= top) return top;
        const last = (top - 1) >> 9;
        var w = from >> 9;
        var word = ctx.bits[w] & ~lowMask((from >> 4) & 31);
        while (word == 0) {
            if (w >= last) return top;
            w += 1;
            word = ctx.bits[w];
        }
        return @min(top, (w << 9) + (@as(u32, @ctz(word)) << 4));
    }
};

/// Whether a mode keeps the build's runtime checks: every mode but marking and updating, which
/// a collection runs over a heap whose references name its cells.
fn checked(comptime mode: Mode) bool {
    return mode != .mark and mode != .update;
}

/// The bits below bit `n` of a word, for `n` below 32.
fn lowMask(n: u32) u32 {
    assert(n < 32);
    return (@as(u32, 1) << @intCast(n)) - 1;
}

/// Sets or clears the bits of the 16-byte granules a cell of `size` bytes at `at` spans.
fn fill(bits: []u32, at: u32, size: u32, set: bool) callconv(heap_mod.hot) void {
    // Unchecked: the cell at `at` of `size` bytes ends at or below the top, which `bits` covers.
    @setRuntimeSafety(false);
    assert(size >= 16);
    var g = at >> 4;
    const end = g + (size >> 4);
    // Most cells span granules of one word.
    if ((g & 31) + (size >> 4) < 32) {
        const mask = lowMask(size >> 4) << @intCast(g & 31);
        if (set) bits[g >> 5] |= mask else bits[g >> 5] &= ~mask;
        return;
    }
    while (g < end) {
        const off = g & 31;
        const n = @min(32 - off, end - g);
        const mask = if (n == 32) ~@as(u32, 0) else lowMask(n) << @intCast(off);
        if (set) bits[g >> 5] |= mask else bits[g >> 5] &= ~mask;
        g += n;
    }
}

/// A context for marking: the bitmap cleared over the mutable heap, the table after it, and
/// the mark stack in the rest of `Vm.marks`.
fn beginMark(vm: *Vm) Ctx {
    const heap = &vm.heap;
    // The bitmap and the table cover the whole heap, so the stack holds the words a host
    // sized it for. Only the words up to the top need clearing.
    const words = (heap.bytes.len >> 9) + 1;
    assert(vm.marks.len >= markWords(heap.bytes.len, min_stack));
    const bits = vm.marks[0..words];
    @memset(bits[heap.frozen >> 9 .. (heap.top >> 9) + 1], 0);
    return .{
        .vm = vm,
        .bits = bits,
        .table = vm.marks[words..][0..words],
        .stack = vm.marks[2 * words ..],
        .frozen = heap.frozen,
        .base = @max(vm.pinned, 16),
    };
}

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
    vm.mark_top = 0;
    for (vm.frames[0..vm.fp]) |f| {
        liveness.prune(&vm.heap, f.code, f.pc, vm.stack[f.base..vm.sp], vm.marks);
    }
    var ctx = beginMark(vm);
    roots(&ctx, .mark);
    finish(&ctx);
    // Each round marks at least one cell or ends, so the rounds are bounded by the heap.
    while (ephemerons(&ctx)) finish(&ctx);
    clearDead(&ctx);
    if (ctx.sparse != 0) compact(&ctx);
    const before = vm.heap.top - vm.pinned;
    vm.buffer_gap = 0;
    const live = buildTable(&ctx);
    const retry = vm.buffer_request != 0;
    vm.buffer_request = 0;
    roots(&ctx, .update);
    relocate(&ctx);
    assert(vm.heap.top == live);
    // A rotating live set can keep just over half the heap. Budget one replacement
    // plus a quarter for temporaries. Grow faster only if less than a fifth died twice in a
    // row, as a window still filling keeps most of its first heap, or before a large store's
    // retry, which sizes the heap for the store.
    const gap = if (vm.buffer_gap == 0) 0 else vm.heap.header(vm.buffer_gap).size;
    const kept = live - vm.pinned - gap;
    const grew = kept > before - before / 5;
    const growth = if (grew and (vm.grew or retry)) kept *| 4 else kept +| kept / 4;
    vm.grew = grew;
    vm.collect_after = kept +| @max(growth, Vm.collection_window);
    vm.collections += 1;
    vm.heap.inject_hold = true;
    if (vm.verify_heap) assert(verify(vm));
}

/// Visits every root reference.
fn traceFrames(ctx: *Ctx, mode: Mode, frames: []vm_mod.Frame) void {
    for (frames) |*f| {
        rootRef(ctx, mode, &f.closure);
        rootRef(ctx, mode, &f.code);
        rootValue(ctx, mode, &f.this);
        rootValue(ctx, mode, &f.rest);
        rootValue(ctx, mode, &f.args);
        rootValue(ctx, mode, &f.new_target);
        rootRef(ctx, mode, &f.promise);
        rootRef(ctx, mode, &f.derived);
    }
}

fn roots(ctx: *Ctx, mode: Mode) void {
    const vm = ctx.vm;
    for (vm.stack[0..vm.sp]) |*v| rootValue(ctx, mode, v);
    traceFrames(ctx, mode, vm.frames[0..vm.fp]);
    for (vm.agents) |*agent| {
        for (agent.stack) |*v| rootValue(ctx, mode, v);
        traceFrames(ctx, mode, agent.frames);
        rootValue(ctx, mode, &agent.exception);
    }
    rootValue(ctx, mode, &vm.entry);
    inline for (@typeInfo(vm_mod.Realm).@"struct".field_names) |name|
        rootRef(ctx, mode, &@field(vm.realm, name));
    rootRef(ctx, mode, &vm.jobs);
    rootRef(ctx, mode, &vm.pending_derived);
    rootValue(ctx, mode, &vm.exception);
    rootValue(ctx, mode, &vm.current_native);
    for (&vm.extra_roots) |*v| rootValue(ctx, mode, v);
}

/// Visits one root reference out of line, with the mode chosen at run time: the roots hold
/// about a hundred sites, and a visit inlined at each, per mode, grew the collector tenfold.
noinline fn rootRef(ctx: *Ctx, mode: Mode, at: *u32) void {
    switch (mode) {
        inline else => |m| ref(ctx, m, at),
    }
}

/// Visits one root value out of line, as `rootRef` does.
noinline fn rootValue(ctx: *Ctx, mode: Mode, v: *Value) void {
    switch (mode) {
        inline else => |m| value(ctx, m, v),
    }
}

fn value(ctx: *Ctx, comptime mode: Mode, v: *Value) callconv(heap_mod.hot) void {
    // Unchecked in marking and updating: they walk cells the engine built or `verify` passed,
    // whose references name cells below the top. Other modes keep the build's checks.
    @setRuntimeSafety(comptime checked(mode) and std.debug.runtime_safety);
    if (mode == .check) return checkValue(ctx, v);
    const t = v.tag() orelse return;
    if (t != .string and t != .object and t != .symbol and t != .bigint) return;
    var at = v.payload();
    ref(ctx, mode, &at);
    if (mode == .update or mode == .relink) v.* = switch (t) {
        .string => Value.string(at),
        .symbol => Value.symbol(at),
        .bigint => Value.bigint(at),
        else => Value.object(at),
    };
}

fn checkValue(ctx: *Ctx, v: *Value) void {
    // A value from a snapshot may carry any bits, which `tag` asserts against.
    const raw_tag: u16 = @truncate(@backingInt(v.*) >> 32);
    if (!v.isNumber() and raw_tag > @backingInt(heap_mod.Tag.bigint)) {
        ctx.bad += 1;
        return;
    }
    const t = v.tag() orelse return;
    if (t != .string and t != .object and t != .symbol and t != .bigint) return;
    var at = v.payload();
    // A string, an object, and a symbol always name a cell (`Value.object` asserts it).
    if (at == 0) {
        ctx.bad += 1;
        return;
    }
    const bad = ctx.bad;
    ref(ctx, .check, &at);
    // A string or a symbol is a string cell, and a BigInt a raw bytes cell. An object value may
    // also hold an engine's own raw or code cell, such as a closure's code in a constant.
    if (ctx.bad == bad and t == .bigint) {
        const h = ctx.vm.heap.header(at);
        const bytes = @backingInt(heap_mod.RawKind.bytes);
        if (h.kind != .raw or h.flags != bytes or h.len % 4 != 0 or h.pad > 1) ctx.bad += 1;
    } else if (ctx.bad == bad and t != .object) {
        if (ctx.vm.heap.header(at).kind != .string) ctx.bad += 1;
    }
}

fn ref(ctx: *Ctx, comptime mode: Mode, at: *u32) callconv(heap_mod.hot) void {
    // Unchecked in marking and updating: they walk cells the engine built or `verify` passed,
    // whose references name cells below the top. Other modes keep the build's checks.
    @setRuntimeSafety(comptime checked(mode) and std.debug.runtime_safety);
    if (at.* == 0) return;
    const heap = &ctx.vm.heap;
    switch (mode) {
        .mark => if (at.* >= ctx.frozen and !ctx.marked(at.*)) markCell(ctx, at.*),
        .update => at.* = ctx.forward(at.*),
        .relink => at.* = heap.header(at.*).forward,
        .check => {
            const ok = at.* % 16 == 0 and at.* >= 16 and at.* < heap.top and cellStart(ctx, at.*);
            if (!ok) ctx.bad += 1;
        },
        .taint => if (!ctx.marked(at.*)) {
            ctx.bad += 1;
        },
    }
}

/// Marks a mutable cell no earlier visit marked, and queues it unless it holds no reference.
fn markCell(ctx: *Ctx, at: u32) void {
    // Unchecked: `at` names an unmarked cell below the top, and the stack index is bounded
    // by the length check below.
    @setRuntimeSafety(false);
    assert(at >= ctx.frozen);
    assert(!ctx.marked(at));
    const h = ctx.vm.heap.header(at);
    fill(ctx.bits, at, h.size, true);
    // Only symbols can act as weak keys among leaves. Keep those on the stack so ephemerons
    // detects progress when a value makes another key live.
    if (h.kind == .string and h.flags & heap_mod.symbol_flag == 0) return;
    if (h.kind == .raw and h.flags == @backingInt(heap_mod.RawKind.bytes)) {
        // A store that may keep its offset behind a gap for a buffer about to retry.
        if (ctx.vm.buffer_request != 0 and h.size >= Vm.collection_window and
            ctx.store_count < ctx.stores.len)
        {
            ctx.stores[ctx.store_count] = at;
            ctx.store_count += 1;
        }
        return;
    }
    if (ctx.top < ctx.stack.len) {
        ctx.stack[ctx.top] = at;
        ctx.top += 1;
        return;
    }
    if (!ctx.pending) @memset(ctx.table[0 .. (ctx.vm.heap.top >> 9) + 1], 0);
    ctx.pending = true;
    ctx.overflow = true;
    ctx.table[at >> 9] |= @as(u32, 1) << @intCast((at >> 4) & 31);
}

/// Unmarks each object that code reaches, such as a tagged template's site, then each traced
/// cell that refers to an unmarked one, directly or through others. No collection traces the
/// frozen region, so a frozen cell must never refer to a mutable one. Returns the count.
fn demoteMutable(ctx: *Ctx) u32 {
    assert(ctx.top == 0);
    assert(ctx.bits.len > 0);
    const heap = &ctx.vm.heap;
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
            if (!ctx.marked(at)) continue;
            ctx.bad = 0;
            if (h.kind != .object) fields(ctx, .taint, at);
            if (h.kind != .object and ctx.bad == 0) continue;
            fill(ctx.bits, at, h.size, false);
            changed = true;
            count += 1;
        }
    }
    ctx.bad = 0;
    return count;
}

/// Traces every marked cell, rescanning the marked cells after the mark stack overflowed.
fn finish(ctx: *Ctx) void {
    drain(ctx);
    while (ctx.overflow) {
        ctx.overflow = false;
        rescan(ctx);
        drain(ctx);
    }
    assert(ctx.top == 0);
    assert(!ctx.overflow);
}

/// Whether the key at `v`, an object or a symbol, is marked.
fn keyLive(ctx: *Ctx, v: Value) bool {
    assert(ctx.bits.len > 0);
    assert(v != .hole);
    const t = v.tag() orelse return true;
    if (t != .object and t != .symbol) return true;
    return v.payload() < ctx.frozen or ctx.marked(v.payload());
}

/// Marks the value of each weak entry whose key is marked. Whether it marked any cell.
fn ephemerons(ctx: *Ctx) bool {
    assert(ctx.bits.len > 0);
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
            value(ctx, .mark, &entries[i * 2 + 1]);
            if (ctx.top > 0 or ctx.overflow) progress = true;
        }
    }
    return progress;
}

/// Drops the weak entries whose keys died and packs the rest at the front, since a weak
/// table's order is never observable. Ends each table's link, as `d` holds no index now.
fn clearDead(ctx: *Ctx) void {
    assert(ctx.bits.len > 0);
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
    assert(ctx.bits.len > 0);
    const heap = &ctx.vm.heap;
    var at: u32 = @max(16, ctx.frozen);
    var live = ctx.nextLive(at);
    while (live < heap.top) : (live = ctx.nextLive(at)) {
        at = live + heap.header(live).size;
        const h = heap.header(live);
        if (h.kind != .object or heap.obj(live).class != .iter) continue;
        const it = heap.objMut(live);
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
    assert(at <= heap.top);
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
        fields(ctx, .mark, ctx.stack[ctx.top]);
    }
    assert(ctx.top == 0);
}

/// Traces each cell marked while the mark stack was full, clearing its pending bit.
fn rescan(ctx: *Ctx) void {
    assert(ctx.pending);
    assert(ctx.top == 0);
    for (ctx.table[0 .. (ctx.vm.heap.top >> 9) + 1], 0..) |*word, w| {
        while (word.* != 0) {
            const bit: u5 = @intCast(@ctz(word.*));
            word.* &= word.* - 1;
            fields(ctx, .mark, (@as(u32, @intCast(w)) << 9) + (@as(u32, bit) << 4));
        }
    }
}

/// Visits the references a cell holds.
fn fields(ctx: *Ctx, comptime mode: Mode, at: u32) void {
    // Unchecked in marking and updating: they walk cells the engine built or `verify` passed,
    // whose references name cells below the top. Other modes keep the build's checks.
    @setRuntimeSafety(comptime checked(mode) and std.debug.runtime_safety);
    const heap = &ctx.vm.heap;
    switch (heap.header(at).kind) {
        .string => {},
        .raw => switch (@as(heap_mod.RawKind, @fromBackingInt(heap.header(at).flags))) {
            .bytes => {},
            .values => for (heap.rawMut(Value, at)) |*v| value(ctx, mode, v),
            .props => for (heap.rawMut(heap_mod.Prop, at)) |*p| {
                ref(ctx, mode, &p.key);
                value(ctx, mode, &p.value);
            },
        },
        .code => {
            const c = heap.codeMut(at);
            ref(ctx, mode, &c.code);
            ref(ctx, mode, &c.consts);
            ref(ctx, mode, &c.caps);
            ref(ctx, mode, &c.lines);
            ref(ctx, mode, &c.name);
            ref(ctx, mode, &c.names);
            ref(ctx, mode, &c.text);
        },
        .object => objectFields(ctx, mode, at),
    }
}

/// Marks a raw cell an object owns without tracing it, as its owner traces it in place.
fn markOwned(ctx: *Ctx, at: u32) void {
    assert(at >= ctx.frozen);
    assert(!ctx.marked(at));
    fill(ctx.bits, at, ctx.vm.heap.header(at).size, true);
}

fn objectFields(ctx: *Ctx, comptime mode: Mode, at: u32) void {
    // Unchecked in marking and updating: they walk cells the engine built or `verify` passed,
    // whose references name cells below the top. Other modes keep the build's checks.
    @setRuntimeSafety(comptime checked(mode) and std.debug.runtime_safety);
    const updating = mode == .update or mode == .relink;
    const o = ctx.vm.heap.objMut(at);
    if (o.class == .closure or o.class == .native or o.class == .regexp) ref(ctx, mode, &o.pad2);
    ref(ctx, mode, &o.proto);
    if (o.props != 0 and o.props == at + heap_mod.inline_props) return inlineProps(ctx, mode, at);
    ref(ctx, mode, &o.props);
    // `vm.props` reads `count` entries past `props` without the cell's header, so a checked
    // heap keeps them inside a props cell.
    if (mode == .check and o.props != 0 and !propsFit(ctx.vm, o)) ctx.bad += 1;
    // A collection's `b` entries, `c` of them live, index its entries cell (`natives.zig`), and
    // marking and lookups read them without checks.
    const table = switch (o.class) {
        .map, .set, .weakmap, .weakset, .registry => true,
        else => false,
    };
    if (mode == .check and table and !entriesFit(ctx.vm, o)) ctx.bad += 1;
    value(ctx, mode, &o.value);
    switch (o.class) {
        // Slots at and past an array's length are dead, though shrinking left their values:
        // marking clears them and traces the rest, so a popped value can die.
        .array => if (mode == .mark and o.a >= ctx.frozen and o.a != 0) {
            markOwned(ctx, o.a);
            const elems = ctx.vm.heap.rawMut(Value, o.a);
            assert(o.c <= elems.len);
            for (elems[o.buffered()..]) |*e| e.* = .hole;
            for (elems[0..o.buffered()]) |*e| {
                const before = ctx.top;
                value(ctx, mode, e);
                // An element with an inline table is traced at once, while it is in cache, and
                // pushes only its prototype and its own values.
                if (ctx.top == before) continue;
                const el = ctx.stack[before];
                if (ctx.vm.heap.header(el).kind != .object) continue;
                const eo = ctx.vm.heap.obj(el);
                if (eo.class != .plain or eo.props != el + heap_mod.inline_props) continue;
                ctx.top = before;
                ref(ctx, mode, &ctx.vm.heap.objMut(el).proto);
                inlineProps(ctx, mode, el);
            }
        } else ref(ctx, mode, &o.a),
        .accessor, .dom_exception, .array_buffer => ref(ctx, mode, &o.a),
        // Marking keeps a weak table's entries cell without tracing it (`ephemerons`).
        .weakmap, .weakset, .registry => if (mode == .mark) {
            if (o.a >= ctx.frozen and o.a != 0) markOwned(ctx, o.a);
            o.d = ctx.weak;
            ctx.weak = at;
        } else {
            ref(ctx, mode, &o.a);
            if (updating) o.d = 0;
        },
        .map, .set => {
            ref(ctx, mode, &o.a);
            if (mode == .mark and sparse(o)) {
                o.d = ctx.sparse;
                ctx.sparse = at;
            }
            // The hash index (`natives.zig`, `index_min`) is never marked, so it is garbage
            // after this collection, and the moved keys hash anew: the next lookup builds it.
            if (updating) o.d = 0;
        },
        .promise => {
            ref(ctx, mode, &o.a);
            ref(ctx, mode, &o.d);
        },
        .closure => {
            ref(ctx, mode, &o.a);
            ref(ctx, mode, &o.b);
            ref(ctx, mode, &o.d);
        },
        .proxy, .activation, .regexp => {
            if (mode == .mark and o.class == .activation) {
                const h = &ctx.vm.heap;
                const values = h.rawMut(Value, o.a);
                const meta = h.raw(u32, o.b);
                liveness.prune(
                    h,
                    values[1].payload(),
                    meta[0],
                    values[5..][0..meta[1]],
                    ctx.stack[ctx.top..],
                );
            }
            ref(ctx, mode, &o.a);
            ref(ctx, mode, &o.b);
        },
        // An async generator's request queue (`__intrinsics.asyncState`).
        .generator => ref(ctx, mode, &o.d),
        .iter => {
            ref(ctx, mode, &o.a);
            ref(ctx, mode, &o.d);
            if (o.bits & heap_mod.b_cell != 0) ref(ctx, mode, &o.b);
        },
        .plain, .native, .box, .err, .date, .weakref, .disposable, .typed, .data_view => {},
    }
}

/// Visits a plain object's inline property table (`heap.inline_props`), which moves with the
/// object, so updating points `props` at the object's new offset. A table that overruns its
/// cell, as a forged snapshot could hold, fails the check and is not read.
fn inlineProps(ctx: *Ctx, comptime mode: Mode, at: u32) void {
    // Unchecked in marking and updating: they walk cells the engine built or `verify` passed,
    // whose references name cells below the top. Other modes keep the build's checks.
    @setRuntimeSafety(comptime checked(mode) and std.debug.runtime_safety);
    const heap = &ctx.vm.heap;
    const o = heap.objMut(at);
    const fits = o.class == .plain and
        @as(u64, o.count) * @sizeOf(heap_mod.Prop) + 32 <= heap.header(at).size;
    if (!fits) {
        assert(mode == .check);
        ctx.bad += 1;
        return;
    }
    const base: [*]heap_mod.Prop = @ptrCast(@alignCast(&heap.bytes[at + 32]));
    for (base[0..o.count]) |*p| {
        ref(ctx, mode, &p.key);
        value(ctx, mode, &p.value);
    }
    switch (mode) {
        .update => o.props = ctx.forward(at) + heap_mod.inline_props,
        .relink => o.props = heap.header(at).forward + heap_mod.inline_props,
        else => {},
    }
    assert(o.props % 16 == 0);
}

/// Whether a cell starts at `at`, below the heap's top, during a check.
fn cellStart(ctx: *const Ctx, at: u32) bool {
    assert(at < ctx.vm.heap.top);
    assert(at % 16 == 0);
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

/// Fills the offset table from the bitmap and returns the new top. A live cell below `base`
/// keeps its offset, and sliding starts at `base`. For a buffer about to retry, the first
/// large store that a gap of its own size or the request's would precede keeps its offset.
fn buildTable(ctx: *Ctx) u32 {
    const heap = &ctx.vm.heap;
    const base = ctx.base;
    assert(base <= heap.top);
    assert(ctx.top == 0);
    ctx.stable = base;
    if (base == heap.top) return base;
    const first = base >> 9;
    const last = (heap.top - 1) >> 9;
    const word = ctx.bits[first];
    const below = word & lowMask((base >> 4) & 31);
    ctx.table[first] = base - 16 * @as(u32, @popCount(below));
    var to = base + 16 * @as(u32, @popCount(word & ~below));
    // While every granule so far is live, no cell has moved.
    var dense = word | below == ~@as(u32, 0) or to == heap.top;
    if (!dense) ctx.stable = (first << 9) + 16 * @as(u32, @ctz(~(word | below)));
    const words = ctx.bits[first + 1 .. last + 1];
    for (ctx.table[first + 1 .. last + 1], words, first + 1..) |*t, w, i| {
        t.* = to;
        to += 16 * @as(u32, @popCount(w));
        if (dense and w != ~@as(u32, 0)) {
            dense = false;
            ctx.stable = @intCast((i << 9) + 16 * @as(u32, @ctz(~w)));
        }
    }
    if (dense) ctx.stable = to;
    ctx.stable = @max(ctx.stable, base);
    assert(ctx.stable <= to);
    if (ctx.store_count == 0) return to;
    // The lowest qualifying store wins, so one scan finds it without sorting.
    var gap_cell: u32 = heap.top;
    for (ctx.stores[0..ctx.store_count]) |at| {
        if (at < base or at >= gap_cell) continue;
        const dest = ctx.forward(at);
        const size = heap.header(at).size;
        // A gap smaller than the live store forces another collection as sizes ramp up.
        if (at - dest < @max(size, ctx.vm.buffer_request)) continue;
        gap_cell = at;
    }
    if (gap_cell == heap.top) return to;
    ctx.vm.buffer_gap = ctx.forward(gap_cell);
    ctx.gap_cell = gap_cell;
    ctx.gap_extra = gap_cell - ctx.vm.buffer_gap;
    return to + ctx.gap_extra;
}

/// Rewrites the references of every live mutable cell through the offset table and clears its
/// mark, then slides each run of adjacent live cells above `base` down with one move. A cell's
/// rewrite reads only its own fields and the table, and each run moves only to bytes no later
/// cell occupies, so one pass in address order does both. A dead cell below `base` stays where
/// it is as a bytes cell, which holds no reference, so the heap stays walkable.
fn relocate(ctx: *Ctx) void {
    // Unchecked: every offset the loop visits is a cell start below the top, from the bitmap,
    // and each run moves to bytes below its source.
    @setRuntimeSafety(false);
    const heap = &ctx.vm.heap;
    var at: u32 = @max(16, heap.frozen);
    while (at < ctx.base) : (at += heap.header(at).size) {
        if (ctx.marked(at)) {
            fields(ctx, .update, at);
            continue;
        }
        const h = heap.headerMut(at);
        h.kind = .raw;
        h.flags = @backingInt(heap_mod.RawKind.bytes);
        h.len = 0;
    }
    assert(at == ctx.base);
    var to: u32 = at;
    var run_from: u32 = at;
    var run_to: u32 = at;
    var run_len: u32 = 0;
    var live = ctx.nextLive(at);
    while (live < heap.top) : (live = ctx.nextLive(at)) {
        const h = heap.header(live);
        const size = h.size;
        assert(h.mark == unmarked);
        if (h.kind != .string) fields(ctx, .update, live);
        if (run_from + run_len != live or live == ctx.gap_cell) {
            move(heap, run_to, run_from, run_len);
            if (live == ctx.gap_cell) {
                assert(to == ctx.vm.buffer_gap);
                heap.gap(to, live - to);
                to = live;
            }
            run_from = live;
            run_to = to;
            run_len = 0;
        }
        run_len += size;
        to += size;
        at = live + size;
    }
    move(heap, run_to, run_from, run_len);
    heap.top = to;
    assert(heap.top % 16 == 0);
}

/// Moves `len` bytes of adjacent cells from `from` down to `to`.
fn move(heap: *Heap, to: u32, from: u32, len: u32) void {
    assert(to <= from);
    assert(from + len <= heap.top);
    if (to != from and len != 0) @memmove(heap.bytes[to..][0..len], heap.bytes[from..][0..len]);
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
    var ctx: Ctx = .{ .vm = vm, .starts = starts };
    roots(&ctx, .check);
    at = 16;
    while (at < heap.top) : (at += heap.header(at).size) fields(&ctx, .check, at);
    if (starts == null) {
        at = 16;
        while (at < heap.top) : (at += heap.header(at).size) heap.headerMut(at).mark = unmarked;
    }
    return ctx.bad == 0;
}
