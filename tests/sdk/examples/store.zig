//! Transfer private files between owners and recover the earlier edit result.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    try expectError(error.NotFound, sdk.Os.restore(init.gpa, init.io, .{ .store = &store }));
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .store = &store,
        .files = &.{.{ .path = "/work/log", .data = "A" }},
    });
    defer os.deinit();
    var buf: [16]u8 = undefined;
    const log: sdk.Os.Files.Lines = .{ .path = "log", .buffer = &buf };
    const edit: sdk.Os.Files.Edit = .{
        .file = (try os.fs.readText(log)).file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    };
    const first = try os.fs.edit(edit);
    try expect(first == .committed);
    var next = try sdk.Os.restore(init.gpa, init.io, .{ .store = &store });
    defer next.deinit();
    try expectError(error.OwnershipLost, os.fs.readText(log));
    try expect(try next.fs.appendFile(.{ .path = "log", .data = "C" }) == .committed);
    const retry = try next.fs.edit(edit);
    try expect(std.meta.eql(first.committed.version, retry.committed.version));
    try std.testing.expectEqualStrings("BC", (try next.fs.readText(log)).text);
    try publish(init);
    try std.Io.File.stdout().writeStreamingAll(init.io, "BC\n");
}

fn publish(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .store = &store,
        .files = &.{.{ .path = "/work/d/old", .data = "A" }},
    });
    defer os.deinit();
    var branch = try os.fork();
    defer branch.deinit();
    try branch.fs.rm(.{ .path = "d/old" });
    for ([_][]const u8{ "a", "b", "c", "distant" }) |path|
        _ = try branch.fs.appendFile(.{ .path = path, .data = "X" });
    var changes = try branch.diff();
    defer changes.deinit();
    _ = try branch.fs.appendFile(.{ .path = "a", .data = "Y" });
    const request: @FieldType(sdk.Os.Files.Edit, "request") = .{ .stream = "publish", .sequence = 1 };
    try expect(try os.apply(.{ .changes = changes, .request = request }) == .committed);
    var next = try sdk.Os.restore(init.gpa, init.io, .{ .store = &store });
    defer next.deinit();
    try expectError(error.OwnershipLost, os.fork());
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("X", try next.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try expectError(error.NotFound, next.fs.readFile(.{ .path = "d/old", .buffer = &buf }));
    _ = try next.fs.appendFile(.{ .path = "d/new", .data = "N" });
    try expect(try next.apply(.{ .changes = changes, .request = request }) == .committed);
    try expect(try next.apply(.{ .changes = changes }) == .conflict);
}
