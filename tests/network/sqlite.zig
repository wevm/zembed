//! Run with the SDK, libc, sqlite3 and a fresh database path. Keep the file for other hosts.
const std = @import("std");
const sdk = @import("sdk");
const Net = sdk.Net;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

fn fetch(ctx: ?*anyopaque, _: std.Io, _: std.mem.Allocator, hop: Net.Hop) Net.Outcome {
    const count: *u32 = @ptrCast(@alignCast(ctx.?));
    count.* += 1;
    if (std.mem.endsWith(u8, hop.request.url, "/timeout")) return error.Timeout;
    if (std.mem.endsWith(u8, hop.request.url, "/cut")) return error.Canceled;
    return .{
        .status = 200,
        .protocol = "HTTP/1.1",
        .reason = "OK",
        .headers = &.{.{ "x", "y" }},
        .body = "\x00\xff",
    };
}

fn request(id: []const u8, comptime path: []const u8) Net.Request {
    return .{ .id = id, .input = .{ .http = .{
        .url = "https://local.test/" ++ path,
        .method = "GET",
        .headers = &.{},
        .body = "",
        .follow = false,
    } } };
}

fn start(init: std.process.Init, journal: *Net.Sqlite) !sdk.Os {
    return sdk.Os.createLite(init.gpa, init.io, .{
        .net = journal.host(),
        .permissions = .{ .net = &.{"local.test"} },
        .limits = .{ .network_requests = 10 },
    });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedDatabasePath;
    var count: u32 = 0;
    var options: Net.Sqlite.Options = .{
        .path = args[1],
        .owner = "tenant",
        .binding = "local",
        .methods = &.{"GET"},
        .fetch = fetch,
        .context = &count,
    };
    const read = request("first", "");
    const timeout = request("second", "timeout");
    const cut = request("third", "cut");
    try expectError(error.Storage, Net.Sqlite.reopen(init.gpa, options));
    {
        var journal = try Net.Sqlite.create(init.gpa, options, 3);
        defer journal.close();
        var os = try start(init, &journal);
        defer os.deinit();
        _ = try os.net.request(arena, read);
        try expectError(error.Exists, Net.Sqlite.create(init.gpa, options, 100));
        try expect(count == 1);
    }
    {
        var journal = try Net.Sqlite.reopen(init.gpa, options);
        defer journal.close();
        var os = try start(init, &journal);
        defer os.deinit();
        const narrow = try os.scope(.{ .limits = .{ .network_requests = 1 } });
        try expectError(error.Limit, narrow.net.request(arena, timeout));
        const reply = (try narrow.net.request(arena, read)).reply;
        try expect(reply.status == 200 and reply.headers.len == 1);
        try equal("HTTP/1.1", reply.protocol);
        try equal("OK", reply.reason);
        try equal("x", reply.headers[0][0]);
        try equal("y", reply.headers[0][1]);
        try equal("\x00\xff", reply.body);
        try expect(count == 1);
        try expectError(error.Timeout, os.net.request(arena, timeout));
        try expectError(error.Canceled, os.net.request(arena, cut));
        try expect(count == 3);
    }
    {
        var journal = try Net.Sqlite.reopen(init.gpa, options);
        defer journal.close();
        var os = try start(init, &journal);
        defer os.deinit();
        try expectError(error.Uncertain, os.net.request(arena, cut));
        try expectError(error.Timeout, os.net.request(arena, timeout));
        try expectError(error.Conflict, os.net.request(arena, request("first", "other")));
        try expectError(error.Limit, os.net.request(arena, request("fourth", "")));
    }
    options.binding = "other";
    var changed = try Net.Sqlite.reopen(init.gpa, options);
    defer changed.close();
    var os = try start(init, &changed);
    defer os.deinit();
    try expectError(error.Conflict, os.net.request(arena, read));
    options.owner = "missing";
    try expectError(error.Missing, Net.Sqlite.reopen(init.gpa, options));
    try expect(count == 3);
    std.debug.print("{d} sends, saved response and timeout, pending cut, spent owner\n", .{count});
}
