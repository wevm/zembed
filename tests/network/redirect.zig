//! A followed location must still name the granted origin under an independent URI reader.
const std = @import("std");
const net = @import("network");
const t = std.testing;

fn follow(_: void, smith: *t.Smith) anyerror!void { // tidy: vtable
    var bytes: [1024]u8 = undefined;
    const len = smith.slice(&bytes);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var exchange: net.Exchange = .{
        .hosts = &.{"local.test"},
        .methods = &.{"GET"},
        .request = try net.command(arena.allocator(), &.{ "wget", "https://local.test/a/b" }, ""),
        .remaining = .{ .response = 3, .redirects = 1 },
    };
    try exchange.admit();
    exchange.redirect(arena.allocator(), .{
        .status = 307,
        .bytes = 2,
        .location = bytes[0..len],
    }) catch |err| switch (err) {
        error.Invalid, error.Denied, error.Redirect => return,
        else => return err,
    };
    const uri = try std.Uri.parse(exchange.request.url);
    try t.expectEqualStrings("https", uri.scheme);
    try t.expectEqualStrings("local.test", uri.host.?.percent_encoded);
    try t.expect(uri.user == null);
    try t.expect(uri.port == null);
    try t.expectEqual(1, exchange.remaining.response);
    try t.expectEqual(0, exchange.remaining.redirects);
}

test "fuzz: redirects retain the exact origin and consume the exchange budget" {
    try t.fuzz({}, follow, .{ .corpus = &.{
        "../b", "?page=2", "/", "https://local.test/", "//other.test/", "//local.test:443/",
    } });
}
