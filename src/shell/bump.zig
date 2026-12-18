//! A single-threaded arena. It bumps a cursor through chunks taken from a backing allocator
//! and frees them all at once. `std.heap.ArenaAllocator` synchronizes each allocation with
//! an atomic add and a compare-and-swap, which a shell, on one thread, never needs. The
//! parser allocates each simple command's words here.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// The header at the start of each chunk, which links the chunks newest first.
const Chunk = struct {
    next: ?*Chunk,
    /// The chunk's size in bytes, its header included.
    size: usize,
};

const header = std.mem.alignForward(usize, @sizeOf(Chunk), 16);
const min_chunk = 4096;

pub const Bump = struct {
    gpa: Allocator,
    /// The newest chunk, which `used` indexes.
    head: ?*Chunk = null,
    /// Bytes of `head` in use, its header included.
    used: usize = 0,

    /// An empty arena on `gpa`, which allocates nothing until the first allocation.
    pub fn init(gpa: Allocator) Bump {
        const b: Bump = .{ .gpa = gpa };
        assert(b.head == null);
        assert(b.used == 0);
        return b;
    }

    /// The arena as an `Allocator`, valid while `b` stays in place.
    pub fn allocator(b: *Bump) Allocator {
        assert(b.used <= if (b.head) |h| h.size else 0);
        assert(b.head == null or b.used >= header);
        return .{ .ptr = b, .vtable = &vtable };
    }

    /// Frees every chunk but one, which holds as much as all of them held, so a loop that
    /// resets each pass stops calling the backing allocator.
    pub fn reset(b: *Bump) void {
        assert(b.used <= if (b.head) |h| h.size else 0);
        const head = b.head orelse return;
        b.used = header;
        if (head.next == null) return;
        var total: usize = 0;
        var it: ?*Chunk = head;
        while (it) |c| : (it = c.next) total += c.size;
        b.freeChunks();
        _ = b.grow(total - header);
        assert(b.head == null or b.used == header);
    }

    /// Frees every chunk.
    pub fn deinit(b: *Bump) void {
        assert(b.used <= if (b.head) |h| h.size else 0);
        b.freeChunks();
        b.* = undefined;
    }

    fn freeChunks(b: *Bump) void {
        assert(b.used <= if (b.head) |h| h.size else 0);
        var it = b.head;
        while (it) |c| {
            it = c.next;
            const bytes: [*]u8 = @ptrCast(c);
            b.gpa.rawFree(bytes[0..c.size], .@"16", @returnAddress());
        }
        b.head = null;
        b.used = 0;
        assert(b.head == null);
    }

    /// Starts a chunk with room for `n` bytes past its header. False when the backing
    /// allocator refuses.
    fn grow(b: *Bump, n: usize) bool {
        assert(n > 0);
        const last = if (b.head) |h| h.size else 0;
        const size = @max(header + n, last * 2, min_chunk);
        const bytes = b.gpa.rawAlloc(size, .@"16", @returnAddress()) orelse return false;
        const c: *Chunk = @ptrCast(@alignCast(bytes));
        c.* = .{ .next = b.head, .size = size };
        b.head = c;
        b.used = header;
        assert(b.used <= size);
        return true;
    }

    /// The start of `memory` as an offset into `head`, when `memory` is the last
    /// allocation there.
    fn lastOffset(b: *const Bump, memory: []u8) ?usize {
        assert(memory.len > 0);
        assert(b.used <= if (b.head) |h| h.size else 0);
        const head = b.head orelse return null;
        const base = @intFromPtr(head);
        const start = @intFromPtr(memory.ptr);
        if (start < base or start + memory.len != base + b.used) return null;
        return start - base;
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const b: *Bump = @ptrCast(@alignCast(ctx));
        assert(n > 0);
        assert(b.used <= if (b.head) |h| h.size else 0);
        for (0..2) |_| {
            if (b.head) |head| {
                const base = @intFromPtr(head);
                const at = alignment.forward(base + b.used) - base;
                if (at + n <= head.size) {
                    b.used = at + n;
                    const bytes: [*]u8 = @ptrCast(head);
                    return bytes + at;
                }
            }
            if (!b.grow(n + alignment.toByteUnits())) return null;
        }
        unreachable;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        _ = alignment;
        _ = ret_addr;
        const b: *Bump = @ptrCast(@alignCast(ctx));
        assert(memory.len > 0);
        assert(new_len > 0);
        const at = b.lastOffset(memory) orelse return new_len <= memory.len;
        const head = b.head.?;
        if (at + new_len > head.size) {
            // The backing allocator may grow the chunk where it lies, as pages past a large
            // mapping often allow, so a list that keeps growing moves no bytes.
            const bytes: [*]u8 = @ptrCast(head);
            const size = @max(at + new_len, head.size * 2);
            if (!b.gpa.rawResize(bytes[0..head.size], .@"16", size, @returnAddress())) return false;
            head.size = size;
        }
        b.used = at + new_len;
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        assert(memory.len > 0);
        assert(new_len > 0);
        if (resize(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
        // The only allocation in its chunk moves with the chunk.
        const b: *Bump = @ptrCast(@alignCast(ctx));
        const at = b.lastOffset(memory) orelse return null;
        if (at != header) return null;
        const head = b.head.?;
        const bytes: [*]u8 = @ptrCast(head);
        const size = @max(header + new_len, head.size * 2);
        const moved = b.gpa.rawRemap(bytes[0..head.size], .@"16", size, @returnAddress()) orelse
            return null;
        const chunk: *Chunk = @ptrCast(@alignCast(moved));
        chunk.size = size;
        b.head = chunk;
        b.used = header + new_len;
        return moved + header;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const b: *Bump = @ptrCast(@alignCast(ctx));
        assert(memory.len > 0);
        assert(b.head != null);
        if (b.lastOffset(memory)) |at| b.used = at;
    }
};
