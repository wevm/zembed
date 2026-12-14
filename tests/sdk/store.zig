//! Claim the SQLite file after a cut in the Wasm driver. The first observation
//! covers one byte at revision two, after the seed. The first edit publishes three.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var input = std.Io.File.stdin().readerStreaming(init.io, &.{});
    var key: [32]u8 = undefined;
    try input.interface.readSliceAll(&key);
    var store = try sdk.stores.sqlite(args[1], key);
    defer store.deinit();
    var os = try sdk.Os.restore(init.gpa, init.io, .{ .store = &store });
    defer os.deinit();
    // A recreated machine can reuse a token. The adapter must compare the bytes too.
    const head = (try store.vtable.load(store.context, init.gpa, "default")).?;
    defer init.gpa.free(head.bytes);
    const wrong = try store.vtable.compareExchange(store.context, "default", .{
        .token = head.token,
        .bytes = "other incarnation",
    }, head.bytes, &.{});
    try std.testing.expect(wrong == .conflict);
    var buf: [4]u8 = undefined;
    const log: sdk.Os.Files.Lines = .{ .path = "log", .buffer = &buf };
    const current = try os.fs.readText(log);
    if (std.mem.eql(u8, args[3], "patch")) {
        const published = args[2][0] == 'B';
        try std.testing.expectEqualStrings(if (published) "B\n" else "A\n", current.text);
        const second: sdk.Os.Files.Lines = .{ .path = "second", .buffer = &buf };
        try std.testing.expectEqualStrings(if (published) "X\n" else "D\n", (try os.fs.readText(second)).text);
        if (!published) {
            const patch = try os.fs.applyPatch(.{
                .arena = init.arena.allocator(),
                .path = "/work",
                .if_version = current.file.version,
                .patch = "--- a/log\n+++ b/log\n@@ -1,1 +1,1 @@\n-A\n+B\n" ++
                    "--- a/second\n+++ b/second\n@@ -1,1 +1,1 @@\n-D\n+X\n",
            });
            try std.testing.expectEqual(2, patch.committed.paths.len);
        }
        return;
    }
    try std.testing.expectEqualStrings(args[2], current.text);
    if (std.mem.eql(u8, args[3], "apply")) {
        const second: sdk.Os.Files.Lines = .{ .path = "second", .buffer = &buf };
        const published = args[2][0] == 'B';
        if (published) {
            try std.testing.expectEqualStrings("X", (try os.fs.readText(second)).text);
        } else try std.testing.expectError(error.NotFound, os.fs.readText(second));
        var branch = try os.fork();
        defer branch.deinit();
        _ = try branch.fs.writeFile(.{ .path = "log", .data = "B", .mode = .replace });
        _ = try branch.fs.appendFile(.{ .path = "second", .data = "X" });
        var changes = try branch.diff();
        defer changes.deinit();
        const result = os.apply(.{
            .changes = changes,
            .request = .{ .stream = "review", .sequence = 1 },
        });
        if (published) {
            try std.testing.expectError(error.Mismatch, result);
        } else try std.testing.expect(try result == .committed);
        try std.testing.expectEqualStrings("X", (try os.fs.readText(second)).text);
        return;
    }
    var original = current.file;
    original.version.revision = 2;
    const result = try os.fs.edit(.{
        .file = original,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "review", .sequence = 1 },
    });
    try std.testing.expect(result == .committed);
    try std.testing.expectEqual(3, result.committed.version.revision);
    try std.testing.expectEqualStrings("B", (try os.fs.readText(log)).text);
}
