//! Scoped exchanges. A trusted host journals each approved hop before it touches the network.
const std = @import("std");
const core = @import("network");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Sqlite = @import("net_sqlite.zig");
pub const Capabilities = struct { hosts: core.Names = &.{}, methods: core.Names = &.{} };
pub const Effect = struct {
    binding: Bytes,
    id: Bytes,
    hop: u32,
    plan: Bytes,
    /// Effective scope limit for fresh claims only. Never part of the key or plan.
    ceiling: u32 = std.math.maxInt(u32),
};
pub const Reply = struct {
    protocol: Bytes,
    status: u16,
    reason: Bytes,
    headers: []const [2]Bytes,
    body: Bytes,
};
pub const Failure = error{ Timeout, Transport, Limit, Canceled };
pub const Outcome = Failure!Reply;
pub const Claim = union(core.journal.Claim) { fresh, saved: Outcome, uncertain, conflict };
pub const Hop = struct {
    request: core.Request,
    max_response_bytes: u32,
    deadline: Io.Clock.Timestamp,
    closed: *const Io.Event,
};

/// Callbacks borrow arguments for one call. Allocate replies in the supplied arena or use
/// immutable storage that outlives the caller's arena. Never retry or follow redirects.
pub const Host = struct {
    context: ?*anyopaque,
    binding: Bytes,
    methods: core.Names,
    claim: *const fn (?*anyopaque, Io, Allocator, Effect) Io.Cancelable!Claim,
    fetch: *const fn (?*anyopaque, Io, Allocator, Hop) Outcome,
    finish: *const fn (?*anyopaque, Io, Effect, Outcome) Io.Cancelable!bool,
};

pub const Request = struct {
    id: Bytes,
    cancel: ?*Io.Event = null,
    input: union(enum) {
        http: core.Request,
        command: struct { argv: core.Names, stdin: Bytes = "" },
    },
    limits: core.Limits = .{},
    timeout_ms: u32 = 10000,
    /// Earlier job deadline on the boot clock.
    deadline: ?Io.Clock.Timestamp = null,
};
pub const Response = struct { reply: Reply, url: Bytes, redirects: u32 };
pub const Error = core.Error || Failure || error{ Closed, Uncertain, Conflict };

fn validate(reply: Reply, max: u32) Failure!Reply {
    if (reply.body.len > max or reply.headers.len > 64) return error.Limit;
    if (reply.status < 100 or reply.status > 599) return error.Transport;
    var room: u32 = 16384;
    for ([_]Bytes{ reply.protocol, reply.reason }) |field| {
        if (field.len > room) return error.Limit;
        if (!std.unicode.utf8ValidateSlice(field)) return error.Transport;
        room -= @intCast(field.len);
    }
    for (reply.headers) |pair| for (pair) |field| {
        if (field.len > room) return error.Limit;
        if (!std.unicode.utf8ValidateSlice(field)) return error.Transport;
        room -= @intCast(field.len);
    };
    return reply;
}

fn location(reply: Reply) ?Bytes {
    switch (reply.status) {
        301, 302, 303, 307, 308 => for (reply.headers) |pair| {
            if (std.ascii.eqlIgnoreCase(pair[0], "location")) return pair[1];
        },
        else => {},
    }
    return null;
}

pub const Driver = struct {
    host: Host,
    closed: *Io.Event,
    io: Io,
    caps: Capabilities,
    requests: *std.atomic.Value(u32),
    ceiling: u32,
    cancel: ?*Io.Event,

    fn check(self: Driver, deadline: Io.Clock.Timestamp) Error!void {
        try self.io.checkCancel();
        if (self.closed.isSet()) return error.Closed;
        if (self.cancel) |event| if (event.isSet()) return error.Canceled;
        if (deadline.compare(.lte, .now(self.io, .boot))) return error.Timeout;
    }

    fn send(self: Driver, arena: Allocator, effect: Effect, hop: Hop) Error!Reply {
        const Stop = union(enum) { done: Error!Reply, stop: Io.Event.WaitTimeoutError!void };
        var storage: [3]Stop = undefined;
        var race: Io.Select(Stop) = .init(self.io, &storage);
        defer race.cancelDiscard();
        race.concurrent(.stop, Io.Event.waitTimeout, .{
            self.closed, self.io, .{ .deadline = hop.deadline },
        }) catch return error.Unsupported;
        if (self.cancel) |event| race.concurrent(.stop, Io.Event.waitTimeout, .{
            event, self.io, .{ .deadline = hop.deadline },
        }) catch return error.Unsupported;
        race.concurrent(.done, settle, .{ self, arena, effect, hop }) catch return error.Unsupported;
        switch (try race.await()) {
            .done => |result| return result,
            .stop => |stop| {
                try stop;
                try self.check(hop.deadline);
                return error.Closed;
            },
        }
    }

    fn settle(self: Driver, arena: Allocator, effect: Effect, hop: Hop) Error!Reply {
        const host = self.host;
        try self.check(hop.deadline);
        const claim = try host.claim(host.context, self.io, arena, effect);
        try self.check(hop.deadline);
        switch (core.journal.step(std.meta.activeTag(claim))) {
            .uncertain => return error.Uncertain,
            .conflict => return error.Conflict,
            .deliver => return validate(try claim.saved, hop.max_response_bytes),
            .dispatch => {},
        }
        // A failed or interrupted send still consumes its slot. Replay consumes none.
        var used = self.requests.load(.monotonic);
        while (used < self.ceiling) {
            used = self.requests.cmpxchgStrong(used, used + 1, .monotonic, .monotonic) orelse break;
        } else {
            if (!try host.finish(host.context, self.io, effect, error.Limit)) return error.Uncertain;
            return error.Limit;
        }
        const result = host.fetch(host.context, self.io, arena, hop);
        const outcome: Outcome = if (result) |r| validate(r, hop.max_response_bytes) else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => err,
        };
        if (!try host.finish(host.context, self.io, effect, outcome)) return error.Uncertain;
        try self.check(hop.deadline);
        return outcome;
    }

    pub fn request(self: Driver, arena: Allocator, options: Request) Error!Response {
        if (options.id.len == 0 or options.id.len > 256) return error.Invalid;
        if (options.timeout_ms == 0 or options.timeout_ms > 60000) return error.Limit;
        var deadline = Io.Clock.Timestamp.fromNow(self.io, .{
            .clock = .boot,
            .raw = .fromMilliseconds(options.timeout_ms),
        });
        if (options.deadline) |job| {
            if (job.clock != .boot) return error.Invalid;
            if (job.compare(.lt, deadline)) deadline = job;
        }
        var exchange: core.Exchange = .{
            .hosts = self.caps.hosts,
            .methods = self.caps.methods,
            .remaining = options.limits,
            .request = switch (options.input) {
                .http => |r| r,
                .command => |c| try core.command(arena, c.argv, c.stdin),
            },
        };
        try exchange.admit();
        for (0..options.limits.redirects + 1) |i| {
            var plan = Io.Writer.Allocating.init(arena);
            exchange.write(&plan.writer) catch return error.OutOfMemory;
            try self.check(deadline);
            const reply = try self.send(arena, .{
                .binding = self.host.binding,
                .id = options.id,
                .hop = @intCast(i),
                .plan = plan.written(),
                .ceiling = self.ceiling,
            }, .{
                .request = exchange.request,
                .deadline = deadline,
                .closed = self.closed,
                .max_response_bytes = exchange.remaining.response,
            });
            const next = if (exchange.request.follow) location(reply) else null;
            try exchange.redirect(arena, .{
                .status = reply.status,
                .location = next orelse return .{
                    .reply = reply,
                    .url = exchange.request.url,
                    .redirects = @intCast(i),
                },
                .bytes = @intCast(reply.body.len),
            });
        }
        unreachable;
    }
};
