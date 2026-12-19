//! The LZMA codec of deferred image scripts (`tools/jsimage.zig`, `loadScript` in
//! `src/cell/cell.zig`). A deferred script decodes only when a cell first reads it, so this
//! codec spends decode time to save linked bytes, where `lz.zig` decodes the realm at start.
//!
//! The stream is raw LZMA1 with lc=3, lp=0 and pb=0, with no header and no end marker. The
//! caller stores the decoded length. The encoder parses each stretch of up to 4,096 positions
//! by price over hash chains of the whole input, so it runs at build time only.
//!
//! The decoder checks each distance and length against its output and each read against its
//! input, and returns `error.BadData` rather than asserting.

const std = @import("std");
const assert = std.debug.assert;

pub const DecodeError = error{BadData};
pub const CompressError = std.mem.Allocator.Error || std.Io.Writer.Error || error{TooLong};

/// The longest input `compress` takes: positions and distances fit 32 bits with room.
pub const max_input = 1 << 28;

const lc = 3;
const states = 12;
const min_len = 2;
const max_len = 273;
const len_states = 4;
const end_pos_model = 14;
const full_distances = 128;
const top: u32 = 1 << 24;
const prob_init: u16 = 1024;
/// A match this long ends the parse at its position.
const nice_len = 273;
/// The chain candidates each position compares.
const chain_depth = 48;
const hash4_bits = 20;
const hash3_bits = 16;

const LenModel = struct {
    choice: u16 = prob_init,
    choice2: u16 = prob_init,
    low: [8]u16 = @splat(prob_init),
    mid: [8]u16 = @splat(prob_init),
    high: [256]u16 = @splat(prob_init),
};

/// The adaptive probabilities. With pb=0 every position shares one position state.
const Model = struct {
    literal: [0x300 << lc]u16 = @splat(prob_init),
    is_match: [states]u16 = @splat(prob_init),
    is_rep: [states]u16 = @splat(prob_init),
    is_rep_g0: [states]u16 = @splat(prob_init),
    is_rep_g1: [states]u16 = @splat(prob_init),
    is_rep_g2: [states]u16 = @splat(prob_init),
    is_rep0_long: [states]u16 = @splat(prob_init),
    pos_slot: [len_states][64]u16 = @splat(@splat(prob_init)),
    pos: [1 + full_distances - end_pos_model]u16 = @splat(prob_init),
    alignment: [16]u16 = @splat(prob_init),
    len: LenModel = .{},
    rep_len: LenModel = .{},
};

fn afterLiteral(state: u32) u32 {
    assert(state < states);
    const next: u32 = if (state < 4) 0 else if (state < 10) state - 3 else state - 6;
    assert(next < 7);
    return next;
}

fn afterMatch(state: u32, short: u32, long: u32) u32 {
    assert(state < states);
    assert(short < long);
    return if (state < 7) short else long;
}

/// The range decoder over the whole compressed input.
const Decoder = struct {
    src: []const u8,
    at: u32,
    range: u32,
    code: u32,

    fn init(src: []const u8) DecodeError!Decoder {
        if (src.len < 5 or src.len > max_input) return error.BadData;
        if (src[0] != 0) return error.BadData;
        const code = std.mem.readInt(u32, src[1..5], .big);
        if (code == std.math.maxInt(u32)) return error.BadData;
        return .{ .src = src, .at = 5, .range = std.math.maxInt(u32), .code = code };
    }

    inline fn normalize(d: *Decoder) DecodeError!void {
        if (d.range >= top) return;
        if (d.at >= d.src.len) return error.BadData;
        d.range <<= 8;
        d.code = (d.code << 8) | d.src[d.at];
        d.at += 1;
    }

    inline fn bit(d: *Decoder, prob: *u16) DecodeError!u32 {
        const p: u32 = prob.*;
        assert(p > 0);
        assert(p < 1 << 11);
        const bound = (d.range >> 11) * p;
        var result: u32 = 0;
        if (d.code < bound) {
            d.range = bound;
            prob.* = @intCast(p + (((1 << 11) - p) >> 5));
        } else {
            d.range -= bound;
            d.code -= bound;
            prob.* = @intCast(p - (p >> 5));
            result = 1;
        }
        try d.normalize();
        return result;
    }

    fn tree(d: *Decoder, probs: []u16, bits: u5) DecodeError!u32 {
        assert(probs.len >= @as(u32, 1) << bits);
        assert(bits <= 8);
        var m: u32 = 1;
        for (0..bits) |_| m = (m << 1) | try d.bit(&probs[m]);
        return m - (@as(u32, 1) << bits);
    }

    fn reverse(d: *Decoder, probs: []u16, bits: u5) DecodeError!u32 {
        assert(probs.len >= @as(u32, 1) << bits);
        assert(bits <= 6);
        var m: u32 = 1;
        var symbol: u32 = 0;
        for (0..bits) |i| {
            const b = try d.bit(&probs[m]);
            m = (m << 1) | b;
            symbol |= b << @intCast(i);
        }
        return symbol;
    }

    fn direct(d: *Decoder, bits: u32) DecodeError!u32 {
        assert(bits > 0);
        assert(bits <= 26);
        var result: u32 = 0;
        for (0..bits) |_| {
            d.range >>= 1;
            d.code -%= d.range;
            const t = 0 -% (d.code >> 31);
            d.code +%= d.range & t;
            if (d.code == d.range) return error.BadData;
            try d.normalize();
            result = (result << 1) +% (t +% 1);
        }
        return result;
    }

    fn length(d: *Decoder, model: *LenModel) DecodeError!u32 {
        if (try d.bit(&model.choice) == 0) return try d.tree(&model.low, 3);
        if (try d.bit(&model.choice2) == 0) return 8 + try d.tree(&model.mid, 3);
        const len = 16 + try d.tree(&model.high, 8);
        assert(len <= max_len - min_len);
        return len;
    }

    fn distance(d: *Decoder, model: *Model, len: u32) DecodeError!u32 {
        assert(len <= max_len - min_len);
        const slot = try d.tree(&model.pos_slot[@min(len, len_states - 1)], 6);
        if (slot < 4) return slot;
        const bits: u5 = @intCast((slot >> 1) - 1);
        const base = (2 | (slot & 1)) << bits;
        if (slot < end_pos_model) return base + try d.reverse(model.pos[base - slot ..], bits);
        const high = try d.direct(bits - 4);
        return base +% (high << 4) +% try d.reverse(&model.alignment, 4);
    }

    fn literal(d: *Decoder, probs: []u16, matched: ?u8) DecodeError!u8 {
        assert(probs.len == 0x300);
        var symbol: u32 = 1;
        if (matched) |byte| {
            var match_byte: u32 = byte;
            while (symbol < 0x100) {
                const match_bit = (match_byte >> 7) & 1;
                match_byte <<= 1;
                const b = try d.bit(&probs[((1 + match_bit) << 8) + symbol]);
                symbol = (symbol << 1) | b;
                if (match_bit != b) break;
            }
        }
        while (symbol < 0x100) symbol = (symbol << 1) | try d.bit(&probs[symbol]);
        assert(symbol >= 0x100);
        return @truncate(symbol);
    }
};

/// Decodes `src` into exactly `dst`. Fails on input that is malformed or short.
pub fn decompress(src: []const u8, dst: []u8) DecodeError!void {
    if (dst.len > max_input) return error.BadData;
    var model: Model = .{};
    var d = try Decoder.init(src);
    var state: u32 = 0;
    var reps: [4]u32 = @splat(0);
    var pos: u32 = 0;
    const end: u32 = @intCast(dst.len);
    while (pos < end) {
        if (try d.bit(&model.is_match[state]) == 0) {
            const prev: u32 = if (pos == 0) 0 else dst[pos - 1];
            const probs = model.literal[0x300 * (prev >> (8 - lc)) ..][0..0x300];
            const matched: ?u8 = if (state >= 7) dst[pos - reps[0] - 1] else null;
            dst[pos] = try d.literal(probs, matched);
            pos += 1;
            state = afterLiteral(state);
            continue;
        }
        var len: u32 = 1;
        if (try d.bit(&model.is_rep[state]) == 0) {
            len = try d.length(&model.len);
            const dist = try d.distance(&model, len);
            // A copy first: an aggregate assigned to its own operand may alias.
            const old = reps;
            reps = .{ dist, old[0], old[1], old[2] };
            len += min_len;
            state = afterMatch(state, 7, 10);
        } else {
            if (pos == 0) return error.BadData;
            if (try d.bit(&model.is_rep_g0[state]) == 0) {
                if (try d.bit(&model.is_rep0_long[state]) == 1) len = 0;
            } else {
                var index: u32 = 1;
                if (try d.bit(&model.is_rep_g1[state]) == 1) {
                    index = 2 + try d.bit(&model.is_rep_g2[state]);
                }
                const dist = reps[index];
                std.mem.copyBackwards(u32, reps[1 .. index + 1], reps[0..index]);
                reps[0] = dist;
                len = 0;
            }
            if (len == 0) {
                len = min_len + try d.length(&model.rep_len);
                state = afterMatch(state, 8, 11);
            } else state = afterMatch(state, 9, 11);
        }
        // A distance at or past the output's start covers both a corrupt one and the end marker.
        if (reps[0] >= pos) return error.BadData;
        if (len > end - pos) return error.BadData;
        const from = pos - reps[0] - 1;
        for (0..len) |i| dst[pos + i] = dst[from + i];
        pos += len;
    }
    assert(pos == end);
}

/// The range encoder, whose carry propagates through a run of 0xff bytes.
const Encoder = struct {
    out: *std.Io.Writer,
    low: u64 = 0,
    range: u32 = std.math.maxInt(u32),
    cache: u8 = 0,
    cache_size: u64 = 1,

    fn shiftLow(e: *Encoder) std.Io.Writer.Error!void {
        assert(e.cache_size > 0);
        if (@as(u32, @truncate(e.low)) < 0xff000000 or (e.low >> 32) != 0) {
            const carry: u8 = @intCast(e.low >> 32);
            var byte = e.cache;
            while (e.cache_size > 0) : (e.cache_size -= 1) {
                try e.out.writeByte(byte +% carry);
                byte = 0xff;
            }
            e.cache = @truncate(e.low >> 24);
        }
        e.cache_size += 1;
        e.low = (e.low & 0x00ffffff) << 8;
        assert(e.low < 1 << 32);
    }

    fn bit(e: *Encoder, prob: *u16, value: u32) std.Io.Writer.Error!void {
        const p: u32 = prob.*;
        assert(value <= 1);
        assert(p > 0);
        assert(p < 1 << 11);
        const bound = (e.range >> 11) * p;
        if (value == 0) {
            e.range = bound;
            prob.* = @intCast(p + (((1 << 11) - p) >> 5));
        } else {
            e.low += bound;
            e.range -= bound;
            prob.* = @intCast(p - (p >> 5));
        }
        while (e.range < top) {
            e.range <<= 8;
            try e.shiftLow();
        }
    }

    fn tree(e: *Encoder, probs: []u16, bits: u5, symbol: u32) std.Io.Writer.Error!void {
        assert(symbol < @as(u32, 1) << bits);
        assert(probs.len >= @as(u32, 1) << bits);
        var m: u32 = 1;
        var i: u5 = bits;
        while (i > 0) {
            i -= 1;
            const b = (symbol >> i) & 1;
            try e.bit(&probs[m], b);
            m = (m << 1) | b;
        }
    }

    fn reverse(e: *Encoder, probs: []u16, bits: u5, symbol: u32) std.Io.Writer.Error!void {
        assert(symbol < @as(u32, 1) << bits);
        assert(probs.len >= @as(u32, 1) << bits);
        var m: u32 = 1;
        var rest = symbol;
        for (0..bits) |_| {
            const b = rest & 1;
            rest >>= 1;
            try e.bit(&probs[m], b);
            m = (m << 1) | b;
        }
    }

    fn direct(e: *Encoder, value: u32, bits: u5) std.Io.Writer.Error!void {
        assert(bits > 0);
        assert(value < @as(u32, 1) << bits);
        var i: u5 = bits;
        while (i > 0) {
            i -= 1;
            e.range >>= 1;
            if ((value >> i) & 1 == 1) e.low += e.range;
            while (e.range < top) {
                e.range <<= 8;
                try e.shiftLow();
            }
        }
    }

    fn length(e: *Encoder, model: *LenModel, len: u32) std.Io.Writer.Error!void {
        assert(len >= min_len);
        assert(len <= max_len);
        const n = len - min_len;
        if (n < 8) {
            try e.bit(&model.choice, 0);
            return e.tree(&model.low, 3, n);
        }
        try e.bit(&model.choice, 1);
        if (n < 16) {
            try e.bit(&model.choice2, 0);
            return e.tree(&model.mid, 3, n - 8);
        }
        try e.bit(&model.choice2, 1);
        try e.tree(&model.high, 8, n - 16);
    }

    fn distance(e: *Encoder, model: *Model, len: u32, dist: u32) std.Io.Writer.Error!void {
        assert(len >= min_len);
        assert(dist < max_input);
        const probs = &model.pos_slot[@min(len - min_len, len_states - 1)];
        if (dist < 4) return e.tree(probs, 6, dist);
        const top_bit: u5 = @intCast(31 - @clz(dist));
        const slot = (@as(u32, top_bit) << 1) | ((dist >> (top_bit - 1)) & 1);
        try e.tree(probs, 6, slot);
        const bits: u5 = top_bit - 1;
        const base = (2 | (slot & 1)) << bits;
        const rest = dist - base;
        if (slot < end_pos_model) return e.reverse(model.pos[base - slot ..], bits, rest);
        try e.direct(rest >> 4, bits - 4);
        try e.reverse(&model.alignment, 4, rest & 15);
    }

    fn flush(e: *Encoder) std.Io.Writer.Error!void {
        assert(e.cache_size > 0);
        for (0..5) |_| try e.shiftLow();
        assert(e.low == 0);
    }
};

const Match = struct { len: u32, dist: u32 };

/// Hash chains over the whole input: a four-byte chain and a three-byte head.
const Finder = struct {
    src: []const u8,
    head4: []u32,
    head3: []u32,
    prev: []u32,

    fn hash3(f: *const Finder, pos: u32) u32 {
        assert(pos + 3 <= f.src.len);
        const v = @as(u32, f.src[pos]) | @as(u32, f.src[pos + 1]) << 8 |
            @as(u32, f.src[pos + 2]) << 16;
        return (v *% 2654435761) >> (32 - hash3_bits);
    }

    fn hash4(f: *const Finder, pos: u32) u32 {
        assert(pos + 4 <= f.src.len);
        const v = std.mem.readInt(u32, f.src[pos..][0..4], .little);
        return (v *% 2654435761) >> (32 - hash4_bits);
    }

    /// Records `pos`. Heads and links hold a position plus one, so zero means none.
    fn insert(f: *Finder, pos: u32) void {
        assert(pos < f.src.len);
        if (pos + 4 > f.src.len) return;
        const h3 = f.hash3(pos);
        const h4 = f.hash4(pos);
        f.head3[h3] = pos + 1;
        f.prev[pos] = f.head4[h4];
        f.head4[h4] = pos + 1;
    }

    fn matchLen(f: *const Finder, a: u32, b: u32, limit: u32) u32 {
        assert(a < b);
        assert(b + limit <= f.src.len);
        var n: u32 = 0;
        while (n < limit and f.src[a + n] == f.src[b + n]) n += 1;
        return n;
    }

    /// Writes the matches at `pos` with strictly growing lengths into `out`, then records `pos`.
    fn find(f: *Finder, pos: u32, out: *[chain_depth + 1]Match) u32 {
        assert(pos < f.src.len);
        const limit: u32 = @intCast(@min(max_len, f.src.len - pos));
        var count: u32 = 0;
        var best: u32 = 1;
        if (limit >= 4) {
            const c3 = f.head3[f.hash3(pos)];
            if (c3 != 0) {
                const len = f.matchLen(c3 - 1, pos, @min(limit, 3));
                if (len == 3) {
                    out[0] = .{ .len = 3, .dist = pos + 1 - c3 };
                    count = 1;
                    best = 3;
                }
            }
            var c = f.head4[f.hash4(pos)];
            var depth: u32 = 0;
            while (c != 0 and depth < chain_depth and best < limit) : (depth += 1) {
                const at = c - 1;
                if (f.src[at + best] == f.src[pos + best]) {
                    const len = f.matchLen(at, pos, limit);
                    if (len > best) {
                        best = len;
                        // A three-byte head match at the same distance gives way to the longer.
                        if (count > 0 and out[count - 1].dist == pos - at) count -= 1;
                        out[count] = .{ .len = len, .dist = pos - at };
                        count += 1;
                    }
                }
                c = f.prev[at];
            }
        }
        f.insert(pos);
        assert(count <= chain_depth + 1);
        return count;
    }
};

/// The price of a bit in sixteenths of a bit, by its probability over 16.
const prob_prices: [128]u32 = prices: {
    @setEvalBranchQuota(10000);
    var table: [128]u32 = undefined;
    for (&table, 0..) |*price, i| {
        var w: u32 = (i << 4) + (1 << 3);
        var bit_count: u32 = 0;
        for (0..4) |_| {
            w = w * w;
            bit_count <<= 1;
            while (w >= 1 << 16) {
                w >>= 1;
                bit_count += 1;
            }
        }
        price.* = (11 << 4) - 15 - bit_count;
    }
    break :prices table;
};

fn bitPrice(prob: u16, value: u32) u32 {
    assert(value <= 1);
    assert(prob > 0);
    const index = (@as(u32, prob) ^ ((0 -% value) & 2047)) >> 4;
    return prob_prices[index];
}

fn treePrice(probs: []const u16, bits: u5, symbol: u32) u32 {
    assert(symbol < @as(u32, 1) << bits);
    assert(probs.len >= @as(u32, 1) << bits);
    var price: u32 = 0;
    var m: u32 = 1;
    var i: u5 = bits;
    while (i > 0) {
        i -= 1;
        const b = (symbol >> i) & 1;
        price += bitPrice(probs[m], b);
        m = (m << 1) | b;
    }
    return price;
}

fn reversePrice(probs: []const u16, bits: u5, symbol: u32) u32 {
    assert(symbol < @as(u32, 1) << bits);
    assert(probs.len >= @as(u32, 1) << bits);
    var price: u32 = 0;
    var m: u32 = 1;
    var rest = symbol;
    for (0..bits) |_| {
        const b = rest & 1;
        rest >>= 1;
        price += bitPrice(probs[m], b);
        m = (m << 1) | b;
    }
    return price;
}

fn lenPrice(model: *const LenModel, len: u32) u32 {
    assert(len >= min_len);
    assert(len <= max_len);
    const n = len - min_len;
    if (n < 8) return bitPrice(model.choice, 0) + treePrice(&model.low, 3, n);
    const mid = bitPrice(model.choice, 1);
    if (n < 16) return mid + bitPrice(model.choice2, 0) + treePrice(&model.mid, 3, n - 8);
    return mid + bitPrice(model.choice2, 1) + treePrice(&model.high, 8, n - 16);
}

fn literalPrice(probs: []const u16, byte: u8, matched: ?u8) u32 {
    assert(probs.len == 0x300);
    var price: u32 = 0;
    var m: u32 = 1;
    var same = matched != null;
    const match_byte: u32 = matched orelse 0;
    var i: u5 = 8;
    while (i > 0) {
        i -= 1;
        const b = (@as(u32, byte) >> i) & 1;
        if (same) {
            const match_bit = (match_byte >> i) & 1;
            price += bitPrice(probs[((1 + match_bit) << 8) + m], b);
            same = match_bit == b;
        } else price += bitPrice(probs[m], b);
        m = (m << 1) | b;
    }
    assert(m - 0x100 == byte);
    return price;
}

fn distSlot(dist: u32) u32 {
    assert(dist < max_input);
    if (dist < 4) return dist;
    const top_bit: u5 = @intCast(31 - @clz(dist));
    const slot = (@as(u32, top_bit) << 1) | ((dist >> (top_bit - 1)) & 1);
    assert(slot >= 4);
    return slot;
}

/// The prices of lengths and distances under the model, which the parse refreshes as it
/// encodes.
const Prices = struct {
    len: [max_len + 1]u32 = undefined,
    rep_len: [max_len + 1]u32 = undefined,
    slot: [len_states][64]u32 = undefined,
    small: [len_states][full_distances]u32 = undefined,
    alignment: [16]u32 = undefined,

    fn refresh(p: *Prices, model: *const Model) void {
        for (min_len..max_len + 1) |len| {
            p.len[len] = lenPrice(&model.len, @intCast(len));
            p.rep_len[len] = lenPrice(&model.rep_len, @intCast(len));
        }
        for (0..len_states) |state| {
            for (0..64) |slot| {
                p.slot[state][slot] = treePrice(&model.pos_slot[state], 6, @intCast(slot));
            }
            for (0..full_distances) |d| {
                const dist: u32 = @intCast(d);
                const slot = distSlot(dist);
                var price = p.slot[state][slot];
                if (slot >= 4) {
                    const bits: u5 = @intCast((slot >> 1) - 1);
                    const base = (2 | (slot & 1)) << bits;
                    price += reversePrice(model.pos[base - slot ..], bits, dist - base);
                }
                p.small[state][d] = price;
            }
        }
        for (0..16) |i| p.alignment[i] = reversePrice(&model.alignment, 4, @intCast(i));
        assert(p.len[min_len] > 0);
        assert(p.rep_len[max_len] > 0);
    }

    fn distance(p: *const Prices, len: u32, dist: u32) u32 {
        assert(len >= min_len);
        assert(dist < max_input);
        const state = @min(len - min_len, len_states - 1);
        if (dist < full_distances) return p.small[state][dist];
        const slot = distSlot(dist);
        const bits = (slot >> 1) - 1;
        return p.slot[state][slot] + ((bits - 4) << 4) + p.alignment[dist & 15];
    }
};

/// Writes `src` compressed. `gpa` holds the hash chains, five bytes per input byte plus
/// 4.5 MiB, until it returns.
pub fn compress(gpa: std.mem.Allocator, src: []const u8, w: *std.Io.Writer) CompressError!void {
    if (src.len > max_input) return error.TooLong;
    const head4 = try gpa.alloc(u32, 1 << hash4_bits);
    defer gpa.free(head4);
    const head3 = try gpa.alloc(u32, 1 << hash3_bits);
    defer gpa.free(head3);
    const prev = try gpa.alloc(u32, src.len);
    defer gpa.free(prev);
    const nodes = try gpa.alloc(Node, opt_len + max_len + 1);
    defer gpa.free(nodes);
    const path = try gpa.alloc(u32, opt_len + max_len + 1);
    defer gpa.free(path);
    @memset(head4, 0);
    @memset(head3, 0);
    var finder: Finder = .{ .src = src, .head4 = head4, .head3 = head3, .prev = prev };
    var parser: Parser = .{
        .writer = .{ .rc = .{ .out = w }, .src = src },
        .finder = &finder,
        .nodes = nodes,
        .path = path,
    };
    var pos: u32 = 0;
    while (pos < src.len) pos = try parser.block(pos);
    try parser.writer.rc.flush();
    assert(pos == src.len);
}

/// The longest stretch one parse covers before it encodes.
const opt_len = 4096;

const Kind = enum(u8) { literal, short_rep, rep0, rep1, rep2, rep3, match };

/// A position of the optimal parse: its cheapest price, the step that reaches it, and the
/// state and reps after that step.
const Node = struct {
    price: u32,
    prev: u32,
    kind: Kind,
    dist: u32,
    state: u32,
    reps: [4]u32,
};

fn repLen(src: []const u8, at: u32, rep: u32, limit: u32) u32 {
    assert(at + limit <= src.len);
    assert(limit <= max_len);
    if (rep >= at) return 0;
    const dist = rep + 1;
    var n: u32 = 0;
    while (n < limit and src[at + n] == src[at + n - dist]) n += 1;
    return n;
}

/// The parse that picks the cheapest steps by price across a stretch of positions.
const Parser = struct {
    writer: Writer,
    finder: *Finder,
    nodes: []Node,
    path: []u32,
    prices: Prices = .{},
    /// Steps since the last price refresh, which starts stale.
    stale: u32 = refresh_steps,
    reach: u32 = 0,
    found: [chain_depth + 1]Match = undefined,

    const refresh_steps = 128;

    /// Parses from `pos`, encodes the cheapest steps found, and returns the next position.
    fn block(p: *Parser, pos: u32) std.Io.Writer.Error!u32 {
        const src = p.writer.src;
        assert(pos < src.len);
        if (p.stale >= refresh_steps) {
            p.prices.refresh(&p.writer.model);
            p.stale = 0;
        }
        p.nodes[0] = .{
            .price = 0,
            .prev = 0,
            .kind = .literal,
            .dist = 0,
            .state = p.writer.state,
            .reps = p.writer.reps,
        };
        p.reach = 0;
        var count = p.finder.find(pos, &p.found);
        var last = p.relax(pos, 0, p.found[0..count]);
        var cur: u32 = 0;
        while (true) {
            cur += 1;
            if (cur >= last) break;
            p.settle(cur);
            if (cur >= opt_len) {
                last = cur;
                break;
            }
            count = p.finder.find(pos + cur, &p.found);
            if (count > 0 and p.found[count - 1].len >= nice_len) {
                const m = p.found[count - 1];
                last = cur + m.len;
                p.nodes[last] = .{
                    .price = 0,
                    .prev = cur,
                    .kind = .match,
                    .dist = m.dist,
                    .state = 0,
                    .reps = undefined,
                };
                var skip = pos + cur + 1;
                while (skip < pos + last) : (skip += 1) p.finder.insert(skip);
                break;
            }
            last = @max(last, p.relax(pos, cur, p.found[0..count]));
        }
        try p.encode(pos, last);
        return pos + last;
    }

    /// Records `price` for reaching `to` by `kind` from `from`, when it is the cheapest.
    fn offer(p: *Parser, from: u32, to: u32, price: u32, kind: Kind, dist: u32) void {
        assert(from < to);
        assert(to < p.nodes.len);
        while (p.reach < to) {
            p.reach += 1;
            p.nodes[p.reach].price = std.math.maxInt(u32);
        }
        const node = &p.nodes[to];
        if (price >= node.price) return;
        node.* = .{
            .price = price,
            .prev = from,
            .kind = kind,
            .dist = dist,
            .state = 0,
            .reps = undefined,
        };
    }

    /// Offers each step from `cur` and returns the farthest position they reach.
    fn relax(p: *Parser, pos: u32, cur: u32, found: []const Match) u32 {
        const src = p.writer.src;
        const model = &p.writer.model;
        const node = p.nodes[cur];
        const at = pos + cur;
        assert(at < src.len);
        assert(node.price != std.math.maxInt(u32));
        const state = node.state;
        const prev: u32 = if (at == 0) 0 else src[at - 1];
        const probs = model.literal[0x300 * (prev >> (8 - lc)) ..][0..0x300];
        const matched: ?u8 = if (state >= 7) src[at - node.reps[0] - 1] else null;
        const literal = bitPrice(model.is_match[state], 0) + literalPrice(probs, src[at], matched);
        p.offer(cur, cur + 1, node.price + literal, .literal, 0);
        const match_base = node.price + bitPrice(model.is_match[state], 1);
        const rep_base = match_base + bitPrice(model.is_rep[state], 1);
        const g0 = bitPrice(model.is_rep_g0[state], 0);
        if (node.reps[0] < at and src[at] == src[at - node.reps[0] - 1]) {
            const short = g0 + bitPrice(model.is_rep0_long[state], 0);
            p.offer(cur, cur + 1, rep_base + short, .short_rep, 0);
        }
        const avail: u32 = @intCast(@min(max_len, src.len - at));
        var far = cur + 1;
        if (avail < min_len) return far;
        for (0..4) |i| {
            const len = repLen(src, at, node.reps[i], avail);
            if (len < min_len) continue;
            const pure = switch (i) {
                0 => g0 + bitPrice(model.is_rep0_long[state], 1),
                1 => bitPrice(model.is_rep_g0[state], 1) + bitPrice(model.is_rep_g1[state], 0),
                else => bitPrice(model.is_rep_g0[state], 1) + bitPrice(model.is_rep_g1[state], 1) +
                    bitPrice(model.is_rep_g2[state], @intCast(i - 2)),
            };
            const kind: Kind = @fromBackingInt(@backingInt(Kind.rep0) + @as(u8, @intCast(i)));
            for (min_len..len + 1) |l| {
                const n: u32 = @intCast(l);
                p.offer(cur, cur + n, rep_base + pure + p.prices.rep_len[n], kind, 0);
            }
            far = @max(far, cur + len);
        }
        const normal_base = match_base + bitPrice(model.is_rep[state], 0);
        var len: u32 = min_len;
        for (found) |m| {
            while (len <= m.len) : (len += 1) {
                const price = normal_base + p.prices.len[len] + p.prices.distance(len, m.dist - 1);
                p.offer(cur, cur + len, price, .match, m.dist);
            }
        }
        return @max(far, cur + len - 1);
    }

    /// Derives the state and reps at `cur` from the step that reaches it.
    fn settle(p: *Parser, cur: u32) void {
        const node = &p.nodes[cur];
        assert(node.price != std.math.maxInt(u32));
        assert(node.prev < cur);
        const from = p.nodes[node.prev];
        node.reps = from.reps;
        switch (node.kind) {
            .literal => node.state = afterLiteral(from.state),
            .short_rep => node.state = afterMatch(from.state, 9, 11),
            .match => {
                node.state = afterMatch(from.state, 7, 10);
                node.reps = .{ node.dist - 1, from.reps[0], from.reps[1], from.reps[2] };
            },
            else => {
                const index = @backingInt(node.kind) - @backingInt(Kind.rep0);
                node.state = afterMatch(from.state, 8, 11);
                node.reps[0] = from.reps[index];
                for (1..index + 1) |i| node.reps[i] = from.reps[i - 1];
            },
        }
    }

    /// Encodes the cheapest path from position 0 to `last` of the parse that starts at `pos`.
    fn encode(p: *Parser, pos: u32, last: u32) std.Io.Writer.Error!void {
        assert(last > 0);
        assert(last < p.nodes.len);
        var count: u32 = 0;
        var at = last;
        while (at > 0) : (count += 1) {
            p.path[count] = at;
            at = p.nodes[at].prev;
        }
        while (count > 0) {
            count -= 1;
            const to = p.path[count];
            const node = p.nodes[to];
            const from = pos + node.prev;
            const len = to - node.prev;
            switch (node.kind) {
                .literal => try p.writer.emit(from, .{ .len = 0 }),
                .short_rep => try p.writer.emitRep(0, 1),
                .match => try p.writer.emit(from, .{ .len = len, .dist = node.dist }),
                else => {
                    try p.writer.rc.bit(&p.writer.model.is_match[p.writer.state], 1);
                    const index = @backingInt(node.kind) - @backingInt(Kind.rep0);
                    try p.writer.emitRep(index, len);
                },
            }
            p.stale += 1;
        }
    }
};

/// A step of the parse: a literal when `len` is 0, a rep match when `rep` is set, or a match.
const Choice = struct {
    len: u32,
    rep: ?u32 = null,
    dist: u32 = 0,
};

/// The parse state the encoder mirrors from the decoder.
const Writer = struct {
    rc: Encoder,
    src: []const u8,
    model: Model = .{},
    state: u32 = 0,
    reps: [4]u32 = @splat(0),

    fn emit(self: *Writer, pos: u32, choice: Choice) std.Io.Writer.Error!void {
        assert(pos < self.src.len);
        assert(choice.len <= self.src.len - pos);
        const model = &self.model;
        if (choice.len == 0) {
            try self.rc.bit(&model.is_match[self.state], 0);
            const prev: u32 = if (pos == 0) 0 else self.src[pos - 1];
            const probs = model.literal[0x300 * (prev >> (8 - lc)) ..][0..0x300];
            const matched: ?u8 = if (self.state >= 7) self.src[pos - self.reps[0] - 1] else null;
            try self.literal(probs, self.src[pos], matched);
            self.state = afterLiteral(self.state);
            return;
        }
        try self.rc.bit(&model.is_match[self.state], 1);
        if (choice.rep) |index| return self.emitRep(index, choice.len);
        try self.rc.bit(&model.is_rep[self.state], 0);
        try self.rc.length(&model.len, choice.len);
        const dist = choice.dist - 1;
        try self.rc.distance(model, choice.len, dist);
        const old = self.reps;
        self.reps = .{ dist, old[0], old[1], old[2] };
        self.state = afterMatch(self.state, 7, 10);
    }

    /// Encodes rep `index` after its `is_match` bit. A length of 1 is a short rep of rep 0.
    fn emitRep(self: *Writer, index: u32, len: u32) std.Io.Writer.Error!void {
        assert(index < 4);
        assert(len >= min_len or index == 0);
        const model = &self.model;
        if (len == 1) try self.rc.bit(&model.is_match[self.state], 1);
        try self.rc.bit(&model.is_rep[self.state], 1);
        if (index == 0) {
            try self.rc.bit(&model.is_rep_g0[self.state], 0);
            try self.rc.bit(&model.is_rep0_long[self.state], @intFromBool(len > 1));
            if (len == 1) {
                self.state = afterMatch(self.state, 9, 11);
                return;
            }
        } else {
            try self.rc.bit(&model.is_rep_g0[self.state], 1);
            if (index == 1) try self.rc.bit(&model.is_rep_g1[self.state], 0) else {
                try self.rc.bit(&model.is_rep_g1[self.state], 1);
                try self.rc.bit(&model.is_rep_g2[self.state], index - 2);
            }
            const dist = self.reps[index];
            std.mem.copyBackwards(u32, self.reps[1 .. index + 1], self.reps[0..index]);
            self.reps[0] = dist;
        }
        try self.rc.length(&model.rep_len, len);
        self.state = afterMatch(self.state, 8, 11);
    }

    fn literal(self: *Writer, probs: []u16, byte: u8, matched: ?u8) std.Io.Writer.Error!void {
        assert(probs.len == 0x300);
        var m: u32 = 1;
        var same = matched != null;
        const match_byte: u32 = matched orelse 0;
        var i: u5 = 8;
        while (i > 0) {
            i -= 1;
            const b = (@as(u32, byte) >> i) & 1;
            if (same) {
                const match_bit = (match_byte >> i) & 1;
                try self.rc.bit(&probs[((1 + match_bit) << 8) + m], b);
                same = match_bit == b;
            } else try self.rc.bit(&probs[m], b);
            m = (m << 1) | b;
        }
        assert(m - 0x100 == byte);
    }
};
