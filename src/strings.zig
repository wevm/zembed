//! Natives for `String`, `RegExp`, and the string methods that take a pattern. A RegExp keeps
//! its compiled program in `a`, its flags string in `b`, its source in `value`, and
//! `lastIndex` as an own property. Matching runs on the program from `src/regexp.zig` with
//! the VM's scratch buffer and its fuel. Replacement callbacks run in `builtins.js`, which reads
//! the matches from `__intrinsics.matches`.
//!
//! Locale-free comparison orders NFC strings by code unit.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const number = @import("number.zig");
const regexp = @import("regexp.zig");
const iter = @import("iter.zig");
const natives = @import("natives.zig");
const mappings = @import("mappings.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Native = builtins.Native;
const arg = builtins.arg;
// Size builds share the general conversions and copies rather than inline primitive cases.
const speed = @import("builtin").mode != .small;

pub const table = [_]Native{
    .{ .path = "RegExp", .len = 2, .f = regexpCtor },
    .{ .path = "String.fromCharCode", .len = 1, .f = fromCharCode },
    .{ .path = "String.fromCodePoint", .len = 1, .f = fromCodePoint },
    .{ .path = "String.prototype.toString", .len = 0, .f = valueOf },
    .{ .path = "String.prototype.valueOf", .len = 0, .f = valueOf },
    .{ .path = "String.prototype.charAt", .len = 1, .f = charAt },
    .{ .path = "String.prototype.charCodeAt", .len = 1, .f = charCodeAt },
    .{ .path = "String.prototype.codePointAt", .len = 1, .f = codePointAt },
    .{ .path = "String.prototype.at", .len = 1, .f = at },
    .{ .path = "String.prototype.indexOf", .len = 1, .f = indexOf },
    .{ .path = "String.prototype.lastIndexOf", .len = 1, .f = lastIndexOf },
    .{ .path = "String.prototype.includes", .len = 1, .f = includes },
    .{ .path = "String.prototype.startsWith", .len = 1, .f = startsWith },
    .{ .path = "String.prototype.endsWith", .len = 1, .f = endsWith },
    .{ .path = "String.prototype.slice", .len = 2, .f = slice },
    .{ .path = "String.prototype.substring", .len = 2, .f = substring },
    .{ .path = "String.prototype.substr", .len = 2, .f = substr },
    .{ .path = "String.prototype.toUpperCase", .len = 0, .f = toUpperCase },
    .{ .path = "String.prototype.toLowerCase", .len = 0, .f = toLowerCase },
    .{ .path = "String.prototype.toLocaleUpperCase", .len = 0, .f = toUpperCase },
    .{ .path = "String.prototype.toLocaleLowerCase", .len = 0, .f = toLowerCase },
    .{ .path = "String.prototype.trim", .len = 0, .f = trimBoth },
    .{ .path = "String.prototype.isWellFormed", .len = 0, .f = isWellFormed },
    .{ .path = "String.prototype.toWellFormed", .len = 0, .f = toWellFormed },
    .{ .path = "String.prototype.trimStart", .len = 0, .f = trimStart },
    .{ .path = "String.prototype.trimEnd", .len = 0, .f = trimEnd },
    .{ .path = "String.prototype.padStart", .len = 1, .f = padStart },
    .{ .path = "String.prototype.padEnd", .len = 1, .f = padEnd },
    .{ .path = "String.prototype.repeat", .len = 1, .f = repeat },
    .{ .path = "String.prototype.concat", .len = 1, .f = concat },
    .{ .path = "String.prototype.localeCompare", .len = 1, .f = localeCompare },
    .{ .path = "String.prototype.normalize", .len = 0, .f = normalize },
    .{ .path = "String.prototype.split", .len = 2, .f = split },
    .{ .path = "String.prototype.match", .len = 1, .f = match },
    .{ .path = "String.prototype.matchAll", .len = 1, .f = matchAll },
    .{ .path = "String.prototype.search", .len = 1, .f = search },
    .{ .path = "RegExp.prototype.exec", .len = 1, .f = exec },
    .{ .path = "RegExp.prototype.test", .len = 1, .f = testFn },
    .{ .path = "RegExp.prototype.compile", .len = 2, .f = compileFn },
    .{ .path = "RegExp.prototype.get flags", .len = 0, .f = getFlags },
    .{ .path = "RegExp.prototype.get source", .len = 0, .f = getSource },
    .{ .path = "RegExp.prototype.get global", .len = 0, .f = getFlag("global") },
    .{ .path = "RegExp.prototype.get ignoreCase", .len = 0, .f = getFlag("ignore_case") },
    .{ .path = "RegExp.prototype.get multiline", .len = 0, .f = getFlag("multiline") },
    .{ .path = "RegExp.prototype.get dotAll", .len = 0, .f = getFlag("dot_all") },
    .{ .path = "RegExp.prototype.get unicode", .len = 0, .f = getFlag("unicode") },
    .{ .path = "RegExp.prototype.get unicodeSets", .len = 0, .f = getFlag("unicode_sets") },
    .{ .path = "RegExp.prototype.get sticky", .len = 0, .f = getFlag("sticky") },
    .{ .path = "RegExp.prototype.get hasIndices", .len = 0, .f = getFlag("has_indices") },
    .{ .path = "__intrinsics.replace", .len = 3, .f = replaceNative },
    .{ .path = "__intrinsics.matches", .len = 3, .f = matchesNative },
    .{ .path = "__intrinsics.regexpKind", .len = 1, .f = regexpKind },
    .{ .path = "__intrinsics.regexpStatics", .len = 0, .f = regexpStatics },
    .{ .path = "__intrinsics.regexpOriginal", .len = 1, .f = regexpOriginal },
    .{ .path = "__intrinsics.replaceArgs", .len = 2, .f = replaceArgs },
    .{ .path = "__intrinsics.propGuard", .len = 1, .f = propGuard },
    .{ .path = "__intrinsics.guardHolds", .len = 2, .f = guardHolds },
};

fn thisString(vm: *Vm, this: Value) Error!u32 {
    if (this.isNullish()) return vm.throwType("null or undefined are forbidden", .{});
    return vm_mod.toStr(vm, this);
}

fn num(x: f64) Value {
    return Value.number(x);
}

fn valueOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isString()) return this;
    if (this.isObject() and vm.obj(this).class == .box and vm.obj(this).value.isString()) return vm.obj(this).value;
    return vm.throwType("not a string", .{});
}

fn fromCharCode(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (vm.constructing) return vm.throwType("not a constructor", .{});
    // The first pass converts every argument. The run loop keeps each conversion for the call,
    // so the second reads the same units without running JavaScript twice.
    var wide = false;
    for (args) |a| {
        const u: u16 = @truncate(number.toUint32(try vm_mod.toNumber(vm, a)));
        wide = wide or u >= 0x100;
    }
    const cell = try vm.heap.newString(@intCast(args.len), wide);
    for (args, 0..) |a, i| {
        const u: u16 = @truncate(number.toUint32(try vm_mod.toNumber(vm, a)));
        if (wide) vm.heap.wideUnitsMut(cell)[i] = u else vm.heap.narrowMut(cell)[i] = @intCast(u);
    }
    assert(vm.heap.strLen(cell) == args.len);
    return Value.string(cell);
}

/// The code point of an argument of `String.fromCodePoint`, or a RangeError.
fn codePointArg(vm: *Vm, a: Value) Error!u32 {
    const x = try vm_mod.toNumber(vm, a);
    if (x < 0 or x > 0x10FFFF or x != @trunc(x)) {
        return vm.throwError(vm.realm.range_error, "invalid code point");
    }
    const cp: u32 = @intFromFloat(x);
    assert(cp <= 0x10FFFF);
    return cp;
}

fn fromCodePoint(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    // Two passes, as in `fromCharCode`: count the units, then write them.
    var n: u32 = 0;
    var wide = false;
    for (args) |a| {
        const cp = try codePointArg(vm, a);
        n += if (cp >= 0x10000) 2 else 1;
        wide = wide or cp >= 0x100;
    }
    const cell = try vm.heap.newString(n, wide);
    var i: u32 = 0;
    for (args) |a| {
        const cp = try codePointArg(vm, a);
        if (!wide) {
            vm.heap.narrowMut(cell)[i] = @intCast(cp);
            i += 1;
        } else if (cp >= 0x10000) {
            vm.heap.wideUnitsMut(cell)[i] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
            vm.heap.wideUnitsMut(cell)[i + 1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
            i += 2;
        } else {
            vm.heap.wideUnitsMut(cell)[i] = @intCast(cp);
            i += 1;
        }
    }
    assert(i == n);
    return Value.string(cell);
}

fn position(vm: *Vm, v: Value) Error!f64 {
    const x = @trunc(if (speed and v.isNumber()) v.asNumber() else try vm_mod.toNumber(vm, v));
    return if (std.math.isNan(x)) 0 else x;
}

fn charAt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const i = try position(vm, arg(args, 0));
    if (i < 0 or i >= @as(f64, @floatFromInt(vm.heap.strLen(s)))) return Value.string(try vm.key(""));
    return vm_mod.stringAt(vm, s, @intFromFloat(i));
}

fn charCodeAt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const i = try position(vm, arg(args, 0));
    if (i < 0 or i >= @as(f64, @floatFromInt(vm.heap.strLen(s)))) return num(std.math.nan(f64));
    return num(@floatFromInt(vm.heap.unit(s, @intFromFloat(i))));
}

fn codePointAt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const i = try position(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    if (i < 0 or i >= @as(f64, @floatFromInt(n))) return .undefined;
    const k: u32 = @intFromFloat(i);
    const u = vm.heap.unit(s, k);
    if (u >= 0xD800 and u < 0xDC00 and k + 1 < n) {
        const low = vm.heap.unit(s, k + 1);
        if (low >= 0xDC00 and low < 0xE000) return num(@floatFromInt(0x10000 + ((@as(u32, u) - 0xD800) << 10) + (low - 0xDC00)));
    }
    return num(@floatFromInt(u));
}

fn at(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const n: f64 = @floatFromInt(vm.heap.strLen(s));
    var i = try position(vm, arg(args, 0));
    if (i < 0) i += n;
    if (i < 0 or i >= n) return .undefined;
    return vm_mod.stringAt(vm, s, @intFromFloat(i));
}

/// The first index of `needle` in `s` at or after `from`.
pub fn find(vm: *Vm, s: u32, needle: u32, from: u32) ?u32 {
    const n = vm.heap.strLen(s);
    const m = vm.heap.strLen(needle);
    if (m > n) return null;
    // Two Latin-1 strings compare as bytes (`findBytes`).
    if (m > 0 and !vm.heap.strWide(s) and !vm.heap.strWide(needle)) {
        return findBytes(vm.heap.narrow(s), vm.heap.narrow(needle), from);
    }
    var i = from;
    while (i + m <= n) : (i += 1) {
        var j: u32 = 0;
        while (j < m and vm.heap.unit(s, i + j) == vm.heap.unit(needle, j)) j += 1;
        if (j == m) return i;
    }
    return null;
}

/// The first start at or after `from` where `pin` occurs in `hay`. A vector pass keeps the starts
/// whose first and last bytes both match, and only those compare the bytes between (W. Muła,
/// "SIMD-friendly algorithms for substring searching", 2016). A frequent first byte alone, as
/// '0' in a list of padded numbers, no longer stops the scan at every start.
fn findBytes(hay: []const u8, pin: []const u8, from: u32) ?u32 {
    assert(pin.len > 0);
    assert(pin.len <= hay.len);
    const n: u32 = @intCast(hay.len);
    const m: u32 = @intCast(pin.len);
    const end = n - m + 1;
    // Test two vectors per branch on native builds. Keep the mask in a register.
    const width = if (speed) @min(2 * @as(u32, lanes), 64) else lanes;
    const Block = @Vector(width, u8);
    const Bits = @Int(.unsigned, width);
    const first: Block = @splat(pin[0]);
    const last: Block = @splat(pin[m - 1]);
    var pos = from;
    if (vectors) while (pos + width <= end) : (pos += width) {
        const a: Block = hay[pos..][0..width].*;
        const b: Block = hay[pos + m - 1 ..][0..width].*;
        var mask = @as(Bits, @bitCast(a == first)) & @as(Bits, @bitCast(b == last));
        while (mask != 0) : (mask &= mask - 1) {
            const i = pos + @ctz(mask);
            if (std.mem.eql(u8, hay[i + 1 ..][0 .. m - 1], pin[1..])) return i;
        }
    };
    // In the scalar tail a byte pair fits in one unaligned comparison.
    if (speed and m == 2) {
        const pair = std.mem.readInt(u16, pin[0..2], .little);
        while (pos < end) : (pos += 1) {
            if (std.mem.readInt(u16, hay[pos..][0..2], .little) == pair) return pos;
        }
        return null;
    }
    // Without vectors a needle's first byte is common, so its last byte is compared too.
    const tail = hay[m - 1 ..];
    while (pos < end) : (pos += 1) {
        if (hay[pos] != pin[0] or tail[pos] != pin[m - 1]) continue;
        if (std.mem.eql(u8, hay[pos..][0..m], pin)) return pos;
    }
    return null;
}

fn clampPos(vm: *Vm, v: Value, n: u32, default: u32) Error!u32 {
    if (v == .undefined) return default;
    const x = try position(vm, v);
    return @intFromFloat(@max(0, @min(x, @as(f64, @floatFromInt(n)))));
}

fn indexOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const needle = try vm_mod.toStr(vm, arg(args, 0));
    const from = try clampPos(vm, arg(args, 1), vm.heap.strLen(s), 0);
    const i = find(vm, s, needle, from) orelse return num(-1);
    return num(@floatFromInt(i));
}

fn lastIndexOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const needle = try vm_mod.toStr(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    // The last match that starts at or before the position, which NaN makes the end
    // (ECMA-262, 22.1.3.11).
    const x = try vm_mod.toNumber(vm, arg(args, 1));
    const start: u32 = if (std.math.isNan(x)) n else @intFromFloat(@max(0, @min(@trunc(x), @as(f64, @floatFromInt(n)))));
    var last: ?u32 = null;
    var from: u32 = 0;
    while (find(vm, s, needle, from)) |i| {
        if (i > start) break;
        last = i;
        from = i + 1;
        if (from > n) break;
    }
    if (last != null) assert(last.? <= start);
    return num(if (last) |i| @floatFromInt(i) else -1);
}

fn includes(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (speed and args.len == 1 and this.isString() and args[0].isString()) {
        return Value.boolean(find(vm, this.payload(), args[0].payload(), 0) != null);
    }
    if (arg(args, 0).isObject()) return vm.slowPath("includes");
    const s = try thisString(vm, this);
    const needle = try vm_mod.toStr(vm, arg(args, 0));
    const from = try clampPos(vm, arg(args, 1), vm.heap.strLen(s), 0);
    return Value.boolean(find(vm, s, needle, from) != null);
}

fn matchesAt(vm: *Vm, s: u32, needle: u32, i: u32) bool {
    const m = vm.heap.strLen(needle);
    if (i + m > vm.heap.strLen(s)) return false;
    var j: u32 = 0;
    while (j < m) : (j += 1) if (vm.heap.unit(s, i + j) != vm.heap.unit(needle, j)) return false;
    return true;
}

fn startsWith(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isObject()) return vm.slowPath("startsWith");
    const s = try thisString(vm, this);
    const needle = try vm_mod.toStr(vm, arg(args, 0));
    const from = try clampPos(vm, arg(args, 1), vm.heap.strLen(s), 0);
    return Value.boolean(matchesAt(vm, s, needle, from));
}

fn endsWith(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isObject()) return vm.slowPath("endsWith");
    const s = try thisString(vm, this);
    const needle = try vm_mod.toStr(vm, arg(args, 0));
    const end = try clampPos(vm, arg(args, 1), vm.heap.strLen(s), vm.heap.strLen(s));
    const m = vm.heap.strLen(needle);
    if (m > end) return .false;
    return Value.boolean(matchesAt(vm, s, needle, end - m));
}

fn slice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const n = vm.heap.strLen(s);
    const from = try natives.relIndex(vm, arg(args, 0), n, 0);
    const to = try natives.relIndex(vm, arg(args, 1), n, n);
    if (to <= from) return Value.string(try vm.key(""));
    return Value.string(try vm.heap.substring(s, from, to));
}

fn substring(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const n = vm.heap.strLen(s);
    const a = try clampPos(vm, arg(args, 0), n, 0);
    const b = try clampPos(vm, arg(args, 1), n, n);
    return Value.string(try vm.heap.substring(s, @min(a, b), @max(a, b)));
}

fn substr(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const n = vm.heap.strLen(s);
    const from = try natives.relIndex(vm, arg(args, 0), n, 0);
    const len_v = arg(args, 1);
    const len: u32 = if (len_v == .undefined) n - from else @intFromFloat(@max(0, @min(try position(vm, len_v), @as(f64, @floatFromInt(n - from)))));
    return Value.string(try vm.heap.substring(s, from, from + len));
}

fn mapCase(vm: *Vm, this: Value, to_upper: bool) Error!Value {
    const s = try thisString(vm, this);
    if (try mapAscii(vm, s, to_upper)) |out| return Value.string(out);
    return Value.string(try mappings.changeCase(vm, s, to_upper));
}

/// The case mapping of narrow string `s` when all its units are ASCII, whose mapping keeps
/// one unit each and stays narrow. Null for any other string. A string the mapping leaves
/// unchanged maps to itself, since a string value has no identity a program can observe.
fn mapAscii(vm: *Vm, s: u32, to_upper: bool) Error!?u32 {
    if (vm.heap.strWide(s)) return null;
    // The letters the mapping changes: `lo` through `lo + 25`.
    const lo: u8 = if (to_upper) 'a' else 'A';
    const scan = asciiScan(vm.heap.narrow(s), lo);
    if (scan.high) return null;
    if (!scan.letters) return s;
    const n = vm.heap.strLen(s);
    const out = try vm.heap.newString(n, false);
    const from = vm.heap.narrow(s);
    const to = vm.heap.narrowMut(out);
    assert(from.len == n);
    assert(to.len == n);
    var i: u32 = 0;
    if (vectors) while (i + lanes <= n) : (i += lanes) {
        const b: Bytes = from[i..][0..lanes].*;
        const hit = b -% @as(Bytes, @splat(lo)) < @as(Bytes, @splat(26));
        to[i..][0..lanes].* = b ^ @select(u8, hit, @as(Bytes, @splat(0x20)), @as(Bytes, @splat(0)));
    };
    while (i < n) : (i += 1) to[i] = if (from[i] -% lo < 26) from[i] ^ 0x20 else from[i];
    return out;
}

/// The byte vector the string scans use, sized for the target's vector registers. A target
/// without them, as the wasm build's baseline CPU, scans one byte at a time, where vector code
/// would only grow its binary.
const vectors = std.simd.suggestVectorLength(u8) != null;
const lanes = std.simd.suggestVectorLength(u8) orelse 1;
const Bytes = @Vector(lanes, u8);
const Mask = @Int(.unsigned, lanes);

/// Whether `bytes` holds a byte at or above 0x80, and whether it holds one of `lo` through
/// `lo + 25`.
fn asciiScan(bytes: []const u8, lo: u8) struct { high: bool, letters: bool } {
    assert(bytes.len < 1 << 31);
    if (lo != 'a') assert(lo == 'A');
    const n: u32 = @intCast(bytes.len);
    var high: Bytes = @splat(0);
    var letters: Bytes = @splat(0);
    var i: u32 = 0;
    if (vectors) while (i + lanes <= n) : (i += lanes) {
        const b: Bytes = bytes[i..][0..lanes].*;
        high |= b;
        const hit = b -% @as(Bytes, @splat(lo)) < @as(Bytes, @splat(26));
        letters |= @select(u8, hit, @as(Bytes, @splat(1)), @as(Bytes, @splat(0)));
    };
    var tail_high: u8 = @reduce(.Or, high);
    var tail_letters = @reduce(.Or, letters) != 0;
    while (i < n) : (i += 1) {
        tail_high |= bytes[i];
        tail_letters = tail_letters or bytes[i] -% lo < 26;
    }
    return .{ .high = tail_high >= 0x80, .letters = tail_letters };
}

fn setUnit(vm: *Vm, s: u32, i: u32, u: u16) void {
    if (vm.heap.strWide(s)) vm.heap.wideUnitsMut(s)[i] = u else vm.heap.narrowMut(s)[i] = @intCast(u);
}

fn toUpperCase(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return mapCase(vm, this, true);
}

fn toLowerCase(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return mapCase(vm, this, false);
}

fn trim(vm: *Vm, this: Value, front: bool, back: bool) Error!Value {
    const s = try thisString(vm, this);
    var a: u32 = 0;
    var b = vm.heap.strLen(s);
    if (front) while (a < b and number.isSpace(vm.heap.unit(s, a))) {
        a += 1;
    };
    if (back) while (b > a and number.isSpace(vm.heap.unit(s, b - 1))) {
        b -= 1;
    };
    return Value.string(try vm.heap.substring(s, a, b));
}

fn trimBoth(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return trim(vm, this, true, true);
}

/// The index of the first lone surrogate in `s`, or null.
fn loneSurrogate(vm: *Vm, s: u32, from: u32) ?u32 {
    const n = vm.heap.strLen(s);
    var i = from;
    while (i < n) : (i += 1) {
        const u = vm.heap.unit(s, i);
        if (u < 0xD800 or u > 0xDFFF) continue;
        const pairs = u < 0xDC00 and i + 1 < n and vm.heap.unit(s, i + 1) >= 0xDC00 and
            vm.heap.unit(s, i + 1) <= 0xDFFF;
        if (!pairs) return i;
        i += 1;
    }
    return null;
}

fn isWellFormed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const s = try thisString(vm, this);
    return Value.boolean(loneSurrogate(vm, s, 0) == null);
}

/// `toWellFormed`: each lone surrogate becomes U+FFFD.
fn toWellFormed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const s = try thisString(vm, this);
    if (loneSurrogate(vm, s, 0) == null) return Value.string(s);
    const n = vm.heap.strLen(s);
    const out = try vm.heap.newString(n, true);
    const units = vm.heap.wideUnitsMut(out);
    var i: u32 = 0;
    while (i < n) : (i += 1) units[i] = vm.heap.unit(s, i);
    var from: u32 = 0;
    while (loneSurrogate(vm, s, from)) |k| {
        units[k] = 0xFFFD;
        from = k + 1;
    }
    assert(loneSurrogate(vm, out, 0) == null);
    return Value.string(out);
}

fn trimStart(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return trim(vm, this, true, false);
}

fn trimEnd(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return trim(vm, this, false, true);
}

fn pad(
    vm: *Vm,
    this: Value,
    args: []const Value,
    at_start: bool,
) callconv(heap_mod.hot) Error!Value {
    const s = if (speed and this.isString()) this.payload() else try thisString(vm, this);
    const target_f = try position(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    if (target_f <= @as(f64, @floatFromInt(n))) return Value.string(s);
    if (target_f > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "invalid string length");
    const fill_v = arg(args, 1);
    const filler = if (speed and fill_v.isString())
        fill_v.payload()
    else if (fill_v == .undefined)
        try vm.key(" ")
    else
        try vm_mod.toStr(vm, fill_v);
    const m = vm.heap.strLen(filler);
    if (m == 0) return Value.string(s);
    const target: u32 = @intFromFloat(target_f);
    const out = try vm.heap.newString(target, vm.heap.strWide(s) or vm.heap.strWide(filler));
    const fill_len = target - n;
    const fill_at: u32 = if (at_start) 0 else n;
    if (!vm.heap.strWide(out)) {
        // A Latin-1 result fills with byte copies, one byte at a time only for a longer filler.
        const bytes = vm.heap.narrowMut(out)[fill_at..][0..fill_len];
        const pattern = vm.heap.narrow(filler);
        if (m == 1) @memset(bytes, pattern[0]) else for (bytes, 0..) |*b, i| {
            b.* = pattern[i % m];
        }
        if (speed) {
            const copy_at: u32 = if (at_start) fill_len else 0;
            @memcpy(vm.heap.narrowMut(out)[copy_at..][0..n], vm.heap.narrow(s));
            return Value.string(out);
        }
    } else {
        var i: u32 = 0;
        while (i < fill_len) : (i += 1) setUnit(vm, out, fill_at + i, vm.heap.unit(filler, i % m));
    }
    vm.heap.copyUnits(out, if (at_start) fill_len else 0, s, 0, n);
    return Value.string(out);
}

fn padStart(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return pad(vm, this, args, true);
}

fn padEnd(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return pad(vm, this, args, false);
}

fn repeat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const count = try position(vm, arg(args, 0));
    if (count < 0 or std.math.isInf(count)) return vm.throwError(vm.realm.range_error, "invalid repeat count");
    const n = vm.heap.strLen(s);
    // Any number of copies of the empty string is the empty string.
    if (n == 0 or count == 1) return Value.string(s);
    if (count * @as(f64, @floatFromInt(n)) > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "string too long");
    const k: u32 = @intFromFloat(count);
    const out = try vm.heap.newString(n * k, vm.heap.strWide(s));
    var i: u32 = 0;
    while (i < k) : (i += 1) vm.heap.copyUnits(out, i * n, s, 0, n);
    return Value.string(out);
}

fn concat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    var s = try thisString(vm, this);
    for (args) |a| s = try vm.heap.concat(s, try vm_mod.toStr(vm, a));
    return Value.string(s);
}

fn normalize(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const form = arg(args, 0);
    const f = if (form == .undefined) try vm.key("NFC") else try vm_mod.toStr(vm, form);
    const compat = vm.heap.strIs(f, "NFKC") or vm.heap.strIs(f, "NFKD");
    if (!compat and !vm.heap.strIs(f, "NFC") and !vm.heap.strIs(f, "NFD"))
        return vm.throwError(vm.realm.range_error, "invalid normalization form");
    const composed = vm.heap.unit(f, vm.heap.strLen(f) - 1) == 'C';
    return Value.string(try mappings.normalize(vm, s, compat, composed));
}

fn localeCompare(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const other = try vm_mod.toStr(vm, arg(args, 0));
    const a = try mappings.normalize(vm, s, false, true);
    const b = try mappings.normalize(vm, other, false, true);
    return num(switch (vm.heap.strOrder(a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

/// `RegExp(pattern, flags)`: compiles the pattern at run time. An object pattern takes the
/// slow path of `builtins.js`, which runs IsRegExp and reads a RegExp-like object's `source`
/// and `flags` (ECMA-262 22.2.4.1).
fn regexpCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const pattern = arg(args, 0);
    const flags_v = arg(args, 1);
    if (pattern.isObject()) return vm.slowPath(if (vm.constructing) "RegExpNew" else "RegExpCall");
    assert(!pattern.isObject());
    const source = if (pattern == .undefined) try vm.key("") else try vm_mod.toStr(vm, pattern);
    const flags_s = if (flags_v == .undefined) try vm.key("") else try vm_mod.toStr(vm, flags_v);
    return compileRegExp(vm, source, flags_s);
}

pub fn compileRegExp(vm: *Vm, source: u32, flags_s: u32) Error!Value {
    var fbuf: [16]u8 = undefined;
    const flag_text = vm_mod.keyText(vm, flags_s, &fbuf);
    const flags = regexp.parseFlags(flag_text) orelse return vm.throwError(vm.realm.syntax_error, "invalid regular expression flags");
    const n = vm.heap.strLen(source);
    // A single Unicode escape can contain millions of leading zeroes.
    if (n > 32 << 20) return vm.throwError(vm.realm.syntax_error, "regular expression too long");
    var message: []const u8 = "";
    // The compiler scratch comes from the host's compiler allocator, as for the Function
    // constructors, since a class of `\p{RGI_Emoji}` needs about 1 MB. Without one, a fixed
    // buffer serves.
    var fba_buf: [64 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    var arena: std.heap.ArenaAllocator = .init(vm.compile_gpa orelse fba.allocator());
    defer arena.deinit();
    const units = arena.allocator().alloc(u16, n) catch return vm.throwError(vm.realm.syntax_error, "regular expression too large");
    var i: u32 = 0;
    while (i < n) : (i += 1) units[i] = vm.heap.unit(source, i);
    const program = regexp.compile(arena.allocator(), units, flags, &message) catch |err| {
        const text = if (err == error.OutOfMemory) "regular expression too large" else message;
        return vm.throwError(vm.realm.syntax_error, text);
    };
    const cell = try vm.heap.rawCell(.bytes, @intCast(program.len));
    @memcpy(vm.heap.rawMut(u8, cell)[0..program.len], program);
    vm.heap.headerMut(cell).len = @intCast(program.len);
    return builtins.newRegExp(vm, Value.object(cell), Value.string(source), Value.string(flags_s));
}

fn programOf(vm: *Vm, r: Value) []const u8 {
    const cell = vm.obj(r).a;
    return vm.heap.raw(u8, cell)[0..vm.heap.header(cell).len];
}

/// `RegExp.prototype.source` escapes line breaks and `/` outside a class.
fn getSource(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!this.isObject()) return vm.throwType("not an object", .{});
    if (this.payload() == vm.realm.regexp) return Value.string(try vm.key("(?:)"));
    if (vm.obj(this).class != .regexp) return vm.throwType("RegExp object expected", .{});
    const p = vm.obj(this).value.payload();
    const n = vm.heap.strLen(p);
    if (n == 0) return Value.string(try vm.key("(?:)"));
    var local: [8192]u16 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(local[0..]));
    const alloc = if (n <= local.len / 6) fba.allocator() else vm.compile_gpa orelse fba.allocator();
    const units = alloc.alloc(u16, 6 * n) catch return vm.throwError(vm.realm.range_error, "regular expression too long");
    defer alloc.free(units);
    var len: u32 = 0;
    var bra = false;
    var i: u32 = 0;
    while (i < n) {
        var c = vm.heap.unit(p, i);
        i += 1;
        if (c == '\\' and i < n) {
            const next = vm.heap.unit(p, i);
            if (next == '\n' or next == '\r' or next == 0x2028 or next == 0x2029) {
                c = next;
                i += 1;
            }
        }
        if (c == 0x2028 or c == 0x2029) {
            units[len..][0..6].* = .{ '\\', 'u', '2', '0', '2', if (c == 0x2028) '8' else '9' };
            len += 6;
            continue;
        }
        var c2: ?u16 = null;
        switch (c) {
            '\\' => if (i < n) {
                c2 = vm.heap.unit(p, i);
                i += 1;
            },
            ']' => bra = false,
            '[' => if (!bra) {
                if (i < n and vm.heap.unit(p, i) == ']') {
                    c2 = ']';
                    i += 1;
                }
                bra = true;
            },
            '\n', '\r' => {
                c2 = if (c == '\n') 'n' else 'r';
                c = '\\';
            },
            '/' => if (!bra) {
                c = '\\';
                c2 = '/';
            },
            else => {},
        }
        units[len] = c;
        len += 1;
        if (c2) |u| {
            units[len] = u;
            len += 1;
        }
    }
    assert(len >= n);
    return Value.string(try vm.heap.utf16(units[0..len]));
}

/// `RegExp.prototype.flags`: each flag property read in turn, as ECMA-262 defines it.
fn getFlags(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!this.isObject()) return vm.throwType("not an object", .{});
    const names = .{
        .{ "hasIndices", 'd' }, .{ "global", 'g' },  .{ "ignoreCase", 'i' },  .{ "multiline", 'm' },
        .{ "dotAll", 's' },     .{ "unicode", 'u' }, .{ "unicodeSets", 'v' }, .{ "sticky", 'y' },
    };
    var buf: [8]u8 = undefined;
    var len: u32 = 0;
    inline for (names) |entry| {
        if (vm_mod.toBool(vm, try vm_mod.getProp(vm, this, try vm.key(entry[0])))) {
            buf[len] = entry[1];
            len += 1;
        }
    }
    assert(len <= buf.len);
    return Value.string(try vm.key(buf[0..len]));
}

/// The getter of one flag: its bit for a RegExp, undefined on `RegExp.prototype`.
fn getFlag(comptime field: []const u8) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            if (!this.isObject()) return vm.throwType("not an object", .{});
            if (vm.obj(this).class != .regexp) {
                if (this.payload() == vm.realm.regexp) return .undefined;
                return vm.throwType("RegExp object expected", .{});
            }
            return Value.boolean(@field(regexp.flagsOf(programOf(vm, this)), field));
        }
    }.f;
}

/// `RegExp.prototype.compile(pattern, flags)`: compiles anew into `this` and resets
/// `lastIndex`.
fn compileFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!this.isObject() or vm.obj(this).class != .regexp or vm.obj(this).c != 0 or
        vm.obj(this).pad2 != vm.realm.active)
    {
        return vm.throwType("RegExp object expected", .{});
    }
    const pattern = arg(args, 0);
    const flags_v = arg(args, 1);
    const fresh = if (pattern.isObject() and vm.obj(pattern).class == .regexp) blk: {
        if (flags_v != .undefined) return vm.throwType("flags must be undefined", .{});
        break :blk pattern;
    } else blk: {
        const source = if (pattern == .undefined) try vm.key("") else try vm_mod.toStr(vm, pattern);
        const flags_s = if (flags_v == .undefined) try vm.key("") else try vm_mod.toStr(vm, flags_v);
        break :blk try compileRegExp(vm, source, flags_s);
    };
    const from = vm.obj(fresh).*;
    const o = vm.objMut(this);
    o.a = from.a;
    o.b = from.b;
    o.value = from.value;
    try vm_mod.setProp(vm, this, try lastIndexKey(vm), Value.number(0));
    assert(vm.obj(this).class == .regexp);
    return this;
}

fn thisRegExp(vm: *Vm, this: Value) Error!Value {
    if (this.isObject() and vm.obj(this).class == .regexp) return this;
    return vm.throwType("not a RegExp", .{});
}

/// The bootstrap retains the array in the realm's legacy accessors.
fn regexpStatics(vm: *Vm, _: Value, _: []const Value) Error!Value {
    // Input, original input, the whole match, nine captures and the last capture.
    const slots = try vm.newArray(24);
    vm.realm.regexp_static = slots.payload();
    return slots;
}

fn rememberMatch(vm: *Vm, r: Value, s: u32, captures: []const i32) void {
    if (vm.realm.regexp_static == 0) return;
    const slots = vm.elementsMut(Value.object(vm.realm.regexp_static));
    if (vm.obj(r).c != 0) {
        slots[0] = .null;
        return;
    }
    assert(captures.len >= 2);
    assert(slots.len >= 24);
    slots[0] = Value.string(s);
    slots[1] = slots[0];
    // Keep offsets rather than copying the input on each match in a global search.
    for (slots[2..24], 0..) |*slot, i| {
        const j = if (i >= 20 and captures.len >= 4) captures.len - 2 + i % 2 else i;
        slot.* = num(if (j < captures.len) @floatFromInt(captures[j]) else -1);
    }
}

/// Runs `r` on `s` from `start` and fills the capture pairs on a match.
fn run(vm: *Vm, r: Value, s: u32, start: u32, captures: []i32) Error!bool {
    const program = programOf(vm, r);
    const input: regexp.Input = if (vm.heap.strWide(s)) .{ .wide = vm.heap.wideUnits(s) } else .{ .narrow = vm.heap.narrow(s) };
    // A regular expression step costs one unit of fuel.
    // A match cannot stop midway, so it may spend the host's overdraft past a slice's fuel.
    const allowed = vm.fuel +| vm.fuel_overdraft;
    var steps: u64 = allowed;
    const cell = vm.obj(r).a;
    const cached = &vm.regexp_lead;
    if (cached.cell != cell or cached.epoch != vm.collections) {
        cached.* = .{ .cell = cell, .epoch = vm.collections, .lead = regexp.leadOf(program) };
    }
    const scratch = vm.regexp_scratch;
    const result = regexp.exec(program, input, start, captures, scratch, &steps, cached.lead);
    const spent = allowed - steps;
    chargeMatch(vm, spent);
    assert(steps <= allowed);
    if (result == .match) rememberMatch(vm, r, s, captures);
    return switch (result) {
        .match => true,
        .no_match => false,
        .out_of_scratch => vm.throwError(vm.realm.range_error, "stack overflow"),
        .out_of_steps => {
            vm.fuel = 0;
            vm.fuel_overdraft = 0;
            return vm.throwError(vm.realm.range_error, "the cell ran past its step budget");
        },
    };
}

fn chargeMatch(vm: *Vm, spent: u64) void {
    assert(spent <= vm.fuel +| vm.fuel_overdraft);
    const from_overdraft = spent -| vm.fuel;
    vm.fuel -|= spent;
    vm.fuel_overdraft -= from_overdraft;
    vm.fuel_charged +|= spent;
}

fn lastIndexKey(vm: *Vm) Error!u32 {
    return vm.key("lastIndex");
}

/// RegExpBuiltinExec: the match array, or null. Honors and updates `lastIndex` for global
/// and sticky expressions.
pub fn execRaw(vm: *Vm, r: Value, s: u32) Error!Value {
    const program = programOf(vm, r);
    const flags = regexp.flagsOf(program);
    const n = vm.heap.strLen(s);
    var start: u32 = 0;
    const li_key = try lastIndexKey(vm);
    // ECMA-262 22.2.7.2 reads and converts `lastIndex` before it looks at the flags.
    const li = try position(vm, try vm_mod.getProp(vm, r, li_key));
    if (flags.global or flags.sticky) {
        if (li > @as(f64, @floatFromInt(n))) {
            try vm_mod.setProp(vm, r, li_key, num(0));
            return .null;
        }
        start = @intFromFloat(@max(0, li));
    }
    const groups = regexp.groupCount(program) + 1;
    var caps_buf: [512]i32 = undefined;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    const caps = caps_buf[0 .. groups * 2];
    if (!try run(vm, r, s, start, caps)) {
        if (flags.global or flags.sticky) try vm_mod.setProp(vm, r, li_key, num(0));
        return .null;
    }
    const result = try matchArray(vm, program, s, caps);
    if (flags.global or flags.sticky) try vm_mod.setProp(vm, r, li_key, num(@floatFromInt(caps[1])));
    return result;
}

fn matchArray(vm: *Vm, program: []const u8, s: u32, caps: []const i32) Error!Value {
    const groups: u32 = @intCast(caps.len / 2);
    const a = try vm.newArray(groups);
    var i: u32 = 0;
    while (i < groups) : (i += 1) {
        const lo = caps[i * 2];
        const hi = caps[i * 2 + 1];
        const v: Value = if (lo < 0) .undefined else Value.string(try vm.heap.substring(s, @intCast(lo), @intCast(hi)));
        vm.elementsMut(a)[i] = v;
    }
    try vm_mod.setOwn(vm, a, try vm.key("index"), num(@floatFromInt(caps[0])), 0);
    try vm_mod.setOwn(vm, a, try vm.key("input"), Value.string(s), 0);
    var named: Value = .undefined;
    i = 1;
    while (i < groups) : (i += 1) {
        const name = regexp.groupName(programOf2(program), i) orelse continue;
        if (named == .undefined) named = try vm.newObject(0, .plain);
        try setGroup(vm, named, name, vm.elements(a)[i]);
    }
    try vm_mod.setOwn(vm, a, try vm.key("groups"), named, 0);
    if (regexp.flagsOf(program).has_indices) try setIndices(vm, program, a, caps);
    return a;
}

/// Sets group `name` of `named` to `v`. Of groups that share a name in separate alternatives,
/// the one that took part gives the value, so an undefined capture keeps an earlier one
/// (ECMA-262 22.2.7.6, step 33).
fn setGroup(vm: *Vm, named: Value, name: []const u8, v: Value) Error!void {
    assert(named.isObject());
    const k = try vm.heap.utf8(name);
    if (v == .undefined and vm_mod.findOwn(vm, named.payload(), k) != null) return;
    try vm_mod.setOwn(vm, named, k, v, 0);
}

/// The `indices` of a match under the `d` flag: each capture's `[start, end]`, or undefined
/// for one that did not take part, with the named groups' pairs in `groups` (ECMA-262,
/// 22.2.7.8, MakeMatchIndicesIndexPairArray).
fn setIndices(vm: *Vm, program: []const u8, a: Value, caps: []const i32) Error!void {
    const groups: u32 = @intCast(caps.len / 2);
    assert(groups >= 1);
    const indices = try vm.newArray(groups);
    var i: u32 = 0;
    while (i < groups) : (i += 1) {
        const lo = caps[i * 2];
        if (lo < 0) {
            vm.elementsMut(indices)[i] = .undefined;
            continue;
        }
        const pair = try vm.newArray(2);
        vm.elementsMut(pair)[0] = num(@floatFromInt(lo));
        vm.elementsMut(pair)[1] = num(@floatFromInt(caps[i * 2 + 1]));
        vm.elementsMut(indices)[i] = pair;
    }
    var named: Value = .undefined;
    i = 1;
    while (i < groups) : (i += 1) {
        const name = regexp.groupName(program, i) orelse continue;
        if (named == .undefined) named = try vm.newObject(0, .plain);
        try setGroup(vm, named, name, vm.elements(indices)[i]);
    }
    try vm_mod.setOwn(vm, indices, try vm.key("groups"), named, 0);
    try vm_mod.setOwn(vm, a, try vm.key("indices"), indices, 0);
}

fn programOf2(program: []const u8) []const u8 {
    return program;
}

fn exec(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const r = try thisRegExp(vm, this);
    const s = try vm_mod.toStr(vm, arg(args, 0));
    return execRaw(vm, r, s);
}

fn testFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const r = try exec(vm, this, args);
    return Value.boolean(r != .null);
}

/// The pattern argument as a RegExp, compiling a string with `flags` as `match` does.
fn asRegExp(vm: *Vm, pattern: Value, flags: []const u8) Error!Value {
    if (pattern.isObject() and vm.obj(pattern).class == .regexp) return pattern;
    const source = if (pattern == .undefined) try vm.key("(?:)") else try vm_mod.toStr(vm, pattern);
    return compileRegExp(vm, source, try vm.key(flags));
}

fn match(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const r = try asRegExp(vm, arg(args, 0), "");
    const flags = regexp.flagsOf(programOf(vm, r));
    if (!flags.global) return execRaw(vm, r, s);
    // Only the text of each match survives, so no match array is necessary.
    const groups = regexp.groupCount(programOf(vm, r)) + 1;
    var caps_buf: [512]i32 = undefined;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    const caps = caps_buf[0 .. groups * 2];
    const out = try vm.newArray(0);
    const n = vm.heap.strLen(s);
    var start: u32 = 0;
    while (start <= n) {
        if (!try run(vm, r, s, start, caps)) break;
        const lo: u32 = @intCast(caps[0]);
        const hi: u32 = @intCast(caps[1]);
        try vm.arrayPush(out, Value.string(try vm.heap.substring(s, lo, hi)));
        start = if (hi == lo) advance(vm, s, hi, flags) else hi;
    }
    try vm_mod.setProp(vm, r, try lastIndexKey(vm), num(0));
    if (vm.obj(out).b == 0) return .null;
    return out;
}

/// The index after an empty match at `i`: past a whole surrogate pair under the `u` or `v`
/// flag, as ECMA-262's AdvanceStringIndex says, where one code unit would land inside the pair
/// and the matcher would align back to the same match.
fn advance(vm: *Vm, s: u32, i: u32, flags: regexp.Flags) u32 {
    const n = vm.heap.strLen(s);
    assert(i <= n);
    if (!flags.unicode and !flags.unicode_sets) return i + 1;
    if (i + 1 >= n) return i + 1;
    const hi = vm.heap.unit(s, i);
    const lo = vm.heap.unit(s, i + 1);
    if (hi >= 0xD800 and hi <= 0xDBFF and lo >= 0xDC00 and lo <= 0xDFFF) return i + 2;
    return i + 1;
}

/// Every match of `r` in `s` from index 0, as match arrays, stepping past empty matches.
/// Every match of `r` in `s` from code unit `from`. `match` and `replace` reset `r.lastIndex`
/// after, and `matchAll` leaves it, since it runs on a copy (ECMA-262, 22.1.3.14).
fn allMatches(vm: *Vm, r: Value, s: u32, from: u32, reset: bool) Error!Value {
    const program = programOf(vm, r);
    const groups = regexp.groupCount(program) + 1;
    var caps_buf: [512]i32 = undefined;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    const caps = caps_buf[0 .. groups * 2];
    const out = try vm.newArray(0);
    const n = vm.heap.strLen(s);
    var start: u32 = from;
    while (start <= n) {
        if (!try run(vm, r, s, start, caps)) break;
        try vm.arrayPush(out, try matchArray(vm, programOf(vm, r), s, caps));
        const end: u32 = @intCast(caps[1]);
        const empty = end == @as(u32, @intCast(caps[0]));
        start = if (empty) advance(vm, s, end, regexp.flagsOf(programOf(vm, r))) else end;
    }
    if (reset) try vm_mod.setProp(vm, r, try lastIndexKey(vm), num(0));
    return out;
}

fn matchAll(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const pattern = arg(args, 0);
    if (pattern.isObject() and vm.obj(pattern).class == .regexp and !regexp.flagsOf(programOf(vm, pattern)).global) {
        return vm.throwType("matchAll must be called with a global RegExp", .{});
    }
    const r = try asRegExp(vm, pattern, "g");
    const li = try position(vm, try vm_mod.getProp(vm, r, try lastIndexKey(vm)));
    const from: u32 = @intFromFloat(@max(0, @min(li, @as(f64, @floatFromInt(vm.heap.strLen(s) + 1)))));
    return iter.newIter(vm, try allMatches(vm, r, s, from, false), 1);
}

fn search(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const r = try asRegExp(vm, arg(args, 0), "");
    const program = programOf(vm, r);
    var caps_buf: [512]i32 = undefined;
    const groups = regexp.groupCount(program) + 1;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    if (!try run(vm, r, s, 0, caps_buf[0 .. groups * 2])) return num(-1);
    return num(@floatFromInt(caps_buf[0]));
}

fn split(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisString(vm, this);
    const sep = arg(args, 0);
    const limit_v = arg(args, 1);
    const limit: u32 = if (limit_v == .undefined) std.math.maxInt(u32) else number.toUint32(try vm_mod.toNumber(vm, limit_v));
    const out = try vm.newArray(0);
    if (limit == 0) return out;
    if (sep == .undefined) {
        try vm.arrayPush(out, Value.string(s));
        return out;
    }
    if (sep.isObject() and vm.obj(sep).class == .regexp) return splitRegExp(vm, s, sep, limit, out);
    const d = try vm_mod.toStr(vm, sep);
    const n = vm.heap.strLen(s);
    const m = vm.heap.strLen(d);
    if (m == 0) {
        var i: u32 = 0;
        while (i < n and vm.obj(out).b < limit) : (i += 1) try vm.arrayPush(out, try vm_mod.stringAt(vm, s, i));
        return out;
    }
    if (vectors and m == 1 and n >= lanes and n < vm_mod.max_elements and limit > n and
        !vm.heap.strWide(s) and !vm.heap.strWide(d))
    {
        const joined = vm.joined;
        const parts = if (joined.epoch == vm.collections and joined.source == s)
            vm.elements(Value.object(joined.array))
        else
            &.{};
        return splitByte(vm, vm.heap.narrow(s), vm.heap.narrow(d)[0], out, parts);
    }
    var from: u32 = 0;
    while (find(vm, s, d, from)) |i| {
        if (vm.obj(out).b >= limit) return out;
        try vm.arrayPush(out, Value.string(try vm.heap.substring(s, from, i)));
        from = i + m;
    }
    if (vm.obj(out).b < limit) try vm.arrayPush(out, Value.string(try vm.heap.substring(s, from, n)));
    return out;
}

/// A single-byte separator never overlaps itself. Count it to reserve the entire array,
/// then cut all pieces in each vector before advancing to the next one.
fn splitByte(vm: *Vm, bytes: []const u8, sep: u8, out: Value, parts: []const Value) Error!Value {
    assert(bytes.len >= lanes);
    assert(bytes.len < vm_mod.max_elements);
    const count: u32 = @intCast(std.mem.countScalar(u8, bytes, sep) + 1);
    try vm.reserve(out, count);
    var from: u32 = 0;
    var pos: u32 = 0;
    while (pos + lanes <= bytes.len) : (pos += lanes) {
        const block: Bytes = bytes[pos..][0..lanes].*;
        var mask: Mask = @bitCast(block == @as(Bytes, @splat(sep)));
        while (mask != 0) : (mask &= mask - 1) {
            const end = pos + @ctz(mask);
            const part = bytes[from..end];
            const i = vm.obj(out).b;
            const candidate = if (i < parts.len) parts[i] else Value.undefined;
            const reuse = candidate.isString() and !vm.heap.strWide(candidate.payload()) and
                std.mem.eql(u8, vm.heap.narrow(candidate.payload()), part);
            try vm.arrayPush(out, if (reuse) candidate else Value.string(try vm.heap.latin1(part)));
            from = end + 1;
        }
    }
    while (pos < bytes.len) : (pos += 1) {
        if (bytes[pos] != sep) continue;
        try vm.arrayPush(out, Value.string(try vm.heap.latin1(bytes[from..pos])));
        from = pos + 1;
    }
    try vm.arrayPush(out, Value.string(try vm.heap.latin1(bytes[from..])));
    assert(vm.obj(out).b == count);
    return out;
}

fn splitRegExp(vm: *Vm, s: u32, r: Value, limit: u32, out: Value) Error!Value {
    const program = programOf(vm, r);
    const groups = regexp.groupCount(program) + 1;
    var caps_buf: [512]i32 = undefined;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    const caps = caps_buf[0 .. groups * 2];
    const n = vm.heap.strLen(s);
    const flags = regexp.flagsOf(program);
    if (n == 0) {
        if (!try run(vm, r, s, 0, caps)) try vm.arrayPush(out, Value.string(s));
        return out;
    }
    var p: u32 = 0;
    var q: u32 = 0;
    while (q < n) {
        if (!try run(vm, r, s, q, caps)) break;
        const e: u32 = @intCast(caps[1]);
        const mstart: u32 = @intCast(caps[0]);
        if (e == mstart and mstart == q and e == p) {
            q = advance(vm, s, q, flags);
            continue;
        }
        if (mstart >= n) break;
        if (e == p) {
            q = advance(vm, s, mstart, flags);
            continue;
        }
        try vm.arrayPush(out, Value.string(try vm.heap.substring(s, p, mstart)));
        if (vm.obj(out).b >= limit) return out;
        var g: u32 = 1;
        while (g < groups) : (g += 1) {
            const lo = caps[g * 2];
            try vm.arrayPush(out, if (lo < 0) .undefined else Value.string(try vm.heap.substring(s, @intCast(lo), @intCast(caps[g * 2 + 1]))));
            if (vm.obj(out).b >= limit) return out;
        }
        p = e;
        q = if (e == mstart) advance(vm, s, e, flags) else e;
    }
    try vm.arrayPush(out, Value.string(try vm.heap.substring(s, p, n)));
    return out;
}

/// `__intrinsics.regexpKind(v)`: 0 for a value that is no RegExp object, 2 for one whose
/// prototype is the realm's `RegExp.prototype` and whose sole own property is a writable
/// number `lastIndex`, and 1 for any other.
fn regexpKind(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (!v.isObject() or vm.obj(v).class != .regexp) return num(0);
    const o = vm.obj(v);
    assert(o.class == .regexp);
    if (o.proto != vm.realm.regexp or o.count != 1) return num(1);
    const p = vm_mod.props(vm, v.payload())[0];
    const plain = p.flags & (vm_mod.prop_readonly | vm_mod.prop_accessor | vm_mod.prop_private) == 0;
    if (!plain or !p.value.isNumber()) return num(1);
    if (!vm.heap.strEql(p.key, try lastIndexKey(vm))) return num(1);
    return num(2);
}

/// `__intrinsics.regexpOriginal(r)`: RegExp `r`'s [[OriginalSource]] and [[OriginalFlags]],
/// as an array of two strings.
fn regexpOriginal(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const r = arg(args, 0);
    if (!r.isObject() or vm.obj(r).class != .regexp) return vm.throwType("not a RegExp", .{});
    const out = try vm.newArray(2);
    const o = vm.obj(r);
    vm.elementsMut(out)[0..2].* = .{ o.value, Value.string(o.b) };
    assert(vm.obj(out).b == 2);
    return out;
}

/// `__intrinsics.replaceArgs(m, s)`: the arguments of a replacement function for match array
/// `m` of string `s`: the match and its captures, its index, `s`, and its groups if any
/// (ECMA-262 22.1.3.19.1).
fn replaceArgs(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const m = arg(args, 0);
    if (!m.isObject() or vm.obj(m).class != .array) return vm.throwType("not an array", .{});
    const index = try vm_mod.getProp(vm, m, try vm.key("index"));
    const groups = try vm_mod.getProp(vm, m, try vm.key("groups"));
    const n = vm.obj(m).b;
    const extra: u32 = if (groups == .undefined) 2 else 3;
    const out = try vm.newArray(n + extra);
    const elems = vm.elementsMut(out);
    @memcpy(elems[0..n], vm.elements(m)[0..n]);
    elems[n] = index;
    elems[n + 1] = arg(args, 1);
    if (extra == 3) elems[n + 2] = groups;
    assert(vm.obj(out).b == n + extra);
    return out;
}

/// `__intrinsics.propGuard(o)`: an array of the key, flags, and value of each own property of
/// `o`, with an accessor's getter and setter in place of its value. `guardHolds` compares a
/// later state with it, so a builtin can tell that nothing replaced the methods it relies on.
fn propGuard(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const o = arg(args, 0);
    if (!o.isObject()) return vm.throwType("not an object", .{});
    const count: u32 = @intCast(vm_mod.props(vm, o.payload()).len);
    const out = try vm.newArray(count * 4);
    assert(vm.obj(out).b == count * 4);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const p = vm_mod.props(vm, o.payload())[i];
        const slot = guardSlot(vm, p);
        vm.elementsMut(out)[i * 4 ..][0..4].* = .{ Value.string(p.key), num(@floatFromInt(p.flags)), slot[0], slot[1] };
    }
    return out;
}

/// A property's value and `undefined`, or an accessor's getter and setter.
fn guardSlot(vm: *Vm, p: heap_mod.Prop) [2]Value {
    if (p.flags & vm_mod.prop_accessor == 0) return .{ p.value, .undefined };
    const acc = vm.obj(p.value);
    assert(acc.class == .accessor);
    return .{ acc.value, if (acc.a == 0) .undefined else Value.object(acc.a) };
}

/// `__intrinsics.guardHolds(o, guard)`: whether the own properties of `o` are those that
/// `propGuard` recorded, with the same flags and values.
fn guardHolds(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const o = arg(args, 0);
    const guard = arg(args, 1);
    assert(o.isObject());
    assert(guard.isObject());
    assert(vm.obj(guard).class == .array);
    const ps = vm_mod.props(vm, o.payload());
    if (vm.obj(guard).b != ps.len * 4) return Value.boolean(false);
    const g = vm.elements(guard);
    for (ps, 0..) |p, i| {
        if (!guardEntryHolds(vm, g[i * 4 ..][0..4], p)) return guardMoved(vm, guard, ps);
    }
    return Value.boolean(true);
}

fn guardEntryHolds(vm: *Vm, entry: *const [4]Value, p: heap_mod.Prop) bool {
    const slot = guardSlot(vm, p);
    if (entry[0].payload() != p.key) return false;
    if (entry[1].asNumber() != @as(f64, @floatFromInt(p.flags))) return false;
    return entry[2] == slot[0] and entry[3] == slot[1];
}

/// `guardHolds` once the properties differ from the guard in order: `order.apply` moves the
/// realm's properties into the recorded order after `builtins.js` takes its guards. The same
/// set of properties holds the guard, which then takes their order, so the next check runs
/// in order again.
fn guardMoved(vm: *Vm, guard: Value, ps: []const heap_mod.Prop) Value {
    const g = vm.elementsMut(guard);
    assert(g.len == ps.len * 4);
    for (ps) |p| {
        var j: u32 = 0;
        while (j < ps.len and !guardEntryHolds(vm, g[j * 4 ..][0..4], p)) j += 1;
        if (j == ps.len) return Value.boolean(false);
    }
    // Keys are distinct, so a match for each property is a permutation of the guard.
    for (ps, 0..) |p, i| {
        const slot = guardSlot(vm, p);
        const flags = num(@floatFromInt(p.flags));
        g[i * 4 ..][0..4].* = .{ Value.string(p.key), flags, slot[0], slot[1] };
    }
    return Value.boolean(true);
}

/// `__intrinsics.matches(string, pattern, all)`: the matches `replace` and `replaceAll` act
/// on, as match arrays. A string pattern matches literally.
fn matchesNative(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const pattern = arg(args, 1);
    const all = vm_mod.toBool(vm, arg(args, 2));
    if (pattern.isObject() and vm.obj(pattern).class == .regexp) {
        const flags = regexp.flagsOf(programOf(vm, pattern));
        if (all and !flags.global) return vm.throwType("replaceAll must be called with a global RegExp", .{});
        if (flags.global) return allMatches(vm, pattern, s, 0, true);
        const out = try vm.newArray(0);
        const m = try execRaw(vm, pattern, s);
        if (m != .null) try vm.arrayPush(out, m);
        return out;
    }
    const needle = try vm_mod.toStr(vm, pattern);
    const out = try vm.newArray(0);
    const m = vm.heap.strLen(needle);
    var from: u32 = 0;
    while (find(vm, s, needle, from)) |i| {
        const a = try vm.newArray(1);
        vm.elementsMut(a)[0] = Value.string(needle);
        try vm_mod.setOwn(vm, a, try vm.key("index"), num(@floatFromInt(i)), 0);
        try vm_mod.setOwn(vm, a, try vm.key("input"), Value.string(s), 0);
        try vm_mod.setOwn(vm, a, try vm.key("groups"), .undefined, 0);
        try vm.arrayPush(out, a);
        if (!all) break;
        from = i + @max(m, 1);
        if (m == 0 and i >= vm.heap.strLen(s)) break;
        if (from > vm.heap.strLen(s)) break;
    }
    return out;
}

/// `__intrinsics.replace(string, pattern, replacement, all)` with a replacement string, which
/// expands `$$`, `$&`, `` $` ``, `$'`, `$n`, `$nn`, and `$<name>`.
fn replaceNative(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const pattern = arg(args, 1);
    if (pattern.isObject() and vm.obj(pattern).class == .regexp and
        regexp.flagsOf(programOf(vm, pattern)).global)
    {
        const s = try vm_mod.toStr(vm, arg(args, 0));
        const rep = try vm_mod.toStr(vm, arg(args, 2));
        const dollar = find(vm, rep, try vm.key("$"), 0);
        if (dollar == null) return replaceSpans(vm, pattern, s, rep, &.{});
        if (speed) {
            const groups = regexp.groupCount(programOf(vm, pattern)) + 1;
            var refs: [32]Reference = undefined;
            if (references(vm, rep, groups, dollar.?, &refs)) |plan| {
                return replaceSpans(vm, pattern, s, rep, plan);
            }
        }
    }
    const list = try matchesNative(vm, this, &.{ arg(args, 0), arg(args, 1), arg(args, 3) });
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const rep = try vm_mod.toStr(vm, arg(args, 2));
    const count = vm.obj(list).b;
    // Each match's start, length, and expansion first, then one result string: building it by
    // concatenation copied every prefix, which a native cannot collect. No collection runs
    // inside a native, so the offsets stay valid until the copy.
    const plan_cell = try vm.heap.rawCell(.bytes, @max(count, 1) * 12);
    const literal = find(vm, rep, try vm.key("$"), 0) == null;
    var total: u64 = vm.heap.strLen(s);
    var is_wide = vm.heap.strWide(s);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const m = vm.elements(list)[i];
        const idx: u32 = @intFromFloat((try vm_mod.getProp(vm, m, try vm.key("index"))).asNumber());
        const len = vm.heap.strLen(vm.elements(m)[0].payload());
        const piece = if (literal) rep else try expand(vm, rep, s, m, idx, len);
        vm.heap.rawMut(u32, plan_cell)[i * 3 ..][0..3].* = .{ idx, len, piece };
        total = total - len + vm.heap.strLen(piece);
        is_wide = is_wide or vm.heap.strWide(piece);
    }
    if (total > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "invalid string length");
    const out = try vm.heap.newString(@intCast(total), is_wide);
    var to: u32 = 0;
    var last: u32 = 0;
    i = 0;
    while (i < count) : (i += 1) {
        const step = vm.heap.raw(u32, plan_cell)[i * 3 ..][0..3].*;
        assert(step[0] >= last);
        vm.heap.copyUnits(out, to, s, last, step[0] - last);
        to += step[0] - last;
        vm.heap.copyUnits(out, to, step[2], 0, vm.heap.strLen(step[2]));
        to += vm.heap.strLen(step[2]);
        last = step[0] + step[1];
    }
    vm.heap.copyUnits(out, to, s, last, vm.heap.strLen(s) - last);
    assert(to + vm.heap.strLen(s) - last == total);
    return Value.string(out);
}

const Reference = struct { at: u32, after: u32, group: u32 };

/// Parse a numbered capture once. A second digit belongs to the reference only when
/// that group exists. `$01` names the first group but `$0` stays literal.
fn numbered(vm: *Vm, rep: u32, groups: u32, pos: u32) ?Reference {
    assert(groups >= 1);
    assert(pos + 1 < vm.heap.strLen(rep));
    var g: u32 = vm.heap.unit(rep, pos + 1) -% '0';
    if (g > 9) return null;
    var after = pos + 2;
    if (after < vm.heap.strLen(rep)) {
        const d = vm.heap.unit(rep, after) -% '0';
        if (d <= 9 and g * 10 + d < groups) {
            g = g * 10 + d;
            after += 1;
        }
    }
    if (g == 0 or g >= groups) return null;
    return .{ .at = pos, .after = after, .group = g };
}

/// Return the references in `buf` for a template of literals, `$&` and numbered captures.
/// Other substitutions and templates that outgrow the buffer use `expand`.
fn references(vm: *Vm, rep: u32, groups: u32, first: u32, buf: []Reference) ?[]const Reference {
    assert(vm.heap.unit(rep, first) == '$');
    const n = vm.heap.strLen(rep);
    var count: u32 = 0;
    var pos = first;
    while (pos + 1 < n) {
        if (vm.heap.unit(rep, pos) != '$') {
            pos += 1;
            continue;
        }
        if (count == buf.len) return null;
        buf[count] = if (vm.heap.unit(rep, pos + 1) == '&')
            .{ .at = pos, .after = pos + 2, .group = 0 }
        else
            numbered(vm, rep, groups, pos) orelse return null;
        pos = buf[count].after;
        assert(pos <= n);
        count += 1;
    }
    return buf[0..count];
}

const Span = struct { from: u32, len: u32 };

// A leading sentinel distinguishes a reference to group zero from no reference.
fn spanKey(refs: []const Reference, n: u32, budget: u64) u64 {
    if (!speed or refs.len >= 8 or n < 1024 or budget == std.math.maxInt(u64)) return 0;
    var key: u64 = 1;
    for (refs) |ref| key = (key << 8) | ref.group;
    return key;
}

/// Keep only the match and its referenced spans, then write the result once.
fn replaceSpans(vm: *Vm, r: Value, s: u32, rep: u32, refs: []const Reference) Error!Value {
    const program = programOf(vm, r);
    const flags = regexp.flagsOf(program);
    assert(flags.global);
    const groups = regexp.groupCount(program) + 1;
    var caps_buf: [512]i32 = undefined;
    if (groups * 2 > caps_buf.len) return vm.throwError(vm.realm.range_error, "too many captures");
    const caps = caps_buf[0 .. groups * 2];
    var literal = vm.heap.strLen(rep);
    for (refs) |ref| literal -= ref.after - ref.at;
    const stride: u32 = @intCast(1 + refs.len);
    const n = vm.heap.strLen(s);
    const budget = vm.fuel +| vm.fuel_overdraft;
    const key = spanKey(refs, n, budget);
    if (key != 0) {
        for (&vm.matches) |*m| {
            if (m.epoch != vm.collections or m.program != vm.obj(r).a or m.groups != key) continue;
            if (m.steps > budget or !sameSubject(vm, s, m.subject)) continue;
            chargeMatch(vm, m.steps);
            const total = m.units + @as(u64, literal) * (m.used / stride);
            const spans = vm.heap.raw(Span, m.spans)[0..m.used];
            return finishSpans(vm, r, s, rep, refs, spans, total);
        }
    }
    var cell = try vm.heap.rawCell(.bytes, 64 * @sizeOf(Span));
    var spans = vm.heap.rawMut(Span, cell);
    var used: u32 = 0;
    var total: u64 = n;
    var start: u32 = 0;
    while (start <= n) {
        if (!try run(vm, r, s, start, caps)) break;
        const lo: u32 = @intCast(caps[0]);
        const hi: u32 = @intCast(caps[1]);
        // No collection runs inside a native, so the spans stay valid until the copy.
        if (used + stride > spans.len) {
            const bytes = std.math.mul(u32, @intCast(spans.len), 2 * @sizeOf(Span)) catch
                return error.NeedGc;
            cell = try vm.heap.rawCell(.bytes, bytes);
            const grown = vm.heap.rawMut(Span, cell);
            @memcpy(grown[0..used], spans[0..used]);
            spans = grown;
        }
        spans[used] = .{ .from = lo, .len = hi - lo };
        total -= hi - lo;
        for (refs, spans[used + 1 ..][0..refs.len]) |ref, *span| {
            const pair = caps[ref.group * 2 ..][0..2];
            span.* = if (pair[0] < 0) .{ .from = 0, .len = 0 } else .{
                .from = @intCast(pair[0]),
                .len = @intCast(pair[1] - pair[0]),
            };
            total += span.len;
        }
        used += stride;
        start = if (hi == lo) advance(vm, s, hi, flags) else hi;
    }
    if (speed and key != 0) {
        vm.matches[vm.next_match] = .{
            .epoch = vm.collections,
            .program = vm.obj(r).a,
            .subject = s,
            .spans = cell,
            .used = used,
            .groups = key,
            .units = total,
            .steps = budget - vm.fuel - vm.fuel_overdraft,
        };
        vm.next_match +%= 1;
    }
    return finishSpans(vm, r, s, rep, refs, spans[0..used], total + @as(u64, literal) * (used / stride));
}

// The narrow and wide matchers can charge different fuel for the same characters.
fn sameSubject(vm: *Vm, s: u32, other: u32) bool {
    if (s == other) return true;
    const wide = vm.heap.strWide(s);
    if (wide != vm.heap.strWide(other)) return false;
    if (wide) return std.mem.eql(u16, vm.heap.wideUnits(s), vm.heap.wideUnits(other));
    return std.mem.eql(u8, vm.heap.narrow(s), vm.heap.narrow(other));
}

fn finishSpans(vm: *Vm, r: Value, s: u32, rep: u32, refs: []const Reference, spans: []const Span, total: u64) Error!Value {
    try vm_mod.setProp(vm, r, try lastIndexKey(vm), num(0));
    if (total > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "invalid string length");
    const out = try vm.heap.stringBuffer(@intCast(total), vm.heap.strWide(s) or vm.heap.strWide(rep));
    writeSpans(vm, s, rep, refs, spans, out);
    return Value.string(out);
}

fn writeSpans(
    vm: *Vm,
    s: u32,
    rep: u32,
    refs: []const Reference,
    spans: []const Span,
    out: u32,
) void {
    const rep_len = vm.heap.strLen(rep);
    if (speed and vm.heap.strWide(s) and rep_len <= 128) {
        // Widen each literal once for a wide subject, rather than once per match.
        var buf: [128]u16 = undefined;
        const template = if (vm.heap.strWide(rep)) vm.heap.wideUnits(rep) else blk: {
            for (vm.heap.narrow(rep), 0..) |b, j| buf[j] = b;
            break :blk buf[0..rep_len];
        };
        return writeWide(vm.heap.wideUnitsMut(out), vm.heap.wideUnits(s), template, refs, spans);
    }
    var to: u32 = 0;
    var last: u32 = 0;
    var i: u32 = 0;
    while (i < spans.len) {
        const match_span = spans[i];
        assert(match_span.from >= last);
        vm.heap.copyUnits(out, to, s, last, match_span.from - last);
        to += match_span.from - last;
        last = match_span.from + match_span.len;
        i += 1;
        var lit: u32 = 0;
        for (refs) |ref| {
            vm.heap.copyUnits(out, to, rep, lit, ref.at - lit);
            to += ref.at - lit;
            vm.heap.copyUnits(out, to, s, spans[i].from, spans[i].len);
            to += spans[i].len;
            i += 1;
            lit = ref.after;
        }
        vm.heap.copyUnits(out, to, rep, lit, rep_len - lit);
        to += rep_len - lit;
    }
    const tail = vm.heap.strLen(s) - last;
    vm.heap.copyUnits(out, to, s, last, tail);
    assert(to + tail == vm.heap.strLen(out));
}

fn writeWide(out: []u16, s: []const u16, rep: []const u16, refs: []const Reference, spans: []const Span) void {
    var dst = out;
    var last: u32 = 0;
    var i: u32 = 0;
    while (i < spans.len) {
        const m = spans[i];
        assert(last <= m.from);
        const prefix = s[last..m.from];
        @memcpy(dst[0..prefix.len], prefix);
        dst = dst[prefix.len..];
        last = m.from + m.len;
        i += 1;
        var lit: u32 = 0;
        for (refs) |ref| {
            const part = rep[lit..ref.at];
            @memcpy(dst[0..part.len], part);
            const span = spans[i];
            @memcpy(dst[part.len..][0..span.len], s[span.from..][0..span.len]);
            dst = dst[part.len + span.len ..];
            lit = ref.after;
            i += 1;
        }
        const suffix = rep[lit..];
        @memcpy(dst[0..suffix.len], suffix);
        dst = dst[suffix.len..];
    }
    assert(dst.len == s.len - last);
    @memcpy(dst, s[last..]);
}

fn expand(vm: *Vm, rep: u32, s: u32, m: Value, idx: u32, len: u32) Error!u32 {
    const n = vm.heap.strLen(rep);
    var out = try vm.key("");
    var i: u32 = 0;
    var lit: u32 = 0;
    const groups = vm.obj(m).b;
    while (i < n) : (i += 1) {
        if (vm.heap.unit(rep, i) != '$' or i + 1 >= n) continue;
        const c = vm.heap.unit(rep, i + 1);
        var piece: ?u32 = null;
        var skip: u32 = 2;
        if (c == '$') piece = try vm.key("$") else if (c == '&') piece = try vm.heap.substring(s, idx, idx + len) else if (c == '`') piece = try vm.heap.substring(s, 0, idx) else if (c == '\'') piece = try vm.heap.substring(s, @min(idx + len, vm.heap.strLen(s)), vm.heap.strLen(s)) else if (c >= '0' and c <= '9') {
            if (numbered(vm, rep, groups, i)) |ref| {
                skip = ref.after - i;
                const v = vm.elements(m)[ref.group];
                piece = if (v == .undefined) try vm.key("") else v.payload();
            }
        } else if (c == '<') {
            const named = try vm_mod.getProp(vm, m, try vm.key("groups"));
            var close = i + 2;
            while (close < n and vm.heap.unit(rep, close) != '>') close += 1;
            if (named != .undefined and close < n) {
                const name = try vm.heap.substring(rep, i + 2, close);
                const v = try vm_mod.getProp(vm, named, name);
                piece = if (v == .undefined) try vm.key("") else try vm_mod.toStr(vm, v);
                skip = close - i + 1;
            }
        }
        if (piece) |p| {
            out = try vm.heap.concat(out, try vm.heap.substring(rep, lit, i));
            out = try vm.heap.concat(out, p);
            i += skip - 1;
            lit = i + 1;
        }
    }
    out = try vm.heap.concat(out, try vm.heap.substring(rep, lit, n));
    return out;
}
