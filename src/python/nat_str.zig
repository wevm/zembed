//! Natives of `str`, `bytes` and `bytearray`: construction, searching, splitting, case and
//! class tests, padding, and the UTF-8, ASCII and Latin-1 codecs. Rarer methods live in the
//! prelude, which builds them on these.
const std = @import("std");
const assert = std.debug.assert;
const search = @import("search.zig");
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const nat_num = @import("nat_num.zig");
const nat_codecs = @import("nat_codecs.zig");
const nat_ucd = @import("nat_ucd.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const seq = @import("seq.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn s(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = .str }, .name = name, .func = f };
}

fn by(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = .bytes }, .name = name, .func = f };
}

fn ba(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = .bytearray }, .name = name, .func = f };
}

pub const entries = [_]Entry{
    .{ .owner = .{ .class = .str }, .name = "__new__", .func = strNew, .kind = .static, .min = 1 },
    s("__repr__", strRepr),
    s("__str__", strStr),
    s("__hash__", strHash),
    s("__len__", strLen),
    s("__format__", strFormat),
    natives.atLeast(s("__getitem__", strGetitem), 2),
    natives.atLeast(s("__contains__", strContains), 2),
    s("__iter__", strIter),
    s("__add__", nat_num.binDunder(.add, false)),
    s("__mul__", nat_num.binDunder(.mul, false)),
    s("__rmul__", nat_num.binDunder(.mul, true)),
    s("__mod__", nat_num.binDunder(.mod, false)),
    s("__lt__", nat_num.cmpDunder(.lt)),
    s("__le__", nat_num.cmpDunder(.le)),
    s("__eq__", nat_num.cmpDunder(.eq)),
    s("__ne__", nat_num.cmpDunder(.ne)),
    s("__gt__", nat_num.cmpDunder(.gt)),
    s("__ge__", nat_num.cmpDunder(.ge)),
    s("join", strJoin),
    s("split", strSplit),
    s("rsplit", strRsplit),
    s("splitlines", strSplitlines),
    s("strip", strStrip),
    s("lstrip", strLstrip),
    s("rstrip", strRstrip),
    s("replace", strReplace),
    s("find", strFind),
    s("rfind", strRfind),
    s("index", strIndex),
    s("rindex", strRindex),
    s("count", strCount),
    s("startswith", strStartswith),
    s("endswith", strEndswith),
    s("upper", strUpper),
    s("lower", strLower),
    s("casefold", strCasefold),
    s("swapcase", strSwapcase),
    s("capitalize", strCapitalize),
    s("title", strTitle),
    s("isdigit", strIsdigit),
    s("isdecimal", strIsdigit),
    s("isnumeric", strIsnumeric),
    s("isalpha", strIsalpha),
    s("isalnum", strIsalnum),
    s("isspace", strIsspace),
    s("isupper", strIsupper),
    s("islower", strIslower),
    s("istitle", strIstitle),
    s("isascii", strIsascii),
    s("isidentifier", strIsidentifier),
    s("isprintable", strIsprintable),
    s("center", strCenter),
    s("ljust", strLjust),
    s("rjust", strRjust),
    s("zfill", strZfill),
    s("partition", strPartition),
    s("rpartition", strRpartition),
    s("expandtabs", strExpandtabs),
    s("encode", strEncode),
    natives.atLeast(s("removeprefix", strRemoveprefix), 2),
    natives.atLeast(s("removesuffix", strRemovesuffix), 2),
    .{ .owner = .{ .class = .bytes }, .name = "__new__", .func = bytesNew, .kind = .static, .min = 1 },
    by("__repr__", bytesRepr),
    by("__str__", bytesRepr),
    by("__hash__", strHash),
    by("__len__", bytesLen),
    natives.atLeast(by("__getitem__", bytesGetitem), 2),
    natives.atLeast(by("__contains__", bytesContains), 2),
    by("__iter__", strIter),
    by("__add__", nat_num.binDunder(.add, false)),
    by("__mul__", nat_num.binDunder(.mul, false)),
    by("__rmul__", nat_num.binDunder(.mul, true)),
    by("__lt__", nat_num.cmpDunder(.lt)),
    by("__le__", nat_num.cmpDunder(.le)),
    by("__eq__", nat_num.cmpDunder(.eq)),
    by("__ne__", nat_num.cmpDunder(.ne)),
    by("__gt__", nat_num.cmpDunder(.gt)),
    by("__ge__", nat_num.cmpDunder(.ge)),
    by("decode", bytesDecode),
    by("hex", bytesHex),
    by("find", bytesFind),
    by("count", bytesCount),
    natives.atLeast(by("startswith", bytesStartswith), 2),
    natives.atLeast(by("endswith", bytesEndswith), 2),
    // The bytes searches read a bytearray receiver in place, without the prelude's copy.
    ba("find", bytesFind),
    ba("count", bytesCount),
    natives.atLeast(ba("startswith", bytesStartswith), 2),
    natives.atLeast(ba("endswith", bytesEndswith), 2),
    .{ .owner = .{ .class = .bytearray }, .name = "__new__", .func = bytearrayNew, .kind = .static, .min = 1 },
    ba("__repr__", bytesRepr),
    ba("__len__", bytesLen),
    natives.atLeast(ba("__getitem__", bytesGetitem), 2),
    natives.atLeast(ba("__contains__", bytesContains), 2),
    ba("__iter__", strIter),
    ba("__add__", nat_num.binDunder(.add, false)),
    ba("__eq__", nat_num.cmpDunder(.eq)),
    ba("__ne__", nat_num.cmpDunder(.ne)),
    ba("__lt__", nat_num.cmpDunder(.lt)),
    ba("__le__", nat_num.cmpDunder(.le)),
    ba("__gt__", nat_num.cmpDunder(.gt)),
    ba("__ge__", nat_num.cmpDunder(.ge)),
    ba("decode", bytesDecode),
    ba("hex", bytesHex),
    ba("append", bytearrayAppend),
    ba("__setitem__", bytearraySetitem),
    ba("__delitem__", bytearrayDelitem),
    ba("extend", bytearrayExtendNative),
    ba("pop", bytearrayPop),
    ba("clear", bytearrayClear),
    .{ .owner = .native, .name = "str_intern", .func = strIntern, .kind = .function },
    .{ .owner = .native, .name = "str_ascii", .func = strAscii, .kind = .function },
    .{ .owner = .native, .name = "bytes_from_list", .func = bytesFromList, .kind = .function },
    .{ .owner = .native, .name = "bytearray_set", .func = bytearraySet, .kind = .function },
    .{ .owner = .native, .name = "bytearray_splice", .func = bytearraySplice, .kind = .function },
};

fn self(vm: *Vm, a: Args, name: []const u8) Err!Value {
    if (a.count() == 0) return vm.typeError("unbound method str.{s}() needs an argument", .{name});
    const v = a.at(0);
    if (!text.isStr(vm, v)) return vm.typeError("descriptor '{s}' for 'str' objects doesn't apply to a '{s}' object", .{ name, object.typeName(vm, v) });
    return v;
}

fn strArg(vm: *Vm, v: Value, what: []const u8) Err![]const u8 {
    if (!text.isStr(vm, v)) {
        if (what.len == 0) return vm.typeError("must be str, not {s}", .{object.typeName(vm, v)});
        return vm.typeError("{s} must be str, not {s}", .{ what, object.typeName(vm, v) });
    }
    return text.slice(vm, v);
}

// Construction and dunders.

fn strNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls) or !object.isSubclass(vm, cls.asRef(), vm.class(.str))) return vm.typeError("str.__new__(X): X is not a subtype of str", .{});
    if (a.count() > 4) return vm.typeError("str() takes at most 3 arguments ({d} given)", .{a.count() - 1});
    var x: Value = if (a.count() > 1) a.at(1) else .empty;
    var encoding: Value = if (a.count() > 2) a.at(2) else .empty;
    var errors: Value = if (a.count() > 3) a.at(3) else .empty;
    for (a.names, a.kw) |k, v| {
        const key = text.slice(vm, k);
        if (std.mem.eql(u8, key, "object")) x = v else if (std.mem.eql(u8, key, "encoding")) encoding = v else if (std.mem.eql(u8, key, "errors")) errors = v else return vm.typeError("str() got an unexpected keyword argument '{s}'", .{key});
    }
    if (x == .empty) return nat_num.boxAs(vm, cls.asRef(), try text.newStr(vm, ""));
    if (encoding != .empty or errors != .empty) {
        return vm.preludeTail("_str_decode", &.{ cls, x, if (encoding == .empty) Value.none else encoding, if (errors == .empty) Value.none else errors });
    }
    if (try ops.nativeStr(vm, x)) |r| return nat_num.boxAs(vm, cls.asRef(), r);
    // A subclass of str converts through its own `__str__`, which may override str's.
    if (text.isStr(vm, x) and try strOwnStr(vm, x)) {
        return nat_num.boxAs(vm, cls.asRef(), try text.newStr(vm, text.slice(vm, x)));
    }
    return vm.preludeTail("_str_slow", &.{ cls, x });
}

/// Whether the class of `v` takes `__str__` from `str` itself rather than from Python or
/// from `object`, whose `__str__` reads `__repr__`.
fn strOwnStr(vm: *Vm, v: Value) Err!bool {
    const name = vm.name(.__str__);
    const found = try object.lookupClass(vm, object.classOf(vm, v), name) orelse return true;
    const own = try object.lookupClass(vm, vm.class(.str), name) orelse return false;
    assert(own.isRef());
    return found == own;
}

fn strRepr(vm: *Vm, a: Args) Err!Value {
    return text.reprOf(vm, try self(vm, a, "__repr__"));
}

fn strStr(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "__str__");
    if (text.isExactStr(vm, v)) return v;
    return text.newStr(vm, text.slice(vm, v));
}

fn strHash(vm: *Vm, a: Args) Err!Value {
    var v = a.at(0);
    if (v.isRef() and vm.heap.kind(v.asRef()) == .boxed) v = vm.heap.field(v.asRef(), 0).*;
    return num.fromI64(vm, (try ops.hashOf(vm, v)).?);
}

fn strLen(vm: *Vm, a: Args) Err!Value {
    return Value.small(text.len(vm, try self(vm, a, "__len__"))).?;
}

fn strFormat(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "__format__");
    try natives.methodArity(vm, a, "__format__", 1, 1);
    // An empty spec formats a subclass's instance through its own `__str__`.
    if (!text.isExactStr(vm, v) and text.isStr(vm, a.at(1)) and text.slice(vm, a.at(1)).len == 0) {
        return vm.preludeTail("str", &.{a.at(0)});
    }
    return text.formatStr(vm, text.slice(vm, v), try strArg(vm, a.at(1), "format spec"));
}

fn unbox(vm: *Vm, v: Value) Value {
    if (v.isRef() and vm.heap.kind(v.asRef()) == .boxed) return vm.heap.field(v.asRef(), 0).*;
    return v;
}

fn strGetitem(vm: *Vm, a: Args) Err!Value {
    const v = unbox(vm, try self(vm, a, "__getitem__"));
    return try seq.nativeGetItem(vm, v, a.at(1)) orelse vm.preludeTail("_index_getitem", &.{ v, a.at(1) });
}

fn strContains(vm: *Vm, a: Args) Err!Value {
    const v = unbox(vm, try self(vm, a, "__contains__"));
    return .boolean((try seq.nativeContains(vm, v, a.at(1))).?);
}

fn strIter(vm: *Vm, a: Args) Err!Value {
    return (try ops.nativeIterOf(vm, unbox(vm, a.at(0)))).?;
}

// Joining and splitting.

fn strJoin(vm: *Vm, a: Args) Err!Value {
    const sep = try self(vm, a, "join");
    try natives.methodArity(vm, a, "join", 1, 1);
    const it = a.at(1);
    const items = try coll.iterItems(vm, it) orelse return vm.preludeTail("_str_join", &.{ sep, it });
    for (items, 0..) |item, i| {
        if (!text.isStr(vm, item)) return vm.typeError("sequence item {d}: expected str instance, {s} found", .{ i, object.typeName(vm, item) });
    }
    const n = items.len;
    if (n == 0) return text.newStr(vm, "");
    if (n == 1 and text.isExactStr(vm, items[0])) return items[0];
    const sep_bytes = text.slice(vm, sep);
    var total: usize = sep_bytes.len * (n - 1);
    var chars: usize = text.len(vm, sep) * (n - 1);
    for (items) |item| {
        const st = vm.heap.str(text.cellOf(vm, item));
        total += st.len;
        chars += st.chars;
    }
    // An empty result is the shared empty string. A result of one character is a new
    // string, as CPython's join builds it.
    if (total == 0) return text.newStr(vm, "");
    const cell = try text.newBlank(vm, total, chars);
    const out = vm.heap.text(cell);
    var at: usize = 0;
    const again = (try coll.fastItems(vm, it)).?;
    const sep_now = text.slice(vm, sep);
    for (again, 0..) |item, i| {
        if (i > 0) {
            @memcpy(out[at .. at + sep_now.len], sep_now);
            at += sep_now.len;
        }
        const b = text.slice(vm, item);
        @memcpy(out[at .. at + b.len], b);
        at += b.len;
    }
    assert(at == total);
    return .ref(cell);
}

/// Raises TypeError when a method takes more than `max` positional arguments after its
/// receiver.
fn atMost(vm: *Vm, a: Args, name: []const u8, max: usize) Err!void {
    assert(a.count() > 0);
    const n = a.count() - 1;
    if (n <= max) return;
    const plural = if (max == 1) "" else "s";
    return vm.typeError("{s}() takes at most {d} argument{s} ({d} given)", .{ name, max, plural, n });
}

/// A search bound: an int, clamped to `i64` as CPython clamps it to `Py_ssize_t`.
fn boundArg(vm: *Vm, v: Value) Err!i64 {
    const x = unbox(vm, v);
    if (num.toI64(vm, x)) |n| return n;
    if (!num.isInt(vm, x)) {
        return vm.typeError("slice indices must be integers or have an __index__ method", .{});
    }
    assert(!x.isSmall());
    return if (num.isNegative(vm, x)) std.math.minInt(i64) else std.math.maxInt(i64);
}

fn maxsplitArg(vm: *Vm, a: Args, pos: usize) Err!i64 {
    const v = natives.opt(vm, a, pos, "maxsplit", Value.small(-1).?);
    return num.toI64(vm, unbox(vm, v)) orelse vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, v)});
}

/// The pieces of `str.split`, found one at a time so a first pass counts them and a second
/// stores them. `sep` null splits on runs of whitespace.
const Splitter = struct {
    bytes: []const u8,
    sep: ?[]const u8,
    maxsplit: i64,
    i: usize = 0,
    count: i64 = 0,
    done: bool = false,

    const Span = struct { start: usize, end: usize };

    fn next(sp: *Splitter) ?Span {
        if (sp.done) return null;
        const bytes = sp.bytes;
        const sep = sp.sep orelse return sp.nextWord();
        assert(sep.len > 0);
        const start = sp.i;
        const last = sp.maxsplit >= 0 and sp.count >= sp.maxsplit;
        const at = if (last) null else text.find(bytes, sep, start);
        const end = at orelse {
            sp.done = true;
            return .{ .start = start, .end = bytes.len };
        };
        sp.i = end + sep.len;
        sp.count += 1;
        return .{ .start = start, .end = end };
    }

    fn nextWord(sp: *Splitter) ?Span {
        const bytes = sp.bytes;
        var i = sp.i;
        // ASCII bytes take the table without a call, and other bytes decode.
        while (i < bytes.len) {
            const c = bytes[i];
            if (c < 0x80) {
                if (!ascii_space[c]) break;
                i += 1;
                continue;
            }
            const n = spaceAt(bytes, i);
            if (n == 0) break;
            i += n;
        }
        if (i >= bytes.len) {
            sp.done = true;
            return null;
        }
        if (sp.maxsplit >= 0 and sp.count >= sp.maxsplit) {
            // The rest keeps its trailing whitespace, as CPython's split_whitespace keeps it.
            sp.done = true;
            return .{ .start = i, .end = bytes.len };
        }
        var j = i;
        while (j < bytes.len) {
            const c = bytes[j];
            if (c < 0x80) {
                if (ascii_space[c]) break;
                j += 1;
                continue;
            }
            if (spaceAt(bytes, j) != 0) break;
            j += text.cpLen(c);
        }
        sp.i = j;
        sp.count += 1;
        assert(j > i);
        return .{ .start = i, .end = j };
    }
};

/// The count of words in ASCII `bytes` split at whitespace: the bytes that are not
/// whitespace and follow whitespace or the start, counted 64 at a time.
fn countWords(bytes: []const u8) u32 {
    const V = @Vector(64, u8);
    var n: u32 = 0;
    // Bit 0 holds whether the byte before the block is whitespace, as the start counts.
    var before: u64 = 1;
    var i: usize = 0;
    while (i + 64 <= bytes.len) : (i += 64) {
        const x: V = bytes[i..][0..64].*;
        // Whitespace is the space, 0x09 to 0x0D and 0x1C to 0x1F, as `ascii_space` lists it.
        const blank: u64 = @bitCast(x == @as(V, @splat(' ')));
        const controls: u64 = @bitCast(x -% @as(V, @splat(0x09)) < @as(V, @splat(5)));
        const separators: u64 = @bitCast(x -% @as(V, @splat(0x1C)) < @as(V, @splat(4)));
        const space = blank | controls | separators;
        n += @popCount(~space & ((space << 1) | before));
        before = space >> 63;
    }
    var prev = before == 1;
    for (bytes[i..]) |c| {
        const now = ascii_space[c];
        if (prev and !now) n += 1;
        prev = now;
    }
    assert(n <= bytes.len);
    return n;
}

/// The byte length of the whitespace code point at `i`, or 0 when it is not whitespace.
fn spaceAt(bytes: []const u8, i: usize) usize {
    const b = bytes[i];
    if (b < 0x80) return @intFromBool(ascii_space[b]);
    var j = i;
    if (!text.isSpace(text.nextCp(bytes, &j))) return 0;
    return j - i;
}

const ascii_space: [128]bool = blk: {
    var t: [128]bool = @splat(false);
    for ([_]u8{ ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x1f }) |c| t[c] = true;
    break :blk t;
};

fn strSplit(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "split");
    try natives.keywords(vm, a, "split", &.{ "sep", "maxsplit" });
    try atMost(vm, a, "split", 2);
    const sep = natives.opt(vm, a, 1, "sep", .none);
    const maxsplit = try maxsplitArg(vm, a, 2);
    const what = "must be str or None, not";
    const sep_text: ?[]const u8 = if (sep == .none) null else try strArg(vm, sep, what);
    if (sep_text) |t| if (t.len == 0) return vm.raiseMsg(.ValueError, "empty separator");
    // The heap moves only between instructions, so these bytes stay put while pieces
    // allocate. A collection retries the whole call.
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    const ascii = bytes.len == text.len(vm, v);
    const n: u32 = if (ascii and sep_text == null and maxsplit < 0) countWords(bytes) else blk: {
        var counter: Splitter = .{ .bytes = bytes, .sep = sep_text, .maxsplit = maxsplit };
        var count: u32 = 0;
        while (counter.next()) |_| count += 1;
        break :blk count;
    };
    const out = try coll.newList(vm, &.{});
    if (n == 0) return out;
    try coll.listReserve(vm, out.asRef(), n);
    const items = vm.heap.values(vm.heap.field(out.asRef(), coll.L.items).asRef());
    var sp: Splitter = .{ .bytes = bytes, .sep = sep_text, .maxsplit = maxsplit };
    var k: u32 = 0;
    while (sp.next()) |span| : (k += 1) {
        const whole = span.start == 0 and span.end == bytes.len and text.isExactStr(vm, v);
        items[k] = if (whole) v else try text.newSub(vm, bytes[span.start..span.end], ascii);
    }
    assert(k == n);
    coll.listSetLen(vm, out.asRef(), n);
    return out;
}

fn strRsplit(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "rsplit");
    try natives.keywords(vm, a, "rsplit", &.{ "sep", "maxsplit" });
    try atMost(vm, a, "rsplit", 2);
    const sep = natives.opt(vm, a, 1, "sep", .none);
    const maxsplit = try maxsplitArg(vm, a, 2);
    // A separator of one code unit cannot overlap itself, so splitting from either end
    // finds the same pieces. A longer one, as "bb" in "abbbc", splits from the right.
    const symmetric = sep == .none or (text.isStr(vm, sep) and text.slice(vm, sep).len == 1);
    if (maxsplit < 0 and symmetric) return strSplit(vm, a);
    return vm.preludeTail("_str_rsplit", &.{ v, sep, try num.fromI64(vm, maxsplit) });
}

fn strSplitlines(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "splitlines");
    try atMost(vm, a, "splitlines", 1);
    const keep = ops.fastTruth(vm, natives.opt(vm, a, 1, "keepends", .false)) orelse false;
    try vm.chargePass(text.slice(vm, v).len);
    const out = try coll.newList(vm, &.{});
    var i: usize = 0;
    var start: usize = 0;
    while (true) {
        const bytes = text.slice(vm, v);
        if (i >= bytes.len) break;
        var j = i;
        const c = text.nextCp(bytes, &j);
        const is_break = switch (c) {
            '\n', '\r', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x85, 0x2028, 0x2029 => true,
            else => false,
        };
        if (!is_break) {
            i = j;
            continue;
        }
        var end = j;
        if (c == '\r' and end < bytes.len and bytes[end] == '\n') end += 1;
        try coll.listAppend(vm, out.asRef(), try text.newStrFromHeap(vm, v, start, if (keep) end else i));
        i = end;
        start = end;
    }
    const bytes = text.slice(vm, v);
    if (start < bytes.len) try coll.listAppend(vm, out.asRef(), try text.newStrFromHeap(vm, v, start, bytes.len));
    return out;
}

fn stripChars(vm: *Vm, a: Args, name: []const u8, left: bool, right: bool) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 0, 1);
    const chars = natives.opt(vm, a, 1, "", .none);
    if (chars != .none and !text.isStr(vm, chars)) return vm.typeError("{s} arg must be None or str", .{name});
    const bytes = text.slice(vm, v);
    var start: usize = 0;
    var end: usize = bytes.len;
    const set: ?[]const u8 = if (chars == .none) null else text.slice(vm, chars);
    if (left) {
        while (start < end) {
            var j = start;
            const c = text.nextCp(bytes, &j);
            if (!inSet(set, c)) break;
            if (set) |chars_| if (chars_.len >= long_set) try vm.charge(chars_.len / long_set);
            start = j;
        }
    }
    if (right) {
        while (end > start) {
            var k = end - 1;
            while (k > start and bytes[k] & 0xC0 == 0x80) k -= 1;
            var kk = k;
            const c = text.nextCp(bytes, &kk);
            if (!inSet(set, c)) break;
            if (set) |chars_| if (chars_.len >= long_set) try vm.charge(chars_.len / long_set);
            end = k;
        }
    }
    try vm.chargePass(bytes.len - (end - start));
    if (start == 0 and end == bytes.len and text.isExactStr(vm, v)) return v;
    return text.newStrFromHeap(vm, v, start, end);
}

/// The bytes of a `strip` set from which each stripped character charges for its search.
const long_set = 64;

fn inSet(set: ?[]const u8, c: u21) bool {
    const chars = set orelse return text.isSpace(c);
    var i: usize = 0;
    while (i < chars.len) if (text.nextCp(chars, &i) == c) return true;
    return false;
}

fn strStrip(vm: *Vm, a: Args) Err!Value {
    return stripChars(vm, a, "strip", true, true);
}

fn strLstrip(vm: *Vm, a: Args) Err!Value {
    return stripChars(vm, a, "lstrip", true, false);
}

fn strRstrip(vm: *Vm, a: Args) Err!Value {
    return stripChars(vm, a, "rstrip", false, true);
}

fn strReplace(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "replace");
    try natives.keywords(vm, a, "replace", &.{"count"});
    if (a.count() < 3) return vm.typeError("replace expected at least 2 arguments, got {d}", .{a.count() - 1});
    const old = try strArg(vm, a.at(1), "replace() argument 1");
    _ = try strArg(vm, a.at(2), "replace() argument 2");
    const count_v = natives.opt(vm, a, 3, "count", Value.small(-1).?);
    var count = num.toI64(vm, unbox(vm, count_v)) orelse -1;
    if (count < 0) count = std.math.maxInt(i64);
    var b = text.Buf.init(vm);
    defer b.deinit();
    const bytes = text.slice(vm, v);
    const new = text.slice(vm, a.at(2));
    if (old.len == 0) {
        var i: usize = 0;
        var n: i64 = 0;
        while (true) {
            if (n < count) {
                try b.add(new);
                n += 1;
            }
            if (i >= bytes.len) break;
            const j = i + text.cpLen(bytes[i]);
            try b.add(bytes[i..j]);
            i = j;
        }
        return b.toStr();
    }
    try vm.chargePass(bytes.len);
    return replaceAll(vm, v, .{ .old = old, .new = new, .count = count });
}

const Replace = struct { old: []const u8, new: []const u8, count: i64 };

/// `str.replace` for a nonempty `old`: one pass counts the matches, and a second writes the
/// result into a string cell of the exact size.
fn replaceAll(vm: *Vm, v: Value, r: Replace) Err!Value {
    assert(r.old.len > 0);
    assert(r.count >= 0);
    const bytes = text.slice(vm, v);
    var n: i64 = 0;
    var i: usize = 0;
    while (n < r.count) : (n += 1) {
        const at = text.find(bytes, r.old, i) orelse break;
        i = at + r.old.len;
    }
    if (n == 0) return if (text.isExactStr(vm, v)) v else text.newStr(vm, bytes);
    const un: usize = @intCast(n);
    const size = bytes.len - un * r.old.len + un * r.new.len;
    const chars = text.len(vm, v) - un * text.countChars(r.old) + un * text.countChars(r.new);
    if (size == 0) return text.newStr(vm, "");
    const cell = try text.newBlank(vm, size, chars);
    replaceWrite(vm.heap.text(cell), bytes, r, un);
    return .ref(cell);
}

/// Writes `bytes` with its first `n` matches of `r.old` replaced into `out`, which has the
/// exact size of the result.
fn replaceWrite(out: []u8, bytes: []const u8, r: Replace, n: usize) void {
    var at: usize = 0;
    var i: usize = 0;
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const found = text.find(bytes, r.old, i).?;
        @memcpy(out[at..][0 .. found - i], bytes[i..found]);
        at += found - i;
        @memcpy(out[at..][0..r.new.len], r.new);
        at += r.new.len;
        i = found + r.old.len;
    }
    assert(at + bytes.len - i == out.len);
    @memcpy(out[at..], bytes[i..]);
}

const Bounds = struct { start: usize, end: usize, cstart: u32 };

/// Byte bounds of the code point range `[start:end]` that find-like methods take.
fn searchBounds(vm: *Vm, a: Args, v: Value, pos: usize) Err!?Bounds {
    const n: i64 = text.len(vm, v);
    var start: i64 = 0;
    var end: i64 = n;
    const sv = natives.opt(vm, a, pos, "", .none);
    const ev = natives.opt(vm, a, pos + 1, "", .none);
    if (sv != .none) start = try boundArg(vm, sv);
    if (ev != .none) end = try boundArg(vm, ev);
    if (start < 0) start = @max(0, start + n);
    if (end < 0) end = @max(0, end + n);
    if (end > n) end = n;
    if (start > n) return null;
    if (end < start) return null;
    const bytes = text.slice(vm, v);
    const ascii = bytes.len == n;
    // The ends of the string need no walk over its code points.
    const plain_start = ascii or start == 0;
    const plain_end = ascii or end == n;
    const bs: usize = if (plain_start) @intCast(start) else text.offsetIn(bytes, @intCast(start));
    const ee: usize = if (ascii) @intCast(end) else bytes.len;
    const be: usize = if (plain_end) ee else text.offsetIn(bytes, @intCast(end));
    if (!plain_start) try vm.chargePass(bs);
    if (!plain_end) try vm.chargePass(be);
    return .{ .start = bs, .end = be, .cstart = @intCast(start) };
}

fn findImpl(vm: *Vm, a: Args, name: []const u8, reverse: bool, raise: bool) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 1, 3);
    const sub = try strArg(vm, a.at(1), "");
    _ = sub;
    const bounds = try searchBounds(vm, a, v, 2) orelse {
        if (raise) return vm.raiseMsg(.ValueError, "substring not found");
        return Value.small(-1).?;
    };
    const bytes = text.slice(vm, v)[0..bounds.end];
    const needle = text.slice(vm, a.at(1));
    const at = if (reverse) blk: {
        if (needle.len > bytes.len - bounds.start) break :blk null;
        break :blk search.findLast(bytes[bounds.start..], needle);
    } else text.find(bytes, needle, bounds.start);
    // Only the bytes the search passed over count, so a scan from match to match stays linear.
    const passed = if (at) |i| (if (reverse) bytes.len - bounds.start - i else i - bounds.start) else bytes.len - bounds.start;
    try vm.chargePass(passed);
    if (at) |found| {
        const byte_at = if (reverse) bounds.start + found else found;
        assert(byte_at >= bounds.start);
        // An ASCII string indexes characters by byte. Otherwise count only from the start.
        if (text.slice(vm, v).len == text.len(vm, v)) return Value.small(byte_at).?;
        const counted = text.countChars(text.slice(vm, v)[bounds.start..byte_at]);
        return Value.small(bounds.cstart + counted).?;
    }
    if (raise) return vm.raiseMsg(.ValueError, "substring not found");
    return Value.small(-1).?;
}

fn strFind(vm: *Vm, a: Args) Err!Value {
    return findImpl(vm, a, "find", false, false);
}

fn strRfind(vm: *Vm, a: Args) Err!Value {
    return findImpl(vm, a, "rfind", true, false);
}

fn strIndex(vm: *Vm, a: Args) Err!Value {
    return findImpl(vm, a, "index", false, true);
}

fn strRindex(vm: *Vm, a: Args) Err!Value {
    return findImpl(vm, a, "rindex", true, true);
}

fn strCount(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "count");
    try natives.methodArity(vm, a, "count", 1, 3);
    _ = try strArg(vm, a.at(1), "");
    const bounds = try searchBounds(vm, a, v, 2) orelse return Value.small(0).?;
    const bytes = text.slice(vm, v)[bounds.start..bounds.end];
    const needle = text.slice(vm, a.at(1));
    try vm.chargePass(bytes.len);
    if (needle.len == 0) return Value.small(text.countChars(bytes) + 1).?;
    var n: i64 = 0;
    var i: usize = 0;
    while (text.find(bytes, needle, i)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return Value.small(n).?;
}

fn affix(vm: *Vm, a: Args, name: []const u8, end: bool) Err!Value {
    // One string prefix or suffix and no bounds, the common call, reads each cell once.
    if (a.count() == 2 and a.names.len == 0) {
        const sc = text.cellOf(vm, a.at(0));
        const wc = text.cellOf(vm, a.at(1));
        if (sc != 0 and wc != 0) {
            const bytes = vm.heap.text(sc);
            const p = vm.heap.text(wc);
            try vm.chargePass(@min(bytes.len, p.len));
            if (end) return .boolean(std.mem.endsWith(u8, bytes, p));
            return .boolean(std.mem.startsWith(u8, bytes, p));
        }
    }
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 1, 3);
    const want = a.at(1);
    // Without start and end, the bounds cover the whole string.
    const whole: Bounds = .{ .start = 0, .end = text.slice(vm, v).len, .cstart = 0 };
    const found = if (a.count() == 2) whole else try searchBounds(vm, a, v, 2);
    const bounds = found orelse return .false;
    const bytes = text.slice(vm, v)[bounds.start..bounds.end];
    if (want.isRef() and vm.heap.kind(want.asRef()) == .tuple) {
        for (object.tupleItems(vm, want.asRef())) |w| {
            if (!text.isStr(vm, w)) return vm.typeError("tuple for {s} must only contain str, not {s}", .{ name, object.typeName(vm, w) });
            const p = text.slice(vm, w);
            try vm.chargePass(@min(bytes.len, p.len));
            if (if (end) std.mem.endsWith(u8, bytes, p) else std.mem.startsWith(u8, bytes, p)) return .true;
        }
        return .false;
    }
    if (!text.isStr(vm, want)) return vm.typeError("{s} first arg must be str or a tuple of str, not {s}", .{ name, object.typeName(vm, want) });
    const p = text.slice(vm, want);
    try vm.chargePass(@min(bytes.len, p.len));
    return .boolean(if (end) std.mem.endsWith(u8, bytes, p) else std.mem.startsWith(u8, bytes, p));
}

fn strStartswith(vm: *Vm, a: Args) Err!Value {
    return affix(vm, a, "startswith", false);
}

fn strEndswith(vm: *Vm, a: Args) Err!Value {
    return affix(vm, a, "endswith", true);
}

// Case.

const CaseMode = enum { upper, lower, swap, capitalize, title };

/// One code point's case mapping: a code point, or `SS` or `Ss` for U+00DF.
const CaseOut = struct { cp: u21, ss: ?*const [2]u8 };

/// The case of `c` under `mode`, where `first` marks the first code point and `prev_cased`
/// says the previous one was cased.
fn caseOf(mode: CaseMode, c: u21, first: bool, prev_cased: bool) CaseOut {
    const out: u21 = switch (mode) {
        .upper => text.upperCp(c),
        .lower => text.lowerCp(c),
        .swap => if (text.isUpperCp(c)) text.lowerCp(c) else text.upperCp(c),
        .capitalize => if (first) text.upperCp(c) else text.lowerCp(c),
        .title => if (prev_cased) text.lowerCp(c) else text.upperCp(c),
    };
    if (c != 0xdf) return .{ .cp = out, .ss = null };
    const sharp = switch (mode) {
        .upper, .swap => true,
        .lower => false,
        .capitalize => first,
        .title => !prev_cased,
    };
    if (!sharp) return .{ .cp = out, .ss = null };
    return .{ .cp = out, .ss = if (mode == .title or mode == .capitalize) "Ss" else "SS" };
}

fn isCased(c: u21) bool {
    return text.isAlphaCp(c) and (text.isUpperCp(c) or text.isLowerCp(c) or c > 0x7f);
}

/// Writes the case mapping of `bytes` into `out`, or only measures it when `out` is null.
/// Returns the byte count and the code point count, or null when `out` is too short.
fn caseMap(mode: CaseMode, bytes: []const u8, out: ?[]u8) ?struct { usize, usize } {
    if (out) |o| if (mode == .upper or mode == .lower) return simpleCase(mode == .upper, bytes, o);
    var i: usize = 0;
    var at: usize = 0;
    var chars: usize = 0;
    var first = true;
    var prev_cased = false;
    const simple = mode == .upper or mode == .lower;
    const room = if (out) |o| o.len else std.math.maxInt(usize);
    while (i < bytes.len) {
        if (simple and bytes[i] < 0x80) {
            // ASCII maps by one bit and leaves the code point count alone.
            var j = i;
            while (j < bytes.len and bytes[j] < 0x80) j += 1;
            if (at + (j - i) > room) return null;
            if (out) |o| asciiCase(o[at..][0 .. j - i], bytes[i..j], mode == .upper);
            at += j - i;
            chars += j - i;
            i = j;
            continue;
        }
        const start = i;
        const c = text.nextCp(bytes, &i);
        const m = caseOf(mode, c, first, prev_cased);
        var tmp: [4]u8 = undefined;
        // A code point that maps to itself keeps its bytes.
        const same = m.ss == null and m.cp == c;
        const encoded = if (same) bytes[start..i] else tmp[0..text.encodeCp(m.cp, &tmp)];
        const piece: []const u8 = m.ss orelse encoded;
        if (at + piece.len > room) return null;
        if (out) |o| @memcpy(o[at..][0..piece.len], piece);
        at += piece.len;
        chars += if (m.ss == null) 1 else 2;
        first = false;
        if (mode == .title) prev_cased = isCased(c);
    }
    assert(chars <= at);
    return .{ at, chars };
}

comptime {
    for ([_]u21{ 0x800, 0xd800, 0xefff, 0x10000, 0x10ffff }) |c| {
        assert(text.upperCp(c) == c);
        assert(text.lowerCp(c) == c);
    }
}

/// `caseMap` for upper and lower case into `out`, a byte at a time with no calls for ASCII
/// and no copy calls for the short pieces of other code points.
fn simpleCase(upper: bool, bytes: []const u8, out: []u8) ?struct { usize, usize } {
    const from: u8 = if (upper) 'a' else 'A';
    const V = @Vector(16, u8);
    var i: usize = 0;
    var at: usize = 0;
    var chars: usize = 0;
    while (i < bytes.len) {
        if (i + 16 <= bytes.len and at + 16 <= out.len) {
            // The ASCII bytes before the first other byte of the next sixteen map at once. All
            // sixteen lanes are stored, and the pieces after the ASCII ones overwrite the rest,
            // since every later write starts at or past the new `at`.
            const x: V = bytes[i..][0..16].*;
            const wide: u16 = @bitCast(x >= @as(V, @splat(0x80)));
            if (wide != 0) if (latinChunk(upper, bytes, i, out[at..][0..16])) |done| {
                i += done.bytes;
                at += done.bytes;
                chars += done.chars;
                continue;
            };
            const k: usize = if (wide == 0) 16 else @ctz(wide);
            const hit = (x -% @as(V, @splat(from))) < @as(V, @splat(26));
            out[at..][0..16].* = @select(u8, hit, x ^ @as(V, @splat(0x20)), x);
            i += k;
            at += k;
            chars += k;
            if (k == 16) continue;
        } else if (bytes[i] < 0x80) {
            if (at >= out.len) return null;
            const b = bytes[i];
            out[at] = if (b -% from < 26) b ^ 0x20 else b;
            i += 1;
            at += 1;
            chars += 1;
            continue;
        }
        assert(bytes[i] >= 0x80);
        const lead = bytes[i];
        // Neither mapping changes a code point from U+0800 to U+EFFF, whose lead bytes are
        // 0xE0 to 0xEE, or past U+FFFF, so those sequences keep their bytes undecoded.
        if ((lead >= 0xe0 and lead <= 0xee) or lead >= 0xf0) {
            const n: usize = if (lead >= 0xf0) 4 else 3;
            if (at + n > out.len) return null;
            for (bytes[i..][0..n], out[at..][0..n]) |x, *y| y.* = x;
            i += n;
            at += n;
            chars += 1;
            continue;
        }
        const start = i;
        const c = text.nextCp(bytes, &i);
        chars += 1;
        if (upper and c == 0xdf) {
            if (at + 2 > out.len) return null;
            out[at] = 'S';
            out[at + 1] = 'S';
            at += 2;
            chars += 1;
            continue;
        }
        const m = if (upper) text.upperCp(c) else text.lowerCp(c);
        var tmp: [4]u8 = undefined;
        const piece = if (m == c) bytes[start..i] else tmp[0..text.encodeCp(m, &tmp)];
        if (at + piece.len > out.len) return null;
        for (piece, out[at..][0..piece.len]) |x, *y| y.* = x;
        at += piece.len;
    }
    assert(chars <= at);
    return .{ at, chars };
}

/// Maps the sixteen bytes of `bytes` at `i`, which starts a code point, into `out` and returns
/// the bytes before a sequence that ends past them, with their code point count, when every
/// two-byte sequence among them is Latin-1. ASCII letters flip one bit, and the Latin-1
/// letters change their second byte by 0x20, as `text.upperCp` and `text.lowerCp` map them.
/// Other sequences keep their bytes: U+0080 to U+00BF, three-byte sequences below U+F000, and
/// four-byte ones. Returns null and writes
/// nothing when a sequence needs `simpleCase`'s other paths: a lead from 0xC4 to 0xDF, 0xEF,
/// or the upper case of µ, ß and ÿ, which change their length or lead.
fn latinChunk(upper: bool, bytes: []const u8, i: usize, out: *[16]u8) ?struct { bytes: usize, chars: usize } {
    const V = @Vector(16, u8);
    const x: V = bytes[i..][0..16].*;
    // The byte before each lane. The byte before `i` ends a code point, so it is no lead.
    const prev: V = if (i > 0) bytes[i - 1 ..][0..16].* else std.simd.shiftElementsRight(x, 1, 0);
    const splat = struct {
        fn of(b: u8) V {
            return @splat(b);
        }
    }.of;
    const other_lead = ((x -% splat(0xc4)) < splat(0x1c)) | (x == splat(0xef));
    const after_c3 = prev == splat(0xc3);
    const special = if (upper)
        (after_c3 & ((x == splat(0xbf)) | (x == splat(0x9f)))) |
            ((prev == splat(0xc2)) & (x == splat(0xb5)))
    else
        @as(@Vector(16, bool), @splat(false));
    if (@reduce(.Or, other_lead | special)) return null;
    const from: u8 = if (upper) 'a' else 'A';
    const ascii = (x -% splat(from)) < splat(26);
    // Upper case moves U+00E0 to U+00FE down, and lower case U+00C0 to U+00DE up, past × and ÷.
    const low: u8 = if (upper) 0xa0 else 0x80;
    const latin = after_c3 & ((x -% splat(low)) < splat(0x1f)) & (x != splat(low + 0x17));
    const shifted = if (upper) x -% splat(0x20) else x +% splat(0x20);
    out.* = @select(u8, latin, shifted, @select(u8, ascii, x ^ splat(0x20), x));
    // A sequence that ends past the lanes waits for the next pass, which starts at its lead.
    // The lanes stored past it hold its bytes, which that pass rewrites.
    const tail = bytes[i + 13 ..][0..3];
    const n: usize = if (tail[2] >= 0xc0) 15 else if (tail[1] >= 0xe0) 14 else if (tail[0] >= 0xf0)
        13
    else
        16;
    const continuation: u16 = @bitCast((x & splat(0xc0)) == splat(0x80));
    const kept: u16 = @truncate((@as(u17, 1) << @intCast(n)) - 1);
    assert(n >= 13);
    return .{ .bytes = n, .chars = n - @popCount(continuation & kept) };
}

/// The ASCII upper or lower case of `src` into `dst`, sixteen bytes at a time.
fn asciiCase(dst: []u8, src: []const u8, upper: bool) void {
    assert(dst.len == src.len);
    const V = @Vector(16, u8);
    const from: u8 = if (upper) 'a' else 'A';
    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        const x: V = src[i..][0..16].*;
        const hit = (x -% @as(V, @splat(from))) < @as(V, @splat(26));
        dst[i..][0..16].* = @select(u8, hit, x ^ @as(V, @splat(0x20)), x);
    }
    while (i < src.len) : (i += 1) {
        const b = src[i];
        dst[i] = if (b -% from < 26) b ^ 0x20 else b;
    }
}

fn mapCase(vm: *Vm, a: Args, name: []const u8, mode: CaseMode) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 0, 0);
    const bytes = text.slice(vm, v);
    if (bytes.len == 0) return text.newStr(vm, "");
    // Most mappings keep each code point's byte length or shorten it, so one pass writes
    // into a cell of the source's size and gives back what it did not use. A longer
    // result measures first and writes again.
    const cell = try text.newBlank(vm, bytes.len, 0);
    if (caseMap(mode, bytes, vm.heap.text(cell))) |r| {
        const size, const chars = r;
        assert(size > 0);
        vm.heap.shrinkLast(cell, @intCast(@sizeOf(heap_mod.Str) + size));
        const st = vm.heap.str(cell);
        st.len = @intCast(size);
        st.chars = @intCast(chars);
        return .ref(cell);
    }
    const size, const chars = caseMap(mode, bytes, null).?;
    const long = try text.newBlank(vm, size, chars);
    _ = caseMap(mode, bytes, vm.heap.text(long)).?;
    return .ref(long);
}

fn strUpper(vm: *Vm, a: Args) Err!Value {
    return mapCase(vm, a, "upper", .upper);
}

fn strLower(vm: *Vm, a: Args) Err!Value {
    return mapCase(vm, a, "lower", .lower);
}

fn strCasefold(vm: *Vm, a: Args) Err!Value {
    const v = try mapCase(vm, a, "casefold", .lower);
    const bytes = text.slice(vm, v);
    if (std.mem.indexOf(u8, bytes, "\xc3\x9f") == null) return v;
    var b = text.Buf.init(vm);
    defer b.deinit();
    var i: usize = 0;
    while (i < bytes.len) {
        const c = text.nextCp(bytes, &i);
        if (c == 0xdf) try b.add("ss") else try b.cp(c);
    }
    return b.toStr();
}

fn strSwapcase(vm: *Vm, a: Args) Err!Value {
    return mapCase(vm, a, "swapcase", .swap);
}

fn strCapitalize(vm: *Vm, a: Args) Err!Value {
    return mapCase(vm, a, "capitalize", .capitalize);
}

fn strTitle(vm: *Vm, a: Args) Err!Value {
    return mapCase(vm, a, "title", .title);
}

// Class tests.

fn allChars(vm: *Vm, a: Args, name: []const u8, comptime pred: fn (u21) bool) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 0, 0);
    const bytes = text.slice(vm, v);
    if (bytes.len == 0) return .false;
    var i: usize = 0;
    const all = while (i < bytes.len) {
        if (!pred(text.nextCp(bytes, &i))) break false;
    } else true;
    try vm.chargePass(i);
    return .boolean(all);
}

fn isNumericCp(c: u21) bool {
    if (text.isDigitCp(c)) return true;
    return c == 0xb2 or c == 0xb3 or c == 0xb9 or (c >= 0xbc and c <= 0xbe) or (c >= 0x2150 and c <= 0x2189) or (c >= 0x2460 and c <= 0x249b) or (c >= 0x2070 and c <= 0x2079) or (c >= 0x2080 and c <= 0x2089) or c == 0x3007 or (c >= 0x4e00 and std.mem.indexOfScalar(u21, &.{ 0x4e00, 0x4e8c, 0x4e09, 0x56db, 0x4e94, 0x516d, 0x4e03, 0x516b, 0x4e5d, 0x5341 }, c) != null);
}

fn isAlnumCp(c: u21) bool {
    return text.isAlphaCp(c) or isNumericCp(c);
}

fn isAsciiCp(c: u21) bool {
    return c < 0x80;
}

fn isPrintableCp(c: u21) bool {
    return text.isPrintable(c) or c == ' ';
}

fn strIsdigit(vm: *Vm, a: Args) Err!Value {
    return allChars(vm, a, "isdigit", text.isDigitCp);
}

fn strIsnumeric(vm: *Vm, a: Args) Err!Value {
    return allChars(vm, a, "isnumeric", isNumericCp);
}

fn strIsalpha(vm: *Vm, a: Args) Err!Value {
    return allChars(vm, a, "isalpha", text.isAlphaCp);
}

fn strIsalnum(vm: *Vm, a: Args) Err!Value {
    return allChars(vm, a, "isalnum", isAlnumCp);
}

fn strIsspace(vm: *Vm, a: Args) Err!Value {
    return allChars(vm, a, "isspace", text.isSpace);
}

fn strIsascii(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "isascii");
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    for (bytes) |c| if (c >= 0x80) return .false;
    return .true;
}

fn strIsprintable(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "isprintable");
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    var i: usize = 0;
    while (i < bytes.len) if (!isPrintableCp(text.nextCp(bytes, &i))) return .false;
    return .true;
}

fn strIsidentifier(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "isidentifier");
    try vm.chargePass(text.slice(vm, v).len);
    return .boolean(nat_ucd.isIdentifier(text.slice(vm, v)));
}

fn caseTest(vm: *Vm, a: Args, name: []const u8, upper: bool) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 0, 0);
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    var cased = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = text.nextCp(bytes, &i);
        if (upper and text.isLowerCp(c)) return .false;
        if (!upper and text.isUpperCp(c)) return .false;
        if (text.isUpperCp(c) or text.isLowerCp(c)) cased = true;
    }
    return .boolean(cased);
}

fn strIsupper(vm: *Vm, a: Args) Err!Value {
    return caseTest(vm, a, "isupper", true);
}

fn strIslower(vm: *Vm, a: Args) Err!Value {
    return caseTest(vm, a, "islower", false);
}

fn strIstitle(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "istitle");
    try natives.methodArity(vm, a, "istitle", 0, 0);
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    var cased = false;
    var prev_cased = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = text.nextCp(bytes, &i);
        if (text.isUpperCp(c)) {
            if (prev_cased) return .false;
            prev_cased = true;
            cased = true;
        } else if (text.isLowerCp(c)) {
            if (!prev_cased) return .false;
            prev_cased = true;
            cased = true;
        } else prev_cased = false;
    }
    return .boolean(cased);
}

// Padding.

fn padImpl(vm: *Vm, a: Args, name: []const u8, alignment: u8) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 1, 2);
    const width = num.toI64(vm, unbox(vm, a.at(1))) orelse return vm.typeError("'{s}' object cannot be interpreted as an integer", .{object.typeName(vm, a.at(1))});
    var fill: u21 = ' ';
    if (a.count() > 2) {
        const f = a.at(2);
        if (!text.isStr(vm, f) or text.len(vm, f) != 1) return vm.typeError("The fill character must be exactly one character long", .{});
        var i: usize = 0;
        fill = text.nextCp(text.slice(vm, f), &i);
    }
    const n = text.len(vm, v);
    if (width <= n) {
        if (text.isExactStr(vm, v)) return v;
        return text.newStr(vm, text.slice(vm, v));
    }
    var b = text.Buf.init(vm);
    defer b.deinit();
    const extra: usize = @intCast(width - n);
    var left: usize = 0;
    switch (alignment) {
        '<' => left = 0,
        '>' => left = extra,
        else => left = extra / 2 + (extra & @as(usize, @intCast(width & 1))),
    }
    try b.repeat(fill, left);
    try b.add(text.slice(vm, v));
    try b.repeat(fill, extra - left);
    return b.toStr();
}

fn strCenter(vm: *Vm, a: Args) Err!Value {
    return padImpl(vm, a, "center", '^');
}

fn strLjust(vm: *Vm, a: Args) Err!Value {
    return padImpl(vm, a, "ljust", '<');
}

fn strRjust(vm: *Vm, a: Args) Err!Value {
    return padImpl(vm, a, "rjust", '>');
}

fn strZfill(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "zfill");
    try natives.methodArity(vm, a, "zfill", 1, 1);
    const width = num.toI64(vm, unbox(vm, a.at(1))) orelse 0;
    const n = text.len(vm, v);
    const bytes = text.slice(vm, v);
    if (width <= n) return text.newStr(vm, bytes);
    var b = text.Buf.init(vm);
    defer b.deinit();
    var rest = bytes;
    if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) {
        try b.byte(rest[0]);
        rest = rest[1..];
    }
    try b.repeat('0', @intCast(width - n));
    try b.add(rest);
    return b.toStr();
}

fn partitionImpl(vm: *Vm, a: Args, name: []const u8, reverse: bool) Err!Value {
    const v = try self(vm, a, name);
    try natives.methodArity(vm, a, name, 1, 1);
    const sep = try strArg(vm, a.at(1), "");
    if (sep.len == 0) return vm.raiseMsg(.ValueError, "empty separator");
    const bytes = text.slice(vm, v);
    try vm.chargePass(bytes.len);
    const at = if (reverse) search.findLast(bytes, sep) else search.find(bytes, sep, 0);
    const empty = try text.newStr(vm, "");
    if (at) |i| {
        const n = sep.len;
        const before = try text.newStrFromHeap(vm, v, 0, i);
        const after = try text.newStrFromHeap(vm, v, i + n, text.slice(vm, v).len);
        return object.newTuple(vm, &.{ before, a.at(1), after });
    }
    const whole = if (text.isExactStr(vm, v)) v else try text.newStr(vm, text.slice(vm, v));
    if (reverse) return object.newTuple(vm, &.{ empty, empty, whole });
    return object.newTuple(vm, &.{ whole, empty, empty });
}

fn strPartition(vm: *Vm, a: Args) Err!Value {
    return partitionImpl(vm, a, "partition", false);
}

fn strRpartition(vm: *Vm, a: Args) Err!Value {
    return partitionImpl(vm, a, "rpartition", true);
}

fn strExpandtabs(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "expandtabs");
    try atMost(vm, a, "expandtabs", 1);
    const size = num.toI64(vm, unbox(vm, natives.opt(vm, a, 1, "tabsize", Value.small(8).?))) orelse 8;
    var b = text.Buf.init(vm);
    defer b.deinit();
    const bytes = text.slice(vm, v);
    var col: i64 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = text.nextCp(bytes, &i);
        if (c == '\t') {
            if (size > 0) {
                const n = size - @mod(col, size);
                try b.repeat(' ', @intCast(n));
                col += n;
            }
        } else if (c == '\n' or c == '\r') {
            try b.cp(c);
            col = 0;
        } else {
            try b.cp(c);
            col += 1;
        }
    }
    return b.toStr();
}

fn strRemoveprefix(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "removeprefix");
    try natives.methodArity(vm, a, "removeprefix", 1, 1);
    const p = try strArg(vm, a.at(1), "removeprefix() argument");
    const bytes = text.slice(vm, v);
    if (std.mem.startsWith(u8, bytes, p)) return text.newStrFromHeap(vm, v, p.len, bytes.len);
    return text.newStr(vm, bytes);
}

fn strRemovesuffix(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "removesuffix");
    try natives.methodArity(vm, a, "removesuffix", 1, 1);
    const p = try strArg(vm, a.at(1), "removesuffix() argument");
    const bytes = text.slice(vm, v);
    if (p.len > 0 and std.mem.endsWith(u8, bytes, p)) return text.newStrFromHeap(vm, v, 0, bytes.len - p.len);
    return text.newStr(vm, bytes);
}

// Codecs.

fn codecArg(vm: *Vm, v: Value, comptime func: []const u8, comptime arg: []const u8, default: []const u8) Err![]const u8 {
    if (v == .none) return default;
    if (!text.isStr(vm, v)) return vm.typeError(func ++ "() argument '" ++ arg ++ "' must be str, not {s}", .{object.typeName(vm, v)});
    return text.slice(vm, v);
}

/// Runs the built-in codecs natively, and every other codec, error handler or failure
/// through the prelude's `_encode`, which reaches `_codecs`.
fn strEncode(vm: *Vm, a: Args) Err!Value {
    const v = try self(vm, a, "encode");
    try natives.keywords(vm, a, "encode", &.{ "encoding", "errors" });
    const enc = natives.opt(vm, a, 1, "encoding", .none);
    const errors = natives.opt(vm, a, 2, "errors", .none);
    const name = try codecArg(vm, enc, "encode", "encoding", "utf-8");
    const errs = try codecArg(vm, errors, "encode", "errors", "strict");
    if (nat_codecs.builtinOf(name)) |c| if (try nat_codecs.encodeStr(vm, v, c, errs)) |r| return r;
    return vm.preludeTail("_encode", &.{ v, enc, errors });
}

fn bytesDecode(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "decode", &.{ "encoding", "errors" });
    const v = a.at(0);
    const enc = natives.opt(vm, a, 1, "encoding", .none);
    const errors = natives.opt(vm, a, 2, "errors", .none);
    const name = try codecArg(vm, enc, "decode", "encoding", "utf-8");
    const errs = try codecArg(vm, errors, "decode", "errors", "strict");
    if (nat_codecs.builtinOf(name)) |c| if (try nat_codecs.decodeBytes(vm, seq.bytesOf(vm, v), c, errs)) |r| return r;
    return vm.preludeTail("_decode", &.{ v, if (enc == .none) try text.newStr(vm, "utf-8") else enc, errors });
}

// bytes

fn bytesNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (a.count() == 1 and a.names.len == 0) return nat_num.boxAs(vm, cls.asRef(), try seq.newBytes(vm, ""));
    if (a.count() > 4) return vm.typeError("bytes() takes at most 3 arguments ({d} given)", .{a.count() - 1});
    const x = natives.opt(vm, a, 1, "source", .empty);
    const enc = natives.opt(vm, a, 2, "encoding", .none);
    const errors = natives.opt(vm, a, 3, "errors", .none);
    if (x != .empty and text.isStr(vm, x)) {
        if (enc == .none) return vm.typeError("string argument without an encoding", .{});
        const name = try codecArg(vm, enc, "bytes", "encoding", "utf-8");
        if (errors == .none) if (nat_codecs.builtinOf(name)) |c| if (try nat_codecs.encodeStr(vm, x, c, "strict")) |r| return nat_num.boxAs(vm, cls.asRef(), r);
        return vm.preludeTail("_bytes_new", &.{ cls, x, enc, errors });
    }
    if (enc != .none) return vm.typeError("encoding without a string argument", .{});
    if (x.isSmall()) {
        if (x.asSmall() < 0) return vm.raiseMsg(.ValueError, "negative count");
        return nat_num.boxAs(vm, cls.asRef(), try seq.newBytesLen(vm, @intCast(x.asSmall())));
    }
    if (x.isRef() and vm.heap.kind(x.asRef()) == .bytes and cls.asRef() == vm.class(.bytes)) return x;
    if (x.isRef() and (vm.heap.kind(x.asRef()) == .bytes or vm.heap.kind(x.asRef()) == .bytearray)) {
        return nat_num.boxAs(vm, cls.asRef(), try seq.newBytes(vm, seq.bytesOf(vm, x)));
    }
    if (try coll.iterItems(vm, x)) |items| if (allInts(vm, items)) {
        var b = text.Buf.init(vm);
        defer b.deinit();
        for (items) |item| try b.byte(try seq.byteValue(vm, item));
        return nat_num.boxAs(vm, cls.asRef(), try seq.newBytes(vm, b.items()));
    };
    return vm.preludeTail("_bytes_new", &.{ cls, x, enc, errors });
}

/// Whether every item is an int, so no `__index__` needs a call.
fn allInts(vm: *Vm, items: []const Value) bool {
    for (items) |item| if (!num.isInt(vm, item)) return false;
    return true;
}

fn bytesFromList(vm: *Vm, a: Args) Err!Value {
    var b = text.Buf.init(vm);
    defer b.deinit();
    const items = (try coll.fastItems(vm, a.at(0))).?;
    for (items) |item| try b.byte(try seq.byteValue(vm, item));
    return seq.newBytes(vm, b.items());
}

fn bytesRepr(vm: *Vm, a: Args) Err!Value {
    const v = a.at(0);
    var b = text.Buf.init(vm);
    defer b.deinit();
    const is_array = v.isRef() and vm.heap.kind(v.asRef()) == .bytearray;
    // A subclass shows its own name, as CPython's tp_name.
    if (is_array) try b.add(object.typeName(vm, v));
    if (is_array) try b.byte('(');
    try seq.writeBytesRepr(&b, seq.bytesOf(vm, v));
    if (is_array) try b.byte(')');
    return b.toStr();
}

fn bytesLen(vm: *Vm, a: Args) Err!Value {
    return num.fromU64(vm, seq.bytesOf(vm, a.at(0)).len);
}

fn bytesGetitem(vm: *Vm, a: Args) Err!Value {
    return try seq.nativeGetItem(vm, unbox(vm, a.at(0)), a.at(1)) orelse vm.preludeTail("_index_getitem", &.{ a.at(0), a.at(1) });
}

fn bytesContains(vm: *Vm, a: Args) Err!Value {
    const data = unbox(vm, a.at(0));
    const found = try seq.nativeContains(vm, data, a.at(1)) orelse
        return vm.preludeTail("_bytes_contains_buffer", &.{ data, a.at(1) });
    return .boolean(found);
}

fn bytesHex(vm: *Vm, a: Args) Err!Value {
    if (a.count() > 1 or a.names.len > 0) {
        const sep = natives.opt(vm, a, 1, "sep", .empty);
        // Only bytes_per_sep, with no separator, leaves the digits whole.
        if (sep != .empty) {
            const per = natives.opt(vm, a, 2, "bytes_per_sep", Value.small(1).?);
            return vm.preludeTail("_bytes_hex_sep", &.{ a.at(0), sep, per });
        }
    }
    var b = text.Buf.init(vm);
    defer b.deinit();
    for (seq.bytesOf(vm, a.at(0))) |c| try b.add(&std.fmt.hex(c));
    return b.toStr();
}

fn bytesArg(vm: *Vm, v: Value) Err![]const u8 {
    if (v.isRef() and (vm.heap.kind(v.asRef()) == .bytes or vm.heap.kind(v.asRef()) == .bytearray)) return seq.bytesOf(vm, v);
    return vm.typeError("a bytes-like object is required, not '{s}'", .{object.typeName(vm, v)});
}

/// The bytes a search looks for when its needle is no int.
fn needleArg(vm: *Vm, v: Value) Err![]const u8 {
    if (v.isRef() and (vm.heap.kind(v.asRef()) == .bytes or vm.heap.kind(v.asRef()) == .bytearray)) return seq.bytesOf(vm, v);
    const what = "argument should be integer or bytes-like object, not '{s}'";
    return vm.typeError(what, .{object.typeName(vm, v)});
}

fn bytesFind(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "find", 1, 3);
    const data = seq.bytesOf(vm, a.at(0));
    var sub_buf: [1]u8 = undefined;
    const sub: []const u8 = if (num.isInt(vm, a.at(1))) blk: {
        sub_buf[0] = try seq.byteValue(vm, a.at(1));
        break :blk &sub_buf;
    } else try needleArg(vm, a.at(1));
    const n: i64 = @intCast(data.len);
    var start: i64 = if (a.count() > 2 and a.at(2) != .none) num.toI64(vm, a.at(2)) orelse 0 else 0;
    var end: i64 = if (a.count() > 3 and a.at(3) != .none) num.toI64(vm, a.at(3)) orelse n else n;
    if (start < 0) start = @max(0, start + n);
    if (end < 0) end = @max(0, end + n);
    end = @min(end, n);
    if (start > end) return Value.small(-1).?;
    const from: usize = @intCast(start);
    const at = search.find(data[0..@intCast(end)], sub, from);
    try vm.chargePass((at orelse @as(usize, @intCast(end))) - from);
    return Value.small(if (at) |i| @as(i64, @intCast(i)) else -1).?;
}

fn bytesCount(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "count", 1, 3);
    const whole = seq.bytesOf(vm, a.at(0));
    const n: i64 = @intCast(whole.len);
    var start: i64 = if (a.count() > 2 and a.at(2) != .none) num.toI64(vm, a.at(2)) orelse 0 else 0;
    var end: i64 = if (a.count() > 3 and a.at(3) != .none) num.toI64(vm, a.at(3)) orelse n else n;
    if (start < 0) start = @max(0, start + n);
    if (end < 0) end = @max(0, end + n);
    end = @min(end, n);
    if (start > end) return Value.small(0).?;
    const data = whole[@intCast(start)..@intCast(end)];
    try vm.chargePass(data.len);
    if (num.isInt(vm, a.at(1))) {
        const c = try seq.byteValue(vm, a.at(1));
        return Value.small(std.mem.count(u8, data, &.{c})).?;
    }
    const sub = try needleArg(vm, a.at(1));
    if (sub.len == 0) return Value.small(data.len + 1).?;
    return Value.small(search.count(data, sub)).?;
}

fn bytesAffix(vm: *Vm, a: Args, end: bool) Err!Value {
    const data = seq.bytesOf(vm, a.at(0));
    const want = a.at(1);
    if (want.isRef() and vm.heap.kind(want.asRef()) == .tuple) {
        for (object.tupleItems(vm, want.asRef())) |w| {
            const p = try bytesArg(vm, w);
            try vm.chargePass(@min(data.len, p.len));
            if (if (end) std.mem.endsWith(u8, data, p) else std.mem.startsWith(u8, data, p)) return .true;
        }
        return .false;
    }
    const k = if (want.isRef()) vm.heap.kind(want.asRef()) else null;
    if (k != .bytes and k != .bytearray) {
        const name = if (end) "endswith" else "startswith";
        const what = "{s} first arg must be bytes or a tuple of bytes, not {s}";
        return vm.typeError(what, .{ name, object.typeName(vm, want) });
    }
    const p = try bytesArg(vm, want);
    try vm.chargePass(@min(data.len, p.len));
    return .boolean(if (end) std.mem.endsWith(u8, data, p) else std.mem.startsWith(u8, data, p));
}

fn bytesStartswith(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "startswith", 1, 3);
    if (a.count() > 2) return vm.preludeTail("_bytes_affix", &.{ a.at(0), a.at(1), .false, natives.opt(vm, a, 2, "", .none), natives.opt(vm, a, 3, "", .none) });
    return bytesAffix(vm, a, false);
}

fn bytesEndswith(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "endswith", 1, 3);
    if (a.count() > 2) return vm.preludeTail("_bytes_affix", &.{ a.at(0), a.at(1), .true, natives.opt(vm, a, 2, "", .none), natives.opt(vm, a, 3, "", .none) });
    return bytesAffix(vm, a, true);
}

// bytearray

fn bytearrayNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    if (a.count() == 1 and a.names.len == 0) return seq.newBytearray(vm, cls, "");
    const x = natives.opt(vm, a, 1, "source", .empty);
    if (x.isSmall()) {
        if (x.asSmall() < 0) return vm.raiseMsg(.ValueError, "negative count");
        const out = try seq.newBytearray(vm, cls, "");
        try seq.bytearrayReserve(vm, out.asRef(), @intCast(x.asSmall()));
        if (x.asSmall() > 0) @memset(vm.heap.data(vm.heap.field(out.asRef(), 1).asRef())[0..@intCast(x.asSmall())], 0);
        seq.bytearraySetLen(vm, out.asRef(), @intCast(x.asSmall()));
        return out;
    }
    if (x.isRef() and (vm.heap.kind(x.asRef()) == .bytes or vm.heap.kind(x.asRef()) == .bytearray)) {
        var b = text.Buf.init(vm);
        defer b.deinit();
        try b.add(seq.bytesOf(vm, x));
        return seq.newBytearray(vm, cls, b.items());
    }
    return vm.preludeTail("_bytearray_new", &.{ .ref(cls), x, natives.opt(vm, a, 2, "encoding", .none), natives.opt(vm, a, 3, "errors", .none) });
}

fn bytearrayAppend(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "append", 1, 1);
    const ba_v = a.at(0);
    if (!num.isInt(vm, a.at(1))) return vm.preludeTail("_ba_append", &.{ ba_v, a.at(1) });
    const b = try seq.byteValue(vm, a.at(1));
    const n = seq.bytesOf(vm, ba_v).len;
    try seq.bytearrayReserve(vm, ba_v.asRef(), n + 1);
    vm.heap.data(vm.heap.field(ba_v.asRef(), 1).asRef())[n] = b;
    seq.bytearraySetLen(vm, ba_v.asRef(), n + 1);
    return .none;
}

fn bytearrayExtendNative(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "extend", 1, 1);
    const other = a.at(1);
    if (other.isRef() and (vm.heap.kind(other.asRef()) == .bytes or vm.heap.kind(other.asRef()) == .bytearray)) {
        try seq.bytearrayExtend(vm, a.at(0).asRef(), other);
        return .none;
    }
    return vm.preludeTail("_bytearray_extend", &.{ a.at(0), other });
}

fn bytearrayPop(vm: *Vm, a: Args) Err!Value {
    const ba_v = a.at(0);
    const data = seq.bytesOf(vm, ba_v);
    if (data.len == 0) return vm.raiseMsg(.IndexError, "pop from empty bytearray");
    const n: i64 = @intCast(data.len);
    var i: i64 = if (a.count() > 1) num.toI64(vm, a.at(1)) orelse 0 else n - 1;
    if (i < 0) i += n;
    if (i < 0 or i >= n) return vm.raiseMsg(.IndexError, "pop index out of range");
    const at: usize = @intCast(i);
    const v = data[at];
    @memmove(data[at .. data.len - 1], data[at + 1 ..]);
    seq.bytearraySetLen(vm, ba_v.asRef(), data.len - 1);
    return Value.small(v).?;
}

fn bytearrayClear(vm: *Vm, a: Args) Err!Value {
    seq.bytearraySetLen(vm, a.at(0).asRef(), 0);
    return .none;
}

/// `ba[i] = v` natively. A slice or an index object goes to the prelude.
fn bytearraySetitem(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__setitem__", 2, 2);
    const ba_v = a.at(0);
    if (try seq.bytearraySetSlice(vm, ba_v, a.at(1), a.at(2))) return .none;
    const i = try seq.indexArg(vm, a.at(1)) orelse return vm.preludeTail("_ba_setitem", &.{ ba_v, a.at(1), a.at(2) });
    const b = try seq.byteValue(vm, a.at(2));
    const data = seq.bytesOf(vm, ba_v);
    const n: i64 = @intCast(data.len);
    const j = if (i < 0) i + n else i;
    if (j < 0 or j >= n) return vm.raiseMsg(.IndexError, "bytearray index out of range");
    vm.heap.data(vm.heap.field(ba_v.asRef(), 1).asRef())[@intCast(j)] = b;
    return .none;
}

fn bytearrayDelitem(vm: *Vm, a: Args) Err!Value {
    try natives.methodArity(vm, a, "__delitem__", 1, 1);
    const ba_v = a.at(0);
    const i = try seq.indexArg(vm, a.at(1)) orelse return vm.preludeTail("_ba_delitem", &.{ ba_v, a.at(1) });
    const data = seq.bytesOf(vm, ba_v);
    const n: i64 = @intCast(data.len);
    const j = if (i < 0) i + n else i;
    if (j < 0 or j >= n) return vm.raiseMsg(.IndexError, "bytearray index out of range");
    const d = vm.heap.data(vm.heap.field(ba_v.asRef(), 1).asRef());
    const k: usize = @intCast(j);
    @memmove(d[k .. data.len - 1], d[k + 1 .. data.len]);
    seq.bytearraySetLen(vm, ba_v.asRef(), data.len - 1);
    return .none;
}

/// `bytearray_splice(ba, start, stop, data)`: replace `ba[start:stop]` with the bytes of
/// `data` in one move. The caller clamps `start <= stop <= len(ba)` and passes a `data`
/// that does not alias `ba`, since a reserve can move its buffer.
fn bytearraySplice(vm: *Vm, a: Args) Err!Value {
    const target = a.at(0).asRef();
    const n = seq.bytesOf(vm, a.at(0)).len;
    const from = a.at(1).asSmall();
    const to = a.at(2).asSmall();
    if (from < 0 or from > to or to > n) {
        return vm.raiseMsg(.IndexError, "bytearray_splice() slice out of range");
    }
    const start: usize = @intCast(from);
    const stop: usize = @intCast(to);
    const m = seq.bytesOf(vm, a.at(3)).len;
    const len = n - (stop - start) + m;
    try seq.bytearrayReserve(vm, target, len);
    if (len > 0) {
        const d = vm.heap.data(vm.heap.field(target, 1).asRef());
        @memmove(d[start + m .. len], d[stop..n]);
        @memcpy(d[start .. start + m], seq.bytesOf(vm, a.at(3)));
    }
    seq.bytearraySetLen(vm, target, len);
    return .none;
}

fn bytearraySet(vm: *Vm, a: Args) Err!Value {
    // `bytearray_set(ba, data)`: replace the contents with the bytes of `data`.
    const ba_v = a.at(0).asRef();
    const n = seq.bytesOf(vm, a.at(1)).len;
    try seq.bytearrayReserve(vm, ba_v, n);
    if (n > 0) {
        const d = vm.heap.data(vm.heap.field(ba_v, 1).asRef());
        @memmove(d[0..n], seq.bytesOf(vm, a.at(1)));
    }
    seq.bytearraySetLen(vm, ba_v, n);
    return .none;
}

/// `fmt % args` for the common specs, or null to leave the rest to the prelude's `_percent`:
/// flags `-` and `0`, a width, and the conversions `s`, `d`, `i`, `x`, `X` and `o` on exact
/// strings and ints, with exactly as many items as specs. The result equals `_percent`'s.
pub fn percentFast(vm: *Vm, fmt_v: Value, args: Value) Err!?Value {
    assert(text.isStr(vm, fmt_v));
    const single = [1]Value{args};
    const items: []const Value = if (args.isRef() and vm.heap.kind(args.asRef()) == .tuple and
        object.classOf(vm, args) == vm.class(.tuple)) object.tupleItems(vm, args.asRef()) else if (exactInt(vm, args) or args.isFloat() or text.isExactStr(vm, args)) &single else return null;
    var out = text.Buf.init(vm);
    defer out.deinit();
    var body = text.Buf.init(vm);
    defer body.deinit();
    var ai: usize = 0;
    var i: usize = 0;
    // The format is read through `text.slice` again after each allocation, which may move it.
    while (i < text.slice(vm, fmt_v).len) {
        const fmt = text.slice(vm, fmt_v);
        const j = std.mem.indexOfScalarPos(u8, fmt, i, '%') orelse {
            try out.add(fmt[i..]);
            break;
        };
        try out.add(text.slice(vm, fmt_v)[i..j]);
        i = j + 1;
        var left = false;
        var zero = false;
        while (i < fmt.len and (fmt[i] == '-' or fmt[i] == '0')) : (i += 1) {
            if (fmt[i] == '-') left = true else zero = true;
        }
        var width: usize = 0;
        const digits_at = i;
        // A width of more than 4 digits takes the prelude's path, so the sum stops there and
        // cannot overflow.
        while (i < fmt.len and fmt[i] >= '0' and fmt[i] <= '9') : (i += 1) {
            if (i - digits_at < 5) width = width * 10 + (fmt[i] - '0');
        }
        if (i - digits_at > 4 or i >= fmt.len) return null;
        // A precision of up to 2 digits applies to the float conversions only.
        var prec: ?u8 = null;
        if (fmt[i] == '.') {
            i += 1;
            const prec_at = i;
            var p: u8 = 0;
            while (i < fmt.len and fmt[i] >= '0' and fmt[i] <= '9') : (i += 1) {
                if (i - prec_at < 2) p = p * 10 + (fmt[i] - '0');
            }
            if (i - prec_at > 2 or i >= fmt.len) return null;
            prec = p;
        }
        const conv = fmt[i];
        if (prec != null and std.mem.indexOfScalar(u8, "eEfFgG", conv) == null) return null;
        i += 1;
        if (conv == '%') {
            if (i != j + 2) return null;
            try out.byte('%');
            continue;
        }
        if (ai >= items.len) return null;
        const v = items[ai];
        ai += 1;
        body.list.clearRetainingCapacity();
        var chars: usize = 0;
        switch (conv) {
            's' => {
                if (text.isExactStr(vm, v)) {
                    try body.add(text.slice(vm, v));
                    chars = text.len(vm, v);
                } else if (exactInt(vm, v)) {
                    try num.formatInt(vm, &body, v, .{ .kind = 'd' });
                    chars = body.items().len;
                } else return null;
                zero = false;
            },
            'r', 'a' => {
                if (exactInt(vm, v)) {
                    try num.formatInt(vm, &body, v, .{ .kind = 'd' });
                } else if (text.isExactStr(vm, v)) {
                    const r = try text.reprOf(vm, v);
                    if (conv == 'a') try writeAscii(&body, text.slice(vm, r)) else try body.add(text.slice(vm, r));
                } else return null;
                chars = text.countChars(body.items());
                zero = false;
            },
            'e', 'E', 'f', 'F', 'g', 'G' => {
                if (!v.isFloat() and !v.isSmall()) return null;
                const f: f64 = if (v.isFloat()) v.asFloat() else @floatFromInt(v.asSmall());
                // A zero pad of a non-finite value pads with spaces, which this path skips.
                if (zero and !std.math.isFinite(f)) return null;
                var spec_buf: [8]u8 = undefined;
                const spec = std.fmt.bufPrint(&spec_buf, ".{d}{c}", .{ prec orelse 6, conv }) catch
                    unreachable;
                const r = try num.format(vm, Value.float(f), spec) orelse return null;
                try body.add(text.slice(vm, r));
                chars = body.items().len;
            },
            'd', 'i', 'x', 'X', 'o' => {
                if (!exactInt(vm, v)) return null;
                try num.formatInt(vm, &body, v, .{ .kind = if (conv == 'i') 'd' else conv });
                chars = body.items().len;
            },
            else => return null,
        }
        const pad = width -| chars;
        const digits = body.items();
        if (left) {
            try out.add(digits);
            try out.repeat(' ', pad);
        } else if (zero) {
            const neg = digits.len > 0 and digits[0] == '-';
            if (neg) try out.byte('-');
            try out.repeat('0', pad);
            try out.add(digits[@intFromBool(neg)..]);
        } else {
            try out.repeat(' ', pad);
            try out.add(digits);
        }
    }
    if (ai != items.len) return null;
    return try out.toStr();
}

fn exactInt(vm: *Vm, v: Value) bool {
    if (v.isSmall()) return true;
    return v.isRef() and vm.heap.kind(v.asRef()) == .bigint;
}

/// `_native.str_intern(s)`: the interned str equal to the exact str `s`, which the names in
/// compiled code share, as `sys.intern` returns.
/// Writes `s` with each character above 127 escaped as `ascii()` writes it.
fn writeAscii(out: *text.Buf, bytes: []const u8) Err!void {
    var i: usize = 0;
    while (i < bytes.len) {
        const c = text.nextCp(bytes, &i);
        if (c < 0x80) {
            try out.byte(@intCast(c));
        } else if (c < 0x100) {
            try out.print("\\x{x:0>2}", .{c});
        } else if (c < 0x10000) {
            try out.print("\\u{x:0>4}", .{c});
        } else {
            try out.print("\\U{x:0>8}", .{c});
        }
    }
    assert(i == bytes.len);
}

/// `str_ascii(text)`: the text with every character above 127 escaped, the step `ascii()`
/// takes after `repr()`.
fn strAscii(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "str_ascii", 1, 1);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("str_ascii() takes a str", .{});
    var out = text.Buf.init(vm);
    defer out.deinit();
    try writeAscii(&out, text.slice(vm, a.at(0)));
    return out.toStr();
}

fn strIntern(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "str_intern", 1, 1);
    const v = a.at(0);
    if (!text.isExactStr(vm, v)) return vm.typeError("intern() argument must be str", .{});
    const out = try text.internValue(vm, v);
    assert(text.isExactStr(vm, out));
    return out;
}
