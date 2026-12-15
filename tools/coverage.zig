//! Check a merged kcov report against line coverage floors. Each argument after the report
//! directory reads `PREFIX=FLOOR`, such as `src/sdk/=91`, and covers the files under that
//! prefix of the repository. Prints each group's least covered files and its total, then
//! exits 1 when a group falls below its floor in percent.
const std = @import("std");
const assert = std.debug.assert;

const File = struct { file: []const u8, covered_lines: []const u8, total_lines: []const u8 };
const Report = struct { files: []const File };
const Row = struct { name: []const u8, covered: u64, total: u64 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    const text = try dir.readFileAlloc(init.io, "coverage.json", arena, .limited(64 << 20));
    const report = try std.json.parseFromSliceLeaky(Report, arena, text, .{
        .ignore_unknown_fields = true,
    });
    var buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    const out = &stderr.interface;
    var failed = false;
    for (args[2..]) |group| {
        const eq = std.mem.indexOfScalar(u8, group, '=') orelse return error.Usage;
        const floor = try std.fmt.parseFloat(f64, group[eq + 1 ..]);
        if (floor < 0 or floor > 100) return error.Usage;
        if (!try check(arena, out, report.files, group[0..eq], floor)) failed = true;
    }
    try out.flush();
    if (failed) std.process.exit(1);
}

// Print one group and report whether it meets its floor.
fn check(
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    files: []const File,
    prefix: []const u8,
    floor: f64,
) !bool {
    const needle = try arena.print("/{s}", .{prefix});
    var rows: std.ArrayList(Row) = .empty;
    var covered: u64 = 0;
    var total: u64 = 0;
    for (files) |file| {
        const at = std.mem.lastIndexOf(u8, file.file, needle) orelse continue;
        const row: Row = .{
            .name = file.file[at + 1 ..],
            .covered = try std.fmt.parseInt(u64, file.covered_lines, 10),
            .total = try std.fmt.parseInt(u64, file.total_lines, 10),
        };
        assert(row.covered <= row.total);
        covered += row.covered;
        total += row.total;
        try rows.append(arena, row);
    }
    if (total == 0) {
        try out.print("{s}: no lines, floor {d}%\n", .{ prefix, floor });
        return false;
    }
    std.mem.sort(Row, rows.items, {}, lessCovered);
    for (rows.items[0..@min(rows.items.len, 12)]) |row| {
        try out.print("  {s}: {d} of {d} lines\n", .{ row.name, row.covered, row.total });
    }
    const percent = 100 * @as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(total));
    try out.print("{s}: {d:.2}% of lines ({d} of {d}) in {d} files, floor {d}%\n", .{
        prefix, percent, covered, total, rows.items.len, floor,
    });
    assert(covered <= total);
    return percent >= floor;
}

fn lessCovered(_: void, a: Row, b: Row) bool {
    const left = a.covered * @max(b.total, 1);
    const right = b.covered * @max(a.total, 1);
    return left < right;
}
