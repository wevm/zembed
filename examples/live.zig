//! A live mount over one serialized in-memory worker. The worker applies `live.decide` within
//! each effect, so the transcript checks fencing, exact replay, uncertain intents and appends
//! retried against a peer's write.
const std = @import("std");
const sdk = @import("sdk");
const L = sdk.live;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const original: L.Binding = .{
    .tenant = "team",
    .provider = "local",
    .workspace = "project",
    .incarnation = "one",
};
const append: L.Request = .{ .id = "b", .path = "/w/log", .op = .append, .bytes = "AB" };
const read: L.Request = .{ .id = "read", .path = "/w/log", .op = .read };

pub fn main(init: std.process.Init) !void {
    var worker = Worker{ .file = .{ .len = 0 } };
    var runtime = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &.{.{ .path = "/w", .live = .{
            .binding = original,
            .max_bytes = 16,
            .worker = worker.adapter(),
        } }} }) },
    });
    defer runtime.deinit();
    // Guest calls never reach the worker, and installation claims nothing.
    var guest = try runtime.js.exec(
        \\try { await tools.fs.readFile('/w/log', 'utf8') } catch (error) { text(error.message) }
    , .{});
    defer guest.deinit();
    try equal("Denied", guest.output[0].text);
    try expect(worker.epoch == 0);
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = try runtime.fs.claim("/w");
    try equal("AB", (try old.execute(arena, append)).bytes);
    try fails(error.Conflict, old.execute(arena, .{
        .id = "stale",
        .op = .replace,
        .path = "/w/log",
        .bytes = "X",
        .expected_revision = 1,
    }));
    try equal("AB", worker.file.slice());
    worker.actual.workspace = "other";
    try fails(error.Denied, runtime.fs.claim("/w"));
    try expect(worker.epoch == 1);
    worker.actual = original;
    const current = try runtime.fs.claim("/w");
    try fails(error.Fenced, old.execute(arena, append));
    _ = try current.execute(arena, .{ .id = "c", .path = "/w/log", .op = .append, .bytes = "C" });
    const saved = try current.execute(arena, append);
    const fresh = try current.execute(arena, read);
    try equal("AB", saved.bytes);
    try equal("ABC", fresh.bytes);
    var changed = append;
    changed.bytes = "D";
    try fails(error.Conflict, current.execute(arena, changed));
    worker.journal[0].saved = false;
    try fails(error.Uncertain, current.execute(arena, append));
    changed.id = "fresh";
    try fails(error.Uncertain, current.execute(arena, changed));
    // A worker that reports another binding after the effect never delivers its reply.
    worker.rebind_on_return = true;
    try fails(error.Denied, current.execute(arena, read));
    worker.actual = original;
    worker.rebind_on_return = false;
    worker.transaction_binding = false;
    try fails(error.Denied, current.execute(arena, read));
    worker.transaction_binding = true;
    try restrictions(&runtime, arena);
    try schedules(init, arena);
    try defaults(init, arena);
    runtime.close();
    try fails(error.Closed, current.execute(arena, read));
    var line: [80]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "saved {s}, current {s}, fenced, denied\n", .{
        saved.bytes, fresh.bytes,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}

// A view's own grants bound its claim: no fs tool, no claim, and a reader cannot append.
fn restrictions(runtime: *sdk.Runtime, arena: std.mem.Allocator) !void {
    const none = try runtime.scope(.{ .tools = &.{"js"} });
    try fails(error.Denied, none.fs.claim("/w"));
    try fails(error.NotFound, runtime.fs.claim("/work"));
    const reader = try runtime.scope(.{ .permissions = .{ .read = &.{"/w"}, .write = &.{} } });
    const session = try reader.fs.claim("/w");
    try fails(error.Denied, session.execute(arena, append));
    try equal("ABC", (try session.execute(arena, read)).bytes);
    var invalid = read;
    invalid.path = "/w/../work/log";
    try fails(error.Invalid, session.execute(arena, invalid));
    invalid.path = "/work/log";
    try fails(error.Denied, session.execute(arena, invalid));
    invalid = append;
    invalid.bytes = "0123456789abcdefg";
    try fails(error.Limit, (try runtime.fs.claim("/w")).execute(arena, invalid));
}

// A worker with only `execute`, or one that answers `binding` and `claim` with `Unsupported`,
// takes the core's epochs. The core fences the older session before its effect reaches the
// worker, and asks each refusing hook once. A mount without a binding never asks `binding`.
fn defaults(init: std.process.Init, arena: std.mem.Allocator) !void {
    const Case = struct { hooks: bool, bound: bool, refusals: u32 };
    for ([_]Case{
        .{ .hooks = false, .bound = false, .refusals = 0 },
        .{ .hooks = true, .bound = true, .refusals = 2 },
        .{ .hooks = true, .bound = false, .refusals = 1 },
    }) |case| {
        var worker: Plain = .{};
        var adapter: L.Worker = .{ .context = &worker, .execute = Plain.execute };
        if (case.hooks) {
            adapter.binding = Plain.binding;
            adapter.claim = Plain.claim;
        }
        var runtime = try sdk.Runtime.createLite(init.gpa, init.io, .{
            .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/w", .live = .{
                .binding = if (case.bound) original else null,
                .max_bytes = 16,
                .worker = adapter,
            } }} })},
        });
        defer runtime.deinit();
        const old = try runtime.fs.claim("/w");
        const current = try runtime.fs.claim("/w");
        try fails(error.Fenced, old.execute(arena, read));
        try expect(worker.epochs.len == 0);
        _ = try current.execute(arena, read);
        _ = try (try runtime.fs.claim("/w")).execute(arena, read);
        try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, worker.epochs.slice());
        try expect(worker.refusals == case.refusals);
    }
}

const Plain = struct {
    epochs: struct {
        items: [4]u32 = undefined,
        len: u32 = 0,
        fn slice(self: *const @This()) []const u32 {
            return self.items[0..self.len];
        }
    } = .{},
    refusals: u32 = 0,

    fn binding(context: ?*anyopaque, _: std.mem.Allocator) L.Error!L.Binding {
        @as(*Plain, @ptrCast(@alignCast(context.?))).refusals += 1;
        return error.Unsupported;
    }

    fn claim(context: ?*anyopaque, _: ?L.Binding, _: L.Grants) L.Error!u32 {
        @as(*Plain, @ptrCast(@alignCast(context.?))).refusals += 1;
        return error.Unsupported;
    }

    fn execute(context: ?*anyopaque, _: std.mem.Allocator, epoch: u32, _: L.Request) L.Error!L.Reply {
        const self: *Plain = @ptrCast(@alignCast(context.?));
        if (self.epochs.len == self.epochs.items.len) return error.Limit;
        self.epochs.items[self.epochs.len] = epoch;
        self.epochs.len += 1;
        return .{ .bytes = "A", .revision = 1 };
    }
};

// Place a peer before lookup, during the blob wait or after commit. Lose each delivery prefix.
fn schedules(init: std.process.Init, arena: std.mem.Allocator) !void {
    for (0..3) |peer_at| for (0..3) |cut| {
        var worker = Worker{};
        var runtime = try sdk.Runtime.createLite(init.gpa, init.io, .{
            .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/w", .live = .{
                .binding = original,
                .max_bytes = 16,
                .worker = worker.adapter(),
            } }} })},
        });
        defer runtime.deinit();
        const first = try runtime.fs.claim("/w");
        if (peer_at == 0) try worker.peer('B');
        worker.delayed = peer_at == 1;
        const requests = [_]L.Request{
            .{ .id = "c", .op = .append, .bytes = "C", .path = "/w/log" },
            .{ .id = "d", .op = .append, .bytes = "D", .path = "/w/log" },
        };
        _ = try first.bulk(arena, requests[0..cut]);
        if (peer_at == 2) try worker.peer('B');
        _ = try (try runtime.fs.claim("/w")).bulk(arena, &requests);
        const expected = [_][]const u8{ "ABCD", "ACBD", "ACDB" };
        try equal(expected[if (peer_at == 2) cut else 0], worker.file.slice());
        try expect(worker.used == 2);
        try expect(worker.file.revision == 4);
    };
}

const File = struct {
    data: [16]u8 = @splat('A'),
    len: u32 = 1,
    revision: u32 = 1,

    fn slice(self: *const File) []const u8 {
        return self.data[0..self.len];
    }

    fn deliver(self: File, arena: std.mem.Allocator) L.Error!L.Reply {
        return .{ .bytes = try arena.dupe(u8, self.slice()), .revision = self.revision };
    }
};

// A journal entry keeps the request after its call, so it holds copies.
const Entry = struct {
    id: Text,
    bytes: Text,
    op: L.Op,
    expected_revision: ?u32,
    result: File,
    saved: bool = true,

    const Text = struct {
        data: [16]u8 = undefined,
        len: u32 = 0,

        fn of(bytes: []const u8) L.Error!Text {
            var text: Text = .{ .len = @intCast(bytes.len) };
            if (bytes.len > text.data.len) return error.Limit;
            @memcpy(text.data[0..bytes.len], bytes);
            return text;
        }

        fn is(self: *const Text, bytes: []const u8) bool {
            return std.mem.eql(u8, self.data[0..self.len], bytes);
        }
    };
};
const Worker = struct {
    actual: L.Binding = original,
    transaction_binding: bool = true,
    rebind_on_return: bool = false,
    epoch: u32 = 0,
    grants: L.Grants = .{ .read = false, .write = false, .max_bytes = 16 },
    file: File = .{},
    journal: [8]Entry = undefined,
    used: u32 = 0,
    delayed: bool = false,

    fn adapter(self: *Worker) L.Worker {
        return .{ .context = self, .binding = binding, .claim = claim, .execute = execute };
    }

    fn of(context: ?*anyopaque) *Worker {
        return @ptrCast(@alignCast(context.?));
    }

    fn binding(context: ?*anyopaque, _: std.mem.Allocator) L.Error!L.Binding {
        return of(context).actual;
    }

    fn claim(context: ?*anyopaque, expected: ?L.Binding, grants: L.Grants) L.Error!u32 {
        const self = of(context);
        if (!(expected orelse return error.Denied).matches(self.actual)) return error.Denied;
        if (self.epoch == std.math.maxInt(u32)) return error.Limit;
        self.grants = grants;
        self.epoch += 1;
        return self.epoch;
    }

    fn peer(self: *Worker, byte: u8) !void {
        if (self.file.len == self.file.data.len) return error.Limit;
        self.file.data[self.file.len] = byte;
        self.file.len += 1;
        self.file.revision += 1;
    }

    fn execute(context: ?*anyopaque, arena: std.mem.Allocator, epoch: u32, r: L.Request) L.Error!L.Reply {
        const self = of(context);
        if (!self.grants.read or (r.op != .read and !self.grants.write)) return error.Denied;
        if (!std.mem.eql(u8, r.path, "/log")) return error.NotFound;
        for (0..2) |_| {
            const observed = self.file;
            if (self.delayed) {
                self.delayed = false;
                self.peer('B') catch return error.Limit;
            }
            const prior = for (self.journal[0..self.used]) |entry| {
                if (entry.id.is(r.id)) break entry;
            } else null;
            const record: L.Record = if (prior) |p| (if (p.saved) .saved else .intent) else .vacant;
            const exact = if (prior) |p| p.op == r.op and p.bytes.is(r.bytes) and
                p.expected_revision == r.expected_revision else false;
            switch (L.decide(.{
                .binding = self.transaction_binding,
                .epoch = epoch == self.epoch,
                .exact = exact,
                .record = record,
                .revision = (r.expected_revision orelse observed.revision) == self.file.revision,
                .append = r.op == .append,
            })) {
                .reject_binding => return error.Denied,
                .fenced => return error.Fenced,
                .conflict => return error.Conflict,
                .uncertain => return error.Uncertain,
                .replay => {
                    if (self.rebind_on_return) self.actual.workspace = "other";
                    return prior.?.result.deliver(arena);
                },
                .retry => continue,
                .commit => {},
            }
            if (r.op != .read and prior == null) {
                for (self.journal[0..self.used]) |entry| {
                    if (!entry.saved and entry.op != .read) return error.Uncertain;
                }
            }
            if (self.used == self.journal.len) return error.Limit;
            var next = observed;
            if (r.op == .replace) next.len = 0;
            if (next.len + r.bytes.len > next.data.len) return error.Limit;
            @memcpy(next.data[next.len..][0..r.bytes.len], r.bytes);
            next.len += @intCast(r.bytes.len);
            if (r.op != .read) next.revision += 1;
            self.file = next;
            self.journal[self.used] = .{
                .id = try .of(r.id),
                .bytes = try .of(r.bytes),
                .op = r.op,
                .expected_revision = r.expected_revision,
                .result = next,
            };
            self.used += 1;
            return next.deliver(arena);
        }
        return error.Conflict;
    }
};
