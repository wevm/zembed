//! The text file fast paths behind the prelude's `open()` and `lib/_io.py`. A text file keeps
//! a state list with its UTF-8 text and a byte cursor: the prelude's file holds its decoded
//! text, and a read-only UTF-8 `TextIOWrapper` over a `FileIO` reads the rest of its file once
//! and checks the bytes. Lines, `readline` and `read` then come from that text with CPython's
//! newline rules: universal newlines translate `\r\n` and `\r` to `\n`, `newline=''`
//! splits on all three and keeps them, and `'\n'`, `'\r'` or `'\r\n'` split on that ending
//! alone. Each call charges `n / 16 + 1` units of fuel for the `n` bytes it scans, as the
//! machine's other bulk natives do.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const num = @import("num.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(std.mem.startsWith(u8, name, "io_"));
    comptime assert(name.len > 3);
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    .{ .owner = .native, .name = "io_text_next", .func = textNext, .kind = .method },
    native("io_text_readline", textReadline),
    native("io_text_read", textRead),
    native("io_utf8_check", utf8Check),
    native("io_bytes_read", bytesRead),
    native("io_bytes_write", bytesWrite),
};

/// The fields of a text file's fast state list `_fast`, which the prelude's `_File` and
/// `_io.py`'s `_fast_enter` build.
pub const T = struct {
    /// The text: a string, or bytes of the file from the position where the state began.
    pub const data = 0;
    /// The byte offset in `data` of the next character to read, or -1 when only `chars`
    /// holds the position.
    pub const pos = 1;
    /// The newline mode, a `Mode`, or -1 for a file that reads through Python.
    pub const mode = 2;
    /// 1 while a `next()` call has disabled `tell()`, as CPython's `telling` flag does.
    pub const iterating = 3;
    /// The position of the buffer where `data` began, which `tell()` adds to `pos`.
    pub const base = 4;
    /// 1 when every byte of bytes `data` is ASCII, so a slice's byte count is its length.
    pub const ascii = 5;
    /// The index of the next character of string `data`, which the prelude's file reports.
    pub const chars = 6;
    pub const count = 7;
};

/// How a text file reads line endings, numbered as `_io.py` numbers them.
pub const Mode = enum(u8) {
    /// `newline=None`: `\n`, `\r` and `\r\n` end a line and read as `\n`.
    translate = 0,
    /// `newline=''`: `\n`, `\r` and `\r\n` end a line and read as written.
    universal = 1,
    lf = 2,
    cr = 3,
    crlf = 4,
};

/// One line of a file's bytes: its text runs from `start` to `end`, its ending from `end`
/// to `next`, and `next` equals `end` for a last line without an ending.
pub const Line = struct {
    start: u32,
    end: u32,
    next: u32,
};

const vector_len = std.simd.suggestVectorLength(u8) orelse 16;
const V = @Vector(vector_len, u8);

/// The first index at or after `from` that holds `a` or `b`, or null. Compares a vector of
/// bytes at a time and finishes the tail one byte at a time.
pub fn findEither(hay: []const u8, from: usize, a: u8, b: u8) ?usize {
    assert(from <= hay.len);
    var i = from;
    const va: V = @splat(a);
    const vb: V = @splat(b);
    while (i + vector_len <= hay.len) : (i += vector_len) {
        const x: V = hay[i..][0..vector_len].*;
        const ma = x == va;
        const hit = @select(bool, ma, ma, x == vb);
        if (std.simd.firstTrue(hit)) |k| return i + k;
    }
    while (i < hay.len) : (i += 1) {
        if (hay[i] == a or hay[i] == b) return i;
    }
    assert(i == hay.len);
    return null;
}

/// The line that starts at `pos` in `data` under `mode`, or null at the end of the data.
pub fn findLine(data: []const u8, pos: u32, mode: Mode) ?Line {
    assert(pos <= data.len);
    assert(data.len <= std.math.maxInt(u32));
    if (pos == data.len) return null;
    const len: u32 = @intCast(data.len);
    const hit: ?usize = switch (mode) {
        .translate, .universal => findEither(data, pos, '\n', '\r'),
        .lf => findEither(data, pos, '\n', '\n'),
        .cr => findEither(data, pos, '\r', '\r'),
        .crlf => findCrlf(data, pos),
    };
    const at: u32 = @intCast(hit orelse return .{ .start = pos, .end = len, .next = len });
    const width: u32 = switch (mode) {
        .crlf => 2,
        .translate, .universal => blk: {
            const pair = data[at] == '\r' and at + 1 < len and data[at + 1] == '\n';
            break :blk if (pair) 2 else 1;
        },
        .lf, .cr => 1,
    };
    return .{ .start = pos, .end = at, .next = at + width };
}

fn findCrlf(data: []const u8, pos: u32) ?usize {
    var from: usize = pos;
    while (findEither(data, from, '\r', '\r')) |i| {
        if (i + 1 < data.len and data[i + 1] == '\n') return i;
        from = i + 1;
    }
    assert(from <= data.len);
    return null;
}

/// A text file's fast state: the items of its list, which stay put until the next
/// collection, and what a call reads of them once.
pub const St = struct {
    items: []Value,
    /// The bytes of the text.
    data: []const u8,
    /// Whether the text is a string, whose character index the state keeps too.
    is_str: bool,
    /// Whether every byte of the text is ASCII, so a slice's byte count is its length.
    ascii: bool,
    mode: Mode,
};

/// The fast state of the text file `self`, or null when it reads through Python. The
/// returned state has a byte cursor.
pub fn fastState(vm: *Vm, self: Value) Err!?St {
    const v = try object.instanceGet(vm, self, vm.name(._fast)) orelse return null;
    return stateOf(vm, v);
}

/// The state list `v` with its byte cursor found, or null for anything else or a state
/// that reads through Python.
pub fn stateOf(vm: *Vm, v: Value) ?St {
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .list) return null;
    const items = coll.listItems(vm, v.asRef());
    if (items.len != T.count) return null;
    if (!items[T.mode].isSmall() or items[T.mode].asSmall() < 0) return null;
    if (!items[T.pos].isSmall() or !items[T.chars].isSmall()) return null;
    const m = items[T.mode].asSmall();
    if (m > @backingInt(Mode.crlf)) return null;
    const d = items[T.data];
    const is_str = text.isStr(vm, d);
    if (!is_str and !(d.isRef() and vm.heap.kind(d.asRef()) == .bytes)) return null;
    const data: []const u8 = if (is_str) text.slice(vm, d) else seq.bytesOf(vm, d);
    const ascii = if (is_str) text.len(vm, d) == data.len else items[T.ascii] == Value.small(1).?;
    if (items[T.pos].asSmall() < 0) {
        // Python moved the file by characters: find the byte where that character starts.
        const at = text.offsetIn(data, @intCast(@max(items[T.chars].asSmall(), 0)));
        items[T.pos] = Value.small(at).?;
    }
    const st: St = .{
        .items = items,
        .data = data,
        .is_str = is_str,
        .ascii = ascii,
        .mode = @fromBackingInt(@as(u8, @intCast(m))),
    };
    assert(field(st, T.pos) <= data.len);
    return st;
}

/// The state list argument of `readline` and `read`.
fn stateArg(vm: *Vm, v: Value) Err!St {
    return stateOf(vm, v) orelse vm.typeError("bad text file state", .{});
}

/// Moves the cursor of `st` to the byte `next`, and its character index with it.
pub fn advance(st: St, next: u32) void {
    const pos = field(st, T.pos);
    assert(next >= pos);
    if (st.is_str) {
        const n = if (st.ascii) next - pos else text.countChars(st.data[pos..next]);
        setField(st, T.chars, field(st, T.chars) + n);
    }
    setField(st, T.pos, next);
}

/// A small int field of a state list.
pub fn field(st: St, i: u32) u32 {
    const v = st.items[i];
    assert(v.isSmall());
    assert(v.asSmall() >= 0);
    return @intCast(v.asSmall());
}

pub fn setField(st: St, i: u32, n: u32) void {
    assert(i < T.count);
    st.items[i] = Value.small(n).?;
}

/// The line `l` as a string: its text, then `\n` for any ending under universal newlines,
/// or its ending as written in the other modes.
pub fn lineStr(vm: *Vm, st: St, l: Line) Err!Value {
    assert(l.start <= l.end);
    assert(l.next <= st.data.len);
    const ascii = st.ascii;
    if (st.mode != .translate or l.end == l.next or st.data[l.end] == '\n') {
        return text.newSub(vm, st.data[l.start..l.next], ascii);
    }
    const body = st.data[l.start..l.end];
    const chars: usize = if (ascii) body.len else text.countChars(body);
    const cell = try text.newBlank(vm, body.len + 1, chars + 1);
    const out = vm.heap.text(cell);
    @memcpy(out[0..body.len], st.data[l.start..l.end]);
    out[body.len] = '\n';
    return .ref(cell);
}

/// `TextIOWrapper.__next__`: the next line from the fast state, or the Python method
/// `_next_slow` when the file has none. The end of the file enables `tell()` again.
pub fn textNext(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("expected 0 arguments, got {d}", .{a.count() -| 1});
    const self = a.at(0);
    const st = try fastState(vm, self) orelse return slowNext(vm, self);
    const l = findLine(st.data, field(st, T.pos), st.mode) orelse {
        try vm.charge(1);
        setField(st, T.iterating, 0);
        return vm.raiseWith(.StopIteration, &.{});
    };
    const line = try lineStr(vm, st, l);
    try vm.charge((l.next - l.start) / 16 + 1);
    advance(st, l.next);
    setField(st, T.iterating, 1);
    assert(l.next > l.start);
    return line;
}

pub fn slowNext(vm: *Vm, self: Value) Err!Value {
    const key = vm.name(._next_slow);
    const f = try object.lookupClass(vm, object.classOf(vm, self), key) orelse {
        return vm.typeError("'{s}' object is not an iterator", .{object.typeName(vm, self)});
    };
    assert(self.isRef());
    return vm.tailCall(f, &.{self}, .none);
}

/// The size argument of `readline` and `read`: a negative size reads to the end.
fn sizeArg(vm: *Vm, v: Value) Err!?u64 {
    const n = num.toI64(vm, v) orelse return vm.raiseMsg(.OverflowError, "size is too large");
    if (n < 0) return null;
    return @intCast(n);
}

/// The byte offset in `s` after its first `n` characters, or `s.len` when it has fewer.
fn charsEnd(s: []const u8, n: u64, ascii: bool) usize {
    if (ascii) return @intCast(@min(n, s.len));
    var i: usize = 0;
    var left = n;
    while (left > 0 and i < s.len) : (left -= 1) i += text.cpLen(s[i]);
    assert(i <= s.len);
    return i;
}

/// `_native.io_text_readline(st, size)`: the next line, cut to `size` characters when
/// `size` is not negative, or '' at the end of the file.
fn textReadline(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "io_text_readline", 2, 2);
    const st = try stateArg(vm, a.at(0));
    const limit = try sizeArg(vm, a.at(1));
    const pos = field(st, T.pos);
    const l = findLine(st.data, pos, st.mode) orelse return text.newStr(vm, "");
    const next = if (limit) |n| cutAt(st, l, n) else l.next;
    const line = if (next == l.next)
        try lineStr(vm, st, l)
    else
        try text.newSub(vm, st.data[l.start..next], st.ascii);
    assert(next >= pos);
    assert(next <= l.next);
    try vm.charge((next - pos) / 16 + 1);
    advance(st, next);
    return line;
}

/// Where a line ends when `readline` takes at most `n` characters of it: `l.next` for the
/// whole line, inside its text, or inside a two-byte ending that reads as written.
fn cutAt(st: St, l: Line, n: u64) u32 {
    const ascii = st.ascii;
    const body = st.data[l.start..l.end];
    const chars: u64 = if (ascii) body.len else text.countChars(body);
    const ending: u64 = if (st.mode == .translate) @min(l.next - l.end, 1) else l.next - l.end;
    if (n >= chars + ending) return l.next;
    if (n <= chars) return l.start + @as(u32, @intCast(charsEnd(body, n, ascii)));
    assert(ending == 2);
    return l.end + @as(u32, @intCast(n - chars));
}

/// `_native.io_text_read(st, size)`: the next `size` characters, or the rest of the file
/// when `size` is negative.
fn textRead(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "io_text_read", 2, 2);
    const st = try stateArg(vm, a.at(0));
    const limit = try sizeArg(vm, a.at(1));
    const pos = field(st, T.pos);
    assert(pos <= st.data.len);
    const ascii = st.ascii;
    const rest = st.data[pos..];
    const n = limit orelse std.math.maxInt(u64);
    if (st.mode != .translate or findEither(rest, 0, '\r', '\r') == null) {
        const end = charsEnd(rest, n, ascii);
        const s = try text.newSub(vm, rest[0..end], ascii);
        try vm.charge(end / 16 + 1);
        advance(st, pos + @as(u32, @intCast(end)));
        return s;
    }
    var b = text.Buf.init(vm);
    defer b.deinit();
    const used = try translated(&b, rest, n);
    const s = try text.newStr(vm, b.items());
    try vm.charge(used / 16 + 1);
    advance(st, pos + @as(u32, @intCast(used)));
    return s;
}

/// Appends up to `n` characters of `src` to `b` with `\r\n` and `\r` read as `\n`, and
/// returns the count of bytes of `src` they took.
fn translated(b: *text.Buf, src: []const u8, n: u64) Err!usize {
    var i: usize = 0;
    var left = n;
    while (left > 0 and i < src.len) {
        const stop = findEither(src, i, '\r', '\r') orelse src.len;
        const run_end = i + charsEnd(src[i..stop], left, false);
        left -= text.countChars(src[i..run_end]);
        try b.add(src[i..run_end]);
        i = run_end;
        if (left == 0 or i == src.len) break;
        assert(src[i] == '\r');
        try b.add("\n");
        left -= 1;
        i += if (i + 1 < src.len and src[i + 1] == '\n') 2 else 1;
    }
    assert(i <= src.len);
    return i;
}

/// `_native.io_utf8_check(data)`: 1 when every byte is ASCII, 0 for other valid UTF-8, and
/// -1 for bytes that a strict UTF-8 decoder rejects.
fn utf8Check(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "io_utf8_check", 1, 1);
    const v = a.at(0);
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .bytes) return vm.typeError("bytes expected", .{});
    const data = seq.bytesOf(vm, v);
    try vm.charge(data.len / 16 + 1);
    const kind = utf8Kind(data) orelse return Value.small(-1).?;
    return Value.small(@intFromBool(kind)).?;
}

/// Whether `data` is all ASCII, or null when a strict UTF-8 decoder rejects it. Checks a
/// vector of bytes at a time while they stay ASCII.
pub fn utf8Kind(data: []const u8) ?bool {
    var i: usize = 0;
    const high: V = @splat(0x80);
    while (i + vector_len <= data.len) : (i += vector_len) {
        const x: V = data[i..][0..vector_len].*;
        if (@reduce(.Or, x & high) != 0) break;
    }
    while (i < data.len and data[i] < 0x80) i += 1;
    if (i == data.len) return true;
    if (!std.unicode.utf8ValidateSlice(data[i..])) return null;
    assert(i < data.len);
    return false;
}

/// A `BytesIO` state list `[buffer, pos]`: its bytearray and its small, non-negative
/// position, or null for any other value, which the caller leaves to Python.
fn bytesState(vm: *Vm, v: Value) ?[]Value {
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .list) return null;
    const items = coll.listItems(vm, v.asRef());
    if (items.len != 2) return null;
    const buf = items[0];
    if (!buf.isRef() or vm.heap.kind(buf.asRef()) != .bytearray) return null;
    if (!items[1].isSmall() or items[1].asSmall() < 0) return null;
    return items;
}

/// `_native.io_bytes_read(state, n)`: the next `n` bytes of a `BytesIO`, or all the rest for
/// a negative `n`, with the position moved past them. Returns None for a state or size that
/// Python reads. One native step, so a green thread never sees half a read.
fn bytesRead(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "io_bytes_read", 2, 2);
    const items = bytesState(vm, a.at(0)) orelse return .none;
    if (!a.at(1).isSmall()) return .none;
    const n = a.at(1).asSmall();
    const data = seq.bytesOf(vm, items[0]);
    const pos: usize = @intCast(items[1].asSmall());
    if (pos >= data.len) return seq.newBytes(vm, "");
    const end: usize = if (n < 0) data.len else @min(data.len, pos + @as(usize, @intCast(n)));
    try vm.charge((end - pos) / 16 + 1);
    const out = try seq.newBytes(vm, seq.bytesOf(vm, items[0])[pos..end]);
    assert(end >= pos);
    items[1] = Value.small(end).?;
    return out;
}

/// `_native.io_bytes_write(state, data)`: writes bytes or a bytearray other than the buffer
/// at the position of a `BytesIO`, pads a gap with zero bytes, and returns the count. It
/// reserves the buffer before any change, so a failed reservation leaves the state as it
/// was. Returns None for a state or data that Python writes.
fn bytesWrite(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "io_bytes_write", 2, 2);
    const items = bytesState(vm, a.at(0)) orelse return .none;
    const src = a.at(1);
    if (!src.isRef() or src == items[0]) return .none;
    const sk = vm.heap.kind(src.asRef());
    if (sk != .bytes and sk != .bytearray) return .none;
    const ba = items[0].asRef();
    const n = seq.bytesOf(vm, src).len;
    const pos: usize = @intCast(items[1].asSmall());
    const len = seq.bytesOf(vm, items[0]).len;
    const end = pos + n;
    if (n == 0) return Value.small(0).?;
    if (Value.small(end) == null) return .none;
    try vm.charge(n / 16 + 1);
    try seq.bytearrayReserve(vm, ba, @max(len, end));
    const dst = vm.heap.data(vm.heap.field(ba, 1).asRef());
    if (pos > len) @memset(dst[len..pos], 0);
    @memcpy(dst[pos..end], seq.bytesOf(vm, src));
    if (end > len) seq.bytearraySetLen(vm, ba, end);
    items[1] = Value.small(end).?;
    assert(seq.bytesOf(vm, items[0]).len >= end);
    return Value.small(n).?;
}
