//! A deterministic simulation of owners of one stored machine (specs/core/007-takeover), one
//! schedule per seed, through the public Zig SDK over a memory store. Each step runs a named
//! fetch, takes the head over, kills an owner, writes a file, lists uncertain hops or settles
//! one from the transport's own log. The transport kills the hop before dispatch, after send
//! or after receipt. Fenced owners keep running, so their attempts reach the store.
//!
//! The sim keeps its own model of each effect and owner, and every answer must match it:
//! - A fenced owner's run reads `OwnershipLost`, its write and settlement fail, and none sends.
//! - A request leaves at most once until evidence releases it (G3).
//! - A rerun of a saved hop reads the saved reply (G4), and of a claimed one `Uncertain`.
//! - `uncertain` lists exactly the hops claimed by fenced generations, and only those settle.
//! - Receipts survive file commits and takeovers under stable effect IDs (G6).
//!
//! Usage: store_sim <first seed> <count> [--trace]
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Sandbox = sdk.Sandbox;
const Allocator = std.mem.Allocator;

const effects = 4;
const max_owners = 3;
const steps = 48;

/// Where the transport stops a hop, as a process kill would.
const Cut = enum(u2) { dispatch, send, receipt, none };

/// The sim's model of one effect's newest receipt.
const Receipt = union(enum) { none, claimed: u64, saved: []const u8, released };

const World = struct {
    cut: Cut = .none,
    /// Requests that left, per effect.
    sent: [effects]u32 = @splat(0),
    /// Settlements that found a request never left, per effect.
    released: [effects]u32 = @splat(0),
    /// Requests sent since the last release, which the provider's log holds.
    logged: [effects]u32 = @splat(0),

    fn send(context: ?*anyopaque, _: std.Io, hop: Sandbox.Network.Hop) std.Io.Cancelable!Sandbox.Network.Reply {
        const self: *World = @ptrCast(@alignCast(context.?));
        const prefix = "https://api.example.org/e";
        assert(std.mem.startsWith(u8, hop.url, prefix));
        const k = hop.url[prefix.len] - '0';
        assert(k < effects);
        // A kill before dispatch: the request never leaves the host.
        if (self.cut == .dispatch) return .{ .message = "Tool failed" };
        self.sent[k] += 1;
        self.logged[k] += 1;
        // A kill after send: the request left and its reply is lost.
        if (self.cut == .send) return .{ .message = "Tool failed" };
        const body = hop.allocator.dupe(u8, reply(k)) catch return .{ .message = "Tool failed" };
        return .{ .response = .{ .status = 200, .body = body } };
    }
};

const replies = [effects][]const u8{ "r0", "r1", "r2", "r3" };
const evidence = [effects][]const u8{ "v0", "v1", "v2", "v3" };

fn reply(k: u8) []const u8 {
    assert(k < effects);
    return replies[k];
}

const Owner = struct { box: Sandbox, generation: u64 };

/// What the seeds reached, so a run shows that each kill point and refusal occurred.
const Totals = struct {
    cuts: [4]u32 = @splat(0),
    takeovers: u32 = 0,
    fenced: u32 = 0,
    uncertain: u32 = 0,
    saved: u32 = 0,
    settled: u32 = 0,
    released: u32 = 0,
    resent: u32 = 0,
    refused: u32 = 0,
};

const Sim = struct {
    gpa: Allocator,
    io: std.Io,
    random: std.Random,
    trace: bool,
    world: *World,
    options: Sandbox.Create,
    owners: [max_owners]?Owner = @splat(null),
    /// The head's generation.
    head: u64 = 1,
    receipts: [effects]Receipt = @splat(.none),
    totals: *Totals,

    fn fail(sim: *Sim, comptime what: []const u8, args: anytype) error{Mismatch} {
        _ = sim;
        std.debug.print("store sim: " ++ what ++ "\n", args);
        return error.Mismatch;
    }

    fn say(sim: *Sim, comptime what: []const u8, args: anytype) void {
        if (sim.trace) std.debug.print("  " ++ what ++ "\n", args);
    }

    fn pick(sim: *Sim) ?u8 {
        var live: [max_owners]u8 = undefined;
        var count: u8 = 0;
        for (sim.owners, 0..) |owner, i| if (owner != null) {
            live[count] = @intCast(i);
            count += 1;
        };
        if (count == 0) return null;
        return live[sim.random.uintLessThan(u8, count)];
    }

    fn fenced(sim: *const Sim, owner: Owner) bool {
        assert(owner.generation <= sim.head);
        return owner.generation < sim.head;
    }
};

fn effectId(k: u8) [64]u8 {
    var text: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&text, "run-{d}\n0\n0", .{k}) catch unreachable;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

// One named fetch of effect `k`. The model decides the answer before the run.
fn run(sim: *Sim, slot: u8, k: u8) !void {
    const owner = &sim.owners[slot].?;
    const cut = sim.random.enumValue(Cut);
    sim.world.cut = cut;
    const before = sim.world.sent[k];
    const expected: []const u8, const sends: u32 = if (sim.fenced(owner.*))
        .{ "OwnershipLost", 0 }
    else switch (sim.receipts[k]) {
        .saved => |text| .{ text, 0 },
        .claimed => .{ "Uncertain", 0 },
        .none, .released => switch (cut) {
            .dispatch => .{ "Tool failed", 0 },
            .send => .{ "Tool failed", 1 },
            .receipt, .none => .{ reply(k), 1 },
        },
    };
    var source: [160]u8 = undefined;
    const script = try std.fmt.bufPrint(&source, "text(await tools.net.fetch({{ url: " ++
        "'https://api.example.org/e{d}' }}).then((r) => r.body, (e) => e.message))", .{k});
    var name: [8]u8 = undefined;
    var result = try owner.box.js.exec(script, .{ .id = try std.fmt.bufPrint(&name, "run-{d}", .{k}) });
    defer result.deinit();
    sim.say("run e{d} on owner {d} (gen {d}, cut {t}): {s}", .{ k, slot, owner.generation, cut, result.output[0].text });
    if (!std.mem.eql(u8, result.output[0].text, expected))
        return sim.fail("e{d} read {s}, expected {s}", .{ k, result.output[0].text, expected });
    if (sim.world.sent[k] - before != sends)
        return sim.fail("e{d} sent {d} times, expected {d}", .{ k, sim.world.sent[k] - before, sends });
    if (sim.world.sent[k] > sim.world.released[k] + 1)
        return sim.fail("e{d} left {d} times after {d} releases", .{ k, sim.world.sent[k], sim.world.released[k] });
    if (sim.fenced(owner.*)) {
        sim.totals.fenced += 1;
        return;
    }
    switch (sim.receipts[k]) {
        .saved => sim.totals.saved += 1,
        .claimed => sim.totals.uncertain += 1,
        .released => {
            sim.totals.resent += sends;
            sim.totals.cuts[@backingInt(cut)] += 1;
        },
        .none => sim.totals.cuts[@backingInt(cut)] += 1,
    }
    switch (sim.receipts[k]) {
        .saved, .claimed => {},
        .none, .released => sim.receipts[k] = switch (cut) {
            .dispatch, .send => .{ .claimed = owner.generation },
            .receipt, .none => .{ .saved = reply(k) },
        },
    }
    // A kill after receipt: the reply is saved, and the owner dies before reading it.
    if (cut == .receipt) kill(sim, slot);
}

fn kill(sim: *Sim, slot: u8) void {
    sim.say("kill owner {d}", .{slot});
    sim.owners[slot].?.box.deinit();
    sim.owners[slot] = null;
}

fn takeover(sim: *Sim) !void {
    const slot = for (sim.owners, 0..) |owner, i| {
        if (owner == null) break @as(u8, @intCast(i));
    } else return;
    const box = try Sandbox.restore(sim.gpa, sim.io, sim.options);
    sim.head += 1;
    sim.owners[slot] = .{ .box = box, .generation = sim.head };
    sim.totals.takeovers += 1;
    sim.say("owner {d} takes over at gen {d}", .{ slot, sim.head });
}

fn write(sim: *Sim, slot: u8) !void {
    const owner = &sim.owners[slot].?;
    const written = owner.box.fs.writeFile(.{ .path = "note", .data = "x" });
    sim.say("write on owner {d}", .{slot});
    if (sim.fenced(owner.*)) {
        if (written) |_| return sim.fail("a fenced owner wrote a file", .{}) else |err| {
            if (err != error.OwnershipLost) return sim.fail("a fenced write failed with {t}", .{err});
        }
    } else _ = written catch |err| return sim.fail("a write failed with {t}", .{err});
}

fn list(sim: *Sim, slot: u8) !void {
    const owner = &sim.owners[slot].?;
    if (sim.fenced(owner.*)) return;
    var arena: std.heap.ArenaAllocator = .init(sim.gpa);
    defer arena.deinit();
    const found = try owner.box.net.uncertain(arena.allocator());
    var want: u32 = 0;
    for (sim.receipts, 0..) |receipt, k| {
        const claimant = switch (receipt) {
            .claimed => |g| g,
            else => continue,
        };
        if (claimant >= owner.generation) continue;
        want += 1;
        const id = effectId(@intCast(k));
        for (found) |hop| {
            if (!std.mem.eql(u8, hop.id, &id)) continue;
            if (hop.generation != claimant) return sim.fail("e{d} claimed at gen {d}", .{ k, hop.generation });
            break;
        } else return sim.fail("e{d} is missing from the uncertain hops", .{k});
    }
    sim.say("list on owner {d}: {d} uncertain", .{ slot, found.len });
    if (found.len != want) return sim.fail("{d} uncertain hops, expected {d}", .{ found.len, want });
}

// The provider's log is the evidence: a reply when the request arrived, null when it did not.
fn settle(sim: *Sim, slot: u8, k: u8) !void {
    const owner = &sim.owners[slot].?;
    const arrived = sim.world.logged[k] > 0;
    const answer: ?Sandbox.Net.Reply = if (arrived) .{ .status = 200, .body = evidence[k] } else null;
    const settled = owner.box.net.reconcile(&effectId(k), answer);
    sim.say("settle e{d} on owner {d}", .{ k, slot });
    const Refusal = error{ OwnershipLost, NotFound, AlreadyExists, Denied };
    const expected: ?Refusal = if (sim.fenced(owner.*)) error.OwnershipLost else switch (sim.receipts[k]) {
        .none => error.NotFound,
        .saved, .released => error.AlreadyExists,
        .claimed => |g| if (g == owner.generation) error.Denied else null,
    };
    if (expected) |err| {
        if (settled) |_| return sim.fail("e{d} settled, expected {t}", .{ k, err }) else |got| {
            if (got != err) return sim.fail("e{d} refused with {t}, expected {t}", .{ k, got, err });
        }
        sim.totals.refused += 1;
        return;
    }
    _ = settled catch |err| return sim.fail("e{d} refused with {t}", .{ k, err });
    if (arrived) {
        sim.receipts[k] = .{ .saved = evidence[k] };
        sim.totals.settled += 1;
    } else {
        sim.receipts[k] = .released;
        sim.world.released[k] += 1;
        sim.totals.released += 1;
    }
    sim.world.logged[k] = 0;
}

fn schedule(sim: *Sim) !void {
    sim.owners[0] = .{ .box = try Sandbox.create(sim.gpa, sim.io, sim.options), .generation = 1 };
    defer for (&sim.owners) |*owner| if (owner.*) |*live| {
        live.box.deinit();
        owner.* = null;
    };
    for (0..steps) |_| {
        const k = sim.random.uintLessThan(u8, effects);
        const slot = sim.pick() orelse {
            try takeover(sim);
            continue;
        };
        switch (sim.random.uintLessThan(u8, 10)) {
            0...3 => try run(sim, slot, k),
            4 => try takeover(sim),
            5 => kill(sim, slot),
            6 => try write(sim, slot),
            7 => try list(sim, slot),
            else => try settle(sim, slot, k),
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: store_sim <first seed> <count> [--trace]\n", .{});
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
        var store = try sdk.stores.memoryWithKey(gpa, key);
        defer store.deinit();
        var world: World = .{};
        var sim: Sim = .{
            .gpa = gpa,
            .io = init.io,
            .random = prng.random(),
            .trace = trace,
            .world = &world,
            .totals = &totals,
            .options = .{
                .store = &store,
                .permissions = .{ .net = &.{"api.example.org"} },
                .tools = &.{sdk.network(.{ .context = &world, .send = World.send })},
            },
        };
        if (trace) std.debug.print("seed {d}\n", .{seed});
        schedule(&sim) catch |err| {
            std.debug.print("store sim: seed {d} failed with {t}. Replay: zig build sim -Dseed={d}\n", .{ seed, err, seed });
            std.process.exit(1);
        };
    }
    // Every owner and store of every seed freed what it allocated.
    if (safe.deinit() != 0) {
        std.debug.print("store sim: a seed leaked\n", .{});
        std.process.exit(1);
    }
    const t = totals;
    std.debug.print("store sim: {d} seeds from {d}: fresh hops cut before dispatch {d}, " ++
        "after send {d}, after receipt {d}, uncut {d}; {d} takeovers; {d} fenced runs; " ++
        "{d} uncertain and {d} saved reruns; {d} settled by reply, {d} released, {d} resent; " ++
        "{d} refused settlements\n", .{
        count,    first,       t.cuts[0], t.cuts[1], t.cuts[2],  t.cuts[3], t.takeovers,
        t.fenced, t.uncertain, t.saved,   t.settled, t.released, t.resent,  t.refused,
    });
}
