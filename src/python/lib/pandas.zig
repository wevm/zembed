//! Group equal-length integer columns by one string column. The result borrows the input labels.

const std = @import("std");
const value = @import("../value.zig");
const Entry = value.Entry;
const Error = value.Error;
const Value = value.Value;

/// Return one dictionary per value column, with the groups in string order.
pub fn call(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    try ctx.charge(1);
    if (!std.mem.eql(u8, name, "group_sum")) return error.AttributeError;
    if (args.len != 2 or args[0] != .dict or args[1] != .str) return error.TypeError;
    const columns = args[0].dict;
    const key = args[1].str;
    if (columns.len == 0) return error.KeyError;
    if (columns.len > std.math.maxInt(u32)) return error.LimitExceeded;
    try ctx.charge(columns.len);
    var index: ?u32 = null;
    for (columns, 0..) |column, i| {
        if (column.value != .list) return error.TypeError;
        if (column.value.list.len != columns[0].value.list.len) return error.ValueError;
        try ctx.charge(column.key.len);
        if (std.mem.eql(u8, column.key, key)) index = @intCast(i);
    }
    const group = index orelse return error.KeyError;
    const labels = columns[group].value.list;
    if (labels.len > std.math.maxInt(u32)) return error.LimitExceeded;
    try ctx.charge(labels.len);
    const rows = try ctx.alloc.alloc(Row, labels.len);
    defer ctx.alloc.free(rows);
    var width: u64 = 1;
    for (rows, labels, 0..) |*row, label, i| {
        if (label != .str) return error.TypeError;
        width = @max(width, label.str.len);
        row.* = .{ .index = @intCast(i) };
    }

    // Heap construction and removal each visit at most one path per row.
    const levels = 1 + @as(u64, std.math.log2_int(u64, rows.len + 1));
    try ctx.charge(width *| rows.len *| (4 * levels + 1));
    std.sort.heap(Row, rows, labels, Row.less);
    var count: u32 = 0;
    for (rows, 0..) |*row, i| {
        const label = labels[row.index].str;
        row.first = i == 0 or !std.mem.eql(u8, label, labels[rows[i - 1].index].str);
        if (row.first) count += 1;
    }

    try ctx.charge((1 + @as(u64, rows.len)) *| (columns.len - 1));
    const out = try ctx.alloc.alloc(Entry, columns.len - 1);
    for (columns, 0..) |column, i| {
        if (i == group) continue;
        const sums = try ctx.alloc.alloc(Entry, count);
        var used: u32 = 0;
        for (rows) |row| {
            const item = column.value.list[row.index];
            if (item != .int) return error.TypeError;
            if (row.first) {
                sums[used] = .{ .key = labels[row.index].str, .value = item };
                used += 1;
            } else sums[used - 1].value.int +%= item.int;
        }
        std.debug.assert(used == count);
        out[i - @intFromBool(i > group)] = .{ .key = column.key, .value = .{ .dict = sums } };
    }
    return .{ .dict = out };
}

const Row = struct {
    index: u32,
    first: bool = false,

    fn less(labels: []const Value, a: Row, b: Row) bool {
        std.debug.assert(a.index < labels.len);
        std.debug.assert(b.index < labels.len);
        return std.mem.lessThan(u8, labels[a.index].str, labels[b.index].str);
    }
};
