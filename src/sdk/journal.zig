//! Keep network receipts in the sandbox's store beside its private files. A hop is claimed
//! before the transport sends it and finished after the reply arrives, so a rerun returns
//! saved replies and never resends a hop whose reply was lost. The records match
//! `bindings/ts/src/internal/Journal.ts`, so every host reads every other host's receipts.
const std = @import("std");
const stores = @import("stores.zig");
const storage = @import("files").storage;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
const Bytes = []const u8;

/// The head holds 32 hash chains, so 32 SHA-256 roots fit in a 4 KiB head.
const buckets = 32;
/// Each machine journals at most this many hops.
pub const ceiling: u32 = 4096;
/// A hex body of 1 MiB plus room for the status and location.
const max_block = (2 << 20) + (64 << 10);

/// The effect a hop belongs to: the run's name, its fetch call and its hop.
pub const Effect = struct { run: Bytes, sequence: u32, hop: u8, url: Bytes };
/// One hop's reply. A saved reply's slices live in the claim's arena.
pub const Outcome = struct { status: u16, location: ?Bytes = null, body: Bytes = "" };
/// A claim either lets the hop go out once, returns the saved reply or refuses the hop.
pub const Claim = union(enum) { fresh, saved: Outcome, conflict, limit, uncertain };

const Head = struct { buckets: [buckets]?Bytes, ceiling: u32, id: Bytes, used: u32 };
const Entry = struct { key: Bytes, outcome: ?Bytes, plan: Bytes, previous: ?Bytes };
const Saved = struct { body: Bytes, location: ?Bytes, status: u16 };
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

// A name stored in a head or row outlives the expression that computed it.
fn named(arena: Allocator, digest: storage.Digest) ![]const u8 {
    const text = hex(digest);
    return arena.dupe(u8, &text);
}

/// Claim one hop before it goes out. Store failures and contention read as uncertain.
pub fn claim(store: *stores.Store, machine: Bytes, arena: Allocator, effect: Effect) Claim {
    assert(valid(effect.run));
    return update(store, machine, arena, effect, null) catch .uncertain;
}

/// Save one hop's reply. False means the receipt may be lost, so the hop stays uncertain.
pub fn finish(store: *stores.Store, machine: Bytes, arena: Allocator, effect: Effect, outcome: Outcome) bool {
    assert(valid(effect.run));
    assert(outcome.body.len <= 1 << 20);
    const text = std.json.Stringify.valueAlloc(arena, Saved{
        .body = hexAlloc(arena, outcome.body) catch return false,
        .location = outcome.location,
        .status = outcome.status,
    }, .{}) catch return false;
    const result = update(store, machine, arena, effect, text) catch return false;
    return result == .fresh;
}

fn hexAlloc(arena: Allocator, bytes: Bytes) ![]u8 {
    const out = try arena.alloc(u8, 2 * bytes.len);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[2 * i] = digits[byte >> 4];
        out[2 * i + 1] = digits[byte & 15];
    }
    assert(out.len == 2 * bytes.len);
    return out;
}

// The MAC binds the count and the chain roots to this machine. Blocks verify by digest.
fn open(store: *stores.Store, arena: Allocator, id: Bytes, prior: stores.Store.Head) !Head {
    if (prior.bytes.len <= 32 or prior.bytes.len > storage.max_head) return error.Corrupt;
    const data = prior.bytes[32..];
    var mac: storage.Digest = undefined;
    Mac.create(&mac, data, &store.key);
    if (!std.crypto.timing_safe.eql(storage.Digest, mac, prior.bytes[0..32].*)) return error.Corrupt;
    const state = try std.json.parseFromSliceLeaky(Head, arena, data, .{});
    if (!std.mem.eql(u8, state.id, id) or state.used > state.ceiling) return error.Corrupt;
    return state;
}

fn read(store: *stores.Store, arena: Allocator, id: Bytes, name: Bytes) !Bytes {
    var key: storage.Digest = undefined;
    if (name.len != 64) return error.Corrupt;
    _ = try std.fmt.hexToBytes(&key, name);
    const bytes = try store.vtable.readBlock(store.context, arena, id, key);
    if (bytes.len > max_block or !std.mem.eql(u8, &storage.digest(bytes), &key)) return error.Corrupt;
    return bytes;
}

fn savedOutcome(store: *stores.Store, arena: Allocator, id: Bytes, name: Bytes) !Outcome {
    const text = try read(store, arena, id, name);
    const saved = try std.json.parseFromSliceLeaky(Saved, arena, text, .{});
    if (saved.body.len % 2 != 0) return error.Corrupt;
    const body = try arena.alloc(u8, saved.body.len / 2);
    _ = try std.fmt.hexToBytes(body, saved.body);
    return .{ .status = saved.status, .location = saved.location, .body = body };
}

// Each charged hop adds one claim and at most one finish to its chain, newest first.
fn find(store: *stores.Store, arena: Allocator, id: Bytes, state: Head, index: u8, name: Bytes) !?Entry {
    var cursor = state.buckets[index];
    var left = 2 * @as(u64, state.used);
    while (cursor) |digest| : (left -= 1) {
        if (left == 0) return error.Corrupt;
        const row = try std.json.parseFromSliceLeaky(Entry, arena, try read(store, arena, id, digest), .{});
        if (std.mem.eql(u8, row.key, name)) return row;
        cursor = row.previous;
    }
    return null;
}

fn update(store: *stores.Store, machine: Bytes, arena: Allocator, effect: Effect, outcome: ?Bytes) !Claim {
    const owner = hex(storage.digest(machine));
    const id = try arena.print("\x00net:{s}", .{&owner});
    const identity = storage.digest(try arena.print("{s}\n{d}\n{d}", .{ effect.run, effect.sequence, effect.hop }));
    const name = hex(identity);
    const plan = hex(storage.digest(effect.url));
    const index: u8 = identity[0] % buckets;
    // A file commit holds the same lock only for its own exchange, so wait for it briefly.
    var spins: u32 = 0;
    while (!store.lock.tryLock()) : (spins += 1) {
        if (spins == 1 << 20) return .uncertain;
        std.atomic.spinLoopHint();
    }
    defer store.lock.unlock();
    var attempts = 2 * @as(u64, ceiling) + 1;
    while (attempts != 0) : (attempts -= 1) {
        const loaded = try store.vtable.load(store.context, arena, id);
        var state: Head = if (loaded) |prior| try open(store, arena, id, prior) else .{
            .buckets = @splat(null),
            .ceiling = ceiling,
            .id = id,
            .used = 0,
        };
        const previous = state.buckets[index];
        if (try find(store, arena, id, state, index, &name)) |row| {
            if (!std.mem.eql(u8, row.plan, &plan)) return .conflict;
            if (row.outcome) |saved| return .{ .saved = try savedOutcome(store, arena, id, saved) };
            // A claim without a reply means the hop may have gone out. Never send it again.
            if (outcome == null) return .uncertain;
        } else if (outcome != null) return .uncertain;
        if (outcome == null) {
            if (state.used >= @min(ceiling, state.ceiling)) return .limit;
            state.used += 1;
        }
        var blocks: [2]storage.Block = undefined;
        if (outcome) |data| blocks[1] = .{ .digest = storage.digest(data), .data = data };
        const entry = try std.json.Stringify.valueAlloc(arena, Entry{
            .key = &name,
            .outcome = if (outcome != null) try named(arena, blocks[1].digest) else null,
            .plan = &plan,
            .previous = previous,
        }, .{});
        blocks[0] = .{ .digest = storage.digest(entry), .data = entry };
        state.buckets[index] = try named(arena, blocks[0].digest);
        var head: [storage.max_head]u8 = undefined;
        var writer = std.Io.Writer.fixed(head[32..]);
        try std.json.Stringify.value(state, .{}, &writer);
        Mac.create(head[0..32], writer.buffered(), &store.key);
        const batch = blocks[0..if (outcome != null) 2 else 1];
        const token = if (loaded) |prior| prior.token else 0;
        const sealed = head[0 .. 32 + writer.buffered().len];
        switch (try store.vtable.compareExchange(store.context, id, token, sealed, batch)) {
            // Even an identical replay belongs to the original writer. Only a new commit sends.
            .stored => |next| return if (next == 0 or next == token) .uncertain else .fresh,
            .conflict => continue,
            .replayed, .uncertain => return .uncertain,
        }
    }
    return .uncertain;
}
