//! Guard a price edit against a peer's change and read back the current price.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/price.txt", .data = "19" }},
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();

    var buffer: [32]u8 = undefined;
    const price = try os.fs.readText(.{ .path = "price.txt", .buffer = &buffer });
    const peer = try os.scope(.{});
    _ = try peer.fs.appendFile(.{ .path = "price.txt", .data = " USD" });

    // The old text still matches, but the file reference predates the append.
    const result = try os.fs.edit(.{
        .file = price.file,
        .old_text = "19",
        .new_text = "21",
    });

    const handle = try os.fs.open(.{ .path = "price.txt" });
    const count = try handle.readInto(.{ .buffer = &buffer, .offset = 0 });
    try handle.close();

    std.debug.print("{s}: {s}\n", .{ @tagName(result), buffer[0..count] });
}
