//! A simulation of one Brain step across the sandbox boundary (specs/core/009-durability),
//! through the public Zig SDK. Each seed picks a JavaScript, shell or Python cell and a kill:
//! between checkpoint and journal commit, before dispatch, after send, after reply or after
//! apply. A kill drops the Brain's sandbox and cell. The journal and the Hand's receipts
//! survive, and a fresh owner resumes from the journal. Two more seeds kill a stored apply
//! after it returns and during its store commit.
//!
//! Every schedule must end as the model says:
//! - The Hand runs the operation once, and a resumed wait names the same operation ID (D1).
//! - A stored apply that returned `committed` survives the kill with both files (D2).
//! - A stored apply killed during its commit leaves both files or neither (D3).
//! - The result keeps the Brain's edit made after the Hand's base, and the Hand's files (D4).
//!
//! Usage: durability_sim <first seed> <count> [--trace]
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Sandbox = sdk.Sandbox;
const Cell = sdk.Cell;
const Changes = Sandbox.Files.Changes;
const Allocator = std.mem.Allocator;

const Language = enum { js, sh, py };

/// Where the Brain dies, as a process kill would stop it.
const Cut = enum { checkpoint, dispatch, send, reply, apply, none };

/// The cell schedules, then two stored applies.
const cell_schedules = @typeInfo(Language).@"enum".field_names.len * @typeInfo(Cut).@"enum".field_names.len;
const schedules = cell_schedules + 2;

const Killed = error.Killed;

/// The backend: one file `/main` at "A", revision "A", read-only.
const Pinned = struct {
    const Fs = Sandbox.Filesystem;

    fn read(_: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/main")) return error.NotFound;
        out.writeAll("A") catch return error.Storage;
    }

    fn list(_: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        assert(std.mem.eql(u8, path, "/"));
        try out.add("main", .file);
    }

    fn stat(_: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (std.mem.eql(u8, path, "/main")) return .{ .kind = .file, .size = 1 };
        return error.NotFound;
    }

    fn version(_: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
        out.writeAll("A") catch return error.Storage;
    }

    const backend: Fs.Backend = .{
        .context = null,
        .read = read,
        .write = null,
        .list = list,
        .stat = stat,
        .mkdir = null,
        .remove = null,
        .rename = null,
        .version = version,
    };
    const mounts: []const Fs.Mount = &.{.{ .path = "/repo", .backend = backend }};
};

/// The Brain's durable record. Its arena outlives every owner of one seed.
const Journal = struct {
    arena: Allocator,
    checkpoint: ?[]const u8 = null,
    operation: []const u8 = "",
    call: u32 = 0,
    base: Changes = .{},
    reply: ?Changes = null,
    done: ?[]const u8 = null,
};

/// The Hand's receipts by operation ID, and its effects. Both survive a Brain's kill.
const Hand = struct {
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    receipts: std.StringArrayHashMapUnmanaged(Changes) = .empty,
    runs: u32 = 0,

    /// The Hand starts from `base` and writes two files. A repeated ID returns its receipt.
    fn execute(hand: *Hand, operation: []const u8, base: Changes) !Changes {
        if (hand.receipts.get(operation)) |saved| return saved;
        hand.runs += 1;
        var box = try Sandbox.create(hand.gpa, hand.io, .{
            .tools = &.{sdk.fs(.{ .mounts = Pinned.mounts })},
            .cwd = "/repo",
        });
        defer box.deinit();
        const start = try box.fs.changes(hand.arena, "/repo");
        const took = try box.fs.apply(hand.arena, "/repo", .{ .changes = base, .base = start });
        if (took.status != .committed) return error.HandConflict;
        _ = try box.fs.writeFile(.{ .path = "r1", .data = "1" });
        _ = try box.fs.writeFile(.{ .path = "r2", .data = "2" });
        const changes = try box.fs.changes(hand.arena, "/repo");
        try hand.receipts.put(hand.arena, try hand.arena.dupe(u8, operation), changes);
        return changes;
    }
};

const Totals = struct {
    cuts: [@typeInfo(Cut).@"enum".field_names.len]u32 = @splat(0),
    languages: [@typeInfo(Language).@"enum".field_names.len]u32 = @splat(0),
    resumed: u32 = 0,
    redelivered: u32 = 0,
    stored: [2]u32 = @splat(0),
};

const Sim = struct {
    gpa: Allocator,
    io: std.Io,
    trace: bool,
    language: Language,
    journal: *Journal,
    hand: *Hand,
    totals: *Totals,

    fn note(sim: *const Sim, comptime fmt: []const u8, args: anytype) void {
        if (sim.trace) std.debug.print("  " ++ fmt ++ "\n", args);
    }

    fn source(sim: *const Sim) []const u8 {
        return switch (sim.language) {
            .js =>
            \\await tools.fs.writeFile('notes', 'brain')
            \\const r = await tools.hand.run('build')
            \\const read = (path) => tools.fs.readFile(path, 'utf8')
            \\return [r, await read('r1'), await read('r2'), await read('notes')].join(',')
            ,
            .sh => "echo brain > notes; hand build; cat r1 r2 notes",
            .py =>
            \\open('notes', 'w').write('brain')
            \\r = tools.hand('build')
            \\print(r + open('r1').read() + open('r2').read() + open('notes').read())
            ,
        };
    }

    // The Hand's answer, in the form each language's call takes.
    fn answer(sim: *const Sim) []const u8 {
        return switch (sim.language) {
            .js, .py => "\"ok\"",
            .sh => "{\"status\":0,\"stdout\":\"ok\\n\"}",
        };
    }

    fn expected(sim: *const Sim) []const u8 {
        return switch (sim.language) {
            .js => "\"ok,1,2,brain\"",
            .sh => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"ok\\n12brain\\n\"}",
            .py => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"ok12brain\\n\"}",
        };
    }

    fn spawn(sim: *const Sim, box: *Sandbox) !Cell {
        return switch (sim.language) {
            .js => box.js.spawn(sim.source(), .{ .id = "turn-1" }),
            .sh => box.sh.spawn(sim.source(), .{ .id = "turn-1" }),
            .py => box.py.spawn(sim.source(), .{ .id = "turn-1" }),
        };
    }

    fn restore(sim: *const Sim, box: *Sandbox, bytes: []const u8, replies: []const Cell.Delivery) !Cell {
        return switch (sim.language) {
            .js => box.js.restoreCheckpoint(bytes, replies),
            .sh => box.sh.restoreCheckpoint(bytes, replies),
            .py => box.py.restoreCheckpoint(bytes, replies),
        };
    }

    /// Applies the Hand's reply against the base the Hand started from.
    fn apply(sim: *const Sim, box: *Sandbox, arena: Allocator, reply: Changes) !void {
        const applied = try box.fs.apply(arena, "/repo", .{ .changes = reply, .base = sim.journal.base });
        if (applied.status == .committed) return;
        sim.note("apply returned {t} over {d} paths", .{ applied.status, applied.paths.len });
        return error.ApplyConflict;
    }

    /// One owner's run from the journal, killed at `cut`.
    fn run(sim: *Sim, cut: Cut) !void {
        const journal = sim.journal;
        var box = try Sandbox.create(sim.gpa, sim.io, .{
            .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = Pinned.mounts }) },
            .cwd = "/repo",
        });
        defer box.deinit();
        var scratch = std.heap.ArenaAllocator.init(sim.gpa);
        defer scratch.deinit();
        var cell = if (journal.checkpoint) |bytes| blk: {
            sim.totals.resumed += 1;
            break :blk try sim.restore(&box, bytes, &.{});
        } else blk: {
            // The base precedes the cell's own edit, which the apply must keep.
            journal.base = try box.fs.changes(journal.arena, "/repo");
            break :blk try sim.spawn(&box);
        };
        defer cell.deinit();
        if (journal.reply == null) {
            const wait = (try cell.next()) orelse return error.NoWait;
            if (wait.pending.len != 1) return error.WrongWait;
            const call = wait.pending[0];
            if (journal.checkpoint == null) {
                const bytes = try cell.checkpoint();
                defer sim.gpa.free(bytes);
                if (cut == .checkpoint) return Killed;
                journal.checkpoint = try journal.arena.dupe(u8, bytes);
                journal.operation = try journal.arena.dupe(u8, call.operation_id);
                journal.call = call.id;
                sim.note("journaled {s} at call {d}", .{ journal.operation, journal.call });
            } else if (!std.mem.eql(u8, call.operation_id, journal.operation)) {
                // D1: a restored wait names the operation the journal recorded.
                sim.note("resumed wait names {s}, journal holds {s}", .{ call.operation_id, journal.operation });
                return error.OperationMoved;
            }
            if (cut == .dispatch) return Killed;
            const reply = try sim.hand.execute(journal.operation, journal.base);
            if (cut == .send) return Killed;
            journal.reply = reply;
            if (cut == .reply) return Killed;
            try sim.apply(&box, scratch.allocator(), reply);
            if (cut == .apply) return Killed;
        } else {
            // The restored cell waits again. The saved reply's edits land before its answer.
            sim.totals.redelivered += 1;
            try sim.apply(&box, scratch.allocator(), journal.reply.?);
        }
        if (cell.state().pending.len != 0) try cell.resolve(.{ .id = journal.call, .value = sim.answer() });
        while (try cell.next()) |_| return error.ExtraWait;
        const value = cell.state().value orelse return error.NoValue;
        journal.done = try journal.arena.dupe(u8, value);
    }
};

fn cells(sim: *Sim, cut: Cut) !void {
    sim.run(cut) catch |err| switch (err) {
        error.Killed => {
            sim.note("killed at {t}", .{cut});
            try sim.run(.none);
        },
        else => return err,
    };
    const done = sim.journal.done orelse return error.NotDone;
    if (!std.mem.eql(u8, done, sim.expected())) {
        sim.note("result {s}", .{done});
        return error.WrongResult;
    }
    // D1: one effect, whatever the kill.
    if (sim.hand.runs != 1) {
        sim.note("the Hand ran {d} times", .{sim.hand.runs});
        return error.DuplicateDispatch;
    }
}

/// A store that refuses every head swap after `allowed`, as a kill during a commit would.
const Gate = struct {
    inner: *sdk.stores.Store,
    allowed: u32 = std.math.maxInt(u32),
    swaps: u32 = 0,

    const vtable: sdk.stores.Store.VTable = .{
        .load = load,
        .readBlock = readBlock,
        .writeBlocks = writeBlocks,
        .compareExchange = compareExchange,
        .close = close,
    };

    fn of(ctx: *anyopaque) *Gate {
        return @ptrCast(@alignCast(ctx));
    }

    fn store(self: *Gate) sdk.stores.Store {
        return .{ .context = self, .key = self.inner.key, .vtable = &vtable };
    }

    fn load(ctx: *anyopaque, a: Allocator, id: []const u8) sdk.stores.Error!?sdk.stores.Store.Head {
        const inner = of(ctx).inner;
        return inner.vtable.load(inner.context, a, id);
    }

    fn readBlock(ctx: *anyopaque, a: Allocator, id: []const u8, key: sdk.stores.Digest) sdk.stores.Error![]const u8 {
        const inner = of(ctx).inner;
        return inner.vtable.readBlock(inner.context, a, id, key);
    }

    fn writeBlocks(ctx: *anyopaque, id: []const u8, blocks: []const sdk.stores.Block) sdk.stores.Error!void {
        const inner = of(ctx).inner;
        return inner.vtable.writeBlocks(inner.context, id, blocks);
    }

    fn compareExchange(
        ctx: *anyopaque,
        id: []const u8,
        token: u64,
        head: []const u8,
        blocks: []const sdk.stores.Block,
    ) sdk.stores.Error!sdk.stores.Store.Exchange {
        const self = of(ctx);
        if (self.swaps >= self.allowed) return error.Storage;
        self.swaps += 1;
        return self.inner.vtable.compareExchange(self.inner.context, id, token, head, blocks);
    }

    fn close(_: *anyopaque) void {}
};

/// A stored apply, killed after it returns (`room` 1) or during its commit (`room` 0).
fn stored(sim: *Sim, key: [32]u8, room: u32) !void {
    var memory = try sdk.stores.memoryWithKey(sim.gpa, key);
    defer memory.deinit();
    var gate: Gate = .{ .inner = &memory };
    var store = gate.store();
    const tools: []const Sandbox.Tool = &.{sdk.fs(.{ .mounts = Pinned.mounts })};
    var scratch = std.heap.ArenaAllocator.init(sim.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const committed = owner: {
        var box = try Sandbox.create(sim.gpa, sim.io, .{ .store = &store, .tools = tools });
        defer box.deinit();
        const base = try box.fs.changes(arena, "/repo");
        const changes = try sim.hand.execute("store/1", base);
        // One swap commits the whole apply. A store that refuses the swap kills the commit.
        gate.allowed = gate.swaps + room;
        const result = box.fs.apply(arena, "/repo", .{ .changes = changes, .base = base });
        if (result) |applied| {
            if (applied.status != .committed) return error.ApplyConflict;
            break :owner true;
        } else |err| {
            if (err != error.Storage) return err;
            break :owner false;
        }
    };
    gate.allowed = std.math.maxInt(u32);
    var next = try Sandbox.restore(sim.gpa, sim.io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    var buffer: [8]u8 = undefined;
    const r1 = if (next.fs.readFile(.{ .path = "/repo/r1", .buffer = &buffer })) |_| true else |_| false;
    const r2 = if (next.fs.readFile(.{ .path = "/repo/r2", .buffer = &buffer })) |_| true else |_| false;
    sim.note("stored apply {s}: r1 {}, r2 {}", .{ if (committed) "committed" else "killed", r1, r2 });
    // D3: the restored files hold both results or neither.
    if (r1 != r2) return error.HalfApplied;
    // D2: an apply that returned `committed` is durable.
    if (committed and !r1) return error.EarlyAcknowledgment;
    if (!committed and r1) return error.UnreportedCommit;
    sim.totals.stored[@intFromBool(committed)] += 1;
}

fn schedule(sim: *Sim, seed: u64, key: [32]u8) !void {
    const index = seed % schedules;
    if (index >= cell_schedules) return stored(sim, key, @intCast(index - cell_schedules));
    const cuts = @typeInfo(Cut).@"enum".field_names.len;
    sim.language = @fromBackingInt(@intCast(index / cuts));
    const cut: Cut = @fromBackingInt(@intCast(index % cuts));
    sim.totals.cuts[@backingInt(cut)] += 1;
    sim.totals.languages[@backingInt(sim.language)] += 1;
    sim.note("{t} killed at {t}", .{ sim.language, cut });
    return cells(sim, cut);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: durability_sim <first seed> <count> [--trace]\n", .{});
        std.process.exit(2);
    }
    const first = try std.fmt.parseInt(u64, args[1], 10);
    const count = try std.fmt.parseInt(u64, args[2], 10);
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = safe.allocator();
    var totals: Totals = .{};
    for (first..first + count) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var key: [32]u8 = undefined;
        prng.random().bytes(&key);
        var records = std.heap.ArenaAllocator.init(gpa);
        defer records.deinit();
        var journal: Journal = .{ .arena = records.allocator() };
        var hand: Hand = .{ .gpa = gpa, .io = init.io, .arena = records.allocator() };
        var sim: Sim = .{
            .gpa = gpa,
            .io = init.io,
            .trace = trace,
            .language = .js,
            .journal = &journal,
            .hand = &hand,
            .totals = &totals,
        };
        if (trace) std.debug.print("seed {d}\n", .{seed});
        schedule(&sim, seed, key) catch |err| {
            std.debug.print("durability sim: seed {d} failed with {t}. Replay: zig build sim-durability -Dseed={d}\n", .{ seed, err, seed });
            std.process.exit(1);
        };
    }
    // Every owner of every seed freed what it allocated.
    if (safe.deinit() != 0) {
        std.debug.print("durability sim: a seed leaked\n", .{});
        std.process.exit(1);
    }
    const t = totals;
    std.debug.print("durability sim: {d} seeds from {d}: js {d}, sh {d}, py {d}; killed at checkpoint {d}, " ++
        "dispatch {d}, send {d}, reply {d}, apply {d}, uncut {d}; {d} resumed, {d} replies redelivered; " ++
        "stored applies killed {d}, committed {d}\n", .{
        count,       first,     t.languages[0], t.languages[1], t.languages[2], t.cuts[0],     t.cuts[1],
        t.cuts[2],   t.cuts[3], t.cuts[4],      t.cuts[5],      t.resumed,      t.redelivered, t.stored[0],
        t.stored[1],
    });
}
