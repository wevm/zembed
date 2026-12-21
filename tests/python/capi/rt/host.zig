//! A test host for the C runtime: the hooks the bridge implements, over a heap and an
//! in-memory file system, and a runner that compares the program's output with the same
//! program built against the host's libc.
//!
//! On wasm, `run.mjs` calls `run` and compares `output`. Natively, `native.zig` does.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const wasm = builtin.cpu.arch.isWasm();
const gpa = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
/// Each block starts with this header, which records the size and alignment it was allocated
/// with, so free and realloc need no other table.
const header_bytes = 16;

/// The test program's entry, which a native build prefixes as it prefixes every symbol the
/// runtime and its extensions define.
const test_main = @extern(*const fn () callconv(.c) c_int, .{
    .name = if (wasm) "capi_rt_test" else "zembedrt_capi_rt_test",
});

var stdout: std.ArrayList(u8) = .empty;

const File = struct { name: []const u8, data: std.ArrayList(u8) };
const Descriptor = struct { file: usize, position: usize, append: bool };

var files: [8]?File = @splat(null);
var descriptors: [16]?Descriptor = @splat(null);

// The values of the runtime's <errno.h> and <fcntl.h>.
const enoent = 44;
const ebadf = 8;
const emfile = 33;
const einval = 28;
const o_creat = 0x40;
const o_trunc = 0x200;
const o_append = 0x400;

fn alignmentOf(align_bytes: usize) std.mem.Alignment {
    return std.mem.Alignment.fromByteUnits(@max(align_bytes, header_bytes));
}

export fn zembed_rt_alloc(size: usize, align_bytes: usize) ?[*]u8 {
    assert(std.math.isPowerOfTwo(align_bytes));
    const alignment = alignmentOf(align_bytes);
    const front = alignment.toByteUnits();
    const block = gpa.rawAlloc(front + size, alignment, @returnAddress()) orelse return null;
    const words: *[2]usize = @ptrCast(@alignCast(block + front - header_bytes));
    words.* = .{ size, front };
    return block + front;
}

export fn zembed_rt_realloc(p: [*]u8, size: usize) ?[*]u8 {
    const words: *[2]usize = @ptrCast(@alignCast(p - header_bytes));
    const old = words[0];
    const next = zembed_rt_alloc(size, words[1]) orelse return null;
    @memcpy(next[0..@min(old, size)], p[0..@min(old, size)]);
    zembed_rt_free(p);
    return next;
}

export fn zembed_rt_free(p: [*]u8) void {
    const words: *[2]usize = @ptrCast(@alignCast(p - header_bytes));
    const front = words[1];
    assert(front >= header_bytes);
    gpa.rawFree((p - front)[0 .. front + words[0]], alignmentOf(front), @returnAddress());
}

export fn zembed_rt_open(path: [*:0]const u8, flags: c_int, mode: c_int) c_int {
    _ = mode;
    const name = std.mem.span(path);
    const file = for (files, 0..) |entry, i| {
        if (entry) |f| if (std.mem.eql(u8, f.name, name)) break i;
    } else created: {
        if (flags & o_creat == 0) return -enoent;
        const slot = for (files, 0..) |entry, i| {
            if (entry == null) break i;
        } else return -emfile;
        files[slot] = .{ .name = gpa.dupe(u8, name) catch return -emfile, .data = .empty };
        break :created slot;
    };
    if (flags & o_trunc != 0) files[file].?.data.clearRetainingCapacity();
    for (descriptors[3..], 3..) |*slot, fd| if (slot.* == null) {
        slot.* = .{ .file = file, .position = 0, .append = flags & o_append != 0 };
        return @intCast(fd);
    };
    return -emfile;
}

fn descriptor(fd: c_int) ?*Descriptor {
    if (fd < 3 or fd >= descriptors.len) return null;
    if (descriptors[@intCast(fd)]) |*d| return d;
    return null;
}

export fn zembed_rt_read(fd: c_int, buf: [*]u8, n: c_ulong) c_long {
    if (fd == 0) return 0;
    const d = descriptor(fd) orelse return -ebadf;
    const data = files[d.file].?.data.items;
    const count = @min(n, data.len -| d.position);
    @memcpy(buf[0..count], data[d.position..][0..count]);
    d.position += count;
    return @intCast(count);
}

export fn zembed_rt_write(fd: c_int, buf: [*]const u8, n: c_ulong) c_long {
    if (fd == 1 or fd == 2) {
        stdout.appendSlice(gpa, buf[0..n]) catch return -einval;
        return @intCast(n);
    }
    const d = descriptor(fd) orelse return -ebadf;
    const data = &files[d.file].?.data;
    if (d.append) d.position = data.items.len;
    const end = d.position + n;
    if (end > data.items.len) data.appendNTimes(gpa, 0, end - data.items.len) catch return -einval;
    @memcpy(data.items[d.position..end], buf[0..n]);
    d.position = end;
    return @intCast(n);
}

export fn zembed_rt_seek(fd: c_int, offset: c_longlong, whence: c_int) c_longlong {
    const d = descriptor(fd) orelse return -ebadf;
    const base: c_longlong = switch (whence) {
        0 => 0,
        1 => @intCast(d.position),
        2 => @intCast(files[d.file].?.data.items.len),
        else => return -einval,
    };
    if (base + offset < 0) return -einval;
    d.position = @intCast(base + offset);
    return base + offset;
}

export fn zembed_rt_close(fd: c_int) c_int {
    _ = descriptor(fd) orelse return -ebadf;
    descriptors[@intCast(fd)] = null;
    return 0;
}

/// Returns a fixed time, so the program's output never depends on the clock.
export fn zembed_rt_time_ns(clock: c_int) c_longlong {
    return if (clock == 0) 1_700_000_000_000_000_000 else 1_000_000;
}

export fn zembed_rt_abort(message: [*:0]const u8) noreturn {
    @panic(std.mem.span(message));
}

/// Runs the program and returns the length of its output, which `output` points to.
pub export fn run() usize {
    const status = test_main();
    assert(status == 0);
    return stdout.items.len;
}

pub export fn output() [*]const u8 {
    return stdout.items.ptr;
}
