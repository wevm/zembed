//! Send a command the runtime has to a hand, and keep the rest of the pipeline here.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{sdk.sh()} });
    defer runtime.deinit();
    var script = try runtime.sh.spawn("grep -r TODO src | wc -l", .{
        .host_commands = &.{"grep"},
    });
    defer script.deinit();

    // A real harness runs `argv` on its hand.
    while (try script.next()) |state| for (state.pending) |call| {
        // {"argv":["grep", …], …}
        std.debug.print("{s}\n", .{call.input});
        try script.resolve(.{ .id = call.id, .value =
            \\{"status":0,"stdout":"src/a.ts:TODO\nsrc/b.ts:TODO\n"}
        });
    };

    var result = try script.result(null);
    defer result.deinit();
    const expected =
        \\{"exitCode":0,"stderr":"","stdout":"2\n"}
    ;
    std.debug.assert(std.mem.eql(u8, result.value.?, expected));
}
