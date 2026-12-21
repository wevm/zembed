//! The byte work behind `lib/_bz2.py`: the bzip2 format, decoded block by block and encoded
//! whole. These natives keep no state between calls, as `nat_zlib.zig` keeps none. The
//! decoder starts at a bit position and returns the position after the last block it
//! finished, so a decompressor object keeps only the input of an unfinished block.
//!
//! The encoder runs the stages of bzip2 in order: the run-length pass, a Burrows-Wheeler
//! transform sorted by prefix doubling, move-to-front with zero runs, and one Huffman table
//! of codes up to 17 bits. It writes two copies of the table, since the format needs two,
//! and selects the first for every group of 50 symbols. Its bytes differ from libbzip2's and
//! run somewhat larger, but `bzip2` reads them.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const nat_bin = @import("nat_bin.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Allocator = std.mem.Allocator;
const Crc = std.hash.crc.@"CRC-32/BZIP2";

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "bz2_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("bz2_decode", decode),
    native("bz2_encode", encode),
};

const block_magic: u48 = 0x314159265359;
const end_magic: u48 = 0x177245385090;
/// The most symbols of one Huffman group, the 256 bytes and RUNA, RUNB and EOB.
const max_alpha = 258;
const max_groups = 6;
const max_code_len = 20;
const max_selectors = 18002;
const group_size = 50;

/// Why a decode stopped early: the input ended, or the bytes are not a valid stream.
const Failure = error{ More, Corrupt, OutOfMemory };

/// Reads bits from the most significant end of each byte, as bzip2 writes them.
const BitReader = struct {
    data: []const u8,
    pos: u64,

    fn bits(r: *BitReader, n: u6) Failure!u32 {
        assert(n <= 32);
        if (r.pos + n > @as(u64, r.data.len) * 8) return error.More;
        var v: u32 = 0;
        var i: u6 = 0;
        while (i < n) : (i += 1) {
            const byte = r.data[@intCast(r.pos >> 3)];
            const b = (byte >> @intCast(7 - (r.pos & 7))) & 1;
            v = (v << 1) | b;
            r.pos += 1;
        }
        assert(n == 32 or v >> @intCast(n) == 0);
        return v;
    }

    fn bit(r: *BitReader) Failure!bool {
        const v = try r.bits(1);
        assert(v <= 1);
        return v == 1;
    }
};

/// One group's canonical Huffman code in libbzip2's limit, base and perm form.
const Table = struct {
    limit: [max_code_len + 2]i32,
    base: [max_code_len + 2]i32,
    perm: [max_alpha]u16,
    min_len: u8,
    max_len: u8,

    fn init(lens: []const u8) Table {
        assert(lens.len >= 3);
        assert(lens.len <= max_alpha);
        var t: Table = .{
            .limit = @splat(0),
            .base = @splat(0),
            .perm = @splat(0),
            .min_len = max_code_len,
            .max_len = 0,
        };
        for (lens) |l| {
            t.min_len = @min(t.min_len, l);
            t.max_len = @max(t.max_len, l);
        }
        var pp: u16 = 0;
        var len = t.min_len;
        while (len <= t.max_len) : (len += 1) {
            for (lens, 0..) |l, i| if (l == len) {
                t.perm[pp] = @intCast(i);
                pp += 1;
            };
        }
        var count: [max_code_len + 2]i32 = @splat(0);
        for (lens) |l| count[l + 1] += 1;
        var acc: i32 = 0;
        for (&count) |*c| {
            acc += c.*;
            c.* = acc;
        }
        var vec: i32 = 0;
        len = t.min_len;
        while (len <= t.max_len) : (len += 1) {
            vec += count[len + 1] - count[len];
            t.limit[len] = vec - 1;
            vec <<= 1;
        }
        len = t.min_len + 1;
        while (len <= t.max_len) : (len += 1)
            t.base[len] = ((t.limit[len - 1] + 1) << 1) - count[len];
        return t;
    }

    fn symbol(t: *const Table, r: *BitReader) Failure!u16 {
        var len = t.min_len;
        var code: i32 = @intCast(try r.bits(@intCast(len)));
        while (len <= t.max_len) {
            if (code <= t.limit[len]) {
                const at = code - t.base[len];
                if (at < 0 or at >= max_alpha) return error.Corrupt;
                return t.perm[@intCast(at)];
            }
            code = (code << 1) | @as(i32, @intFromBool(try r.bit()));
            len += 1;
        }
        return error.Corrupt;
    }
};

/// The part of a block that comes before its Huffman-coded symbols.
const Header = struct {
    crc: u32,
    orig_ptr: u32,
    /// The bytes in use, in order, which move-to-front indexes.
    used: [256]u8,
    n_used: u16,
    n_groups: u8,
    n_selectors: u16,
    selectors: [max_selectors]u8,
    tables: [max_groups]Table,
};

fn readHeader(r: *BitReader, h: *Header) Failure!void {
    h.crc = try r.bits(32);
    if (try r.bit()) return error.Corrupt; // Randomised blocks are obsolete since 0.9.5.
    h.orig_ptr = try r.bits(24);
    const ranges = try r.bits(16);
    h.n_used = 0;
    var i: u5 = 0;
    while (true) : (i += 1) {
        if (ranges >> (15 - @as(u4, @intCast(i))) & 1 == 1) {
            const map = try r.bits(16);
            var j: u5 = 0;
            while (j < 16) : (j += 1) if (map >> (15 - @as(u4, @intCast(j))) & 1 == 1) {
                h.used[h.n_used] = @as(u8, i) * 16 + j;
                h.n_used += 1;
            };
        }
        if (i == 15) break;
    }
    if (h.n_used == 0) return error.Corrupt;
    h.n_groups = @intCast(try r.bits(3));
    if (h.n_groups < 2 or h.n_groups > max_groups) return error.Corrupt;
    const n_sel = try r.bits(15);
    if (n_sel == 0) return error.Corrupt;
    try readSelectors(r, h, n_sel);
    const alpha = h.n_used + 2;
    var lens: [max_alpha]u8 = undefined;
    for (h.tables[0..h.n_groups]) |*t| {
        var cur: i32 = @intCast(try r.bits(5));
        for (lens[0..alpha]) |*l| {
            while (true) {
                if (cur < 1 or cur > max_code_len) return error.Corrupt;
                if (!try r.bit()) break;
                cur += if (try r.bit()) -1 else 1;
            }
            l.* = @intCast(cur);
        }
        t.* = .init(lens[0..alpha]);
    }
    assert(h.n_selectors > 0);
}

/// Reads the selectors, each a unary index into a move-to-front list of the groups. As
/// libbzip2 does, it reads every selector the block declares and keeps the first 18,001.
fn readSelectors(r: *BitReader, h: *Header, n_sel: u32) Failure!void {
    assert(n_sel > 0);
    var mtf: [max_groups]u8 = .{ 0, 1, 2, 3, 4, 5 };
    var k: u32 = 0;
    while (k < n_sel) : (k += 1) {
        var j: u8 = 0;
        while (try r.bit()) {
            j += 1;
            if (j >= h.n_groups) return error.Corrupt;
        }
        const g = mtf[j];
        std.mem.copyBackwards(u8, mtf[1 .. j + 1], mtf[0..j]);
        mtf[0] = g;
        if (k < max_selectors - 1) h.selectors[k] = g;
    }
    h.n_selectors = @intCast(@min(n_sel, max_selectors - 1));
    assert(h.n_selectors <= n_sel);
}

/// Decodes the symbols of a block into `tt`, the bytes before the inverse transform, and
/// returns how many it holds.
fn readSymbols(r: *BitReader, h: *const Header, tt: []u32) Failure!u32 {
    assert(tt.len >= 1);
    var mtf: [256]u8 = undefined;
    for (&mtf, 0..) |*m, i| m.* = @intCast(i);
    const eob = h.n_used + 1;
    var n: u32 = 0;
    var run: u32 = 0;
    var run_bit: u32 = 1;
    var sel: u32 = 0;
    var left: u32 = 0;
    var table: *const Table = undefined;
    while (true) {
        if (left == 0) {
            if (sel >= h.n_selectors) return error.Corrupt;
            table = &h.tables[h.selectors[sel]];
            sel += 1;
            left = group_size;
        }
        left -= 1;
        const s = try table.symbol(r);
        if (s <= 1) {
            if (run_bit > tt.len) return error.Corrupt;
            run += run_bit << @intCast(s);
            run_bit <<= 1;
            continue;
        }
        if (run > 0) {
            if (run > tt.len - n) return error.Corrupt;
            @memset(tt[n..][0..run], h.used[mtf[0]]);
            n += run;
            run = 0;
            run_bit = 1;
        }
        if (s == eob) break;
        if (s > eob or n >= tt.len) return error.Corrupt;
        const j = s - 1;
        const v = mtf[j];
        std.mem.copyBackwards(u8, mtf[1 .. j + 1], mtf[0..j]);
        mtf[0] = v;
        tt[n] = h.used[v];
        n += 1;
    }
    assert(n <= tt.len);
    return n;
}

/// Undoes the transform and the run-length pass over the `n` bytes in `tt`, appends the
/// result to `out`, and returns its CRC.
fn unsort(tt: []u32, n: u32, orig_ptr: u32, out: *std.ArrayList(u8), gpa: Allocator) Failure!u32 {
    assert(n <= tt.len);
    if (orig_ptr >= n) return error.Corrupt;
    var cftab: [257]u32 = @splat(0);
    for (tt[0..n]) |v| cftab[(v & 0xFF) + 1] += 1;
    for (1..257) |i| cftab[i] += cftab[i - 1];
    for (0..n) |i| {
        const b = tt[i] & 0xFF;
        tt[cftab[b]] |= @as(u32, @intCast(i)) << 8;
        cftab[b] += 1;
    }
    var crc = Crc.init();
    var pos = tt[orig_ptr] >> 8;
    var last: i32 = -1;
    var same: u32 = 0;
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const v = tt[pos];
        const b: u8 = @truncate(v);
        pos = v >> 8;
        if (same == 4) {
            out.appendNTimes(gpa, @intCast(last), b) catch return error.OutOfMemory;
            crc.update(out.items[out.items.len - b ..]);
            same = 0;
            last = -1;
            continue;
        }
        if (b == last) same += 1 else {
            same = 1;
            last = b;
        }
        out.append(gpa, b) catch return error.OutOfMemory;
        crc.update(out.items[out.items.len - 1 ..]);
    }
    assert(same <= 4);
    return crc.final();
}

/// The result of decoding from a bit position: the status, the position after the last
/// whole block or the stream's end, and the combined CRC so far.
const Decoded = struct { status: i64, pos: u64, crc: u32 };

/// Decodes the blocks of one stream from bit `start`, after its four-byte header, into
/// `out`. It stops before a block whose input has not all arrived.
fn decodeBlocks(
    gpa: Allocator,
    data: []const u8,
    start: u64,
    level: u8,
    crc_in: u32,
    out: *std.ArrayList(u8),
) Failure!Decoded {
    assert(level >= 1 and level <= 9);
    var r: BitReader = .{ .data = data, .pos = start };
    var combined = crc_in;
    const h = gpa.create(Header) catch return error.OutOfMemory;
    defer gpa.destroy(h);
    const tt = gpa.alloc(u32, @as(u32, level) * 100_000) catch return error.OutOfMemory;
    defer gpa.free(tt);
    while (true) {
        const at = r.pos;
        const mark = out.items.len;
        const magic: u48 = @intCast((@as(u64, r.bits(24) catch break) << 24) |
            (r.bits(24) catch return .{ .status = 0, .pos = at, .crc = combined }));
        if (magic == end_magic) {
            const want = r.bits(32) catch return .{ .status = 0, .pos = at, .crc = combined };
            if (want != combined) return error.Corrupt;
            return .{ .status = 1, .pos = r.pos, .crc = combined };
        }
        if (magic != block_magic) return error.Corrupt;
        const got = blk: {
            readHeader(&r, h) catch |e| break :blk e;
            const n = readSymbols(&r, h, tt) catch |e| break :blk e;
            break :blk unsort(tt, n, h.orig_ptr, out, gpa);
        } catch |e| switch (e) {
            error.More => {
                out.shrinkRetainingCapacity(mark);
                return .{ .status = 0, .pos = at, .crc = combined };
            },
            else => return e,
        };
        if (got != h.crc) return error.Corrupt;
        combined = std.math.rotl(u32, combined, 1) ^ got;
    }
    return .{ .status = 0, .pos = r.pos, .crc = combined };
}

/// `bz2_decode(data, bit, level, crc)`: the blocks of a stream from bit `bit` of `data`, as
/// (status, output, bit, crc). The status is 0 when more input is needed and 1 at the end
/// of the stream, and the bit follows the last whole block or the stream's CRC.
fn decode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bz2_decode", 4, 4);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const start = num.toI64(vm, a.at(1)) orelse -1;
    const level = num.toI64(vm, a.at(2)) orelse 0;
    const crc = num.toI64(vm, a.at(3)) orelse -1;
    if (start < 0 or level < 1 or level > 9 or crc < 0 or crc > 0xFFFF_FFFF)
        return vm.raiseMsg(.ValueError, "bad decoder state");
    try vm.charge(data.len * 8 + 64);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    const pos: u64 = @intCast(start);
    const d = decodeBlocks(vm.gpa, data, pos, @intCast(level), @intCast(crc), &out) catch |e|
        switch (e) {
            error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
            else => return vm.raiseMsg(.OSError, "Invalid data stream"),
        };
    try vm.charge(out.items.len);
    const b = try seq.newBytes(vm, out.items);
    const p = try num.fromU64(vm, d.pos);
    const c = try num.fromU64(vm, d.crc);
    assert(d.status == 0 or d.status == 1);
    return object.newTuple(vm, &.{ Value.small(d.status).?, b, p, c });
}

/// Writes bits from the most significant end of each byte.
const BitWriter = struct {
    out: *std.ArrayList(u8),
    gpa: Allocator,
    acc: u64 = 0,
    n: u7 = 0,

    fn put(w: *BitWriter, n: u6, v: u32) Allocator.Error!void {
        assert(n <= 32);
        assert(n == 32 or v >> @intCast(n) == 0);
        w.acc = (w.acc << n) | v;
        w.n += n;
        while (w.n >= 8) {
            w.n -= 8;
            try w.out.append(w.gpa, @truncate(w.acc >> @intCast(w.n)));
        }
    }

    fn finish(w: *BitWriter) Allocator.Error!void {
        if (w.n > 0) try w.put(@intCast(8 - w.n), 0);
        assert(w.n == 0);
    }
};

/// Sorts the rotations of `block` by prefix doubling with counting sorts, writes the last
/// column into `last`, and returns the row of the rotation that starts at 0.
fn transform(gpa: Allocator, block: []const u8, last: []u8) Allocator.Error!u32 {
    const n: u32 = @intCast(block.len);
    assert(n >= 1);
    assert(last.len == n);
    const sa = try gpa.alloc(u32, n);
    defer gpa.free(sa);
    const rank = try gpa.alloc(u32, n);
    defer gpa.free(rank);
    const tmp = try gpa.alloc(u32, n);
    defer gpa.free(tmp);
    const cnt = try gpa.alloc(u32, @max(n, 256) + 1);
    defer gpa.free(cnt);
    for (rank, block) |*r, b| r.* = b;
    for (0..n) |i| tmp[i] = @intCast(i);
    countSort(tmp, rank, sa, cnt[0..257]);
    var classes = renumber(sa, rank, tmp, 0);
    var k: u32 = 1;
    while (classes < n and k < n) : (k *|= 2) {
        // Ordering by the second half is the current order shifted back by `k`.
        for (sa, tmp) |s, *t| t.* = (s + n - k) % n;
        countSort(tmp, rank, sa, cnt[0 .. classes + 1]);
        classes = renumber(sa, rank, tmp, k);
    }
    var orig: u32 = 0;
    for (sa, last, 0..) |s, *l, j| {
        l.* = block[(s + n - 1) % n];
        if (s == 0) orig = @intCast(j);
    }
    assert(orig < n);
    return orig;
}

/// Stably sorts the positions in `in` by `key` into `out`, counting in `cnt`.
fn countSort(in: []const u32, key: []const u32, out: []u32, cnt: []u32) void {
    assert(in.len == out.len);
    assert(cnt.len >= 2);
    @memset(cnt, 0);
    for (in) |i| cnt[key[i] + 1] += 1;
    for (1..cnt.len) |c| cnt[c] += cnt[c - 1];
    for (in) |i| {
        out[cnt[key[i]]] = i;
        cnt[key[i]] += 1;
    }
}

/// Gives each run of equal (rank, rank at +k) pairs in `sa` order one new rank, and returns
/// how many ranks there are. Step 0 compares the ranks alone.
fn renumber(sa: []const u32, rank: []u32, tmp: []u32, k: u32) u32 {
    const n: u32 = @intCast(sa.len);
    assert(n >= 1);
    var classes: u32 = 1;
    tmp[sa[0]] = 0;
    for (1..n) |j| {
        const a = sa[j - 1];
        const b = sa[j];
        const differ = rank[a] != rank[b] or
            (k > 0 and rank[(a + k) % n] != rank[(b + k) % n]);
        if (differ) classes += 1;
        tmp[b] = classes - 1;
    }
    @memcpy(rank, tmp);
    assert(classes <= n);
    return classes;
}

/// The block's symbols after move-to-front and zero-run coding, ending with EOB.
const Symbols = struct {
    syms: []u16,
    len: u32,
    freq: [max_alpha]u32,
    alpha: u16,
};

fn toSymbols(last: []const u8, used: *const [256]bool, out: *Symbols) void {
    assert(last.len >= 1);
    assert(out.syms.len >= last.len + 1);
    var to_seq: [256]u8 = undefined;
    var n_used: u16 = 0;
    for (used, 0..) |u, b| if (u) {
        to_seq[b] = @intCast(n_used);
        n_used += 1;
    };
    var mtf: [256]u8 = undefined;
    for (&mtf, 0..) |*m, i| m.* = @intCast(i);
    out.alpha = n_used + 2;
    out.freq = @splat(0);
    out.len = 0;
    var zeros: u32 = 0;
    for (last) |b| {
        const v = to_seq[b];
        if (mtf[0] == v) {
            zeros += 1;
            continue;
        }
        emitZeros(out, zeros);
        zeros = 0;
        var j: u16 = 1;
        while (mtf[j] != v) j += 1;
        std.mem.copyBackwards(u8, mtf[1 .. j + 1], mtf[0..j]);
        mtf[0] = v;
        emit(out, j + 1);
    }
    emitZeros(out, zeros);
    emit(out, n_used + 1);
    assert(out.len <= out.syms.len);
}

fn emit(out: *Symbols, s: u16) void {
    assert(s < out.alpha);
    out.syms[out.len] = s;
    out.len += 1;
    out.freq[s] += 1;
}

/// Writes a run of `zeros` in bijective base 2, with RUNA for 1 and RUNB for 2.
fn emitZeros(out: *Symbols, zeros: u32) void {
    if (zeros == 0) return;
    var z = zeros - 1;
    while (true) {
        emit(out, @intCast(z & 1));
        if (z < 2) break;
        z = (z - 2) / 2;
    }
    assert(out.len >= 1);
}

/// Code lengths of at most `max_len` bits for `freq`, built as Huffman codes and rebuilt
/// with flatter weights while one runs longer, as libbzip2 does.
fn codeLengths(freq: []const u32, lens: []u8, max_len: u8) void {
    assert(freq.len == lens.len);
    assert(freq.len >= 2 and freq.len <= max_alpha);
    var weight: [max_alpha]u32 = undefined;
    for (freq, 0..) |f, i| weight[i] = @max(f, 1);
    while (true) {
        var w: [2 * max_alpha]u64 = undefined;
        var parent: [2 * max_alpha]u16 = undefined;
        const m: u16 = @intCast(freq.len);
        for (0..m) |i| w[i] = weight[i];
        var nodes = m;
        var live: [2 * max_alpha]bool = @splat(false);
        @memset(live[0..m], true);
        while (true) {
            const a = lightest(w[0..nodes], live[0..nodes]) orelse break;
            live[a] = false;
            const b = lightest(w[0..nodes], live[0..nodes]) orelse {
                live[a] = true;
                break;
            };
            live[b] = false;
            w[nodes] = w[a] + w[b];
            parent[a] = nodes;
            parent[b] = nodes;
            live[nodes] = true;
            nodes += 1;
        }
        var longest: u8 = 0;
        for (0..m) |i| {
            var depth: u8 = 0;
            var at: u16 = @intCast(i);
            while (at != nodes - 1) : (depth += 1) at = parent[at];
            lens[i] = depth;
            longest = @max(longest, depth);
        }
        if (longest <= max_len) break;
        for (weight[0..m]) |*x| x.* = 1 + x.* / 2;
    }
    assert(lens[0] >= 1);
}

fn lightest(w: []const u64, live: []const bool) ?u16 {
    assert(w.len == live.len);
    var best: ?u16 = null;
    for (w, live, 0..) |x, l, i| if (l and (best == null or x < w[best.?])) {
        best = @intCast(i);
    };
    assert(best == null or live[best.?]);
    return best;
}

/// Writes one block of `block`, the bytes after the run-length pass, whose original bytes
/// have CRC `crc`.
fn writeBlock(gpa: Allocator, w: *BitWriter, block: []const u8, crc: u32) Allocator.Error!void {
    assert(block.len >= 1);
    const last = try gpa.alloc(u8, block.len);
    defer gpa.free(last);
    const orig = try transform(gpa, block, last);
    var used: [256]bool = @splat(false);
    for (block) |b| used[b] = true;
    var s: Symbols = .{
        .syms = try gpa.alloc(u16, block.len + 1),
        .len = 0,
        .freq = undefined,
        .alpha = 0,
    };
    defer gpa.free(s.syms);
    toSymbols(last, &used, &s);
    var lens: [max_alpha]u8 = undefined;
    codeLengths(s.freq[0..s.alpha], lens[0..s.alpha], 17);
    var codes: [max_alpha]u32 = undefined;
    var vec: u32 = 0;
    for (1..18) |len| {
        for (lens[0..s.alpha], 0..) |l, i| if (l == len) {
            codes[i] = vec;
            vec += 1;
        };
        vec <<= 1;
    }
    try w.put(24, @intCast(block_magic >> 24));
    try w.put(24, @intCast(block_magic & 0xFF_FFFF));
    try w.put(32, crc);
    try w.put(1, 0);
    try w.put(24, orig);
    var ranges: u32 = 0;
    for (0..16) |i| if (std.mem.indexOfScalar(bool, used[i * 16 ..][0..16], true) != null) {
        ranges |= @as(u32, 1) << @intCast(15 - i);
    };
    try w.put(16, ranges);
    for (0..16) |i| if (ranges >> @intCast(15 - i) & 1 == 1) {
        var map: u32 = 0;
        for (0..16) |j| if (used[i * 16 + j]) {
            map |= @as(u32, 1) << @intCast(15 - j);
        };
        try w.put(16, map);
    };
    const n_sel = (s.len + group_size - 1) / group_size;
    try w.put(3, 2);
    try w.put(15, n_sel);
    for (0..n_sel) |_| try w.put(1, 0);
    for (0..2) |_| try writeLengths(w, lens[0..s.alpha]);
    for (s.syms[0..s.len]) |sym| try w.put(@intCast(lens[sym]), codes[sym]);
    assert(n_sel < max_selectors);
}

/// Writes code lengths as bzip2 does: a 5-bit start, then a step up or down per bit pair.
fn writeLengths(w: *BitWriter, lens: []const u8) Allocator.Error!void {
    assert(lens.len >= 3);
    var cur: u8 = lens[0];
    try w.put(5, cur);
    for (lens) |l| {
        assert(l >= 1 and l <= 17);
        while (cur < l) : (cur += 1) try w.put(2, 2);
        while (cur > l) : (cur -= 1) try w.put(2, 3);
        try w.put(1, 0);
    }
}

/// The encoder's state between calls: the bits not yet in a whole byte, and the combined
/// CRC of the blocks written so far. `work` counts the bytes the blocks sorted.
const Carry = struct { acc: u8, n: u3, crc: u32, work: u64 = 0 };

/// Writes the blocks of `data` at block size `level` and returns how many bytes of `data`
/// they hold. Unless `final`, it writes only blocks that fill before `data` ends. When
/// `final`, it writes the rest and the stream's end, padded to a byte.
fn writeBlocks(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    data: []const u8,
    level: u8,
    final: bool,
    carry: *Carry,
) Allocator.Error!usize {
    assert(level >= 1 and level <= 9);
    const limit: u32 = @as(u32, level) * 100_000 - 19;
    var w: BitWriter = .{ .out = out, .gpa = gpa, .acc = carry.acc, .n = carry.n };
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    var crc = Crc.init();
    var start: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        const b = data[i];
        var run: usize = 1;
        while (i + run < data.len and data[i + run] == b and run < 255) run += 1;
        const size: usize = if (run < 4) run else 5;
        if (block.items.len + size > limit) {
            const c = crc.final();
            try writeBlock(gpa, &w, block.items, c);
            carry.crc = std.math.rotl(u32, carry.crc, 1) ^ c;
            carry.work += block.items.len;
            block.clearRetainingCapacity();
            crc = Crc.init();
            start = i;
        }
        if (run < 4) try block.appendNTimes(gpa, b, run) else {
            try block.appendNTimes(gpa, b, 4);
            try block.append(gpa, @intCast(run - 4));
        }
        crc.update(data[i..][0..run]);
        i += run;
    }
    if (final) {
        if (block.items.len > 0) {
            const c = crc.final();
            try writeBlock(gpa, &w, block.items, c);
            carry.crc = std.math.rotl(u32, carry.crc, 1) ^ c;
            carry.work += block.items.len;
        }
        try w.put(24, @intCast(end_magic >> 24));
        try w.put(24, @intCast(end_magic & 0xFF_FFFF));
        try w.put(32, carry.crc);
        try w.finish();
        start = data.len;
    }
    carry.acc = @truncate(w.acc);
    carry.n = @intCast(w.n);
    assert(start <= data.len);
    return start;
}

/// `bz2_encode(data, level, final, acc, n, crc)`: the bytes of the blocks of `data` that
/// fill, or of all of it and the stream's end when `final`, as (output, consumed, acc, n,
/// crc). The stream's header comes first when `n` is -1, and `acc`, `n` and `crc` carry
/// the bits of a partial byte and the combined CRC to the next call.
fn encode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bz2_encode", 6, 6);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const level = num.toI64(vm, a.at(1)) orelse 0;
    const final = a.at(2) == .true;
    const acc = num.toI64(vm, a.at(3)) orelse -1;
    const n = num.toI64(vm, a.at(4)) orelse -2;
    const crc = num.toI64(vm, a.at(5)) orelse -1;
    if (level < 1 or level > 9 or acc < 0 or acc > 0xFF or n < -1 or n > 7 or crc < 0 or
        crc > 0xFFFF_FFFF) return vm.raiseMsg(.ValueError, "bad encoder state");
    // The run-length scan reads every byte, and each block's sort costs more per byte.
    try vm.charge(data.len * 2 + 64);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    var carry: Carry = .{ .acc = @intCast(acc), .n = @intCast(@max(n, 0)), .crc = @intCast(crc) };
    const used = blk: {
        const head = [4]u8{ 'B', 'Z', 'h', '0' + @as(u8, @intCast(level)) };
        if (n == -1) out.appendSlice(vm.gpa, &head) catch break :blk error.OutOfMemory;
        break :blk writeBlocks(vm.gpa, &out, data, @intCast(level), final, &carry);
    } catch return vm.raiseMsg(.MemoryError, "");
    try vm.charge(carry.work * 32);
    const o = try seq.newBytes(vm, out.items);
    const u = try num.fromU64(vm, used);
    const c = try num.fromU64(vm, carry.crc);
    assert(used <= data.len);
    return object.newTuple(vm, &.{ o, u, Value.small(carry.acc).?, Value.small(carry.n).?, c });
}
