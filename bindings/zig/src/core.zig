//! The C library's calls (`include/zembed.h`), its errors and its buffers. The build translates
//! the header into the module `c`, so no code, bound or signature is written here by hand.
const std = @import("std");
pub const c = @import("c");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Bytes lent to the library for one call.
pub fn str(bytes: []const u8) c.zembed_str {
    return .{ .ptr = bytes.ptr, .len = bytes.len };
}

/// The bytes the library lends for one callback.
pub fn slice(lent: c.zembed_str) []const u8 {
    if (lent.len == 0) return "";
    assert(lent.ptr != null);
    return lent.ptr[0..lent.len];
}

/// A buffer the library filled, which `free` returns to it.
pub const Buffer = struct {
    raw: c.zembed_buf = .{ .ptr = null, .len = 0 },

    pub fn bytes(self: *const Buffer) []const u8 {
        if (self.raw.len == 0) return "";
        assert(self.raw.ptr != null);
        return self.raw.ptr[0..self.raw.len];
    }

    pub fn free(self: *Buffer) void {
        c.zembed_free(self.raw);
        self.raw = .{ .ptr = null, .len = 0 };
    }

    /// Moves the bytes into `allocator` and frees the buffer.
    pub fn take(self: *Buffer, allocator: Allocator) Allocator.Error![]u8 {
        defer self.free();
        return allocator.dupe(u8, self.bytes());
    }
};

/// Fails with the error of `Set` that a status names. `Other` and a status outside `Set` fail
/// with `fallback`.
pub fn check(comptime Set: type, comptime fallback: Set, status: i32) Set!void {
    if (status == c.ZEMBED_STATUS_OK) return;
    return errorOf(Set, fallback, status);
}

/// `check` for a cell or session call, which names each limit it refuses `InvalidLimit` and
/// each unknown option `InvalidPolicy`.
pub fn checkCell(comptime Set: type, status: i32) Set!void {
    return switch (status) {
        c.ZEMBED_STATUS_INVALID_LIMIT => error.Limit,
        c.ZEMBED_STATUS_INVALID_POLICY => error.Unsupported,
        else => check(Set, error.Unsupported, status),
    };
}

fn errorOf(comptime Set: type, comptime fallback: Set, status: i32) Set {
    @setEvalBranchQuota(100_000);
    inline for (comptime @typeInfo(Set).error_set.error_names.?) |name| {
        const macro = comptime "ZEMBED_STATUS_" ++ upper(name);
        if (@hasDecl(c, macro)) if (status == @field(c, macro)) return @field(Set, name);
    }
    return fallback;
}

/// The error of `Set` with the name of `err`, or `fallback` for one that `Set` lacks.
pub fn narrow(comptime Set: type, comptime fallback: Set, err: anytype) Set {
    @setEvalBranchQuota(100_000);
    inline for (comptime @typeInfo(Set).error_set.error_names.?) |name| {
        if (@intFromError(err) == @intFromError(@field(Set, name))) return @field(Set, name);
    }
    return fallback;
}

// `NotFound` as the header writes it, `NOT_FOUND`.
fn upper(comptime name: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    for (name, 0..) |char, i| {
        if (i != 0 and std.ascii.isUpper(char)) out = out ++ "_";
        out = out ++ .{std.ascii.toUpper(char)};
    }
    return out;
}

/// The backend reply code of a failure, by its name in the header.
pub fn reply(err: anyerror) u32 { // tidy: callback
    @setEvalBranchQuota(100_000);
    const names = .{
        "NotFound", "Exists",      "NotDirectory", "IsDirectory", "NotEmpty",    "Denied",
        "Storage",  "CrossDevice", "Busy",         "Pending",     "InvalidPath", "Conflict",
        "Fenced",   "Uncertain",   "Limit",        "Unavailable", "Invalid",     "Unsupported",
    };
    inline for (names) |name| {
        if (err == @field(anyerror, name)) return @field(c, "ZEMBED_BACKEND_" ++ upper(name));
    }
    return c.ZEMBED_BACKEND_STORAGE;
}
