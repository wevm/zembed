//! SH-009. Only a validated wait from the trusted store permits a worker claim.
const std = @import("std");
const builtin = @import("builtin");
const mount = @import("mount.zig");
const bridge = @import("checkpoint");
const shell = @import("shell");
const Store = @import("recovery.zig").Store;
const Bytes = []const u8;
pub const Error = Store.Error || mount.Error || shell.Error;

pub const Options = struct { job: Bytes, source: Bytes, store: Store };

/// The owner retains one idle workspace. Each call still loads the authoritative head.
pub const Scratch = struct {
    exchange: [bridge.capacity]u8,
    // Each slice frees its arena before the next. Only names and one hex digest survive.
    work: [(8 << 20) + 256 * @sizeOf(Bytes) + 64]u8 align(8),
    old: [65536]u8,
    reply: [65536]u8,

    fn acquire(shared: anytype) Error!*Scratch {
        if (shared.shell_scratch.swap(null, .acquire)) |scratch| return scratch;
        // Reserve untouched pages without a ReleaseSafe fill. Nested calls own distinct pages.
        const ptr = shared.allocator.rawAlloc(@sizeOf(Scratch), .of(Scratch), @returnAddress());
        return @ptrCast(@alignCast(ptr orelse return error.OutOfMemory));
    }

    fn release(self: *Scratch, shared: anytype) void {
        if (shared.shell_scratch.cmpxchgStrong(null, self, .release, .monotonic) != null)
            shared.allocator.destroy(self);
    }

    // DONTNEED zeroes private anonymous pages only. Never discard a host's mapped file.
    // Zig 0.17.1 SafeAllocator forwards large allocations to its backing allocator.
    fn anonymous(gpa: std.mem.Allocator) bool {
        var safe: std.heap.SafeAllocator = undefined;
        if (gpa.vtable == safe.allocator().vtable) {
            const owner: *std.heap.SafeAllocator = @ptrCast(@alignCast(gpa.ptr));
            return @sizeOf(Scratch) > owner.large_alloc_threshold and
                owner.backing.vtable == &std.heap.PageAllocator.vtable;
        }
        if (gpa.vtable == &std.heap.PageAllocator.vtable) return true;
        return !builtin.single_threaded and gpa.vtable == &std.heap.SmpAllocator.vtable;
    }

    fn clear(self: *Scratch, gpa: std.mem.Allocator) void {
        const bytes = &self.exchange;
        if (builtin.os.tag == .linux and anonymous(gpa)) {
            const page = std.heap.pageSize();
            const start = std.mem.alignForward(usize, @intFromPtr(bytes) + 1, page);
            const end = std.mem.alignBackward(usize, @intFromPtr(bytes) + bytes.len, page);
            // Keep the first hot page resident. The callback can dirty any byte in the tail.
            if (end > start and std.os.linux.madvise(@ptrFromInt(start), end - start, std.os.linux.MADV.DONTNEED) == 0) {
                @memset(bytes[0 .. start - @intFromPtr(bytes)], 0);
                @memset(bytes[end - @intFromPtr(bytes) ..], 0);
                return;
            }
        }
        @memset(bytes, 0);
    }
};

pub const Output = struct {
    stdout: Bytes,
    stderr: Bytes,
    exit_code: u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Output) void {
        self.allocator.free(self.stdout);
        self.allocator.free(self.stderr);
        self.* = undefined;
    }
};

fn before(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

fn request(policy: anytype, options: Options, arena: std.mem.Allocator) Error!bridge.Input {
    const live = policy.live orelse return error.Denied;
    const names = policy.programs orelse return error.Denied;
    if (!live.grants.read) return error.Denied;
    if (names.len > 256) return error.Limit;
    var programs = try std.ArrayList(Bytes).initCapacity(arena, names.len);
    for (names) |name| {
        if (shell.registered(name) or std.mem.eql(u8, name, "fs") or std.mem.eql(u8, name, "sh"))
            programs.appendAssumeCapacity(name);
    }
    std.mem.sort(Bytes, programs.items, {}, before);
    return .{
        .job = options.job,
        .source = options.source,
        .programs = programs.items,
        .cwd = policy.access.cwd,
        .read = policy.access.read,
        .write = policy.access.write,
        .fuel = policy.limits.fuel,
        .memory = policy.limits.memory_bytes,
        .pipeBytes = policy.limits.pipe_bytes,
        .tenant = live.binding.tenant,
        .provider = live.binding.provider,
        .workspace = live.binding.workspace,
        .incarnation = live.binding.incarnation,
        .rights = if (live.grants.write) 3 else 1,
        .maxBytes = live.grants.max_bytes,
    };
}

pub fn advance(policy: anytype, options: Options) Error!?Output {
    const shared = policy.shared;
    if (shared.closed.isSet()) return error.Closed;
    const gpa = shared.allocator;
    const scratch = try Scratch.acquire(shared);
    defer scratch.release(shared);
    var memory = std.heap.FixedBufferAllocator.init(&scratch.work);
    const arena = memory.allocator();
    var input = try request(policy, options, arena);
    // No callback sees another call's output, even if a load writes an unreported tail.
    scratch.clear(gpa);
    const buffer = &scratch.exchange;
    const store = options.store;
    const row = try store.load(store.context, options.job, buffer);
    if (row) |r| if (r.len == 0 or r.len > buffer.len) return error.Invalid;
    const len = if (row) |r| r.len else 0;
    const head = if (len <= scratch.old.len) scratch.old[0..len] else try gpa.alloc(u8, len);
    defer if (len > scratch.old.len) gpa.free(head);
    @memcpy(head, buffer[0..len]);
    var step = bridge.advance(arena, input, head, buffer) catch |err| return failure(err);
    if (step.effect) |effect| {
        var claim: mount.Claim = .{ .options = policy.live.?, .io = shared.io, .closed = &shared.closed, .epoch = 0 };
        const out = scratch.reply[0..@min(input.maxBytes, scratch.reply.len)];
        @memset(out, 0);
        const session = try claim.open();
        if (session.execute(.{
            .id = effect.id,
            .path = effect.path,
            .bytes = effect.bytes,
            .op = @fromBackingInt(@backingInt(effect.op)),
            .expected_revision = effect.expectedRevision,
        }, out)) |reply| {
            input.reply = reply.bytes;
            input.revision = reply.revision;
        } else |err| {
            if (!effect.lookup or err != error.NotFound) return err;
            input.missing = true;
        }
        step = bridge.complete(arena, effect, input, head, buffer) catch |err| return failure(err);
    }
    if (shared.closed.isSet()) return error.Closed;
    if (step.head.len != 0) {
        const expected = if (row) |r| r.token else null;
        switch (try store.compare_exchange(store.context, .{
            .id = options.job,
            .expected = expected,
            .head = step.head,
        })) {
            .stored => |token| if (token == expected) return error.Storage,
            .conflict, .replayed => return error.Conflict,
            .uncertain => return error.Uncertain,
        }
    }
    const result = step.result orelse return null;
    const stdout = try gpa.dupe(u8, result.stdout);
    errdefer gpa.free(stdout);
    return .{ .stdout = stdout, .stderr = try gpa.dupe(u8, result.stderr), .exit_code = result.exitCode, .allocator = gpa };
}

fn failure(err: (shell.Error || error{ InvalidHead, Uncertain })) Error {
    return switch (err) {
        error.InvalidHead => error.Invalid,
        else => |e| e,
    };
}
