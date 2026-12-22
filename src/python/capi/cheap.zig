//! The C heap: a bounded allocator over the host's second buffer, which never moves a block.
//! Every C-side object, every `malloc` of the C runtime and every bridge table lives here.
//!
//! Each block starts with a 16-byte `Header`, so a payload is 16-byte aligned and the bridge
//! reads an object's handle and kind just before its `PyObject`. Free blocks sit in
//! segregated lists: one exact class per 16 bytes up to 1 KiB, then four classes per power of
//! two. A free coalesces with both neighbours through the size fields, and a block that ends
//! at `top` returns to the untouched tail, so the heap touches only bytes C used.
//! Exhaustion returns null and never writes past the buffer (law X7).
//!
//! In checking mode, which `-Dcapi-check` selects and the test extension's builds always use,
//! each block in use ends in a red zone: a fill pattern after the payload and the payload's
//! requested size in the last four bytes. A free block holds another pattern after its
//! links. `free`, `realloc`, `take` and `verify` check both and panic with the block's offset,
//! so a write past a block or into a freed one stops at the next check instead of corrupting
//! the free lists. A freed block first waits in a quarantine of the last `quarantine_len`
//! frees, at most a 16th of the buffer, filled except for an object's type, so a stale write
//! names the type it hit.
const std = @import("std");
const assert = std.debug.assert;

/// Whether blocks carry red zones and free blocks a fill pattern.
pub const checked: bool = @import("python_capi").checked;
/// The bytes a red zone adds to a block: the requested size and at least 12 bytes of fill.
const red: u32 = if (checked) 16 else 0;
/// The fill after a payload in use.
const red_byte: u8 = 0xfd;
/// The fill of a free block after its links. It stays below 0x80, so a stale `Py_DECREF`
/// reads a positive count and writes it, where a negative one reads as immortal.
const dead_byte: u8 = 0x6b;
/// The freed blocks that wait, still in use to the lists, before they return to them.
const quarantine_len: u32 = if (checked) 4096 else 0;
/// The `pad` of a block in quarantine.
const held: u8 = 0x5a;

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
    /// The offsets of the blocks in quarantine, oldest first from `quarantine_head`, as a
    /// ring, in checking mode.
    quarantine: [quarantine_len]u32 = @splat(0),
    quarantine_head: u32 = 0,
    quarantine_count: u32 = 0,
    /// The bytes of the blocks in quarantine, which stay under a 16th of the buffer.
    quarantine_bytes: u64 = 0,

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

    /// A free block of at least `size` bytes from the lists, unlinked, or 0. In checking
    /// mode the block must still hold its fill.
    fn take(h: *Heap, size: u32) u32 {
        const off = h.takeFree(size);
        if (checked and off != 0 and !h.dead(off)) h.fault(off, "a freed block was written");
        return off;
    }

    fn takeFree(h: *Heap, size: u32) u32 {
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

    /// Fill the red zone of the block at `off` after a payload of `n` bytes.
    fn seal(h: *Heap, off: u32, n: u32) void {
        comptime assert(checked);
        const end = off + h.at(off).size;
        assert(n + 16 + red <= h.at(off).size);
        @memset(h.bytes[off + 16 + n .. end - 4], red_byte);
        std.mem.writeInt(u32, h.bytes[end - 4 ..][0..4], n, .little);
    }

    /// The payload bytes the block at `off` holds: its requested size in checking mode.
    fn limit(h: *const Heap, off: u32) u32 {
        const size = h.at(off).size;
        if (!checked) return size - 16;
        return std.mem.readInt(u32, h.bytes[off + size - 4 ..][0..4], .little);
    }

    /// Whether the red zone of the block in use at `off` holds its fill.
    fn sealed(h: *const Heap, off: u32) bool {
        comptime assert(checked);
        const size = h.at(off).size;
        const n = h.limit(off);
        if (n > size - 16 - red) return false;
        for (h.bytes[off + 16 + n .. off + size - 4]) |byte| if (byte != red_byte) return false;
        return true;
    }

    /// Whether the free block at `off` holds its fill after its links.
    fn dead(h: *const Heap, off: u32) bool {
        comptime assert(checked);
        assert(h.at(off).used == 0);
        const size = h.at(off).size;
        if (size < min_block or size % 16 != 0 or size > h.top - off) return false;
        for (h.bytes[off + 24 .. off + size]) |byte| if (byte != dead_byte) return false;
        return true;
    }

    /// Stop at the first block whose red zone or fill broke. Checking mode sweeps the heap
    /// before each full collection, so a write past a block that C never frees stops too.
    pub fn sweep(h: *const Heap) void {
        if (!checked) return;
        var off: u32 = 16;
        var n: u32 = 0;
        while (off < h.top) : (n += 1) {
            assert(n <= h.bytes.len / min_block);
            const hd = h.at(off);
            assert(hd.size >= min_block);
            const broken = if (hd.used == 0)
                !h.dead(off)
            else if (hd.pad == held) !h.still(off) else !h.sealed(off);
            if (broken and hd.used == 1 and hd.pad != held) {
                h.fault(off, "a block was written past its end");
            }
            if (broken) h.fault(off, "a freed block was written");
            off += hd.size;
        }
    }

    /// Stop on a broken red zone or free fill: C wrote past a block or into a freed one. The
    /// report names the first changed byte and, for an object in quarantine, its type.
    fn fault(h: *const Heap, off: u32, what: []const u8) noreturn {
        comptime assert(checked);
        const hd = h.at(off);
        const end = @min(off +| @max(hd.size, min_block), h.top);
        // A payload in use, a free block's links and a held object's type word hold no fill.
        const skip: [2]u32 = skip: {
            if (hd.pad == held) break :skip if (isObject(hd.kind)) .{ 24, 32 } else .{ 16, 16 };
            if (hd.used == 1) break :skip .{ 16, 16 + @min(h.limit(off), hd.size -| 16) };
            break :skip .{ 16, 24 };
        };
        const first = for (h.bytes[off + 16 .. end], off + 16..) |byte, i| {
            if (i >= off + skip[0] and i < off + skip[1]) continue;
            if (byte != red_byte and byte != dead_byte) break i;
        } else end;
        const room = first + 8 <= h.top;
        const word = if (room) std.mem.readInt(u64, h.bytes[first..][0..8], .little) else 0;
        const name = if (hd.pad == held and isObject(hd.kind)) h.typeName(off) else "?";
        const before = h.blockBefore(off);
        const bh = h.at(before);
        const bname = if (bh.used == 1 and isObject(bh.kind)) h.typeName(before) else "?";
        std.debug.panic("C heap: {s} at offset {d} ({d} bytes, kind {t}, handle {d}, type {s}): " ++
            "byte {d} holds {x}. The block before at {d}: {d} bytes, used {d}, payload {d}, " ++
            "type {s}", .{
            what,   off,     hd.size, hd.kind,         hd.handle, name, first -| (off + 16), word,
            before, bh.size, bh.used, h.limit(before), bname,
        });
    }

    /// The block whose end is `off`, found by a walk from the first block, or 16.
    fn blockBefore(h: *const Heap, off: u32) u32 {
        var at_off: u32 = 16;
        var steps: u32 = 0;
        while (at_off < off and steps < 1 << 24) : (steps += 1) {
            const size = h.at(at_off).size;
            if (size < min_block or at_off + size >= off) return at_off;
            at_off += size;
        }
        return 16;
    }

    fn isObject(kind: Kind) bool {
        return switch (kind) {
            .mirror, .value, .pending, .instance, .ctype => true,
            .raw, .aligned => false,
        };
    }

    /// The `tp_name` of the type an object in quarantine kept.
    fn typeName(h: *const Heap, off: u32) []const u8 {
        const ty = std.mem.readInt(usize, h.bytes[off + 24 ..][0..@sizeOf(usize)], .little);
        if (ty == 0 or ty % @alignOf(usize) != 0) return "?";
        if (ty >> 47 != 0) return "?";
        const name: *const ?[*:0]const u8 = @ptrFromInt(ty + 3 * @sizeOf(usize));
        return std.mem.span(name.* orelse return "?");
    }

    /// Fill the block in use at `off` and hold it in quarantine, after the oldest blocks
    /// leave it to make room. An object keeps its type word.
    fn hold(h: *Heap, off: u32) void {
        comptime assert(checked);
        const hd = h.at(off);
        assert(hd.used == 1);
        assert(hd.pad != held);
        while (h.quarantine_count == quarantine_len or
            h.quarantine_bytes + hd.size > h.bytes.len / 16) h.evict();
        hd.pad = held;
        const keep: u32 = if (isObject(hd.kind)) 16 else 0;
        @memset(h.bytes[off + 16 .. off + 16 + keep / 2], dead_byte);
        @memset(h.bytes[off + 16 + keep .. off + hd.size], dead_byte);
        h.quarantine[(h.quarantine_head + h.quarantine_count) % quarantine_len] = off;
        h.quarantine_count += 1;
        h.quarantine_bytes += hd.size;
    }

    /// Return the oldest block in quarantine to the free lists, once its fill holds.
    fn evict(h: *Heap) void {
        comptime assert(checked);
        assert(h.quarantine_count > 0);
        const off = h.quarantine[h.quarantine_head];
        h.quarantine_head = (h.quarantine_head + 1) % quarantine_len;
        h.quarantine_count -= 1;
        if (!h.still(off)) h.fault(off, "a freed block was written");
        h.quarantine_bytes -= h.at(off).size;
        h.at(off).pad = 0;
        h.release(off);
    }

    /// Whether the block in quarantine at `off` still holds its fill.
    fn still(h: *const Heap, off: u32) bool {
        comptime assert(checked);
        const hd = h.at(off);
        assert(hd.pad == held);
        if (hd.size < min_block or hd.size % 16 != 0 or hd.size > h.top - off) return false;
        const keep: u32 = if (isObject(hd.kind)) 16 else 0;
        for (h.bytes[off + 16 .. off + 16 + keep / 2]) |byte| if (byte != dead_byte) return false;
        for (h.bytes[off + 16 + keep .. off + hd.size]) |byte| if (byte != dead_byte) return false;
        return true;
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
        const size: u32 = @max(min_block, std.mem.alignForward(u32, @intCast(n + 16 + red), 16));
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
        if (checked) h.seal(off, @intCast(n));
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
        assert(p + n <= base + h.capacity(raw));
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
        const end = @intFromPtr(block) + h.limit(h.offsetOf(h.header(block)));
        assert(end >= @intFromPtr(p));
        return end - @intFromPtr(p);
    }

    pub fn free(h: *Heap, p: *anyopaque) void {
        const block = h.blockOf(p);
        const hd = h.header(block);
        assert(hd.used == 1);
        const off = h.offsetOf(hd);
        if (!checked) return h.release(off);
        if (hd.pad == held) h.fault(off, "a block was freed twice");
        if (!h.sealed(off)) h.fault(off, "a block was written past its end");
        // A block too large for the quarantine returns at once, filled as free.
        if (hd.size > h.bytes.len / 16) return h.release(off);
        h.hold(off);
    }

    /// Return the block in use at `start` to the free lists or the untouched tail.
    fn release(h: *Heap, start: u32) void {
        const hd = h.at(start);
        assert(hd.used == 1);
        var off = start;
        h.used -= hd.size;
        hd.used = 0;
        hd.kind = .raw;
        // Coalesce with the next block, then with the previous one.
        const next = off + hd.size;
        if (next < h.top and h.at(next).used == 0) {
            if (checked and !h.dead(next)) h.fault(next, "a freed block was written");
            h.unlink(next);
            hd.size += h.at(next).size;
        }
        if (hd.prev != 0 and h.at(off - hd.prev).used == 0) {
            const before = off - hd.prev;
            if (checked and !h.dead(before)) h.fault(before, "a freed block was written");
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
        if (checked) @memset(h.bytes[off + 24 .. off + h.at(off).size], dead_byte);
        h.push(off);
    }

    /// Resize the payload at `p`, moving it when it cannot grow in place, or return null and
    /// leave it as it was.
    pub fn realloc(h: *Heap, p: *anyopaque, n: usize) ?[*]u8 {
        if (!checked and n <= h.capacity(p)) return @ptrCast(p);
        if (checked) {
            const block = h.blockOf(p);
            const off = h.offsetOf(h.header(block));
            if (!h.sealed(off)) h.fault(off, "a block was written past its end");
            const start = @intFromPtr(p) - @intFromPtr(block);
            if (start + n + 16 + red <= h.at(off).size) {
                h.seal(off, @intCast(start + n));
                return @ptrCast(p);
            }
        }
        const fresh = h.alloc(n) orelse return null;
        const old = @min(n, h.capacity(p));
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
            if (hd.used == 1 and hd.pad != held) return p;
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
            if (hd.size > h.top - off) return false;
            if (checked and hd.used == 1 and hd.pad == held and !h.still(off)) return false;
            if (checked and hd.used == 1 and hd.pad != held and !h.sealed(off)) return false;
            if (checked and hd.used == 0 and !h.dead(off)) return false;
            if (hd.used == 1) used += hd.size;
            prev = hd.size;
            off += hd.size;
        }
        if (off != h.top or h.last != prev) return false;
        return used == h.used and h.top <= h.bytes.len;
    }
};
