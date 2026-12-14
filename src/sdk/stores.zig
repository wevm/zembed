//! Native storage driver. Only the host holds a store. No database call enters the volume.
const std = @import("std");
const fs = @import("files");
const storage = fs.storage;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Digest = storage.Digest;
pub const Block = storage.Block;
pub const Error = storage.Error;
pub const sqlite = @import("sqlite.zig").open;

/// A host owns one tenant. Close the store only after every borrower stops.
pub const Store = struct {
    context: *anyopaque,
    key: Digest,
    vtable: *const VTable,
    lock: std.atomic.Mutex = .unlocked,

    pub const Head = struct { token: u64, bytes: Bytes };
    pub const Exchange = union(enum) { stored: u64, replayed, conflict, uncertain };
    /// Reads allocate owned bytes with the supplied allocator. Writes borrow until return.
    pub const VTable = struct {
        load: *const fn (*anyopaque, Allocator, Bytes) Error!?Head,
        readBlock: *const fn (*anyopaque, Allocator, Bytes, Digest) Error!Bytes,
        writeBlocks: *const fn (*anyopaque, Bytes, []const Block) Error!void,
        /// Compare both fields under the write lock. Creation expects token zero and no bytes.
        compareExchange: *const fn (*anyopaque, Bytes, Head, Bytes, []const Block) Error!Exchange,
        close: *const fn (*anyopaque) void,
    };

    pub fn deinit(self: *Store) void {
        self.vtable.close(self.context);
        self.* = undefined;
    }
};

pub const Owner = struct {
    store: *Store,
    id: Bytes,
    // The codec overwrites its envelope while staging the next proposal.
    accepted: Store.Head = .{ .token = 0, .bytes = "" },
    buffer: [storage.max_head]u8 = undefined,
    image: storage.Image,

    pub fn open(gpa: Allocator, store: *Store, id: Bytes, nonce: [16]u8, access: fs.Access, tree: *fs.Volume, restore: bool) Error!*Owner {
        const self = try gpa.create(Owner);
        errdefer gpa.destroy(self);
        const name = try gpa.dupe(u8, id);
        errdefer gpa.free(name);
        self.* = .{ .id = name, .store = store, .image = try .init(gpa, store.key, nonce, id, access) };
        errdefer self.image.deinit();
        if (restore) {
            try self.rebuild(tree);
        } else {
            if (!store.lock.tryLock()) return error.Storage;
            defer store.lock.unlock();
            if (try store.vtable.load(store.context, gpa, id)) |head| {
                gpa.free(head.bytes);
                return error.AlreadyExists;
            }
            try self.image.create(tree);
        }
        _ = try tree.apply(.{}, .{ .op = .scope, .path = access.cwd, .a = access.read, .b = access.write });
        return self;
    }

    pub fn deinit(self: *Owner) void {
        const gpa = self.image.gpa;
        self.image.deinit();
        gpa.free(self.id);
        gpa.destroy(self);
    }

    fn rebuild(self: *Owner, tree: *fs.Volume) Error!void {
        const s = self.store;
        const gpa = self.image.gpa;
        if (!s.lock.tryLock()) return error.Storage;
        defer s.lock.unlock();
        const head = try s.vtable.load(s.context, gpa, self.id) orelse return error.NotFound;
        defer gpa.free(head.bytes);
        if (head.token == 0) return error.Corrupt;
        try self.image.begin(head.bytes);
        while (self.image.need) |key| {
            const data = try s.vtable.readBlock(s.context, gpa, self.id, key);
            defer gpa.free(data);
            try self.image.feed(tree, data);
        }
        self.remember(head);
    }

    fn remember(self: *Owner, head: Store.Head) void {
        std.debug.assert(head.token != 0);
        std.debug.assert(head.bytes.len <= self.buffer.len);
        const bytes = self.buffer[0..head.bytes.len];
        @memcpy(bytes, head.bytes);
        self.accepted = .{ .token = head.token, .bytes = bytes };
    }

    pub fn current(self: *Owner) Error!void {
        if (self.image.pending != 0) return error.OwnershipLost;
        const s = self.store;
        if (!s.lock.tryLock()) return error.Storage;
        defer s.lock.unlock();
        const head = try s.vtable.load(s.context, self.image.gpa, self.id) orelse return error.OwnershipLost;
        defer self.image.gpa.free(head.bytes);
        if (self.accepted.token != head.token or !std.mem.eql(u8, head.bytes, self.accepted.bytes))
            return error.OwnershipLost;
    }

    pub fn publish(self: *Owner) Error!void {
        const image = &self.image;
        if (image.pending == 0) return;
        const s = self.store;
        if (!s.lock.tryLock()) return error.Storage;
        defer s.lock.unlock();
        var blocks: []const Block = image.batch.items;
        while (blocks.len > storage.max_batch) {
            try s.vtable.writeBlocks(s.context, self.id, blocks[0..storage.max_batch]);
            blocks = blocks[storage.max_batch..];
        }
        const head = image.envelope[0..image.pending];
        const prior = self.accepted;
        const result = try s.vtable.compareExchange(s.context, self.id, prior, head, blocks);
        const next = switch (result) {
            .stored => |token| if (token == 0 or token == prior.token) return error.Uncertain else token,
            .conflict, .replayed => return if (prior.token == 0) error.AlreadyExists else error.OwnershipLost,
            .uncertain => return error.Uncertain,
        };
        self.remember(.{ .token = next, .bytes = head });
        image.accept();
    }

    pub fn review(self: *Owner, tree: *fs.Volume, access: fs.Access, data: Bytes, req: ?storage.Request) Error!fs.Reply {
        try self.current();
        const result = try self.image.review(tree, access, data, req);
        try self.publish();
        return result;
    }

    pub fn apply(self: *Owner, tree: *fs.Volume, access: fs.Access, r: fs.Request, req: ?storage.Request) Error!fs.Reply {
        try self.current();
        const result = try self.image.apply(tree, access, r, req);
        try self.publish();
        return result;
    }
};

/// Retain private files across owners within this process. Each call starts empty.
pub fn memory(gpa: Allocator, io: std.Io) Error!Store {
    var key: Digest = undefined;
    io.random(&key);
    return memoryWithKey(gpa, key);
}

pub fn memoryWithKey(gpa: Allocator, key: Digest) Error!Store {
    const m = try gpa.create(Memory);
    m.* = .{ .gpa = gpa };
    return .{ .context = m, .key = key, .vtable = &.{
        .load = Memory.load,
        .readBlock = Memory.read,
        .writeBlocks = Memory.write,
        .compareExchange = Memory.swap,
        .close = Memory.close,
    } };
}

const Memory = struct {
    const Entry = struct {
        token: u64 = 0,
        head: Bytes = "",
        witnesses: [2]Digest = undefined,
        blocks: std.AutoHashMapUnmanaged(Digest, Bytes) = .empty,
    };
    gpa: Allocator,
    machines: std.StringHashMapUnmanaged(Entry) = .empty,
    retained: u32 = 0,

    fn get(ctx: *anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx));
    }

    fn close(ctx: *anyopaque) void {
        const self = get(ctx);
        const gpa = self.gpa;
        var it = self.machines.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.head);
            var blocks = e.value_ptr.blocks.valueIterator();
            while (blocks.next()) |bytes| gpa.free(bytes.*);
            e.value_ptr.blocks.deinit(gpa);
        }
        self.machines.deinit(gpa);
        gpa.destroy(self);
    }

    fn load(ctx: *anyopaque, gpa: Allocator, id: Bytes) Error!?Store.Head {
        const e = get(ctx).machines.getPtr(id) orelse return null;
        if (e.token == 0) return null;
        return .{ .token = e.token, .bytes = try gpa.dupe(u8, e.head) };
    }

    fn read(ctx: *anyopaque, gpa: Allocator, id: Bytes, key: Digest) Error!Bytes {
        const e = get(ctx).machines.getPtr(id) orelse return error.Corrupt;
        return gpa.dupe(u8, e.blocks.get(key) orelse return error.Corrupt);
    }

    fn write(ctx: *anyopaque, id: Bytes, blocks: []const Block) Error!void {
        const self = get(ctx);
        const gpa = self.gpa;
        if (!self.machines.contains(id)) {
            if (self.machines.count() == 1024) return error.Limit;
            const name = try gpa.dupe(u8, id);
            errdefer gpa.free(name);
            try self.machines.put(gpa, name, .{});
        }
        const e = self.machines.getPtr(id).?;
        for (blocks) |b| {
            if (e.blocks.get(b.digest)) |old| {
                if (!std.mem.eql(u8, old, b.data)) return error.Corrupt;
                continue;
            }
            if (b.data.len + 64 > (256 << 20) - self.retained) return error.Limit;
            const owned = try gpa.dupe(u8, b.data);
            errdefer gpa.free(owned);
            try e.blocks.put(gpa, b.digest, owned);
            self.retained += @intCast(owned.len + 64);
        }
    }

    fn swap(ctx: *anyopaque, id: Bytes, prior: Store.Head, head: Bytes, blocks: []const Block) Error!Store.Exchange {
        const self = get(ctx);
        const expected = prior.token;
        const hash = storage.digest(head);
        const slot: u1 = @truncate(expected);
        if (self.machines.getPtr(id)) |e| {
            if (expected != e.token) {
                if (expected > e.token or e.token - expected > 2) return .uncertain;
                return if (std.mem.eql(u8, &hash, &e.witnesses[slot])) .replayed else .conflict;
            }
            if (!std.mem.eql(u8, prior.bytes, e.head)) return .conflict;
        } else {
            if (expected != 0) return .uncertain;
            if (prior.bytes.len != 0) return .conflict;
        }
        if (expected == std.math.maxInt(u64)) return error.Limit;
        try write(ctx, id, blocks);
        const e = self.machines.getPtr(id).?;
        const bytes = try self.gpa.dupe(u8, head);
        self.gpa.free(e.head);
        e.head = bytes;
        e.witnesses[slot] = hash;
        e.token += 1;
        return .{ .stored = e.token };
    }
};
