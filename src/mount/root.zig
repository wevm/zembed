//! Admission for one live volume. The path has one spelling before any journal lookup.
const std = @import("std");

pub const recovery = @import("recovery.zig");
pub const max_bytes = 16 << 20;

/// Wire order: read, append, replace, create, remove, list.
pub fn check(path: []const u8, op: u32, rights: u32, size: u32, limit: u32, revision: u32) u32 {
    const required: u32 = switch (op) {
        0 => 1,
        4 => 7,
        5 => 9,
        else => 3,
    };
    if (rights & required != required) return 1;
    if (op > 5) return 4;
    if (limit == 0 or limit > max_bytes or size > limit or path.len > 4096) return 3;
    if ((op == 2 or op == 4) != (revision != 0)) return 2;
    if ((op == 0 or op >= 4) and size != 0) return 2;
    if (op == 5 and std.mem.eql(u8, path, "/w")) return 0;
    if (!std.mem.startsWith(u8, path, "/w/")) return 1;
    if (!std.unicode.utf8ValidateSlice(path) or std.mem.findAny(u8, path, "\x00\\") != null)
        return 2;
    var parts = std.mem.splitScalar(u8, path[3..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return 2;
    }
    std.debug.assert(path.len >= 4);
    std.debug.assert(size <= max_bytes);
    return 0;
}

/// The worker returns a complete sorted list of visible direct children, never a prefix.
pub fn reply(op: u32, bytes: []const u8) u32 {
    if (op == 4 and bytes.len != 0) return 2;
    if (op != 5 or bytes.len == 0) return 0;
    if (bytes.len > 65536) return 3;
    if (bytes[bytes.len - 1] != '\n' or !std.unicode.utf8ValidateSlice(bytes)) return 2;
    var names = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
    var previous: []const u8 = "";
    while (names.next()) |name| {
        if (name.len == 0 or name[0] == '.' or name.len > 4093) return 2;
        if (!std.mem.lessThan(u8, previous, name)) return 2;
        for (name) |c| if (c < 32 or c == 127 or c == '/' or c == '\\') return 2;
        previous = name;
    }
    return 0;
}
