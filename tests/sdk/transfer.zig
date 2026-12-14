//! Hold a live JavaScript wait for the crash harness, or resume one host call.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn waiting(state: sdk.State, id: u32, fresh: bool) !void {
    try expect(state.status == .waiting);
    try expect(state.pending.len == 1);
    const call = state.pending[0];
    try expect(call.id == id);
    try expect(call.timer_ms == null);
    try expect(call.omitted);
    try equal("null", call.input);
    try equal(if (id == 1) "calculate" else "read", call.tool);
    try expect(state.events.len == @intFromBool(fresh));
    if (fresh) try std.testing.expectEqualDeep(call, state.events[0].call);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const start = std.mem.eql(u8, args[1], "start");
    const finish = std.mem.eql(u8, args[1], "finish");
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{})},
        .limits = .{ .fuel = 100_000 },
    });
    defer os.deinit();
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    var cell = if (start) try os.js.spawn(.{ .source = args[2] }) else try os.js.restore(
        try stdin.interface.allocRemaining(arena, .limited(8 << 20)),
    );
    defer cell.deinit();
    try waiting(cell.state(), if (finish) 2 else 1, start);
    const stdout = std.Io.File.stdout();
    if (std.mem.eql(u8, args[1], "inspect")) {
        try cell.reject(.{ .id = 1, .message = "uncertain" });
        const failure = cell.state();
        try expect(failure.status == .failed);
        try expect(failure.events.len == 0);
        try expect(failure.pending.len == 0);
        const message = failure.@"error".?.message;
        try equal("Error: uncertain", message);
        return stdout.writeStreamingAll(init.io, message["Error: ".len..]);
    }
    if (!start and !finish) {
        const answer = try std.json.Stringify.valueAlloc(arena, args[2], .{});
        try cell.resolve(.{ .id = 1, .value = answer });
        try waiting(cell.state(), 2, true);
    }
    if (start or std.mem.eql(u8, args[1], "deliver")) {
        var bytes = std.Io.Writer.Allocating.init(arena);
        try cell.snapshot(&bytes.writer);
        try stdout.writeStreamingAll(init.io, bytes.written());
        if (start and init.environ_map.contains("TRANSFER_LIVE")) {
            const line = try arena.print("{d}\n", .{bytes.written().len});
            try std.Io.File.stderr().writeStreamingAll(init.io, line);
            var byte: [1]u8 = undefined;
            try stdin.interface.readSliceAll(&byte);
            return error.ExpectedKill;
        }
        return;
    }
    const current = if (finish) args[2] else args[3];
    try cell.resolve(.{ .id = 2, .value = try std.json.Stringify.valueAlloc(arena, current, .{}) });
    const state = cell.state();
    try expect(state.status == .done);
    try expect(state.events.len == 1);
    try expect(state.pending.len == 0);
    try stdout.writeStreamingAll(init.io, state.events[0].output.text);
}
