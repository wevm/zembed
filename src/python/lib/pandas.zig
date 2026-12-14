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
    if (rows.len < 16 or !bucket(rows, labels)) std.sort.heap(Row, rows, labels, Row.less);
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

// Count a small alphabet in sorted order. Leave rows untouched on a ninth
// distinct label so the heap sort can take over without another allocation.
fn bucket(rows: []Row, labels: []const Value) bool {
    std.debug.assert(rows.len == labels.len);
    std.debug.assert(rows.len >= 16);
    const Bin = struct { key: []const u8, next: u32 };
    var bins: [8]Bin = undefined;
    var used: u32 = 0;
    for (labels) |label| {
        var i: u32 = 0;
        while (i < used and std.mem.lessThan(u8, bins[i].key, label.str)) i += 1;
        if (i == used or !std.mem.eql(u8, bins[i].key, label.str)) {
            if (used == bins.len) return false;
            @memmove(bins[i + 1 .. used + 1], bins[i..used]);
            bins[i] = .{ .key = label.str, .next = 0 };
            used += 1;
        }
        bins[i].next += 1;
    }
    var offset: u32 = 0;
    for (bins[0..used]) |*bin| {
        const count = bin.next;
        bin.next = offset;
        offset += count;
    }
    std.debug.assert(offset == rows.len);
    for (labels, 0..) |label, i| {
        for (bins[0..used]) |*bin| {
            if (!std.mem.eql(u8, bin.key, label.str)) continue;
            rows[bin.next].index = @intCast(i);
            bin.next += 1;
            break;
        } else unreachable;
    }
    return true;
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
