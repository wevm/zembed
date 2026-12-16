//! A store whose tenant lives in a JavaScript host, which answers only asynchronously. The core
//! reads a cache of heads and blocks that the host feeds, and queues each write in an outbox
//! that the host sends to its store after the core call returns (group commit). A read past
//! the cache refuses with `Gap` and records the missing block, which the host fetches before
//! it retries. A proposal the store refuses fences the cache, so every later call refuses.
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

/// The cache and outbox of one JavaScript store.
pub const External = struct {
    gpa: Allocator,
    /// Heads by machine id. A null head records that the store holds none.
    heads: std.StringHashMapUnmanaged(?Head) = .empty,
    blocks: std.AutoHashMapUnmanaged(Digest, []u8) = .empty,
    /// Encoded writes and exchanges in the order the core made them.
    outbox: std.ArrayList(u8) = .empty,
    /// The last block a read missed, and its machine id.
    missing: ?Digest = null,
    missing_id: std.ArrayList(u8) = .empty,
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
        self.missing_id.deinit(gpa);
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
    }

    /// Caches a block the host read, under its own digest. Clears the miss it answers.
    pub fn feedBlock(self: *External, data: Bytes) Error!void {
        var digest: Digest = undefined;
        Sha.hash(data, &digest, .{});
        try self.keep(digest, data);
        if (self.missing) |want| {
            if (std.mem.eql(u8, &want, &digest)) self.missing = null;
        }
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
        // The host feeds each head before the call that reads it, so a missing one is a bug.
        const entry = self.heads.get(id) orelse return error.Storage;
        const head = entry orelse return null;
        assert(head.token != 0);
        return .{ .token = head.token, .bytes = try gpa.dupe(u8, head.bytes) };
    }

    fn readBlock(context: *anyopaque, gpa: Allocator, id: Bytes, digest: Digest) Error!Bytes {
        const self = get(context);
        if (self.fenced) return error.OwnershipLost;
        if (self.blocks.get(digest)) |data| return gpa.dupe(u8, data);
        self.missing_id.clearRetainingCapacity();
        try self.missing_id.appendSlice(self.gpa, id);
        self.missing = digest;
        return error.Gap;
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
