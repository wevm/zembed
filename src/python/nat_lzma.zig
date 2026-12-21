//! The byte work behind `lib/_lzma.py`: the `.xz` container and the legacy `.lzma` format
//! over `std.compress.lzma` and `std.compress.lzma2`, with every block check verified. These
//! natives keep no state between calls, as `nat_zlib.zig` keeps none. A decompressor object
//! keeps its stream's input and decodes it again from the start at each call.
//!
//! The encoder writes an `.xz` stream whose one block holds LZMA2 chunks stored without
//! compression, a form every LZMA2 decoder reads. Its bytes differ from liblzma's and are
//! larger than the input, but they round-trip and `xz` reads them.
const std = @import("std");
const assert = std.debug.assert;
const lzma = std.compress.lzma;
const lzma2 = std.compress.lzma2;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const nat_bin = @import("nat_bin.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Reader = std.Io.Reader;
const Allocating = std.Io.Writer.Allocating;
const Crc32 = std.hash.Crc32;
const Crc64 = std.hash.crc.@"CRC-64/XZ";
const Sha256 = std.crypto.hash.sha2.Sha256;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "lzma_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("lzma_decode", decode),
    native("lzma_encode", encode),
};

const magic = [6]u8{ 0xFD, '7', 'z', 'X', 'Z', 0x00 };

/// The container formats, numbered as `_lzma`'s `FORMAT_` constants.
const Format = enum(u8) { xz = 1, alone = 2, raw = 3 };

/// The bytes of a block check of each type, as the `.xz` format defines them.
fn checkLen(check: u4) u8 {
    const lens = [16]u8{ 0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64 };
    const n = lens[check];
    assert(n <= 64);
    assert(check != 0 or n == 0);
    return n;
}

/// Why a decode stopped early: the input ended, the bytes are invalid, or they use a feature
/// this decoder lacks.
const Failure = error{ More, Corrupt, Unsupported, OutOfMemory };

fn failure(err: anyerror) Failure { // tidy: vtable
    return switch (err) {
        error.EndOfStream => error.More,
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        error.Unsupported => error.Unsupported,
        else => error.Corrupt,
    };
}

/// A decoded stream: its output, the input it used, and its check type.
const Decoded = struct { consumed: u64, check: u4 };

fn readLeb(in: *Reader) Failure!u64 {
    const v = in.takeLeb128(u64) catch |e| return failure(e);
    assert(in.seek > 0);
    return v;
}

/// Verifies a block's check of type `check` over `data`, read from `in`.
fn verifyCheck(in: *Reader, check: u4, data: []const u8) Failure!void {
    const stored = in.take(checkLen(check)) catch |e| return failure(e);
    var digest: [32]u8 = undefined;
    switch (check) {
        0 => return,
        1 => std.mem.writeInt(u32, digest[0..4], Crc32.hash(data), .little),
        4 => std.mem.writeInt(u64, digest[0..8], Crc64.hash(data), .little),
        10 => Sha256.hash(data, &digest, .{}),
        else => return error.Unsupported,
    }
    assert(stored.len <= digest.len);
    if (!std.mem.eql(u8, stored, digest[0..stored.len])) return error.Corrupt;
}

/// Reads one block header and returns its size, after checking that its one filter is LZMA2.
fn blockHeader(in: *Reader, first: u8) Failure!u64 {
    const size: u64 = (@as(u64, first) + 1) * 4;
    const header = in.take(@intCast(size)) catch |e| return failure(e);
    const body = header[0 .. header.len - 4];
    if (Crc32.hash(body) != std.mem.readInt(u32, header[header.len - 4 ..][0..4], .little))
        return error.Corrupt;
    var h: Reader = .fixed(body[1..]);
    const flags = h.takeByte() catch return error.Corrupt;
    if (flags & 0x3c != 0) return error.Unsupported;
    if (flags & 0x03 != 0) return error.Unsupported;
    if (flags & 0x40 != 0) _ = try readLeb(&h);
    if (flags & 0x80 != 0) _ = try readLeb(&h);
    if (try readLeb(&h) != 0x21) return error.Unsupported;
    if (try readLeb(&h) != 1) return error.Corrupt;
    const dict = h.takeByte() catch return error.Corrupt;
    if (dict > 40) return error.Corrupt;
    for (h.buffered()) |b| if (b != 0) return error.Corrupt;
    assert(size % 4 == 0);
    return size;
}

/// Decodes one `.xz` stream from `in` into `out`.
fn decodeXz(in: *Reader, out: *Allocating) Failure!Decoded {
    const head = in.take(12) catch |e| return failure(e);
    if (!std.mem.eql(u8, head[0..6], &magic)) return error.Unsupported;
    if (Crc32.hash(head[6..8]) != std.mem.readInt(u32, head[8..12], .little)) return error.Corrupt;
    if (head[6] != 0 or head[7] & 0xf0 != 0) return error.Unsupported;
    const check: u4 = @intCast(head[7] & 0x0f);
    var blocks: u64 = 0;
    var records: std.ArrayList([2]u64) = .empty;
    defer records.deinit(out.allocator);
    while (true) {
        const first = in.peekByte() catch |e| return failure(e);
        if (first == 0) break;
        const start = in.seek;
        const size = try blockHeader(in, first);
        var lz = lzma2.Decode.init(out.allocator) catch return error.OutOfMemory;
        defer lz.deinit(out.allocator);
        const before = out.writer.end;
        _ = lz.decompress(in, out) catch |e| return failure(e);
        const packed_end = in.seek;
        const pad = (4 - (packed_end - start) % 4) % 4;
        for (in.take(@intCast(pad)) catch |e| return failure(e)) |b| if (b != 0) return error.Corrupt;
        try verifyCheck(in, check, out.writer.buffer[before..out.writer.end]);
        const unpadded = packed_end - start + checkLen(check);
        records.append(out.allocator, .{ unpadded, out.writer.end - before }) catch
            return error.OutOfMemory;
        blocks += 1;
        assert(size > 0);
    }
    const index_size = try decodeIndex(in, records.items);
    try decodeFooter(in, head[6..8], index_size);
    assert(records.items.len == blocks);
    return .{ .consumed = in.seek, .check = check };
}

/// Reads the index and checks it against the blocks, returning its size in bytes.
fn decodeIndex(in: *Reader, records: []const [2]u64) Failure!u64 {
    const start = in.seek;
    in.toss(1);
    if (try readLeb(in) != records.len) return error.Corrupt;
    for (records) |r| {
        if (try readLeb(in) != r[0]) return error.Corrupt;
        if (try readLeb(in) != r[1]) return error.Corrupt;
    }
    const pad = (4 - (in.seek - start) % 4) % 4;
    for (in.take(@intCast(pad)) catch |e| return failure(e)) |b| if (b != 0) return error.Corrupt;
    const crc = Crc32.hash(in.buffer[start..in.seek]);
    const stored = in.takeInt(u32, .little) catch |e| return failure(e);
    if (crc != stored) return error.Corrupt;
    assert((in.seek - start) % 4 == 0);
    return in.seek - start;
}

fn decodeFooter(in: *Reader, flags: []const u8, index_size: u64) Failure!void {
    const foot = in.take(12) catch |e| return failure(e);
    if (Crc32.hash(foot[4..10]) != std.mem.readInt(u32, foot[0..4], .little)) return error.Corrupt;
    const backward = (@as(u64, std.mem.readInt(u32, foot[4..8], .little)) + 1) * 4;
    if (backward != index_size) return error.Corrupt;
    if (!std.mem.eql(u8, foot[8..10], flags)) return error.Corrupt;
    if (!std.mem.eql(u8, foot[10..12], "YZ")) return error.Corrupt;
}

/// Decodes a legacy `.lzma` stream: a 13-byte header, then LZMA1 data.
fn decodeAlone(in: *Reader, out: *Allocating) Failure!Decoded {
    const gpa = out.allocator;
    _ = in.peek(13) catch |e| return failure(e);
    const params = lzma.Decode.Params.readHeader(in, .{}) catch |e| return failure(e);
    var d = lzma.Decompress.initParams(in, gpa, &.{}, params, std.math.maxInt(usize)) catch |e|
        return failure(e);
    defer d.deinit();
    _ = d.reader.streamRemaining(&out.writer) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return failure(d.err orelse error.CorruptInput),
    };
    return .{ .consumed = in.seek, .check = 0 };
}

/// Decodes a raw LZMA2 stream, which ends at its end marker.
fn decodeRaw(in: *Reader, out: *Allocating) Failure!Decoded {
    var lz = lzma2.Decode.init(out.allocator) catch return error.OutOfMemory;
    defer lz.deinit(out.allocator);
    _ = lz.decompress(in, out) catch |e| return failure(e);
    return .{ .consumed = in.seek, .check = 0 };
}

/// `lzma_decode(data, format)`: decodes the stream at the start of `data` and returns
/// `(status, output, consumed, check)`. Status 0 means the stream ended after `consumed`
/// bytes and 1 that it needs more input. Status -1 means unsupported options and -3 invalid
/// data, with no output.
fn decode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "lzma_decode", 2, 2);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const format = num.toI64(vm, a.at(1)) orelse 0;
    if (format < 1 or format > 3) return vm.raiseMsg(.ValueError, "bad format");
    try vm.charge(data.len / 2 + 16);
    var out = Allocating.initCapacity(vm.gpa, @max(64, data.len * 2)) catch
        return vm.raiseMsg(.MemoryError, "");
    defer out.deinit();
    var in: Reader = .fixed(data);
    const fmt: Format = @fromBackingInt(@as(u8, @intCast(format)));
    const done = switch (fmt) {
        .xz => decodeXz(&in, &out),
        .alone => decodeAlone(&in, &out),
        .raw => decodeRaw(&in, &out),
    } catch |e| switch (e) {
        error.More => return result(vm, 1, "", 0, 0),
        error.Corrupt => return result(vm, -3, "", 0, 0),
        error.Unsupported => return result(vm, -1, "", 0, 0),
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
    };
    assert(done.consumed <= data.len);
    return result(vm, 0, out.written(), done.consumed, done.check);
}

fn result(vm: *Vm, status: i64, out: []const u8, consumed: u64, check: u4) Err!Value {
    const b = try seq.newBytes(vm, out);
    const c = try num.fromU64(vm, consumed);
    assert(status >= -3);
    assert(status <= 1);
    return object.newTuple(vm, &.{ Value.small(status).?, b, c, Value.small(check).? });
}

/// The longest LZMA2 chunk stored without compression.
const chunk_max = 1 << 16;

/// Writes `data` as LZMA2 chunks stored without compression, then the end marker.
fn storeChunks(w: *std.Io.Writer, data: []const u8) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < data.len) {
        const n = @min(chunk_max, data.len - at);
        try w.writeByte(if (at == 0) 1 else 2);
        try w.writeInt(u16, @intCast(n - 1), .big);
        try w.writeAll(data[at..][0..n]);
        at += n;
    }
    try w.writeByte(0);
    assert(at == data.len);
}

fn writeLeb(w: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try w.writeByte(@as(u8, @truncate(v)) | 0x80);
    try w.writeByte(@intCast(v));
}

/// Writes the block of `data` and returns its unpadded size, the index records it.
fn writeBlock(w: *std.Io.Writer, data: []const u8, check: u4) std.Io.Writer.Error!u64 {
    // One LZMA2 filter with an 8 MiB dictionary, padded so the header fills 12 bytes.
    const header = [8]u8{ 2, 0, 0x21, 1, 22, 0, 0, 0 };
    try w.writeAll(&header);
    try w.writeInt(u32, Crc32.hash(&header), .little);
    const packed_len = data.len + 3 * ((data.len + chunk_max - 1) / chunk_max) + 1;
    try storeChunks(w, data);
    try w.splatByteAll(0, (4 - (12 + packed_len) % 4) % 4);
    var digest: [32]u8 = undefined;
    switch (check) {
        1 => std.mem.writeInt(u32, digest[0..4], Crc32.hash(data), .little),
        4 => std.mem.writeInt(u64, digest[0..8], Crc64.hash(data), .little),
        10 => Sha256.hash(data, &digest, .{}),
        else => {},
    }
    try w.writeAll(digest[0..checkLen(check)]);
    assert(packed_len > data.len);
    return 12 + packed_len + checkLen(check);
}

/// Writes a whole `.xz` stream of `data` with block checks of type `check`.
fn writeXz(w: *std.Io.Writer, data: []const u8, check: u4) std.Io.Writer.Error!void {
    const flags = [2]u8{ 0, check };
    try w.writeAll(&magic);
    try w.writeAll(&flags);
    try w.writeInt(u32, Crc32.hash(&flags), .little);
    var buf: [32]u8 = undefined;
    var iw: std.Io.Writer = .fixed(&buf);
    try iw.writeByte(0);
    if (data.len == 0) {
        try iw.writeByte(0);
    } else {
        const unpadded = try writeBlock(w, data, check);
        try iw.writeByte(1);
        try writeLeb(&iw, unpadded);
        try writeLeb(&iw, data.len);
    }
    try iw.splatByteAll(0, (4 - iw.end % 4) % 4);
    try w.writeAll(iw.buffered());
    try w.writeInt(u32, Crc32.hash(iw.buffered()), .little);
    var foot: [6]u8 = undefined;
    std.mem.writeInt(u32, foot[0..4], @intCast((iw.end + 4) / 4 - 1), .little);
    foot[4..6].* = flags;
    try w.writeInt(u32, Crc32.hash(&foot), .little);
    try w.writeAll(&foot);
    try w.writeAll("YZ");
}

/// `lzma_encode(data, format, check)`: the whole stream of `data` in the `.xz` format, or a
/// raw LZMA2 stream for format 3.
fn encode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "lzma_encode", 3, 3);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const format = num.toI64(vm, a.at(1)) orelse 0;
    const check = num.toI64(vm, a.at(2)) orelse 99;
    if (format != 1 and format != 3) return vm.raiseMsg(.ValueError, "bad format");
    if (check != 0 and check != 1 and check != 4 and check != 10)
        return vm.raiseMsg(.ValueError, "bad check");
    try vm.charge(data.len / 4 + 16);
    var out = Allocating.initCapacity(vm.gpa, data.len + data.len / 1024 + 128) catch
        return vm.raiseMsg(.MemoryError, "");
    defer out.deinit();
    const w = &out.writer;
    const written = if (format == 3) storeChunks(w, data) else writeXz(w, data, @intCast(check));
    written catch return vm.raiseMsg(.MemoryError, "");
    assert(out.written().len > data.len);
    return seq.newBytes(vm, out.written());
}
