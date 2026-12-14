//! Sort a private file in the shell, total it in Python and print the result in JavaScript.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.javascript(.{}), sdk.fs(), sdk.sh(), sdk.python() },
        .files = &.{.{ .path = "/work/input.json", .data = "[31,11]" }},
    });
    defer os.deinit();

    var sorted = try os.sh.exec(.{ .source = "jq -r '.[]' < input.json | sort -n > numbers" });
    defer sorted.deinit();
    if (sorted.exit_code != 0) return error.SortFailed;

    var total = try os.py().exec(.{
        .source = "print(sum(map(int, open('numbers').read().splitlines())))",
    });
    defer total.deinit();
    if (total.code != 0) return error.SumFailed;

    var cell = try os.js.spawn(.{ .source = "text('Total: ' + await tools.total())" });
    defer cell.deinit();

    const call = cell.state().pending[0];
    try cell.resolve(.{ .id = call.id, .value = total.stdout });
    std.debug.print("{s}\n", .{cell.state().events[0].output.text});
}
