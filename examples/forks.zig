//! Publish the reviewed price without including a later branch edit.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/price.txt", .data = "19" }},
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();

    var branch = try os.fork();
    defer branch.deinit();
    _ = try branch.fs.writeFile(.{ .path = "price.txt", .mode = .replace, .data = "21" });

    var changes = try branch.diff();
    defer changes.deinit();

    // The review keeps 21 even after the branch moves on to 23.
    _ = try branch.fs.writeFile(.{ .path = "price.txt", .mode = .replace, .data = "23" });
    const result = try os.apply(.{ .changes = changes });

    var buffer: [32]u8 = undefined;
    const published = try os.fs.readText(.{ .path = "price.txt", .buffer = &buffer });
    std.debug.print("{s} {s}\n", .{ @tagName(result), published.text });
}
