//! A live mount: one outside worker owns the files below a mount point, their revisions and
//! the effect journal, independently of the sandbox's private head (specs/core/008-mounts).
//! A claim fences every older owner with a new epoch. Each effect carries a caller-stable ID,
//! so a retry after a lost reply returns the saved reply instead of running twice.
//!
//! The core checks the view's grants, the request and the worker's binding before and after
//! each call, and checks each reply. The worker checks its own authority and the epoch within
//! its transaction, as `decide` describes. Guest calls never reach a live mount.
//!
//! A worker may leave out `binding` and `claim`, or answer either with `Unsupported`. Without
//! `binding`, the core skips the identity check. Without `claim`, the core issues each epoch
//! and fences an older session before its effect reaches the worker, which then fences only
//! within one sandbox. The core keeps each answer in the mount's `State`.
const std = @import("std");
const files = @import("files");
const core = files.live;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const max_bytes = core.max_bytes;
pub const Op = core.Op;
pub const Record = core.Record;
pub const Action = core.Action;

/// One observation of a worker's journal and file, as every SDK's `decide` takes it.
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
    return core.decide(o.binding, o.epoch, o.exact, o.record, o.revision, o.append);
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
    tenant: Bytes,
    provider: Bytes,
    workspace: Bytes,
    incarnation: Bytes,

    pub fn matches(self: Binding, other: Binding) bool {
        inline for (@typeInfo(Binding).@"struct".field_names) |name| {
            if (!std.mem.eql(u8, @field(self, name), @field(other, name))) return false;
        }
        return true;
    }

    // Each part is nonempty UTF-8.
    fn valid(self: Binding) bool {
        inline for (@typeInfo(Binding).@"struct".field_names) |name| {
            const part = @field(self, name);
            if (part.len == 0 or !std.unicode.utf8ValidateSlice(part)) return false;
        }
        return true;
    }
};

/// The authority a claim asks for: the view's rights on the mount point and the byte cap.
pub const Grants = struct { read: bool, write: bool, max_bytes: u32 };

/// One effect. Reuse an ID only for the exact same request on the original binding.
pub const Request = struct {
    /// Stable across process restarts, nonempty UTF-8.
    id: Bytes,
    /// Absolute and below the mount point. The worker receives it below the mount point,
    /// so `/w/log` reaches the worker of `/w` as `/log`.
    path: Bytes,
    op: Op,
    /// Empty for a read.
    bytes: Bytes = "",
    /// The positive revision a replacement expects. Reads and appends take none.
    expected_revision: ?u32 = null,
};

/// The file after the effect, at the effect's original position.
pub const Reply = struct { bytes: Bytes, revision: u32 };

/// The host's adapter to the authoritative journal. The context outlives the sandbox.
pub const Worker = struct {
    context: ?*anyopaque = null,
    /// The identity on the current connection, allocated in the arena. Without it, the core
    /// skips the identity check.
    binding: ?*const fn (?*anyopaque, Allocator) Error!Binding = null,
    /// Verifies the binding and grants, fences every older epoch and returns a positive epoch.
    /// Without it, the core issues epochs and fences older sessions itself. The expected
    /// binding is null for a mount without one.
    claim: ?*const fn (?*anyopaque, ?Binding, Grants) Error!u32 = null,
    /// Checks the epoch, binding and grants within the effect's transaction. The reply's
    /// bytes live in the arena.
    execute: *const fn (?*anyopaque, Allocator, u32, Request) Error!Reply,
    /// Called after every claim and effect, with whether it ended with `Pending`.
    attempt: ?*const fn (?*anyopaque, bool) void = null,
};

/// A live mount in `fs({ mounts })`.
pub const Live = struct {
    /// The identity the worker must report, compared before and after every call. Without
    /// it, the core skips the identity check.
    binding: ?Binding = null,
    /// The largest request body and reply, positive and at most 16 MiB.
    max_bytes: u32,
    worker: Worker,

    /// A copy whose binding lives in `arena`. Creation refuses an empty or non-UTF-8 part
    /// with `Unsupported` and a cap of zero or above 16 MiB with `Limit`.
    pub fn owned(self: Live, arena: Allocator) error{ OutOfMemory, Unsupported, Limit }!Live {
        if (self.max_bytes == 0 or self.max_bytes > max_bytes) return error.Limit;
        var copy = self;
        const binding = self.binding orelse return copy;
        if (!binding.valid()) return error.Unsupported;
        inline for (@typeInfo(Binding).@"struct".field_names) |name| {
            @field(copy.binding.?, name) = try arena.dupe(u8, @field(binding, name));
        }
        return copy;
    }
};

/// What the core learned about one live mount's worker, and the last epoch it saw.
pub const State = struct {
    epoch: u32 = 0,
    /// The worker has no `binding`, or answered it with `Unsupported`.
    no_binding: bool = false,
    /// The worker has no `claim`, or answered it with `Unsupported`.
    no_claim: bool = false,
};

/// The claiming view, checked at every step. `check` fails with `Closed` once the view or the
/// sandbox closes, with `Denied` once it lacks the fs tool, and returns its rights on a path.
pub const Gate = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque, Bytes) Error!core.Rights,
};

// The view still reads the mount, and the worker still reports the expected binding.
fn verify(gate: Gate, mount: Bytes, live: *const Live, state: *State, arena: Allocator) Error!core.Rights {
    const rights = try gate.check(gate.context, mount);
    if (!rights.read) return error.Denied;
    const w = live.worker;
    const expected = live.binding orelse return rights;
    const hook = w.binding orelse return rights;
    if (state.no_binding) return rights;
    const current = hook(w.context, arena) catch |err| {
        if (err != error.Unsupported) return err;
        state.no_binding = true;
        return rights;
    };
    if (!expected.matches(current)) return error.Denied;
    return rights;
}

/// Claims the mount at `mount` for the view and returns the new epoch.
pub fn claim(gate: Gate, mount: Bytes, live: *const Live, state: *State, arena: Allocator) Error!u32 {
    const rights = try verify(gate, mount, live, state, arena);
    const w = live.worker;
    const grants: Grants = .{ .read = rights.read, .write = rights.write, .max_bytes = live.max_bytes };
    assert(grants.max_bytes <= max_bytes);
    const worker_epoch: ?u32 = if (state.no_claim) null else if (w.claim) |hook|
        hook(w.context, live.binding, grants) catch |err| switch (err) {
            error.Unsupported => null,
            else => return err,
        }
    else
        null;
    _ = try verify(gate, mount, live, state, arena);
    if (worker_epoch == null) state.no_claim = true;
    // The core's epochs continue past the last epoch the worker issued, and never wrap.
    const epoch = worker_epoch orelse if (state.epoch == std.math.maxInt(u32))
        return error.Limit
    else
        state.epoch + 1;
    if (epoch == 0) return error.Invalid;
    state.epoch = epoch;
    return epoch;
}

/// Runs one effect at `epoch` and returns the worker's reply, checked against the cap.
pub fn execute(
    gate: Gate,
    mount: Bytes,
    live: *const Live,
    state: *State,
    epoch: u32,
    arena: Allocator,
    request: Request,
) Error!Reply {
    assert(epoch != 0);
    _ = try verify(gate, mount, live, state, arena);
    // A worker without claims cannot fence, so the core fences on its behalf.
    if (state.no_claim and epoch != state.epoch) return error.Fenced;
    if (request.id.len == 0 or !std.unicode.utf8ValidateSlice(request.id)) return error.Invalid;
    if (request.expected_revision == 0) return error.Invalid;
    if (request.bytes.len > live.max_bytes) return error.Limit;
    const refusal = core.check(.{
        .mount = mount,
        .path = request.path,
        .op = request.op,
        .rights = try gate.check(gate.context, request.path),
        .size = @intCast(request.bytes.len),
        .limit = live.max_bytes,
        .revision = request.expected_revision orelse 0,
    });
    if (refusal) |r| return switch (r) {
        .denied => error.Denied,
        .invalid => error.Invalid,
        .limit => error.Limit,
    };
    var inner = request;
    inner.path = request.path[mount.len..];
    const w = live.worker;
    const reply = try w.execute(w.context, arena, epoch, inner);
    _ = try verify(gate, mount, live, state, arena);
    if (reply.bytes.len > live.max_bytes) return error.Limit;
    if (reply.revision == 0) return error.Invalid;
    return reply;
}

/// The backend a live mount shows to the volume. Guest calls and Node `fs` never reach the
/// worker, so every call fails with `Denied`. Its change calls keep an overlay off it.
pub fn refusing() files.Backend {
    const Refuse = struct {
        fn read(_: ?*anyopaque, _: Bytes, _: *std.Io.Writer) files.Failure!void {
            return error.Denied;
        }
        fn list(_: ?*anyopaque, _: Bytes, _: *files.Entries) files.Failure!void {
            return error.Denied;
        }
        fn stat(_: ?*anyopaque, _: Bytes) files.Failure!files.Stat {
            return error.Denied;
        }
        fn write(_: ?*anyopaque, _: Bytes, _: Bytes) files.Failure!void {
            return error.Denied;
        }
        fn one(_: ?*anyopaque, _: Bytes) files.Failure!void {
            return error.Denied;
        }
    };
    return .{
        .read = Refuse.read,
        .list = Refuse.list,
        .stat = Refuse.stat,
        .write = Refuse.write,
        .mkdir = Refuse.one,
        .remove = Refuse.one,
        .rename = Refuse.write,
    };
}
