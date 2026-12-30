//! Sequences and sets on the native path: subscripts and slices of lists, tuples, strings,
//! bytes and ranges, concatenation and repetition, membership, and the set algebra in the
//! order CPython's `setobject.c` builds its tables.
const std = @import("std");
const assert = std.debug.assert;
const search = @import("search.zig");
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;

fn kindOf(vm: *const Vm, v: Value) ?heap_mod.Kind {
    if (!v.isRef()) return null;
    return vm.heap.kind(v.asRef());
}

// Bytes and bytearrays. A bytearray holds its length and a raw buffer with spare room.

/// Whether `v` is bytes or a bytearray, or an instance of a subclass.
pub fn isBytes(vm: *const Vm, v: Value) bool {
    const inner = if (kindOf(vm, v) == .boxed) vm.heap.field(v.asRef(), 0).* else v;
    const kind = kindOf(vm, inner) orelse return false;
    assert(kind != .boxed);
    return kind == .bytes or kind == .bytearray;
}

pub fn bytesOf(vm: *const Vm, v0: Value) []u8 {
    var v = v0;
    if (kindOf(vm, v) == .boxed) v = vm.heap.field(v.asRef(), 0).*;
    if (!v.isRef()) return &.{};
    const off = v.asRef();
    return switch (vm.heap.kind(off)) {
        .bytes => vm.heap.data(off),
        .bytearray => blk: {
            const n: usize = @intCast(vm.heap.field(off, 0).asSmall());
            const buf = vm.heap.field(off, 1).*;
            if (buf == .none) break :blk &.{};
            break :blk vm.heap.data(buf.asRef())[0..n];
        },
        else => &.{},
    };
}

pub fn newBytes(vm: *Vm, data: []const u8) Err!Value {
    const off = try vm.heap.newRaw(.bytes, vm.class(.bytes), @intCast(data.len));
    @memcpy(vm.heap.data(off), data);
    return .ref(off);
}

/// A bytes cell of `n` zero bytes for the caller to fill.
pub fn newBytesLen(vm: *Vm, n: usize) Err!Value {
    if (n > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    return .ref(try vm.heap.newRaw(.bytes, vm.class(.bytes), @intCast(n)));
}

pub fn newBytearray(vm: *Vm, cls: u32, data: []const u8) Err!Value {
    const buf: Value = if (data.len == 0) .none else blk: {
        const r = try vm.heap.newRaw(.raw, 0, @intCast(data.len));
        @memcpy(vm.heap.data(r), data);
        break :blk .ref(r);
    };
    // An instance of a subclass keeps its instance dict in a last cell, as a list's does.
    const extra_dict = cls != vm.class(.bytearray);
    const ba = try vm.heap.allocValues(.bytearray, cls, if (extra_dict) 4 else 3, .none);
    vm.heap.field(ba, 0).* = Value.small(data.len).?;
    vm.heap.field(ba, 1).* = buf;
    if (extra_dict) vm.heap.header(ba).flags |= heap_mod.has_dict;
    assert(vm.heap.values(ba).len >= 3);
    return .ref(ba);
}

/// Grows a bytearray's buffer to hold `need` bytes.
pub fn bytearrayReserve(vm: *Vm, ba: u32, need: usize) Err!void {
    const buf = vm.heap.field(ba, 1).*;
    const cap = if (buf == .none) 0 else vm.heap.data(buf.asRef()).len;
    if (need <= cap) return;
    const grown = need + (need >> 3) + 8;
    if (grown > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    const r = try vm.heap.newRaw(.raw, 0, @intCast(grown));
    const old = bytesOf(vm, .ref(ba));
    @memcpy(vm.heap.data(r)[0..old.len], old);
    vm.heap.field(ba, 1).* = .ref(r);
}

pub fn bytearraySetLen(vm: *Vm, ba: u32, n: usize) void {
    vm.heap.field(ba, 0).* = Value.small(n).?;
}

pub fn bytearrayExtend(vm: *Vm, ba: u32, other: Value) Err!void {
    const n = bytesOf(vm, .ref(ba)).len;
    const m = bytesOf(vm, other).len;
    if (m == 0) return;
    try bytearrayReserve(vm, ba, n + m);
    const src = bytesOf(vm, other);
    const dst = vm.heap.data(vm.heap.field(ba, 1).asRef());
    @memmove(dst[n .. n + m], src);
    bytearraySetLen(vm, ba, n + m);
}

pub fn bytesConcat(vm: *Vm, a: Value, b: Value) Err!Value {
    const n = bytesOf(vm, a).len + bytesOf(vm, b).len;
    if (kindOf(vm, a) == .bytearray) {
        const out = try newBytearray(vm, vm.class(.bytearray), "");
        try bytearrayReserve(vm, out.asRef(), n);
        try bytearrayExtend(vm, out.asRef(), a);
        try bytearrayExtend(vm, out.asRef(), b);
        return out;
    }
    const out = try newBytesLen(vm, n);
    const d = vm.heap.data(out.asRef());
    const x = bytesOf(vm, a);
    @memcpy(d[0..x.len], x);
    @memcpy(d[x.len..], bytesOf(vm, b));
    return out;
}

pub fn bytesRepeat(vm: *Vm, a: Value, count: i64) Err!Value {
    const n: usize = if (count < 0) 0 else @intCast(count);
    const unit = bytesOf(vm, a).len;
    // An exact bytes object repeated once is itself, as CPython returns it.
    if (n == 1 and kindOf(vm, a) == .bytes and object.classOf(vm, a) == vm.class(.bytes)) return a;
    const total = std.math.mul(usize, unit, n) catch return vm.raiseMsg(.MemoryError, "");
    const is_array = kindOf(vm, a) == .bytearray;
    const out = if (is_array) try newBytearray(vm, vm.class(.bytearray), "") else try newBytesLen(vm, total);
    if (is_array) try bytearrayReserve(vm, out.asRef(), total);
    // Nothing repeated `count` times is nothing, and an empty bytearray has no data cell.
    if (total == 0) return out;
    const d = vm.heap.data(if (is_array) vm.heap.field(out.asRef(), 1).asRef() else out.asRef());
    const src = bytesOf(vm, a);
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(d[i * unit .. (i + 1) * unit], src);
    if (is_array) bytearraySetLen(vm, out.asRef(), total);
    return out;
}

pub fn writeBytesRepr(b: *text.Buf, data: []const u8) Err!void {
    var has_single = false;
    var has_double = false;
    for (data) |c| {
        if (c == '\'') has_single = true;
        if (c == '"') has_double = true;
    }
    const q: u8 = if (has_single and !has_double) '"' else '\'';
    try b.byte('b');
    try b.byte(q);
    for (data) |c| {
        switch (c) {
            '\\' => try b.add("\\\\"),
            '\n' => try b.add("\\n"),
            '\r' => try b.add("\\r"),
            '\t' => try b.add("\\t"),
            else => {
                if (c == q) {
                    try b.byte('\\');
                    try b.byte(c);
                } else if (c < 0x20 or c >= 0x7f) {
                    try b.print("\\x{x:0>2}", .{c});
                } else try b.byte(c);
            },
        }
    }
    try b.byte(q);
}

// Repetition and concatenation.

pub fn repeatStr(vm: *Vm, s: Value, count: i64) Err!Value {
    const n: usize = if (count < 0) 0 else @intCast(count);
    const unit = text.slice(vm, s).len;
    if (n == 0 or unit == 0) return text.newStr(vm, "");
    if (n == 1 and text.isExactStr(vm, s)) return s;
    const total = std.math.mul(usize, unit, n) catch return vm.raiseMsg(.OverflowError, "repeated string is too long");
    if (total > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    const chars = text.len(vm, s) * n;
    const cell = try vm.heap.alloc(.str, vm.class(.str), @intCast(@sizeOf(heap_mod.Str) + total));
    const st = vm.heap.str(cell);
    st.len = @intCast(total);
    st.chars = @intCast(chars);
    st.hash = 0;
    const out = vm.heap.text(cell);
    const src = text.slice(vm, s);
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(out[i * unit .. (i + 1) * unit], src);
    return .ref(cell);
}

pub fn concat(vm: *Vm, a: Value, b: Value) Err!Value {
    const na = (try coll.fastItems(vm, a)).?.len;
    const nb = (try coll.fastItems(vm, b)).?.len;
    if (kindOf(vm, a) == .tuple) {
        if (nb == 0 and object.classOf(vm, a) == vm.class(.tuple)) return a;
        if (na == 0 and object.classOf(vm, b) == vm.class(.tuple)) return b;
        const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(na + nb), .none);
        const v = vm.heap.values(t);
        @memcpy(v[0..na], (try coll.fastItems(vm, a)).?);
        @memcpy(v[na..], (try coll.fastItems(vm, b)).?);
        return .ref(t);
    }
    const l = try coll.newList(vm, &.{});
    // An empty list has no item array to copy into.
    if (na + nb == 0) return l;
    try coll.listReserve(vm, l.asRef(), @intCast(na + nb));
    const arr = vm.heap.values(vm.heap.field(l.asRef(), coll.L.items).asRef());
    @memcpy(arr[0..na], (try coll.fastItems(vm, a)).?);
    @memcpy(arr[na .. na + nb], (try coll.fastItems(vm, b)).?);
    vm.heap.field(l.asRef(), coll.L.len).* = Value.small(na + nb).?;
    return l;
}

pub fn repeat(vm: *Vm, a: Value, count: i64) Err!Value {
    const n: usize = if (count < 0) 0 else @intCast(count);
    const unit = (try coll.fastItems(vm, a)).?.len;
    const total = std.math.mul(usize, unit, n) catch return vm.raiseMsg(.MemoryError, "");
    if (total > (std.math.maxInt(u32) - 64) / 8) return vm.raiseMsg(.MemoryError, "");
    if (kindOf(vm, a) == .tuple) {
        if (n == 1 and object.classOf(vm, a) == vm.class(.tuple)) return a;
        if (total == 0) return object.newTuple(vm, &.{});
        const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(total), .none);
        const v = vm.heap.values(t);
        const src = (try coll.fastItems(vm, a)).?;
        var i: usize = 0;
        while (i < n) : (i += 1) @memcpy(v[i * unit .. (i + 1) * unit], src);
        return .ref(t);
    }
    const l = try coll.newList(vm, &.{});
    if (total == 0) return l;
    try coll.listReserve(vm, l.asRef(), @intCast(total));
    const arr = vm.heap.values(vm.heap.field(l.asRef(), coll.L.items).asRef());
    const src = (try coll.fastItems(vm, a)).?;
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(arr[i * unit .. (i + 1) * unit], src);
    vm.heap.field(l.asRef(), coll.L.len).* = Value.small(total).?;
    return l;
}

/// Repeats bytearray `ba` `count` times in place, as `*=` does.
pub fn bytearrayRepeatInPlace(vm: *Vm, ba: u32, count: i64) Err!void {
    const n: usize = if (count < 0) 0 else @intCast(count);
    const unit = bytesOf(vm, .ref(ba)).len;
    const total = std.math.mul(usize, unit, n) catch return vm.raiseMsg(.MemoryError, "");
    if (total > std.math.maxInt(u32) - 64) return vm.raiseMsg(.MemoryError, "");
    if (total == 0) return bytearraySetLen(vm, ba, 0);
    try bytearrayReserve(vm, ba, total);
    const d = vm.heap.data(vm.heap.field(ba, 1).asRef());
    var i: usize = 1;
    while (i < n) : (i += 1) @memcpy(d[i * unit .. (i + 1) * unit], d[0..unit]);
    bytearraySetLen(vm, ba, total);
    assert(bytesOf(vm, .ref(ba)).len == total);
}

pub fn listRepeatInPlace(vm: *Vm, l: u32, count: i64) Err!void {
    const n: usize = if (count < 0) 0 else @intCast(count);
    const unit = coll.listLen(vm, l);
    if (n == 0) return coll.listSetLen(vm, l, 0);
    const total = std.math.mul(usize, unit, n) catch return vm.raiseMsg(.MemoryError, "");
    if (total > (std.math.maxInt(u32) - 64) / 8) return vm.raiseMsg(.MemoryError, "");
    // An empty list stays empty, and has no item array to copy within.
    if (total == 0) return;
    try coll.listReserve(vm, l, @intCast(total));
    const arr = vm.heap.values(vm.heap.field(l, coll.L.items).asRef());
    var i: usize = 1;
    while (i < n) : (i += 1) @memcpy(arr[i * unit .. (i + 1) * unit], arr[0..unit]);
    vm.heap.field(l, coll.L.len).* = Value.small(total).?;
}

// Indices and slices.

/// An index from an int or bool, or null for other types. A huge int raises IndexError.
pub fn indexArg(vm: *Vm, k: Value) Err!?i64 {
    if (k.isSmall()) return k.asSmall();
    if (k.isBool()) return @intFromBool(k == .true);
    if (!num.isInt(vm, k)) return null;
    return num.toI64(vm, k) orelse vm.raiseMsg(.IndexError, "cannot fit 'int' into an index-sized integer");
}

pub const Range = struct { start: i64, stop: i64, step: i64, len: usize };

fn sliceBound(vm: *Vm, v: Value) Err!?i64 {
    if (v == .none) return null;
    // Bounds clamp to half the i64 range, as CPython clamps to `PY_SSIZE_T_MAX`, so negating
    // a step or adding a length cannot overflow.
    const limit: i64 = std.math.maxInt(i64) / 2;
    if (v.isSmall()) return std.math.clamp(v.asSmall(), -limit, limit);
    if (v.isBool()) return @intFromBool(v == .true);
    if (num.isInt(vm, v)) {
        const x = num.toI64(vm, v) orelse if (num.isNegative(vm, v)) -limit else limit;
        return std.math.clamp(x, -limit, limit);
    }
    return vm.typeError("slice indices must be integers or have an __index__ method", .{});
}

/// The indices a slice selects from a sequence of `n` items, as `PySlice_AdjustIndices`.
pub fn sliceIndices(vm: *Vm, slice_off: u32, n: usize) Err!Range {
    const f = vm.heap.values(slice_off);
    const step = try sliceBound(vm, f[2]) orelse 1;
    if (step == 0) return vm.raiseMsg(.ValueError, "slice step cannot be zero");
    const start = try sliceBound(vm, f[0]);
    const stop = try sliceBound(vm, f[1]);
    return adjustIndices(start, stop, step, n);
}

/// The indices of a slice with bounds `start` and `stop`, null for None, and a step that is
/// not zero, over `n` items. Each bound lies within half the i64 range, as `sliceBound`
/// clamps it, so no sum overflows.
pub fn adjustIndices(start_bound: ?i64, stop_bound: ?i64, step: i64, n: usize) Range {
    assert(step != 0);
    assert(n <= std.math.maxInt(i64));
    const length: i64 = @intCast(n);
    var start: i64 = undefined;
    var stop: i64 = undefined;
    if (start_bound) |s| {
        start = s;
        if (start < 0) {
            start += length;
            if (start < 0) start = if (step < 0) -1 else 0;
        } else if (start >= length) start = if (step < 0) length - 1 else length;
    } else start = if (step < 0) length - 1 else 0;
    if (stop_bound) |s| {
        stop = s;
        if (stop < 0) {
            stop += length;
            if (stop < 0) stop = if (step < 0) -1 else 0;
        } else if (stop >= length) stop = if (step < 0) length - 1 else length;
    } else stop = if (step < 0) -1 else length;
    var count: i64 = 0;
    if (step < 0) {
        if (stop < start) count = @divTrunc(start - stop - 1, -step) + 1;
    } else if (start < stop) count = @divTrunc(stop - start - 1, step) + 1;
    return .{ .start = start, .stop = stop, .step = step, .len = @intCast(count) };
}

fn isSlice(vm: *const Vm, k: Value) bool {
    return kindOf(vm, k) == .slice;
}

fn normalize(vm: *Vm, i: i64, n: usize, what: []const u8) Err!usize {
    const length: i64 = @intCast(n);
    const j = if (i < 0) i + length else i;
    if (j < 0 or j >= length) return vm.raiseFmt(.IndexError, "{s} index out of range", .{what});
    return @intCast(j);
}

fn badIndex(vm: *Vm, o: Value, k: Value) Err {
    return vm.typeError("{s} indices must be integers or slices, not {s}", .{ object.typeName(vm, o), object.typeName(vm, k) });
}

/// `o[k]` for a builtin container, or null when Python must handle it.
pub fn nativeGetItem(vm: *Vm, o: Value, k: Value) Err!?Value {
    const kind = kindOf(vm, o) orelse return null;
    switch (kind) {
        .list, .tuple => {
            const what: []const u8 = if (kind == .list) "list" else "tuple";
            if (try indexArg(vm, k)) |i| {
                const items = (try coll.fastItems(vm, o)).?;
                return items[try normalize(vm, i, items.len, what)];
            }
            if (isSlice(vm, k)) return try sliceSeq(vm, o, k.asRef());
            if (!ops.isBuiltin(vm, k)) return null;
            return badIndex(vm, o, k);
        },
        .str => {
            if (try indexArg(vm, k)) |i| {
                const n = text.len(vm, o);
                const at = try normalize(vm, i, n, "string");
                const start = text.byteOffset(vm, o, @intCast(at));
                // Text past ASCII has no index, so the walk to the character counts.
                if (start != at) try vm.chargePass(start);
                const bytes = text.slice(vm, o);
                return try text.newStrFromHeap(vm, o, start, start + text.cpLen(bytes[start]));
            }
            if (isSlice(vm, k)) return try sliceStr(vm, o, k.asRef());
            if (!ops.isBuiltin(vm, k)) return null;
            return vm.typeError("string indices must be integers, not '{s}'", .{object.typeName(vm, k)});
        },
        .bytes, .bytearray => {
            if (try indexArg(vm, k)) |i| {
                const data = bytesOf(vm, o);
                const what: []const u8 = if (kind == .bytes) "index" else "bytearray index";
                const length: i64 = @intCast(data.len);
                const j = if (i < 0) i + length else i;
                if (j < 0 or j >= length) {
                    if (kind == .bytes) return vm.raiseMsg(.IndexError, "index out of range");
                    return vm.raiseFmt(.IndexError, "{s} out of range", .{what});
                }
                return Value.small(data[@intCast(j)]).?;
            }
            if (isSlice(vm, k)) return try sliceBytes(vm, o, k.asRef());
            if (!ops.isBuiltin(vm, k)) return null;
            const what: []const u8 = if (kind == .bytes) "byte" else "bytearray";
            return vm.typeError("{s} indices must be integers or slices, not {s}", .{ what, object.typeName(vm, k) });
        },
        .dict => {
            const h = try ops.hashOf(vm, k) orelse return null;
            vm.eq_deferred = false;
            if (try coll.dictGetHashed(vm, o.asRef(), k, h)) |v| return v;
            if (vm.eq_deferred) return null;
            return vm.raiseWith(.KeyError, &.{k});
        },
        .range => return rangeGetItem(vm, o, k),
        .class => return null,
        else => return null,
    }
}

fn sliceSeq(vm: *Vm, o: Value, s: u32) Err!Value {
    const n = (try coll.fastItems(vm, o)).?.len;
    const r = try sliceIndices(vm, s, n);
    var out: Value = undefined;
    if (kindOf(vm, o) == .tuple) {
        if (r.step == 1 and r.len == n and object.classOf(vm, o) == vm.class(.tuple)) return o;
        if (r.len == 0) return object.newTuple(vm, &.{});
        const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(r.len), .none);
        out = .ref(t);
        const dst = vm.heap.values(t);
        const src = (try coll.fastItems(vm, o)).?;
        for (0..r.len) |j| dst[j] = src[@intCast(r.start + @as(i64, @intCast(j)) * r.step)];
        return out;
    }
    const l = try coll.newList(vm, &.{});
    if (r.len == 0) return l;
    try coll.listReserve(vm, l.asRef(), @intCast(r.len));
    const dst = vm.heap.values(vm.heap.field(l.asRef(), coll.L.items).asRef());
    const src = (try coll.fastItems(vm, o)).?;
    for (0..r.len) |j| dst[j] = src[@intCast(r.start + @as(i64, @intCast(j)) * r.step)];
    vm.heap.field(l.asRef(), coll.L.len).* = Value.small(r.len).?;
    return l;
}

fn sliceStr(vm: *Vm, o: Value, s: u32) Err!Value {
    const n = text.len(vm, o);
    const r = try sliceIndices(vm, s, n);
    if (r.len == 0) return text.newStr(vm, "");
    const bytes = text.slice(vm, o);
    if (r.step == 1) {
        if (r.len == n and text.isExactStr(vm, o)) return o;
        const ascii = bytes.len == n;
        const a: usize = if (ascii) @intCast(r.start) else text.offsetIn(bytes, @intCast(r.start));
        const b: usize = if (ascii) @intCast(r.start + @as(i64, @intCast(r.len))) else a + text.offsetIn(bytes[a..], @intCast(r.len));
        return text.newStrFromHeap(vm, o, a, b);
    }
    var b = text.Buf.init(vm);
    defer b.deinit();
    if (bytes.len == n) {
        for (0..r.len) |j| try b.byte(bytes[@intCast(r.start + @as(i64, @intCast(j)) * r.step)]);
        return b.toStr();
    }
    // The walk steps from character to character, so it passes over the text once.
    try vm.chargePass(bytes.len);
    var at = text.offsetIn(bytes, @intCast(r.start));
    for (0..r.len) |j| {
        try b.add(bytes[at..][0..text.cpLen(bytes[at])]);
        if (j + 1 == r.len) break;
        // Another character follows, so the step is shorter than the text.
        for (0..@as(u32, @intCast(@abs(r.step)))) |_| {
            if (r.step > 0) at += text.cpLen(bytes[at]) else at = text.before(bytes, at);
        }
    }
    return b.toStr();
}

fn sliceBytes(vm: *Vm, o: Value, s: u32) Err!Value {
    const n = bytesOf(vm, o).len;
    const r = try sliceIndices(vm, s, n);
    var b = text.Buf.init(vm);
    defer b.deinit();
    for (0..r.len) |j| try b.byte(bytesOf(vm, o)[@intCast(r.start + @as(i64, @intCast(j)) * r.step)]);
    if (kindOf(vm, o) == .bytearray) return newBytearray(vm, vm.class(.bytearray), b.items());
    return newBytes(vm, b.items());
}

fn rangeGetItem(vm: *Vm, o: Value, k: Value) Err!?Value {
    const f = vm.heap.values(o.asRef());
    if (try indexArg(vm, k)) |i| {
        const start = num.toI64(vm, f[0]) orelse return null;
        const step = num.toI64(vm, f[2]) orelse return null;
        const n = num.toI64(vm, f[3]) orelse return null;
        const j = if (i < 0) i + n else i;
        if (j < 0 or j >= n) return vm.raiseMsg(.IndexError, "range object index out of range");
        return try num.fromI128(vm, @as(i128, start) + @as(i128, j) * step);
    }
    if (isSlice(vm, k)) {
        const start = num.toI64(vm, f[0]) orelse return null;
        const step = num.toI64(vm, f[2]) orelse return null;
        const n = num.toI64(vm, f[3]) orelse return null;
        const r = try sliceIndices(vm, k.asRef(), @intCast(n));
        // As CPython, the new stop comes from the slice's stop, not from its length.
        return try newRange(vm, start + r.start * step, start + r.stop * step, step * r.step);
    }
    if (!ops.isBuiltin(vm, k)) return null;
    return vm.typeError("range indices must be integers or slices, not {s}", .{object.typeName(vm, k)});
}

/// The length of a range, computed wide so every i64 bound and step fits.
fn rangeLen(start: i64, stop: i64, step: i64) i128 {
    assert(step != 0);
    const lo: i128 = start;
    const hi: i128 = stop;
    const st: i128 = step;
    if (st > 0 and lo < hi) return @divTrunc(hi - lo - 1, st) + 1;
    if (st < 0 and lo > hi) return @divTrunc(lo - hi - 1, -st) + 1;
    return 0;
}

pub fn newRange(vm: *Vm, start: i64, stop: i64, step: i64) Err!Value {
    const r = try vm.heap.allocValues(.range, vm.class(.range), 4, .none);
    const f = vm.heap.values(r);
    f[0] = try num.fromI64(vm, start);
    f[1] = try num.fromI64(vm, stop);
    f[2] = try num.fromI64(vm, step);
    const n = rangeLen(start, stop, step);
    assert(n >= 0);
    // A length past i64 stays as a big int, which `len()` then refuses as CPython does.
    f[3] = if (n <= std.math.maxInt(i64)) try num.fromI64(vm, @intCast(n)) else try num.fromU64(vm, @intCast(n));
    return .ref(r);
}

/// `o[k] = v` for a builtin container. Returns false when Python must handle it.
pub fn nativeSetItem(vm: *Vm, o: Value, k: Value, v: Value) Err!bool {
    const kind = kindOf(vm, o) orelse return false;
    switch (kind) {
        .list => {
            if (try indexArg(vm, k)) |i| {
                const items = coll.listItems(vm, o.asRef());
                const at = normalize(vm, i, items.len, "list assignment") catch return vm.raiseMsg(.IndexError, "list assignment index out of range");
                items[at] = v;
                return true;
            }
            if (isSlice(vm, k)) return listSetSlice(vm, o.asRef(), k.asRef(), v);
            if (!ops.isBuiltin(vm, k)) return false;
            return badIndex(vm, o, k);
        },
        .dict => {
            const h = try ops.hashOf(vm, k) orelse return false;
            return try coll.dictSetIfNative(vm, o.asRef(), k, v, h);
        },
        .bytearray => {
            if (try indexArg(vm, k)) |i| {
                const data = bytesOf(vm, o);
                const at = normalize(vm, i, data.len, "bytearray") catch return vm.raiseMsg(.IndexError, "bytearray index out of range");
                const b = try byteValue(vm, v);
                bytesOf(vm, o)[at] = b;
                return true;
            }
            return bytearraySetSlice(vm, o, k, v);
        },
        .tuple, .str, .bytes, .range, .frozenset => {
            return vm.typeError("'{s}' object does not support item assignment", .{object.typeName(vm, o)});
        },
        else => return false,
    }
}

/// `ba[start:stop] = data` natively when the bounds are small ints or None, the step is 1,
/// and `data` is a bytes or another bytearray, as a stream's writes assign. Returns false
/// and changes nothing for every other case, which the prelude's `_ba_setitem` handles.
pub fn bytearraySetSlice(vm: *Vm, ba_v: Value, key: Value, data: Value) Err!bool {
    if (!key.isRef() or vm.heap.kind(key.asRef()) != .slice) return false;
    if (!data.isRef() or data == ba_v) return false;
    const data_kind = vm.heap.kind(data.asRef());
    if (data_kind != .bytes and data_kind != .bytearray) return false;
    const f = vm.heap.values(key.asRef());
    for (f[0..3]) |bound| if (bound != .none and !bound.isSmall()) return false;
    if (f[2] != .none and f[2].asSmall() != 1) return false;
    const target = ba_v.asRef();
    if (vm.heap.kind(target) != .bytearray) return false;
    const n = bytesOf(vm, ba_v).len;
    const start_bound: ?i64 = if (f[0] == .none) null else f[0].asSmall();
    const stop_bound: ?i64 = if (f[1] == .none) null else f[1].asSmall();
    const r = adjustIndices(start_bound, stop_bound, 1, n);
    const start: usize = @intCast(r.start);
    const stop: usize = @intCast(@max(r.start, r.stop));
    assert(stop <= n);
    const m = bytesOf(vm, data).len;
    const len = n - (stop - start) + m;
    // The reserve is the only allocation, so a collection it needs reruns an unchanged call.
    try bytearrayReserve(vm, target, len);
    if (len > 0) {
        const d = vm.heap.data(vm.heap.field(target, 1).asRef());
        @memmove(d[start + m .. len], d[stop..n]);
        @memcpy(d[start .. start + m], bytesOf(vm, data));
    }
    bytearraySetLen(vm, target, len);
    return true;
}

pub fn byteValue(vm: *Vm, v: Value) Err!u8 {
    if (num.isInt(vm, v) and !v.isSmall() and !v.isBool() and num.toI64(vm, v) == null) return vm.raiseMsg(.ValueError, "byte must be in range(0, 256)");
    const i = try indexArg(vm, v) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, v)});
    if (i < 0 or i > 255) return vm.raiseMsg(.ValueError, "byte must be in range(0, 256)");
    return @intCast(i);
}

fn listSetSlice(vm: *Vm, l: u32, s: u32, v: Value) Err!bool {
    const src_items = try coll.iterItems(vm, v) orelse return false;
    const n = coll.listLen(vm, l);
    const r = try sliceIndices(vm, s, n);
    const m: u32 = @intCast(src_items.len);
    // Copy the source first: it may be the list itself.
    const copy = try object.newTuple(vm, src_items);
    if (r.step != 1) {
        if (m != r.len) return vm.raiseFmt(.ValueError, "attempt to assign sequence of size {d} to extended slice of size {d}", .{ m, r.len });
        const items = coll.listItems(vm, l);
        const src = object.tupleItems(vm, copy.asRef());
        for (0..r.len) |j| items[@intCast(r.start + @as(i64, @intCast(j)) * r.step)] = src[j];
        return true;
    }
    const lo: u32 = @intCast(r.start);
    const hi: u32 = @intCast(@max(r.start, r.stop));
    const new_len = n - (hi - lo) + m;
    // An empty list may have no items cell yet, and an empty assignment needs none.
    if (n == 0 and m == 0) return true;
    try coll.listReserve(vm, l, new_len);
    const arr = vm.heap.values(vm.heap.field(l, coll.L.items).asRef());
    if (m > hi - lo) {
        std.mem.copyBackwards(Value, arr[lo + m .. new_len], arr[hi..n]);
    } else if (m < hi - lo) @memmove(arr[lo + m .. new_len], arr[hi..n]);
    @memcpy(arr[lo .. lo + m], object.tupleItems(vm, copy.asRef()));
    if (new_len < n) @memset(arr[new_len..n], .none);
    vm.heap.field(l, coll.L.len).* = Value.small(new_len).?;
    return true;
}

/// `del o[k]` for a builtin container. Returns false when Python must handle it.
pub fn nativeDelItem(vm: *Vm, o: Value, k: Value) Err!bool {
    const kind = kindOf(vm, o) orelse return false;
    switch (kind) {
        .list => {
            const l = o.asRef();
            if (try indexArg(vm, k)) |i| {
                const n = coll.listLen(vm, l);
                const at: u32 = @intCast(normalize(vm, i, n, "list assignment") catch return vm.raiseMsg(.IndexError, "list assignment index out of range"));
                const arr = coll.listItems(vm, l);
                @memmove(arr[at .. n - 1], arr[at + 1 .. n]);
                coll.listSetLen(vm, l, n - 1);
                return true;
            }
            if (isSlice(vm, k)) {
                const n = coll.listLen(vm, l);
                const r = try sliceIndices(vm, k.asRef(), n);
                if (r.len == 0) return true;
                const arr = coll.listItems(vm, l);
                var w: u32 = 0;
                var idx: u32 = 0;
                var next_del: i64 = if (r.step > 0) r.start else r.start + @as(i64, @intCast(r.len - 1)) * r.step;
                const astep: i64 = @intCast(@abs(r.step));
                var deleted: usize = 0;
                while (idx < n) : (idx += 1) {
                    if (deleted < r.len and idx == next_del) {
                        deleted += 1;
                        next_del +|= astep;
                        continue;
                    }
                    arr[w] = arr[idx];
                    w += 1;
                }
                coll.listSetLen(vm, l, w);
                return true;
            }
            if (!ops.isBuiltin(vm, k)) return false;
            return badIndex(vm, o, k);
        },
        .dict => {
            const h = try ops.hashOf(vm, k) orelse return false;
            vm.eq_deferred = false;
            if (!try coll.dictDeleteHashed(vm, o.asRef(), k, h)) {
                if (vm.eq_deferred) return false;
                return vm.raiseWith(.KeyError, &.{k});
            }
            return true;
        },
        .bytearray => {
            if (try indexArg(vm, k)) |i| {
                const data = bytesOf(vm, o);
                const at = normalize(vm, i, data.len, "bytearray") catch return vm.raiseMsg(.IndexError, "bytearray index out of range");
                @memmove(data[at .. data.len - 1], data[at + 1 ..]);
                bytearraySetLen(vm, o.asRef(), data.len - 1);
                return true;
            }
            return false;
        },
        .tuple, .str, .bytes, .range => {
            return vm.typeError("'{s}' object doesn't support item deletion", .{object.typeName(vm, o)});
        },
        else => return false,
    }
}

/// The kinds of tuple items that `tupleLess` orders without Python: ints, bools and floats
/// other than NaN, which compare exactly as floats since a small int has 44 bits, and exact
/// strs, which compare by code point as their UTF-8 bytes do.
pub const ScalarKind = enum(u8) { num, str };

/// The kind of a tuple item that `tupleLess` orders natively, or null.
pub fn scalarKind(vm: *const Vm, v: Value) ?ScalarKind {
    if (v.isSmall() or v.isBool()) return .num;
    if (v.isFloat()) return if (std.math.isNan(v.asFloat())) null else .num;
    if (text.isExactStr(vm, v)) return .str;
    return null;
}

/// Whether `v` is an exact tuple, which no `__lt__` or `__eq__` override can reach.
pub fn isExactTuple(vm: *const Vm, v: Value) bool {
    if (!v.isRef()) return false;
    return vm.heap.kind(v.asRef()) == .tuple and object.classOf(vm, v) == vm.class(.tuple);
}

/// A small int, bool or float as an `f64`, as `tupleLess` compares numbers of one kind.
pub fn scalarNum(v: Value) f64 {
    assert(!v.isRef());
    if (v.isFloat()) return v.asFloat();
    if (v.isBool()) return if (v == .true) 1 else 0;
    return @floatFromInt(v.asSmall());
}

/// `x < y` for two exact tuples, as CPython's tuple comparison decides it: the first pair of
/// items that differ under `==` decides by `<`, and else the shorter tuple is less. Returns
/// null when a compared pair is not two scalars of one `ScalarKind`, so Python must decide.
/// No pair of these scalars runs Python code or raises, so the order has no side effects.
pub fn tupleLess(vm: *const Vm, x: Value, y: Value) ?bool {
    assert(isExactTuple(vm, x));
    assert(isExactTuple(vm, y));
    const xs = object.tupleItems(vm, x.asRef());
    const ys = object.tupleItems(vm, y.asRef());
    const n = @min(xs.len, ys.len);
    for (xs[0..n], ys[0..n]) |a, b| {
        const ka = scalarKind(vm, a) orelse return null;
        if (scalarKind(vm, b) != ka) return null;
        if (ka == .str) {
            const o = std.mem.order(u8, vm.heap.text(a.asRef()), vm.heap.text(b.asRef()));
            if (o != .eq) return o == .lt;
            continue;
        }
        if (a.isSmall() and b.isSmall()) {
            if (a.asSmall() != b.asSmall()) return a.asSmall() < b.asSmall();
            continue;
        }
        const fa = scalarNum(a);
        const fb = scalarNum(b);
        if (fa != fb) return fa < fb;
    }
    return xs.len < ys.len;
}

fn containsBytes(vm: *Vm, hay: []const u8, needle: []const u8) Err!bool {
    const at = search.find(hay, needle, 0);
    try vm.chargePass(at orelse hay.len);
    return at != null;
}

/// `item in container` for a builtin container, or null when Python must decide.
pub fn nativeContains(vm: *Vm, container: Value, item: Value) Err!?bool {
    const kind = kindOf(vm, container) orelse return null;
    switch (kind) {
        .list, .tuple => {
            var i: usize = 0;
            while (true) : (i += 1) {
                const items = (try coll.fastItems(vm, container)).?;
                if (i >= items.len) return false;
                try vm.chargeStep(i);
                if (items[i] == item) return true;
                const eq = try ops.eqNative(vm, items[i], item) orelse return null;
                if (eq) return true;
            }
        },
        .str => {
            if (!text.isStr(vm, item)) return vm.typeError("'in <string>' requires string as left operand, not {s}", .{object.typeName(vm, item)});
            return try containsBytes(vm, text.slice(vm, container), text.slice(vm, item));
        },
        .bytes, .bytearray => {
            const data = bytesOf(vm, container);
            if (num.isInt(vm, item) and !item.isSmall() and !item.isBool() and num.toI64(vm, item) == null) return vm.raiseMsg(.ValueError, "byte must be in range(0, 256)");
            if (try indexArg(vm, item)) |b| {
                if (b < 0 or b > 255) return vm.raiseMsg(.ValueError, "byte must be in range(0, 256)");
                return try containsBytes(vm, data, &.{@intCast(b)});
            }
            const ik = kindOf(vm, item);
            if (ik == .bytes or ik == .bytearray) return try containsBytes(vm, data, bytesOf(vm, item));
            // An instance may export a buffer, which `bytes.__contains__` reads in Python.
            if (ik == .instance) return null;
            return vm.typeError("a bytes-like object is required, not '{s}'", .{object.typeName(vm, item)});
        },
        .dict => {
            const h = try ops.hashOf(vm, item) orelse return null;
            vm.eq_deferred = false;
            if (try coll.dictGetHashed(vm, container.asRef(), item, h) != null) return true;
            return if (vm.eq_deferred) null else false;
        },
        .set, .frozenset => {
            if (coll.setPythonKeys(vm, container.asRef())) return null;
            const h = (ops.hashOf(vm, item) catch |err| {
                // A set as a key of another set tests as a frozenset, as CPython does.
                if (err == error.Raise and kindOf(vm, item) == .set) {
                    vm.roots.exc = .none;
                    const fs = try frozenCopy(vm, item.asRef());
                    const fh = (try ops.hashOf(vm, fs)).?;
                    return try coll.setFind(vm, container.asRef(), fs, fh) != null;
                }
                return err;
            }) orelse return null;
            return try coll.setFind(vm, container.asRef(), item, h) != null;
        },
        .view => {
            const which = vm.heap.field(container.asRef(), 1).asSmall();
            const d = vm.heap.field(container.asRef(), 0).*;
            if (which == 0) return nativeContains(vm, d, item);
            return null;
        },
        .range => {
            if (!(item.isSmall() or item.isBool() or kindOf(vm, item) == .bigint)) return null;
            const f = vm.heap.values(container.asRef());
            const start = num.toI64(vm, f[0]) orelse return null;
            const stop = num.toI64(vm, f[1]) orelse return null;
            const step = num.toI64(vm, f[2]) orelse return null;
            const x = num.toI64(vm, item) orelse return false;
            if (step > 0 and (x < start or x >= stop)) return false;
            if (step < 0 and (x > start or x <= stop)) return false;
            return @mod(@as(i128, x) - start, step) == 0;
        },
        else => return null,
    }
}

pub fn frozenCopy(vm: *Vm, s: u32) Err!Value {
    const out = try coll.newSetCls(vm, vm.class(.frozenset), true, false);
    try coll.setMerge(vm, out.asRef(), s);
    return out;
}

// Set algebra.

fn newLike(vm: *Vm, a: Value) Err!Value {
    const frozen = kindOf(vm, a) == .frozenset;
    return coll.newSetCls(vm, vm.class(if (frozen) .frozenset else .set), frozen, false);
}

pub fn setOp(vm: *Vm, op: code.BinOp, a: Value, b: Value) Err!?Value {
    assert(coll.setsNative(vm, a.asRef(), b.asRef()));
    switch (op) {
        .@"or" => {
            const out = try newLike(vm, a);
            try coll.setMerge(vm, out.asRef(), a.asRef());
            if (a != b) try coll.setMerge(vm, out.asRef(), b.asRef());
            return out;
        },
        .@"and" => {
            const out = try newLike(vm, a);
            if (a == b) {
                try coll.setMerge(vm, out.asRef(), a.asRef());
                return out;
            }
            var big = a.asRef();
            var small = b.asRef();
            if (coll.setLen(vm, small) > coll.setLen(vm, big)) std.mem.swap(u32, &big, &small);
            var it: coll.SetIter = .{ .s = small };
            while (it.next(vm)) |e| {
                if (try coll.setFind(vm, big, e.key, e.hash) != null) try coll.setAddHashed(vm, out.asRef(), e.key, e.hash);
            }
            return out;
        },
        .sub => {
            const so = a.asRef();
            const other = b.asRef();
            if ((coll.setLen(vm, so) >> 2) > coll.setLen(vm, other)) {
                const out = try newLike(vm, a);
                try coll.setMerge(vm, out.asRef(), so);
                try setDifferenceInPlace(vm, out.asRef(), other);
                return out;
            }
            const out = try newLike(vm, a);
            var it: coll.SetIter = .{ .s = so };
            while (it.next(vm)) |e| {
                if (try coll.setFind(vm, other, e.key, e.hash) == null) try coll.setAddHashed(vm, out.asRef(), e.key, e.hash);
            }
            return out;
        },
        .xor => {
            const out = try newLike(vm, a);
            try coll.setMerge(vm, out.asRef(), b.asRef());
            try setSymmetricInPlace(vm, out.asRef(), a.asRef());
            return out;
        },
        else => return null,
    }
}

pub fn setIntersectInPlace(vm: *Vm, s: u32, other: u32) Err!void {
    const r = (try setOp(vm, .@"and", .ref(s), .ref(other))).?;
    coll.setReplace(vm, s, r.asRef());
}

pub fn setDifferenceInPlace(vm: *Vm, s: u32, other_in: u32) Err!void {
    if (s == other_in) return coll.setClear(vm, s);
    var other = other_in;
    if ((coll.setLen(vm, other) >> 3) > coll.setLen(vm, s)) {
        other = (try setOp(vm, .@"and", .ref(s), .ref(other))).?.asRef();
    }
    var it: coll.SetIter = .{ .s = other };
    while (it.next(vm)) |e| _ = try coll.setDiscardHashed(vm, s, e.key, e.hash);
    try coll.setShrinkDummies(vm, s);
}

pub fn setSymmetricInPlace(vm: *Vm, s: u32, other: u32) Err!void {
    if (s == other) return coll.setClear(vm, s);
    var it: coll.SetIter = .{ .s = other };
    while (it.next(vm)) |e| {
        if (!try coll.setDiscardHashed(vm, s, e.key, e.hash)) try coll.setAddHashed(vm, s, e.key, e.hash);
    }
}
