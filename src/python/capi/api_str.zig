//! The text and bytes protocols of the C API. A str or bytes that C builds lives in the C
//! heap with CPython's compact layout until it crosses, and a mirror of a guest str holds
//! the same layout with its UTF-8 cache filled. Codecs and text methods run in the guest
//! through a helper of `helpers.py`.
const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text.zig");
const abi = @import("abi.zig");
const bridge = @import("bridge.zig");
const convert = @import("convert.zig");
const api = @import("api.zig");
const api_object = @import("api_object.zig");
const api_num = @import("api_num.zig");
const types = @import("types.zig");
const vm_mod = @import("../vm.zig");

const Object = abi.Object;
const Bridge = bridge.Bridge;
const Ssize = abi.Ssize;
const s = convert.s;
const helper = api_object.helper;
const helperBool = api_object.helperBool;

fn noMemory(b: *Bridge) ?*Object {
    bridge.setError(b, b.vm.roots.memory_error);
    return null;
}

fn isStr(o: *Object) bool {
    const ty = o.ty orelse return false;
    return ty.flags & abi.tpflags_unicode_subclass != 0;
}

fn isBytes(o: *Object) bool {
    const ty = o.ty orelse return false;
    return ty.flags & abi.tpflags_bytes_subclass != 0;
}

/// A new str of the UTF-8 `bytes`, or null with UnicodeDecodeError set.
fn fromUtf8(b: *Bridge, bytes: []const u8) ?*Object {
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        const raw = convert.newBytes(b, bytes.len, &s.PyBytes_Type, .pending) orelse return noMemory(b);
        defer convert.decref(raw);
        @memcpy(convert.bytesData(raw)[0..bytes.len], bytes);
        convert.decref(helper("decode", &.{ raw, convert.none(), convert.none() }) orelse return null);
        api.raise(b, .UnicodeDecodeError, "invalid UTF-8");
        return null;
    }
    const chars = text.countChars(bytes);
    return convert.strMirror(b, bytes, chars, &s.PyUnicode_Type) orelse noMemory(b);
}

/// Mark a string C built so it becomes a guest value when it crosses.
fn pending(b: *Bridge, o: *Object) *Object {
    b.heap.header(o).kind = .pending;
    return o;
}

pub export fn PyUnicode_FromString(str: [*:0]const u8) ?*Object {
    const b = api.enter();
    const o = fromUtf8(b, std.mem.span(str)) orelse return null;
    return pending(b, o);
}

pub export fn PyUnicode_FromStringAndSize(str: ?[*]const u8, n: Ssize) ?*Object {
    const b = api.enter();
    if (n < 0) {
        api.raise(b, .SystemError, "Negative size passed to PyUnicode_FromStringAndSize");
        return null;
    }
    const p = str orelse return pending(b, convert.newStr(b, @intCast(n), 0x7f, 0, &s.PyUnicode_Type, .pending) orelse
        return noMemory(b));
    const o = fromUtf8(b, p[0..@intCast(n)]) orelse return null;
    return pending(b, o);
}

pub export fn PyUnicode_DecodeUTF8(str: [*]const u8, n: Ssize, errors: ?[*:0]const u8) ?*Object {
    if (errors == null) return PyUnicode_FromStringAndSize(str, n);
    const raw = PyBytes_FromStringAndSize(str, n) orelse return null;
    defer convert.decref(raw);
    const e = PyUnicode_FromString(errors.?) orelse return null;
    defer convert.decref(e);
    return helper("decode", &.{ raw, convert.none(), e });
}

/// A new empty string of `size` code points up to `max`, which C fills before it crosses.
pub export fn PyUnicode_New(size: Ssize, max: u32) ?*Object {
    const b = api.enter();
    if (size < 0 or max > 0x10ffff) {
        api.raise(b, .SystemError, "invalid maximum character passed to PyUnicode_New");
        return null;
    }
    const n: usize = @intCast(size);
    const per: usize = if (max < 0x80) 1 else if (max < 0x800) 2 else if (max < 0x10000) 3 else 4;
    const o = convert.newStr(b, n, @intCast(max), n * per, &s.PyUnicode_Type, .pending) orelse
        return noMemory(b);
    return o;
}

pub export fn PyUnicode_FromOrdinal(cp: c_int) ?*Object {
    const b = api.enter();
    if (cp < 0 or cp > 0x10ffff) {
        api.raise(b, .ValueError, "chr() arg not in range(0x110000)");
        return null;
    }
    var buf: [4]u8 = undefined;
    const n = text.encodeCp(@intCast(cp), &buf);
    const o = convert.strMirror(b, buf[0..n], 1, &s.PyUnicode_Type) orelse return noMemory(b);
    return pending(b, o);
}

pub export fn PyUnicode_FromKindAndData(kind: c_int, data: *const anyopaque, size: Ssize) ?*Object {
    const b = api.enter();
    if (size < 0 or (kind != 1 and kind != 2 and kind != 4)) {
        api.raise(b, .SystemError, "invalid kind");
        return null;
    }
    const n: usize = @intCast(size);
    var max: u21 = 0;
    for (0..n) |i| max = @max(max, unitAt(kind, data, i));
    const o = PyUnicode_New(size, max) orelse return null;
    for (0..n) |i| writeChar(o, i, unitAt(kind, data, i));
    return o;
}

fn unitAt(kind: c_int, data: *const anyopaque, i: usize) u21 {
    return switch (kind) {
        1 => @as([*]const u8, @ptrCast(data))[i],
        2 => @as([*]const u16, @ptrCast(@alignCast(data)))[i],
        else => @intCast(@min(@as([*]const u32, @ptrCast(@alignCast(data)))[i], 0x10ffff)),
    };
}

fn writeChar(o: *Object, i: usize, cp: u21) void {
    assert(i < convert.strLen(o));
    const data = convert.strData(o);
    switch (convert.strKind(o)) {
        1 => data[i] = @intCast(cp),
        2 => @as([*]u16, @ptrCast(@alignCast(data)))[i] = @intCast(cp),
        else => @as([*]u32, @ptrCast(@alignCast(data)))[i] = cp,
    }
}

pub export fn PyUnicode_WriteChar(o: *Object, i: Ssize, cp: u32) c_int {
    const b = api.enter();
    if (!isStr(o) or !b.heap.contains(o) or b.heap.header(o).kind != .pending) {
        api.raise(b, .SystemError, "PyUnicode_WriteChar on a string that crossed");
        return -1;
    }
    if (i < 0 or i >= convert.strLen(o)) {
        api.raise(b, .IndexError, "string index out of range");
        return -1;
    }
    writeChar(o, @intCast(i), @intCast(cp));
    return 0;
}

/// The UTF-8 of `o`, which the string keeps. A string C built encodes its code points into
/// its cache first, since C may have written them.
pub export fn PyUnicode_AsUTF8AndSize(o: *Object, size: ?*Ssize) ?[*:0]const u8 {
    const b = api.enter();
    if (!isStr(o)) {
        api.raise(b, .TypeError, "bad argument type for built-in operation");
        return null;
    }
    const a: *abi.Ascii = @ptrCast(o);
    if ((a.state >> 6) & 1 == 1) {
        if (size) |p| p.* = a.length;
        return @ptrCast(convert.strData(o));
    }
    const c: *abi.Compact = @ptrCast(o);
    if (b.heap.contains(o) and b.heap.header(o).kind == .pending) encodeCache(o);
    if (size) |p| p.* = c.utf8_length;
    return c.utf8;
}

fn encodeCache(o: *Object) void {
    const c: *abi.Compact = @ptrCast(o);
    const out = c.utf8.?;
    var at: usize = 0;
    for (0..convert.strLen(o)) |i| at += text.encodeCp(convert.strChar(o, i), out[at..][0..4]);
    assert(at <= convert.strLen(o) * 4);
    out[at] = 0;
    c.utf8_length = @intCast(at);
}

pub export fn PyUnicode_AsUTF8(o: *Object) ?[*:0]const u8 {
    return PyUnicode_AsUTF8AndSize(o, null);
}

pub export fn PyUnicode_GetLength(o: *Object) Ssize {
    const b = api.enter();
    if (!isStr(o)) {
        api.raise(b, .TypeError, "bad argument type for built-in operation");
        return -1;
    }
    return @intCast(convert.strLen(o));
}

pub export fn PyUnicode_ReadChar(o: *Object, i: Ssize) u32 {
    const b = api.enter();
    if (!isStr(o)) {
        api.raise(b, .TypeError, "bad argument type for built-in operation");
        return 0xffff_ffff;
    }
    if (i < 0 or i >= convert.strLen(o)) {
        api.raise(b, .IndexError, "string index out of range");
        return 0xffff_ffff;
    }
    return convert.strChar(o, @intCast(i));
}

pub export fn PyUnicode_AsUCS4(o: *Object, buf: [*]u32, len: Ssize, copy_null: c_int) ?[*]u32 {
    const b = api.enter();
    const n = convert.strLen(o);
    const need = n + @intFromBool(copy_null != 0);
    if (len < need) {
        api.raise(b, .SystemError, "string is longer than the buffer");
        return null;
    }
    for (0..n) |i| buf[i] = convert.strChar(o, i);
    if (copy_null != 0) buf[n] = 0;
    return buf;
}

pub export fn PyUnicode_AsUCS4Copy(o: *Object) ?[*]u32 {
    const b = api.enter();
    const n = convert.strLen(o);
    const raw = b.heap.alloc((n + 1) * 4) orelse {
        _ = noMemory(b);
        return null;
    };
    const buf: [*]u32 = @ptrCast(@alignCast(raw));
    return PyUnicode_AsUCS4(o, buf, @intCast(n + 1), 1);
}

/// -1, 0 or 1 as `o` sorts before, equal to or after the ASCII `str`.
pub export fn PyUnicode_CompareWithASCIIString(o: *Object, str: [*:0]const u8) c_int {
    const n = convert.strLen(o);
    const other = std.mem.span(str);
    var i: usize = 0;
    while (i < n and i < other.len) : (i += 1) {
        const a = convert.strChar(o, i);
        if (a != other[i]) return if (a < other[i]) -1 else 1;
    }
    if (n == other.len) return 0;
    return if (n < other.len) -1 else 1;
}

pub export fn PyUnicode_EqualToUTF8(o: *Object, str: [*:0]const u8) c_int {
    if (!isStr(o)) return 0;
    var size: Ssize = 0;
    const utf8 = PyUnicode_AsUTF8AndSize(o, &size) orelse {
        api.PyErr_Clear();
        return 0;
    };
    return @intFromBool(std.mem.eql(u8, utf8[0..@intCast(size)], std.mem.span(str)));
}

pub export fn PyUnicode_Compare(a: *Object, b: *Object) c_int {
    const lt = api_object.PyObject_RichCompareBool(a, b, abi.cmp_lt);
    // An error and a smaller `a` both return -1, as CPython's do.
    if (lt != 0) return -1;
    const eq = api_object.PyObject_RichCompareBool(a, b, abi.cmp_eq);
    if (eq < 0) return -1;
    return if (eq == 1) 0 else 1;
}

pub export fn PyUnicode_Concat(a: *Object, b: *Object) ?*Object {
    return helper("add", &.{ a, b });
}

pub export fn PyUnicode_Contains(container: *Object, element: *Object) c_int {
    return helperBool("contains", &.{ container, element });
}

pub export fn PyUnicode_Format(format: *Object, args: *Object) ?*Object {
    return helper("format_str", &.{ format, args });
}

pub export fn PyUnicode_Join(sep: *Object, seq: *Object) ?*Object {
    return helper("str_join", &.{ sep, seq });
}

pub export fn PyUnicode_Split(o: *Object, sep: ?*Object, maxsplit: Ssize) ?*Object {
    const m = api_num.PyLong_FromSsize_t(maxsplit) orelse return null;
    defer convert.decref(m);
    return helper("str_split", &.{ o, sep orelse convert.none(), m });
}

pub export fn PyUnicode_Replace(o: *Object, old: *Object, new: *Object, count: Ssize) ?*Object {
    const c = api_num.PyLong_FromSsize_t(count) orelse return null;
    defer convert.decref(c);
    return helper("str_replace", &.{ o, old, new, c });
}

pub export fn PyUnicode_Substring(o: *Object, start: Ssize, end: Ssize) ?*Object {
    const lo = api_num.PyLong_FromSsize_t(start) orelse return null;
    defer convert.decref(lo);
    const hi = api_num.PyLong_FromSsize_t(end) orelse return null;
    defer convert.decref(hi);
    return helper("get_slice", &.{ o, lo, hi });
}

pub export fn PyUnicode_Tailmatch(o: *Object, sub: *Object, start: Ssize, end: Ssize, direction: c_int) Ssize {
    const lo = api_num.PyLong_FromSsize_t(start) orelse return -1;
    defer convert.decref(lo);
    const hi = api_num.PyLong_FromSsize_t(end) orelse return -1;
    defer convert.decref(hi);
    const d = convert.boolean(direction > 0);
    return helperBool("tailmatch", &.{ o, sub, lo, hi, d });
}

pub export fn PyUnicode_FromObject(o: *Object) ?*Object {
    if (o.ty == &s.PyUnicode_Type) {
        convert.incref(o);
        return o;
    }
    return helper("str_exact", &.{o});
}

pub export fn PyUnicode_FromEncodedObject(o: *Object, encoding: ?[*:0]const u8, errors: ?[*:0]const u8) ?*Object {
    return codec("decode", o, encoding, errors);
}

/// Run the guest's `encode` or `decode` on `o` with optional encoding and error names.
fn codec(comptime name: []const u8, o: *Object, encoding: ?[*:0]const u8, errors: ?[*:0]const u8) ?*Object {
    const e = if (encoding) |p| PyUnicode_FromString(p) orelse return null else convert.none();
    defer convert.decref(e);
    const r = if (errors) |p| PyUnicode_FromString(p) orelse return null else convert.none();
    defer convert.decref(r);
    return helper(name, &.{ o, e, r });
}

pub export fn PyUnicode_AsEncodedString(o: *Object, encoding: ?[*:0]const u8, errors: ?[*:0]const u8) ?*Object {
    return codec("encode", o, encoding, errors);
}

pub export fn PyUnicode_AsUTF8String(o: *Object) ?*Object {
    return codec("encode", o, "utf-8", null);
}

pub export fn PyUnicode_AsASCIIString(o: *Object) ?*Object {
    return codec("encode", o, "ascii", null);
}

pub export fn PyUnicode_AsLatin1String(o: *Object) ?*Object {
    return codec("encode", o, "latin-1", null);
}

pub export fn PyUnicode_Decode(str: [*]const u8, n: Ssize, encoding: ?[*:0]const u8, errors: ?[*:0]const u8) ?*Object {
    const raw = PyBytes_FromStringAndSize(str, n) orelse return null;
    defer convert.decref(raw);
    return codec("decode", raw, encoding, errors);
}

pub export fn PyUnicode_InternFromString(str: [*:0]const u8) ?*Object {
    return PyUnicode_FromString(str);
}

pub export fn PyUnicode_InternInPlace(p: *?*Object) void {
    _ = p;
}

/// A character test of the guest for a code point past ASCII.
fn charTest(cp: u32, comptime name: [:0]const u8) c_int {
    const c = PyUnicode_FromOrdinal(@intCast(@min(cp, 0x10ffff))) orelse {
        api.PyErr_Clear();
        return 0;
    };
    defer convert.decref(c);
    const n = PyUnicode_FromString(name) orelse {
        api.PyErr_Clear();
        return 0;
    };
    defer convert.decref(n);
    const r = helperBool("char_test", &.{ c, n });
    if (r < 0) api.PyErr_Clear();
    return @max(r, 0);
}

pub export fn _PyUnicode_IsWhitespace(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(text.isSpace(@intCast(cp)));
    return charTest(cp, "isspace");
}

pub export fn _PyUnicode_IsAlpha(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isAlphabetic(@intCast(cp)));
    return charTest(cp, "isalpha");
}

pub export fn _PyUnicode_IsDecimalDigit(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isDigit(@intCast(cp)));
    return charTest(cp, "isdecimal");
}

pub export fn _PyUnicode_IsDigit(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isDigit(@intCast(cp)));
    return charTest(cp, "isdigit");
}

pub export fn _PyUnicode_IsNumeric(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isDigit(@intCast(cp)));
    return charTest(cp, "isnumeric");
}

pub export fn _PyUnicode_IsLowercase(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isLower(@intCast(cp)));
    return charTest(cp, "islower");
}

pub export fn _PyUnicode_IsUppercase(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isUpper(@intCast(cp)));
    return charTest(cp, "isupper");
}

pub export fn _PyUnicode_IsTitlecase(cp: u32) c_int {
    if (cp < 0x80) return @intFromBool(std.ascii.isUpper(@intCast(cp)));
    return charTest(cp, "istitle");
}

pub export fn PyBytes_FromStringAndSize(str: ?[*]const u8, n: Ssize) ?*Object {
    const b = api.enter();
    if (n < 0) {
        api.raise(b, .SystemError, "Negative size passed to PyBytes_FromStringAndSize");
        return null;
    }
    const len: usize = @intCast(n);
    const o = convert.newBytes(b, len, &s.PyBytes_Type, .pending) orelse return noMemory(b);
    if (str) |p| @memcpy(convert.bytesData(o)[0..len], p[0..len]);
    return o;
}

pub export fn PyBytes_FromString(str: [*:0]const u8) ?*Object {
    const span = std.mem.span(str);
    return PyBytes_FromStringAndSize(span.ptr, @intCast(span.len));
}

pub export fn PyBytes_Size(o: *Object) Ssize {
    const b = api.enter();
    if (!isBytes(o)) {
        api.raise(b, .TypeError, "expected bytes");
        return -1;
    }
    return @as(*abi.Bytes, @ptrCast(o)).base.size;
}

pub export fn PyBytes_AsString(o: *Object) ?[*:0]u8 {
    const b = api.enter();
    if (!isBytes(o)) {
        api.raiseFmt(b, .TypeError, "expected bytes, {s} found", .{std.mem.span(o.ty.?.name)});
        return null;
    }
    return @ptrCast(convert.bytesData(o));
}

pub export fn PyBytes_AsStringAndSize(o: *Object, buf: *?[*:0]u8, len: ?*Ssize) c_int {
    const p = PyBytes_AsString(o) orelse return -1;
    const n = @as(*abi.Bytes, @ptrCast(o)).base.size;
    if (len) |out| {
        out.* = n;
    } else if (std.mem.indexOfScalar(u8, p[0..@intCast(n)], 0) != null) {
        api.raise(bridge.get(), .ValueError, "embedded null byte");
        return -1;
    }
    buf.* = p;
    return 0;
}

pub export fn PyBytes_Concat(p: *?*Object, w: ?*Object) void {
    const a = p.* orelse return;
    const r = if (w) |other| helper("add", &.{ a, other }) else null;
    convert.decref(a);
    p.* = r;
}

pub export fn PyBytes_ConcatAndDel(p: *?*Object, w: ?*Object) void {
    PyBytes_Concat(p, w);
    if (w) |other| convert.decref(other);
}

extern fn PyType_GenericAlloc(*abi.Type, Ssize) callconv(.c) ?*Object;

/// `tp_new` of str. str itself and a guest subclass build the value through a call. A C
/// subclass, such as numpy's `str_`, receives the struct its `tp_alloc` returns as the twin
/// of the instance `str.__new__` makes, with the string's fields filled as CPython fills a
/// subclass's, so its C fields and the string stand for one value.
pub export fn zembed_str_new(subtype: *abi.Type, args: ?*Object, kwargs: ?*Object) ?*Object {
    const b = api.enter();
    const base: *Object = @ptrCast(&s.PyUnicode_Type);
    const call_args = [_]*Object{ base, @ptrCast(subtype), args orelse convert.none(), kwargs orelse convert.none() };
    if (!types.isCType(b, subtype)) return bridge.callHelper(b, "subclass_new", &call_args);
    if (!bridge.callHelperSlot(b, "subclass_new", &call_args)) return null;
    defer b.setValue(bridge.result_slot, .none);
    const alloc: *const fn (*abi.Type, Ssize) callconv(.c) ?*Object = subtype.alloc orelse &PyType_GenericAlloc;
    const o = alloc(subtype, 0) orelse return null;
    assert(o.ty == subtype);
    bridge.guest(b, o, adoptTwin) orelse {
        convert.decref(o);
        return null;
    };
    return o;
}

/// Make the helper's result the twin of `o`.
fn adoptTwin(o: *Object, b: *Bridge) vm_mod.Err!void {
    const vm = b.vm;
    const made = b.value(bridge.result_slot);
    if (!text.isStr(vm, made)) return vm.raiseMsg(.SystemError, "str.__new__ returned no string");
    if (o.ty.?.basicsize < @sizeOf(abi.Unicode)) {
        return vm.raiseMsg(.SystemError, "a str subclass is smaller than str");
    }
    // A retry after a collection finds the fields filled.
    const filled = @as(*abi.Ascii, @ptrCast(o)).state != 0;
    if (!filled and !convert.fillStr(b, o, text.slice(vm, made), text.len(vm, made))) {
        return vm.raiseMsg(.MemoryError, "the C heap is full");
    }
    try convert.bindTwin(b, o, made);
}
