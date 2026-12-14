//! Send one command through the public SDK or reopen its reply for native.mjs.
const std = @import("std");
const sdk = @import("sdk");
const Net = sdk.Net;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Local = struct {
    port: u16,
    sends: u32 = 0,

    fn fetch(ctx: ?*anyopaque, io: Io, arena: Allocator, hop: Net.Hop) Net.Outcome {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        self.sends += 1;
        return self.exchange(io, arena, hop) catch return error.Transport;
    }

    // Only the fixture's fixed-length, connection-close responses enter this adapter.
    fn exchange(self: Local, io: Io, arena: Allocator, hop: Net.Hop) !Net.Reply {
        const origin = "https://local.test";
        const r = hop.request;
        if (!std.mem.startsWith(u8, r.url, origin ++ "/")) return error.BadOrigin;
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var buf: [4096]u8 = undefined;
        var writer = stream.writer(io, &buf);
        const out = &writer.interface;
        const path = r.url[origin.len..];
        try out.print("{s} {s} HTTP/1.1\r\nHost: local.test\r\n", .{ r.method, path });
        for (r.headers) |h| try out.print("{s}: {s}\r\n", .{ h[0], h[1] });
        try out.print("Connection: close\r\nContent-Length: {d}\r\n\r\n", .{r.body.len});
        try out.writeAll(r.body);
        try out.flush();

        var reader = stream.reader(io, &buf);
        const limit: Io.Limit = .limited(hop.max_response_bytes + 4096);
        const bytes = try reader.interface.allocRemaining(arena, limit);
        const end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return error.BadReply;
        const body = bytes[end + 4 ..];
        var lines = std.mem.splitSequence(u8, bytes[0..end], "\r\n");
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK", lines.first());
        var headers: std.ArrayList([2][]const u8) = .empty;
        var size: ?u32 = null;
        while (lines.next()) |line| {
            const colon = std.mem.find(u8, line, ": ") orelse return error.BadHeader;
            const value = line[colon + 2 ..];
            try headers.append(arena, .{ line[0..colon], value });
            if (std.mem.eql(u8, line[0..colon], "Content-Length"))
                size = try std.fmt.parseInt(u32, value, 10);
        }
        try std.testing.expect((size orelse return error.BadHeader) == body.len);
        return .{
            .protocol = "HTTP/1.1",
            .reason = "OK",
            .status = 200,
            .headers = headers.items,
            .body = body,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 7) return error.ExpectedPortDatabaseModeIdCommand;
    var local: Local = .{ .port = try std.fmt.parseInt(u16, args[1], 10) };
    const options: Net.Sqlite.Options = .{
        .path = args[2],
        .owner = "native",
        .binding = args[1],
        .methods = &.{ "GET", "POST" },
        .context = &local,
        .fetch = Local.fetch,
    };
    var journal = if (std.mem.eql(u8, args[3], "create"))
        try Net.Sqlite.create(init.gpa, options, 8)
    else
        try Net.Sqlite.reopen(init.gpa, options);
    defer journal.close();
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .net = journal.host(),
        .permissions = .{ .net = &.{"local.test"} },
    });
    defer os.deinit();
    var input = Io.File.stdin().readerStreaming(init.io, &.{});
    const body = try input.interface.allocRemaining(arena, .limited(65536));
    const argv = try arena.alloc([]const u8, args.len - 5);
    for (argv, args[5..]) |*dest, arg| dest.* = arg;
    const response = try os.net.request(arena, .{
        .id = args[4],
        .input = .{ .command = .{ .argv = argv, .stdin = body } },
    });
    const expected: u32 = @intFromBool(!std.mem.eql(u8, args[3], "replay"));
    try std.testing.expectEqual(expected, local.sends);
    try std.testing.expect(response.reply.status == 200);
    try std.testing.expect(response.redirects == 0);
    try Io.File.stdout().writeStreamingAll(init.io, response.reply.body);
}
