//! Let a script fetch a price through one registered transport.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{sdk.network(.{ .send = send })},
    });
    defer sandbox.deinit();

    // Guest fetch calls this action. Each hop passes the grant before the transport sees it.
    var result = try sandbox.js.exec(
        \\const quote = await sandbox.net.fetch({ url: 'https://api.example.org/price' })
        \\text(2 * Number(quote.body))
    , .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}

// A local transport. A real one sends the request with an HTTP client.
fn send(_: ?*anyopaque, _: std.Io, hop: sdk.Sandbox.Network.Hop) std.Io.Cancelable!sdk.Sandbox.Network.Reply {
    const body = hop.allocator.dupe(u8, "21") catch return .{ .message = "Tool failed" };
    return .{ .response = .{ .status = 200, .body = body } };
}
