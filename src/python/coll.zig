//! Lists, dicts and sets. A dict keeps insertion order in an entries array, with an index
//! table of `u32` slots once it outgrows `small_cap` entries or deletes one. A smaller dict
//! scans its entries. A set follows CPython's `setobject.c` probe sequence, resize rule and
//! merge paths exactly, since a set's iteration order is its table order.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const object = @import("object.zig");
const ops = @import("ops.zig");
const text = @import("text.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;

/// The hash as the tables store it: its low 44 bits, sign-extended, so it fits an immediate
/// and keeps the low bits that pick a slot.
pub fn fold(h: i64) i64 {
    const bits: u64 = @bitCast(h);
    return @as(i64, @bitCast(bits << 20)) >> 20;
}

// Lists: [len, array]. The array holds the items and spare capacity.

pub const L = struct {
    pub const len = 0;
    pub const items = 1;
};

pub fn listLen(vm: *const Vm, l: u32) u32 {
    return @intCast(vm.heap.field(l, L.len).asSmall());
}

pub fn listItems(vm: *const Vm, l: u32) []Value {
    const n = listLen(vm, l);
    if (n == 0) return &.{};
    return vm.heap.values(vm.heap.field(l, L.items).asRef())[0..n];
}

pub fn listCapacity(vm: *const Vm, l: u32) u32 {
    const a = vm.heap.field(l, L.items).*;
    if (a == .none) return 0;
    return @intCast(vm.heap.values(a.asRef()).len);
}

pub fn newListCls(vm: *Vm, cls: u32, items: []const Value, extra_dict: bool) Err!Value {
    const n: u32 = @intCast(items.len);
    const arr: Value = if (n == 0) .none else blk: {
        const a = try vm.heap.allocValues(.array, 0, n, .none);
        @memcpy(vm.heap.values(a), items);
        break :blk .ref(a);
    };
    const l = try vm.heap.allocValues(.list, cls, if (extra_dict) 3 else 2, .none);
    vm.heap.field(l, L.len).* = Value.small(n).?;
    vm.heap.field(l, L.items).* = arr;
    if (extra_dict) vm.heap.header(l).flags |= heap_mod.has_dict;
    return .ref(l);
}

pub fn newList(vm: *Vm, items: []const Value) Err!Value {
    return newListCls(vm, vm.class(.list), items, false);
}

/// The capacity `listReserve` gives an array that must hold `need` items, which is less than
/// `need` only past the largest array the heap holds.
pub inline fn grownCapacity(need: u32) u32 {
    const grown: u32 = @intCast(@min(@as(u64, need) + (need >> 3) + (if (need < 9) @as(u64, 3) else 6), std.math.maxInt(u32) / 16));
    assert(grown <= std.math.maxInt(u32) / 16);
    return grown;
}

/// Grow the list's array to hold `need` items, following CPython's growth pattern.
pub fn listReserve(vm: *Vm, l: u32, need: u32) Err!void {
    const cap = listCapacity(vm, l);
    if (need <= cap) return;
    const grown = grownCapacity(need);
    if (grown < need) return error.NeedGc;
    const a = try vm.heap.allocValues(.array, 0, grown, .none);
    const old = listItems(vm, l);
    @memcpy(vm.heap.values(a)[0..old.len], old);
    vm.heap.field(l, L.items).* = .ref(a);
}

pub fn listAppend(vm: *Vm, l: u32, v: Value) Err!void {
    const n = listLen(vm, l);
    try listReserve(vm, l, n + 1);
    vm.heap.values(vm.heap.field(l, L.items).asRef())[n] = v;
    vm.heap.field(l, L.len).* = Value.small(n + 1).?;
}

pub fn listSetLen(vm: *Vm, l: u32, n: u32) void {
    assert(n <= listCapacity(vm, l));
    // Clear the tail so the collector drops what the list no longer holds.
    if (n < listLen(vm, l)) {
        const a = vm.heap.values(vm.heap.field(l, L.items).asRef());
        @memset(a[n..listLen(vm, l)], .none);
    }
    vm.heap.field(l, L.len).* = Value.small(n).?;
}

/// The items of a tuple or list, or null for other kinds.
pub fn fastItems(vm: *Vm, v: Value) Err!?[]Value {
    if (!v.isRef()) return null;
    return switch (vm.heap.kind(v.asRef())) {
        .tuple => object.tupleItems(vm, v.asRef()),
        .list => listItems(vm, v.asRef()),
        else => null,
    };
}

/// The items of a tuple or list that iteration would yield: null for a subclass whose
/// `__iter__` differs from its base's, as CPython iterates all but an exact tuple or list.
pub fn iterItems(vm: *Vm, v: Value) Err!?[]Value {
    if (!v.isRef()) return null;
    const base = switch (vm.heap.kind(v.asRef())) {
        .tuple => vm.class(.tuple),
        .list => vm.class(.list),
        else => return null,
    };
    const cls = object.classOf(vm, v);
    if (cls != base) {
        const own = try object.lookupClass(vm, cls, vm.name(.__iter__));
        const inherited = try object.lookupClass(vm, base, vm.name(.__iter__));
        assert(inherited != null);
        if (own == null or own.? != inherited.?) return null;
    }
    assert(v.isRef());
    return fastItems(vm, v);
}

fn isExactDict(vm: *Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .dict and object.classOf(vm, v) == vm.class(.dict);
}

/// Whether `listExtendValue` copies `v` natively in one step: a tuple or list that iterates
/// as its base, or an exact dict.
pub fn extendsNatively(vm: *Vm, v: Value) Err!bool {
    return isExactDict(vm, v) or try iterItems(vm, v) != null;
}

pub fn listExtendValue(vm: *Vm, list: Value, iterable: Value) Err!Outcome {
    return extendWith(vm, list, iterable, "_list_extend");
}

/// Extends a list with the iterable of a `*` unpacking, whose slow path names the unpacking
/// in its TypeError for a value that is not iterable.
pub fn starExtendValue(vm: *Vm, list: Value, iterable: Value) Err!Outcome {
    return extendWith(vm, list, iterable, "_star_extend");
}

fn extendWith(vm: *Vm, list: Value, iterable: Value, comptime helper: []const u8) Err!Outcome {
    const l = list.asRef();
    if (try iterItems(vm, iterable)) |items| {
        if (items.len == 0) return .none;
        const n = listLen(vm, l);
        try listReserve(vm, l, n + @as(u32, @intCast(items.len)));
        const again = (try fastItems(vm, iterable)).?;
        const arr = vm.heap.values(vm.heap.field(l, L.items).asRef());
        @memcpy(arr[n .. n + again.len], again);
        vm.heap.field(l, L.len).* = Value.small(n + again.len).?;
        return .none;
    }
    // An exact dict's keys copy in one step, as CPython copies them under its lock, so
    // another thread's insert cannot interleave with `list(d)`.
    if (isExactDict(vm, iterable)) {
        const d = iterable.asRef();
        if (dictLen(vm, d) == 0) return .none;
        const n = listLen(vm, l);
        try listReserve(vm, l, n + dictLen(vm, d));
        const arr = vm.heap.values(vm.heap.field(l, L.items).asRef());
        var at = n;
        var it = DictIter.init(vm, d);
        while (it.next(vm)) |entry| : (at += 1) arr[at] = entry.key;
        assert(at == n + dictLen(vm, d));
        vm.heap.field(l, L.len).* = Value.small(at).?;
        return .none;
    }
    return vm.preludeCall(helper, &.{ list, iterable });
}

// Dicts: [used, entries, index, count]. `entries` holds hash, key and value triples, `count`
// of them in use counting deleted ones, whose key is `empty`. `index` is a raw cell of `u32`
// slots: 0 is free, `deleted` a deleted entry, else the entry number plus one.

pub const D = struct {
    pub const used = 0;
    pub const entries = 1;
    pub const index = 2;
    pub const count = 3;
    pub const fields = 4;
};

const deleted: u32 = std.math.maxInt(u32);

pub fn dictLen(vm: *const Vm, d: u32) u32 {
    return @intCast(vm.heap.field(d, D.used).asSmall());
}

/// The number of entries appended since the entries array was allocated. A new key raises
/// it, and a rebuild allocates a new array, so an unchanged pair proves no key was added.
pub fn dictCount(vm: *const Vm, d: u32) u32 {
    return @intCast(vm.heap.field(d, D.count).asSmall());
}

/// The entries array as hash, key and value triples, empty before the first insert.
pub fn entries(vm: *const Vm, d: u32) []Value {
    const e = vm.heap.field(d, D.entries).*;
    if (e == .none) return &.{};
    return vm.heap.values(e.asRef());
}

/// The most entries a dict holds without an index table. Such a dict scans its entries, which
/// for a few keys costs about what a probe does and saves the table's cell, as 200,000 small
/// records need. A small dict has no deleted entry before the next insert, which rebuilds it
/// with an index, so keys of one hash lie in the order a probe chain visits them, and a
/// Python `__eq__` runs in CPython's order.
const small_cap = 5;

/// The first entry at or after `from` whose hash is `hash`, in a dict without an index table,
/// or null when none of its `count` entries matches.
fn scanSmall(e: []const Value, count: u32, from: u32, hash: i64) ?u32 {
    assert(count * 3 <= e.len);
    assert(count <= small_cap);
    var at = from;
    while (at < count) : (at += 1) {
        if (e[at * 3 + 1] != .empty and e[at * 3].asSmall() == hash) return at;
    }
    return null;
}

fn slots(vm: *const Vm, d: u32) []u32 {
    const ix = vm.heap.field(d, D.index).*;
    if (ix == .none) return &.{};
    const bytes = vm.heap.data(ix.asRef());
    const base: [*]u32 = @ptrCast(@alignCast(bytes.ptr));
    return base[0 .. bytes.len / 4];
}

pub fn newDictCls(vm: *Vm, cls: u32, capacity: u32, extra_dict: bool) Err!Value {
    const d = try vm.heap.allocValues(.dict, cls, if (extra_dict) D.fields + 1 else D.fields, .none);
    vm.heap.field(d, D.used).* = Value.small(0).?;
    vm.heap.field(d, D.count).* = Value.small(0).?;
    if (extra_dict) vm.heap.header(d).flags |= heap_mod.has_dict;
    if (capacity > small_cap) {
        try dictResize(vm, d, capacity);
    } else if (capacity > 0) try growSmall(vm, d, capacity);
    return .ref(d);
}

/// Give a small dict with a deleted entry the index table of 8 slots that CPython's dict
/// of that size has, with its entries at `small_cap`. Each entry takes the first free slot of
/// its probe sequence in order, and a deleted one leaves a dummy, so the next insert reuses
/// the slot as CPython's `find_empty_slot` does.
fn indexSmall(vm: *Vm, d: u32) Err!void {
    assert(slots(vm, d).len == 0);
    if (entries(vm, d).len / 3 < small_cap) try growSmall(vm, d, small_cap);
    const ix = try vm.heap.newRaw(.raw, 0, 8 * 4);
    const table: [*]u32 = @ptrCast(@alignCast(vm.heap.data(ix).ptr));
    const e = entries(vm, d);
    const count = dictCount(vm, d);
    assert(count <= small_cap);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const slot = probeFree(table[0..8], e[i * 3].asSmall());
        table[slot] = if (e[i * 3 + 1] == .empty) deleted else i + 1;
    }
    vm.heap.field(d, D.index).* = .ref(ix);
}

/// Move the entries of a dict without an index table to an array of `cap` entries, which
/// keeps each entry's position.
fn growSmall(vm: *Vm, d: u32, cap: u32) Err!void {
    assert(cap <= small_cap);
    assert(slots(vm, d).len == 0);
    const e = try vm.heap.allocValues(.array, 0, cap * 3, .empty);
    const old = entries(vm, d);
    const count = dictCount(vm, d);
    assert(count <= cap);
    @memcpy(vm.heap.values(e)[0 .. count * 3], old[0 .. count * 3]);
    vm.heap.field(d, D.entries).* = .ref(e);
}

pub fn newDict(vm: *Vm, capacity: u32) Err!Value {
    return newDictCls(vm, vm.class(.dict), capacity, false);
}

// Rebuild the dict with room for `need` live entries, dropping deleted ones.
fn dictResize(vm: *Vm, d: u32, need: u32) Err!void {
    var nslots: u32 = 8;
    while (nslots * 2 < need * 3) nslots *= 2;
    const cap = nslots * 2 / 3;
    const e = try vm.heap.allocValues(.array, 0, cap * 3, .empty);
    const ix = try vm.heap.newRaw(.raw, 0, nslots * 4);
    const old = entries(vm, d);
    const count = dictCount(vm, d);
    const new_entries = vm.heap.values(e);
    const raw_bytes = vm.heap.data(ix);
    const table: [*]u32 = @ptrCast(@alignCast(raw_bytes.ptr));
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const key = old[i * 3 + 1];
        if (key == .empty) continue;
        new_entries[n * 3] = old[i * 3];
        new_entries[n * 3 + 1] = key;
        new_entries[n * 3 + 2] = old[i * 3 + 2];
        const hash = old[i * 3].asSmall();
        var slot = probeFree(table[0..nslots], hash);
        _ = &slot;
        table[slot] = n + 1;
        n += 1;
    }
    vm.heap.field(d, D.entries).* = .ref(e);
    vm.heap.field(d, D.index).* = .ref(ix);
    vm.heap.field(d, D.count).* = Value.small(n).?;
}

fn probeFree(table: []u32, hash_in: i64) u32 {
    const hash = fold(hash_in);
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (table[@intCast(i)] != 0) {
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
    return @intCast(i);
}

/// The slot a new key takes: the first free or deleted slot along its probe sequence, as
/// CPython's `find_empty_slot` reuses dummies. A delete and insert of one key, as `del e`
/// after `except ... as e` runs, then leave the chains no longer.
fn probeInsert(table: []u32, hash_in: i64) u32 {
    assert(table.len != 0);
    assert(std.math.isPowerOfTwo(table.len));
    const hash = fold(hash_in);
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (table[@intCast(i)] != 0 and table[@intCast(i)] != deleted) {
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
    return @intCast(i);
}

/// Find the entry for `key` with `hash`, or null. Keys compare natively.
fn find(vm: *Vm, d: u32, key: Value, hash_in: i64) Err!?u32 {
    const hash = fold(hash_in);
    const table = slots(vm, d);
    const e = entries(vm, d);
    if (table.len == 0) {
        var from: u32 = 0;
        while (scanSmall(e, dictCount(vm, d), from, hash)) |at| : (from = at + 1) {
            const k = e[at * 3 + 1];
            if (k == key) return at;
            const eq = try ops.eqNative(vm, k, key);
            if (eq == true) return at;
            if (eq == null) vm.eq_deferred = true;
        }
        return null;
    }
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (true) {
        const s = table[@intCast(i)];
        if (s == 0) return null;
        if (s != deleted) {
            const at = s - 1;
            if (e[at * 3].asSmall() == hash) {
                const k = e[at * 3 + 1];
                if (k == key) return at;
                const eq = try ops.eqNative(vm, k, key);
                if (eq == true) return at;
                if (eq == null) vm.eq_deferred = true;
            }
        }
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
}

/// Append to `out` the keys along the probe sequence of the folded `hash` whose stored hash
/// matches, in probe order, for a lookup whose keys compare in Python. Only that sequence can
/// hold the key, so the work is the chain's length, not the dict's.
pub fn dictCandidates(vm: *Vm, d: u32, hash: i64, out: u32) Err!void {
    const table = slots(vm, d);
    if (table.len == 0) {
        var from: u32 = 0;
        while (scanSmall(entries(vm, d), dictCount(vm, d), from, hash)) |at| : (from = at + 1) {
            try listAppend(vm, out, entries(vm, d)[at * 3 + 1]);
        }
        return;
    }
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    // Once `perturb` reaches zero, after 13 rounds, the probe visits every slot, and a table
    // always keeps an empty one, so `mask + 64` rounds reach the end of the chain.
    var round: u64 = 0;
    while (round <= mask + 64) : (round += 1) {
        const at = table[@intCast(i)];
        if (at == 0) return;
        if (at != deleted) {
            const e = entries(vm, d);
            if (e[(at - 1) * 3].asSmall() == hash) try listAppend(vm, out, e[(at - 1) * 3 + 1]);
        }
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
}

/// The value slot of `key` in dict `d`, or null when `d` lacks it or the probe fails, which
/// a caller's slow path then repeats. Allocates nothing.
pub fn dictValueSlot(vm: *Vm, d: u32, key: Value, hash: i64) ?*Value {
    const at = (find(vm, d, key, fold(hash)) catch return null) orelse return null;
    return &entries(vm, d)[at * 3 + 2];
}

/// Store `value` under `key` unless a key of the same hash needs a Python `__eq__` to tell,
/// and report whether it stored. A false return leaves the dict unchanged.
pub fn dictSetIfNative(vm: *Vm, d: u32, key: Value, value: Value, hash: i64) Err!bool {
    vm.eq_deferred = false;
    if (dictLen(vm, d) != 0 and try find(vm, d, key, fold(hash)) == null and vm.eq_deferred) return false;
    try dictSetHashed(vm, d, key, value, hash);
    return true;
}

/// The key equal to the string `bytes` with hash `h`, for interning without a new cell.
pub fn dictFindStr(vm: *Vm, d: u32, bytes: []const u8, hash_in: i64) ?Value {
    const hash = fold(hash_in);
    const table = slots(vm, d);
    const e = entries(vm, d);
    if (table.len == 0) {
        var from: u32 = 0;
        while (scanSmall(e, dictCount(vm, d), from, hash)) |at| : (from = at + 1) {
            const k = e[at * 3 + 1];
            if (text.isExactStr(vm, k) and std.mem.eql(u8, text.slice(vm, k), bytes)) return k;
        }
        return null;
    }
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (true) {
        const s = table[@intCast(i)];
        if (s == 0) return null;
        if (s != deleted) {
            const at = s - 1;
            if (e[at * 3].asSmall() == hash) {
                const k = e[at * 3 + 1];
                if (text.isExactStr(vm, k) and std.mem.eql(u8, text.slice(vm, k), bytes)) return k;
            }
        }
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
}

/// Marks the index slot of entry `at` deleted, in a dict that has an index table.
fn unindex(vm: *Vm, d: u32, at: u32, hash: i64) void {
    if (slots(vm, d).len == 0) return;
    slots(vm, d)[slotOf(vm, d, at, hash)] = deleted;
}

fn slotOf(vm: *Vm, d: u32, entry: u32, hash_in: i64) u32 {
    const hash = fold(hash_in);
    const table = slots(vm, d);
    const mask: u64 = table.len - 1;
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (table[@intCast(i)] != entry + 1) {
        perturb >>= 5;
        i = (i * 5 + perturb + 1) & mask;
    }
    return @intCast(i);
}

/// The hash of a key that hashes natively. Callers with arbitrary keys use `ops.hashOf`.
fn nativeHash(vm: *Vm, key: Value) Err!i64 {
    return try ops.hashOf(vm, key) orelse vm.raiseMsg(.SystemError, "a dict key needs a Python hash here");
}

pub fn dictGetHashed(vm: *Vm, d: u32, key: Value, hash_in: i64) Err!?Value {
    const hash = fold(hash_in);
    if (dictLen(vm, d) == 0) return null;
    const at = try find(vm, d, key, hash) orelse return null;
    return entries(vm, d)[at * 3 + 2];
}

pub fn dictDeleteHashed(vm: *Vm, d: u32, key: Value, hash_in: i64) Err!bool {
    touch(vm, d);
    const hash = fold(hash_in);
    if (dictLen(vm, d) == 0) return false;
    const at = try find(vm, d, key, hash) orelse return false;
    unindex(vm, d, at, hash);
    clearEntry(vm, entries(vm, d), at);
    vm.heap.field(d, D.used).* = Value.small(dictLen(vm, d) - 1).?;
    return true;
}

/// The position of `key`'s entry, for a cache that later checks the key at that position.
pub fn dictIndex(vm: *Vm, d: u32, key: Value) Err!?u32 {
    if (dictLen(vm, d) == 0) return null;
    return find(vm, d, key, try nativeHash(vm, key));
}

pub fn dictGet(vm: *Vm, d: u32, key: Value) Err!?Value {
    if (dictLen(vm, d) == 0) return null;
    const hash = try nativeHash(vm, key);
    const at = try find(vm, d, key, hash) orelse return null;
    return entries(vm, d)[at * 3 + 2];
}

/// A namespace read that also accepts a dict subclass.
pub fn dictGetAny(vm: *Vm, d: u32, key: Value) Err!?Value {
    if (vm.heap.kind(d) != .dict) return null;
    return dictGet(vm, d, key);
}

/// Clears the attribute cache when `d` is a class's dict.
inline fn touch(vm: *Vm, d: u32) void {
    if (vm.heap.header(d).flags & heap_mod.class_dict != 0) vm.attr_epoch +%= 1;
}

pub fn dictSetHashed(vm: *Vm, d: u32, key: Value, value: Value, hash_in: i64) Err!void {
    touch(vm, d);
    const hash = fold(hash_in);
    if (try find(vm, d, key, hash)) |at| {
        entries(vm, d)[at * 3 + 2] = value;
        return;
    }
    if (reusesTail(vm, d, key, value, hash)) return;
    var count = dictCount(vm, d);
    if (slots(vm, d).len == 0 and count != dictLen(vm, d)) try indexSmall(vm, d);
    const room: u32 = @intCast(entries(vm, d).len / 3);
    if (slots(vm, d).len == 0 and count == room and count < small_cap) {
        try growSmall(vm, d, @min(small_cap, @max(2, count * 2)));
    } else if (count == room) {
        try dictResize(vm, d, dictLen(vm, d) + 1 + (dictLen(vm, d) >> 1));
        count = dictCount(vm, d);
    }
    const e = entries(vm, d);
    e[count * 3] = Value.small(hash).?;
    e[count * 3 + 1] = key;
    e[count * 3 + 2] = value;
    if (slots(vm, d).len != 0) slots(vm, d)[probeInsert(slots(vm, d), hash)] = count + 1;
    vm.heap.field(d, D.count).* = Value.small(count + 1).?;
    vm.heap.field(d, D.used).* = Value.small(dictLen(vm, d) + 1).?;
}

/// Store `key`, absent from the dict, in the last entry when a delete of the same string left
/// it, as `del e` after `except ... as e` and the next `e` do. The entry keeps its number,
/// so the entries array does not fill and caches of the other entries hold. The count stays,
/// which `Vm.cachedBuiltin` reads as no new key: the key returns to its old entry, and
/// `Vm.rememberGlobal` records no builtin that such an entry names.
fn reusesTail(vm: *Vm, d: u32, key: Value, value: Value, hash: i64) bool {
    const count = dictCount(vm, d);
    if (count == 0 or !text.isExactStr(vm, key)) return false;
    const e = entries(vm, d);
    const t = (count - 1) * 3;
    if (e[t + 1] != .empty or e[t + 2] != key or e[t].asSmall() != hash) return false;
    // A small dict with another deleted entry takes an index first, as `small_cap` requires.
    if (slots(vm, d).len == 0 and dictLen(vm, d) + 1 != count) return false;
    e[t + 1] = key;
    e[t + 2] = value;
    if (slots(vm, d).len != 0) slots(vm, d)[probeInsert(slots(vm, d), hash)] = count;
    vm.heap.field(d, D.used).* = Value.small(dictLen(vm, d) + 1).?;
    assert(dictLen(vm, d) <= count);
    return true;
}

/// Whether the last entry is a deleted `key` that `reusesTail` may restore.
pub fn tailHolds(vm: *const Vm, d: u32, key: Value) bool {
    const count = dictCount(vm, d);
    if (count == 0) return false;
    const e = entries(vm, d);
    return e[(count - 1) * 3 + 1] == .empty and e[(count - 1) * 3 + 2] == key;
}

/// Clears the deleted entry `at`. An exact string key stays in its value field, so
/// `reusesTail` can restore the entry. Strings have no finalizers, and other keys go at
/// once, as CPython drops them.
fn clearEntry(vm: *const Vm, e: []Value, at: u32) void {
    const key = e[at * 3 + 1];
    assert(key != .empty);
    e[at * 3 + 1] = .empty;
    e[at * 3 + 2] = if (text.isExactStr(vm, key)) key else .none;
}

pub fn dictSet(vm: *Vm, d: u32, key: Value, value: Value) Err!void {
    const hash = try nativeHash(vm, key);
    return dictSetHashed(vm, d, key, value, hash);
}

pub fn dictDelete(vm: *Vm, d: u32, key: Value) Err!bool {
    touch(vm, d);
    if (dictLen(vm, d) == 0) return false;
    const hash = try nativeHash(vm, key);
    const at = try find(vm, d, key, hash) orelse return false;
    unindex(vm, d, at, hash);
    clearEntry(vm, entries(vm, d), at);
    vm.heap.field(d, D.used).* = Value.small(dictLen(vm, d) - 1).?;
    return true;
}

pub const Entry = struct { key: Value, value: Value, hash: i64 };

/// Iterates a dict's live entries in insertion order. The dict must not change meanwhile.
pub const DictIter = struct {
    d: u32,
    i: u32 = 0,

    pub fn init(vm: *Vm, d: u32) DictIter {
        _ = vm;
        return .{ .d = d };
    }

    pub fn next(it: *DictIter, vm: *Vm) ?Entry {
        const e = entries(vm, it.d);
        const count = dictCount(vm, it.d);
        while (it.i < count) {
            const at = it.i;
            it.i += 1;
            const key = e[at * 3 + 1];
            if (key == .empty) continue;
            return .{ .key = key, .value = e[at * 3 + 2], .hash = e[at * 3].asSmall() };
        }
        return null;
    }
};

/// The entry at position `pos` or later, for iterators: returns the entry and the next position.
pub fn dictEntryAt(vm: *Vm, d: u32, pos: u32) ?struct { Entry, u32 } {
    const e = entries(vm, d);
    const count = dictCount(vm, d);
    var i = pos;
    while (i < count) : (i += 1) {
        const key = e[i * 3 + 1];
        if (key == .empty) continue;
        return .{ .{ .key = key, .value = e[i * 3 + 2], .hash = e[i * 3].asSmall() }, i + 1 };
    }
    return null;
}

pub fn copyDict(vm: *Vm, d: u32) Err!Value {
    const out = try newDict(vm, dictLen(vm, d));
    var it = DictIter.init(vm, d);
    while (it.next(vm)) |entry| try dictSetHashed(vm, out.asRef(), entry.key, entry.value, entry.hash);
    return out;
}

pub fn dictClear(vm: *Vm, d: u32) void {
    touch(vm, d);
    vm.heap.field(d, D.used).* = Value.small(0).?;
    vm.heap.field(d, D.count).* = Value.small(0).?;
    vm.heap.field(d, D.entries).* = .none;
    vm.heap.field(d, D.index).* = .none;
}

/// The keys of a `build_map` hash natively, or the prelude builds the dict.
pub fn newDictFrom(vm: *Vm, items: []const Value) Err!Outcome {
    const n: u32 = @intCast(items.len / 2);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (try ops.hashOf(vm, items[i * 2]) == null) {
            const t = try object.newTuple(vm, items);
            return vm.preludeCall("_dict_from_pairs", &.{t});
        }
    }
    const d = try newDict(vm, n);
    i = 0;
    while (i < n) : (i += 1) try dictSet(vm, d.asRef(), items[i * 2], items[i * 2 + 1]);
    return .{ .value = d };
}

pub fn dictSetValue(vm: *Vm, dict: Value, key: Value, value: Value) Err!Outcome {
    const hash = try ops.hashOf(vm, key) orelse return vm.preludeCall("_setitem_slow", &.{ dict, key, value });
    try dictSetHashed(vm, dict.asRef(), key, value, hash);
    return .none;
}

pub fn dictUpdateValue(vm: *Vm, dict: Value, other: Value) Err!Outcome {
    if (other.isRef() and vm.heap.kind(other.asRef()) == .dict and object.classOf(vm, other) == vm.class(.dict)) {
        // A key whose equality needs Python sends the whole update there. Storing a key
        // again stores the same value, so the keys stored before stay as they were.
        var it = DictIter.init(vm, other.asRef());
        while (it.next(vm)) |entry| {
            if (!try dictSetIfNative(vm, dict.asRef(), entry.key, entry.value, entry.hash)) break;
        } else return .none;
    }
    return vm.preludeCall("_dict_update", &.{ dict, other });
}

/// Merge keywords for a call, refusing a name given twice.
pub fn dictMergeValue(vm: *Vm, dict: Value, other: Value) Err!Outcome {
    if (other.isRef() and vm.heap.kind(other.asRef()) == .dict) {
        // A collection runs the instruction again from its start, so every key is checked and
        // the room reserved before the first insert. A partial merge would make the retry see
        // its own keys as given twice.
        const d = dict.asRef();
        var check = DictIter.init(vm, other.asRef());
        while (check.next(vm)) |entry| {
            if (!text.isStr(vm, entry.key)) return vm.raiseMsg(.TypeError, "keywords must be strings");
            if (try dictGetHashed(vm, d, entry.key, entry.hash) != null) {
                return vm.typeError("got multiple values for keyword argument '{s}'", .{text.slice(vm, entry.key)});
            }
        }
        const added = dictLen(vm, other.asRef());
        // A small dict with a deleted entry takes its index table here as well.
        if (slots(vm, d).len == 0 and dictCount(vm, d) != dictLen(vm, d)) try indexSmall(vm, d);
        if (dictCount(vm, d) + added > entries(vm, d).len / 3) try dictResize(vm, d, dictLen(vm, d) + added);
        const before = dictLen(vm, d);
        var it = DictIter.init(vm, other.asRef());
        while (it.next(vm)) |entry| try dictSetHashed(vm, d, entry.key, entry.value, entry.hash);
        assert(dictLen(vm, d) == before + added);
        return .none;
    }
    return vm.preludeCall("_dict_merge", &.{ dict, other });
}

// Sets: [used, fill, mask, table, finger]. The table holds hash and key pairs: a free slot
// has key `empty`, a deleted one `dummy` with hash -1.

pub const S = struct {
    pub const used = 0;
    pub const fill = 1;
    pub const mask = 2;
    pub const table = 3;
    pub const finger = 4;
    pub const hash = 5;
    pub const fields = 6;
};

const linear_probes = 9;
const min_size = 8;

/// How the per-key set functions read their fields: inlined in native builds, where set
/// algebra reads them for each key, and called in WebAssembly, where copies cost module bytes.
const key_call: std.builtin.CallModifier = if (@import("builtin").cpu.arch.isWasm()) .auto else .always_inline;

fn sInt(vm: *const Vm, s: u32, f: u32) u32 {
    return @intCast(vm.heap.field(s, f).asSmall());
}

fn sSet(vm: *Vm, s: u32, f: u32, v: u64) void {
    vm.heap.field(s, f).* = Value.small(v).?;
}

pub fn setLen(vm: *const Vm, s: u32) u32 {
    return sInt(vm, s, S.used);
}

fn setTable(vm: *const Vm, s: u32) []Value {
    return vm.heap.values(vm.heap.field(s, S.table).asRef());
}

pub fn newSetCls(vm: *Vm, cls: u32, frozen: bool, extra_dict: bool) Err!Value {
    _ = frozen;
    const table = try vm.heap.allocValues(.array, 0, 2 * min_size, .empty);
    const s = try vm.heap.allocValues(if (isFrozenCls(vm, cls)) .frozenset else .set, cls, if (extra_dict) S.fields + 1 else S.fields, .none);
    if (extra_dict) vm.heap.header(s).flags |= heap_mod.has_dict;
    sSet(vm, s, S.used, 0);
    sSet(vm, s, S.fill, 0);
    sSet(vm, s, S.mask, min_size - 1);
    sSet(vm, s, S.finger, 0);
    vm.heap.field(s, S.table).* = .ref(table);
    vm.heap.field(s, S.hash).* = .none;
    return .ref(s);
}

fn isFrozenCls(vm: *Vm, cls: u32) bool {
    return object.isSubclass(vm, cls, vm.class(.frozenset));
}

pub fn newSet(vm: *Vm) Err!Value {
    return newSetCls(vm, vm.class(.set), false, false);
}

fn insertClean(table: []Value, mask: u64, key: Value, hash_in: i64) void {
    const hash = fold(hash_in);
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    while (true) {
        if (table[@intCast(2 * i + 1)] == .empty) break;
        // A lookup jumps from the first entry of a run, not from its last, so a full run leaves
        // `i` where it was.
        if (i + linear_probes <= mask) {
            const free = for (1..1 + linear_probes) |step| {
                if (table[@intCast(2 * (i + step) + 1)] == .empty) break step;
            } else null;
            if (free) |step| {
                i += step;
                break;
            }
        }
        perturb >>= 5;
        i = (i * 5 + 1 + perturb) & mask;
    }
    assert(i <= mask);
    assert(table[@intCast(2 * i + 1)] == .empty);
    table[@intCast(2 * i)] = Value.small(hash).?;
    table[@intCast(2 * i + 1)] = key;
}

fn setResize(vm: *Vm, s: u32, minused: u64) Err!void {
    var size: u64 = min_size;
    while (size <= minused) size <<= 1;
    const fill = sInt(vm, s, S.fill);
    const used = sInt(vm, s, S.used);
    const old_mask = sInt(vm, s, S.mask);
    if (size == min_size and old_mask == min_size - 1 and fill == used) return;
    const table = try vm.heap.allocValues(.array, 0, @intCast(2 * size), .empty);
    const old = setTable(vm, s);
    const new = vm.heap.values(table);
    for (0..old_mask + 1) |i| {
        const key = old[2 * i + 1];
        if (key == .empty or key == .dummy) continue;
        insertClean(new, size - 1, key, old[2 * i].asSmall());
    }
    vm.heap.field(s, S.table).* = .ref(table);
    sSet(vm, s, S.mask, size - 1);
    sSet(vm, s, S.fill, used);
}

/// True when `s` may hold a key whose equality runs in Python.
pub fn setPythonKeys(vm: *const Vm, s: u32) bool {
    return vm.heap.header(s).flags & heap_mod.python_keys != 0;
}

// The most keys inside one tuple key that `comparesInPython` inspects before it assumes one
// of them compares in Python.
const scan_max = 32;

/// True when comparing `key` for equality may run a Python `__eq__`: an instance of a class
/// that defines one, or a tuple or frozenset that may hold one. A tuple nested past
/// `scan_max` keys counts as Python, which only sends its set down the slow path.
pub fn comparesInPython(vm: *const Vm, key: Value) bool {
    var stack: [scan_max]Value = undefined;
    var len: u32 = 1;
    stack[0] = key;
    var seen: u32 = 0;
    while (len > 0) {
        len -= 1;
        const v = stack[len];
        if (!v.isRef()) continue;
        const kind = vm.heap.kind(v.asRef());
        if (kind == .str) continue;
        seen += 1;
        if (seen > scan_max) return true;
        const cls = object.classOf(vm, v);
        if (!object.isBuiltinClass(vm, cls)) {
            if (object.layout(vm, cls) & vm_mod.custom_eq != 0) return true;
        }
        switch (kind) {
            .frozenset, .set => if (setPythonKeys(vm, v.asRef())) return true,
            .tuple => for (object.tupleItems(vm, v.asRef())) |item| {
                if (!item.isRef()) continue;
                if (len == scan_max) return true;
                stack[len] = item;
                len += 1;
            },
            else => {},
        }
    }
    assert(seen <= scan_max);
    return false;
}

fn markKey(vm: *Vm, s: u32, key: Value) void {
    if (!key.isRef() or setPythonKeys(vm, s)) return;
    if (comparesInPython(vm, key)) vm.heap.header(s).flags |= heap_mod.python_keys;
}

/// `set_add_entry`. Keys compare natively, so a caller sends a set with
/// `setPythonKeys` or a key that `comparesInPython` through the prelude instead.
pub fn setAddHashed(vm: *Vm, s: u32, key: Value, hash_in: i64) Err!void {
    const hash = fold(hash_in);
    // Reserve a resize before touching the table, so a failed allocation changes nothing.
    const fill = @call(key_call, sInt, .{ vm, s, S.fill });
    const mask = @call(key_call, sInt, .{ vm, s, S.mask });
    if (@as(u64, fill + 1) * 5 >= @as(u64, mask) * 3) {
        if (try setFind(vm, s, key, hash) != null) return;
        const used = @call(key_call, sInt, .{ vm, s, S.used }) + 1;
        // Insert into a copy of the table that has room, then resize as CPython does after it.
        try setResizeAfterAdd(vm, s, key, hash, if (used > 50000) used * 2 else used * 4);
        return;
    }
    _ = try setInsert(vm, s, key, hash);
}

// The insert that pushes `fill` past the threshold: insert, then resize. The resize result is
// the same as resizing after an in-place insert, which is what CPython does.
fn setResizeAfterAdd(vm: *Vm, s: u32, key: Value, hash_in: i64, minused: u64) Err!void {
    const hash = fold(hash_in);
    var size: u64 = min_size;
    while (size <= minused) size <<= 1;
    const table = try vm.heap.allocValues(.array, 0, @intCast(2 * size), .empty);
    // Insert in place first, as CPython does, so the old table order decides the new one.
    const fill = sInt(vm, s, S.fill);
    const inserted = try setInsert(vm, s, key, hash);
    assert(inserted);
    // A key that took a deleted slot leaves `fill` alone, and CPython then skips the resize.
    if (sInt(vm, s, S.fill) == fill) return;
    const old = setTable(vm, s);
    const new = vm.heap.values(table);
    const old_mask = sInt(vm, s, S.mask);
    for (0..old_mask + 1) |i| {
        const k = old[2 * i + 1];
        if (k == .empty or k == .dummy) continue;
        insertClean(new, size - 1, k, old[2 * i].asSmall());
    }
    vm.heap.field(s, S.table).* = .ref(table);
    sSet(vm, s, S.mask, size - 1);
    sSet(vm, s, S.fill, sInt(vm, s, S.used));
}

// Insert without resizing. Returns false when the key was present.
fn setInsert(vm: *Vm, s: u32, key: Value, hash_in: i64) Err!bool {
    const hash = fold(hash_in);
    const mask: u64 = @call(key_call, sInt, .{ vm, s, S.mask });
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    var freeslot: ?u64 = null;
    const table = @call(key_call, setTable, .{ vm, s });
    while (true) {
        var probes: u32 = if (i + linear_probes <= mask) linear_probes else 0;
        var j = i;
        while (true) {
            const k = table[@intCast(2 * j + 1)];
            if (k == .empty) {
                const slot = freeslot orelse j;
                table[@intCast(2 * slot)] = Value.small(hash).?;
                table[@intCast(2 * slot + 1)] = key;
                const used = @call(key_call, sInt, .{ vm, s, S.used });
                @call(key_call, sSet, .{ vm, s, S.used, used + 1 });
                if (freeslot == null) {
                    const fill = @call(key_call, sInt, .{ vm, s, S.fill });
                    @call(key_call, sSet, .{ vm, s, S.fill, fill + 1 });
                }
                markKey(vm, s, key);
                return true;
            }
            const h = table[@intCast(2 * j)].asSmall();
            if (h == hash and k != .dummy) {
                if (k == key or (try ops.eqNative(vm, k, key)) == true) return false;
            } else if (h == -1 and k == .dummy) {
                freeslot = j;
            }
            if (probes == 0) break;
            probes -= 1;
            j += 1;
        }
        perturb >>= 5;
        i = (i * 5 + 1 + perturb) & mask;
    }
}

/// The table slot holding `key`, or null.
pub fn setFind(vm: *Vm, s: u32, key: Value, hash_in: i64) Err!?u32 {
    const hash = fold(hash_in);
    const mask: u64 = @call(key_call, sInt, .{ vm, s, S.mask });
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    const table = @call(key_call, setTable, .{ vm, s });
    while (true) {
        var probes: u32 = if (i + linear_probes <= mask) linear_probes else 0;
        var j = i;
        while (true) {
            const k = table[@intCast(2 * j + 1)];
            if (k == .empty) return null;
            if (table[@intCast(2 * j)].asSmall() == hash and k != .dummy) {
                if (k == key or (try ops.eqNative(vm, k, key)) == true) return @intCast(j);
            }
            if (probes == 0) break;
            probes -= 1;
            j += 1;
        }
        perturb >>= 5;
        i = (i * 5 + 1 + perturb) & mask;
    }
}

pub fn setDiscardHashed(vm: *Vm, s: u32, key: Value, hash_in: i64) Err!bool {
    const hash = fold(hash_in);
    const slot = try setFind(vm, s, key, hash) orelse return false;
    const table = setTable(vm, s);
    table[2 * slot] = Value.small(-1).?;
    table[2 * slot + 1] = .dummy;
    sSet(vm, s, S.used, sInt(vm, s, S.used) - 1);
    return true;
}

/// Iterates a set's keys in table order.
/// Append to `out` the keys along the probe sequence of the folded `hash` whose stored hash
/// matches, in the order `setFind` visits them.
pub fn setCandidates(vm: *Vm, s: u32, hash: i64, out: u32) Err!void {
    const mask: u64 = sInt(vm, s, S.mask);
    var perturb: u64 = @bitCast(hash);
    var i: u64 = perturb & mask;
    // The rounds reach an empty slot for the reason `dictCandidates` states.
    var round: u64 = 0;
    while (round <= mask + 64) : (round += 1) {
        var probes: u32 = if (i + linear_probes <= mask) linear_probes else 0;
        var j = i;
        while (true) {
            const table = setTable(vm, s);
            const k = table[@intCast(2 * j + 1)];
            if (k == .empty) return;
            if (k != .dummy and table[@intCast(2 * j)].asSmall() == hash) try listAppend(vm, out, k);
            if (probes == 0) break;
            probes -= 1;
            j += 1;
        }
        perturb >>= 5;
        i = (i * 5 + 1 + perturb) & mask;
    }
}

pub const SetIter = struct {
    s: u32,
    i: u32 = 0,

    pub fn next(it: *SetIter, vm: *Vm) ?Entry {
        const table = @call(key_call, setTable, .{ vm, it.s });
        const size = @call(key_call, sInt, .{ vm, it.s, S.mask }) + 1;
        while (it.i < size) {
            const at = it.i;
            it.i += 1;
            const k = table[2 * at + 1];
            if (k == .empty or k == .dummy) continue;
            return .{ .key = k, .value = .none, .hash = table[2 * at].asSmall() };
        }
        return null;
    }
};

/// True when set algebra on `a` and `b` may compare their keys natively.
pub fn setsNative(vm: *const Vm, a: u32, b: u32) bool {
    return !setPythonKeys(vm, a) and !setPythonKeys(vm, b);
}

/// `set_merge`: add every key of the set `other` to `s`. Merging into a nonempty `s` needs
/// `setsNative`, since its keys compare natively.
pub fn setMerge(vm: *Vm, s: u32, other: u32) Err!void {
    if (s == other or setLen(vm, other) == 0) return;
    assert(sInt(vm, s, S.fill) == 0 or setsNative(vm, s, other));
    vm.heap.header(s).flags |= vm.heap.header(other).flags & heap_mod.python_keys;
    const fill = sInt(vm, s, S.fill);
    const ou = setLen(vm, other);
    if (@as(u64, fill + ou) * 5 >= @as(u64, sInt(vm, s, S.mask)) * 3) {
        try setResize(vm, s, @as(u64, sInt(vm, s, S.used) + ou) * 2);
    }
    const mask = sInt(vm, s, S.mask);
    const omask = sInt(vm, other, S.mask);
    if (sInt(vm, s, S.fill) == 0 and mask == omask and sInt(vm, other, S.fill) == ou) {
        const dst = setTable(vm, s);
        const src = setTable(vm, other);
        for (0..mask + 1) |i| {
            if (src[2 * i + 1] == .empty) continue;
            dst[2 * i] = src[2 * i];
            dst[2 * i + 1] = src[2 * i + 1];
        }
        sSet(vm, s, S.fill, sInt(vm, other, S.fill));
        sSet(vm, s, S.used, ou);
        return;
    }
    if (sInt(vm, s, S.fill) == 0) {
        const dst = setTable(vm, s);
        const src = setTable(vm, other);
        for (0..omask + 1) |i| {
            const k = src[2 * i + 1];
            if (k == .empty or k == .dummy) continue;
            insertClean(dst, mask, k, src[2 * i].asSmall());
        }
        sSet(vm, s, S.fill, ou);
        sSet(vm, s, S.used, ou);
        return;
    }
    var i: u32 = 0;
    while (i <= omask) : (i += 1) {
        const src = setTable(vm, other);
        const k = src[2 * i + 1];
        if (k == .empty or k == .dummy) continue;
        try setAddHashed(vm, s, k, src[2 * i].asSmall());
    }
}

/// `set_update_dict`: add a dict's keys after one resize.
pub fn setUpdateDict(vm: *Vm, s: u32, d: u32) Err!void {
    const n = dictLen(vm, d);
    if (@as(u64, sInt(vm, s, S.fill) + n) * 5 >= @as(u64, sInt(vm, s, S.mask)) * 3) {
        try setResize(vm, s, @as(u64, sInt(vm, s, S.used) + n) * 2);
    }
    var it = DictIter.init(vm, d);
    while (it.next(vm)) |entry| try setAddHashed(vm, s, entry.key, entry.hash);
}

pub fn setAddValue(vm: *Vm, set: Value, key: Value) Err!Outcome {
    const hash = try ops.hashOf(vm, key) orelse return vm.preludeCall("_set_add_slow", &.{ set, key });
    if (setPythonKeys(vm, set.asRef())) return vm.preludeCall("_set_add_slow", &.{ set, key });
    try setAddHashed(vm, set.asRef(), key, hash);
    return .none;
}

pub fn setUpdateValue(vm: *Vm, set: Value, other: Value) Err!Outcome {
    if (sInt(vm, set.asRef(), S.fill) > 0 and setPythonKeys(vm, set.asRef())) {
        return vm.preludeCall("_set_update", &.{ set, other });
    }
    if (other.isRef()) {
        const k = vm.heap.kind(other.asRef());
        if (k == .set or k == .frozenset) {
            if (sInt(vm, set.asRef(), S.fill) > 0 and setPythonKeys(vm, other.asRef())) {
                return vm.preludeCall("_set_update", &.{ set, other });
            }
            try setMerge(vm, set.asRef(), other.asRef());
            return .none;
        }
        if (k == .dict and object.classOf(vm, other) == vm.class(.dict)) {
            try setUpdateDict(vm, set.asRef(), other.asRef());
            return .none;
        }
    }
    if (other.isRef() and vm.heap.kind(other.asRef()) == .range) {
        if (try setUpdateRange(vm, set.asRef(), other.asRef())) return .none;
    }
    if (try iterItems(vm, other)) |items| {
        for (items) |item| if (try ops.hashOf(vm, item) == null) return vm.preludeCall("_set_update", &.{ set, other });
        var i: usize = 0;
        while (i < items.len) : (i += 1) {
            const again = (try fastItems(vm, other)).?;
            const item = again[i];
            try setAddHashed(vm, set.asRef(), item, (try ops.hashOf(vm, item)).?);
        }
        return .none;
    }
    if (text.isStr(vm, other)) return vm.preludeCall("_set_update", &.{ set, other });
    return vm.preludeCall("_set_update", &.{ set, other });
}

/// Adds the ints of a range with small bounds to the set `s` in the range's order, as
/// `_set_update` adds them, and returns false for other bounds. A retry after a failed
/// allocation adds the same ints again, which changes nothing. It charges `n / 16 + 1` units
/// of fuel for `n` ints, as `sum_items` charges for its additions.
fn setUpdateRange(vm: *Vm, s: u32, r: u32) Err!bool {
    const f = vm.heap.values(r);
    for (f[0..3]) |b| if (!b.isSmall()) return false;
    const start = f[0].asSmall();
    const stop = f[1].asSmall();
    const step = f[2].asSmall();
    assert(step != 0);
    const span: i64 = if (step > 0) stop - start else start - stop;
    const stride: i64 = @intCast(@abs(step));
    const n: u64 = if (span <= 0) 0 else @intCast(@divFloor(span - 1, stride) + 1);
    try vm.charge(n / 16 + 1);
    var k: u64 = 0;
    while (k < n) : (k += 1) {
        const v = Value.small(start + @as(i64, @intCast(k)) * step).?;
        try setAddHashed(vm, s, v, (try ops.hashOf(vm, v)).?);
    }
    assert(k == n);
    return true;
}

pub fn newSetFrom(vm: *Vm, items: []const Value) Err!Outcome {
    for (items) |item| {
        if (try ops.hashOf(vm, item) == null) {
            const t = try object.newTuple(vm, items);
            return vm.preludeCall("_set_from", &.{t});
        }
    }
    const s = try newSet(vm);
    for (items) |item| try setAddHashed(vm, s.asRef(), item, (try ops.hashOf(vm, item)).?);
    return .{ .value = s };
}

/// Empties a set, as `set.clear()`: a fresh minimal table.
pub fn setClear(vm: *Vm, s: u32) Err!void {
    const table = try vm.heap.allocValues(.array, 0, 2 * min_size, .empty);
    vm.heap.field(s, S.table).* = .ref(table);
    sSet(vm, s, S.used, 0);
    sSet(vm, s, S.fill, 0);
    sSet(vm, s, S.mask, min_size - 1);
}

/// Moves the table of `from` into `s`, for operations that build their result aside.
pub fn setReplace(vm: *Vm, s: u32, from: u32) void {
    for ([_]u32{ S.used, S.fill, S.mask, S.table }) |f| vm.heap.field(s, f).* = vm.heap.field(from, f).*;
}

/// Resizes away dummies when more than a quarter of the table holds them, as
/// `set_difference_update` does.
pub fn setShrinkDummies(vm: *Vm, s: u32) Err!void {
    const fill = sInt(vm, s, S.fill);
    const used = sInt(vm, s, S.used);
    if (fill - used <= sInt(vm, s, S.mask) / 4) return;
    try setResize(vm, s, if (used > 50000) @as(u64, used) * 2 else @as(u64, used) * 4);
}

/// The last live entry of a dict, for `popitem`.
pub fn dictLastEntry(vm: *Vm, d: u32) ?Entry {
    const e = entries(vm, d);
    var i = dictCount(vm, d);
    while (i > 0) {
        i -= 1;
        const key = e[i * 3 + 1];
        if (key == .empty) continue;
        return .{ .key = key, .value = e[i * 3 + 2], .hash = e[i * 3].asSmall() };
    }
    return null;
}

/// `set.pop()`: the first live slot at or after the finger, as CPython's `set_pop`.
pub fn setPop(vm: *Vm, s: u32) Err!Value {
    assert(setLen(vm, s) > 0);
    const mask = sInt(vm, s, S.mask);
    const table = setTable(vm, s);
    var i = sInt(vm, s, S.finger) & mask;
    while (table[2 * i + 1] == .empty or table[2 * i + 1] == .dummy) {
        i += 1;
        if (i > mask) i = 0;
    }
    const key = table[2 * i + 1];
    table[2 * i] = Value.small(-1).?;
    table[2 * i + 1] = .dummy;
    sSet(vm, s, S.used, sInt(vm, s, S.used) - 1);
    sSet(vm, s, S.finger, i + 1);
    return key;
}
