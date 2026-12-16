//! The index, version 2 of Documentation/gitformat-index.txt: sorted entries of a path,
//! its mode and blob, then a SHA-1 of everything before it. The volume keeps no inode
//! data, so each entry's times, device, inode and owner are zero, and git rehashes the file
//! when it compares, as it does for a racily clean entry.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const object = @import("object.zig");
const Oid = object.Oid;

pub const Entry = struct { path: Bytes, oid: Oid, mode: u32, size: u32 };

/// The most entries an index holds.
pub const max_entries = 1 << 20;

pub const Error = error{ Corrupt, OutOfMemory };

fn lessPath(_: void, x: Entry, y: Entry) bool {
    assert(x.path.len <= max_len);
    assert(y.path.len <= max_len);
    return std.mem.lessThan(u8, x.path, y.path);
}

/// Reads an index file. An empty file is an empty index.
pub fn parse(a: Allocator, data: Bytes) Error![]Entry {
    assert(data.len <= max_len);
    if (data.len == 0) return &.{};
    if (data.len < 32 or !std.mem.eql(u8, data[0..4], "DIRC")) return error.Corrupt;
    const version = std.mem.readInt(u32, data[4..8], .big);
    const count = std.mem.readInt(u32, data[8..12], .big);
    if (version != 2 or count > max_entries) return error.Corrupt;
    assert(count <= max_entries);
    const list = try a.alloc(Entry, count);
    var at: u32 = 12;
    for (list) |*e| {
        if (at + 62 > data.len) return error.Corrupt;
        const fixed = data[at..][0..62];
        const flags = std.mem.readInt(u16, fixed[60..62], .big);
        const len: u32 = flags & 0xfff;
        if (at + 62 + len >= data.len) return error.Corrupt;
        e.* = .{
            .mode = std.mem.readInt(u32, fixed[24..28], .big),
            .size = std.mem.readInt(u32, fixed[36..40], .big),
            .oid = fixed[40..60].*,
            .path = try a.dupe(u8, data[at + 62 ..][0..len]),
        };
        at += (62 + len + 8) / 8 * 8;
    }
    assert(at <= data.len);
    return list;
}

/// Writes entries in path order, with the trailing SHA-1.
pub fn encode(a: Allocator, entries: []Entry) Allocator.Error![]u8 {
    assert(entries.len <= max_entries);
    std.mem.sort(Entry, entries, {}, lessPath);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "DIRC");
    try writeInt(&out, a, 2);
    try writeInt(&out, a, @intCast(entries.len));
    for (entries) |e| {
        const start = out.items.len;
        try out.appendNTimes(a, 0, 24);
        try writeInt(&out, a, e.mode);
        try out.appendNTimes(a, 0, 8);
        try writeInt(&out, a, e.size);
        try out.appendSlice(a, &e.oid);
        const len: u16 = @intCast(@min(e.path.len, 0xfff));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, len)));
        try out.appendSlice(a, e.path);
        const total = (out.items.len - start + 8) / 8 * 8;
        try out.appendNTimes(a, 0, start + total - out.items.len);
    }
    var sum: Oid = undefined;
    std.crypto.hash.Sha1.hash(out.items, &sum, .{});
    try out.appendSlice(a, &sum);
    assert(out.items.len >= 32);
    return out.items;
}

fn writeInt(out: *std.ArrayList(u8), a: Allocator, v: u32) Allocator.Error!void {
    assert(out.items.len <= max_len);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    assert(out.items.len >= 4);
}

/// Returns the position of `path`, or where it would go.
pub fn find(entries: []const Entry, path: Bytes) struct { at: u32, found: bool } {
    assert(entries.len <= max_entries);
    assert(path.len <= max_len);
    var lo: u32 = 0;
    var hi: u32 = @intCast(entries.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].path, path)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return .{ .at = mid, .found = true },
        }
    }
    return .{ .at = lo, .found = false };
}
