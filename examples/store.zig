//! Transfer private files between owners and recover the earlier edit result.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    try expectError(error.NotFound, sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store }));
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .store = &store,
        .files = &.{.{ .path = "/work/log", .data = "A" }},
    });
    defer sandbox.deinit();
    var buf: [16]u8 = undefined;
    const log: sdk.Sandbox.Files.Lines = .{ .path = "log", .buffer = &buf };
    const edit: sdk.Sandbox.Files.Edit = .{
        .file = (try sandbox.fs.readText(log)).file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    };
    const first = try sandbox.fs.edit(edit);
    try expect(first == .committed);
    var next = try sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store });
    defer next.deinit();
    try expectError(error.OwnershipLost, sandbox.fs.readText(log));
    try expect(try next.fs.appendFile(.{ .path = "log", .data = "C" }) == .committed);
    const retry = try next.fs.edit(edit);
    try expect(std.meta.eql(first.committed.version, retry.committed.version));
    try std.testing.expectEqualStrings("BC", (try next.fs.readText(log)).text);
    try std.Io.File.stdout().writeStreamingAll(init.io, "BC\n");
}
