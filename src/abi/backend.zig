//! Host file storage behind one C callback, as `zembed_host.backend` declares it. Operation
//! codes come from `backend_op` in the contract: read, write (the argument holds the data),
//! list, stat, mkdir, remove and rename (the argument holds the target). A read reserves the
//! file's bytes, or a link's target. A list reserves each entry as a kind byte (0 file,
//! 1 directory, 2 symbolic link), the name and a zero byte. A stat reserves the kind byte and a
//! little-endian u64 size. Its long form, `backend_stat_bytes` long, adds a flags byte (1 for
//! the mode, 2 for the time), a u32 of permission bits and an i64 modification time in
//! nanoseconds. The status is a
//! `backend` code, and any other value reads as a storage failure. A GitHub mount sends only
//! `fetch`: the path holds a URL, the argument its headers, and the reply a little-endian u16
//! status before the body. A fetched body serves one request. Bits 8 and up of the
//! operation hold the backend's index: 0 for `backend`, or its place in the fs tool's `mounts`.
//! A change's path ends with a zero byte and the operation ID of the guest call that makes it,
//! which a replay, a restore and a takeover repeat. A host keys a receipt on the ID and the path.
//!
//! A host whose backend answers later replies `Pending`, then passes the answer to
//! `zembed_backend_answer`, from any thread and even before the callback returns. The remote
//! notes each request before the call for that reason. The volume call fails with `Pending`,
//! and the host retries the same request once its answers land. The remote keeps each late answer in its table and serves
//! the retry from it, so the host never sees a request twice. A read, list, stat or version
//! answer serves every later request until a change reaches the host. A change answer serves
//! one request. A change that reaches the host drops every answer, and an answer to a request
//! made before that change is ignored. After the first `Pending`, the remote also records each
//! answer of an operation and replays them in order on the retry. A sync backend records
//! nothing.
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

/// One answered call of the current operation, or one late answer in the table.
const Record = struct { op: u32, path: []u8, arg: []u8, code: u32, reply: []u8 };

/// A request the host answered `Pending`, with the change count when it left.
const Asked = struct { op: u32, path: []u8, arg: []u8, changes: u64 };

/// Late answers the table keeps at most, oldest dropped first.
pub const max_answers = 1024;

/// Marks the thread that runs a host callback inside a core call, so a call it makes back on
/// the same sandbox refuses as `Busy`. Calls from other threads still reach the sandbox.
pub const Guard = struct {
    owner: std.atomic.Value(u32) = .init(0),

    // A Wasm core runs one thread, and a native core names each thread by its id, folded
    // into 1 to 2^31 - 1, since Wasm has no 64-bit atomics. Zero marks no callback.
    fn thread() u32 {
        if (@import("builtin").single_threaded) return 1;
        const id: u64 = std.Thread.getCurrentId();
        const mark: u32 = @intCast(id % 0x7fff_ffff + 1);
        assert(mark != 0);
        return mark;
    }

    /// Marks this thread until `leave` restores the mark `enter` returns.
    pub fn enter(self: *Guard) u32 {
        const me = thread();
        assert(me != 0);
        return self.owner.swap(me, .acq_rel);
    }

    pub fn leave(self: *Guard, was: u32) void {
        assert(self.owner.load(.acquire) != 0);
        self.owner.store(was, .release);
    }

    /// Whether this thread runs a host callback of the sandbox now.
    pub fn held(self: *Guard) bool {
        return self.owner.load(.acquire) == thread();
    }
};

/// The host's callback and context. It outlives the sandbox that borrows it.
pub const Remote = struct {
    gpa: Allocator,
    context: ?*anyopaque,
    call: Call,
    /// The backend's place among the fs tool's mounts.
    index: u32 = 0,
    /// The sandbox's mark of a callback in progress.
    guard: ?*Guard = null,
    /// Set once the host answered `Pending`. Only then does an operation keep its answers.
    recording: bool = false,
    /// The answers of the operation in flight, and the next one a retry replays.
    records: std.ArrayList(Record) = .empty,
    cursor: u32 = 0,
    /// Whether the volume call in flight reached the host.
    touched: bool = false,
    /// Late answers by request, oldest first, and the requests still awaiting one.
    answers: std.ArrayList(Record) = .empty,
    asked: std.ArrayList(Asked) = .empty,
    /// Changes that reached the host. An answer to an older request is stale.
    changes: u64 = 0,
    /// The current request's operation ID, which each change's path carries.
    operation: std.ArrayList(u8) = .empty,
    /// Guards `answers`, `asked` and `changes`, which a host thread can reach mid-step.
    lock: std.atomic.Mutex = .unlocked,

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
            .operation = operate,
        };
    }

    /// The worker of a live mount, which forwards each call to the host.
    pub fn worker(self: *Remote) sdk.live.Worker {
        return .{ .context = self, .binding = binding, .claim = claim, .execute = execute, .attempt = attempt };
    }

    /// The fetcher of a GitHub mount, which forwards each GET to the host as a `Fetch` call.
    pub fn fetcher(self: *Remote) sdk.github.Fetcher {
        return .{ .context = self, .get = fetch, .attempt = attempt };
    }

    /// Frees the answers the remote still holds.
    pub fn deinit(self: *Remote) void {
        self.forget(0);
        self.records.deinit(self.gpa);
        for (self.answers.items) |record| free(self.gpa, record);
        self.answers.deinit(self.gpa);
        for (self.asked.items) |asked| {
            self.gpa.free(asked.path);
            self.gpa.free(asked.arg);
        }
        self.asked.deinit(self.gpa);
        self.operation.deinit(self.gpa);
    }

    fn free(gpa: Allocator, record: Record) void {
        gpa.free(record.path);
        gpa.free(record.arg);
        gpa.free(record.reply);
    }

    fn acquire(self: *Remote) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub const AnswerError = error{ UnknownCall, OutOfMemory };

    /// Keeps the host's late answer to `op` on `path` with `arg`. An answer to a request that
    /// never pended fails with `UnknownCall`. One whose request a change outdated is dropped.
    pub fn answer(self: *Remote, op: u32, path: []const u8, arg: []const u8, code: u32, reply: []const u8) AnswerError!void {
        assert(op < 1 << 8);
        self.acquire();
        defer self.lock.unlock();
        const index = for (self.asked.items, 0..) |asked, i| {
            if (asked.op == op and std.mem.eql(u8, asked.path, path) and std.mem.eql(u8, asked.arg, arg)) break i;
        } else return error.UnknownCall;
        const asked = self.asked.swapRemove(index);
        defer self.gpa.free(asked.path);
        defer self.gpa.free(asked.arg);
        if (asked.changes != self.changes) return;
        try self.answers.ensureUnusedCapacity(self.gpa, 1);
        const owned_reply = try self.gpa.dupe(u8, reply);
        errdefer self.gpa.free(owned_reply);
        const owned_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned_path);
        const owned_arg = try self.gpa.dupe(u8, arg);
        if (self.answers.items.len == max_answers) free(self.gpa, self.answers.orderedRemove(0));
        self.answers.appendAssumeCapacity(.{ .op = op, .path = owned_path, .arg = owned_arg, .code = code, .reply = owned_reply });
        assert(self.answers.items.len <= max_answers);
    }

    fn change(op: u32) bool {
        return op == abi.backend_op.write or op == abi.backend_op.mkdir or
            op == abi.backend_op.remove or op == abi.backend_op.rename;
    }

    // A fetched body and a worker's answers serve one request each.
    fn once(op: u32) bool {
        return op == abi.backend_op.fetch or op == abi.backend_op.binding or
            op == abi.backend_op.claim or op == abi.backend_op.execute;
    }

    // The table's answer to this request, moved into `sink`. A change answer serves once.
    fn kept(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) ?u32 {
        self.acquire();
        defer self.lock.unlock();
        const index = for (self.answers.items, 0..) |record, i| {
            if (record.op == op and std.mem.eql(u8, record.path, path) and std.mem.eql(u8, record.arg, arg)) break i;
        } else return null;
        const record = self.answers.items[index];
        sink.bytes.appendSlice(self.gpa, record.reply) catch return abi.backend.storage;
        // A fetched body serves one request, since the GitHub backend keeps what it needs.
        if (change(op) or once(op)) free(self.gpa, self.answers.orderedRemove(index));
        return record.code;
    }

    // A change reaches the host, so every kept answer and every awaited one goes stale.
    fn changed(self: *Remote) void {
        self.acquire();
        defer self.lock.unlock();
        self.changes += 1;
        for (self.answers.items) |record| free(self.gpa, record);
        self.answers.clearRetainingCapacity();
        assert(self.answers.items.len == 0);
    }

    // Whether the host still owes an answer to this request since the last change.
    fn awaited(self: *Remote, op: u32, path: []const u8, arg: []const u8) bool {
        self.acquire();
        defer self.lock.unlock();
        for (self.asked.items) |asked| {
            if (asked.op != op or asked.changes != self.changes) continue;
            if (std.mem.eql(u8, asked.path, path) and std.mem.eql(u8, asked.arg, arg)) return true;
        }
        return false;
    }

    // Notes a request the host answered `Pending`, once, so its answer can land.
    fn ask(self: *Remote, op: u32, path: []const u8, arg: []const u8) Allocator.Error!void {
        self.acquire();
        defer self.lock.unlock();
        for (self.asked.items) |asked| {
            if (asked.op == op and std.mem.eql(u8, asked.path, path) and std.mem.eql(u8, asked.arg, arg)) return;
        }
        try self.asked.ensureUnusedCapacity(self.gpa, 1);
        const owned_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned_path);
        const owned_arg = try self.gpa.dupe(u8, arg);
        self.asked.appendAssumeCapacity(.{ .op = op, .path = owned_path, .arg = owned_arg, .changes = self.changes });
    }

    // Drops the request `ask` noted, since the host answered it at once and owes nothing.
    fn withdraw(self: *Remote, op: u32, path: []const u8, arg: []const u8) void {
        self.acquire();
        defer self.lock.unlock();
        const index = for (self.asked.items, 0..) |asked, i| {
            if (asked.op == op and std.mem.eql(u8, asked.path, path) and std.mem.eql(u8, asked.arg, arg)) break i;
        } else return;
        const asked = self.asked.swapRemove(index);
        self.gpa.free(asked.path);
        self.gpa.free(asked.arg);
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

    // Keeps the ID until the next request. A failed copy leaves it empty, which the host reads
    // as a change outside a journaled call.
    fn operate(context: ?*anyopaque, id: []const u8) void {
        const self = of(context);
        self.operation.clearRetainingCapacity();
        self.operation.appendSlice(self.gpa, id) catch self.operation.clearRetainingCapacity();
        assert(self.operation.items.len == 0 or self.operation.items.len == id.len);
    }

    fn invoke(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) Filesystem.Failure!void {
        if (!change(op)) return codeOf(try self.askHost(op, path, arg, sink));
        // A change's path carries its operation ID after a zero byte, which no path holds.
        assert(std.mem.findScalar(u8, path, 0) == null);
        const tagged = std.mem.concat(self.gpa, u8, &.{ path, "\x00", self.operation.items }) catch
            return error.Storage;
        defer self.gpa.free(tagged);
        return codeOf(try self.askHost(op, tagged, arg, sink));
    }

    // The host's status for one request, from a replayed record, the table or the host.
    fn askHost(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) error{ Pending, Storage }!u32 {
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
                return record.code;
            }
            // Another request ran since the answers were kept, so they no longer apply.
            self.forget(self.cursor);
        }
        self.touched = true;
        const code = self.kept(op, path, arg, sink) orelse code: {
            // A read the host still owes an answer to waits for that answer instead of a copy.
            if (!change(op) and self.awaited(op, path, arg)) break :code abi.backend.pending;
            if (change(op)) self.changed();
            // The host may pass its answer from another thread before the callback returns,
            // so the request awaits one before the host sees it.
            self.ask(op, path, arg) catch return error.Storage;
            const tagged = op | self.index << 8;
            const was = if (self.guard) |guard| guard.enter() else 0;
            const asked = self.call(self.context, tagged, path.ptr, @intCast(path.len), arg.ptr, @intCast(arg.len), sink);
            if (self.guard) |guard| guard.leave(was);
            if (asked != abi.backend.pending) self.withdraw(op, path, arg);
            break :code asked;
        };
        if (code == abi.backend.pending) {
            self.recording = true;
            return error.Pending;
        }
        if (self.recording) self.keep(op, path, arg, code, sink.bytes.items) catch return error.Storage;
        return code;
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
            abi.backend.invalid_path => error.InvalidPath,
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
            const kind = kindOf(rest[0]) orelse return error.Storage;
            const end = 1 + (std.mem.findScalar(u8, rest[1..], 0) orelse return error.Storage);
            if (end == 1) return error.Storage;
            try entries.add(rest[1..end], kind);
            rest = rest[end + 1 ..];
        }
    }

    fn stat(context: ?*anyopaque, path: []const u8) Filesystem.Failure!Filesystem.Stat {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.stat, path, "", &sink);
        const bytes = sink.bytes.items;
        const long = abi.bounds.backend_stat_bytes;
        if (bytes.len != 9 and bytes.len != long) return error.Storage;
        const kind = kindOf(bytes[0]) orelse return error.Storage;
        const size = std.mem.readInt(u64, bytes[1..9], .little);
        if (bytes.len == 9) return .{ .kind = kind, .size = size };
        // The long form adds a byte of flags, then the permission bits and the modification
        // time, each present when its flag is set.
        comptime assert(long == 22);
        const flags = bytes[9];
        if (flags > 3) return error.Storage;
        const mode = std.mem.readInt(u32, bytes[10..14], .little);
        if (mode > 0o7777) return error.Storage;
        const mtime = std.mem.readInt(i64, bytes[14..22], .little);
        return .{
            .kind = kind,
            .size = size,
            .mode = if (flags & 1 != 0) mode else null,
            .mtime = if (flags & 2 != 0) mtime else null,
        };
    }

    // The kind byte of a list entry or a stat: 0 file, 1 directory, 2 symbolic link.
    fn kindOf(byte: u8) ?Filesystem.Kind {
        return switch (byte) {
            0 => .file,
            1 => .directory,
            2 => .link,
            else => null,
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

    fn fetch(context: ?*anyopaque, url: []const u8, headers: []const u8, out: *std.Io.Writer) Filesystem.Failure!u16 {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.fetch, url, headers, &sink);
        const bytes = sink.bytes.items;
        if (bytes.len < 2) return error.Storage;
        out.writeAll(bytes[2..]) catch return error.Storage;
        return std.mem.readInt(u16, bytes[0..2], .little);
    }

    fn version(context: ?*anyopaque, out: *std.Io.Writer) Filesystem.Failure!void {
        const self = of(context);
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        try self.invoke(abi.backend_op.version, "/", "", &sink);
        out.writeAll(sink.bytes.items) catch return error.Storage;
    }

    fn liveCode(code: u32) sdk.live.Error!void {
        return switch (code) {
            abi.backend.ok => {},
            abi.backend.not_found => error.NotFound,
            abi.backend.denied => error.Denied,
            abi.backend.conflict => error.Conflict,
            abi.backend.fenced => error.Fenced,
            abi.backend.uncertain => error.Uncertain,
            abi.backend.limit => error.Limit,
            abi.backend.invalid => error.Invalid,
            abi.backend.unsupported => error.Unsupported,
            else => error.Unavailable,
        };
    }

    // One worker call. Its reply lands in `arena`.
    fn work(self: *Remote, arena: Allocator, op: u32, path: []const u8, arg: []const u8) sdk.live.Error![]u8 {
        var sink: Sink = .{ .gpa = self.gpa };
        defer sink.bytes.deinit(self.gpa);
        const code = self.askHost(op, path, arg, &sink) catch |err| return switch (err) {
            error.Pending => error.Pending,
            error.Storage => error.Unavailable,
        };
        try liveCode(code);
        return arena.dupe(u8, sink.bytes.items);
    }

    // A binding crosses as its four parts in declaration order, each ending in a zero byte.
    fn binding(context: ?*anyopaque, arena: Allocator) sdk.live.Error!sdk.live.Binding {
        var rest = try of(context).work(arena, abi.backend_op.binding, "/", "");
        var result: sdk.live.Binding = undefined;
        inline for (@typeInfo(sdk.live.Binding).@"struct".field_names) |name| {
            const end = std.mem.findScalar(u8, rest, 0) orelse return error.Invalid;
            @field(result, name) = rest[0..end];
            rest = rest[end + 1 ..];
        }
        if (rest.len != 0) return error.Invalid;
        return result;
    }

    // A claim's argument is read and write as one byte each, the cap as a little-endian u32,
    // then the expected binding as `binding` replies with it, or nothing for none.
    fn claim(context: ?*anyopaque, expected_binding: ?sdk.live.Binding, grants: sdk.live.Grants) sdk.live.Error!u32 {
        const self = of(context);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var arg: std.Io.Writer.Allocating = .init(arena.allocator());
        const w = &arg.writer;
        w.writeByte(@intFromBool(grants.read)) catch return error.OutOfMemory;
        w.writeByte(@intFromBool(grants.write)) catch return error.OutOfMemory;
        w.writeInt(u32, grants.max_bytes, .little) catch return error.OutOfMemory;
        if (expected_binding) |expected| inline for (@typeInfo(sdk.live.Binding).@"struct".field_names) |name| {
            w.writeAll(@field(expected, name)) catch return error.OutOfMemory;
            w.writeByte(0) catch return error.OutOfMemory;
        };
        const reply = try self.work(arena.allocator(), abi.backend_op.claim, "/", arg.written());
        if (reply.len != 4) return error.Invalid;
        return std.mem.readInt(u32, reply[0..4], .little);
    }

    // An effect's argument is the epoch, the operation, the expected revision (0 for none) and
    // the ID's length as little-endian u32s, then the ID, then the bytes.
    fn execute(context: ?*anyopaque, arena: Allocator, epoch: u32, request: sdk.live.Request) sdk.live.Error!sdk.live.Reply {
        const self = of(context);
        var arg: std.Io.Writer.Allocating = .init(arena);
        const w = &arg.writer;
        const words = [_]u32{ epoch, @backingInt(request.op), request.expected_revision orelse 0, @intCast(request.id.len) };
        for (words) |word| w.writeInt(u32, word, .little) catch return error.OutOfMemory;
        w.writeAll(request.id) catch return error.OutOfMemory;
        w.writeAll(request.bytes) catch return error.OutOfMemory;
        const reply = try self.work(arena, abi.backend_op.execute, request.path, arg.written());
        if (reply.len < 4) return error.Invalid;
        return .{ .revision = std.mem.readInt(u32, reply[0..4], .little), .bytes = reply[4..] };
    }
};
