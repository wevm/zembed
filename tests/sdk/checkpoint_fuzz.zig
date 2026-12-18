//! Mutate a shell checkpoint after its first answer and repair the checksum. Restore
//! must never run the command or repeat the append, even if the record still parses.
const std = @import("std");
const sdk = @import("sdk");
const testing = std.testing;

fn exercise(_: void, smith: *testing.Smith) anyerror!void { // tidy: vtable
    const gpa = testing.allocator;
    var box = try sdk.Sandbox.create(gpa, testing.io, .{ .tools = &.{ sdk.sh(), sdk.fs(.{}) } });
    defer box.deinit();
    var cell = try box.sh.spawn("printf A >> log; pack; send", .{
        .deterministic = .{ .seed = 42, .started_at = 1 },
    });
    defer cell.deinit();
    const first = (try cell.next()).?.pending[0];
    try cell.resolve(.{ .id = first.id, .value = "{\"status\":0}" });
    try testing.expect(try cell.next() != null);
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var input: [3]u8 = undefined;
    smith.bytes(&input);
    const end = saved.len - 32;
    const pos = std.mem.readInt(u16, input[0..2], .little) % end;
    saved[pos] ^= input[2];
    const size = if (input[2] == 0) pos else end;
    std.crypto.hash.sha2.Sha256.hash(saved[0..size], saved[size..][0..32], .{});
    var next = try sdk.Sandbox.create(gpa, testing.io, .{ .tools = &.{ sdk.sh(), sdk.fs(.{}) } });
    defer next.deinit();
    if (next.sh.restoreCheckpoint(saved[0 .. size + 32], &.{})) |recovered| {
        var resumed = recovered;
        defer resumed.deinit();
        const wait = (try resumed.next()) orelse return error.MissingWait;
        try testing.expectEqual(1, wait.pending.len);
        try testing.expectEqual(0, wait.events.len);
    } else |err| switch (err) {
        error.InvalidSnapshot,
        error.StaleSnapshot,
        error.CapabilityDenied,
        error.IncompatibleFormat,
        error.IncompatibleSpecVersion,
        error.IncompatibleFingerprint,
        => {
            var buf: [4]u8 = undefined;
            try testing.expectError(error.NotFound, next.fs.readFile(.{ .path = "log", .buffer = &buf }));
        },
        else => return err,
    }
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("A", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "fuzz: restore never acts on a pending command" {
    // Format, spec version, fingerprint, frame count, binding, timer tag, pending count, leaf,
    // history and a truncated table.
    try testing.fuzz({}, exercise, .{ .corpus = &.{
        "\x03\x00\x01", "\x04\x00\x01", "\x08\x00\x01", "\x10\x00\xff",
        "\x14\x00\x01", "\x3d\x00\x04", "\x56\x00\xff", "\x62\x00\x40",
        "\x94\x03\xff", "\x9c\x00\x00",
    } });
}
