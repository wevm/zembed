//! One serialized in-memory worker. The journal owns its request ids and payloads.
const std = @import("std");
const sdk = @import("sdk");
const M = sdk.Mount;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const original: M.Binding = .{
    .tenant = "team",
    .provider = "local",
    .workspace = "project",
    .incarnation = "one",
};
const writer: M.Grants = .{ .read = true, .write = true, .max_bytes = 16 };
const initial: M.Request = .{ .id = "b", .path = "/w/log", .op = .create, .bytes = "AB" };
const directory: M.Grants = .{
    .read = true,
    .write = true,
    .list = true,
    .remove = true,
    .max_bytes = 16,
};
const read: M.Request = .{ .id = "read", .path = "/w/log", .op = .read };

pub fn main(init: std.process.Init) !void {
    var worker = Worker{ .file = .{ .len = 0, .revision = 0 } };
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.command(.{ .name = "probe", .run = probe }) },
        .limits = .{ .output_bytes = 42 },
        .mount = .{ .binding = original, .worker = worker.adapter(), .grants = writer },
    });
    defer os.deinit();
    for ([_][]const u8{ "mount", "fetch", "env", "exec" }) |name| {
        var code: [64]u8 = undefined;
        const source = try std.fmt.bufPrint(&code, "await tools.{s}('/w/log')", .{name});
        var receipt = try os.js.exec(.{ .source = source });
        defer receipt.deinit();
        try expect(receipt.status.failed == .permission_denied);
    }
    try isolation(os);
    try expect(worker.epoch == 0);
    const old = try os.mount();
    var out: [16]u8 = undefined;
    try equal("AB", (try old.execute(initial, &out)).bytes);
    try fails(error.Conflict, old.execute(.{
        .id = "stale",
        .op = .replace,
        .path = "/w/log",
        .bytes = "X",
        .expected_revision = 2,
    }, &out));
    try equal("AB", worker.file.slice());
    worker.actual.workspace = "other";
    try fails(error.Denied, os.mount());
    try expect(worker.epoch == 1);
    worker.actual = original;
    const current = try os.mount();
    try fails(error.Fenced, old.execute(initial, &out));
    _ = try current.execute(.{ .id = "c", .path = "/w/log", .op = .append, .bytes = "C" }, &out);
    var prior: [16]u8 = undefined;
    const saved = try current.execute(initial, &prior);
    var live: [16]u8 = undefined;
    const fresh = try current.execute(read, &live);
    try equal("AB", saved.bytes);
    try equal("ABC", fresh.bytes);
    var changed = initial;
    changed.bytes = "D";
    try fails(error.Conflict, current.execute(changed, &out));
    worker.journal[0].saved = false;
    try fails(error.Uncertain, current.execute(initial, &out));
    changed.id = "fresh";
    changed.op = .append;
    try fails(error.Uncertain, current.execute(changed, &out));
    worker.rebind_on_return = true;
    try fails(error.Denied, current.execute(read, &out));
    try expect(std.mem.allEqual(u8, &out, 0));
    worker.actual = original;
    worker.rebind_on_return = false;
    worker.transaction_binding = false;
    try fails(error.Denied, current.execute(read, &out));
    worker.transaction_binding = true;
    try restrictions(os);
    try creations(init);
    try schedules(init);
    try liveShell(init);
    try storedShell(init);
    try namespace(init);
    os.close();
    try fails(error.Closed, current.execute(read, &out));
    var line: [80]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "saved {s}, current {s}, fenced, denied\n", .{
        saved.bytes, fresh.bytes,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
    try livePython(init);
}

fn livePython(init: std.process.Init) !void {
    var worker = Worker{ .file = .{ .len = 0, .revision = 0 } };
    var adapter = worker.adapter();
    adapter.execute = pythonEffect;
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh(), sdk.python() },
        .mount = .{ .binding = original, .worker = adapter, .grants = writer },
    });
    defer os.deinit();
    const reader = try os.scope(.{ .mount = .{ .read = true, .max_bytes = 16 } });
    const write = "python -c \"open('/w/log','w').write('ab')\"";
    var denied = try reader.sh.exec(.{ .source = write });
    defer denied.deinit();
    try expect(denied.exit_code == 1);
    try equal("PermissionError\n", denied.stderr);
    var private = try os.sh.exec(.{ .source = "python -c \"open('log','w').write('P')\"; cat log" });
    defer private.deinit();
    try equal("P", private.stdout);
    try expect(worker.epoch == 0);
    try expect(worker.calls == 0);

    // The peer creates B before the missing read returns. Create must not overwrite it.
    try fails(error.Conflict, os.sh.exec(.{ .source = write ++ "; printf X >> /w/log" }));
    try expect(worker.epoch == 1);
    try expect(worker.calls == 2);
    try equal("B", worker.file.slice());
    try expect(worker.file.revision == 1);

    // The peer removes B. This time the empty create succeeds.
    worker.file = .{ .len = 0, .revision = 0 };
    var created = try os.sh.exec(.{ .source = write });
    defer created.deinit();
    try expect(created.exit_code == 0);
    try expect(worker.epoch == 2);
    try expect(worker.calls == 5);
    try equal("ab", worker.file.slice());
    try expect(worker.file.revision == 2);

    var result = try os.sh.exec(.{
        .source = "printf A >> /w/log; " ++ write ++ "; cat /w/log; " ++
            "python3 -c \"open('/w/log','a').write('c')\nprint(open('/w/log').read())\"; " ++
            "cat /w/log log",
    });
    defer result.deinit();
    try expect(result.exit_code == 0);
    try equal("", result.stderr);
    try equal("BabBabc\nBabcP", result.stdout);
    try expect(worker.epoch == 3);
    try expect(worker.calls == 14);
    try equal("Babc", worker.file.slice());
    try expect(worker.file.revision == 8);

    // Lose the reply after the nonempty append commits, not on open('a').
    try fails(error.Unavailable, os.sh.exec(.{
        .source = "python -c \"open('/w/log','a').write('d')\"; printf X >> /w/log",
    }));
    try expect(worker.epoch == 4);
    try expect(worker.calls == 16);
    try equal("Babcd", worker.file.slice());
    try expect(worker.file.revision == 10);
    var line: [80]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "{s}\n{s}@{d}, {d} claims, {d} calls\n", .{
        result.stdout, worker.file.slice(), worker.file.revision, worker.epoch, worker.calls,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}

fn pythonEffect(ctx: *anyopaque, io: std.Io, epoch: u32, r: M.Request, out: []u8) M.Error!M.Reply {
    const worker: *Worker = @ptrCast(@alignCast(ctx));
    worker.calls += 1;
    const reply = Worker.execute(ctx, io, epoch, r, out) catch |err| {
        if (epoch == 1 and r.op == .read and err == error.NotFound) try worker.peer('B');
        return err;
    };
    if (r.op == .replace and reply.bytes.len == 0) try worker.peer('B');
    if (epoch == 4 and r.bytes.len != 0) return error.Unavailable;
    return reply;
}

fn storedShell(init: std.process.Init) !void {
    var worker = Worker{};
    var adapter = worker.adapter();
    adapter.execute = Nested.effect;
    var store = sdk.Os.MemoryStore{ .gpa = init.gpa, .io = init.io };
    defer store.deinit();
    const options: sdk.Os.Create = .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .mount = .{ .binding = original, .worker = adapter, .grants = writer },
    };
    // Recycled host pages can hold private bytes even on the owner's first call.
    {
        const pages = try init.gpa.alloc(u8, 18 << 20);
        defer init.gpa.free(pages);
        @memset(pages, 0x5a);
        var dirty = std.heap.FixedBufferAllocator.init(pages);
        var cold = try sdk.Os.createLite(dirty.allocator(), init.io, options);
        defer cold.deinit();
        const scope = try cold.scope(.{ .programs = &.{ "sh", "fs", "printf", "cat" } });
        var recycled = Nested{ .view = scope, .store = store.store() };
        try fails(error.Storage, recycled.copy(scope));
        recycled.interrupt = true;
        try fails(error.Storage, recycled.copy(scope));
    }
    var os = try sdk.Os.createLite(init.gpa, init.io, options);
    defer os.deinit();
    const view = try os.scope(.{ .programs = &.{ "sh", "fs", "printf", "cat" } });
    try Spill.check(view);
    var nested = Nested{ .view = view, .store = store.store() };
    worker.nested = &nested;
    try fails(error.Storage, nested.copy(view));
    // Lose the append reply. A different scope cannot consume the pending receipt.
    worker.lose = true;
    for (0..16) |_| {
        const step = nested.copy(view) catch |err| {
            if (err != error.Unavailable) return err;
            break;
        };
        try expect(step == null);
    } else return error.Limit;
    try equal("AB", worker.file.slice());
    worker.lose = false;
    const reader = try view.scope(.{ .mount = .{ .read = true, .max_bytes = 16 } });
    try fails(error.Denied, nested.copy(reader));
    try expect(worker.epoch == 1);
    for (0..16) |_| {
        var result = try nested.copy(view) orelse continue;
        defer result.deinit();
        try nested.run("fresh", "cat /w/log", "X");
        try equal("AB", result.stdout);
        try equal("", result.stderr);
        try expect(result.exit_code == 0);
        try expect(worker.used == 6);
        return;
    }
    return error.Limit;
}

// One job can exceed the memory store's row limit without exceeding the shell's output limit.
const Spill = struct {
    const Store = sdk.Os.JobStore;
    bytes: [66 << 10]u8 = undefined,
    head: ?Store.Head = null,

    fn check(view: sdk.Os.View) !void {
        var row = Spill{};
        var runner = Nested{
            .view = view,
            .store = .{ .context = &row, .load = load, .compare_exchange = save },
        };
        // Each of 64 arguments repeats the format's 1,023 literal bytes and adds one byte.
        const prefix: [1023]u8 = @splat('A');
        const args = " A A A A A A A A";
        const source = "printf " ++ prefix ++ "%s" ++ args ++ args ++ args ++ args ++
            args ++ args ++ args ++ args;
        const expected: [65536]u8 = @splat('A');
        try runner.run("spill", source, &expected);
        const terminal = row.head.?;
        try expect(terminal.len > 65536);
        try runner.run("spill", source, &expected);
        try expect(row.head.?.token == terminal.token);
    }

    fn load(ctx: *anyopaque, id: []const u8, out: []u8) Store.Error!?Store.Head {
        const self: *Spill = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, id, "spill")) return error.Storage;
        const head = self.head orelse return null;
        if (head.len > out.len) return error.Storage;
        @memcpy(out[0..head.len], self.bytes[0..head.len]);
        return head;
    }

    fn save(ctx: *anyopaque, p: Store.Proposal) Store.Error!Store.Exchange {
        const self: *Spill = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, p.id, "spill") or p.head.len > self.bytes.len) return error.Storage;
        const current: ?u64 = if (self.head) |h| h.token else null;
        if (p.expected != current) return .conflict;
        const token = (current orelse 0) + 1;
        @memcpy(self.bytes[0..p.head.len], p.head);
        self.head = .{ .len = @intCast(p.head.len), .token = token };
        return .{ .stored = token };
    }
};

// Each callback borrows outer bytes across another job on the same owner and store.
const Nested = struct {
    const Store = sdk.Os.JobStore;
    const Bytes = []const u8;
    view: sdk.Os.View,
    store: Store,
    interrupt: bool = true,

    fn copy(self: *Nested, view: sdk.Os.View) !?sdk.Os.Shell.Output {
        return view.sh.advance(.{
            .job = "copy",
            .store = .{ .context = self, .load = load, .compare_exchange = save },
            .source = "printf B | cat >> /w/log; cat /w/log",
        });
    }

    fn run(self: *Nested, job: Bytes, source: Bytes, expected: Bytes) !void {
        for (0..16) |_| {
            var result = try self.view.sh.advance(.{
                .job = job,
                .source = source,
                .store = self.store,
            }) orelse continue;
            defer result.deinit();
            try equal(expected, result.stdout);
            try equal("", result.stderr);
            try expect(result.exit_code == 0);
            return;
        }
        return error.Limit;
    }

    fn load(ctx: *anyopaque, job: Bytes, out: []u8) Store.Error!?Store.Head {
        const self: *Nested = @ptrCast(@alignCast(ctx));
        if (!std.mem.allEqual(u8, out, 0)) return error.OutOfMemory;
        // The callback can use the tail before it fails, reports absence or returns a short row.
        out[out.len - 1] = 42;
        if (self.interrupt) {
            self.interrupt = false;
            @memcpy(out[0..7], "partial");
            return error.Storage;
        }
        const row = try self.store.load(self.store.context, job, out) orelse return null;
        if (row.token == 1) self.run("load", "printf loaded", "loaded") catch return error.Storage;
        return row;
    }

    fn save(ctx: *anyopaque, proposal: Store.Proposal) Store.Error!Store.Exchange {
        const self: *Nested = @ptrCast(@alignCast(ctx));
        if (proposal.expected == null)
            self.run("save", "printf saved", "saved") catch return error.Storage;
        return self.store.compare_exchange(self.store.context, proposal);
    }

    fn effect(ctx: *anyopaque, io: std.Io, epoch: u32, r: M.Request, out: []u8) M.Error!M.Reply {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        // The worker sees the whole reply buffer, not just the bytes it will return.
        if (!std.mem.allEqual(u8, out, 0)) return error.Invalid;
        const reply = try Worker.execute(ctx, io, epoch, r, out);
        if (r.op == .read) if (worker.nested) |nested| {
            worker.nested = null;
            nested.run("replace", "printf X > /w/log; cat /w/log", "X") catch return error.Invalid;
        };
        return reply;
    }
};

fn liveShell(init: std.process.Init) !void {
    var worker = Worker{};
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .mount = .{ .binding = original, .worker = worker.adapter(), .grants = writer },
    });
    defer os.deinit();
    const reader = try os.scope(.{ .mount = .{ .read = true, .max_bytes = 16 } });
    try fails(error.Denied, reader.sh.exec(.{ .source = "cat /w/log; printf X >> /w/log" }));
    var skipped = try os.sh.exec(.{ .source = "false && cat /w/log" });
    defer skipped.deinit();
    try expect(worker.epoch == 0);
    worker.view = os;
    var result = try os.sh.exec(.{
        .source = "printf P >> p; x=B; printf %s \"$x\" | cat >> /w/log; cat /w/log p",
    });
    defer result.deinit();
    try equal("ABP", result.stdout);
    try expect(worker.epoch == 1);
    try expect(worker.used == 2);
    worker.lose = true;
    try fails(error.Unavailable, os.sh.exec(.{ .source = "printf C >> /w/log; printf D >> /w/log" }));
    try equal("ABC", worker.file.slice());
    try expect(worker.used == 3);
}

fn namespace(init: std.process.Init) !void {
    var worker = Worker{};
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .mount = .{ .binding = original, .worker = worker.adapter(), .grants = directory },
    });
    defer os.deinit();
    const plain = try os.scope(.{ .mount = writer });
    try fails(error.Denied, plain.scope(.{ .mount = directory }));
    try fails(error.Denied, plain.sh.exec(.{ .source = "printf X >> /w/log; ls /w" }));
    try fails(error.Denied, plain.sh.exec(.{ .source = "cat /w/log; rm -f /w/log" }));
    try fails(error.Unsupported, os.sh.exec(.{ .source = "ls /w > out" }));
    try expect(worker.epoch == 0);
    const small = try os.scope(.{ .mount = .{ .list = true, .read = true, .max_bytes = 3 } });
    try fails(error.Limit, small.sh.exec(.{ .source = "ls /w" }));
    const session = try os.mount();
    var buf: [16]u8 = undefined;
    const original_revision = (try session.execute(read, &buf)).revision;
    try worker.peer('B');
    try fails(error.Conflict, session.execute(.{
        .id = "stale",
        .op = .remove,
        .path = "/w/log",
        .expected_revision = original_revision,
    }, &buf));
    var result = try os.sh.exec(.{
        .source = "ls /w; cat /w/log; rm -f /w/log && rm -f /w/log; ls /w; printf C",
    });
    defer result.deinit();
    try equal("log\nABC", result.stdout);
    try expect(!worker.present);
    try expect(worker.file.revision == original_revision + 2);
    const current = try os.mount();
    try fails(error.NotFound, current.execute(.{
        .id = "replace",
        .op = .replace,
        .path = "/w/log",
        .expected_revision = worker.file.revision,
    }, &buf));
}

fn probe(ctx: *sdk.kernel.Context) sdk.kernel.Action {
    if (ctx.reply) |reply| return switch (reply) {
        .ok => .{ .exit = 0 },
        .denied => .{ .exit = 1 },
        else => .fail,
    };
    return .{ .file = .{ .id = 1, .kind = .write, .path = ctx.args[0], .data = "X" } };
}

fn isolation(os: sdk.Os) !void {
    var branch = try os.fork();
    defer branch.deinit();
    const child = try branch.scope(.{});
    try fails(error.Denied, child.mount());
    try fails(error.Denied, child.scope(.{ .mount = writer }));
    try fails(error.Limit, child.scope(.{ .limits = .{ .output_bytes = 43 } }));
    const jobs = try os.scope(.{ .programs = &.{"probe"} });
    try fails(error.Denied, jobs.mount());
    try fails(error.Denied, jobs.scope(.{ .mount = writer }));
    for ([_][]const u8{ "/tmp/log", "/w/log", "/tmp/../w/log" }, [_]u8{ 0, 1, 1 }) |path, code| {
        var result = try os.command.exec(.{ .name = "probe", .args = &.{path} });
        defer result.deinit();
        try expect(result.code == code);
    }
}

fn restrictions(os: sdk.Os) !void {
    const none = try os.scope(.{ .programs = &.{} });
    try fails(error.Denied, none.mount());
    const reader = try os.scope(.{ .mount = .{ .read = true, .max_bytes = 3 } });
    try fails(error.Denied, reader.scope(.{ .mount = writer }));
    try fails(error.Limit, reader.scope(.{ .mount = .{ .max_bytes = 4 } }));
    const session = try (try reader.scope(.{})).mount();
    var buf: [16]u8 = undefined;
    try fails(error.Denied, session.execute(initial, &buf));
    try equal("ABC", (try session.execute(read, &buf)).bytes);
    var invalid = read;
    invalid.path = "/w/../work/log";
    try fails(error.Invalid, session.execute(invalid, &buf));
    invalid.path = "/work/log";
    try fails(error.Denied, session.execute(invalid, &buf));
    const small = try reader.scope(.{ .mount = .{ .read = true, .max_bytes = 2 } });
    try fails(error.Limit, (try small.mount()).execute(read, &buf));
}

fn creations(init: std.process.Init) !void {
    var worker = Worker{ .file = .{ .revision = 0, .len = 0 } };
    var adapter = worker.adapter();
    adapter.supports_create = false;
    var legacy = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .mount = .{ .binding = original, .worker = adapter, .grants = writer },
    });
    defer legacy.deinit();
    var out: [16]u8 = undefined;
    const create: M.Request = .{ .id = "new", .path = "/w/log", .op = .create };
    try fails(error.Unsupported, (try legacy.mount()).execute(create, &out));
    try expect(worker.used == 0);
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .mount = .{ .binding = original, .worker = worker.adapter(), .grants = writer },
    });
    defer os.deinit();
    const first = try os.mount();
    var invalid = create;
    invalid.expected_revision = 1;
    try fails(error.Invalid, first.execute(invalid, &out));
    worker.lose = true;
    try fails(error.Unavailable, first.execute(create, &out));
    worker.lose = false;
    const next = try os.mount();
    var other = create;
    other.id = "other";
    other.bytes = "A";
    try fails(error.Conflict, next.execute(other, &out));
    try worker.peer('B');
    const receipt = try next.execute(create, &out);
    try equal("", receipt.bytes);
    try expect(receipt.revision == 1);
    try equal("B", worker.file.slice());
    try expect(worker.file.revision == 2);

    var raced = Worker{ .file = .{ .revision = 0, .len = 0 } };
    var peer_os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .mount = .{ .binding = original, .worker = raced.adapter(), .grants = writer },
    });
    defer peer_os.deinit();
    const before = try peer_os.mount();
    try fails(error.NotFound, before.execute(read, &out));
    raced.delayed = true;
    try fails(error.Conflict, before.execute(other, &out));
    const recovered = try peer_os.mount();
    try fails(error.NotFound, recovered.execute(read, &out));
    try fails(error.Conflict, recovered.execute(other, &out));
    const now: M.Request = .{ .id = "now", .op = .read, .path = "/w/log" };
    try equal("B", (try recovered.execute(now, &out)).bytes);
    try equal("B", raced.file.slice());
    try expect(raced.file.revision == 1);
}

// Place a peer before lookup, during the blob wait or after commit. Lose each delivery prefix.
fn schedules(init: std.process.Init) !void {
    for (0..3) |peer_at| for (0..3) |cut| {
        var worker = Worker{};
        var os = try sdk.Os.createLite(init.gpa, init.io, .{
            .programs = &.{sdk.fs()},
            .mount = .{ .binding = original, .worker = worker.adapter(), .grants = writer },
        });
        defer os.deinit();
        const first = try os.mount();
        if (peer_at == 0) try worker.peer('B');
        worker.delayed = peer_at == 1;
        const requests = [_]M.Request{
            .{ .id = "c", .op = .append, .bytes = "C", .path = "/w/log" },
            .{ .id = "d", .op = .append, .bytes = "D", .path = "/w/log" },
        };
        var a: [16]u8 = undefined;
        var b: [16]u8 = undefined;
        const buffers = [_][]u8{ &a, &b };
        var replies: [2]M.Reply = undefined;
        try first.bulk(requests[0..cut], buffers[0..cut], replies[0..cut]);
        if (peer_at == 2) try worker.peer('B');
        try (try os.mount()).bulk(&requests, &buffers, &replies);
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

    fn deliver(self: File, out: []u8) M.Error!M.Reply {
        if (self.len > out.len) return error.Limit;
        @memcpy(out[0..self.len], self.slice());
        return .{ .bytes = out[0..self.len], .revision = self.revision };
    }
};

const Entry = struct {
    request: M.Request,
    id: [64]u8 = undefined,
    bytes: [16]u8 = undefined,
    result: M.Error!File,
    saved: bool = true,
};
const Worker = struct {
    view: ?sdk.Os = null,
    nested: ?*Nested = null,
    lose: bool = false,
    actual: M.Binding = original,
    transaction_binding: bool = true,
    rebind_on_return: bool = false,
    epoch: u32 = 0,
    grants: M.Grants = .{ .max_bytes = 16 },
    file: File = .{},
    present: bool = true,
    journal: [16]Entry = undefined,
    calls: u32 = 0,
    used: u32 = 0,
    delayed: bool = false,

    fn adapter(self: *Worker) M.Worker {
        return .{
            .context = self,
            .binding = binding,
            .claim = claim,
            .execute = execute,
            .supports_create = true,
        };
    }

    fn binding(ctx: *anyopaque) M.Binding {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        return self.actual;
    }

    fn claim(ctx: *anyopaque, _: std.Io, expected: M.Binding, grants: M.Grants) M.Error!u32 {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        if (!expected.matches(self.actual)) return error.Denied;
        if (self.epoch == std.math.maxInt(u32)) return error.Limit;
        self.grants = try directory.narrow(grants);
        self.epoch += 1;
        return self.epoch;
    }

    fn peer(self: *Worker, byte: u8) !void {
        if (self.file.len == self.file.data.len) return error.Limit;
        self.file.data[self.file.len] = byte;
        self.file.len += 1;
        self.file.revision += 1;
    }

    fn execute(ctx: *anyopaque, _: std.Io, epoch: u32, r: M.Request, out: []u8) M.Error!M.Reply {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        const listing = r.op == .list;
        const mutation = r.op != .read and !listing;
        if (!self.grants.read or (mutation and !self.grants.write)) return error.Denied;
        if (listing and !self.grants.list) return error.Denied;
        if (r.op == .remove and !self.grants.remove) return error.Denied;
        if (!std.mem.eql(u8, r.path, if (listing) "/w" else "/w/log")) return error.NotFound;
        if (self.view) |os| {
            // A worker may enter the same owner while the shell waits.
            var buf: [16]u8 = undefined;
            const p = os.fs.readFile(.{ .path = "p", .buffer = &buf }) catch return error.Invalid;
            if (!std.mem.eql(u8, p, "P")) return error.Invalid;
        }
        for (0..2) |_| {
            const observed = self.file;
            if (self.delayed) {
                self.delayed = false;
                try self.peer('B');
            }
            const prior = for (self.journal[0..self.used]) |entry| {
                if (std.mem.eql(u8, entry.request.id, r.id)) break entry;
            } else null;
            const record: M.recovery.Record = if (prior) |p|
                (if (p.saved) .saved else .intent)
            else
                .vacant;
            const exact = if (prior) |p| p.request.op == r.op and
                std.mem.eql(u8, p.request.bytes, r.bytes) and
                p.request.expected_revision == r.expected_revision else false;
            switch (M.recovery.decide(
                self.transaction_binding,
                epoch == self.epoch,
                exact,
                record,
                (r.expected_revision orelse observed.revision) == self.file.revision,
                switch (r.op) {
                    .read, .replace, .list, .remove => .replace,
                    .append => .append,
                    .create => .create,
                },
                self.present and self.file.revision != 0,
            )) {
                .reject_binding => return error.Denied,
                .fenced => return error.Fenced,
                .conflict => {
                    if (prior == null and r.op == .create) try self.save(r, error.Conflict);
                    return error.Conflict;
                },
                .uncertain => return error.Uncertain,
                .replay => {
                    if (self.rebind_on_return) self.actual.workspace = "other";
                    return (try prior.?.result).deliver(out);
                },
                .retry => continue,
                .commit => {},
            }
            if (!self.present and (r.op == .remove or r.op == .replace))
                return error.NotFound;
            if (mutation and prior == null) {
                for (self.journal[0..self.used]) |entry| {
                    if (!entry.saved and entry.request.op != .read and entry.request.op != .list) return error.Uncertain;
                }
            }
            if (r.op == .read and (!self.present or observed.revision == 0)) {
                try self.save(r, error.NotFound);
                return error.NotFound;
            }
            var next = observed;
            if (r.op == .replace or r.op == .remove) next.len = 0;
            if (listing) {
                next.len = if (self.present and observed.revision != 0) 4 else 0;
                @memcpy(next.data[0..4], "log\n");
            }
            if (next.len + r.bytes.len > out.len) return error.Limit;
            @memcpy(next.data[next.len..][0..r.bytes.len], r.bytes);
            next.len += @intCast(r.bytes.len);
            if (mutation) next.revision += 1;
            try self.save(r, next);
            if (mutation) {
                self.file = next;
                self.present = r.op != .remove;
            }
            if (self.lose) return error.Unavailable;
            return next.deliver(out);
        }
        return error.Conflict;
    }

    fn save(self: *Worker, r: M.Request, result: M.Error!File) M.Error!void {
        if (self.used == self.journal.len) return error.Limit;
        const entry = &self.journal[self.used];
        if (r.id.len > entry.id.len) return error.Limit;
        entry.* = .{ .request = r, .result = result };
        @memcpy(entry.id[0..r.id.len], r.id);
        @memcpy(entry.bytes[0..r.bytes.len], r.bytes);
        entry.request.id = entry.id[0..r.id.len];
        entry.request.bytes = entry.bytes[0..r.bytes.len];
        entry.request.path = if (r.op == .list) "/w" else "/w/log";
        self.used += 1;
    }
};
