//! Runs a cell: a module that awaits a host call, which the cell reports and the host settles.
//! The cell writes a snapshot while it waits, and a fresh cell thaws it and finishes the run, as
//! a host that restarted between the call and its answer would.
const std = @import("std");
const cell_mod = @import("cell");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // Keep the host block deliberately unaligned in size and large enough for the Node image.
    const limits: cell_mod.Limits = .{ .memory_bytes = (32 << 20) + 17, .seed = 1 };
    const size = try cell_mod.Cell.memoryRequired(limits);
    const storage = try gpa.alignedAlloc(u8, .@"16", size);
    defer gpa.free(storage);
    var cell = try cell_mod.Cell.initInPlace(limits, storage);
    // `tools.lookup` is a nested call: the promise waits until the host resolves call 1.
    const source = "const n: number = await tools.lookup({ key: 'answer' }); text(`answer: ${n}`)";
    const state = cell.startWithLanguage(cell_mod.empty_context, source, .ts);
    if (state != .waiting) return error.Unexpected;
    if (std.mem.indexOf(u8, cell.report(), "\"tool\":\"lookup\"") == null) return error.Unexpected;

    // The snapshot holds the whole paused cell, so the first cell can close.
    var snapshot: std.Io.Writer.Allocating = .init(gpa);
    defer snapshot.deinit();
    try cell.snapshot(&snapshot.writer);
    cell.close();

    var thawed = try cell_mod.Cell.thaw(.{}, snapshot.written());
    defer thawed.close();
    if (try thawed.resolve(1, "42", false) != .done) return error.Unexpected;
    if (std.mem.indexOf(u8, thawed.report(), "answer: 42") == null) return error.Unexpected;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{thawed.report()});
    try stdout.interface.flush();
}
