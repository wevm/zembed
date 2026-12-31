//! Drive live mounts through the public `sdk` module: claims, fencing, saved replies, conflicts,
//! a file that its host changes, the view's grants, and a worker that answers later.
const std = @import("std");
const sdk = @import("sdk");
const host = @import("test_host.zig");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const L = sdk.live;
const Runtime = sdk.Runtime;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

const binding: L.Binding = .{ .tenant = "team", .provider = "local", .workspace = "project", .incarnation = "one" };

/// One worker over one file, which applies the library's decision to each effect.
const Journal = struct {
    const Entry = struct { op: L.Op, id: []const u8, bytes: []const u8, reply: L.Reply };

    arena_state: std.heap.ArenaAllocator = .init(gpa),
    actual: L.Binding = binding,
    epoch: u32 = 0,
    file: L.Reply = .{ .bytes = "A", .revision = 1 },
    entries: std.ArrayList(Entry) = .empty,
    calls: std.ArrayList(u8) = .empty,
    /// Each claim and effect answers `Pending` once before it runs.
    later: bool = false,
    waited: bool = false,

    fn deinit(self: *Journal) void {
        self.arena_state.deinit();
    }

    fn of(context: ?*anyopaque) *Journal {
        return @ptrCast(@alignCast(context.?));
    }

    fn worker(self: *Journal) L.Worker {
        return .{ .context = self, .binding = bound, .claim = claim, .execute = execute };
    }

    fn wait(self: *Journal) L.Error!void {
        if (!self.later) return;
        self.waited = !self.waited;
        if (self.waited) return error.Pending;
    }

    fn note(self: *Journal, comptime format: []const u8, values: anytype) L.Error!void {
        try self.calls.print(self.arena_state.allocator(), format ++ "\n", values);
    }

    fn bound(context: ?*anyopaque, _: Allocator) L.Error!L.Binding {
        return of(context).actual;
    }

    fn claim(context: ?*anyopaque, expected: ?L.Binding, grants: L.Grants) L.Error!u32 {
        const self = of(context);
        try self.wait();
        try self.note("claim {} {} {d}", .{ grants.read, grants.write, grants.max_bytes });
        if (!expected.?.matches(self.actual)) return error.Denied;
        self.epoch += 1;
        return self.epoch;
    }

    fn execute(context: ?*anyopaque, _: Allocator, epoch: u32, r: L.Request) L.Error!L.Reply {
        const self = of(context);
        const arena = self.arena_state.allocator();
        try self.wait();
        try self.note("{t} {s} {s}", .{ r.op, r.id, r.path });
        const prior: ?Entry = for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.id, r.id)) break entry;
        } else null;
        const action = L.decide(.{
            .binding = true,
            .epoch = epoch == self.epoch,
            .exact = if (prior) |entry| entry.op == r.op and std.mem.eql(u8, entry.bytes, r.bytes) else false,
            .record = if (prior == null) .vacant else .saved,
            .revision = (r.expected_revision orelse self.file.revision) == self.file.revision,
            .append = r.op == .append,
        });
        switch (action) {
            .replay => return prior.?.reply,
            .fenced => return error.Fenced,
            .commit => {},
            else => return error.Conflict,
        }
        if (r.op != .read) {
            const base = if (r.op == .replace) "" else self.file.bytes;
            self.file = .{ .bytes = try std.mem.concat(arena, u8, &.{ base, r.bytes }), .revision = self.file.revision + 1 };
        }
        try self.entries.append(arena, .{
            .op = r.op,
            .id = try arena.dupe(u8, r.id),
            .bytes = try arena.dupe(u8, r.bytes),
            .reply = self.file,
        });
        return self.file;
    }
};

fn create(mounted: L.Live) !Runtime {
    return Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &.{.{ .path = "/w", .live = mounted }} }) },
    });
}

fn append(id: []const u8, bytes: []const u8) L.Request {
    return .{ .id = id, .path = "/w/log", .op = .append, .bytes = bytes };
}

fn replace(id: []const u8, bytes: []const u8, revision: u32) L.Request {
    return .{ .id = id, .path = "/w/log", .op = .replace, .bytes = bytes, .expected_revision = revision };
}

fn read(id: []const u8) L.Request {
    return .{ .id = id, .path = "/w/log", .op = .read };
}

fn expectReply(bytes: []const u8, revision: u32, reply: L.Reply) !void {
    try expectEqualStrings(bytes, reply.bytes);
    try expectEqual(revision, reply.revision);
}

test "live: reads and writes back, and a write over a file that its host changed conflicts" {
    var journal: Journal = .{};
    defer journal.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var box = try create(.{ .binding = binding, .max_bytes = 16, .worker = journal.worker() });
    defer box.deinit();
    // Guest calls never reach the worker, and creation claims nothing.
    try host.expectRun(box.js, "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }", "Denied");
    try expectEqual(0, journal.calls.items.len);

    var session = try box.fs.claim("/w");
    defer session.deinit();
    const before = try session.execute(arena, read("first"));
    try expectReply("A", 1, before);
    try expectReply("mine", 2, try session.execute(arena, replace("write", "mine", before.revision)));

    // The host edits the file between a read and the write that follows it.
    journal.file = .{ .bytes = "theirs", .revision = 3 };
    try expectError(error.Conflict, session.execute(arena, replace("late", "lost", 2)));
    const current = try session.execute(arena, read("again"));
    try expectReply("theirs", 3, current);
    try expectReply("merged", 4, try session.execute(arena, replace("retry", "merged", current.revision)));
    // A saved ID answers as it did, whatever the file holds now.
    try expectReply("mine", 2, try session.execute(arena, replace("write", "mine", 1)));
    try expectReply("merged", 4, journal.file);
}

test "live: a claim fences the older ones, and closing or revoking a view ends its session" {
    var journal: Journal = .{};
    defer journal.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var box = try create(.{ .binding = binding, .max_bytes = 16, .worker = journal.worker() });
    defer box.deinit();
    var first = try box.fs.claim("/w");
    defer first.deinit();
    try expectReply("AB", 2, try first.execute(arena, append("b", "B")));
    var second = try box.fs.claim("/w");
    defer second.deinit();
    try expectError(error.Fenced, first.execute(arena, append("b", "B")));
    _ = try second.execute(arena, append("c", "C"));
    const replies = try second.bulk(arena, &.{ append("b", "B"), read("read") });
    try expectReply("AB", 2, replies[0]);
    try expectReply("ABC", 3, replies[1]);
    try expectError(error.Conflict, second.execute(arena, append("b", "D")));

    // A worker that reports another binding never delivers its reply.
    journal.actual.workspace = "other";
    try expectError(error.Denied, second.execute(arena, read("read")));
    try expectError(error.Denied, box.fs.claim("/w"));
    journal.actual = binding;

    const view = try box.scope(.{});
    var third = try view.fs.claim("/w");
    defer third.deinit();
    _ = try third.execute(arena, append("d", "D"));
    view.revoke();
    try expectError(error.Closed, third.execute(arena, append("e", "E")));
    try expectError(error.Closed, view.fs.claim("/w"));
    var fourth = try box.fs.claim("/w");
    defer fourth.deinit();
    try expectReply("ABCD", 4, try fourth.execute(arena, read("last")));
    box.close();
    try expectError(error.Closed, fourth.execute(arena, read("last")));
    try expectEqualStrings(
        \\claim true true 16
        \\append b /log
        \\claim true true 16
        \\append b /log
        \\append c /log
        \\append b /log
        \\read read /log
        \\append b /log
        \\claim true true 16
        \\append d /log
        \\claim true true 16
        \\read last /log
        \\
    , journal.calls.items);
}

test "live: bounds a claim by the view, the path and the cap before the worker runs" {
    var journal: Journal = .{};
    defer journal.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var box = try create(.{ .binding = binding, .max_bytes = 4, .worker = journal.worker() });
    defer box.deinit();
    const reader = try box.scope(.{ .permissions = .{ .read = &.{"/w"}, .write = &.{} } });
    var reading = try reader.fs.claim("/w");
    defer reading.deinit();
    try expectError(error.Denied, reading.execute(arena, append("b", "B")));
    try expectError(error.Invalid, reading.execute(arena, .{ .id = "x", .path = "/w/../log", .op = .read }));
    try expectError(error.Denied, reading.execute(arena, .{ .id = "x", .path = "/work/log", .op = .read }));
    try expectError(error.Invalid, reading.execute(arena, read("")));
    var writer = try box.fs.claim("/w");
    defer writer.deinit();
    try expectError(error.Limit, writer.execute(arena, append("b", "12345")));
    // A replacement names the revision it replaces.
    try expectError(error.Invalid, writer.execute(arena, .{ .id = "x", .path = "/w/log", .op = .replace }));
    try expectError(error.NotFound, box.fs.claim("/work"));
    const none = try box.scope(.{ .tools = &.{} });
    try expectError(error.Denied, none.fs.claim("/w"));
    try expectEqualStrings("claim true false 4\nclaim true true 4\n", journal.calls.items);
}

test "live: a worker that answers later runs each effect once" {
    var journal: Journal = .{ .later = true };
    defer journal.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var box = try create(.{ .binding = binding, .max_bytes = 16, .worker = journal.worker() });
    defer box.deinit();
    try expectError(error.Pending, box.fs.claim("/w"));
    var session = try box.fs.claim("/w");
    defer session.deinit();
    const effects = [_]L.Request{ append("b", "B"), append("c", "C") };
    var waits: u32 = 0;
    const replies = while (waits < 8) : (waits += 1) {
        break session.bulk(arena, &effects) catch |err| if (err == error.Pending) continue else return err;
    } else return error.TestUnexpectedResult;
    try testing.expect(waits > 0);
    try expectReply("AB", 2, replies[0]);
    try expectReply("ABC", 3, replies[1]);
    try expectReply("ABC", 3, journal.file);
}

/// A worker with only `execute`, whose reply or failure a test sets.
const Plain = struct {
    epoch: u32 = 0,
    reply: L.Error!L.Reply = .{ .bytes = "A", .revision = 1 },

    fn execute(context: ?*anyopaque, _: Allocator, epoch: u32, _: L.Request) L.Error!L.Reply {
        const self: *Plain = @ptrCast(@alignCast(context.?));
        self.epoch = epoch;
        return self.reply;
    }
};

test "live: the library issues epochs, fences and checks replies for a worker with only execute" {
    var plain: Plain = .{};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The mount skips the identity check of a worker without `binding`.
    var box = try create(.{ .binding = binding, .max_bytes = 4, .worker = .{ .context = &plain, .execute = Plain.execute } });
    defer box.deinit();
    var old = try box.fs.claim("/w");
    defer old.deinit();
    var current = try box.fs.claim("/w");
    defer current.deinit();
    try expectError(error.Fenced, old.execute(arena, read("r")));
    try expectEqual(0, plain.epoch);
    try expectReply("A", 1, try current.execute(arena, read("r")));
    try expectEqual(2, plain.epoch);

    for ([_]L.Error{ error.NotFound, error.Uncertain, error.Unavailable, error.Limit, error.Unsupported }) |failure| {
        plain.reply = failure;
        try expectError(failure, current.execute(arena, read("r")));
    }
    plain.reply = .{ .bytes = "12345", .revision = 1 };
    try expectError(error.Limit, current.execute(arena, read("r")));
    plain.reply = .{ .bytes = "A", .revision = 0 };
    try expectError(error.Invalid, current.execute(arena, read("r")));
}
