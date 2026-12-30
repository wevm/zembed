//! Drive the library's SQLite stores through the public `sdk` module against real SQLite files. The test
//! links sqlite3 and opens a second connection to damage rows behind the store.
const std = @import("std");
const sdk = @import("sdk");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

const Db = opaque {};
extern fn sqlite3_open(path: [*:0]const u8, db: *?*Db) c_int;
extern fn sqlite3_close(db: *Db) c_int;
extern fn sqlite3_exec(*Db, [*:0]const u8, ?*anyopaque, ?*anyopaque, ?*anyopaque) c_int;

/// A second connection that changes rows behind the store.
pub const Peer = struct {
    db: *Db,

    pub fn open(path: [:0]const u8) !Peer {
        var db: ?*Db = null;
        if (sqlite3_open(path.ptr, &db) != 0) return error.Storage;
        return .{ .db = db.? };
    }

    pub fn run(self: Peer, sql: [:0]const u8) !void {
        if (sqlite3_exec(self.db, sql.ptr, null, null, null) != 0) return error.Storage;
    }

    pub fn close(self: Peer) void {
        const status = sqlite3_close(self.db);
        std.debug.assert(status == 0);
    }
};

/// A fresh database's path in `tmp`.
pub fn database(tmp: *testing.TmpDir, buf: []u8) ![:0]const u8 {
    std.debug.assert(tmp.sub_path.len != 0);
    return std.mem.printSentinel(buf, ".zig-cache/tmp/{s}/files.db", .{tmp.sub_path}, 0);
}

test "sqlite: claims the file from a second connection and refuses a wrong key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [128]u8 = undefined;
    const path = try database(&tmp, &name);
    const key: [32]u8 = @splat(3);
    try expectError(error.Unsupported, sdk.stores.sqlite("", key));
    try expectError(error.Storage, sdk.stores.sqlite("/nonexistent/dir/files.db", key));
    var store = try sdk.stores.sqlite(path, key);
    defer store.deinit();
    var buf: [8]u8 = undefined;
    const log: Runtime.Files.Lines = .{ .path = "log", .buffer = &buf };
    var box = try Runtime.create(gpa, io, .{
        .files = &.{ .{ .path = "/work/a", .data = "A" }, .{ .path = "/work/b", .data = "B" } },
        .store = &store,
    });
    defer box.deinit();
    _ = try box.fs.writeText(.{ .target = .{ .path = "log" }, .text = "A" });
    const file = (try box.fs.readText(log)).file;
    const edit: Runtime.Files.Edit = .{
        .file = file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "s", .sequence = 1 },
    };
    const first = try box.fs.edit(edit);
    var peer = try sdk.stores.sqlite(path, key);
    defer peer.deinit();
    var next = try Runtime.restore(gpa, io, .{ .store = &peer });
    defer next.deinit();
    try expectError(error.OwnershipLost, box.fs.readText(log));
    try expectEqualStrings("B", (try next.fs.readText(log)).text);
    const replay = try next.fs.edit(edit);
    try expect(std.meta.eql(first.committed.version, replay.committed.version));
    var wrong = try sdk.stores.sqlite(path, @splat(4));
    defer wrong.deinit();
    try expectError(error.Corrupt, Runtime.restore(gpa, io, .{ .store = &wrong }));
}

test "sqlite: fences a failed publication and checks every block before claiming" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [128]u8 = undefined;
    const path = try database(&tmp, &name);
    const key: [32]u8 = @splat(5);
    var store = try sdk.stores.sqlite(path, key);
    defer store.deinit();
    var box = try Runtime.create(gpa, io, .{
        .files = &.{ .{ .path = "/work/a", .data = "A" }, .{ .path = "/work/b", .data = "B" } },
        .store = &store,
    });
    defer box.deinit();
    var buf: [8]u8 = undefined;
    try expectEqualStrings("A", try box.fs.readFile(.{ .path = "a", .buffer = &buf }));
    const peer = try Peer.open(path);
    defer peer.close();
    try peer.run(
        \\CREATE TRIGGER stop BEFORE UPDATE ON zembed_heads
        \\BEGIN SELECT RAISE(ABORT, 'refuse commit'); END
    );
    try expectError(error.Storage, box.fs.appendFile(.{ .path = "a", .data = "B" }));
    try expectError(error.OwnershipLost, box.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try peer.run("DROP TRIGGER stop");
    {
        var next = try Runtime.restore(gpa, io, .{ .store = &store });
        defer next.deinit();
        try expectEqualStrings("A", try next.fs.readFile(.{ .path = "a", .buffer = &buf }));
    }
    // A damaged or missing block of an unrelated file refuses the whole claim.
    try peer.run("UPDATE zembed_blocks SET data=x'43' WHERE data=x'42'");
    try expectError(error.Corrupt, Runtime.restore(gpa, io, .{ .store = &store }));
    try peer.run("DELETE FROM zembed_blocks WHERE data=x'43'");
    try expectError(error.Corrupt, Runtime.restore(gpa, io, .{ .store = &store }));
    try peer.run("UPDATE zembed_heads SET token=0");
    try expectError(error.Corrupt, Runtime.restore(gpa, io, .{ .store = &store }));
    try peer.run("UPDATE zembed_heads SET token=1, body=x''");
    try expectError(error.Corrupt, Runtime.restore(gpa, io, .{ .store = &store }));
}
