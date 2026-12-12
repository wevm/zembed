//! The Unicode properties of the regular expression escapes `\p{...}` and `\P{...}` (ECMA-262
//! 22.2.2.9), read from `unicode.bin`, which `tools/unicode.zig` writes from the Unicode
//! Character Database 17.0.0.
//!
//! Names match exactly, with the aliases ECMA-262 allows: `General_Category` or `gc`, `Script`
//! or `sc`, and `Script_Extensions` or `scx` with a value, or a lone General_Category value,
//! binary property, or property of strings. As in quickjs-ng's `parse_unicode_property`
//! (`libregexp.c` at `a71d444b`), a lone name with an empty value, as `\p{Lu=}`, reads as
//! `\p{Lu}`, and the errors carry its texts.
//!
//! The blob is `zjsu`, a little-endian u32 directory length, the directory, then the data.
//! A directory entry is a kind byte, its comma-separated names with a NUL, then varint fields.
//! A set is a varint count of ranges, each the gap from the end of the one before plus 1 and
//! its length minus 1. The leaves of General_Category partition the code points, so a union of
//! leaves is the XOR of their boundaries. A binary property is the leaves of a mask, XOR an
//! earlier binary property, XOR a set. Sequences are sorted and front-coded: per sequence, the
//! length it shares with the one before, the count of the rest, and the rest as zigzag deltas.

const std = @import("std");
const assert = std.debug.assert;

const blob = @embedFile("unicode.bin");

pub const Range = [2]u32;

/// The errors of `lookup`, each a SyntaxError with its quickjs-ng text from `message`.
pub const Error = error{ OutOfMemory, Name, Script, Category };

/// The quickjs-ng text of a lookup error.
pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.Name => "unknown unicode property name",
        error.Script => "unknown unicode script",
        error.Category => "unknown unicode general category",
    };
}

const kind_leaf: u8 = 1;
const kind_group: u8 = 2;
const kind_script: u8 = 3;
const kind_binary: u8 = 4;
const kind_strings: u8 = 5;
const kind_all_strings: u8 = 6;
const kind_explicit: u8 = 7;
const max_cp: u32 = 0x10FFFF;
/// The most fields an entry has.
const max_fields = 3;
/// The most links an earlier-property chain has, past the 53 binary properties.
const max_chain = 64;

comptime {
    assert(std.mem.eql(u8, blob[0..4], "zjsu"));
    @setEvalBranchQuota(10_000);
    assert(8 + std.mem.readInt(u32, blob[4..8], .little) < blob.len);
}

const dir_end: u32 = 8 + std.mem.readInt(u32, blob[4..8], .little);

/// A directory entry, and the index of its kind among the entries before it.
const Entry = struct {
    kind: u8,
    names: []const u8,
    fields: [max_fields]u32 = @splat(0),
    index: u32,
};

const Dir = struct {
    at: u32 = 8,
    counts: [8]u32 = @splat(0),

    fn next(d: *Dir) ?Entry {
        if (d.at >= dir_end) return null;
        const kind = blob[d.at];
        assert(kind >= kind_leaf and kind <= kind_explicit);
        const start = d.at + 1;
        const end = std.mem.indexOfScalarPos(u8, blob, start, 0).?;
        var e: Entry = .{ .kind = kind, .names = blob[start..end], .index = d.counts[kind] };
        d.counts[kind] += 1;
        d.at = @intCast(end + 1);
        const n: u32 = switch (kind) {
            kind_leaf, kind_group, kind_explicit => 1,
            kind_script, kind_strings => 2,
            kind_binary => 3,
            else => 0,
        };
        for (e.fields[0..n]) |*field| field.* = varint(&d.at);
        assert(d.at <= dir_end);
        return e;
    }
};

fn varint(at: *u32) u32 {
    var value: u32 = 0;
    var shift: u5 = 0;
    while (true) : (shift += 7) {
        const byte = blob[at.*];
        at.* += 1;
        value |= @as(u32, byte & 0x7F) << shift;
        if (byte < 0x80) return value;
        assert(shift < 28);
    }
}

fn hasName(names: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var it = std.mem.splitScalar(u8, names, ',');
    while (it.next()) |alias| if (std.mem.eql(u8, alias, name)) return true;
    return false;
}

/// The first entry of one of two kinds that has `name`.
fn find(kind_a: u8, kind_b: u8, name: []const u8) ?Entry {
    var d: Dir = .{};
    while (d.next()) |e| {
        if (e.kind != kind_a and e.kind != kind_b) continue;
        if (hasName(e.names, name)) return e;
    }
    return null;
}

/// The entry of a kind at an index among the entries of that kind.
fn nth(kind: u8, index: u32) Entry {
    var d: Dir = .{};
    while (d.next()) |e| {
        if (e.kind == kind and e.index == index) return e;
    }
    unreachable;
}

const data_base = dir_end;

/// Appends the boundaries of the set at data offset `offset`: each range's first member and the
/// member after its last.
fn appendPoints(gpa: std.mem.Allocator, points: *std.ArrayList(u32), offset: u32) Error!void {
    var at = data_base + offset;
    const count = varint(&at);
    try points.ensureUnusedCapacity(gpa, count * 2);
    var next: u32 = 0;
    for (0..count) |_| {
        const low = next + varint(&at);
        const high = low + varint(&at);
        assert(high <= max_cp);
        points.appendAssumeCapacity(low);
        points.appendAssumeCapacity(high + 1);
        next = high + 1;
    }
}

/// Appends the boundaries of a General_Category mask's leaves.
fn appendLeaves(gpa: std.mem.Allocator, points: *std.ArrayList(u32), mask: u32) Error!void {
    var d: Dir = .{};
    while (d.next()) |e| {
        if (e.kind != kind_leaf) continue;
        if (mask & (@as(u32, 1) << @intCast(e.index)) == 0) continue;
        try appendPoints(gpa, points, e.fields[0]);
    }
}

/// Appends the boundaries of a binary property, following its chain of earlier properties.
fn appendBinary(gpa: std.mem.Allocator, points: *std.ArrayList(u32), first: Entry) Error!void {
    var e = first;
    var links: u32 = 0;
    while (links < max_chain) : (links += 1) {
        assert(e.kind == kind_binary);
        try appendPoints(gpa, points, e.fields[0]);
        try appendLeaves(gpa, points, e.fields[1]);
        if (e.fields[2] == 0) return;
        assert(e.fields[2] <= e.index);
        e = nth(kind_binary, e.fields[2] - 1);
    }
    unreachable;
}

/// Appends to `out` the ranges whose boundaries occur an odd number of times in `points`,
/// which it sorts.
fn appendXor(gpa: std.mem.Allocator, out: *std.ArrayList(Range), points: []u32) Error!void {
    std.mem.sortUnstable(u32, points, {}, std.sort.asc(u32));
    var open: ?u32 = null;
    var i: usize = 0;
    while (i < points.len) {
        const point = points[i];
        var count: u32 = 0;
        while (i < points.len and points[i] == point) : (i += 1) count += 1;
        if (count % 2 == 0) continue;
        if (open) |start| {
            try out.append(gpa, .{ start, point - 1 });
            open = null;
        } else open = point;
    }
    assert(open == null);
}

/// Appends the ranges of `a` that are not in `b`, both sorted and disjoint.
fn appendDifference(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Range),
    a: []const Range,
    b: []const Range,
) Error!void {
    var j: usize = 0;
    for (a) |range| {
        var low = range[0];
        while (j < b.len and b[j][1] < low) j += 1;
        var k = j;
        while (k < b.len and b[k][0] <= range[1]) : (k += 1) {
            if (b[k][0] > low) try out.append(gpa, .{ low, b[k][0] - 1 });
            low = @max(low, b[k][1] +| 1);
        }
        if (low <= range[1]) try out.append(gpa, .{ low, range[1] });
    }
    assert(j <= b.len);
}

/// The ranges of one data set, in a list the caller frees.
fn setRanges(gpa: std.mem.Allocator, offset: u32) Error!std.ArrayList(Range) {
    var points: std.ArrayList(u32) = .empty;
    defer points.deinit(gpa);
    try appendPoints(gpa, &points, offset);
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(gpa);
    try appendXor(gpa, &out, points.items);
    return out;
}

/// Appends the Script_Extensions of a script: its Script set less the code points that
/// `ScriptExtensions.txt` lists, plus those whose list names it.
fn appendExtensions(gpa: std.mem.Allocator, out: *std.ArrayList(Range), e: Entry) Error!void {
    assert(e.kind == kind_script);
    const explicit = nth(kind_explicit, 0);
    var own = try setRanges(gpa, e.fields[0]);
    defer own.deinit(gpa);
    var listed = try setRanges(gpa, explicit.fields[0]);
    defer listed.deinit(gpa);
    try appendDifference(gpa, out, own.items, listed.items);
    var added = try setRanges(gpa, e.fields[1]);
    defer added.deinit(gpa);
    try out.appendSlice(gpa, added.items);
}

/// Appends a property of strings: its single code points to `out` and its sequences to
/// `strings`, each as its length and then its code points.
fn appendStrings(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Range),
    strings: *std.ArrayList(u32),
    e: Entry,
) Error!void {
    assert(e.kind == kind_strings);
    var singles = try setRanges(gpa, e.fields[0]);
    defer singles.deinit(gpa);
    try out.appendSlice(gpa, singles.items);
    var at = data_base + e.fields[1];
    const count = varint(&at);
    var seq: [16]u32 = undefined;
    for (0..count) |_| {
        const shared = varint(&at);
        const rest = varint(&at);
        assert(shared + rest <= seq.len);
        var before: u32 = if (shared > 0) seq[shared - 1] else 0;
        for (seq[shared..][0..rest]) |*cp| {
            const z = varint(&at);
            const delta: i64 = if (z & 1 == 0) z >> 1 else -@as(i64, (z >> 1) + 1);
            cp.* = @intCast(@as(i64, before) + delta);
            before = cp.*;
        }
        const len = shared + rest;
        try strings.append(gpa, len);
        try strings.appendSlice(gpa, seq[0..len]);
    }
}

/// Appends the code points of `\p{name=value}`, or of `\p{name}` when `value` is empty, to
/// `out`, unsorted. With `strings`, a property of strings is found too, and its sequences go
/// there, each as its length and then its code points.
pub fn lookup(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Range),
    strings: ?*std.ArrayList(u32),
    name: []const u8,
    value: []const u8,
) Error!void {
    const script = std.mem.eql(u8, name, "Script") or std.mem.eql(u8, name, "sc");
    const ext = std.mem.eql(u8, name, "Script_Extensions") or std.mem.eql(u8, name, "scx");
    if (script or ext) {
        const e = find(kind_script, kind_script, value) orelse return error.Script;
        if (ext) return appendExtensions(gpa, out, e);
        return appendSet(gpa, out, e.fields[0]);
    }
    const gc = std.mem.eql(u8, name, "General_Category") or std.mem.eql(u8, name, "gc");
    if (gc) {
        const e = find(kind_leaf, kind_group, value) orelse return error.Category;
        return appendCategory(gpa, out, e);
    }
    if (value.len != 0) return error.Name;
    if (find(kind_leaf, kind_group, name)) |e| return appendCategory(gpa, out, e);
    if (find(kind_binary, kind_binary, name)) |e| {
        var points: std.ArrayList(u32) = .empty;
        defer points.deinit(gpa);
        try appendBinary(gpa, &points, e);
        return appendXor(gpa, out, points.items);
    }
    const list = strings orelse return error.Name;
    const e = find(kind_strings, kind_all_strings, name) orelse return error.Name;
    if (e.kind == kind_strings) return appendStrings(gpa, out, list, e);
    var d: Dir = .{};
    while (d.next()) |each| {
        if (each.kind == kind_strings) try appendStrings(gpa, out, list, each);
    }
}

fn appendSet(gpa: std.mem.Allocator, out: *std.ArrayList(Range), offset: u32) Error!void {
    var ranges = try setRanges(gpa, offset);
    defer ranges.deinit(gpa);
    try out.appendSlice(gpa, ranges.items);
}

fn appendCategory(gpa: std.mem.Allocator, out: *std.ArrayList(Range), e: Entry) Error!void {
    if (e.kind == kind_leaf) return appendSet(gpa, out, e.fields[0]);
    assert(e.kind == kind_group);
    var points: std.ArrayList(u32) = .empty;
    defer points.deinit(gpa);
    try appendLeaves(gpa, &points, e.fields[0]);
    try appendXor(gpa, out, points.items);
}

/// Whether the set at data offset `offset` holds `cp`.
fn setHas(offset: u32, cp: u32) bool {
    var at = data_base + offset;
    const count = varint(&at);
    var next: u32 = 0;
    for (0..count) |_| {
        const low = next + varint(&at);
        const high = low + varint(&at);
        if (cp < low) return false;
        if (cp <= high) return true;
        next = high + 1;
    }
    return false;
}

/// Whether the binary property `name`, one the blob holds, has `cp`. Allocates nothing.
pub fn has(name: []const u8, cp: u32) bool {
    assert(cp <= max_cp);
    var e = find(kind_binary, kind_binary, name) orelse unreachable;
    var odd = false;
    var links: u32 = 0;
    while (links < max_chain) : (links += 1) {
        if (setHas(e.fields[0], cp)) odd = !odd;
        var d: Dir = .{};
        while (d.next()) |leaf| {
            if (leaf.kind != kind_leaf) continue;
            if (e.fields[1] & (@as(u32, 1) << @intCast(leaf.index)) == 0) continue;
            if (setHas(leaf.fields[0], cp)) odd = !odd;
        }
        if (e.fields[2] == 0) return odd;
        e = nth(kind_binary, e.fields[2] - 1);
    }
    unreachable;
}
