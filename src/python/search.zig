//! Substring search in linear time for `str` and `bytes`: `find`, `rfind`, `count`, `split`,
//! `replace`, `partition` and `in`. A needle of at least `two_way_min` bytes uses the
//! Crochemore-Perrin two-way algorithm, which compares at most about 2n bytes for a haystack
//! of n bytes whatever the needle, as CPython's fastsearch does for long needles. Shorter
//! needles use std's search, whose worst case of `needle.len * n` comparisons stays below
//! 16n. The reverse search runs the same algorithm on the mirrored strings.
const std = @import("std");
const assert = std.debug.assert;

/// The shortest needle the two-way search handles.
const two_way_min = 16;

/// The byte index of `needle` in `hay` at or after `from`, or null.
pub fn find(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (from > hay.len) return null;
    if (needle.len < two_way_min) return findShort(hay, needle, from);
    const at = twoWay(false, hay[from..], needle) orelse return null;
    assert(std.mem.eql(u8, hay[from + at ..][0..needle.len], needle));
    return from + at;
}

/// The byte index of a needle shorter than `two_way_min` in `hay` at or after `from`. A
/// vector scan finds each candidate's last byte, which in UTF-8 text is a continuation byte
/// rarer than a lead byte, and then the whole needle compares. The comparisons stay below
/// `needle.len * n`, as in std's search.
fn findShort(hay: []const u8, needle: []const u8, from: usize) ?usize {
    assert(needle.len < two_way_min);
    if (needle.len == 0) return if (from <= hay.len) from else null;
    if (needle.len > hay.len or from > hay.len - needle.len) return null;
    const last = needle.len - 1;
    var i = from + last;
    if (last != 0) {
        // Sixteen candidates at a time: only a start whose first and last bytes both match
        // compares the rest, so a frequent lead byte costs no scan call of its own.
        const V = @Vector(16, u8);
        const first: V = @splat(needle[0]);
        const final: V = @splat(needle[last]);
        var start = from;
        while (start + last + 16 <= hay.len) : (start += 16) {
            const a: V = hay[start..][0..16].*;
            const b: V = hay[start + last ..][0..16].*;
            var mask: u16 = @bitCast((a == first) & (b == final));
            while (mask != 0) : (mask &= mask - 1) {
                const at = start + @ctz(mask);
                if (std.mem.eql(u8, hay[at + 1 ..][0 .. last - 1], needle[1..last])) return at;
            }
        }
        i = start + last;
    }
    while (std.mem.indexOfScalarPos(u8, hay, i, needle[last])) |at| {
        const start = at - last;
        if (std.mem.eql(u8, hay[start..at], needle[0..last])) return start;
        i = at + 1;
    }
    return null;
}

/// The byte index of the last `needle` in `hay`, or null.
pub fn findLast(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len < two_way_min) return std.mem.lastIndexOf(u8, hay, needle);
    const at = twoWay(true, hay, needle) orelse return null;
    assert(at + needle.len <= hay.len);
    return hay.len - needle.len - at;
}

/// The number of non-overlapping `needle`s in `hay`. An empty needle counts every gap.
pub fn count(hay: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return hay.len + 1;
    var n: usize = 0;
    var i: usize = 0;
    while (find(hay, needle, i)) |at| {
        n += 1;
        i = at + needle.len;
    }
    assert(n <= hay.len / needle.len);
    return n;
}

/// The byte `i` of `s`, read from the end when `reverse`.
inline fn byteAt(comptime reverse: bool, s: []const u8, i: usize) u8 {
    return if (reverse) s[s.len - 1 - i] else s[i];
}

const Factor = struct { ell: i64, period: usize };

/// The maximal suffix of `x` under the byte order, or the reverse order when `flip`, and its
/// period, by Crochemore and Perrin's scan.
fn maxSuffix(comptime reverse: bool, x: []const u8, flip: bool) Factor {
    assert(x.len >= 2);
    var ms: i64 = -1;
    var j: usize = 0;
    var k: usize = 1;
    var p: usize = 1;
    while (j + k < x.len) {
        const a = byteAt(reverse, x, j + k);
        const b = byteAt(reverse, x, @intCast(ms + @as(i64, @intCast(k))));
        if (if (flip) a > b else a < b) {
            j += k;
            k = 1;
            p = @intCast(@as(i64, @intCast(j)) - ms);
        } else if (a == b) {
            if (k != p) {
                k += 1;
            } else {
                j += p;
                k = 1;
            }
        } else {
            ms = @intCast(j);
            j += 1;
            k = 1;
            p = 1;
        }
    }
    assert(p >= 1);
    return .{ .ell = ms, .period = p };
}

/// The offset of the first `x` in `y`, both read from the end when `reverse`, or null.
fn twoWay(comptime reverse: bool, y: []const u8, x: []const u8) ?usize {
    assert(x.len >= two_way_min);
    const m = x.len;
    if (y.len < m) return null;
    const less = maxSuffix(reverse, x, false);
    const greater = maxSuffix(reverse, x, true);
    const crit = if (less.ell > greater.ell) less else greater;
    const ell: usize = @intCast(crit.ell + 1);
    assert(ell < m);
    // The needle is periodic when its prefix before the critical position repeats at `period`.
    var periodic = crit.period + ell <= m;
    var i: usize = 0;
    while (periodic and i < ell) : (i += 1) {
        if (byteAt(reverse, x, i) != byteAt(reverse, x, i + crit.period)) periodic = false;
    }
    if (periodic) return searchPeriodic(reverse, y, x, ell, crit.period);
    return searchAperiodic(reverse, y, x, ell, @max(ell, m - ell) + 1);
}

/// The two-way search of a periodic needle, which remembers the prefix a shift by the period
/// already matched.
fn searchPeriodic(comptime reverse: bool, y: []const u8, x: []const u8, ell: usize, period: usize) ?usize {
    const m = x.len;
    assert(period < m);
    var memory: usize = 0;
    var j: usize = 0;
    while (j <= y.len - m) {
        var i = @max(ell, memory);
        while (i < m and byteAt(reverse, x, i) == byteAt(reverse, y, i + j)) i += 1;
        if (i < m) {
            j += i - ell + 1;
            memory = 0;
            continue;
        }
        var left = ell;
        while (left > memory and byteAt(reverse, x, left - 1) == byteAt(reverse, y, left - 1 + j)) left -= 1;
        if (left <= memory) return j;
        j += period;
        memory = m - period;
    }
    assert(j > y.len - m);
    return null;
}

/// The two-way search of a needle without a short period, which shifts by `shift` after a
/// mismatch left of the critical position.
fn searchAperiodic(comptime reverse: bool, y: []const u8, x: []const u8, ell: usize, shift: usize) ?usize {
    const m = x.len;
    assert(shift >= 1);
    var j: usize = 0;
    while (j <= y.len - m) {
        var i = ell;
        while (i < m and byteAt(reverse, x, i) == byteAt(reverse, y, i + j)) i += 1;
        if (i < m) {
            j += i - ell + 1;
            continue;
        }
        var left = ell;
        while (left > 0 and byteAt(reverse, x, left - 1) == byteAt(reverse, y, left - 1 + j)) left -= 1;
        if (left == 0) return j;
        j += shift;
    }
    assert(j > y.len - m);
    return null;
}
