//! Reads and replaces the rows of a stored machine through a second SQLite connection.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Db = opaque {};
const Statement = opaque {};
extern fn sqlite3_open(path: [*:0]const u8, db: *?*Db) c_int;
extern fn sqlite3_close(db: *Db) c_int;
extern fn sqlite3_prepare_v2(*Db, [*:0]const u8, c_int, *?*Statement, ?*anyopaque) c_int;
extern fn sqlite3_bind_blob(*Statement, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern fn sqlite3_step(*Statement) c_int;
extern fn sqlite3_column_blob(*Statement, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Statement, c_int) c_int;
extern fn sqlite3_column_int64(*Statement, c_int) i64;
extern fn sqlite3_finalize(*Statement) c_int;
const row = 100;
const done = 101;

/// The database of one machine.
pub const Rows = struct {
    db: *Db,

    pub fn open(path: [:0]const u8) !Rows {
        var db: ?*Db = null;
        if (sqlite3_open(path.ptr, &db) != 0) return error.Storage;
        return .{ .db = db.? };
    }

    pub fn close(self: Rows) void {
        const status = sqlite3_close(self.db);
        std.debug.assert(status == 0);
    }

    /// The caller frees the bytes.
    pub fn head(self: Rows, gpa: Allocator) ![]u8 {
        return self.read(gpa, "SELECT body FROM zembed_heads", null);
    }

    /// The caller frees the bytes.
    pub fn block(self: Rows, gpa: Allocator, digest: []const u8) ![]u8 {
        return self.read(gpa, "SELECT data FROM zembed_blocks WHERE digest=?1", digest);
    }

    pub fn token(self: Rows) !i64 {
        const statement = try self.prepare("SELECT token FROM zembed_heads", &.{});
        defer _ = sqlite3_finalize(statement);
        if (sqlite3_step(statement) != row) return error.Storage;
        return sqlite3_column_int64(statement, 0);
    }

    /// Stores a head as a publication does.
    pub fn putHead(self: Rows, body: []const u8) !void {
        try self.write("UPDATE zembed_heads SET token=token+1,previous=body,body=?1", &.{body});
    }

    pub fn putBlock(self: Rows, digest: []const u8, data: []const u8) !void {
        try self.write("INSERT OR IGNORE INTO zembed_blocks SELECT id,?1,?2 FROM zembed_heads", &.{ digest, data });
    }

    fn read(self: Rows, gpa: Allocator, sql: [:0]const u8, key: ?[]const u8) ![]u8 {
        const statement = try self.prepare(sql, if (key) |bytes| &.{bytes} else &.{});
        defer _ = sqlite3_finalize(statement);
        if (sqlite3_step(statement) != row) return error.Storage;
        const bytes = sqlite3_column_blob(statement, 0) orelse return error.Storage;
        return gpa.dupe(u8, bytes[0..@intCast(sqlite3_column_bytes(statement, 0))]);
    }

    fn write(self: Rows, sql: [:0]const u8, values: []const []const u8) !void {
        const statement = try self.prepare(sql, values);
        defer _ = sqlite3_finalize(statement);
        if (sqlite3_step(statement) != done) return error.Storage;
    }

    // Each value outlives the statement, so SQLite borrows it.
    fn prepare(self: Rows, sql: [:0]const u8, values: []const []const u8) !*Statement {
        var statement: ?*Statement = null;
        if (sqlite3_prepare_v2(self.db, sql.ptr, -1, &statement, null) != 0) return error.Storage;
        errdefer _ = sqlite3_finalize(statement.?);
        for (values, 1..) |value, at|
            if (sqlite3_bind_blob(statement.?, @intCast(at), value.ptr, @intCast(value.len), null) != 0) return error.Storage;
        return statement.?;
    }
};
