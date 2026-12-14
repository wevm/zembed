//! Drive the recovery bridge against a host store. Only a fresh exchange grants work.
//! The bridge owns the checkpoint format and the transitions in Recovery.tla, R1 to R6.
const std = @import("std");
const bridge = @import("recovery");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const capacity = bridge.capacity;
const max_input = 4096;
const max_file_bytes = 12 << 10;
const max_snapshot = bridge.max_snapshot;
const max_batch_snapshot = bridge.max_batch_snapshot;
const max_calls = 8;
const max_arguments = 256;
const max_reply = 512;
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
        /// Use 1 for cat, 3 for pipe, 4 for python, 8 for sh and 16 for cell checkpoints.
        /// Python file jobs need 20. A checkpoint grant never authorizes host access.
        grants: u5 = 0,
        fuel: u32 = 100_000,
    };
    pub const Restore = struct {
        store: Store,
        id: []const u8 = "default",
        grants: u5 = 0,
        fuel: u32 = 100_000,
        takeover: bool = false,
    };
    pub const Spawn = struct { id: []const u8, name: []const u8, stdin: []const u8 = "" };
    pub const SpawnScript = struct { id: []const u8, name: []const u8, source: []const u8 };
    pub const SpawnPythonFiles = struct {
        id: []const u8,
        /// Authenticate the tenant, workspace, job, invocation, source and revision.
        binding: [32]u8,
        read: bool,
        write: bool,
        source: []const u8,
    };
    pub const PythonFileKind = enum(u8) { read, write, append };
    pub const PythonFile = struct {
        binding: [32]u8,
        call: u32,
        kind: PythonFileKind,
        path: []const u8,
        data: []const u8,
        phase: enum { intent, accepted },
    };
    pub const PythonFileRequest = struct {
        id: []const u8,
        binding: [32]u8,
        call: u32,
        kind: PythonFileKind,
        path: []const u8,
        data: []const u8,
    };
    pub const RecordPythonFile = struct {
        id: []const u8,
        binding: [32]u8,
        call: u32,
        status: enum(u8) { ok, missing, denied, uncertain },
        data: []const u8,
    };
    pub const Scope = struct { grants: u5, fuel: u32 };
    pub const Fork = struct { id: []const u8, grants: u5, fuel: u32 };
    pub const Inspect = struct { id: []const u8, buffer: []u8 };
    pub const Request = struct {
        id: []const u8,
        call: u32,
        tool: []const u8,
        snapshot: []const u8,
        arguments: []const u8,
    };
    pub const Record = struct { id: []const u8, call: u32, reply: []const u8 };
    pub const BatchCall = struct { call: u32, tool: []const u8, arguments: []const u8 };
    pub const BatchRequest = struct {
        id: []const u8,
        snapshot: []const u8,
        calls: []const BatchCall,
    };
    pub const Advance = struct { id: []const u8, call: u32, snapshot: []const u8 };
    pub const Reply = struct { call: u32, reply: []const u8 };
    pub const Batch = struct {
        phase: enum { intent, uncertain, recorded },
        fuel: u32,
        cursor: u32,
        snapshot: []const u8,
        calls: []const BatchCall,
        replies: []const Reply,
    };
    pub const Cell = struct {
        phase: enum { intent, uncertain, recorded },
        fuel: u32,
        call: u32,
        tool: []const u8,
        snapshot: []const u8,
        arguments: []const u8,
        reply: []const u8,
    };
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
        assert(op != 14);
        assert(self.head_len <= max_head);
        if (input.len > max_input or self.head_len + input.len > max_head) return error.Invalid;
        @memcpy(self.buffer[128 + self.head_len ..][0..input.len], input);
        return self.invoke(op, id, @intCast(input.len), limits);
    }

    // The payload follows the head. Large snapshots go straight into this buffer.
    fn invoke(self: *Owner, op: u32, id: []const u8, len_in: u32, limits: ?Scope) Error![]const u8 {
        assert(self.head_len + len_in <= max_head);
        assert(self.buffer.len == capacity);
        assert((limits != null) == (op == 10 or op == 11));
        const buf = self.buffer;
        @memcpy(buf[0..64], &self.id);
        @memset(buf[64..128], 0);
        @memcpy(buf[64..][0..id.len], id);
        @memcpy(buf[128..][0..self.head_len], self.head[0..self.head_len]);
        const rc = bridge.recovery_run(
            buf.ptr,
            op,
            self.head_len,
            len_in,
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
        if ((len == 0 and op != 24) or len > max_head) return error.Storage;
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

    /// Start a portable Python job with a nonzero host binding and up to 4096 UTF-8 bytes.
    /// Step and wait return error.Busy while a file request needs host action.
    pub fn spawnPythonFiles(self: *Owner, options: SpawnPythonFiles) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.source.len == 0 or options.source.len > max_input or
            std.mem.allEqual(u8, &options.binding, 0) or
            !std.unicode.utf8ValidateSlice(options.source)) return error.Invalid;
        const input = self.buffer[128 + self.head_len ..];
        const len = 33 + options.source.len;
        if (len > input.len) return error.Invalid;
        @memcpy(input[0..32], &options.binding);
        input[32] = @as(u8, @intFromBool(options.write)) * 2 + @intFromBool(options.read);
        @memcpy(input[33..len], options.source);
        const next = try self.invoke(23, options.id, @intCast(len), null);
        try self.install(next, false);
    }

    /// Return null without a pending file request. Path and data borrow the caller's buffer.
    /// Allow 12 KiB for both. Neither phase permits dispatch on inspection alone.
    pub fn getPythonFile(self: *Owner, options: Inspect) Error!?PythonFile {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id)) return error.Invalid;
        try self.fence();
        const bytes = try self.run(24, options.id, "", null);
        if (bytes.len == 0) return null;
        if (bytes.len < 42 or bytes[0] > 1 or bytes[37] > 2) return error.Storage;
        const call = std.mem.readInt(u32, bytes[33..37], .little);
        const size = std.mem.readInt(u32, bytes[38..42], .little);
        const body = bytes[42..];
        if (call == 0 or size == 0 or size > max_input or size > body.len or
            body.len > max_file_bytes or !std.unicode.utf8ValidateSlice(body[0..size]))
            return error.Storage;
        if (body.len > options.buffer.len) return error.Limited;
        @memcpy(options.buffer[0..body.len], body);
        return .{
            .binding = bytes[1..33].*,
            .call = call,
            .kind = @fromBackingInt(bytes[37]),
            .path = options.buffer[0..size],
            .data = options.buffer[size..body.len],
            .phase = if (bytes[0] == 0) .intent else .accepted,
        };
    }

    /// Approve the binding and exact request independently before this call.
    /// Only fresh success permits one dispatch. Never retry an accepted request.
    pub fn acceptPythonFile(self: *Owner, options: PythonFileRequest) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.call == 0 or options.path.len == 0 or
            options.path.len > max_input or options.data.len > max_file_bytes - options.path.len or
            !std.unicode.utf8ValidateSlice(options.path)) return error.Invalid;
        try self.fence();
        const input = self.buffer[128 + self.head_len ..];
        const end = 41 + options.path.len;
        const len = end + options.data.len;
        if (len > input.len) return error.Invalid;
        @memcpy(input[0..32], &options.binding);
        std.mem.writeInt(u32, input[32..36], options.call, .little);
        input[36] = @backingInt(options.kind);
        std.mem.writeInt(u32, input[37..41], @intCast(options.path.len), .little);
        @memcpy(input[41..end], options.path);
        @memcpy(input[end..len], options.data);
        const next = try self.invoke(25, options.id, @intCast(len), null);
        try self.install(next, false);
    }

    /// Record an accepted result. Only successful reads carry up to 4096 UTF-8 bytes.
    pub fn recordPythonFile(self: *Owner, options: RecordPythonFile) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.call == 0 or options.data.len > max_input)
            return error.Invalid;
        const input = self.buffer[128 + self.head_len ..];
        const len = 37 + options.data.len;
        if (len > input.len) return error.Invalid;
        @memcpy(input[0..32], &options.binding);
        std.mem.writeInt(u32, input[32..36], options.call, .little);
        input[36] = @backingInt(options.status);
        @memcpy(input[37..len], options.data);
        const next = try self.invoke(26, options.id, @intCast(len), null);
        try self.install(next, false);
    }

    fn writeRequest(prefix: *[68]u8, call: u32, tool: []const u8) void {
        assert(call != 0);
        assert(validId(tool));
        std.mem.writeInt(u32, prefix[0..4], call, .little);
        @memset(prefix[4..], 0);
        @memcpy(prefix[4..][0..tool.len], tool);
    }

    fn validateRequest(options: Request) Error!void {
        if (!validId(options.id) or !validId(options.tool) or options.call == 0 or
            options.snapshot.len == 0 or options.snapshot.len > max_snapshot or
            options.arguments.len == 0 or options.arguments.len > max_arguments)
            return error.Invalid;
    }

    /// Journal one pending call from a trusted manual cell without dispatching it.
    pub fn checkpointCell(self: *Owner, options: Request) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        try validateRequest(options);
        const input = self.buffer[128 + self.head_len ..];
        const end = 72 + options.snapshot.len;
        const len = end + options.arguments.len;
        if (len > input.len) return error.Invalid;
        writeRequest(input[0..68], options.call, options.tool);
        std.mem.writeInt(u32, input[68..72], @intCast(options.snapshot.len), .little);
        @memcpy(input[72..end], options.snapshot);
        @memcpy(input[end..len], options.arguments);
        const next = try self.invoke(14, options.id, @intCast(len), null);
        try self.install(next, false);
    }

    /// Compare the host's authorized request byte for byte. Only a fresh exchange permits
    /// one dispatch. A lost reply leaves the call uncertain, never eligible for retry.
    pub fn acceptEffect(self: *Owner, options: Request) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        try validateRequest(options);
        const cell = self.inspectCell(options.id, null) catch |err| switch (err) {
            error.NotFound => return error.PermissionDenied,
            else => return err,
        };
        if (cell.call != options.call or !std.mem.eql(u8, cell.tool, options.tool) or
            !std.mem.eql(u8, cell.snapshot, options.snapshot) or
            !std.mem.eql(u8, cell.arguments, options.arguments)) return error.PermissionDenied;
        var input: [68]u8 = undefined;
        writeRequest(&input, options.call, options.tool);
        const next = try self.run(15, options.id, &input, null);
        try self.install(next, false);
    }

    /// Commit the opaque result of the accepted call before resolving its promise.
    pub fn recordEffect(self: *Owner, options: Record) Error!void {
        return self.record(16, options);
    }

    /// Save two to eight pending calls in request order without granting any dispatch.
    pub fn checkpointBatch(self: *Owner, options: BatchRequest) Error!void {
        return self.submitBatch(18, options);
    }

    /// Authorize the exact snapshot and ordered calls once, after host approval of every call.
    pub fn acceptBatch(self: *Owner, options: BatchRequest) Error!void {
        return self.submitBatch(19, options);
    }

    fn submitBatch(self: *Owner, op: u32, options: BatchRequest) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.calls.len < 2 or options.calls.len > max_calls or
            options.snapshot.len == 0 or options.snapshot.len > max_batch_snapshot)
            return error.Invalid;
        var len: u32 = 16 + @as(u32, @intCast(options.snapshot.len));
        for (options.calls, 0..) |call, i| {
            if (call.call == 0 or !validId(call.tool) or call.arguments.len == 0 or
                call.arguments.len > max_arguments) return error.Invalid;
            for (options.calls[0..i]) |prior| if (prior.call == call.call) return error.Invalid;
            len += @intCast(72 + call.arguments.len);
        }
        if (op == 19) try self.fence();
        const input = self.buffer[128 + self.head_len ..];
        if (len > input.len) return error.Invalid;
        std.mem.writeInt(u32, input[0..4], @intCast(options.calls.len), .little);
        @memset(input[4..12], 0);
        std.mem.writeInt(u32, input[12..16], @intCast(options.snapshot.len), .little);
        var tail = input[16..len];
        for (options.calls) |call| {
            writeRequest(tail[0..68], call.call, call.tool);
            std.mem.writeInt(u32, tail[68..72], @intCast(call.arguments.len), .little);
            @memcpy(tail[72..][0..call.arguments.len], call.arguments);
            tail = tail[72 + call.arguments.len ..];
        }
        assert(tail.len == options.snapshot.len);
        assert(op == 18 or op == 19);
        @memcpy(tail, options.snapshot);
        const next = try self.invoke(op, options.id, len, null);
        try self.install(next, false);
    }

    /// Append one opaque reply in receipt order. Never repeat a call after takeover.
    pub fn recordReply(self: *Owner, options: Record) Error!void {
        return self.record(20, options);
    }

    fn record(self: *Owner, op: u32, options: Record) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.call == 0 or
            options.reply.len == 0 or options.reply.len > max_reply) return error.Invalid;
        var input: [4 + max_reply]u8 = undefined;
        std.mem.writeInt(u32, input[0..4], options.call, .little);
        @memcpy(input[4..][0..options.reply.len], options.reply);
        const next = try self.run(op, options.id, input[0 .. 4 + options.reply.len], null);
        try self.install(next, false);
    }

    /// Commit the snapshot after resolving the reply at the current cursor.
    pub fn advanceBatch(self: *Owner, options: Advance) Error!void {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id) or options.call == 0 or options.snapshot.len == 0 or
            options.snapshot.len > max_batch_snapshot) return error.Invalid;
        const input = self.buffer[128 + self.head_len ..];
        const len = 4 + options.snapshot.len;
        if (len > input.len) return error.Invalid;
        std.mem.writeInt(u32, input[0..4], options.call, .little);
        @memcpy(input[4..len], options.snapshot);
        const next = try self.invoke(21, options.id, @intCast(len), null);
        try self.install(next, false);
    }

    /// All slices borrow the caller's buffer, including the call and reply arrays.
    /// Allow 28 KiB for a full batch. Deliver only recorded replies from the cursor onward.
    pub fn getBatch(self: *Owner, options: Inspect) Error!Batch {
        try self.enter();
        defer self.mutex.unlock(self.io);
        if (!validId(options.id)) return error.Invalid;
        try self.fence();
        const bytes = try self.run(22, options.id, "", null);
        if (bytes.len < 21 or bytes[0] > 2) return error.Storage;
        const count = std.mem.readInt(u32, bytes[5..9], .little);
        const cursor = std.mem.readInt(u32, bytes[9..13], .little);
        const received = std.mem.readInt(u32, bytes[13..17], .little);
        const size = std.mem.readInt(u32, bytes[17..21], .little);
        if (count < 2 or count > max_calls or received > count or cursor > received or
            size == 0 or size > max_batch_snapshot) return error.Storage;
        if ((bytes[0] == 2) != (received == count)) return error.Storage;
        if (bytes[0] != 2 and cursor != 0) return error.Storage;
        if (bytes[0] == 0 and received != 0) return error.Storage;

        var storage = std.heap.FixedBufferAllocator.init(options.buffer);
        const gpa = storage.allocator();
        const calls = gpa.alloc(BatchCall, count) catch return error.Limited;
        const replies = gpa.alloc(Reply, received) catch return error.Limited;
        var tail = gpa.dupe(u8, bytes[21..]) catch return error.Limited;
        for (calls) |*call| {
            if (tail.len < 72) return error.Storage;
            const number = std.mem.readInt(u32, tail[0..4], .little);
            const tool = std.mem.sliceTo(tail[4..68], 0);
            const len = std.mem.readInt(u32, tail[68..72], .little);
            if (number == 0 or !validId(tool) or len == 0 or len > max_arguments or
                len > tail.len - 72) return error.Storage;
            call.* = .{ .call = number, .tool = tool, .arguments = tail[72..][0..len] };
            tail = tail[72 + len ..];
        }
        if (tail.len < size) return error.Storage;
        const snapshot = tail[0..size];
        tail = tail[size..];
        for (replies) |*reply| {
            if (tail.len < 8) return error.Storage;
            const number = std.mem.readInt(u32, tail[0..4], .little);
            const len = std.mem.readInt(u32, tail[4..8], .little);
            if (number == 0 or len == 0 or len > max_reply or len > tail.len - 8)
                return error.Storage;
            reply.* = .{ .call = number, .reply = tail[8..][0..len] };
            tail = tail[8 + len ..];
        }
        if (tail.len != 0) return error.Storage;
        return .{
            .phase = @fromBackingInt(@as(u2, @intCast(bytes[0]))),
            .fuel = std.mem.readInt(u32, bytes[1..5], .little),
            .cursor = cursor,
            .calls = calls,
            .snapshot = snapshot,
            .replies = replies,
        };
    }

    /// Verify ownership and copy the tool, snapshot, arguments and reply into the caller's buffer.
    pub fn getCell(self: *Owner, options: Inspect) Error!Cell {
        try self.enter();
        defer self.mutex.unlock(self.io);
        return self.inspectCell(options.id, options.buffer);
    }

    // Without a destination the slices borrow the bridge buffer until the next operation.
    fn inspectCell(self: *Owner, id: []const u8, destination: ?[]u8) Error!Cell {
        if (!validId(id)) return error.Invalid;
        try self.fence();
        const bytes = try self.run(17, id, "", null);
        if (bytes.len < 81 or bytes[0] > 2) return error.Storage;
        const call = std.mem.readInt(u32, bytes[5..9], .little);
        const tool = std.mem.sliceTo(bytes[9..73], 0);
        const snapshot = std.mem.readInt(u32, bytes[73..77], .little);
        const arguments = std.mem.readInt(u32, bytes[77..81], .little);
        if (call == 0 or !validId(tool) or snapshot == 0 or snapshot > max_snapshot or
            arguments == 0 or arguments > max_arguments) return error.Storage;
        const data = bytes[81..];
        const end = snapshot + arguments;
        if (data.len < end or data.len > end + max_reply) return error.Storage;
        if ((bytes[0] == 2) != (data.len > end)) return error.Storage;
        if (destination) |out| {
            if (out.len < tool.len + data.len) return error.Limited;
            @memcpy(out[0..tool.len], tool);
            @memcpy(out[tool.len..][0..data.len], data);
        }
        const body = if (destination) |out| out[tool.len..][0..data.len] else data;
        return .{
            .phase = @fromBackingInt(@as(u2, @intCast(bytes[0]))),
            .fuel = std.mem.readInt(u32, bytes[1..5], .little),
            .call = call,
            .tool = if (destination) |out| out[0..tool.len] else tool,
            .snapshot = body[0..snapshot],
            .arguments = body[snapshot..end],
            .reply = body[end..],
        };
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
