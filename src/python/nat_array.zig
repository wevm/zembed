//! The byte work behind `lib/array.py`: the items of an `array.array` live in a bytearray, and
//! these natives encode, decode, compare, search and move them in place, as CPython 3.15's
//! `Modules/arraymodule.c` does on x86_64 Linux. Each native takes the bytearray and the type
//! code. A value that needs a Python conversion, such as one with `__index__`, stops an encode
//! with a False result (or the index of the value), and the Python module converts the value
//! and calls again. Range errors raise OverflowError with CPython's messages.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const bigint = @import("bigint.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "array_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("array_get", get),
    native("array_set", set),
    native("array_append", append),
    native("array_insert", insert),
    native("array_pack", pack),
    native("array_list", list),
    native("array_take", take),
    native("array_put", put),
    native("array_drop", drop),
    native("array_swap", swap),
    native("array_reverse", reverse),
    native("array_diff", diff),
    native("array_find", find),
    native("array_count", count),
};

/// The type codes in CPython's descriptor order.
const Code = enum(u8) { b, B, u, w, h, H, i, I, l, L, q, Q, e, f, d, Zf, Zd };

/// How an item reads and compares.
const Family = enum(u8) { signed, unsigned, char, float, complex };

/// The largest item: a double complex.
const max_size = 16;

fn sizeOf(c: Code) u8 {
    const size: u8 = switch (c) {
        .b, .B => 1,
        .h, .H, .e => 2,
        .u, .w, .i, .I, .f => 4,
        .l, .L, .q, .Q, .d, .Zf => 8,
        .Zd => 16,
    };
    assert(size <= max_size);
    assert(std.math.isPowerOfTwo(size));
    return size;
}

fn familyOf(c: Code) Family {
    comptime assert(std.enums.values(Code).len == 17);
    comptime assert(@sizeOf(Code) == 1);
    return switch (c) {
        .b, .h, .i, .l, .q => .signed,
        .B, .H, .I, .L, .Q => .unsigned,
        .u, .w => .char,
        .e, .f, .d => .float,
        .Zf, .Zd => .complex,
    };
}

/// The type code a str argument names. The Python module validates codes, so another value
/// is a programming error that raises ValueError.
fn codeArg(vm: *Vm, v: Value) Err!Code {
    if (!text.isExactStr(vm, v)) return vm.raiseMsg(.ValueError, "bad typecode");
    const s = text.slice(vm, v);
    assert(text.isStr(vm, v));
    for (std.enums.values(Code)) |c| {
        assert(@tagName(c).len <= 2);
        if (std.mem.eql(u8, s, @tagName(c))) return c;
    }
    return vm.raiseMsg(.ValueError, "bad typecode");
}

/// The bytearray that holds an array's items.
fn bufArg(vm: *Vm, v: Value) Err!u32 {
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .bytearray) {
        return vm.typeError("array buffer must be a bytearray", .{});
    }
    assert(v.isRef());
    assert(vm.heap.kind(v.asRef()) == .bytearray);
    return v.asRef();
}

/// The items of a bytearray, which move at the next collection.
fn itemsOf(vm: *Vm, ba: u32) []u8 {
    const data = seq.bytesOf(vm, .ref(ba));
    assert(vm.heap.kind(ba) == .bytearray);
    assert(data.len <= std.math.maxInt(u32));
    return data;
}

/// Grows a bytearray to `need` bytes and returns all of them. The bytes past the old length
/// are the caller's to fill.
fn grow(vm: *Vm, ba: u32, need: usize) Err![]u8 {
    assert(need >= itemsOf(vm, ba).len);
    if (need > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    try seq.bytearrayReserve(vm, ba, need);
    const buf = vm.heap.field(ba, 1).*;
    if (buf == .none) return &.{};
    const room = vm.heap.data(buf.asRef());
    assert(room.len >= need);
    return room[0..need];
}

/// A small non-negative int argument.
fn countArg(vm: *Vm, v: Value) Err!usize {
    const n = num.toI64(vm, v) orelse return vm.raiseMsg(.OverflowError, "count too large");
    if (n < 0) return vm.raiseMsg(.ValueError, "negative count");
    assert(n >= 0);
    assert(n <= std.math.maxInt(i64));
    return @intCast(n);
}

/// The item index `v` names in an array of `n` items, counting from the end when negative.
fn indexIn(vm: *Vm, v: Value, n: usize, msg: []const u8) Err!usize {
    if (!num.isInt(vm, v)) return vm.typeError("array indices must be integers", .{});
    const raw = num.toI64(vm, v) orelse
        return vm.raiseMsg(.IndexError, "cannot fit 'int' into an index-sized integer");
    const len: i64 = @intCast(n);
    const at = if (raw < 0) raw + len else raw;
    if (at < 0 or at >= len) return vm.raiseMsg(.IndexError, msg);
    assert(at >= 0);
    assert(at < len);
    return @intCast(at);
}

/// One range check of CPython's integer conversions, with its two messages.
const Range = struct { lo: i128, hi: i128, below: []const u8, above: []const u8 };

const long_msg = "Python int too large to convert to C long";
const long_range: Range = .{
    .lo = -(1 << 63),
    .hi = (1 << 63) - 1,
    .below = long_msg,
    .above = long_msg,
};
const short_range: Range = .{
    .lo = -(1 << 15),
    .hi = (1 << 15) - 1,
    .below = "signed short integer is less than minimum",
    .above = "signed short integer is greater than maximum",
};
const int_range: Range = .{
    .lo = -(1 << 31),
    .hi = (1 << 31) - 1,
    .below = "signed integer is less than minimum",
    .above = "signed integer is greater than maximum",
};
const char_range: Range = .{
    .lo = -128,
    .hi = 127,
    .below = "signed char is less than minimum",
    .above = "signed char is greater than maximum",
};
const ubyte_range: Range = .{
    .lo = 0,
    .hi = 255,
    .below = "unsigned byte integer is less than minimum",
    .above = "unsigned byte integer is greater than maximum",
};
const ushort_range: Range = .{
    .lo = 0,
    .hi = 65535,
    .below = "unsigned short is less than minimum",
    .above = "unsigned short is greater than maximum",
};
const ulong_range: Range = .{
    .lo = 0,
    .hi = (1 << 64) - 1,
    .below = "can't convert negative value to unsigned int",
    .above = "Python int too large to convert to C unsigned long",
};
const uint_range: Range = .{
    .lo = 0,
    .hi = (1 << 32) - 1,
    .below = "can't convert negative value to unsigned int",
    .above = "unsigned int is greater than maximum",
};
const llong_range: Range = .{
    .lo = -(1 << 63),
    .hi = (1 << 63) - 1,
    .below = "int too big to convert",
    .above = "int too big to convert",
};
const ullong_range: Range = .{
    .lo = 0,
    .hi = (1 << 64) - 1,
    .below = "can't convert negative int to unsigned",
    .above = "int too big to convert",
};

/// The checks an integer code applies, widest first, as CPython's setters convert.
fn rangesOf(c: Code) []const Range {
    assert(familyOf(c) != .char);
    assert(familyOf(c) != .float);
    return switch (c) {
        .b => &.{ long_range, short_range, char_range },
        .B => &.{ long_range, ubyte_range },
        .h => &.{ long_range, short_range },
        .H => &.{ long_range, int_range, ushort_range },
        .i => &.{ long_range, int_range },
        .I => &.{ ulong_range, uint_range },
        .l => &.{long_range},
        .L => &.{ulong_range},
        .q => &.{llong_range},
        .Q => &.{ullong_range},
        else => unreachable,
    };
}

/// The int `v` holds, clamped to 2**96 in magnitude, or null when `v` is no int.
fn intOf(vm: *Vm, v: Value) ?i128 {
    if (!num.isInt(vm, v)) return null;
    var small: num.Small = undefined;
    const i = num.view(vm, v, &small).?;
    const n = bigint.trimmed(i.mag);
    assert(n <= i.mag.len);
    const limit: i128 = 1 << 96;
    if (n > 2) return if (i.neg) -limit else limit;
    var mag: u128 = 0;
    for (0..n) |k| mag |= @as(u128, i.mag[k]) << @intCast(64 * k);
    if (mag > 1 << 96) return if (i.neg) -limit else limit;
    const m: i128 = @intCast(mag);
    return if (i.neg) -m else m;
}

/// The float of a float or int value, or null when the value needs a Python conversion.
fn floatOf(vm: *Vm, v: Value) Err!?f64 {
    if (num.isFloat(vm, v)) return num.floatOf(vm, v);
    if (!num.isInt(vm, v)) return null;
    const x = try num.toFloat(vm, v);
    assert(!std.math.isNan(x));
    assert(!std.math.isInf(x));
    return x;
}

/// The parts of a complex, float or int value, or null when it needs a Python conversion.
fn complexOf(vm: *Vm, v: Value) Err!?[2]f64 {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .complex) {
        const re = vm.heap.field(v.asRef(), 0).*;
        const im = vm.heap.field(v.asRef(), 1).*;
        assert(re.isFloat());
        assert(im.isFloat());
        return .{ re.asFloat(), im.asFloat() };
    }
    const x = try floatOf(vm, v) orelse return null;
    return .{ x, 0.0 };
}

fn writeLe(out: []u8, bits: u64) void {
    assert(out.len >= 1);
    assert(out.len <= 8);
    var x = bits;
    for (out) |*byte| {
        byte.* = @truncate(x);
        x >>= 8;
    }
}

fn readLe(in: []const u8) u64 {
    assert(in.len >= 1);
    assert(in.len <= 8);
    var x: u64 = 0;
    var k = in.len;
    while (k > 0) {
        k -= 1;
        x = (x << 8) | in[k];
    }
    return x;
}

/// The bits of `x` as a half float, as CPython's `PyFloat_Pack2` rounds them. A NaN keeps its
/// sign and the top bits of its payload. Null means the value overflows.
fn halfBits(x: f64) ?u16 {
    const v: u64 = @bitCast(x);
    if (std.math.isNan(x)) {
        var bits: u16 = @intCast((v & 0xffc0000000000) >> 42);
        if (bits == 0) bits = 1 << 9;
        assert(bits < 1 << 10);
        const sign: u16 = @intCast(v >> 63);
        return sign << 15 | 0x7c00 | bits;
    }
    const h: f16 = @floatCast(x);
    if (std.math.isInf(h) and !std.math.isInf(x)) return null;
    assert(!std.math.isNan(h));
    return @bitCast(h);
}

/// Writes a half, single or double float. Only a half float can overflow.
fn writeFloat(vm: *Vm, out: []u8, x: f64) Err!void {
    assert(out.len >= 2);
    assert(out.len <= 8);
    switch (out.len) {
        2 => {
            // CPython converts to a C float before it packs the half float.
            const single: f32 = @floatCast(x);
            const h = halfBits(single) orelse
                return vm.raiseMsg(.OverflowError, "float too large to pack with e format");
            writeLe(out, h);
        },
        4 => {
            const f: f32 = @floatCast(x);
            writeLe(out, @as(u32, @bitCast(f)));
        },
        else => writeLe(out, @as(u64, @bitCast(x))),
    }
}

fn readFloat(in: []const u8) f64 {
    assert(in.len >= 2);
    assert(in.len <= 8);
    const bits = readLe(in);
    return switch (in.len) {
        2 => @floatCast(@as(f16, @bitCast(@as(u16, @intCast(bits))))),
        4 => @floatCast(@as(f32, @bitCast(@as(u32, @intCast(bits))))),
        else => @bitCast(bits),
    };
}

/// Encodes `v` as an item of code `c` into `out`, which holds exactly one item. Returns false,
/// with `out` untouched, when the value needs a Python conversion or a type error.
fn encode(vm: *Vm, c: Code, v: Value, out: []u8) Err!bool {
    assert(out.len == sizeOf(c));
    switch (familyOf(c)) {
        .signed, .unsigned => {
            const x = intOf(vm, v) orelse return false;
            for (rangesOf(c)) |r| {
                if (x < r.lo) return vm.raiseMsg(.OverflowError, r.below);
                if (x > r.hi) return vm.raiseMsg(.OverflowError, r.above);
            }
            const bits: u128 = @bitCast(x);
            writeLe(out, @truncate(bits));
        },
        .char => {
            if (!text.isStr(vm, v) or text.len(vm, v) != 1) return false;
            var at: usize = 0;
            writeLe(out, text.nextCp(text.slice(vm, v), &at));
        },
        .float => try writeFloat(vm, out, try floatOf(vm, v) orelse return false),
        .complex => {
            const z = try complexOf(vm, v) orelse return false;
            const half = out.len / 2;
            try writeFloat(vm, out[0..half], z[0]);
            try writeFloat(vm, out[half..], z[1]);
        },
    }
    assert(out.len <= max_size);
    return true;
}

/// The one-character str of code point `cp`, as CPython's `PyUnicode_FromOrdinal` builds it.
fn charValue(vm: *Vm, cp: u64) Err!Value {
    if (cp > 0x10ffff) return vm.raiseMsg(.ValueError, "chr() arg not in range(0x110000)");
    var buf: [4]u8 = undefined;
    const n = text.encodeCp(@intCast(cp), &buf);
    assert(n >= 1);
    assert(n <= 4);
    return text.newStr(vm, buf[0..n]);
}

/// The value of the item of code `c` in `in`.
fn decode(vm: *Vm, c: Code, in: []const u8) Err!Value {
    assert(in.len == sizeOf(c));
    switch (familyOf(c)) {
        .signed => {
            const shift: u6 = @intCast(64 - in.len * 8);
            const bits: u64 = readLe(in) << shift;
            return num.fromI64(vm, @as(i64, @bitCast(bits)) >> shift);
        },
        .unsigned => return num.fromU64(vm, readLe(in)),
        .char => return charValue(vm, readLe(in)),
        .float => return Value.float(readFloat(in)),
        .complex => {
            const half = in.len / 2;
            assert(half == 4 or half == 8);
            return ops.newComplex(vm, readFloat(in[0..half]), readFloat(in[half..]));
        },
    }
}

/// `array_get(buf, code, i)`: the item at index `i`, counting from the end when negative.
fn get(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_get", 3, 3);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const size = sizeOf(c);
    const data = itemsOf(vm, ba);
    const at = try indexIn(vm, a.at(2), data.len / size, "array index out of range");
    assert(size <= max_size);
    assert(at * size + size <= data.len);
    return decode(vm, c, data[at * size ..][0..size]);
}

/// `array_set(buf, code, i, value)`: stores `value` at index `i`. Returns False, storing
/// nothing, when the value needs a Python conversion.
fn set(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_set", 4, 4);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const size = sizeOf(c);
    const data = itemsOf(vm, ba);
    const msg = "array assignment index out of range";
    const at = try indexIn(vm, a.at(2), data.len / size, msg);
    assert(size <= max_size);
    assert(at * size + size <= data.len);
    if (!try encode(vm, c, a.at(3), data[at * size ..][0..size])) return .false;
    return .none;
}

/// `array_append(buf, code, value)`: appends `value`, or returns False when it needs a Python
/// conversion.
fn append(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_append", 3, 3);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const size = sizeOf(c);
    var tmp: [max_size]u8 = undefined;
    const item = tmp[0..size];
    if (!try encode(vm, c, a.at(2), item)) return .false;
    const n = itemsOf(vm, ba).len;
    const room = try grow(vm, ba, n + size);
    assert(room.len == n + size);
    @memcpy(room[n..], item);
    seq.bytearraySetLen(vm, ba, n + size);
    assert(itemsOf(vm, ba).len == n + size);
    return .none;
}

/// The insertion point an index names in an array of `n` items, clamped to the ends.
fn clampIndex(vm: *Vm, v: Value, n: usize) usize {
    const len: i64 = @intCast(n);
    const raw = num.toI64(vm, v) orelse
        (if (num.isNegative(vm, v)) -len else len);
    const at = if (raw < 0) @max(raw + len, 0) else @min(raw, len);
    assert(at >= 0);
    assert(at <= len);
    return @intCast(at);
}

/// `array_insert(buf, code, i, value)`: inserts `value` before index `i`, or returns False
/// when it needs a Python conversion.
fn insert(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_insert", 4, 4);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    if (!num.isInt(vm, a.at(2))) return vm.typeError("an integer is required", .{});
    const size = sizeOf(c);
    var tmp: [max_size]u8 = undefined;
    const item = tmp[0..size];
    if (!try encode(vm, c, a.at(3), item)) return .false;
    const n = itemsOf(vm, ba).len / size;
    const where = clampIndex(vm, a.at(2), n);
    const room = try grow(vm, ba, (n + 1) * size);
    std.mem.copyBackwards(u8, room[(where + 1) * size ..], room[where * size .. n * size]);
    @memcpy(room[where * size ..][0..size], item);
    seq.bytearraySetLen(vm, ba, (n + 1) * size);
    assert(where <= n);
    assert(room.len == (n + 1) * size);
    return .none;
}

/// `array_pack(code, items)`: the bytes of a list or tuple of values. Returns the index of the
/// first value that needs a Python conversion instead.
fn pack(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_pack", 2, 2);
    const c = try codeArg(vm, a.at(0));
    const size = sizeOf(c);
    const first = (try coll.fastItems(vm, a.at(1))) orelse
        return vm.typeError("array_pack() needs a list or a tuple", .{});
    const total = std.math.mul(usize, first.len, size) catch
        return vm.raiseMsg(.MemoryError, "");
    try vm.charge(first.len / 16 + 1);
    const out = try seq.newBytesLen(vm, total);
    const items = (try coll.fastItems(vm, a.at(1))).?;
    const data = vm.heap.data(out.asRef());
    assert(items.len == first.len);
    assert(data.len == total);
    for (items, 0..) |v, k| {
        if (!try encode(vm, c, v, data[k * size ..][0..size])) return Value.small(k).?;
    }
    return out;
}

/// `array_list(buf, code)`: the items as a list.
fn list(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_list", 2, 2);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const size = sizeOf(c);
    const data = itemsOf(vm, ba);
    const n = data.len / size;
    try vm.charge(n / 16 + 1);
    const items = vm.gpa.alloc(Value, n) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(items);
    for (items, 0..) |*slot, k| slot.* = try decode(vm, c, data[k * size ..][0..size]);
    assert(items.len == n);
    assert(data.len >= n * size);
    return coll.newList(vm, items);
}

/// The settings of an extended slice: the item size, the first item, the step and the count.
const Stride = struct { size: usize, start: i64, step: i64, n: usize };

/// Reads the four slice arguments from `a` at `first` and checks that every item they name
/// lies inside an array of `len` bytes.
fn strideArgs(vm: *Vm, a: Args, first: usize, len: usize) Err!Stride {
    const size = try countArg(vm, a.at(first));
    const start = num.toI64(vm, a.at(first + 1)) orelse -1;
    const step = num.toI64(vm, a.at(first + 2)) orelse 0;
    const n = try countArg(vm, a.at(first + 3));
    if (size == 0 or size > max_size) return vm.raiseMsg(.ValueError, "bad item size");
    const items: i64 = @intCast(len / size);
    if (n == 0) return .{ .size = size, .start = 0, .step = 1, .n = 0 };
    const span = std.math.mul(i64, step, @intCast(n - 1)) catch -1;
    const last = std.math.add(i64, start, span) catch -1;
    const bad = start < 0 or start >= items or last < 0 or last >= items or step == 0;
    if (bad) return vm.raiseMsg(.ValueError, "slice out of range");
    assert(start >= 0);
    assert(last < items);
    return .{ .size = size, .start = start, .step = step, .n = n };
}

/// The byte offset of item `k` of a stride.
fn strideAt(s: Stride, k: usize) usize {
    assert(k < s.n);
    const at = s.start + s.step * @as(i64, @intCast(k));
    assert(at >= 0);
    return @as(usize, @intCast(at)) * s.size;
}

/// `array_take(buf, size, start, step, n)`: a new bytearray of the `n` items an extended
/// slice names.
fn take(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_take", 5, 5);
    const ba = try bufArg(vm, a.at(0));
    const s = try strideArgs(vm, a, 1, itemsOf(vm, ba).len);
    const out = try seq.newBytearray(vm, vm.class(.bytearray), "");
    const room = try grow(vm, out.asRef(), s.n * s.size);
    const data = itemsOf(vm, ba);
    for (0..s.n) |k| {
        @memcpy(room[k * s.size ..][0..s.size], data[strideAt(s, k)..][0..s.size]);
    }
    seq.bytearraySetLen(vm, out.asRef(), s.n * s.size);
    assert(room.len == s.n * s.size);
    assert(itemsOf(vm, out.asRef()).len == room.len);
    return out;
}

/// `array_put(buf, size, start, step, n, src)`: stores the `n` items of `src` at the
/// positions an extended slice names.
fn put(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_put", 6, 6);
    const ba = try bufArg(vm, a.at(0));
    const data = itemsOf(vm, ba);
    const s = try strideArgs(vm, a, 1, data.len);
    const src = seq.bytesOf(vm, a.at(5));
    if (src.len != s.n * s.size) return vm.raiseMsg(.ValueError, "source size mismatch");
    if (s.n > 0 and src.ptr == data.ptr) return vm.raiseMsg(.ValueError, "source overlaps");
    assert(src.len == s.n * s.size);
    assert(s.size <= max_size);
    for (0..s.n) |k| {
        @memcpy(data[strideAt(s, k)..][0..s.size], src[k * s.size ..][0..s.size]);
    }
    return .none;
}

/// `array_drop(buf, size, start, step, n)`: deletes the `n` items an extended slice with a
/// positive step names.
fn drop(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_drop", 5, 5);
    const ba = try bufArg(vm, a.at(0));
    const data = itemsOf(vm, ba);
    const s = try strideArgs(vm, a, 1, data.len);
    if (s.step < 0) return vm.raiseMsg(.ValueError, "negative step");
    const len = data.len / s.size;
    var w: usize = @intCast(s.start);
    var removed: usize = 0;
    var r: usize = w;
    while (r < len) : (r += 1) {
        if (removed < s.n and r * s.size == strideAt(s, removed)) {
            removed += 1;
            continue;
        }
        @memmove(data[w * s.size ..][0..s.size], data[r * s.size ..][0..s.size]);
        w += 1;
    }
    assert(removed == s.n);
    assert(w + s.n == len or s.n == 0);
    seq.bytearraySetLen(vm, ba, (len - s.n) * s.size);
    return .none;
}

/// `array_swap(buf, code)`: reverses the bytes of each item, or of each half of a complex
/// item, as CPython's `byteswap` does.
fn swap(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_swap", 2, 2);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const part: usize = if (familyOf(c) == .complex) sizeOf(c) / 2 else sizeOf(c);
    const data = itemsOf(vm, ba);
    if (data.len % part != 0) return vm.raiseMsg(.ValueError, "bytes length not a multiple of item size");
    try vm.charge(data.len / 64 + 1);
    var at: usize = 0;
    while (at + part <= data.len) : (at += part) std.mem.reverse(u8, data[at..][0..part]);
    assert(part >= 1);
    assert(data.len % part == 0);
    return .none;
}

/// `array_reverse(buf, size)`: reverses the order of the items.
fn reverse(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_reverse", 2, 2);
    const ba = try bufArg(vm, a.at(0));
    const size = try countArg(vm, a.at(1));
    if (size == 0 or size > max_size) return vm.raiseMsg(.ValueError, "bad item size");
    const data = itemsOf(vm, ba);
    const n = data.len / size;
    try vm.charge(n / 16 + 1);
    var tmp: [max_size]u8 = undefined;
    assert(size <= tmp.len);
    for (0..n / 2) |k| {
        const p = data[k * size ..][0..size];
        const q = data[(n - 1 - k) * size ..][0..size];
        @memcpy(tmp[0..size], p);
        @memcpy(p, q);
        @memcpy(q, tmp[0..size]);
    }
    assert(n * size <= data.len);
    return .none;
}

/// An item or a value as the comparisons see it.
const Num = union(enum) { int: i128, float: f64, complex: [2]f64, char: u32 };

fn itemNum(c: Code, in: []const u8) Num {
    assert(in.len == sizeOf(c));
    const half = in.len / 2;
    assert(half * 2 == in.len or in.len == 1);
    return switch (familyOf(c)) {
        .signed => blk: {
            const shift: u6 = @intCast(64 - in.len * 8);
            const bits: u64 = readLe(in) << shift;
            break :blk .{ .int = @as(i64, @bitCast(bits)) >> shift };
        },
        .unsigned => .{ .int = readLe(in) },
        .char => .{ .char = @truncate(readLe(in)) },
        .float => .{ .float = readFloat(in) },
        .complex => .{ .complex = .{ readFloat(in[0..half]), readFloat(in[half..]) } },
    };
}

/// The value of an exact int, bool, float, complex or one-character str, or null when
/// equality needs Python's comparison.
fn valueNum(vm: *Vm, v: Value) ?Num {
    if (v.isFloat()) return .{ .float = v.asFloat() };
    if (v.isSmall()) return .{ .int = v.asSmall() };
    if (v.isBool()) return .{ .int = @intFromBool(v == .true) };
    if (!v.isRef()) return null;
    switch (vm.heap.kind(v.asRef())) {
        .bigint => {
            const x = intOf(vm, v).?;
            if (@abs(x) >= 1 << 96) return null;
            return .{ .int = x };
        },
        .complex => {
            const re = vm.heap.field(v.asRef(), 0).*;
            const im = vm.heap.field(v.asRef(), 1).*;
            assert(re.isFloat());
            assert(im.isFloat());
            return .{ .complex = .{ re.asFloat(), im.asFloat() } };
        },
        .str => {
            if (text.len(vm, v) != 1) return null;
            var at: usize = 0;
            return .{ .char = text.nextCp(text.slice(vm, v), &at) };
        },
        else => return null,
    }
}

/// Whether an int equals a float exactly, as Python compares them.
fn intEqFloat(i: i128, f: f64) bool {
    assert(@abs(i) <= 1 << 96);
    if (!std.math.isFinite(f) or @trunc(f) != f) return false;
    if (@abs(f) >= 0x1p100) return false;
    assert(@abs(f) < 0x1p100);
    return @as(i128, @intFromFloat(f)) == i;
}

/// Whether two items or values are equal, as Python's `==` finds them.
fn numEq(x: Num, y: Num) bool {
    assert(x != .int or @abs(x.int) <= 1 << 96);
    assert(y != .int or @abs(y.int) <= 1 << 96);
    return switch (x) {
        .char => |p| y == .char and y.char == p,
        .int => |i| switch (y) {
            .int => |j| i == j,
            .float => |f| intEqFloat(i, f),
            .complex => |z| z[1] == 0 and intEqFloat(i, z[0]),
            .char => false,
        },
        .float => |f| switch (y) {
            .int => |j| intEqFloat(j, f),
            .float => |g| f == g,
            .complex => |z| z[1] == 0 and z[0] == f,
            .char => false,
        },
        .complex => |z| switch (y) {
            .int => |j| z[1] == 0 and intEqFloat(j, z[0]),
            .float => |g| z[1] == 0 and z[0] == g,
            .complex => |w| z[0] == w[0] and z[1] == w[1],
            .char => false,
        },
    };
}

/// `array_diff(buf1, code1, buf2, code2)`: the index of the first pair of items that differ,
/// or the length of the shorter array.
fn diff(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_diff", 4, 4);
    const ba = try bufArg(vm, a.at(0));
    const ca = try codeArg(vm, a.at(1));
    const bb = try bufArg(vm, a.at(2));
    const cb = try codeArg(vm, a.at(3));
    const sa = sizeOf(ca);
    const sb = sizeOf(cb);
    const da = itemsOf(vm, ba);
    const db = itemsOf(vm, bb);
    const n = @min(da.len / sa, db.len / sb);
    try vm.charge(n / 16 + 1);
    for (0..n) |k| {
        const x = itemNum(ca, da[k * sa ..][0..sa]);
        if (!numEq(x, itemNum(cb, db[k * sb ..][0..sb]))) return Value.small(k).?;
    }
    assert(n * sa <= da.len);
    assert(n * sb <= db.len);
    return Value.small(n).?;
}

/// `array_find(buf, code, value, start, stop)`: the index of the first item in
/// `[start, stop)` equal to `value`, -1 when none is, or None when equality needs Python.
fn find(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_find", 5, 5);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const key = valueNum(vm, a.at(2)) orelse return .none;
    const size = sizeOf(c);
    const data = itemsOf(vm, ba);
    const n = data.len / size;
    const start = clampIndex(vm, a.at(3), n);
    const stop = clampIndex(vm, a.at(4), n);
    try vm.charge(n / 16 + 1);
    var k = start;
    while (k < stop) : (k += 1) {
        if (numEq(itemNum(c, data[k * size ..][0..size]), key)) return Value.small(k).?;
    }
    assert(k >= start);
    assert(k <= n);
    return Value.small(-1).?;
}

/// `array_count(buf, code, value)`: the count of items equal to `value`, or None when
/// equality needs Python.
fn count(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "array_count", 3, 3);
    const ba = try bufArg(vm, a.at(0));
    const c = try codeArg(vm, a.at(1));
    const key = valueNum(vm, a.at(2)) orelse return .none;
    const size = sizeOf(c);
    const data = itemsOf(vm, ba);
    const n = data.len / size;
    try vm.charge(n / 16 + 1);
    var found: usize = 0;
    for (0..n) |k| {
        if (numEq(itemNum(c, data[k * size ..][0..size]), key)) found += 1;
    }
    assert(found <= n);
    assert(n * size <= data.len);
    return Value.small(found).?;
}
