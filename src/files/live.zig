//! Admission and journal decisions for a live mount, per specs/core/008-mounts (M1 to M8).
//! One outside worker owns the mount's files, revisions and effect journal. `check` admits a
//! request before the core dispatches it, and `decide` is the decision a worker applies within
//! its own transaction. Both decide and never act, so `tests/labs/mounts_lab.zig` walks
//! `decide` along the state graph of `specs/core/008-mounts/tla/Mounts.tla`.
const std = @import("std");
const assert = std.debug.assert;

/// The largest request body and reply of one effect.
pub const max_bytes = 16 << 20;
/// The longest path a request names, in bytes.
pub const max_path = 4096;

/// What an effect does to one file. All three reply with the file's bytes after the effect.
pub const Op = enum(u32) { read, append, replace };

/// The rights the claiming view holds on the mount.
pub const Rights = struct { read: bool, write: bool };

/// Why `check` refuses a request.
pub const Refusal = enum { denied, invalid, limit };

/// One request as the core admits it, before dispatch.
pub const Request = struct {
    /// The mount point, canonical and absolute.
    mount: []const u8,
    /// The file, absolute and below the mount point.
    path: []const u8,
    op: Op,
    rights: Rights,
    size: u32,
    /// The largest body and reply the mount takes, positive and at most `max_bytes`.
    limit: u32,
    /// The expected revision. Only a replacement takes one, and it is positive.
    revision: u32,
};

/// Admits `request`, or names why not. A read needs the read right, and an append or a
/// replacement both rights, since its reply holds the file's bytes. The path is canonical
/// UTF-8 below the mount point, with no empty, `.` or `..` component, NUL or backslash.
pub fn check(request: Request) ?Refusal {
    if (!request.rights.read) return .denied;
    if (request.op != .read and !request.rights.write) return .denied;
    if (request.limit == 0 or request.limit > max_bytes) return .limit;
    if (request.size > request.limit or request.path.len > max_path) return .limit;
    if ((request.op == .replace) != (request.revision != 0)) return .invalid;
    if (request.op == .read and request.size != 0) return .invalid;
    const rest = below(request.mount, request.path) orelse return .denied;
    if (!std.unicode.utf8ValidateSlice(rest)) return .invalid;
    if (std.mem.findAny(u8, rest, "\x00\\") != null) return .invalid;
    var parts = std.mem.splitScalar(u8, rest, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return .invalid;
    }
    assert(rest.len >= 1);
    assert(request.size <= max_bytes);
    return null;
}

/// The part of `path` after `mount` and its slash, or null when the path is not below it.
pub fn below(mount: []const u8, path: []const u8) ?[]const u8 {
    assert(mount.len >= 1);
    assert(mount[0] == '/');
    if (!std.mem.startsWith(u8, path, mount)) return null;
    const rest = path[mount.len..];
    if (rest.len < 2 or rest[0] != '/') return null;
    return rest[1..];
}

/// The journal entry under an effect's ID, as the worker reads it.
pub const Record = enum { vacant, intent, saved };

/// What a worker does with one request.
pub const Action = enum { reject_binding, fenced, conflict, uncertain, replay, retry, commit };

/// The worker's decision from one observation. An exact request matches the journal entry in
/// full: path, operation, bytes and expected revision. A vacant key ignores exactness.
pub fn decide(
    binding_matches: bool,
    epoch_matches: bool,
    exact: bool,
    record: Record,
    revision_matches: bool,
    append: bool,
) Action {
    // M1 and M2 guard even a saved result.
    if (!binding_matches) return .reject_binding;
    if (!epoch_matches) return .fenced;

    // M3 to M5 consult the journal before the revision, which the write itself can change.
    if (record != .vacant and !exact) return .conflict;
    if (record == .intent) return .uncertain;
    if (record == .saved) return .replay;

    // M6 to M8 allow only an append to retry against a newer revision.
    assert(record == .vacant);
    if (!revision_matches) return if (append) .retry else .conflict;
    assert(revision_matches);
    return .commit;
}
