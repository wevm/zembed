//! Strings: UTF-8 cells that count their code points, interning, CPython's string hash,
//! `repr`, the format specification mini-language and `str`'s methods. Text is WTF-8, so a
//! lone surrogate keeps its code point as CPython keeps it.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const call_mod = @import("call.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const Args = call_mod.Args;

/// The string cell of a `str` or of an instance of a subclass, or 0 for any other value.
/// Offset 0 holds no cell, and a plain integer returns without a stack round trip, which an
/// optional result costs in a hot caller.
pub fn cellOf(vm: *const Vm, v: Value) u32 {
    if (!v.isRef()) return 0;
    const off = v.asRef();
    assert(off != 0);
    return switch (vm.heap.kind(off)) {
        .str => off,
        .boxed => {
            const inner = vm.heap.field(off, 0).*;
            if (inner.isRef() and vm.heap.kind(inner.asRef()) == .str) return inner.asRef();
            return 0;
        },
        else => 0,
    };
}

pub fn isStr(vm: *const Vm, v: Value) bool {
    return cellOf(vm, v) != 0;
}

/// True for a `str` itself, not a subclass.
pub fn isExactStr(vm: *const Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .str;
}

/// The UTF-8 bytes of a string. They move at the next collection.
pub fn slice(vm: *const Vm, v: Value) []const u8 {
    const off = cellOf(vm, v);
    if (off == 0) return "";
    return vm.heap.text(off);
}

/// The count of code points.
pub fn len(vm: *const Vm, v: Value) u32 {
    const off = cellOf(vm, v);
    assert(off != 0);
    return vm.heap.str(off).chars;
}

/// The count of code points in WTF-8 bytes: the bytes that are not continuation bytes,
/// counted sixteen at a time.
pub fn countChars(bytes: []const u8) u32 {
    assert(bytes.len <= std.math.maxInt(u32));
    const V = @Vector(16, u8);
    var n: u32 = 0;
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const x: V = bytes[i..][0..16].*;
        const lead = (x & @as(V, @splat(0xC0))) != @as(V, @splat(0x80));
        n += std.simd.countTrues(lead);
    }
    for (bytes[i..]) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    assert(n <= bytes.len);
    return n;
}

/// Decodes the code point at `i.*` and advances past it. Text is WTF-8 that the machine wrote,
/// so a malformed sequence is a bug.
pub fn nextCp(bytes: []const u8, i: *usize) u21 {
    const b0 = bytes[i.*];
    if (b0 < 0x80) {
        i.* += 1;
        return b0;
    }
    if (b0 < 0xE0) {
        const cp = (@as(u21, b0 & 0x1F) << 6) | (bytes[i.* + 1] & 0x3F);
        i.* += 2;
        return cp;
    }
    if (b0 < 0xF0) {
        const cp = (@as(u21, b0 & 0x0F) << 12) | (@as(u21, bytes[i.* + 1] & 0x3F) << 6) | (bytes[i.* + 2] & 0x3F);
        i.* += 3;
        return cp;
    }
    const cp = (@as(u21, b0 & 0x07) << 18) | (@as(u21, bytes[i.* + 1] & 0x3F) << 12) |
        (@as(u21, bytes[i.* + 2] & 0x3F) << 6) | (bytes[i.* + 3] & 0x3F);
    i.* += 4;
    return cp;
}

/// Encodes a code point, surrogates included, into `out`. Returns the byte count.
pub fn encodeCp(cp: u21, out: []u8) u3 {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

/// The byte offset of code point `index`.
pub fn byteOffset(vm: *const Vm, v: Value, index: u32) usize {
    const bytes = slice(vm, v);
    if (len(vm, v) == bytes.len) return index;
    return offsetIn(bytes, index);
}

pub fn offsetIn(bytes: []const u8, index: u32) usize {
    var i: usize = 0;
    var n: u32 = 0;
    while (i < bytes.len and n < index) : (n += 1) i += cpLen(bytes[i]);
    return i;
}

pub fn cpLen(b0: u8) usize {
    if (b0 < 0x80) return 1;
    if (b0 < 0xE0) return 2;
    if (b0 < 0xF0) return 3;
    return 4;
}

pub fn newStr(vm: *Vm, bytes: []const u8) Err!Value {
    // Offsets and lengths are 32 bits, so a longer text cannot become a string.
    if (bytes.len > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    return newStrChars(vm, bytes, countChars(bytes));
}

pub fn newStrChars(vm: *Vm, bytes: []const u8, chars: u32) Err!Value {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        if (vm.roots.chars[bytes[0]] != 0) return .ref(vm.roots.chars[bytes[0]]);
    }
    if (bytes.len == 0 and vm.roots.empty_str != 0) return .ref(vm.roots.empty_str);
    return .ref(try vm.heap.newStr(vm.class(.str), bytes, chars));
}

/// A string copied from bytes that may live in the heap. The copy happens after the
/// allocation, so moving bytes stay valid.
pub fn newStrFromHeap(vm: *Vm, owner: Value, start: usize, end: usize) Err!Value {
    const n = end - start;
    if (n == 0) return newStr(vm, "");
    const src0 = slice(vm, owner);
    if (n == 1 and src0[start] < 0x80) return newStr(vm, src0[start .. start + 1]);
    const chars = countChars(src0[start..end]);
    const cell = try vm.heap.alloc(.str, vm.class(.str), @intCast(@sizeOf(heap_mod.Str) + n));
    const s = vm.heap.str(cell);
    s.len = @intCast(n);
    s.chars = chars;
    s.hash = 0;
    @memcpy(vm.heap.text(cell), slice(vm, owner)[start..end]);
    return .ref(cell);
}

/// A new string of `bytes`, which may lie in the heap, since an allocation moves no cell.
/// `ascii` says every byte is below 0x80, so the code point count is the byte count.
pub fn newSub(vm: *Vm, bytes: []const u8, ascii: bool) Err!Value {
    const chars: u32 = if (ascii) @intCast(bytes.len) else countChars(bytes);
    assert(chars <= bytes.len);
    return newStrChars(vm, bytes, chars);
}

/// A new string cell of `n` bytes and `chars` code points for the caller to fill whole.
/// CPython shares one empty string, so callers return that one for a length of 0.
pub fn newBlank(vm: *Vm, n: usize, chars: usize) Err!u32 {
    assert(chars <= n);
    assert(n > 0);
    if (n > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    const cell = try vm.heap.alloc(.str, vm.class(.str), @intCast(@sizeOf(heap_mod.Str) + n));
    const s = vm.heap.str(cell);
    s.len = @intCast(n);
    s.chars = @intCast(chars);
    s.hash = 0;
    return cell;
}

/// The interned string for `bytes`.
pub fn intern(vm: *Vm, bytes: []const u8) Err!Value {
    const table = vm.roots.interned;
    const h = hashBytes(bytes);
    if (internFind(vm, table, bytes, h)) |v| return v;
    const s = try newStr(vm, bytes);
    vm.heap.header(s.asRef()).flags |= heap_mod.interned;
    try coll.dictSetHashed(vm, table, s, s, h);
    return s;
}

/// Intern an existing string value.
pub fn internValue(vm: *Vm, v: Value) Err!Value {
    if (!isExactStr(vm, v)) return v;
    if (vm.heap.header(v.asRef()).flags & heap_mod.interned != 0) return v;
    const h = hashStr(vm, v.asRef());
    if (try coll.dictGet(vm, vm.roots.interned, v)) |found| return found;
    vm.heap.header(v.asRef()).flags |= heap_mod.interned;
    try coll.dictSetHashed(vm, vm.roots.interned, v, v, h);
    return v;
}

fn internFind(vm: *Vm, table: u32, bytes: []const u8, h: i64) ?Value {
    return coll.dictFindStr(vm, table, bytes, h);
}

/// Concatenates the strings in `items`.
pub fn join(vm: *Vm, items: []const Value) Err!Value {
    var total: usize = 0;
    var chars: usize = 0;
    for (items) |it| {
        const st = vm.heap.str(cellOf(vm, it));
        total += st.len;
        chars += st.chars;
    }
    if (items.len == 1 and isExactStr(vm, items[0])) return items[0];
    if (total == 0) return newStr(vm, "");
    const cell = try newBlank(vm, total, chars);
    const out = vm.heap.text(cell);
    var at: usize = 0;
    for (items) |it| {
        const b = vm.heap.text(cellOf(vm, it));
        @memcpy(out[at .. at + b.len], b);
        at += b.len;
    }
    assert(at == total);
    return .ref(cell);
}

/// The shortest result of `+` that starts a view over a growable buffer. Shorter results
/// copy, since a copy of a few dozen bytes costs less than a buffer and a view.
const view_min: usize = 64;

/// `a + b` for two strings, with CPython's results: an empty operand returns the other one
/// when that one is an exact `str`. A long result is a view whose buffer has room to grow.
/// When `a` is a view that ends where its buffer's bytes end, `b` goes into the buffer's
/// free tail and a new view covers both, so a loop of `s += t` copies each byte about
/// twice instead of once per step. Bytes already in a buffer never change.
pub fn concat(vm: *Vm, a: Value, b: Value) Err!Value {
    const a_bytes = slice(vm, a);
    const b_bytes = slice(vm, b);
    if (b_bytes.len == 0 and isExactStr(vm, a)) return a;
    if (a_bytes.len == 0 and isExactStr(vm, b)) return b;
    const total = a_bytes.len + b_bytes.len;
    if (total < view_min or !isExactStr(vm, a)) return join(vm, &.{ a, b });
    if (total > std.math.maxInt(u32) / 2) return join(vm, &.{ a, b });
    const chars = len(vm, a) + len(vm, b);
    const buffer = vm.heap.header(a.asRef()).link;
    if (buffer != 0) {
        const r = vm.heap.raw(buffer);
        const room = vm.heap.header(buffer).size - @sizeOf(heap_mod.Raw);
        if (r.len == a_bytes.len and room - r.len >= b_bytes.len) {
            // The view is the last allocation, so the buffer changes only after it succeeds.
            const view = try newView(vm, buffer, @intCast(total), chars);
            const at = vm.heap.data(buffer).ptr + a_bytes.len;
            @memcpy(at[0..b_bytes.len], b_bytes);
            vm.heap.raw(buffer).len = @intCast(total);
            return view;
        }
    }
    const fresh = try vm.heap.newRaw(.raw, 0, @intCast(total * 2));
    const view = try newView(vm, fresh, @intCast(total), chars);
    const out = vm.heap.data(fresh);
    @memcpy(out[0..a_bytes.len], a_bytes);
    @memcpy(out[a_bytes.len..total], b_bytes);
    vm.heap.raw(fresh).len = @intCast(total);
    assert(vm.heap.text(view.asRef()).len == total);
    return view;
}

/// A string view of the first `n` bytes of `buffer`, which the caller fills.
fn newView(vm: *Vm, buffer: u32, n: u32, chars: u32) Err!Value {
    assert(vm.heap.kind(buffer) == .raw);
    assert(chars <= n);
    const cell = try vm.heap.alloc(.str, vm.class(.str), @sizeOf(heap_mod.Str));
    const s = vm.heap.str(cell);
    s.header.link = buffer;
    s.len = n;
    s.chars = chars;
    s.hash = 0;
    return .ref(cell);
}

// Hashing.

const SipHash = struct {
    v0: u64 = 0x736f6d6570736575,
    v1: u64 = 0x646f72616e646f6d,
    v2: u64 = 0x6c7967656e657261,
    v3: u64 = 0x7465646279746573,
    tail: u64 = 0,
    ntail: u6 = 0,
    total: u64 = 0,

    fn round(s: *SipHash) void {
        s.v0 +%= s.v1;
        s.v2 +%= s.v3;
        s.v1 = std.math.rotl(u64, s.v1, 13) ^ s.v0;
        s.v3 = std.math.rotl(u64, s.v3, 16) ^ s.v2;
        s.v0 = std.math.rotl(u64, s.v0, 32);
        s.v2 +%= s.v1;
        s.v0 +%= s.v3;
        s.v1 = std.math.rotl(u64, s.v1, 17) ^ s.v2;
        s.v3 = std.math.rotl(u64, s.v3, 21) ^ s.v0;
        s.v2 = std.math.rotl(u64, s.v2, 32);
    }

    fn byte(s: *SipHash, b: u8) void {
        s.tail |= @as(u64, b) << (s.ntail * 8);
        s.total += 1;
        if (s.ntail == 7) {
            s.v3 ^= s.tail;
            s.round();
            s.v0 ^= s.tail;
            s.tail = 0;
            s.ntail = 0;
        } else s.ntail += 1;
    }

    fn finish(s: *SipHash) u64 {
        const b = (s.total << 56) | s.tail;
        s.v3 ^= b;
        s.round();
        s.v0 ^= b;
        s.v2 ^= 0xff;
        s.round();
        s.round();
        s.round();
        return (s.v0 ^ s.v1) ^ (s.v2 ^ s.v3);
    }
};

fn fixHash(x: u64) i64 {
    const h: i64 = @bitCast(x);
    return if (h == -1) -2 else h;
}

/// CPython's hash of bytes with hash randomization off: SipHash-1-3 with a zero key.
pub fn hashBytes(bytes: []const u8) i64 {
    if (bytes.len == 0) return 0;
    var s: SipHash = .{};
    for (bytes) |b| s.byte(b);
    return fixHash(s.finish());
}

/// CPython's hash of a string: SipHash-1-3 over its PEP 393 form of 1, 2 or 4 bytes per
/// code point.
pub fn hashText(bytes: []const u8) i64 {
    if (bytes.len == 0) return 0;
    var max: u21 = 0;
    var i: usize = 0;
    while (i < bytes.len) max = @max(max, nextCp(bytes, &i));
    if (max < 0x100) {
        var s: SipHash = .{};
        i = 0;
        while (i < bytes.len) s.byte(@intCast(nextCp(bytes, &i)));
        return fixHash(s.finish());
    }
    var s: SipHash = .{};
    i = 0;
    while (i < bytes.len) {
        const cp = nextCp(bytes, &i);
        s.byte(@truncate(cp));
        s.byte(@truncate(cp >> 8));
        if (max >= 0x10000) {
            s.byte(@truncate(cp >> 16));
            s.byte(0);
        }
    }
    return fixHash(s.finish());
}

/// The cached hash of a string cell.
pub fn hashStr(vm: *Vm, off: u32) i64 {
    const s = vm.heap.str(off);
    if (vm.heap.header(off).flags & heap_mod.hashed != 0) return s.hash;
    const h = if (s.len == s.chars) hashBytes(vm.heap.text(off)) else hashText(vm.heap.text(off));
    s.hash = h;
    vm.heap.header(off).flags |= heap_mod.hashed;
    return h;
}

// Output buffers.

/// A growable buffer. Its first `small_len` bytes live in the buffer itself, and longer
/// contents move to the machine's scratch allocator, so a short result allocates nothing
/// outside the heap. A failure to grow raises MemoryError. A Buf must not move after its
/// first write, since its list may point into `small`.
pub const Buf = struct {
    list: std.ArrayList(u8) = .empty,
    vm: *Vm,
    small: [small_len]u8 = undefined,

    const small_len = 256;

    pub fn init(vm: *Vm) Buf {
        return .{ .vm = vm };
    }

    fn onSmall(b: *const Buf) bool {
        return @intFromPtr(b.list.items.ptr) == @intFromPtr(&b.small);
    }

    pub fn deinit(b: *Buf) void {
        if (!b.onSmall()) b.list.deinit(b.vm.gpa);
    }

    /// Makes room for `extra` more bytes.
    fn reserve(b: *Buf, extra: usize) Err!void {
        const need = std.math.add(usize, b.list.items.len, extra) catch
            return b.vm.raiseMsg(.MemoryError, "");
        if (need <= b.list.capacity) return;
        if (b.list.capacity == 0 and need <= small_len) {
            b.list = .initBuffer(&b.small);
            assert(b.onSmall());
            return;
        }
        if (b.onSmall()) {
            var grown: std.ArrayList(u8) = .empty;
            const cap = @max(need, 2 * small_len);
            grown.ensureTotalCapacity(b.vm.gpa, cap) catch return b.vm.raiseMsg(.MemoryError, "");
            grown.appendSliceAssumeCapacity(b.list.items);
            b.list = grown;
            assert(!b.onSmall());
            return;
        }
        b.list.ensureTotalCapacity(b.vm.gpa, need) catch return b.vm.raiseMsg(.MemoryError, "");
    }

    pub fn add(b: *Buf, bytes: []const u8) Err!void {
        try b.reserve(bytes.len);
        b.list.appendSliceAssumeCapacity(bytes);
    }

    pub fn byte(b: *Buf, c: u8) Err!void {
        try b.reserve(1);
        b.list.appendAssumeCapacity(c);
    }

    pub fn cp(b: *Buf, c: u21) Err!void {
        var tmp: [4]u8 = undefined;
        const n = encodeCp(c, &tmp);
        try b.add(tmp[0..n]);
    }

    /// Formats onto the end. The list moves to the scratch allocator first, since printing
    /// grows it through the allocator. Hot paths write their digits with `add` instead.
    pub fn print(b: *Buf, comptime fmt: []const u8, args: anytype) Err!void {
        try b.reserve(small_len + 1);
        assert(!b.onSmall());
        b.list.print(b.vm.gpa, fmt, args) catch return b.vm.raiseMsg(.MemoryError, "");
    }

    pub fn repeat(b: *Buf, c: u21, n: usize) Err!void {
        var tmp: [4]u8 = undefined;
        const unit = tmp[0..encodeCp(c, &tmp)];
        const total = std.math.mul(usize, unit.len, n) catch return b.vm.raiseMsg(.MemoryError, "");
        try b.reserve(total);
        var i: usize = 0;
        while (i < n) : (i += 1) b.list.appendSliceAssumeCapacity(unit);
    }

    pub fn toStr(b: *Buf) Err!Value {
        return newStr(b.vm, b.list.items);
    }

    pub fn items(b: *const Buf) []const u8 {
        return b.list.items;
    }
};

// Printability and repr.

/// Whether `repr` shows a code point as itself. Python consults the Unicode database. This
/// table covers the controls, separators, format characters, surrogates and private use
/// areas, which are the classes the corpus meets.
pub fn isPrintable(c: u21) bool {
    if (c < 0x20 or c == 0x7f) return false;
    if (c < 0x7f) return true;
    if (c >= 0x80 and c <= 0xa0) return false;
    if (c == 0xad) return false;
    if (c >= 0xd800 and c <= 0xdfff) return false;
    if (c >= 0xe000 and c <= 0xf8ff) return false;
    if (c >= 0x2000 and c <= 0x200f) return false;
    if (c >= 0x2028 and c <= 0x202f) return false;
    if (c >= 0x205f and c <= 0x206f) return false;
    if (c == 0x3000 or c == 0xfeff or c == 0x1680 or c == 0x180e) return false;
    if (c >= 0xfff0 and c <= 0xfffb) return false;
    if (c == 0xfffe or c == 0xffff) return false;
    if (c >= 0xf0000) return false;
    if (c >= 0xe0000 and c <= 0xe0fff) return false;
    if (c == 0x0378 or c == 0x0379 or c == 0x0380) return false;
    return true;
}

pub fn writeRepr(b: *Buf, bytes: []const u8, ascii_only: bool) Err!void {
    var has_single = false;
    var has_double = false;
    for (bytes) |c| {
        if (c == '\'') has_single = true;
        if (c == '"') has_double = true;
    }
    const q: u8 = if (has_single and !has_double) '"' else '\'';
    try b.byte(q);
    var i: usize = 0;
    while (i < bytes.len) {
        const c = nextCp(bytes, &i);
        switch (c) {
            '\\' => try b.add("\\\\"),
            '\n' => try b.add("\\n"),
            '\r' => try b.add("\\r"),
            '\t' => try b.add("\\t"),
            else => {
                if (c == q) {
                    try b.byte('\\');
                    try b.byte(q);
                } else if (c < 0x80 and isPrintable(c)) {
                    try b.byte(@intCast(c));
                } else if (!ascii_only and c >= 0x80 and isPrintable(c)) {
                    try b.cp(c);
                } else if (c < 0x100) {
                    try b.print("\\x{x:0>2}", .{c});
                } else if (c < 0x10000) {
                    try b.print("\\u{x:0>4}", .{c});
                } else {
                    try b.print("\\U{x:0>8}", .{c});
                }
            },
        }
    }
    try b.byte(q);
}

pub fn reprOf(vm: *Vm, v: Value) Err!Value {
    var b = Buf.init(vm);
    defer b.deinit();
    try writeRepr(&b, slice(vm, v), false);
    return b.toStr();
}

/// `ascii()` of a string's repr: non-ASCII code points escaped.
pub fn asciiEscape(vm: *Vm, s: []const u8) Err!Value {
    var b = Buf.init(vm);
    defer b.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const c = nextCp(s, &i);
        if (c < 0x80) {
            try b.byte(@intCast(c));
        } else if (c < 0x100) {
            try b.print("\\x{x:0>2}", .{c});
        } else if (c < 0x10000) {
            try b.print("\\u{x:0>4}", .{c});
        } else try b.print("\\U{x:0>8}", .{c});
    }
    return b.toStr();
}

// The format specification mini-language.

pub const Spec = struct {
    fill: u21 = ' ',
    /// Whether the spec names a fill, which a `0` before the width then keeps.
    fill_set: bool = false,
    alignment: u8 = 0,
    sign: u8 = 0,
    no_neg_zero: bool = false,
    alternate: bool = false,
    zero: bool = false,
    width: ?usize = null,
    grouping: u8 = 0,
    precision: ?usize = null,
    frac_grouping: u8 = 0,
    kind: u8 = 0,
};

/// Parses a format spec. Raises ValueError for a malformed spec.
pub fn parseSpec(vm: *Vm, spec: []const u8) Err!Spec {
    var s: Spec = .{};
    var i: usize = 0;
    if (spec.len > 0) {
        var j: usize = 0;
        const first = nextCp(spec, &j);
        if (j < spec.len and std.mem.indexOfScalar(u8, "<>=^", spec[j]) != null) {
            s.fill = first;
            s.fill_set = true;
            s.alignment = spec[j];
            i = j + 1;
        } else if (std.mem.indexOfScalar(u8, "<>=^", spec[0]) != null) {
            s.alignment = spec[0];
            i = 1;
        }
    }
    if (i < spec.len and (spec[i] == '+' or spec[i] == '-' or spec[i] == ' ')) {
        s.sign = spec[i];
        i += 1;
    }
    if (i < spec.len and spec[i] == 'z') {
        s.no_neg_zero = true;
        i += 1;
    }
    if (i < spec.len and spec[i] == '#') {
        s.alternate = true;
        i += 1;
    }
    if (i < spec.len and spec[i] == '0') {
        s.zero = true;
        i += 1;
    }
    var w: usize = 0;
    var have_w = false;
    while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {
        w = w *| 10 +| (spec[i] - '0');
        have_w = true;
    }
    if (have_w) s.width = w;
    if (i < spec.len and (spec[i] == ',' or spec[i] == '_')) {
        s.grouping = spec[i];
        i += 1;
        if (i < spec.len and (spec[i] == ',' or spec[i] == '_')) return vm.raiseMsg(.ValueError, "Cannot specify both ',' and '_'.");
    }
    if (i < spec.len and spec[i] == '.') {
        i += 1;
        var p: usize = 0;
        var have_p = false;
        while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {
            p = p *| 10 +| (spec[i] - '0');
            have_p = true;
        }
        if (i < spec.len and (spec[i] == ',' or spec[i] == '_')) {
            s.frac_grouping = spec[i];
            i += 1;
        }
        if (!have_p and s.frac_grouping == 0) return vm.raiseMsg(.ValueError, "Format specifier missing precision");
        if (have_p) s.precision = p;
    }
    if (i < spec.len) {
        var j = i;
        _ = nextCp(spec, &j);
        if (j != spec.len) return vm.raiseMsg(.ValueError, "Invalid format specifier");
        s.kind = spec[i];
    }
    if (s.width) |wv| if (wv > 100_000_000) return vm.raiseMsg(.ValueError, "Too many decimal digits in format string");
    return s;
}

/// Pads `body` to the spec's width with its fill and alignment, `default` when none is given.
pub fn pad(b: *Buf, spec: Spec, body: []const u8, default: u8) Err!void {
    const n = countChars(body);
    const width = spec.width orelse 0;
    if (n >= width) return b.add(body);
    const extra = width - n;
    const a = if (spec.alignment != 0) spec.alignment else default;
    switch (a) {
        '>' => {
            try b.repeat(spec.fill, extra);
            try b.add(body);
        },
        '^' => {
            try b.repeat(spec.fill, extra / 2);
            try b.add(body);
            try b.repeat(spec.fill, extra - extra / 2);
        },
        else => {
            try b.add(body);
            try b.repeat(spec.fill, extra);
        },
    }
}

/// `format(s, spec)` for a string.
pub fn formatStr(vm: *Vm, s: []const u8, spec_text: []const u8) Err!Value {
    if (spec_text.len == 0) return newStr(vm, s);
    const spec = try parseSpec(vm, spec_text);
    if (spec.kind != 0 and spec.kind != 's') return vm.raiseFmt(.ValueError, "Unknown format code '{c}' for object of type 'str'", .{spec.kind});
    if (spec.sign != 0) return vm.raiseMsg(.ValueError, "Sign not allowed in string format specifier");
    if (spec.alternate) return vm.raiseMsg(.ValueError, "Alternate form (#) not allowed in string format specifier");
    if (spec.alignment == '=') return vm.raiseMsg(.ValueError, "'=' alignment not allowed in string format specifier");
    if (spec.grouping != 0) return vm.raiseMsg(.ValueError, "Cannot specify ',' with 's'.");
    var body = s;
    if (spec.precision) |p| body = s[0..offsetIn(s, @intCast(@min(p, std.math.maxInt(u32))))];
    var b = Buf.init(vm);
    defer b.deinit();
    var sp = spec;
    if (spec.zero and !spec.fill_set) {
        sp.fill = '0';
    }
    try pad(&b, sp, body, '<');
    return b.toStr();
}

/// `format_value`: an f-string field. Conversion 1 is `!s`, 2 `!r` and 3 `!a`.
pub fn formatValue(vm: *Vm, value: Value, conv: u8, spec: Value) Err!Outcome {
    if (conv == 0 and spec == .none and isExactStr(vm, value)) return .{ .value = value };
    if (conv == 0 and (spec == .none or slice(vm, spec).len == 0)) {
        if (try ops.nativeStr(vm, value)) |s| return .{ .value = s };
    }
    if (conv == 0 and spec != .none) {
        const sp = slice(vm, spec);
        if (isExactStr(vm, value)) return .{ .value = try formatStr(vm, slice(vm, value), sp) };
        if (value.isSmall() or value.isFloat() or (value.isRef() and vm.heap.kind(value.asRef()) == .bigint)) {
            if (try num.format(vm, value, sp)) |s| return .{ .value = s };
        }
    }
    return vm.preludeCall("_format_value", &.{ value, Value.small(conv).?, spec });
}

// Searching.

/// The byte index of `needle` in `hay` at or after `from`, or null.
pub fn find(hay: []const u8, needle: []const u8, from: usize) ?usize {
    return @import("search.zig").find(hay, needle, from);
}

/// The code point index of byte offset `at`.
pub fn charIndex(bytes: []const u8, at: usize) u32 {
    return countChars(bytes[0..at]);
}

pub fn isSpace(c: u21) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x1f, 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => c >= 0x2000 and c <= 0x200a,
    };
}

pub fn isDigitCp(c: u21) bool {
    if (c >= '0' and c <= '9') return true;
    // Other decimal digit blocks: Arabic-Indic, Devanagari, fullwidth and others.
    const starts = [_]u21{ 0x660, 0x6f0, 0x7c0, 0x966, 0x9e6, 0xa66, 0xae6, 0xb66, 0xbe6, 0xc66, 0xce6, 0xd66, 0xe50, 0xed0, 0xf20, 0x1040, 0x17e0, 0x1810, 0xff10 };
    for (starts) |s| if (c >= s and c < s + 10) return true;
    return false;
}

pub fn digitValue(c: u21) ?u8 {
    if (c >= '0' and c <= '9') return @intCast(c - '0');
    const starts = [_]u21{ 0x660, 0x6f0, 0x7c0, 0x966, 0x9e6, 0xa66, 0xae6, 0xb66, 0xbe6, 0xc66, 0xce6, 0xd66, 0xe50, 0xed0, 0xf20, 0x1040, 0x17e0, 0x1810, 0xff10 };
    for (starts) |s| if (c >= s and c < s + 10) return @intCast(c - s);
    return null;
}

pub fn isAlphaCp(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphabetic(@intCast(c));
    if (c == 0xaa or c == 0xb5 or c == 0xba) return true;
    if (c >= 0xc0 and c <= 0x24f and c != 0xd7 and c != 0xf7) return true;
    if (c >= 0x370 and c <= 0x3ff and c != 0x37e and c != 0x387 and c != 0x375) return c != 0x378 and c != 0x379 and !(c >= 0x380 and c <= 0x385) and c != 0x38b and c != 0x38d and c != 0x3a2;
    if (c >= 0x400 and c <= 0x481) return true;
    if (c >= 0x48a and c <= 0x52f) return true;
    if (c >= 0x5d0 and c <= 0x5ea) return true;
    if (c >= 0x620 and c <= 0x64a) return true;
    if (c >= 0x904 and c <= 0x939) return true;
    if (c >= 0x3041 and c <= 0x3096) return true;
    if (c >= 0x30a1 and c <= 0x30fa) return true;
    if (c >= 0x4e00 and c <= 0x9fff) return true;
    if (c >= 0xac00 and c <= 0xd7a3) return true;
    if (c >= 0x1e00 and c <= 0x1fff) return true;
    if (c >= 0xff21 and c <= 0xff3a) return true;
    if (c >= 0xff41 and c <= 0xff5a) return true;
    return false;
}

/// The lowercase of a code point. Covers ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic.
pub fn lowerCp(c: u21) u21 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    if (c < 0x80) return c;
    // No code point between Cyrillic and the fullwidth letters maps.
    if (c > 0x42f and c < 0xff21) return c;
    if (c >= 0xc0 and c <= 0xde and c != 0xd7) return c + 32;
    if (c >= 0x100 and c <= 0x17f) {
        if (c == 0x130) return 'i';
        if ((c >= 0x139 and c <= 0x148) or (c >= 0x179 and c <= 0x17e)) return if (c % 2 == 1) c + 1 else c;
        if (c == 0x178) return 0xff;
        return if (c % 2 == 0 and c != 0x138) c + 1 else c;
    }
    if (c >= 0x391 and c <= 0x3ab and c != 0x3a2) return c + 32;
    if (c == 0x386) return 0x3ac;
    if (c >= 0x388 and c <= 0x38a) return c + 37;
    if (c >= 0x410 and c <= 0x42f) return c + 32;
    if (c >= 0x400 and c <= 0x40f) return c + 80;
    if (c >= 0xff21 and c <= 0xff3a) return c + 32;
    return c;
}

pub fn upperCp(c: u21) u21 {
    if (c >= 'a' and c <= 'z') return c - 32;
    if (c < 0x80) return c;
    // No code point between Cyrillic and the fullwidth letters maps.
    if (c > 0x45f and c < 0xff41) return c;
    if (c == 0xb5) return 0x39c;
    if (c >= 0xe0 and c <= 0xfe and c != 0xf7) return c - 32;
    if (c == 0xff) return 0x178;
    if (c >= 0x100 and c <= 0x17f) {
        if (c == 0x131) return 'I';
        if ((c >= 0x139 and c <= 0x148) or (c >= 0x179 and c <= 0x17e)) return if (c % 2 == 0) c - 1 else c;
        return if (c % 2 == 1 and c != 0x149 and c != 0x138) c - 1 else c;
    }
    if (c >= 0x3b1 and c <= 0x3cb and c != 0x3c2) return c - 32;
    if (c == 0x3c2) return 0x3a3;
    if (c == 0x3ac) return 0x386;
    if (c >= 0x3ad and c <= 0x3af) return c - 37;
    if (c >= 0x430 and c <= 0x44f) return c - 32;
    if (c >= 0x450 and c <= 0x45f) return c - 80;
    if (c >= 0xff41 and c <= 0xff5a) return c - 32;
    return c;
}

pub fn isUpperCp(c: u21) bool {
    return lowerCp(c) != c;
}

pub fn isLowerCp(c: u21) bool {
    return upperCp(c) != c or c == 0xdf or c == 0x138 or c == 0x149;
}

pub fn isIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    var first = true;
    while (i < s.len) {
        const c = nextCp(s, &i);
        const ok = c == '_' or isAlphaCp(c) or (!first and isDigitCp(c)) or (c >= 0x80 and !first and c != 0xb7 and !isSpace(c));
        if (!ok) return false;
        first = false;
    }
    return true;
}
