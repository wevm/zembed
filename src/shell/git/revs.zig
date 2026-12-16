//! Revision names and walks: refs as git's `dwim_ref` tries them, abbreviated names,
//! `~N` and `^N`, `A..B`, upstream counts, and commits in date order as `rev-list` lists
//! them (Documentation/revisions.txt).
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const object = @import("object.zig");
const repo_mod = @import("repo.zig");
const Repo = repo_mod.Repo;
const Error = repo_mod.Error;
const Oid = object.Oid;

/// The most commits one walk visits.
pub const max_commits = 1 << 20;

/// The ref a branch-like name means, in git's lookup order.
pub fn refOf(r: *const Repo, name: Bytes) ?Bytes {
    assert(name.len <= max_len);
    if (name.len == 0) return null;
    assert(name.len > 0);
    const forms = [_]Bytes{
        "{s}",            "refs/{s}",         "refs/tags/{s}",
        "refs/heads/{s}", "refs/remotes/{s}", "refs/remotes/{s}/HEAD",
    };
    inline for (forms) |form| {
        const ref = r.a.print(form, .{name}) catch return null;
        if (r.resolveRef(ref) != null) return ref;
    }
    return null;
}

/// The object a revision names, or null when it names none.
pub fn resolve(r: *const Repo, text: Bytes) Error!?Oid {
    assert(text.len <= max_len);
    // A ref name holds no `~` or `^`, so the first one starts the steps.
    const end: u32 = @intCast(std.mem.findAny(u8, text, "~^") orelse text.len);
    var oid = (try base(r, text[0..end])) orelse return null;
    var i = end;
    while (i < text.len) {
        const op = text[i];
        // A step ends at its digits, so anything else there names no revision.
        if (op != '~' and op != '^') return null;
        i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const n = if (i > start) std.fmt.parseInt(u32, text[start..i], 10) catch return null else 1;
        // A history holds at most `max_commits`, so a longer step names no commit.
        if (n > max_commits) return null;
        oid = (try step(r, oid, op, n)) orelse return null;
    }
    assert(i == text.len);
    return oid;
}

fn step(r: *const Repo, start: Oid, op: u8, n: u32) Error!?Oid {
    assert(op == '~' or op == '^');
    assert(n <= max_commits);
    var oid = start;
    if (op == '^') {
        if (n == 0) return oid;
        const c = try r.commit(oid);
        if (n > c.parents.len) return null;
        return c.parents[n - 1];
    }
    for (0..n) |_| {
        const c = try r.commit(oid);
        if (c.parents.len == 0) return null;
        oid = c.parents[0];
    }
    return oid;
}

fn base(r: *const Repo, name: Bytes) Error!?Oid {
    assert(name.len <= max_len);
    if (name.len == 0 or std.mem.eql(u8, name, "@")) return r.head();
    if (std.mem.startsWith(u8, name, "stash@{")) return r.resolveRef("refs/stash");
    if (refOf(r, name)) |ref| return r.resolveRef(ref);
    if (name.len < 4 or name.len > 40) return null;
    assert(name.len >= 4);
    for (name) |ch| if (!std.ascii.isHex(ch)) return null;
    return prefix(r, name);
}

/// The one object whose name starts with `hex`.
fn prefix(r: *const Repo, hex: Bytes) Error!?Oid {
    assert(hex.len >= 4);
    assert(hex.len <= 40);
    const lower = try std.ascii.allocLowerString(r.a, hex);
    const dir = try r.path(try r.a.print("objects/{s}", .{lower[0..2]}));
    var found: ?Oid = null;
    for (try r.sh.listDir(r.a, dir)) |file| {
        if (!std.mem.startsWith(u8, file, lower[2..])) continue;
        if (found != null) return null;
        found = object.parseHex(try r.a.print("{s}{s}", .{ lower[0..2], file }));
    }
    return found;
}

/// The shortest prefix of at least seven digits that names only `oid`.
pub fn abbrev(r: *const Repo, oid: Oid) Error!Bytes {
    assert(r.git_dir.len > 0);
    const h = object.hex(oid);
    var n: u32 = 7;
    while (n < 40) : (n += 1) {
        const found = try prefix(r, h[0..n]);
        if (found != null) break;
    }
    assert(n <= 40);
    return r.a.dupe(u8, h[0..n]);
}

/// `A..B`, or two names, as a pair of commits.
pub fn pair(r: *const Repo, names: []const Bytes) Error!?[2]Oid {
    assert(names.len > 0);
    if (names.len == 1) {
        const dots = std.mem.find(u8, names[0], "..") orelse return null;
        const left = names[0][0..dots];
        const right = names[0][dots + 2 ..];
        const x = (try resolve(r, if (left.len == 0) "HEAD" else left)) orelse return null;
        const y = (try resolve(r, if (right.len == 0) "HEAD" else right)) orelse return null;
        return .{ x, y };
    }
    assert(names.len >= 2);
    const x = (try resolve(r, names[0])) orelse return null;
    const y = (try resolve(r, names[1])) orelse return null;
    return .{ x, y };
}

/// Commits reachable from `include` and not from `exclude`, newest first. Equal times keep
/// the order they were reached, as `rev-list`'s date queue does.
pub fn walk(r: *const Repo, include: []const Oid, exclude: []const Oid) Error![]Oid {
    assert(include.len <= max_len);
    assert(exclude.len <= max_len);
    var hidden: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (try reach(r, exclude)) |oid| try hidden.put(r.a, oid, {});
    const Queued = struct { oid: Oid, time: i64, seq: u32 };
    var queue: std.ArrayList(Queued) = .empty;
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var seq: u32 = 0;
    for (include) |oid| {
        if ((try seen.getOrPut(r.a, oid)).found_existing) continue;
        try queue.append(
            r.a,
            .{ .oid = oid, .time = (try r.commit(oid)).committer.time, .seq = seq },
        );
        seq += 1;
    }
    var out: std.ArrayList(Oid) = .empty;
    while (queue.items.len > 0) {
        if (out.items.len >= max_commits) return error.Limit;
        var best: u32 = 0;
        for (queue.items, 0..) |q, k| {
            const b = queue.items[best];
            if (q.time > b.time or (q.time == b.time and q.seq < b.seq)) best = @intCast(k);
        }
        const next = queue.orderedRemove(best);
        if (!hidden.contains(next.oid)) try out.append(r.a, next.oid);
        for ((try r.commit(next.oid)).parents) |p| {
            if ((try seen.getOrPut(r.a, p)).found_existing) continue;
            try queue.append(
                r.a,
                .{ .oid = p, .time = (try r.commit(p)).committer.time, .seq = seq },
            );
            seq += 1;
        }
    }
    return out.items;
}

/// Every commit reachable from `starts`.
pub fn reach(r: *const Repo, starts: []const Oid) Error![]Oid {
    assert(starts.len <= max_len);
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var stack: std.ArrayList(Oid) = .empty;
    try stack.appendSlice(r.a, starts);
    var out: std.ArrayList(Oid) = .empty;
    while (stack.pop()) |oid| {
        if ((try seen.getOrPut(r.a, oid)).found_existing) continue;
        if (out.items.len >= max_commits) return error.Limit;
        try out.append(r.a, oid);
        try stack.appendSlice(r.a, (try r.commit(oid)).parents);
    }
    assert(out.items.len <= max_commits);
    return out.items;
}

pub const Upstream = struct { name: Bytes, ahead: u32, behind: u32 };

/// The branch's upstream from `branch.NAME.remote` and `branch.NAME.merge`, and how far
/// the branch is ahead of it and behind it.
pub fn upstream(r: *const Repo, branch: Bytes) Error!?Upstream {
    assert(branch.len > 0);
    const remote = r.config(try r.a.print("branch.{s}.remote", .{branch})) orelse return null;
    const merge = r.config(try r.a.print("branch.{s}.merge", .{branch})) orelse return null;
    const short = if (std.mem.startsWith(u8, merge, "refs/heads/")) merge[11..] else merge;
    const name = try r.a.print("{s}/{s}", .{ remote, short });
    const ref = try r.a.print("refs/remotes/{s}", .{name});
    const theirs = r.resolveRef(ref) orelse return null;
    const ours = r.head() orelse return null;
    const ahead = try walk(r, &.{ours}, &.{theirs});
    const behind = try walk(r, &.{theirs}, &.{ours});
    assert(ahead.len <= max_commits);
    return .{ .name = name, .ahead = @intCast(ahead.len), .behind = @intCast(behind.len) };
}

/// The newest commit that both reach, or null.
pub fn mergeBase(r: *const Repo, x: Oid, y: Oid) Error!?Oid {
    assert(r.git_dir.len > 0);
    var ours: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (try reach(r, &.{x})) |oid| try ours.put(r.a, oid, {});
    for (try walk(r, &.{y}, &.{})) |oid| if (ours.contains(oid)) return oid;
    assert(ours.count() > 0);
    return null;
}
