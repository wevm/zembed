//! Snapshots of a running realm: everything a run needs to go on in another process, written
//! between two instructions. That is the heap, the realm, the stack, the frames, the handlers,
//! the job queue, the fuel, and the sources the code cells name. Because the interpreter
//! keeps every frame in host buffers and returns between any two instructions (`vm.zig`), a
//! snapshot here can also hold a run that stopped on its fuel, mid-call.
//!
//! The bytes are little-endian words, each field written by its type, so a snapshot moves
//! between targets: native to wasm and back. Heap cells address each other by offset. A
//! snapshot holds no pointer: the host's clocks and buffers come from `read`'s caller.
//!
//! The heap goes out in two parts. Below `pinned`, where a collection never moves a cell, only
//! the 16-byte runs that differ from the realm image travel, since the reader restores that
//! image first. Above it, each cell's payload is the word-wise difference from the last cell
//! with the same header, then LZ77 (`lz.zig`): a run's objects repeat their shape, so their
//! differences repeat. 20,000 small objects wrote 4,286,421 bytes raw and about 450 KB coded.
//!
//! A snapshot comes back from outside the process, so `read` trusts none of it: the bytes end
//! in a Wyhash of the rest, the restored realm must hash as the writer's did, every count and
//! offset is checked against the buffers, and the heap must pass `gc.verify` before any
//! instruction runs on it.
//!
//! What it leaves out, since no run reads it between instructions: the collector's mark stack,
//! the regular expression scratch, the dispatch cache, and the native call state, which is
//! empty whenever no native runs.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const gc = @import("gc.zig");
const lz = @import("lz.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;

pub const magic: u32 = 0x7a6a7372;
pub const version: u32 = 13;
/// The seed of the checksum at the end of a snapshot.
const checksum_seed: u64 = 0x7a6a73;

fn baseHash(base: []const u8) u64 {
    return std.hash.Wyhash.hash(checksum_seed, base);
}

/// The image builder checks the embedded template before encoding it. No snapshot
/// supplies this bitmap or its hash. Generic reads always construct their own bitmap.
pub const Image = struct {
    base: []const u8,
    starts: []const u32,
    sum: u64,

    /// Both buffers must remain immutable for the lifetime of this image. Only the
    /// verified, embedded realm qualifies as a base, never a caller's snapshot.
    pub fn init(base: []const u8, starts: []u32) Image {
        assert(starts.len == (base.len + 511) / 512);
        @memset(starts, 0);
        var at: u32 = 16;
        while (at < base.len) {
            starts[at / 512] |= @as(u32, 1) << @intCast(at / 16 % 32);
            at += std.mem.readInt(u32, base[at..][4..8], .little);
        }
        assert(at == base.len);
        return .{ .base = base, .starts = starts, .sum = baseHash(base) };
    }
};

/// The scalar fields of `Vm` a snapshot keeps, in the order it writes them.
const scalars = .{
    "sp",        "fp",              "nh",             "jobs",   "job_head",    "job_len",
    "exception", "fuel",            "fuel_overdraft", "now_ms", "time_origin", "random_state",
    "exited",    "pending_derived", "via",            "pinned",
};

pub const ReadError = error{ OutOfMemory, BadSnapshot };
pub const WriteError = std.Io.Writer.Error || std.mem.Allocator.Error;

/// Writes a snapshot of `engine`. Runs only between instructions: no native runs and no
/// collection is due. `base` is the realm heap `js.restore` restored, `engine.pinned` bytes,
/// or empty. `gpa` holds the coded heap until it returns.
pub fn write(
    engine: *const Vm,
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    base: []const u8,
) WriteError!void {
    return writeImage(engine, gpa, writer, base, null);
}

pub fn writeImage(
    engine: *const Vm,
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    base: []const u8,
    image: ?*const Image,
) WriteError!void {
    return encode(engine, gpa, writer, base, image, false);
}

/// Small cells compress the fields and heap together against the same dictionary.
pub fn encode(
    engine: *const Vm,
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    base: []const u8,
    image: ?*const Image,
    plain: bool,
) WriteError!void {
    assert(!engine.in_native);
    assert(!engine.gc_retry);
    assert(engine.redirect == .undefined);
    assert(base.len == engine.pinned);
    var out: Out = .{ .w = writer };
    const w = &out;
    try w.int(u32, magic);
    try w.int(u32, if (plain) 14 else version);
    try w.int(u32, engine.heap.top);
    inline for (scalars) |name| try field(w, @field(engine, name));
    try field(w, engine.paused);
    inline for (@typeInfo(vm_mod.Realm).@"struct".field_names) |name| {
        try w.int(u32, @field(engine.realm, name));
    }
    for (engine.extra_roots) |v| try field(w, v);
    for (engine.sources) |src| {
        try w.int(u32, @intCast(src.name.len));
        try w.all(src.name);
        try w.int(u32, @intCast(src.text.len));
        try w.all(src.text);
    }
    for (engine.stack[0..engine.sp]) |v| try field(w, v);
    for (engine.frames[0..engine.fp]) |f| try field(w, f);
    for (engine.handlers[0..engine.nh]) |h| try field(w, h);
    if (image) |im| assert(im.base.ptr == base.ptr and im.base.len == base.len);
    try w.int(u64, if (image) |im| im.sum else baseHash(base));
    try writeRealm(w, engine.heap.bytes[0..engine.pinned], base, engine.heap.frozen);
    if (plain) {
        try w.all(engine.heap.bytes[engine.pinned..engine.heap.top]);
    } else try writeRest(w, gpa, engine.heap.bytes[0..engine.heap.top], engine.pinned);
    try writer.writeInt(u64, out.hash.final(), .little);
}

/// A run of 16-byte blocks where the heap differs from the realm image.
const Run = struct { start: u32, end: u32 };

/// The first run at or after `from` where `heap` differs from `base`, or null.
fn nextRun(heap: []const u8, base: []const u8, from: u32) ?Run {
    assert(heap.len == base.len);
    assert(from % 16 == 0);
    const same = struct {
        fn at(h: []const u8, b: []const u8, i: u32) bool {
            return std.mem.eql(u8, h[i..][0..16], b[i..][0..16]);
        }
    }.at;
    var start = from;
    while (start < heap.len and same(heap, base, start)) start += 16;
    if (start == heap.len) return null;
    var end = start + 16;
    while (end < heap.len and !same(heap, base, end)) end += 16;
    return .{ .start = start, .end = end };
}

/// Writes the runs where the pinned heap differs from `base`: their count, then each one's
/// offset, length, and bytes.
fn writeRealm(w: *Out, heap: []const u8, base: []const u8, frozen: u32) std.Io.Writer.Error!void {
    assert(heap.len == base.len);
    assert(heap.len % 16 == 0);
    var count: u32 = 0;
    var at = frozen;
    while (nextRun(heap, base, at)) |run| : (at = run.end) count += 1;
    try w.int(u32, count);
    at = frozen;
    while (nextRun(heap, base, at)) |run| : (at = run.end) {
        try w.int(u32, run.start);
        try w.int(u32, run.end - run.start);
        try w.all(heap[run.start..run.end]);
    }
}

/// Writes the heap from `pinned` to its top, delta coded (`deltaEncode`) and compressed, after
/// its compressed length.
fn writeRest(w: *Out, gpa: std.mem.Allocator, heap: []const u8, pinned: u32) WriteError!void {
    assert(pinned <= heap.len);
    assert(heap.len % 16 == 0);
    // Only the bytes from `pinned` on are coded, so a small run over a large realm copies
    // and allocates only its own cells.
    // The transform initializes every byte. Avoid two extra fills in safe builds.
    const len = heap.len - pinned;
    const coded: []u8 = if (len == 0) &.{} else blk: {
        const bytes = gpa.rawAlloc(len, .@"1", @returnAddress()) orelse return error.OutOfMemory;
        break :blk bytes[0..len];
    };
    defer if (len != 0) gpa.rawFree(coded, .@"1", @returnAddress());
    deltaEncode(heap, coded, pinned);
    var packed_bytes: std.Io.Writer.Allocating = .init(gpa);
    defer packed_bytes.deinit();
    lz.compress(gpa, coded, &packed_bytes.writer, 68) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try w.int(u32, @intCast(packed_bytes.written().len));
    try w.all(packed_bytes.written());
}

/// The table of the last cell seen with each header, by hash. Both coders update it for every
/// cell in heap order and check a hit's header, so they pick the same earlier cell.
const slots = 1024;

fn slot(h: *const heap_mod.Header) u32 {
    const key = @as(u32, @backingInt(h.kind)) | @as(u32, h.flags) << 8;
    return ((key ^ h.size) *% 2654435761) >> (32 - 10);
}

comptime {
    assert(slots == 1 << 10);
}

/// The earlier cell `last` holds for `at`'s header, if its header matches, else 0.
fn earlier(heap: []const u8, last: *const [slots]u32, at: u32) u32 {
    const h: *const heap_mod.Header = @ptrCast(@alignCast(heap[at..][0..16]));
    const prev = last[slot(h)];
    if (prev == 0) return 0;
    const p: *const heap_mod.Header = @ptrCast(@alignCast(heap[prev..][0..16]));
    assert(prev < at);
    return if (p.kind == h.kind and p.flags == h.flags and p.size == h.size) prev else 0;
}

/// Writes into `out`, which starts at `pinned`, each cell from `pinned` on with its header as
/// is and its payload as the word-wise difference from the last cell with the same header, when
/// there is one.
fn deltaEncode(heap: []const u8, out: []u8, pinned: u32) void {
    assert(heap.len - pinned == out.len);
    if (pinned != 0) assert(pinned >= 16);
    if (pinned == 0) out[0..16].* = heap[0..16].*;
    var last: [slots]u32 = @splat(0);
    var at: u32 = @max(pinned, 16);
    while (at < heap.len) {
        const h: *const heap_mod.Header = @ptrCast(@alignCast(heap[at..][0..16]));
        assert(h.size >= 16);
        assert(h.size % 16 == 0);
        const prev = earlier(heap, &last, at);
        const cell = heap[at..][0..h.size];
        const dst = out[at - pinned ..][0..h.size];
        if (prev == 0) {
            @memcpy(dst, cell);
        } else {
            dst[0..16].* = cell[0..16].*;
            const now = std.mem.bytesAsSlice(Words, cell[16..]);
            const old = std.mem.bytesAsSlice(Words, heap[prev..][16..h.size]);
            for (std.mem.bytesAsSlice(Words, dst[16..]), now, old) |*v, a, b| v.* = a -% b;
        }
        last[slot(h)] = at;
        at += h.size;
    }
    assert(at == heap.len);
}

// A cell consists of whole 16-byte blocks. Each lane wraps independently.
const Words = @Vector(4, u32);

/// Undo each delta during the verifier's first walk. Its bitmap occupies the start of
/// the mark buffer. If the index fills, check the remaining cells in address order.
const Decoder = struct {
    last: [slots]u32 = @splat(0),
    image: ?*const Image,
    dirty: [32]u32 = undefined,
    used: u32 = 0,
    index: []u32,
    count: u32 = 0,
    rest: u32,
    plain: bool,

    // Only plain objects and property payloads can change without invalidating other
    // cells' checks. Their incoming references depend on headers, never on field values.
    // A header edit, class change, large run set or any other kind needs the full walk.
    fn changed(d: *Decoder, heap: *heap_mod.Heap, start: u32, len: u32) bool {
        if (len == 0 or d.used == d.dirty.len) return false;
        const bits = d.image.?.starts;
        var at = start;
        while (bits[at / 512] & (@as(u32, 1) << @intCast(at / 16 % 32)) == 0) {
            if (at <= heap.frozen or start - at >= 4096) return false;
            at -= 16;
        }
        const h = heap.header(at);
        if (at == start or start + len > at + h.size) return false;
        switch (h.kind) {
            .object => if (heap.template[at + 16] != @backingInt(heap_mod.Class.plain) or
                heap.bytes[at + 16] != @backingInt(heap_mod.Class.plain)) return false,
            .raw => if (h.flags != @backingInt(heap_mod.RawKind.props)) return false,
            else => return false,
        }
        d.dirty[d.used] = at;
        d.used += 1;
        return true;
    }

    pub fn decode(d: *Decoder, vm: *Vm, at: u32) bool {
        const h = vm.heap.header(at);
        if (at < vm.pinned) {
            if (h.size > vm.pinned - at) return false;
        } else if (!d.plain) d.expand(vm.heap.bytes, at, h);
        if (h.kind == .code or (h.kind == .object and h.size >= @sizeOf(heap_mod.Object) and
            (vm.heap.bytes[at + 16] == @backingInt(heap_mod.Class.activation) or
                vm.heap.bytes[at + 16] == @backingInt(heap_mod.Class.closure))))
        {
            if (d.count < d.index.len) {
                d.index[d.count] = at;
                d.count += 1;
            } else d.rest = @min(d.rest, at);
        }
        return true;
    }

    fn expand(d: *Decoder, heap: []u8, at: u32, h: *const heap_mod.Header) void {
        const prev = earlier(heap, &d.last, at);
        d.last[slot(h)] = at;
        if (prev != 0) {
            const dst = std.mem.bytesAsSlice(Words, heap[at..][16..h.size]);
            const src = std.mem.bytesAsSlice(Words, heap[prev..][16..h.size]);
            for (dst, src) |*a, b| a.* +%= b;
        }
    }
};

/// The snapshot's writer, which hashes every byte it writes.
const Out = struct {
    w: *std.Io.Writer,
    hash: std.hash.Wyhash = .init(checksum_seed),

    fn all(out: *Out, bytes: []const u8) std.Io.Writer.Error!void {
        out.hash.update(bytes);
        try out.w.writeAll(bytes);
    }

    fn int(out: *Out, comptime T: type, v: T) std.Io.Writer.Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try out.all(&buf);
    }
};

/// Builds `engine` in `buffers` from snapshot `bytes`. The caller restores the realm image
/// into `buffers.memory` first, as `write`'s `base`. The sources point into `bytes`, which the
/// caller keeps alive, or replaces with its own copies. The host sets its clocks again.
pub fn read(engine: *Vm, buffers: anytype, snapshot: []const u8) ReadError!void {
    return readPopulated(engine, buffers, snapshot, null);
}

/// A host can commit the destination pages in bulk before the decoder writes them.
pub fn readPopulated(
    engine: *Vm,
    buffers: anytype,
    snapshot: []const u8,
    comptime populate: ?*const fn ([]u8) void,
) ReadError!void {
    return readImage(engine, buffers, snapshot, populate, null);
}

/// Only the cell's fresh, embedded jsimage template carries a prechecked prefix.
/// A generic caller supplies no certificate, even when its template has a frozen cut.
pub fn readImage(
    engine: *Vm,
    buffers: anytype,
    snapshot: []const u8,
    comptime populate: ?*const fn ([]u8) void,
    image: ?*const Image,
) ReadError!void {
    if (snapshot.len < 8) return error.BadSnapshot;
    const bytes = snapshot[0 .. snapshot.len - 8];
    const sum = std.mem.readInt(u64, snapshot[bytes.len..][0..8], .little);
    if (std.hash.Wyhash.hash(checksum_seed, bytes) != sum) return error.BadSnapshot;
    var r: Reader = .{ .bytes = bytes };
    if (try r.int(u32) != magic) return error.BadSnapshot;
    const format = try r.int(u32);
    if (format != version and format != 14) return error.BadSnapshot;
    const top = try r.int(u32);
    engine.* = .{
        .heap = .init(buffers.memory),
        .stack = buffers.stack,
        .frames = buffers.frames,
        .handlers = buffers.handlers,
        .marks = buffers.marks,
        .regexp_scratch = buffers.regexp,
    };
    inline for (scalars) |name| @field(engine, name) = try r.value(@TypeOf(@field(engine, name)));
    engine.paused = try r.value(vm_mod.Paused);
    inline for (@typeInfo(vm_mod.Realm).@"struct".field_names) |name| {
        @field(engine.realm, name) = try r.int(u32);
    }
    for (&engine.extra_roots) |*v| v.* = try r.value(Value);
    for (&engine.sources) |*src| {
        src.name = try r.slice(try r.int(u32));
        src.text = try r.slice(try r.int(u32));
    }
    if (engine.sp > engine.stack.len or engine.fp > engine.frames.len) return error.OutOfMemory;
    if (engine.nh > engine.handlers.len) return error.OutOfMemory;
    for (engine.stack[0..engine.sp]) |*v| v.* = try r.value(Value);
    for (engine.frames[0..engine.fp]) |*f| f.* = try r.value(vm_mod.Frame);
    for (engine.handlers[0..engine.nh]) |*h| h.* = try r.value(vm_mod.Handler);
    if (top < 16 or top > engine.heap.limit or top % 16 != 0) return error.OutOfMemory;
    _ = engine.heap.bind(buffers.template, engine.pinned) catch return error.BadSnapshot;
    const words = (top / 16 + 31) / 32;
    var decoder: Decoder = .{
        .plain = format == 14,
        .image = image,
        .index = engine.marks[@min(words, engine.marks.len)..],
        .rest = top,
    };
    try readHeap(&r, buffers.memory[0..top], engine.pinned, &engine.heap, populate, &decoder);
    engine.heap.top = top;
    if (r.at != bytes.len) return error.BadSnapshot;
    if (engine.job_head > engine.job_len or engine.realm.global == 0) return error.BadSnapshot;
    if (!gc.verifyHeap(engine, &decoder)) return error.BadSnapshot;
    if (!@import("restore.zig").valid(engine, decoder.index[0..decoder.count], decoder.rest))
        return error.BadSnapshot;
    assert(engine.heap.top == top);
    assert(engine.sp <= engine.stack.len);
}

/// Reads what `writeRealm` and `writeRest` wrote into `heap`, whose first `pinned` bytes hold
/// the realm image the caller restored.
fn readHeap(
    r: *Reader,
    heap: []u8,
    pinned: u32,
    arena: *heap_mod.Heap,
    comptime populate: ?*const fn ([]u8) void,
    decoder: *Decoder,
) ReadError!void {
    if (pinned > heap.len or pinned % 16 != 0) return error.BadSnapshot;
    const base_sum = try r.int(u64);
    const base = if (arena.template.len == 0) heap[0..pinned] else arena.template;
    if (decoder.image) |im| {
        if (im.base.ptr != base.ptr or im.base.len != base.len) return error.BadSnapshot;
    }
    if (base.len != pinned or (if (decoder.image) |im| im.sum else baseHash(base)) != base_sum)
        return error.BadSnapshot;
    const runs = try r.int(u32);
    // Each run takes at least eight bytes of the snapshot, so the loop ends with its input.
    for (0..runs) |_| {
        const start = try r.int(u32);
        const len = try r.int(u32);
        if (start < arena.frozen or start % 16 != 0 or len > pinned or start > pinned - len)
            return error.BadSnapshot;
        @memcpy(heap[start..][0..len], try r.slice(len));
        if (decoder.image != null and !decoder.changed(arena, start, len)) decoder.image = null;
    }
    if (decoder.plain) {
        @memcpy(heap[pinned..], try r.slice(@intCast(heap.len - pinned)));
        return;
    }
    const packed_len = try r.int(u32);
    const packed_bytes = try r.slice(packed_len);
    if (populate) |commit| {
        if (heap.len - pinned >= heap_mod.populate_chunk) commit(heap[pinned..]);
    }
    lz.decompress(packed_bytes, heap[pinned..]) catch return error.BadSnapshot;
    assert(heap.len % 16 == 0);
}

/// Writes one field by its type: integers, floats, and booleans as themselves, a value as its
/// 64 bits, an enum as its backing integer, and a struct field by field.
fn field(w: *Out, v: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int => try w.int(T, v),
        .float => try w.int(u64, @bitCast(@as(f64, v))),
        .bool => try w.int(u8, @intFromBool(v)),
        .@"enum" => if (T == Value) {
            try w.int(u64, @backingInt(v));
        } else try w.int(@typeInfo(T).@"enum".tag_type, @backingInt(v)),
        .@"struct" => |s| inline for (s.field_names) |name| {
            if (comptime !transient(name)) try leaf(w, @field(v, name));
        },
        else => @compileError("no snapshot encoding for " ++ @typeName(T)),
    }
}

/// `field` for a struct's own fields, which are never structs, so no function calls itself.
/// Whether a struct field is a cache the engine rebuilds, which a snapshot leaves out: a
/// frame's code cache, read back empty.
fn transient(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "cached_") or std.mem.eql(u8, name, "epoch");
}

fn leaf(w: *Out, v: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(v);
    comptime assert(@typeInfo(T) != .@"struct");
    switch (@typeInfo(T)) {
        .int => try w.int(T, v),
        .float => try w.int(u64, @bitCast(@as(f64, v))),
        .bool => try w.int(u8, @intFromBool(v)),
        .@"enum" => if (T == Value) {
            try w.int(u64, @backingInt(v));
        } else try w.int(@typeInfo(T).@"enum".tag_type, @backingInt(v)),
        else => @compileError("no snapshot encoding for " ++ @typeName(T)),
    }
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn slice(r: *Reader, n: usize) ReadError![]const u8 {
        if (n > r.bytes.len - r.at) return error.BadSnapshot;
        const out = r.bytes[r.at..][0..n];
        r.at += n;
        return out;
    }

    fn int(r: *Reader, comptime T: type) ReadError!T {
        const s = try r.slice(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    /// Reads what `field` wrote for a `T`, checking each enum against its tags.
    fn value(r: *Reader, comptime T: type) ReadError!T {
        switch (@typeInfo(T)) {
            .@"struct" => |s| {
                var out: T = undefined;
                inline for (s.field_names, s.field_types) |name, t| {
                    @field(out, name) = if (comptime transient(name))
                        (if (comptime std.mem.eql(u8, name, "epoch")) vm_mod.no_epoch else 0)
                    else
                        try r.leafValue(t);
                }
                return out;
            },
            else => return r.leafValue(T),
        }
    }

    fn leafValue(r: *Reader, comptime T: type) ReadError!T {
        comptime assert(@typeInfo(T) != .@"struct");
        switch (@typeInfo(T)) {
            .int => return r.int(T),
            .float => return @floatCast(@as(f64, @bitCast(try r.int(u64)))),
            .bool => return (try r.int(u8)) != 0,
            .@"enum" => |e| {
                if (T == Value) return @fromBackingInt(try r.int(u64));
                const raw = try r.int(e.tag_type);
                inline for (e.field_names, e.field_values) |name, v|
                    if (v == raw) return @field(T, name);
                return error.BadSnapshot;
            },
            else => @compileError("no snapshot encoding for " ++ @typeName(T)),
        }
    }
};

comptime {
    assert(@import("builtin").cpu.arch.endian() == .little);
    for (@typeInfo(vm_mod.Realm).@"struct".field_types) |t| assert(t == u32);
}
