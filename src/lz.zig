//! The LZ77 codec of the realm image (`js.writeImage`, `js.restore`), snapshots and
//! the Wasm reactor's initial data segments.
//!
//! Each sequence starts with a token. The high nibble holds the literal count and the low
//! nibble holds the match length minus 4. A count of 15 takes extension bytes, each worth
//! up to 255. The literals precede a 2-byte little-endian offset back into the output.
//! The last sequence has literals only.
//! Snapshots search hash chains greedily. The build prices matches by suffix cost instead.
//!
//! The decoder reads untrusted bytes: it checks every count, offset, and length against its
//! input and output, and returns `error.BadImage` rather than asserting.

const std = @import("std");
const assert = std.debug.assert;
const wasm = @import("builtin").cpu.arch.isWasm();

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

pub const CompressError = std.mem.Allocator.Error || std.Io.Writer.Error;

/// The build can afford a table of suffix costs. A snapshot uses the bounded greedy
/// search instead. Both emit the same tokens and use the same decoder.
pub fn compressImage(gpa: std.mem.Allocator, src: []const u8, w: *std.Io.Writer) CompressError!void {
    if (src.len > 16 << 20) return compress(gpa, src, w, 512);
    const Step = struct { cost: u32, len: u16, offset: u16 };
    const path = try gpa.alloc(Step, src.len + 1);
    defer gpa.free(path);
    const head = try gpa.alloc(u32, 1 << hash_bits);
    defer gpa.free(head);
    @memset(head, std.math.maxInt(u32));
    var i: u32 = 0;
    while (i + min_match <= src.len) : (i += 1) {
        const h = hash(src[i..], hash_bits);
        path[i].cost = head[h];
        head[h] = i;
    }
    // Walk backwards so the link at i can become its cost once the search ends.
    i = @intCast(src.len);
    // Count eighths of a byte. Prefer a short, word-copyable match to an equally
    // priced sequence that needs an extended count or a repeating period.
    path[i] = .{ .cost = 8, .len = 0, .offset = 0 };
    var literals: u32 = 0;
    while (i != 0) {
        i -= 1;
        const extra: u32 = @intFromBool(literals % 255 == 14);
        var best = Step{ .cost = path[i + 1].cost + 8 * (1 + extra), .len = 1, .offset = 0 };
        var at = if (i + min_match <= src.len) path[i].cost else std.math.maxInt(u32);
        var len: u32 = min_match;
        var depth: u32 = 0;
        while (at < i and i - at <= window and depth < 512) : (depth += 1) {
            const end: u32 = @intCast(@min(src.len, i + 1024));
            if (i + len > end) break;
            if (src[at + len - 1] == src[i + len - 1]) {
                const limit = matchLen(src[0..end], at, i);
                while (len <= limit) : (len += 1) {
                    const extension = (len - min_match + 255 - 15) / 255;
                    const slow: u32 = @intFromBool(i - at < 8 or extension > 0);
                    // Charge the token and offset plus two bytes for the decode work.
                    const cost = path[i + len].cost + 8 * (5 + extension) + slow * 4;
                    if (cost <= best.cost) {
                        best = .{ .cost = cost, .len = @intCast(len), .offset = @intCast(i - at) };
                    }
                }
            }
            at = path[at].cost;
        }
        path[i] = best;
        literals = if (best.offset == 0) literals + 1 else 0;
    }
    var anchor: u32 = 0;
    while (i < src.len) : (i += path[i].len) {
        const step = path[i];
        if (step.offset == 0) continue;
        assert(step.offset <= i);
        try writeSequence(w, src[anchor..i], .{ .len = step.len, .offset = step.offset });
        anchor = i + step.len;
    }
    assert(i == src.len);
    try writeSequence(w, src[anchor..], null);
}

/// Charge one byte per 16 bytes expanded to avoid a second pass over compressed data.
/// Every new maximum still leaves room for every earlier match to expand in place.
pub fn prefix(src: []const u8) DecodeError!struct { gap: u32, end: u32 } {
    var in: usize = 0;
    var out: usize = 0;
    var gap: usize = 0;
    var end: usize = 0;
    while (in < src.len) {
        const token = src[in];
        in += 1;
        const literals = try readCount(src, &in, token >> 4);
        in += literals;
        out += literals;
        if (in == src.len) break;
        in += 2;
        out += min_match + try readCount(src, &in, token & 15);
        if (out > in + gap + (out - end) / 16) {
            gap = out - in;
            end = out;
        }
    }
    assert(in == src.len);
    assert(end >= gap);
    return .{ .gap = @intCast(gap), .end = @intCast(end) };
}

/// Only the module's own data segments use this overlapping layout. The packer
/// runs this same loop and checks all bytes before emitting the module.
pub fn unpack(data: [*]u8) void {
    var in: usize = std.mem.readInt(u32, data[0..4], .little);
    const end = std.mem.readInt(u32, data[4..8], .little);
    var out: usize = 0;
    while (in < end) {
        const token = data[in];
        in += 1;
        const literals = readCount(data[0..end], &in, token >> 4) catch unreachable;
        if (literals <= wild and end - in >= wild and in - out >= wild) {
            data[out..][0..wild].* = data[in..][0..wild].*;
        } else @memmove(data[out..][0..literals], data[in..][0..literals]);
        in += literals;
        out += literals;
        const offset = std.mem.readInt(u16, data[in..][0..2], .little);
        in += 2;
        const len = min_match + (readCount(data[0..end], &in, token & 15) catch unreachable);
        assert(out + len <= in);
        if (offset >= wild and len <= wild and in - out >= wild) {
            data[out..][0..wild].* = data[out - offset ..][0..wild].*;
        } else if (len <= offset) {
            @memcpy(data[out..][0..len], data[out - offset ..][0..len]);
        } else if (offset == 1) {
            @memset(data[out..][0..len], data[out - 1]);
        } else copyMatch(data[out - offset .. out + len], offset);
        out += len;
    }
    assert(out == end);
}

/// Writes `src` compressed. `gpa` holds the hash heads and a chain ring, at most 512 KiB
/// together and each no larger than `src` needs, until it returns, so a snapshot of any size
/// compresses in bounded memory.
pub fn compress(
    gpa: std.mem.Allocator,
    src: []const u8,
    w: *std.Io.Writer,
    comptime chain_depth: u32,
) CompressError!void {
    return compressAfter(gpa, src, w, chain_depth, 0);
}

/// Seed the search from an immutable prefix that both ends already hold.
pub fn compressAfter(
    gpa: std.mem.Allocator,
    src: []const u8,
    w: *std.Io.Writer,
    comptime chain_depth: u32,
    prefix_len: usize,
) CompressError!void {
    assert(prefix_len <= src.len);
    assert(prefix_len <= window);
    const bits = bitsFor(src.len);
    const head = try gpa.alloc(u32, @as(usize, 1) << bits);
    defer gpa.free(head);
    @memset(head, std.math.maxInt(u32));
    // A position indexes the ring at `i % ring`, below `src.len` when the input is shorter.
    const chain = try gpa.alloc(u32, @max(1, @min(ring, src.len)));
    defer gpa.free(chain);
    var anchor = prefix_len;
    var i: usize = 0;
    while (i < prefix_len and i + min_match <= src.len) : (i += 1) {
        const h = hash(src[i..], bits);
        chain[i] = head[h];
        head[h] = @intCast(i);
    }
    i = prefix_len;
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

// Inlining keeps the Wasm input cursor in a local instead of on the shadow stack.
fn readCount(
    src: []const u8,
    at: *usize,
    nibble: usize,
) callconv(if (wasm) .@"inline" else .auto) DecodeError!usize {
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
    return decompressAfter(src, dst, 0);
}

/// The caller initializes the dictionary at the front of `dst` before decoding.
pub fn decompressAfter(src: []const u8, dst: []u8, prefix_len: usize) DecodeError!void {
    assert(prefix_len <= dst.len);
    assert(prefix_len <= window);
    var in: usize = 0;
    var out = prefix_len;
    while (true) {
        if (in >= src.len) return error.BadImage;
        const token = src[in];
        in += 1;
        // Most realm sequences need neither count extension. Keep both cursors in
        // Wasm locals and copy whole words, with room for the longest short match.
        if (wasm and token < 0xf0 and token & 15 != 15 and
            src.len - in >= 16 and dst.len - out >= 38)
        {
            const n = token >> 4;
            const back = std.mem.readInt(u16, src[in + n ..][0..2], .little);
            if (back >= 8 and back <= out + n) {
                dst[out..][0..16].* = src[in..][0..16].*;
                in += n + 2;
                out += n;
                inline for (0..3) |j| {
                    const p = out + 8 * j;
                    dst[p..][0..8].* = dst[p - back ..][0..8].*;
                }
                out += (token & 15) + min_match;
                continue;
            }
        }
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
