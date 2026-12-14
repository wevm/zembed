//! Run one network command through the native SDK and its SQLite journal.
const std = @import("std");
const sdk = @import("sdk");
const Net = sdk.Net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.mem.eql;
const origin = "https://local.test";

fn fetch(ctx: ?*anyopaque, io: Io, arena: Allocator, hop: Net.Hop) Net.Outcome {
    const port: *const u16 = @ptrCast(@alignCast(ctx.?));
    return exchange(port.*, io, arena, hop) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        else => error.Transport,
    };
}

// Only the host translates the approved origin to the fixture's plain HTTP socket.
fn exchange(port: u16, io: Io, arena: Allocator, hop: Net.Hop) !Net.Reply {
    const r = hop.request;
    if (!std.mem.startsWith(u8, r.url, origin ++ "/")) return error.BadOrigin;
    const url = try arena.print("http://127.0.0.1:{d}{s}", .{ port, r.url[origin.len..] });
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const extra = try arena.alloc(std.http.Header, r.headers.len);
    for (extra, r.headers) |*dest, pair| dest.* = .{ .name = pair[0], .value = pair[1] };
    const method = std.meta.stringToEnum(std.http.Method, r.method) orelse return error.BadMethod;
    var req = try client.request(method, try std.Uri.parse(url), .{
        .headers = .{ .host = .{ .override = "local.test" } },
        .extra_headers = extra,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    defer req.deinit();
    if (r.body.len == 0) {
        try req.sendBodiless();
    } else {
        try req.sendBodyComplete(try arena.dupe(u8, r.body));
    }
    var res = try req.receiveHead(&.{});
    if (res.head.status != .ok or res.head.version != .@"HTTP/1.1") return error.BadReply;
    const length = res.head.content_length orelse return error.MissingLength;
    if (length > hop.max_response_bytes) return error.Limit;
    // The body reader invalidates all borrowed slices in the head.
    const status = @backingInt(res.head.status);
    const reason = try arena.dupe(u8, res.head.reason);
    var headers: std.ArrayList([2]Bytes) = .empty;
    var it = res.head.iterateHeaders();
    while (it.next()) |h| {
        if (headers.items.len == 64) return error.Limit;
        try headers.append(arena, .{ try arena.dupe(u8, h.name), try arena.dupe(u8, h.value) });
    }
    var buf: [4096]u8 = undefined;
    const body = try res.reader(&buf).allocRemaining(arena, .limited(hop.max_response_bytes));
    if (body.len != length) return error.BadLength;
    return .{
        .protocol = "HTTP/1.1",
        .reason = reason,
        .status = status,
        .headers = headers.items,
        .body = body,
    };
}

// The SDK returns raw packets. Only the heads workload pays for v0 ref selection.
fn heads(io: Io, bytes: Bytes) !void {
    const prefix = "001e# service=git-upload-pack\n0000";
    if (!std.mem.startsWith(u8, bytes, prefix)) return error.BadService;
    var rest = bytes[prefix.len..];
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    while (rest.len > 4) {
        const n = try std.fmt.parseInt(u16, rest[0..4], 16);
        if (n <= 45 or n > rest.len) return error.BadPacket;
        const line = std.mem.sliceTo(rest[4..n], 0);
        if (line.len < 42 or line[40] != ' ') return error.BadRef;
        const ref = std.mem.trimEnd(u8, line[41..], "\n");
        if (std.mem.startsWith(u8, ref, "refs/heads/")) {
            try out.interface.print("{s}\t{s}\n", .{ line[0..40], ref });
        }
        rest = rest[n..];
    }
    if (!eql(u8, rest, "0000")) return error.MissingFlush;
    try out.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 6) return error.ExpectedPortDatabaseCaseProgramInput;
    var port = try std.fmt.parseInt(u16, args[1], 10);
    const name = args[3];
    const program = args[4];
    var journal = try Net.Sqlite.create(init.gpa, .{
        .path = args[2],
        .owner = "bench",
        .binding = args[1],
        .methods = &.{ "GET", "POST" },
        .context = &port,
        .fetch = fetch,
    }, 1);
    defer journal.close();
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .net = journal.host(),
        .programs = &.{sdk.network(program)},
        .permissions = .{ .net = &.{"local.test"} },
        .limits = .{ .network_requests = 1 },
    });
    defer os.deinit();
    const post = eql(u8, name, "post");
    const select = eql(u8, name, "git");
    const argv: []const Bytes = if (post)
        &.{ "-s", "--data-binary", "@-", origin ++ "/echo" }
    else if (select)
        &.{ "ls-remote", "--heads", origin ++ "/repo.git" }
    else if (eql(u8, name, "raw"))
        &.{ "ls-remote", origin ++ "/repo.git" }
    else if (eql(u8, program, "wget"))
        &.{ "-q", "-O", "-", origin ++ "/data" }
    else
        &.{ "-s", origin ++ "/data" };
    var job = try os.command.exec(.{
        .name = program,
        .network_id = "0",
        .args = argv,
        .stdin = if (post)
            try Io.Dir.cwd().readFileAlloc(init.io, args[5], arena, .limited(65536))
        else
            "",
    });
    defer job.deinit();
    if (job.status != .exited or job.code != 0 or job.truncated or job.stderr.len != 0)
        return error.CommandFailed;
    if (select) return heads(init.io, job.stdout);
    try Io.File.stdout().writeStreamingAll(init.io, job.stdout);
}
