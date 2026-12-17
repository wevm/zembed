//! Host file storage behind one C callback, as `zembed_host.backend` declares it. Operation
//! codes come from `backend_op` in the contract: read, write (the argument holds the data),
//! list, stat, mkdir, remove and rename (the argument holds the target). A read reserves the
//! file's bytes. A list reserves each entry as a kind byte (0 file, 1 directory), the name and
//! a zero byte. A stat reserves the kind byte and a little-endian u64 size. The status is a
//! `backend` code, and any other value reads as a storage failure. Bits 8 and up of the
//! operation hold the backend's index: 0 for `backend`, or its place in the fs tool's `mounts`.
const std = @import("std");
const abi = @import("abi");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Filesystem = sdk.Sandbox.Filesystem;

/// The callback a host supplies. It fills the reply through `zembed_sink_reserve`.
pub const Call = *const fn (?*anyopaque, u32, [*]const u8, u32, [*]const u8, u32, *Sink) callconv(.c) u32;

/// One reply, which grows only while its call runs.
pub const Sink = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// Grows the reply by `len` bytes for the host to fill, or returns null past the bound.
    pub fn reserve(self: *Sink, len: u32) ?[*]u8 {
        // A file holds at most 1 GiB, and a list or stat reply is smaller than its files.
        const bound: usize = 1 << 30;
        if (len > bound - @min(self.bytes.items.len, bound)) return null;
        const start = self.bytes.items.len;
        self.bytes.resize(self.gpa, start + len) catch return null;
        assert(self.bytes.items.len == start + len);
        return self.bytes.items[start..].ptr;
    }
};

/// The host's callback and context. It outlives the sandbox that borrows it.
pub const Remote = struct {
    gpa: Allocator,
    context: ?*anyopaque,
    call: Call,
    /// The backend's place among the fs tool's mounts.
    index: u32 = 0,

    /// The volume backend that forwards each operation to the host.
    pub fn backend(self: *Remote) Filesystem.Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
        };
    }

    fn invoke(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) Filesystem.Failure!void {
        assert(path.len <= std.math.maxInt(u32));
        assert(arg.len <= std.math.maxInt(u32));
        assert(op < 1 << 8);
        assert(self.index < 1 << 24);
        const tagged = op | self.index << 8;
        const code = self.call(self.context, tagged, path.ptr, @intCast(path.len), arg.ptr, @intCast(arg.len), sink);
        return switch (code) {
            abi.backend.ok => {},
            abi.backend.not_found => error.NotFound,
            abi.backend.exists => error.Exists,
            abi.backend.not_directory => error.NotDirectory,
            abi.backend.is_directory => error.IsDirectory,
            abi.backend.not_empty => error.NotEmpty,
            abi.backend.denied => error.Denied,
            abi.backend.cross_device => error.CrossDevice,
            abi.backend.busy => error.Busy,
            else => error.Storage,
        };
    }

    fn of(context: ?*anyopaque) *Remote {
        return @ptrCast(@alignCast(context.?));
    }

    fn simple(context: ?*anyopaque, op: u32, path: []const u8, arg: []const u8) Filesystem.Failure!void {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        return self.invoke(op, path, arg, &sink);
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Filesystem.Failure!void {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.read, path, "", &sink);
        out.writeAll(sink.bytes.items) catch return error.Storage;
    }

    fn write(context: ?*anyopaque, path: []const u8, data: []const u8) Filesystem.Failure!void {
        return simple(context, abi.backend_op.write, path, data);
    }

    fn list(context: ?*anyopaque, path: []const u8, entries: *Filesystem.Entries) Filesystem.Failure!void {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.list, path, "", &sink);
        var rest = sink.bytes.items;
        while (rest.len != 0) {
            if (rest[0] > 1) return error.Storage;
            const end = 1 + (std.mem.findScalar(u8, rest[1..], 0) orelse return error.Storage);
            if (end == 1) return error.Storage;
            try entries.add(rest[1..end], if (rest[0] == 0) .file else .directory);
            rest = rest[end + 1 ..];
        }
    }

    fn stat(context: ?*anyopaque, path: []const u8) Filesystem.Failure!Filesystem.Stat {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.stat, path, "", &sink);
        const bytes = sink.bytes.items;
        if (bytes.len != 9) return error.Storage;
        if (bytes[0] > 1) return error.Storage;
        return .{
            .kind = if (bytes[0] == 0) .file else .directory,
            .size = std.mem.readInt(u64, bytes[1..9], .little),
        };
    }

    fn mkdir(context: ?*anyopaque, path: []const u8) Filesystem.Failure!void {
        return simple(context, abi.backend_op.mkdir, path, "");
    }

    fn remove(context: ?*anyopaque, path: []const u8) Filesystem.Failure!void {
        return simple(context, abi.backend_op.remove, path, "");
    }

    fn rename(context: ?*anyopaque, source: []const u8, dest: []const u8) Filesystem.Failure!void {
        return simple(context, abi.backend_op.rename, source, dest);
    }
};
