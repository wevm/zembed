//! Lexical POSIX paths. The output never establishes containment or permission to open a file.
const std = @import("std");
const Value = @import("../value.zig").Value;
const Error = @import("../value.zig").Error;
const Op = enum { basename, dirname, isabs, join, normpath };

pub fn call(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    const op = std.meta.stringToEnum(Op, name) orelse return error.AttributeError;
    if (args.len == 0 or (op != .join and args.len != 1)) return error.TypeError;
    try ctx.charge(args.len);
    if (op == .join) return join(ctx, args);
    if (args[0] != .str) return error.TypeError;
    const path = args[0].str;
    if (op == .isabs) return .{ .boolean = std.mem.startsWith(u8, path, "/") };
    try ctx.charge(path.len);
    if (op == .normpath) return .{ .str = try normalize(ctx.alloc, path) };
    const offset = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    if (op == .basename) return .{ .str = path[offset..] };
    std.debug.assert(op == .dirname);
    const head = path[0..offset];
    const trimmed = std.mem.trimEnd(u8, head, "/");
    return .{ .str = if (trimmed.len == 0) head else trimmed };
}

fn join(ctx: anytype, args: []const Value) Error!Value {
    var first: u32 = 0;
    var total: u32 = 0;
    for (args, 0..) |arg, i| {
        if (arg != .str) return error.TypeError;
        if (std.mem.startsWith(u8, arg.str, "/")) {
            first = std.math.cast(u32, i) orelse return error.LimitExceeded;
            total = 0;
        }
        const len = std.math.cast(u32, arg.str.len) orelse return error.LimitExceeded;
        total = std.math.add(u32, total, len) catch return error.LimitExceeded;
        total = std.math.add(u32, total, 1) catch return error.LimitExceeded;
    }
    try ctx.charge(total);
    var out: std.ArrayList(u8) = .initBuffer(try ctx.alloc.alloc(u8, total));
    for (args[first..]) |arg| {
        if (out.items.len != 0 and out.getLast() != '/') out.appendAssumeCapacity('/');
        out.appendSliceAssumeCapacity(arg.str);
    }
    std.debug.assert(out.items.len <= total);
    return .{ .str = out.items };
}

fn normalize(alloc: std.mem.Allocator, path: []const u8) Error![]const u8 {
    const slashes = path.len - std.mem.trimStart(u8, path, "/").len;
    const root = if (slashes == 2) slashes else @min(slashes, 1);
    var out: std.ArrayList(u8) = .initBuffer(try alloc.alloc(u8, path.len));
    out.appendSliceAssumeCapacity(path[0..root]);
    var parts = std.mem.tokenizeScalar(u8, path[root..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            const body = out.items[root..];
            if (body.len == 0 and root != 0) continue;
            // Each reverse scan removes the segment it scans, except a retained two-byte '..'.
            const split = std.mem.lastIndexOfScalar(u8, body, '/');
            const last = if (split) |i| body[i + 1 ..] else body;
            if (last.len != 0 and !std.mem.eql(u8, last, "..")) {
                out.shrinkRetainingCapacity(root + (split orelse 0));
                continue;
            }
        }
        if (out.items.len > root) out.appendAssumeCapacity('/');
        out.appendSliceAssumeCapacity(part);
    }
    std.debug.assert(out.items.len >= root);
    std.debug.assert(out.items.len <= path.len);
    return if (out.items.len == 0) "." else out.items;
}
