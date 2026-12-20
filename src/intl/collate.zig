//! The Unicode Collation Algorithm over the CLDR root collation, as ICU's root collator computes
//! it, with the tailorings a locale file carries. A string goes to NFD, then to collation
//! elements: contractions (with discontiguous matching), prefix mappings, implicit weights for
//! Han and unassigned code points, numeric collation, variable weighting (shifted when
//! punctuation is ignored) and caseFirst. Locales add tailored letters and expansions, script
//! reordering and a Han order of their own.
//!
//! The root (`data/collation.zint`, written by `gen/collation.mjs`) holds the packed elements,
//! Han's radical-stroke order, the canonical decompositions and the combining classes. Every
//! collator shares it, and no locale file repeats it.
//!
//! Comparison streams: each string decodes through a window of 256 code points, and each level
//! walks the elements again, so a comparison holds no buffer that grows with its strings. A
//! numeric run of more than 254 significant digits starts a new number, as ICU's does.
//! Departures: a segment of more than 128 combining marks loses canonical order past the
//! window, and the surface passes a lone surrogate as U+FFFD.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/collate.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");

const Table = data.Table;

const root_bytes = @embedFile("data/collation.zint");
const implicit_word: u32 = 0xFFFF_FFFF;

/// One collation element. `p` is the primary as a sort key: the main weight in the high half
/// (0: ignorable), a sub-weight for tailored, numeric and reordered primaries in the low half.
pub const Ce = struct {
    p: u64,
    s: u16,
    t: u8,
    /// 0 lower, 1 mixed, 2 upper.
    case: u8,
};

/// Row flags of a locale's collation, as `gen/collation.mjs` writes them.
pub const Flag = struct {
    pub const tones: u16 = 1;
    pub const vi: u16 = 2;
    pub const ko: u16 = 4;
    pub const hu: u16 = 8;
    pub const dotted: u16 = 16;
    pub const ignore: u16 = 32;
    pub const upper: u16 = 64;
    pub const after: u16 = 128;
    pub const kana: u16 = 256;
};

/// The script groups a locale's collation moves next to Latin (CLDR's reorder codes).
fn word(t: Table, row: u32, col: u16) u32 {
    assert(col + 1 < t.columns);
    return @as(u32, t.cell(row, col)) | @as(u32, t.cell(row, col + 1)) << 16;
}

/// The root collation's tables, read in place.
pub const Root = struct {
    var_top: u32,
    trailing: u32,
    common_s: u16,
    common_t: u8,
    digit_zero: u32,
    unified: Table,
    map: Table,
    contr: Table,
    seq: Table,
    pool: Table,
    prefix: Table,
    zeros: Table,
    han: Table,
    decomp: Table,
    dpool: Table,
    ccc: Table,
    groups: Table,

    pub fn open() Root {
        const f = data.File.open(root_bytes, .collation) catch unreachable;
        const consts = f.table(1).?;
        const r: Root = .{
            .var_top = consts.cell(0, 0),
            .trailing = consts.cell(0, 1),
            .common_s = consts.cell(0, 2) << 3,
            .common_t = @intCast(consts.cell(0, 3)),
            .digit_zero = consts.cell(0, 4),
            .unified = f.table(2).?,
            .map = f.table(3).?,
            .contr = f.table(4).?,
            .seq = f.table(5).?,
            .pool = f.table(6).?,
            .prefix = f.table(7).?,
            .zeros = f.table(8).?,
            .han = f.table(9).?,
            .decomp = f.table(10).?,
            .dpool = f.table(11).?,
            .ccc = f.table(12).?,
            .groups = f.table(13).?,
        };
        assert(r.trailing > r.var_top);
        assert(r.map.rows > 0);
        return r;
    }

    /// The main keys of a script group's primaries, such as `Cyrl`'s. Han's are the implicit
    /// ones, by radical and strokes or a locale's order.
    pub fn group(r: *const Root, code: []const u8) ?[2]u64 {
        if (code.len != 4) return null;
        if (std.mem.eql(u8, code, "Hani")) return .{ 0x1_0000, 0x4_0000 - 1 };
        const a = @as(u16, code[0]) | @as(u16, code[1]) << 8;
        const b = @as(u16, code[2]) | @as(u16, code[3]) << 8;
        var i: u32 = 0;
        while (i < r.groups.rows) : (i += 1) {
            if (r.groups.cell(i, 0) != a or r.groups.cell(i, 1) != b) continue;
            return .{ r.mainKey(r.groups.cell(i, 2)), r.mainKey(r.groups.cell(i, 3)) };
        }
        assert(i == r.groups.rows);
        return null;
    }

    /// The sort-key position of a primary rank: implicit primaries sit between the explicit
    /// ones and the trailing ones (U+FFFD, U+FFFF).
    pub fn mainKey(r: *const Root, rank: u32) u64 {
        assert(r.trailing > 0);
        if (rank + 1 < r.trailing) return rank;
        // U+FDD1's primary: between Han and the other implicit primaries.
        if (rank + 1 == r.trailing) return 0x4_0000;
        return @as(u64, rank) + 0x20_0000;
    }

    pub fn unpack(r: *const Root, w: u32) Ce {
        const rank = w >> 16;
        const e: Ce = .{
            .p = if (rank == 0) 0 else r.mainKey(rank) << 32,
            .s = @intCast(((w >> 7) & 0x1FF) << 3),
            .t = @intCast((w >> 2) & 31),
            .case = @intCast(w & 3),
        };
        assert(e.case <= 3);
        return e;
    }

    /// The radical-stroke position of a Han code point.
    pub fn hanPosition(r: *const Root, cp: u21) ?u64 {
        if (cp < 0x3400) return null;
        var in = false;
        var i: u32 = 0;
        while (i < r.unified.rows) : (i += 1) {
            if (cp >= word(r.unified, i, 0) and cp <= word(r.unified, i, 2)) in = true;
        }
        if (!in) return null;
        var lo: u32 = 0;
        var hi: u32 = r.han.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (runStart(r.han, mid) <= cp) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const v = runValue(r.han, lo - 1);
        assert(runStart(r.han, lo - 1) <= cp);
        return (v >> 18) + (cp - runStart(r.han, lo - 1));
    }

    /// Implicit weights, after the table's explicit primaries: Han by radical and strokes,
    /// then everything else by code point.
    fn implicit(r: *const Root, cp: u21, t: u8, case: u8) Ce {
        const key: u64 = if (r.hanPosition(cp)) |at| 0x1_0000 + at else 0x4_0001 + @as(u64, cp);
        assert(key > 0);
        return .{ .p = key << 32, .s = r.common_s, .t = t, .case = case };
    }

    pub fn pushWords(r: *const Root, e: u32, q: *Queue) void {
        const at = e >> 5;
        const n = e & 31;
        var i: u32 = 0;
        while (i < n) {
            const w = word(r.pool, at + i, 0);
            if (w == implicit_word and i + 1 < n) {
                const x = word(r.pool, at + i + 1, 0);
                q.push(r.implicit(@intCast(x & 0x1F_FFFF), @intCast((x >> 21) & 31), @intCast((x >> 26) & 3)));
                i += 2;
            } else {
                q.push(r.unpack(w));
                i += 1;
            }
        }
        assert(i >= n);
    }

    /// The map entry whose run holds `cp`: its head and word.
    fn entry(r: *const Root, cp: u21) ?[2]u32 {
        var lo: u32 = 0;
        var hi: u32 = r.map.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (word(r.map, mid, 0) >> 11 <= cp) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const head = word(r.map, lo - 1, 0);
        if (cp - (head >> 11) > head & 0x1FF) return null;
        assert(head >> 11 <= cp);
        return .{ head, word(r.map, lo - 1, 2) };
    }

    /// The elements of one code point without context.
    pub fn single(r: *const Root, cp: u21, q: *Queue) void {
        const e = r.entry(cp) orelse return q.push(r.implicit(cp, r.common_t, 0));
        const start = e[0] >> 11;
        switch ((e[0] >> 9) & 3) {
            0 => q.push(r.unpack(e[1] + ((cp - start) << 16))),
            1 => q.push(r.unpack(e[1])),
            else => r.pushWords(e[1], q),
        }
    }

    /// The first element of one code point without context.
    pub fn first(r: *const Root, cp: u21) Ce {
        const e = r.entry(cp) orelse return r.implicit(cp, r.common_t, 0);
        const start = e[0] >> 11;
        switch ((e[0] >> 9) & 3) {
            0 => return r.unpack(e[1] + ((cp - start) << 16)),
            1 => return r.unpack(e[1]),
            else => {
                const w = word(r.pool, e[1] >> 5, 0);
                if (w != implicit_word) return r.unpack(w);
                const x = word(r.pool, (e[1] >> 5) + 1, 0);
                return r.implicit(@intCast(x & 0x1F_FFFF), @intCast((x >> 21) & 31), @intCast((x >> 26) & 3));
            },
        }
    }

    /// The canonical combining class of `cp`.
    pub fn combining(r: *const Root, cp: u21) u8 {
        if (cp < 0x300) return 0;
        var lo: u32 = 0;
        var hi: u32 = r.ccc.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (word(r.ccc, mid, 0) <= cp) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return 0;
        const start = word(r.ccc, lo - 1, 0);
        assert(start <= cp);
        if (cp - start >= r.ccc.cell(lo - 1, 2)) return 0;
        return @intCast(r.ccc.cell(lo - 1, 3));
    }

    /// The canonical decomposition of `cp` into `out`, and its length.
    fn decompose(r: *const Root, cp: u21, out: *[4]u21) u8 {
        if (cp >= 0xAC00 and cp <= 0xD7A3) {
            const s = cp - 0xAC00;
            out[0] = 0x1100 + s / 588;
            out[1] = 0x1161 + s % 588 / 28;
            out[2] = 0x11A7 + s % 28;
            return if (s % 28 == 0) 2 else 3;
        }
        out[0] = cp;
        if (cp < 0xC0) return 1;
        var lo: u32 = 0;
        var hi: u32 = r.decomp.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const key = @as(u32, r.decomp.cell(mid, 0)) | @as(u32, r.decomp.cell(mid, 1) & 0xFF) << 16;
            if (key == cp) {
                const n: u8 = @intCast(@min(r.decomp.cell(mid, 1) >> 8, 4));
                const at = r.decomp.cell(mid, 2);
                for (0..n) |k| out[k] = @intCast(word(r.dpool, at + @as(u32, @intCast(k)), 0) & 0x1F_FFFF);
                return n;
            }
            if (key < cp) lo = mid + 1 else hi = mid;
        }
        assert(lo <= r.decomp.rows);
        return 1;
    }

    /// The zero of the decimal digit run that holds `cp`, as its digit value.
    pub fn digit(r: *const Root, cp: u21) ?u8 {
        if (cp < 0x30) return null;
        if (cp <= 0x39) return @intCast(cp - 0x30);
        if (cp < 0x660) return null;
        var lo: u32 = 0;
        var hi: u32 = r.zeros.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (word(r.zeros, mid, 0) <= cp) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const zero = word(r.zeros, lo - 1, 0);
        assert(zero <= cp);
        return if (cp - zero < 10) @intCast(cp - zero) else null;
    }

    /// The prefix mapping of `cp` after `before`.
    pub fn prefixOf(r: *const Root, before: u21, cp: u21) ?u32 {
        var lo: u32 = 0;
        var hi: u32 = r.prefix.rows;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (word(r.prefix, mid, 0) < cp) lo = mid + 1 else hi = mid;
        }
        while (lo < r.prefix.rows and word(r.prefix, lo, 0) == cp) : (lo += 1) {
            if (word(r.prefix, lo, 2) == before) return word(r.prefix, lo, 4);
        }
        assert(lo <= r.prefix.rows);
        return null;
    }
};

fn runValue(t: Table, i: u32) u64 {
    return @as(u64, t.cell(i, 0)) | @as(u64, t.cell(i, 1)) << 16 | @as(u64, t.cell(i, 2)) << 32;
}

fn runStart(t: Table, i: u32) u64 {
    return (runValue(t, i) & 0x3_FFFF) + 0x3400;
}

/// The elements one position yields. A position yields at most 31 pool words, so 64 holds
/// every one, and a full queue drops what it cannot hold.
pub const Queue = struct {
    items: [64]Ce = undefined,
    len: u32 = 0,

    pub fn push(q: *Queue, e: Ce) void {
        if (q.len == q.items.len) return;
        q.items[q.len] = e;
        q.len += 1;
    }
};

const window_len: u32 = 256;

/// A string in NFD through a window of code points. `pos` is the position being collated,
/// and the code point before it stays in the window for prefix mappings.
pub const Text = struct {
    root: *const Root,
    src: []const u8,
    at: u32 = 0,
    cps: [window_len]u21 = undefined,
    cls: [window_len]u8 = undefined,
    used: [window_len]bool = undefined,
    len: u32 = 0,
    pos: u32 = 0,
    stage: [4]u21 = undefined,
    stage_len: u8 = 0,
    stage_at: u8 = 0,

    pub fn reset(t: *Text) void {
        t.at = 0;
        t.len = 0;
        t.pos = 0;
        t.stage_len = 0;
        t.stage_at = 0;
    }

    /// The next code point of the NFD text, not yet in the window.
    fn peek(t: *Text) ?u21 {
        if (t.stage_at == t.stage_len) {
            if (t.at >= t.src.len) return null;
            const cp = decodeNext(t.src, &t.at);
            t.stage_len = t.root.decompose(cp, &t.stage);
            t.stage_at = 0;
        }
        assert(t.stage_at < t.stage_len);
        return t.stage[t.stage_at];
    }

    /// Appends the next code point in canonical order, or returns false at the end.
    fn appendOne(t: *Text) bool {
        if (t.len == window_len) return false;
        const cp = t.peek() orelse return false;
        t.stage_at += 1;
        const c = t.root.combining(cp);
        var k = t.len;
        t.cps[k] = cp;
        t.cls[k] = c;
        t.used[k] = false;
        t.len += 1;
        while (c != 0 and k > t.pos and t.cls[k - 1] > c) : (k -= 1) {
            std.mem.swap(u21, &t.cps[k - 1], &t.cps[k]);
            std.mem.swap(u8, &t.cls[k - 1], &t.cls[k]);
        }
        assert(t.len <= window_len);
        return true;
    }

    /// Fills the window through index `i` and the end of its segment, as far as the text goes.
    pub fn ensure(t: *Text, i: u32) void {
        while (t.len <= i) if (!t.appendOne()) return;
        while (t.peek()) |cp| {
            if (t.root.combining(cp) == 0) return;
            if (!t.appendOne()) return;
        }
    }

    pub fn get(t: *Text, i: u32) ?u21 {
        t.ensure(i);
        return if (i < t.len) t.cps[i] else null;
    }

    /// Moves to the next position, sliding the window when it passes its middle.
    pub fn advance(t: *Text) void {
        assert(t.pos < t.len);
        t.pos += 1;
        if (t.pos <= window_len / 2) return;
        const shift = t.pos - 1;
        const keep = t.len - shift;
        @memmove(t.cps[0..keep], t.cps[shift..t.len]);
        @memmove(t.cls[0..keep], t.cls[shift..t.len]);
        @memmove(t.used[0..keep], t.used[shift..t.len]);
        t.len = keep;
        t.pos = 1;
        assert(t.len >= 1);
    }
};

/// The next code point of UTF-8 text, U+FFFD for each byte of an invalid sequence.
pub fn decodeNext(src: []const u8, at: *u32) u21 {
    const b = src[at.*];
    if (b < 0x80) {
        at.* += 1;
        return b;
    }
    const n = std.unicode.utf8ByteSequenceLength(b) catch {
        at.* += 1;
        return 0xFFFD;
    };
    if (at.* + n > src.len) {
        at.* += 1;
        return 0xFFFD;
    }
    const cp = std.unicode.utf8Decode(src[at.*..][0..n]) catch {
        at.* += 1;
        return 0xFFFD;
    };
    at.* += n;
    assert(at.* <= src.len);
    return cp;
}
