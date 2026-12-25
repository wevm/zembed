//! Keep network receipts in the runtime's stored head beside its private files
//! (specs/core/007-takeover). A hop is claimed before the transport sends it and finished after
//! the reply arrives, so a rerun returns saved replies and never resends a hop whose reply was
//! lost. Each claim and reply commits through the owner's head and token, so a takeover fences
//! an earlier owner's receipts as it fences its files (G1). `src/files/takeover.zig` decides.
//!
//! The head holds 32 chain roots. Each entry is a JSON block that names the previous entry of
//! its chain, newest first. An entry written before the journal joined the head lives under the
//! store ID `"\x00net:" ++ hex(sha256(machine))`, and so does every entry it names.
const std = @import("std");
const stores = @import("stores.zig");
const storage = @import("files").storage;
const takeover = @import("files").takeover;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
const Bytes = []const u8;
const Owner = stores.Owner;

/// Each machine journals at most this many claims.
pub const ceiling = storage.journal_ceiling;
/// A hex body of 1 MiB plus room for the status and location.
const max_block = (2 << 20) + (64 << 10);

/// The effect a hop belongs to: the run's name, its fetch call and its hop. The effect ID
/// hashes the first three and never an owner generation, so a new owner finds the receipt.
pub const Effect = struct { run: Bytes, sequence: u32, hop: u8, url: Bytes };
/// One hop's reply. A saved reply's slices live in the claim's arena.
pub const Outcome = struct { status: u16, location: ?Bytes = null, body: Bytes = "" };
/// A claim lets the hop go out once, returns the saved reply or refuses the hop. A fenced
/// owner lost the head to a newer one, so the hop never left.
pub const Claim = union(enum) { fresh, saved: Outcome, conflict, limit, uncertain, fenced };
/// A hop whose reply a fenced owner lost. Only the owner's host can settle it.
pub const Uncertain = struct {
    /// The stable effect ID, 64 lowercase hex digits.
    id: Bytes,
    /// The run name, fetch call and hop, absent from receipts older than the unified head.
    run: ?Bytes = null,
    sequence: ?u32 = null,
    hop: ?u8 = null,
    url: ?Bytes = null,
    /// The generation of the owner that claimed it.
    generation: takeover.Generation,
};

const Entry = struct {
    key: Bytes,
    outcome: ?Bytes = null,
    plan: Bytes,
    previous: ?Bytes = null,
    /// The writer: the claimant for a claim. Legacy entries hold the first generation.
    generation: takeover.Generation = 1,
    /// Whether `previous` names an entry under the legacy journal's store ID.
    legacy: bool = false,
    released: bool = false,
    run: ?Bytes = null,
    sequence: ?u32 = null,
    hop: ?u8 = null,
    url: ?Bytes = null,
};
const Saved = struct { body: Bytes, location: ?Bytes, status: u16 };
/// The newest entry of an effect and the store ID it came from.
const Found = struct { entry: Entry, id: Bytes };
const Hex = [64]u8;

/// Run names exclude control characters, so the key text has one reading.
pub fn valid(run: Bytes) bool {
    if (run.len == 0 or run.len > 255 or !std.unicode.utf8ValidateSlice(run)) return false;
    var it: std.unicode.Utf8Iterator = .{ .bytes = run, .i = 0 };
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c < 0xa0)) return false;
    assert(it.i == run.len);
    return true;
}

fn hex(digest: storage.Digest) Hex {
    return std.fmt.bytesToHex(digest, .lower);
}

// A name stored in a head or entry outlives the expression that computed it.
fn named(arena: Allocator, digest: storage.Digest) ![]const u8 {
    const text = hex(digest);
    return arena.dupe(u8, &text);
}

fn identity(arena: Allocator, effect: Effect) !storage.Digest {
    const text = try arena.print("{s}\n{d}\n{d}", .{ effect.run, effect.sequence, effect.hop });
    return storage.digest(text);
}

/// Claims one hop before it goes out. Store failures read as uncertain.
pub fn claim(owner: *Owner, arena: Allocator, effect: Effect) Claim {
    assert(valid(effect.run));
    assert(effect.url.len != 0);
    return claimHop(owner, arena, effect) catch |err| switch (err) {
        error.OwnershipLost => .fenced,
        else => .uncertain,
    };
}

/// Saves one hop's reply. False means the receipt may be lost, so the hop stays uncertain.
pub fn finish(owner: *Owner, arena: Allocator, effect: Effect, outcome: Outcome) bool {
    assert(valid(effect.run));
    assert(outcome.body.len <= 1 << 20);
    finishHop(owner, arena, effect, outcome) catch return false;
    return true;
}

fn claimHop(owner: *Owner, arena: Allocator, effect: Effect) !Claim {
    try owner.current();
    const key = try identity(arena, effect);
    const name = hex(key);
    const plan = hex(storage.digest(effect.url));
    const chain: u8 = key[0] % storage.chains;
    const found = try find(owner, arena, chain, &name);
    switch (takeover.claim(receipt(found, &plan))) {
        .fresh => {},
        .saved => return .{ .saved = try savedOutcome(owner, arena, found.?) },
        .conflict => return .conflict,
        .uncertain => return .uncertain,
    }
    if (owner.image.hops >= ceiling) return .limit;
    const entry = try link(owner, arena, chain, .{
        .key = &name,
        .outcome = null,
        .plan = &plan,
        .previous = null,
        .run = effect.run,
        .sequence = effect.sequence,
        .hop = effect.hop,
        .url = effect.url,
    });
    try owner.image.note(chain, entry, null, true);
    // Only a fresh commit sends. A lost reply or a takeover keeps the hop at home.
    try owner.publish();
    return .fresh;
}

fn finishHop(owner: *Owner, arena: Allocator, effect: Effect, outcome: Outcome) !void {
    try owner.current();
    const key = try identity(arena, effect);
    const name = hex(key);
    const plan = hex(storage.digest(effect.url));
    const chain: u8 = key[0] % storage.chains;
    const found = try find(owner, arena, chain, &name);
    if (!takeover.finish(receipt(found, &plan), owner.image.generation)) return error.Uncertain;
    const text = try savedText(arena, outcome);
    const entry = try link(owner, arena, chain, .{
        .key = &name,
        .outcome = try named(arena, storage.digest(text)),
        .plan = &plan,
        .previous = null,
    });
    try owner.image.note(chain, entry, text, false);
    try owner.publish();
}

/// Lists the hops whose claimant a takeover fenced before their reply was saved, newest
/// first in each chain. The live owner's own claims are absent: they may still finish.
pub fn uncertain(owner: *Owner, arena: Allocator) stores.Error![]const Uncertain {
    const mine = owner.image.generation;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(Uncertain) = .empty;
    for (0..storage.chains) |chain| {
        var cursor = owner.image.roots[chain];
        var id = storeId(owner, arena, chain) catch return error.OutOfMemory;
        var left = 3 * @as(u64, owner.image.hops) + 1;
        while (cursor) |digest| : (left -= 1) {
            if (left == 0) return error.Corrupt;
            const row = try entryAt(owner, arena, id, digest);
            if (!(try seen.getOrPut(arena, row.key)).found_existing) {
                const open = row.outcome == null and !row.released;
                if (open and row.generation < mine) try out.append(arena, .{
                    .id = row.key,
                    .run = row.run,
                    .sequence = row.sequence,
                    .hop = row.hop,
                    .url = row.url,
                    .generation = row.generation,
                });
            }
            if (row.legacy) id = legacyId(owner, arena) catch return error.OutOfMemory;
            cursor = if (row.previous) |text| try parseDigest(text) else null;
        }
    }
    assert(out.items.len <= owner.image.hops);
    return out.items;
}

/// Reads every entry and saved reply of every chain, so the steps of a named run find them
/// without a store call. A store that answers only between core calls refuses each block it
/// lacks with `Gap` and records it. The walk then goes on with the other chains and replies, so
/// one pass names every block the next pass can reach. Reads change nothing, so the host feeds
/// the blocks and calls again until no `Gap` remains.
pub fn prefetch(owner: *Owner, arena: Allocator) stores.Error!void {
    var gap = false;
    for (0..storage.chains) |chain| {
        walk(owner, arena, chain, &gap) catch |err| switch (err) {
            error.Gap => gap = true,
            else => return err,
        };
    }
    if (gap) return error.Gap;
}

// Each claim adds one entry to its chain, and a reply or a settlement at most one more, as
// `find` bounds it. A missing reply marks `gap` and the walk goes on.
fn walk(owner: *Owner, arena: Allocator, chain: usize, gap: *bool) stores.Error!void {
    assert(chain < storage.chains);
    var cursor = owner.image.roots[chain];
    var id = storeId(owner, arena, chain) catch return error.OutOfMemory;
    var left = 3 * @as(u64, owner.image.hops) + 1;
    while (cursor) |digest| : (left -= 1) {
        if (left == 0) return error.Corrupt;
        const row = try entryAt(owner, arena, id, digest);
        if (row.outcome) |text| {
            _ = read(owner, arena, id, try parseDigest(text)) catch |err| switch (err) {
                error.Gap => gap.* = true,
                else => return err,
            };
        }
        if (row.legacy) id = legacyId(owner, arena) catch return error.OutOfMemory;
        cursor = if (row.previous) |text| try parseDigest(text) else null;
    }
    assert(left <= 3 * @as(u64, owner.image.hops) + 1);
}

/// Settles one uncertain hop from evidence the host found outside the runtime. A reply saves
/// it for every rerun. Null records that the request never left, so the next run may send it.
/// Refuses a hop that is unknown (`NotFound`), already settled (`AlreadyExists`) or claimed by
/// this owner, which may still finish it (`Denied`, G5).
pub fn reconcile(owner: *Owner, arena: Allocator, id: Bytes, outcome: ?Outcome) stores.Error!void {
    var key: storage.Digest = undefined;
    if (id.len != 64) return error.Unsupported;
    _ = std.fmt.hexToBytes(&key, id) catch return error.Unsupported;
    const name = hex(key);
    if (!std.mem.eql(u8, &name, id)) return error.Unsupported;
    if (outcome) |reply| if (reply.body.len > 1 << 20) return error.Limit;
    try owner.current();
    const chain: u8 = key[0] % storage.chains;
    const found = try find(owner, arena, chain, &name) orelse return error.NotFound;
    switch (takeover.reconcile(receipt(found, found.entry.plan), owner.image.generation)) {
        .accepted => {},
        .missing => return error.NotFound,
        .settled => return error.AlreadyExists,
        .live => return error.Denied,
    }
    const text = if (outcome) |reply| try savedText(arena, reply) else null;
    const entry = try link(owner, arena, chain, .{
        .key = &name,
        .outcome = if (text) |data| try named(arena, storage.digest(data)) else null,
        .plan = found.entry.plan,
        .previous = null,
        .released = text == null,
    });
    try owner.image.note(chain, entry, text, false);
    try owner.publish();
}

/// Takes the receipts of a legacy journal into a claimed head that predates it. Runs after a
/// restore and before the claim publishes, so the first commit of the new owner holds them.
pub fn adopt(owner: *Owner, arena: Allocator) stores.Error!void {
    if (!owner.image.migrate) return;
    const id = try legacyId(owner, arena);
    const store = owner.store;
    const loaded = load: {
        if (!store.lock.tryLock()) return error.Storage;
        defer store.lock.unlock();
        break :load try store.vtable.load(store.context, arena, id);
    };
    const prior = loaded orelse return owner.image.adopt(@splat(null), 0);
    if (prior.bytes.len <= 32 or prior.bytes.len > storage.max_head) return error.Corrupt;
    const data = prior.bytes[32..];
    var mac: storage.Digest = undefined;
    Mac.create(&mac, data, &store.key);
    if (!std.crypto.timing_safe.eql(storage.Digest, mac, prior.bytes[0..32].*)) return error.Corrupt;
    const Legacy = struct { buckets: [storage.chains]?Bytes, ceiling: u32, id: Bytes, used: u32 };
    const state = std.json.parseFromSliceLeaky(Legacy, arena, data, .{}) catch return error.Corrupt;
    if (!std.mem.eql(u8, state.id, id) or state.used > state.ceiling) return error.Corrupt;
    var roots: [storage.chains]?storage.Digest = undefined;
    for (&roots, state.buckets) |*root, bucket| {
        root.* = if (bucket) |text| try parseDigest(text) else null;
    }
    try owner.image.adopt(roots, state.used);
}

fn receipt(found: ?Found, plan: Bytes) ?takeover.Receipt {
    const row = (found orelse return null).entry;
    return .{
        .matches = std.mem.eql(u8, row.plan, plan),
        .saved = row.outcome != null,
        .released = row.released,
        .claimant = row.generation,
    };
}

// Completes an entry as the new root of its chain, in this owner's generation.
fn link(owner: *Owner, arena: Allocator, chain: u8, entry: Entry) ![]const u8 {
    assert(entry.previous == null);
    assert(chain < storage.chains);
    var row = entry;
    row.generation = owner.image.generation;
    row.legacy = owner.image.legacy >> @intCast(chain) & 1 != 0;
    if (owner.image.roots[chain]) |root| row.previous = try named(arena, root);
    return std.json.Stringify.valueAlloc(arena, row, .{ .emit_null_optional_fields = false });
}

fn savedText(arena: Allocator, outcome: Outcome) ![]const u8 {
    const body = try arena.alloc(u8, 2 * outcome.body.len);
    const digits = "0123456789abcdef";
    for (outcome.body, 0..) |byte, i| {
        body[2 * i] = digits[byte >> 4];
        body[2 * i + 1] = digits[byte & 15];
    }
    assert(body.len == 2 * outcome.body.len);
    return std.json.Stringify.valueAlloc(arena, Saved{
        .body = body,
        .location = outcome.location,
        .status = outcome.status,
    }, .{});
}

fn parseDigest(text: Bytes) stores.Error!storage.Digest {
    var key: storage.Digest = undefined;
    if (text.len != 64) return error.Corrupt;
    _ = std.fmt.hexToBytes(&key, text) catch return error.Corrupt;
    return key;
}

fn legacyId(owner: *const Owner, arena: Allocator) ![]const u8 {
    return legacyName(arena, owner.id);
}

/// The store ID of the legacy journal of machine `id`, which `adopt` reads at a restore.
pub fn legacyName(arena: Allocator, id: Bytes) Allocator.Error![]const u8 {
    const machine = hex(storage.digest(id));
    return arena.print("\x00net:{s}", .{&machine});
}

// The store ID of a chain's root: the machine's own, or the legacy journal's.
fn storeId(owner: *const Owner, arena: Allocator, chain: usize) ![]const u8 {
    assert(chain < storage.chains);
    if (owner.image.legacy >> @intCast(chain) & 1 != 0) return legacyId(owner, arena);
    return owner.id;
}

// Every store call holds the store's lock. A file commit holds it only for its own exchange.
fn read(owner: *Owner, arena: Allocator, id: Bytes, key: storage.Digest) stores.Error!Bytes {
    const store = owner.store;
    var spins: u32 = 0;
    while (!store.lock.tryLock()) : (spins += 1) {
        if (spins == 1 << 20) return error.Storage;
        std.atomic.spinLoopHint();
    }
    defer store.lock.unlock();
    const bytes = try store.vtable.readBlock(store.context, arena, id, key);
    if (bytes.len > max_block or !std.mem.eql(u8, &storage.digest(bytes), &key)) return error.Corrupt;
    return bytes;
}

fn entryAt(owner: *Owner, arena: Allocator, id: Bytes, key: storage.Digest) stores.Error!Entry {
    const bytes = try read(owner, arena, id, key);
    const options: std.json.ParseOptions = .{};
    const row = std.json.parseFromSliceLeaky(Entry, arena, bytes, options) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
    // Receipts come from the store, so they are checked before any decision asserts on them.
    const generation_ok = row.generation != 0 and row.generation <= owner.image.generation;
    if (!generation_ok or (row.outcome != null and row.released)) return error.Corrupt;
    return row;
}

fn savedOutcome(owner: *Owner, arena: Allocator, found: Found) stores.Error!Outcome {
    const text = try read(owner, arena, found.id, try parseDigest(found.entry.outcome.?));
    const saved = std.json.parseFromSliceLeaky(Saved, arena, text, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
    if (saved.body.len % 2 != 0) return error.Corrupt;
    const body = try arena.alloc(u8, saved.body.len / 2);
    _ = std.fmt.hexToBytes(body, saved.body) catch return error.Corrupt;
    return .{ .status = saved.status, .location = saved.location, .body = body };
}

// Each claim adds one entry to its chain, and a reply or a settlement at most one more.
fn find(owner: *Owner, arena: Allocator, chain: u8, name: Bytes) stores.Error!?Found {
    var cursor = owner.image.roots[chain];
    var id = storeId(owner, arena, chain) catch return error.OutOfMemory;
    var left = 3 * @as(u64, owner.image.hops) + 1;
    while (cursor) |digest| : (left -= 1) {
        if (left == 0) return error.Corrupt;
        const row = try entryAt(owner, arena, id, digest);
        if (std.mem.eql(u8, row.key, name)) return .{ .entry = row, .id = id };
        if (row.legacy) id = legacyId(owner, arena) catch return error.OutOfMemory;
        cursor = if (row.previous) |text| try parseDigest(text) else null;
    }
    return null;
}
