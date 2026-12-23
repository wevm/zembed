//! A store whose tenant lives in a JavaScript host, which answers only asynchronously. The core
//! reads a cache of heads and blocks that the host feeds, and queues each write in an outbox
//! that the host sends to its store after the core call returns (group commit). A read past
//! the cache refuses with `Gap` and records the missing head or block, which the host fetches
//! before it retries. Only calls that read before they change anything retry: an open loads
//! every head first, and `journal.prefetch` reads a named run's receipts before the run. A
//! proposal the store refuses fences the cache, so every later call refuses.
//!
//! Departure: a guest sees a commit before the store acknowledges it. The host flushes the
//! outbox before any event, work item or result leaves the core call, so no effect escapes
//! ahead of its durable commit.
const std = @import("std");
const sdk = @import("sdk");
const stores = sdk.stores;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Digest = stores.Digest;
const Error = stores.Error;
const Sha = std.crypto.hash.sha2.Sha256;

/// Each tenant's latest head the host fed or the core proposed.
const Head = struct { token: u64, bytes: []u8 };
/// A read the cache could not answer: a block by its digest, or the head of `id` when the
/// digest is null.
pub const Miss = struct { digest: ?Digest, id: []u8 };
/// One pass of `journal.prefetch` misses at most a row and a reply of each chain, and an open
/// at most one head per overlay and two more. Later misses refuse without a record.
const max_misses = 1024;

/// The cache and outbox of one JavaScript store.
pub const External = struct {
    gpa: Allocator,
    /// Heads by machine id. A null head records that the store holds none.
    heads: std.StringHashMapUnmanaged(?Head) = .empty,
    blocks: std.AutoHashMapUnmanaged(Digest, []u8) = .empty,
    /// Encoded writes and exchanges in the order the core made them.
    outbox: std.ArrayList(u8) = .empty,
    /// The reads that refused with `Gap` since the host last fed what they named.
    misses: std.ArrayList(Miss) = .empty,
    /// Tokens the core assigns to its own proposals. The host numbers fed heads above 2^40.
    counter: u64 = 0,
    fenced: bool = false,

    /// Opens a store whose callbacks read and write this cache.
    pub fn open(gpa: Allocator, key: Digest) Error!stores.Store {
        const self = try gpa.create(External);
        self.* = .{ .gpa = gpa };
        return .{ .context = self, .key = key, .vtable = &.{
            .load = load,
            .readBlock = readBlock,
            .writeBlocks = writeBlocks,
            .compareExchange = compareExchange,
            .close = close,
        } };
    }

    pub fn of(store: *stores.Store) *External {
        return @ptrCast(@alignCast(store.context));
    }

    fn get(context: *anyopaque) *External {
        return @ptrCast(@alignCast(context));
    }

    fn close(context: *anyopaque) void {
        const self = get(context);
        const gpa = self.gpa;
        var heads = self.heads.iterator();
        while (heads.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |head| gpa.free(head.bytes);
        }
        self.heads.deinit(gpa);
        var blocks = self.blocks.valueIterator();
        while (blocks.next()) |data| gpa.free(data.*);
        self.blocks.deinit(gpa);
        self.outbox.deinit(gpa);
        for (self.misses.items) |item| gpa.free(item.id);
        self.misses.deinit(gpa);
        gpa.destroy(self);
    }

    /// Records the store's head for `id`, or its absence when `bytes` is null.
    pub fn feedHead(self: *External, id: Bytes, token: u64, bytes: ?Bytes) Error!void {
        assert(id.len != 0);
        assert(bytes == null or token != 0);
        const owned: ?Head = if (bytes) |b| .{ .token = token, .bytes = try self.gpa.dupe(u8, b) } else null;
        errdefer if (owned) |head| self.gpa.free(head.bytes);
        const entry = try self.heads.getOrPut(self.gpa, id);
        if (entry.found_existing) {
            if (entry.value_ptr.*) |head| self.gpa.free(head.bytes);
        } else {
            entry.key_ptr.* = self.gpa.dupe(u8, id) catch |err| {
                self.heads.removeByPtr(entry.key_ptr);
                return err;
            };
        }
        entry.value_ptr.* = owned;
        self.answer(null, id);
        assert(self.heads.contains(id));
    }

    /// Caches a block the host read, under its own digest. Clears the miss it answers.
    pub fn feedBlock(self: *External, data: Bytes) Error!void {
        var digest: Digest = undefined;
        Sha.hash(data, &digest, .{});
        try self.keep(digest, data);
        self.answer(digest, "");
        assert(self.blocks.contains(digest));
    }

    fn keep(self: *External, digest: Digest, data: Bytes) Error!void {
        if (self.blocks.contains(digest)) return;
        const owned = try self.gpa.dupe(u8, data);
        errdefer self.gpa.free(owned);
        try self.blocks.put(self.gpa, digest, owned);
    }

    fn load(context: *anyopaque, gpa: Allocator, id: Bytes) Error!?stores.Store.Head {
        const self = get(context);
        if (self.fenced) return error.OwnershipLost;
        // The host feeds a head it was asked for, and the caller retries.
        const entry = self.heads.get(id) orelse {
            try self.miss(null, id);
            return error.Gap;
        };
        const head = entry orelse return null;
        assert(head.token != 0);
        return .{ .token = head.token, .bytes = try gpa.dupe(u8, head.bytes) };
    }

    fn readBlock(context: *anyopaque, gpa: Allocator, id: Bytes, digest: Digest) Error!Bytes {
        const self = get(context);
        if (self.fenced) return error.OwnershipLost;
        if (self.blocks.get(digest)) |data| return gpa.dupe(u8, data);
        try self.miss(digest, id);
        return error.Gap;
    }

    // Records one refused read once. A head miss names its id, a block miss its digest.
    fn miss(self: *External, digest: ?Digest, id: Bytes) Error!void {
        for (self.misses.items) |item| {
            if (same(item, digest, id)) return;
        }
        if (self.misses.items.len == max_misses) return;
        try self.misses.ensureUnusedCapacity(self.gpa, 1);
        self.misses.appendAssumeCapacity(.{ .digest = digest, .id = try self.gpa.dupe(u8, id) });
        assert(self.misses.items.len <= max_misses);
    }

    // Drops the misses a fed head or block answers.
    fn answer(self: *External, digest: ?Digest, id: Bytes) void {
        var at: usize = 0;
        while (at < self.misses.items.len) {
            const item = self.misses.items[at];
            if (same(item, digest, id)) {
                self.gpa.free(item.id);
                _ = self.misses.orderedRemove(at);
            } else at += 1;
        }
        assert(at == self.misses.items.len);
    }

    // A block miss matches by digest alone, since every id shares one block space.
    fn same(item: Miss, digest: ?Digest, id: Bytes) bool {
        if (digest) |d| return item.digest != null and std.mem.eql(u8, &item.digest.?, &d);
        return item.digest == null and std.mem.eql(u8, item.id, id);
    }

    fn writeBlocks(context: *anyopaque, id: Bytes, blocks: []const stores.Block) Error!void {
        const self = get(context);
        if (self.fenced) return error.OwnershipLost;
        try self.queue(0, id, blocks);
    }

    fn compareExchange(context: *anyopaque, id: Bytes, expected: u64, head: Bytes, blocks: []const stores.Block) Error!stores.Store.Exchange {
        const self = get(context);
        if (self.fenced) return error.OwnershipLost;
        const current = self.heads.get(id) orelse return error.Storage;
        const token = if (current) |h| h.token else 0;
        if (token != expected) return .conflict;
        self.counter += 1;
        const local = self.counter;
        assert(local < 1 << 40);
        try self.queue(1, id, blocks);
        try self.int(u64, expected);
        try self.int(u64, local);
        try self.int(u32, @intCast(head.len));
        try self.outbox.appendSlice(self.gpa, head);
        try self.feedHead(id, local, head);
        assert(self.heads.get(id).?.?.token == local);
        return .{ .stored = local };
    }

    // One entry: its kind, the id, then each block's digest, length and bytes. An exchange
    // appends its expected token, its local token and its head.
    fn queue(self: *External, kind: u8, id: Bytes, blocks: []const stores.Block) Error!void {
        assert(kind < 2);
        try self.outbox.append(self.gpa, kind);
        try self.int(u32, @intCast(id.len));
        try self.outbox.appendSlice(self.gpa, id);
        try self.int(u32, @intCast(blocks.len));
        for (blocks) |block| {
            try self.keep(block.digest, block.data);
            try self.outbox.appendSlice(self.gpa, &block.digest);
            try self.int(u32, @intCast(block.data.len));
            try self.outbox.appendSlice(self.gpa, block.data);
        }
    }

    fn int(self: *External, comptime T: type, value: T) Error!void {
        try self.outbox.appendSlice(self.gpa, &std.mem.toBytes(std.mem.nativeToLittle(T, value)));
    }
};
