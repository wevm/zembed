//! The natives behind `lib/_random.py`, `lib/_bisect.py`, `lib/_heapq.py` and the prelude's
//! `min` and `max`. The Mersenne
//! Twister is CPython's MT19937: the same seeding by `init_by_array`, the same 53-bit floats
//! and the same `getrandbits` words, over a state the Python object keeps in a bytearray of
//! 624 little-endian words and the index. The search and heap natives are fast paths for
//! lists whose compared items are all ints and floats, all strs, or all exact tuples of those
//! scalars, which `seq.tupleLess` orders. They return the
//! `NotImplemented` singleton when an item needs Python's comparison, and the Python module
//! then runs CPython's algorithm in Python.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const bigint = @import("bigint.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.indexOfScalar(u8, name, ' ') == null);
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("mt_seed", mtSeed),
    native("mt_random", mtRandom),
    native("mt_getrandbits", mtGetrandbits),
    native("mt_getstate", mtGetstate),
    native("mt_setstate", mtSetstate),
    native("bisect_fast", bisectFast),
    native("heap_fast", heapFast),
    native("minmax_fast", minmaxFast),
};

const n_words = 624;
const m_words = 397;
const state_len = (n_words + 1) * 4;
const matrix_a: u32 = 0x9908b0df;
const upper_mask: u32 = 0x80000000;
const lower_mask: u32 = 0x7fffffff;

/// The generator state inside a bytearray: 624 words, then the index of the next word.
const Mt = struct {
    bytes: *[state_len]u8,

    fn word(mt: Mt, i: u32) u32 {
        assert(i <= n_words);
        assert(mt.bytes.len == state_len);
        return std.mem.readInt(u32, mt.bytes[i * 4 ..][0..4], .little);
    }

    fn set(mt: Mt, i: u32, v: u32) void {
        assert(i <= n_words);
        assert(i < n_words or v <= n_words);
        std.mem.writeInt(u32, mt.bytes[i * 4 ..][0..4], v, .little);
    }

    /// Regenerates the 624 words, as `genrand_uint32` does when the index runs out.
    fn twist(mt: Mt) void {
        var kk: u32 = 0;
        while (kk < n_words) : (kk += 1) {
            const y = (mt.word(kk) & upper_mask) | (mt.word((kk + 1) % n_words) & lower_mask);
            const mag: u32 = if (y & 1 != 0) matrix_a else 0;
            mt.set(kk, mt.word((kk + m_words) % n_words) ^ (y >> 1) ^ mag);
        }
        assert(kk == n_words);
        mt.set(n_words, 0);
        assert(mt.word(n_words) == 0);
    }

    /// The next tempered 32-bit output.
    fn next(mt: Mt) u32 {
        var index = mt.word(n_words);
        assert(index <= n_words);
        if (index >= n_words) {
            mt.twist();
            index = 0;
        }
        var y = mt.word(index);
        mt.set(n_words, index + 1);
        y ^= (y >> 11);
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= (y >> 18);
        assert(mt.word(n_words) <= n_words);
        return y;
    }

    fn initGenrand(mt: Mt, s: u32) void {
        mt.set(0, s);
        assert(mt.word(0) == s);
        var i: u32 = 1;
        while (i < n_words) : (i += 1) {
            const prev = mt.word(i - 1);
            mt.set(i, 1812433253 *% (prev ^ (prev >> 30)) +% i);
        }
        assert(i == n_words);
        mt.set(n_words, n_words);
        assert(mt.word(n_words) == n_words);
    }
};

/// The key words of a seed: the 32-bit halves of a non-negative int's limbs up to its highest
/// nonzero half, or the little-endian words of a bytes object.
const Key = union(enum) {
    limbs: []const u64,
    bytes: []const u8,

    fn len(k: Key) u32 {
        const n: u32 = switch (k) {
            .limbs => |l| @intCast((bigint.bitLen(l) + 31) / 32),
            .bytes => |b| @intCast(b.len / 4),
        };
        assert(n <= std.math.maxInt(u32));
        const out = @max(n, 1);
        assert(out >= 1);
        return out;
    }

    fn at(k: Key, j: u32) u32 {
        assert(j < k.len());
        assert(k != .bytes or k.bytes.len < 4 or j * 4 + 4 <= k.bytes.len);
        return switch (k) {
            .limbs => |l| if (l.len == 0) 0 else @truncate(l[j / 2] >> @intCast(32 * (j % 2))),
            .bytes => |b| if (b.len < 4) 0 else std.mem.readInt(u32, b[j * 4 ..][0..4], .little),
        };
    }
};

/// Seeds the state from `key`, as `init_by_array` does.
fn initByArray(mt: Mt, key: Key) void {
    mt.initGenrand(19650218);
    assert(key.len() >= 1);
    var i: u32 = 1;
    var j: u32 = 0;
    const key_len = key.len();
    var k: u32 = @max(n_words, key_len);
    while (k > 0) : (k -= 1) {
        const prev = mt.word(i - 1);
        mt.set(i, (mt.word(i) ^ ((prev ^ (prev >> 30)) *% 1664525)) +% key.at(j) +% j);
        i += 1;
        j += 1;
        if (i >= n_words) {
            mt.set(0, mt.word(n_words - 1));
            i = 1;
        }
        if (j >= key_len) j = 0;
    }
    k = n_words - 1;
    while (k > 0) : (k -= 1) {
        const prev = mt.word(i - 1);
        mt.set(i, (mt.word(i) ^ ((prev ^ (prev >> 30)) *% 1566083941)) -% i);
        i += 1;
        if (i >= n_words) {
            mt.set(0, mt.word(n_words - 1));
            i = 1;
        }
    }
    mt.set(0, 0x80000000);
    assert(mt.word(n_words) == n_words);
}

/// The generator state of a `_random.Random` object's bytearray.
fn stateArg(vm: *Vm, v: Value) Err!Mt {
    const k = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
    if (k != .bytearray) return vm.typeError("generator state must be a bytearray", .{});
    const b = seq.bytesOf(vm, v);
    if (b.len != state_len) return vm.raiseMsg(.ValueError, "generator state has the wrong size");
    assert(b.len == state_len);
    assert(state_len % 4 == 0);
    return .{ .bytes = b[0..state_len] };
}

/// `mt_seed(state, key)`: seeds from a non-negative int or from bytes of key words.
fn mtSeed(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "mt_seed", 2, 2);
    const mt = try stateArg(vm, a.at(0));
    const kv = a.at(1);
    var small: num.Small = undefined;
    const key: Key = if (num.view(vm, kv, &small)) |i| blk: {
        if (i.neg) return vm.raiseMsg(.ValueError, "seed key must be non-negative");
        break :blk .{ .limbs = i.mag[0..bigint.trimmed(i.mag)] };
    } else blk: {
        const kk = if (kv.isRef()) vm.heap.kind(kv.asRef()) else null;
        if (kk != .bytes) return vm.typeError("seed key must be an int or bytes", .{});
        break :blk .{ .bytes = seq.bytesOf(vm, kv) };
    };
    try vm.charge(key.len() / 64 + 16);
    initByArray(mt, key);
    assert(mt.word(0) == 0x80000000);
    assert(mt.word(n_words) == n_words);
    return .none;
}

/// `mt_random(state)`: a float in [0, 1) with 53 random bits.
fn mtRandom(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "mt_random", 1, 1);
    const mt = try stateArg(vm, a.at(0));
    const hi: f64 = @floatFromInt(mt.next() >> 5);
    const lo: f64 = @floatFromInt(mt.next() >> 6);
    const r = (hi * 67108864.0 + lo) * (1.0 / 9007199254740992.0);
    assert(r >= 0);
    assert(r < 1);
    return Value.float(r);
}

/// `mt_getrandbits(state, k)`: an int of `k` random bits, filled from its lowest word.
fn mtGetrandbits(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "mt_getrandbits", 2, 2);
    const mt = try stateArg(vm, a.at(0));
    const k_i = num.toI64(vm, a.at(1)) orelse return vm.raiseMsg(.MemoryError, "");
    if (k_i < 0) return vm.raiseMsg(.ValueError, "Cannot convert negative int");
    const k: u64 = @intCast(k_i);
    if (k == 0) return Value.small(0).?;
    if (k <= 32) return Value.small(mt.next() >> @intCast(32 - k)).?;
    const words_u64 = (k - 1) / 32 + 1;
    if (words_u64 > std.math.maxInt(u32) / 8) return vm.raiseMsg(.MemoryError, "");
    const words: u32 = @intCast(words_u64);
    try vm.charge(words / 8 + 1);
    const off = try vm.heap.newBig(vm.class(.int), (words + 1) / 2, false);
    const limbs = vm.heap.limbs(off);
    @memset(limbs, 0);
    var left = k;
    for (0..words) |j| {
        var r = mt.next();
        if (left < 32) r >>= @intCast(32 - left);
        limbs[j / 2] |= @as(u64, r) << @intCast(32 * (j % 2));
        left -|= 32;
    }
    assert(left == 0);
    assert(limbs.len * 2 >= words);
    return num.finish(vm, off);
}

/// `mt_getstate(state)`: the tuple of the 624 words and the index.
fn mtGetstate(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "mt_getstate", 1, 1);
    const mt = try stateArg(vm, a.at(0));
    var items: [n_words + 1]Value = undefined;
    for (&items, 0..) |*v, i| v.* = Value.small(mt.word(@intCast(i))).?;
    assert(items.len == n_words + 1);
    assert(items[n_words].asSmall() <= n_words);
    return object.newTuple(vm, &items);
}

/// `mt_setstate(state, words)`: installs 625 ints the Python module checked: the words, each
/// already reduced to 32 bits, and an index from 0 to 624.
fn mtSetstate(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "mt_setstate", 2, 2);
    const mt = try stateArg(vm, a.at(0));
    const t = a.at(1);
    if (!t.isRef() or vm.heap.kind(t.asRef()) != .tuple) {
        return vm.typeError("state vector must be a tuple", .{});
    }
    const items = object.tupleItems(vm, t.asRef());
    if (items.len != n_words + 1) return vm.raiseMsg(.ValueError, "state vector is the wrong size");
    for (items, 0..) |v, i| {
        const w = num.toI64(vm, v) orelse -1;
        const limit: i64 = if (i == n_words) n_words else std.math.maxInt(u32);
        if (w < 0 or w > limit) return vm.raiseMsg(.ValueError, "invalid state");
    }
    assert(items.len == n_words + 1);
    for (items, 0..) |v, i| mt.set(@intCast(i), @intCast(num.toI64(vm, v).?));
    assert(mt.word(n_words) <= n_words);
    return .none;
}

/// The classes of values the fast paths compare without Python: ints and floats that fit a
/// float exactly, exact strs, and exact tuples, which `kindOf` leaves out since a pair of
/// their items can still need Python.
const Kind = enum { num, str, tuple };

fn kindOf(vm: *const Vm, v: Value) ?Kind {
    if (v.isSmall() or v.isBool() or v.isFloat()) return .num;
    if (!text.isExactStr(vm, v)) return null;
    assert(v.isRef());
    assert(!v.isFloat());
    return .str;
}

fn numOf(v: Value) f64 {
    assert(v.isSmall() or v.isBool() or v.isFloat());
    if (v.isFloat()) return v.asFloat();
    if (v.isBool()) return if (v == .true) 1 else 0;
    const i = v.asSmall();
    assert(@abs(i) <= 1 << 53);
    return @floatFromInt(i);
}

/// A comparison of the fast paths. Every compared value must share one kind, so the order is
/// Python's `<`, and a value of another kind makes `lt` return null.
const Cmp = struct {
    vm: *const Vm,
    kind: ?Kind = null,
    /// A max-heap compares in reverse.
    max: bool = false,

    fn lt(c: *Cmp, x: Value, y: Value) ?bool {
        if (seq.isExactTuple(c.vm, x) and seq.isExactTuple(c.vm, y)) {
            if (c.kind) |k| {
                if (k != .tuple) return null;
            } else c.kind = .tuple;
            assert(c.kind == .tuple);
            return seq.tupleLess(c.vm, x, y);
        }
        const kx = kindOf(c.vm, x) orelse return null;
        const ky = kindOf(c.vm, y) orelse return null;
        if (kx != ky) return null;
        if (c.kind) |k| {
            if (k != kx) return null;
        } else c.kind = kx;
        assert(kx == ky);
        assert(c.kind == kx);
        if (kx == .num) {
            if (x.isSmall() and y.isSmall()) return x.asSmall() < y.asSmall();
            return numOf(x) < numOf(y);
        }
        const tx = c.vm.heap.text(x.asRef());
        return std.mem.order(u8, tx, c.vm.heap.text(y.asRef())) == .lt;
    }

    /// Whether `x` belongs before `y` in the heap.
    fn before(c: *Cmp, x: Value, y: Value) ?bool {
        const r = if (c.max) c.lt(y, x) else c.lt(x, y);
        assert(r == null or c.kind != null);
        assert(r != true or x != y);
        return r;
    }
};

/// `bisect_fast(a, x, lo, hi, right)`: the insertion index of `x` in the exact list or tuple
/// `a` between `lo` and `hi`, or NotImplemented when an item needs Python's comparison.
fn bisectFast(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bisect_fast", 5, 5);
    const seq_v = a.at(0);
    const items = (try coll.fastItems(vm, seq_v)) orelse return .not_implemented;
    const cls = object.classOf(vm, seq_v);
    if (cls != vm.class(.list) and cls != vm.class(.tuple)) return .not_implemented;
    const x = a.at(1);
    var lo = num.toI64(vm, a.at(2)) orelse return .not_implemented;
    var hi = num.toI64(vm, a.at(3)) orelse return .not_implemented;
    const right = a.at(4) == .true;
    if (lo < 0 or hi > items.len) return .not_implemented;
    var cmp: Cmp = .{ .vm = vm };
    while (lo < hi) {
        const mid: u32 = @intCast(@divFloor(lo + hi, 2));
        const item = items[mid];
        const go_left = if (right) cmp.lt(x, item) else if (cmp.lt(item, x)) |b| !b else null;
        if (go_left orelse return .not_implemented) hi = mid else lo = mid + 1;
    }
    assert(lo >= 0);
    assert(lo >= hi);
    return Value.small(lo).?;
}

/// `minmax_fast(items, max)`: `max(items)`, or with `max` false `min(items)`, of a non-empty
/// exact list or tuple, as CPython's `min_max` scans it: an item replaces the best one only
/// when it compares strictly greater, or less, so the first of equal items wins. Returns
/// NotImplemented when an item needs Python's comparison. It charges `n / 16 + 1` units of
/// fuel for `n` items, as `sum_items` charges for its additions.
fn minmaxFast(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "minmax_fast", 2, 2);
    const seq_v = a.at(0);
    const cls = if (seq_v.isRef()) object.classOf(vm, seq_v) else return .not_implemented;
    if (cls != vm.class(.list) and cls != vm.class(.tuple)) return .not_implemented;
    const items = (try coll.fastItems(vm, seq_v)).?;
    if (items.len == 0) return .not_implemented;
    const max = a.at(1) == .true;
    var cmp: Cmp = .{ .vm = vm };
    var best = items[0];
    for (items[1..]) |x| {
        const better = if (max) cmp.lt(best, x) else cmp.lt(x, best);
        if (better orelse return .not_implemented) best = x;
    }
    try vm.charge(items.len / 16 + 1);
    assert(items.len >= 1);
    return best;
}

/// The longest path from the root of a heap of at most 2**32 items to a leaf.
const max_path = 34;

/// A heap as the fast paths read it before they change it: the list's items, with one
/// position replaced by a value not yet stored.
const View = struct {
    items: []const Value,
    len: u32,
    slot: u32,
    value: Value,

    fn get(v: View, i: u32) Value {
        assert(i < v.len);
        assert(v.slot < v.len);
        if (i == v.slot) return v.value;
        return v.items[i];
    }
};

/// The moves of one sift: the positions along the path and the value each one receives.
const Moves = struct {
    pos: [max_path]u32 = undefined,
    val: [max_path]Value = undefined,
    n: u32 = 0,

    fn add(m: *Moves, p: u32, v: Value) void {
        assert(m.n < max_path);
        assert(m.n == 0 or m.pos[m.n - 1] != p);
        m.pos[m.n] = p;
        m.val[m.n] = v;
        m.n += 1;
    }

    fn apply(m: *const Moves, items: []Value) void {
        assert(m.n <= max_path);
        for (m.pos[0..m.n], m.val[0..m.n]) |p, v| items[p] = v;
        assert(m.n == 0 or items[m.pos[m.n - 1]] == m.val[m.n - 1]);
    }
};

/// Plans CPython's `siftdown` of the view's item at `pos`: the item rises past each parent
/// it belongs before. Returns false when a comparison needs Python.
fn planSiftdown(cmp: *Cmp, view: View, start: u32, pos0: u32, moves: *Moves) bool {
    const newitem = view.get(pos0);
    assert(start <= pos0);
    var pos = pos0;
    while (pos > start) {
        const parent_pos = (pos - 1) >> 1;
        const parent = view.get(parent_pos);
        if (!(cmp.before(newitem, parent) orelse return false)) break;
        moves.add(pos, parent);
        pos = parent_pos;
    }
    moves.add(pos, newitem);
    assert(moves.n >= 1);
    assert(pos >= start);
    return true;
}

/// Plans CPython's `siftup` from the root: the smaller child rises along a path to a leaf,
/// and the old root then sinks back up that path. Returns false when a comparison needs
/// Python.
fn planSiftup(cmp: *Cmp, view: View, moves: *Moves) bool {
    var path: [max_path]u32 = undefined;
    assert(view.len >= 1);
    var k: u32 = 0;
    path[0] = 0;
    var pos: u32 = 0;
    const limit = view.len >> 1;
    while (pos < limit) {
        var child = 2 * pos + 1;
        if (child + 1 < view.len) {
            const first = cmp.before(view.get(child), view.get(child + 1)) orelse return false;
            if (!first) child += 1;
        }
        k += 1;
        path[k] = child;
        pos = child;
    }
    const newitem = view.get(0);
    var j = k;
    while (j > 0) : (j -= 1) {
        if (!(cmp.before(newitem, view.get(path[j])) orelse return false)) break;
    }
    var i: u32 = 0;
    while (i < j) : (i += 1) moves.add(path[i], view.get(path[i + 1]));
    moves.add(path[j], newitem);
    assert(j <= k);
    assert(moves.n == j + 1);
    return true;
}

/// The list operations of `heap_fast`, in the numbering of `lib/_heapq.py`.
const HeapOp = enum(u8) { push = 0, pop = 1, replace = 2, pushpop = 3, heapify = 4 };

/// `heap_fast(op, heap, item, max)`: runs a heap operation natively and returns its result,
/// or NotImplemented, before any change, when a comparison needs Python.
fn heapFast(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "heap_fast", 4, 4);
    const op_i = num.toI64(vm, a.at(0)) orelse -1;
    if (op_i < 0 or op_i > 4) return vm.raiseMsg(.ValueError, "bad heap operation");
    const hv = a.at(1);
    if (!hv.isRef() or vm.heap.kind(hv.asRef()) != .list) return .not_implemented;
    const l = hv.asRef();
    var cmp: Cmp = .{ .vm = vm, .max = a.at(3) == .true };
    assert(op_i >= 0);
    assert(op_i <= 4);
    const op: HeapOp = @fromBackingInt(@as(u8, @intCast(op_i)));
    return switch (op) {
        .push => heapPush(vm, &cmp, l, a.at(2)),
        .pop => heapPop(vm, &cmp, l),
        .replace, .pushpop => heapReplace(vm, &cmp, l, a.at(2), op == .pushpop),
        .heapify => heapify(vm, &cmp, l),
    };
}

fn heapPush(vm: *Vm, cmp: *Cmp, l: u32, item: Value) Err!Value {
    const n = coll.listLen(vm, l);
    const view: View = .{ .items = coll.listItems(vm, l), .len = n + 1, .slot = n, .value = item };
    assert(view.items.len == n);
    var moves: Moves = .{};
    if (!planSiftdown(cmp, view, 0, n, &moves)) return .not_implemented;
    try vm.charge(moves.n);
    try coll.listReserve(vm, l, n + 1);
    vm.heap.field(l, coll.L.len).* = Value.small(n + 1).?;
    moves.apply(coll.listItems(vm, l));
    assert(coll.listLen(vm, l) == n + 1);
    assert(moves.n >= 1);
    return .none;
}

fn heapPop(vm: *Vm, cmp: *Cmp, l: u32) Err!Value {
    const n = coll.listLen(vm, l);
    if (n == 0) return vm.raiseMsg(.IndexError, "index out of range");
    const items = coll.listItems(vm, l);
    const last = items[n - 1];
    // The result NotImplemented would read as the refusal, so the Python path pops it.
    if (items[0] == .not_implemented) return .not_implemented;
    if (n == 1) {
        coll.listSetLen(vm, l, 0);
        return last;
    }
    const top = items[0];
    assert(n >= 2);
    const view: View = .{ .items = items, .len = n - 1, .slot = 0, .value = last };
    var moves: Moves = .{};
    if (!planSiftup(cmp, view, &moves)) return .not_implemented;
    try vm.charge(moves.n);
    coll.listSetLen(vm, l, n - 1);
    moves.apply(coll.listItems(vm, l));
    assert(coll.listLen(vm, l) == n - 1);
    assert(moves.n >= 1);
    return top;
}

/// `heapreplace`, or with `pushpop` set `heappushpop`, which first keeps `item` when it does
/// not belong after the root.
fn heapReplace(vm: *Vm, cmp: *Cmp, l: u32, item: Value, pushpop: bool) Err!Value {
    const n = coll.listLen(vm, l);
    if (n == 0) {
        if (pushpop) return item;
        return vm.raiseMsg(.IndexError, "index out of range");
    }
    const items = coll.listItems(vm, l);
    const top = items[0];
    // A NotImplemented result would read as the refusal, so the Python path returns it.
    if (top == .not_implemented or item == .not_implemented) return .not_implemented;
    if (pushpop and !(cmp.before(top, item) orelse return .not_implemented)) return item;
    assert(n >= 1);
    const view: View = .{ .items = items, .len = n, .slot = 0, .value = item };
    var moves: Moves = .{};
    if (!planSiftup(cmp, view, &moves)) return .not_implemented;
    try vm.charge(moves.n);
    moves.apply(items);
    assert(coll.listLen(vm, l) == n);
    return top;
}

/// Heapifies a list whose items all share one kind, sifting each parent from the last.
fn heapify(vm: *Vm, cmp: *Cmp, l: u32) Err!Value {
    const items = coll.listItems(vm, l);
    if (items.len < 2) return .none;
    const kind = kindOf(vm, items[0]) orelse return .not_implemented;
    for (items) |v| if (kindOf(vm, v) != kind) return .not_implemented;
    try vm.charge(items.len);
    const n: u32 = @intCast(items.len);
    assert(n >= 2);
    var i: u32 = n >> 1;
    while (i > 0) {
        i -= 1;
        siftupAt(cmp, items, i);
    }
    assert(i == 0);
    return .none;
}

/// CPython's `siftup` at `start` on items that all share one kind, so no comparison fails.
fn siftupAt(cmp: *Cmp, items: []Value, start: u32) void {
    const n: u32 = @intCast(items.len);
    assert(start < n);
    var pos = start;
    const limit = n >> 1;
    while (pos < limit) {
        var child = 2 * pos + 1;
        if (child + 1 < n and !cmp.before(items[child], items[child + 1]).?) child += 1;
        std.mem.swap(Value, &items[pos], &items[child]);
        pos = child;
    }
    const newitem = items[pos];
    while (pos > start) {
        const parent = (pos - 1) >> 1;
        if (!cmp.before(newitem, items[parent]).?) break;
        items[pos] = items[parent];
        pos = parent;
    }
    items[pos] = newitem;
    assert(pos >= start);
}
