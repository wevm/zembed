//! Unicode 17.0 default case conversion and UAX #15 normalization for UTF-16 strings.
//! `tools/unicode.zig` writes six tables. Each directory indexes blocks of 32 mappings
//! by first key and byte offset. Within a block, keys and outputs use delta varints.

const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("unicode.zig");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const blob = @embedFile("mappings.bin");
const Table = enum(u32) { lower, upper, class, canonical, compatibility, pairs };
// U+FDFA has the longest decomposition in Unicode 17.
const Sequence = [18]u32;

fn word(pos: u32) u32 {
    return std.mem.readInt(u32, blob[pos..][0..4], .little);
}

fn first(pos: u32) u64 {
    return std.mem.readInt(u64, blob[pos..][0..8], .little);
}

fn read(pos: *u32) u64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    while (shift <= 42) : (shift += 7) {
        const b = blob[pos.*];
        pos.* += 1;
        result |= @as(u64, b & 127) << shift;
        if (b < 128) return result;
    }
    unreachable;
}

fn lookup(table: Table, key: u64, out: *Sequence) u32 {
    const index = @backingInt(table) * 4;
    const base = word(index);
    const end = word(index + 4);
    var lo: u32 = 0;
    var hi = word(base);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (first(base + 4 + mid * 12) <= key) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return 0;
    const entry = base + 4 + (lo - 1) * 12;
    var current = first(entry);
    var pos = word(entry + 8);
    var cp: u32 = 0;
    assert(current <= key);
    assert(pos < end);
    for (0..32) |_| {
        if (pos == end) break;
        const gap = read(&pos);
        current += gap >> 1;
        if (current > key) break;
        const n: u32 = if (gap & 1 == 0) 1 else @intCast(read(&pos));
        for (out[0..n]) |*p| {
            const delta: u32 = @intCast(read(&pos));
            cp +%= (delta >> 1) ^ (0 -% (delta & 1));
            p.* = cp;
        }
        if (current == key) return n;
    }
    return 0;
}

const Input = struct {
    vm: *Vm,
    s: u32,
    i: u32 = 0,

    fn next(in: *Input) ?u32 {
        const heap = &in.vm.heap;
        const n = heap.strLen(in.s);
        if (in.i == n) return null;
        const high: u32 = heap.unit(in.s, in.i);
        in.i += 1;
        if (high -% 0xd800 >= 1024 or in.i == n) return high;
        const low: u32 = heap.unit(in.s, in.i);
        if (low -% 0xdc00 >= 1024) return high;
        in.i += 1;
        return 0x10000 + (high - 0xd800) * 1024 + low - 0xdc00;
    }
};

const Output = struct {
    vm: *Vm,
    at: u32 = 0,
    n: u32 = 0,
    wide: bool = false,

    fn allocate(out: *Output) Error!void {
        if (out.n > std.math.maxInt(u32) / 2) return error.NeedGc;
        out.at = try out.vm.heap.newString(out.n, out.wide);
        out.n = 0;
    }

    fn put(out: *Output, cp: u32) void {
        assert(cp <= 0x10ffff);
        out.wide = out.wide or cp >= 256;
        if (out.at != 0) {
            const heap = &out.vm.heap;
            if (!out.wide) {
                heap.narrowMut(out.at)[out.n] = @intCast(cp);
            } else if (cp < 65536) {
                heap.wideUnitsMut(out.at)[out.n] = @intCast(cp);
            } else {
                heap.wideUnitsMut(out.at)[out.n] = @intCast(0xd800 + ((cp - 65536) >> 10));
                heap.wideUnitsMut(out.at)[out.n + 1] = @intCast(0xdc00 + (cp & 1023));
            }
        }
        out.n +|= if (cp < 65536) 1 else 2;
    }
};

/// Final_Sigma ignores Case_Ignorable even for points that also have Cased.
fn adjacentCased(input: Input, before: bool) bool {
    var in = input;
    while (true) {
        const end = in.i;
        if (before) {
            if (end == 0) return false;
            in.i -= 1;
            const heap = &in.vm.heap;
            if (in.i != 0 and heap.unit(in.s, in.i) -% 0xdc00 < 1024 and
                heap.unit(in.s, in.i - 1) -% 0xd800 < 1024) in.i -= 1;
        }
        const start = in.i;
        const cp = in.next() orelse return false;
        if (!unicode.has("Case_Ignorable", cp)) return unicode.has("Cased", cp);
        if (before) in.i = start;
        assert(in.i != end);
    }
}

pub fn changeCase(vm: *Vm, s: u32, upper: bool) Error!u32 {
    var out = Output{ .vm = vm };
    for (0..2) |pass| {
        if (pass == 1) try out.allocate();
        var in = Input{ .vm = vm, .s = s };
        while (in.next()) |cp| {
            if (!upper and cp == 0x3a3 and adjacentCased(.{ .vm = vm, .s = s, .i = in.i - 1 }, true) and
                !adjacentCased(in, false))
            {
                out.put(0x3c2);
                continue;
            }
            var seq: Sequence = undefined;
            const n = lookup(if (upper) .upper else .lower, cp, &seq);
            if (n == 0) out.put(cp);
            for (seq[0..n]) |p| out.put(p);
        }
    }
    assert(out.n == vm.heap.strLen(out.at));
    return out.at;
}

fn decompose(cp: u32, compat: bool, seq: *Sequence) u32 {
    seq[0] = cp;
    var n: u32 = 1;
    var i: u32 = 0;
    // Expand the current point until it is a leaf of the UCD decomposition tree.
    while (i < n) {
        const p = seq[i];
        const syllable = p -% 0xac00;
        if (syllable < 11172) {
            assert(n == 1);
            seq[0] = 0x1100 + syllable / 588;
            seq[1] = 0x1161 + syllable / 28 % 21;
            seq[2] = 0x11a7 + syllable % 28;
            return if (syllable % 28 == 0) 2 else 3;
        }
        var sub: Sequence = undefined;
        var count = lookup(.canonical, p, &sub);
        if (count == 0 and compat) count = lookup(.compatibility, p, &sub);
        if (count == 0) {
            i += 1;
            continue;
        }
        assert(n + count - 1 <= seq.len);
        @memmove(seq[i + count ..][0 .. n - i - 1], seq[i + 1 .. n]);
        @memcpy(seq[i..][0..count], sub[0..count]);
        n += count - 1;
    }
    return n;
}

fn combine(a: u32, b: u32) ?u32 {
    if (a -% 0x1100 < 19 and b -% 0x1161 < 21)
        return 0xac00 + (a - 0x1100) * 588 + (b - 0x1161) * 28;
    if (a -% 0xac00 < 11172 and (a - 0xac00) % 28 == 0 and b -% 0x11a8 < 27)
        return a + b - 0x11a7;
    var seq: Sequence = undefined;
    if (lookup(.pairs, (@as(u64, a) << 21) | b, &seq) == 0) return null;
    return seq[0];
}

const Point = packed struct(u32) { cp: u24, class: u8 };

fn compose(points: []Point) []Point {
    var n: u32 = 0;
    var starter: ?u32 = null;
    var previous: u8 = 0;
    for (points) |p| {
        if (starter != null and (previous == 0 or previous < p.class)) {
            const base = &points[starter.?];
            if (combine(base.cp, p.cp)) |joined| {
                base.cp = @intCast(joined);
                continue;
            }
        }
        previous = p.class;
        if (previous == 0) starter = n;
        points[n] = p;
        n += 1;
    }
    assert(n <= points.len);
    return points[0..n];
}

/// Stable counting sort keeps a long run of combining marks linear in its length.
fn order(vm: *Vm, points: []Point) Error!void {
    var start: u32 = 0;
    while (start < points.len) {
        var end = start + 1;
        var sorted = true;
        while (end < points.len and points[end].class != 0) : (end += 1) {
            if (points[end].class < points[end - 1].class) sorted = false;
        }
        if (!sorted) {
            const temp = try vm.heap.rawCell(.bytes, (end - start) * 4);
            const copy = vm.heap.rawMut(Point, temp)[0 .. end - start];
            @memcpy(copy, points[start..end]);
            var indices: [256]u32 = @splat(0);
            for (copy) |p| indices[p.class] += 1;
            var pos = start;
            for (&indices) |*index| {
                const count = index.*;
                index.* = pos;
                pos += count;
            }
            assert(pos == end);
            for (copy) |p| {
                points[indices[p.class]] = p;
                indices[p.class] += 1;
            }
        }
        start = end;
    }
}

pub fn normalize(vm: *Vm, s: u32, compat: bool, composed: bool) Error!u32 {
    // Latin-1 contains neither combining marks nor characters that change under NFC.
    if (composed and !compat and !vm.heap.strWide(s)) return s;
    var in = Input{ .vm = vm, .s = s };
    var n: u32 = 0;
    var seq: Sequence = undefined;
    while (in.next()) |cp| n +|= decompose(cp, compat, &seq);
    if (n == 0) return s;
    if (n > std.math.maxInt(u32) / 4) return error.NeedGc;
    const storage = try vm.heap.rawCell(.bytes, n * 4);
    const points = vm.heap.rawMut(Point, storage)[0..n];
    in.i = 0;
    var i: u32 = 0;
    while (in.next()) |cp| {
        const len = decompose(cp, compat, &seq);
        for (seq[0..len]) |p| {
            var cc: Sequence = undefined;
            const class = if (lookup(.class, p, &cc) == 0) 0 else cc[0];
            points[i] = .{ .cp = @intCast(p), .class = @intCast(class) };
            i += 1;
        }
    }
    assert(i == n);
    try order(vm, points);
    const result = if (composed) compose(points) else points;
    var out = Output{ .vm = vm };
    for (result) |p| out.put(p.cp);
    try out.allocate();
    for (result) |p| out.put(p.cp);
    assert(out.n == vm.heap.strLen(out.at));
    return out.at;
}
