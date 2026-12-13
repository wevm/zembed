//! The LZ77 codec of the realm image (`js.writeImage`, `js.restore`). The image is the realm's
//! heap, mostly NaN-boxed values and their zero bytes, and LZ77 shrinks its 381 KB to about
//! 160 KB, which halves the image's share of `zembed-cell` and `zembed-cell.wasm`.
//!
//! Each sequence starts with a token. The high nibble holds the literal count and the low
//! nibble holds the match length minus 4. A count of 15 takes extension bytes, each worth
//! up to 255. The literals precede a 2-byte little-endian offset back into the output.
//! The last sequence has literals only.
//! The encoder is greedy over hash chains. It writes the realm image at build time and each
//! snapshot's heap (`snapshot.zig`).
//!
//! The decoder reads untrusted bytes: it checks every count, offset, and length against its
//! input and output, and returns `error.BadImage` rather than asserting.

const std = @import("std");
const assert = std.debug.assert;

const min_match = 4;
const window = 65535;
/// The most hash bits. A smaller input uses fewer, so its table fits it (`bitsFor`).
const hash_bits = 16;
/// The fewest hash bits.
const min_hash_bits = 8;
/// The block a short literal run or match copies whole.
const wild = 16;

pub const DecodeError = error{BadImage};

fn hash(b: []const u8, bits: u5) u32 {
    assert(b.len >= min_match);
    assert(bits >= min_hash_bits);
    const v = std.mem.readInt(u32, b[0..4], .little);
    return (v *% 2654435761) >> (31 - (bits - 1));
}

/// The hash bits for `len` input bytes: about one head per position, from `min_hash_bits` to
/// `hash_bits`. Any table size decodes the same, since the decoder keeps no table, so a 9 KB
/// snapshot clears 16 KiB of heads where a full table is 256 KiB. The realm image, 381 KB,
/// still uses the full table and keeps its bytes.
fn bitsFor(len: usize) u5 {
    var bits: u5 = min_hash_bits;
    while (bits < hash_bits and (@as(usize, 1) << bits) < len) bits += 1;
    assert(bits <= hash_bits);
    return bits;
}

fn writeCount(w: *std.Io.Writer, extra: usize) std.Io.Writer.Error!void {
    var left = extra;
    while (left >= 255) : (left -= 255) try w.writeByte(255);
    assert(left < 255);
    try w.writeByte(@intCast(left));
}

const Match = struct { len: usize, offset: usize };

fn writeSequence(w: *std.Io.Writer, literals: []const u8, match: ?Match) std.Io.Writer.Error!void {
    const lit_nibble: u8 = @intCast(@min(literals.len, 15));
    const match_nibble: u8 = if (match) |m| @intCast(@min(m.len - min_match, 15)) else 0;
    try w.writeByte(lit_nibble << 4 | match_nibble);
    if (literals.len >= 15) try writeCount(w, literals.len - 15);
    try w.writeAll(literals);
    const m = match orelse return;
    assert(m.offset >= 1);
    assert(m.offset <= window);
    try w.writeInt(u16, @intCast(m.offset), .little);
    if (m.len - min_match >= 15) try writeCount(w, m.len - min_match - 15);
}

/// The chain links of the last `ring` positions. A candidate further back than `window` is
/// never taken, so the slot of a position inside the window still holds its own link.
const ring = 1 << 16;

comptime {
    assert(window < ring);
}

/// Writes `src` compressed. `gpa` holds the hash heads and a chain ring, at most 512 KiB
/// together and each no larger than `src` needs, until it returns, so a snapshot of any size
/// compresses in bounded memory.
pub const CompressError = std.mem.Allocator.Error || std.Io.Writer.Error;

pub fn compress(
    gpa: std.mem.Allocator,
    src: []const u8,
    w: *std.Io.Writer,
    comptime chain_depth: u32,
) CompressError!void {
    const bits = bitsFor(src.len);
    const head = try gpa.alloc(u32, @as(usize, 1) << bits);
    defer gpa.free(head);
    @memset(head, std.math.maxInt(u32));
    // A position indexes the ring at `i % ring`, below `src.len` when the input is shorter.
    const chain = try gpa.alloc(u32, @max(1, @min(ring, src.len)));
    defer gpa.free(chain);
    var anchor: usize = 0;
    var i: usize = 0;
    while (i + min_match <= src.len) {
        var best_len: usize = 0;
        var best_at: usize = 0;
        var cand = head[hash(src[i..], bits)];
        var depth: u32 = 0;
        while (cand != std.math.maxInt(u32) and i - cand <= window) : (depth += 1) {
            if (depth == chain_depth) break;
            // Only a strictly longer match replaces the best, so a candidate that differs at
            // the best length cannot, and the output is the one a full comparison picks.
            if (best_len > 0 and (i + best_len >= src.len or
                src[cand + best_len] != src[i + best_len]))
            {
                cand = chain[cand % ring];
                continue;
            }
            const len = matchLen(src, cand, i);
            if (len > best_len) {
                best_len = len;
                best_at = cand;
            }
            cand = chain[cand % ring];
        }
        const insert_end = if (best_len >= min_match) i + best_len else i + 1;
        const stop = @min(insert_end, src.len - (min_match - 1));
        // Eight consecutive four-byte keys span eleven bytes. Keep the scalar loop for
        // size builds, the tail and any block that would straddle the ring boundary.
        const batch = @import("builtin").mode != .small;
        while (batch and stop - i >= 8 and i % ring <= ring - 8) : (i += 8) {
            const links = chain[i % ring ..][0..8];
            const block = src[i..][0 .. 8 + min_match - 1];
            // Zero words share a hash. Each link after the first names its predecessor.
            if (std.mem.readInt(u64, block[0..8], .little) == 0 and
                std.mem.readInt(u32, block[7..11], .little) == 0)
            {
                const pos: u32 = @intCast(i);
                links.* = .{ head[0], pos, pos + 1, pos + 2, pos + 3, pos + 4, pos + 5, pos + 6 };
                head[0] = pos + 7;
                continue;
            }
            inline for (0..8) |j| {
                const h = hash(block[j..], bits);
                links[j] = head[h];
                head[h] = @intCast(i + j);
            }
        }
        while (i < stop) : (i += 1) {
            const h = hash(src[i..], bits);
            chain[i % ring] = head[h];
            head[h] = @intCast(i);
        }
        i = insert_end;
        if (best_len >= min_match) {
            const start = insert_end - best_len;
            const m: Match = .{ .len = best_len, .offset = start - best_at };
            try writeSequence(w, src[anchor..start], m);
            anchor = insert_end;
        }
    }
    try writeSequence(w, src[anchor..], null);
}

/// The length of the common run of `src` from `a` and from `b`, with `a < b`, compared a word
/// at a time.
fn matchLen(src: []const u8, a: usize, b: usize) usize {
    assert(a < b);
    assert(b <= src.len);
    var len: usize = 0;
    while (b + len + 8 <= src.len) {
        const x = std.mem.readInt(u64, src[a + len ..][0..8], .little);
        const y = std.mem.readInt(u64, src[b + len ..][0..8], .little);
        if (x != y) return len + @ctz(x ^ y) / 8;
        len += 8;
    }
    while (b + len < src.len and src[a + len] == src[b + len]) len += 1;
    return len;
}

fn readCount(src: []const u8, at: *usize, nibble: usize) DecodeError!usize {
    var n = nibble;
    if (nibble != 15) return n;
    while (true) {
        if (at.* >= src.len) return error.BadImage;
        const b = src[at.*];
        at.* += 1;
        n += b;
        if (b != 255) return n;
    }
}

/// Fills `span[offset..]` with the bytes `offset` before each, so the match repeats the
/// `offset` bytes it starts from. Each copy reads a whole period of the bytes already written,
/// so none overlaps its source, and the period doubles each time: a match of `len` bytes takes
/// about log2(len / offset) copies, where a byte loop took `len` steps.
fn copyMatch(span: []u8, offset: usize) void {
    assert(offset >= 1);
    assert(offset < span.len);
    const len = span.len - offset;
    var done: usize = 0;
    var period = offset;
    while (done < len) {
        const n = @min(period, len - done);
        @memcpy(span[offset + done ..][0..n], span[offset + done - period ..][0..n]);
        done += n;
        period = offset + done;
    }
    assert(done == len);
}

/// Decodes `src` into exactly `dst`. Fails on input that is malformed, short, or long.
pub fn decompress(src: []const u8, dst: []u8) DecodeError!void {
    var in: usize = 0;
    var out: usize = 0;
    while (true) {
        if (in >= src.len) return error.BadImage;
        const token = src[in];
        in += 1;
        const lits = try readCount(src, &in, token >> 4);
        if (lits > src.len - in or lits > dst.len - out) return error.BadImage;
        // A short run copies a full block when both sides hold one. Later sequences
        // overwrite the extra bytes.
        if (lits <= wild and src.len - in >= wild and dst.len - out >= wild) {
            dst[out..][0..wild].* = src[in..][0..wild].*;
        } else @memcpy(dst[out..][0..lits], src[in..][0..lits]);
        in += lits;
        out += lits;
        if (in == src.len) break;
        if (src.len - in < 2) return error.BadImage;
        const offset = std.mem.readInt(u16, src[in..][0..2], .little);
        in += 2;
        const len = try readCount(src, &in, token & 15) + min_match;
        if (offset == 0 or offset > out or len > dst.len - out) return error.BadImage;
        if (offset >= wild and dst.len - out - len >= wild - 1) {
            // Each block can read an earlier block of the same match, never its own bytes.
            var p = out;
            while (p < out + len) : (p += wild) {
                dst[p..][0..wild].* = dst[p - offset ..][0..wild].*;
            }
        } else if (offset == 1) {
            @memset(dst[out..][0..len], dst[out - 1]);
        } else copyMatch(dst[out - offset .. out + len], offset);
        out += len;
    }
    if (out != dst.len) return error.BadImage;
    assert(in == src.len);
}
