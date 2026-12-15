//! Drive `stores.zig` through the public `sdk` module: claim, transfer and replay private
//! files with the in-process memory store.
const std = @import("std");
const sdk = @import("sdk");
const repeat = @import("test_host.zig").repeat;
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Sandbox = sdk.Sandbox;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

test "memory: claims only the selected machine and keeps its writes" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    try expectError(error.Unsupported, Sandbox.create(gpa, io, .{ .id = "work" }));
    try expectError(error.NotFound, Sandbox.restore(gpa, io, .{ .store = &store }));
    {
        var box = try Sandbox.createLite(gpa, io, .{
            .id = "work",
            .store = &store,
            .tools = &.{sdk.fs(.{})},
        });
        defer box.deinit();
        try expectEqualStrings("work", box.id.?);
        try expectError(error.AlreadyExists, Sandbox.create(gpa, io, .{
            .id = "work",
            .store = &store,
        }));
        try expect(try box.fs.writeFile(.{ .path = "log", .data = "\xff", .mode = .create }) ==
            .committed);
        const view = try box.scope(.{});
        try expect(try view.fs.appendFile(.{ .path = "log", .data = "A" }) == .committed);
    }
    var next = try Sandbox.restoreLite(gpa, io, .{
        .id = "work",
        .store = &store,
        .tools = &.{sdk.fs(.{})},
    });
    defer next.deinit();
    var buf: [4]u8 = undefined;
    try expectEqualStrings("\xffA", try next.fs.readFile(.{ .path = "log", .buffer = &buf }));
    var other = try Sandbox.create(gpa, io, .{ .store = &store });
    defer other.deinit();
    try expectEqualStrings("default", other.id.?);
    try expectError(error.NotFound, other.fs.readFile(.{ .path = "log", .buffer = &buf }));
    // A second claim of the same machine fences the first owner.
    var claim = try Sandbox.restore(gpa, io, .{ .store = &store });
    defer claim.deinit();
    try expectError(error.OwnershipLost, other.fs.appendFile(.{ .path = "log", .data = "x" }));
}

test "memory: replays only the exact last edit with current permission" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    var box = try Sandbox.create(gpa, io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .store = &store,
    });
    defer box.deinit();
    var buf: [8]u8 = undefined;
    const log: Sandbox.Files.Lines = .{ .path = "log", .buffer = &buf };
    const file = (try box.fs.readText(log)).file;
    const edit: Sandbox.Files.Edit = .{
        .file = file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "a", .sequence = 1 },
    };
    const result = try box.fs.edit(edit);
    try expect(result == .committed);
    try expectError(error.Denied, Sandbox.restore(gpa, io, .{
        .store = &store,
        .permissions = .{ .read = &.{}, .write = &.{} },
    }));
    try expect(try box.fs.appendFile(.{ .path = "log", .data = "C" }) == .committed);
    {
        var next = try Sandbox.restore(gpa, io, .{ .store = &store });
        defer next.deinit();
        try expectError(error.OwnershipLost, box.fs.readText(log));
        try expectError(error.OwnershipLost, box.fs.edit(edit));
        const denied = try next.scope(.{ .permissions = .{ .read = &.{"/work"} } });
        try expectError(error.Denied, denied.fs.edit(edit));
        const replay = try next.fs.edit(edit);
        try expect(std.meta.eql(result.committed.version, replay.committed.version));
        var changed = edit;
        changed.new_text = "D";
        try expectError(error.Mismatch, next.fs.edit(changed));
        var gap = edit;
        gap.request = .{ .stream = "a", .sequence = 3 };
        try expectError(error.Gap, next.fs.edit(gap));
        var second = edit;
        second.request = .{ .stream = "a", .sequence = 2 };
        try expect(try next.fs.edit(second) == .conflict);
    }
    var last = try Sandbox.restore(gpa, io, .{ .store = &store });
    defer last.deinit();
    try expectError(error.Retired, last.fs.edit(edit));
    try expectEqualStrings("BC", (try last.fs.readText(log)).text);
    // A plain volume has no journal for an edit request.
    var plain = try Sandbox.create(gpa, io, .{ .files = &.{.{ .path = "/work/log", .data = "A" }} });
    defer plain.deinit();
    var request = edit;
    request.file = (try plain.fs.readText(log)).file;
    try expectError(error.Unsupported, plain.fs.edit(request));
}

test "memory: preserves the suffix across leaf splits and tail extension" {
    var store = try sdk.stores.memoryWithKey(gpa, @splat(7));
    defer store.deinit();
    const tail = try repeat(gpa, "\xe9\x9b\xaa\n", 1 << 17);
    defer gpa.free(tail);
    const seed = try std.mem.concat(gpa, u8, &.{ "A\n", tail });
    defer gpa.free(seed);
    {
        var box = try Sandbox.create(gpa, io, .{
            .files = &.{.{ .path = "/work/log", .data = seed }},
            .store = &store,
        });
        defer box.deinit();
        var buf: [64]u8 = undefined;
        for (0..10) |_| {
            const line = try box.fs.readText(.{ .path = "log", .line_count = 1, .buffer = &buf });
            try expect(try box.fs.edit(.{
                .file = line.file,
                .old_text = "A",
                .new_text = "AX",
            }) == .committed);
            try expect(try box.fs.appendFile(.{ .path = "log", .data = "!" }) == .committed);
        }
    }
    var next = try Sandbox.restore(gpa, io, .{ .store = &store });
    defer next.deinit();
    const buffer = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buffer);
    const bytes = try next.fs.readFile(.{ .path = "log", .buffer = buffer });
    const want = try std.mem.concat(gpa, u8, &.{ "AXXXXXXXXXX\n", tail, "!!!!!!!!!!" });
    defer gpa.free(want);
    try expectEqualStrings(want, bytes);
    const end = try next.fs.readText(.{ .path = "log", .start_line = (1 << 17) + 2, .buffer = buffer });
    try expectEqualStrings("!!!!!!!!!!", end.text);
    try expectEqual(1, end.line_count);
}
