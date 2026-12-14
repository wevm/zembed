//! SH-009. Only a validated wait from the trusted store permits a worker claim.
const std = @import("std");
const mount = @import("mount.zig");
const bridge = @import("checkpoint");
const shell = @import("shell");
const Store = @import("recovery.zig").Store;
const Bytes = []const u8;
pub const Error = Store.Error || mount.Error || shell.Error;

pub const Options = struct { job: Bytes, source: Bytes, store: Store };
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
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var input = try request(policy, options, arena);
    // Only live checkpoint spans need physical pages. Avoid filling two 4 MiB buffers.
    const size = 2 * bridge.capacity;
    const scratch = gpa.rawAlloc(size, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    defer gpa.rawFree(scratch[0..size], .@"1", @returnAddress());
    const old = scratch[0..bridge.capacity];
    const store = options.store;
    const row = try store.load(store.context, options.job, old);
    if (row) |r| if (r.len == 0 or r.len > old.len) return error.Invalid;
    const head = old[0..if (row) |r| r.len else 0];
    const buffer = scratch[bridge.capacity..size];
    var step = bridge.advance(arena, input, head, buffer) catch |err| return failure(err);
    if (step.effect) |effect| {
        var claim: mount.Claim = .{ .options = policy.live.?, .io = shared.io, .closed = &shared.closed, .epoch = 0 };
        const out = try arena.alloc(u8, @min(input.maxBytes, 65536));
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
        step = bridge.advance(arena, input, head, buffer) catch |err| return failure(err);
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
