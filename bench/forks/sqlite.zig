//! One in-memory database per session. A private row carries the base revision and new bytes.
//! SQLite 3.46.1, sqlite3.h: sqlite3_prepare_v2, sqlite3_bind_blob and sqlite3_step.
const std = @import("std");
const Store = @This();
const Db = opaque {};
const Stmt = opaque {};

extern fn sqlite3_open([*:0]const u8, *?*Db) c_int;
extern fn sqlite3_close(*Db) c_int;
extern fn sqlite3_prepare_v2(*Db, [*:0]const u8, c_int, *?*Stmt, ?*const anyopaque) c_int;
extern fn sqlite3_finalize(*Stmt) c_int;
extern fn sqlite3_bind_blob(*Stmt, c_int, [*]const u8, c_int, ?*const anyopaque) c_int;
extern fn sqlite3_step(*Stmt) c_int;
extern fn sqlite3_reset(*Stmt) c_int;
extern fn sqlite3_column_blob(*Stmt, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Stmt, c_int) c_int;
extern fn sqlite3_changes(*Db) c_int;

const sql = .{
    .begin = "BEGIN",
    .stage = "INSERT INTO branch SELECT revision, data, ? FROM parent",
    .parent = "SELECT data FROM parent",
    .review = "SELECT old, data FROM branch",
    .publish = "UPDATE parent SET data=(SELECT data FROM branch), revision=revision+1 " ++
        "WHERE revision=(SELECT base FROM branch)",
    .clear = "DELETE FROM branch",
    .commit = "COMMIT",
};
const Query = std.meta.FieldEnum(@TypeOf(sql));

db: *Db,
queries: [std.enums.values(Query).len]*Stmt = undefined,
live: u32 = 0,

pub fn init(_: std.process.Init, seed: []const u8) !Store {
    var db: ?*Db = null;
    const rc = sqlite3_open(":memory:", &db);
    var store = Store{ .db = db orelse return error.Open };
    errdefer store.deinit();
    if (rc != 0) return error.Open;
    for ([_][*:0]const u8{
        "CREATE TABLE parent(revision INTEGER, data BLOB)",
        "CREATE TEMP TABLE branch(base INTEGER, old BLOB, data BLOB)",
        "INSERT INTO parent VALUES(0, ?)",
    }, 0..) |text, i| {
        const stmt = try store.prepare(text);
        defer _ = sqlite3_finalize(stmt);
        if (i == 2) try bind(stmt, seed);
        try execute(stmt);
    }
    inline for (std.enums.values(Query)) |field| {
        store.queries[store.live] = try store.prepare(@field(sql, @tagName(field)));
        store.live += 1;
    }
    return store;
}

fn prepare(store: Store, text: [*:0]const u8) !*Stmt {
    var stmt: ?*Stmt = null;
    if (sqlite3_prepare_v2(store.db, text, -1, &stmt, null) != 0) return error.Prepare;
    return stmt orelse error.Empty;
}

pub fn deinit(store: *Store) void {
    for (store.queries[0..store.live]) |stmt| _ = sqlite3_finalize(stmt);
    _ = sqlite3_close(store.db);
}

fn query(store: *Store, id: Query) *Stmt {
    return store.queries[@backingInt(id)];
}

fn bind(stmt: *Stmt, data: []const u8) !void {
    // Both source buffers live until all statements close, as SQLITE_STATIC requires.
    if (sqlite3_bind_blob(stmt, 1, data.ptr, @intCast(data.len), null) != 0) return error.Bind;
}

fn execute(stmt: *Stmt) !void {
    if (sqlite3_step(stmt) != 101 or sqlite3_reset(stmt) != 0) return error.Execute;
}

fn check(stmt: *Stmt, expected: []const []const u8) !void {
    if (sqlite3_step(stmt) != 100) return error.Missing;
    for (expected, 0..) |bytes, i| {
        const ptr = sqlite3_column_blob(stmt, @intCast(i)) orelse return error.NoData;
        if (sqlite3_column_bytes(stmt, @intCast(i)) != bytes.len) return error.Length;
        if (!std.mem.eql(u8, ptr[0..bytes.len], bytes)) return error.Content;
    }
    try execute(stmt);
}

pub fn round(store: *Store, before: []const u8, after: []const u8) !void {
    try execute(store.query(.begin));
    try bind(store.query(.stage), after);
    try execute(store.query(.stage));
    try check(store.query(.parent), &.{before});
    try check(store.query(.review), &.{ before, after });
    try execute(store.query(.publish));
    if (sqlite3_changes(store.db) != 1) return error.Conflict;
    try execute(store.query(.clear));
    try execute(store.query(.commit));
    try check(store.query(.parent), &.{after});
}
