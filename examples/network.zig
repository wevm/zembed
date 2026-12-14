//! An offline service with an in-memory journal for a single driver. No socket or credential.
const std = @import("std");
const sdk = @import("sdk");
const Net = sdk.Net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const eql = std.mem.eql;

const Local = struct {
    rows: [16]Row = undefined,
    len: u32 = 0,
    sent: u32 = 0,
    cut: bool = false,
    started: Io.Event = .unset,
    arena: Allocator,

    const Row = struct { key: Net.Effect, result: ?Net.Outcome = null };

    fn claim(ctx: ?*anyopaque, _: Io, _: Allocator, effect: Net.Effect) Io.Cancelable!Net.Claim {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        for (self.rows[0..self.len]) |row| {
            if (effect.hop != row.key.hop or !eql(u8, effect.id, row.key.id)) continue;
            if (!eql(u8, effect.binding, row.key.binding) or !eql(u8, effect.plan, row.key.plan))
                return .conflict;
            return .{ .saved = row.result orelse return .uncertain };
        }
        if (self.len == self.rows.len) return .uncertain;
        self.rows[self.len] = .{ .key = .{
            .binding = self.arena.dupe(u8, effect.binding) catch return .uncertain,
            .id = self.arena.dupe(u8, effect.id) catch return .uncertain,
            .plan = self.arena.dupe(u8, effect.plan) catch return .uncertain,
            .hop = effect.hop,
        } };
        self.len += 1;
        return .fresh;
    }

    fn finish(ctx: ?*anyopaque, _: Io, effect: Net.Effect, outcome: Net.Outcome) Io.Cancelable!bool {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        const row = &self.rows[self.len - 1];
        if (self.cut or !eql(u8, row.key.plan, effect.plan)) return false;
        row.result = outcome;
        return true;
    }

    fn fetch(ctx: ?*anyopaque, io: Io, _: Allocator, hop: Net.Hop) Net.Outcome {
        const self: *Local = @ptrCast(@alignCast(ctx.?));
        try io.checkCancel();
        self.sent += 1;
        const r = hop.request;
        if (eql(u8, r.url, "https://local.test/hold")) {
            self.started.set(io);
            var pending: Io.Event = .unset;
            try pending.wait(io);
            return error.Transport;
        }
        if (eql(u8, r.url, "https://local.test/start")) return .{
            .protocol = "HTTP/1.1",
            .status = 307,
            .reason = "Temporary Redirect",
            .headers = &.{.{ "Location", "/" }},
            .body = "a",
        };
        if (!eql(u8, r.url, "https://local.test/")) return error.Transport;
        if (eql(u8, r.method, "POST") and !eql(u8, r.body, "\x00\xff")) return error.Transport;
        if (hop.max_response_bytes < 2) return error.Limit;
        return .{
            .protocol = "HTTP/1.1",
            .status = 200,
            .reason = "OK",
            .headers = &.{},
            .body = "ok",
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var local: Local = .{ .arena = arena };
    const host: Net.Host = .{
        .binding = "local",
        .methods = &.{ "GET", "POST" },
        .context = &local,
        .claim = Local.claim,
        .fetch = Local.fetch,
        .finish = Local.finish,
    };
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .net = host,
        .programs = &.{ sdk.network("curl"), sdk.network("wget") },
        .permissions = .{ .net = &.{"local.test"} },
        .limits = .{ .network_requests = 8 },
    });
    defer os.deinit();
    var bare = try sdk.Os.createLite(init.gpa, init.io, .{ .net = host });
    defer bare.deinit();
    const denied = try os.scope(.{ .permissions = .{} });
    try expectError(error.Denied, denied.scope(.{ .permissions = .{ .net = &.{"local.test"} } }));
    const post: Net.Request = .{
        .id = "send",
        .input = .{ .command = .{
            .argv = &.{ "curl", "--data-binary", "@-", "https://local.test/" },
            .stdin = "\x00\xff",
        } },
    };
    try expectError(error.Denied, bare.net.request(arena, post));
    try expectError(error.Denied, denied.net.request(arena, post));
    try expect(local.len == 0);
    local.cut = true;
    try expectError(error.Uncertain, os.net.request(arena, post));
    local.cut = false;
    try expectError(error.Uncertain, os.net.request(arena, post));
    try expect(local.sent == 1);
    var get: Net.Request = .{
        .id = "read",
        .input = .{ .command = .{ .argv = &.{ "wget", "-O", "-", "https://local.test/start" } } },
        .limits = .{ .response = 3 },
    };
    for (0..2) |_| {
        const result = try os.net.request(arena, get);
        try expect(result.redirects == 1);
        try expect(eql(u8, result.reply.body, "ok"));
    }
    try expect(local.sent == 3);
    get.limits.response = 2;
    try expectError(error.Conflict, os.net.request(arena, get));
    get.id = "small";
    try expectError(error.Limit, os.net.request(arena, get));
    try expect(local.sent == 5);
    const source = "text((await tools.fetch('https://local.test/')).body)";
    var blocked = try denied.js.exec(.{ .source = source, .network_id = "denied" });
    defer blocked.deinit();
    try expect(blocked.status.failed == .permission_denied);
    var run = try os.js.exec(.{ .source = source, .network_id = "example" });
    defer run.deinit();
    try expect(run.status == .exited);
    try expect(eql(u8, run.output[0].text, "[111,107]"));
    var twice = try os.js.exec(.{ .source = source ++ ";" ++ source, .network_id = "twice" });
    defer twice.deinit();
    try expect(twice.status == .failed);
    try expect(local.sent == 7);
    try jobs(os, &local);
    try cancel(init, host, &local);
    std.debug.print("{s}\n", .{run.output[0].text});
}

fn cancel(init: std.process.Init, host: Net.Host, local: *Local) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .net = host,
        .programs = &.{sdk.network("curl")},
        .permissions = .{ .net = &.{"local.test"} },
    });
    defer os.deinit();
    const request: sdk.Os.Command.Request = .{
        .name = "curl",
        .network_id = "cancel",
        .args = &.{"https://local.test/hold"},
    };
    const job = try os.command.spawn(request);
    defer job.deinit();
    var active = try init.io.concurrent(sdk.Os.Job.wait, .{job});
    defer _ = active.cancel(init.io);
    try local.started.waitTimeout(init.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    try expect(job.cancel().status == .cancelled);
    try expect(active.await(init.io).status == .cancelled);
    var replay = try os.command.exec(request);
    defer replay.deinit();
    try expect(replay.status == .uncertain);
    try expect(local.sent == 9);
}

fn jobs(os: sdk.Os, local: *Local) !void {
    const request: sdk.Os.Command.Request = .{
        .name = "curl",
        .network_id = "job",
        .args = &.{ "--data-binary", "@-", "https://local.test/" },
        .stdin = "\x00\xff",
    };
    const denied = try os.scope(.{ .permissions = .{} });
    try expectError(error.Denied, denied.command.spawn(request));
    try expectError(error.Denied, os.command.spawn(.{ .name = "curl" }));
    const other = try os.scope(.{ .programs = &.{"wget"} });
    try expectError(error.Denied, other.command.spawn(request));
    var fork = try os.fork();
    defer fork.deinit();
    try expectError(error.Denied, fork.scope(.{ .permissions = .{ .net = &.{"local.test"} } }));
    try expectError(error.Denied, fork.scope(.{ .programs = &.{"curl"} }));
    const small = try os.scope(.{ .limits = .{ .io_bytes = 7 } });
    var refused = try small.command.exec(request);
    defer refused.deinit();
    try expect(refused.status == .limited);
    const low = try os.scope(.{ .limits = .{ .network_requests = 7 } });
    try expectError(error.Limit, low.scope(.{ .limits = .{ .network_requests = 8 } }));
    var exhausted = request;
    exhausted.network_id = "exhausted";
    var limited = try low.command.exec(exhausted);
    defer limited.deinit();
    try expect(limited.status == .limited);
    const job = try os.command.spawn(request);
    defer job.deinit();
    try expect(local.sent == 7);
    const result = job.wait();
    try expect(result.status == .exited);
    try expect(eql(u8, result.stdout, "ok"));
    try expect(eql(u8, job.wait().stdout, "ok"));
    const sibling = try os.scope(.{});
    var replay = try sibling.command.exec(request);
    defer replay.deinit();
    try expect(eql(u8, replay.stdout, "ok"));
    var over = try sibling.command.exec(.{
        .name = "wget",
        .network_id = "over",
        .args = &.{ "-O", "-", "https://local.test/" },
    });
    defer over.deinit();
    try expect(over.status == .limited);
    try expect(local.sent == 8);
}
