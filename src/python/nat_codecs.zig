//! The codecs behind `_codecs`, `str.encode` and `bytes.decode`: UTF-8, UTF-16, UTF-32,
//! UTF-7, ASCII, Latin-1, the charmap codecs and the escape codecs, as CPython 3.15 runs
//! them. A decoder or encoder runs from a position and stops at the first error that its
//! error handler cannot settle here. The built-in handlers that need no Python code run
//! inline. Any other handler, `strict` included, stops the run, and `lib/_codecs.py` builds
//! the exception, calls the handler and resumes at the position it returns.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const nat_io = @import("nat_io.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const nat_ucd = @import("nat_ucd.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Buf = text.Buf;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("codec_decode", codecDecode),
    native("codec_encode", codecEncode),
    native("charmap_decode", charmapDecode),
    native("charmap_encode", charmapEncode),
    native("charmap_build", charmapBuild),
    native("escape_decode", escapeDecode),
    native("escape_encode", escapeEncode),
    native("normalize_encoding", normalizeEncoding),
    native("cjk_data", cjkData),
};

/// The mapping tables of the CJK codecs, which `tools/gen_cjk.py` writes and documents.
const cjk_blob = @embedFile("cjk.bin");

comptime {
    assert(std.mem.eql(u8, cjk_blob[0..4], "cjk1"));
    assert(cjk_blob.len > 5 + 4 * @as(usize, cjk_blob[4]));
}

/// The codecs the machine runs natively. The numbers are the `kind` argument of
/// `codec_decode` and `codec_encode` in `lib/_codecs.py`.
pub const Kind = enum(u8) {
    utf8 = 0,
    ascii = 1,
    latin1 = 2,
    utf16le = 3,
    utf16be = 4,
    utf32le = 5,
    utf32be = 6,
    utf7 = 7,
    unicode_escape = 8,
    raw_unicode_escape = 9,
};

/// The error handlers this file settles inline. `other` stops the run.
pub const Handler = enum(u8) { strict, ignore, replace, backslashreplace, xmlcharrefreplace, surrogateescape, surrogatepass, other };

pub fn handlerOf(name: []const u8) Handler {
    const names = [_][]const u8{ "strict", "ignore", "replace", "backslashreplace", "xmlcharrefreplace", "surrogateescape", "surrogatepass" };
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return @fromBackingInt(@as(u8, @intCast(i)));
    }
    return .other;
}

/// An error the handler did not settle: the range of input and the reason.
pub const Stop = struct { start: usize, end: usize, reason: []const u8 };

/// Where a run ended: at `pos`, past the input it consumed, and the error that stopped it.
/// `warn` is the first invalid escape a unicode escape decoder met, or -1.
pub const Result = struct { pos: usize, stop: ?Stop = null, warn: i32 = -1 };

/// A codec of `str.encode` and `bytes.decode` that runs without the registry. UTF-16 and
/// UTF-32 without a byte order write a BOM and read one.
pub const Builtin = struct { kind: Kind, bom: bool = false };

/// Matches the names CPython's encoding fast paths and the matching `encodings` modules accept.
pub fn builtinOf(name: []const u8) ?Builtin {
    var buf: [24]u8 = undefined;
    if (name.len > buf.len) return null;
    var n: usize = 0;
    for (name) |c| {
        if (c == '-' or c == '_' or c == ' ') continue;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    const k = buf[0..n];
    const table = [_]struct { []const u8, Builtin }{
        .{ "utf8", .{ .kind = .utf8 } },                  .{ "u8", .{ .kind = .utf8 } },
        .{ "utf", .{ .kind = .utf8 } },                   .{ "cp65001", .{ .kind = .utf8 } },
        .{ "ascii", .{ .kind = .ascii } },                .{ "usascii", .{ .kind = .ascii } },
        .{ "646", .{ .kind = .ascii } },                  .{ "latin1", .{ .kind = .latin1 } },
        .{ "latin", .{ .kind = .latin1 } },               .{ "iso88591", .{ .kind = .latin1 } },
        .{ "l1", .{ .kind = .latin1 } },                  .{ "8859", .{ .kind = .latin1 } },
        .{ "cp819", .{ .kind = .latin1 } },               .{ "utf16", .{ .kind = .utf16le, .bom = true } },
        .{ "utf16le", .{ .kind = .utf16le } },            .{ "utf16be", .{ .kind = .utf16be } },
        .{ "utf32", .{ .kind = .utf32le, .bom = true } }, .{ "utf32le", .{ .kind = .utf32le } },
        .{ "utf32be", .{ .kind = .utf32be } },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], k)) return e[1];
    return null;
}

fn isSurrogate(c: u32) bool {
    return c >= 0xD800 and c <= 0xDFFF;
}

/// Whether WTF-8 text holds a lone surrogate, which starts with 0xED and a byte of at least
/// 0xA0. Valid UTF-8 never has that pair.
fn hasSurrogate(bytes: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, i, 0xED)) |at| {
        assert(at + 2 < bytes.len);
        if (bytes[at + 1] >= 0xA0) return true;
        i = at + 3;
    }
    return false;
}

// Decoding.

/// Decodes `data` from `pos` into `out`. With `final` false, a sequence cut at the end stays
/// unconsumed. The caller owns `out`, and `data` must not move while this runs.
pub fn decode(vm: *Vm, kind: Kind, data: []const u8, pos: usize, final: bool, handler: Handler, out: *Buf) Err!Result {
    assert(pos <= data.len);
    try vm.charge((data.len - pos) / 8 + 1);
    const r = switch (kind) {
        .utf8 => try decodeUtf8(data, pos, final, handler, out),
        .ascii, .latin1 => try decodeByte(data, pos, kind == .ascii, handler, out),
        .utf16le, .utf16be => try decodeUtf16(data, pos, final, kind == .utf16be, handler, out),
        .utf32le, .utf32be => try decodeUtf32(data, pos, final, kind == .utf32be, handler, out),
        .utf7 => try decodeUtf7(data, pos, final, handler, out),
        .unicode_escape => try decodeEscape(vm, data, pos, final, handler, out),
        .raw_unicode_escape => try decodeRawEscape(data, pos, final, handler, out),
    };
    assert(r.pos <= data.len);
    return r;
}

/// Settles a decoding error with a built-in handler: the position to resume at, or null.
fn fixDecode(handler: Handler, kind: Kind, data: []const u8, stop: Stop, out: *Buf) Err!?usize {
    assert(stop.start < stop.end or stop.end == data.len);
    switch (handler) {
        .ignore => return stop.end,
        .replace => {
            try out.cp(0xFFFD);
            return stop.end;
        },
        .backslashreplace => {
            for (data[stop.start..stop.end]) |b| try out.print("\\x{x:0>2}", .{b});
            return stop.end;
        },
        .surrogateescape => {
            var i = stop.start;
            while (i < stop.end and i - stop.start < 4 and data[i] >= 0x80) : (i += 1) try out.cp(0xDC00 + @as(u21, data[i]));
            return if (i == stop.start) null else i;
        },
        .surrogatepass => {
            const c = surrogateAt(kind, data, stop.start) orelse return null;
            try out.cp(c.cp);
            return stop.start + c.len;
        },
        else => return null,
    }
}

const Unit = struct { cp: u21, len: usize };

/// The surrogate a UTF codec's `surrogatepass` reads at `i`, if one is there.
fn surrogateAt(kind: Kind, data: []const u8, i: usize) ?Unit {
    const rest = data[i..];
    const unit: Unit = switch (kind) {
        .utf8 => blk: {
            if (rest.len < 3 or rest[0] & 0xF0 != 0xE0 or rest[1] & 0xC0 != 0x80 or rest[2] & 0xC0 != 0x80) return null;
            const c = (@as(u21, rest[0] & 0x0F) << 12) | (@as(u21, rest[1] & 0x3F) << 6) | (rest[2] & 0x3F);
            break :blk .{ .cp = c, .len = 3 };
        },
        .utf16le, .utf16be => blk: {
            if (rest.len < 2) return null;
            break :blk .{ .cp = @intCast(readUnit(rest, 2, kind == .utf16be)), .len = 2 };
        },
        .utf32le, .utf32be => blk: {
            if (rest.len < 4) return null;
            const c = readUnit(rest, 4, kind == .utf32be);
            if (c > 0x10FFFF) return null;
            break :blk .{ .cp = @intCast(c), .len = 4 };
        },
        else => return null,
    };
    return if (isSurrogate(unit.cp)) unit else null;
}

fn readUnit(bytes: []const u8, comptime size: usize, big: bool) u32 {
    assert(bytes.len >= size);
    const endian: std.lang.Endian = if (big) .big else .little;
    if (size == 2) return std.mem.readInt(u16, bytes[0..2], endian);
    return std.mem.readInt(u32, bytes[0..4], endian);
}

fn decodeByte(data: []const u8, pos: usize, ascii: bool, handler: Handler, out: *Buf) Err!Result {
    var i = pos;
    while (i < data.len) {
        const c = data[i];
        if (c < 0x80 or !ascii) {
            try out.cp(c);
            i += 1;
            continue;
        }
        const stop: Stop = .{ .start = i, .end = i + 1, .reason = "ordinal not in range(128)" };
        i = try fixDecode(handler, .ascii, data, stop, out) orelse return .{ .pos = i, .stop = stop };
    }
    assert(i == data.len);
    return .{ .pos = i };
}

/// The length of the UTF-8 sequence that starts with `c`, or 0 for an invalid start byte.
fn utf8Len(c: u8) usize {
    if (c >= 0xC2 and c < 0xE0) return 2;
    if (c >= 0xE0 and c < 0xF0) return 3;
    if (c >= 0xF0 and c < 0xF5) return 4;
    return 0;
}

/// Whether `b` may follow the start byte `c` as the second byte of a sequence.
fn secondOk(c: u8, b: u8) bool {
    if (b & 0xC0 != 0x80) return false;
    if (c == 0xE0) return b >= 0xA0;
    if (c == 0xED) return b < 0xA0;
    if (c == 0xF0) return b >= 0x90;
    if (c == 0xF4) return b < 0x90;
    return true;
}

/// The bytes of the valid prefix of the sequence at `i`, which CPython's errors cover.
fn utf8Prefix(data: []const u8, i: usize, n: usize) usize {
    var k: usize = 1;
    if (i + 1 >= data.len or !secondOk(data[i], data[i + 1])) return k;
    k = 2;
    while (k < n and i + k < data.len and data[i + k] & 0xC0 == 0x80) k += 1;
    return k;
}

fn decodeUtf8(data: []const u8, pos: usize, final: bool, handler: Handler, out: *Buf) Err!Result {
    var i = pos;
    while (i < data.len) {
        const c = data[i];
        if (c < 0x80) {
            try out.byte(c);
            i += 1;
            continue;
        }
        const n = utf8Len(c);
        const k = if (n == 0) 0 else utf8Prefix(data, i, n);
        if (n != 0 and k == n) {
            try out.add(data[i .. i + n]);
            i += n;
            continue;
        }
        const stop: Stop = blk: {
            if (n == 0) break :blk .{ .start = i, .end = i + 1, .reason = "invalid start byte" };
            // A cut surrogate stays unconsumed, so `surrogatepass` can join it to the next run.
            if (!final and c == 0xED and data.len - i == 2 and data[i + 1] & 0xC0 == 0x80) return .{ .pos = i };
            if (i + k == data.len) {
                if (!final) return .{ .pos = i };
                break :blk .{ .start = i, .end = data.len, .reason = "unexpected end of data" };
            }
            break :blk .{ .start = i, .end = i + k, .reason = "invalid continuation byte" };
        };
        i = try fixDecode(handler, .utf8, data, stop, out) orelse return .{ .pos = i, .stop = stop };
    }
    assert(i == data.len);
    return .{ .pos = i };
}

fn decodeUtf16(data: []const u8, pos: usize, final: bool, big: bool, handler: Handler, out: *Buf) Err!Result {
    const kind: Kind = if (big) .utf16be else .utf16le;
    var i = pos;
    while (i < data.len) {
        const stop: Stop = blk: {
            if (data.len - i < 2) {
                if (!final) return .{ .pos = i };
                break :blk .{ .start = i, .end = data.len, .reason = "truncated data" };
            }
            const u = readUnit(data[i..], 2, big);
            if (!isSurrogate(u)) {
                try out.cp(@intCast(u));
                i += 2;
                continue;
            }
            if (u >= 0xDC00) break :blk .{ .start = i, .end = i + 2, .reason = "illegal encoding" };
            if (data.len - i < 4) {
                if (!final) return .{ .pos = i };
                break :blk .{ .start = i, .end = data.len, .reason = "unexpected end of data" };
            }
            const v = readUnit(data[i + 2 ..], 2, big);
            if (v < 0xDC00 or v > 0xDFFF) break :blk .{ .start = i, .end = i + 2, .reason = "illegal UTF-16 surrogate" };
            try out.cp(@intCast(0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00)));
            i += 4;
            continue;
        };
        i = try fixDecode(handler, kind, data, stop, out) orelse return .{ .pos = i, .stop = stop };
    }
    assert(i == data.len);
    return .{ .pos = i };
}

fn decodeUtf32(data: []const u8, pos: usize, final: bool, big: bool, handler: Handler, out: *Buf) Err!Result {
    const kind: Kind = if (big) .utf32be else .utf32le;
    var i = pos;
    while (i < data.len) {
        const stop: Stop = blk: {
            if (data.len - i < 4) {
                if (!final) return .{ .pos = i };
                break :blk .{ .start = i, .end = data.len, .reason = "truncated data" };
            }
            const u = readUnit(data[i..], 4, big);
            if (u > 0x10FFFF) break :blk .{ .start = i, .end = i + 4, .reason = "code point not in range(0x110000)" };
            if (isSurrogate(u)) break :blk .{ .start = i, .end = i + 4, .reason = "code point in surrogate code point range(0xd800, 0xe000)" };
            try out.cp(@intCast(u));
            i += 4;
            continue;
        };
        i = try fixDecode(handler, kind, data, stop, out) orelse return .{ .pos = i, .stop = stop };
    }
    assert(i == data.len);
    return .{ .pos = i };
}

fn isBase64(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '+' or c == '/';
}

fn fromBase64(c: u8) u32 {
    assert(isBase64(c));
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    return if (c == '+') 62 else 63;
}

const Utf7 = struct {
    in_shift: bool = false,
    bits: u5 = 0,
    buffer: u32 = 0,
    surrogate: u21 = 0,
    shift_start: usize = 0,
    shift_out: usize = 0,
};

/// Takes one base64 character of a shift sequence and writes each UTF-16 unit it completes.
fn utf7Base64(st: *Utf7, c: u8, out: *Buf) Err!void {
    st.buffer = (st.buffer << 6) | fromBase64(c);
    st.bits += 6;
    if (st.bits < 16) return;
    const unit: u21 = @intCast((st.buffer >> (st.bits - 16)) & 0xFFFF);
    st.bits -= 16;
    st.buffer &= (@as(u32, 1) << st.bits) - 1;
    if (st.surrogate != 0) {
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            try out.cp(0x10000 + ((st.surrogate - 0xD800) << 10) + (unit - 0xDC00));
            st.surrogate = 0;
            return;
        }
        try out.cp(st.surrogate);
        st.surrogate = 0;
    }
    if (unit >= 0xD800 and unit <= 0xDBFF) st.surrogate = unit else try out.cp(unit);
}

/// Leaves a shift sequence at the character `c`: the error it ends with, if any.
fn utf7Leave(st: *Utf7, c: u8, i: *usize, out: *Buf) Err!?[]const u8 {
    st.in_shift = false;
    if (st.bits >= 6) {
        i.* += 1;
        return "partial character in shift sequence";
    }
    if (st.bits > 0 and st.buffer != 0) {
        i.* += 1;
        return "non-zero padding bits in shift sequence";
    }
    if (st.surrogate != 0 and c < 0x80 and c != '+') try out.cp(st.surrogate);
    st.surrogate = 0;
    if (c == '-') i.* += 1;
    return null;
}

fn decodeUtf7(data: []const u8, pos: usize, final: bool, handler: Handler, out: *Buf) Err!Result {
    var st: Utf7 = .{};
    var i = pos;
    var start = pos;
    while (i < data.len) {
        const c = data[i];
        const reason: []const u8 = blk: {
            if (st.in_shift) {
                if (isBase64(c)) {
                    try utf7Base64(&st, c, out);
                    i += 1;
                    continue;
                }
                break :blk try utf7Leave(&st, c, &i, out) orelse continue;
            }
            start = i;
            i += 1;
            if (c == '+') {
                if (i < data.len and data[i] == '-') {
                    i += 1;
                    try out.byte('+');
                    continue;
                }
                if (i < data.len and !isBase64(data[i])) {
                    i += 1;
                    break :blk "ill-formed sequence";
                }
                st = .{ .in_shift = true, .shift_start = start, .shift_out = out.items().len };
                continue;
            }
            if (c < 0x80) {
                try out.byte(c);
                continue;
            }
            break :blk "unexpected special character";
        };
        const stop: Stop = .{ .start = start, .end = i, .reason = reason };
        i = try fixDecode(handler, .utf7, data, stop, out) orelse return .{ .pos = start, .stop = stop };
    }
    return utf7End(&st, data, final, handler, out);
}

/// Ends a UTF-7 run: an unfinished shift sequence is an error when `final`, and otherwise
/// stays unconsumed with its output taken back.
fn utf7End(st: *Utf7, data: []const u8, final: bool, handler: Handler, out: *Buf) Err!Result {
    if (!st.in_shift) return .{ .pos = data.len };
    if (!final) {
        out.list.shrinkRetainingCapacity(st.shift_out);
        return .{ .pos = st.shift_start };
    }
    if (st.surrogate != 0 or st.bits >= 6 or (st.bits > 0 and st.buffer != 0)) {
        const stop: Stop = .{ .start = st.shift_start, .end = data.len, .reason = "unterminated shift sequence" };
        const next = try fixDecode(handler, .utf7, data, stop, out) orelse return .{ .pos = st.shift_start, .stop = stop };
        // A handler that resumes inside the input runs the rest as a new run.
        assert(next == data.len);
    }
    return .{ .pos = data.len };
}

fn hexDigit(c: u8) ?u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Reads `count` hex digits at `i.*`: the value, or null when a digit is missing or wrong.
/// `i.*` stops at the first byte that is not a digit.
fn readHex(data: []const u8, i: *usize, count: usize) ?u32 {
    var v: u32 = 0;
    var n: usize = 0;
    while (n < count) : (n += 1) {
        if (i.* >= data.len) return null;
        const d = hexDigit(data[i.*]) orelse return null;
        v = (v << 4) | d;
        i.* += 1;
    }
    return v;
}

const EscapeStep = union(enum) { ok, incomplete: []const u8, bad: []const u8 };

/// Decodes the escape after the backslash at `i.* - 1`, as the unicode escape codec does.
fn escapeOne(vm: *Vm, data: []const u8, i: *usize, warn: *i32, out: *Buf) Err!EscapeStep {
    if (i.* >= data.len) return .{ .incomplete = "\\ at end of string" };
    const c = data[i.*];
    i.* += 1;
    const simple: ?u8 = switch (c) {
        '\\', '\'', '"' => c,
        'b' => 8,
        'f' => 12,
        't' => '\t',
        'n' => '\n',
        'r' => '\r',
        'v' => 11,
        'a' => 7,
        else => null,
    };
    if (simple) |s| {
        try out.byte(s);
        return .ok;
    }
    switch (c) {
        '\n' => return .ok,
        '0'...'7' => {
            var v: u32 = c - '0';
            var n: usize = 1;
            while (n < 3 and i.* < data.len and data[i.*] >= '0' and data[i.*] <= '7') : (n += 1) {
                v = (v << 3) + (data[i.*] - '0');
                i.* += 1;
            }
            if (v > 0o377 and warn.* == -1) warn.* = @intCast(v);
            try out.cp(@intCast(v));
            return .ok;
        },
        'x', 'u', 'U' => {
            const count: usize = if (c == 'x') 2 else if (c == 'u') 4 else 8;
            const msg: []const u8 = if (c == 'x') "truncated \\xXX escape" else if (c == 'u') "truncated \\uXXXX escape" else "truncated \\UXXXXXXXX escape";
            const v = readHex(data, i, count) orelse
                return if (i.* >= data.len) .{ .incomplete = msg } else .{ .bad = msg };
            if (v > 0x10FFFF) return .{ .bad = "illegal Unicode character" };
            try out.cp(@intCast(v));
            return .ok;
        },
        'N' => return escapeName(vm, data, i, out),
        else => {
            if (warn.* == -1) warn.* = c;
            try out.byte('\\');
            try out.cp(c);
            return .ok;
        },
    }
}

/// Decodes `\N{name}` with the character database.
fn escapeName(vm: *Vm, data: []const u8, i: *usize, out: *Buf) Err!EscapeStep {
    const msg = "malformed \\N character escape";
    if (i.* >= data.len) return .{ .incomplete = msg };
    if (data[i.*] != '{') return .{ .bad = msg };
    i.* += 1;
    const start = i.*;
    while (i.* < data.len and data[i.*] != '}') i.* += 1;
    if (i.* >= data.len) return .{ .incomplete = msg };
    const name = data[start..i.*];
    if (name.len == 0) return .{ .bad = msg };
    i.* += 1;
    const c = try nat_ucd.lookupName(vm, name, false) orelse return .{ .bad = "unknown Unicode character name" };
    assert(c.len == 1);
    try out.cp(c.cps[0]);
    return .ok;
}

fn decodeEscape(vm: *Vm, data: []const u8, pos: usize, final: bool, handler: Handler, out: *Buf) Err!Result {
    var warn: i32 = -1;
    var i = pos;
    while (i < data.len) {
        const c = data[i];
        i += 1;
        if (c != '\\') {
            try out.cp(c);
            continue;
        }
        const start = i - 1;
        const reason = switch (try escapeOne(vm, data, &i, &warn, out)) {
            .ok => continue,
            .incomplete => |m| blk: {
                if (!final) return .{ .pos = start, .warn = warn };
                break :blk m;
            },
            .bad => |m| m,
        };
        const stop: Stop = .{ .start = start, .end = i, .reason = reason };
        i = try fixDecode(handler, .unicode_escape, data, stop, out) orelse return .{ .pos = start, .stop = stop, .warn = warn };
    }
    return .{ .pos = i, .warn = warn };
}

fn decodeRawEscape(data: []const u8, pos: usize, final: bool, handler: Handler, out: *Buf) Err!Result {
    var i = pos;
    while (i < data.len) {
        const c = data[i];
        i += 1;
        const start = i - 1;
        if (c != '\\') {
            try out.cp(c);
            continue;
        }
        if (i >= data.len) {
            if (!final) return .{ .pos = start };
            try out.byte('\\');
            continue;
        }
        const e = data[i];
        i += 1;
        if (e != 'u' and e != 'U') {
            try out.byte('\\');
            try out.cp(e);
            continue;
        }
        const msg: []const u8 = if (e == 'u') "truncated \\uXXXX escape" else "truncated \\UXXXXXXXX escape";
        const reason: []const u8 = blk: {
            const v = readHex(data, &i, if (e == 'u') 4 else 8) orelse {
                if (i >= data.len and !final) return .{ .pos = start };
                break :blk msg;
            };
            if (v > 0x10FFFF) break :blk "\\Uxxxxxxxx out of range";
            try out.cp(@intCast(v));
            continue;
        };
        const stop: Stop = .{ .start = start, .end = i, .reason = reason };
        i = try fixDecode(handler, .raw_unicode_escape, data, stop, out) orelse return .{ .pos = start, .stop = stop };
    }
    return .{ .pos = i };
}

// Encoding.

/// A position in a string: its byte offset and its code point index.
const Pos = struct { byte: usize, char: usize };

/// Encodes the WTF-8 text `s` from code point `pos` into `out`. Error ranges count code points.
pub fn encode(vm: *Vm, kind: Kind, s: []const u8, pos: usize, handler: Handler, out: *Buf) Err!Result {
    try vm.charge((s.len) / 8 + 1);
    var p: Pos = .{ .byte = text.offsetIn(s, @intCast(pos)), .char = pos };
    switch (kind) {
        .utf7 => {
            try encodeUtf7(s[p.byte..], out);
            return .{ .pos = pos + text.countChars(s[p.byte..]) };
        },
        .unicode_escape, .raw_unicode_escape => {
            try encodeEscape(s[p.byte..], kind == .raw_unicode_escape, out);
            return .{ .pos = pos + text.countChars(s[p.byte..]) };
        },
        else => {},
    }
    while (p.byte < s.len) {
        var next = p.byte;
        const c = text.nextCp(s, &next);
        if (encodable(kind, c)) {
            try emit(kind, c, s[p.byte..next], out);
            p = .{ .byte = next, .char = p.char + 1 };
            continue;
        }
        const end = errorEnd(kind, s, p);
        const used = try fixEncode(handler, kind, s[p.byte..end.byte], out);
        if (used < end.byte - p.byte) {
            const at = p.char + text.countChars(s[p.byte..][0..used]);
            return .{ .pos = at, .stop = .{ .start = at, .end = end.char, .reason = encodeReason(kind) } };
        }
        p = end;
    }
    assert(p.byte == s.len);
    return .{ .pos = p.char };
}

fn encodable(kind: Kind, c: u21) bool {
    return switch (kind) {
        .ascii => c < 0x80,
        .latin1 => c < 0x100,
        else => !isSurrogate(c),
    };
}

fn encodeReason(kind: Kind) []const u8 {
    return switch (kind) {
        .ascii => "ordinal not in range(128)",
        .latin1 => "ordinal not in range(256)",
        else => "surrogates not allowed",
    };
}

/// The end of an error that starts at `p`: one character for UTF-16 and UTF-32, the run of
/// characters the codec cannot encode for the others.
fn errorEnd(kind: Kind, s: []const u8, p: Pos) Pos {
    var e = p;
    while (e.byte < s.len) {
        var next = e.byte;
        const c = text.nextCp(s, &next);
        if (encodable(kind, c)) break;
        e = .{ .byte = next, .char = e.char + 1 };
        if (kind != .utf8 and kind != .ascii and kind != .latin1) break;
    }
    assert(e.char > p.char);
    return e;
}

/// Writes one code point in the codec's units. `raw` holds its WTF-8 bytes.
fn emit(kind: Kind, c: u21, raw: []const u8, out: *Buf) Err!void {
    switch (kind) {
        .utf8 => try out.add(raw),
        .ascii, .latin1 => try out.byte(@intCast(c)),
        .utf16le, .utf16be => {
            if (c >= 0x10000) {
                try emitUnit(kind, 0xD800 + ((c - 0x10000) >> 10), out);
                try emitUnit(kind, 0xDC00 + ((c - 0x10000) & 0x3FF), out);
            } else try emitUnit(kind, c, out);
        },
        .utf32le, .utf32be => try emitUnit(kind, c, out),
        else => unreachable,
    }
}

fn emitUnit(kind: Kind, u: u32, out: *Buf) Err!void {
    var tmp: [4]u8 = undefined;
    switch (kind) {
        .utf16le, .utf16be => {
            std.mem.writeInt(u16, tmp[0..2], @intCast(u), if (kind == .utf16be) .big else .little);
            try out.add(tmp[0..2]);
        },
        .utf32le, .utf32be => {
            std.mem.writeInt(u32, tmp[0..4], u, if (kind == .utf32be) .big else .little);
            try out.add(tmp[0..4]);
        },
        else => try out.byte(@intCast(u)),
    }
}

/// Writes ASCII replacement text in the codec's units.
fn emitAscii(kind: Kind, bytes: []const u8, out: *Buf) Err!void {
    for (bytes) |b| try emitUnit(kind, b, out);
}

/// Settles an encoding error over the characters `bad` with a built-in handler. Returns the
/// bytes of `bad` it settled: all of them, none, or for `surrogateescape` the characters
/// before the first it cannot escape, as CPython's encoders do.
fn fixEncode(handler: Handler, kind: Kind, bad: []const u8, out: *Buf) Err!usize {
    assert(bad.len > 0);
    var i: usize = 0;
    var tmp: [16]u8 = undefined;
    switch (handler) {
        .ignore => return bad.len,
        .surrogateescape => {
            if (kind != .utf8 and kind != .ascii and kind != .latin1) return 0;
            while (i < bad.len) {
                var next = i;
                const b = escapedByte(text.nextCp(bad, &next)) orelse break;
                try out.byte(b);
                i = next;
            }
            return i;
        },
        .surrogatepass => {
            if (kind == .ascii or kind == .latin1) return 0;
            while (i < bad.len) if (!isSurrogate(text.nextCp(bad, &i))) return 0;
            i = 0;
            while (i < bad.len) {
                const start = i;
                const c = text.nextCp(bad, &i);
                if (kind == .utf8) try out.add(bad[start..i]) else try emitUnit(kind, c, out);
            }
            return bad.len;
        },
        .replace, .backslashreplace, .xmlcharrefreplace => {
            while (i < bad.len) {
                const c = text.nextCp(bad, &i);
                const rep: []const u8 = switch (handler) {
                    .replace => "?",
                    .xmlcharrefreplace => std.fmt.bufPrint(&tmp, "&#{d};", .{c}) catch unreachable,
                    else => backslashed(c, &tmp),
                };
                try emitAscii(kind, rep, out);
            }
            return bad.len;
        },
        else => return 0,
    }
}

fn escapedByte(c: u21) ?u8 {
    if (c < 0xDC80 or c > 0xDCFF) return null;
    return @intCast(c - 0xDC00);
}

/// `\xNN`, `\uNNNN` or `\UNNNNNNNN` for `c`, in `tmp`.
fn backslashed(c: u21, tmp: *[16]u8) []const u8 {
    const r = if (c < 0x100)
        std.fmt.bufPrint(tmp, "\\x{x:0>2}", .{c})
    else if (c < 0x10000)
        std.fmt.bufPrint(tmp, "\\u{x:0>4}", .{c})
    else
        std.fmt.bufPrint(tmp, "\\U{x:0>8}", .{c});
    const out = r catch unreachable;
    assert(out.len >= 4);
    return out;
}

fn encodeEscape(s: []const u8, raw: bool, out: *Buf) Err!void {
    var tmp: [16]u8 = undefined;
    var i: usize = 0;
    while (i < s.len) {
        const c = text.nextCp(s, &i);
        if (c >= 0x100) {
            try out.add(backslashed(c, &tmp));
        } else if (raw) {
            try out.byte(@intCast(c));
        } else switch (c) {
            '\\' => try out.add("\\\\"),
            '\t' => try out.add("\\t"),
            '\n' => try out.add("\\n"),
            '\r' => try out.add("\\r"),
            ' '...'[', ']'...0x7e => try out.byte(@intCast(c)),
            else => try out.add(backslashed(c, &tmp)),
        }
    }
    assert(i == s.len);
}

/// The classes of ASCII for UTF-7: 0 and 1 and 2 encode directly, 3 needs base64.
const utf7_class = blk: {
    var t: [128]u2 = @splat(3);
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'(),-./:?") |c| t[c] = 0;
    for ("!\"#$%&*;<=>@[]^_`{|}") |c| t[c] = 1;
    for (" \t\r\n") |c| t[c] = 2;
    break :blk t;
};

fn toBase64(v: u32) u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    return alphabet[v & 0x3F];
}

fn encodeUtf7(s: []const u8, out: *Buf) Err!void {
    var in_shift = false;
    var bits: u6 = 0;
    var buffer: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = text.nextCp(s, &i);
        const direct = c > 0 and c < 128 and utf7_class[c] != 3;
        if (in_shift and direct) {
            if (bits > 0) try out.byte(toBase64(buffer << @intCast(6 - bits)));
            bits = 0;
            buffer = 0;
            in_shift = false;
            if (isBase64(@intCast(c)) or c == '-') try out.byte('-');
            try out.byte(@intCast(c));
            continue;
        }
        if (!in_shift) {
            if (c == '+') {
                try out.add("+-");
                continue;
            }
            if (direct) {
                try out.byte(@intCast(c));
                continue;
            }
            try out.byte('+');
            in_shift = true;
        }
        var units: [2]u32 = .{ c, 0 };
        var n: usize = 1;
        if (c >= 0x10000) {
            units = .{ 0xD800 + ((c - 0x10000) >> 10), 0xDC00 + ((c - 0x10000) & 0x3FF) };
            n = 2;
        }
        for (units[0..n]) |u| {
            bits += 16;
            buffer = (buffer << 16) | u;
            while (bits >= 6) {
                try out.byte(toBase64(buffer >> @intCast(bits - 6)));
                bits -= 6;
            }
        }
    }
    if (bits > 0) try out.byte(toBase64(buffer << @intCast(6 - bits)));
    if (in_shift) try out.byte('-');
}

// The natives.

fn kindArg(vm: *Vm, v: Value) Err!Kind {
    if (!v.isSmall() or v.asSmall() < 0 or v.asSmall() > 9) return vm.raiseMsg(.ValueError, "bad codec");
    return @fromBackingInt(@as(u8, @intCast(v.asSmall())));
}

fn bytesArg(vm: *Vm, v: Value) Err![]const u8 {
    if (!seq.isBytes(vm, v)) return vm.typeError("a bytes-like object is required, not '{s}'", .{object.typeName(vm, v)});
    return seq.bytesOf(vm, v);
}

fn strArg(vm: *Vm, v: Value) Err![]const u8 {
    if (!text.isStr(vm, v)) return vm.typeError("expected str, not {s}", .{object.typeName(vm, v)});
    return text.slice(vm, v);
}

fn posArg(vm: *Vm, v: Value, limit: usize) Err!usize {
    if (!v.isSmall() or v.asSmall() < 0 or v.asSmall() > limit) return vm.raiseMsg(.IndexError, "position out of bounds");
    return @intCast(v.asSmall());
}

/// The `(start, end, reason)` of a stop, or None.
fn stopValue(vm: *Vm, stop: ?Stop) Err!Value {
    const s = stop orelse return .none;
    assert(s.start <= s.end);
    return object.newTuple(vm, &.{ try num.fromU64(vm, s.start), try num.fromU64(vm, s.end), try text.newStr(vm, s.reason) });
}

/// `codec_decode(kind, data, errors, final, pos)`: `(text, pos, stop, warn)`.
fn codecDecode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "codec_decode", 5, 5);
    const kind = try kindArg(vm, a.at(0));
    const data = try bytesArg(vm, a.at(1));
    const handler = handlerOf(try strArg(vm, a.at(2)));
    const pos = try posArg(vm, a.at(4), data.len);
    var out = Buf.init(vm);
    defer out.deinit();
    const r = try decode(vm, kind, data, pos, a.at(3) == .true, handler, &out);
    const warn: Value = Value.small(r.warn).?;
    return object.newTuple(vm, &.{ try out.toStr(), try num.fromU64(vm, r.pos), try stopValue(vm, r.stop), warn });
}

/// `codec_encode(kind, text, errors, pos)`: `(bytes, pos, stop)`.
fn codecEncode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "codec_encode", 4, 4);
    const kind = try kindArg(vm, a.at(0));
    const s = try strArg(vm, a.at(1));
    const handler = handlerOf(try strArg(vm, a.at(2)));
    const pos = try posArg(vm, a.at(3), text.len(vm, a.at(1)));
    var out = Buf.init(vm);
    defer out.deinit();
    const r = try encode(vm, kind, s, pos, handler, &out);
    return object.newTuple(vm, &.{ try seq.newBytes(vm, out.items()), try num.fromU64(vm, r.pos), try stopValue(vm, r.stop) });
}

/// Runs a built-in codec for `str.encode`: the bytes, or null when an error stopped it and
/// the caller must take the Python path, which raises or calls the handler.
pub fn encodeStr(vm: *Vm, s: Value, codec: Builtin, errors: []const u8) Err!?Value {
    const bytes = text.slice(vm, s);
    const ascii = bytes.len == text.len(vm, s);
    const same = switch (codec.kind) {
        .utf8 => !codec.bom and !hasSurrogate(bytes),
        .ascii, .latin1 => ascii,
        else => false,
    };
    if (same) {
        // The text is its own encoding. The fuel matches what `encode` charges.
        try vm.charge(bytes.len / 8 + 1);
        return try seq.newBytes(vm, bytes);
    }
    var out = Buf.init(vm);
    defer out.deinit();
    if (codec.bom) try emitUnit(codec.kind, 0xFEFF, &out);
    const r = try encode(vm, codec.kind, text.slice(vm, s), 0, handlerOf(errors), &out);
    if (r.stop != null) return null;
    return try seq.newBytes(vm, out.items());
}

/// Runs a built-in codec for `bytes.decode`: the text, or null as for `encodeStr`.
pub fn decodeBytes(vm: *Vm, data: []const u8, codec: Builtin, errors: []const u8) Err!?Value {
    var kind = codec.kind;
    var start: usize = 0;
    if (codec.bom) {
        const n: usize = if (kind == .utf16le) 2 else 4;
        if (data.len >= n) {
            const le = (if (n == 2) readUnit(data, 2, false) else readUnit(data, 4, false)) == 0xFEFF;
            const be = (if (n == 2) readUnit(data, 2, true) else readUnit(data, 4, true)) == 0xFEFF;
            if (le or be) start = n;
            if (be) kind = if (kind == .utf16le) .utf16be else .utf32be;
        }
    }
    // Valid UTF-8 is its own text, so it becomes a string at once, for the fuel `decode`
    // charges.
    if (kind == .utf8) if (nat_io.utf8Kind(data)) |ascii| {
        try vm.charge(data.len / 8 + 1);
        return try text.newSub(vm, data, ascii);
    };
    var out = Buf.init(vm);
    defer out.deinit();
    const r = try decode(vm, kind, data, start, true, handlerOf(errors), &out);
    if (r.stop != null) return null;
    return try out.toStr();
}

// Charmap.

fn undefinedStop(i: usize, end: usize) Stop {
    return .{ .start = i, .end = end, .reason = "character maps to <undefined>" };
}

fn badMapping(vm: *Vm) Err {
    return vm.typeError("the character mapping has the wrong type", .{});
}

/// `charmap_decode(data, mapping, pos)`: `(text, pos, stop)`, for a str table or a dict.
fn charmapDecode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "charmap_decode", 3, 3);
    const data = try bytesArg(vm, a.at(0));
    const mapping = a.at(1);
    var i = try posArg(vm, a.at(2), data.len);
    try vm.charge(data.len / 4 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    const is_str = text.isStr(vm, mapping);
    if (!is_str and !object.isInstance(vm, mapping, vm.class(.dict))) return badMapping(vm);
    var stop: ?Stop = null;
    while (i < data.len) : (i += 1) {
        const ok = if (is_str) try mapStr(vm, mapping, data[i], &out) else try mapDict(vm, mapping, data[i], &out);
        if (!ok) {
            stop = undefinedStop(i, i + 1);
            break;
        }
    }
    return object.newTuple(vm, &.{ try out.toStr(), try num.fromU64(vm, i), try stopValue(vm, stop) });
}

fn mapStr(vm: *Vm, table: Value, b: u8, out: *Buf) Err!bool {
    const t = text.slice(vm, table);
    if (b >= text.len(vm, table)) return false;
    var at = text.offsetIn(t, b);
    const c = text.nextCp(t, &at);
    if (c == 0xFFFE) return false;
    try out.cp(c);
    return true;
}

fn mapDict(vm: *Vm, d: Value, b: u8, out: *Buf) Err!bool {
    const v = try coll.dictGet(vm, d.asRef(), Value.small(b).?) orelse return false;
    if (v == .none) return false;
    if (v.isSmall()) {
        const n = v.asSmall();
        if (n < 0 or n > 0x10FFFF) return vm.typeError("character mapping must be in range(0x110000)", .{});
        if (n == 0xFFFE) return false;
        try out.cp(@intCast(n));
        return true;
    }
    if (!text.isStr(vm, v)) return vm.typeError("character mapping must return integer, None or str", .{});
    const s = text.slice(vm, v);
    if (std.mem.eql(u8, s, "\u{FFFE}")) return false;
    try out.add(s);
    return true;
}

/// `charmap_build(table)`: the sorted `(code point, byte)` entries of an encoding map as
/// bytes, three per entry, or None when CPython builds a dict for the table.
fn charmapBuild(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "charmap_build", 1, 1);
    const s = try strArg(vm, a.at(0));
    if (text.len(vm, a.at(0)) != 256) return .none;
    var map: [256]u32 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    var index: u32 = 0;
    while (i < s.len) : (index += 1) {
        const c = text.nextCp(s, &i);
        if ((index == 0) != (c == 0) or c > 0xFFFF) return .none;
        if (c == 0xFFFE) continue;
        map[n] = (@as(u32, c) << 8) | index;
        n += 1;
    }
    std.mem.sort(u32, map[0..n], {}, std.sort.asc(u32));
    var out: [768]u8 = undefined;
    var m: usize = 0;
    for (map[0..n], 0..) |e, k| {
        // The last index of a repeated character wins, as in CPython's map.
        if (k + 1 < n and map[k + 1] >> 8 == e >> 8) continue;
        std.mem.writeInt(u16, out[m * 3 ..][0..2], @intCast(e >> 8), .little);
        out[m * 3 + 2] = @intCast(e & 0xFF);
        m += 1;
    }
    assert(m <= 256);
    return seq.newBytes(vm, out[0 .. m * 3]);
}

/// The byte an encoding map holds for `c`.
fn mapLookup(table: []const u8, c: u21) ?u8 {
    var lo: usize = 0;
    var hi: usize = table.len / 3;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const k = std.mem.readInt(u16, table[mid * 3 ..][0..2], .little);
        if (k == c) return table[mid * 3 + 2];
        if (k < c) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Writes the bytes `mapping` holds for `c`: an encoding map's bytes or a dict. False when
/// the character has none.
fn mapEncode(vm: *Vm, mapping: Value, c: u21, out: *Buf) Err!bool {
    if (!object.isInstance(vm, mapping, vm.class(.dict))) {
        const b = mapLookup(seq.bytesOf(vm, mapping), c) orelse return false;
        try out.byte(b);
        return true;
    }
    const v = try coll.dictGet(vm, mapping.asRef(), Value.small(c).?) orelse return false;
    if (v == .none) return false;
    if (v.isSmall()) {
        const n = v.asSmall();
        if (n < 0 or n > 255) return vm.typeError("character mapping must be in range(256)", .{});
        try out.byte(@intCast(n));
        return true;
    }
    const k = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
    if (k != .bytes) return vm.typeError("character mapping must return integer, bytes or None, not {s}", .{object.typeName(vm, v)});
    try out.add(seq.bytesOf(vm, v));
    return true;
}

/// `charmap_encode(text, mapping, pos)`: `(bytes, pos, stop)`, for an encoding map's bytes
/// or a dict. A stop covers the run of characters the mapping lacks.
fn charmapEncode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "charmap_encode", 3, 3);
    const s = try strArg(vm, a.at(0));
    const mapping = a.at(1);
    if (!seq.isBytes(vm, mapping) and !object.isInstance(vm, mapping, vm.class(.dict))) {
        return badMapping(vm);
    }
    var p: Pos = .{ .char = try posArg(vm, a.at(2), text.len(vm, a.at(0))), .byte = 0 };
    p.byte = text.offsetIn(s, @intCast(p.char));
    try vm.charge(s.len / 4 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    var stop: ?Stop = null;
    while (p.byte < s.len) {
        var next = p.byte;
        const c = text.nextCp(s, &next);
        if (try mapEncode(vm, mapping, c, &out)) {
            p = .{ .byte = next, .char = p.char + 1 };
            continue;
        }
        var end: Pos = .{ .byte = next, .char = p.char + 1 };
        var probe = Buf.init(vm);
        defer probe.deinit();
        while (end.byte < s.len) {
            var after = end.byte;
            if (try mapEncode(vm, mapping, text.nextCp(s, &after), &probe)) break;
            end = .{ .byte = after, .char = end.char + 1 };
        }
        stop = undefinedStop(p.char, end.char);
        break;
    }
    return object.newTuple(vm, &.{ try seq.newBytes(vm, out.items()), try num.fromU64(vm, p.char), try stopValue(vm, stop) });
}

// Escape codecs over bytes.

/// `escape_decode(data, errors)`: `(bytes, warn)`. A bad `\x` escape raises ValueError
/// unless `errors` is `ignore` or `replace`.
fn escapeDecode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "escape_decode", 2, 2);
    const data = try bytesArg(vm, a.at(0));
    const errors = if (a.at(1) == .none) "strict" else try strArg(vm, a.at(1));
    try vm.charge(data.len / 8 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    var warn: i32 = -1;
    var i: usize = 0;
    while (i < data.len) {
        const c = data[i];
        i += 1;
        if (c != '\\') {
            try out.byte(c);
            continue;
        }
        if (i == data.len) return vm.raiseMsg(.ValueError, "Trailing \\ in string");
        const e = data[i];
        if (e == 'x') {
            i += 1;
            if (i + 1 < data.len) if (hexDigit(data[i])) |h| if (hexDigit(data[i + 1])) |l| {
                try out.byte(@intCast(h * 16 + l));
                i += 2;
                continue;
            };
            if (std.mem.eql(u8, errors, "strict")) return vm.raiseFmt(.ValueError, "invalid \\x escape at position {d}", .{i - 2});
            if (std.mem.eql(u8, errors, "replace")) {
                try out.byte('?');
            } else if (!std.mem.eql(u8, errors, "ignore")) {
                return vm.raiseFmt(.ValueError, "decoding error; unknown error handling code: {s}", .{errors});
            }
            if (i < data.len and hexDigit(data[i]) != null) i += 1;
            continue;
        }
        var tmp = Buf.init(vm);
        defer tmp.deinit();
        const before = i;
        if (e == 'N' or e == 'u' or e == 'U' or try escapeOne(vm, data, &i, &warn, &tmp) != .ok) {
            if (warn == -1) warn = e;
            i = before;
            try out.byte('\\');
            continue;
        }
        try escapeBytes(tmp.items(), &out);
    }
    return object.newTuple(vm, &.{ try seq.newBytes(vm, out.items()), Value.small(warn).? });
}

/// Writes the code points an escape produced as bytes, keeping the low eight bits as CPython
/// does for an octal escape past `\377`.
fn escapeBytes(t: []const u8, out: *Buf) Err!void {
    var j: usize = 0;
    while (j < t.len) try out.byte(@truncate(text.nextCp(t, &j)));
    assert(j == t.len);
}

/// `escape_encode(data)`: the bytes with quotes, backslashes and unprintable bytes escaped.
fn escapeEncode(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "escape_encode", 1, 1);
    const k = if (a.at(0).isRef()) vm.heap.kind(a.at(0).asRef()) else null;
    if (k != .bytes) return vm.typeError("escape_encode() argument must be bytes, not {s}", .{object.typeName(vm, a.at(0))});
    const data = seq.bytesOf(vm, a.at(0));
    try vm.charge(data.len / 8 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    for (data) |c| switch (c) {
        '\'', '\\' => {
            try out.byte('\\');
            try out.byte(c);
        },
        '\t' => try out.add("\\t"),
        '\n' => try out.add("\\n"),
        '\r' => try out.add("\\r"),
        ' '...'&', '('...'[', ']'...0x7e => try out.byte(c),
        else => try out.print("\\x{x:0>2}", .{c}),
    };
    return seq.newBytes(vm, out.items());
}

/// `normalize_encoding(name)`: runs of characters other than ASCII letters, digits and dots
/// become one underscore, without one at either end.
/// `cjk_data()`: the bytes of `cjk.bin`, which `lib/_multibytecodec.py` splits and inflates.
fn cjkData(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "cjk_data", 0, 0);
    assert(a.count() == 0);
    return seq.newBytes(vm, cjk_blob);
}

fn normalizeEncoding(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "normalize_encoding", 1, 1);
    const s = try strArg(vm, a.at(0));
    var out = Buf.init(vm);
    defer out.deinit();
    var gap = false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.') {
            if (gap and out.items().len > 0) try out.byte('_');
            gap = false;
            try out.byte(c);
        } else gap = true;
    }
    return out.toStr();
}
