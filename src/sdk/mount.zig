//! Scoped access to an external worker. Only the worker can fence a concurrent claim.
const std = @import("std");
const core = @import("mount");
const Bytes = []const u8;

/// Apply this decision within the worker transaction, never from cached observations.
pub const recovery = core.recovery;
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
    Canceled,
};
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
};
pub const Grants = struct {
    read: bool = false,
    write: bool = false,
    /// Allow revision-checked removal with read and write access.
    remove: bool = false,
    /// Allow directory enumeration with read access.
    list: bool = false,
    max_bytes: u32,

    pub fn rights(self: Grants) u8 {
        return @as(u8, @intFromBool(self.read)) | (@as(u8, @intFromBool(self.write)) << 1) |
            (@as(u8, @intFromBool(self.remove)) << 2) | (@as(u8, @intFromBool(self.list)) << 3);
    }

    pub fn narrow(self: Grants, child: Grants) error{ Denied, Limit }!Grants {
        if (child.rights() & ~self.rights() != 0) return error.Denied;
        if (child.max_bytes == 0 or child.max_bytes > self.max_bytes) return error.Limit;
        return child;
    }
};
pub const Request = struct {
    id: Bytes,
    path: Bytes,
    /// Create publishes only if absent, without an expected revision.
    /// Remove checks the observed revision. List returns sorted visible names with final newlines.
    op: enum(u32) { read, append, replace, create, remove, list },
    bytes: Bytes = "",
    expected_revision: ?u32 = null,
};
/// Reply bytes borrow the caller's output buffer.
pub const Reply = struct { bytes: Bytes, revision: u32 };
/// The context outlives the owner. Each callback borrows inputs only for the call.
pub const Worker = struct {
    context: *anyopaque,
    /// Opt in only if publication checks absence atomically and journals the outcome.
    supports_create: bool = false,
    binding: *const fn (*anyopaque) Binding,
    claim: *const fn (*anyopaque, std.Io, Binding, Grants) Error!u32,
    execute: *const fn (*anyopaque, std.Io, u32, Request, []u8) Error!Reply,
};
pub const Options = struct {
    binding: Binding,
    grants: Grants,
    worker: Worker,

    pub fn owned(
        self: Options,
        gpa: std.mem.Allocator,
    ) error{ OutOfMemory, Unsupported, Limit }!Options {
        if (self.grants.max_bytes == 0 or self.grants.max_bytes > core.max_bytes) return error.Limit;
        var copy = self;
        inline for (@typeInfo(Binding).@"struct".field_names) |name| {
            const value = @field(self.binding, name);
            if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.Unsupported;
            @field(copy.binding, name) = try gpa.dupe(u8, value);
        }
        return copy;
    }
};

pub const Claim = struct {
    options: Options,
    closed: *const std.Io.Event,
    io: std.Io,
    epoch: u32,

    fn check(self: *const Claim) Error!void {
        if (self.closed.isSet()) return error.Closed;
        const w = self.options.worker;
        if (!self.options.grants.read) return error.Denied;
        if (!self.options.binding.matches(w.binding(w.context))) return error.Denied;
    }

    pub fn open(self: *Claim) Error!*const Session {
        try self.check();
        const w = self.options.worker;
        self.epoch = try w.claim(w.context, self.io, self.options.binding, self.options.grants);
        try self.check();
        if (self.epoch == 0) return error.Invalid;
        return @ptrCast(self);
    }
};

/// One epoch. The owner retains this handle until deinit.
pub const Session = opaque {
    pub fn execute(self: *const Session, request: Request, buffer: []u8) Error!Reply {
        const claim: *const Claim = @ptrCast(@alignCast(self));
        try claim.check();
        const grants = claim.options.grants;
        if (request.id.len == 0 or request.expected_revision == 0) return error.Invalid;
        if (!std.unicode.utf8ValidateSlice(request.id)) return error.Invalid;
        if (request.bytes.len > grants.max_bytes) return error.Limit;
        switch (core.check(
            request.path,
            @backingInt(request.op),
            grants.rights(),
            @intCast(request.bytes.len),
            grants.max_bytes,
            request.expected_revision orelse 0,
        )) {
            0 => {},
            1 => return error.Denied,
            2 => return error.Invalid,
            3 => return error.Limit,
            else => return error.Unsupported,
        }
        const w = claim.options.worker;
        if (request.op == .create and !w.supports_create) return error.Unsupported;
        const out = buffer[0..@min(buffer.len, grants.max_bytes)];
        // A callback can fill the caller's buffer before the delivery check rejects a rebind.
        errdefer @memset(out, 0);
        const result = w.execute(w.context, claim.io, claim.epoch, request, out);
        const reply = try result;
        try claim.check();
        if (reply.bytes.len > out.len) return error.Limit;
        if (reply.bytes.len != 0 and reply.bytes.ptr != out.ptr) return error.Invalid;
        if (reply.revision == 0) return error.Invalid;
        switch (core.reply(@backingInt(request.op), reply.bytes)) {
            0 => {},
            3 => return error.Limit,
            else => return error.Invalid,
        }
        return reply;
    }

    /// Resume with the same ordered ids. Each successful reply borrows its own output buffer.
    pub fn bulk(
        self: *const Session,
        requests: []const Request,
        buffers: []const []u8,
        replies: []Reply,
    ) Error!void {
        if (requests.len != buffers.len or requests.len != replies.len) return error.Invalid;
        for (requests, buffers, replies) |request, buffer, *reply| {
            reply.* = try self.execute(request, buffer);
        }
    }
};
