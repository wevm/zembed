//! Replay cost of a manual shell or Python cell through the public Zig SDK. Each row records a
//! script that waits on n host calls in turn, then times a replay from its n answers. A replay
//! that stays linear in its answers keeps the cost per answer flat as n doubles.
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Runtime = sdk.Runtime;

const counts = [_]u32{ 32, 64, 128, 256 };
const samples = 5;
const seed: sdk.Deterministic = .{ .seed = 7, .started_at = 0 };

const Language = enum { sh, py };

fn source(buf: []u8, language: Language, n: u32) ![]const u8 {
    return switch (language) {
        .sh => std.fmt.bufPrint(buf, "i=0; while [ $i -lt {d} ]; do step $i; i=$((i+1)); done", .{n}),
        .py => std.fmt.bufPrint(buf, "for i in range({d}):\n    tools.step(str(i))\n", .{n}),
    };
}

fn spawn(box: *Runtime, language: Language, text: []const u8, options: sdk.ScriptOptions) !sdk.Cell {
    return switch (language) {
        .sh => box.sh.spawn(text, options),
        .py => box.py.spawn(text, options),
    };
}

// Answer each wait in turn, then return the cell's answers, which the caller frees.
fn record(box: *Runtime, language: Language, text: []const u8, n: u32) !sdk.Cell.Answers {
    var cell = try spawn(box, language, text, .{ .deterministic = seed });
    defer cell.deinit();
    const reply = if (language == .sh) "{\"status\":0}" else "\"ok\"";
    var waits: u32 = 0;
    while (try cell.next()) |state| {
        assert(state.pending.len == 1);
        try cell.resolve(.{ .id = state.pending[0].id, .value = reply });
        waits += 1;
    }
    if (waits != n) return error.WrongWaits;
    return cell.takeAnswers();
}

pub fn main(init: std.process.Init) !void {
    var out_buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;
    try out.writeAll("| Language | Answers | Replay (ms, median of 5) | Per answer (µs) |\n");
    try out.writeAll("| :--- | ---: | ---: | ---: |\n");
    for ([_]Language{ .sh, .py }) |language| {
        for (counts) |n| {
            var box = try Runtime.create(init.gpa, init.io, .{ .tools = &.{ sdk.sh(), sdk.python() } });
            defer box.deinit();
            var buf: [128]u8 = undefined;
            const text = try source(&buf, language, n);
            var answers = try record(&box, language, text, n);
            defer answers.deinit();
            var times: [samples]u64 = undefined;
            for (&times) |*slot| {
                const start = std.Io.Timestamp.now(init.io, .awake);
                var replay = try spawn(&box, language, text, .{ .deterministic = seed, .answers = answers.items });
                defer replay.deinit();
                if (try replay.next() != null) return error.ReplayWaits;
                const end = std.Io.Timestamp.now(init.io, .awake);
                slot.* = @intCast(end.nanoseconds - start.nanoseconds);
            }
            std.mem.sort(u64, &times, {}, std.sort.asc(u64));
            const median = times[samples / 2];
            const ms = @as(f64, @floatFromInt(median)) / 1e6;
            const per = @as(f64, @floatFromInt(median)) / 1e3 / @as(f64, @floatFromInt(n));
            try out.print("| {t} | {d} | {d:.3} | {d:.1} |\n", .{ language, n, ms, per });
            try out.flush();
        }
    }
}
