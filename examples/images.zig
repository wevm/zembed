//! Build a runtime image from a setup script and start every cell of a sandbox from it.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    // Setup runs once. Each cell starts from its result.
    const image = try sdk.images.build(init.gpa, .{
        .scripts = &.{"globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)"},
    });
    defer init.gpa.free(image);
    try sdk.images.validate(image);

    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .image = image })},
    });
    defer sandbox.deinit();
    var run = try sandbox.js.exec("text(money(4200))", .{});
    defer run.deinit();

    const text = run.output[0].text;
    if (!std.mem.eql(u8, text, "$42.00")) return error.Unexpected;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{text});
    try stdout.interface.flush();
}
