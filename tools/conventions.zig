//! Measures AGENTS.md's testing convention as an Uphill check, scored in the `testing` category
//! of `.agents/uphill/uphill.yaml`, whose descriptions `uphill rules --write` turns into rules.
//!
//! - `unit-tests`: one item per Zig file under `src`, which passes when it holds no unit test
//!   (AGENTS.md, Testing). A fuzz test, named `fuzz: ...`, stays (AGENTS.md, Testing), and
//!   a bare `test { ... }` only references declarations, so neither counts.
//! Appends the lines to the file at `$UPHILL_METRICS`, or writes them to stdout. Run from the
//! repository root.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    var sources: std.ArrayList([]const u8) = .empty;
    try walk(arena, io, "src", &sources);
    std.mem.sort([]const u8, sources.items, {}, lessThan);
    for (sources.items) |path| {
        if (!std.mem.endsWith(u8, path, ".zig")) continue;
        const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
        const count = unitTests(text);
        if (count == 0) {
            try w.print("unit-tests {s} pass\n", .{path});
        } else {
            try w.print("unit-tests {s} fail note \"unit tests: {d}\"\n", .{ path, count });
        }
    }

    var buffer: [4096]u8 = undefined;
    if (init.environ_map.get("UPHILL_METRICS")) |path| {
        const file = try cwd.createFile(io, path, .{ .truncate = false });
        defer file.close(io);
        var writer = file.writer(io, &buffer);
        try writer.seekTo(try file.length(io));
        try writer.interface.writeAll(out.written());
        try writer.interface.flush();
    } else {
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.writeAll(out.written());
        try stdout.interface.flush();
    }
}

/// Counts the named test declarations at the start of a line, leaving out fuzz tests.
fn unitTests(text: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (!std.mem.startsWith(u8, line, "test \"")) continue;
        if (std.mem.startsWith(u8, line, "test \"fuzz:")) continue;
        count += 1;
    }
    return count;
}

fn walk(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try out.append(arena, try std.fs.path.join(arena, &.{ root, entry.path }));
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
