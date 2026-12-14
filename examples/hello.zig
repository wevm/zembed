//! Calculate a total with one price tool.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{ .tools = &.{"price"}, .tool = price })},
    });
    defer os.deinit();

    var result = try os.js.exec(.{ .source = "text(2 * await tools.price())" });
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Call) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}
