//! The C heap: a bounded allocator over the host's second buffer, which never moves a block.
//! Every C-side object, every `malloc` of the C runtime and every bridge table lives here.
//!
//! Each block starts with a 16-byte `Header`, so a payload is 16-byte aligned and the bridge
//! reads an object's handle and kind just before its `PyObject`. Free blocks sit in
//! segregated lists: one exact class per 16 bytes up to 1 KiB, then four classes per power of
//! two. A free coalesces with both neighbours through the size fields, and a block that ends
//! at `top` returns to the untouched tail, so the heap touches only bytes C used.
//! Exhaustion returns null and never writes past the buffer (law X7).
const std = @import("std");
const assert = std.debug.assert;

/// What a block holds, which the bridge reads to convert a `PyObject*`.
pub const Kind = enum(u8) {
    /// Plain C memory: a buffer, or an object a C allocator made before `PyObject_Init`.
    raw,
    /// A mirror of a guest object: `handle` names the guest value.
    mirror,
    /// An immutable object with no guest twin, such as an int C created.
    value,
    /// A tuple, list, bytes or str that C builds, which becomes a guest value when it crosses.
    pending,
    /// An instance of a C type: `handle` names a weak cell of its guest twin, or 0.
    instance,
    /// A type C allocated, as `PyType_FromSpec` does: `handle` names its guest class.
    ctype,
    /// Padding before an over-aligned payload: `handle` holds the distance to its block.
    aligned,
};

pub const Header = extern struct {
    /// The block's bytes, this header included, a multiple of 16.
    size: u32,
    /// The size of the block before, or 0 for the first block.
    prev: u32,
    handle: u32,
    kind: Kind,
    flags: u8,
    used: u8,
    pad: u8,
};

comptime {
    assert(@sizeOf(Header) == 16);
}

/// A flag: the object never dies, as a class mirror does.
pub const immortal: u8 = 1;
/// A flag: a container's borrowed list holds one reference to the object.
pub const borrowed: u8 = 2;

const exact_bins = 64;
const log_bins = 4 * 22;
const bin_count = exact_bins + log_bins;
/// The smallest block: a header and room for the two free-list links.
const min_block: u32 = 32;

pub const Heap = struct {
    bytes: []align(16) u8,
    /// Blocks start at 16, so offset 0 means no block. Bytes from `top` on are untouched.
    top: u32 = 16,
    /// The size of the last block below `top`, which a block allocated at `top` records.
    last: u32 = 0,
    bins: [bin_count]u32 = @splat(0),
    nonempty: [(bin_count + 63) / 64]u64 = @splat(0),
    /// The bytes of blocks in use, headers included.
    used: u64 = 0,
    /// Refuse every allocation after this many, for the simulation. Zero is off.
    fail_after: u64 = 0,
    allocations: u64 = 0,

    pub fn init(buffer: []align(16) u8) Heap {
        assert(buffer.len <= std.math.maxInt(u32));
        assert(buffer.len % 16 == 0);
        return .{ .bytes = buffer };
    }

    pub fn contains(h: *const Heap, p: *const anyopaque) bool {
        const a = @intFromPtr(p);
        const base = @intFromPtr(h.bytes.ptr);
        return a >= base + 32 and a < base + h.top;
    }

    /// The header before the payload `p`, which `contains` accepts.
    pub fn header(h: *const Heap, p: *const anyopaque) *Header {
        assert(h.contains(p));
        const a = @intFromPtr(p) - 16;
        assert(a % 16 == 0);
        return @ptrFromInt(a);
    }

    fn at(h: *const Heap, off: u32) *Header {
        assert(off >= 16);
        assert(off < h.top);
        return @ptrCast(@alignCast(&h.bytes[off]));
    }

    fn offsetOf(h: *const Heap, hd: *const Header) u32 {
        const off: u32 = @intCast(@intFromPtr(hd) - @intFromPtr(h.bytes.ptr));
        assert(off % 16 == 0);
        return off;
    }

    fn links(h: *const Heap, off: u32) *[2]u32 {
        return @ptrCast(@alignCast(&h.bytes[off + 16]));
    }

    fn binOf(size: u32) u32 {
        assert(size >= min_block);
        if (size <= 1024) return size / 16 - 1;
        const log: u32 = 31 - @clz(size);
        const mantissa = (size >> @intCast(log - 2)) & 3;
        const bin = exact_bins + (log - 10) * 4 + mantissa;
        assert(bin < bin_count);
        return bin;
    }

    fn push(h: *Heap, off: u32) void {
        const hd = h.at(off);
        assert(hd.used == 0);
        const bin = binOf(hd.size);
        const head = h.bins[bin];
        h.links(off).* = .{ head, 0 };
        if (head != 0) h.links(head)[1] = off;
        h.bins[bin] = off;
        h.nonempty[bin / 64] |= @as(u64, 1) << @intCast(bin % 64);
    }

    fn unlink(h: *Heap, off: u32) void {
        const hd = h.at(off);
        assert(hd.used == 0);
        const bin = binOf(hd.size);
        const l = h.links(off).*;
        if (l[1] != 0) h.links(l[1])[0] = l[0] else h.bins[bin] = l[0];
        if (l[0] != 0) h.links(l[0])[1] = l[1];
        if (h.bins[bin] == 0) h.nonempty[bin / 64] &= ~(@as(u64, 1) << @intCast(bin % 64));
    }

    /// A free block of at least `size` bytes from the lists, unlinked, or 0.
    fn take(h: *Heap, size: u32) u32 {
        var bin = binOf(size);
        if (bin >= exact_bins) {
            var off = h.bins[bin];
            var steps: u32 = 0;
            while (off != 0 and steps < 64) : (steps += 1) {
                if (h.at(off).size >= size) {
                    h.unlink(off);
                    return off;
                }
                off = h.links(off)[0];
            }
        } else if (h.bins[bin] != 0) {
            const off = h.bins[bin];
            h.unlink(off);
            return off;
        }
        bin += 1;
        while (bin < bin_count) {
            const word = h.nonempty[bin / 64] >> @intCast(bin % 64);
            if (word == 0) {
                bin = (bin / 64 + 1) * 64;
                continue;
            }
            bin += @ctz(word);
            const off = h.bins[bin];
            assert(off != 0);
            assert(h.at(off).size >= size);
            h.unlink(off);
            return off;
        }
        return 0;
    }

    /// Mark the block at `off` used, splitting off a tail when it holds more than `size`.
    fn claim(h: *Heap, off: u32, size: u32) void {
        const hd = h.at(off);
        assert(hd.size >= size);
        const rest = hd.size - size;
        if (rest >= min_block) {
            hd.size = size;
            const tail = off + size;
            h.at(tail).* = .{ .size = rest, .prev = size, .handle = 0, .kind = .raw, .flags = 0, .used = 0, .pad = 0 };
            h.fixNext(tail);
            h.push(tail);
        }
        hd.used = 1;
        hd.kind = .raw;
        hd.flags = 0;
        hd.handle = 0;
        hd.pad = 0;
        h.used += hd.size;
    }

    /// Record the size of the block at `off` in the block after it.
    fn fixNext(h: *Heap, off: u32) void {
        const next = off + h.at(off).size;
        if (next < h.top) h.at(next).prev = h.at(off).size else h.last = h.at(off).size;
    }

    /// A payload of `n` bytes, 16-byte aligned, or null when the heap is full.
    pub fn alloc(h: *Heap, n: usize) ?[*]align(16) u8 {
        h.allocations += 1;
        if (h.fail_after != 0 and h.allocations > h.fail_after) return null;
        if (n > h.bytes.len) return null;
        const size: u32 = @max(min_block, std.mem.alignForward(u32, @intCast(n + 16), 16));
        var off = h.take(size);
        if (off == 0) {
            // Law X7: the heap grows into its tail only while the block fits the buffer.
            if (size > h.bytes.len - h.top) return null;
            off = h.top;
            h.top += size;
            h.at(off).* = .{ .size = size, .prev = h.last, .handle = 0, .kind = .raw, .flags = 0, .used = 0, .pad = 0 };
            h.last = size;
        }
        h.claim(off, size);
        assert(h.top <= h.bytes.len);
        return @alignCast(h.bytes[off + 16 ..].ptr);
    }

    /// A payload of `n` bytes aligned to `alignment`, a power of two, or null.
    pub fn allocAligned(h: *Heap, n: usize, alignment: usize) ?[*]u8 {
        assert(std.math.isPowerOfTwo(alignment));
        if (alignment <= 16) return h.alloc(n);
        const raw = h.alloc(n + alignment + 16) orelse return null;
        const base = @intFromPtr(raw);
        const p = std.mem.alignForward(usize, base + 16, alignment);
        const pad: *Header = @ptrFromInt(p - 16);
        pad.* = .{ .size = 0, .prev = 0, .handle = @intCast(p - base), .kind = .aligned, .flags = 0, .used = 1, .pad = 0 };
        assert(p + n <= base + h.header(raw).size - 16);
        return @ptrFromInt(p);
    }

    /// The payload of the block that holds `p`, which may follow an alignment pad.
    fn blockOf(h: *const Heap, p: *anyopaque) *anyopaque {
        const hd = h.header(p);
        if (hd.kind != .aligned) return p;
        return @ptrFromInt(@intFromPtr(p) - hd.handle);
    }

    /// The bytes the payload at `p` may hold.
    pub fn capacity(h: *const Heap, p: *anyopaque) usize {
        const block = h.blockOf(p);
        const end = @intFromPtr(block) + h.header(block).size - 16;
        return end - @intFromPtr(p);
    }

    pub fn free(h: *Heap, p: *anyopaque) void {
        const block = h.blockOf(p);
        const hd = h.header(block);
        assert(hd.used == 1);
        var off = h.offsetOf(hd);
        h.used -= hd.size;
        hd.used = 0;
        hd.kind = .raw;
        // Coalesce with the next block, then with the previous one.
        const next = off + hd.size;
        if (next < h.top and h.at(next).used == 0) {
            h.unlink(next);
            hd.size += h.at(next).size;
        }
        if (hd.prev != 0 and h.at(off - hd.prev).used == 0) {
            const before = off - hd.prev;
            h.unlink(before);
            h.at(before).size += hd.size;
            off = before;
        }
        if (off + h.at(off).size == h.top) {
            // The block returns to the untouched tail.
            h.last = h.at(off).prev;
            h.top = off;
            return;
        }
        h.fixNext(off);
        h.push(off);
    }

    /// Resize the payload at `p`, moving it when it cannot grow in place, or return null and
    /// leave it as it was.
    pub fn realloc(h: *Heap, p: *anyopaque, n: usize) ?[*]u8 {
        if (n <= h.capacity(p)) return @ptrCast(p);
        const fresh = h.alloc(n) orelse return null;
        const old = h.capacity(p);
        @memcpy(fresh[0..old], @as([*]const u8, @ptrCast(p))[0..old]);
        const keep = h.header(h.blockOf(p)).*;
        h.free(p);
        const hd = h.header(fresh);
        hd.kind = if (keep.kind == .aligned) .raw else keep.kind;
        hd.handle = keep.handle;
        hd.flags = keep.flags;
        return fresh;
    }

    /// A walk over the blocks in address order, which `step` advances.
    pub const Walk = struct { off: u32 = 16 };

    /// The payload of the next block in use, or null after the last. Nothing may allocate or
    /// free in the heap while a walk runs.
    pub fn step(h: *const Heap, w: *Walk) ?*anyopaque {
        while (w.off < h.top) {
            const hd = h.at(w.off);
            assert(hd.size >= min_block);
            const p: *anyopaque = &h.bytes[w.off + 16];
            w.off += hd.size;
            if (hd.used == 1) return p;
        }
        assert(w.off == h.top);
        return null;
    }

    /// Check every block's size links and the free lists, for the simulation.
    pub fn verify(h: *const Heap) bool {
        var off: u32 = 16;
        var prev: u32 = 0;
        var used: u64 = 0;
        while (off < h.top) {
            const hd = h.at(off);
            if (hd.size < min_block or hd.size % 16 != 0) return false;
            if (hd.prev != prev) return false;
            if (hd.used == 1) used += hd.size;
            prev = hd.size;
            off += hd.size;
        }
        if (off != h.top or h.last != prev) return false;
        return used == h.used and h.top <= h.bytes.len;
    }
};
