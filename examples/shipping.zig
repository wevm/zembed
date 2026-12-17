//! Quote a parcel without sending the order or the sandbox to the carrier.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{ sdk.sh(), sdk.python() },
    });
    defer sandbox.deinit();
    var order = try sandbox.sh.spawn(
        \\python -c 'print(48 + int(tools.freight("Lisbon")))'
    , .{});
    defer order.deinit();

    while (try order.next()) |state| {
        const call = state.pending[0];
        if (std.mem.eql(u8, call.tool, "freight") and std.mem.eql(u8, call.input, "\"Lisbon\"")) {
            try order.resolve(.{ .id = call.id, .value = "\"7\"" });
        } else try order.reject(.{ .id = call.id, .message = "No quote" });
    }

    var result = try order.result(null);
    defer result.deinit();
    try std.testing.expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"55\n"}
    , result.value.?);
}
