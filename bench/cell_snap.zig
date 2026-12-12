//! `cell-snap`: writes and resumes snapshots of a Code Mode cell on the zembed engine, for the
//! snapshot rows of `zig build cell-metrics` (bench/cells.zig). `zembed-cell` has no snapshot
//! request, so this program drives `cell.zig` directly, as `djs run --snapshot-after` and
//! `djs resume` drive djs.
//!
//! cell-snap write SOURCE OUT   runs the cell in SOURCE to its first wait and writes OUT
//! cell-snap resume IN          thaws IN, settles call 1 with `1`, and prints the cell's report
//!
//! Exits 1 when the cell does not stop where the command expects.
const std = @import("std");
const backend = @import("backend");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 4 and std.mem.eql(u8, args[1], "write")) {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(1 << 20));
        var cell = try backend.Cell.open(.{ .seed = 1 });
        defer cell.close();
        const state = cell.start(backend.empty_context, source);
        if (state != .waiting) return fail(cell.report());
        var out: std.Io.Writer.Allocating = .init(arena);
        try cell.snapshot(&out.writer);
        assert(out.written().len > 10);
        return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = out.written() });
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "resume")) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(256 << 20));
        var cell = try backend.Cell.thaw(.{}, bytes);
        defer cell.close();
        const state = try cell.resolve(1, "1", false);
        if (state != .done) return fail(cell.report());
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.writeAll(cell.report());
        try stdout.interface.writeByte('\n');
        return stdout.interface.flush();
    }
    std.debug.print("usage: cell-snap write SOURCE OUT | cell-snap resume IN\n", .{});
    std.process.exit(2);
}

fn fail(report: []const u8) noreturn {
    std.debug.print("cell-snap: the cell stopped elsewhere: {s}\n", .{report});
    std.process.exit(1);
}
