//! SQLite host for specs/core/010-network N1 through N5. A committed pending hop
//! spends one owner slot even if the caller dies before the transport starts.
const std = @import("std");
const Net = @import("net.zig");
const Self = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;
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
extern fn sqlite3_changes(*Db) c_int;
extern fn sqlite3_get_autocommit(*Db) c_int;
extern fn sqlite3_bind_blob(*Stmt, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern fn sqlite3_bind_int64(*Stmt, c_int, i64) c_int;
extern fn sqlite3_column_int64(*Stmt, c_int) i64;
extern fn sqlite3_column_blob(*Stmt, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Stmt, c_int) c_int;
extern fn sqlite3_column_type(*Stmt, c_int) c_int;

const schema =
    \\CREATE TABLE IF NOT EXISTS zembed_net_owners(
    \\ owner BLOB PRIMARY KEY, ceiling INTEGER NOT NULL, used INTEGER NOT NULL) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS zembed_net_hops(
    \\ owner BLOB, id BLOB, hop INTEGER, binding BLOB NOT NULL, plan BLOB NOT NULL,
    \\ outcome BLOB, PRIMARY KEY(owner,id,hop)) WITHOUT ROWID;
;

pub const Error = error{ Invalid, Storage, Exists, Missing };
pub const Options = struct {
    path: [:0]const u8,
    owner: Bytes,
    binding: Bytes,
    methods: []const Bytes,
    context: ?*anyopaque = null,
    fetch: *const fn (?*anyopaque, Io, Allocator, Net.Hop) Net.Outcome,
};

db: *Db,
mutex: Io.Mutex = .init,
gpa: Allocator,
options: Options,

/// Link sqlite3. Keep the options' slices and transport alive and immutable until close.
/// Only a new owner can set a ceiling, including in a shared database.
pub fn create(gpa: Allocator, options: Options, ceiling: u32) Error!Self {
    return open(gpa, options, ceiling);
}

/// Attach to an existing owner without creating a file, schema or budget.
pub fn reopen(gpa: Allocator, options: Options) Error!Self {
    return open(gpa, options, null);
}

fn open(gpa: Allocator, options: Options, ceiling: ?u32) Error!Self {
    const path = options.path;
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null or
        std.mem.startsWith(u8, path, "file:") or std.mem.eql(u8, path, ":memory:"))
        return error.Invalid;
    if (options.owner.len == 0 or options.owner.len > 256 or
        !std.unicode.utf8ValidateSlice(options.owner) or options.binding.len == 0 or
        !std.unicode.utf8ValidateSlice(options.binding)) return error.Invalid;
    var handle: ?*Db = null;
    errdefer if (handle) |db| {
        _ = sqlite3_close(db);
    };
    if (sqlite3_open_v2(path.ptr, &handle, if (ceiling != null) 6 else 2, null) != 0)
        return error.Storage;
    const db = handle.?;
    try exec(db, "PRAGMA busy_timeout=5000");
    const mode = try prepare(db, "PRAGMA journal_mode=WAL");
    defer _ = sqlite3_finalize(mode);
    if (sqlite3_step(mode) != row or sqlite3_column_bytes(mode, 0) != 3) return error.Storage;
    const name = sqlite3_column_blob(mode, 0) orelse return error.Storage;
    if (!std.mem.eql(u8, name[0..3], "wal") or sqlite3_step(mode) != done) return error.Storage;
    try exec(db, "PRAGMA synchronous=FULL");
    try exec(db, if (ceiling != null) "BEGIN IMMEDIATE" else "BEGIN");
    errdefer exec(db, "ROLLBACK") catch {};
    if (ceiling != null) try exec(db, schema);
    const stmt = try prepare(db, if (ceiling != null)
        "INSERT INTO zembed_net_owners VALUES(?,?,0) ON CONFLICT(owner) DO NOTHING"
    else
        "SELECT 1 FROM zembed_net_owners WHERE owner=? AND used BETWEEN 0 AND ceiling " ++
            "AND ceiling BETWEEN 0 AND 4294967295");
    defer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, options.owner);
    if (ceiling) |limit| {
        if (sqlite3_bind_int64(stmt, 2, limit) != 0 or sqlite3_step(stmt) != done)
            return error.Storage;
        if (sqlite3_changes(db) != 1) return error.Exists;
    } else switch (sqlite3_step(stmt)) {
        row => {},
        done => return error.Missing,
        else => return error.Storage,
    }
    try exec(db, "COMMIT");
    return .{ .db = db, .options = options, .gpa = gpa };
}

/// Close after all hosts and requests release this connection.
pub fn close(self: *Self) void {
    const status = sqlite3_close(self.db);
    std.debug.assert(status == 0);
}

/// Keep this journal at a stable address while the SDK borrows its host.
pub fn host(self: *Self) Net.Host {
    return .{
        .binding = self.options.binding,
        .methods = self.options.methods,
        .context = self,
        .claim = claim,
        .fetch = fetch,
        .finish = finish,
    };
}

fn fetch(ctx: ?*anyopaque, io: Io, arena: Allocator, hop: Net.Hop) Net.Outcome {
    const self: *Self = @ptrCast(@alignCast(ctx.?));
    return self.options.fetch(self.options.context, io, arena, hop);
}

fn exec(db: *Db, sql: [:0]const u8) Error!void {
    if (sqlite3_exec(db, sql, null, null, null) != 0) return error.Storage;
}

fn prepare(db: *Db, sql: [:0]const u8) Error!*Stmt {
    var stmt: ?*Stmt = null;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, null) != 0) return error.Storage;
    return stmt orelse error.Storage;
}

// SQLITE_STATIC borrows each slice through finalize.
fn bind(stmt: *Stmt, column: c_int, bytes: Bytes) Error!void {
    const len = std.math.cast(c_int, bytes.len) orelse return error.Invalid;
    if (sqlite3_bind_blob(stmt, column, bytes.ptr, len, null) != 0) return error.Storage;
}

fn hopStatement(self: *Self, effect: Net.Effect, sql: [:0]const u8) Error!*Stmt {
    const stmt = try prepare(self.db, sql);
    errdefer _ = sqlite3_finalize(stmt);
    try bind(stmt, 1, self.options.owner);
    try bind(stmt, 2, effect.id);
    if (sqlite3_bind_int64(stmt, 3, effect.hop) != 0) return error.Storage;
    try bind(stmt, 4, effect.binding);
    try bind(stmt, 5, effect.plan);
    return stmt;
}

fn claim(ctx: ?*anyopaque, io: Io, arena: Allocator, effect: Net.Effect) Io.Cancelable!Net.Claim {
    const self: *Self = @ptrCast(@alignCast(ctx.?));
    if (!std.unicode.utf8ValidateSlice(effect.id)) return .conflict;
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return self.reserve(arena, effect) catch .uncertain;
}

fn prior(self: *Self, arena: Allocator, effect: Net.Effect) Error!?Net.Claim {
    const read = try self.hopStatement(effect,
        \\SELECT binding=?4 AND plan=?5,outcome FROM zembed_net_hops
        \\WHERE owner=?1 AND id=?2 AND hop=?3
    );
    defer _ = sqlite3_finalize(read);
    switch (sqlite3_step(read)) {
        row => {
            if (sqlite3_column_int64(read, 0) != 1) return .conflict;
            if (sqlite3_column_type(read, 1) != 4) return .uncertain;
            const len = sqlite3_column_bytes(read, 1);
            // One MiB of body as hex plus 16 KiB of metadata escaped as JSON.
            if (len <= 0 or len > (2 << 20) + (128 << 10)) return .uncertain;
            const ptr = sqlite3_column_blob(read, 1) orelse return .uncertain;
            return decode(arena, ptr[0..@intCast(len)]) catch .uncertain;
        },
        done => return null,
        else => return error.Storage,
    }
}

fn reserve(self: *Self, arena: Allocator, effect: Net.Effect) Error!Net.Claim {
    const db = self.db;
    if (sqlite3_get_autocommit(db) == 0) return error.Storage;
    // The first snapshot can replay but cannot grant a send. Recheck misses under the lock.
    if (try self.prior(arena, effect)) |result| return result;
    try exec(db, "BEGIN IMMEDIATE");
    var committed = false;
    defer if (!committed) exec(db, "ROLLBACK") catch {};
    if (try self.prior(arena, effect)) |result| return result;
    const charge = try prepare(db,
        \\UPDATE zembed_net_owners SET used=used+1 WHERE owner=? AND used<ceiling AND used<?
    );
    defer _ = sqlite3_finalize(charge);
    try bind(charge, 1, self.options.owner);
    if (sqlite3_bind_int64(charge, 2, effect.ceiling) != 0 or sqlite3_step(charge) != done)
        return error.Storage;
    if (sqlite3_changes(db) != 1) return .{ .saved = error.Limit };
    const insert = try self.hopStatement(effect,
        \\INSERT INTO zembed_net_hops VALUES(?,?,?,?,?,NULL)
    );
    defer _ = sqlite3_finalize(insert);
    if (sqlite3_step(insert) != done or sqlite3_changes(db) != 1) return error.Storage;
    try exec(db, "COMMIT");
    committed = true;
    return .fresh;
}

fn finish(ctx: ?*anyopaque, io: Io, effect: Net.Effect, outcome: Net.Outcome) Io.Cancelable!bool {
    const self: *Self = @ptrCast(@alignCast(ctx.?));
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    if (sqlite3_get_autocommit(self.db) == 0) return false;
    var out = Io.Writer.Allocating.init(self.gpa);
    defer out.deinit();
    encode(&out.writer, outcome) catch return false;
    const stmt = self.hopStatement(effect,
        \\UPDATE zembed_net_hops SET outcome=?6 WHERE owner=?1 AND id=?2 AND hop=?3
        \\AND binding=?4 AND plan=?5 AND outcome IS NULL
    ) catch return false;
    defer _ = sqlite3_finalize(stmt);
    bind(stmt, 6, out.written()) catch return false;
    return sqlite3_step(stmt) == done and sqlite3_changes(self.db) == 1;
}

const Wire = union(enum) {
    @"error": enum { limit, timeout, transport, cancelled },
    response: Net.Reply,
};

fn encode(out: *Io.Writer, outcome: Net.Outcome) Io.Writer.Error!void {
    const r = outcome catch |err| {
        const wire: Wire = .{ .@"error" = switch (err) {
            error.Limit => .limit,
            error.Timeout => .timeout,
            error.Transport => .transport,
            error.Canceled => .cancelled,
        } };
        return std.json.Stringify.value(wire, .{}, out);
    };
    try out.print("{{\"response\":{{\"status\":{d},\"protocol\":{f},\"reason\":{f}," ++
        "\"headers\":{f},\"body\":\"{x}\"}}}}", .{
        r.status,                     std.json.fmt(r.protocol, .{}), std.json.fmt(r.reason, .{}),
        std.json.fmt(r.headers, .{}), r.body,
    });
}

fn decode(arena: Allocator, bytes: Bytes) !Net.Claim {
    // The statement releases its bytes before the caller reads the reply.
    const wire = try std.json.parseFromSliceLeaky(Wire, arena, bytes, .{
        .allocate = .alloc_always,
    });
    switch (wire) {
        .@"error" => |err| return .{ .saved = switch (err) {
            .limit => error.Limit,
            .timeout => error.Timeout,
            .transport => error.Transport,
            .cancelled => error.Canceled,
        } },
        .response => |r| {
            var reply = r;
            const body = try arena.alloc(u8, r.body.len / 2);
            reply.body = try std.fmt.hexToBytes(body, r.body);
            return .{ .saved = reply };
        },
    }
}
