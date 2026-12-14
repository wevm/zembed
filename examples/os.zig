//! Give a reader access to one file in a private workspace.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/price", .data = "21" }},
    });
    defer os.deinit();

    const reader = try os.scope(.{
        .programs = &.{"fs"},
        .permissions = .{ .read = &.{"/work/price"} },
    });

    var buffer: [32]u8 = undefined;
    const price = try reader.fs.readFile(.{ .path = "price", .buffer = &buffer });
    std.debug.print("Price: {s}\n", .{price});
}
