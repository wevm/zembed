//! The library's stores of private files: in this process, or in one SQLite database per tenant.
const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Digest = [32]u8;
/// What a file call on a stored runtime can return.
pub const Error = error{
    AlreadyExists,
    Busy,
    Corrupt,
    CrossDevice,
    Denied,
    Exists,
    Gap,
    InvalidPath,
    InvalidRange,
    InvalidText,
    IsDirectory,
    Limit,
    Loop,
    Mismatch,
    NotDirectory,
    NotEmpty,
    NotFound,
    OutOfMemory,
    OwnershipLost,
    Pending,
    Retired,
    Storage,
    Uncertain,
    Unsupported,
};

/// A host owns one store. Deinit it only after every runtime on it.
pub const Store = struct {
    raw: *c.zembed_store,

    pub fn deinit(self: *Store) void {
        c.zembed_store_release(self.raw);
        self.* = undefined;
    }
};

/// Retain private files across owners within this process. Each call starts empty.
pub fn memory(gpa: std.mem.Allocator, io: std.Io) Error!Store {
    var key: Digest = undefined;
    io.random(&key);
    return memoryWithKey(gpa, key);
}

/// `memory` under a given authentication key. The library allocates the store itself.
pub fn memoryWithKey(gpa: std.mem.Allocator, key: Digest) Error!Store {
    _ = gpa;
    return open(null, key);
}

/// Use one local database per tenant, in a library built with SQLite. Keep the key outside the
/// file. Another library returns `error.Unsupported`.
pub fn sqlite(path: [:0]const u8, key: Digest) Error!Store {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.Unsupported;
    return open(path.ptr, key);
}

fn open(path: ?[*:0]const u8, key: Digest) Error!Store {
    var raw: ?*c.zembed_store = null;
    try core.check(Error, error.Unsupported, c.zembed_store_open(path, &key, &raw));
    std.debug.assert(raw != null);
    return .{ .raw = raw.? };
}
