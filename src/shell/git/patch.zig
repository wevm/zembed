//! File pairs between two sides (a tree, the index or the work tree) and their output:
//! patches, `--stat`, `--name-only`, `--name-status` and `--check`, as git's diff.c
//! prints them for a non-terminal 80 columns wide.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const object = @import("object.zig");
const work = @import("work.zig");
const repo_mod = @import("repo.zig");
const shell_diff = @import("../diff.zig");
const Repo = repo_mod.Repo;
const Error = repo_mod.Error;
const Item = work.Item;

/// One path that differs between two sides. A side without the path holds null.
pub const Pair = struct {
    path: Bytes,
    /// The old path of a rename, else null.
    from: ?Bytes = null,
    old: ?Item,
    new: ?Item,
};

/// The bytes of a side's file: work tree files read from the volume, blobs from objects.
pub const Source = enum { objects, work };

/// Pairs of sorted item lists, in path order.
pub fn compare(a: Allocator, old: []const Item, new: []const Item) Error![]Pair {
    assert(old.len <= max_len);
    assert(new.len <= max_len);
    var out: std.ArrayList(Pair) = .empty;
    var i: u32 = 0;
    var j: u32 = 0;
    while (i < old.len or j < new.len) {
        const order: std.math.Order = if (i >= old.len)
            .gt
        else if (j >= new.len) .lt else std.mem.order(u8, old[i].path, new[j].path);
        switch (order) {
            .lt => {
                try out.append(a, .{ .path = old[i].path, .old = old[i], .new = null });
                i += 1;
            },
            .gt => {
                try out.append(a, .{ .path = new[j].path, .old = null, .new = new[j] });
                j += 1;
            },
            .eq => {
                const same = std.mem.eql(u8, &old[i].oid, &new[j].oid) and
                    old[i].mode == new[j].mode;
                if (!same) try out.append(
                    a,
                    .{ .path = new[j].path, .old = old[i], .new = new[j] },
                );
                i += 1;
                j += 1;
            },
        }
    }
    assert(i == old.len);
    return out.items;
}

/// Joins a deleted and an added file with the same blob into a rename, as git's exact
/// rename detection does before it scores similar files.
pub fn renames(a: Allocator, pairs: []const Pair) Error![]Pair {
    assert(pairs.len <= max_len);
    var used = try a.alloc(bool, pairs.len);
    @memset(used, false);
    var out: std.ArrayList(Pair) = .empty;
    for (pairs, 0..) |p, k| {
        if (used[k]) continue;
        const added = p.new orelse {
            try out.append(a, p);
            assert(out.items.len > 0);
            continue;
        };
        if (p.old != null) {
            try out.append(a, p);
            continue;
        }
        const match = for (pairs, 0..) |q, m| {
            if (used[m] or q.new != null) continue;
            if (std.mem.eql(u8, &q.old.?.oid, &added.oid)) break m;
        } else null;
        if (match) |m| {
            used[m] = true;
            try out.append(
                a,
                .{ .path = p.path, .from = pairs[m].path, .old = pairs[m].old, .new = added },
            );
        } else try out.append(a, p);
    }
    var kept: std.ArrayList(Pair) = .empty;
    for (out.items) |p| {
        if (p.new == null and p.old != null) {
            const k = for (pairs, 0..) |q, m| {
                if (std.mem.eql(u8, q.path, p.path)) break m;
            } else unreachable;
            if (used[k]) continue;
        }
        try kept.append(a, p);
    }
    std.mem.sort(Pair, kept.items, {}, lessPair);
    return kept.items;
}

fn lessPair(_: void, x: Pair, y: Pair) bool {
    assert(x.path.len <= max_len);
    assert(y.path.len <= max_len);
    return std.mem.lessThan(u8, x.path, y.path);
}

/// The bytes of one side of a pair.
pub fn content(r: *const Repo, item: ?Item, source: Source) Error!Bytes {
    assert(r.git_dir.len > 0);
    const it = item orelse return "";
    if (it.mode == object.mode_submodule)
        return r.a.print("Subproject commit {s}\n", .{&object.hex(it.oid)});
    if (source == .work) {
        const abs = try r.workPath(it.path);
        const data = if (it.mode == object.mode_link) try r.readLink(abs) else r.readFile(abs);
        return data orelse "";
    }
    assert(source == .objects);
    return r.read(it.oid, .blob);
}

pub const Totals = struct { files: u32 = 0, added: u32 = 0, removed: u32 = 0 };

fn binary(data: Bytes) bool {
    assert(data.len <= max_len);
    const head = data[0..@min(data.len, 8000)];
    assert(head.len <= 8000);
    return std.mem.findScalar(u8, head, 0) != null;
}

fn abbrev(item: ?Item) [7]u8 {
    const h = if (item) |it| object.hex(it.oid) else object.hex(object.zero);
    assert(h.len == 40);
    assert(h[0..7].len == 7);
    return h[0..7].*;
}

/// Writes one file's patch: its header and its hunks.
pub fn patch(
    r: *const Repo,
    out: *std.ArrayList(u8),
    p: Pair,
    sources: [2]Source,
    context: u32,
) Error!void {
    assert(p.path.len > 0);
    assert(r.git_dir.len > 0);
    const a = r.a;
    const from = p.from orelse p.path;
    try out.print(a, "diff --git a/{s} b/{s}\n", .{ from, p.path });
    if (p.old == null) try out.print(a, "new file mode {o}\n", .{p.new.?.mode});
    if (p.new == null) try out.print(a, "deleted file mode {o}\n", .{p.old.?.mode});
    if (p.old != null and p.new != null and p.old.?.mode != p.new.?.mode) {
        try out.print(a, "old mode {o}\nnew mode {o}\n", .{ p.old.?.mode, p.new.?.mode });
    }
    if (p.from) |old_path| {
        try out.print(a, "similarity index 100%\nrename from {s}\nrename to {s}\n", .{
            old_path, p.path,
        });
        return;
    }
    try out.print(a, "index {s}..{s}", .{ &abbrev(p.old), &abbrev(p.new) });
    if (p.old != null and p.new != null and p.old.?.mode == p.new.?.mode)
        try out.print(a, " {o}", .{p.new.?.mode});
    try out.append(a, '\n');
    const old = try content(r, p.old, sources[0]);
    const new = try content(r, p.new, sources[1]);
    if (old.len == 0 and new.len == 0) return;
    if (binary(old) or binary(new)) {
        try out.print(a, "Binary files {s} and {s} differ\n", .{
            if (p.old == null) "/dev/null" else try a.print("a/{s}", .{from}),
            if (p.new == null) "/dev/null" else try a.print("b/{s}", .{p.path}),
        });
        return;
    }
    try out.print(a, "--- {s}\n+++ {s}\n", .{
        if (p.old == null) "/dev/null" else try a.print("a/{s}", .{from}),
        if (p.new == null) "/dev/null" else try a.print("b/{s}", .{p.path}),
    });
    const h = try shell_diff.hunks(r.sh, a, old, new, context);
    try out.appendSlice(a, h.text);
}

/// The lines each pair gained and lost, and their sum.
pub fn counts(r: *const Repo, pairs: []const Pair, sources: [2]Source) Error![][2]u32 {
    assert(pairs.len <= max_len);
    assert(r.git_dir.len > 0);
    const out = try r.a.alloc([2]u32, pairs.len);
    for (pairs, out) |p, *c| {
        const old = try content(r, p.old, sources[0]);
        const new = try content(r, p.new, sources[1]);
        if (binary(old) or binary(new)) {
            c.* = .{ 0, 0 };
            continue;
        }
        const h = try shell_diff.hunks(r.sh, r.a, old, new, 3);
        c.* = .{ h.added, h.removed };
    }
    return out;
}

/// ` N files changed, X insertions(+), Y deletions(-)`, as `print_stat_summary` words it.
pub fn summary(a: Allocator, out: *std.ArrayList(u8), t: Totals) Allocator.Error!void {
    assert(t.files <= max_len);
    assert(out.items.len <= max_len);
    if (t.files == 0) return out.appendSlice(a, " 0 files changed\n");
    try out.print(a, " {d} file{s} changed", .{ t.files, if (t.files == 1) "" else "s" });
    if (t.added > 0 or t.removed == 0)
        try out.print(a, ", {d} insertion{s}(+)", .{ t.added, if (t.added == 1) "" else "s" });
    if (t.removed > 0 or t.added == 0)
        try out.print(a, ", {d} deletion{s}(-)", .{ t.removed, if (t.removed == 1) "" else "s" });
    try out.append(a, '\n');
}

/// `--stat`: one line per file with a graph scaled to 80 columns (diff.c `show_stats`).
pub fn stat(
    r: *const Repo,
    out: *std.ArrayList(u8),
    pairs: []const Pair,
    sources: [2]Source,
) Error!void {
    assert(pairs.len <= max_len);
    assert(r.git_dir.len > 0);
    if (pairs.len == 0) return;
    const a = r.a;
    const lines = try counts(r, pairs, sources);
    const names = try a.alloc(Bytes, pairs.len);
    var max_name: u32 = 0;
    var max_change: u32 = 0;
    var t: Totals = .{ .files = @intCast(pairs.len) };
    for (pairs, lines, names) |p, c, *n| {
        n.* = if (p.from) |f| try renameName(a, f, p.path) else p.path;
        max_name = @max(max_name, @as(u32, @intCast(n.len)));
        max_change = @max(max_change, c[0] + c[1]);
        t.added += c[0];
        t.removed += c[1];
    }
    const number_width: u32 = @intCast(std.fmt.count("{d}", .{max_change}));
    const widths = graphWidths(max_name, number_width, max_change);
    for (names, lines) |n, c| {
        const shown = if (n.len > widths.name) try a.print("...{s}", .{
            n[n.len - (widths.name - 3) ..],
        }) else n;
        try out.print(a, " {s}", .{shown});
        try out.appendNTimes(a, ' ', widths.name - shown.len);
        try out.print(a, " | {d: >[1]}", .{ c[0] + c[1], number_width });
        const plus = scale(c[0], widths.graph, max_change);
        const minus = scale(c[1], widths.graph, max_change);
        if (c[0] + c[1] > 0) try out.append(a, ' ');
        try out.appendNTimes(a, '+', plus);
        try out.appendNTimes(a, '-', minus);
        try out.append(a, '\n');
    }
    try summary(a, out, t);
}

fn renameName(a: Allocator, from: Bytes, to: Bytes) Allocator.Error!Bytes {
    assert(from.len > 0);
    assert(to.len > 0);
    return a.print("{s} => {s}", .{ from, to });
}

const Widths = struct { name: u32, graph: u32 };

fn graphWidths(max_name: u32, number_width: u32, max_change: u32) Widths {
    assert(number_width > 0);
    assert(max_name <= max_len);
    const width: u32 = 80;
    var graph: u32 = max_change;
    var name: u32 = max_name;
    if (name + number_width + 6 + graph > width) {
        const limit = (width * 3 / 8) -| (number_width + 6);
        if (graph > limit) graph = @max(limit, 6);
        if (name > width -| (number_width + 6 + graph)) {
            name = width -| (number_width + 6 + graph);
        } else graph = width -| (number_width + 6 + name);
    }
    return .{ .name = name, .graph = graph };
}

fn scale(n: u32, width: u32, max_change: u32) u32 {
    assert(n <= max_change);
    if (max_change <= width or n == 0) return n;
    assert(max_change > 0);
    return 1 + n * (width - 1) / max_change;
}

/// `--check`: added lines that end in a blank, and a new blank line at the end of a file.
/// Returns whether any line failed.
pub fn check(
    r: *const Repo,
    out: *std.ArrayList(u8),
    pairs: []const Pair,
    sources: [2]Source,
) Error!bool {
    assert(pairs.len <= max_len);
    assert(r.git_dir.len > 0);
    var bad = false;
    for (pairs) |p| {
        if (p.new == null) continue;
        const old = try content(r, p.old, sources[0]);
        const new = try content(r, p.new, sources[1]);
        if (binary(new)) continue;
        const h = try shell_diff.hunks(r.sh, r.a, old, new, 3);
        if (try checkHunks(r.a, out, p.path, h.text)) bad = true;
    }
    return bad;
}

fn checkHunks(a: Allocator, out: *std.ArrayList(u8), path: Bytes, text: Bytes) Error!bool {
    assert(path.len > 0);
    assert(text.len <= max_len);
    var bad = false;
    var line_no: u32 = 0;
    var blank_run: u32 = 0;
    var last_added: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@")) {
            const plus = std.mem.findScalar(u8, line, '+') orelse continue;
            const end = std.mem.indexOfAnyPos(u8, line, plus, ", ") orelse line.len;
            line_no = (std.fmt.parseInt(u32, line[plus + 1 .. end], 10) catch 1) -| 1;
            continue;
        }
        if (line[0] == '-' or line[0] == '\\') continue;
        line_no += 1;
        if (line[0] != '+') {
            blank_run = 0;
            continue;
        }
        const body = line[1..];
        last_added = line_no;
        blank_run = if (std.mem.trim(u8, body, " \t").len == 0) blank_run + 1 else 0;
        if (body.len > 0 and (body[body.len - 1] == ' ' or body[body.len - 1] == '\t')) {
            try out.print(a, "{s}:{d}: trailing whitespace.\n{s}\n", .{ path, line_no, line });
            bad = true;
        }
    }
    if (blank_run > 0 and last_added == line_no) {
        try out.print(a, "{s}:{d}: new blank line at EOF.\n", .{ path, line_no - blank_run + 1 });
        bad = true;
    }
    return bad;
}
