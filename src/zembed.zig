//! zembed, an embeddable JavaScript engine for durable execution.
//! It does no I/O. The host supplies every buffer up front, and the engine allocates nothing
//! after `init` except compiler scratch for each source it compiles.
//!
//! This module is the host's surface: `init` builds a realm, `evaluate` compiles and runs a
//! source, `call` calls a function, and `runJobs` drains the job queue. Each returns an
//! `Outcome`, never a Zig error for a JavaScript failure. A host whose root declares
//! `zembed_modules` also loads ES module graphs through `module`.

const std = @import("std");
const assert = std.debug.assert;

pub const heap = @import("heap.zig");
pub const vm = @import("vm.zig");
pub const run = @import("run.zig");
pub const promise = @import("promise.zig");
pub const builtins = @import("builtins.zig");
pub const compiler = @import("compiler.zig");
pub const json = @import("json.zig");
pub const gc = @import("gc.zig");
pub const web = @import("web.zig");
pub const snapshot = @import("snapshot.zig");
/// ES modules, in builds whose root declares `zembed_modules` (`module.zig`).
pub const module = @import("module.zig");
pub const lz = @import("lz.zig");
pub const lzma = @import("lzma.zig");
pub const realm = @import("realm.zig");
/// Trusted setup scripts for realm images (`setup.zig`).
pub const setup = @import("setup.zig");

const Value = heap.Value;
const Vm = vm.Vm;

const builtins_js = @embedFile("builtins.js");

pub const Buffers = struct {
    memory: []align(16) u8,
    /// How the heap grows past `memory`, or no growth.
    growth: heap.Growth = .{},
    /// The host keeps the immutable image alive until the VM closes.
    template: []const u8 = &.{},
    stack: []Value,
    frames: []vm.Frame,
    handlers: []vm.Handler,
    marks: []u32,
    regexp: []u8,
};

const execution = @import("execution.zig");
pub const Outcome = execution.Outcome;

pub const InitError = error{ OutOfMemory, BuiltinsFailed };

/// Builds a realm in `buffers` and runs the JavaScript builtins.
pub fn init(engine: *Vm, gpa: std.mem.Allocator, buffers: Buffers) InitError!void {
    engine.* = .{
        .heap = .initGrowable(buffers.memory, buffers.growth),
        .stack = buffers.stack,
        .frames = buffers.frames,
        .handlers = buffers.handlers,
        .marks = buffers.marks,
        .regexp_scratch = buffers.regexp,
    };
    builtins.setup(engine) catch return error.OutOfMemory;
    const outcome = evaluate(engine, gpa, builtins_js, .script, 0);
    if (outcome != .value) return error.BuiltinsFailed;
    @import("order.zig").apply(engine, builtins.root);
    const g = Value.object(engine.realm.global);
    const k = engine.key("__intrinsics") catch return error.OutOfMemory;
    vm.deleteOwn(engine, g.payload(), k);
    assert(engine.fp == 0);
}

/// The bytes of a realm image: a header of little-endian `u32` words, then the heap from offset
/// 0 to its top. The words are the magic, the format version, the heap top, the job queue's
/// three fields, and each field of `Realm` in declaration order. Heap cells address each other
/// by offset, so the image is the realm on any target. `zig build` records one from a realm
/// that `init` built (`tools/jsimage.zig`), and `restore` copies it, which skips running
/// `builtins.js` for each realm. The heap's bytes follow the words compressed (`lz.zig`), or as
/// they are in a stored image, whose magic is `image_magic_stored`. A stored image is larger and
/// restores with one copy: native cells embed it, and a page that downloads its wasm does not.
pub const image_magic: u32 = 0x7a6a7364;
pub const image_magic_stored: u32 = 0x7a6a7373;
/// The offset of a stored image's heap, after its header and padding. A host that embeds
/// the image at 16 KiB alignment holds the heap on whole pages, which it may map copy-on-write
/// instead of copying, on systems with pages up to 16 KiB. The padding holds the compacted
/// prelude, so the offset is two such pages: one left the prelude 28 bytes of room.
pub const stored_heap_offset: u32 = 32 << 10;
pub const image_version: u32 = 15;
/// The digest of the engine's representation, which a checkpoint's fingerprint covers
/// (`fingerprint.zig`).
pub const layout: u64 = @import("fingerprint.zig").digest(image_version);

/// Copies `src` into `out` without each line's leading spaces and without whole-line `//`
/// comments, and returns the length. A stored image keeps its prelude in the gap before
/// `stored_heap_offset`, so `jsimage` compiles and stores this form, and the cell sizes it
/// the same way at comptime. The source must have no multi-line string or template.
pub fn compactSource(out: []u8, src: []const u8) u32 {
    assert(out.len >= src.len);
    assert(src.len < std.math.maxInt(u32));
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (std.mem.startsWith(u8, line, "//")) continue;
        if (!first) {
            out[n] = '\n';
            n += 1;
        }
        first = false;
        @memcpy(out[n..][0..line.len], line);
        n += @intCast(line.len);
    }
    assert(n <= src.len);
    return n;
}

const realm_fields = @typeInfo(vm.Realm).@"struct";
const realm_words = realm_fields.field_names.len;
pub const image_header = 4 * (6 + realm_words);

comptime {
    assert(@import("builtin").cpu.arch.endian() == .little);
    assert(image_header <= stored_heap_offset);
    for (realm_fields.field_types) |t| assert(t == u32);
}

/// Writes the image of the realm `engine` holds, which `init` built and nothing has run on,
/// compressed or stored. `gpa` holds the compressor's tables until it returns.
pub fn writeImage(
    engine: *Vm,
    gpa: std.mem.Allocator,
    w: *std.Io.Writer,
    stored: bool,
) lz.CompressError!void {
    try writeHeader(engine, w, if (stored) image_magic_stored else image_magic);
    if (stored) {
        try w.splatByteAll(0, stored_heap_offset - image_header);
        return w.writeAll(engine.heap.bytes[0..engine.heap.top]);
    }
    const heap_bytes = engine.heap.bytes[0..engine.heap.top];
    const coded = try gpa.dupe(u8, heap_bytes);
    defer gpa.free(coded);
    filterImage(coded, .encode) catch unreachable;
    // The build pays for a longer search once. Each Wasm host loads the smaller image.
    try lz.compress(gpa, coded, w, 512);
}

/// Writes the realm image a Wasm cell restores from `stored`, a stored `writeImage`: the same
/// header, then the heap filtered as `writeImage` filters it and coded by `realm.encode`.
/// `scratch` holds the heap's length and receives the filtered heap.
pub fn encodeStoredImage(
    arena: std.mem.Allocator,
    stored: []const u8,
    w: *std.Io.Writer,
    scratch: []u8,
) !void {
    assert(stored.len >= stored_heap_offset);
    assert(scratch.len == stored.len - stored_heap_offset);
    if (std.mem.readInt(u32, stored[0..4], .little) != image_magic_stored) return error.BadImage;
    if (std.mem.readInt(u32, stored[8..12], .little) != scratch.len) return error.BadImage;
    try w.writeInt(u32, image_magic, .little);
    try w.writeAll(stored[4..image_header]);
    @memcpy(scratch, stored[stored_heap_offset..]);
    try filterImage(scratch, .encode);
    try realm.encode(arena, scratch, w);
}

/// The bytes of the stored image of the realm `engine` holds, with `trailer` at the end of the
/// padding before the heap, in memory from `gpa` that the caller owns. A runtime image records
/// its base there, at an offset that does not depend on the realm's fields.
pub fn storedImage(engine: *Vm, gpa: std.mem.Allocator, trailer: []const u8) error{OutOfMemory}![]u8 {
    assert(trailer.len <= stored_heap_offset - image_header);
    assert(engine.fp == 0);
    assert(engine.job_len == engine.job_head);
    const top = engine.heap.top;
    const bytes = try gpa.alloc(u8, stored_heap_offset + top);
    var words: [image_header / 4]u32 = undefined;
    words[0..6].* = .{ image_magic_stored, image_version, top, engine.jobs, engine.job_head, engine.job_len };
    inline for (realm_fields.field_names, 6..) |name, i| words[i] = @field(engine.realm, name);
    @memcpy(bytes[0..image_header], std.mem.sliceAsBytes(&words));
    @memset(bytes[image_header .. stored_heap_offset - trailer.len], 0);
    @memcpy(bytes[stored_heap_offset - trailer.len .. stored_heap_offset], trailer);
    @memcpy(bytes[stored_heap_offset..], engine.heap.bytes[0..top]);
    return bytes;
}

fn writeHeader(engine: *Vm, w: *std.Io.Writer, magic: u32) std.Io.Writer.Error!void {
    assert(engine.fp == 0);
    assert(engine.job_len == engine.job_head);
    const words = [6]u32{
        magic,       image_version,   engine.heap.top,
        engine.jobs, engine.job_head, engine.job_len,
    };
    for (words) |word| try w.writeInt(u32, word, .little);
    inline for (realm_fields.field_names) |name| {
        try w.writeInt(u32, @field(engine.realm, name), .little);
    }
}

/// After collection each forwarding address equals its cell offset. The line tables also
/// repeat distances more often than addresses. Code both as differences for LZ, then restore
/// the exact bytes: snapshots hash the same realm on wasm and native hosts.
fn filterImage(data: []u8, comptime direction: enum { encode, decode }) error{BadImage}!void {
    const header = @sizeOf(heap.Header);
    if (data.len < header or data.len % header != 0) return error.BadImage;
    var at: u32 = header;
    while (at < data.len) {
        const h: *align(1) heap.Header = @ptrCast(data.ptr + at);
        if (h.size < header or h.size % header != 0) return error.BadImage;
        if (h.size > data.len - at) return error.BadImage;
        h.forward ^= at;
        if (data[at] == @backingInt(heap.Kind.code)) {
            if (h.size < @sizeOf(heap.Code)) return error.BadImage;
            const c: *align(1) const heap.Code = @ptrCast(h);
            if (c.lines > at - header) return error.BadImage;
            const lines: *align(1) const heap.Header = @ptrCast(data.ptr + c.lines);
            const start = c.lines + header;
            if (lines.len > at - start or lines.len % 8 != 0) return error.BadImage;
            var prev = [2]u32{ 0, c.pos };
            var i: u32 = start;
            while (i < start + lines.len) : (i += 8) {
                inline for (0..2) |j| {
                    const p: *align(1) u32 = @ptrCast(data.ptr + i + 4 * j);
                    const value = if (direction == .encode) p.* else p.* +% prev[j];
                    p.* = if (direction == .encode) value -% prev[j] else value;
                    prev[j] = value;
                }
            }
        }
        at += h.size;
    }
    assert(at == data.len);
    assert(at % header == 0);
}

fn expandImage(bytes: []const u8, data: []u8) error{BadImage}!void {
    assert(bytes.len >= image_header);
    try lz.decompress(bytes[image_header..], data);
    try filterImage(data, .decode);
}

/// Returns the heap a stored image holds, or null for a compressed or malformed image.
pub fn storedHeap(bytes: []const u8) ?[]const u8 {
    if (bytes.len < image_header) return null;
    if (std.mem.readInt(u32, bytes[0..4], .little) != image_magic_stored) return null;
    const top = std.mem.readInt(u32, bytes[8..12], .little);
    if (bytes.len != @as(u64, stored_heap_offset) + top) return null;
    assert(top % 16 == 0);
    return bytes[stored_heap_offset..];
}

pub const RestoreError = error{ OutOfMemory, BadImage };

/// Returns the heap an image `writeImage` wrote holds, decoded, in memory from `gpa` that the
/// caller owns. `restore` takes it as `decoded`.
pub fn decodeImage(gpa: std.mem.Allocator, bytes: []const u8) (RestoreError)![]u8 {
    if (bytes.len < image_header) return error.BadImage;
    if (std.mem.readInt(u32, bytes[0..4], .little) != image_magic) return error.BadImage;
    const top = std.mem.readInt(u32, bytes[8..12], .little);
    const heap_bytes = gpa.alloc(u8, top) catch return error.OutOfMemory;
    errdefer gpa.free(heap_bytes);
    try expandImage(bytes, heap_bytes);
    assert(heap_bytes.len == top);
    return heap_bytes;
}

/// Builds a realm in `buffers` from an image `writeImage` wrote. `decoded`, when given, holds
/// the image's heap as an earlier restore of the same image left it, which the heap copies
/// instead of decoding the image again. A stored image's heap is copied the same way, unless
/// `decoded` is the start of `buffers.memory`, which then already holds it.
pub fn restore(
    engine: *Vm,
    buffers: Buffers,
    bytes: []const u8,
    decoded: ?[]const u8,
) RestoreError!void {
    if (bytes.len < image_header) return error.BadImage;
    const word = struct {
        fn at(b: []const u8, i: u32) u32 {
            return std.mem.readInt(u32, b[i * 4 ..][0..4], .little);
        }
    }.at;
    const stored = storedHeap(bytes);
    if (word(bytes, 0) != image_magic and stored == null) return error.BadImage;
    if (word(bytes, 1) != image_version) return error.BadImage;
    const top = word(bytes, 2);
    engine.* = .{
        .heap = .initGrowable(buffers.memory, buffers.growth),
        .stack = buffers.stack,
        .frames = buffers.frames,
        .handlers = buffers.handlers,
        .marks = buffers.marks,
        .regexp_scratch = buffers.regexp,
    };
    if (top > engine.heap.limit) return error.OutOfMemory;
    if (decoded orelse stored) |realm_heap| {
        if (realm_heap.len != top) return error.BadImage;
        // A host that mapped the stored heap over its memory passes that memory itself.
        const from = try engine.heap.bind(buffers.template, top);
        if (realm_heap.ptr != buffers.memory.ptr)
            @memcpy(buffers.memory[from..top], realm_heap[from..]);
    } else try expandImage(bytes, buffers.memory[0..top]);
    engine.heap.top = top;
    engine.pinned = top;
    engine.jobs = word(bytes, 3);
    engine.job_head = word(bytes, 4);
    engine.job_len = word(bytes, 5);
    inline for (realm_fields.field_names, 0..) |name, i| {
        @field(engine.realm, name) = word(bytes, 6 + i);
    }
    assert(engine.realm.global != 0);
    assert(engine.heap.top % 16 == 0);
}

pub const evaluate = execution.evaluate;
pub const compile = execution.compile;
pub const compileDeferred = execution.compileDeferred;
pub const call = execution.call;

/// Runs queued jobs until the queue is empty.
pub fn runJobs(engine: *Vm) vm.Status {
    assert(engine.paused.kind == .none);
    const status = promise.runJobs(engine);
    if (status == .out_of_fuel) engine.paused = .{ .kind = .jobs };
    return status;
}

/// Continues the call or job run that stopped on its fuel, with the fuel the host set since,
/// exactly where it stopped. Returns what the stopped `call` or `runJobs` would have returned:
/// for jobs, `.value` of undefined once the queue is empty.
pub fn proceed(engine: *Vm) Outcome {
    const paused = engine.paused;
    assert(paused.kind != .none);
    engine.paused = .{};
    switch (paused.kind) {
        .none => unreachable,
        .call => return execution.finish(engine, paused.floor, paused.base),
        .jobs => {
            // The job that stopped finishes first, then the queue drains as `runJobs` drains it.
            const status = switch (run.run(engine, 0)) {
                .done, .threw => runJobs(engine),
                else => |other| other,
            };
            return switch (status) {
                .done, .threw => .{ .value = .undefined },
                .out_of_fuel => blk: {
                    engine.paused = .{ .kind = .jobs };
                    break :blk .out_of_fuel;
                },
                .exited => .exited,
            };
        },
    }
}
