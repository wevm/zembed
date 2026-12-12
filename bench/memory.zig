//! Measure the same fleet through its lifetime. Linux PSS counts shared image pages once.
//! Each cell mutates a prototype after checking that no other cell changed it.
const std = @import("std");
const backend = @import("backend");
const Cell = backend.Cell;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const count = if (args.len == 2) try std.fmt.parseInt(u32, args[1], 10) else 100;
    if (count == 0 or count > 10000 or args.len > 2) return error.InvalidFleet;
    const cells = try init.gpa.alloc(Cell, count);
    defer init.gpa.free(cells);
    var live: u32 = 0;
    defer for (cells[0..live]) |*cell| cell.close();
    const base = try sample(init.io, "base");
    const start = std.Io.Timestamp.now(init.io, .awake);
    for (cells) |*cell| {
        cell.* = try Cell.open(.{ .seed = 1 });
        live += 1;
    }
    const elapsed = start.durationTo(.now(init.io, .awake));
    std.debug.print("{d} cells, {d} ns/open\n", .{ count, @divTrunc(elapsed.nanoseconds, count) });
    const opened = try sample(init.io, "open");
    for (cells, 0..) |*cell, i| {
        var buf: [256]u8 = undefined;
        const js = try std.fmt.bufPrint(&buf,
            \\if ('tag' in []) throw Error('leak'); Array.prototype.tag={d};
            \\if (await tools.lookup({{}}) !== [].tag) throw Error('alias'); text('isolated')
        , .{i});
        if (cell.start(backend.empty_context, js) != .waiting) return error.Isolation;
    }
    const waiting = try sample(init.io, "waiting");
    for (cells, 0..) |*cell, i| {
        var buf: [16]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buf, "{d}", .{i});
        if (try cell.resolve(1, reply, false) != .done) return error.Isolation;
        if (std.mem.indexOf(u8, cell.report(), "isolated") == null) return error.WrongReport;
        try cell.recycle();
    }
    const recycled = try sample(init.io, "recycle");
    for (cells) |*cell| {
        const state = cell.start(backend.empty_context, "if ('tag' in []) throw Error('leak')");
        if (state != .done) return error.RecycleLeak;
    }
    // Keep a bounded burst live. A reset that only moves the heap cursor retains these pages.
    const burst = cells[0..@min(count, 8)];
    for (burst) |*cell| {
        try cell.recycle();
        const source = "globalThis.live = new Uint8Array(4 << 20); await tools.echo(1)";
        if (cell.start(backend.empty_context, source) != .waiting) return error.Burst;
    }
    const peak = try sample(init.io, "burst");
    for (burst) |*cell| try cell.recycle();
    const reset = try sample(init.io, "reset");
    if (peak < reset + 3584 * burst.len) return error.RetainedPages;
    for (cells) |*cell| cell.close();
    live = 0;
    const closed = try sample(init.io, "closed");
    // Allow 8 MiB for code and compiler pools plus a fraction of one copied image per cell.
    const fixed = base + 8192;
    if (opened > fixed + 64 * count) return error.OpenBudget;
    if (@max(waiting, recycled) > fixed + 128 * count) return error.LiveBudget;
    if (closed > fixed) return error.CloseBudget;
}

fn sample(io: std.Io, phase: []const u8) !u64 {
    var pss: ?u64 = null;
    var buf: [4096]u8 = undefined;
    const rollup = try std.Io.Dir.cwd().readFile(io, "/proc/self/smaps_rollup", &buf);
    var lines = std.mem.tokenizeScalar(u8, rollup, '\n');
    std.debug.print("{s}", .{phase});
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const key = fields.next() orelse continue;
        for ([_][]const u8{ "Rss:", "Pss:", "Private_Dirty:" }) |label| {
            if (!std.mem.eql(u8, key, label)) continue;
            const value = fields.next() orelse return error.MissingValue;
            if (std.mem.eql(u8, key, "Pss:")) pss = try std.fmt.parseInt(u64, value, 10);
            std.debug.print(" {s} {s} KiB", .{ key, value });
        }
    }
    std.debug.print("\n", .{});
    return pss orelse error.MissingPss;
}
