//! ArrayBuffer, the eleven typed array kinds behind %TypedArray%, and DataView. A buffer's
//! bytes are one raw cell in the heap, so a snapshot carries them with the rest of the run.
//! Callback methods (`map`, `filter`, `from`, and the rest) are JavaScript in `builtins.js`, as
//! Array's are. The immutable ArrayBuffer proposal governs copies and writes:
//! `sliceToImmutable` and `slice` accept an immutable source, and assigning an element of an
//! immutable view throws in strict code. A NaN stored in a float array has the bits of zembed's
//! one canonical NaN, since values are NaN-boxed. ECMA-262
//! leaves those bits to the implementation.
//!
//! An ArrayBuffer keeps its bytes cell in `a` (0 once detached), its byte length in `b`, its
//! maximum byte length in `c`, and `buffer_*` flags in `d`. A resizable buffer's cell holds its
//! maximum, so resizing never moves a view's bytes. A typed array keeps its buffer in `value`,
//! its byte offset in `a`, its fixed length in `b`, its kind in `c`, and `view_tracking` in `d`
//! when its length follows a resizable buffer. A DataView keeps its buffer in `value`, its byte
//! offset in `a`, its byte length in `b`, and `view_tracking` in `d`.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const bigint = @import("bigint.zig");
const number = @import("number.zig");
const iter = @import("iter.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const buffer_resizable: u32 = 1;
pub const buffer_detached: u32 = 2;
pub const buffer_immutable: u32 = 4;
const buffer_shared: u32 = 8;
pub const view_tracking: u32 = 1;

/// The buffer limit is 2 GiB. The heap may impose a smaller bound.
const max_bytes: u64 = std.math.maxInt(i32);

/// The typed array kinds in the order of `[Symbol.toStringTag]` names.
pub const Kind = enum(u8) {
    int8,
    uint8,
    uint8c,
    int16,
    uint16,
    int32,
    uint32,
    float16,
    float32,
    float64,
    bigint64,
    biguint64,

    pub fn size(k: Kind) u32 {
        return switch (k) {
            .int8, .uint8, .uint8c => 1,
            .int16, .uint16, .float16 => 2,
            .int32, .uint32, .float32 => 4,
            .float64, .bigint64, .biguint64 => 8,
        };
    }

    pub fn isBig(k: Kind) bool {
        return k == .bigint64 or k == .biguint64;
    }
};

pub const kind_count = @typeInfo(Kind).@"enum".field_names.len;

/// Each kind's constructor name, which is also its `Symbol.toStringTag`.
pub const names = [kind_count][]const u8{
    "Int8Array",    "Uint8Array",   "Uint8ClampedArray", "Int16Array",
    "Uint16Array",  "Int32Array",   "Uint32Array",       "Float16Array",
    "Float32Array", "Float64Array", "BigInt64Array",     "BigUint64Array",
};

/// The realm field that holds each kind's prototype.
pub const proto_fields = [kind_count][]const u8{
    "ta_int8",   "ta_uint8",   "ta_uint8c",  "ta_int16",   "ta_uint16",   "ta_int32",
    "ta_uint32", "ta_float16", "ta_float32", "ta_float64", "ta_bigint64", "ta_biguint64",
};

pub fn kindProto(vm: *Vm, k: Kind) u32 {
    switch (k) {
        inline else => |c| return @field(vm.realm, proto_fields[@backingInt(c)]),
    }
}

pub fn isTyped(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .typed;
}

pub fn kindOf(vm: *Vm, ta: Value) Kind {
    assert(isTyped(vm, ta));
    const c = vm.obj(ta).c;
    assert(c < kind_count);
    return @fromBackingInt(@as(u8, @intCast(c)));
}

/// The bytes a buffer holds now, empty once detached.
pub fn bufferBytes(vm: *Vm, buf: Value) []u8 {
    const o = vm.obj(buf);
    assert(o.class == .array_buffer);
    if (o.a == 0) return &.{};
    const all = vm.heap.rawMut(u8, o.a);
    assert(o.b <= all.len);
    return all[0..o.b];
}

/// A view's place in its buffer now: its elements' bytes and their count. Null when the
/// buffer is detached or has shrunk below the view, which ECMA-262 calls out of bounds.
pub const Span = struct { bytes: []u8, len: u32 };

pub fn span(vm: *Vm, ta: Value) ?Span {
    const o = vm.obj(ta);
    assert(o.class == .typed);
    const buf = vm.obj(o.value);
    if (buf.d & buffer_detached != 0) return null;
    const size = kindOf(vm, ta).size();
    const blen: u64 = buf.b;
    if (o.a > blen) return null;
    const len: u64 = if (o.d & view_tracking != 0) (blen - o.a) / size else o.b;
    if (o.a + len * size > blen) return null;
    const n: u32 = @intCast(len);
    const bytes = bufferBytes(vm, o.value)[o.a..][0 .. n * size];
    return .{ .bytes = bytes, .len = n };
}

/// The length a typed array reports: 0 when out of bounds.
pub fn length(vm: *Vm, ta: Value) u32 {
    return if (span(vm, ta)) |s| s.len else 0;
}

/// ValidateTypedArray: `v` is a typed array in bounds, or a TypeError.
pub fn validate(vm: *Vm, v: Value) Error!Span {
    if (!isTyped(vm, v)) return vm.throwType("not a TypedArray", .{});
    return span(vm, v) orelse vm.throwType("ArrayBuffer is detached or resized", .{});
}

pub fn isImmutable(vm: *Vm, view: Value) bool {
    return vm.obj(vm.obj(view).value).d & buffer_immutable != 0;
}

/// Element `i` of `bytes` as `k` stores it: a number, or a BigInt for the 64-bit kinds.
pub fn load(vm: *Vm, k: Kind, bytes: []const u8, i: u32) Error!Value {
    const at = i * k.size();
    assert(at + k.size() <= bytes.len);
    const p = bytes[at..];
    return switch (k) {
        .int8 => num(@as(i8, @bitCast(p[0]))),
        .uint8, .uint8c => num(p[0]),
        .int16 => num(std.mem.readInt(i16, p[0..2], .little)),
        .uint16 => num(std.mem.readInt(u16, p[0..2], .little)),
        .int32 => num(std.mem.readInt(i32, p[0..4], .little)),
        .uint32 => num(std.mem.readInt(u32, p[0..4], .little)),
        .float16 => Value.number(@floatCast(@as(f16, @bitCast(std.mem.readInt(u16, p[0..2], .little))))),
        .float32 => Value.number(@floatCast(@as(f32, @bitCast(std.mem.readInt(u32, p[0..4], .little))))),
        .float64 => Value.number(@bitCast(std.mem.readInt(u64, p[0..8], .little))),
        .bigint64 => bigint.fromInt(vm, std.mem.readInt(i64, p[0..8], .little)),
        .biguint64 => fromU64(vm, std.mem.readInt(u64, p[0..8], .little)),
    };
}

fn num(x: anytype) Value {
    return Value.number(@floatFromInt(x));
}

pub fn fromU64(vm: *Vm, x: u64) Error!Value {
    const m = [2]u32{ @truncate(x), @truncate(x >> 32) };
    return bigint.fromMag(vm, m[0..bigint.trimmed(&m)], false);
}

/// The low 64 bits of BigInt `v` in two's complement, as BigInt64 and BigUint64 store it.
pub fn low64(vm: *Vm, v: Value) u64 {
    const m = bigint.limbs(vm, v);
    var x: u64 = 0;
    if (m.len > 0) x = m[0];
    if (m.len > 1) x |= @as(u64, m[1]) << 32;
    return if (bigint.isNeg(vm, v)) 0 -% x else x;
}

/// Stores `v`, already a number for the number kinds or a BigInt for the 64-bit kinds, as
/// element `i` of `bytes`.
pub fn store(vm: *Vm, k: Kind, bytes: []u8, i: u32, v: Value) void {
    const at = i * k.size();
    assert(at + k.size() <= bytes.len);
    assert(v.isBigInt() == k.isBig());
    const p = bytes[at..];
    if (k.isBig()) return std.mem.writeInt(u64, p[0..8], low64(vm, v), .little);
    const x = v.asNumber();
    switch (k) {
        .int8, .uint8 => p[0] = @truncate(@as(u32, @bitCast(number.toInt32(x)))),
        .uint8c => p[0] = clamp(x),
        .int16, .uint16 => std.mem.writeInt(u16, p[0..2], @truncate(@as(u32, @bitCast(number.toInt32(x)))), .little),
        .int32, .uint32 => std.mem.writeInt(u32, p[0..4], number.toUint32(x), .little),
        // Store the canonical half-precision NaN as 0x7C01.
        .float16 => std.mem.writeInt(u16, p[0..2], if (std.math.isNan(x)) 0x7C01 else @bitCast(@as(f16, @floatCast(x))), .little),
        .float32 => std.mem.writeInt(u32, p[0..4], @bitCast(@as(f32, @floatCast(x))), .little),
        .float64 => std.mem.writeInt(u64, p[0..8], @bitCast(x), .little),
        .bigint64, .biguint64 => unreachable,
    }
}

/// ToUint8Clamp: NaN is 0, and a tie rounds to the even neighbor.
fn clamp(x: f64) u8 {
    if (!(x > 0)) return 0;
    if (x >= 255) return 255;
    const f = @floor(x);
    const d = x - f;
    const i: u8 = @intFromFloat(f);
    assert(i < 255);
    if (d > 0.5) return i + 1;
    if (d < 0.5) return i;
    return if (i % 2 == 0) i else i + 1;
}

/// The value an element of `k` takes from primitive `v`: ToNumber, or ToBigInt for the
/// 64-bit kinds. The caller converts an object first, since that may run JavaScript.
pub fn coerce(vm: *Vm, k: Kind, v: Value) Error!Value {
    if (k.isBig()) return bigint.toBigInt(vm, v);
    return Value.number(try vm_mod.toNumber(vm, v));
}

/// CanonicalNumericIndexString for a key of a typed array: the number a key names when its
/// text is the number's own text, or "-0". Null for any other key.
pub fn numericKey(vm: *Vm, k: u32) ?f64 {
    if (vm.heap.isSym(k)) return null;
    const n = vm.heap.strLen(k);
    if (n == 0 or n > 32) return null;
    const c = vm.heap.unit(k, 0);
    const may = (c >= '0' and c <= '9') or c == '-' or c == 'I' or c == 'N';
    if (!may) return null;
    var text: [32]u8 = undefined;
    for (0..n) |i| {
        const u = vm.heap.unit(k, @intCast(i));
        if (u > 0x7f) return null;
        text[i] = @intCast(u);
    }
    if (std.mem.eql(u8, text[0..n], "-0")) return -0.0;
    const x = number.fromString(.{ .narrow = text[0..n] });
    var buf: [40]u8 = undefined;
    if (!std.mem.eql(u8, number.toString(x, &buf), text[0..n])) return null;
    return x;
}

/// The element index a numeric key names in `ta` now, or null when it names none.
pub fn validIndex(vm: *Vm, ta: Value, x: f64) ?u32 {
    if (x != @trunc(x) or std.math.isNan(x)) return null;
    if (x == 0 and std.math.signbit(x)) return null;
    if (x < 0) return null;
    const len = length(vm, ta);
    if (x >= @as(f64, @floatFromInt(len))) return null;
    return @intFromFloat(x);
}

/// `ta[k]` for a numeric key: the element, or undefined for an index the array lacks.
pub fn getNumeric(vm: *Vm, ta: Value, x: f64) Error!Value {
    const i = validIndex(vm, ta, x) orelse return .undefined;
    const s = span(vm, ta).?;
    return load(vm, kindOf(vm, ta), s.bytes, i);
}

/// `ta[k] = v` for a numeric key and a primitive `v`. An index the array lacks takes nothing,
/// after `v` converts, as TypedArraySetElement orders it. An immutable view refuses.
pub fn setNumeric(vm: *Vm, ta: Value, x: f64, v: Value) Error!void {
    const kind = kindOf(vm, ta);
    const e = try coerce(vm, kind, v);
    const i = validIndex(vm, ta, x) orelse return;
    if (isImmutable(vm, ta)) {
        var buf: [40]u8 = undefined;
        return vm.throwType("'{s}' is read-only", .{number.toString(x, &buf)});
    }
    store(vm, kind, span(vm, ta).?.bytes, i, e);
}

/// ToIndex (ECMA-262 7.1.22) for a primitive: an integer in `[0, 2^53 - 1]`.
pub fn toIndex(vm: *Vm, v: Value) Error!u64 {
    if (v == .undefined) return 0;
    const x = try vm_mod.toNumber(vm, v);
    const t = if (std.math.isNan(x)) 0 else @trunc(x);
    if (t < 0 or t > 9007199254740991) return vm.throwError(vm.realm.range_error, "invalid array index");
    return @intFromFloat(t);
}

/// ToIntegerOrInfinity clamped into `[-2^53, 2^53]`, which keeps relative indices exact.
fn toInteger(vm: *Vm, v: Value) Error!i64 {
    const x = try vm_mod.toNumber(vm, v);
    if (std.math.isNan(x)) return 0;
    const t = std.math.clamp(@trunc(x), -9007199254740992.0, 9007199254740992.0);
    return @intFromFloat(t);
}

/// A relative index argument resolved against `len` and clamped to `[0, len]`.
fn relative(vm: *Vm, v: Value, len: u32, default: u32) Error!u32 {
    if (v == .undefined) return default;
    const x = try toInteger(vm, v);
    const n: i64 = len;
    const r = if (x < 0) @max(0, n + x) else @min(x, n);
    assert(r >= 0);
    assert(r <= n);
    return @intCast(r);
}

/// Whether reading `obj[name]` would run JavaScript: a getter or a proxy, or a value whose
/// conversion to a primitive runs JavaScript.
fn fieldNeedsJs(vm: *Vm, obj: Value, name: []const u8) Error!bool {
    if (!obj.isObject()) return false;
    return switch (try vm_mod.lookup(vm, obj, try vm.key(name))) {
        .value => |v| vm_mod.needsJs(vm, v),
        .accessor => |a| vm.obj(a).value != .undefined and vm.obj(vm.obj(a).value).class != .native,
        .proxy => true,
    };
}

/// Whether any argument converts to a primitive through JavaScript.
fn argsNeedJs(vm: *Vm, args: []const Value, first: u32) Error!bool {
    var i: u32 = first;
    while (i < args.len) : (i += 1) if (try vm_mod.needsJs(vm, args[i])) return true;
    return false;
}

fn storeSize(cap: u64) u32 {
    assert(cap <= max_bytes);
    return std.mem.alignForward(u32, @as(u32, @intCast(cap)) + 16, 16);
}

/// A new ArrayBuffer of `len` zero bytes, resizable up to `max` when given.
pub fn newBuffer(vm: *Vm, len: u64, max: ?u64) Error!Value {
    const cap = max orelse len;
    assert(len <= cap);
    if (cap > max_bytes) return vm.throwError(vm.realm.range_error, "invalid array buffer length");
    // Retry a constructor before it commits a large store. At the next loop edge both
    // stores may need to move. A direct host call to a native method has no retry.
    const large = vm.constructing and cap >= Vm.collection_window;
    const used = vm.heap.top - vm.pinned;
    // Reuse space that prior stores already occupied before sliding another live buffer.
    const size = storeSize(cap);
    const gap = vm.buffer_gap;
    const reuse = large and gap != 0 and vm.heap.header(gap).size >= size;
    if (!reuse and large and !vm.gc_retry and used >= Vm.collection_window and
        used + cap > @max(vm.collect_after, vm.buffer_peak))
    {
        // A growable heap makes room for the store after the collection.
        vm.heap.need = size;
        return error.NeedGc;
    }
    const cell = if (reuse) blk: {
        const left = vm.heap.header(gap).size - size;
        vm.buffer_gap = if (left == 0) 0 else gap + size;
        if (left != 0) vm.heap.gap(gap + size, left);
        vm.heap.headerMut(gap).size = size;
        heap_mod.Heap.zero(vm.heap.bytes[gap + 16 .. gap + size]);
        break :blk gap;
    } else try vm.heap.rawCell(.bytes, @intCast(cap));
    const b = try vm.newObject(vm.realm.array_buffer, .array_buffer);
    if (large) {
        if (!reuse) vm.buffer_peak = @max(vm.buffer_peak, @as(u32, @intCast(used + cap)));
        vm.collect_after = @max(vm.collect_after, vm.heap.top - vm.pinned +| Vm.collection_window);
    }
    const o = vm.objMut(b);
    o.a = cell;
    o.b = @intCast(len);
    o.c = @intCast(cap);
    o.d = if (max != null) buffer_resizable else 0;
    return b;
}

pub fn shared(vm: *Vm, value: Value) bool {
    return value.isObject() and vm.obj(value).class == .array_buffer and vm.obj(value).d & buffer_shared != 0;
}

fn isShared(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(shared(vm, arg(args, 0)));
}

fn isBuffer(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const value = arg(args, 0);
    return Value.boolean(value.isObject() and vm.obj(value).class == .array_buffer);
}

// Only the realm's constructor can brand a fresh buffer, before a view can observe it.
fn shareBuffer(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const b = try thisBuffer(vm, arg(args, 0));
    vm.objMut(b).d |= buffer_shared;
    return b;
}

fn sharedInfo(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const b = arg(args, 0);
    if (!shared(vm, b)) return vm.throwType("SharedArrayBuffer object expected", .{});
    const o = vm.obj(b);
    if (arg(args, 1) == .true) return Value.boolean(o.d & buffer_resizable != 0);
    if (arg(args, 1) == .false) return num(o.c);
    return num(o.b);
}

fn growBuffer(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const b = arg(args, 0);
    assert(shared(vm, b));
    const len = try toIndex(vm, arg(args, 1));
    const o = vm.objMut(b);
    assert(o.d & buffer_resizable != 0);
    if (len < o.b or len > o.c) return vm.throwError(vm.realm.range_error, "invalid array buffer length");
    // The backing store starts zeroed and a shared buffer cannot shrink.
    o.b = @intCast(len);
    return .undefined;
}

fn thisBuffer(vm: *Vm, this: Value) Error!Value {
    if (!this.isObject() or vm.obj(this).class != .array_buffer or shared(vm, this)) {
        return vm.throwType("ArrayBuffer object expected", .{});
    }
    return this;
}

fn detached(vm: *Vm) Error {
    return vm.throwType("ArrayBuffer is detached", .{});
}

fn immutable(vm: *Vm) Error {
    return vm.throwType("ArrayBuffer is immutable", .{});
}

fn outOfBounds(vm: *Vm) Error {
    return vm.throwType("ArrayBuffer is detached or resized", .{});
}

/// `new ArrayBuffer(length, options)`, with `options.maxByteLength` for a resizable one.
fn bufferCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    const options = arg(args, 1);
    const slow = try vm_mod.needsJs(vm, arg(args, 0)) or try fieldNeedsJs(vm, options, "maxByteLength");
    if (slow) return vm.slowPath("ArrayBuffer");
    const len = try toIndex(vm, arg(args, 0));
    var max: ?u64 = null;
    if (options.isObject()) {
        const m = try vm_mod.getProp(vm, options, try vm.key("maxByteLength"));
        if (m != .undefined) {
            const x = try toInteger(vm, m);
            if (x < 0 or len > x or x > 9007199254740991) {
                return vm.throwError(vm.realm.range_error, "invalid array buffer max length");
            }
            max = @intCast(x);
        }
    }
    return newBuffer(vm, len, max);
}

fn isView(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (!v.isObject()) return .false;
    const class = vm.obj(v).class;
    return Value.boolean(class == .typed or class == .data_view);
}

/// The `this` that a `get [Symbol.species]` returns, as each constructor's species getter.
fn species(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    assert(vm.in_native);
    return this;
}

fn byteLengthGetter(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return num(vm.obj(try thisBuffer(vm, this)).b);
}

fn maxByteLength(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const o = vm.obj(try thisBuffer(vm, this));
    if (o.d & buffer_detached != 0) return num(0);
    return num(if (o.d & buffer_resizable != 0) o.c else o.b);
}

fn bufferFlag(comptime flag: u32) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            return Value.boolean(vm.obj(try thisBuffer(vm, this)).d & flag != 0);
        }
    }.f;
}

/// `resize(newLength)`: moves the length within the cell, which holds the maximum, and zeroes
/// bytes that come back into view.
fn resize(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const b = try thisBuffer(vm, this);
    if (vm.obj(b).d & buffer_immutable != 0) return immutable(vm);
    if (try vm_mod.needsJs(vm, arg(args, 0))) return vm.slowPath("bufferResize");
    const len = try toInteger(vm, arg(args, 0));
    const o = vm.objMut(b);
    if (o.d & buffer_detached != 0) return detached(vm);
    if (o.d & buffer_resizable == 0) return vm.throwType("array buffer is not resizable", .{});
    if (len < 0 or len > o.c) return vm.throwError(vm.realm.range_error, "invalid array buffer length");
    const n: u32 = @intCast(len);
    const all = vm.heap.rawMut(u8, o.a);
    if (n > o.b) @memset(all[o.b..n], 0);
    o.b = n;
    return .undefined;
}

/// `transfer`, `transferToFixedLength`, and `transferToImmutable`: a new buffer that takes the
/// bytes, and this one detached. A resizable buffer's `transfer` keeps its maximum.
fn transferOf(comptime mode: enum { keep, fixed, immutable }) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const b = try thisBuffer(vm, this);
            if (try vm_mod.needsJs(vm, arg(args, 0))) return vm.slowPath(switch (mode) {
                .keep => "bufferTransfer",
                .fixed => "bufferTransferFixed",
                .immutable => "bufferTransferImmutable",
            });
            const new_len: u64 = if (arg(args, 0) == .undefined) vm.obj(b).b else try toIndex(vm, arg(args, 0));
            const o = vm.obj(b);
            if (o.d & buffer_immutable != 0) return immutable(vm);
            if (o.d & buffer_detached != 0) return detached(vm);
            var max: ?u64 = null;
            if (mode == .keep and o.d & buffer_resizable != 0) {
                if (new_len > o.c) return vm.throwType("invalid array buffer length", .{});
                max = o.c;
            }
            const out = try newBuffer(vm, new_len, max);
            const src = bufferBytes(vm, b);
            const n: usize = @min(src.len, new_len);
            @memcpy(vm.heap.rawMut(u8, vm.obj(out).a)[0..n], src[0..n]);
            if (mode == .immutable) vm.objMut(out).d |= buffer_immutable;
            detach(vm, b);
            return out;
        }
    }.f;
}

/// DetachArrayBuffer: the buffer drops its bytes, and every view of it reads as out of bounds.
pub fn detach(vm: *Vm, b: Value) void {
    const o = vm.objMut(b);
    assert(o.class == .array_buffer);
    o.a = 0;
    o.b = 0;
    o.d |= buffer_detached;
    assert(bufferBytes(vm, b).len == 0);
}

/// `slice(start, end)` and `sliceToImmutable(start, end)`: a copy of the bytes in between. A
/// species constructor other than ArrayBuffer itself makes the copy in `builtins.js`.
fn sliceOf(comptime to_immutable: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const b = try thisBuffer(vm, this);
            if (vm.obj(b).d & buffer_detached != 0) return detached(vm);
            if (try argsNeedJs(vm, args, 0)) return vm.slowPath(if (to_immutable) "bufferSliceImmutable" else "bufferSlice");
            if (!to_immutable) {
                const id = builtins.nativeId("ArrayBuffer");
                if (try nativeSpecies(vm, b, id) != id) return vm.slowPath("bufferSlice");
            }
            const len = vm.obj(b).b;
            const start = try relative(vm, arg(args, 0), len, 0);
            const end = try relative(vm, arg(args, 1), len, len);
            const n = if (end > start) end - start else 0;
            const out = try newBuffer(vm, n, null);
            if (vm.obj(b).d & buffer_detached != 0) return detached(vm);
            @memcpy(vm.heap.rawMut(u8, vm.obj(out).a)[0..n], bufferBytes(vm, b)[start..][0..n]);
            if (to_immutable) vm.objMut(out).d |= buffer_immutable;
            return out;
        }
    }.f;
}

/// SpeciesConstructor(`o`, default) when it is a native constructor: `o.constructor`, or
/// `default_id` when that is undefined, whose `Symbol.species` is still the native getter. Null
/// when JavaScript decides it or it names another function, which `builtins.js` then calls.
fn nativeSpecies(vm: *Vm, o: Value, default_id: u32) Error!?u32 {
    const c = switch (try vm_mod.lookup(vm, o, try vm.key("constructor"))) {
        .value => |c| c,
        .accessor, .proxy => return null,
    };
    if (c == .undefined) return default_id;
    if (!c.isObject() or vm.obj(c).class != .native) return null;
    if (vm.obj(c).pad2 != vm.realm.active) return null;
    const found = try vm_mod.lookup(vm, c, vm.realm.sym_species);
    if (found != .accessor) return null;
    const g = vm.obj(found.accessor).value;
    if (!g.isObject() or vm.obj(g).class != .native) return null;
    if (vm.obj(g).a != builtins.nativeId("%Species.get @@species")) return null;
    assert(vm.obj(c).a < builtins.table.len);
    return vm.obj(c).a;
}

/// The table index of each kind's constructor.
pub const ctor_ids: [kind_count]u32 = blk: {
    var ids: [kind_count]u32 = undefined;
    for (names, 0..) |n, i| ids[i] = builtins.nativeId(n);
    break :blk ids;
};

/// The kind whose constructor is native `id`, if any.
fn kindOfCtor(id: u32) ?Kind {
    for (ctor_ids, 0..) |c, i| if (c == id) return @fromBackingInt(@as(u8, @intCast(i)));
    return null;
}

/// A view of `kind` over `buffer` from byte `offset`: `len` elements, or every element to the
/// buffer's end when `len` is null, which follows a resizable buffer as it grows.
pub fn viewOn(vm: *Vm, kind: Kind, buffer: Value, offset: u64, len: ?u64) Error!Value {
    const size = kind.size();
    const b = vm.obj(buffer);
    if (b.d & buffer_detached != 0) return detached(vm);
    if (offset % size != 0 or offset > b.b) return vm.throwError(vm.realm.range_error, "invalid offset");
    var tracking = false;
    var n: u64 = 0;
    if (len) |l| {
        if (offset + l * size > b.b) return vm.throwError(vm.realm.range_error, "invalid length");
        n = l;
    } else {
        tracking = b.d & buffer_resizable != 0;
        if (!tracking and b.b % size != 0) return vm.throwError(vm.realm.range_error, "invalid length");
        n = (b.b - offset) / size;
    }
    const ta = try vm.newObject(kindProto(vm, kind), .typed);
    const o = vm.objMut(ta);
    o.value = buffer;
    o.a = @intCast(offset);
    o.b = @intCast(n);
    o.c = @backingInt(kind);
    o.d = if (tracking) view_tracking else 0;
    return ta;
}

/// A new typed array of `len` zero elements on a buffer of its own.
pub fn newTyped(vm: *Vm, kind: Kind, len: u64) Error!Value {
    if (len > max_bytes / kind.size()) return vm.throwError(vm.realm.range_error, "invalid array buffer length");
    const buffer = try newBuffer(vm, len * kind.size(), null);
    return viewOn(vm, kind, buffer, 0, len);
}

/// Each kind's constructor: a length, a buffer with an offset and a length, another typed
/// array, or an iterable or array-like object, whose reading may run JavaScript and so takes
/// the slow path, which hands back an array of primitives. Each kind's native forwards here,
/// so one body serves all twelve.
fn ctorOf(comptime kind: Kind) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            return construct(vm, kind, args);
        }
    }.f;
}

/// The slow path of each kind's constructor in `builtins.js`.
const ctor_slow: [kind_count][]const u8 = blk: {
    var out: [kind_count][]const u8 = undefined;
    for (names, 0..) |n, i| out[i] = "typed" ++ n;
    break :blk out;
};

fn construct(vm: *Vm, kind: Kind, args: []const Value) Error!Value {
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    const src = arg(args, 0);
    if (!src.isObject()) {
        const len = try toIndex(vm, src);
        return newTyped(vm, kind, len) catch |err| {
            // A numeric length needs only the buffer and view objects after the store.
            // Iterable constructors can need arbitrary scratch on retry, so compact fully.
            const bytes = len * kind.size();
            if (err == error.NeedGc and !vm.gc_retry and vm.heap.inject == 0 and
                bytes >= Vm.collection_window and bytes <= max_bytes and
                vm.heap.limit -| vm.heap.top >= 2 * @sizeOf(heap_mod.Object))
            {
                vm.buffer_request = storeSize(bytes);
            }
            return err;
        };
    }
    const slow = ctor_slow[@backingInt(kind)];
    switch (vm.obj(src).class) {
        .array_buffer => {
            if (try argsNeedJs(vm, args, 1)) return vm.slowPath(slow);
            const offset = try toIndex(vm, arg(args, 1));
            if (offset % kind.size() != 0) return vm.throwError(vm.realm.range_error, "invalid offset");
            const len: ?u64 = if (arg(args, 2) == .undefined) null else try toIndex(vm, arg(args, 2));
            return viewOn(vm, kind, src, offset, len);
        },
        .typed => return copyOf(vm, kind, src),
        else => {},
    }
    if (!iter.iterable(vm, src)) return vm.slowPath(slow);
    if (vm.obj(src).class == .array) {
        const next = try vm_mod.lookup(vm, Value.object(vm.realm.iterator), try vm.key("next"));
        if (next != .value or !next.value.isObject() or vm.obj(next.value).class != .native or
            vm.obj(next.value).a != builtins.nativeId("ArrayIterator.prototype.next"))
            return vm.slowPath(slow);
    }
    const list = if (vm_mod.denseArray(vm, src)) src else blk: {
        const l = try vm.newArray(0);
        try iter.appendAll(vm, l, src);
        break :blk l;
    };
    for (vm.elements(list)) |e| if (try vm_mod.needsJs(vm, e)) return vm.slowPath(slow);
    return fromList(vm, kind, list);
}

/// A typed array of `kind` holding the values of array `list`, each converted.
fn fromList(vm: *Vm, kind: Kind, list: Value) Error!Value {
    const n = vm.obj(list).b;
    const out = try newTyped(vm, kind, n);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const e = try coerce(vm, kind, vm.elements(list)[i]);
        store(vm, kind, span(vm, out).?.bytes, i, e);
    }
    assert(length(vm, out) == n);
    return out;
}

/// A typed array of `kind` with the elements of typed array `src`, as InitializeTypedArrayFrom
/// TypedArray copies them.
fn copyOf(vm: *Vm, kind: Kind, src: Value) Error!Value {
    const s = span(vm, src) orelse return outOfBounds(vm);
    const from = kindOf(vm, src);
    if (from.isBig() != kind.isBig()) {
        return vm.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
    }
    const out = try newTyped(vm, kind, s.len);
    copyElements(vm, span(vm, out).?.bytes, kind, span(vm, src).?.bytes, from, s.len);
    return out;
}

/// Copies `n` elements between two kinds of one content type: bytes for the same width,
/// numbers otherwise. The regions may overlap only when the kinds are equal.
fn copyElements(vm: *Vm, dst: []u8, to: Kind, src: []const u8, from: Kind, n: u32) void {
    assert(to.isBig() == from.isBig());
    if (to.size() == from.size() and (to == from or to.isBig())) {
        const bytes = n * to.size();
        @memmove(dst[0..bytes], src[0..bytes]);
        return;
    }
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const v = load(vm, from, src, i) catch unreachable;
        store(vm, to, dst, i, v);
    }
}

fn thisTyped(vm: *Vm, this: Value) Error!Value {
    if (!isTyped(vm, this)) return vm.throwType("not a TypedArray", .{});
    return this;
}

/// %TypedArray% itself, which only its subclasses construct.
fn abstractCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.throwType("cannot be called", .{});
}

fn bufferGetter(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return vm.obj(try thisTyped(vm, this)).value;
}

fn typedByteLength(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const ta = try thisTyped(vm, this);
    const s = span(vm, ta) orelse return num(0);
    return num(s.bytes.len);
}

fn typedByteOffset(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const ta = try thisTyped(vm, this);
    if (span(vm, ta) == null) return num(0);
    return num(vm.obj(ta).a);
}

fn lengthGetter(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return num(length(vm, try thisTyped(vm, this)));
}

fn toStringTag(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!isTyped(vm, this)) return .undefined;
    return Value.string(try vm.key(names[@backingInt(kindOf(vm, this))]));
}

fn atFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try validate(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedAt");
    const x = try toInteger(vm, arg(args, 0));
    const len: i64 = s.len;
    const i = if (x < 0) len + x else x;
    if (i < 0 or i >= len) return .undefined;
    return load(vm, kindOf(vm, this), s.bytes, @intCast(i));
}

/// A view that a method writes: in bounds, and not over an immutable buffer.
fn writable(vm: *Vm, this: Value) Error!Span {
    const ta = try thisTyped(vm, this);
    if (isImmutable(vm, ta)) return immutable(vm);
    return span(vm, ta) orelse outOfBounds(vm);
}

fn copyWithin(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try writable(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedCopyWithin");
    const len = s.len;
    const to = try relative(vm, arg(args, 0), len, 0);
    const from = try relative(vm, arg(args, 1), len, 0);
    const end = try relative(vm, arg(args, 2), len, len);
    const count = @min(if (end > from) end - from else 0, len - to);
    const size = kindOf(vm, this).size();
    const b = s.bytes;
    const n = count * size;
    if (to < from) {
        std.mem.copyForwards(u8, b[to * size ..][0..n], b[from * size ..][0..n]);
    } else std.mem.copyBackwards(u8, b[to * size ..][0..n], b[from * size ..][0..n]);
    return this;
}

fn fill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try writable(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedFill");
    const kind = kindOf(vm, this);
    const v = try coerce(vm, kind, arg(args, 0));
    const start = try relative(vm, arg(args, 1), s.len, 0);
    const end = try relative(vm, arg(args, 2), s.len, s.len);
    if (kind.size() == 1 and start < end) {
        // Convert once, including the ties-to-even rule for Uint8ClampedArray.
        store(vm, kind, s.bytes, start, v);
        @memset(s.bytes[start + 1 .. end], s.bytes[start]);
        return this;
    }
    var i = start;
    while (i < end) : (i += 1) store(vm, kind, s.bytes, i, v);
    return this;
}

/// Whether element `i` equals `x`: strictly, or as SameValueZero for `includes`, which finds
/// NaN. A BigInt compares by its low 64 bits once it fits the kind's range, with no allocation.
fn matches(vm: *Vm, kind: Kind, bytes: []const u8, i: u32, x: Value, zero: bool) bool {
    if (kind.isBig()) {
        if (!x.isBigInt() or !fits(vm, kind, x)) return false;
        const at_byte = i * 8;
        return std.mem.readInt(u64, bytes[at_byte..][0..8], .little) == low64(vm, x);
    }
    if (!x.isNumber()) return false;
    const e = (load(vm, kind, bytes, i) catch unreachable).asNumber();
    const y = x.asNumber();
    if (zero and std.math.isNan(e) and std.math.isNan(y)) return true;
    return e == y;
}

/// Whether BigInt `x` lies in the range of 64-bit kind `kind`.
fn fits(vm: *Vm, kind: Kind, x: Value) bool {
    const m = bigint.limbs(vm, x);
    const bits = bigint.bitLen(m);
    if (kind == .biguint64) return !bigint.isNeg(vm, x) and bits <= 64;
    if (bits < 64) return true;
    // Only -2^63 has 64 bits and fits a signed 64-bit integer.
    return bits == 64 and bigint.isNeg(vm, x) and m[0] == 0 and m[1] == 0x8000_0000;
}

fn searchOf(comptime mode: enum { index, last, includes }) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const s0 = try validate(vm, this);
            const len: i64 = s0.len;
            const not_found: Value = if (mode == .includes) .false else num(-1);
            if (len == 0) return not_found;
            if (try argsNeedJs(vm, args, 1)) return vm.slowPath(switch (mode) {
                .index => "typedIndexOf",
                .last => "typedLastIndexOf",
                .includes => "typedIncludes",
            });
            var k: i64 = if (mode == .last) len - 1 else 0;
            if (args.len > 1) {
                const x = try toInteger(vm, args[1]);
                k = if (mode == .last) (if (x < 0) len + x else @min(x, len - 1)) else (if (x < 0) @max(0, len + x) else x);
            }
            const s = span(vm, this) orelse return not_found;
            const kind = kindOf(vm, this);
            const target = arg(args, 0);
            const n: i64 = @min(len, s.len);
            if (mode == .last) {
                while (k >= 0) : (k -= 1) {
                    if (k < n and matches(vm, kind, s.bytes, @intCast(k), target, false)) return num(k);
                }
                return not_found;
            }
            while (k < n) : (k += 1) {
                if (matches(vm, kind, s.bytes, @intCast(k), target, mode == .includes)) {
                    return if (mode == .includes) .true else num(k);
                }
            }
            return not_found;
        }
    }.f;
}

fn join(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = try validate(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedJoin");
    const sep_v = arg(args, 0);
    const sep = if (sep_v == .undefined) try vm.key(",") else try vm_mod.toStr(vm, sep_v);
    return Value.string(try joinText(vm, this, sep));
}

/// The elements of `ta` as strings joined by `sep`, which `join` and `toString` return.
pub fn joinText(vm: *Vm, ta: Value, sep: u32) Error!u32 {
    const s = try validate(vm, ta);
    const list = try vm.newArray(s.len);
    const kind = kindOf(vm, ta);
    var i: u32 = 0;
    while (i < s.len) : (i += 1) vm.elementsMut(list)[i] = try load(vm, kind, span(vm, ta).?.bytes, i);
    return vm_mod.joinArray(vm, list, sep);
}

fn reverse(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const s = try writable(vm, this);
    const size = kindOf(vm, this).size();
    var lo: u32 = 0;
    var hi: u32 = s.len;
    while (hi > lo + 1) : (lo += 1) {
        hi -= 1;
        var tmp: [8]u8 = undefined;
        @memcpy(tmp[0..size], s.bytes[lo * size ..][0..size]);
        @memcpy(s.bytes[lo * size ..][0..size], s.bytes[hi * size ..][0..size]);
        @memcpy(s.bytes[hi * size ..][0..size], tmp[0..size]);
    }
    return this;
}

/// `set(source, offset)`: copies a typed array, or an array whose elements convert natively.
/// Any other source reads through JavaScript in `builtins.js`, which passes an array here.
fn set(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const ta = try thisTyped(vm, this);
    if (isImmutable(vm, ta)) return immutable(vm);
    if (try argsNeedJs(vm, args, 1)) return vm.slowPath("typedSet");
    const offset = if (args.len > 1) try toInteger(vm, args[1]) else 0;
    if (offset < 0) return vm.throwError(vm.realm.range_error, "invalid array length");
    const s = span(vm, ta) orelse return outOfBounds(vm);
    const src = arg(args, 0);
    const kind = kindOf(vm, ta);
    if (isTyped(vm, src)) {
        const from = span(vm, src) orelse return outOfBounds(vm);
        if (offset > @as(i64, s.len) - from.len) return vm.throwError(vm.realm.range_error, "invalid array length");
        const o: u32 = @intCast(offset);
        const src_kind = kindOf(vm, src);
        if (src_kind == kind) {
            copyElements(vm, s.bytes[o * kind.size() ..], kind, from.bytes, src_kind, from.len);
            return .undefined;
        }
        // Different kinds read every value first, since the two may share a buffer.
        const list = try vm.newArray(from.len);
        var i: u32 = 0;
        while (i < from.len) : (i += 1) vm.elementsMut(list)[i] = try load(vm, src_kind, from.bytes, i);
        return storeList(vm, ta, list, o);
    }
    if (!vm_mod.denseArray(vm, src)) return vm.slowPath("typedSet");
    for (vm.elements(src)) |e| if (try vm_mod.needsJs(vm, e)) return vm.slowPath("typedSet");
    if (offset > @as(i64, s.len) - vm.obj(src).b) return vm.throwError(vm.realm.range_error, "invalid array length");
    return storeList(vm, ta, src, @intCast(offset));
}

/// Convert and store each value of `list` from `offset` onward. If a conversion fails,
/// earlier writes remain visible.
fn storeList(vm: *Vm, ta: Value, list: Value, offset: u32) Error!Value {
    const kind = kindOf(vm, ta);
    const n = vm.obj(list).b;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const e = try coerce(vm, kind, vm.elements(list)[i]);
        const s = span(vm, ta) orelse return .undefined;
        assert(offset + i < s.len);
        store(vm, kind, s.bytes, offset + i, e);
    }
    return .undefined;
}

/// The kind TypedArraySpeciesCreate makes for `ta` when a native constructor decides it, or
/// null when `builtins.js` must call the constructor.
fn speciesKind(vm: *Vm, ta: Value) Error!?Kind {
    const id = try nativeSpecies(vm, ta, ctor_ids[@backingInt(kindOf(vm, ta))]) orelse return null;
    return kindOfCtor(id);
}

fn slice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s0 = try validate(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedSlice");
    const to_kind = try speciesKind(vm, this) orelse return vm.slowPath("typedSlice");
    const start = try relative(vm, arg(args, 0), s0.len, 0);
    const end = try relative(vm, arg(args, 1), s0.len, s0.len);
    const n = if (end > start) end - start else 0;
    const out = try newTyped(vm, to_kind, n);
    if (n == 0) return out;
    const s = span(vm, this) orelse return outOfBounds(vm);
    const kind = kindOf(vm, this);
    const count = @min(n, s.len -| start);
    const dst = span(vm, out).?.bytes;
    if (kind == to_kind) {
        copyElements(vm, dst, kind, s.bytes[start * kind.size() ..], kind, count);
        return out;
    }
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const v = try load(vm, kind, s.bytes, start + i);
        store(vm, to_kind, dst, i, try coerce(vm, to_kind, v));
    }
    return out;
}

fn subarray(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const ta = try thisTyped(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedSubarray");
    const to_kind = try speciesKind(vm, ta) orelse return vm.slowPath("typedSubarray");
    const len = length(vm, ta);
    const begin = try relative(vm, arg(args, 0), len, 0);
    const o = vm.obj(ta);
    const offset: u64 = @as(u64, o.a) + @as(u64, begin) * kindOf(vm, ta).size();
    if (o.d & view_tracking != 0 and arg(args, 1) == .undefined) {
        return viewOn(vm, to_kind, o.value, offset, null);
    }
    const end = try relative(vm, arg(args, 1), len, len);
    return viewOn(vm, to_kind, vm.obj(ta).value, offset, if (end > begin) end - begin else 0);
}

/// Sorts the elements in place in ascending numeric order, -0 before +0 and NaN last, as
/// %TypedArray%.prototype.sort does without a comparator. One pattern-defeating quicksort
/// serves every kind, comparing decoded elements and swapping their bytes.
fn sortBytes(kind: Kind, bytes: []u8) void {
    const Ctx = struct {
        kind: Kind,
        bytes: []u8,

        pub noinline fn lessThan(c: @This(), i: usize, j: usize) bool {
            const size = c.kind.size();
            const a = c.bytes[i * size ..][0..size];
            const b = c.bytes[j * size ..][0..size];
            if (c.kind == .bigint64) return std.mem.readInt(i64, a[0..8], .little) < std.mem.readInt(i64, b[0..8], .little);
            if (c.kind == .biguint64) return std.mem.readInt(u64, a[0..8], .little) < std.mem.readInt(u64, b[0..8], .little);
            const x = numberAt(c.kind, a);
            const y = numberAt(c.kind, b);
            if (std.math.isNan(x)) return false;
            if (std.math.isNan(y)) return true;
            if (x != y) return x < y;
            return std.math.signbit(x) and !std.math.signbit(y);
        }

        pub noinline fn swap(c: @This(), i: usize, j: usize) void {
            // Partition can swap a pivot with itself. A memcpy needs disjoint ranges.
            if (i == j) return;
            const size = c.kind.size();
            var tmp: [8]u8 = undefined;
            @memcpy(tmp[0..size], c.bytes[i * size ..][0..size]);
            @memcpy(c.bytes[i * size ..][0..size], c.bytes[j * size ..][0..size]);
            @memcpy(c.bytes[j * size ..][0..size], tmp[0..size]);
        }
    };
    const n = bytes.len / kind.size();
    std.sort.pdqContext(0, n, Ctx{ .kind = kind, .bytes = bytes });
}

/// The number element `bytes` holds for a number kind, read without allocating.
fn numberAt(kind: Kind, bytes: []const u8) f64 {
    assert(!kind.isBig());
    return (load(undefined, kind, bytes, 0) catch unreachable).asNumber();
}

fn sort(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const cmp = arg(args, 0);
    if (cmp != .undefined and !vm_mod.isCallable(vm, cmp)) return vm.throwType("not a function", .{});
    const s = try writable(vm, this);
    if (cmp != .undefined) return vm.slowPath("typedSort");
    sortBytes(kindOf(vm, this), s.bytes);
    return this;
}

/// A fresh typed array of this one's kind with its elements, for the copying methods.
fn copySelf(vm: *Vm, this: Value) Error!Value {
    const s = try validate(vm, this);
    const kind = kindOf(vm, this);
    const out = try newTyped(vm, kind, s.len);
    copyElements(vm, span(vm, out).?.bytes, kind, span(vm, this).?.bytes, kind, s.len);
    return out;
}

fn toReversed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const out = try copySelf(vm, this);
    return reverse(vm, out, args);
}

fn toSorted(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const cmp = arg(args, 0);
    if (cmp != .undefined and !vm_mod.isCallable(vm, cmp)) return vm.throwType("not a function", .{});
    if (cmp != .undefined) return vm.slowPath("typedToSorted");
    const out = try copySelf(vm, this);
    sortBytes(kindOf(vm, out), span(vm, out).?.bytes);
    return out;
}

fn with(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const ta = try thisTyped(vm, this);
    if (try argsNeedJs(vm, args, 0)) return vm.slowPath("typedWith");
    const len: i64 = length(vm, ta);
    const x = try toInteger(vm, arg(args, 0));
    const i = if (x < 0) len + x else x;
    const kind = kindOf(vm, ta);
    const v = try coerce(vm, kind, arg(args, 1));
    const s = span(vm, ta) orelse return outOfBounds(vm);
    if (i < 0 or i >= s.len) return vm.throwError(vm.realm.range_error, "invalid typed array index");
    const out = try newTyped(vm, kind, @intCast(len));
    const copy: u32 = @intCast(@min(len, s.len));
    copyElements(vm, span(vm, out).?.bytes, kind, span(vm, ta).?.bytes, kind, copy);
    store(vm, kind, span(vm, out).?.bytes, @intCast(i), v);
    return out;
}

fn iteratorOf(comptime mode: u32) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            _ = try validate(vm, this);
            return iter.newIter(vm, this, mode);
        }
    }.f;
}

fn thisUint8(vm: *Vm, this: Value) Error!Value {
    if (!isTyped(vm, this) or kindOf(vm, this) != .uint8) return vm.throwType("not a Uint8Array", .{});
    return this;
}

const LastChunk = enum { loose, strict, stop_before_partial };
const Base64Options = struct { url: bool = false, last: LastChunk = .loose, omit_padding: bool = false };

/// Reads `alphabet`, `lastChunkHandling`, and `omitPadding` from an options argument.
/// Returns null when reading one runs JavaScript.
fn base64Options(vm: *Vm, options: Value, last: bool, omit: bool) Error!?Base64Options {
    var out: Base64Options = .{};
    if (options == .undefined) return out;
    if (!options.isObject()) return vm.throwType("options must be an object", .{});
    const fields = [_][]const u8{ "alphabet", "lastChunkHandling", "omitPadding" };
    for (fields) |name| {
        // Options use exact strings or ToBoolean. No option calls ToPrimitive.
        if (try vm_mod.lookup(vm, options, try vm.key(name)) != .value) return null;
    }
    const alphabet = try vm_mod.getProp(vm, options, try vm.key("alphabet"));
    if (alphabet != .undefined) {
        if (!alphabet.isString()) return vm.throwType("expected string for alphabet", .{});
        if (vm.heap.strIs(alphabet.payload(), "base64url")) {
            out.url = true;
        } else if (!vm.heap.strIs(alphabet.payload(), "base64")) return vm.throwType("invalid alphabet", .{});
    }
    if (last) {
        const v = try vm_mod.getProp(vm, options, try vm.key("lastChunkHandling"));
        if (v != .undefined) {
            if (!v.isString()) return vm.throwType("expected string for lastChunkHandling", .{});
            const s = v.payload();
            out.last = if (vm.heap.strIs(s, "loose")) .loose else if (vm.heap.strIs(s, "strict")) .strict else if (vm.heap.strIs(s, "stop-before-partial")) .stop_before_partial else return vm.throwType("invalid lastChunkHandling option", .{});
        }
    }
    if (omit) out.omit_padding = vm_mod.toBool(vm, try vm_mod.getProp(vm, options, try vm.key("omitPadding")));
    return out;
}

const b64_std = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const b64_url = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

fn toBase64(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const ta = try thisUint8(vm, this);
    const opts = try base64Options(vm, arg(args, 0), false, true) orelse return vm.slowPath("toBase64");
    const s = span(vm, ta) orelse return outOfBounds(vm);
    const full: u64 = 4 * ((@as(u64, s.len) + 2) / 3);
    if (full > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "output too large");
    const rem = s.len % 3;
    const pad: u32 = if (rem == 0) 0 else 3 - rem;
    const n: u32 = @intCast(if (opts.omit_padding) full - pad else full);
    const out = try vm.heap.newString(n, false);
    const dst = vm.heap.narrowMut(out);
    const src = span(vm, ta).?.bytes;
    const alphabet = if (opts.url) b64_url else b64_std;
    var i: u32 = 0;
    var w: u32 = 0;
    while (i < src.len) : (i += 3) {
        const b1: u32 = if (i + 1 < src.len) src[i + 1] else 0;
        const b2: u32 = if (i + 2 < src.len) src[i + 2] else 0;
        const x = (@as(u32, src[i]) << 16) | (b1 << 8) | b2;
        const chunk = [4]u8{
            alphabet[x >> 18],
            alphabet[(x >> 12) & 63],
            if (i + 1 < src.len) alphabet[(x >> 6) & 63] else '=',
            if (i + 2 < src.len) alphabet[x & 63] else '=',
        };
        for (chunk) |c| if (w < n) {
            dst[w] = c;
            w += 1;
        };
    }
    assert(w == n);
    return Value.string(out);
}

fn toHex(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const ta = try thisUint8(vm, this);
    const s = span(vm, ta) orelse return outOfBounds(vm);
    if (@as(u64, s.len) * 2 > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "output too large");
    const out = try vm.heap.newString(s.len * 2, false);
    const dst = vm.heap.narrowMut(out);
    const digits = "0123456789abcdef";
    for (span(vm, ta).?.bytes, 0..) |b, i| {
        dst[i * 2] = digits[b >> 4];
        dst[i * 2 + 1] = digits[b & 15];
    }
    return Value.string(out);
}

/// What a decode read and wrote, or that its input was not valid.
const Decoded = struct { read: u32, written: u32, bad: bool = false };

fn isB64Space(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0c or c == '\r';
}

fn b64Value(c: u16, url: bool) ?u32 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    if (c == (if (url) @as(u16, '-') else '+')) return 62;
    if (c == (if (url) @as(u16, '_') else '/')) return 63;
    return null;
}

fn skipSpace(s: anytype, from: u32) u32 {
    var i = from;
    while (i < s.len and isB64Space(s[i])) i += 1;
    return i;
}

/// FromBase64 over code units into `dst`: whole groups first,
/// then padding, a partial last group by `last`, and a stop where `dst` is full.
fn fromBase64(s: anytype, dst: []u8, url: bool, last: LastChunk) Decoded {
    var read: u32 = 0;
    var written: u32 = 0;
    var acc: u32 = 0;
    var seen: u32 = 0;
    var i: u32 = 0;
    if (dst.len == 0) return .{ .read = 0, .written = 0 };
    while (true) {
        i = skipSpace(s, i);
        if (i == s.len) {
            if (seen == 0) return .{ .read = @intCast(s.len), .written = written };
            if (last == .stop_before_partial) return .{ .read = read, .written = written };
            if (last == .strict or seen == 1) return .{ .read = 0, .written = 0, .bad = true };
            break;
        }
        const c = s[i];
        i += 1;
        if (c == '=') {
            if (seen < 2) return .{ .read = 0, .written = 0, .bad = true };
            i = skipSpace(s, i);
            if (seen == 2) {
                if (i == s.len) {
                    if (last == .stop_before_partial) return .{ .read = read, .written = written };
                    return .{ .read = 0, .written = 0, .bad = true };
                }
                if (s[i] != '=') return .{ .read = 0, .written = 0, .bad = true };
                i = skipSpace(s, i + 1);
            }
            if (i != s.len) return .{ .read = 0, .written = 0, .bad = true };
            const mask: u32 = if (seen == 2) 0xF else 0x3;
            if (last == .strict and acc & mask != 0) return .{ .read = 0, .written = 0, .bad = true };
            break;
        }
        const v = b64Value(c, url) orelse return .{ .read = 0, .written = 0, .bad = true };
        const room = dst.len - written;
        if ((room == 1 and seen == 2) or (room == 2 and seen == 3)) return .{ .read = read, .written = written };
        acc = (acc << 6) | v;
        seen += 1;
        if (seen == 4) {
            dst[written] = @truncate(acc >> 16);
            dst[written + 1] = @truncate(acc >> 8);
            dst[written + 2] = @truncate(acc);
            written += 3;
            acc = 0;
            seen = 0;
            read = i;
            if (written >= dst.len) return .{ .read = read, .written = written };
        }
    }
    if (seen == 2) {
        dst[written] = @truncate(acc >> 4);
        written += 1;
    } else if (seen == 3) {
        dst[written] = @truncate(acc >> 10);
        dst[written + 1] = @truncate(acc >> 2);
        written += 2;
    }
    return .{ .read = @intCast(s.len), .written = written };
}

fn hexNibble(c: u16) ?u8 {
    if (c >= '0' and c <= '9') return @intCast(c - '0');
    if (c >= 'a' and c <= 'f') return @intCast(c - 'a' + 10);
    if (c >= 'A' and c <= 'F') return @intCast(c - 'A' + 10);
    return null;
}

fn fromHex(s: anytype, dst: []u8) Decoded {
    if (s.len % 2 != 0) return .{ .read = 0, .written = 0, .bad = true };
    var i: u32 = 0;
    var w: u32 = 0;
    while (i < s.len and w < dst.len) : (i += 2) {
        const hi = hexNibble(s[i]) orelse return .{ .read = 0, .written = 0, .bad = true };
        const lo = hexNibble(s[i + 1]) orelse return .{ .read = 0, .written = 0, .bad = true };
        dst[w] = (hi << 4) | lo;
        w += 1;
    }
    return .{ .read = i, .written = w };
}

/// Decodes string `str` into `dst` as base64 or hex.
fn decode(vm: *Vm, str: u32, dst: []u8, hex: bool, opts: Base64Options) Decoded {
    if (vm.heap.strWide(str)) {
        const units = vm.heap.wideUnits(str);
        return if (hex) fromHex(units, dst) else fromBase64(units, dst, opts.url, opts.last);
    }
    const bytes = vm.heap.narrow(str);
    return if (hex) fromHex(bytes, dst) else fromBase64(bytes, dst, opts.url, opts.last);
}

/// `Uint8Array.fromBase64` and `Uint8Array.fromHex`: a new array of the decoded bytes.
fn fromOf(comptime hex: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            if (vm.constructing) return vm.throwType("not a constructor", .{});
            const s = arg(args, 0);
            if (!s.isString()) return vm.throwType("expected string", .{});
            const opts = if (hex) Base64Options{} else try base64Options(vm, arg(args, 1), true, false) orelse return vm.slowPath("fromBase64");
            const n = vm.heap.strLen(s.payload());
            const cap: u32 = if (hex) n / 2 + 1 else (n / 4) * 3 + 3;
            const scratch = try vm.heap.rawCell(.bytes, cap);
            const r = decode(vm, s.payload(), vm.heap.rawMut(u8, scratch)[0..cap], hex, opts);
            if (r.bad) return vm.throwError(vm.realm.syntax_error, if (hex) "invalid hex string" else "invalid base64 string");
            const out = try newTyped(vm, .uint8, r.written);
            @memcpy(span(vm, out).?.bytes, vm.heap.raw(u8, scratch)[0..r.written]);
            return out;
        }
    }.f;
}

/// `setFromBase64` and `setFromHex`: decodes into this array and reports `{ read, written }`.
fn setFromOf(comptime hex: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const ta = try thisUint8(vm, this);
            if (isImmutable(vm, ta)) return immutable(vm);
            const s = arg(args, 0);
            if (!s.isString()) return vm.throwType("expected string", .{});
            const opts = if (hex) Base64Options{} else try base64Options(vm, arg(args, 1), true, false) orelse return vm.slowPath("setFromBase64");
            _ = span(vm, ta) orelse return outOfBounds(vm);
            const result = try vm.newObject(vm.realm.object, .plain);
            const read_k = try vm.key("read");
            const written_k = try vm.key("written");
            try vm_mod.setOwn(vm, result, read_k, num(0), 0);
            try vm_mod.setOwn(vm, result, written_k, num(0), 0);
            const r = decode(vm, s.payload(), span(vm, ta).?.bytes, hex, opts);
            if (r.bad) return vm.throwError(vm.realm.syntax_error, if (hex) "invalid hex string" else "invalid base64 string");
            try vm_mod.setOwn(vm, result, read_k, num(r.read), 0);
            try vm_mod.setOwn(vm, result, written_k, num(r.written), 0);
            return result;
        }
    }.f;
}

/// `new DataView(buffer, byteOffset, byteLength)`.
fn viewCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    const buffer = arg(args, 0);
    if (!buffer.isObject() or vm.obj(buffer).class != .array_buffer) {
        return vm.throwType("ArrayBuffer object expected", .{});
    }
    if (try argsNeedJs(vm, args, 1)) return vm.slowPath("DataView");
    const offset = if (args.len > 1) try toIndex(vm, args[1]) else 0;
    const b = vm.obj(buffer);
    if (b.d & buffer_detached != 0) return detached(vm);
    if (offset > b.b) return vm.throwError(vm.realm.range_error, "invalid byteOffset");
    var len: u64 = b.b - offset;
    var tracking = false;
    if (args.len > 2 and args[2] != .undefined) {
        const l = try toIndex(vm, args[2]);
        if (l > len) return vm.throwError(vm.realm.range_error, "invalid byteLength");
        len = l;
    } else tracking = b.d & buffer_resizable != 0;
    const dv = try vm.newObject(vm.realm.data_view, .data_view);
    const o = vm.objMut(dv);
    o.value = buffer;
    o.a = @intCast(offset);
    o.b = @intCast(len);
    o.d = if (tracking) view_tracking else 0;
    return dv;
}

fn thisView(vm: *Vm, this: Value) Error!Value {
    if (!this.isObject() or vm.obj(this).class != .data_view) return vm.throwType("not a DataView", .{});
    return this;
}

/// A DataView's byte length now, or null when its buffer is detached or too short for it.
fn viewLength(vm: *Vm, dv: Value) ?u32 {
    const o = vm.obj(dv);
    const b = vm.obj(o.value);
    if (b.d & buffer_detached != 0 or o.a > b.b) return null;
    if (o.d & view_tracking != 0) return b.b - o.a;
    if (@as(u64, o.a) + o.b > b.b) return null;
    return o.b;
}

fn viewBuffer(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return vm.obj(try thisView(vm, this)).value;
}

fn viewByteLength(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const dv = try thisView(vm, this);
    return num(viewLength(vm, dv) orelse return outOfBounds(vm));
}

fn viewByteOffset(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const dv = try thisView(vm, this);
    _ = viewLength(vm, dv) orelse return outOfBounds(vm);
    return num(vm.obj(dv).a);
}

/// The bytes `getX` and `setX` reach at `pos`.
fn viewBytes(vm: *Vm, dv: Value, pos: u64, size: u32) Error![]u8 {
    const o = vm.obj(dv);
    if (vm.obj(o.value).d & buffer_detached != 0) return detached(vm);
    const len: u64 = if (o.d & view_tracking != 0) vm.obj(o.value).b -| o.a else o.b;
    if (pos + size > len) return vm.throwError(vm.realm.range_error, "out of bound");
    const total = viewLength(vm, dv) orelse return vm.throwType("out of bound", .{});
    assert(pos + size <= total);
    const start: u32 = @intCast(o.a + pos);
    return bufferBytes(vm, o.value)[start..][0..size];
}

/// `getX(byteOffset, littleEndian)` for kind `kind`, big-endian by default.
fn getterOf(comptime kind: Kind, comptime name: []const u8) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            return viewGet(vm, this, args, kind, "dvGet" ++ name);
        }
    }.f;
}

fn viewGet(vm: *Vm, this: Value, args: []const Value, kind: Kind, slow: []const u8) Error!Value {
    const dv = try thisView(vm, this);
    if (try vm_mod.needsJs(vm, arg(args, 0))) return vm.slowPath(slow);
    const pos = try toIndex(vm, arg(args, 0));
    const little = vm_mod.toBool(vm, arg(args, 1));
    const size = kind.size();
    const bytes = try viewBytes(vm, dv, pos, size);
    var tmp: [8]u8 = undefined;
    @memcpy(tmp[0..size], bytes);
    if (!little) std.mem.reverse(u8, tmp[0..size]);
    return load(vm, kind, tmp[0..size], 0);
}

/// `setX(byteOffset, value, littleEndian)` for kind `kind`.
fn setterOf(comptime kind: Kind, comptime name: []const u8) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            return viewSet(vm, this, args, kind, "dvSet" ++ name);
        }
    }.f;
}

fn viewSet(vm: *Vm, this: Value, args: []const Value, kind: Kind, slow: []const u8) Error!Value {
    const dv = try thisView(vm, this);
    if (isImmutable(vm, dv)) return immutable(vm);
    if (try vm_mod.needsJs(vm, arg(args, 0))) return vm.slowPath(slow);
    const pos = try toIndex(vm, arg(args, 0));
    if (try vm_mod.needsJs(vm, arg(args, 1))) return vm.slowPath(slow);
    const v = try coerce(vm, kind, arg(args, 1));
    const little = vm_mod.toBool(vm, arg(args, 2));
    const size = kind.size();
    const bytes = try viewBytes(vm, dv, pos, size);
    var tmp: [8]u8 = undefined;
    store(vm, kind, tmp[0..size], 0, v);
    if (!little) std.mem.reverse(u8, tmp[0..size]);
    @memcpy(bytes, tmp[0..size]);
    return .undefined;
}

/// The DataView accessor names, which drop "Array" from the kind name and the clamped kind.
const view_kinds = [_]struct { Kind, []const u8 }{
    .{ .int8, "Int8" },         .{ .uint8, "Uint8" },         .{ .int16, "Int16" },
    .{ .uint16, "Uint16" },     .{ .int32, "Int32" },         .{ .uint32, "Uint32" },
    .{ .float16, "Float16" },   .{ .float32, "Float32" },     .{ .float64, "Float64" },
    .{ .bigint64, "BigInt64" }, .{ .biguint64, "BigUint64" },
};

fn viewMethods() [view_kinds.len * 2]builtins.Native {
    var out: [view_kinds.len * 2]builtins.Native = undefined;
    for (view_kinds, 0..) |vk, i| {
        out[i * 2] = .{ .path = "DataView.prototype.get" ++ vk[1], .len = 1, .f = getterOf(vk[0], vk[1]) };
        out[i * 2 + 1] = .{ .path = "DataView.prototype.set" ++ vk[1], .len = 2, .f = setterOf(vk[0], vk[1]) };
    }
    return out;
}

fn kindCtors() [kind_count]builtins.Native {
    var out: [kind_count]builtins.Native = undefined;
    for (names, 0..) |n, i| out[i] = .{ .path = n, .len = 3, .f = ctorOf(@fromBackingInt(@as(u8, @intCast(i)))) };
    return out;
}

/// `__intrinsics.typedLength(o)`: ValidateTypedArray for `builtins.js`, the length or a throw.
fn typedLength(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (arg(args, 1) == .true) return num((try writable(vm, arg(args, 0))).len);
    return num((try validate(vm, arg(args, 0))).len);
}

/// Subarray needs the original offset even when the public getter returns zero.
fn subarrayArgs(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const ta = try thisTyped(vm, arg(args, 0));
    const o = vm.obj(ta);
    const tracking = o.d & view_tracking != 0 and arg(args, 2) == .undefined;
    const list = try vm.newArray(if (tracking) 2 else 3);
    const a = vm.elementsMut(list);
    a[0] = o.value;
    a[1] = num(o.a);
    if (!tracking) a[2] = arg(args, 1);
    return list;
}

/// `__intrinsics.typedKind(o)`: the kind name of typed array `o`, or undefined.
fn typedKind(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return toStringTag(vm, arg(args, 0), &.{});
}

pub const table = [_]builtins.Native{
    .{ .path = "ArrayBuffer", .len = 1, .f = bufferCtor },
    .{ .path = "ArrayBuffer.isView", .len = 1, .f = isView },
    .{ .path = "%Species.get @@species", .len = 0, .f = species },
    .{ .path = "ArrayBuffer.prototype.get byteLength", .len = 0, .f = byteLengthGetter },
    .{ .path = "ArrayBuffer.prototype.get maxByteLength", .len = 0, .f = maxByteLength },
    .{ .path = "ArrayBuffer.prototype.get resizable", .len = 0, .f = bufferFlag(buffer_resizable) },
    .{ .path = "ArrayBuffer.prototype.get detached", .len = 0, .f = bufferFlag(buffer_detached) },
    .{ .path = "ArrayBuffer.prototype.get immutable", .len = 0, .f = bufferFlag(buffer_immutable) },
    .{ .path = "ArrayBuffer.prototype.resize", .len = 1, .f = resize },
    .{ .path = "ArrayBuffer.prototype.slice", .len = 2, .f = sliceOf(false) },
    .{ .path = "ArrayBuffer.prototype.sliceToImmutable", .len = 2, .f = sliceOf(true) },
    .{ .path = "ArrayBuffer.prototype.transfer", .len = 0, .f = transferOf(.keep) },
    .{ .path = "ArrayBuffer.prototype.transferToImmutable", .len = 0, .f = transferOf(.immutable) },
    .{ .path = "ArrayBuffer.prototype.transferToFixedLength", .len = 0, .f = transferOf(.fixed) },
    .{ .path = "%TypedArray", .len = 0, .f = abstractCtor },
    .{ .path = "TypedArray.prototype.get buffer", .len = 0, .f = bufferGetter },
    .{ .path = "TypedArray.prototype.get byteLength", .len = 0, .f = typedByteLength },
    .{ .path = "TypedArray.prototype.get byteOffset", .len = 0, .f = typedByteOffset },
    .{ .path = "TypedArray.prototype.get length", .len = 0, .f = lengthGetter },
    .{ .path = "TypedArray.prototype.get @@toStringTag", .len = 0, .f = toStringTag },
    .{ .path = "TypedArray.prototype.at", .len = 1, .f = atFn },
    .{ .path = "TypedArray.prototype.copyWithin", .len = 2, .f = copyWithin },
    .{ .path = "TypedArray.prototype.entries", .len = 0, .f = iteratorOf(2) },
    .{ .path = "TypedArray.prototype.fill", .len = 1, .f = fill },
    .{ .path = "TypedArray.prototype.includes", .len = 1, .f = searchOf(.includes) },
    .{ .path = "TypedArray.prototype.indexOf", .len = 1, .f = searchOf(.index) },
    .{ .path = "TypedArray.prototype.join", .len = 1, .f = join },
    .{ .path = "TypedArray.prototype.keys", .len = 0, .f = iteratorOf(0) },
    .{ .path = "TypedArray.prototype.lastIndexOf", .len = 1, .f = searchOf(.last) },
    .{ .path = "TypedArray.prototype.reverse", .len = 0, .f = reverse },
    .{ .path = "TypedArray.prototype.set", .len = 1, .f = set },
    .{ .path = "TypedArray.prototype.slice", .len = 2, .f = slice },
    .{ .path = "TypedArray.prototype.sort", .len = 1, .f = sort },
    .{ .path = "TypedArray.prototype.subarray", .len = 2, .f = subarray },
    .{ .path = "TypedArray.prototype.toReversed", .len = 0, .f = toReversed },
    .{ .path = "TypedArray.prototype.toSorted", .len = 1, .f = toSorted },
    .{ .path = "TypedArray.prototype.values", .len = 0, .f = iteratorOf(1) },
    .{ .path = "TypedArray.prototype.with", .len = 2, .f = with },
} ++ kindCtors() ++ [_]builtins.Native{
    .{ .path = "Uint8Array.fromBase64", .len = 1, .f = fromOf(false) },
    .{ .path = "Uint8Array.fromHex", .len = 1, .f = fromOf(true) },
    .{ .path = "Uint8Array.prototype.toBase64", .len = 0, .f = toBase64 },
    .{ .path = "Uint8Array.prototype.toHex", .len = 0, .f = toHex },
    .{ .path = "Uint8Array.prototype.setFromBase64", .len = 1, .f = setFromOf(false) },
    .{ .path = "Uint8Array.prototype.setFromHex", .len = 1, .f = setFromOf(true) },
    .{ .path = "DataView", .len = 1, .f = viewCtor },
    .{ .path = "DataView.prototype.get buffer", .len = 0, .f = viewBuffer },
    .{ .path = "DataView.prototype.get byteLength", .len = 0, .f = viewByteLength },
    .{ .path = "DataView.prototype.get byteOffset", .len = 0, .f = viewByteOffset },
} ++ viewMethods() ++ [_]builtins.Native{
    .{ .path = "__intrinsics.shareBuffer", .len = 1, .f = shareBuffer },
    .{ .path = "__intrinsics.isShared", .len = 1, .f = isShared },
    .{ .path = "__intrinsics.isBuffer", .len = 1, .f = isBuffer },
    .{ .path = "__intrinsics.sharedInfo", .len = 2, .f = sharedInfo },
    .{ .path = "__intrinsics.growBuffer", .len = 2, .f = growBuffer },
    .{ .path = "__intrinsics.typedLength", .len = 1, .f = typedLength },
    .{ .path = "__intrinsics.subarrayArgs", .len = 3, .f = subarrayArgs },
    .{ .path = "__intrinsics.typedKind", .len = 1, .f = typedKind },
};

/// Links the constructors and prototypes after `builtins.setup` installed the table: each
/// kind's constructor inherits from %TypedArray% and its prototype from %TypedArray%.prototype,
/// with `BYTES_PER_ELEMENT` on both.
pub fn setup(vm: *Vm) Error!void {
    const r = vm.realm;
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    const base = try builtins.newNative(vm, builtins.nativeId("%TypedArray"));
    try link(vm, base, r.typed_array);
    const getter = try builtins.newNative(vm, builtins.nativeId("%Species.get @@species"));
    try vm_mod.defineAccessor(vm, base, r.sym_species, getter, null, vm_mod.prop_hidden);
    for (names, 0..) |name, i| {
        const ctor = try builtins.globalObject(vm, name);
        const proto = Value.object(kindProto(vm, @fromBackingInt(@as(u8, @intCast(i)))));
        vm.objMut(ctor).proto = base.payload();
        vm.objMut(proto).proto = r.typed_array;
        try link(vm, ctor, proto.payload());
        const size = num(@as(Kind, @fromBackingInt(@as(u8, @intCast(i)))).size());
        try vm_mod.setOwn(vm, ctor, try vm.key("BYTES_PER_ELEMENT"), size, fixed);
        try vm_mod.setOwn(vm, proto, try vm.key("BYTES_PER_ELEMENT"), size, fixed);
    }
    const tag = try builtins.newNative(vm, builtins.nativeId("TypedArray.prototype.get @@toStringTag"));
    try vm_mod.defineAccessor(vm, Value.object(r.typed_array), r.sym_to_string_tag, tag, null, vm_mod.prop_hidden);
    const values = try vm_mod.getProp(vm, Value.object(r.typed_array), try vm.key("values"));
    try vm_mod.setOwn(vm, Value.object(r.typed_array), r.sym_iterator, values, vm_mod.prop_hidden);
    const to_string = try vm_mod.getProp(vm, Value.object(r.array), try vm.key("toString"));
    try vm_mod.setOwn(vm, Value.object(r.typed_array), try vm.key("toString"), to_string, vm_mod.prop_hidden);
    inline for (.{ "ArrayBuffer", "DataView" }) |name| {
        const ctor = try builtins.globalObject(vm, name);
        try link(vm, ctor, builtins.root(vm, name).?);
    }
    const buffer_ctor = try builtins.globalObject(vm, "ArrayBuffer");
    try vm_mod.defineAccessor(vm, buffer_ctor, r.sym_species, getter, null, vm_mod.prop_hidden);
    const tags = .{ .{ r.array_buffer, "ArrayBuffer" }, .{ r.data_view, "DataView" } };
    inline for (tags) |t| {
        const flags = vm_mod.prop_hidden | vm_mod.prop_readonly;
        try vm_mod.setOwn(vm, Value.object(t[0]), r.sym_to_string_tag, Value.string(try vm.key(t[1])), flags);
    }
}

/// Sets `ctor.prototype` and `proto.constructor`.
fn link(vm: *Vm, ctor: Value, proto: u32) Error!void {
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    try vm_mod.setOwn(vm, ctor, try vm.key("prototype"), Value.object(proto), fixed);
    try vm_mod.setOwn(vm, Value.object(proto), try vm.key("constructor"), ctor, vm_mod.prop_hidden);
    assert(vm.obj(ctor).count > 0);
}
