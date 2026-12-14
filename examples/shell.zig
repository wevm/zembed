//! Inspect a script before it appends a reading to a private file.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/readings", .data = "31\n11\n" }},
        .programs = &.{ sdk.fs(), sdk.sh() },
    });
    defer os.deinit();

    const script: sdk.Os.Shell.Script = .{
        .source = "printf '2\\n' >> readings; sort -n readings",
    };
    var inspection = try os.sh.inspect(script);
    defer inspection.deinit();

    if (!inspection.supported) {
        for (inspection.reasons) |reason| {
            std.debug.print("{s} at byte {d}\n", .{ reason.code, reason.offset });
        }
        return;
    }

    var result = try os.sh.exec(script);
    defer result.deinit();

    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
