//! Text reads borrow prefixes of a finite snapshot and advance its shared cursor.
//! CPython counts characters for sizes and hints. Fuel counts UTF-8 bytes instead.
const std = @import("std");
const v = @import("value.zig");
const assert = std.debug.assert;

const Chunk = struct { text: []const u8, chars: u64 };

/// Borrow the unread suffix from the handle, never from an iterator copy.
pub fn cursor(ctx: anytype, value: v.Value) v.Error!*[]const u8 {
    switch (value) {
        .file => |file| {
            if (file.closed) return error.ValueError;
            if (!std.mem.eql(u8, file.mode, "r")) return error.OSError;
            return &file.data;
        },
        .stream => |channel| {
            if (!std.mem.eql(u8, channel, "stdin")) return error.OSError;
            return &ctx.stdin;
        },
        else => return error.TypeError,
    }
}

/// Borrow the next complete line only if both the read and integer conversion fit.
pub fn peekNumericLine(text: []const u8, budget: u64) ?v.Value {
    const limit = @min(text.len, budget / 2);
    if (limit == 0) return null;
    if (std.mem.indexOfScalar(u8, text[0..limit], '\n')) |i| return .{ .str = text[0 .. i + 1] };
    if (limit != text.len) return null;
    return .{ .str = text };
}

fn take(ctx: anytype, remaining: *[]const u8, size: i64, stop_at_lf: bool) v.Error!Chunk {
    const text = remaining.*;
    var end: u64 = 0;
    var chars: u64 = 0;
    while (end < text.len and chars != size) {
        const first = text[@intCast(end)];
        const width = std.unicode.utf8ByteSequenceLength(first) catch return error.ValueError;
        try ctx.charge(width);
        if (width > text.len - end) return error.ValueError;
        if (width > 1) {
            const bytes = text[@intCast(end)..][0..width];
            _ = std.unicode.utf8Decode(bytes) catch return error.ValueError;
        }
        end += width;
        chars += 1;
        if (stop_at_lf and first == '\n') break;
    }
    assert(chars <= end);
    assert(end <= text.len);
    remaining.* = text[@intCast(end)..];
    return .{ .text = text[0..@intCast(end)], .chars = chars };
}

/// Return a borrowed line including its LF, or an empty slice at EOF.
pub fn line(ctx: anytype, remaining: *[]const u8) v.Error![]const u8 {
    const chunk = try take(ctx, remaining, -1, true);
    assert(chunk.chars != 0 or remaining.len == 0);
    return chunk.text;
}

/// Return text or a list of lines that borrow the machine's input snapshot.
pub fn read(
    ctx: anytype,
    remaining: *[]const u8,
    name: []const u8,
    args: []const v.Value,
) v.Error!v.Value {
    const single = std.mem.eql(u8, name, "readline");
    const many = std.mem.eql(u8, name, "readlines");
    if (!single and !many and !std.mem.eql(u8, name, "read")) return error.OSError;
    if (args.len > 1) return error.TypeError;
    const size: i64 = if (args.len == 0) -1 else switch (args[0]) {
        .int => |n| n,
        .boolean => |b| @intFromBool(b),
        .none => if (single) return error.TypeError else -1,
        else => return error.TypeError,
    };
    if (!many and !single and size < 0) {
        const text = remaining.*;
        try ctx.charge(text.len);
        if (!std.unicode.utf8ValidateSlice(text)) return error.ValueError;
        remaining.* = "";
        return .{ .str = text };
    }
    if (!many) return .{ .str = (try take(ctx, remaining, size, single)).text };

    var lines: std.ArrayList(v.Value) = .empty;
    var chars: u64 = 0;
    while (remaining.len != 0) {
        if (lines.items.len == 1 << 16) return error.LimitExceeded;
        try ctx.charge(1);
        const chunk = try take(ctx, remaining, -1, true);
        assert(chunk.chars > 0);
        try lines.append(ctx.alloc, .{ .str = chunk.text });
        chars += chunk.chars;
        if (size > 0 and chars > size) break;
    }
    return .{ .list = lines.items };
}
