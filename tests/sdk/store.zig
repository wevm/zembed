//! Claim the SQLite file after a cut in the Wasm driver. The first observation
//! covers one byte at revision two, after the seed. The first edit publishes three.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var input = std.Io.File.stdin().readerStreaming(init.io, &.{});
    var key: [32]u8 = undefined;
    try input.interface.readSliceAll(&key);
    var store = try sdk.stores.sqlite(args[1], key);
    defer store.deinit();
    var sandbox = try sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store });
    defer sandbox.deinit();
    var buf: [4]u8 = undefined;
    const log: sdk.Sandbox.Files.Lines = .{ .path = "log", .buffer = &buf };
    const current = try sandbox.fs.readText(log);
    try std.testing.expectEqualStrings(args[2], current.text);
    var original = current.file;
    original.version.revision = 2;
    const result = try sandbox.fs.edit(.{
        .file = original,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    });
    try std.testing.expect(result == .committed);
    try std.testing.expectEqual(3, result.committed.version.revision);
    try std.testing.expectEqualStrings("B", (try sandbox.fs.readText(log)).text);
}
