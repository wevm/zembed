//! Keep the process alive until the reader saves its checkpoint and kills it.
const std = @import("std");
const cut = @import("utility_cut.zig");

pub fn main(init: std.process.Init) !void {
    try @import("utility_awk.zig").main();
    try @import("utility_json.zig").main();
    try @import("utility_layout.zig").main();
    try @import("utility_operands.zig").main();
    try cut.exercise();
    try std.Io.File.stdout().writeStreamingAll(init.io, std.mem.asBytes(&cut.stream));
    var buf: [1]u8 = undefined;
    _ = try std.Io.File.stdin().readStreaming(init.io, &.{&buf});
    return error.ExpectedCut;
}
