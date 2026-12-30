//! A live mount: one outside worker owns the files below a mount point, their revisions and
//! the effect journal. A claim fences every older owner with a new epoch. Each effect carries a
//! caller-stable ID, so a retry after a lost reply returns the saved reply instead of running
//! twice. The library checks the grants, the requests, the binding and each reply. The worker
//! checks its own authority and the epoch within its transaction, as `decide` describes.
const std = @import("std");
const core = @import("core.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The largest request body and reply of one effect.
pub const max_bytes = c.ZEMBED_MAX_LIVE_BYTES;
/// What an effect does to one file. All three reply with the file's bytes after the effect.
pub const Op = enum(u32) { read, append, replace };
/// A worker's journal entry for an effect's ID.
pub const Record = enum(u32) {
    vacant = c.ZEMBED_LIVE_RECORD_VACANT,
    intent = c.ZEMBED_LIVE_RECORD_INTENT,
    saved = c.ZEMBED_LIVE_RECORD_SAVED,
};
/// What a worker does with one request.
pub const Action = enum(i32) {
    reject_binding = c.ZEMBED_LIVE_ACTION_REJECT_BINDING,
    fenced = c.ZEMBED_LIVE_ACTION_FENCED,
    conflict = c.ZEMBED_LIVE_ACTION_CONFLICT,
    uncertain = c.ZEMBED_LIVE_ACTION_UNCERTAIN,
    replay = c.ZEMBED_LIVE_ACTION_REPLAY,
    retry = c.ZEMBED_LIVE_ACTION_RETRY,
    commit = c.ZEMBED_LIVE_ACTION_COMMIT,
};

/// One observation of a worker's journal and file.
pub const Observation = struct {
    /// Whether the transaction's binding matches.
    binding: bool,
    /// Whether the request's epoch is the current one.
    epoch: bool,
    /// Whether the request matches the journal entry in full.
    exact: bool,
    /// The journal entry under the request's ID.
    record: Record,
    /// Whether the expected or observed revision is current.
    revision: bool,
    /// Whether the request appends.
    append: bool,
};

/// The decision a worker applies within its transaction, never from cached observations.
pub fn decide(observation: Observation) Action {
    const o = observation;
    const flags = @as(u32, @intFromBool(o.binding)) | @as(u32, @intFromBool(o.epoch)) << 1 |
        @as(u32, @intFromBool(o.exact)) << 2 | @as(u32, @intFromBool(o.revision)) << 3 |
        @as(u32, @intFromBool(o.append)) << 4;
    const action = c.zembed_live_decide(flags, @backingInt(o.record));
    assert(action >= 0);
    return @fromBackingInt(action);
}

pub const Error = error{
    Closed,
    Denied,
    Invalid,
    Limit,
    Unsupported,
    Conflict,
    Fenced,
    Uncertain,
    NotFound,
    Unavailable,
    OutOfMemory,
    /// The worker answers later. The same call retried after the answer lands continues.
    Pending,
};

/// A workspace's authenticated identity. A new revision alone never changes it.
pub const Binding = struct {
    tenant: []const u8,
    provider: []const u8,
    workspace: []const u8,
    incarnation: []const u8,

    pub fn matches(self: Binding, other: Binding) bool {
        for (self.parts(), other.parts()) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }

    /// The four parts in the order that crosses to the library.
    pub fn parts(self: Binding) [4][]const u8 {
        return .{ self.tenant, self.provider, self.workspace, self.incarnation };
    }
};

/// The authority a claim asks for: the view's rights on the mount point and the byte cap.
pub const Grants = struct { read: bool, write: bool, max_bytes: u32 };

/// One effect. Reuse an ID only for the exact same request on the original binding.
pub const Request = struct {
    /// Stable across process restarts, nonempty UTF-8.
    id: []const u8,
    /// Absolute and below the mount point. The worker receives it below the mount point,
    /// so `/w/log` reaches the worker of `/w` as `/log`.
    path: []const u8,
    op: Op,
    /// Empty for a read.
    bytes: []const u8 = "",
    /// The positive revision a replacement expects. Reads and appends take none.
    expected_revision: ?u32 = null,
};

/// The file after the effect, at the effect's original position.
pub const Reply = struct { bytes: []const u8, revision: u32 };

/// The host's adapter to the authoritative journal. The context outlives the runtime.
pub const Worker = struct {
    context: ?*anyopaque = null,
    /// The identity on the current connection, allocated in the arena. Without it, the
    /// library skips the identity check.
    binding: ?*const fn (?*anyopaque, Allocator) Error!Binding = null,
    /// Verifies the binding and grants, fences every older epoch and returns a positive epoch.
    /// Without it, the library issues epochs and fences older sessions itself. The expected
    /// binding is null for a mount without one.
    claim: ?*const fn (?*anyopaque, ?Binding, Grants) Error!u32 = null,
    /// Checks the epoch, binding and grants within the effect's transaction. The reply's
    /// bytes live in the arena.
    execute: *const fn (?*anyopaque, Allocator, u32, Request) Error!Reply,
};

/// A live mount in `fs({ mounts })`.
pub const Live = struct {
    /// The identity the worker must report, compared before and after every call. Without
    /// it, the library skips the identity check.
    binding: ?Binding = null,
    /// The largest request body and reply, positive and at most 16 MiB.
    max_bytes: u32,
    worker: Worker,
};

/// Answers one worker call of the library, with its reply in `out`.
pub fn answer(worker: Worker, op: u32, path: []const u8, arg: []const u8, arena: Allocator, out: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    switch (op) {
        c.ZEMBED_BACKEND_OP_BINDING => {
            const hook = worker.binding orelse return error.Unsupported;
            const binding = try hook(worker.context, arena);
            for (binding.parts()) |part| {
                try out.writeAll(part);
                try out.writeByte(0);
            }
        },
        c.ZEMBED_BACKEND_OP_CLAIM => {
            const hook = worker.claim orelse return error.Unsupported;
            if (arg.len < 6) return error.Invalid;
            const grants: Grants = .{ .read = arg[0] != 0, .write = arg[1] != 0, .max_bytes = std.mem.readInt(u32, arg[2..6], .little) };
            const expected: ?Binding = if (arg.len == 6) null else try bindingOf(arg[6..]);
            try out.writeInt(u32, try hook(worker.context, expected, grants), .little);
        },
        c.ZEMBED_BACKEND_OP_EXECUTE => {
            if (arg.len < 16) return error.Invalid;
            const size = std.mem.readInt(u32, arg[12..16], .little);
            if (size > arg.len - 16) return error.Invalid;
            const revision = std.mem.readInt(u32, arg[8..12], .little);
            const reply = try worker.execute(worker.context, arena, std.mem.readInt(u32, arg[0..4], .little), .{
                .op = std.enums.fromInt(Op, std.mem.readInt(u32, arg[4..8], .little)) orelse return error.Invalid,
                .expected_revision = if (revision == 0) null else revision,
                .id = arg[16..][0..size],
                .path = path,
                .bytes = arg[16 + size ..],
            });
            try out.writeInt(u32, reply.revision, .little);
            try out.writeAll(reply.bytes);
        },
        else => return error.Denied,
    }
}

// The four parts, each ending in a zero byte.
fn bindingOf(bytes: []const u8) error{Invalid}!Binding {
    var it = std.mem.splitScalar(u8, bytes, 0);
    var list: [4][]const u8 = undefined;
    for (&list) |*part| part.* = it.next() orelse return error.Invalid;
    if (it.rest().len != 0) return error.Invalid;
    return .{ .tenant = list[0], .provider = list[1], .workspace = list[2], .incarnation = list[3] };
}

/// Packs requests for `zembed_live_execute`: five words each, then the ID, the path and bytes.
pub fn pack(out: *std.Io.Writer, requests: []const Request) (std.Io.Writer.Error || error{ Invalid, Limit })!void {
    for (requests) |request| {
        // The wire writes no revision as zero, which no request may expect.
        if (request.expected_revision == 0) return error.Invalid;
        const sizes = .{ request.id.len, request.path.len, request.bytes.len };
        try out.writeInt(u32, @backingInt(request.op), .little);
        try out.writeInt(u32, request.expected_revision orelse 0, .little);
        inline for (sizes) |size| try out.writeInt(u32, std.math.cast(u32, size) orelse return error.Limit, .little);
        try out.writeAll(request.id);
        try out.writeAll(request.path);
        try out.writeAll(request.bytes);
    }
}

/// Reads the replies of `zembed_live_execute`, whose bytes borrow `packed_bytes`.
pub fn unpack(arena: Allocator, packed_bytes: []const u8, count: usize) error{ OutOfMemory, Invalid }![]Reply {
    const replies = try arena.alloc(Reply, count);
    var rest = packed_bytes;
    for (replies) |*reply| {
        if (rest.len < 8) return error.Invalid;
        const size = std.mem.readInt(u32, rest[4..8], .little);
        if (size > rest.len - 8) return error.Invalid;
        reply.* = .{ .revision = std.mem.readInt(u32, rest[0..4], .little), .bytes = rest[8..][0..size] };
        rest = rest[8 + size ..];
    }
    assert(rest.len == 0);
    return replies;
}
