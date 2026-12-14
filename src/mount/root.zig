//! Admission for one live volume. The path has one spelling before any journal lookup.
const std = @import("std");

pub const recovery = @import("recovery.zig");
pub const max_bytes = 16 << 20;

/// Wire order: read, append, replace, create. Reserve 4 for remove and 5 for list.
pub fn check(path: []const u8, op: u32, rights: u32, size: u32, limit: u32, revision: u32) u32 {
    if (rights & 1 == 0 or (op != 0 and rights & 2 == 0)) return 1;
    if (op > 3) return 4;
    if (limit == 0 or limit > max_bytes or size > limit or path.len > 4096) return 3;
    if ((op == 2) != (revision != 0) or (op == 0 and size != 0)) return 2;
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
