//! Drive the recovery bridge against a host store. Only a fresh exchange grants work.
//! The bridge owns the checkpoint format and the transitions in Recovery.tla, R1 to R4.
const std = @import("std");
const bridge = @import("recovery");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const capacity = bridge.capacity;
const max_input = 4096;
const max_head = capacity - 128;
const max_fuel = 1_000_000;

pub const Error = Store.Error || error{
    Invalid,
    NotFound,
    Busy,
    OwnershipLost,
    NotCheckpointable,
    PermissionDenied,
    Limited,
};

/// Load copies one consistent head into the caller's buffer. Exchange atomically installs
/// the exact bytes at the expected token, or requires absence for null. Never reuse tokens.
/// Each callback borrows its arguments until return. Report ambiguous writes as uncertain.
pub const Store = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, []const u8, []u8) Store.Error!?Head,
    compare_exchange: *const fn (*anyopaque, Proposal) Store.Error!Exchange,

    pub const Error = error{ Storage, OutOfMemory };
    pub const Head = struct { token: u64, len: u32 };
    pub const Proposal = struct { id: []const u8, expected: ?u64, head: []const u8 };
    pub const Exchange = union(enum) { stored: u64, replayed, conflict, uncertain };
};

/// Retain one head per machine and the most recent winner until deinit.
pub const MemoryStore = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    rows: std.StringHashMapUnmanaged(Row) = .empty,

    const Row = struct { token: u64, head: []u8 };

    /// Keep this address stable while any owner borrows the store.
    pub fn store(self: *MemoryStore) Store {
        return .{ .context = self, .load = load, .compare_exchange = exchange };
    }

    pub fn deinit(self: *MemoryStore) void {
        var it = self.rows.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.head);
        }
        self.rows.deinit(self.gpa);
        self.* = undefined;
    }

    fn load(context: *anyopaque, id: []const u8, buffer: []u8) Store.Error!?Store.Head {
        const self: *MemoryStore = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const row = self.rows.get(id) orelse return null;
        assert(row.token != 0);
        assert(row.head.len <= max_head);
        if (row.head.len > buffer.len) return error.Storage;
        @memcpy(buffer[0..row.head.len], row.head);
        return .{ .token = row.token, .len = @intCast(row.head.len) };
    }

    fn exchange(context: *anyopaque, p: Store.Proposal) Store.Error!Store.Exchange {
        const self: *MemoryStore = @ptrCast(@alignCast(context));
        if (!validId(p.id) or p.head.len == 0 or p.head.len > max_head) return error.Storage;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.rows.getPtr(p.id)) |row| {
            assert(row.token > 0);
            if (p.expected != row.token) {
                const prior: ?u64 = if (row.token == 1) null else row.token - 1;
                if (p.expected != prior) return .uncertain;
                return if (std.mem.eql(u8, row.head, p.head)) .replayed else .conflict;
            }
            if (row.token == std.math.maxInt(u64)) return error.Storage;
            const copy = try self.gpa.dupe(u8, p.head);
            self.gpa.free(row.head);
            row.* = .{ .head = copy, .token = row.token + 1 };
            assert(row.token != p.expected.?);
            return .{ .stored = row.token };
        }
        if (p.expected != null) return .conflict;
        const id = try self.gpa.dupe(u8, p.id);
        errdefer self.gpa.free(id);
        const bytes = try self.gpa.dupe(u8, p.head);
        errdefer self.gpa.free(bytes);
        try self.rows.putNoClobber(self.gpa, id, .{ .token = 1, .head = bytes });
        return .{ .stored = 1 };
    }
};

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// A stored owner runs one portable job. Do not copy it or deinit during a call.
pub const Owner = struct {
    gpa: Allocator,
    io: Io,
    store: Store,
    id: [64]u8 = @splat(0),
    id_len: u8,
    grants: u32,
    fuel: u32,
    token: ?u64 = null,
    head_len: u32 = 0,
    head: []u8,
    buffer: []u8,
    lost: bool = false,
    mutex: Io.Mutex = .init,

    pub const Create = struct {
        store: Store,
        id: []const u8 = "default",
        /// Use 1 for cat, 3 for pipe, 4 for python and 8 for sh. Combine masks with OR.
        grants: u4 = 0,
        fuel: u32 = 100_000,
    };
    pub const Restore = struct {
        store: Store,
        id: []const u8 = "default",
        grants: u4 = 0,
        fuel: u32 = 100_000,
        takeover: bool = false,
    };
    pub const Spawn = struct { id: []const u8, name: []const u8, stdin: []const u8 = "" };
    pub const SpawnScript = struct { id: []const u8, name: []const u8, source: []const u8 };
    pub const Scope = struct { grants: u4, fuel: u32 };
    pub const Fork = struct { id: []const u8, grants: u4, fuel: u32 };
    pub const Inspect = struct { id: []const u8, buffer: []u8 };
    pub const Job = struct {
        status: enum { running, exited, limited, cancelled, failed },
        fuel: u32,
        stdout: []const u8,
    };

    fn allocate(gpa: Allocator, io: Io, options: Create) Error!Owner {
        if (!validId(options.id) or options.fuel == 0 or options.fuel > max_fuel)
            return error.Invalid;
        const head = try gpa.alloc(u8, max_head);
        errdefer gpa.free(head);
        const buffer = try gpa.alloc(u8, capacity);
        errdefer gpa.free(buffer);
        var owner: Owner = .{
            .gpa = gpa,
            .io = io,
            .store = options.store,
            .id_len = @intCast(options.id.len),
            .grants = options.grants,
            .fuel = options.fuel,
            .head = head,
            .buffer = buffer,
        };
        @memcpy(owner.id[0..options.id.len], options.id);
        return owner;
    }

    pub fn open(gpa: Allocator, io: Io, options: Create, takeover: ?bool) Error!Owner {
        var owner = try allocate(gpa, io, options);
        errdefer owner.deinit();
        if (takeover) |force| {
            const store = options.store;
            const loaded = try store.load(store.context, options.id, owner.head) orelse
                return error.NotFound;
            if (loaded.len == 0 or loaded.len > max_head) return error.Storage;
            owner.head_len = loaded.len;
            owner.token = loaded.token;
            try owner.publish(if (force) 7 else 5, null);
        } else try owner.publish(0, null);
        assert(owner.token != null);
        assert(!owner.lost);
        return owner;
    }

    /// Free local state only. Without suspend a replacement needs takeover authority.
    pub fn deinit(self: *Owner) void {
        self.gpa.free(self.head);
        self.gpa.free(self.buffer);
        self.* = undefined;
    }

    fn enter(self: *Owner) Error!void {
        if (!self.mutex.tryLock()) return error.Busy;
        errdefer self.mutex.unlock(self.io);
        if (self.lost) return error.OwnershipLost;
        assert(self.token != null);
        assert(self.head_len > 0);
    }

    /// The returned bytes borrow the bridge buffer until the next call.
    fn run(
        self: *Owner,
        op: u32,
        id: []const u8,
        input: []const u8,
        limits: ?Scope,
    ) Error![]const u8 {
        assert(self.head_len <= max_head);
        assert(self.buffer.len == capacity);
        assert((limits != null) == (op == 10 or op == 11));
        if (input.len > max_input or self.head_len + input.len > max_head) return error.Invalid;
        const buf = self.buffer;
        @memcpy(buf[0..64], &self.id);
        @memset(buf[64..128], 0);
        @memcpy(buf[64..][0..id.len], id);
        @memcpy(buf[128..][0..self.head_len], self.head[0..self.head_len]);
        @memcpy(buf[128 + self.head_len ..][0..input.len], input);
        const rc = bridge.recovery_run(
            buf.ptr,
            op,
            self.head_len,
            @intCast(input.len),
            if (limits) |s| s.fuel else self.fuel,
            if (limits) |s| s.grants else self.grants,
        );
        switch (rc) {
            0 => {},
            1 => return error.Invalid,
            2 => return error.NotFound,
            3 => return error.Busy,
            4 => return error.OwnershipLost,
            5 => return error.NotCheckpointable,
            6 => return error.PermissionDenied,
            8 => return error.Limited,
            else => return error.Storage,
        }
        const len = std.mem.readInt(u32, buf[0..4], .little);
        if (len == 0 or len > max_head) return error.Storage;
        return buf[4..][0..len];
    }

    fn publish(self: *Owner, op: u32, spawn_options: ?Spawn) Error!void {
        assert(!self.lost);
        assert(op != 6);
        const next = if (spawn_options) |s|
            try self.run(op, s.id, s.stdin, null)
        else
            try self.run(op, "", "", null);
        try self.install(next, op == 4);
    }

    fn install(self: *Owner, next: []const u8, release: bool) Error!void {
        assert(next.len > 0);
        assert(next.len <= self.head.len);
        // A failed callback may have installed the new head before it lost the reply.
        self.lost = true;
        const result = try self.store.compare_exchange(self.store.context, .{
            .id = self.id[0..self.id_len],
            .expected = self.token,
            .head = next,
        });
        switch (result) {
            .stored => |token| {
                if (token == self.token) return error.Storage;
                self.token = token;
                self.head_len = @intCast(next.len);
                @memcpy(self.head[0..next.len], next);
                self.lost = release;
            },
            else => return error.OwnershipLost,
        }
    }

    /// Permanently narrow this machine's grants and total fuel, including fuel already spent.
    pub fn scope(self: *Owner, options: Scope) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        const next = try self.run(10, "", "", options);
        try self.install(next, false);
        self.grants &= options.grants;
        self.fuel = @min(self.fuel, options.fuel);
        assert(self.fuel > 0);
        assert(!self.lost);
    }

    /// Copy the current checkpoint into a fresh machine in this store. Deinit both owners.
    pub fn fork(self: *Owner, options: Fork) Error!Owner {
        try self.enter();
        defer self.mutex.unlock(self.io);
        var child = try allocate(self.gpa, self.io, .{
            .store = self.store,
            .id = options.id,
            .grants = options.grants,
            .fuel = options.fuel,
        });
        errdefer child.deinit();
        // Only the child exchanges a head. The load fences the source snapshot.
        try self.fence();
        const next = try self.run(11, options.id, "", .{
            .grants = options.grants,
            .fuel = options.fuel,
        });
        assert(child.token == null);
        try child.install(next, false);
        child.grants &= self.grants;
        child.fuel = @min(self.fuel, child.fuel);
        assert(child.token != null);
        assert(!self.lost);
        return child;
    }

    pub fn spawn(self: *Owner, options: Spawn) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id)) return error.Invalid;
        if (std.mem.eql(u8, options.name, "cat")) return self.publish(1, options);
        if (std.mem.eql(u8, options.name, "pipe")) return self.publish(9, options);
        return error.NotCheckpointable;
    }

    /// Start portable python or sh source of at most 4096 bytes without stdin or host access.
    /// The bridge rejects unsupported source with error.NotCheckpointable.
    pub fn spawnScript(self: *Owner, options: SpawnScript) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id)) return error.Invalid;
        const op: u32 = if (std.mem.eql(u8, options.name, "python"))
            12
        else if (std.mem.eql(u8, options.name, "sh"))
            13
        else
            return error.NotCheckpointable;
        const next = try self.run(op, options.id, options.source, null);
        try self.install(next, false);
    }

    fn advance(self: *Owner) Error!void {
        try self.publish(2, null);
        errdefer self.lost = true;
        try self.publish(3, null);
    }

    pub fn step(self: *Owner) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        try self.advance();
    }

    pub fn @"suspend"(self: *Owner) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        try self.publish(4, null);
    }

    pub fn cancel(self: *Owner) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        try self.publish(8, null);
    }

    /// Verify ownership before inspecting the local checkpoint. Output borrows the caller's buffer.
    pub fn getJob(self: *Owner, options: Inspect) Error!Job {
        try self.enter();
        defer self.mutex.unlock(self.io);
        return self.inspect(options);
    }

    /// Drive until terminal. Output borrows the caller's buffer.
    pub fn wait(self: *Owner, options: Inspect) Error!Job {
        try self.enter();
        defer self.mutex.unlock(self.io);
        var job = try self.inspect(options);
        for (0..self.fuel) |_| {
            if (job.status != .running) return job;
            try self.advance();
            job = try self.inspect(options);
        }
        if (job.status == .running) return error.Limited;
        return job;
    }

    fn fence(self: *Owner) Error!void {
        assert(self.token != null);
        assert(self.head_len <= self.buffer.len);
        const row = try self.store.load(self.store.context, self.id[0..self.id_len], self.buffer);
        if (row == null or row.?.token != self.token) {
            self.lost = true;
            return error.OwnershipLost;
        }
        if (row.?.len != self.head_len or
            !std.mem.eql(u8, self.buffer[0..self.head_len], self.head[0..self.head_len]))
        {
            self.lost = true;
            return error.Storage;
        }
    }

    fn inspect(self: *Owner, options: Inspect) Error!Job {
        if (!validId(options.id)) return error.Invalid;
        try self.fence();
        const bytes = try self.run(6, options.id, "", null);
        if (bytes.len < 5 or bytes[0] > 4) return error.Storage;
        const output = bytes[5..];
        if (output.len > options.buffer.len) return error.Limited;
        @memcpy(options.buffer[0..output.len], output);
        return .{
            .status = @fromBackingInt(@as(u3, @intCast(bytes[0]))),
            .fuel = std.mem.readInt(u32, bytes[1..5], .little),
            .stdout = options.buffer[0..output.len],
        };
    }
};
