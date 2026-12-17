//! The byte work behind `lib/zlib.py`: deflate streams in the raw, zlib and gzip formats
//! through `std.compress.flate`, and the Adler-32 checksum. These natives keep no state
//! between calls, so a snapshot of the heap holds a whole compressor. A compressor object
//! keeps its input and its flush points, and each flush compresses that input again from the
//! start, which yields the same bytes up to the last flush. A decompressor object keeps the
//! compressed input of its stream and decodes it again from the start, skipping the output it
//! returned before. The compressed bytes differ from zlib's, but any inflater reads them.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const nat_bin = @import("nat_bin.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "zlib_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("zlib_adler32", adler32),
    native("zlib_deflate", deflate),
    native("zlib_inflate", inflate),
};

/// The container a `wbits` value selects. `auto` reads a gzip or a zlib header.
const Format = enum { raw, zlib, gzip, auto };

/// A decoded `wbits`: the container and the window size in bits, 0 for the header's.
const Window = struct { format: Format, bits: u8 };

/// The window of a decompression `wbits`, or null for a value zlib refuses.
fn inflateWindow(wbits: i64) ?Window {
    const w: Window = switch (wbits) {
        0 => .{ .format = .zlib, .bits = 0 },
        8...15 => .{ .format = .zlib, .bits = @intCast(wbits) },
        -15...-8 => .{ .format = .raw, .bits = @intCast(-wbits) },
        16, 24...31 => .{ .format = .gzip, .bits = @intCast(wbits - 16) },
        32, 40...47 => .{ .format = .auto, .bits = @intCast(wbits - 32) },
        else => return null,
    };
    assert(w.bits <= 15);
    assert(w.bits == 0 or w.bits >= 8);
    return w;
}

/// `zlib_adler32(data, value)`: the Adler-32 of `data`, continuing from `value`.
fn adler32(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "zlib_adler32", 2, 2);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const start = num.toI64(vm, a.at(1)) orelse -1;
    if (start < 0 or start > std.math.maxInt(u32)) {
        return vm.raiseMsg(.ValueError, "bad adler32 start");
    }
    try vm.charge(data.len / 64 + 1);
    assert(start >= 0);
    const r = std.hash.Adler32.permute(@intCast(start), data);
    assert(r <= std.math.maxInt(u32));
    return num.fromU64(vm, r);
}

fn crc32Of(data: []const u8) u32 {
    var c: std.hash.Crc32 = .init();
    c.update(data);
    const r = c.final();
    assert(data.len > 0 or r == 0);
    assert(data.len != 1 or r != 0);
    return r;
}

const Allocating = std.Io.Writer.Allocating;
const DeflateError = std.Io.Writer.Error || error{OutOfMemory};

/// The input of one deflate run: the data, the offsets to flush at, and whether to finish.
const Job = struct { data: []const u8, flushes: []const u64, finish: bool };

/// The settings of one deflate run, which `lib/zlib.py` checked.
const DeflateOptions = struct {
    /// 0 to 9, with -1 already read as 6.
    level: u8,
    format: Format,
    window: u8,
    huffman_only: bool,
    dict: ?[]const u8,
};

/// Writes the zlib or gzip header that zlib writes for these settings.
fn writeHeader(w: *std.Io.Writer, o: DeflateOptions) std.Io.Writer.Error!void {
    assert(o.window >= 9);
    const low = o.huffman_only or o.level < 2;
    switch (o.format) {
        .zlib => {
            const level_flags: u16 = if (low) 0 else switch (o.level) {
                0...5 => 1,
                6 => 2,
                else => 3,
            };
            var header: u16 = (8 + (@as(u16, o.window - 8) << 4)) << 8 | level_flags << 6;
            if (o.dict != null) header |= 0x20;
            header += 31 - header % 31;
            try w.writeInt(u16, header, .big);
            if (o.dict) |d| try w.writeInt(u32, std.hash.Adler32.permute(1, d), .big);
        },
        .gzip => {
            const xfl: u8 = if (o.level == 9) 2 else if (low) 4 else 0;
            try w.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, xfl, 3 });
        },
        .raw, .auto => {},
    }
    assert(o.format != .auto);
}

/// Writes the zlib or gzip trailer of `data`.
fn writeTrailer(w: *std.Io.Writer, o: DeflateOptions, data: []const u8) std.Io.Writer.Error!void {
    assert(o.level <= 9);
    switch (o.format) {
        .zlib => try w.writeInt(u32, std.hash.Adler32.permute(1, data), .big),
        .gzip => {
            try w.writeInt(u32, crc32Of(data), .little);
            try w.writeInt(u32, @truncate(data.len), .little);
        },
        .raw, .auto => {},
    }
    assert(o.format != .auto);
}

/// Feeds `data` to the compressor `c`, which writes to `out`, flushing at each offset of
/// `flushes`, and finishes the stream when `finish` is set.
fn feed(comptime C: type, c: *C, out: *std.Io.Writer, job: Job) std.Io.Writer.Error!void {
    const data = job.data;
    var at: u64 = 0;
    for (job.flushes) |p| {
        assert(p >= at);
        assert(p <= data.len);
        try c.writer.writeAll(data[@intCast(at)..@intCast(p)]);
        try c.writer.flush();
        // An empty stored block ends each flush with the marker zlib's flushes end with.
        try out.writeAll(&.{ 0, 0, 0, 0xff, 0xff });
        at = p;
    }
    try c.writer.writeAll(data[@intCast(at)..]);
    if (job.finish) try c.finish();
    assert(at <= data.len);
}

/// Compresses `data` into `out` with the compressor the settings select.
fn compressInto(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    o: DeflateOptions,
    job: Job,
) DeflateError!void {
    const buffer = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(buffer);
    if (o.level == 0) {
        var c = try flate.Compress.Raw.init(out, buffer, .raw);
        return feed(flate.Compress.Raw, &c, out, job);
    }
    if (o.huffman_only or o.window < 15) {
        var c = try flate.Compress.Huffman.init(out, buffer, .raw);
        return feed(flate.Compress.Huffman, &c, out, job);
    }
    const levels = [_]flate.Compress.Options{
        .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9,
    };
    const c = try gpa.create(flate.Compress);
    defer gpa.destroy(c);
    assert(o.level >= 1);
    assert(o.level <= 9);
    c.* = try flate.Compress.init(out, buffer, .raw, levels[o.level - 1]);
    try feed(flate.Compress, c, out, job);
}

/// The flush offsets of a tuple of ints, each within the data and none before the last.
fn flushOffsets(vm: *Vm, t: Value, data_len: u64, out: *std.ArrayList(u64)) Err!void {
    if (!t.isRef() or vm.heap.kind(t.asRef()) != .tuple) {
        return vm.typeError("flushes must be a tuple", .{});
    }
    var last: u64 = 0;
    assert(out.items.len == 0);
    for (object.tupleItems(vm, t.asRef())) |v| {
        const p = num.toI64(vm, v) orelse -1;
        if (p < last or p > data_len) return vm.raiseMsg(.ValueError, "bad flush offset");
        last = @intCast(p);
        out.append(vm.gpa, last) catch return vm.raiseMsg(.MemoryError, "");
    }
    assert(out.items.len == object.tupleItems(vm, t.asRef()).len);
}

/// `zlib_deflate(data, level, wbits, strategy, flushes, finish, zdict)`: the whole stream
/// for `data` from its header, flushed at each offset in the tuple `flushes`, with its final
/// block and trailer when `finish` is true. A zlib stream with `zdict` names the dictionary
/// in its header and uses none of it.
fn deflate(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "zlib_deflate", 7, 7);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const level = num.toI64(vm, a.at(1)) orelse 99;
    const wbits = num.toI64(vm, a.at(2)) orelse 99;
    const strategy = num.toI64(vm, a.at(3)) orelse 99;
    const ok_wbits = (wbits >= 8 and wbits <= 15) or (wbits >= -15 and wbits <= -9) or
        (wbits >= 25 and wbits <= 31);
    if (level < -1 or level > 9 or !ok_wbits or strategy < 0 or strategy > 4) {
        return vm.raiseMsg(.ValueError, "Invalid initialization option");
    }
    const bits: u8 = @intCast(@max(9, @rem(@as(i64, @intCast(@abs(wbits))), 16)));
    const dict = if (a.at(6) == .none) null else try nat_bin.bytesArg(vm, a.at(6));
    const o: DeflateOptions = .{
        .level = if (level < 0) 6 else @intCast(level),
        .format = if (wbits < 0) .raw else if (wbits > 15) .gzip else .zlib,
        .window = bits,
        .huffman_only = strategy == 2,
        .dict = if (wbits > 0 and wbits <= 15) dict else null,
    };
    var flushes: std.ArrayList(u64) = .empty;
    defer flushes.deinit(vm.gpa);
    try flushOffsets(vm, a.at(4), data.len, &flushes);
    try vm.charge(data.len / 4 + 16);
    var aw = std.Io.Writer.Allocating.initCapacity(vm.gpa, 4096) catch
        return vm.raiseMsg(.MemoryError, "");
    defer aw.deinit();
    const job: Job = .{ .data = data, .flushes = flushes.items, .finish = a.at(5) == .true };
    assert(o.window >= 9);
    runDeflate(vm.gpa, &aw.writer, o, job) catch return vm.raiseMsg(.MemoryError, "");
    assert(aw.written().len >= 2 or o.format == .raw);
    return seq.newBytes(vm, aw.written());
}

fn runDeflate(
    gpa: std.mem.Allocator,
    w: *std.Io.Writer,
    o: DeflateOptions,
    job: Job,
) DeflateError!void {
    assert(o.level <= 9);
    try writeHeader(w, o);
    try compressInto(gpa, w, o, job);
    if (job.finish) try writeTrailer(w, o, job.data);
    assert(o.format != .auto);
}

/// The outcome of reading a stream header.
const Header = union(enum) {
    /// The header ends at `len`, and a zlib header names a dictionary by its Adler-32.
    ok: struct { len: u32, format: Format, dict_id: ?u32 },
    more,
    err: []const u8,
};

fn zlibHeader(data: []const u8, window: u8) Header {
    if (data.len < 2) return .more;
    const cmf = data[0];
    const flg = data[1];
    if ((@as(u16, cmf) << 8 | flg) % 31 != 0) return .{ .err = "incorrect header check" };
    if (cmf & 0x0f != 8) return .{ .err = "unknown compression method" };
    const bits = (cmf >> 4) + 8;
    if (bits > 15 or (window != 0 and bits > window)) return .{ .err = "invalid window size" };
    if (flg & 0x20 == 0) return .{ .ok = .{ .len = 2, .format = .zlib, .dict_id = null } };
    if (data.len < 6) return .more;
    const id = std.mem.readInt(u32, data[2..6], .big);
    assert(data.len >= 6);
    assert(flg & 0x20 != 0);
    return .{ .ok = .{ .len = 6, .format = .zlib, .dict_id = id } };
}

/// Skips a zero-terminated field from `at`, or returns null when the data ends first.
fn skipZero(data: []const u8, at: u32) ?u32 {
    const i = std.mem.indexOfScalarPos(u8, data, at, 0) orelse return null;
    assert(i < data.len);
    assert(i >= at);
    return @intCast(i + 1);
}

fn gzipHeader(data: []const u8) Header {
    if (data.len >= 1 and data[0] != 0x1f) return .{ .err = "incorrect header check" };
    if (data.len >= 2 and data[1] != 0x8b) return .{ .err = "incorrect header check" };
    if (data.len >= 3 and data[2] != 8) return .{ .err = "unknown compression method" };
    if (data.len >= 4 and data[3] & 0xe0 != 0) return .{ .err = "unknown header flags set" };
    if (data.len < 10) return .more;
    const flags = data[3];
    var at: u32 = 10;
    if (flags & 4 != 0) {
        if (data.len < at + 2) return .more;
        at += 2 + @as(u32, std.mem.readInt(u16, data[at..][0..2], .little));
        if (data.len < at) return .more;
    }
    if (flags & 8 != 0) at = skipZero(data, at) orelse return .more;
    if (flags & 16 != 0) at = skipZero(data, at) orelse return .more;
    if (flags & 2 != 0) {
        if (data.len < at + 2) return .more;
        const want = std.mem.readInt(u16, data[at..][0..2], .little);
        const crc: u16 = @truncate(crc32Of(data[0..at]));
        if (want != crc) return .{ .err = "header crc mismatch" };
        at += 2;
    }
    assert(at <= data.len);
    assert(at >= 10);
    return .{ .ok = .{ .len = at, .format = .gzip, .dict_id = null } };
}

fn readHeader(data: []const u8, win: Window) Header {
    assert(win.bits <= 15);
    const h: Header = switch (win.format) {
        .raw => .{ .ok = .{ .len = 0, .format = .raw, .dict_id = null } },
        .zlib => zlibHeader(data, win.bits),
        .gzip => gzipHeader(data),
        .auto => blk: {
            if (data.len == 0) break :blk .more;
            if (data[0] == 0x1f) break :blk gzipHeader(data);
            break :blk zlibHeader(data, win.bits);
        },
    };
    assert(h != .ok or h.ok.len <= data.len);
    return h;
}

/// The zlib message of an inflate failure.
fn inflateMessage(e: flate.Decompress.Error) []const u8 {
    const msg = switch (e) {
        error.InvalidBlockType => "invalid block type",
        error.WrongStoredBlockNlen => "invalid stored block lengths",
        error.InvalidMatch => "invalid distance too far back",
        error.InvalidCode => "invalid literal/length code",
        error.InvalidDynamicBlockHeader => "invalid bit length repeat",
        error.OversubscribedHuffmanTree, error.IncompleteHuffmanTree => "invalid code lengths set",
        error.MissingEndOfBlockCode => "invalid code -- missing end-of-block",
        else => "invalid stream",
    };
    assert(msg.len > 0);
    assert(std.ascii.isLower(msg[0]));
    return msg;
}

/// How a decode ended. `end` and `limit` carry the input the body used.
const Body = union(enum) { end: u64, more, limit: u64, err: []const u8 };

/// Decodes the deflate body `body` into `aw`, which holds `dict` as history first, until the
/// stream ends, the input runs out, or `limit` bytes follow the history.
fn inflateBody(
    body: []const u8,
    dict_len: u64,
    limit: u64,
    aw: *Allocating,
) error{WriteFailed}!Body {
    var in: std.Io.Reader = .fixed(body);
    assert(aw.written().len == dict_len);
    var d: flate.Decompress = .init(&in, .raw, &.{});
    while (true) {
        const produced = aw.written().len - dict_len;
        if (d.state == .end) return .{ .end = in.seek };
        if (produced >= limit) return .{ .limit = in.seek + @intFromBool(d.consumed_bits != 0) };
        assert(produced < limit);
        _ = d.reader.stream(&aw.writer, .limited(@intCast(limit - produced))) catch |e| switch (e) {
            error.EndOfStream => return .{ .end = in.seek },
            error.WriteFailed => return error.WriteFailed,
            error.ReadFailed => {
                const de = d.err orelse return .{ .err = "invalid stream" };
                if (de == error.EndOfStream) return .more;
                return .{ .err = inflateMessage(de) };
            },
        };
    }
}

/// The check of a zlib or gzip trailer after the body: null when it matches, `more` when the
/// data ends first.
fn checkTrailer(format: Format, tail: []const u8, out: []const u8) ?Body {
    assert(format != .auto);
    switch (format) {
        .raw, .auto => return null,
        .zlib => {
            if (tail.len < 4) return .more;
            const want = std.mem.readInt(u32, tail[0..4], .big);
            if (want != std.hash.Adler32.permute(1, out)) return .{ .err = "incorrect data check" };
        },
        .gzip => {
            if (tail.len < 8) return .more;
            if (std.mem.readInt(u32, tail[0..4], .little) != crc32Of(out)) {
                return .{ .err = "incorrect data check" };
            }
            const size = std.mem.readInt(u32, tail[4..8], .little);
            if (size != @as(u32, @truncate(out.len))) return .{ .err = "incorrect length check" };
        },
    }
    assert(format == .zlib or format == .gzip);
    return null;
}

fn trailerLen(format: Format) u32 {
    const n: u32 = switch (format) {
        .zlib => 4,
        .gzip => 8,
        .raw, .auto => 0,
    };
    assert(n <= 8);
    assert(n % 4 == 0);
    return n;
}

/// The result tuple of `zlib_inflate`.
fn result(vm: *Vm, status: i64, out: []const u8, consumed: u64) Err!Value {
    const b = try seq.newBytes(vm, out);
    const c = try num.fromU64(vm, consumed);
    assert(status >= -3);
    assert(status <= 2);
    return object.newTuple(vm, &.{ Value.small(status).?, b, c });
}

fn errorResult(vm: *Vm, status: i64, msg: []const u8) Err!Value {
    const s = try text.newStr(vm, msg);
    assert(status < 0);
    assert(status >= -4);
    return object.newTuple(vm, &.{ Value.small(status).?, s, Value.small(0).? });
}

/// `zlib_inflate(data, wbits, zdict, skip, limit)`: decodes the stream at the start of
/// `data` and returns `(status, output, consumed)`. The output leaves out the first `skip`
/// bytes and stops after `limit` more unless `limit` is negative. Status 0 means the stream
/// ended after `consumed` bytes, 1 that it needs more input, and 2 that the limit stopped it
/// after `consumed` bytes. A negative status comes with a message in place of the output:
/// -2 for a missing dictionary, -3 for invalid data and -4 for a `wbits` zlib refuses.
fn inflate(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "zlib_inflate", 5, 5);
    const data = try nat_bin.bytesArg(vm, a.at(0));
    const win = inflateWindow(num.toI64(vm, a.at(1)) orelse 99) orelse
        return errorResult(vm, -4, "");
    const zdict = if (a.at(2) == .none) "" else try nat_bin.bytesArg(vm, a.at(2));
    const skip: u64 = @intCast(@max(0, num.toI64(vm, a.at(3)) orelse 0));
    const limit_i = num.toI64(vm, a.at(4)) orelse -1;
    const hdr = switch (readHeader(data, win)) {
        .more => return result(vm, 1, "", 0),
        .err => |msg| return errorResult(vm, -3, msg),
        .ok => |h| h,
    };
    var dict: []const u8 = if (hdr.format == .raw) zdict else "";
    if (hdr.dict_id) |id| {
        if (zdict.len == 0) return errorResult(vm, -2, "");
        if (std.hash.Adler32.permute(1, zdict) != id) {
            return errorResult(vm, -3, "incorrect data check");
        }
        dict = zdict;
    }
    try vm.charge(data.len / 4 + 16);
    var aw: Allocating = .init(vm.gpa);
    defer aw.deinit();
    aw.writer.writeAll(dict) catch return vm.raiseMsg(.MemoryError, "");
    const limit: u64 = if (limit_i < 0)
        std.math.maxInt(u64)
    else
        skip +| @as(u64, @intCast(limit_i));
    const body = inflateBody(data[hdr.len..], dict.len, limit, &aw) catch
        return vm.raiseMsg(.MemoryError, "");
    const all = aw.written()[dict.len..];
    try vm.charge(all.len / 8);
    const out = all[@min(skip, all.len)..];
    assert(hdr.len <= data.len);
    assert(out.len <= all.len);
    return switch (body) {
        .err => |msg| errorResult(vm, -3, msg),
        .more => result(vm, 1, out, data.len),
        .limit => |c| result(vm, 2, out, hdr.len + c),
        .end => |c| blk: {
            const tail = data[@intCast(hdr.len + c)..];
            if (checkTrailer(hdr.format, tail, all)) |t| switch (t) {
                .err => |msg| break :blk errorResult(vm, -3, msg),
                else => break :blk result(vm, 1, out, data.len),
            };
            break :blk result(vm, 0, out, hdr.len + c + trailerLen(hdr.format));
        },
    };
}
