//! The byte work behind `lib/_struct.py`: compiling a struct format, packing values into
//! bytes and unpacking them, with the sizes, alignment and byte order of CPython 3.15 on
//! x86_64 Linux. A compiled format is a bytes object: one byte for the table (native, little
//! or big) and then one 25-byte code per format item. Packing reads ints, floats, complex
//! numbers, bools and bytes natively. A value that needs a Python conversion, such as one
//! with `__index__`, stops the pack with a False result, and the Python module converts the
//! values and packs again. Errors raise the module's `error` class with CPython's messages.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const bigint = @import("bigint.zig");
const nat_bin = @import("nat_bin.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Buf = text.Buf;
const raiseIn = nat_bin.raiseIn;
const raiseInFmt = nat_bin.raiseInFmt;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "struct_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("struct_compile", compile),
    native("struct_pack", pack),
    native("struct_unpack", unpack),
    native("struct_kinds", kindsOf),
};

/// The three tables of format codes. `=` and `<` read the little-endian table on x86_64.
const Table = enum(u8) { native = 0, little = 1, big = 2 };

/// One format code: its size, its native alignment, and whether the standard tables have it.
const Def = struct { size: u8, alignment: u8, standard_size: u8 };

/// The definition of format code `c`, or null for a byte that is no code.
fn defOf(c: u8) ?Def {
    const def: Def = switch (c) {
        'x', 'b', 'B', 'c', 's', 'p' => .{ .size = 1, .alignment = 0, .standard_size = 1 },
        '?' => .{ .size = 1, .alignment = 1, .standard_size = 1 },
        'h', 'H', 'e' => .{ .size = 2, .alignment = 2, .standard_size = 2 },
        'i', 'I', 'f' => .{ .size = 4, .alignment = 4, .standard_size = 4 },
        'l', 'L' => .{ .size = 8, .alignment = 8, .standard_size = 4 },
        'q', 'Q', 'd' => .{ .size = 8, .alignment = 8, .standard_size = 8 },
        'n', 'N', 'P' => .{ .size = 8, .alignment = 8, .standard_size = 0 },
        'F' => .{ .size = 8, .alignment = 4, .standard_size = 8 },
        'D' => .{ .size = 16, .alignment = 8, .standard_size = 16 },
        else => return null,
    };
    assert(def.alignment <= def.size);
    assert(def.size >= def.standard_size);
    return def;
}

/// One compiled item: `repeat` values of `size` bytes from `offset`, or for `s` and `p`
/// one value of `size` bytes.
const Code = struct { c: u8, offset: u64, size: u64, repeat: u64 };

const code_len = 25;
const max_size: u64 = std.math.maxInt(i64);

fn writeCode(out: *Buf, code: Code) Err!void {
    var b: [code_len]u8 = undefined;
    b[0] = code.c;
    std.mem.writeInt(u64, b[1..9], code.offset, .little);
    std.mem.writeInt(u64, b[9..17], code.size, .little);
    std.mem.writeInt(u64, b[17..25], code.repeat, .little);
    assert(code.c != 0);
    assert(code.offset <= max_size);
    try out.add(&b);
}

/// Whether `desc` is a format `compile` could have written. A guest can replace the one a
/// `Struct` keeps, so each native checks it before `readCode` relies on it.
fn wellFormed(desc: []const u8) bool {
    if (desc.len % code_len != 1) return false;
    if (desc[0] > @backingInt(Table.big)) return false;
    const table: Table = @fromBackingInt(desc[0]);
    var i: u64 = 0;
    while (i < codeCount(desc)) : (i += 1) {
        const at: usize = @intCast(1 + i * code_len);
        const def = defOf(desc[at]) orelse return false;
        const code = readCode(desc, i);
        if (code.offset > max_size or code.size > max_size or code.repeat == 0) return false;
        const room = max_size - code.offset;
        switch (code.c) {
            'x' => return false,
            's', 'p' => if (code.repeat != 1 or code.size > room) return false,
            else => {
                const size: u64 = if (table == .native) def.size else def.standard_size;
                if (size == 0 or code.size != size or code.repeat > room / size) return false;
            },
        }
    }
    assert(i == codeCount(desc));
    return true;
}

/// The compiled format in argument `v`, or ValueError when it is damaged.
fn descArg(vm: *Vm, v: Value) Err![]const u8 {
    const desc = try nat_bin.bytesArg(vm, v);
    if (!wellFormed(desc)) return vm.raiseMsg(.ValueError, "bad struct codes");
    assert(desc.len >= 1);
    return desc;
}

/// Code `i` of a compiled format, which `wellFormed` checks.
fn readCode(desc: []const u8, i: u64) Code {
    assert(desc.len % code_len == 1);
    const b = desc[@intCast(1 + i * code_len)..][0..code_len];
    assert(b[0] != 0);
    return .{
        .c = b[0],
        .offset = std.mem.readInt(u64, b[1..9], .little),
        .size = std.mem.readInt(u64, b[9..17], .little),
        .repeat = std.mem.readInt(u64, b[17..25], .little),
    };
}

fn codeCount(desc: []const u8) u64 {
    assert(desc.len >= 1);
    assert(desc.len % code_len == 1);
    return (desc.len - 1) / code_len;
}

fn isSpace(c: u8) bool {
    comptime assert(std.ascii.isWhitespace(0x0b));
    comptime assert(!std.ascii.isWhitespace(0));
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// The state of one walk over a format string.
const Parse = struct {
    fmt: []const u8,
    table: Table,
    i: u32,
    size: u64 = 0,
    len: u64 = 0,
};

/// Why a walk over a format string stopped.
const ParseError = enum { bad_char, no_code, too_long };

fn parseMessage(e: ParseError) []const u8 {
    const msg = switch (e) {
        .bad_char => "bad char in struct format",
        .no_code => "repeat count given without format specifier",
        .too_long => "total struct size too long",
    };
    assert(msg.len > 0);
    assert(std.ascii.isLower(msg[0]));
    return msg;
}

/// Reads the next item of the format into `code`, or returns null at the end. The item's
/// offset is the size so far after alignment, and `p.size` moves past the item.
fn nextItem(p: *Parse, code: *Code) union(enum) { item, end, err: ParseError } {
    while (p.i < p.fmt.len and isSpace(p.fmt[p.i])) p.i += 1;
    if (p.i >= p.fmt.len) return .end;
    var count: u64 = 1;
    if (std.ascii.isDigit(p.fmt[p.i])) {
        count = 0;
        while (p.i < p.fmt.len and std.ascii.isDigit(p.fmt[p.i])) : (p.i += 1) {
            const d = p.fmt[p.i] - '0';
            if (count > (max_size - d) / 10) return .{ .err = .too_long };
            count = count * 10 + d;
        }
        if (p.i >= p.fmt.len) return .{ .err = .no_code };
    }
    var c = p.fmt[p.i];
    p.i += 1;
    if (c == 'Z') {
        const next: u8 = if (p.i < p.fmt.len) p.fmt[p.i] else 0;
        if (next != 'f' and next != 'd') return .{ .err = .bad_char };
        c = if (next == 'f') 'F' else 'D';
        p.i += 1;
    }
    const def = defOf(c) orelse return .{ .err = .bad_char };
    assert(c != 'Z');
    const item_size: u64 = if (p.table == .native) def.size else def.standard_size;
    if (item_size == 0) return .{ .err = .bad_char };
    if (p.table == .native and def.alignment > 0 and p.size > 0) {
        const extra = (def.alignment - 1) - (p.size - 1) % def.alignment;
        if (extra > max_size - p.size) return .{ .err = .too_long };
        p.size += extra;
    }
    if (count > (max_size - p.size) / item_size) return .{ .err = .too_long };
    assert(p.table != .native or def.alignment == 0 or p.size % def.alignment == 0);
    const is_text = c == 's' or c == 'p';
    code.* = .{
        .c = c,
        .offset = p.size,
        .size = if (is_text) count else item_size,
        .repeat = if (is_text) 1 else count,
    };
    p.size += count * item_size;
    if (c != 'x') p.len += code.repeat;
    assert(p.size <= max_size);
    return .item;
}

/// `struct_compile(error, format)`: `(codes, size, count)` for a str format.
fn compile(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "struct_compile", 2, 2);
    if (!text.isStr(vm, a.at(1))) return vm.typeError("format must be str", .{});
    var fmt = text.slice(vm, a.at(1));
    for (fmt) |c| {
        if (c >= 0x80) return vm.raiseMsg(.ValueError, "non-ASCII character in struct format");
    }
    if (std.mem.indexOfScalar(u8, fmt, 0) != null) {
        return raiseIn(vm, a.at(0), "embedded null character");
    }
    var table: Table = .native;
    if (fmt.len > 0) switch (fmt[0]) {
        '<', '=' => table = .little,
        '>', '!' => table = .big,
        else => {},
    };
    if (fmt.len > 0 and std.mem.indexOfScalar(u8, "<=>!@", fmt[0]) != null) fmt = fmt[1..];
    var p: Parse = .{ .fmt = fmt, .table = table, .i = 0 };
    assert(p.size == 0);
    var codes = Buf.init(vm);
    defer codes.deinit();
    try codes.byte(@backingInt(table));
    while (true) {
        var code: Code = undefined;
        switch (nextItem(&p, &code)) {
            .end => break,
            .err => |e| return raiseIn(vm, a.at(0), parseMessage(e)),
            .item => {},
        }
        if (code.c == 'x' or code.repeat == 0) continue;
        try vm.charge(1);
        try writeCode(&codes, code);
    }
    assert(codes.items().len % code_len == 1);
    assert(p.i == p.fmt.len);
    const desc = try seq.newBytes(vm, codes.items());
    return object.newTuple(vm, &.{ desc, try num.fromU64(vm, p.size), try num.fromU64(vm, p.len) });
}

/// `struct_kinds(codes)`: the code letter of each value in order, for the Python module's
/// conversions.
fn kindsOf(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "struct_kinds", 1, 1);
    const desc = try descArg(vm, a.at(0));
    var kinds = Buf.init(vm);
    defer kinds.deinit();
    var i: u64 = 0;
    while (i < codeCount(desc)) : (i += 1) {
        const code = readCode(desc, i);
        try vm.charge(code.repeat / 64 + 1);
        var k: u64 = 0;
        while (k < code.repeat) : (k += 1) try kinds.byte(code.c);
    }
    assert(i == codeCount(desc));
    assert(desc[0] <= 2);
    return text.newStr(vm, kinds.items());
}

/// An int value as a sign and a magnitude, with `wide` set when the magnitude passes 64 bits.
const IntVal = struct { neg: bool, mag: u64, wide: bool };

/// The int `v` holds, or null when it is no int and needs a Python conversion.
fn intOf(vm: *Vm, v: Value) ?IntVal {
    var small: num.Small = undefined;
    const i = num.view(vm, v, &small) orelse return null;
    const n = bigint.trimmed(i.mag);
    const mag: u64 = if (n > 0) i.mag[0] else 0;
    assert(n <= i.mag.len);
    assert(n > 0 or mag == 0);
    return .{ .neg = i.neg and (n > 0), .mag = mag, .wide = n > 1 };
}

/// The bits of `iv` in two's complement when it lies in the range of a `size`-byte integer,
/// signed or not.
fn intBits(iv: IntVal, size: u64, signed: bool) ?u64 {
    assert(size >= 1);
    assert(size <= 8);
    if (iv.wide) return null;
    const bits: u7 = @intCast(size * 8);
    if (signed) {
        const limit: u64 = @as(u64, 1) << @intCast(bits - 1);
        if (iv.neg and iv.mag > limit) return null;
        if (!iv.neg and iv.mag >= limit) return null;
    } else {
        if (iv.neg) return null;
        if (bits < 64 and iv.mag >= @as(u64, 1) << @intCast(bits)) return null;
    }
    const raw = if (iv.neg) 0 -% iv.mag else iv.mag;
    assert(bits == 64 or !signed or iv.mag <= @as(u64, 1) << @intCast(bits - 1));
    return raw;
}

fn isSigned(c: u8) bool {
    assert(c != 0);
    assert(defOf(c) != null);
    return switch (c) {
        'b', 'h', 'i', 'l', 'q', 'n' => true,
        else => false,
    };
}

/// Raises the range error of an integer code.
fn rangeError(vm: *Vm, err: Value, c: u8, size: u64) Err {
    assert(size >= 1);
    assert(size <= 8);
    const bits: u7 = @intCast(size * 8);
    if (!isSigned(c)) {
        const all: u64 = std.math.maxInt(u64);
        const hi = all >> @intCast(64 - @as(u8, bits));
        return raiseInFmt(vm, err, "'{c}' format requires 0 <= number <= {d}", .{ c, hi });
    }
    const hi: i64 = @intCast((@as(u64, 1) << @intCast(bits - 1)) - 1);
    return raiseInFmt(vm, err, "'{c}' format requires {d} <= number <= {d}", .{ c, -hi - 1, hi });
}

/// The float of an int or float value, or null when the value needs a Python conversion.
/// An int too large for a float reads as infinity.
fn floatOf(vm: *Vm, v: Value) ?f64 {
    if (v.isFloat()) return v.asFloat();
    const iv = intOf(vm, v) orelse return null;
    if (!iv.wide) {
        const m: f64 = @floatFromInt(iv.mag);
        return if (iv.neg) -m else m;
    }
    var small: num.Small = undefined;
    const i = num.view(vm, v, &small).?;
    const m = bigint.toFloat(i.mag);
    assert(m > 0);
    return if (i.neg) -m else m;
}

fn writeUint(out: []u8, bits: u64, little: bool) void {
    assert(out.len >= 1);
    assert(out.len <= 8);
    var x = bits;
    for (0..out.len) |k| {
        const at = if (little) k else out.len - 1 - k;
        out[at] = @truncate(x);
        x >>= 8;
    }
    assert(out.len < 8 or x == 0);
}

fn readUint(in: []const u8, little: bool) u64 {
    assert(in.len >= 1);
    assert(in.len <= 8);
    var x: u64 = 0;
    for (0..in.len) |k| {
        const at = if (little) in.len - 1 - k else k;
        x = (x << 8) | in[at];
    }
    assert(in.len == 8 or x < @as(u64, 1) << @intCast(in.len * 8));
    return x;
}

/// Whether a value went into the buffer or needs a Python conversion first.
const Packed = enum { done, convert };

/// The settings of one pack: the error class and the byte order.
const PackCtx = struct { err: Value, table: Table };

/// Packs an int value of an integer code into `out`.
fn packInt(vm: *Vm, ctx: PackCtx, c: u8, v: Value, out: []u8) Err!Packed {
    assert(out.len >= 1);
    const iv = intOf(vm, v) orelse return .convert;
    const little = ctx.table != .big;
    if (c == 'P') {
        const fits = !iv.wide and (!iv.neg or iv.mag <= @as(u64, 1) << 63);
        if (!fits) return raiseIn(vm, ctx.err, "int too large to convert");
        writeUint(out, if (iv.neg) 0 -% iv.mag else iv.mag, little);
        return .done;
    }
    const bits = intBits(iv, out.len, isSigned(c)) orelse
        return rangeError(vm, ctx.err, c, out.len);
    writeUint(out, bits, little);
    assert(out.len <= 8);
    return .done;
}

/// The bits of `x` as a half float, as CPython's `PyFloat_Pack2` rounds them. A NaN keeps
/// its sign and the top bits of its payload. Null means the value overflows.
fn halfBits(x: f64) ?u16 {
    const v: u64 = @bitCast(x);
    if (std.math.isNan(x)) {
        var bits: u16 = @intCast((v & 0xffc0000000000) >> 42);
        if (bits == 0) bits = 1 << 9;
        const sign: u16 = @intCast(v >> 63);
        return sign << 15 | 0x7c00 | bits;
    }
    assert(!std.math.isNan(x));
    const h: f16 = @floatCast(x);
    if (std.math.isInf(h) and !std.math.isInf(x)) return null;
    assert(!std.math.isNan(h));
    return @bitCast(h);
}

/// The bits of `x` as a single float. A NaN keeps its sign, its payload's top bits and its
/// signaling state, as CPython's `PyFloat_Pack4` arranges on x86_64.
fn singleBits(x: f64) u32 {
    const v: u64 = @bitCast(x);
    if (!std.math.isNan(x)) {
        const f: f32 = @floatCast(x);
        return @bitCast(f);
    }
    assert(std.math.isNan(x));
    const payload: u32 = @intCast((v >> 29) & 0x3fffff);
    const quiet = v & (1 << 51) != 0 or payload == 0;
    const sign: u32 = @intCast(v >> 63);
    assert(payload < 1 << 22);
    return sign << 31 | 0x7f800000 | payload | (if (quiet) @as(u32, 1 << 22) else 0);
}

/// Raises the overflow of a float code. CPython reports it for an int value as a struct error.
fn floatOverflow(vm: *Vm, ctx: PackCtx, from_int: bool, msg: []const u8) Err {
    assert(msg.len > 0);
    assert(msg.len < 80);
    if (from_int) return raiseIn(vm, ctx.err, "int too large to convert");
    return vm.raiseMsg(.OverflowError, msg);
}

/// Packs a float value as a half, single or double float. `from_int` tells that the Python
/// value was an int. Only `f`, and `F` in big-endian order, check a single float's overflow,
/// as CPython's tables do.
fn packFloat(vm: *Vm, ctx: PackCtx, c: u8, x: f64, from_int: bool, out: []u8) Err!void {
    const little = ctx.table != .big;
    assert(std.mem.indexOfScalar(u8, "efdFD", c) != null);
    assert(out.len == 2 or out.len == 4 or out.len == 8);
    switch (out.len) {
        2 => {
            const h = halfBits(x) orelse
                return floatOverflow(vm, ctx, from_int, "float too large to pack with e format");
            writeUint(out, h, little);
        },
        4 => {
            const bits = singleBits(x);
            const inf = bits & 0x7fffffff == 0x7f800000;
            const checked = c == 'f' or ctx.table == .big;
            if (checked and inf and !std.math.isInf(x)) {
                return floatOverflow(vm, ctx, from_int, "float too large to pack with f format");
            }
            writeUint(out, bits, little);
        },
        else => writeUint(out, @as(u64, @bitCast(x)), little),
    }
}

/// The real and imaginary parts of a complex, float or int value, or null.
fn complexOf(vm: *Vm, v: Value) ?[2]f64 {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .complex) {
        const re = vm.heap.field(v.asRef(), 0).*;
        const im = vm.heap.field(v.asRef(), 1).*;
        assert(re.isFloat());
        assert(im.isFloat());
        return .{ re.asFloat(), im.asFloat() };
    }
    const x = floatOf(vm, v) orelse return null;
    return .{ x, 0.0 };
}

/// Packs one value of code `c` into `out`, which holds exactly the value's bytes.
fn packOne(vm: *Vm, ctx: PackCtx, c: u8, v: Value, out: []u8) Err!Packed {
    switch (c) {
        'c' => {
            const k = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
            const ok = k != .bytearray and seq.isBytes(vm, v) and seq.bytesOf(vm, v).len == 1;
            if (!ok) return raiseIn(vm, ctx.err, "char format requires a bytes object of length 1");
            out[0] = seq.bytesOf(vm, v)[0];
        },
        '?' => out[0] = @intFromBool(ops.fastTruth(vm, v) orelse return .convert),
        'e', 'f', 'd' => {
            const x = floatOf(vm, v) orelse return .convert;
            if (std.math.isInf(x) and !v.isFloat()) {
                return raiseIn(vm, ctx.err, "required argument is not a float");
            }
            try packFloat(vm, ctx, c, x, intOf(vm, v) != null, out);
        },
        'F', 'D' => {
            const z = complexOf(vm, v) orelse return .convert;
            const huge = if (intOf(vm, v)) |iv| iv.wide else false;
            if (huge and std.math.isInf(z[0])) {
                return raiseIn(vm, ctx.err, "required argument is not a complex");
            }
            const half = out.len / 2;
            const from_int = intOf(vm, v) != null;
            try packFloat(vm, ctx, c, z[0], from_int, out[0..half]);
            try packFloat(vm, ctx, c, z[1], from_int, out[half..]);
        },
        else => return packInt(vm, ctx, c, v, out),
    }
    assert(out.len >= 1);
    return .done;
}

/// Packs the bytes of an `s` or `p` value into `out`, which the caller zeroed.
fn packText(vm: *Vm, err: Value, c: u8, v: Value, out: []u8) Err!void {
    assert(c == 's' or c == 'p');
    if (!seq.isBytes(vm, v)) {
        return raiseInFmt(vm, err, "argument for '{c}' must be a bytes object", .{c});
    }
    const data = seq.bytesOf(vm, v);
    if (c == 's') {
        const n = @min(data.len, out.len);
        @memcpy(out[0..n], data[0..n]);
        return;
    }
    assert(c == 'p');
    if (out.len == 0) return;
    const n = @min(data.len, out.len - 1);
    @memcpy(out[1..][0..n], data[0..n]);
    if (n > 0) out[0] = @intCast(@min(n, 255));
}

/// Packs `values` into `out` by the compiled format `desc`. Returns `.convert` at the first
/// value that needs a Python conversion. The caller checked the number of values.
fn packAll(vm: *Vm, err: Value, desc: []const u8, values: []const Value, out: []u8) Err!Packed {
    const ctx: PackCtx = .{ .err = err, .table = @fromBackingInt(desc[0]) };
    @memset(out, 0);
    var vi: u64 = 0;
    var i: u64 = 0;
    while (i < codeCount(desc)) : (i += 1) {
        const code = readCode(desc, i);
        try vm.charge(code.repeat / 16 + 1);
        var k: u64 = 0;
        while (k < code.repeat) : (k += 1) {
            const end = code.offset + (k + 1) * code.size;
            if (vi >= values.len or end > out.len) {
                return vm.raiseMsg(.ValueError, "bad struct codes");
            }
            const slot = out[@intCast(code.offset + k * code.size)..][0..@intCast(code.size)];
            const v = values[@intCast(vi)];
            vi += 1;
            if (code.c == 's' or code.c == 'p') {
                try packText(vm, err, code.c, v, slot);
            } else if (try packOne(vm, ctx, code.c, v, slot) == .convert) return .convert;
        }
    }
    if (vi != values.len) return vm.raiseMsg(.ValueError, "bad struct codes");
    assert(vi <= values.len);
    return .done;
}

/// `struct_pack(error, codes, size, values, target, offset)`: with target None, the packed
/// bytes. With a bytearray target, writes at `offset` and returns True. Returns False when a
/// value needs a Python conversion first.
fn pack(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "struct_pack", 6, 6);
    const desc = try descArg(vm, a.at(1));
    const size = num.toI64(vm, a.at(2)) orelse return vm.raiseMsg(.OverflowError, "size");
    const vt = a.at(3);
    if (!vt.isRef() or vm.heap.kind(vt.asRef()) != .tuple) {
        return vm.typeError("values must be a tuple", .{});
    }
    if (size < 0) return vm.raiseMsg(.ValueError, "negative size");
    if (a.at(4) == .none) {
        if (size > std.math.maxInt(u32)) return vm.raiseMsg(.MemoryError, "");
        const out_v = try seq.newBytesLen(vm, @intCast(size));
        const values = object.tupleItems(vm, vt.asRef());
        const r = try packAll(vm, a.at(0), desc, values, seq.bytesOf(vm, out_v));
        return if (r == .done) out_v else .false;
    }
    const target = a.at(4);
    if (!target.isRef() or vm.heap.kind(target.asRef()) != .bytearray) {
        return vm.typeError("pack target must be a bytearray", .{});
    }
    const buf = seq.bytesOf(vm, target);
    const offset = num.toI64(vm, a.at(5)) orelse -1;
    if (offset < 0 or size > buf.len or offset > buf.len - @as(usize, @intCast(size))) {
        return vm.raiseMsg(.ValueError, "pack offset out of range");
    }
    const values = object.tupleItems(vm, vt.asRef());
    assert(offset >= 0);
    assert(offset + size <= buf.len);
    const slot = buf[@intCast(offset)..][0..@intCast(size)];
    return .boolean(try packAll(vm, a.at(0), desc, values, slot) == .done);
}

/// Reads a half, single or double float. A NaN keeps its payload and signaling state, as
/// CPython's `PyFloat_Unpack2` and `PyFloat_Unpack4` return it.
fn readFloat(in: []const u8, little: bool) f64 {
    assert(in.len == 2 or in.len == 4 or in.len == 8);
    const bits = readUint(in, little);
    if (in.len == 8) return @bitCast(bits);
    const exp_mask: u64 = if (in.len == 2) 0x7c00 else 0x7f800000;
    const mant_bits: u6 = if (in.len == 2) 10 else 23;
    const mant = bits & ((@as(u64, 1) << mant_bits) - 1);
    if (bits & exp_mask == exp_mask and mant != 0) {
        const sign = bits >> @intCast(in.len * 8 - 1);
        return @bitCast(sign << 63 | 0x7ff0000000000000 | mant << (52 - mant_bits));
    }
    assert(in.len == 2 or in.len == 4);
    if (in.len == 2) return @floatCast(@as(f16, @bitCast(@as(u16, @intCast(bits)))));
    return @floatCast(@as(f32, @bitCast(@as(u32, @intCast(bits)))));
}

/// Unpacks one value of code `c` from `in`, which holds exactly the value's bytes.
fn unpackOne(vm: *Vm, table: Table, c: u8, in: []const u8) Err!Value {
    const little = table != .big;
    switch (c) {
        's' => return seq.newBytes(vm, in),
        'p' => {
            if (in.len == 0) return seq.newBytes(vm, "");
            const n = @min(in[0], in.len - 1);
            return seq.newBytes(vm, in[1..][0..n]);
        },
        'c' => return seq.newBytes(vm, in),
        '?' => return .boolean(in[0] != 0),
        'e', 'f', 'd' => return Value.float(readFloat(in, little)),
        'F', 'D' => {
            const half = in.len / 2;
            const re = readFloat(in[0..half], little);
            return ops.newComplex(vm, re, readFloat(in[half..], little));
        },
        else => {},
    }
    const bits = readUint(in, little);
    assert(in.len >= 1);
    assert(in.len <= 8);
    if (!isSigned(c)) return num.fromU64(vm, bits);
    const shift: u6 = @intCast(64 - in.len * 8);
    const signed: i64 = @as(i64, @bitCast(bits << shift)) >> shift;
    return num.fromI64(vm, signed);
}

/// `struct_unpack(codes, count, buffer, offset)`: the tuple of `count` values the format
/// reads from `buffer` at `offset`. The caller checked the bounds.
fn unpack(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "struct_unpack", 4, 4);
    const desc = try descArg(vm, a.at(0));
    const count = num.toI64(vm, a.at(1)) orelse -1;
    const buf = try nat_bin.bytesArg(vm, a.at(2));
    const offset = num.toI64(vm, a.at(3)) orelse -1;
    if (count < 0 or offset < 0 or offset > buf.len) return vm.raiseMsg(.ValueError, "bad unpack");
    if (count > std.math.maxInt(u32)) return vm.raiseMsg(.MemoryError, "");
    const table: Table = @fromBackingInt(desc[0]);
    const items = vm.gpa.alloc(Value, @intCast(count)) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(items);
    var vi: u64 = 0;
    var i: u64 = 0;
    while (i < codeCount(desc)) : (i += 1) {
        const code = readCode(desc, i);
        try vm.charge(code.repeat / 16 + 1);
        var k: u64 = 0;
        while (k < code.repeat) : (k += 1) {
            const at = @as(u64, @intCast(offset)) + code.offset + k * code.size;
            if (at + code.size > buf.len or vi >= items.len) {
                return vm.raiseMsg(.ValueError, "unpack out of range");
            }
            const slot = buf[@intCast(at)..][0..@intCast(code.size)];
            items[@intCast(vi)] = try unpackOne(vm, table, code.c, slot);
            vi += 1;
        }
    }
    assert(vi <= items.len);
    return object.newTuple(vm, items[0..@intCast(vi)]);
}
