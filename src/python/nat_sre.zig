//! Natives behind `lib/_sre.py`: packing a compiled pattern's code, running the engine in
//! `sre.zig` over a `str` or a bytes-like subject, and the case functions the `re`
//! compiler asks of `_sre`. A packed pattern is a bytes object of native `u32` words, the
//! group count first and the code after it. A match returns a tuple of small ints:
//! `(start, end, lastindex, start1, end1, ...)` with -1 for a group that did not take part.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const num = @import("num.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const object = @import("object.zig");
const sre = @import("sre.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("sre_pack", srePack),
    native("sre_exec", sreExec),
    native("sre_all", sreAll),
    native("sre_tolower", sreTolower),
    native("sre_iscased", sreIscased),
};

/// The most groups a pattern may hold, bounded so the marks fit a caller buffer.
const max_groups: u32 = 1 << 16;

fn small(n: anytype) Value {
    return Value.small(n).?;
}

fn intArg(vm: *Vm, v: Value) Err!i64 {
    if (!num.isInt(vm, v)) return vm.typeError("an integer is required", .{});
    return num.toI64(vm, v) orelse vm.raiseMsg(.OverflowError, "Python int too large to convert to C ssize_t");
}

/// `sre_pack(code, groups)`: the code words as a packed pattern.
fn srePack(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "sre_pack", 2, 2);
    const items = (try coll.fastItems(vm, a.at(0))) orelse return vm.typeError("code must be a list", .{});
    const groups = try intArg(vm, a.at(1));
    if (groups < 0 or groups >= max_groups) return vm.raiseMsg(.RuntimeError, "invalid SRE code");
    const n = items.len;
    const out = try seq.newBytesLen(vm, (n + 1) * 4);
    // A fresh list read again after the allocation: the cell cannot move before a collection.
    const words = (try coll.fastItems(vm, a.at(0))).?;
    assert(words.len == n);
    const data = vm.heap.data(out.asRef());
    std.mem.writeInt(u32, data[0..4], @intCast(groups), .little);
    for (words, 0..) |w, i| {
        if (!num.isInt(vm, w)) return vm.typeError("an integer is required", .{});
        const v = num.toI64(vm, w) orelse return vm.raiseMsg(.OverflowError, "regular expression code size limit exceeded");
        if (v < 0) return vm.raiseMsg(.OverflowError, "can't convert negative value to unsigned int");
        if (v > std.math.maxInt(u32)) return vm.raiseMsg(.OverflowError, "regular expression code size limit exceeded");
        const word: u32 = @intCast(v);
        @memcpy(data[(i + 1) * 4 ..][0..4], std.mem.asBytes(&word));
    }
    return out;
}

/// A packed pattern read back: its group count and its code.
const Packed = struct { groups: u32, code: sre.Code };

fn unpack(vm: *Vm, v: Value) Err!Packed {
    if (!v.isRef() or vm.heap.kind(v.asRef()) != .bytes) return vm.typeError("expected a packed pattern", .{});
    const data = vm.heap.data(v.asRef());
    if (data.len < 4 or data.len % 4 != 0) return vm.typeError("expected a packed pattern", .{});
    const groups = std.mem.readInt(u32, data[0..4], .little);
    if (groups >= max_groups) return vm.typeError("expected a packed pattern", .{});
    return .{ .groups = groups, .code = .{ .words = std.mem.bytesAsSlice(u32, data[4..]) } };
}

/// A subject: bytes, or text that is ASCII, or text decoded into code points the caller frees.
const Subject = union(enum) {
    bytes: []const u8,
    wide: []u32,

    fn len(s: Subject) u32 {
        return switch (s) {
            .bytes => |b| @intCast(b.len),
            .wide => |w| @intCast(w.len),
        };
    }

    fn deinit(s: Subject, vm: *Vm) void {
        switch (s) {
            .bytes => {},
            .wide => |w| vm.gpa.free(w),
        }
    }
};

fn subjectOf(vm: *Vm, v: Value) Err!Subject {
    if (text.isStr(vm, v)) {
        const bytes = text.slice(vm, v);
        const chars = text.len(vm, v);
        if (chars == bytes.len) return .{ .bytes = bytes };
        const wide = vm.gpa.alloc(u32, chars) catch return vm.raiseMsg(.MemoryError, "");
        var i: usize = 0;
        for (wide) |*c| c.* = text.nextCp(bytes, &i);
        assert(i == bytes.len);
        return .{ .wide = wide };
    }
    if (v.isRef()) {
        const off = v.asRef();
        const kind = vm.heap.kind(off);
        const inner = if (kind == .boxed) vm.heap.field(off, 0).* else v;
        if (inner.isRef()) switch (vm.heap.kind(inner.asRef())) {
            .bytes, .bytearray => return .{ .bytes = seq.bytesOf(vm, v) },
            else => {},
        };
    }
    return vm.typeError("expected string or bytes-like object, got '{s}'", .{object.typeName(vm, v)});
}

fn posArg(vm: *Vm, v: Value, n: u32) Err!u32 {
    const x = try intArg(vm, v);
    if (x < 0) return 0;
    return @intCast(@min(x, n));
}

/// The result tuple of a successful match in `st`.
fn result(vm: *Vm, st: *const sre.State, groups: u32) Err!Value {
    var buf: [3 + 2 * 64]Value = undefined;
    const n = 3 + 2 * @as(usize, groups);
    const items = if (n <= buf.len) buf[0..n] else vm.gpa.alloc(Value, n) catch return vm.raiseMsg(.MemoryError, "");
    defer if (n > buf.len) vm.gpa.free(items);
    items[0] = small(st.start);
    items[1] = small(st.pos);
    items[2] = small(st.lastindex);
    var g: u32 = 1;
    while (g <= groups) : (g += 1) {
        const span = st.group(g);
        items[1 + 2 * g] = if (span) |s| small(s[0]) else small(-1);
        items[2 + 2 * g] = if (span) |s| small(s[1]) else small(-1);
    }
    return object.newTuple(vm, items);
}

/// The modes of `sre_exec`.
const mode_match: i64 = 0;
const mode_fullmatch: i64 = 1;
const mode_search: i64 = 2;

/// `sre_exec(packed, string, pos, endpos, mode, must_advance)`: a result tuple or None.
fn sreExec(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "sre_exec", 6, 6);
    const p = try unpack(vm, a.at(0));
    const subject = try subjectOf(vm, a.at(1));
    defer subject.deinit(vm);
    const n = subject.len();
    const end = try posArg(vm, a.at(3), n);
    const start = @min(try posArg(vm, a.at(2), n), end);
    const mode = try intArg(vm, a.at(4));
    const marks = vm.gpa.alloc(u32, 2 * @as(usize, p.groups)) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(marks);
    var st = sre.State.init(vm, marks);
    defer st.deinit();
    const req: sre.Request = .{
        .code = p.code,
        .start = start,
        .end = end,
        .match_all = mode == mode_fullmatch,
        .must_advance = a.at(5) == .true,
    };
    const found = switch (subject) {
        .bytes => |b| try execOn(u8, &st, req, b, mode),
        .wide => |w| try execOn(u32, &st, req, w, mode),
    };
    if (!found) return .none;
    return result(vm, &st, p.groups);
}

fn execOn(comptime T: type, st: *sre.State, req: sre.Request, s: []const T, mode: i64) Err!bool {
    var e = sre.Engine(T).init(st, req, s);
    if (mode == mode_search) return e.search();
    return e.match();
}

/// `sre_all(packed, string, pos, endpos, limit)`: the result tuples of successive
/// non-overlapping searches, at most `limit` of them when `limit` is positive.
fn sreAll(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "sre_all", 5, 5);
    const p = try unpack(vm, a.at(0));
    const subject = try subjectOf(vm, a.at(1));
    defer subject.deinit(vm);
    const n = subject.len();
    const end = try posArg(vm, a.at(3), n);
    const start = @min(try posArg(vm, a.at(2), n), end);
    const limit = try intArg(vm, a.at(4));
    const marks = vm.gpa.alloc(u32, 2 * @as(usize, p.groups)) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(marks);
    var st = sre.State.init(vm, marks);
    defer st.deinit();
    var found: std.ArrayList(Value) = .empty;
    defer found.deinit(vm.gpa);
    const req: sre.Request = .{ .code = p.code, .start = start, .end = end };
    switch (subject) {
        .bytes => |b| try allOn(u8, &st, req, b, limit, &found, p.groups),
        .wide => |w| try allOn(u32, &st, req, w, limit, &found, p.groups),
    }
    return coll.newList(vm, found.items);
}

/// The search loop of `finditer`, `sub` and `split`: after an empty match the next search
/// must advance past it.
fn allOn(comptime T: type, st: *sre.State, req0: sre.Request, s: []const T, limit: i64, found: *std.ArrayList(Value), groups: u32) Err!void {
    const vm = st.vm;
    var req = req0;
    while (limit <= 0 or found.items.len < limit) {
        if (req.start > req.end) break;
        var e = sre.Engine(T).init(st, req, s);
        if (!try e.search()) break;
        try vm.charge(1);
        // A prefix search drops `must_advance`, which only damaged code can exploit to
        // return the same empty match again.
        if (req.must_advance and st.pos == st.start and st.start == req.start) break;
        const item = try result(vm, st, groups);
        found.append(vm.gpa, item) catch return vm.raiseMsg(.MemoryError, "");
        req.must_advance = st.pos == st.start;
        assert(st.pos >= req.start);
        req.start = st.pos;
    }
}

fn charArg(vm: *Vm, a: Args, name: []const u8) Err!u32 {
    try natives.arity(vm, a, name, 1, 1);
    const c = try intArg(vm, a.at(0));
    if (c < 0 or c > 0x10ffff) return vm.raiseMsg(.ValueError, "code point out of range");
    return @intCast(c);
}

/// `sre_tolower(ch)`: the simple lowercase of a code point, as `Py_UNICODE_TOLOWER`.
fn sreTolower(vm: *Vm, a: Args) Err!Value {
    const c = try charArg(vm, a, "sre_tolower");
    assert(c <= 0x10ffff);
    return small(sre.lowerUni(c));
}

/// `sre_iscased(ch)`: whether a code point has another case.
fn sreIscased(vm: *Vm, a: Args) Err!Value {
    const c = try charArg(vm, a, "sre_iscased");
    assert(c <= 0x10ffff);
    return .boolean(sre.isCasedUni(c));
}
