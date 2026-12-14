//! Recover an edit receipt after a new owner appends to the log.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();

    var os = try sdk.Os.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .store = &store,
    });
    defer os.deinit();

    var buffer: [32]u8 = undefined;
    const original = try os.fs.readText(.{ .path = "log", .buffer = &buffer });
    const edit: sdk.Os.Files.Edit = .{
        .file = original.file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    };
    const first = try os.fs.edit(edit);

    var next = try sdk.Os.restore(init.gpa, init.io, .{ .store = &store });
    defer next.deinit();
    _ = try next.fs.appendFile(.{ .path = "log", .data = "C" });

    // The same stream and sequence return the original receipt without another write.
    const retry = try next.fs.edit(edit);
    const log = try next.fs.readText(.{ .path = "log", .buffer = &buffer });
    std.debug.print("edit: {s}, retry: {s}, log: {s}\n", .{
        @tagName(first), @tagName(retry), log.text,
    });
}
