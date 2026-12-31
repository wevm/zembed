//! What one runtime shares with the library: its callbacks, the lock that gives each run its
//! turn, the live views, and the host work that answers later.
//!
//! The library routes a session's events through the job that steps, so `enter` lets one
//! thread at a time step, spawn or settle. File calls take the library's own lock. A callback
//! that calls the same runtime from inside such a call reaches the library, which refuses it as
//! `Busy`.
const std = @import("std");
const core = @import("core.zig");
const json = @import("json.zig");
const live = @import("live.zig");
const zembed = @import("root.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Runtime = zembed.Runtime;
const Filesystem = Runtime.Filesystem;

/// The storage behind an fs tool's `backend` or one of its mounts.
pub const Place = union(enum) {
    backend: Filesystem.Backend,
    github: *zembed.github.GitHub,
    worker: live.Worker,
};

/// A drive that waits, which a close, a revocation or the end of a run wakes.
pub const Waiter = struct {
    node: std.DoublyLinkedList.Node = .{},
    wake: Io.Event = .unset,
};

// A backend request that answered `Pending`, as the library sent it.
const Load = struct { op: u32, path: []const u8, arg: []const u8 };

/// A view by its slot. A copy outlives the view: a retired slot refuses it as `Closed`.
pub const Link = struct {
    shared: *Shared,
    index: u32,
    generation: u64 = 0,

    /// The view of a synchronous action, which the library does not name.
    pub fn none(shared: *Shared) Link {
        return .{ .shared = shared, .index = std.math.maxInt(u32) };
    }

    /// The library's handle, which stays valid until `release`.
    pub fn acquire(self: Link) error{Closed}!*c.zembed_runtime {
        const shared = self.shared;
        if (self.index == 0) return shared.raw.?;
        shared.state.lockUncancelable(shared.io);
        defer shared.state.unlock(shared.io);
        if (self.index >= shared.slots.items.len) return error.Closed;
        const slot = &shared.slots.items[self.index];
        if (slot.generation != self.generation or slot.raw == null) return error.Closed;
        slot.users += 1;
        return slot.raw.?;
    }

    pub fn release(self: Link) void {
        const shared = self.shared;
        if (self.index == 0) return;
        shared.state.lockUncancelable(shared.io);
        defer shared.state.unlock(shared.io);
        const slot = &shared.slots.items[self.index];
        assert(slot.users > 0);
        slot.users -= 1;
        slot.settle();
    }
};

const Slot = struct {
    raw: ?*c.zembed_runtime = null,
    /// Counts the views the slot held, so a stale link never reaches a later one.
    generation: u64 = 0,
    parent: u32 = 0,
    /// Calls that use the handle now.
    users: u32 = 0,
    retired: bool = false,

    fn settle(slot: *Slot) void {
        if (!slot.retired or slot.users != 0) return;
        c.zembed_runtime_release(slot.raw);
        slot.raw = null;
        slot.retired = false;
    }
};

pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    /// Capabilities, places and names, until deinit.
    arena: Arena,
    raw: ?*c.zembed_runtime = null,
    clock: ?zembed.Clock = null,
    random: ?zembed.Random = null,
    /// Every custom action by its `tool.action` name.
    actions: std.StringHashMapUnmanaged(Runtime.Action) = .empty,
    network: ?Runtime.Network = null,
    /// The JavaScript tool's host, which sessions start from.
    hook: zembed.Host = .{ .actions = true },
    restore_memory_bytes: ?u64 = null,
    places: []const Place = &.{},
    /// The last synchronous answer, which the library reads before the next call.
    reply: std.ArrayList(u8) = .empty,
    /// Gives one thread at a time the runtime's jobs.
    steps: Io.Mutex = .init,
    /// The thread that holds `steps`, or 0.
    holder: std.atomic.Value(u64) = .init(0),
    /// Gives one thread at a time the host's storage.
    storage: Io.Mutex = .init,
    /// Advances on a close, a revocation and the end of each job, which wake every waiter.
    generation: std.atomic.Value(u64) = .init(0),
    /// Set once the owner closed the runtime.
    closed: std.atomic.Value(bool) = .init(false),
    /// Guards the fields below.
    state: Io.Mutex = .init,
    waiters: std.DoublyLinkedList = .{},
    slots: std.ArrayList(Slot) = .empty,
    /// Each path a file call returned once, borrowed by callers until deinit.
    paths: std.StringHashMapUnmanaged(void) = .empty,
    loads: std.ArrayList(Load) = .empty,

    pub fn destroy(self: *Shared) void {
        const gpa = self.gpa;
        for (self.slots.items) |*slot| {
            assert(slot.users == 0);
            if (slot.raw) |raw| c.zembed_runtime_release(raw);
        }
        if (self.raw) |raw| c.zembed_runtime_release(raw);
        self.slots.deinit(gpa);
        self.reply.deinit(gpa);
        var paths = self.paths.keyIterator();
        while (paths.next()) |name| gpa.free(name.*);
        self.paths.deinit(gpa);
        for (self.loads.items) |load| self.drop(load);
        self.loads.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Takes the runtime's jobs for this thread, or returns false inside a callback of this
    /// thread's own call. Pass the result to `leave`.
    pub fn enter(self: *Shared) bool {
        const me = std.Thread.getCurrentId();
        if (self.holder.load(.acquire) == me) return false;
        self.steps.lockUncancelable(self.io);
        self.holder.store(me, .release);
        return true;
    }

    pub fn leave(self: *Shared, entered: bool) void {
        if (!entered) return;
        self.holder.store(0, .release);
        self.steps.unlock(self.io);
    }

    /// Wakes every waiting drive, so its next step sees a close or an expired view.
    pub fn wake(self: *Shared) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        var node = self.waiters.first;
        while (node) |item| : (node = item.next) {
            const waiter: *Waiter = @alignCast(@fieldParentPtr("node", item));
            waiter.wake.set(self.io);
        }
    }

    pub fn attach(self: *Shared, waiter: *Waiter) void {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        self.waiters.append(&waiter.node);
    }

    pub fn detach(self: *Shared, waiter: *Waiter) void {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        self.waiters.remove(&waiter.node);
    }

    /// Keeps a view handle, which this runtime releases. A view of an action retires with it.
    pub fn adopt(self: *Shared, raw: *c.zembed_runtime, parent: u32) Allocator.Error!Link {
        errdefer c.zembed_runtime_release(raw);
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        // Slot 0 stands for the owner, whose handle no slot releases.
        if (self.slots.items.len == 0) try self.slots.append(self.gpa, .{});
        const index = for (self.slots.items[1..], 1..) |slot, i| {
            if (slot.raw == null) break i;
        } else index: {
            try self.slots.append(self.gpa, .{});
            break :index self.slots.items.len - 1;
        };
        const slot = &self.slots.items[index];
        slot.* = .{ .raw = raw, .generation = slot.generation + 1, .parent = parent };
        return .{ .shared = self, .index = @intCast(index), .generation = slot.generation };
    }

    /// Ends an action's view and every view made from it.
    pub fn retire(self: *Shared, link: Link) void {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        assert(link.index != 0);
        for (self.slots.items, 0..) |*slot, i| {
            if (slot.raw == null or slot.retired) continue;
            var at: u32 = @intCast(i);
            while (at != link.index and at != 0) at = self.slots.items[at].parent;
            if (at == link.index and i != link.index) slot.retired = true;
        }
        self.slots.items[link.index].retired = true;
        for (self.slots.items) |*slot| {
            if (!slot.retired) continue;
            // The generation moves on now, so no link reaches the slot while a call ends.
            slot.generation += 1;
            slot.settle();
        }
    }

    /// The runtime's copy of `path`, which lives until deinit.
    pub fn path(self: *Shared, name: []const u8) Allocator.Error![]const u8 {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        const entry = try self.paths.getOrPut(self.gpa, name);
        if (entry.found_existing) return entry.key_ptr.*;
        errdefer self.paths.removeByPtr(entry.key_ptr);
        entry.key_ptr.* = try self.gpa.dupe(u8, name);
        return entry.key_ptr.*;
    }

    fn drop(self: *Shared, load: Load) void {
        self.gpa.free(load.path);
        self.gpa.free(load.arg);
    }

    /// Asks the host again for each answer it owes and passes the answers on. A request that
    /// still waits stays.
    pub fn reload(self: *Shared) Allocator.Error!void {
        if (self.places.len == 0) return;
        self.storage.lockUncancelable(self.io);
        defer self.storage.unlock(self.io);
        var i: usize = 0;
        while (i < self.loads.items.len) {
            const load = self.loads.items[i];
            var out: Io.Writer.Allocating = .init(self.gpa);
            defer out.deinit();
            const code = self.ask(load.op, load.path, load.arg, &out.writer);
            if (code == c.ZEMBED_BACKEND_PENDING) {
                i += 1;
                continue;
            }
            // A request the library no longer awaits drops its answer.
            _ = c.zembed_backend_answer(self.raw, load.op, core.str(load.path), core.str(load.arg), code, core.str(out.written()));
            self.drop(self.loads.orderedRemove(i));
        }
    }

    // Runs one storage request on its place and returns the library's code for the outcome.
    fn ask(self: *Shared, tagged: u32, path_: []const u8, arg: []const u8, out: *Io.Writer) u32 {
        const place = tagged >> 8;
        if (place >= self.places.len) return c.ZEMBED_BACKEND_STORAGE;
        const op = tagged & 0xff;
        const result: anyerror!void = switch (self.places[place]) { // tidy: callback
            .backend => |backend| storageCall(self.gpa, backend, op, path_, arg, out),
            .github => |repo| fetch(self.gpa, repo.fetcher, path_, arg, out),
            .worker => |worker| worker: {
                var arena: Arena = .init(self.gpa);
                defer arena.deinit();
                break :worker live.answer(worker, op, path_, arg, arena.allocator(), out);
            },
        };
        result catch |err| return core.reply(err);
        return c.ZEMBED_BACKEND_OK;
    }

    // Notes a request the host answers later, once.
    fn owe(self: *Shared, op: u32, path_: []const u8, arg: []const u8) Allocator.Error!void {
        for (self.loads.items) |load| {
            if (load.op == op and std.mem.eql(u8, load.path, path_) and std.mem.eql(u8, load.arg, arg)) return;
        }
        try self.loads.ensureUnusedCapacity(self.gpa, 1);
        const owned = try self.gpa.dupe(u8, path_);
        errdefer self.gpa.free(owned);
        self.loads.appendAssumeCapacity(.{ .op = op, .path = owned, .arg = try self.gpa.dupe(u8, arg) });
    }
};

// A read of GitHub: the reply is the status in two bytes, then the body.
fn fetch(gpa: Allocator, fetcher: zembed.github.Fetcher, url: []const u8, headers: []const u8, out: *Io.Writer) !void {
    var body: Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const status = try fetcher.get(fetcher.context, url, headers, &body.writer);
    try out.writeInt(u16, status, .little);
    try out.writeAll(body.written());
}

// One request to a host's own storage.
fn storageCall(gpa: Allocator, backend: Filesystem.Backend, op: u32, tagged: []const u8, arg: []const u8, out: *Io.Writer) !void {
    const context = backend.context;
    // A change's path ends with a zero byte and the operation ID of the call that makes it.
    const path, const operation = std.mem.cutScalar(u8, tagged, 0) orelse .{ tagged, "" };
    switch (op) {
        c.ZEMBED_BACKEND_OP_READ => return backend.read(context, path, out),
        c.ZEMBED_BACKEND_OP_LIST => {
            var entries: Filesystem.Entries = .{ .gpa = gpa };
            defer entries.deinit();
            try backend.list(context, path, &entries);
            for (entries.items.items) |entry| {
                try out.writeByte(@backingInt(entry.kind));
                try out.writeAll(entry.name);
                try out.writeByte(0);
            }
            return;
        },
        c.ZEMBED_BACKEND_OP_STAT => return writeStat(try backend.stat(context, path), out),
        c.ZEMBED_BACKEND_OP_VERSION => return (backend.version orelse return error.NotFound)(context, out),
        else => {},
    }
    if (backend.operation) |hook| hook(context, operation);
    switch (op) {
        c.ZEMBED_BACKEND_OP_WRITE => return (backend.write orelse return error.Denied)(context, path, arg),
        c.ZEMBED_BACKEND_OP_MKDIR => return (backend.mkdir orelse return error.Denied)(context, path),
        c.ZEMBED_BACKEND_OP_REMOVE => return (backend.remove orelse return error.Denied)(context, path),
        c.ZEMBED_BACKEND_OP_RENAME => return (backend.rename orelse return error.Denied)(context, path, arg),
        else => return error.Storage,
    }
}

// The short form holds the kind and size. The long one adds flags, the mode and the time.
fn writeStat(stat: Filesystem.Stat, out: *Io.Writer) Io.Writer.Error!void {
    try out.writeByte(@backingInt(stat.kind));
    try out.writeInt(u64, stat.size, .little);
    if (stat.mode == null and stat.mtime == null) return;
    try out.writeByte(@as(u8, @intFromBool(stat.mode != null)) | @as(u8, @intFromBool(stat.mtime != null)) << 1);
    try out.writeInt(u32, stat.mode orelse 0, .little);
    try out.writeInt(i64, stat.mtime orelse 0, .little);
}

fn of(context: ?*anyopaque) *Shared {
    return @ptrCast(@alignCast(context.?));
}

/// The callbacks this runtime needs. The library copies the struct and keeps `shared`.
pub fn callbacks(shared: *Shared, sync: bool, files: []const c.zembed_str) c.zembed_host {
    return .{
        .size = @sizeOf(c.zembed_host),
        .context = shared,
        .wall = if (shared.clock != null) wall else null,
        .monotonic = if (shared.clock != null) monotonic else null,
        .number = if (shared.random) |random| (if (random.number != null) number else null) else null,
        .bytes = if (shared.random != null) randomBytes else null,
        .sync_tool = if (sync) syncTool else null,
        .backend = if (shared.places.len != 0) serve else null,
        .files = files.ptr,
        .files_len = @intCast(files.len),
    };
}

fn wall(context: ?*anyopaque) callconv(.c) f64 {
    const clock = of(context).clock.?;
    return clock.wall(clock.context);
}

fn monotonic(context: ?*anyopaque) callconv(.c) f64 {
    const clock = of(context).clock.?;
    return clock.monotonic(clock.context);
}

fn number(context: ?*anyopaque) callconv(.c) f64 {
    const random = of(context).random.?;
    return random.number.?(random.context);
}

fn randomBytes(context: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) bool {
    const random = of(context).random.?;
    return random.bytes(random.context, if (len == 0) &.{} else out[0..len]);
}

// A synchronous action answers while the guest waits inside the library's call.
fn syncTool(context: ?*anyopaque, name: c.zembed_str, input: c.zembed_str, out: [*c]c.zembed_str) callconv(.c) i32 {
    const shared = of(context);
    var arena: Arena = .init(shared.gpa);
    defer arena.deinit();
    const failed: i32 = 2;
    const action = shared.actions.get(core.slice(name)) orelse return failed;
    const answer = action.run(action.context, shared.io, .{
        .runtime = Runtime.View.closed(shared),
        .id = 0,
        .name = core.slice(name),
        .input = core.slice(input),
        .omitted = false,
        .allocator = arena.allocator(),
    }) catch return failed;
    const text, const code: i32 = switch (answer) {
        .value => |value| .{ value, 0 },
        .message => |message| .{ message, 1 },
    };
    if (code == 0) json.valid(arena.allocator(), text) catch return failed;
    shared.reply.clearRetainingCapacity();
    shared.reply.appendSlice(shared.gpa, text) catch return failed;
    out.* = core.str(shared.reply.items);
    return code;
}

fn serve(
    context: ?*anyopaque,
    op: u32,
    path: [*c]const u8,
    path_len: u32,
    arg: [*c]const u8,
    arg_len: u32,
    sink: ?*c.zembed_sink,
) callconv(.c) u32 {
    const shared = of(context);
    const name = core.slice(.{ .ptr = path, .len = path_len });
    const data = core.slice(.{ .ptr = arg, .len = arg_len });
    shared.storage.lockUncancelable(shared.io);
    defer shared.storage.unlock(shared.io);
    var out: Io.Writer.Allocating = .init(shared.gpa);
    defer out.deinit();
    const code = shared.ask(op, name, data, &out.writer);
    if (code == c.ZEMBED_BACKEND_PENDING) shared.owe(op, name, data) catch return c.ZEMBED_BACKEND_STORAGE;
    const reply = out.written();
    if (code != c.ZEMBED_BACKEND_OK or reply.len == 0) return code;
    const len = std.math.cast(u32, reply.len) orelse return c.ZEMBED_BACKEND_STORAGE;
    const room = c.zembed_sink_reserve(sink, len);
    if (room == null) return c.ZEMBED_BACKEND_STORAGE;
    @memcpy(room[0..len], reply);
    return code;
}
