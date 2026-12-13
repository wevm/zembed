//! Checkpoint a call from a custom realm, then resume it in another process.
const std = @import("std");
const cell = @import("cell");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    const out = &stdout.interface;
    if (args.len != 2) return error.InvalidCommand;
    if (std.mem.eql(u8, args[1], "save")) {
        var first = try cell.Cell.open(.{ .slice = 1001 });
        defer first.close();
        const source = "ledger.add(7); text(String(await (await import('ledger')).default.settle()))";
        if (first.start(cell.empty_context, source) != .waiting) return error.MissingCall;
        if (std.mem.indexOf(u8, first.report(), "\"input\":\"12\"") == null) return error.WrongBalance;
        try first.snapshot(out);
        // A recycled cell starts at five even after the first cell mutated its closure.
        try first.recycle();
        if (first.start(cell.empty_context, "if (ledger.add(1) !== 6) throw Error()") != .done)
            return error.LeakedBalance;
    } else {
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
        const bytes = try stdin.interface.allocRemaining(arena, .limited(cell.Cell.max_snapshot_bytes));
        var resumed = try cell.Cell.thaw(.{}, bytes);
        defer resumed.close();
        if (std.mem.eql(u8, args[1], "answer")) {
            if (try resumed.resolve(1, "30", false) != .paused) return error.ExpectedPause;
            try resumed.snapshot(out);
        } else if (std.mem.eql(u8, args[1], "finish")) {
            for (0..64) |_| {
                if (try resumed.proceed() != .paused) break;
            } else return error.TooManySlices;
            try out.writeAll(resumed.report());
        } else return error.InvalidCommand;
    }
    try out.flush();
}
