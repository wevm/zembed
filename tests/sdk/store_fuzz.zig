//! Drive Runtime.restore past authentication with a damaged head, catalog or leaf.
//! Recompute the hashes up to the head. A refusal must not take ownership.
const std = @import("std");
const sdk = @import("sdk");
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

fn exercise(_: void, smith: *testing.Smith) anyerror!void { // tidy: vtable
    const gpa = testing.allocator;
    var store = try sdk.stores.memory(gpa, testing.io);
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
    // The store transfers ownership of each allocation. ZFS2 places the root at byte 64,
    // after the tag, binding, machine, generation and revision.
    // DIR4 holds the tag, 44 bytes of root metadata, then /work/log's path, count and leaf.
    const v = store.vtable;
    const ctx = store.context;
    const head = (try v.load(ctx, gpa, "default")).?;
    defer gpa.free(head.bytes);
    const bytes = @constCast(head.bytes);
    const dir = try v.readBlock(ctx, gpa, "default", bytes[64..96].*);
    defer gpa.free(dir);
    const leaf = try v.readBlock(ctx, gpa, "default", dir[65..97].*);
    defer gpa.free(leaf);
    var input: [3]u8 = undefined;
    smith.bytes(&input);
    const level = input[0] % 4;
    const change = input[1..3].*;
    const index = if (level == 2) damage(@constCast(leaf), change) else leaf;
    Sha.hash(index, @constCast(dir[65..97]), .{});
    const index_key = dir[65..97].*;
    const catalog = if (level == 1) damage(@constCast(dir), change) else dir;
    Sha.hash(catalog, bytes[64..96], .{});
    const catalog_key = bytes[64..96].*;
    const body = bytes[0 .. bytes.len - 32];
    const data = if (level == 0) damage(body, change) else body;
    Mac.create(bytes[data.len..][0..32], data, &store.key);
    if (level == 3) bytes[data.len] ^= 1;
    const installed = try v.compareExchange(ctx, "default", head.token, bytes[0 .. data.len + 32], &.{
        .{ .data = index, .digest = index_key },
        .{ .data = catalog, .digest = catalog_key },
    });
    var next = sdk.Runtime.restore(gpa, testing.io, .{ .store = &store }) catch |err| {
        if (err == error.OutOfMemory) return err;
        const after = (try v.load(ctx, gpa, "default")).?;
        defer gpa.free(after.bytes);
        try testing.expectEqual(installed.stored, after.token);
        if (level == 3) try testing.expectEqual(error.Corrupt, err);
        return;
    };
    defer next.deinit();
    try testing.expect(level != 3);
    try testing.expectError(error.OwnershipLost, box.fs.readFile(.{
        .path = "log",
        .buffer = &buf,
    }));
}

test "fuzz: claim only after verification of stored private files" {
    // Invalid tag, cut receipt, catalog count, cut leaf, piece size and newline count.
    try testing.fuzz({}, exercise, .{ .corpus = &.{
        "\x03", "\x00\x91\x00", "\x01\x3e\xff", "\x02\x10\x00", "\x02\x24\x01", "\x02\x28\x01",
    } });
}
