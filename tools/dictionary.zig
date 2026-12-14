//! Record a deterministic tool wait as a compression dictionary for small snapshots.
const std = @import("std");
const js = @import("js");
const Cell = @import("cell").Cell;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cell = try Cell.openIsolated(32 << 20, 10_000_000);
    defer cell.close();
    try js.web.start(cell.vm);
    cell.run.slice = 0;
    const context =
        \\{"ordered":true,"room":1048576,"stored":[],"all_tools":[]}
    ;
    if (cell.start(context, "text(await tools.echo())") != .waiting) return error.NoWait;
    cell.vm.current_native = .undefined;
    cell.vm.sources[1] = .{};
    var bytes: [65535]u8 = undefined;
    var raw = std.Io.Writer.fixed(&bytes);
    try js.snapshot.encode(cell.vm, init.gpa, &raw, cell.all.template, null, true);
    var out = std.Io.Writer.Allocating.init(init.gpa);
    defer out.deinit();
    try out.writer.writeInt(u16, @intCast(raw.end), .little);
    try js.lz.compressImage(init.gpa, raw.buffered(), &out.writer);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.written() });
}
