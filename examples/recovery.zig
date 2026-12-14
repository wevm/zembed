//! Suspend a pipeline and hand its checkpoint to another host through a store.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var memory: sdk.Os.MemoryStore = .{ .gpa = init.gpa, .io = init.io };
    defer memory.deinit();
    const store = memory.store();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 1) {
        try denials(init, store);
        try takeover(init, store);
        try checkpoint(init, store);
        try expectError(error.PermissionDenied, sdk.Os.restore(init.gpa, init.io, .{
            .store = store,
            .grants = 1,
        }));
    } else if (args.len == 2 and std.mem.eql(u8, args[1], "create")) {
        try checkpoint(init, store);
        const bytes = try arena.alloc(u8, 16 << 10);
        const head = (try store.load(store.context, "default", bytes)) orelse return error.NotFound;
        return std.Io.File.stdout().writeStreamingAll(init.io, bytes[0..head.len]);
    } else if (args.len == 2 and std.mem.eql(u8, args[1], "resume")) {
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
        const bytes = try stdin.interface.allocRemaining(arena, .limited(16 << 10));
        const result = try store.compare_exchange(store.context, .{
            .id = "default",
            .expected = null,
            .head = bytes,
        });
        try expect(result == .stored);
    } else return error.InvalidCommand;

    var os = try sdk.Os.restore(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();
    var output: [4096]u8 = undefined;
    const job = try os.wait(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .exited);
    // Two parent polls, four upstream polls and six downstream polls.
    try expect(job.fuel == 12);
    try equal("AB", job.stdout);
    try expectError(error.Busy, os.spawn(.{ .id = "again", .name = "cat" }));
    try std.Io.File.stdout().writeStreamingAll(init.io, job.stdout);
}

fn checkpoint(init: std.process.Init, store: sdk.Os.Store) !void {
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();
    try os.spawn(.{ .id = "copy", .name = "pipe", .stdin = "AB" });
    for (0..5) |_| try os.step();
    var output: [2]u8 = undefined;
    const job = try os.getJob(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .running);
    try expect(job.fuel == 5);
    try equal("A", job.stdout);
    try os.@"suspend"();
    try expectError(error.OwnershipLost, os.wait(.{ .id = "copy", .buffer = &output }));
}

fn denials(init: std.process.Init, store: sdk.Os.Store) !void {
    try expectError(error.NotFound, sdk.Os.restore(init.gpa, init.io, .{ .store = store }));
    var os = try sdk.Os.createStored(init.gpa, init.io, .{ .store = store, .id = "empty" });
    defer os.deinit();
    try expectError(error.PermissionDenied, os.spawn(.{ .id = "copy", .name = "cat" }));
    try expectError(error.PermissionDenied, os.spawn(.{ .id = "copy", .name = "pipe" }));
    try expectError(error.NotCheckpointable, os.spawn(.{ .id = "copy", .name = "js" }));
    try expectError(error.OwnershipLost, sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "empty",
    }));
}

fn takeover(init: std.process.Init, store: sdk.Os.Store) !void {
    var original = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    });
    defer original.deinit();
    try original.spawn(.{ .id = "copy", .name = "cat", .stdin = "AB" });
    try expectError(error.Busy, sdk.Os.restore(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    }));
    var replacement = try sdk.Os.restore(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
        .takeover = true,
    });
    defer replacement.deinit();
    try expectError(error.OwnershipLost, original.step());
    var output: [2]u8 = undefined;
    try expectError(error.OwnershipLost, original.getJob(.{ .id = "copy", .buffer = &output }));
    var current = try sdk.Os.restore(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
        .takeover = true,
    });
    defer current.deinit();
    // A takeover can publish identical bytes. The fresh token alone fences the reader.
    try expectError(error.OwnershipLost, replacement.getJob(.{ .id = "copy", .buffer = &output }));
    try current.cancel();
    var receipt = try sdk.Os.restore(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    });
    defer receipt.deinit();
    try expectError(error.OwnershipLost, current.wait(.{ .id = "copy", .buffer = &output }));
    const job = try receipt.wait(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .cancelled);
    try expect(job.fuel == 0);
    try equal("", job.stdout);
}
