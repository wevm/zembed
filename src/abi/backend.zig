//! Host file storage behind one C callback, as `zembed_host.backend` declares it. Operation
//! codes come from `backend_op` in the contract: read, write (the argument holds the data),
//! list, stat, mkdir, remove and rename (the argument holds the target). A read reserves the
//! file's bytes. A list reserves each entry as a kind byte (0 file, 1 directory), the name and
//! a zero byte. A stat reserves the kind byte and a little-endian u64 size. The status is a
//! `backend` code, and any other value reads as a storage failure. Bits 8 and up of the
//! operation hold the backend's index: 0 for `backend`, or its place in the fs tool's `mounts`.
//!
//! A host whose backend answers later replies `Pending` and awaits the answer. The volume call
//! fails with `Pending`, and the owner retries the same request once the host holds the answer.
//! After the first `Pending`, the remote records each answer of an operation and replays them
//! in order on the retry, so a retry never repeats a call the host answered. A sync backend
//! records nothing.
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

/// One answered call of the current operation.
const Record = struct { op: u32, path: []u8, arg: []u8, code: u32, reply: []u8 };

/// The host's callback and context. It outlives the sandbox that borrows it.
pub const Remote = struct {
    gpa: Allocator,
    context: ?*anyopaque,
    call: Call,
    /// The backend's place among the fs tool's mounts.
    index: u32 = 0,
    /// Set once the host answered `Pending`. Only then does an operation keep its answers.
    recording: bool = false,
    /// The answers of the operation in flight, and the next one a retry replays.
    records: std.ArrayList(Record) = .empty,
    cursor: u32 = 0,
    /// Whether the volume call in flight reached the host.
    touched: bool = false,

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
            .version = version,
            .attempt = attempt,
        };
    }

    /// Frees the answers the remote still holds.
    pub fn deinit(self: *Remote) void {
        self.forget(0);
        self.records.deinit(self.gpa);
    }

    fn forget(self: *Remote, from: u32) void {
        for (self.records.items[from..]) |record| {
            self.gpa.free(record.path);
            self.gpa.free(record.arg);
            self.gpa.free(record.reply);
        }
        self.records.shrinkRetainingCapacity(from);
        assert(self.records.items.len == from);
    }

    // A pending operation keeps its answers for the retry. A call that reached the host and
    // ended otherwise drops them. A call that never reached it leaves them alone.
    fn attempt(context: ?*anyopaque, pending: bool) void {
        const self = of(context);
        const touched = self.touched;
        self.touched = false;
        self.cursor = 0;
        if (pending or !touched) return;
        self.forget(0);
        assert(self.records.items.len == 0);
    }

    fn invoke(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) Filesystem.Failure!void {
        assert(path.len <= std.math.maxInt(u32));
        assert(arg.len <= std.math.maxInt(u32));
        assert(op < 1 << 8);
        assert(self.index < 1 << 24);
        if (self.cursor < self.records.items.len) {
            const record = self.records.items[self.cursor];
            const same = record.op == op and std.mem.eql(u8, record.path, path) and
                std.mem.eql(u8, record.arg, arg);
            if (same) {
                self.touched = true;
                self.cursor += 1;
                sink.bytes.appendSlice(self.gpa, record.reply) catch return error.Storage;
                return codeOf(record.code);
            }
            // Another request ran since the answers were kept, so they no longer apply.
            self.forget(self.cursor);
        }
        self.touched = true;
        const tagged = op | self.index << 8;
        const code = self.call(self.context, tagged, path.ptr, @intCast(path.len), arg.ptr, @intCast(arg.len), sink);
        if (code == abi.backend.pending) {
            self.recording = true;
            return error.Pending;
        }
        if (self.recording) self.keep(op, path, arg, code, sink.bytes.items) catch return error.Storage;
        return codeOf(code);
    }

    fn keep(self: *Remote, op: u32, path: []const u8, arg: []const u8, code: u32, reply: []const u8) Allocator.Error!void {
        try self.records.ensureUnusedCapacity(self.gpa, 1);
        const owned_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned_path);
        const owned_arg = try self.gpa.dupe(u8, arg);
        errdefer self.gpa.free(owned_arg);
        const owned_reply = try self.gpa.dupe(u8, reply);
        self.records.appendAssumeCapacity(.{
            .op = op,
            .path = owned_path,
            .arg = owned_arg,
            .code = code,
            .reply = owned_reply,
        });
        self.cursor = @intCast(self.records.items.len);
        assert(self.cursor <= self.records.items.len);
    }

    fn codeOf(code: u32) Filesystem.Failure!void {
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

    fn version(context: ?*anyopaque, out: *std.Io.Writer) Filesystem.Failure!void {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.version, "/", "", &sink);
        out.writeAll(sink.bytes.items) catch return error.Storage;
    }
};
