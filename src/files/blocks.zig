//! Private file data, per specs/core/003-files. Only the volume owns pages. Prefix counts
//! locate a byte or line without reading earlier pages. A splice stages its boundary pages
//! and the replacement before publication. Unchanged suffix data stays at the same address.
const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
// LLVM accepts vector register operands. Other backends use ordinary copies.
const wide = builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .avx2) and
    builtin.zig_backend == .stage2_llvm;
const stream_width = if (wide and builtin.cpu.has(.x86, .avx512bw)) 64 else 32;
const page_size = 4096;
// Group payloads separately from their directories. Adjacent pages then cost one copy,
// including when the Wasm host borrows the run and copies it into its own array.
const stride = 128;
// Three whole Wasm pages of payload fit beside the directory in a 256 KiB size class.
const pages = 3 * (64 << 10) / page_size;
const Slab = struct {
    bytes: [pages * page_size]u8 align(64),
    headers: [pages]Page,
    next: ?*Slab,
};
const Page = struct {
    ranks: [page_size / stride]u16,
    data: [*]align(64) u8,
    next: ?*Page,

    // Each vector supplies both the newline mask and the ASCII check. A streaming
    // replacement also writes that same cache line without fetching the old contents.
    fn indexPage(self: *Page, tail: *?Tail, stream: ?[]const u8) u32 {
        assert(wide or stream == null);
        const width = if (wide) stream_width else @min(64, std.simd.suggestVectorLength(u8).?);
        const V = @Vector(width, u8);
        var high: V = @splat(0);
        var total: u16 = 0;
        const dest = self.data;
        const src = if (stream) |data| data[0..page_size] else dest[0..page_size];
        // Keep two cache lines per rank in flight across page boundaries. Clamp the
        // lookahead once per page so the final hints stay inside the borrowed input.
        const ahead = if (stream) |data| @min(page_size / 2, data.len - page_size) else 0;
        for (&self.ranks, 0..) |*rank, i| {
            if (wide and stream != null) {
                @prefetch(stream.?.ptr + ahead + i * stride, .{});
                @prefetch(stream.?.ptr + ahead + i * stride + 64, .{});
            }
            inline for (0..stride / width) |j| {
                const pos = i * stride + j * width;
                const v: V = src[pos..][0..width].*;
                if (wide and stream != null) {
                    asm volatile ("vmovntdq %[v], (%[ptr])"
                        :
                        : [ptr] "r" (dest + pos),
                          [v] "x" (v),
                        : .{ .memory = true });
                }
                high |= v;
                total +%= std.simd.countTrues(v == @as(V, @splat('\n')));
            }
            rank.* = total;
        }
        assert(total <= page_size);
        if (tail.*) |t| {
            if (t.len != 0 or @reduce(.Or, high >= @as(V, @splat(128)))) tail.* = t.extend(src);
        }
        return total;
    }

    // Only the existing prefix has ranks. An append may resume inside its last bucket.
    fn indexRange(self: *Page, offset: u32, end: u32) u32 {
        assert(offset < end);
        assert(end <= page_size);
        const before = if (offset == 0) 0 else self.ranks[(offset - 1) / stride];
        var total = before;
        var pos = offset;
        while (pos < end) {
            const i = pos / stride;
            const next = @min(end, (i + 1) * stride);
            const bytes = self.data[pos..next];
            total += @intCast(if (bytes.len == stride)
                std.mem.countScalar(u8, bytes[0..stride], '\n')
            else
                std.mem.countScalar(u8, bytes, '\n'));
            self.ranks[i] = total;
            pos = next;
        }
        return total - before;
    }

    fn extend(self: *Page, offset: u32, data: []const u8) u32 {
        assert(offset + data.len <= page_size);
        @memcpy(self.data[offset..][0..data.len], data);
        return self.indexRange(offset, offset + @as(u32, @intCast(data.len)));
    }
};
// Store cumulative byte and newline counts relative to one movable origin. A splice
// near the front shifts the origin and the prefix instead of every later count. Both
// coordinates wrap, but their differences always fit within the file limit.
const Counts = @Vector(2, u32);
const Block = struct { page: *Page, stop: Counts };
pub const max_pages = 16384;
pub const max_file = 16 << 20;

pub const Error = error{ OutOfMemory, Limit, InvalidText, InvalidRange };

/// A native owner reserves the exact result, which the read copies into even from one span.
/// The allocation must remain exclusive until the read returns.
pub const Reserve = extern struct {
    context: *anyopaque,
    allocate: *const fn (*anyopaque, u32) callconv(.c) ?[*]u8,
};
pub const Output = union(enum) { borrow, buffer: []u8, reserve: *const Reserve, runs: *Runs };

/// A single-threaded host's read: the spans of the volume's own bytes, which the host copies
/// before its next call, so the read itself copies nothing. `len` totals the spans.
pub const Runs = struct {
    gpa: Allocator,
    spans: std.ArrayList([]const u8) = .empty,
    len: u32 = 0,

    /// Lists `data` as the only span, for a reply the volume built elsewhere.
    pub fn only(self: *Runs, data: []const u8) Error![]const u8 {
        self.spans.clearRetainingCapacity();
        self.len = @intCast(data.len);
        if (data.len != 0) try self.spans.append(self.gpa, data);
        assert(self.spans.items.len <= 1);
        return "";
    }
};

/// The host lends a fixed byte range for one call. The copy must not fail or reenter.
pub const Upload = struct {
    len: u32,
    copy: *const fn ([*]u8, u32, u32) callconv(.c) void,
};
pub const Input = union(enum) { bytes: []const u8, upload: Upload };

pub const Space = struct {
    gpa: Allocator,
    slabs: ?*Slab = null,
    free: ?*Page = null,
    live: u32 = 0,
    scratch: std.ArrayList(u8) = .empty,

    fn take(self: *Space) Error!*Page {
        if (self.free == null) {
            // Safe builds would fill the whole slab, touching pages no file holds yet.
            const raw = self.gpa.rawAlloc(@sizeOf(Slab), .of(Slab), @returnAddress()) orelse
                return error.OutOfMemory;
            const slab: *Slab = @ptrCast(@alignCast(raw));
            slab.next = self.slabs;
            self.slabs = slab;
            for (&slab.headers, 0..) |*p, i| {
                p.data = @alignCast(slab.bytes[i * page_size ..].ptr);
                p.next = if (i + 1 < pages) &slab.headers[i + 1] else null;
            }
            self.free = &slab.headers[0];
        }
        const page = self.free.?;
        self.free = page.next;
        return page;
    }

    fn release(self: *Space, blocks: []const Block) void {
        // Preserve physical order when the next overwrite reuses this run.
        var n: u32 = @intCast(blocks.len);
        while (n > 0) {
            n -= 1;
            const page = blocks[n].page;
            page.next = self.free;
            self.free = page;
        }
    }

    pub fn deinit(self: *Space) void {
        while (self.slabs) |slab| {
            self.slabs = slab.next;
            const raw: [*]u8 = @ptrCast(slab);
            self.gpa.rawFree(raw[0..@sizeOf(Slab)], .of(Slab), @returnAddress());
        }
        self.scratch.deinit(self.gpa);
    }
};

// A byte append can complete only the final scalar. Keep its prefix across pages and
// appends once the file has an index. Null means more bytes cannot repair the text.
const Tail = struct {
    bytes: [4]u8 = undefined,
    len: u8 = 0,

    fn extend(self: Tail, data: []const u8) ?Tail {
        var rest = data;
        if (self.len != 0) {
            var pending = self;
            const width = std.unicode.utf8ByteSequenceLength(self.bytes[0]) catch unreachable;
            assert(self.len < width);
            const take = @min(rest.len, width - self.len);
            @memcpy(pending.bytes[self.len..][0..take], rest[0..take]);
            pending.len += @intCast(take);
            if (pending.len < width) return pending;
            if (!std.unicode.utf8ValidateSlice(pending.bytes[0..width])) return null;
            rest = rest[take..];
        }
        if (validText(rest)) return .{};
        var n: u8 = 1;
        while (n <= @min(3, rest.len)) : (n += 1) {
            const start = rest.len - n;
            const width = std.unicode.utf8ByteSequenceLength(rest[start]) catch continue;
            if (n >= width or !validText(rest[0..start])) return null;
            assert(n < 4);
            var pending: Tail = .{ .len = n };
            @memcpy(pending.bytes[0..n], rest[start..]);
            return pending;
        }
        return null;
    }
};

// Skip ASCII on either side of a run. If a vector splits a scalar, let the standard
// decoder resume at the start of that vector with all remaining bytes.
pub fn validText(data: []const u8) bool {
    var rest = data;
    if (wide or (builtin.cpu.arch.isWasm() and builtin.cpu.has(.wasm, .simd128))) {
        const Mask = if (wide) u64 else u16;
        const width = @bitSizeOf(Mask);
        const V = @Vector(width, u8);
        while (rest.len >= width) : (rest = rest[width..]) {
            const v: V = rest[0..width].*;
            const high: Mask = @bitCast(v >= @as(V, @splat(128)));
            if (high == 0) continue;
            if (!std.unicode.utf8ValidateSlice(rest[@ctz(high) .. width - @clz(high)])) break;
        }
    }
    return std.unicode.utf8ValidateSlice(rest);
}

/// The `st_mode` type bits of each entry kind.
pub const mode_type = 0o170000;
pub const mode_file = 0o100000;
pub const mode_directory = 0o040000;
pub const mode_link = 0o120000;
pub const mode_fifo = 0o010000;

/// Inode metadata. Times count nanoseconds since the Unix epoch on the host's clock.
pub const Meta = struct {
    mode: u32 = mode_file | 0o644,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u32 = 1,
    atime: i64 = 0,
    mtime: i64 = 0,
    ctime: i64 = 0,
    birthtime: i64 = 0,

    /// A fresh entry of one kind, with every time at `now`.
    pub fn fresh(mode: u32, now: i64) Meta {
        assert(mode & mode_type != 0);
        assert(mode & ~@as(u32, mode_type | 0o7777) == 0);
        const nlink: u32 = if (mode & mode_type == mode_directory) 2 else 1;
        return .{
            .mode = mode,
            .nlink = nlink,
            .atime = now,
            .mtime = now,
            .ctime = now,
            .birthtime = now,
        };
    }

    pub fn isLink(self: Meta) bool {
        return self.mode & mode_type == mode_link;
    }
};

pub const File = struct {
    revision: u32 = 0,
    /// Hard links share one file, and so its metadata.
    meta: Meta = .{},
    blocks: std.ArrayList(Block) = .empty,
    head: u32 = 0,
    origin: Counts = @splat(0),
    indexed: bool = false,
    tail: ?Tail = .{},

    pub fn live(self: File) []Block {
        assert(self.head <= self.blocks.items.len);
        return self.blocks.items[self.head..];
    }

    pub fn size(self: File) u32 {
        return self.offset(@intCast(self.live().len));
    }

    pub fn discard(self: *File, space: *Space) void {
        assert(space.live >= self.live().len);
        space.live -= @intCast(self.live().len);
        space.release(self.live());
        self.blocks.deinit(space.gpa);
        self.* = .{};
    }

    pub fn truncate(self: *File, space: *Space, len: u32) Error!void {
        if (len > max_file) return error.Limit;
        const kept = @min(len, self.size());
        try space.scratch.resize(space.gpa, len);
        _ = try self.range(space, 0, kept, .{ .buffer = space.scratch.items });
        @memset(space.scratch.items[kept..], 0);
        try self.overwrite(space, .{ .bytes = space.scratch.items });
        assert(self.size() == len);
    }

    fn stop(self: File, i: u32) Counts {
        assert(i <= self.live().len);
        return if (i == 0) self.origin else self.live()[i - 1].stop;
    }

    fn offset(self: File, i: u32) u32 {
        return self.stop(i)[0] -% self.origin[0];
    }

    fn lines(self: File, i: u32) u32 {
        return self.stop(i)[1] -% self.origin[1];
    }

    pub fn bytes(self: File, i: u32) []const u8 {
        const b = self.live()[i];
        const len = b.stop[0] -% self.stop(i)[0];
        assert(len > 0);
        assert(len <= page_size);
        return b.page.data[0..len];
    }

    // Preserve piece boundaries across restore. Repacking at absolute offsets would
    // change every later digest after a single insertion near the front.
    pub fn restorePiece(self: *File, space: *Space, data: []const u8) Error!void {
        if (space.live == max_pages or data.len == 0 or data.len > page_size or
            data.len > max_file - self.size()) return error.Limit;
        assert(!self.indexed);
        assert(self.head == 0);
        try self.blocks.ensureUnusedCapacity(space.gpa, 1);
        const page = try space.take();
        @memcpy(page.data[0..data.len], data);
        const end = self.size() + @as(u32, @intCast(data.len));
        self.blocks.appendAssumeCapacity(.{ .page = page, .stop = .{ end, 0 } });
        space.live += 1;
    }

    // Return the first block whose cumulative count exceeds the zero-based position.
    fn locate(self: File, comptime field: enum { end, lines }, position: u32) u32 {
        var lo: u32 = 0;
        var hi: u32 = @intCast(self.live().len);
        assert(hi <= max_pages);
        if (field == .end) {
            // A packed prefix has no holes. Short pages can only move the answer right.
            lo = position / page_size;
            if (lo == hi or self.offset(lo + 1) > position) return lo;
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const value = if (field == .end) self.offset(mid + 1) else self.lines(mid + 1);
            if (value <= position) lo = mid + 1 else hi = mid;
        }
        assert(lo == hi);
        return lo;
    }

    pub fn lineCount(self: File) u32 {
        const count: u32 = @intCast(self.live().len);
        if (count == 0) return 0;
        const last = self.bytes(count - 1);
        return self.lines(count) + @as(u32, @intFromBool(last[last.len - 1] != '\n'));
    }

    /// Byte offset after n complete lines, clamped at EOF.
    pub fn after(self: File, n: u32) u32 {
        if (n == 0) return 0;
        const i = self.locate(.lines, n - 1);
        if (i == self.live().len) return self.size();
        const data = self.bytes(i);
        var left = n - self.lines(i);
        assert(left > 0);
        assert(left <= data.len);
        if (left == self.lines(i + 1) - self.lines(i) and data[data.len - 1] == '\n')
            return self.offset(i + 1);
        const ranks = &self.live()[i].page.ranks;
        var bucket: u32 = 0;
        while (ranks[bucket] < left) bucket += 1;
        if (bucket != 0) left -= ranks[bucket - 1];
        var pos: u32 = bucket * stride;
        while (left > 0) : (left -= 1) {
            pos = @intCast(1 + std.mem.findScalarPos(u8, data, pos, '\n').?);
        }
        return self.offset(i) + pos;
    }

    /// Borrow a single span until the next call, or gather directly into the destination.
    pub fn range(self: File, space: *Space, start: u32, end: u32, output: Output) Error![]const u8 {
        assert(start <= end);
        assert(end <= self.size());
        if (output == .runs) return self.spans(start, end, output.runs);
        if (start == end) return "";
        var i = self.locate(.end, start);
        const len = end - start;
        var dest: []u8 = undefined;
        var pos = start;
        while (pos < end) {
            const ptr = self.live()[i].page.data + (pos - self.offset(i));
            i += 1;
            // Slab headers separate payload arrays, so adjacent addresses share a slab.
            while (self.offset(i) < end and
                self.live()[i].page.data == ptr + (self.offset(i) - pos)) i += 1;
            const next = @min(end, self.offset(i));
            if (pos == start) {
                // A reservation always takes a copy, which a native host makes under the owner's
                // lock. Only a borrow returns the pages themselves.
                if (output == .borrow and next == end) return ptr[0..len];
                dest = switch (output) {
                    .buffer => |buf| if (len <= buf.len) buf[0..len] else return error.Limit,
                    .reserve => |r| (r.allocate(r.context, len) orelse return error.OutOfMemory)[0..len],
                    .borrow => blk: {
                        try space.scratch.resize(space.gpa, len);
                        break :blk space.scratch.items;
                    },
                    .runs => unreachable,
                };
            }
            @memcpy(dest[pos - start .. next - start], ptr[0 .. next - pos]);
            pos = next;
        }
        return dest;
    }

    // Lists each run of adjacent pages that `range` would copy.
    fn spans(self: File, start: u32, end: u32, runs: *Runs) Error![]const u8 {
        runs.spans.clearRetainingCapacity();
        runs.len = end - start;
        var i = if (start == end) 0 else self.locate(.end, start);
        var pos = start;
        while (pos < end) {
            const ptr = self.live()[i].page.data + (pos - self.offset(i));
            i += 1;
            while (self.offset(i) < end and
                self.live()[i].page.data == ptr + (self.offset(i) - pos)) i += 1;
            const next = @min(end, self.offset(i));
            assert(next > pos);
            try runs.spans.append(runs.gpa, ptr[0 .. next - pos]);
            pos = next;
        }
        assert(runs.spans.items.len <= self.live().len);
        return "";
    }

    fn index(self: *File, stream: ?[]const u8) void {
        assert(self.origin[0] == 0);
        assert(self.origin[1] == 0);
        self.tail = .{};
        var breaks: u32 = 0;
        for (self.live(), 0..) |*block, i| {
            const part = if (stream) |data|
                data[i * page_size .. @min(data.len, (i + 1) * page_size)]
            else
                self.bytes(@intCast(i));
            if (std.simd.suggestVectorLength(u8) != null and part.len == page_size) {
                const input = if (stream) |data| data[i * page_size ..] else null;
                breaks += block.page.indexPage(&self.tail, input);
            } else {
                if (self.tail) |tail| self.tail = tail.extend(part);
                if (stream != null) @memcpy(block.page.data[0..part.len], part);
                breaks += block.page.indexRange(0, @intCast(part.len));
            }
            if (stream != null) block.stop[0] = @intCast(i * page_size + part.len);
            block.stop[1] = breaks;
        }
        self.indexed = true;
    }

    pub fn checkText(self: *File) Error!void {
        if (!self.indexed) self.index(null);
        const tail = self.tail orelse return error.InvalidText;
        if (tail.len != 0) return error.InvalidText;
    }

    pub fn overwrite(self: *File, space: *Space, input: Input) Error!void {
        const len = switch (input) {
            .bytes => |data| data.len,
            .upload => |upload| upload.len,
        };
        assert(len <= max_file);
        const count: u32 = @intCast((len + page_size - 1) / page_size);
        const old: u32 = @intCast(self.live().len);
        if (count > old) {
            if (space.live - old + count > max_pages) return error.Limit;
            // Repeated front deletions followed by whole writes must not grow the head.
            if (self.head != 0) {
                @memmove(self.blocks.items[0..old], self.live());
                self.blocks.items.len = old;
                self.head = 0;
            }
            try self.blocks.ensureTotalCapacity(space.gpa, count);
            const begin = self.blocks.items.len;
            errdefer {
                space.release(self.blocks.items[begin..]);
                self.blocks.items.len = begin;
            }
            for (old..count) |_| {
                const page = try space.take();
                self.blocks.appendAssumeCapacity(.{ .page = page, .stop = undefined });
            }
        } else {
            space.release(self.live()[count..]);
            self.blocks.items.len = self.head + count;
        }

        // Only the growth needs a reservation. No error can follow the first overwrite.
        space.live = space.live - old + count;
        self.origin = @splat(0);
        // The 2 MiB crossover exceeds the benchmark machine's private L2. Fence the
        // non-temporal stores once, before the caller can publish the new revision.
        if (wide and input == .bytes and len >= 2 << 20) {
            self.index(input.bytes);
            asm volatile ("sfence" ::: .{ .memory = true });
            return;
        }
        // Cached copies need no line counts until the first text operation.
        self.indexed = false;
        var i: u32 = 0;
        const blocks = self.live();
        while (i < count) {
            const start = i * page_size;
            const dest = blocks[i].page.data;
            while (i < count) {
                i += 1;
                blocks[i - 1].stop = .{ @intCast(@min(i * page_size, len)), 0 };
                if (i == count or blocks[i].page.data != dest + (i * page_size - start)) break;
            }
            const end = blocks[i - 1].stop[0];
            switch (input) {
                .bytes => |data| copyRun(dest, data[start..end]),
                .upload => |upload| upload.copy(dest, start, end - start),
            }
        }
        assert(self.size() == len);
    }

    // Four 32-byte loads per group keep the stores aligned even for sliced inputs.
    // A 64-byte load would straddle two cache lines on every unaligned iteration.
    fn copyRun(noalias dest: [*]align(64) u8, noalias data: []const u8) void {
        if (!wide) return @memcpy(dest[0..data.len], data);
        const batch = 128;
        var at: u32 = 0;
        while (at + batch <= data.len) : (at += batch) {
            @memcpy(dest[at..][0..batch], data[at..][0..batch]);
        }
        @memcpy(dest[at..data.len], data[at..]);
    }

    pub fn boundary(self: File, pos: u32) bool {
        if (pos == 0 or pos == self.size()) return true;
        const i = self.locate(.end, pos - 1);
        return self.bytes(i)[pos - 1 - self.offset(i)] == '\n';
    }

    pub fn append(self: *File, space: *Space, data: []const u8) Error!void {
        const n: u32 = @intCast(self.live().len);
        if (data.len > max_file - self.size()) return error.Limit;
        if (data.len == 0) return;
        // No snapshot shares this private tail. Extending its unused space cannot change
        // published bytes. No fallible action follows the first write.
        if (n > 0 and data.len <= page_size - self.bytes(n - 1).len) {
            const tail = &self.live()[n - 1];
            const from = tail.stop[0] -% self.stop(n - 1)[0];
            if (self.indexed) {
                tail.stop +%= Counts{ @intCast(data.len), tail.page.extend(from, data) };
            } else {
                @memcpy(tail.page.data[from..][0..data.len], data);
                tail.stop[0] += @intCast(data.len);
            }
        } else try self.splice(space, self.size(), self.size(), data);
        if (self.indexed) {
            if (self.tail) |tail| self.tail = tail.extend(data);
        }
    }

    /// A private page has one owner. An equal-width edit without line breaks leaves every
    /// index intact, so the commit touches only the matched bytes and needs no reservation.
    pub fn edit(self: *File, space: *Space, at: u32, old: []const u8, new: []const u8) Error!void {
        assert(old.len > 0);
        const end = at + @as(u32, @intCast(old.len));
        assert(end <= self.size());
        if (old.len == new.len and std.mem.findScalar(u8, old, '\n') == null and
            std.mem.findScalar(u8, new, '\n') == null)
        {
            const i = self.locate(.end, at);
            if (end <= self.offset(i + 1)) {
                const page = self.live()[i].page;
                @memcpy(page.data[at - self.offset(i) ..][0..new.len], new);
                return;
            }
        }
        try self.splice(space, at, end, new);
    }

    pub fn splice(self: *File, space: *Space, start: u32, end: u32, data: []const u8) Error!void {
        assert(start <= end);
        assert(end <= self.size());
        if (data.len > max_file - (self.size() - (end - start))) return error.Limit;
        const n: u32 = @intCast(self.live().len);
        var first = self.locate(.end, start);
        if (first > 0 and start == self.offset(first) and self.bytes(first - 1).len < page_size)
            first -= 1;
        var last = if (end == 0) @as(u32, 0) else self.locate(.end, end - 1) + 1;
        const base = self.offset(first);
        const prefix = if (base == start) "" else self.bytes(first)[0 .. start - base];
        const suffix = if (self.offset(last) == end)
            ""
        else
            self.bytes(last - 1)[end - self.offset(last - 1) ..];
        // Repack a short neighbor so repeated one-byte growth never strands one page per edit.
        var len: u32 = @intCast(prefix.len + data.len + suffix.len);
        var neighbor: []const u8 = "";
        if (last < n and len % page_size != 0 and self.bytes(last).len < page_size) {
            neighbor = self.bytes(last);
            len += @intCast(neighbor.len);
            last += 1;
        }
        const count = (len + page_size - 1) / page_size;
        const removed = last - first;
        if (space.live - removed + count > max_pages) return error.Limit;
        const front = first + count < n - last and count <= self.head + removed;
        if (!front and self.head + n - removed + count > self.blocks.capacity) {
            // Exhaust spare slots at both ends before growing the table.
            @memmove(self.blocks.items[0..n], self.live());
            self.blocks.items.len = n;
            self.head = 0;
            try self.blocks.ensureTotalCapacity(space.gpa, n - removed + count);
        }
        var local: [2]Block = undefined;
        const fresh = if (count <= local.len)
            local[0..count]
        else
            try space.gpa.alloc(Block, count);
        defer if (count > local.len) space.gpa.free(fresh);
        const parts = [4][]const u8{ prefix, data, suffix, neighbor };
        const finish = try stage(space, fresh, self.stop(first), parts);
        const delta = finish -% self.stop(last);

        // Publishing the block run and updating prefix counters never allocates.
        space.release(self.live()[first..last]);
        if (front) {
            const head = self.head + removed - count;
            @memmove(self.blocks.items[head..][0..first], self.live()[0..first]);
            self.head = head;
            @memcpy(self.live()[first..][0..count], fresh);
        } else self.blocks.replaceRangeAssumeCapacity(self.head + first, removed, fresh);
        space.live = space.live - removed + count;
        if (first + count < n - last) {
            self.origin -%= delta;
            for (self.live()[0 .. first + count]) |*b| b.stop -%= delta;
        } else {
            for (self.live()[first + count ..]) |*b| b.stop +%= delta;
        }
        assert(self.size() <= max_file);
    }
};

fn stage(space: *Space, blocks: []Block, base: Counts, parts: [4][]const u8) Error!Counts {
    var used: u32 = 0;
    errdefer space.release(blocks[0..used]);
    var total = base;
    var pos: u32 = 0;
    for (parts) |part| {
        var rest = part;
        while (rest.len > 0) {
            const offset = pos % page_size;
            if (offset == 0) {
                assert(used < blocks.len);
                blocks[used].page = try space.take();
                used += 1;
            }
            const b = &blocks[used - 1];
            const len: u32 = @intCast(@min(page_size - offset, rest.len));
            total +%= Counts{ len, b.page.extend(offset, rest[0..len]) };
            pos += len;
            b.stop = total;
            rest = rest[len..];
        }
    }
    assert(used == blocks.len);
    return total;
}
