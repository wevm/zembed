//! The C runtime's host hooks (`src/python/capi/rt/zembed_rt.h`) beyond its allocator: file
//! descriptors on the machine's `Files` host, the clock, and the abort that raises
//! `SystemError` in the guest. The runtime reaches the host only through these, so C sees
//! the same volume, grants, standard streams and clock as the guest's Python code.
//!
//! Descriptors 0 to 2 are the guest's stdin, stdout and stderr. A descriptor from 3 on names
//! a path on the volume, an offset and the flags it opened with. `Files` reads and writes
//! whole files or ranges, so each read and write goes to the host at once, unbuffered.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const bridge = @import("bridge.zig");

const Vm = vm_mod.Vm;
const Bridge = bridge.Bridge;
const FileError = vm_mod.FileError;

/// The first descriptor a C open returns.
const first_fd = 3;
/// The files C may hold open at once. One more open returns `EMFILE`.
pub const max_open = 16;
/// The longest path an open accepts, after the working directory joins it.
const max_path = 1024;
/// The longest abort message the guest's `SystemError` carries.
pub const max_message = 240;

/// The errno values of the runtime's <errno.h>, which are Linux's.
const E = struct {
    const perm = 1;
    const noent = 2;
    const badf = 9;
    const nomem = 12;
    const acces = 13;
    const exist = 17;
    const notdir = 20;
    const isdir = 21;
    const inval = 22;
    const mfile = 24;
    const nospc = 28;
    const spipe = 29;
    const nametoolong = 36;
    const notempty = 39;
    const loop = 40;
    const xdev = 18;
};

/// The O_ flags of the runtime's <fcntl.h>.
const O = struct {
    const access = 0x3;
    const rdonly = 0x0;
    const wronly = 0x1;
    const creat = 0x40;
    const excl = 0x80;
    const trunc = 0x200;
    const append = 0x400;
};

/// One open file: its absolute path in the C heap, its offset and its O_ flags.
pub const Open = struct {
    path: ?[*]u8 = null,
    path_len: u32 = 0,
    offset: u64 = 0,
    flags: u32 = 0,

    fn name(f: *const Open) []const u8 {
        return f.path.?[0..f.path_len];
    }

    fn readable(f: *const Open) bool {
        return f.flags & O.access != O.wronly;
    }

    fn writable(f: *const Open) bool {
        return f.flags & O.access != O.rdonly;
    }
};

/// The open files of a bridge, by descriptor less `first_fd`.
pub const Files = [max_open]Open;

fn errno(err: FileError) c_long {
    const code: c_long = switch (err) {
        error.NotFound => E.noent,
        error.Denied => E.acces,
        error.Exists => E.exist,
        error.NotDirectory => E.notdir,
        error.IsDirectory => E.isdir,
        error.Invalid => E.inval,
        error.NoSpace => E.nospc,
        error.NotEmpty => E.notempty,
        error.OutOfMemory => E.nomem,
        error.NotPermitted => E.perm,
        error.Loop => E.loop,
        error.CrossDevice => E.xdev,
        error.NameTooLong => E.nametoolong,
    };
    assert(code > 0);
    return -code;
}

/// The open file behind `fd`, or null when `fd` names none.
fn lookup(b: *Bridge, fd: c_int) ?*Open {
    if (fd < first_fd or fd >= first_fd + max_open) return null;
    const f = &b.files[@intCast(fd - first_fd)];
    if (f.path == null) return null;
    assert(f.path_len > 0);
    return f;
}

/// Join `path` to the machine's working directory into `out`, or return null when too long.
fn absolute(vm: *const Vm, path: []const u8, out: *[max_path]u8) ?[]const u8 {
    if (path.len > 0 and path[0] == '/') {
        if (path.len > max_path) return null;
        @memcpy(out[0..path.len], path);
        return out[0..path.len];
    }
    const joined = std.fmt.bufPrint(out, "{s}/{s}", .{ std.mem.trimEnd(u8, vm.cwd, "/"), path });
    return joined catch null;
}

pub export fn zembed_rt_open(path_z: [*:0]const u8, flags_in: c_int, mode: c_int) c_int {
    _ = mode;
    const b = bridge.get();
    const flags: u32 = @bitCast(flags_in);
    var buf: [max_path]u8 = undefined;
    const path = absolute(b.vm, std.mem.span(path_z), &buf) orelse return -E.nametoolong;
    const files = b.vm.files orelse return -E.acces;
    const slot = for (&b.files) |*f| {
        if (f.path == null) break f;
    } else return -E.mfile;
    const st: ?vm_mod.Stat = files.stat(files.context, path) catch |err| switch (err) {
        error.NotFound => null,
        else => return @intCast(errno(err)),
    };
    const writes = flags & O.access != O.rdonly;
    if (st) |s| {
        if (flags & O.creat != 0 and flags & O.excl != 0) return -E.exist;
        if (s.directory and writes) return -E.isdir;
    } else if (flags & O.creat == 0) return -E.noent;
    if (st == null or (writes and flags & O.trunc != 0)) {
        files.write(files.context, path, "", false) catch |err| return @intCast(errno(err));
    }
    const copy = b.heap.alloc(path.len) orelse return -E.nomem;
    @memcpy(copy[0..path.len], path);
    slot.* = .{ .path = copy, .path_len = @intCast(path.len), .flags = flags };
    const fd = first_fd + (slot - &b.files[0]);
    assert(lookup(b, @intCast(fd)) == slot);
    return @intCast(fd);
}

pub export fn zembed_rt_read(fd: c_int, buf: [*]u8, n: c_ulong) c_long {
    const b = bridge.get();
    const vm = b.vm;
    const out = buf[0..@min(n, std.math.maxInt(u32))];
    if (fd == 0) {
        const rest = vm.stdin[vm.stdin_pos..];
        const count = @min(rest.len, out.len);
        @memcpy(out[0..count], rest[0..count]);
        vm.stdin_pos += @intCast(count);
        assert(vm.stdin_pos <= vm.stdin.len);
        return @intCast(count);
    }
    const f = lookup(b, fd) orelse return -E.badf;
    if (!f.readable()) return -E.badf;
    const files = vm.files orelse return -E.acces;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(vm.gpa);
    const from = f.offset;
    if (files.read_range) |range| {
        range(files.context, f.name(), from, out.len, &data, vm.gpa) catch |err| return errno(err);
    } else {
        files.read(files.context, f.name(), &data, vm.gpa) catch |err| return errno(err);
    }
    const window = if (files.read_range != null) data.items else rangeOf(data.items, from);
    const count = @min(window.len, out.len);
    @memcpy(out[0..count], window[0..count]);
    f.offset += count;
    return @intCast(count);
}

/// The bytes of a whole file from `from` on.
fn rangeOf(bytes: []const u8, from: u64) []const u8 {
    const start: usize = @intCast(@min(from, bytes.len));
    assert(start <= bytes.len);
    return bytes[start..];
}

pub export fn zembed_rt_write(fd: c_int, buf: [*]const u8, n: c_ulong) c_long {
    const b = bridge.get();
    const vm = b.vm;
    const data = buf[0..@min(n, std.math.maxInt(u32))];
    if (fd == 1 or fd == 2) {
        vm.write(@intCast(fd), data) catch return -E.nomem;
        return @intCast(data.len);
    }
    const f = lookup(b, fd) orelse return -E.badf;
    if (!f.writable()) return -E.badf;
    const files = vm.files orelse return -E.acces;
    if (f.flags & O.append != 0) {
        const st = files.stat(files.context, f.name()) catch |err| return errno(err);
        f.offset = st.size;
    }
    if (files.write_at) |at| {
        at(files.context, f.name(), f.offset, data) catch |err| return errno(err);
    } else {
        rewrite(vm, files, f, data) catch |err| return errno(err);
    }
    f.offset += data.len;
    return @intCast(data.len);
}

/// Write `data` at the file's offset through whole-file writes, for a host without ranges.
fn rewrite(vm: *Vm, files: vm_mod.Files, f: *const Open, data: []const u8) FileError!void {
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(vm.gpa);
    try files.read(files.context, f.name(), &whole, vm.gpa);
    const start: usize = @intCast(f.offset);
    const end = start + data.len;
    if (whole.items.len < end) {
        const old = whole.items.len;
        try whole.resize(vm.gpa, end);
        if (old < start) @memset(whole.items[old..start], 0);
    }
    @memcpy(whole.items[start..end], data);
    assert(whole.items.len >= end);
    try files.write(files.context, f.name(), whole.items, false);
}

pub export fn zembed_rt_seek(fd: c_int, offset: c_longlong, whence: c_int) c_longlong {
    const b = bridge.get();
    if (fd >= 0 and fd < first_fd) return -E.spipe;
    const f = lookup(b, fd) orelse return -E.badf;
    const base: i64 = switch (whence) {
        0 => 0,
        1 => @intCast(f.offset),
        2 => size: {
            const files = b.vm.files orelse return -E.acces;
            const st = files.stat(files.context, f.name()) catch |err| return errno(err);
            break :size @intCast(st.size);
        },
        else => return -E.inval,
    };
    const target = std.math.add(i64, base, offset) catch return -E.inval;
    if (target < 0) return -E.inval;
    f.offset = @intCast(target);
    return target;
}

pub export fn zembed_rt_close(fd: c_int) c_int {
    const b = bridge.get();
    if (fd >= 0 and fd < first_fd) return 0;
    const f = lookup(b, fd) orelse return -E.badf;
    b.heap.free(f.path.?);
    f.* = .{};
    assert(lookup(b, fd) == null);
    return 0;
}

pub export fn zembed_rt_time_ns(clock: c_int) c_longlong {
    const vm = bridge.get().vm;
    const which: vm_mod.Clock = if (clock == 0) .realtime else .monotonic;
    if (vm.host) |h| return h.clock(h.context, which);
    // Without a host the clocks read as the guest's `time` reads them.
    if (which == .realtime) return 0;
    vm.ticks += 1000;
    assert(vm.ticks > 0);
    return vm.ticks;
}

/// Unwinds C to the innermost guard of `src/python/capi/c/guard.c`.
extern fn zembed_guard_unwind(env: *anyopaque) noreturn;

/// Stop the running C code: keep its message and unwind to the guard the bridge took
/// before the C call, which then raises `SystemError`. C past the guard never resumes.
pub export fn zembed_rt_abort(message: [*:0]const u8) noreturn {
    const b = bridge.get();
    const text = std.mem.span(message);
    const n = @min(text.len, max_message);
    @memcpy(b.abort_message[0..n], text[0..n]);
    b.abort_len = @intCast(n);
    const env = b.guard orelse @panic(text);
    zembed_guard_unwind(env);
}
