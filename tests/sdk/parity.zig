//! One SDK transcript line followed by a raw checkpoint, for tests/sdk/parity.ts.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var os = try sdk.Os.create(init.gpa, init.io, .{ .programs = &.{sdk.javascript(.{})} });
    defer os.deinit();
    if (args.len == 2 and std.mem.eql(u8, args[1], "fork")) {
        _ = try os.fs.writeText(.{ .target = .{ .path = "note" }, .text = "A" });
        var branch = try os.fork();
        defer branch.deinit();
        _ = try branch.fs.writeFile(.{ .path = "note", .mode = .replace, .data = "X" });
        var review = try branch.diff();
        defer review.deinit();
        _ = try branch.fs.writeFile(.{ .path = "note", .mode = .replace, .data = "Y" });
        if (try os.apply(.{ .changes = review }) != .committed) return error.Conflict;
        var buf: [8]u8 = undefined;
        const data = try os.fs.readFile(.{ .path = "note", .buffer = &buf });
        try std.Io.File.stdout().writeStreamingAll(init.io, data);
        return std.Io.File.stdout().writeStreamingAll(init.io, "\n");
    }
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const input = try stdin.interface.allocRemaining(arena, .limited(8 << 20));
    if (args.len == 4) {
        var session = if (input.len == 0)
            try os.js.session.create(.{})
        else
            try os.js.session.restore(input);
        defer session.deinit();
        const turn = try session.spawn(.{
            .source = if (input.len == 0) args[1] else args[3],
            .language = if (input.len == 0) .ts else .js,
        });
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        try describe(turn.state(), &stdout.interface);
        try stdout.interface.writeByte('\n');
        if (input.len == 0) try session.snapshot(&stdout.interface);
        return stdout.interface.flush();
    }
    var cell = if (input.len == 0) try os.js.spawn(.{
        .source = args[1],
        .language = .ts,
        .limits = .{ .slice = try std.fmt.parseInt(u64, args[2], 10) },
    }) else try os.js.restore(input);
    defer cell.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    try describe(cell.state(), out);
    if (input.len == 0) {
        try out.writeByte('\n');
        try cell.snapshot(out);
    } else {
        for (0..1024) |_| {
            const state = cell.state();
            switch (state.status) {
                .paused => try cell.proceed(),
                .waiting => {
                    const id = state.pending[state.pending.len - 1].id;
                    if (id == 2) {
                        try cell.reject(.{ .id = id, .message = "denied" });
                    } else try cell.resolve(.{ .id = id, .value = "42" });
                },
                .done, .failed => break,
            }
            if (cell.state().status != .paused) try describe(cell.state(), out);
        } else return error.TooManySteps;
        try out.writeByte('\n');
    }
    try out.flush();
}

fn describe(state: sdk.State, out: *std.Io.Writer) !void {
    try out.print("{s}[", .{@tagName(state.status)});
    for (state.pending) |call| try out.print("{d},", .{call.id});
    try out.writeByte(']');
    for (state.events) |event| switch (event) {
        .call => |c| try out.print("{s}:{d}:{s}|", .{ c.tool, c.id, c.input }),
        .output => |o| try out.print("text:{s}|", .{o.text}),
        .store => |s| try out.print("{s}={s}|", .{ s.key, s.value }),
        .cleared => |id| try out.print("clear:{d}|", .{id}),
        .yield => try out.writeAll("yield|"),
    };
}
