//! Private Rust and freestanding Wasm ABI. Hosts hold one exclusive borrow per call.
//! Rust supplies a result allocator and non-null slices, even for empty input. Only the
//! standalone Wasm module accepts a null input pointer to request a direct byte upload.
const std = @import("std");
const files = @import("files");
const shell = @import("shell");
const storage = files.storage;
const stores = @import("stores");
const wasm = @import("builtin").cpu.arch.isWasm();
const gpa = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
// The Rust library also targets Wasm. Only the standalone module imports a byte copy.
const standalone = wasm and @import("root") == @This();
const with_shell = !standalone or @import("config").shell;
const stored = !standalone or @import("config").stored;
// Share the stored dispatch with review staging in the standalone image.
pub const zembed_store_only = standalone and stored;
extern "zfs" fn copy(dest: [*]u8, offset: u32, len: u32) void;

const Handle = struct {
    volume: files.Volume,
    owner: if (standalone) void else ?*stores.Owner = if (standalone) {} else null,
    image: if (standalone and stored) ?storage.Image else void = if (standalone and stored) null else {},
    input: std.ArrayList(u8) = .empty,
    record: []u8 = &.{},
    output: if (with_shell) []const u8 else void = if (with_shell) "" else {},
    waits: if (with_shell) Waits else void = if (with_shell) .{} else {},
    reply: Result = .{ .status = 9 },

    fn branch(h: *Handle, op: u32, access: files.Access, data: []const u8, retry: ?storage.Request) storage.Error!files.Reply {
        const forks = files.forks;
        if (!standalone) {
            if (h.owner) |owner| {
                if (op == 43) return owner.review(&h.volume, access, data, retry);
                if (op == 44) {
                    try owner.current();
                    return .{ .status = .conflict };
                }
                if (op != 40) return error.Unsupported;
                try owner.current();
            }
        } else if (stored) {
            const image = if (h.image) |*image| image else return error.Unsupported;
            if (op == 43) return image.review(&h.volume, access, data, retry);
            if (op != 40) return error.Unsupported;
            if (image.pending != 0 or image.need != null) return error.OwnershipLost;
        }
        if (retry != null) return error.Unsupported;
        switch (op) {
            40, 42 => {
                gpa.free(h.record);
                h.record = &.{};
                h.record = try forks.encode(&h.volume, access, if (op == 42) data else null);
                return .{ .data = h.record, .revision = h.volume.revision };
            },
            41 => try forks.load(&h.volume, data),
            43 => return forks.apply(&h.volume, access, data),
            else => return error.Unsupported,
        }
        return .{ .revision = h.volume.revision };
    }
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
};

export fn zfs_open() ?*Handle {
    const handle = gpa.create(Handle) catch return null;
    handle.* = .{ .volume = .init(gpa) };
    return handle;
}

export fn zfs_close(handle: *Handle) void {
    if (!standalone) {
        if (handle.owner) |owner| owner.deinit();
    } else if (stored) {
        if (handle.image) |*image| image.deinit();
    }
    handle.volume.deinit();
    gpa.free(handle.record);
    handle.input.deinit(gpa);
    if (with_shell) {
        gpa.free(handle.output);
        for (&handle.waits.slots) |*slot| if (slot.token != 0) slot.call.deinit();
    }
    gpa.destroy(handle);
}

comptime {
    if (with_shell) {
        @export(&zsh_registered, .{ .name = "zsh_registered" });
        @export(&zsh_call, .{ .name = "zsh_call" });
    }
}

fn zsh_registered(ptr: [*]const u8, len: u32) callconv(.c) u32 {
    return @intFromBool(shell.registered(ptr[0..len]));
}

// Each span borrows the input frame until the shell copies a suspended command.
fn span(reader: *std.Io.Reader) shell.Error![]const u8 {
    const len = reader.takeInt(u32, .little) catch return error.InvalidText;
    const bytes = reader.take(len) catch return error.InvalidText;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidText;
    return bytes;
}

// Each suspended list owns one reservation. Never reuse a token, even if a late
// reply arrives after another script occupies the same slot.
const Waits = struct {
    const Slot = struct { token: u32 = 0, call: shell.Execution = undefined };
    slots: [8]Slot = @splat(.{}),
    last: u32 = 0,

    fn vacant(self: *Waits) shell.Error!*Slot {
        if (self.last == std.math.maxInt(u32)) return error.Limit;
        for (&self.slots) |*slot| if (slot.token == 0) return slot;
        return error.Limit;
    }

    fn deliver(self: *Waits, input: []const u8) shell.Error![]const u8 {
        if (input.len < 5) return error.InvalidText;
        const token = std.mem.readInt(u32, input[1..5], .little);
        if (token == 0) return error.Denied;
        for (&self.slots) |*slot| {
            if (slot.token != token) continue;
            slot.token = 0;
            if (input[0] == 1) {
                slot.call.deinit();
                return gpa.dupe(u8, "{}");
            }
            {
                errdefer slot.call.deinit();
                if (slot.call.pending().?.op == .python) {
                    if (input.len < 10) return error.InvalidText;
                    const n = std.mem.readInt(u32, input[6..10], .little);
                    const streams = input[10..];
                    if (n > streams.len) return error.InvalidText;
                    try slot.call.returned(input[5], streams[0..n], streams[n..]);
                } else try slot.call.proceed(input[5..]);
            }
            return self.answer(slot.call);
        }
        return error.Denied;
    }

    fn answer(self: *Waits, result: shell.Execution) shell.Error![]const u8 {
        var call = result;
        if (call.pending()) |request| {
            errdefer call.deinit();
            const slot = try self.vacant();
            self.last += 1;
            const json = if (request.op == .python) try gpa.print(
                "{{\"token\":{d},\"op\":\"python\",\"argv\":{f},\"fuel\":{d}}}",
                .{ self.last, std.json.fmt(request.argv, .{}), request.fuel },
            ) else try gpa.print(
                "{{\"token\":{d},\"path\":{f},\"op\":\"{s}\",\"bytes\":{f}}}",
                .{ self.last, std.json.fmt(request.path, .{}), @tagName(request.op), std.json.fmt(request.bytes, .{ .emit_strings_as_arrays = true }) },
            );
            slot.* = .{ .token = self.last, .call = call };
            return json;
        }
        defer call.deinit();
        // The standalone host copies each stream as bytes. A NUL separates this frame
        // from inspection and suspension JSON. Rust keeps its JSON wire format.
        if (standalone) {
            const frame = try gpa.alloc(u8, 6 + call.stdout.len + call.stderr.len);
            frame[0] = 0;
            frame[1] = call.exit_code;
            std.mem.writeInt(u32, frame[2..6], @intCast(call.stdout.len), .little);
            @memcpy(frame[6..][0..call.stdout.len], call.stdout);
            @memcpy(frame[6 + call.stdout.len ..], call.stderr);
            return frame;
        }
        return std.json.Stringify.valueAlloc(gpa, .{
            .stdout = call.stdout,
            .stderr = call.stderr,
            .exitCode = call.exit_code,
        }, .{ .emit_strings_as_arrays = true });
    }
};

fn script(handle: *Handle, input: []const u8) shell.Error![]const u8 {
    if (input.len > 512 << 10) return error.Limit;
    if (input.len != 0 and input[0] <= 1) return handle.waits.deliver(input);
    if (input.len < 17 or input[0] != 2 or input[1] > 1 or input[2] > 1 or input[3] > 15)
        return error.InvalidText;
    const execute = input[1] != 0;
    const granted = input[2] != 0;
    // The shell writes directly to the tree, outside the store's publication protocol.
    if (!standalone and handle.owner != null and granted and execute) return error.Unsupported;
    var reader = std.Io.Reader.fixed(input[17..]);
    const source = try span(&reader);
    const cwd = try span(&reader);
    const read = try span(&reader);
    const write = try span(&reader);
    const count = reader.takeInt(u32, .little) catch return error.InvalidText;
    if (count > reader.bufferedLen() / 4) return error.InvalidText;
    const names = try gpa.alloc([]const u8, count);
    defer gpa.free(names);
    for (names) |*name| name.* = try span(&reader);
    if (reader.bufferedLen() != 0) return error.InvalidText;
    const options: shell.Options = .{
        .source = source,
        .python = switch (input[4]) {
            0 => .absent,
            1 => .denied,
            2 => .granted,
            else => return error.InvalidText,
        },
        .rights = input[3],
        .file_grant = granted,
        .tree = if (granted and execute) &handle.volume else null,
        .access = .{ .cwd = cwd, .read = read, .write = write },
        .fuel = std.mem.readInt(u64, input[9..17], .little),
        .memory = std.mem.readInt(u32, input[5..9], .little),
        .programs = if (count == 0) null else names,
    };
    if (execute) {
        if (options.rights != 0 or options.python == .granted) _ = try handle.waits.vacant();
        return handle.waits.answer(try shell.run(gpa, options, true));
    }
    var report = try shell.run(gpa, options, false);
    defer report.deinit();
    return std.json.Stringify.valueAlloc(gpa, .{
        .commands = report.commands,
        .missing = report.missing,
        .reasons = report.reasons,
        .supported = report.supported,
    }, .{});
}

// The host copies the borrowed reply before another call or close.
fn zsh_call(handle: *Handle, ptr: [*]const u8, len: u32) callconv(.c) *const Result {
    gpa.free(handle.output);
    handle.output = "";
    handle.output = script(handle, ptr[0..len]) catch |err| {
        handle.reply = .{ .status = switch (err) {
            error.Denied => 4,
            error.Limit, error.OutOfMemory => 5,
            error.InvalidPath => 6,
            error.InvalidRange => 7,
            error.InvalidText => 8,
            error.Unsupported, error.Missing => 9,
            error.NotFound => 10,
            error.Syntax => 11,
        } };
        return &handle.reply;
    };
    handle.reply = .{ .status = 0, .len = @intCast(handle.output.len), .data = handle.output.ptr };
    return &handle.reply;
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
) *const Result {
    const data = if (!standalone) a[0..a_len] else if (a) |ptr| ptr[0..a_len] else "";
    const access: files.Access = .{
        .cwd = cwd[0..cwd_len],
        .read = read[0..read_len],
        .write = write[0..write_len],
    };
    const retry: ?storage.Request = if (stored and stream != null)
        .{ .stream = stream.?[0..stream_len], .sequence = sequence }
    else
        null;
    // Only shell-enabled, private in-memory volumes serve direct job listings.
    if (with_shell and op == 25) {
        if (stream != null or (!standalone and h.owner != null)) return respond(h, error.Unsupported);
        return respond(h, h.volume.list(access, path[0..path_len]));
    }
    if (op > @backingInt(files.Operation.close))
        return respond(h, h.branch(op, access, data, retry));
    if (op > @backingInt(files.Operation.overwrite) and
        (op < @backingInt(files.Operation.glob) or stream != null))
        return respond(h, error.Unsupported);
    const request: files.Request = .{
        .op = @fromBackingInt(op),
        .revision = revision,
        .start = start,
        .end = end,
        .whole = whole != 0,
        .path = path[0..path_len],
        .a = data,
        .b = b[0..b_len],
        .upload = if (!wasm) {} else if (standalone and a == null)
            .{ .len = a_len, .copy = copy }
        else
            null,
        .output = if (standalone) .borrow else .{ .reserve = reserve },
    };
    return respond(h, if (stored) apply(h, access, request, retry) else h.volume.apply(access, request));
}

fn respond(h: *Handle, response: storage.Error!files.Reply) *const Result {
    const result = response catch |err| {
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
    };
    return &h.reply;
}

fn apply(h: *Handle, access: files.Access, request: files.Request, retry: ?storage.Request) storage.Error!files.Reply {
    if (!standalone) {
        if (h.owner) |owner| return owner.apply(&h.volume, access, request, retry) catch |err| {
            // Rust consumes close even if the store cannot load the head. Release only
            // this local descriptor and still report the failed ownership check.
            if (request.op == .close) _ = h.volume.apply(access, request) catch return err;
            return err;
        };
    } else if (stored and request.op != .scope) {
        if (h.image) |*image| return image.apply(&h.volume, access, request, retry);
    }
    if (retry != null) return error.Unsupported;
    if (standalone) return h.volume.applyStored(access, request);
    return h.volume.apply(access, request);
}

fn code(err: storage.Error) u32 {
    return switch (err) {
        error.Denied => 4,
        error.Limit, error.OutOfMemory => 5,
        error.InvalidPath => 6,
        error.InvalidRange => 7,
        error.InvalidText => 8,
        error.Unsupported => 9,
        error.NotFound => 10,
        else => if (!stored) unreachable else switch (err) {
            error.AlreadyExists => 32,
            error.Corrupt => 33,
            error.Gap => 34,
            error.Mismatch => 35,
            error.OwnershipLost => 36,
            error.Retired => 37,
            error.Storage => 38,
            error.Uncertain => 39,
            else => unreachable,
        },
    };
}

comptime {
    if (!standalone) {
        @export(&openStore, .{ .name = "zfs_store" });
        @export(&closeStore, .{ .name = "zfs_store_close" });
        @export(&attach, .{ .name = "zfs_attach" });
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
