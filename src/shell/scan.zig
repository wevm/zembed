//! Byte scans over whole buffers with SIMD vectors: substring search, byte counts and line
//! starts. The utilities search a file in one pass with these instead of splitting it into
//! lines first, so a line without a match costs a few vector compares. Targets without
//! vectors, such as wasm without simd128, take the scalar loops.
const std = @import("std");
const assert = std.debug.assert;

const max_len = std.math.maxInt(u32);
const lanes = std.simd.suggestVectorLength(u8) orelse 1;
const vectors = std.simd.suggestVectorLength(u8) != null;
const Block = @Vector(lanes, u8);
const Bits = @Int(.unsigned, lanes);

/// The first offset at or after `from` where `pin` starts in `hay`, or null. Each vector
/// step compares the bytes at the pin's first and last offsets for every start at once,
/// and only starts where both match compare the bytes between (W. Muła, "SIMD-friendly
/// algorithms for substring searching", 2016).
pub fn find(hay: []const u8, from: u32, pin: []const u8) ?u32 {
    assert(hay.len <= max_len);
    assert(pin.len > 0);
    if (pin.len > hay.len or from > hay.len - pin.len) return null;
    if (pin.len == 1) {
        const at = std.mem.findScalarPos(u8, hay, from, pin[0]) orelse return null;
        return @intCast(at);
    }
    const m: u32 = @intCast(pin.len);
    const end: u32 = @intCast(hay.len - pin.len + 1);
    const first: Block = @splat(pin[0]);
    const last: Block = @splat(pin[m - 1]);
    var pos = from;
    if (vectors) while (pos + lanes <= end) : (pos += lanes) {
        const a: Block = hay[pos..][0..lanes].*;
        const b: Block = hay[pos + m - 1 ..][0..lanes].*;
        var mask = @as(Bits, @bitCast(a == first)) & @as(Bits, @bitCast(b == last));
        while (mask != 0) : (mask &= mask - 1) {
            const i = pos + @ctz(mask);
            if (std.mem.eql(u8, hay[i + 1 ..][0 .. m - 2], pin[1 .. m - 1])) return i;
        }
    };
    while (pos < end) : (pos += 1) {
        if (hay[pos] == pin[0] and std.mem.eql(u8, hay[pos..][0..m], pin)) return pos;
    }
    assert(pos == end);
    return null;
}

/// The first offset at or after `from` where `pin` starts in `hay` with ASCII letters of
/// either case, or null, as `find` searches. Each vector lowers its ASCII capitals with a
/// subtract, a compare and an OR before the comparison.
pub fn findFold(hay: []const u8, from: u32, pin: []const u8) ?u32 {
    assert(hay.len <= max_len);
    assert(pin.len > 0);
    if (pin.len > hay.len or from > hay.len - pin.len) return null;
    const m: u32 = @intCast(pin.len);
    const end: u32 = @intCast(hay.len - pin.len + 1);
    const first: Block = @splat(std.ascii.toLower(pin[0]));
    const last: Block = @splat(std.ascii.toLower(pin[m - 1]));
    var pos = from;
    if (vectors) while (pos + lanes <= end) : (pos += lanes) {
        const a = lower(hay[pos..][0..lanes].*);
        const b = lower(hay[pos + m - 1 ..][0..lanes].*);
        var mask = @as(Bits, @bitCast(a == first)) & @as(Bits, @bitCast(b == last));
        while (mask != 0) : (mask &= mask - 1) {
            const i = pos + @ctz(mask);
            if (std.ascii.eqlIgnoreCase(hay[i..][0..m], pin)) return i;
        }
    };
    while (pos < end) : (pos += 1) {
        if (std.ascii.eqlIgnoreCase(hay[pos..][0..m], pin)) return pos;
    }
    assert(pos == end);
    return null;
}

fn lower(v: Block) Block {
    const upper = (v -% @as(Block, @splat('A'))) < @as(Block, @splat(26));
    return @select(u8, upper, v | @as(Block, @splat(0x20)), v);
}

/// The number of `byte` in `hay`.
pub fn count(hay: []const u8, byte: u8) u32 {
    assert(hay.len <= max_len);
    const want: Block = @splat(byte);
    var n: u32 = 0;
    var pos: usize = 0;
    if (vectors) while (pos + lanes <= hay.len) : (pos += lanes) {
        const a: Block = hay[pos..][0..lanes].*;
        n += @popCount(@as(Bits, @bitCast(a == want)));
    };
    for (hay[pos..]) |c| n += @intFromBool(c == byte);
    assert(n <= hay.len);
    return n;
}

/// The words in `hay`: runs of bytes other than ASCII whitespace (space and `\t` to `\r`).
/// A vector of starts is the non-blank bytes whose previous byte is blank.
pub fn words(hay: []const u8) u32 {
    assert(hay.len <= max_len);
    var n: u32 = 0;
    var blank_before: Bits = 1;
    var pos: usize = 0;
    if (vectors) while (pos + lanes <= hay.len) : (pos += lanes) {
        const v: Block = hay[pos..][0..lanes].*;
        const space: Bits = @bitCast(v == @as(Block, @splat(' ')));
        const control: Bits = @bitCast((v -% @as(Block, @splat(9))) < @as(Block, @splat(5)));
        const blank = space | control;
        const starts = ~blank & ((blank << 1) | blank_before);
        n += @popCount(starts);
        blank_before = blank >> (lanes - 1);
    };
    var inside = blank_before == 0;
    for (hay[pos..]) |c| {
        const word = !std.ascii.isWhitespace(c);
        n += @intFromBool(word and !inside);
        inside = word;
    }
    assert(n <= hay.len);
    return n;
}

/// The characters in `hay`: every byte that does not continue a UTF-8 sequence.
pub fn chars(hay: []const u8) u32 {
    assert(hay.len <= max_len);
    var n: u32 = 0;
    var pos: usize = 0;
    if (vectors) while (pos + lanes <= hay.len) : (pos += lanes) {
        const v: Block = hay[pos..][0..lanes].*;
        const tail = (v & @as(Block, @splat(0xc0))) == @as(Block, @splat(0x80));
        n += lanes - @as(u32, @popCount(@as(Bits, @bitCast(tail))));
    };
    for (hay[pos..]) |c| n += @intFromBool(c & 0xc0 != 0x80);
    assert(n <= hay.len);
    return n;
}

/// The offset after the `n`th `byte` in `hay`, or its length when it holds fewer. Whole
/// vectors count with popcounts, and only the vector that holds the `n`th one is searched.
pub fn nth(hay: []const u8, byte: u8, n: u64) u32 {
    assert(hay.len <= max_len);
    if (n == 0) return 0;
    const want: Block = @splat(byte);
    var left = n;
    var pos: u32 = 0;
    if (vectors) while (pos + lanes <= hay.len) : (pos += lanes) {
        const v: Block = hay[pos..][0..lanes].*;
        var mask: Bits = @bitCast(v == want);
        const found: u32 = @popCount(mask);
        if (found >= left) {
            for (1..@intCast(left)) |_| mask &= mask - 1;
            return pos + @ctz(mask) + 1;
        }
        left -= found;
    };
    for (hay[pos..], pos..) |c, i| if (c == byte) {
        left -= 1;
        if (left == 0) return @intCast(i + 1);
    };
    return @intCast(hay.len);
}

/// The offset after the `n`th last `byte` in `hay`, or 0 when it holds fewer.
pub fn nthLast(hay: []const u8, byte: u8, n: u64) u32 {
    assert(hay.len <= max_len);
    assert(n > 0);
    const want: Block = @splat(byte);
    var left = n;
    var pos: u32 = @intCast(hay.len);
    if (vectors) while (pos >= lanes) : (pos -= lanes) {
        const v: Block = hay[pos - lanes ..][0..lanes].*;
        var mask: Bits = @bitCast(v == want);
        const found: u32 = @popCount(mask);
        if (found >= left) {
            // Drop the highest set bits until the `left`th from the top is the highest.
            for (1..@intCast(left)) |_| mask &= ~(@as(Bits, 1) << @intCast(lanes - 1 - @clz(mask)));
            return pos - @as(u32, @clz(mask));
        }
        left -= found;
    };
    while (pos > 0) : (pos -= 1) if (hay[pos - 1] == byte) {
        left -= 1;
        if (left == 0) return pos;
    };
    return 0;
}

/// The offset after the last `byte` in `hay[floor..at]`, or `floor` when it holds none.
pub fn after(hay: []const u8, floor: u32, at: u32, byte: u8) u32 {
    assert(floor <= at);
    assert(at <= hay.len);
    const want: Block = @splat(byte);
    var pos = at;
    if (vectors) while (pos >= floor + lanes) {
        const a: Block = hay[pos - lanes ..][0..lanes].*;
        const mask: Bits = @bitCast(a == want);
        if (mask != 0) return pos - @as(u32, @clz(mask));
        pos -= lanes;
    };
    while (pos > floor) : (pos -= 1) if (hay[pos - 1] == byte) return pos;
    assert(pos == floor);
    return floor;
}

/// Successive offsets in `hay` that hold `one` or `two`, found a vector at a time, so a
/// split on short fields costs one compare per vector instead of one search per field.
pub const Marks = struct {
    hay: []const u8,
    one: u8,
    two: u8,
    /// The offset of the block `mask` describes.
    base: u32 = 0,
    /// The offset of the next block to load.
    pos: u32 = 0,
    mask: Bits = 0,

    /// The next offset that holds either byte, or null past the end.
    pub fn next(m: *Marks) ?u32 {
        assert(m.hay.len <= max_len);
        assert(m.pos <= m.hay.len);
        for (0..m.hay.len / lanes + 2) |_| {
            if (m.mask != 0) {
                const at = m.base + @ctz(m.mask);
                m.mask &= m.mask - 1;
                return at;
            }
            if (m.pos == m.hay.len) return null;
            m.base = m.pos;
            if (vectors and m.pos + lanes <= m.hay.len) {
                const a: Block = m.hay[m.pos..][0..lanes].*;
                const hits = (a == @as(Block, @splat(m.one))) | (a == @as(Block, @splat(m.two)));
                m.mask = @bitCast(hits);
                m.pos += lanes;
                continue;
            }
            const n: u32 = @intCast(@min(lanes, m.hay.len - m.pos));
            for (m.hay[m.pos..][0..n], 0..) |c, i| {
                if (c == m.one or c == m.two) m.mask |= @as(Bits, 1) << @intCast(i);
            }
            m.pos += n;
        }
        unreachable;
    }
};
