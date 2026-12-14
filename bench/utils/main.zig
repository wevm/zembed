//! Measure fresh utility jobs with warm storage and in-memory file completions.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const programs = [_]kernel.Program{
    jobs.program("sort"),
    jobs.program("head"),
    jobs.program("wc"),
};
const rounds = 1000;
const Case = struct {
    label: []const u8,
    request: kernel.Request,
    expected: []const u8,
};

fn run(storage: []u8, case: Case, input: []const u8, check: bool) !void {
    std.debug.assert(storage.len >= @sizeOf(kernel.Job));
    std.debug.assert(input.len == 16384);
    var pool = std.heap.FixedBufferAllocator.init(storage);
    const job = try kernel.Job.init(pool.allocator(), &programs, case.request, .{});
    defer job.deinit();
    if (case.request.args.len != 0) {
        if (!job.step()) return error.NoStep;
        const read = job.pending(0) orelse return error.NoRead;
        if (read.kind != .read or !std.mem.eql(u8, read.path, "log")) return error.BadRead;
        if (!job.complete(0, read.id, .{ .ok = input })) return error.BadReply;
    }
    const result = job.wait();
    if (result.status != .exited or result.code != 0) return error.BadExit;
    if (result.truncated or result.stderr.len != 0) return error.BadStreams;
    if (check) try std.testing.expectEqualStrings(case.expected, result.stdout);
    std.mem.doNotOptimizeAway(result.stdout);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const wc = args.len == 2 and std.mem.eql(u8, args[1], "--wc");
    if (!wc and args.len != 1) return error.InvalidArguments;
    const storage = try init.gpa.create(kernel.Job);
    defer init.gpa.destroy(storage);
    const bytes = std.mem.asBytes(storage);

    // An odd stride permutes all 1024 fixed-width decimal keys exactly once.
    var sorted: [1024][16]u8 = undefined;
    var rows: @TypeOf(sorted) = undefined;
    for (&sorted, 0..) |*row, i| {
        _ = try std.fmt.bufPrint(row, "{d:0>15}\n", .{i});
        rows[i * 613 % rows.len] = row.*;
    }
    const input = std.mem.asBytes(&rows);
    const prefix = input[0 .. 10 * 16];
    const cases = [_]Case{
        .{ .label = "sort-file", .expected = std.mem.asBytes(&sorted), .request = .{
            .name = "sort",
            .args = &.{"log"},
        } },
        .{ .label = "sort-stdin", .expected = std.mem.asBytes(&sorted), .request = .{
            .name = "sort",
            .stdin = input,
        } },
        .{ .label = "head-file", .expected = prefix, .request = .{
            .name = "head",
            .args = &.{"log"},
        } },
        .{ .label = "head-stdin", .expected = prefix, .request = .{
            .name = "head",
            .stdin = input,
        } },
        .{ .label = "wc-file", .expected = "1024 log\n", .request = .{
            .name = "wc",
            .args = &.{ "-l", "log" },
        } },
    };
    const selected = cases[0..if (wc) cases.len else cases.len - 1];
    for (selected) |case| try run(bytes, case, input, true);
    for (selected) |case| {
        const start = std.Io.Timestamp.now(init.io, .awake);
        for (0..rounds) |_| try run(bytes, case, input, false);
        const elapsed = std.Io.Timestamp.now(init.io, .awake).nanoseconds - start.nanoseconds;
        std.debug.print("{s} {d}\n", .{ case.label, @divTrunc(elapsed, rounds) });
    }
}
