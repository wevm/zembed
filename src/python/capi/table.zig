//! An open-addressing table of nonzero `u64` keys to `u64` values in the C heap, with linear
//! probing and backward-shift deletion, so lookups never scan the whole table. The bridge
//! keeps two: guest identities to mirrors, and foreign addresses to handles.
const std = @import("std");
const assert = std.debug.assert;
const cheap = @import("cheap.zig");

/// One entry: a nonzero key and its value.
pub const Slot = extern struct { key: u64, value: u64 };

pub const Table = struct {
    slots: [*]Slot = undefined,
    /// A power of two, or 0 before the first insert.
    cap: u32 = 0,
    len: u32 = 0,

    fn index(t: *const Table, key: u64) u32 {
        assert(t.cap != 0);
        const mixed = key *% 0x9E37_79B9_7F4A_7C15;
        return @intCast((mixed >> 32) & (t.cap - 1));
    }

    pub fn get(t: *const Table, key: u64) ?u64 {
        assert(key != 0);
        if (t.cap == 0) return null;
        var i = t.index(key);
        var probes: u32 = 0;
        while (probes < t.cap) : (probes += 1) {
            const s = t.slots[i];
            if (s.key == key) return s.value;
            if (s.key == 0) return null;
            i = (i + 1) & (t.cap - 1);
        }
        return null;
    }

    /// The entry in slot `i`, or null when the slot is empty, so a checker can visit each.
    pub fn at(t: *const Table, i: u32) ?Slot {
        assert(i < t.cap);
        const s = t.slots[i];
        if (s.key == 0) return null;
        assert(s.value != 0);
        return s;
    }

    /// Insert or replace `key`. Returns false when the C heap cannot grow the table.
    pub fn put(t: *Table, heap: *cheap.Heap, key: u64, value: u64) bool {
        assert(key != 0);
        if ((t.len + 1) * 4 > t.cap * 3) {
            if (!t.grow(heap)) return false;
        }
        var i = t.index(key);
        var probes: u32 = 0;
        while (probes < t.cap) : (probes += 1) {
            const s = &t.slots[i];
            if (s.key == key) {
                s.value = value;
                return true;
            }
            if (s.key == 0) {
                s.* = .{ .key = key, .value = value };
                t.len += 1;
                return true;
            }
            i = (i + 1) & (t.cap - 1);
        }
        unreachable;
    }

    pub fn remove(t: *Table, key: u64) void {
        assert(key != 0);
        if (t.cap == 0) return;
        var i = t.index(key);
        var probes: u32 = 0;
        while (probes < t.cap) : (probes += 1) {
            if (t.slots[i].key == 0) return;
            if (t.slots[i].key == key) break;
            i = (i + 1) & (t.cap - 1);
        } else return;
        // Shift each later entry of the run back into the hole it may fill.
        var hole = i;
        var j = (i + 1) & (t.cap - 1);
        var steps: u32 = 0;
        while (t.slots[j].key != 0 and steps < t.cap) : (steps += 1) {
            const home = t.index(t.slots[j].key);
            const from_hole = (j -% hole) & (t.cap - 1);
            const from_home = (j -% home) & (t.cap - 1);
            if (from_home >= from_hole) {
                t.slots[hole] = t.slots[j];
                hole = j;
            }
            j = (j + 1) & (t.cap - 1);
        }
        t.slots[hole] = .{ .key = 0, .value = 0 };
        t.len -= 1;
    }

    fn grow(t: *Table, heap: *cheap.Heap) bool {
        const cap: u32 = if (t.cap == 0) 64 else t.cap * 2;
        const raw = heap.alloc(@as(usize, cap) * @sizeOf(Slot)) orelse return false;
        const fresh: [*]Slot = @ptrCast(raw);
        @memset(fresh[0..cap], .{ .key = 0, .value = 0 });
        const old = t.slots;
        const old_cap = t.cap;
        t.slots = fresh;
        t.cap = cap;
        t.len = 0;
        for (old[0..old_cap]) |s| {
            if (s.key != 0) assert(t.put(heap, s.key, s.value));
        }
        if (old_cap != 0) heap.free(@ptrCast(old));
        assert(t.len * 4 <= t.cap * 3);
        return true;
    }
};
