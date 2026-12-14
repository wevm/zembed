//! Ordered private file walks. Bound traversal, input bytes and encoded results separately.
const std = @import("std");
const blocks = @import("blocks.zig");
const Bytes = []const u8;
const Match = struct { line: u32, start: u32, end: u32 };
pub const Entry = struct { name: Bytes, slot: u32 };

pub fn lower(entries: []const Entry, key: Bytes) u32 {
    var lo: u32 = 0;
    var hi: u32 = @intCast(entries.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, entries[mid].name, key)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub const Results = struct {
    data: std.ArrayList(u8) = .empty,
    count: u32 = 0,

    pub fn reset(self: *Results) void {
        self.data.clearRetainingCapacity();
        self.count = 0;
    }

    pub fn append(self: *Results, gpa: std.mem.Allocator, path: Bytes, match: ?Match) !void {
        std.debug.assert(path.len <= 4096);
        const n = path.len + 4;
        const record = try self.data.addManyAsSlice(gpa, n + @as(u32, if (match != null) 12 else 0));
        std.mem.writeInt(u32, record[0..4], @intCast(path.len), .little);
        @memcpy(record[4..n], path);
        if (match) |m| {
            std.mem.writeInt(u32, record[n..][0..4], m.line, .little);
            std.mem.writeInt(u32, record[n + 4 ..][0..4], m.start, .little);
            std.mem.writeInt(u32, record[n + 8 ..][0..4], m.end, .little);
        }
        self.count += 1;
    }
};

// A star consumes bytes within a component. A complete ** component consumes directories.
fn component(pattern: Bytes, name: Bytes, fuel: *u32) error{Limit}!bool {
    var p: u32 = 0;
    var i: u32 = 0;
    var star: ?u32 = null;
    var retry: u32 = 0;
    while (i < name.len) {
        if (fuel.* == 0) return error.Limit;
        fuel.* -= 1;
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = p;
            retry = i;
        } else if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[i])) {
            p += 1;
            i += 1;
        } else {
            p = star orelse return false;
            retry += 1;
            i = retry;
        }
    }
    return std.mem.allEqual(u8, pattern[p..], '*');
}

fn glob(pattern: Bytes, name: Bytes, fuel: *u32) error{Limit}!bool {
    var parts = std.mem.splitScalar(u8, pattern, '/');
    var names = std.mem.splitScalar(u8, name, '/');
    var star: ?@TypeOf(parts) = null;
    var retry = names;
    while (names.peek()) |part| {
        if (parts.next()) |pat| {
            if (std.mem.eql(u8, pat, "**")) {
                star = parts;
                retry = names;
                continue;
            }
            if (try component(pat, part, fuel)) {
                _ = names.next();
                continue;
            }
        }
        parts = star orelse return false;
        _ = retry.next() orelse return false;
        names = retry;
    }
    while (parts.next()) |pat| if (!std.mem.eql(u8, pat, "**")) return false;
    return true;
}

// Filter candidate positions in parallel. A match can cross a vector or page boundary.
fn find(data: Bytes, from: u32, text: Bytes, fuel: *u32) error{Limit}!?u32 {
    std.debug.assert(from <= data.len);
    std.debug.assert(text.len != 0);
    if (text.len > data.len - from) return null;
    const width = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(width, u8);
    const Mask = @Int(.unsigned, width);
    const last: u32 = @intCast(text.len - 1);
    var pos = from;
    while (pos + width + last <= data.len) : (pos += width) {
        const a: V = data[pos..][0..width].*;
        const b: V = data[pos + last ..][0..width].*;
        var mask: Mask = @bitCast(a == @as(V, @splat(text[0])));
        mask &= @bitCast(b == @as(V, @splat(text[last])));
        while (mask != 0) : (mask &= mask - 1) {
            const at = pos + @ctz(mask);
            if (std.mem.eql(u8, data[at..][0..text.len], text)) return at;
            if (fuel.* < last) return error.Limit;
            fuel.* -= last;
        }
    }
    while (pos + last < data.len) : (pos += 1) {
        if (std.mem.eql(u8, data[pos..][0..text.len], text)) return pos;
    }
    return null;
}

pub fn scan(tree: anytype, path: Bytes, request: anytype) blocks.Error!bool {
    const results = &tree.results;
    results.reset();
    var prefix_buf: [4097]u8 = undefined;
    std.debug.assert(path.len < prefix_buf.len);
    @memcpy(prefix_buf[0..path.len], path);
    prefix_buf[path.len] = '/';
    const prefix = prefix_buf[0 .. path.len + 1];
    const entries = tree.ordered.items;
    var bytes = request.start;
    var fuel: u32 = 64 << 20;
    const max = @min(request.end, 4096);
    for (entries[lower(entries, prefix)..], 0..) |entry, index| {
        const name = entry.name;
        if (!std.mem.startsWith(u8, name, prefix)) break;
        if (index >= request.revision) return false;
        const file = &tree.files.items[entry.slot];
        const cost = if (request.op == .glob) @as(u32, @intCast(name.len)) else file.size();
        if (cost > bytes) return false;
        bytes -= cost;
        if (!blocks.validText(name)) continue;
        if (request.op == .glob) {
            if (!(try glob(request.a, name[prefix.len..], &fuel))) continue;
            if (results.count == max) return false;
            try results.append(tree.space.gpa, name, null);
            continue;
        }
        file.checkText() catch continue;
        const data = try file.range(&tree.space, 0, file.size(), .borrow);
        var cursor: u32 = 0;
        while (try find(data, cursor, request.a, &fuel)) |at| {
            if (results.count == max) return false;
            const end: u32 = @intCast(at + request.a.len);
            try results.append(tree.space.gpa, name, .{
                .line = file.lineAt(at),
                .start = at,
                .end = end,
            });
            cursor = end;
        }
    }
    return true;
}
