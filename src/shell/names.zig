//! A comptime table of names for the lookups a shell makes once per command, such as its
//! builtins and reserved words. A lookup hashes the length and three bytes of the name, then
//! compares one stored name in the common case. `std.StaticStringMap` compares every name of
//! the same length in turn, and many builtin names have four bytes.
const std = @import("std");
const assert = std.debug.assert;

/// A table from each name in `entries` to a `V`. Each entry is `.{ name, value }`, or
/// `.{ name }` when `V` is `void`.
pub fn Map(comptime V: type, comptime entries: anytype) type {
    const count = entries.len;
    const size = comptime std.math.ceilPowerOfTwo(u32, count * 4) catch unreachable;
    const Slot = struct { name: []const u8 = "", value: V = undefined };
    const built = comptime blk: {
        @setEvalBranchQuota(100_000);
        var slots: [size]Slot = @splat(.{});
        var longest: u32 = 0;
        for (entries) |e| {
            const name: []const u8 = e[0];
            assert(name.len > 0);
            var at = hash(name) & (size - 1);
            var probes: u32 = 1;
            while (slots[at].name.len != 0) : (probes += 1) {
                if (std.mem.eql(u8, slots[at].name, name)) @compileError("duplicate name");
                at = (at + 1) & (size - 1);
            }
            slots[at] = .{ .name = name, .value = if (V == void) {} else e[1] };
            longest = @max(longest, probes);
        }
        break :blk .{ .slots = slots, .probes = longest };
    };
    return struct {
        const slots = built.slots;
        const probes = built.probes;

        /// Returns the value of `name`, or null when the table lacks it.
        pub fn get(name: []const u8) ?V {
            assert(probes <= size);
            if (name.len == 0) return null;
            var at = hash(name) & (size - 1);
            for (0..probes) |_| {
                const slot = &slots[at];
                if (slot.name.len == 0) return null;
                if (slot.name.len == name.len and std.mem.eql(u8, slot.name, name)) {
                    return slot.value;
                }
                at = (at + 1) & (size - 1);
            }
            return null;
        }

        /// Reports whether the table holds `name`.
        pub fn has(name: []const u8) bool {
            assert(probes > 0 or count == 0);
            return get(name) != null;
        }
    };
}

fn hash(name: []const u8) u32 {
    assert(name.len > 0);
    const n: u32 = @truncate(name.len);
    const first: u32 = name[0];
    const middle: u32 = name[name.len / 2];
    const last: u32 = name[name.len - 1];
    return (n *% 0x9e37) ^ (first *% 0x85eb) ^ (middle *% 0xc2b2) ^ (last *% 0x27d4) ^
        (last >> 3);
}
