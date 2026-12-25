//! A simulation of Brain steps across the runtime boundary (specs/core/009-durability),
//! through the public Zig SDK. Each cell seed picks a JavaScript, shell or Python cell that
//! waits on two Hand calls, kept in memory or in a store, a step and a kill at that step.
//! A fourth Brain makes its Hand calls and file calls synchronously, so each wait is a
//! blocked call inside the module's first run. Each kill falls:
//! between checkpoint and journal commit, before dispatch, after send, after reply, after
//! apply, or after resolve and before the journal records the next step. A kill drops the
//! Brain's runtime and cell. The journal, the store and the Hand's receipts survive, and a
//! fresh owner resumes from the journal. Fourteen more seeds kill a stored apply after it
//! returns and during its store commit, restore a raw snapshot, resume a nested child's call
//! beside an action's calls, and replay a run's answers with and without its ID. For shell and
//! Python they kill a stored script's commit at its wait, kill an `exec` between slices, and
//! run a script on an owner a takeover fenced. Two more block a synchronous Node read on a
//! lazy mount and kill the Brain at that wait, and hold an earlier call's answer while a
//! synchronous call blocks. A last one kills the Brain after a backend write's send and
//! before its reply, then replays the journaled answers, which sends the write again.
//!
//! Every schedule must end as the model says:
//! - The Hand runs each operation once. It keys receipts on the operation ID the resumed call
//!   carries, and a receipt answers only the request that made it (D1).
//! - A stored apply that returned `committed` survives the kill with both files, and a stored
//!   Brain resumes its journaled checkpoint after that apply, only once it repeats (D2).
//! - A stored apply killed during its commit leaves both files or neither, and so does a
//!   script killed during its commit or between slices (D3).
//! - A stored script's wait or result that reached the Brain is durable with the script's
//!   edits (D2), and a fenced owner's script commits nothing (D1).
//! - The result keeps the Brain's edit made after the Hand's base, and lands the Hand's
//!   edits, the deletion of a directory it made again included (D4).
//! - A blocked synchronous call resumes with the journaled answer and never reaches its Hand
//!   or backend twice (D1). Its checkpoint resumes the call where it blocked, and a cell that
//!   holds another call's answer refuses a checkpoint (D2).
//! - A backend write sent again after a replay carries the operation ID it first carried, so
//!   the backend's receipt answers it and the write applies once (D1).
//!
//! Usage: durability_sim <first seed> <count> [--trace]
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Runtime = sdk.Runtime;
const Cell = sdk.Cell;
const Changes = Runtime.Files.Changes;
const Allocator = std.mem.Allocator;

/// `sync` is JavaScript whose Hand and file calls are synchronous.
const Language = enum { js, sh, py, sync };

/// Where the Brain dies, as a process kill would stop it.
const Cut = enum { checkpoint, dispatch, send, reply, apply, resolve, none };

/// Where the Brain keeps its files: in memory, which a checkpoint carries, or in a store.
const Keep = enum { memory, stored };

/// Each Brain the cell schedules cover.
const Brain = struct { language: Language, keep: Keep };
const brains = [_]Brain{
    .{ .language = .js, .keep = .memory },
    .{ .language = .sh, .keep = .memory },
    .{ .language = .py, .keep = .memory },
    .{ .language = .js, .keep = .stored },
    .{ .language = .sh, .keep = .stored },
    .{ .language = .py, .keep = .stored },
    .{ .language = .sync, .keep = .memory },
    .{ .language = .sync, .keep = .stored },
};

/// The schedules after the cell schedules.
const Extra = enum {
    stored_killed,
    stored_committed,
    raw,
    nested,
    replay_named,
    replay_unnamed,
    sh_wait_killed,
    sh_wait_committed,
    py_wait_killed,
    py_wait_committed,
    sh_slice_killed,
    py_slice_killed,
    sh_stale,
    py_stale,
    sync_load,
    sync_held,
    lost_reply,
};

/// Each cell waits on one Hand call per step.
const steps = 2;
const languages = @typeInfo(Language).@"enum".field_names.len;
const keeps = @typeInfo(Keep).@"enum".field_names.len;
const cuts = @typeInfo(Cut).@"enum".field_names.len;
const cell_schedules = brains.len * steps * cuts;
const schedules = cell_schedules + @typeInfo(Extra).@"enum".field_names.len;

const Killed = error.Killed;

/// A synchronous `hand` tool. It answers `status` at once and leaves `run` to its host, so a
/// manual cell's `tools.hand.run(...)` blocks until the host answers it.
const hand_tool = sdk.tool(.{
    .name = "hand",
    .sync = true,
    .actions = &.{.{ .name = "status", .run = handStatus }},
});

fn handStatus(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "\"up\"" };
}

/// The backend at revision "A", read-only: `/main` at "A", and `/d` holding `keep` at "K".
const Pinned = struct {
    const Fs = Runtime.Filesystem;

    fn read(_: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        const data = if (std.mem.eql(u8, path, "/main"))
            "A"
        else if (std.mem.eql(u8, path, "/d/keep")) "K" else return error.NotFound;
        out.writeAll(data) catch return error.Storage;
    }

    fn list(_: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        if (std.mem.eql(u8, path, "/d")) return out.add("keep", .file);
        if (!std.mem.eql(u8, path, "/")) return error.NotFound;
        try out.add("main", .file);
        try out.add("d", .directory);
    }

    fn stat(_: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/d")) return .{ .kind = .directory };
        if (std.mem.eql(u8, path, "/main") or std.mem.eql(u8, path, "/d/keep"))
            return .{ .kind = .file, .size = 1 };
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

/// One journaled step: the checkpoint at its wait, the call and the Hand's reply.
const Step = struct {
    checkpoint: []const u8,
    operation: []const u8,
    call: u32,
    reply: ?Changes = null,
    /// Set once an apply of the reply returned `committed`, which a stored Brain keeps.
    applied: bool = false,
};

/// The Brain's durable record. Its arena outlives every owner of one seed.
const Journal = struct {
    arena: Allocator,
    /// The files before the cell's own edit, which every Hand starts from.
    base: ?Changes = null,
    steps: [steps]Step = undefined,
    count: u32 = 0,
    /// Set once a stored Brain's runtime exists, so a later owner restores it.
    created: bool = false,
    done: ?[]const u8 = null,
};

/// A Hand's receipt: the request that made it and the edits it returned.
const Receipt = struct { request: []const u8, changes: Changes };

/// The Hand's receipts by operation ID, and its effects. Both survive a Brain's kill.
const Hand = struct {
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    receipts: std.StringArrayHashMapUnmanaged(Receipt) = .empty,
    runs: u32 = 0,

    /// The Hand starts from `base` and edits files. A repeated ID returns its receipt, and a
    /// receipt made by another request means two operations shared an ID.
    fn execute(hand: *Hand, operation: []const u8, request: []const u8, base: Changes) !Changes {
        if (operation.len == 0) return error.Unnamed;
        if (hand.receipts.get(operation)) |saved| {
            if (!std.mem.eql(u8, saved.request, request)) return error.Collision;
            return saved.changes;
        }
        hand.runs += 1;
        var box = try Runtime.create(hand.gpa, hand.io, .{
            .tools = &.{sdk.fs(.{ .mounts = Pinned.mounts })},
            .cwd = "/repo",
        });
        defer box.deinit();
        const start = try box.fs.changes(hand.arena, "/repo");
        const took = try box.fs.apply(hand.arena, "/repo", .{ .changes = base, .base = start });
        if (took.status != .committed) return error.HandConflict;
        if (std.mem.eql(u8, request, "build")) {
            // `rm -r d; mkdir d; echo n > d/n` deletes the backend's `d/keep`.
            _ = try box.fs.writeFile(.{ .path = "r1", .data = "1" });
            try box.fs.rm(.{ .path = "d", .recursive = true });
            try box.fs.mkdir(.{ .path = "d" });
            _ = try box.fs.writeFile(.{ .path = "d/n", .data = "n" });
        } else _ = try box.fs.writeFile(.{ .path = "r2", .data = "2" });
        const changes = try box.fs.changes(hand.arena, "/repo");
        const receipt: Receipt = .{ .request = try hand.arena.dupe(u8, request), .changes = changes };
        try hand.receipts.put(hand.arena, try hand.arena.dupe(u8, operation), receipt);
        return changes;
    }
};

const Totals = struct {
    cuts: [cuts]u32 = @splat(0),
    languages: [languages]u32 = @splat(0),
    keeps: [keeps]u32 = @splat(0),
    resumed: u32 = 0,
    redelivered: u32 = 0,
    landed: u32 = 0,
    stored: [2]u32 = @splat(0),
    /// Script waits killed during their commit, and those that reached the Brain.
    scripts: [2]u32 = @splat(0),
    slices: u32 = 0,
    fenced: u32 = 0,
    /// Schedules that block a synchronous call outside the cell schedules.
    blocked: u32 = 0,
    extras: u32 = 0,
};

const Sim = struct {
    gpa: Allocator,
    io: std.Io,
    trace: bool,
    language: Language = .js,
    keep: Keep = .memory,
    store: ?*sdk.stores.Store = null,
    journal: *Journal,
    hand: *Hand,
    totals: *Totals,

    fn note(sim: *const Sim, comptime fmt: []const u8, args: anytype) void {
        if (sim.trace) std.debug.print("  " ++ fmt ++ "\n", args);
    }

    fn source(sim: *const Sim) []const u8 {
        return switch (sim.language) {
            .js =>
            \\await tools.fs.writeFile('/repo/notes', 'brain')
            \\await tools.fs.appendFile('/work/log', 'w')
            \\const a = await tools.hand.run('build')
            \\const b = await tools.hand.run('test')
            \\const read = (path) => tools.fs.readFile('/repo/' + path, 'utf8')
            \\const log = await tools.fs.readFile('/work/log', 'utf8')
            \\return [a, b, await read('r1'), await read('r2'), await read('notes'), await read('d/n'), log].join(',')
            ,
            // The append to the private /work tree commits at the first wait, and a resumed
            // script never repeats it.
            .sh =>
            \\echo brain > /repo/notes; printf w >> /work/log; hand build; hand test
            \\cd /repo; cat r1 r2 notes d/n /work/log
            ,
            .py =>
            \\open('/repo/notes', 'w').write('brain')
            \\open('/work/log', 'a').write('w')
            \\a = tools.hand('build')
            \\b = tools.hand('test')
            \\read = lambda path: open('/repo/' + path).read()
            \\print(a + b + read('r1') + read('r2') + read('notes') + read('d/n') + open('/work/log').read())
            ,
            // No action answers `hand.run`, so each call blocks the module's first run.
            .sync =>
            \\const fs = require('node:fs')
            \\fs.writeFileSync('/repo/notes', 'brain')
            \\fs.appendFileSync('/work/log', 'w')
            \\const a = tools.hand.run('build')
            \\const b = tools.hand.run('test')
            \\const read = (path) => fs.readFileSync('/repo/' + path, 'utf8')
            \\return [a, b, read('r1'), read('r2'), read('notes'), read('d/n'), fs.readFileSync('/work/log', 'utf8')].join(',')
            ,
        };
    }

    // The Hand's answer, in the form each language's call takes.
    fn answer(sim: *const Sim) []const u8 {
        return switch (sim.language) {
            .js, .py, .sync => "\"ok\"",
            .sh => "{\"status\":0,\"stdout\":\"ok\\n\"}",
        };
    }

    /// The result, whose log holds a second `w` when a stored Brain ran the first step again:
    /// it died before journaling the step, and the store kept the step's committed append.
    fn expected(sim: *const Sim, again: bool) []const u8 {
        if (again) return switch (sim.language) {
            .js, .sync => "\"ok,ok,1,2,brain,n,ww\"",
            .sh => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"ok\\nok\\n12brain\\nnww\"}",
            .py => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"okok12brainnww\\n\"}",
        };
        return switch (sim.language) {
            .js, .sync => "\"ok,ok,1,2,brain,n,w\"",
            .sh => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"ok\\nok\\n12brain\\nnw\"}",
            .py => "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"okok12brainnw\\n\"}",
        };
    }

    fn spawn(sim: *const Sim, box: *Runtime) !Cell {
        return switch (sim.language) {
            .js, .sync => box.js.spawn(sim.source(), .{ .id = "turn-1" }),
            .sh => box.sh.spawn(sim.source(), .{ .id = "turn-1" }),
            .py => box.py.spawn(sim.source(), .{ .id = "turn-1" }),
        };
    }

    fn restore(sim: *const Sim, box: *Runtime, bytes: []const u8) !Cell {
        return switch (sim.language) {
            .js, .sync => box.js.restoreCheckpoint(bytes, &.{}),
            .sh => box.sh.restoreCheckpoint(bytes, &.{}),
            .py => box.py.restoreCheckpoint(bytes, &.{}),
        };
    }

    /// A Brain's runtime: fresh in memory, or the stored one a later owner restores.
    fn open(sim: *Sim) !Runtime {
        const plain: []const Runtime.Tool = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = Pinned.mounts }) };
        // The sync Brain's `hand` is a synchronous tool whose `run` no action supplies.
        const blocking: []const Runtime.Tool = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = Pinned.mounts }), hand_tool };
        const tools = if (sim.language == .sync) blocking else plain;
        const store = sim.store orelse return Runtime.create(sim.gpa, sim.io, .{ .tools = tools, .cwd = "/repo" });
        // A store's owner keeps the default working directory, so each source names absolute
        // paths.
        if (sim.journal.created) return Runtime.restore(sim.gpa, sim.io, .{ .store = store, .tools = tools });
        const box = try Runtime.create(sim.gpa, sim.io, .{ .store = store, .tools = tools });
        sim.journal.created = true;
        return box;
    }

    /// Applies the Hand's reply against the base the Hand started from.
    fn apply(sim: *const Sim, box: *Runtime, arena: Allocator, reply: Changes) !void {
        const applied = try box.fs.apply(arena, "/repo", .{ .changes = reply, .base = sim.journal.base.? });
        if (applied.status == .committed) return;
        sim.note("apply returned {t} over {d} paths", .{ applied.status, applied.paths.len });
        return error.ApplyConflict;
    }

    /// A restored stored Brain whose reply already landed steps only after the same apply
    /// repeats. Neither a step nor another apply first may unlock it (D2).
    fn probe(sim: *const Sim, box: *Runtime, arena: Allocator, cell: *Cell, call: u32) !void {
        sim.totals.landed += 1;
        if (cell.resolve(.{ .id = call, .value = sim.answer() })) |_| return error.LandedUnchecked else |err| {
            if (err != error.StaleSnapshot) return err;
        }
        const other = try box.fs.apply(arena, "/repo", .{ .changes = .{}, .base = .{} });
        if (other.status != .committed or other.paths.len != 0) return error.ApplyConflict;
        if (cell.resolve(.{ .id = call, .value = sim.answer() })) |_| return error.LandedUnchecked else |err| {
            if (err != error.StaleSnapshot) return err;
        }
    }

    /// One owner's run from the journal, killed at `cut` in step `at`.
    fn run(sim: *Sim, cut: Cut, at: u32) !void {
        const journal = sim.journal;
        var box = try sim.open();
        defer box.deinit();
        var scratch = std.heap.ArenaAllocator.init(sim.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        // The base precedes the cell's own edit, which the apply must keep.
        if (journal.base == null) journal.base = try box.fs.changes(journal.arena, "/repo");
        var index: u32 = 0;
        var cell = if (journal.count != 0) blk: {
            sim.totals.resumed += 1;
            index = journal.count - 1;
            break :blk try sim.restore(&box, journal.steps[index].checkpoint);
        } else try sim.spawn(&box);
        defer cell.deinit();
        if (journal.count != 0) if (journal.steps[index].reply) |reply| {
            // The restored cell waits again. The saved reply's edits land before its answer.
            const saved = &journal.steps[index];
            sim.totals.redelivered += 1;
            if (sim.keep == .stored and saved.applied) try sim.probe(&box, arena, &cell, saved.call);
            try sim.apply(&box, arena, reply);
            try cell.resolve(.{ .id = saved.call, .value = sim.answer() });
            index += 1;
        };
        while (try cell.next()) |wait| : (index += 1) {
            if (wait.pending.len != 1) return error.WrongWait;
            if (index == steps) return error.ExtraWait;
            const call = wait.pending[0];
            if (index == journal.count) {
                const bytes = try cell.checkpoint();
                defer sim.gpa.free(bytes);
                if (cut == .checkpoint and index == at) return Killed;
                journal.steps[index] = .{
                    .checkpoint = try journal.arena.dupe(u8, bytes),
                    .operation = try journal.arena.dupe(u8, call.operation_id),
                    .call = call.id,
                };
                journal.count += 1;
                sim.note("journaled {s} at call {d}", .{ call.operation_id, call.id });
            }
            try sim.step(&box, arena, &cell, call, index, if (index == at) cut else .none);
        }
        if (index != steps) return error.MissingWait;
        try sim.finish(&box, &cell);
    }

    /// Sends step `index`'s waiting call to the Hand, applies its reply and resolves the call,
    /// killed at `cut`. The Hand keys receipts on the ID the resumed call carries (D1).
    fn step(sim: *Sim, box: *Runtime, arena: Allocator, cell: *Cell, call: sdk.Call, index: u32, cut: Cut) !void {
        const journal = sim.journal;
        assert(index + 1 == journal.count);
        const entry = &journal.steps[index];
        assert(entry.call == call.id);
        if (cut == .dispatch) return Killed;
        const request = if (index == 0) "build" else "test";
        const reply = try sim.hand.execute(call.operation_id, request, journal.base.?);
        if (cut == .send) return Killed;
        entry.reply = reply;
        if (cut == .reply) return Killed;
        try sim.apply(box, arena, reply);
        entry.applied = true;
        if (cut == .apply) return Killed;
        try cell.resolve(.{ .id = call.id, .value = sim.answer() });
        if (cut == .resolve) return Killed;
    }

    fn finish(sim: *Sim, box: *Runtime, cell: *Cell) !void {
        const value = cell.state().value orelse return error.NoValue;
        // D4: the Hand removed `d` before making it again, so the backend's `d/keep` is gone.
        var buffer: [8]u8 = undefined;
        if (box.fs.readFile(.{ .path = "/repo/d/keep", .buffer = &buffer })) |_| {
            return error.DeletionLost;
        } else |err| if (err != error.NotFound) return err;
        sim.journal.done = try sim.journal.arena.dupe(u8, value);
    }
};

fn cells(sim: *Sim, cut: Cut, at: u32) !void {
    var memory = try sdk.stores.memoryWithKey(sim.gpa, @splat(7));
    defer memory.deinit();
    if (sim.keep == .stored) sim.store = &memory;
    defer sim.store = null;
    sim.run(cut, at) catch |err| switch (err) {
        error.Killed => {
            sim.note("killed at {t} in step {d}", .{ cut, at + 1 });
            try sim.run(.none, 0);
        },
        else => return err,
    };
    const done = sim.journal.done orelse return error.NotDone;
    // Any other kill resumes a journaled checkpoint, which never repeats the append.
    const again = sim.keep == .stored and cut == .checkpoint and at == 0;
    if (!std.mem.eql(u8, done, sim.expected(again))) {
        sim.note("result {s}", .{done});
        return error.WrongResult;
    }
    // D1: one effect per operation, whatever the kill.
    if (sim.hand.runs != steps) {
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
    const tools: []const Runtime.Tool = &.{sdk.fs(.{ .mounts = Pinned.mounts })};
    var scratch = std.heap.ArenaAllocator.init(sim.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const committed = owner: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .store = &store, .tools = tools });
        defer box.deinit();
        const base = try box.fs.changes(arena, "/repo");
        const changes = try sim.hand.execute("store/1", "build", base);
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
    var next = try Runtime.restore(sim.gpa, sim.io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    var buffer: [8]u8 = undefined;
    const r1 = if (next.fs.readFile(.{ .path = "/repo/r1", .buffer = &buffer })) |_| true else |_| false;
    const n = if (next.fs.readFile(.{ .path = "/repo/d/n", .buffer = &buffer })) |_| true else |_| false;
    sim.note("stored apply {s}: r1 {}, d/n {}", .{ if (committed) "committed" else "killed", r1, n });
    // D3: the restored files hold both results or neither.
    if (r1 != n) return error.HalfApplied;
    // D2: an apply that returned `committed` is durable.
    if (committed and !r1) return error.EarlyAcknowledgment;
    if (!committed and r1) return error.UnreportedCommit;
    sim.totals.stored[@intFromBool(committed)] += 1;
}

/// A raw snapshot of a run named `turn-1`, killed after send. Its restored call carries no
/// operation ID, so the Brain sends the journaled one again. A fresh ID would reach the Hand
/// as a new operation (D1).
fn raw(sim: *Sim) !void {
    const tools: []const Runtime.Tool = &.{sdk.javascript(.{})};
    const source = "return await tools.hand.run('build')";
    var snapshot: std.Io.Writer.Allocating = .init(sim.gpa);
    defer snapshot.deinit();
    const operation = first: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .id = "turn-1" });
        defer cell.deinit();
        const wait = (try cell.next()) orelse return error.NoWait;
        try cell.snapshot(&snapshot.writer);
        const id = try sim.journal.arena.dupe(u8, wait.pending[0].operation_id);
        _ = try sim.hand.execute(id, "build", .{});
        break :first id;
    };
    var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
    defer box.deinit();
    var cell = try box.js.restore(snapshot.written());
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.NoWait;
    const call = wait.pending[0];
    sim.note("journaled {s}, restored call names \"{s}\"", .{ operation, call.operation_id });
    // A raw restore's call and its call events carry no operation ID, not a fresh one.
    if (call.operation_id.len != 0) sim.note("raw restore named its call", .{});
    for (wait.events) |event| if (event == .call and event.call.operation_id.len != 0)
        return error.RawEventNamed;
    const id = if (call.operation_id.len == 0) operation else call.operation_id;
    _ = try sim.hand.execute(id, "build", .{});
    try cell.resolve(.{ .id = call.id, .value = "\"ok\"" });
    if (try cell.next() != null) return error.ExtraWait;
    if (sim.hand.runs != 1) return error.DuplicateDispatch;
}

/// Each operation ID an `ops` action receives, in arrival order.
const Seen = struct {
    arena: Allocator,
    ids: std.ArrayList(u8) = .empty,
    mutex: std.Io.Mutex = .init,

    fn leaf(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ids.items.len != 0) self.ids.append(self.arena, ',') catch return .{ .message = "OutOfMemory" };
        self.ids.appendSlice(self.arena, call.operation_id) catch return .{ .message = "OutOfMemory" };
        return .{ .value = "1" };
    }

    fn nest(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        _ = try leaf(ctx, io, call);
        _ = call.runtime.invoke(.{ .name = "ops.leaf" }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .{ .message = @errorName(err) },
        };
        return .{ .value = "1" };
    }
};

/// A run whose second call is a nested child's, killed after the child's call reaches the
/// Hand. The restored child's call, the action's calls after it and another run must all keep
/// distinct IDs. A run named `turn-n/2` would issue the child's ID again (D1).
fn nested(sim: *Sim) !void {
    var seen: Seen = .{ .arena = sim.journal.arena };
    const tools: []const Runtime.Tool = &.{
        sdk.javascript(.{}),
        sdk.tool(.{ .name = "ops", .actions = &.{
            .{ .name = "leaf", .run = Seen.leaf, .context = &seen },
            .{ .name = "nest", .run = Seen.nest, .context = &seen },
        } }),
    };
    const source =
        \\await tools.hand.run('a')
        \\await tools.js.exec("await tools.hand.run('b')")
        \\return await tools.ops.nest()
    ;
    const checkpoint = first: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .id = "turn-n" });
        defer cell.deinit();
        const a = ((try cell.next()) orelse return error.NoWait).pending[0];
        _ = try sim.hand.execute(a.operation_id, "a", .{});
        try cell.resolve(.{ .id = a.id, .value = "1" });
        const b = ((try cell.next()) orelse return error.NoWait).pending[0];
        const bytes = try cell.checkpoint();
        defer sim.gpa.free(bytes);
        const kept = try sim.journal.arena.dupe(u8, bytes);
        _ = try sim.hand.execute(b.operation_id, "b", .{});
        break :first kept;
    };
    var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
    defer box.deinit();
    var cell = try box.js.restoreCheckpoint(checkpoint, &.{});
    defer cell.deinit();
    const b = ((try cell.next()) orelse return error.NoWait).pending[0];
    sim.note("resumed child call names {s}", .{b.operation_id});
    _ = try sim.hand.execute(b.operation_id, "b", .{});
    try cell.resolve(.{ .id = b.id, .value = "1" });
    if (try cell.next() != null) return error.ExtraWait;
    if (sim.hand.runs != 2) return error.DuplicateDispatch;
    // The action's call and its own nested call extend the run's third call.
    if (!std.mem.eql(u8, seen.ids.items, "turn-n/3,turn-n/3/1")) {
        sim.note("actions saw {s}", .{seen.ids.items});
        return error.ActionIds;
    }
    var other = box.js.spawn("return await tools.hand.run('slash')", .{ .id = "turn-n/2" }) catch |err| {
        if (err != error.Unsupported) return err;
        return;
    };
    defer other.deinit();
    const slash = ((try other.next()) orelse return error.NoWait).pending[0];
    sim.note("run turn-n/2 issued {s}", .{slash.operation_id});
    _ = try sim.hand.execute(slash.operation_id, "slash", .{});
}

/// A deterministic run waits on its second call after its first was answered, and the Brain
/// journals its answers, then dies after the second call reached the Hand. A replay under the
/// run's ID issues the same ID. A replay without it must refuse, since a fresh ID would reach
/// the Hand as a new operation (D1).
fn replay(sim: *Sim, named: bool) !void {
    const tools: []const Runtime.Tool = &.{sdk.javascript(.{})};
    const source =
        \\const a = await tools.hand.run('one')
        \\return a + await tools.hand.run('two')
    ;
    const deterministic: sdk.Deterministic = .{ .seed = 5, .started_at = 1000 };
    var answers = first: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .id = "turn-r", .deterministic = deterministic });
        defer cell.deinit();
        const one = ((try cell.next()) orelse return error.NoWait).pending[0];
        _ = try sim.hand.execute(one.operation_id, "one", .{});
        try cell.resolve(.{ .id = one.id, .value = "\"a\"" });
        const two = ((try cell.next()) orelse return error.NoWait).pending[0];
        _ = try sim.hand.execute(two.operation_id, "two", .{});
        break :first cell.takeAnswers();
    };
    defer answers.deinit();
    var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
    defer box.deinit();
    const id: ?[]const u8 = if (named) "turn-r" else null;
    var cell = box.js.spawn(source, .{ .id = id, .deterministic = deterministic, .answers = answers.items }) catch |err| {
        if (named or err != error.Diverged) return err;
        return;
    };
    defer cell.deinit();
    const two = ((try cell.next()) orelse return error.NoWait).pending[0];
    sim.note("replayed call names {s}", .{two.operation_id});
    _ = try sim.hand.execute(two.operation_id, "two", .{});
    try cell.resolve(.{ .id = two.id, .value = "\"b\"" });
    if (try cell.next() != null) return error.ExtraWait;
    if (sim.hand.runs != 2) return error.DuplicateDispatch;
    if (!std.mem.eql(u8, cell.state().value orelse "", "\"ab\"")) return error.WrongResult;
}

/// The tools of a stored script's owner. A read-only mount makes `exec` run as a manual cell,
/// which checks the head before each step.
const script_tools: []const Runtime.Tool = &.{ sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = Pinned.mounts }) };
/// Without a mount `exec` runs in slices, so only its commit fences a stale owner.
const plain_tools: []const Runtime.Tool = &.{ sdk.sh(), sdk.python(), sdk.fs(.{}) };

fn exists(box: *Runtime, path: []const u8) !bool {
    var buffer: [8]u8 = undefined;
    _ = box.fs.readFile(.{ .path = path, .buffer = &buffer }) catch |err| {
        if (err == error.NotFound) return false;
        return err;
    };
    return true;
}

fn exec(box: *Runtime, language: Language, source: []const u8) !Runtime.Shell.Result {
    return switch (language) {
        .sh => box.sh.exec(source),
        .py => box.py.exec(source, .{}),
        .js, .sync => unreachable,
    };
}

/// A stored script writes two private files and waits on the Hand. Its commit at the wait is
/// refused (`room` 0, a kill during the commit) or lands (`room` 1), and the owner dies with
/// no checkpoint. A fresh owner holds both files or neither (D3), and both once the wait
/// reached the Brain (D2).
fn scriptWait(sim: *Sim, language: Language, key: [32]u8, room: u32) !void {
    var memory = try sdk.stores.memoryWithKey(sim.gpa, key);
    defer memory.deinit();
    var gate: Gate = .{ .inner = &memory };
    var store = gate.store();
    const exposed = owner: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .store = &store, .tools = script_tools });
        defer box.deinit();
        gate.allowed = gate.swaps + room;
        // The first pass runs at spawn, so its commit can refuse there or at `next`.
        const spawned = switch (language) {
            .sh => box.sh.spawn("printf A > /work/a; printf B > /work/b; hand build", .{ .id = "turn-1" }),
            .py => box.py.spawn(
                \\open('/work/a', 'w').write('A')
                \\open('/work/b', 'w').write('B')
                \\tools.hand('build')
            , .{ .id = "turn-1" }),
            .js, .sync => unreachable,
        };
        var cell = spawned catch |err| {
            if (err != error.Storage) return err;
            break :owner false;
        };
        defer cell.deinit();
        const wait = cell.next() catch |err| {
            if (err != error.Storage) return err;
            break :owner false;
        } orelse return error.NoWait;
        _ = try sim.hand.execute(wait.pending[0].operation_id, "build", .{});
        break :owner true;
    };
    gate.allowed = std.math.maxInt(u32);
    var next = try Runtime.restore(sim.gpa, sim.io, .{ .store = &store, .tools = script_tools });
    defer next.deinit();
    const a = try exists(&next, "/work/a");
    const b = try exists(&next, "/work/b");
    sim.note("{t} wait {s}: a {}, b {}", .{ language, if (exposed) "reached the Brain" else "killed", a, b });
    if (a != b) return error.HalfApplied;
    if (exposed and !a) return error.EarlyAcknowledgment;
    if (!exposed and a) return error.UnreportedCommit;
    if (exposed != (room != 0)) return error.UnrefusedCommit;
    sim.totals.scripts[@intFromBool(exposed)] += 1;
}

/// A stored `exec` appends `A`, runs past several slices, then appends `B`. Its owner dies
/// between slices, and a fresh owner runs the script again, as the Brain's journal says. No
/// slice commits alone, so the log ends `AB` with no repeated append (D3). The rerun's
/// result is durable once it returns, though its owner dies at once (D2).
fn sliceKilled(sim: *Sim, language: Language, key: [32]u8) !void {
    const source = switch (language) {
        .sh => "printf A >> /work/log; i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done; printf B >> /work/log",
        .py =>
        \\open('/work/log', 'a').write('A')
        \\for i in range(3000000): pass
        \\open('/work/log', 'a').write('B')
        ,
        .js, .sync => unreachable,
    };
    var store = try sdk.stores.memoryWithKey(sim.gpa, key);
    defer store.deinit();
    const slices = 3;
    {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .store = &store, .tools = plain_tools });
        defer box.deinit();
        var stepping = switch (language) {
            .sh => try box.sh.begin(source),
            .py => try box.py.begin(source, .{}),
            .js, .sync => unreachable,
        };
        defer stepping.deinit();
        for (0..slices) |_| if (try stepping.step()) |ended| {
            var result = ended;
            result.deinit();
            return error.ShortScript;
        };
    }
    {
        var next = try Runtime.restore(sim.gpa, sim.io, .{ .store = &store, .tools = plain_tools });
        defer next.deinit();
        if (try exists(&next, "/work/log")) return error.HalfApplied;
        // The rerun's result reaches the Brain, and its owner dies before any other call (D2).
        var rerun = try exec(&next, language, source);
        rerun.deinit();
    }
    var last = try Runtime.restore(sim.gpa, sim.io, .{ .store = &store, .tools = plain_tools });
    defer last.deinit();
    var buffer: [8]u8 = undefined;
    const log = last.fs.readFile(.{ .path = "/work/log", .buffer = &buffer }) catch |err| {
        if (err == error.NotFound) return error.EarlyAcknowledgment;
        return err;
    };
    sim.note("{t} killed after {d} slices, rerun log {s}", .{ language, slices, log });
    if (!std.mem.eql(u8, log, "AB")) return error.RepeatedAppend;
    sim.totals.slices += 1;
}

/// A takeover fences the first owner while it still runs. Its next `exec` commits nothing and
/// so leaves no effect behind, and the new owner keeps committing (D1).
fn stale(sim: *Sim, language: Language, key: [32]u8) !void {
    var store = try sdk.stores.memoryWithKey(sim.gpa, key);
    defer store.deinit();
    var old = try Runtime.create(sim.gpa, sim.io, .{ .store = &store, .tools = plain_tools });
    defer old.deinit();
    var next = try Runtime.restore(sim.gpa, sim.io, .{ .store = &store, .tools = plain_tools });
    defer next.deinit();
    const append = switch (language) {
        .sh => "printf S >> /work/log",
        .py => "open('/work/log', 'a').write('S')",
        .js, .sync => unreachable,
    };
    if (exec(&old, language, append)) |committed| {
        var result = committed;
        result.deinit();
        return error.StaleCommitted;
    } else |err| if (err != error.OwnershipLost) return err;
    const mine = switch (language) {
        .sh => "printf N >> /work/log; cat /work/log",
        .py => "open('/work/log', 'a').write('N')\nprint(open('/work/log').read(), end='')",
        .js, .sync => unreachable,
    };
    var result = try exec(&next, language, mine);
    defer result.deinit();
    sim.note("{t} fenced owner refused, new owner reads {s}", .{ language, result.stdout });
    if (!std.mem.eql(u8, result.stdout, "N")) return error.StaleEdit;
    sim.totals.fenced += 1;
}

/// A read-only mount at revision "A" whose first read answers `Pending`, as a backend whose
/// answer has not landed does. It counts every read.
const Lazy = struct {
    pending: u32 = 1,
    reads: u32 = 0,

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Runtime.Filesystem.Failure!void {
        const self: *Lazy = @ptrCast(@alignCast(ctx.?));
        self.reads += 1;
        if (self.pending > 0) {
            self.pending -= 1;
            return error.Pending;
        }
        return Pinned.read(null, path, out);
    }

    fn backend(self: *Lazy) Runtime.Filesystem.Backend {
        var lower = Pinned.backend;
        lower.context = self;
        lower.read = read;
        return lower;
    }
};

/// A stored Brain's Node read of an unloaded file blocks on `fs.load` after a synchronous
/// append. The Brain snapshots the wait and dies before the load lands. A fresh owner
/// restores the wait, lets the load land and reads once. The append before the wait never
/// repeats (D1), and the restored wait resumes at the read (D2).
fn syncLoad(sim: *Sim, key: [32]u8) !void {
    var memory = try sdk.stores.memoryWithKey(sim.gpa, key);
    defer memory.deinit();
    var lazy: Lazy = .{};
    const mounts = [_]Runtime.Filesystem.Mount{.{ .path = "/repo", .backend = lazy.backend() }};
    const tools = [_]Runtime.Tool{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &mounts }) };
    const source =
        \\const fs = require('node:fs')
        \\fs.appendFileSync('/work/log', 'w')
        \\return fs.readFileSync('/repo/main', 'utf8') + fs.readFileSync('/work/log', 'utf8')
    ;
    var snapshot: std.Io.Writer.Allocating = .init(sim.gpa);
    defer snapshot.deinit();
    {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .store = &memory, .tools = &tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .id = "turn-l" });
        defer cell.deinit();
        const wait = cell.state();
        if (wait.status != .waiting or wait.pending.len != 1) return error.WrongWait;
        if (!std.mem.eql(u8, wait.pending[0].tool, "fs.load")) return error.WrongWait;
        try cell.snapshot(&snapshot.writer);
    }
    var box = try Runtime.restore(sim.gpa, sim.io, .{ .store = &memory, .tools = &tools });
    defer box.deinit();
    var cell = try box.js.restore(snapshot.written());
    defer cell.deinit();
    if (try cell.next() != null) return error.ExtraWait;
    const value = cell.state().value orelse return error.NoValue;
    var buffer: [8]u8 = undefined;
    const log = try box.fs.readFile(.{ .path = "/work/log", .buffer = &buffer });
    sim.note("restored load read {s}, log {s}, {d} backend reads", .{ value, log, lazy.reads });
    if (!std.mem.eql(u8, log, "w")) return error.RepeatedAppend;
    if (!std.mem.eql(u8, value, "\"Aw\"")) return error.WrongResult;
    sim.totals.blocked += 1;
}

/// A Brain waits on an asynchronous call and a blocked synchronous one, journals the wait and
/// answers the asynchronous call. That answer waits behind the blocked call outside the
/// heap, so a checkpoint refuses (D2). The Brain dies, and a fresh owner restores the
/// journaled wait, answers both calls and sends the blocked call to the Hand once (D1).
fn syncHeld(sim: *Sim) !void {
    const tools: []const Runtime.Tool = &.{ sdk.javascript(.{}), hand_tool };
    const source =
        \\const early = tools.ask('a')
        \\const b = tools.hand.run('build')
        \\return b + await early
    ;
    const journaled = first: {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .id = "turn-h" });
        defer cell.deinit();
        const wait = (try cell.next()) orelse return error.NoWait;
        if (wait.pending.len != 2) return error.WrongWait;
        const ask = wait.pending[0];
        if (!std.mem.eql(u8, wait.pending[1].tool, "hand.run")) return error.WrongWait;
        const bytes = try cell.checkpoint();
        defer sim.gpa.free(bytes);
        const kept = try sim.journal.arena.dupe(u8, bytes);
        try cell.resolve(.{ .id = ask.id, .value = "\"A\"" });
        if (cell.checkpoint()) |held| {
            sim.gpa.free(held);
            return error.HeldCheckpoint;
        } else |err| if (err != error.Busy) return err;
        break :first kept;
    };
    var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = tools });
    defer box.deinit();
    var cell = try box.js.restoreCheckpoint(journaled, &.{});
    defer cell.deinit();
    const pending = ((try cell.next()) orelse return error.NoWait).pending;
    if (pending.len != 2) return error.WrongWait;
    const ask = pending[0].id;
    const run = pending[1];
    _ = try sim.hand.execute(run.operation_id, "build", .{});
    try cell.resolve(.{ .id = ask, .value = "\"A\"" });
    try cell.resolve(.{ .id = run.id, .value = "\"ok\"" });
    if (try cell.next() != null) return error.ExtraWait;
    const value = cell.state().value orelse return error.NoValue;
    sim.note("held answer resumed {s} as {s}", .{ run.operation_id, value });
    if (!std.mem.eql(u8, value, "\"okA\"")) return error.WrongResult;
    if (sim.hand.runs != 1) return error.DuplicateDispatch;
    sim.totals.blocked += 1;
}

/// Writable storage at `/w` that keeps a receipt per change, keyed by the change's operation ID
/// and path, as a backend that dedupes does. A change whose key has a receipt applies nothing.
/// While `lost` is above zero, a write applies and then answers `Pending`, as a host whose
/// reply never reached the Brain before it died.
const Ledger = struct {
    const Fs = Runtime.Filesystem;
    gpa: Allocator,
    notes: std.ArrayList(u8) = .empty,
    exists: bool = false,
    lost: u32 = 1,
    applied: u32 = 0,
    operation: []const u8 = "",
    /// Each receipt as `ID path` lines.
    receipts: std.ArrayList(u8) = .empty,

    fn of(ctx: ?*anyopaque) *Ledger {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn deinit(self: *Ledger) void {
        self.notes.deinit(self.gpa);
        self.receipts.deinit(self.gpa);
    }

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        const self = of(ctx);
        if (!std.mem.eql(u8, path, "/notes") or !self.exists) return error.NotFound;
        out.writeAll(self.notes.items) catch return error.Storage;
    }

    fn list(ctx: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/")) return error.NotFound;
        if (of(ctx).exists) try out.add("notes", .file);
    }

    fn stat(ctx: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        const self = of(ctx);
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (!std.mem.eql(u8, path, "/notes") or !self.exists) return error.NotFound;
        return .{ .kind = .file, .size = self.notes.items.len };
    }

    fn write(ctx: ?*anyopaque, path: []const u8, data: []const u8) Fs.Failure!void {
        const self = of(ctx);
        if (!std.mem.eql(u8, path, "/notes")) return error.Denied;
        var key: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&key, "{s} {s}\n", .{ self.operation, path }) catch return error.Storage;
        // An empty ID marks a change outside a journaled call, which no receipt covers.
        const seen = self.operation.len != 0 and std.mem.indexOf(u8, self.receipts.items, line) != null;
        if (!seen) {
            self.notes.clearRetainingCapacity();
            self.notes.appendSlice(self.gpa, data) catch return error.Storage;
            self.exists = true;
            self.applied += 1;
            self.receipts.appendSlice(self.gpa, line) catch return error.Storage;
        }
        if (self.lost == 0) return;
        self.lost -= 1;
        return error.Pending;
    }

    fn refuse(_: ?*anyopaque, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }

    fn move(_: ?*anyopaque, _: []const u8, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }

    fn operate(ctx: ?*anyopaque, id: []const u8) void {
        of(ctx).operation = id;
    }

    fn backend(self: *Ledger) Fs.Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = refuse,
            .remove = refuse,
            .rename = move,
            .operation = operate,
        };
    }
};

/// A deterministic Brain journals its answers at a wait on a call, answers it, and its next
/// Node write reaches the backend, which applies it. The Brain dies before the reply lands,
/// while the cell waits on `fs.load`. A checkpoint cannot bind a writable backend, so a fresh
/// owner replays the journaled answers under the run's ID and answers the call again. The
/// write runs again under the same operation ID, so the ledger's receipt answers it and the
/// next write applies on top (D1).
fn lostReply(sim: *Sim) !void {
    var ledger: Ledger = .{ .gpa = sim.gpa };
    defer ledger.deinit();
    const mounts = [_]Runtime.Filesystem.Mount{.{ .path = "/w", .backend = ledger.backend() }};
    const tools = [_]Runtime.Tool{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &mounts }) };
    const source =
        \\const fs = require('node:fs')
        \\const base = await tools.ask('base')
        \\fs.writeFileSync('/w/notes', base)
        \\fs.writeFileSync('/w/notes', fs.readFileSync('/w/notes', 'utf8') + 'b')
        \\return fs.readFileSync('/w/notes', 'utf8')
    ;
    const seed: sdk.Deterministic = .{ .seed = 7, .started_at = 0 };
    var answers: Cell.Answers = undefined;
    {
        var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = &tools });
        defer box.deinit();
        var cell = try box.js.spawn(source, .{ .deterministic = seed, .id = "turn-w" });
        defer cell.deinit();
        const wait = (try cell.next()) orelse return error.NoWait;
        if (wait.pending.len != 1) return error.WrongWait;
        answers = cell.takeAnswers();
        // The journaled answer runs the first write, whose reply never lands before the kill.
        try cell.resolve(.{ .id = wait.pending[0].id, .value = "\"a\"" });
        const blocked = cell.state();
        if (blocked.status != .waiting or blocked.pending.len != 1) return error.WrongWait;
        if (!std.mem.eql(u8, blocked.pending[0].tool, "fs.load")) return error.WrongWait;
    }
    defer answers.deinit();
    if (ledger.applied != 1) return error.WrongSend;
    var box = try Runtime.create(sim.gpa, sim.io, .{ .tools = &tools });
    defer box.deinit();
    var cell = try box.js.spawn(source, .{ .deterministic = seed, .answers = answers.items, .id = "turn-w" });
    defer cell.deinit();
    const wait = cell.state();
    if (wait.status != .waiting or wait.pending.len != 1) return error.WrongWait;
    try cell.resolve(.{ .id = wait.pending[0].id, .value = "\"a\"" });
    if (try cell.next() != null) return error.ExtraWait;
    const value = cell.state().value orelse return error.NoValue;
    sim.note("lost reply replayed as {s}, {d} writes applied, receipts {s}", .{ value, ledger.applied, ledger.receipts.items });
    if (!std.mem.eql(u8, value, "\"ab\"")) return error.WrongResult;
    if (ledger.applied != 2) return error.DuplicateChange;
    if (!std.mem.eql(u8, ledger.receipts.items, "turn-w#1 /notes\nturn-w#2 /notes\n")) return error.WrongOperation;
    sim.totals.blocked += 1;
}

fn extra(sim: *Sim, which: Extra, key: [32]u8) !void {
    sim.note("{t}", .{which});
    sim.totals.extras += 1;
    return switch (which) {
        .stored_killed => stored(sim, key, 0),
        .stored_committed => stored(sim, key, 1),
        .raw => raw(sim),
        .nested => nested(sim),
        .replay_named => replay(sim, true),
        .replay_unnamed => replay(sim, false),
        .sh_wait_killed => scriptWait(sim, .sh, key, 0),
        .sh_wait_committed => scriptWait(sim, .sh, key, 1),
        .py_wait_killed => scriptWait(sim, .py, key, 0),
        .py_wait_committed => scriptWait(sim, .py, key, 1),
        .sh_slice_killed => sliceKilled(sim, .sh, key),
        .py_slice_killed => sliceKilled(sim, .py, key),
        .sh_stale => stale(sim, .sh, key),
        .py_stale => stale(sim, .py, key),
        .sync_load => syncLoad(sim, key),
        .sync_held => syncHeld(sim),
        .lost_reply => lostReply(sim),
    };
}

fn schedule(sim: *Sim, seed: u64, key: [32]u8) !void {
    const index = seed % schedules;
    if (index >= cell_schedules) return extra(sim, @fromBackingInt(@intCast(index - cell_schedules)), key);
    const cut: Cut = @fromBackingInt(@intCast(index % cuts));
    const at: u32 = @intCast(index / cuts % steps);
    const brain = brains[@intCast(index / (cuts * steps))];
    sim.keep = brain.keep;
    sim.language = brain.language;
    sim.totals.cuts[@backingInt(cut)] += 1;
    sim.totals.keeps[@backingInt(sim.keep)] += 1;
    sim.totals.languages[@backingInt(sim.language)] += 1;
    sim.note("{t} {t} Brain killed at {t} in step {d}", .{ sim.language, sim.keep, cut, at + 1 });
    return cells(sim, cut, at);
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
        var sim: Sim = .{ .gpa = gpa, .io = init.io, .trace = trace, .journal = &journal, .hand = &hand, .totals = &totals };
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
    std.debug.print("durability sim: {d} seeds from {d}: js {d}, sh {d}, py {d}; memory {d}, stored {d}; " ++
        "killed at checkpoint {d}, dispatch {d}, send {d}, reply {d}, apply {d}, resolve {d}, uncut {d}; " ++
        "{d} resumed, {d} replies redelivered, {d} landed applies repeated; stored applies killed {d}, " ++
        "committed {d}; script waits killed {d}, reached {d}; {d} scripts killed between slices; " ++
        "{d} fenced scripts; sync {d}, {d} other blocked calls; {d} other schedules\n", .{
        count,       first,        t.languages[0], t.languages[1], t.languages[2], t.keeps[0],
        t.keeps[1],  t.cuts[0],    t.cuts[1],      t.cuts[2],      t.cuts[3],      t.cuts[4],
        t.cuts[5],   t.cuts[6],    t.resumed,      t.redelivered,  t.landed,       t.stored[0],
        t.stored[1], t.scripts[0], t.scripts[1],   t.slices,       t.fenced,       t.languages[3],
        t.blocked,   t.extras,
    });
}
