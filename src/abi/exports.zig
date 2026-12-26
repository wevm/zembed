//! The runtime core's C ABI (specs/core/006-host-abi), declared in include/zembed.h. Each
//! export translates JSON and handles onto the Zig SDK and never decides a rule itself.
//! Hosts drive runs, turns and cells by step and settle, so no export blocks on host work.
const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("sdk");
const abi = @import("abi");
const wire = @import("wire.zig");
const backend = @import("backend.zig");
const config = @import("config");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// A recycled cell keeps its compiled modules on Wasm too, as the native core always does.
/// The JavaScript package's core recycles nothing, so it keeps none.
pub const reuse_modules = !config.js_host;
pub const host_blocks = config.host_blocks;
pub const cache_init = config.cache_init;
/// The library recycles cells on its write marks without comparing the whole realm.
pub const trust_recycle = true;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;
const Runtime = sdk.Runtime;
// A single-threaded wasm build has no thread-safe allocator and needs none. Small allocations
// stay in the core even when the host supplies blocks: a call into the host per allocation
// slowed Nanocode's reused store row by 10%.
const gpa = if (builtin.single_threaded or freestanding) std.heap.wasm_allocator else std.heap.smp_allocator;
const freestanding = builtin.os.tag == .freestanding;
// Replies that hosts free through `zembed_free`. A native reply past 32 KiB is a page mapping
// of its own, so a file read of 64 KiB paid a map, a fault per page and an unmap, half of
// Rust's read time. `Spare` keeps one freed mapping for the next reply of the same pages.
const reply_gpa: std.mem.Allocator = if (builtin.single_threaded or freestanding) gpa else .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = Spare.alloc,
        .resize = Spare.resize,
        .remap = Spare.remap,
        .free = Spare.free,
    },
};

/// One freed reply mapping of at most 1 MiB, which the next reply of the same page count
/// takes. The mapping's first word holds its length while it waits.
const Spare = struct {
    var slot: std.atomic.Value(usize) = .init(0);
    /// Below this, `smp_allocator` serves replies from slabs without a mapping.
    const least = 32 << 10;
    const most = 1 << 20;

    fn pages(len: usize) usize {
        return std.mem.alignForward(usize, len, std.heap.pageSize());
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        if (len > least and len <= most and alignment == .@"1") {
            const address = slot.swap(0, .acq_rel);
            if (address != 0) {
                const ptr: [*]u8 = @ptrFromInt(address);
                const held = std.mem.readInt(usize, ptr[0..@sizeOf(usize)], .little);
                assert(held > least);
                if (pages(held) == pages(len)) return ptr;
                gpa.rawFree(ptr[0..held], .@"1", ret);
            }
        }
        return gpa.rawAlloc(len, alignment, ret);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        return gpa.rawResize(memory, alignment, len, ret);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        return gpa.rawRemap(memory, alignment, len, ret);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        if (memory.len > least and memory.len <= most and alignment == .@"1") {
            std.mem.writeInt(usize, memory[0..@sizeOf(usize)], memory.len, .little);
            const old = slot.swap(@intFromPtr(memory.ptr), .acq_rel);
            if (old == 0) return;
            const ptr: [*]u8 = @ptrFromInt(old);
            const held = std.mem.readInt(usize, ptr[0..@sizeOf(usize)], .little);
            assert(held > least);
            return gpa.rawFree(ptr[0..held], .@"1", ret);
        }
        gpa.rawFree(memory, alignment, ret);
    }
};
// A freestanding build has no threads, files or clock of its own, so it runs on `Plain`.
const Threads = if (freestanding) Plain else Io.Threaded;

/// The `Io` of a freestanding build: one thread, no cancelation, and the embedder's clock and
/// entropy. The embedder links `zembed_wall_ms`, `zembed_monotonic_ms` and `zembed_seed`.
const Plain = struct {
    extern fn zembed_wall_ms() f64;
    extern fn zembed_monotonic_ms() f64;
    extern fn zembed_seed() u64;

    const vtable: Io.VTable = vtable: {
        var table = Io.failing.vtable.*;
        table.checkCancel = checkCancel;
        table.recancel = recancel;
        table.swapCancelProtection = swapCancelProtection;
        table.random = random;
        table.now = now;
        break :vtable table;
    };

    fn init(_: Allocator, _: anytype) Plain {
        return .{};
    }

    fn deinit(_: *Plain) void {}

    fn io(_: *Plain) Io {
        return .{ .userdata = null, .vtable = &vtable };
    }

    fn checkCancel(_: ?*anyopaque) Io.Cancelable!void {}

    fn recancel(_: ?*anyopaque) void {}

    fn swapCancelProtection(_: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        return new;
    }

    fn random(_: ?*anyopaque, buffer: []u8) void {
        var rest = buffer;
        while (rest.len != 0) {
            const word = std.mem.toBytes(zembed_seed());
            const n = @min(rest.len, word.len);
            @memcpy(rest[0..n], word[0..n]);
            rest = rest[n..];
        }
    }

    fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        const ms = if (clock == .real) zembed_wall_ms() else zembed_monotonic_ms();
        return .{ .nanoseconds = @intFromFloat(@max(0, ms) * std.time.ns_per_ms) };
    }
};

/// Bytes the caller lends for one call.
const Str = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    fn slice(self: Str) []const u8 {
        const ptr = self.ptr orelse return "";
        return ptr[0..self.len];
    }

    fn of(bytes: []const u8) Str {
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }
};

/// Bytes the core allocated for the caller.
const Buf = extern struct { ptr: ?[*]u8, len: usize };

const Host = extern struct {
    size: u32,
    context: ?*anyopaque,
    wall: ?*const fn (?*anyopaque) callconv(.c) f64,
    monotonic: ?*const fn (?*anyopaque) callconv(.c) f64,
    number: ?*const fn (?*anyopaque) callconv(.c) f64,
    bytes: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) bool,
    sync_tool: ?*const fn (?*anyopaque, Str, Str, *Str) callconv(.c) i32,
    /// Serves an fs tool created with `backend`. See `src/abi/backend.zig`.
    backend: ?backend.Call,
    /// The bytes of each file the options name by `slot`, read only during the create call.
    files: ?[*]const Str,
    files_len: u32,
};

/// The status of an error, by its name in the contract's table.
fn status(err: anytype) i32 {
    const name = @errorName(err);
    inline for (abi.statuses, 0..) |item, code| {
        if (std.mem.eql(u8, item, name)) return code;
    }
    return comptime index("Other");
}

/// The status of a cell call's error. A cell names each limit it refuses `InvalidLimit`, so
/// no SDK reads a cell's `Limit` apart from a runtime's.
fn cellStatus(err: anytype) i32 {
    return cellCode(status(err));
}

// One copy for every error set, so the mapping adds no code per call site.
fn cellCode(code: i32) i32 {
    assert(code >= 0);
    assert(code < abi.statuses.len);
    if (code == comptime index("Limit")) return comptime index("InvalidLimit");
    return code;
}

fn index(comptime name: []const u8) i32 {
    inline for (abi.statuses, 0..) |item, code| {
        if (comptime std.mem.eql(u8, item, name)) return code;
    }
    @compileError("no status " ++ name);
}

// One runtime: its I/O, the parsed options its slices borrow, and the host's callbacks.
const Box = struct {
    threaded: Threads,
    arena: Arena,
    runtime: Runtime,
    host: Host,
    /// The job whose step runs now. Session events reach it through the JavaScript hook.
    sink: ?*Job = null,
    /// A host callback runs inside a core call on this box. Every call on the box that could
    /// run guest code or change a cell returns `Busy` on that thread until it returns.
    calling: backend.Guard = .{},
    /// The host's file storage, one per backend, in the arena. Each keeps a pending call's
    /// answers on the heap.
    remotes: std.ArrayList(*backend.Remote) = .empty,
    /// The GitHub repositories the core serves, each fetching through one of `remotes`.
    repos: std.ArrayList(*sdk.github.GitHub) = .empty,
    /// The page spans of the last read a JavaScript host made through `zembed_wasm_fs_read`.
    runs: Runtime.Files.Runs = .{ .gpa = gpa },
    /// Live view handles. Each holds the box until released.
    views: u32 = 0,
    released: bool = false,
};

/// A runtime or one of its views. The owner handle holds the box.
const Handle = struct {
    box: *Box,
    view: ?Runtime.View,

    fn scoped(self: *const Handle) Runtime.Scoped {
        if (self.view) |view| return view.js;
        return self.box.runtime.js.scoped;
    }

    fn files(self: *const Handle) Runtime.Files {
        if (self.view) |view| return view.fs;
        return self.box.runtime.fs;
    }

    fn shell(self: *const Handle) Runtime.Shell {
        if (self.view) |view| return view.sh;
        return self.box.runtime.sh;
    }

    fn python(self: *const Handle) Runtime.Python {
        if (self.view) |view| return view.py;
        return self.box.runtime.py;
    }
};

/// A session and the turn that borrows it. A turn of `zembed_session_exec` holds the session
/// until its job goes, and a manual turn until it ends. Abandoning a manual turn at a pause or
/// wait, or a close, refuses every later call as `Closed`.
const Session = struct {
    box: *Box,
    session: sdk.Session,
    turn: ?*Job = null,
    closed: bool = false,

    /// The status that refuses a call on the session, or null when the session is free. A
    /// manual turn that ended returns the session, and its job stays the host's.
    fn refusal(self: *Session) ?i32 {
        if (self.closed) return comptime index("Closed");
        const job = self.turn orelse return null;
        assert(job.session == self);
        if (job.kind == .turn and self.session.current() == null) {
            job.session = null;
            self.turn = null;
            return null;
        }
        return comptime index("Busy");
    }

    /// Lends the session to the turn `job` runs.
    fn lend(self: *Session, job: *Job) void {
        assert(self.turn == null);
        assert(job.session == null);
        self.turn = job;
        job.session = self;
    }
};

// A run, a turn or a cell, with the events its steps gathered for the host.
const Job = struct {
    box: *Box,
    arena: Arena,
    kind: union(enum) { steps: *sdk.Steps, cell: sdk.Cell, turn: sdk.Turn, invoke: Invoke, script: Runtime.Stepping },
    /// A shell or Python run, whose result is the cell's value.
    exec: bool = false,
    events: Io.Writer.Allocating,
    count: u32 = 0,
    /// The last step stopped at `idle`, so `zembed_job_state` reports that pass with its
    /// events until the next call changes the cell.
    idle: bool = false,
    cursor: ?sdk.Cell.Cursor = null,
    /// The result the `done` step wrote, which every later step repeats.
    result: ?[]const u8 = null,
    /// The session this turn borrows until the job goes or the turn ends.
    session: ?*Session = null,

    fn cell(job: *Job) sdk.Error!*sdk.Cell {
        return switch (job.kind) {
            .steps, .invoke, .script => error.NotPaused,
            .cell => |*c| c,
            .turn => |t| t.cell(),
        };
    }
};

// An admitted invoke: one tool work item, then the handler's answer.
const Invoke = struct {
    pending: *Runtime.Invoking,
    reported: bool = false,
    answer: ?sdk.Answer = null,
};

fn give(bytes: []u8, out: *Buf) i32 {
    out.* = .{ .ptr = bytes.ptr, .len = bytes.len };
    return 0;
}

fn written(writer: *Io.Writer.Allocating, out: *Buf) i32 {
    const bytes = writer.toOwnedSlice() catch return comptime index("OutOfMemory");
    return give(bytes, out);
}

// Every host refuses a snapshot past the shared bound, as the cell process does.
fn snapshotted(writer: *Io.Writer.Allocating, out: *Buf) i32 {
    if (writer.written().len > abi.bounds.max_snapshot_bytes) return comptime index("Limit");
    return written(writer, out);
}

export fn zembed_free(buf: Buf) void {
    const ptr = buf.ptr orelse return;
    if (buf.len == 0) return;
    // Every reply is bytes from `gpa`, which the host already copied. A raw free skips the
    // safe modes' fill of the whole reply.
    reply_gpa.rawFree(ptr[0..buf.len], .@"1", @returnAddress());
}

fn wallOf(context: ?*anyopaque) f64 {
    const box: *Box = @ptrCast(@alignCast(context.?));
    const was = box.calling.enter();
    defer box.calling.leave(was);
    return box.host.wall.?(box.host.context);
}

fn monotonicOf(context: ?*anyopaque) f64 {
    const box: *Box = @ptrCast(@alignCast(context.?));
    const was = box.calling.enter();
    defer box.calling.leave(was);
    return box.host.monotonic.?(box.host.context);
}

fn numberOf(context: ?*anyopaque) f64 {
    const box: *Box = @ptrCast(@alignCast(context.?));
    const was = box.calling.enter();
    defer box.calling.leave(was);
    return box.host.number.?(box.host.context);
}

fn bytesOf(context: ?*anyopaque, out: []u8) bool {
    const box: *Box = @ptrCast(@alignCast(context.?));
    const was = box.calling.enter();
    defer box.calling.leave(was);
    return box.host.bytes.?(box.host.context, out.ptr, out.len);
}

// A synchronous action calls the host during the guest's step. Other actions never run here:
// the core reports them as work.
fn runAction(context: ?*anyopaque, _: Io, call: sdk.Invocation) Io.Cancelable!sdk.Answer {
    const action: *wire.Action = @ptrCast(@alignCast(context.?));
    const box: *Box = @ptrCast(@alignCast(action.owner.?));
    const answer = box.host.sync_tool orelse return .{ .message = "Unsupported" };
    var reply: Str = .{ .ptr = null, .len = 0 };
    const was = box.calling.enter();
    const code = answer(box.host.context, .of(action.qualified), .of(call.input), &reply);
    box.calling.leave(was);
    // Code 2 is a failure without a message, whose text the core writes for every SDK.
    if (code != 0 and code != 1) return .{ .message = "Tool failed" };
    const text = call.allocator.dupe(u8, reply.slice()) catch return .{ .message = "Tool failed" };
    assert(code >= 0);
    assert(code <= 1);
    if (code == 1) return .{ .message = text };
    return .{ .value = text };
}

fn unreachableSend(_: ?*anyopaque, _: Io, _: Runtime.Network.Hop) Io.Cancelable!Runtime.Network.Reply {
    return .{ .message = "Unsupported" };
}

// The JavaScript hook delivers session events to the job that steps now.
fn sessionEvent(context: ?*anyopaque, event: sdk.Event) Io.Cancelable!void {
    const box: *Box = @ptrCast(@alignCast(context.?));
    const job = box.sink orelse return;
    record(job, event);
}

fn runEvent(context: ?*anyopaque, event: sdk.Event) Io.Cancelable!void {
    record(@ptrCast(@alignCast(context.?)), event);
}

fn record(job: *Job, event: sdk.Event) void {
    const out = &job.events.writer;
    if (job.count != 0) out.writeByte(',') catch return;
    wire.writeEvent(out, event) catch return;
    job.count += 1;
}

export fn zembed_runtime_create(options: Str, host: ?*const Host, out: *?*Handle) i32 {
    return zembed_runtime_open(options, host, null, out);
}

/// Creates or restores a runtime whose private files persist in `store`. The host releases
/// the store only after every runtime on it.
export fn zembed_runtime_open(options: Str, host: ?*const Host, store: ?*sdk.Runtime.Store, out: *?*Handle) i32 {
    out.* = null;
    const box = gpa.create(Box) catch return comptime index("OutOfMemory");
    box.* = .{
        .threaded = .init(gpa, .{}),
        .arena = .init(gpa),
        .runtime = undefined,
        .host = std.mem.zeroes(Host),
    };
    // A host built against an older header passes a shorter struct, whose missing fields
    // read as null.
    if (host) |h| {
        const known = @min(h.size, @sizeOf(Host));
        @memcpy(std.mem.asBytes(&box.host)[0..known], std.mem.asBytes(h)[0..known]);
    }
    const created = create(box, options.slice(), store) catch |err| {
        dropArena(box);
        box.threaded.deinit();
        gpa.destroy(box);
        return status(err);
    };
    box.runtime = created;
    box.host.files = null;
    box.host.files_len = 0;
    const handle = gpa.create(Handle) catch {
        box.runtime.deinit();
        dropArena(box);
        box.threaded.deinit();
        gpa.destroy(box);
        return comptime index("OutOfMemory");
    };
    handle.* = .{ .box = box, .view = null };
    out.* = handle;
    return 0;
}

// The host's file storage at one index, which the volume borrows while the box lives.
fn remoteOf(owner: *anyopaque, place: u32) wire.BackendError!sdk.Runtime.Filesystem.Backend {
    const box: *Box = @ptrCast(@alignCast(owner));
    const remote = try remoteAt(box, place);
    return remote.backend();
}

// The worker of a live mount at one index, which the host's backend callback answers.
fn workerOf(owner: *anyopaque, place: u32) wire.BackendError!sdk.live.Worker {
    const box: *Box = @ptrCast(@alignCast(owner));
    const remote = try remoteAt(box, place);
    return remote.worker();
}

// A GitHub repository the core serves at one index. Its host only fetches.
fn githubOf(owner: *anyopaque, place: u32, options: sdk.github.Options) wire.BackendError!sdk.Runtime.Filesystem.Backend {
    const box: *Box = @ptrCast(@alignCast(owner));
    const remote = try remoteAt(box, place);
    const arena = box.arena.allocator();
    try box.repos.ensureUnusedCapacity(arena, 1);
    const repo = try arena.create(sdk.github.GitHub);
    repo.* = try sdk.github.GitHub.init(gpa, options, remote.fetcher());
    box.repos.appendAssumeCapacity(repo);
    return repo.backend();
}

fn remoteAt(box: *Box, place: u32) wire.BackendError!*backend.Remote {
    const call = box.host.backend orelse return error.Unsupported;
    if (place >= 1 << 24) return error.Unsupported;
    const arena = box.arena.allocator();
    try box.remotes.ensureUnusedCapacity(arena, 1);
    const remote = try arena.create(backend.Remote);
    remote.* = .{
        .gpa = gpa,
        .context = box.host.context,
        .call = call,
        .index = place,
        .guard = &box.calling,
    };
    box.remotes.appendAssumeCapacity(remote);
    return remote;
}

// Frees the arena, the answers each remote still holds and each repository's blobs.
fn dropArena(box: *Box) void {
    for (box.repos.items) |repo| repo.deinit();
    for (box.remotes.items) |remote| remote.deinit();
    box.runs.spans.deinit(gpa);
    box.arena.deinit();
}

fn create(box: *Box, text: []const u8, store: ?*sdk.Runtime.Store) !Runtime {
    const arena = box.arena.allocator();
    // The runtime copies each locale file, so the decoded files go when create returns.
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    const parsed = try wire.parseCreate(arena, scratch.allocator(), text, .{
        .owner = box,
        .run = runAction,
        .send = unreachableSend,
        .on_event = sessionEvent,
        .backend = if (box.host.backend != null) remoteOf else null,
        .github = if (box.host.backend != null) githubOf else null,
        .worker = if (box.host.backend != null) workerOf else null,
        .slots = try slotsOf(arena, box.host),
    });
    var options = parsed.create;
    options.store = store;
    if (box.host.wall != null and box.host.monotonic != null)
        options.clock = .{ .context = box, .wall = wallOf, .monotonic = monotonicOf };
    if (box.host.bytes != null) options.random = .{
        .context = box,
        .number = if (box.host.number != null) numberOf else null,
        .bytes = bytesOf,
    };
    const io = box.threaded.io();
    if (parsed.lite) {
        if (parsed.restore) return Runtime.restoreLite(gpa, io, options);
        return Runtime.createLite(gpa, io, options);
    }
    if (parsed.restore) return Runtime.restore(gpa, io, options);
    return Runtime.create(gpa, io, options);
}

// The host's file slots as slices, which point at its bytes in place.
fn slotsOf(arena: Allocator, host: Host) ![]const []const u8 {
    const files = host.files orelse return &.{};
    const slots = try arena.alloc([]const u8, host.files_len);
    for (files[0..host.files_len], slots) |file, *slot| slot.* = file.slice();
    assert(slots.len == host.files_len);
    return slots;
}

fn retire(box: *Box) void {
    if (!box.released or box.views != 0) return;
    box.runtime.deinit();
    dropArena(box);
    box.threaded.deinit();
    gpa.destroy(box);
}

export fn zembed_runtime_release(handle: *Handle) void {
    const box = handle.box;
    if (handle.view == null) {
        box.released = true;
    } else box.views -= 1;
    gpa.destroy(handle);
    retire(box);
}

export fn zembed_runtime_close(handle: *Handle) void {
    handle.box.runtime.close();
}

export fn zembed_runtime_revoke(handle: *Handle) void {
    const view = handle.view orelse return handle.box.runtime.close();
    view.revoke();
}

fn viewHandle(box: *Box, view: Runtime.View) error{OutOfMemory}!*Handle {
    const handle = try gpa.create(Handle);
    handle.* = .{ .box = box, .view = view };
    box.views += 1;
    return handle;
}

export fn zembed_runtime_scope(handle: *Handle, options: Str, out: *?*Handle) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const box = handle.box;
    // A scope's slices live as long as the runtime, as the owner's arena keeps them.
    const scope = wire.parseScope(box.arena.allocator(), options.slice()) catch |err| return status(err);
    const view = (if (handle.view) |v| v.scope(scope) else box.runtime.scope(scope)) catch |err|
        return status(err);
    out.* = viewHandle(box, view) catch return comptime index("OutOfMemory");
    return 0;
}

/// Grows the reply of the backend call that lent `sink` by `len` bytes for the host to fill.
/// Returns null when the reply would pass 1 GiB or memory runs out.
export fn zembed_sink_reserve(sink: *backend.Sink, len: u32) ?[*]u8 {
    return sink.reserve(len);
}

/// Opens a store under a 32-byte key. A null path keeps files in this process, and a path
/// opens SQLite in a core built with `-Dsqlite`. A null key draws one from the clock-free
/// entropy of a temporary I/O instance.
export fn zembed_store_open(path: ?[*:0]const u8, key: ?*const [32]u8, out: *?*sdk.Runtime.Store) i32 {
    out.* = null;
    var secret: [32]u8 = undefined;
    if (key) |k| secret = k.* else {
        var threaded: Threads = .init(gpa, .{});
        defer threaded.deinit();
        threaded.io().random(&secret);
    }
    const opened = if (path) |p| opened: {
        if (!config.sqlite) return comptime index("Unsupported");
        break :opened sdk.stores.sqlite(std.mem.span(p), secret);
    } else sdk.stores.memoryWithKey(gpa, secret);
    var value = opened catch |err| return status(err);
    const store = gpa.create(sdk.Runtime.Store) catch {
        value.deinit();
        return comptime index("OutOfMemory");
    };
    store.* = value;
    out.* = store;
    return 0;
}

/// A store that keeps private files in this process. Each store starts empty.
export fn zembed_store_memory(out: *?*sdk.Runtime.Store) i32 {
    out.* = null;
    const store = gpa.create(sdk.Runtime.Store) catch return comptime index("OutOfMemory");
    var threaded: Threads = .init(gpa, .{});
    defer threaded.deinit();
    store.* = sdk.stores.memory(gpa, threaded.io()) catch {
        gpa.destroy(store);
        return comptime index("OutOfMemory");
    };
    out.* = store;
    return 0;
}

export fn zembed_store_release(store: *sdk.Runtime.Store) void {
    store.deinit();
    gpa.destroy(store);
}

/// Writes the view's effective grants in the TypeScript SDK's `Capabilities` shape.
export fn zembed_runtime_capabilities(handle: *Handle, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    const caps = if (handle.view) |v| v.capabilities else handle.box.runtime.capabilities;
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    caps.write(&writer.writer) catch return comptime index("OutOfMemory");
    return written(&writer, out);
}

export fn zembed_runtime_declarations(handle: *Handle, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    const text = (if (handle.view) |v| v.declarations(gpa) else handle.box.runtime.declarations(gpa)) catch
        return comptime index("OutOfMemory");
    return give(text, out);
}

export fn zembed_runtime_fs(handle: *Handle, action: Str, input: Str, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    handle.files().hostCall(gpa, action.slice(), input.slice(), &writer.writer) catch |err|
        return status(err);
    return written(&writer, out);
}

/// The owner's network receipts. `uncertain` writes the lost hops as a JSON array, and
/// `reconcile` settles one from `{id, reply}`, where `reply` is `{status, body, location?}`
/// with a base64 body, or null when the request never left. A view refuses with `Denied`.
export fn zembed_runtime_net(handle: *Handle, action: Str, input: Str, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    if (handle.view != null) return comptime index("Denied");
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const net = handle.box.runtime.net;
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    if (std.mem.eql(u8, action.slice(), "uncertain")) {
        const list = net.uncertain(scratch) catch |err| return status(err);
        std.json.Stringify.value(list, .{ .emit_null_optional_fields = false }, &writer.writer) catch
            return comptime index("OutOfMemory");
        return written(&writer, out);
    }
    if (!std.mem.eql(u8, action.slice(), "reconcile")) return comptime index("Unsupported");
    const Json = struct {
        id: []const u8,
        reply: ?struct { status: u16, body: []const u8 = "", location: ?[]const u8 = null },
    };
    const json = std.json.parseFromSliceLeaky(Json, scratch, input.slice(), .{}) catch
        return comptime index("InvalidJson");
    const reply: ?Runtime.Net.Reply = if (json.reply) |r| .{
        .status = r.status,
        .location = r.location,
        .body = wire.decode(scratch, r.body) catch return comptime index("InvalidJson"),
    } else null;
    net.reconcile(json.id, reply) catch |err| return status(err);
    return written(&writer, out);
}

export fn zembed_runtime_fs_bytes(handle: *Handle, action: Str, input: Str, data: Str, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    // A read replies with the file's bytes alone, which the volume copies into the reply.
    if (std.mem.eql(u8, action.slice(), "readFile") and data.slice().len == 0) {
        const bytes = handle.files().hostRead(reply_gpa, input.slice()) catch |err| return status(err);
        return give(bytes, out);
    }
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    handle.files().hostBytes(gpa, action.slice(), input.slice(), data.slice(), &writer.writer) catch |err|
        return status(err);
    return written(&writer, out);
}

/// A binary write's outcome: `status` 0 for committed and 1 for a conflict, then the new
/// version and the path the volume wrote.
const Commit = extern struct {
    status: u32,
    revision: u32,
    incarnation: [16]u8,
    path_len: u32,
    path: [abi.bounds.max_path]u8,
};

/// A binary `stat`. `type` is 0 for a file, 1 for a directory and 2 for a symbolic link.
const Stat = extern struct {
    atime_ms: f64,
    mtime_ms: f64,
    ctime_ms: f64,
    birthtime_ms: f64,
    size: u32,
    type: u32,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
};

fn outputOf(reserve: ?*const Runtime.Files.Reserve) Runtime.Files.Sink {
    return if (reserve) |r| .{ .reserve = r } else .borrow;
}

/// Reads at most `length` bytes of `path` from `offset`, with no JSON. With a reservation the
/// core copies the bytes into the host's allocation. Without one, `out` borrows the volume's
/// bytes until the next call on the runtime, which only a single-threaded host can rely on.
export fn zembed_runtime_fs_read(
    handle: *Handle,
    path: Str,
    offset: u64,
    length: u32,
    reserve: ?*const Runtime.Files.Reserve,
    out: *Str,
) i32 {
    out.* = .{ .ptr = null, .len = 0 };
    const data = handle.files().readWindow(.{
        .path = path.slice(),
        .offset = offset,
        .length = length,
        .output = outputOf(reserve),
    }) catch |err| return status(err);
    assert(data.len <= length);
    out.* = Str.of(data);
    return 0;
}

/// Writes `data` to `path` with no JSON. `mode` 0 creates or replaces, 1 only creates, 2 only
/// replaces, and 3 appends.
export fn zembed_runtime_fs_write(handle: *Handle, mode: u32, path: Str, data: Str, out: *Commit) i32 {
    if (mode > 3) return comptime index("Invalid");
    const files = handle.files();
    const result = (if (mode == 3)
        files.appendFile(.{ .path = path.slice(), .data = data.slice() })
    else
        files.writeFile(.{
            .path = path.slice(),
            .data = data.slice(),
            .mode = switch (mode) {
                0 => .upsert,
                1 => .create,
                else => .replace,
            },
        })) catch |err| return status(err);
    return commit(result, out);
}

// Writes a binary write's outcome into `out`.
fn commit(result: Runtime.Files.Commit, out: *Commit) i32 {
    out.status = @backingInt(std.meta.activeTag(result));
    out.path_len = 0;
    const committed = switch (result) {
        .committed => |c| c,
        else => return 0,
    };
    const target = committed.paths[0];
    assert(target.len <= out.path.len);
    out.revision = committed.version.revision;
    out.incarnation = committed.version.machine;
    out.path_len = @intCast(target.len);
    @memcpy(out.path[0..target.len], target);
    return 0;
}

/// Describes `path` with no JSON, following a final symbolic link when `follow` is 1.
export fn zembed_runtime_fs_stat(handle: *Handle, path: Str, follow: u32, out: *Stat) i32 {
    if (follow > 1) return comptime index("Invalid");
    const files = handle.files();
    const options: Runtime.Files.Path = .{ .path = path.slice() };
    const stat = (if (follow == 1) files.stat(options) else files.lstat(options)) catch |err|
        return status(err);
    out.* = .{
        .atime_ms = stat.atime_ms,
        .mtime_ms = stat.mtime_ms,
        .ctime_ms = stat.ctime_ms,
        .birthtime_ms = stat.birthtime_ms,
        .size = stat.size,
        .type = @backingInt(stat.type),
        .mode = stat.mode,
        .nlink = stat.nlink,
        .uid = stat.uid,
        .gid = stat.gid,
    };
    return 0;
}

/// Lists a directory's names with no JSON, in byte order and each after a zero byte but the
/// first, into `out` as `zembed_runtime_fs_read` returns bytes. A name that is not UTF-8
/// fails with `InvalidText`, as `readdir` does.
export fn zembed_runtime_fs_readdir(
    handle: *Handle,
    path: Str,
    reserve: ?*const Runtime.Files.Reserve,
    out: *Str,
) i32 {
    out.* = .{ .ptr = null, .len = 0 };
    const names = handle.files().names(path.slice(), outputOf(reserve)) catch |err|
        return status(err);
    if (!std.unicode.utf8ValidateSlice(names)) return comptime index("InvalidText");
    out.* = Str.of(names);
    return 0;
}

/// A job the host drives with `zembed_job_step`. Its result is `{exitCode, stderr, stdout}`.
/// A read of an unloaded lazy file reports a `load`, a call of one of the view's tools a
/// `tool`, and a request a `fetch`. The run continues once it settles. Otherwise each step runs
/// one slice and reports `slice` until the end. A close between steps ends the job with `Closed`.
export fn zembed_runtime_sh(handle: *Handle, source: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const job = newJob(handle.box) catch return comptime index("OutOfMemory");
    const started = handle.shell().start(source.slice()) catch |err| {
        dropJob(job);
        return status(err);
    };
    if (started) |cell| {
        job.kind = .{ .cell = cell };
        job.exec = true;
    } else {
        job.kind = .{ .script = handle.shell().begin(source.slice()) catch |err| {
            dropJob(job);
            return status(err);
        } };
    }
    out.* = job;
    return 0;
}

/// The options of `zembed_runtime_sh_inspect` and `zembed_runtime_py`. One type, since each
/// type `std.json` parses is its own code in the wasm modules.
const ScriptJson = struct {
    argv: []const []const u8 = &.{},
    exec: bool = false,
    hostCommands: []const []const u8 = &.{},
    stdin: []const u8 = "",

    fn parse(arena: std.mem.Allocator, text: []const u8) !ScriptJson {
        if (text.len == 0) return .{};
        return std.json.parseFromSliceLeaky(ScriptJson, arena, text, .{ .ignore_unknown_fields = true });
    }
};

/// Writes the JSON report of each command `source` can run on the view, without running any.
/// `options` is `{"exec":bool,"hostCommands":[string]}` with both fields optional, or empty.
export fn zembed_runtime_sh_inspect(handle: *Handle, source: Str, options: Str, out: *Buf) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const parsed = ScriptJson.parse(arena.allocator(), options.slice()) catch
        return comptime index("InvalidJson");
    var inspection = handle.shell().inspect(source.slice(), .{
        .exec = parsed.exec,
        .host_commands = parsed.hostCommands,
    }) catch |err|
        return status(err);
    defer inspection.deinit();
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    inspection.report.write(&writer.writer) catch return comptime index("OutOfMemory");
    return written(&writer, out);
}

/// `options` is `{"stdin":string,"argv":[string]}` with both fields optional, or empty. The
/// job runs as `zembed_runtime_sh` describes.
export fn zembed_runtime_py(handle: *Handle, source: Str, options: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const job = newJob(handle.box) catch return comptime index("OutOfMemory");
    const parsed = ScriptJson.parse(job.arena.allocator(), options.slice()) catch {
        dropJob(job);
        return comptime index("InvalidJson");
    };
    const input: Runtime.Python.Input = .{ .stdin = parsed.stdin, .argv = parsed.argv };
    const started = handle.python().start(source.slice(), input) catch |err| {
        dropJob(job);
        return status(err);
    };
    if (started) |cell| {
        job.kind = .{ .cell = cell };
        job.exec = true;
    } else {
        job.kind = .{ .script = handle.python().begin(source.slice(), input) catch |err| {
            dropJob(job);
            return status(err);
        } };
    }
    out.* = job;
    return 0;
}

fn streamsJson(job: *Job, code: u8, stdout: []const u8, stderr: []const u8) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(job.arena.allocator(), .{
        .exitCode = code,
        .stderr = stderr,
        .stdout = stdout,
    }, .{});
}

fn newJob(box: *Box) error{OutOfMemory}!*Job {
    const job = try gpa.create(Job);
    job.* = .{ .box = box, .arena = .init(gpa), .kind = undefined, .events = .init(gpa) };
    return job;
}

fn dropJob(job: *Job) void {
    job.events.deinit();
    job.arena.deinit();
    gpa.destroy(job);
}

export fn zembed_runtime_exec(handle: *Handle, source: Str, options: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const job = newJob(handle.box) catch return comptime index("OutOfMemory");
    var exec = wire.parseExec(job.arena.allocator(), options.slice()) catch |err| {
        dropJob(job);
        return status(err);
    };
    exec.on_event = runEvent;
    exec.event_context = job;
    const steps = handle.scoped().begin(source.slice(), exec) catch |err| {
        dropJob(job);
        return status(err);
    };
    job.kind = .{ .steps = steps };
    out.* = job;
    return 0;
}

export fn zembed_runtime_spawn(handle: *Handle, source: Str, options: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    return spawnJob(handle, source, options, null, out);
}

/// Spawns as `zembed_runtime_spawn` and consumes `previous`, a finished cell of the same
/// runtime. The new cell takes its memory when its limits and image match.
export fn zembed_runtime_spawn_reusing(handle: *Handle, source: Str, options: Str, previous: ?*Job, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    return spawnJob(handle, source, options, previous, out);
}

fn spawnJob(handle: *Handle, source: Str, options: Str, previous: ?*Job, out: *?*Job) i32 {
    out.* = null;
    const box = handle.box;
    // Only a plain cell of this runtime can lend its memory. Any other job closes as usual.
    const old: ?*sdk.Cell = if (previous) |p| switch (p.kind) {
        .cell => |*c| if (p.box == box) c else null,
        else => null,
    } else null;
    defer if (previous) |p| {
        // A handed-over cell belongs to the spawn now, so only the job's own buffers remain.
        if (old != null) dropJob(p) else zembed_job_release(p);
    };
    if (handle.view != null) {
        if (old) |c| c.deinit();
        return comptime index("Unsupported");
    }
    const job = newJob(box) catch {
        if (old) |c| c.deinit();
        return comptime index("OutOfMemory");
    };
    const cell = wire.spawn(&box.runtime, job.arena.allocator(), source.slice(), options.slice(), old) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    job.kind = .{ .cell = cell };
    out.* = job;
    return 0;
}

export fn zembed_runtime_restore(handle: *Handle, snapshot: Str, options: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const box = handle.box;
    if (handle.view != null) return comptime index("Unsupported");
    const job = newJob(box) catch return comptime index("OutOfMemory");
    const limits = wire.parseRestore(job.arena.allocator(), options.slice()) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    const cell = box.runtime.js.restoreWith(snapshot.slice(), limits) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    job.kind = .{ .cell = cell };
    out.* = job;
    return 0;
}

export fn zembed_runtime_restore_checkpoint(
    handle: *Handle,
    language: Str,
    bytes: Str,
    replies: Str,
    out: *?*Job,
) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    if (handle.view != null) return comptime index("Unsupported");
    const lang = std.meta.stringToEnum(wire.Language, language.slice()) orelse
        return comptime index("Unsupported");
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const queued = wire.deliveries(arena.allocator(), replies.slice()) catch |err|
        return cellStatus(err);
    const job = newJob(handle.box) catch return comptime index("OutOfMemory");
    const runtime = &handle.box.runtime;
    const cell = switch (lang) {
        .js => runtime.js.restoreCheckpoint(bytes.slice(), queued),
        .sh => runtime.sh.restoreCheckpoint(bytes.slice(), queued),
        .py => runtime.py.restoreCheckpoint(bytes.slice(), queued),
    } catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    job.kind = .{ .cell = cell };
    out.* = job;
    return 0;
}

export fn zembed_session_create(handle: *Handle, options: Str, out: *?*Session) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const box = handle.box;
    if (handle.view != null) return comptime index("Unsupported");
    const parsed = wire.parseSession(box.arena.allocator(), options.slice()) catch |err|
        return cellStatus(err);
    const session = gpa.create(Session) catch return comptime index("OutOfMemory");
    session.* = .{ .box = box, .session = box.runtime.js.session.create(parsed) catch |err| {
        gpa.destroy(session);
        return cellStatus(err);
    } };
    out.* = session;
    return 0;
}

export fn zembed_session_restore(handle: *Handle, snapshot: Str, options: Str, out: *?*Session) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const box = handle.box;
    if (handle.view != null) return comptime index("Unsupported");
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    const limits = wire.parseRestore(scratch.allocator(), options.slice()) catch |err|
        return cellStatus(err);
    const session = gpa.create(Session) catch return comptime index("OutOfMemory");
    session.* = .{ .box = box, .session = box.runtime.js.session.restoreWith(snapshot.slice(), limits) catch |err| {
        gpa.destroy(session);
        return cellStatus(err);
    } };
    out.* = session;
    return 0;
}

export fn zembed_session_release(session: *Session) void {
    // A turn's job may outlive the session, and its release then finds no session.
    if (session.turn) |job| job.session = null;
    session.session.deinit();
    gpa.destroy(session);
}

/// Refuses every later call on the session as `Closed`, or returns `Busy` while a turn holds
/// it. A manual turn that ended no longer holds it. Closing twice succeeds.
export fn zembed_session_close(session: *Session) i32 {
    if (session.box.calling.held()) return comptime index("Busy");
    if (session.refusal()) |code| if (code != comptime index("Closed")) return code;
    session.closed = true;
    assert(session.turn == null);
    return 0;
}

export fn zembed_session_snapshot(session: *Session, out: *Buf) i32 {
    if (session.box.calling.held()) return comptime index("Busy");
    // A session writes its active manual turn, so only a close refuses here.
    if (session.closed) return comptime index("Closed");
    // The SDK reports every refusal as a failed write, so name the session's state first.
    const inner = &session.session;
    if (inner.cell.view.shared.closed.isSet()) return comptime index("Closed");
    if (inner.unavailable) return comptime index("SessionUnavailable");
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    inner.snapshot(&writer.writer) catch return comptime index("SessionUnavailable");
    return snapshotted(&writer, out);
}

/// Claims the manual turn a restored session holds at a pause or wait, or returns NotPaused.
export fn zembed_session_current(session: *Session, out: *?*Job) i32 {
    if (session.box.calling.held()) return comptime index("Busy");
    out.* = null;
    if (session.refusal()) |code| return code;
    const turn = session.session.current() orelse return comptime index("NotPaused");
    const job = newJob(session.box) catch return comptime index("OutOfMemory");
    job.kind = .{ .turn = turn };
    session.lend(job);
    out.* = job;
    return 0;
}

export fn zembed_session_exec(session: *Session, source: Str, options: Str, out: *?*Job) i32 {
    if (session.box.calling.held()) return comptime index("Busy");
    out.* = null;
    if (session.refusal()) |code| return code;
    const job = newJob(session.box) catch return comptime index("OutOfMemory");
    const turn = wire.parseTurn(job.arena.allocator(), options.slice()) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    session.box.sink = job;
    defer session.box.sink = null;
    const steps = session.session.begin(source.slice(), turn) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    job.kind = .{ .steps = steps };
    session.lend(job);
    out.* = job;
    return 0;
}

export fn zembed_session_spawn(session: *Session, source: Str, options: Str, out: *?*Job) i32 {
    if (session.box.calling.held()) return comptime index("Busy");
    out.* = null;
    if (session.refusal()) |code| return code;
    const job = newJob(session.box) catch return comptime index("OutOfMemory");
    const turn = wire.parseTurn(job.arena.allocator(), options.slice()) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    const spawned = session.session.spawn(source.slice(), turn) catch |err| {
        dropJob(job);
        return cellStatus(err);
    };
    job.kind = .{ .turn = spawned };
    // A turn that ends during its first pass never holds the session.
    if (session.session.current() != null) session.lend(job);
    out.* = job;
    return 0;
}

/// Starts `invoke` on a view. The first step reports the handler as tool work with token 1,
/// and the step after its settle reports `{"value":...}` or `{"message":...}` as the result.
export fn zembed_runtime_invoke(handle: *Handle, name: Str, input: Str, out: *?*Job) i32 {
    if (handle.box.calling.held()) return comptime index("Busy");
    out.* = null;
    const job = newJob(handle.box) catch return comptime index("OutOfMemory");
    // The host frees its strings when this returns, and the work item reports them later.
    const arena = job.arena.allocator();
    const owned_name = arena.dupe(u8, name.slice()) catch {
        dropJob(job);
        return comptime index("OutOfMemory");
    };
    const text = arena.dupe(u8, input.slice()) catch {
        dropJob(job);
        return comptime index("OutOfMemory");
    };
    const options: Runtime.Invoke = .{ .name = owned_name, .input = if (text.len == 0) null else text };
    const admitted = if (handle.view) |view| Runtime.Invoking.begin(view, options) else handle.box.runtime.invoking(options);
    const pending = admitted catch |err| {
        dropJob(job);
        return status(err);
    };
    job.kind = .{ .invoke = .{ .pending = pending } };
    // A synchronous action answers during the call, as it does for a guest.
    if (pending.sync) {
        const handler = pending.handler;
        const shared = pending.policy.shared;
        const answer = handler.run(handler.context, shared.io, pending.invocation) catch {
            zembed_job_release(job);
            return comptime index("Canceled");
        };
        // The action answers from the runtime's allocator. The job's arena keeps the copy.
        switch (answer) {
            inline else => |reply, tag| {
                defer shared.allocator.free(reply);
                const kept = arena.dupe(u8, reply) catch {
                    zembed_job_release(job);
                    return comptime index("OutOfMemory");
                };
                job.kind.invoke.answer = @unionInit(sdk.Answer, @tagName(tag), kept);
            },
        }
    }
    out.* = job;
    return 0;
}

export fn zembed_job_release(job: *Job) void {
    if (job.session) |session| {
        assert(session.turn == job);
        // A manual turn abandoned at a pause or wait leaves its realm mid-turn.
        if (job.kind == .turn and session.session.current() != null) session.closed = true;
        session.turn = null;
    }
    switch (job.kind) {
        .invoke => |invoke| invoke.pending.deinit(),
        .steps => |steps| steps.deinit(),
        .cell => |*cell| cell.deinit(),
        .turn => |*turn| turn.deinit(),
        .script => |*script| script.deinit(),
    }
    dropJob(job);
}

export fn zembed_job_step(job: *Job, out: *Buf) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    job.box.sink = job;
    defer job.box.sink = null;
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    step(job, &writer.writer) catch |err| return switch (job.kind) {
        .cell, .turn => cellStatus(err),
        .steps, .invoke, .script => status(err),
    };
    return written(&writer, out);
}

fn stepInvoke(job: *Job, out: *Io.Writer) !void {
    const invoke = &job.kind.invoke;
    if (job.result) |result| return writeDone(out, result);
    const answer = invoke.answer orelse {
        // A revocation, a close or the expiry of the calling view ends the wait.
        if (invoke.pending.closed()) return error.Closed;
        try out.writeAll("{\"progress\":\"waiting\",\"work\":[");
        if (!invoke.reported) {
            invoke.reported = true;
            try writeWork(job, out, .{ .token = 1, .kind = .{ .tool = .{ .action = invoke.pending.handler, .invocation = invoke.pending.invocation } } });
        }
        return out.writeAll("],\"events\":[]}");
    };
    const final = try invoke.pending.finish(answer);
    const arena = job.arena.allocator();
    const result = switch (final) {
        .value => |value| try arena.print("{{\"value\":{s}}}", .{value}),
        .message => |message| try arena.print("{{\"message\":{f}}}", .{std.json.fmt(message, .{})}),
    };
    job.result = result;
    return writeDone(out, result);
}

fn writeDone(out: *Io.Writer, result: []const u8) !void {
    try out.print("{{\"progress\":\"done\",\"work\":[],\"events\":[],\"result\":{s}}}", .{result});
}

// A script with no journal runs one slice per step, so the host keeps control between them.
fn stepScript(job: *Job, out: *Io.Writer) !void {
    if (job.result) |result| return writeDone(out, result);
    var execution = try job.kind.script.step() orelse
        return out.writeAll("{\"progress\":\"slice\",\"work\":[],\"events\":[]}");
    defer execution.deinit();
    job.result = try streamsJson(job, execution.exit_code, execution.stdout, execution.stderr);
    return writeDone(out, job.result.?);
}

fn step(job: *Job, out: *Io.Writer) !void {
    job.idle = false;
    job.cursor = null;
    if (job.kind == .invoke) return stepInvoke(job, out);
    if (job.kind == .script) return stepScript(job, out);
    if (job.result) |result| return writeDone(out, result);
    const progress, const work = switch (job.kind) {
        .steps => |steps| .{ try steps.step(), steps.work() },
        else => progress: {
            const cell = try job.cell();
            break :progress .{ try cell.advance(), cell.work() };
        },
    };
    try out.print("{{\"progress\":\"{t}\",\"work\":[", .{progress});
    for (work, 0..) |item, i| {
        if (i != 0) try out.writeByte(',');
        try writeWork(job, out, item);
    }
    switch (job.kind) {
        .steps => |steps| steps.take(),
        else => (try job.cell()).take(),
    }
    try out.writeAll("],\"events\":[");
    try out.writeAll(job.events.written());
    job.events.clearRetainingCapacity();
    job.count = 0;
    try out.writeByte(']');
    // The runtime answers every call of a shell or Python run, so it never idles.
    if (progress == .idle and job.exec) return error.Unsupported;
    if (progress == .idle and job.kind != .steps) {
        job.idle = true;
        try out.writeAll(",\"state\":");
        try wire.writeState(out, (try job.cell()).pass(), try job.cell(), null, false);
    }
    if (progress == .done) {
        var result = Io.Writer.Allocating.init(job.arena.allocator());
        switch (job.kind) {
            .steps => |steps| try steps.writeResult(&result.writer),
            else => if (job.exec) {
                const cell = try job.cell();
                const streams = cell.streams orelse return cell.refusal();
                try result.writer.writeAll(try streamsJson(job, streams.status, streams.stdout, streams.stderr));
            } else try (try job.cell()).writeResult(&result.writer),
        }
        job.result = result.written();
        try out.print(",\"result\":{s}", .{job.result.?});
    }
    try out.writeByte('}');
}

fn writeWork(job: *Job, out: *Io.Writer, item: Runtime.Work) !void {
    try out.print("{{\"token\":{d},", .{item.token});
    switch (item.kind) {
        .timer => |delay| try out.print("\"type\":\"timer\",\"delayMs\":{d}}}", .{delay}),
        .fetch => |url| try out.print("\"type\":\"fetch\",\"url\":{f}}}", .{std.json.fmt(url, .{})}),
        .load => try out.writeAll("\"type\":\"load\"}"),
        .tool => |call| {
            const view = try viewHandle(job.box, call.invocation.runtime);
            try out.print("\"type\":\"tool\",\"id\":{d},\"name\":{f},\"input\":{s},", .{
                call.invocation.id,
                std.json.fmt(call.invocation.name, .{}),
                call.invocation.input,
            });
            try out.print("\"omitted\":{},\"operationId\":{f},\"view\":{d}}}", .{
                call.invocation.omitted,
                std.json.fmt(call.invocation.operation_id, .{}),
                @intFromPtr(view),
            });
        },
    }
}

export fn zembed_job_settle(job: *Job, token: u64, reply: Str) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    job.box.sink = job;
    defer job.box.sink = null;
    const answer = wire.parseReply(job.arena.allocator(), gpa, reply.slice()) catch |err| return status(err);
    switch (job.kind) {
        .steps => |steps| steps.settle(token, answer) catch |err| return status(err),
        .invoke => |*invoke| {
            if (token != 1 or invoke.answer != null or answer != .answer) return 0;
            invoke.answer = answer.answer;
        },
        else => {
            const cell = job.cell() catch |err| return status(err);
            cell.settleWork(token, answer) catch |err| return status(err);
        },
    }
    return 0;
}

/// Cancels a run of `zembed_runtime_exec` or `zembed_session_exec`. The next step reports the
/// core's cancelled result, and a settle after it changes nothing. A run that already ended
/// keeps its result. Another job refuses as `Unsupported`, and its host stops driving it.
export fn zembed_job_cancel(job: *Job) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    const steps = switch (job.kind) {
        .steps => |steps| steps,
        .invoke, .cell, .turn, .script => return comptime index("Unsupported"),
    };
    steps.cancel();
    assert(job.kind == .steps);
    return 0;
}

/// Writes the result the `done` step reported, or fails with `NotPaused` before it.
export fn zembed_job_result(job: *Job, out: *Buf) i32 {
    const result = job.result orelse return comptime index("NotPaused");
    const bytes = gpa.dupe(u8, result) catch return comptime index("OutOfMemory");
    return give(bytes, out);
}

/// Writes the cell's state: the last `idle` pass with its events, or the stop after a call.
export fn zembed_job_state(job: *Job, out: *Buf) i32 {
    return report(job, out, false);
}

export fn zembed_job_delta(job: *Job, out: *Buf) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    return report(job, out, !job.idle);
}

// Publish the cursor only after the caller owns the update. A failed write loses no edit.
fn report(job: *Job, out: *Buf, incremental: bool) i32 {
    const cell = job.cell() catch |err| return cellStatus(err);
    var cursor = job.cursor;
    var removed: ?[]const u32 = null;
    const state = if (incremental) cell.delta(&cursor, &removed) else if (job.idle) cell.pass() else cell.state();
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    wire.writeState(&writer.writer, state, cell, removed, true) catch return comptime index("OutOfMemory");
    const code = written(&writer, out);
    if (incremental and code == 0) job.cursor = cursor;
    return code;
}

fn moment(now: f64) ?f64 {
    return if (std.math.isNan(now)) null else now;
}

export fn zembed_job_resolve(job: *Job, id: u32, value: Str, now: f64) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    const cell = job.cell() catch |err| return cellStatus(err);
    job.idle = false;
    const text = value.slice();
    cell.resolve(.{ .id = id, .value = if (text.len == 0) "null" else text, .now = moment(now) }) catch |err|
        return cellStatus(err);
    return 0;
}

export fn zembed_job_reject(job: *Job, id: u32, message: Str, now: f64) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    const cell = job.cell() catch |err| return cellStatus(err);
    job.idle = false;
    cell.reject(.{ .id = id, .message = message.slice(), .now = moment(now) }) catch |err|
        return cellStatus(err);
    return 0;
}

export fn zembed_job_proceed(job: *Job) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    const cell = job.cell() catch |err| return cellStatus(err);
    job.idle = false;
    cell.proceed() catch |err| return cellStatus(err);
    return 0;
}

export fn zembed_job_checkpoint(job: *Job, out: *Buf) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    if (job.kind != .cell) return comptime index("Unsupported");
    return give(job.kind.cell.checkpoint() catch |err| return cellStatus(err), out);
}

export fn zembed_job_snapshot(job: *Job, out: *Buf) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    const cell: *sdk.Cell = switch (job.kind) {
        .steps, .invoke, .script => return comptime index("NotPaused"),
        .cell => |*cell| cell,
        .turn => |turn| turn.cell() catch return comptime index("SessionUnavailable"),
    };
    // The SDK reports every refusal as a failed write, so name the cell's state first.
    if (cell.view.shared.closed.isSet()) return comptime index("Closed");
    if (cell.loop) |loop| if (loop.broken) return comptime index("Closed");
    if (cell.current.status != .paused and cell.current.status != .waiting)
        return comptime index("NotPaused");
    // A call the host still runs would answer into a cell the snapshot no longer holds.
    if (cell.busy()) return comptime index("Busy");
    if (cell.raw == null or cell.scripts.items.len != 0) return comptime index("Unsupported");
    if (cell.loop) |loop| if (loop.machine.nodes.items.len > 1) return comptime index("Unsupported");
    cell.snapshot(&writer.writer) catch return comptime index("InvalidLimit");
    return snapshotted(&writer, out);
}

export fn zembed_job_answers(job: *Job, out: *Buf) i32 {
    if (job.box.calling.held()) return comptime index("Busy");
    const cell = job.cell() catch |err| return cellStatus(err);
    var answers = cell.takeAnswers();
    defer answers.deinit();
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    wire.writeAnswers(&writer.writer, answers.items) catch return comptime index("OutOfMemory");
    return written(&writer, out);
}

/// Keeps a backend's late answer to a request it answered `Pending`. `op` carries the
/// backend's place in bits 8 and up, as the host callback received it. An answer that no
/// pending request awaits fails with `UnknownCall`.
export fn zembed_backend_answer(handle: *Handle, op: u32, path: Str, arg: Str, code: u32, reply: Str) i32 {
    const place = op >> 8;
    const remote = for (handle.box.remotes.items) |remote| {
        if (remote.index == place) break remote;
    } else return comptime index("UnknownCall");
    remote.answer(op & 0xff, path.slice(), arg.slice(), code, reply.slice()) catch |err| return status(err);
    return 0;
}

/// One claim of a live mount, which holds its box until released.
const Live = struct { box: *Box, session: Runtime.Files.LiveSession };

/// Claims the live mount at `mount` for the view. A worker that answers later fails with
/// `Pending`, and the host retries the same call once its answers land.
export fn zembed_live_claim(handle: *Handle, mount: Str, out: *?*Live) i32 {
    out.* = null;
    const files = handle.files();
    const session = files.claim(mount.slice()) catch |err| return status(err);
    const live = gpa.create(Live) catch return comptime index("OutOfMemory");
    live.* = .{ .box = handle.box, .session = session };
    handle.box.views += 1;
    out.* = live;
    return 0;
}

export fn zembed_live_release(live: *Live) void {
    const box = live.box;
    box.views -= 1;
    gpa.destroy(live);
    retire(box);
}

/// Runs effects in order. `requests` holds each request as its operation, expected revision
/// (0 for none), ID length, path length and byte count, little-endian u32s, then its ID, path
/// and bytes. Each reply is its revision and its length as little-endian u32s, then its bytes.
/// Malformed requests fail with `Invalid` before any effect.
export fn zembed_live_execute(live: *Live, requests: Str, out: *Buf) i32 {
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var list: std.ArrayList(sdk.live.Request) = .empty;
    var rest = requests.slice();
    while (rest.len != 0) {
        if (rest.len < 20) return comptime index("Invalid");
        var words: [5]u32 = undefined;
        for (&words, 0..) |*word, i| word.* = std.mem.readInt(u32, rest[i * 4 ..][0..4], .little);
        rest = rest[20..];
        if (words[2] > rest.len or words[3] > rest.len - words[2]) return comptime index("Invalid");
        if (words[4] > rest.len - words[2] - words[3]) return comptime index("Invalid");
        const op: sdk.live.Op = switch (words[0]) {
            0 => .read,
            1 => .append,
            2 => .replace,
            else => return comptime index("Invalid"),
        };
        list.append(scratch, .{
            .op = op,
            .expected_revision = if (words[1] == 0) null else words[1],
            .id = rest[0..words[2]],
            .path = rest[words[2]..][0..words[3]],
            .bytes = rest[words[2] + words[3] ..][0..words[4]],
        }) catch return comptime index("OutOfMemory");
        rest = rest[words[2] + words[3] + words[4] ..];
    }
    const replies = live.session.bulk(scratch, list.items) catch |err| return status(err);
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    for (replies) |reply| {
        writer.writer.writeInt(u32, reply.revision, .little) catch return comptime index("OutOfMemory");
        writer.writer.writeInt(u32, @intCast(reply.bytes.len), .little) catch return comptime index("OutOfMemory");
        writer.writer.writeAll(reply.bytes) catch return comptime index("OutOfMemory");
    }
    return written(&writer, out);
}

/// A live mount worker's journal decision. Bits 0 to 4 of `flags` hold whether the binding,
/// the epoch, the request and the revision match, and whether the request appends. A record
/// past the table returns -1.
export fn zembed_live_decide(flags: u32, entry_code: u32) i32 {
    comptime for (@typeInfo(sdk.live.Action).@"enum".field_names, 0..) |name, i| {
        assert(@field(abi.live_action, name) == i);
    };
    const entry: sdk.live.Record = switch (entry_code) {
        abi.live_record.vacant => .vacant,
        abi.live_record.intent => .intent,
        abi.live_record.saved => .saved,
        else => return -1,
    };
    const action = sdk.live.decide(.{
        .binding = flags & 1 != 0,
        .epoch = flags & 2 != 0,
        .exact = flags & 4 != 0,
        .record = entry,
        .revision = flags & 8 != 0,
        .append = flags & 16 != 0,
    });
    return @backingInt(action);
}

/// Writes the libraries this build's image links as a JSON list of `lib` names.
export fn zembed_libraries(out: *Buf) i32 {
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    writeLibraries(&writer.writer) catch return comptime index("OutOfMemory");
    return written(&writer, out);
}

fn writeLibraries(out: *Io.Writer) Io.Writer.Error!void {
    try out.writeByte('[');
    var first = true;
    inline for (abi.libraries) |name| {
        const library = comptime std.meta.stringToEnum(sdk.Runtime.Library, name).?;
        if (Runtime.linked(library)) {
            if (!first) try out.writeByte(',');
            first = false;
            try out.print("\"{s}\"", .{name});
        }
    }
    try out.writeByte(']');
}

/// Writes the runtime's store id as a JSON string, or `null` without a store.
export fn zembed_runtime_id(handle: *Handle, out: *Buf) i32 {
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    std.json.Stringify.value(handle.box.runtime.id, .{}, &writer.writer) catch
        return comptime index("OutOfMemory");
    return written(&writer, out);
}

/// Writes why the runtime's last restore refused its snapshot's locales as UTF-8, such as
/// `locale fr extra`, or nothing when no locale refused it.
export fn zembed_runtime_refusal(handle: *Handle, out: *Buf) i32 {
    var writer = Io.Writer.Allocating.init(gpa);
    defer writer.deinit();
    writer.writer.writeAll(handle.box.runtime.localeRefusal()) catch return comptime index("OutOfMemory");
    return written(&writer, out);
}

/// Accepts an image that `zembed_images_build` wrote for this build's realm and library.
export fn zembed_images_check(image: Str) i32 {
    sdk.images.validate(image.slice()) catch |err| return status(err);
    return 0;
}

const BuildJson = struct { scripts: []const []const u8, memoryBytes: u64 = 64 << 20 };

/// Builds an image from a JSON list of scripts, or from `{"scripts":[...],"memoryBytes":n}`.
export fn zembed_images_build(scripts: Str, out: *Buf) i32 {
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const text = scripts.slice();
    const options: BuildJson = if (std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t\r\n"), "["))
        .{ .scripts = std.json.parseFromSliceLeaky([]const []const u8, arena.allocator(), text, .{}) catch
            return comptime index("InvalidJson") }
    else
        std.json.parseFromSliceLeaky(BuildJson, arena.allocator(), text, .{}) catch
            return comptime index("InvalidJson");
    if (options.memoryBytes < 2 << 20 or options.memoryBytes > std.math.maxInt(u32)) return comptime index("Limit");
    const list = options.scripts;
    // A failed build writes the error and the script's message, as the other SDKs report it.
    var diagnostic = Io.Writer.Allocating.init(gpa);
    defer diagnostic.deinit();
    const image = sdk.images.build(gpa, .{
        .scripts = list,
        .memory_bytes = options.memoryBytes,
        .diagnostic = &diagnostic.writer,
    }) catch |err| {
        var message = Io.Writer.Allocating.init(gpa);
        defer message.deinit();
        message.writer.print("{t}: {s}", .{ err, diagnostic.written() }) catch return comptime index("OutOfMemory");
        _ = written(&message, out);
        return comptime index("Failed");
    };
    return give(image, out);
}

comptime {
    assert(@sizeOf(Str) == 2 * @sizeOf(usize));
    assert(@sizeOf(Buf) == 2 * @sizeOf(usize));
    // TypeScript reads a setup image's library before it loads a core, at this offset.
    assert(abi.bounds.image_heap_offset == @import("js").stored_heap_offset);
    // It reads the stamp's magic and library word just before the heap.
    assert(abi.bounds.image_stamp_offset == @import("cell").stamp_offset);
    assert(abi.bounds.image_stamp_magic == @import("cell").stamp_magic);
}

// A JavaScript host passes numbers, not function pointers, so the core of a JavaScript host
// builds each `Host` from trampolines that call the imports of the module "zembed".
const js = struct {
    extern "zembed" fn host_wall(context: u32) f64;
    extern "zembed" fn host_monotonic(context: u32) f64;
    extern "zembed" fn host_number(context: u32) f64;
    extern "zembed" fn host_bytes(context: u32, ptr: [*]u8, len: usize) bool;
    extern "zembed" fn host_sync(context: u32, name: *const Str, input: *const Str, out: *Str) i32;
    extern "zembed" fn host_upload(dest: [*]u8, start: u32, len: u32) void;
    extern "zembed" fn host_backend(context: u32, op: u32, path: [*]const u8, path_len: u32, arg: [*]const u8, arg_len: u32, sink: *backend.Sink) u32;

    // The flags of `zembed_wasm_open`, one per callback the host serves.
    const flag_clock = 1;
    const flag_number = 2;
    const flag_bytes = 4;
    const flag_sync = 8;
    const flag_files = 16;

    fn number(context: ?*anyopaque) u32 {
        return @intCast(@intFromPtr(context));
    }
    fn wall(context: ?*anyopaque) callconv(.c) f64 {
        return host_wall(number(context));
    }
    fn monotonic(context: ?*anyopaque) callconv(.c) f64 {
        return host_monotonic(number(context));
    }
    fn draw(context: ?*anyopaque) callconv(.c) f64 {
        return host_number(number(context));
    }
    fn fill(context: ?*anyopaque, ptr: [*]u8, len: usize) callconv(.c) bool {
        return host_bytes(number(context), ptr, len);
    }
    fn syncTool(context: ?*anyopaque, name: Str, input: Str, out: *Str) callconv(.c) i32 {
        return host_sync(number(context), &name, &input, out);
    }
    fn serve(context: ?*anyopaque, op: u32, path: [*]const u8, path_len: u32, arg: [*]const u8, arg_len: u32, sink: *backend.Sink) callconv(.c) u32 {
        return host_backend(number(context), op, path, path_len, arg, arg_len, sink);
    }

    /// Reserves `len` bytes for a call's input. The host releases them with `zembed_dealloc`.
    /// Eight-byte alignment lets the host lay out a `Str` or `Buf` at the start.
    fn alloc(len: usize) callconv(.c) ?[*]u8 {
        const slice = gpa.alignedAlloc(u8, .@"8", @max(len, 1)) catch return null;
        return slice.ptr;
    }
    fn dealloc(ptr: [*]align(8) u8, len: usize) callconv(.c) void {
        gpa.free(ptr[0..@max(len, 1)]);
    }

    /// Opens a runtime whose callbacks call the imports with `context`, one per bit of `flags`.
    fn open(options: *const Str, files: *const Buf, context: u32, flags: u32, store: ?*sdk.Runtime.Store, out: *?*Handle) callconv(.c) i32 {
        // Context 0 reads as a null pointer, so the host numbers its runtimes from 1.
        assert(context != 0);
        assert(flags < 32);
        const host: Host = .{
            .size = @sizeOf(Host),
            .context = @ptrFromInt(context),
            .wall = if (flags & flag_clock != 0) wall else null,
            .monotonic = if (flags & flag_clock != 0) monotonic else null,
            .number = if (flags & flag_number != 0) draw else null,
            .bytes = if (flags & flag_bytes != 0) fill else null,
            .sync_tool = if (flags & flag_sync != 0) syncTool else null,
            .backend = if (flags & flag_files != 0) serve else null,
            // `files` lists the slots as `Str`s, and its length counts their bytes.
            .files = if (files.ptr) |ptr| @ptrCast(@alignCast(ptr)) else null,
            .files_len = @intCast(files.len / @sizeOf(Str)),
        };
        return zembed_runtime_open(options.*, &host, store, out);
    }

    fn upload(dest: [*]u8, start: u32, len: u32) callconv(.c) void {
        host_upload(dest, start, len);
    }

    /// Writes as `zembed_runtime_fs_write` does, with `len` bytes the host copies straight into
    /// the volume's pages through `host_upload`, so no buffer stages them. An append, mode 3,
    /// and a runtime with a store refuse it with `Unsupported`.
    fn fsWrite(handle: *Handle, mode: u32, path: *const Str, len: u32, out: *Commit) callconv(.c) i32 {
        if (mode > 3) return comptime index("Invalid");
        if (mode == 3) return comptime index("Unsupported");
        const result = handle.files().writeUpload(.{
            .path = path.slice(),
            .upload = .{ .len = len, .copy = upload },
            .mode = switch (mode) {
                0 => .upsert,
                1 => .create,
                else => .replace,
            },
        }) catch |err| return status(err);
        return commit(result, out);
    }

    /// Reads as `zembed_runtime_fs_read` does without a reservation, and lists in `out` the
    /// address and length of each span of the volume's own bytes. The host copies them before
    /// its next call, so the read copies each byte once, into the host's array.
    fn fsRead(handle: *Handle, path: *const Str, offset: u64, length: u32, out: *Buf) callconv(.c) i32 {
        out.* = .{ .ptr = null, .len = 0 };
        const runs = &handle.box.runs;
        _ = runs.only("") catch unreachable;
        _ = handle.files().readWindow(.{
            .path = path.slice(),
            .offset = offset,
            .length = length,
            .output = .{ .runs = runs },
        }) catch |err| return status(err);
        assert(runs.len <= length);
        const spans = std.mem.sliceAsBytes(runs.spans.items);
        out.* = .{ .ptr = @constCast(spans.ptr), .len = spans.len };
        return 0;
    }

    const External = @import("external.zig").External;

    /// The packer (`tools/pack.zig`) makes this the start function and removes its export. It
    /// expands the data segments, which start above the 16 MiB stack.
    fn unpack() callconv(.c) void {
        const data: [*]u8 = @ptrFromInt(16 << 20);
        @import("js").lz.unpack(data);
    }

    /// Opens a store whose tenant lives in the host. See `src/abi/external.zig`.
    fn storeExternal(key: *const [32]u8, out: *?*sdk.Runtime.Store) callconv(.c) i32 {
        out.* = null;
        const store = gpa.create(sdk.Runtime.Store) catch return comptime index("OutOfMemory");
        store.* = External.open(gpa, key.*) catch {
            gpa.destroy(store);
            return comptime index("OutOfMemory");
        };
        out.* = store;
        return 0;
    }

    /// Feeds the store's head for `id`, or its absence when `bytes` is null. A head past
    /// `max_store_head_bytes` is corrupt.
    fn storeHead(store: *sdk.Runtime.Store, id: *const Str, token: u64, bytes: ?*const Str) callconv(.c) i32 {
        const head = if (bytes) |b| b.slice() else null;
        if (id.len == 0 or (head != null and token == 0)) return comptime index("Unsupported");
        if (head) |h| if (h.len > abi.bounds.max_store_head_bytes) return comptime index("Corrupt");
        External.of(store).feedHead(id.slice(), token, head) catch |err| return status(err);
        return 0;
    }

    /// Feeds a block the host read. A read finds it by its SHA-256 digest. A block past
    /// `max_store_block_bytes` is corrupt.
    fn storeBlock(store: *sdk.Runtime.Store, data: *const Str) callconv(.c) i32 {
        if (data.len > abi.bounds.max_store_block_bytes) return comptime index("Corrupt");
        External.of(store).feedBlock(data.slice()) catch |err| return status(err);
        return 0;
    }

    /// Writes each read that refused with `Gap`: a kind byte, 0 for a block and 1 for a head,
    /// a block's 32-byte digest, then the id's length as a little-endian u32 and the id.
    /// Writes nothing without a miss. Feeding a head or block drops the misses it answers.
    fn storeMissing(store: *sdk.Runtime.Store, out: *Buf) callconv(.c) i32 {
        out.* = .{ .ptr = null, .len = 0 };
        const self = External.of(store);
        if (self.misses.items.len == 0) return 0;
        var writer = Io.Writer.Allocating.init(gpa);
        defer writer.deinit();
        for (self.misses.items) |miss| {
            const w = &writer.writer;
            w.writeByte(if (miss.digest == null) 1 else 0) catch return comptime index("OutOfMemory");
            if (miss.digest) |digest| w.writeAll(&digest) catch return comptime index("OutOfMemory");
            w.writeInt(u32, @intCast(miss.id.len), .little) catch return comptime index("OutOfMemory");
            w.writeAll(miss.id) catch return comptime index("OutOfMemory");
        }
        return written(&writer, out);
    }

    /// Writes the store IDs whose heads the owners check before each call, each as its length
    /// as a little-endian u32 and its bytes. The host feeds their heads before every call.
    fn storeHeads(handle: *Handle, out: *Buf) callconv(.c) i32 {
        out.* = .{ .ptr = null, .len = 0 };
        var arena = Arena.init(gpa);
        defer arena.deinit();
        const ids = handle.box.runtime.heads(arena.allocator()) catch return comptime index("OutOfMemory");
        var writer = Io.Writer.Allocating.init(gpa);
        defer writer.deinit();
        for (ids) |id| {
            writer.writer.writeInt(u32, @intCast(id.len), .little) catch return comptime index("OutOfMemory");
            writer.writer.writeAll(id) catch return comptime index("OutOfMemory");
        }
        return written(&writer, out);
    }

    /// Reads the machine's receipts into the cache before a named run of any view
    /// (`journal.prefetch`). Returns `Gap` while a reachable block is missing: the host feeds
    /// the misses and calls again.
    fn storePrefetch(handle: *Handle) callconv(.c) i32 {
        if (handle.box.calling.held()) return comptime index("Busy");
        handle.box.runtime.net.prefetch() catch |err| return status(err);
        return 0;
    }

    /// Moves the queued writes and exchanges to the host, which sends them in order.
    fn storeOutbox(store: *sdk.Runtime.Store, out: *Buf) callconv(.c) i32 {
        out.* = .{ .ptr = null, .len = 0 };
        const self = External.of(store);
        if (self.outbox.items.len == 0) return 0;
        const bytes = self.outbox.toOwnedSlice(gpa) catch return comptime index("OutOfMemory");
        return give(bytes, out);
    }

    /// Refuses every later call after the store refused a proposal.
    fn storeFence(store: *sdk.Runtime.Store) callconv(.c) void {
        External.of(store).fenced = true;
    }

    /// Takes the store's answer to an outbox exchange whose expected token was `expected`, as
    /// a `store_outcomes` code. A stored head returns 0. A conflict or replay of a first head
    /// returns `AlreadyExists`, and of a later head `OwnershipLost`. Any other answer returns
    /// `Uncertain`. Each refusal fences the store.
    fn storeExchanged(store: *sdk.Runtime.Store, expected: u64, outcome: u32) callconv(.c) i32 {
        const code: i32 = switch (outcome) {
            abi.store_outcome.stored => return 0,
            abi.store_outcome.conflict, abi.store_outcome.replayed => if (expected == 0)
                comptime index("AlreadyExists")
            else
                comptime index("OwnershipLost"),
            else => comptime index("Uncertain"),
        };
        External.of(store).fenced = true;
        assert(code != 0);
        return code;
    }
};

comptime {
    if (config.js_host) {
        @export(&js.unpack, .{ .name = "zcc_unpack" });
        @export(&js.alloc, .{ .name = "zembed_alloc" });
        @export(&js.dealloc, .{ .name = "zembed_dealloc" });
        @export(&js.open, .{ .name = "zembed_wasm_open" });
        @export(&js.fsWrite, .{ .name = "zembed_wasm_fs_write" });
        @export(&js.fsRead, .{ .name = "zembed_wasm_fs_read" });
        @export(&js.storeExternal, .{ .name = "zembed_store_external" });
        @export(&js.storeHead, .{ .name = "zembed_store_head" });
        @export(&js.storeBlock, .{ .name = "zembed_store_block" });
        @export(&js.storeMissing, .{ .name = "zembed_store_missing" });
        @export(&js.storeHeads, .{ .name = "zembed_store_heads" });
        @export(&js.storePrefetch, .{ .name = "zembed_store_prefetch" });
        @export(&js.storeOutbox, .{ .name = "zembed_store_outbox" });
        @export(&js.storeFence, .{ .name = "zembed_store_fence" });
        @export(&js.storeExchanged, .{ .name = "zembed_store_exchanged" });
    }
}
