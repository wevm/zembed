//! Supply an Intl locale file to a sandbox, and refuse a snapshot in a sandbox without it.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    // A snapshot binds the tag and SHA-256 of each locale file its sandbox serves.
    const de = try std.Io.Dir.cwd().readFileAlloc(init.io, "src/intl/data/de.zint", init.gpa, .limited(1 << 20));
    defer init.gpa.free(de);
    var german = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .locales = &.{.{ .tag = "de", .bytes = de }} })},
    });
    defer german.deinit();
    var cell = try german.js.spawn("text(await tools.price())", .{});
    defer cell.deinit();
    var snapshot: std.Io.Writer.Allocating = .init(init.gpa);
    defer snapshot.deinit();
    try cell.snapshot(&snapshot.writer);

    var plain = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer plain.deinit();
    if (plain.js.restore(snapshot.written())) |restored| {
        var kept = restored;
        kept.deinit();
        return error.Unexpected;
    } else |err| if (err != error.StaleSnapshot) return err;

    const refusal = plain.localeRefusal();
    if (!std.mem.eql(u8, refusal, "locale de missing")) return error.Unexpected;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{refusal});

    // A native host names every embedded locale at once, which binds all 59 tags.
    var builtin = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .locales = sdk.locales.builtin })},
    });
    defer builtin.deinit();
    var waiting = try builtin.js.spawn("text(await tools.price())", .{});
    defer waiting.deinit();
    snapshot.clearRetainingCapacity();
    try waiting.snapshot(&snapshot.writer);
    if (plain.js.restore(snapshot.written())) |restored| {
        var kept = restored;
        kept.deinit();
        return error.Unexpected;
    } else |err| if (err != error.StaleSnapshot) return err;
    if (!std.mem.eql(u8, plain.localeRefusal(), "locale ar missing")) return error.Unexpected;
    try stdout.interface.print("{s}\n", .{plain.localeRefusal()});
    try stdout.interface.flush();
}
