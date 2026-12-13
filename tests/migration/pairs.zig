//! Compare the original module with the TypeScript compiler's output through two cells.
//! The generator marks expected exceptions. Two syntax errors never count as a match.
const std = @import("std");
const backend = @import("cell");
const Cell = backend.Cell;

const Pair = struct {
    seed: u32,
    ts: []const u8,
    js: []const u8,
    calls: u32,
    throws: bool,
};

pub fn main(init: std.process.Init) !void {
    const limits: backend.Limits = .{ .seed = 1, .max_checks = 20, .memory_bytes = 4 << 20 };
    var ts = try Cell.open(limits);
    defer ts.close();
    var js = try Cell.open(limits);
    defer js.close();
    var buffer: [64 << 10]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    while (try input.interface.takeDelimiter('\n')) |line| {
        const parsed = try std.json.parseFromSlice(Pair, init.gpa, line, .{});
        defer parsed.deinit();
        compare(&ts, &js, parsed.value) catch |err| {
            std.debug.print("{s}\nTS {s}\nJS {s}\n", .{ line, ts.report(), js.report() });
            return err;
        };
        try ts.recycle();
        try js.recycle();
    }
}

fn compare(ts: *Cell, js: *Cell, pair: Pair) !void {
    var a = ts.startWithLanguage(backend.empty_context, pair.ts, .ts);
    var b = js.start(backend.empty_context, pair.js);
    for (0..pair.calls + 1) |i| {
        if (a != b) return error.State;
        if (ts.vm.fuel != js.vm.fuel) return error.Fuel;
        if (a == .failed) {
            // The printer moves source positions. Compare the exception up to its stack.
            if (!pair.throws or i != pair.calls) return error.UnexpectedFailure;
            const left = exception(ts.report()) orelse return error.WrongException;
            const right = exception(js.report()) orelse return error.WrongException;
            if (!std.mem.eql(u8, left, right)) return error.Exception;
            return;
        }
        if (!std.mem.eql(u8, ts.report(), js.report())) return error.Report;
        if (i == pair.calls) {
            if (a != .done or pair.throws) return error.MissingOutcome;
            return;
        }
        if (a != .waiting) return error.MissingCall;
        const id: u32 = @intCast(i + 1);
        const answer = if (id == 1) "17" else "29";
        a = try ts.resolve(id, answer, false);
        b = try js.resolve(id, answer, false);
    }
    unreachable;
}

fn exception(report: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, report, "RangeError: seed-") == null) return null;
    return report[0 .. std.mem.indexOf(u8, report, "\\n") orelse report.len];
}
