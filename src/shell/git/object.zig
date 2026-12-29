//! git's object model: SHA-1 names, loose object encoding, trees and commits, as
//! Documentation/gitformat-loose.txt and the `tree` and `commit` parsers in git's object.c
//! define them.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const flate = std.compress.flate;

pub const Oid = [20]u8;
pub const Hex = [40]u8;
pub const zero: Oid = @splat(0);

pub const Kind = enum { blob, tree, commit, tag };

pub const mode_file: u32 = 0o100644;
pub const mode_exec: u32 = 0o100755;
pub const mode_link: u32 = 0o120000;
pub const mode_tree: u32 = 0o40000;
pub const mode_submodule: u32 = 0o160000;

/// The most bytes an object holds once inflated.
pub const max_object = 64 << 20;

pub fn hex(oid: Oid) Hex {
    var out: Hex = undefined;
    const digits = "0123456789abcdef";
    for (oid, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 15];
    }
    assert(out.len == 40);
    assert(oid.len == 20);
    return out;
}

/// Reads 40 hex digits. Returns null for any other text.
pub fn parseHex(text: Bytes) ?Oid {
    assert(text.len <= max_len);
    if (text.len != 40) return null;
    assert(text.len == 40);
    var out: Oid = undefined;
    for (&out, 0..) |*b, i| {
        const hi = std.fmt.charToDigit(text[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(text[i * 2 + 1], 16) catch return null;
        b.* = hi * 16 + lo;
    }
    return out;
}

/// The name of an object: the SHA-1 of its header and its bytes.
pub fn name(kind: Kind, data: Bytes) Oid {
    assert(data.len <= max_object);
    var h = std.crypto.hash.Sha1.init(.{});
    var header: [32]u8 = undefined;
    const head = std.fmt.bufPrint(&header, "{s} {d}\x00", .{ @tagName(kind), data.len }) catch
        unreachable;
    assert(head.len <= header.len);
    h.update(head);
    h.update(data);
    var out: Oid = undefined;
    h.final(&out);
    return out;
}

/// A loose object's file: the zlib stream of its header and bytes, in stored blocks.
pub fn deflate(a: Allocator, kind: Kind, data: Bytes) Allocator.Error![]u8 {
    assert(data.len <= max_object);
    var plain: std.ArrayList(u8) = .empty;
    try plain.print(a, "{s} {d}\x00", .{ @tagName(kind), data.len });
    try plain.appendSlice(a, data);
    var out: std.Io.Writer.Allocating = .init(a);
    var raw = flate.Compress.Raw.init(&out.writer, &.{}, .zlib) catch return error.OutOfMemory;
    raw.writer.writeAll(plain.items) catch return error.OutOfMemory;
    raw.finish() catch return error.OutOfMemory;
    assert(out.written().len > plain.items.len);
    return out.written();
}

pub const Loose = struct { kind: Kind, data: Bytes };

pub const ParseError = error{ Corrupt, OutOfMemory };

/// Inflates a loose object's file and checks its header.
pub fn inflate(a: Allocator, file: Bytes) ParseError!Loose {
    assert(file.len <= max_len);
    var source: std.Io.Reader = .fixed(file);
    // On the stack, since `a` keeps every byte until the command ends and a tree walk inflates
    // one object per directory.
    var window: [flate.max_window_len]u8 = undefined;
    var stream = flate.Decompress.init(&source, .zlib, &window);
    var out: std.Io.Writer.Allocating = .init(a);
    _ = stream.reader.streamRemaining(&out.writer) catch return error.Corrupt;
    const plain = out.written();
    const nul = std.mem.findScalar(u8, plain, 0) orelse return error.Corrupt;
    const space = std.mem.findScalar(u8, plain[0..nul], ' ') orelse return error.Corrupt;
    const kind = std.meta.stringToEnum(Kind, plain[0..space]) orelse return error.Corrupt;
    const len = std.fmt.parseInt(u32, plain[space + 1 .. nul], 10) catch return error.Corrupt;
    if (plain.len - nul - 1 != len) return error.Corrupt;
    assert(nul < plain.len);
    return .{ .kind = kind, .data = plain[nul + 1 ..] };
}

pub const Entry = struct { mode: u32, name: Bytes, oid: Oid };

/// Splits a tree object into its entries, in stored order.
pub fn parseTree(a: Allocator, data: Bytes) ParseError![]Entry {
    assert(data.len <= max_object);
    var list: std.ArrayList(Entry) = .empty;
    var i: u32 = 0;
    while (i < data.len) {
        const space = std.mem.findScalarPos(u8, data, i, ' ') orelse return error.Corrupt;
        const nul = std.mem.findScalarPos(u8, data, space, 0) orelse return error.Corrupt;
        if (nul + 21 > data.len) return error.Corrupt;
        const mode = std.fmt.parseInt(u32, data[i..space], 8) catch return error.Corrupt;
        try list.append(a, .{
            .mode = mode,
            .name = data[space + 1 .. nul],
            .oid = data[nul + 1 ..][0..20].*,
        });
        i = @intCast(nul + 21);
    }
    assert(i == data.len);
    return list.items;
}

/// git's tree order: names compare as bytes, with a tree's name ending in `/`.
pub fn entryLess(_: void, x: Entry, y: Entry) bool {
    assert(x.name.len <= max_len);
    assert(y.name.len <= max_len);
    const n = @min(x.name.len, y.name.len);
    switch (std.mem.order(u8, x.name[0..n], y.name[0..n])) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    const xc: u8 = if (x.name.len > n) x.name[n] else if (x.mode == mode_tree) '/' else 0;
    const yc: u8 = if (y.name.len > n) y.name[n] else if (y.mode == mode_tree) '/' else 0;
    return xc < yc;
}

/// Writes a tree object from entries in any order.
pub fn encodeTree(a: Allocator, entries: []Entry) Allocator.Error![]u8 {
    assert(entries.len <= max_len);
    std.mem.sort(Entry, entries, {}, entryLess);
    var out: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        try out.print(a, "{o} {s}\x00", .{ e.mode, e.name });
        try out.appendSlice(a, &e.oid);
    }
    assert(out.items.len >= entries.len * 22);
    return out.items;
}

/// A person and a time, as a commit's `author` and `committer` lines hold them.
pub const Sign = struct {
    name: Bytes,
    email: Bytes,
    time: i64,
    /// Minutes east of UTC.
    offset: i32,

    pub fn line(s: Sign, a: Allocator) Allocator.Error![]u8 {
        assert(s.name.len <= max_len);
        assert(s.email.len <= max_len);
        const sign: u8 = if (s.offset < 0) '-' else '+';
        const abs: u32 = @abs(s.offset);
        return a.print("{s} <{s}> {d} {c}{d:0>2}{d:0>2}", .{
            s.name, s.email, s.time, sign, abs / 60, abs % 60,
        });
    }

    pub fn parse(text: Bytes) ?Sign {
        assert(text.len <= max_len);
        const lt = std.mem.findScalar(u8, text, '<') orelse return null;
        const gt = std.mem.findScalarPos(u8, text, lt, '>') orelse return null;
        const rest = std.mem.trim(u8, text[gt + 1 ..], " ");
        const space = std.mem.findScalar(u8, rest, ' ') orelse return null;
        const time = std.fmt.parseInt(i64, rest[0..space], 10) catch return null;
        const zone = rest[space + 1 ..];
        if (zone.len != 5) return null;
        assert(zone.len == 5);
        const hours = std.fmt.parseInt(i32, zone[1..3], 10) catch return null;
        const minutes = std.fmt.parseInt(i32, zone[3..5], 10) catch return null;
        const offset = hours * 60 + minutes;
        return .{
            .name = std.mem.trimEnd(u8, text[0..lt], " "),
            .email = text[lt + 1 .. gt],
            .time = time,
            .offset = if (zone[0] == '-') -offset else offset,
        };
    }
};

pub const Commit = struct {
    tree: Oid,
    parents: []const Oid,
    author: Sign,
    committer: Sign,
    /// The message after the blank line that ends the header.
    message: Bytes,
};

pub fn parseCommit(a: Allocator, data: Bytes) ParseError!Commit {
    assert(data.len <= max_object);
    const end = std.mem.find(u8, data, "\n\n") orelse data.len;
    var c: Commit = .{
        .tree = zero,
        .parents = &.{},
        .author = undefined,
        .committer = undefined,
        .message = if (end + 2 <= data.len) data[end + 2 ..] else "",
    };
    var parents: std.ArrayList(Oid) = .empty;
    var seen: u32 = 0;
    var it = std.mem.splitScalar(u8, data[0..end], '\n');
    while (it.next()) |line| {
        const space = std.mem.findScalar(u8, line, ' ') orelse continue;
        const key = line[0..space];
        const value = line[space + 1 ..];
        if (std.mem.eql(u8, key, "tree")) {
            c.tree = parseHex(value) orelse return error.Corrupt;
            seen |= 1;
        } else if (std.mem.eql(u8, key, "parent")) {
            try parents.append(a, parseHex(value) orelse return error.Corrupt);
        } else if (std.mem.eql(u8, key, "author")) {
            c.author = Sign.parse(value) orelse return error.Corrupt;
            seen |= 2;
        } else if (std.mem.eql(u8, key, "committer")) {
            c.committer = Sign.parse(value) orelse return error.Corrupt;
            seen |= 4;
        }
    }
    if (seen != 7) return error.Corrupt;
    assert(seen == 7);
    c.parents = parents.items;
    return c;
}

pub fn encodeCommit(a: Allocator, c: Commit) Allocator.Error![]u8 {
    assert(c.parents.len <= max_len);
    assert(c.message.len <= max_object);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "tree {s}\n", .{&hex(c.tree)});
    for (c.parents) |p| try out.print(a, "parent {s}\n", .{&hex(p)});
    try out.print(a, "author {s}\n", .{try c.author.line(a)});
    try out.print(a, "committer {s}\n\n", .{try c.committer.line(a)});
    try out.appendSlice(a, c.message);
    return out.items;
}
