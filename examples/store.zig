//! Transfer private files between owners and recover the earlier edit result.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    try expectError(error.NotFound, sdk.Runtime.restore(init.gpa, init.io, .{ .store = &store }));
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .store = &store,
        .files = &.{.{ .path = "/work/log", .data = "A" }},
    });
    defer runtime.deinit();
    var buf: [16]u8 = undefined;
    const log: sdk.Runtime.Files.Lines = .{ .path = "log", .buffer = &buf };
    const edit: sdk.Runtime.Files.Edit = .{
        .file = (try runtime.fs.readText(log)).file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    };
    const first = try runtime.fs.edit(edit);
    try expect(first == .committed);
    var next = try sdk.Runtime.restore(init.gpa, init.io, .{ .store = &store });
    defer next.deinit();
    try expectError(error.OwnershipLost, runtime.fs.readText(log));
    try expect(try next.fs.appendFile(.{ .path = "log", .data = "C" }) == .committed);
    const retry = try next.fs.edit(edit);
    try expect(std.meta.eql(first.committed.version, retry.committed.version));
    try std.testing.expectEqualStrings("BC", (try next.fs.readText(log)).text);
    try std.Io.File.stdout().writeStreamingAll(init.io, "BC\n");
}
