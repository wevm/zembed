//! A dedicated SQLite connection per store. The final blocks and both witnesses
//! commit with the head. The TypeScript adapter uses this schema and token range too.
const std = @import("std");
const storage = @import("files").storage;
const Store = @import("stores.zig").Store;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Digest = storage.Digest;
const Error = storage.Error;
const Block = storage.Block;
const Db = opaque {};
const Stmt = opaque {};
const row = 100;
const done = 101;
extern fn sqlite3_open_v2([*:0]const u8, *?*Db, c_int, ?[*:0]const u8) c_int;
extern fn sqlite3_close(*Db) c_int;
extern fn sqlite3_exec(*Db, [*:0]const u8, ?*anyopaque, ?*anyopaque, ?*anyopaque) c_int;
extern fn sqlite3_prepare_v2(*Db, [*:0]const u8, c_int, *?*Stmt, ?*anyopaque) c_int;
extern fn sqlite3_finalize(*Stmt) c_int;
extern fn sqlite3_step(*Stmt) c_int;
extern fn sqlite3_reset(*Stmt) c_int;
extern fn sqlite3_changes(*Db) c_int;
extern fn sqlite3_bind_blob(*Stmt, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern fn sqlite3_bind_int64(*Stmt, c_int, i64) c_int;
extern fn sqlite3_column_int64(*Stmt, c_int) i64;
extern fn sqlite3_column_blob(*Stmt, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Stmt, c_int) c_int;
extern fn sqlite3_column_type(*Stmt, c_int) c_int;

const schema =
    \\PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL;
    \\CREATE TABLE IF NOT EXISTS zembed_heads(
    \\ id BLOB PRIMARY KEY, token INTEGER NOT NULL, body BLOB NOT NULL, previous BLOB);
    \\CREATE TABLE IF NOT EXISTS zembed_blocks(
    \\ id BLOB, digest BLOB, data BLOB NOT NULL, PRIMARY KEY(id,digest)) WITHOUT ROWID;
;

/// Open a dedicated local database for one tenant. Link sqlite3 and keep the
/// 32-byte authentication key outside the file. Close the store after all owners.
pub fn open(path: [:0]const u8, key: Digest) Error!Store {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.Unsupported;
    var handle: ?*Db = null;
    errdefer if (handle) |db| close(db);
    if (sqlite3_open_v2(path.ptr, &handle, 6, null) != 0) return error.Storage;
    const db = handle.?;
    try exec(db, "PRAGMA busy_timeout=5000");
    const mode = try prepare(db, "PRAGMA journal_mode=WAL");
    defer _ = sqlite3_finalize(mode);
    if (sqlite3_step(mode) != row or sqlite3_column_bytes(mode, 0) != 3) return error.Storage;
    const name = sqlite3_column_blob(mode, 0) orelse return error.Storage;
    if (!std.mem.eql(u8, name[0..3], "wal") or sqlite3_step(mode) != done) return error.Storage;
    try exec(db, schema);
    return .{ .context = db, .key = key, .vtable = &.{
        .load = load,
        .readBlock = read,
        .writeBlocks = write,
        .compareExchange = swap,
        .close = close,
    } };
}

fn close(ctx: *anyopaque) void {
    const status = sqlite3_close(@ptrCast(ctx));
    std.debug.assert(status == 0);
}

fn exec(db: *Db, sql: [:0]const u8) Error!void {
    if (sqlite3_exec(db, sql, null, null, null) != 0) return error.Storage;
}

fn prepare(db: *Db, sql: [:0]const u8) Error!*Stmt {
    var stmt: ?*Stmt = null;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, null) != 0) return error.Storage;
    return stmt orelse error.Storage;
}

// SQLITE_STATIC borrows through reset. The caller retains every binding until finalize.
fn bind(stmt: *Stmt, column: c_int, bytes: Bytes) Error!void {
    if (sqlite3_bind_blob(stmt, column, bytes.ptr, @intCast(bytes.len), null) != 0)
        return error.Storage;
}

fn blob(stmt: *Stmt, column: c_int, limit: u32) Error!Bytes {
    if (sqlite3_column_type(stmt, column) != 4) return error.Corrupt;
    const n = sqlite3_column_bytes(stmt, column);
    if (n <= 0 or n > limit) return error.Corrupt;
    const ptr = sqlite3_column_blob(stmt, column) orelse return error.Storage;
    return ptr[0..@intCast(n)];
}

fn select(db: *Db, id: Bytes) Error!?*Stmt {
    const stmt = try prepare(db, "SELECT token,body,previous FROM zembed_heads WHERE id=?");
    errdefer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, id);
    switch (sqlite3_step(stmt)) {
        row => return stmt,
        done => {
            _ = sqlite3_finalize(stmt);
            return null;
        },
        else => return error.Storage,
    }
}

fn token(stmt: *Stmt) Error!u64 {
    const n = sqlite3_column_int64(stmt, 0);
    if (sqlite3_column_type(stmt, 0) != 1 or n < 1 or n > std.math.maxInt(u53)) return error.Corrupt;
    return @intCast(n);
}

fn load(ctx: *anyopaque, gpa: Allocator, id: Bytes) Error!?Store.Head {
    const stmt = try select(@ptrCast(ctx), id) orelse return null;
    defer _ = sqlite3_finalize(stmt);
    return .{ .token = try token(stmt), .bytes = try gpa.dupe(u8, try blob(stmt, 1, storage.max_head)) };
}

fn read(ctx: *anyopaque, gpa: Allocator, id: Bytes, key: Digest) Error!Bytes {
    const stmt = try prepare(@ptrCast(ctx), "SELECT data FROM zembed_blocks WHERE id=? AND digest=?");
    defer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, id);
    try bind(stmt, 2, &key);
    return switch (sqlite3_step(stmt)) {
        row => gpa.dupe(u8, try blob(stmt, 0, storage.max_block)),
        done => error.Corrupt,
        else => error.Storage,
    };
}

fn insert(db: *Db, id: Bytes, blocks: []const Block) Error!void {
    if (blocks.len == 0) return;
    const stmt = try prepare(db,
        \\INSERT INTO zembed_blocks VALUES(?,?,?) ON CONFLICT(id,digest)
        \\DO UPDATE SET data=excluded.data WHERE data=excluded.data
    );
    defer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, id);
    for (blocks) |*b| {
        try bind(stmt, 2, &b.digest);
        try bind(stmt, 3, b.data);
        if (sqlite3_step(stmt) != done or sqlite3_reset(stmt) != 0) return error.Storage;
        if (sqlite3_changes(db) != 1) return error.Corrupt;
    }
}

fn write(ctx: *anyopaque, id: Bytes, blocks: []const Block) Error!void {
    const db: *Db = @ptrCast(ctx);
    try exec(db, "BEGIN IMMEDIATE");
    errdefer exec(db, "ROLLBACK") catch {};
    try insert(db, id, blocks);
    try exec(db, "COMMIT");
}

fn swap(ctx: *anyopaque, id: Bytes, prior: Store.Head, head: Bytes, blocks: []const Block) Error!Store.Exchange {
    const expected = prior.token;
    const db: *Db = @ptrCast(ctx);
    try exec(db, "BEGIN IMMEDIATE");
    var committed = false;
    defer if (!committed) exec(db, "ROLLBACK") catch {};
    if (try select(db, id)) |current| {
        defer _ = sqlite3_finalize(current);
        const n = try token(current);
        if (expected != n) {
            if (expected > n or n - expected > 2) return .uncertain;
            const old = try blob(current, @intCast(n - expected), storage.max_head);
            return if (std.mem.eql(u8, head, old)) .replayed else .conflict;
        }
        if (!std.mem.eql(u8, prior.bytes, try blob(current, 1, storage.max_head))) return .conflict;
    } else {
        if (expected != 0) return .uncertain;
        if (prior.bytes.len != 0) return .conflict;
    }
    if (expected == std.math.maxInt(u53)) return error.Limit;
    try insert(db, id, blocks);
    const stmt = try prepare(db,
        \\INSERT INTO zembed_heads VALUES(?,?,?,NULL) ON CONFLICT(id) DO UPDATE
        \\SET token=excluded.token,previous=body,body=excluded.body
    );
    defer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, id);
    if (sqlite3_bind_int64(stmt, 2, @intCast(expected + 1)) != 0) return error.Storage;
    try bind(stmt, 3, head);
    if (sqlite3_step(stmt) != done) return error.Storage;
    exec(db, "COMMIT") catch return error.Uncertain;
    committed = true;
    return .{ .stored = expected + 1 };
}
