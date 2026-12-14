//! Private Rust and freestanding Wasm ABI. Hosts hold one exclusive borrow per call.
//! Rust supplies a result allocator and non-null slices, even for empty input. Only the
//! standalone Wasm module accepts a null input pointer to request a direct byte upload.
const std = @import("std");
const files = @import("files");
const shell = @import("shell");
const wasm = @import("builtin").cpu.arch.isWasm();
const gpa = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
// The Rust library also targets Wasm. Only the standalone module imports a byte copy.
const standalone = wasm and @import("root") == @This();
const with_shell = !standalone or @import("bridge_options").shell;
extern "zfs" fn copy(dest: [*]u8, offset: u32, len: u32) void;

const Handle = struct {
    volume: files.Volume,
    input: std.ArrayList(u8) = .empty,
    record: []u8 = &.{},
    output: if (with_shell) []const u8 else void = if (with_shell) "" else {},
    reply: Result = undefined,

    fn branch(h: *Handle, op: u32, access: files.Access, data: []const u8) files.Error!files.Reply {
        const forks = files.forks;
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
    handle.volume.deinit();
    gpa.free(handle.record);
    handle.input.deinit(gpa);
    if (with_shell) gpa.free(handle.output);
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

const Script = struct {
    source: []const u8,
    execute: bool,
    cwd: []const u8,
    read: []const u8,
    write: []const u8,
    files: bool,
    programs: ?[]const []const u8,
    fuel: u64,
    memory: u32,
};

fn script(handle: *Handle, input: []const u8) shell.Error![]const u8 {
    if (input.len > 512 << 10) return error.Limit;
    const parsed = std.json.parseFromSlice(Script, gpa, input, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidText,
    };
    defer parsed.deinit();
    const s = parsed.value;
    const options: shell.Options = .{
        .source = s.source,
        .tree = if (s.files and s.execute) &handle.volume else null,
        .access = .{ .cwd = s.cwd, .read = s.read, .write = s.write },
        .fuel = s.fuel,
        .memory = s.memory,
        .programs = s.programs,
    };
    if (s.execute) {
        var result = try shell.run(gpa, options, true);
        defer result.deinit();
        return std.json.Stringify.valueAlloc(gpa, .{
            .stdout = result.stdout,
            .stderr = result.stderr,
            .exitCode = result.exit_code,
        }, .{ .emit_strings_as_arrays = true });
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
) *const Result {
    if (op > @backingInt(files.Operation.overwrite) and op < @backingInt(files.Operation.glob)) {
        h.reply = .{ .status = 9 };
        return &h.reply;
    }
    const access: files.Access = .{
        .cwd = cwd[0..cwd_len],
        .read = read[0..read_len],
        .write = write[0..write_len],
    };
    const data = if (!standalone) a[0..a_len] else if (a) |ptr| ptr[0..a_len] else "";
    const result = (if (op > @backingInt(files.Operation.close))
        h.branch(op, access, data)
    else
        h.volume.apply(access, .{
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
        })) catch |err| {
        h.reply = .{ .status = switch (err) {
            error.Denied => 4,
            error.Limit, error.OutOfMemory => 5,
            error.InvalidPath => 6,
            error.InvalidRange => 7,
            error.InvalidText => 8,
            error.Unsupported => 9,
            error.NotFound => 10,
        } };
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
