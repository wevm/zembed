//! Drive Runtime.restore past authentication with a damaged head, catalog or leaf in SQLite.
//! Recompute the hashes up to the head. A refusal must not take ownership.
const std = @import("std");
const sdk = @import("sdk");
const sqlite = @import("sqlite_rows.zig");
const testing = std.testing;
const Sha = std.crypto.hash.sha2.Sha256;
const Mac = std.crypto.auth.hmac.sha2.HmacSha256;

fn damage(bytes: []u8, change: [2]u8) []u8 {
    const pos = change[0] % bytes.len;
    const mask = change[1];
    if (mask == 0) return bytes[0..pos];
    bytes[pos] ^= mask;
    return bytes;
}

fn exercise(_: void, smith: *testing.Smith) anyerror!void { // tidy: callback
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [128]u8 = undefined;
    const path = try std.mem.printSentinel(&name, ".zig-cache/tmp/{s}/files.db", .{tmp.sub_path}, 0);
    const key: [32]u8 = @splat(7);
    var store = try sdk.stores.sqlite(path, key);
    defer store.deinit();
    var box = try sdk.Runtime.create(gpa, testing.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .store = &store,
    });
    defer box.deinit();
    var buf: [8]u8 = undefined;
    const observed = try box.fs.readText(.{ .path = "log", .buffer = &buf });
    _ = try box.fs.edit(.{
        .file = observed.file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "a", .sequence = 1 },
    });

    // ZFS2 places the root at byte 64, after the tag, binding, machine, generation and revision.
    // DIR4 holds the tag, 44 bytes of root metadata, then /work/log's path, count and leaf.
    const rows = try sqlite.Rows.open(path);
    defer rows.close();
    const bytes = try rows.head(gpa);
    defer gpa.free(bytes);
    const dir = try rows.block(gpa, bytes[64..96]);
    defer gpa.free(dir);
    const leaf = try rows.block(gpa, dir[65..97]);
    defer gpa.free(leaf);
    var input: [3]u8 = undefined;
    smith.bytes(&input);
    const level = input[0] % 4;
    const change = input[1..3].*;
    const index = if (level == 2) damage(leaf, change) else leaf;
    Sha.hash(index, dir[65..97], .{});
    const index_key = dir[65..97].*;
    const catalog = if (level == 1) damage(dir, change) else dir;
    Sha.hash(catalog, bytes[64..96], .{});
    const body = bytes[0 .. bytes.len - 32];
    const data = if (level == 0) damage(body, change) else body;
    Mac.create(bytes[data.len..][0..32], data, &key);
    if (level == 3) bytes[data.len] ^= 1;
    const installed = bytes[0 .. data.len + 32];
    try rows.putBlock(&index_key, index);
    try rows.putBlock(bytes[64..96], catalog);
    try rows.putHead(installed);
    const token = try rows.token();

    var next = sdk.Runtime.restore(gpa, testing.io, .{ .store = &store }) catch |err| {
        if (err == error.OutOfMemory) return err;
        const after = try rows.head(gpa);
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, installed, after);
        try testing.expectEqual(token, try rows.token());
        if (level == 3) try testing.expectEqual(error.Corrupt, err);
        return;
    };
    defer next.deinit();
    try testing.expect(level != 3);
    try testing.expect(token < try rows.token());
    try testing.expectError(error.OwnershipLost, box.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "fuzz: claim only after verification of stored private files" {
    // Invalid tag, cut receipt, catalog count, cut leaf, piece size and newline count.
    try testing.fuzz({}, exercise, .{ .corpus = &.{
        "\x03", "\x00\x91\x00", "\x01\x3e\xff", "\x02\x10\x00", "\x02\x24\x01", "\x02\x28\x01",
    } });
}
