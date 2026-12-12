//! `encodeURI`, `encodeURIComponent`, `decodeURI`, `decodeURIComponent`, `escape`, and
//! `unescape`, ported from quickjs-ng (`js_global_encodeURI`, `js_global_decodeURI`,
//! `js_global_escape`, and `js_global_unescape` in `vendor/quickjs-ng/quickjs.c`) with its
//! URIError texts. Each runs its transform twice over the input: once to measure the result,
//! then into a string of that length, so it allocates once.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "encodeURI", .len = 1, .f = encodeFn(false) },
    .{ .path = "encodeURIComponent", .len = 1, .f = encodeFn(true) },
    .{ .path = "decodeURI", .len = 1, .f = decodeFn(false) },
    .{ .path = "decodeURIComponent", .len = 1, .f = decodeFn(true) },
    .{ .path = "escape", .len = 1, .f = escape },
    .{ .path = "unescape", .len = 1, .f = unescape },
};

/// Where a transform writes: nothing while it measures, else the string `at`.
const Out = struct {
    vm: *Vm,
    at: u32 = 0,
    len: u32 = 0,
    wide: bool = false,

    fn unit(out: *Out, u: u16) void {
        if (out.at != 0) {
            if (out.vm.heap.strWide(out.at)) {
                out.vm.heap.wideUnits(out.at)[out.len] = u;
            } else out.vm.heap.narrow(out.at)[out.len] = @intCast(u);
        }
        out.len += 1;
        out.wide = out.wide or u >= 0x100;
    }

    /// Writes code point `c`, as a surrogate pair past U+FFFF.
    fn codePoint(out: *Out, c: u21) void {
        if (c < 0x10000) return out.unit(@intCast(c));
        const v = c - 0x10000;
        out.unit(@intCast(0xD800 + (v >> 10)));
        out.unit(@intCast(0xDC00 + (v & 0x3FF)));
    }

    /// `%XX`, or `%uXXXX` for a unit past 0xFF, as `encodeURI_hex` writes it.
    fn hex(out: *Out, c: u32) void {
        const digits = "0123456789ABCDEF";
        assert(c <= 0xFFFF);
        out.unit('%');
        if (c >= 256) {
            out.unit('u');
            out.unit(digits[(c >> 12) & 15]);
            out.unit(digits[(c >> 8) & 15]);
        }
        out.unit(digits[(c >> 4) & 15]);
        out.unit(digits[c & 15]);
    }
};

const Transform = *const fn (out: *Out, s: u32, component: bool) Error!void;

/// Runs `f` to measure, allocates the result, and runs it again to fill it. A collection
/// runs the whole native again, so `s` stays valid between the passes.
fn apply(vm: *Vm, value: Value, component: bool, f: Transform) Error!Value {
    const s = try vm_mod.toStr(vm, value);
    var measure: Out = .{ .vm = vm };
    try f(&measure, s, component);
    const at = try vm.heap.newString(measure.len, measure.wide);
    var out: Out = .{ .vm = vm, .at = at };
    try f(&out, s, component);
    assert(out.len == measure.len);
    return Value.string(at);
}

fn encodeFn(comptime component: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            return apply(vm, arg(args, 0), component, encode);
        }
    }.f;
}

fn decodeFn(comptime component: bool) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            return apply(vm, arg(args, 0), component, decode);
        }
    }.f;
}

fn escape(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return apply(vm, arg(args, 0), false, escapeInto);
}

fn unescape(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return apply(vm, arg(args, 0), false, unescapeInto);
}

fn uriError(vm: *Vm, message: []const u8) Error {
    return vm.throwError(vm.realm.uri_error, message);
}

fn isReserved(c: u32) bool {
    return c < 0x100 and std.mem.indexOfScalar(u8, ";/?:@&=+$,#", @intCast(c)) != null;
}

fn isUriUnescaped(c: u32, component: bool) bool {
    if (c >= 0x100) return false;
    const b: u8 = @intCast(c);
    if (std.ascii.isAlphanumeric(b)) return true;
    if (std.mem.indexOfScalar(u8, "-_.!~*'()", b) != null) return true;
    return !component and isReserved(c);
}

fn isUnescaped(c: u32) bool {
    if (c >= 0x100) return false;
    const b: u8 = @intCast(c);
    return std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "@*_+-./", b) != null;
}

fn encode(out: *Out, s: u32, component: bool) Error!void {
    const vm = out.vm;
    const n = vm.heap.strLen(s);
    var k: u32 = 0;
    while (k < n) {
        var c: u32 = vm.heap.unit(s, k);
        k += 1;
        if (isUriUnescaped(c, component)) {
            out.unit(@intCast(c));
            continue;
        }
        if (c >= 0xDC00 and c < 0xE000) return uriError(vm, "invalid character");
        if (c >= 0xD800 and c < 0xDC00) {
            if (k >= n) return uriError(vm, "expecting surrogate pair");
            const c1 = vm.heap.unit(s, k);
            k += 1;
            if (c1 < 0xDC00 or c1 >= 0xE000) return uriError(vm, "expecting surrogate pair");
            c = 0x10000 + ((c - 0xD800) << 10) + (c1 - 0xDC00);
        }
        utf8Hex(out, c);
    }
    assert(k == n);
}

/// Writes code point `c` as `%XX` per UTF-8 byte.
fn utf8Hex(out: *Out, c: u32) void {
    assert(c <= 0x10FFFF);
    if (c < 0x80) return out.hex(c);
    if (c < 0x800) {
        out.hex((c >> 6) | 0xC0);
    } else {
        if (c < 0x10000) {
            out.hex((c >> 12) | 0xE0);
        } else {
            out.hex((c >> 18) | 0xF0);
            out.hex(((c >> 12) & 0x3F) | 0x80);
        }
        out.hex(((c >> 6) & 0x3F) | 0x80);
    }
    out.hex((c & 0x3F) | 0x80);
}

/// The `n` hex digits of `s` at `k`, or null when one is not a hex digit.
fn hexAt(vm: *Vm, s: u32, k: u32, n: u32) ?u32 {
    assert(k + n <= vm.heap.strLen(s));
    var c: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const u = vm.heap.unit(s, k + i);
        if (u >= 0x80) return null;
        const h = std.fmt.charToDigit(@intCast(u), 16) catch return null;
        c = (c << 4) | h;
    }
    return c;
}

/// quickjs-ng's `hex_decode`: the byte a `%XX` at `k` encodes.
fn hexDecode(vm: *Vm, s: u32, k: u32) Error!u32 {
    const n = vm.heap.strLen(s);
    if (k >= n or vm.heap.unit(s, k) != '%') return uriError(vm, "expecting %");
    if (k + 2 >= n) return uriError(vm, "expecting hex digit");
    return hexAt(vm, s, k + 1, 2) orelse uriError(vm, "expecting hex digit");
}

fn decode(out: *Out, s: u32, component: bool) Error!void {
    const vm = out.vm;
    const n = vm.heap.strLen(s);
    var k: u32 = 0;
    while (k < n) {
        var c: u32 = vm.heap.unit(s, k);
        if (c != '%') {
            k += 1;
            out.unit(@intCast(c));
            continue;
        }
        c = try hexDecode(vm, s, k);
        k += 3;
        if (c < 0x80) {
            if (!component and isReserved(c)) {
                c = '%';
                k -= 2;
            }
        } else {
            c = try decodeSequence(vm, s, &k, c);
        }
        out.codePoint(@intCast(c));
    }
    assert(k == n);
}

/// Decodes the continuation bytes of a UTF-8 sequence whose lead byte is `lead`.
fn decodeSequence(vm: *Vm, s: u32, k: *u32, lead: u32) Error!u32 {
    var n: u32 = 0;
    var min: u32 = 1;
    var c: u32 = 0;
    if (lead >= 0xC0 and lead <= 0xDF) {
        n = 1;
        min = 0x80;
        c = lead & 0x1F;
    } else if (lead >= 0xE0 and lead <= 0xEF) {
        n = 2;
        min = 0x800;
        c = lead & 0xF;
    } else if (lead >= 0xF0 and lead <= 0xF7) {
        n = 3;
        min = 0x10000;
        c = lead & 0x7;
    }
    while (n > 0) : (n -= 1) {
        const c1 = try hexDecode(vm, s, k.*);
        k.* += 3;
        if (c1 & 0xC0 != 0x80) {
            c = 0;
            break;
        }
        c = (c << 6) | (c1 & 0x3F);
    }
    if (c < min or c > 0x10FFFF or (c >= 0xD800 and c < 0xE000)) {
        return uriError(vm, "malformed UTF-8");
    }
    assert(c >= 0x80);
    return c;
}

fn escapeInto(out: *Out, s: u32, component: bool) Error!void {
    assert(!component);
    const vm = out.vm;
    const n = vm.heap.strLen(s);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const c = vm.heap.unit(s, i);
        if (isUnescaped(c)) out.unit(c) else out.hex(c);
    }
    assert(i == n);
}

fn unescapeInto(out: *Out, s: u32, component: bool) Error!void {
    assert(!component);
    const vm = out.vm;
    const len = vm.heap.strLen(s);
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        var c: u32 = vm.heap.unit(s, i);
        if (c == '%') {
            if (i + 6 <= len and vm.heap.unit(s, i + 1) == 'u' and hexAt(vm, s, i + 2, 4) != null) {
                c = hexAt(vm, s, i + 2, 4).?;
                i += 5;
            } else if (i + 3 <= len and hexAt(vm, s, i + 1, 2) != null) {
                c = hexAt(vm, s, i + 1, 2).?;
                i += 2;
            }
        }
        out.unit(@intCast(c));
    }
    assert(i <= len);
}
