//! A review owns its bytes independently of both machines. The host borrows read-only entries.
const std = @import("std");
const files = @import("files");
const Allocator = std.mem.Allocator;

const Record = struct {
    allocator: Allocator,
    parent: [16]u8,
    bytes: []const u8,
};

pub fn init(gpa: Allocator, parent: [16]u8, bytes: []const u8) Allocator.Error!Changes {
    const record = try gpa.create(Record);
    record.* = .{ .allocator = gpa, .parent = parent, .bytes = bytes };
    return .{ .handle = @ptrCast(record) };
}

pub const Changes = struct {
    handle: *opaque {},

    fn recordOf(self: Changes) *Record {
        return @ptrCast(@alignCast(self.handle));
    }

    /// Entry bytes borrow from this review until deinit.
    pub fn entries(self: Changes) files.forks.Iterator {
        return files.forks.Iterator.init(self.recordOf().bytes) catch unreachable;
    }

    pub fn deinit(self: *Changes) void {
        const record = self.recordOf();
        record.allocator.free(record.bytes);
        record.allocator.destroy(record);
        self.* = undefined;
    }
};

pub const Status = enum { committed, conflict };

pub fn publish(tree: *files.Volume, access: files.Access, parent: [16]u8, changes: Changes, owner: ?*@import("stores.zig").Owner, request: ?files.storage.Request) files.storage.Error!Status {
    const record = changes.recordOf();
    if (!std.mem.eql(u8, &parent, &record.parent)) {
        if (owner) |stored| try stored.current();
        return .conflict;
    }
    const result = if (owner) |stored|
        try stored.review(tree, access, record.bytes, request)
    else if (request != null)
        return error.Unsupported
    else
        try files.forks.apply(tree, access, record.bytes);
    return if (result.status == .ok) .committed else .conflict;
}
