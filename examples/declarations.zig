//! Declare a sandbox's tools in TypeScript for a model or a host's type checker.
const std = @import("std");
const sdk = @import("sdk");

const Market = struct {
    fn quote(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "42" };
    }
};

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{ .name = "market", .actions = &.{.{
            .name = "quote",
            .description = "Returns the price of `units` units in cents.",
            .schema =
            \\{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}
            ,
            .run = Market.quote,
        }} })},
    });
    defer sandbox.deinit();

    // Each action's schema becomes its input type, and its description a doc comment.
    const declarations = try sandbox.declarations(init.gpa);
    defer init.gpa.free(declarations);
    std.debug.print("{s}", .{declarations});
}
