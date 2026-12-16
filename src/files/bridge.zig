//! Private Rust and freestanding Wasm ABI. Hosts hold one exclusive borrow per call.
//! Rust supplies a result allocator and non-null slices, even for empty input. Only the
//! standalone Wasm module accepts a null input pointer to request a direct byte upload.
const std = @import("std");
const assert = std.debug.assert;
const abi = @import("abi");
const files = @import("files");
const storage = files.storage;
const stores = @import("sdk").stores;
const wasm = @import("builtin").cpu.arch.isWasm();
const gpa = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
// The Rust library also targets Wasm. Only the standalone module imports a byte copy.
const standalone = wasm and @import("root") == @This();
const stored = !standalone or @import("config").stored;
// The Rust library always links the shell. Only the shell image of the standalone module does.
const with_shell = !standalone or @import("config").shell;
const shell = @import("shell");
extern "zfs" fn copy(dest: [*]u8, offset: u32, len: u32) void;
// The standalone module asks its host to serve backend calls for one volume.
extern "zfs" fn backend(h: *Handle, op: u32, path: [*]const u8, path_len: u32, arg: [*]const u8, arg_len: u32, sink: *Sink) u32;

/// Host storage behind one C callback. Operation codes: 0 read, 1 write (arg is the data),
/// 2 list, 3 stat, 4 mkdir, 5 remove, 6 rename (arg is the target). A read reserves the
/// file's bytes. A list reserves each entry as a kind byte (0 file, 1 directory), the name
/// and a zero byte. A stat reserves the kind byte and a little-endian u64 size. Statuses:
/// 0 ok, 1 not found, 2 exists, 3 not a directory, 4 a directory, 5 not empty, 6 denied,
/// and any other value a storage failure.
const Call = *const fn (?*anyopaque, u32, [*]const u8, u32, [*]const u8, u32, *Sink) callconv(.c) u32;

const Sink = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *Sink) void {
        self.bytes.deinit(gpa);
    }
};

/// Grow the reply of the current backend call by `len` bytes for the host to fill.
export fn zfs_sink_reserve(sink: *Sink, len: u32) ?[*]u8 {
    if (len > files.max_file + 9 - @min(sink.bytes.items.len, files.max_file + 9)) return null;
    const start = sink.bytes.items.len;
    sink.bytes.resize(gpa, start + len) catch return null;
    return sink.bytes.items[start..].ptr;
}

const Remote = struct {
    handle: *Handle = undefined,
    context: ?*anyopaque = null,
    call: ?Call = null,

    fn invoke(self: *Remote, op: u32, path: []const u8, arg: []const u8, sink: *Sink) files.Failure!void {
        const status = if (standalone)
            backend(self.handle, op, path.ptr, @intCast(path.len), arg.ptr, @intCast(arg.len), sink)
        else
            self.call.?(self.context, op, path.ptr, @intCast(path.len), arg.ptr, @intCast(arg.len), sink);
        return switch (status) {
            abi.backend.ok => {},
            abi.backend.not_found => error.NotFound,
            abi.backend.exists => error.Exists,
            abi.backend.not_directory => error.NotDirectory,
            abi.backend.is_directory => error.IsDirectory,
            abi.backend.not_empty => error.NotEmpty,
            abi.backend.denied => error.Denied,
            else => error.Storage,
        };
    }

    fn from(context: ?*anyopaque) *Remote {
        return @ptrCast(@alignCast(context.?));
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        try from(context).invoke(abi.backend_op.read, path, "", &sink);
        out.writeAll(sink.bytes.items) catch return error.Storage;
    }

    fn write(context: ?*anyopaque, path: []const u8, data: []const u8) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        return from(context).invoke(abi.backend_op.write, path, data, &sink);
    }

    fn list(context: ?*anyopaque, path: []const u8, entries: *files.Entries) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        try from(context).invoke(abi.backend_op.list, path, "", &sink);
        var rest = sink.bytes.items;
        while (rest.len != 0) {
            if (rest[0] > 1) return error.Storage;
            const end = 1 + (std.mem.findScalar(u8, rest[1..], 0) orelse return error.Storage);
            if (end == 1) return error.Storage;
            try entries.add(rest[1..end], if (rest[0] == 0) .file else .directory);
            rest = rest[end + 1 ..];
        }
    }

    fn stat(context: ?*anyopaque, path: []const u8) files.Failure!files.Stat {
        var sink: Sink = .{};
        defer sink.deinit();
        try from(context).invoke(abi.backend_op.stat, path, "", &sink);
        const bytes = sink.bytes.items;
        if (bytes.len != 9 or bytes[0] > 1) return error.Storage;
        return .{
            .kind = if (bytes[0] == 0) .file else .directory,
            .size = std.mem.readInt(u64, bytes[1..9], .little),
        };
    }

    fn mkdir(context: ?*anyopaque, path: []const u8) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        return from(context).invoke(abi.backend_op.mkdir, path, "", &sink);
    }

    fn remove(context: ?*anyopaque, path: []const u8) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        return from(context).invoke(abi.backend_op.remove, path, "", &sink);
    }

    fn rename(context: ?*anyopaque, source: []const u8, dest: []const u8) files.Failure!void {
        var sink: Sink = .{};
        defer sink.deinit();
        return from(context).invoke(abi.backend_op.rename, source, dest, &sink);
    }
};

const Handle = struct {
    volume: files.Volume,
    owner: if (standalone) void else ?*stores.Owner = if (standalone) {} else null,
    image: if (standalone and stored) ?storage.Image else void = if (standalone and stored) null else {},
    input: std.ArrayList(u8) = .empty,
    reply: Result = .{ .status = abi.file.unsupported },
    remote: Remote = .{},
    /// The last script's output, which its reply borrows until the next script or close.
    script: if (with_shell) ?shell.Execution else void = if (with_shell) null else {},
};

const Result = extern struct {
    status: u32,
    revision: u32 = 0,
    start: u32 = 0,
    count: u32 = 0,
    whole: u32 = 0,
    len: u32 = 0,
    path_len: u32 = 0,
    data: [*]const u8 = "",
    path: [*]const u8 = "",
    /// `stat` and `lstat` metadata. The times are nanoseconds: access, modification,
    /// change and birth.
    mode: u32 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    times: [4]i64 = @splat(0),
};

export fn zfs_open() ?*Handle {
    const handle = gpa.create(Handle) catch return null;
    handle.* = .{ .volume = .init(gpa) };
    return handle;
}

// Replace the private tree with host storage at `root` before the first call.
fn attachBackend(h: *Handle, root: []const u8) u32 {
    h.remote.handle = h;
    h.volume.backend = .{
        .context = &h.remote,
        .read = Remote.read,
        .write = Remote.write,
        .list = Remote.list,
        .stat = Remote.stat,
        .mkdir = Remote.mkdir,
        .remove = Remote.remove,
        .rename = Remote.rename,
    };
    h.volume.setRoot(root) catch |err| {
        h.volume.backend = null;
        return code(err);
    };
    return 0;
}

fn nativeBackend(h: *Handle, root: [*]const u8, len: u32, context: ?*anyopaque, call: Call) callconv(.c) u32 {
    h.remote.context = context;
    h.remote.call = call;
    return attachBackend(h, root[0..len]);
}

// The host stages the root through zfs_input first.
fn wasmBackend(h: *Handle, len: u32) callconv(.c) u32 {
    if (len > h.input.items.len) return code(error.Limit);
    return attachBackend(h, h.input.items[0..len]);
}

comptime {
    if (standalone) {
        @export(&wasmBackend, .{ .name = "zfs_backend" });
    } else @export(&nativeBackend, .{ .name = "zfs_backend" });
}

export fn zfs_close(handle: *Handle) void {
    if (with_shell) if (handle.script) |*script| script.deinit();
    if (!standalone) {
        if (handle.owner) |owner| owner.deinit();
    } else if (stored) {
        if (handle.image) |*image| image.deinit();
    }
    handle.volume.deinit();
    handle.input.deinit(gpa);
    gpa.destroy(handle);
}

// The Wasm host encodes into one reusable slab. Native callers lend their own slices.
export fn zfs_input(handle: *Handle, size: u32) ?[*]u8 {
    if (size > 2 * (files.max_file + files.max_roots + files.max_path)) return null;
    handle.input.resize(gpa, size) catch return null;
    return handle.input.items.ptr;
}

export fn zfs_call(
    h: *Handle,
    op: u32,
    revision: u32,
    start: u32,
    end: u32,
    whole: u32,
    cwd: [*]const u8,
    cwd_len: u32,
    read: [*]const u8,
    read_len: u32,
    write: [*]const u8,
    write_len: u32,
    path: [*]const u8,
    path_len: u32,
    a: if (standalone) ?[*]const u8 else [*]const u8,
    a_len: u32,
    b: [*]const u8,
    b_len: u32,
    reserve: if (standalone) ?*const files.Reserve else *const files.Reserve,
    stream: ?[*]const u8,
    stream_len: u32,
    sequence: u32,
    /// The host clock in milliseconds since the Unix epoch, or NaN to keep the last one.
    now: f64,
) *const Result {
    if (op > @backingInt(files.Operation.chown)) {
        h.reply.status = abi.file.unsupported;
        return &h.reply;
    }
    // A utimes request carries both times as little-endian nanoseconds in `b`.
    const times = op == @backingInt(files.Operation.utimes);
    if (times and b_len != 16) {
        h.reply.status = abi.file.invalid_path;
        return &h.reply;
    }
    const access: files.Access = .{
        .cwd = cwd[0..cwd_len],
        .read = read[0..read_len],
        .write = write[0..write_len],
    };
    const request: files.Request = .{
        .op = @fromBackingInt(op),
        .revision = revision,
        .start = start,
        .end = end,
        .whole = whole != 0,
        .path = path[0..path_len],
        .a = if (!standalone) a[0..a_len] else if (a) |ptr| ptr[0..a_len] else "",
        .b = b[0..b_len],
        .upload = if (!wasm) {} else if (standalone and a == null)
            .{ .len = a_len, .copy = copy }
        else
            null,
        .output = if (standalone) .borrow else .{ .reserve = reserve },
        .time = clock(now),
        .atime = if (times) std.mem.readInt(i64, b[0..8], .little) else 0,
        .mtime = if (times) std.mem.readInt(i64, b[8..16], .little) else 0,
    };
    const retry: ?storage.Request = if (stored and stream != null)
        .{ .stream = stream.?[0..stream_len], .sequence = sequence }
    else
        null;
    const result = (if (stored) apply(h, access, request, retry) else h.volume.apply(access, request)) catch |err| {
        // Only the status carries meaning on failure.
        h.reply.status = code(err);
        return &h.reply;
    };
    h.reply = .{
        .status = @backingInt(result.status),
        .revision = result.revision,
        .start = result.start,
        .count = result.count,
        .whole = @intFromBool(result.whole),
        .len = @intCast(result.data.len),
        .data = result.data.ptr,
        .path_len = @intCast(result.path.len),
        .path = result.path.ptr,
        .mode = result.meta.mode,
        .nlink = result.meta.nlink,
        .uid = result.meta.uid,
        .gid = result.meta.gid,
        .times = .{ result.meta.atime, result.meta.mtime, result.meta.ctime, result.meta.birthtime },
    };
    return &h.reply;
}

// Milliseconds past the year 2262 do not fit in nanoseconds. Such a clock is ignored.
fn clock(ms: f64) ?i64 {
    if (!(ms >= -9.2e12 and ms <= 9.2e12)) return null;
    return files.nanoseconds(ms);
}

fn apply(h: *Handle, access: files.Access, request: files.Request, retry: ?storage.Request) storage.Error!files.Reply {
    if (!standalone) {
        if (h.owner) |owner| return owner.apply(&h.volume, access, request, retry);
    } else if (stored and request.op != .scope) {
        if (h.image) |*image| return image.apply(&h.volume, access, request, retry);
    }
    if (retry != null) return error.Unsupported;
    return h.volume.apply(access, request);
}

fn code(err: storage.Error) u32 {
    return switch (err) {
        error.Denied => abi.file.denied,
        error.Limit, error.OutOfMemory => abi.file.limit,
        error.InvalidPath => abi.file.invalid_path,
        error.InvalidRange => abi.file.invalid_range,
        error.InvalidText => abi.file.invalid_text,
        error.Unsupported => abi.file.unsupported,
        error.NotFound => abi.file.not_found,
        error.NotDirectory => abi.file.not_directory,
        error.IsDirectory => abi.file.is_directory,
        error.NotEmpty => abi.file.not_empty,
        error.Exists => abi.file.exists,
        error.Loop => abi.file.loop,
        error.Storage => abi.file.storage,
        else => if (!stored) unreachable else switch (err) {
            error.AlreadyExists => abi.file.already_exists,
            error.Corrupt => abi.file.corrupt,
            error.Gap => abi.file.gap,
            error.Mismatch => abi.file.mismatch,
            error.OwnershipLost => abi.file.ownership_lost,
            error.Retired => abi.file.retired,
            error.Uncertain => abi.file.uncertain,
            else => unreachable,
        },
    };
}

comptime {
    if (!standalone) {
        @export(&openStore, .{ .name = "zfs_store" });
        @export(&closeStore, .{ .name = "zfs_store_close" });
        @export(&attach, .{ .name = "zfs_attach" });
        @export(&journalHop, .{ .name = "zfs_journal" });
    } else if (stored) {
        @export(&begin, .{ .name = "zfs_begin" });
        @export(&feed, .{ .name = "zfs_feed" });
        @export(&inspect, .{ .name = "zfs_inspect" });
        @export(&accept, .{ .name = "zfs_accept" });
    }
}

// The Wasm driver supplies the key, nonce, name, grants and optional old head in one slab.
fn begin(h: *Handle, id: u32, cwd: u32, read: u32, write: u32, restore: u32) callconv(.c) u32 {
    const in = h.input.items;
    const start = 48 + id;
    const at = start + cwd;
    const end = at + read;
    h.image = storage.Image.init(gpa, in[0..32].*, in[32..48].*, in[48..start], .{
        .cwd = in[start..at],
        .read = in[at..end],
        .write = in[end..][0..write],
    }) catch |err| return code(err);
    if (restore != 0) {
        h.image.?.begin(in[end + write ..]) catch |err| return code(err);
    } else h.image.?.create(&h.volume) catch |err| return code(err);
    return 0;
}

fn feed(h: *Handle) callconv(.c) u32 {
    h.image.?.feed(&h.volume, h.input.items) catch |err| return code(err);
    return 0;
}

// Reuse the reply layout. The host copies every byte it needs before releasing the borrow.
fn inspect(h: *Handle, index: u32) callconv(.c) *const Result {
    const image = &h.image.?;
    if (index < image.batch.items.len) {
        const b = &image.batch.items[index];
        h.reply = .{ .status = 0, .data = b.data.ptr, .len = @intCast(b.data.len), .path = &b.digest };
    } else h.reply = .{
        .status = if (image.need != null) 1 else 0,
        .data = &image.envelope,
        .len = image.pending,
        .count = @intCast(image.batch.items.len),
        .start = storage.max_batch,
        .path = if (image.need) |*key| key else &image.machine,
    };
    return &h.reply;
}

fn accept(h: *Handle) callconv(.c) void {
    h.image.?.accept();
}

extern fn getentropy([*]u8, u32) c_int;
extern fn zembed_seed() u64;

fn random(bytes: []u8) bool {
    if (wasm) {
        for (0..bytes.len / 8) |i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], zembed_seed(), .little);
        return true;
    }
    if (@import("builtin").os.tag == .linux)
        return std.os.linux.getrandom(bytes.ptr, bytes.len, 0) == bytes.len;
    return getentropy(bytes.ptr, @intCast(bytes.len)) == 0;
}

fn openStore(path: ?[*:0]const u8, key: ?*const storage.Digest, out: **stores.Store) callconv(.c) u32 {
    var secret: storage.Digest = undefined;
    if (key) |k| secret = k.* else if (!random(&secret)) return code(error.Storage);
    const value = if (path) |p| blk: {
        if (!@import("config").sqlite) return code(error.Unsupported);
        break :blk stores.sqlite(std.mem.span(p), secret);
    } else stores.memoryWithKey(gpa, secret);
    var store = value catch |err| return code(err);
    out.* = gpa.create(stores.Store) catch {
        store.deinit();
        return code(error.Limit);
    };
    out.*.* = store;
    return 0;
}

fn closeStore(store: *stores.Store) callconv(.c) void {
    store.deinit();
    gpa.destroy(store);
}

fn attach(h: *Handle, store: *stores.Store, id: [*]const u8, len: u32, cwd: [*]const u8, cwd_len: u32, read: [*]const u8, read_len: u32, write: [*]const u8, write_len: u32, restore: u32, machine: *[16]u8) callconv(.c) u32 {
    var nonce: [16]u8 = undefined;
    if (!random(&nonce)) return code(error.Storage);
    h.owner = stores.Owner.open(gpa, store, id[0..len], nonce, .{
        .cwd = cwd[0..cwd_len],
        .read = read[0..read_len],
        .write = write[0..write_len],
    }, &h.volume, restore != 0) catch |err| return code(err);
    h.owner.?.publish() catch |err| return code(err);
    machine.* = h.owner.?.image.machine;
    return 0;
}

/// One hop of a named run, claimed or finished in a native store as Zig hosts do it.
const Hop = extern struct {
    sequence: u32,
    hop: u32,
    finish: u32,
    status: u32,
    /// Zero means the finished hop has no `Location` value.
    has_location: u32,
    machine_len: u32,
    run_len: u32,
    url_len: u32,
    location_len: u32,
    body_len: u32,
    machine: [*]const u8,
    run: [*]const u8,
    url: [*]const u8,
    location: [*]const u8,
    body: [*]const u8,
};

// Statuses: 0 fresh or finished, 1 saved, 2 conflict, 3 limit, 4 uncertain, 9 unsupported.
// A saved reply reserves the status (u16), a location flag (u8), the location length (u32),
// the location and the body, little-endian. `out_len` receives the reserved length.
fn journalHop(store: *stores.Store, hop: *const Hop, reserve: *const files.Reserve, out_len: *u32) callconv(.c) u32 {
    const journal = @import("sdk").journal;
    const run = hop.run[0..hop.run_len];
    if (!journal.valid(run) or hop.hop > 5 or hop.body_len > 1 << 20) return 9;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const machine = hop.machine[0..hop.machine_len];
    const effect: journal.Effect = .{
        .run = run,
        .sequence = hop.sequence,
        .hop = @intCast(hop.hop),
        .url = hop.url[0..hop.url_len],
    };
    out_len.* = 0;
    if (hop.finish != 0) {
        const outcome: journal.Outcome = .{
            .status = std.math.cast(u16, hop.status) orelse return 9,
            .location = if (hop.has_location != 0) hop.location[0..hop.location_len] else null,
            .body = hop.body[0..hop.body_len],
        };
        return if (journal.finish(store, machine, arena.allocator(), effect, outcome)) 0 else 4;
    }
    return switch (journal.claim(store, machine, arena.allocator(), effect)) {
        .fresh => 0,
        .saved => |saved| saved: {
            const location = saved.location orelse "";
            const size = 7 + location.len + saved.body.len;
            const out = reserve.allocate(reserve.context, @intCast(size)) orelse break :saved 4;
            std.mem.writeInt(u16, out[0..2], saved.status, .little);
            out[2] = @intFromBool(saved.location != null);
            std.mem.writeInt(u32, out[3..7], @intCast(location.len), .little);
            @memcpy(out[7..][0..location.len], location);
            @memcpy(out[7 + location.len ..][0..saved.body.len], saved.body);
            out_len.* = @intCast(size);
            break :saved 1;
        },
        .conflict => 2,
        .limit => 3,
        .uncertain => 4,
    };
}

/// One script on the private volume. The grants are NUL-separated root lists.
const Script = struct {
    source: []const u8,
    cwd: []const u8,
    read: []const u8,
    write: []const u8,
    /// Zero denies every file the script names.
    files: bool,
    fuel: u64,
    memory: u32,
};

// Statuses follow `code`. On success the reply holds the exit code in `count`, stdout in
// `data` and stderr in `path`, borrowed until the next script or close.
fn runScript(h: *Handle, script: Script) *const Result {
    if (h.script) |*previous| previous.deinit();
    h.script = null;
    const owned = if (standalone) stored and h.image != null else h.owner != null;
    // A stored volume publishes each commit through its owner, which a script would bypass.
    if (owned) {
        h.reply = .{ .status = abi.file.unsupported };
        return &h.reply;
    }
    const result = shell.process(gpa, .{
        .argv = &.{ "-c", script.source },
        .tree = if (script.files) &h.volume else null,
        .access = .{ .cwd = script.cwd, .read = script.read, .write = script.write },
        .fuel = script.fuel,
        .memory = script.memory,
    }) catch |err| {
        h.reply = .{ .status = code(err) };
        return &h.reply;
    };
    h.script = result;
    assert(result.stdout.len <= std.math.maxInt(u32));
    assert(result.stderr.len <= std.math.maxInt(u32));
    h.reply = .{
        .status = 0,
        .count = result.exit_code,
        .len = @intCast(result.stdout.len),
        .data = result.stdout.ptr,
        .path_len = @intCast(result.stderr.len),
        .path = result.stderr.ptr,
    };
    return &h.reply;
}

// The Wasm host stages the source and the three grant lists through zfs_input, in order.
fn wasmScript(h: *Handle, source: u32, cwd: u32, read: u32, write: u32, files_granted: u32, fuel: f64, memory: u32) callconv(.c) *const Result {
    const in = h.input.items;
    const total = @as(u64, source) + cwd + read + write;
    if (total > in.len or !(fuel >= 1) or fuel > 9007199254740991) {
        h.reply = .{ .status = abi.file.invalid_path };
        return &h.reply;
    }
    const a = source;
    const b = a + cwd;
    const c = b + read;
    return runScript(h, .{
        .source = in[0..a],
        .cwd = in[a..b],
        .read = in[b..c],
        .write = in[c..][0..write],
        .files = files_granted != 0,
        .fuel = @intFromFloat(fuel),
        .memory = memory,
    });
}

fn nativeScript(h: *Handle, source: [*]const u8, source_len: u32, cwd: [*]const u8, cwd_len: u32, read: [*]const u8, read_len: u32, write: [*]const u8, write_len: u32, files_granted: u32, fuel: u64, memory: u32) callconv(.c) *const Result {
    return runScript(h, .{
        .source = source[0..source_len],
        .cwd = cwd[0..cwd_len],
        .read = read[0..read_len],
        .write = write[0..write_len],
        .files = files_granted != 0,
        .fuel = fuel,
        .memory = memory,
    });
}

comptime {
    if (!with_shell) {} else if (standalone) {
        @export(&wasmScript, .{ .name = "zsh_exec" });
    } else @export(&nativeScript, .{ .name = "zsh_exec" });
}
