//! The web globals quickjs-ng 0.18.0 adds to every context: `DOMException`, `btoa`, `atob`,
//! and `performance`, ported from `js_domexception_constructor0`, `js_btoa`, `js_atob`,
//! `b64_decode`, and `JS_AddPerformance` in `vendor/quickjs-ng/quickjs.c`, with its texts.
//!
//! A DOMException keeps its message in `value` and its name in `a`. Its `stack` is an own data
//! property, as quickjs-ng gives a DOMException. `performance.now()` reads the host's
//! monotonic clock (`Vm.monotonic`), and `start` sets `timeOrigin` when a run begins. Without
//! that clock both read the wall clock.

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
    .{ .path = "DOMException", .len = 0, .f = domExceptionCtor },
    .{ .path = "DOMException.prototype.get name", .len = 0, .f = getField(.name) },
    .{ .path = "DOMException.prototype.get message", .len = 0, .f = getField(.message) },
    .{ .path = "DOMException.prototype.get code", .len = 0, .f = getField(.code) },
    .{ .path = "btoa", .len = 1, .f = btoa },
    .{ .path = "atob", .len = 1, .f = atob },
    .{ .path = "performance.now", .len = 0, .f = performanceNow },
};

/// The legacy names and codes, where code `i + 1` belongs to `names[i]`. A null name has no
/// DOMException name of its own.
const names = [_]struct { ?[]const u8, []const u8 }{
    .{ "IndexSizeError", "INDEX_SIZE_ERR" },
    .{ null, "DOMSTRING_SIZE_ERR" },
    .{ "HierarchyRequestError", "HIERARCHY_REQUEST_ERR" },
    .{ "WrongDocumentError", "WRONG_DOCUMENT_ERR" },
    .{ "InvalidCharacterError", "INVALID_CHARACTER_ERR" },
    .{ null, "NO_DATA_ALLOWED_ERR" },
    .{ "NoModificationAllowedError", "NO_MODIFICATION_ALLOWED_ERR" },
    .{ "NotFoundError", "NOT_FOUND_ERR" },
    .{ "NotSupportedError", "NOT_SUPPORTED_ERR" },
    .{ "InUseAttributeError", "INUSE_ATTRIBUTE_ERR" },
    .{ "InvalidStateError", "INVALID_STATE_ERR" },
    .{ "SyntaxError", "SYNTAX_ERR" },
    .{ "InvalidModificationError", "INVALID_MODIFICATION_ERR" },
    .{ "NamespaceError", "NAMESPACE_ERR" },
    .{ "InvalidAccessError", "INVALID_ACCESS_ERR" },
    .{ null, "VALIDATION_ERR" },
    .{ "TypeMismatchError", "TYPE_MISMATCH_ERR" },
    .{ "SecurityError", "SECURITY_ERR" },
    .{ "NetworkError", "NETWORK_ERR" },
    .{ "AbortError", "ABORT_ERR" },
    .{ "URLMismatchError", "URL_MISMATCH_ERR" },
    .{ "QuotaExceededError", "QUOTA_EXCEEDED_ERR" },
    .{ "TimeoutError", "TIMEOUT_ERR" },
    .{ "InvalidNodeTypeError", "INVALID_NODE_TYPE_ERR" },
    .{ "DataCloneError", "DATA_CLONE_ERR" },
};

/// Gives `DOMException` and its prototype their codes, tag, and enumerable getters, and
/// `performance` its `timeOrigin`, with quickjs-ng's attributes.
pub fn setup(vm: *Vm) Error!void {
    const r = vm.realm;
    const ctor = try builtins.globalObject(vm, "DOMException");
    const proto = Value.object(r.dom_exception);
    const fixed = vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    for (names, 1..) |entry, code| {
        const k = try vm.key(entry[1]);
        try vm_mod.setOwn(vm, proto, k, Value.number(@floatFromInt(code)), fixed);
        try vm_mod.setOwn(vm, ctor, k, Value.number(@floatFromInt(code)), fixed);
    }
    for ([_][]const u8{ "name", "message", "code" }) |name| {
        const i = vm_mod.findOwn(vm, r.dom_exception, try vm.key(name)).?;
        vm_mod.props(vm, r.dom_exception)[i].flags &= ~vm_mod.prop_hidden;
    }
    const tag = Value.string(try vm.key("DOMException"));
    const hidden = vm_mod.prop_hidden | vm_mod.prop_readonly;
    try vm_mod.setOwn(vm, proto, r.sym_to_string_tag, tag, hidden);
    const perf = try builtins.globalObject(vm, "performance");
    const g = Value.object(r.global);
    try vm_mod.setOwn(vm, g, try vm.key("performance"), perf, 0);
    const now = vm_mod.findOwn(vm, perf.payload(), try vm.key("now")).?;
    vm_mod.props(vm, perf.payload())[now].flags = fixed;
    try vm_mod.setOwn(vm, perf, try vm.key("timeOrigin"), Value.number(0), fixed);
    vm.realm.performance = perf.payload();
    assert(vm.realm.performance != 0);
}

/// Starts `performance`'s clock: `timeOrigin` becomes the host's time now.
pub fn start(vm: *Vm) Error!void {
    const origin = monotonic(vm);
    vm.time_origin = origin;
    const perf = vm.realm.performance;
    assert(perf != 0);
    const i = vm_mod.findOwn(vm, perf, try vm.key("timeOrigin")) orelse return;
    vm_mod.props(vm, perf)[i].value = Value.number(origin);
}

fn monotonic(vm: *Vm) f64 {
    const t = if (vm.monotonic) |c| c() else vm.now();
    assert(!std.math.isNan(t));
    return t;
}

fn performanceNow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    const t = monotonic(vm) - vm.time_origin;
    assert(!std.math.isNan(t));
    return Value.number(t);
}

/// A new DOMException with `name` and `message`, whose own `stack` lists the frames, and the
/// running native first when `native` is set.
pub fn newDomException(vm: *Vm, name: u32, message: u32, native: bool) Error!Value {
    const e = try vm.newObject(vm.realm.dom_exception, .dom_exception);
    vm.obj(e).value = Value.string(message);
    vm.obj(e).a = name;
    const stack = try vm.stackTrace(.{ .native = native });
    try vm_mod.setOwn(vm, e, try vm.key("stack"), Value.string(stack), vm_mod.prop_hidden);
    assert(vm.obj(e).class == .dom_exception);
    return e;
}

fn domExceptionCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("constructor requires 'new'", .{});
    const m = arg(args, 0);
    const n = arg(args, 1);
    const message = if (m == .undefined) try vm.key("") else try vm_mod.toStr(vm, m);
    const name = if (n == .undefined) try vm.key("Error") else try vm_mod.toStr(vm, n);
    return newDomException(vm, name, message, false);
}

/// Throws an `InvalidCharacterError` DOMException from the running native.
fn throwInvalid(vm: *Vm, message: []const u8) Error {
    const e = try newDomException(vm, try vm.key("InvalidCharacterError"), try vm.key(message), true);
    return vm.throwValue(e);
}

const Field = enum { name, message, code };

fn getField(comptime field: Field) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            if (!this.isObject() or vm.obj(this).class != .dom_exception) {
                return vm.throwType("DOMException object expected", .{});
            }
            const o = vm.obj(this);
            assert(o.a != 0);
            return switch (field) {
                .name => Value.string(o.a),
                .message => o.value,
                .code => Value.number(@floatFromInt(codeOf(vm, o.a))),
            };
        }
    }.f;
}

/// The legacy code of DOMException name `name`, or 0.
fn codeOf(vm: *Vm, name: u32) u32 {
    for (names, 1..) |entry, code| {
        const text = entry[0] orelse continue;
        if (vm.heap.strIs(name, text)) return @intCast(code);
    }
    return 0;
}

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// `btoa(s)`: the base64 of `s`'s code units, each of which must fit a byte.
fn btoa(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (vm.heap.unit(s, i) > 0xff) return throwInvalid(vm, "String contains an invalid character");
    }
    if (n > (1 << 28)) return vm.throwError(vm.realm.range_error, "output too large");
    const out = try vm.heap.newString(4 * ((n + 2) / 3), false);
    const dst = vm.heap.narrow(out);
    var j: u32 = 0;
    i = 0;
    while (i < n) : (i += 3) {
        const left = n - i;
        const b0: u32 = vm.heap.unit(s, i);
        const b1: u32 = if (left > 1) vm.heap.unit(s, i + 1) else 0;
        const b2: u32 = if (left > 2) vm.heap.unit(s, i + 2) else 0;
        const v = (b0 << 16) | (b1 << 8) | b2;
        dst[j] = alphabet[(v >> 18) & 63];
        dst[j + 1] = alphabet[(v >> 12) & 63];
        dst[j + 2] = if (left > 1) alphabet[(v >> 6) & 63] else '=';
        dst[j + 3] = if (left > 2) alphabet[v & 63] else '=';
        j += 4;
    }
    assert(j == dst.len);
    return Value.string(out);
}

fn isSpace(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0c or c == '\r';
}

fn digit(c: u16) ?u32 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

/// `atob(s)`: the bytes base64 text `s` decodes to, by the WHATWG forgiving-base64 decode with
/// quickjs-ng's padding rule (`b64_decode`).
fn atob(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const bad = "The string to be decoded is not correctly encoded";
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    var i: u32 = 0;
    while (i < n) : (i += 1) if (vm.heap.unit(s, i) > 0x7f) return throwInvalid(vm, bad);
    const out = try vm.heap.newString((n / 4) * 3 + 3, false);
    const dst = vm.heap.narrow(out);
    var j: u32 = 0;
    var acc: u32 = 0;
    var seen: u32 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        const c = vm.heap.unit(s, i);
        if (isSpace(c)) continue;
        const d = digit(c) orelse break;
        acc = (acc << 6) | d;
        seen += 1;
        if (seen < 4) continue;
        dst[j] = @truncate(acc >> 16);
        dst[j + 1] = @truncate(acc >> 8);
        dst[j + 2] = @truncate(acc);
        j += 3;
        seen = 0;
        acc = 0;
    }
    if (seen != 0) {
        if (seen == 1) return throwInvalid(vm, bad);
        dst[j] = @truncate(acc >> if (seen == 3) 10 else 4);
        if (seen == 3) dst[j + 1] = @truncate(acc >> 2);
        j += seen - 1;
        var pad: u32 = 0;
        while (i < n) : (i += 1) {
            const c = vm.heap.unit(s, i);
            if (pad < 2 and c == '=') pad += 1 else if (!isSpace(c)) break;
        }
        if (pad != 0 and seen + pad != 4) return throwInvalid(vm, bad);
    }
    if (i < n) return throwInvalid(vm, bad);
    assert(j <= dst.len);
    vm.heap.header(out).len = j;
    return Value.string(out);
}
