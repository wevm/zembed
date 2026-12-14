//! Run curl against an in-process HTTPS service without opening a socket.
const std = @import("std");
const sdk = @import("sdk");
const Net = sdk.Net;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    var local = Local{ .arena = init.arena.allocator() };
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .net = local.host(),
        .programs = &.{sdk.network("curl")},
        .permissions = .{ .net = &.{"local.test"} },
    });
    defer os.deinit();

    const job = try os.command.spawn(.{
        .name = "curl",
        .network_id = "greeting",
        .args = &.{"https://local.test/"},
    });
    defer job.deinit();

    const result = job.wait();
    try Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}

// One in-memory journal entry covers a single request without redirects.
const Local = struct {
    arena: Allocator,
    id: []const u8 = "",
    plan: []const u8 = "",
    result: ?Net.Outcome = null,

    fn host(self: *Local) Net.Host {
        return .{
            .context = self,
            .binding = "local.test",
            .methods = &.{"GET"},
            .claim = claim,
            .fetch = fetch,
            .finish = finish,
        };
    }

    fn claim(ctx: ?*anyopaque, _: Io, _: Allocator, effect: Net.Effect) Io.Cancelable!Net.Claim {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        if (effect.hop != 0) return .conflict;
        if (self.id.len != 0) {
            if (!std.mem.eql(u8, self.id, effect.id)) return .conflict;
            if (!std.mem.eql(u8, self.plan, effect.plan)) return .conflict;
            return .{ .saved = self.result orelse return .uncertain };
        }

        self.plan = self.arena.dupe(u8, effect.plan) catch return .uncertain;
        self.id = self.arena.dupe(u8, effect.id) catch return .uncertain;
        return .fresh;
    }

    fn fetch(_: ?*anyopaque, io: Io, _: Allocator, hop: Net.Hop) Net.Outcome {
        try io.checkCancel();
        if (!std.mem.eql(u8, hop.request.url, "https://local.test/")) return error.Transport;
        return .{
            .protocol = "HTTP/1.1",
            .status = 200,
            .reason = "OK",
            .headers = &.{},
            .body = "Hello from local.test!\n",
        };
    }

    fn finish(ctx: ?*anyopaque, _: Io, _: Net.Effect, outcome: Net.Outcome) Io.Cancelable!bool {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        self.result = outcome;
        return true;
    }
};
