//! Commands that compare the work tree, the index and commits: `status`, `diff`,
//! `ls-files` and `grep` (git's wt-status.c, builtin/diff.c, builtin/ls-files.c and
//! builtin/grep.c).
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const git = @import("git.zig");
const object = @import("object.zig");
const work = @import("work.zig");
const patch = @import("patch.zig");
const revs = @import("revs.zig");
const regex = @import("../regex.zig");
const Ctx = git.Ctx;
const Repo = git.Repo;
const Error = git.Error;
const Item = work.Item;
const Pair = patch.Pair;

/// The work tree's version of each tracked path that still exists.
pub fn workItems(r: *const Repo, known: []const Item) Error![]Item {
    assert(known.len <= max_len);
    assert(r.work != null);
    var out: std.ArrayList(Item) = .empty;
    for (known) |t| {
        // The shell checks out no submodule, and git reports none that is absent as changed.
        if (t.mode == object.mode_submodule) {
            try out.append(r.a, t);
        } else if (try work.workBlob(r, t.path)) |found| {
            var item = found;
            if (found.mode != object.mode_link and t.mode != object.mode_link) item.mode = t.mode;
            try out.append(r.a, item);
        }
    }
    return out.items;
}

/// Tracked paths of both lists, merged by path, the first list winning.
fn union2(a: Allocator, x: []const Item, y: []const Item) Error![]Item {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    var out: std.ArrayList(Item) = .empty;
    try out.appendSlice(a, x);
    const known = try pathSet(a, x);
    for (y) |item| if (!known.contains(item.path)) try out.append(a, item);
    work.sortItems(out.items);
    return out.items;
}

/// Untracked paths for `status`: a directory with no tracked file appears once as `dir/`.
fn untracked(r: *const Repo, index_items: []const Item, collapse: bool) Error![]Bytes {
    assert(index_items.len <= max_len);
    var ig: work.Ignore = .{};
    var out: std.ArrayList(Bytes) = .empty;
    const known = try pathSet(r.a, index_items);
    for (try work.walk(r, &ig)) |f| {
        if (f.ignored or f.dir) continue;
        if (known.contains(f.path)) continue;
        const shown = if (collapse) try collapsed(r.a, index_items, f.path) else f.path;
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1], shown)) continue;
        try out.append(r.a, shown);
        assert(out.items.len > 0);
    }
    return out.items;
}

/// The paths of `items`, so a walk asks about each file at once instead of scanning them.
fn pathSet(a: Allocator, items: []const Item) Error!std.StringHashMapUnmanaged(void) {
    assert(items.len <= max_len);
    var set: std.StringHashMapUnmanaged(void) = .empty;
    try set.ensureTotalCapacity(a, @intCast(items.len));
    for (items) |i| set.putAssumeCapacity(i.path, {});
    assert(set.count() <= items.len);
    return set;
}

fn collapsed(a: Allocator, items: []const Item, path: Bytes) Error!Bytes {
    assert(path.len > 0);
    var at: u32 = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| {
        const dir = path[0 .. slash + 1];
        const holds = for (items) |i| {
            if (std.mem.startsWith(u8, i.path, dir)) break true;
        } else false;
        if (!holds) return a.dupe(u8, dir);
        at = @intCast(slash + 1);
    }
    assert(at <= path.len);
    return path;
}

const StatusFormat = enum { long, short, porcelain };

const StatusOptions = struct {
    format: StatusFormat = .long,
    branch: bool = false,
    untracked: bool = true,
    paths: std.ArrayList(Bytes) = .empty,
};

/// `git status`, with `--short`, `--porcelain` and `--branch`.
pub fn status(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len > 0);
    var o: StatusOptions = .{};
    for (args[1..]) |arg| {
        if (eq(arg, "-s") or eq(arg, "--short")) {
            o.format = .short;
        } else if (eq(arg, "--porcelain") or eq(arg, "--porcelain=v1")) {
            o.format = .porcelain;
        } else if (eq(arg, "-b") or eq(arg, "--branch")) {
            o.branch = true;
        } else if (eq(arg, "-sb") or eq(arg, "-bs")) {
            o.format = .short;
            o.branch = true;
        } else if (eq(arg, "-uno") or eq(arg, "--untracked-files=no")) {
            o.untracked = false;
        } else if (!eq(arg, "--") and arg.len > 0 and arg[0] != '-') try o.paths.append(c.a, arg);
    }
    var r = (try c.needWork()) orelse return 128;
    assert(r.work != null);
    const lines = try statusLines(&r, &o);
    var out: std.ArrayList(u8) = .empty;
    if (o.format == .long) {
        try longStatus(&r, &out, lines);
    } else {
        if (o.branch) try branchLine(&r, &out);
        for (lines) |l| {
            const shown = if (o.format == .short) try work.cwdRelative(&r, l.path) else l.path;
            const from = if (l.from) |f| (if (o.format == .short) try work.cwdRelative(
                &r,
                f,
            ) else f) else null;
            if (from) |f| {
                try out.print(c.a, "{c}{c} {s} -> {s}\n", .{ l.x, l.y, f, shown });
            } else try out.print(c.a, "{c}{c} {s}\n", .{ l.x, l.y, shown });
        }
    }
    try c.write(out.items);
    return 0;
}

const Line = struct { x: u8, y: u8, path: Bytes, from: ?Bytes = null };

fn stagedCode(p: Pair) u8 {
    assert(p.path.len > 0);
    assert(p.old != null or p.new != null);
    if (p.from != null) return 'R';
    if (p.old == null) return 'A';
    return if (p.new == null) 'D' else 'M';
}

fn lineLess(_: void, x: Line, y: Line) bool {
    assert(x.path.len <= max_len);
    assert(y.path.len <= max_len);
    return std.mem.lessThan(u8, x.path, y.path);
}

fn statusLines(r: *Repo, o: *const StatusOptions) Error![]Line {
    assert(r.work != null);
    assert(r.git_dir[0] == '/');
    const head = try work.headItems(r);
    const idx = try work.indexItems(r.a, try r.readIndex());
    const staged = try patch.renames(r.a, try patch.compare(r.a, head, idx));
    const unstaged = try patch.compare(r.a, idx, try workItems(r, idx));
    const spec = try work.pathspec(r, o.paths.items);
    var map: std.StringArrayHashMapUnmanaged(Line) = .empty;
    for (staged) |p| {
        if (!try spec.matches(r.a, p.path)) continue;
        const x = stagedCode(p);
        try map.put(r.a, p.path, .{ .x = x, .y = ' ', .path = p.path, .from = p.from });
    }
    for (unstaged) |p| {
        if (!try spec.matches(r.a, p.path)) continue;
        const y: u8 = if (p.new == null) 'D' else 'M';
        const slot = try map.getOrPut(r.a, p.path);
        if (!slot.found_existing) slot.value_ptr.* = .{ .x = ' ', .y = y, .path = p.path };
        slot.value_ptr.y = y;
    }
    var out: std.ArrayList(Line) = .empty;
    try out.appendSlice(r.a, map.values());
    std.mem.sort(Line, out.items, {}, lineLess);
    if (o.untracked) {
        for (try untracked(r, idx, true)) |p| {
            if (try spec.matches(r.a, p)) try out.append(r.a, .{ .x = '?', .y = '?', .path = p });
        }
    }
    return out.items;
}

fn eq(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

/// `## main...origin/main [ahead 1]`, as wt-status.c's `wt_shortstatus_print_tracking`.
fn branchLine(r: *const Repo, out: *std.ArrayList(u8)) Error!void {
    assert(r.git_dir.len > 0);
    const ref = r.headRef() orelse return out.appendSlice(r.a, "## HEAD (no branch)\n");
    const name = shortRef(ref);
    if (r.head() == null) return out.print(r.a, "## No commits yet on {s}\n", .{name});
    try out.print(r.a, "## {s}", .{name});
    if (try revs.upstream(r, name)) |up| {
        try out.print(r.a, "...{s}", .{up.name});
        if (up.ahead > 0 and up.behind > 0) {
            try out.print(r.a, " [ahead {d}, behind {d}]", .{ up.ahead, up.behind });
        } else if (up.ahead > 0) {
            try out.print(r.a, " [ahead {d}]", .{up.ahead});
        } else if (up.behind > 0) try out.print(r.a, " [behind {d}]", .{up.behind});
    }
    try out.append(r.a, '\n');
    assert(out.items.len > 0);
}

pub fn shortRef(ref: Bytes) Bytes {
    assert(ref.len <= max_len);
    assert(ref.len > 0);
    if (std.mem.startsWith(u8, ref, "refs/heads/")) return ref[11..];
    if (std.mem.startsWith(u8, ref, "refs/remotes/")) return ref[13..];
    if (std.mem.startsWith(u8, ref, "refs/tags/")) return ref[10..];
    return ref;
}

fn longStatus(r: *const Repo, out: *std.ArrayList(u8), lines: []const Line) Error!void {
    assert(lines.len <= max_len);
    const a = r.a;
    if (r.headRef()) |ref| {
        try out.print(a, "On branch {s}\n", .{shortRef(ref)});
    } else try out.appendSlice(a, "HEAD detached\n");
    if (r.head() == null) try out.appendSlice(a, "\nNo commits yet\n");
    var staged: std.ArrayList(u8) = .empty;
    var unstaged: std.ArrayList(u8) = .empty;
    var others: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        const p = try work.cwdRelative(r, l.path);
        if (l.x == '?') {
            try others.print(a, "\t{s}\n", .{p});
            continue;
        }
        if (l.x != ' ') try staged.print(a, "\t{s}   {s}\n", .{ verb(l.x), p });
        if (l.y != ' ') try unstaged.print(a, "\t{s}   {s}\n", .{ verb(l.y), p });
    }
    if (staged.items.len > 0) {
        try out.appendSlice(
            a,
            "Changes to be committed:\n  (use \"git restore --staged <file>...\" to unstage)\n",
        );
        try out.appendSlice(a, staged.items);
        assert(out.items.len >= staged.items.len);
        try out.append(a, '\n');
    }
    if (unstaged.items.len > 0) {
        try out.appendSlice(
            a,
            "Changes not staged for commit:\n" ++
                "  (use \"git add <file>...\" to update what will be committed)\n" ++
                "  (use \"git restore <file>...\" to discard changes in working directory)\n",
        );
        try out.appendSlice(a, unstaged.items);
        try out.append(a, '\n');
    }
    if (others.items.len > 0) {
        try out.appendSlice(
            a,
            "Untracked files:\n" ++
                "  (use \"git add <file>...\" to include in what will be committed)\n",
        );
        try out.appendSlice(a, others.items);
        try out.append(a, '\n');
    }
    try cleanTail(a, out, staged.items.len > 0, unstaged.items.len > 0, others.items.len > 0);
}

fn cleanTail(
    a: Allocator,
    out: *std.ArrayList(u8),
    staged: bool,
    unstaged: bool,
    others: bool,
) Error!void {
    assert(out.items.len > 0);
    assert(out.items.len <= max_len);
    if (staged) return;
    if (unstaged) return out.appendSlice(
        a,
        "no changes added to commit (use \"git add\" and/or \"git commit -a\")\n",
    );
    if (others) return out.appendSlice(
        a,
        "nothing added to commit but untracked files present (use \"git add\" to track)\n",
    );
    try out.appendSlice(a, "nothing to commit, working tree clean\n");
}

fn verb(x: u8) Bytes {
    assert(x != ' ');
    assert(x != '?');
    return switch (x) {
        'A' => "new file:",
        'D' => "deleted: ",
        'R' => "renamed: ",
        else => "modified:",
    };
}

const DiffFormat = enum { patch, stat, name_only, name_status, check, quiet, numstat };

const DiffOptions = struct {
    format: DiffFormat = .patch,
    cached: bool = false,
    exit_code: bool = false,
    context: u32 = 3,
    revs: std.ArrayList(Bytes) = .empty,
    paths: std.ArrayList(Bytes) = .empty,
};

fn diffArgs(c: *Ctx, args: []const Bytes, o: *DiffOptions) Error!void {
    assert(args.len > 0);
    var dash = false;
    for (args[1..]) |arg| {
        if (dash) {
            try o.paths.append(c.a, arg);
        } else if (eq(arg, "--")) {
            dash = true;
        } else if (eq(arg, "--cached") or eq(arg, "--staged")) {
            o.cached = true;
        } else if (eq(arg, "--stat")) {
            o.format = .stat;
        } else if (eq(arg, "--name-only")) {
            o.format = .name_only;
        } else if (eq(arg, "--name-status")) {
            o.format = .name_status;
        } else if (eq(arg, "--numstat")) {
            o.format = .numstat;
        } else if (eq(arg, "--check")) {
            o.format = .check;
        } else if (eq(arg, "--quiet")) {
            o.format = .quiet;
            o.exit_code = true;
        } else if (eq(arg, "--exit-code")) {
            o.exit_code = true;
        } else if (std.mem.startsWith(u8, arg, "--unified=") or std.mem.startsWith(u8, arg, "-U")) {
            const n = arg[(std.mem.findScalar(u8, arg, '=') orelse 1) + 1 ..];
            o.context = std.fmt.parseInt(u32, n, 10) catch 3;
        } else if (arg.len > 0 and arg[0] == '-') {
            continue;
        } else try o.revs.append(c.a, arg);
    }
    assert(o.revs.items.len <= args.len);
}

/// `git diff`: the work tree against the index, `--cached` the index against HEAD, and
/// one or two revisions against the work tree or each other.
pub fn diff(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var o: DiffOptions = .{};
    try diffArgs(c, args, &o);
    var r = (try c.need()) orelse return 128;
    var revs_list = o.revs;
    // A name that is no revision but a path starts the paths, as `git diff file` does.
    while (revs_list.items.len > 0 and (try revs.resolve(
        &r,
        revs_list.items[revs_list.items.len - 1],
    )) == null) {
        try o.paths.insert(c.a, 0, revs_list.pop().?);
    }
    const sides = (try diffSides(c, &r, &o, revs_list.items)) orelse return 128;
    const spec = try work.pathspec(&r, o.paths.items);
    var pairs: std.ArrayList(Pair) = .empty;
    for (try patch.compare(c.a, sides.old, sides.new)) |p| {
        if (try spec.matches(c.a, p.path)) try pairs.append(c.a, p);
    }
    return show(c, &r, &o, pairs.items, sides.sources);
}

const Sides = struct { old: []const Item, new: []const Item, sources: [2]patch.Source };

fn diffSides(c: *Ctx, r: *Repo, o: *const DiffOptions, names: []const Bytes) Error!?Sides {
    assert(names.len <= max_len);
    assert(r.git_dir.len > 0);
    const idx = try work.indexItems(c.a, try r.readIndex());
    if (names.len >= 2 or (names.len == 1 and std.mem.find(u8, names[0], "..") != null)) {
        const range = try revs.pair(r, names) orelse return badRevision(c, names[0]);
        return .{
            .old = try work.treeItems(r, range[0]),
            .new = try work.treeItems(r, range[1]),
            .sources = .{ .objects, .objects },
        };
    }
    if (r.work == null and !o.cached) {
        _ = c.fatal("this operation must be run in a work tree", .{});
        return null;
    }
    if (names.len == 1) {
        const oid = (try revs.resolve(r, names[0])) orelse return badRevision(c, names[0]);
        const old = try work.treeItems(r, oid);
        if (o.cached) return .{ .old = old, .new = idx, .sources = .{ .objects, .objects } };
        const known = try union2(c.a, idx, old);
        return .{ .old = old, .new = try workItems(r, known), .sources = .{ .objects, .work } };
    }
    if (o.cached) {
        return .{ .old = try work.headItems(r), .new = idx, .sources = .{ .objects, .objects } };
    }
    return .{ .old = idx, .new = try workItems(r, idx), .sources = .{ .objects, .work } };
}

fn badRevision(c: *Ctx, name: Bytes) ?Sides {
    assert(name.len <= max_len);
    _ = c.fatal(
        "ambiguous argument '{s}': unknown revision or path not in the working tree.",
        .{name},
    );
    assert(c.cwd.len > 0);
    return null;
}

fn show(
    c: *Ctx,
    r: *const Repo,
    o: *const DiffOptions,
    pairs: []const Pair,
    sources: [2]patch.Source,
) Error!u8 {
    assert(pairs.len <= max_len);
    assert(r.git_dir.len > 0);
    var out: std.ArrayList(u8) = .empty;
    var code: u8 = 0;
    switch (o.format) {
        .patch => for (pairs) |p| try patch.patch(r, &out, p, sources, o.context),
        .stat => try patch.stat(r, &out, pairs, sources),
        .name_only => for (pairs) |p| try out.print(c.a, "{s}\n", .{p.path}),
        .name_status => for (pairs) |p| {
            const k: u8 = if (p.old == null) 'A' else if (p.new == null) 'D' else 'M';
            try out.print(c.a, "{c}\t{s}\n", .{ k, p.path });
        },
        .numstat => for (pairs, try patch.counts(r, pairs, sources)) |p, n| {
            try out.print(c.a, "{d}\t{d}\t{s}\n", .{ n[0], n[1], p.path });
        },
        .check => if (try patch.check(r, &out, pairs, sources)) {
            code = 2;
        },
        .quiet => {},
    }
    try c.write(out.items);
    if (o.exit_code and pairs.len > 0) return 1;
    return code;
}

/// `git ls-files`: tracked paths, or with `--others` untracked ones, from the working
/// directory down and relative to it.
pub fn lsFiles(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var others = false;
    var standard = false;
    var modified = false;
    var deleted = false;
    var paths: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| {
        if (eq(arg, "-o") or eq(arg, "--others")) {
            others = true;
        } else if (eq(arg, "--exclude-standard")) {
            standard = true;
        } else if (eq(arg, "-m") or eq(arg, "--modified")) {
            modified = true;
        } else if (eq(arg, "-d") or eq(arg, "--deleted")) {
            deleted = true;
        } else if (arg.len > 0 and arg[0] != '-') try paths.append(c.a, arg);
    }
    var r = (try c.need()) orelse return 128;
    if (r.work == null and (others or modified or deleted)) {
        return c.fatal("this operation must be run in a work tree", .{});
    }
    const idx = try work.indexItems(c.a, try r.readIndex());
    const spec = try work.pathspec(&r, paths.items);
    var list: std.ArrayList(Bytes) = .empty;
    if (others) {
        var ig: work.Ignore = .{};
        const known = try pathSet(c.a, idx);
        for (try work.walk(&r, &ig)) |f| {
            if (f.dir or known.contains(f.path)) continue;
            if (standard and f.ignored) continue;
            try list.append(c.a, f.path);
        }
    } else if (modified or deleted) {
        for (try patch.compare(c.a, idx, try workItems(&r, idx))) |p| {
            if ((deleted and p.new == null) or (modified)) try list.append(c.a, p.path);
        }
    } else for (idx) |i| try list.append(c.a, i.path);
    var out: std.ArrayList(u8) = .empty;
    for (list.items) |p| {
        if (!std.mem.startsWith(u8, p, r.prefix) or !try spec.matches(c.a, p)) continue;
        try out.print(c.a, "{s}\n", .{p[r.prefix.len..]});
    }
    try c.write(out.items);
    return 0;
}

const GrepOptions = struct {
    numbers: bool = false,
    fold: bool = false,
    names: bool = false,
    count: bool = false,
    invert: bool = false,
    extended: bool = false,
    fixed: bool = false,
    pattern: ?Bytes = null,
    paths: std.ArrayList(Bytes) = .empty,
};

fn grepArgs(c: *Ctx, args: []const Bytes, o: *GrepOptions) Error!void {
    assert(args.len > 0);
    var dash = false;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        // An empty argument is a pattern or a path, as `git grep ''` matches every line.
        if (dash or arg.len == 0 or arg[0] != '-') {
            if (!dash and o.pattern == null) o.pattern = arg else try o.paths.append(c.a, arg);
        } else if (eq(arg, "--")) {
            dash = true;
        } else if (eq(arg, "-e") and i + 1 < args.len) {
            i += 1;
            o.pattern = args[i];
        } else for (arg[1..]) |f| switch (f) {
            'n' => o.numbers = true,
            'i' => o.fold = true,
            'l' => o.names = true,
            'c' => o.count = true,
            'v' => o.invert = true,
            'E' => o.extended = true,
            'F' => o.fixed = true,
            else => {},
        };
    }
    assert(i >= args.len);
}

/// `git grep`: tracked files of the work tree below the working directory.
pub fn grep(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var o: GrepOptions = .{};
    try grepArgs(c, args, &o);
    const pattern = o.pattern orelse return c.fatal("no pattern given", .{});
    var r = (try c.needWork()) orelse return 128;
    const source = if (o.fixed) try escapeFixed(
        c.a,
        pattern,
    ) else if (o.extended) pattern else try regex.fromBasic(c.a, pattern);
    const re = regex.compile(c.a, source, o.fold) catch return c.fatal(
        "invalid pattern: {s}",
        .{pattern},
    );
    const spec = try work.pathspec(&r, o.paths.items);
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    for (try r.readIndex()) |e| {
        if (!std.mem.startsWith(u8, e.path, r.prefix) or !try spec.matches(c.a, e.path)) continue;
        const data = r.readFile(try r.workPath(e.path)) orelse continue;
        if (try grepFile(c.a, &out, &o, re, e.path[r.prefix.len..], data)) found = true;
    }
    try c.write(out.items);
    return if (found) 0 else 1;
}

fn grepFile(
    a: Allocator,
    out: *std.ArrayList(u8),
    o: *const GrepOptions,
    re: regex.Regex,
    name: Bytes,
    data: Bytes,
) Error!bool {
    assert(name.len > 0);
    assert(data.len <= max_len);
    var hits: u32 = 0;
    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break;
        n += 1;
        const hit = (try regex.search(a, re, line)) != null;
        if (hit == o.invert) continue;
        hits += 1;
        if (o.names or o.count) continue;
        if (o.numbers) {
            try out.print(a, "{s}:{d}:{s}\n", .{ name, n, line });
        } else try out.print(a, "{s}:{s}\n", .{ name, line });
    }
    if (hits > 0 and o.names) try out.print(a, "{s}\n", .{name});
    if (hits > 0 and o.count) try out.print(a, "{s}:{d}\n", .{ name, hits });
    return hits > 0;
}

fn escapeFixed(a: Allocator, text: Bytes) Error!Bytes {
    assert(text.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (std.mem.findScalar(u8, "\\^$.[]|()*+?{}", ch) != null) try out.append(a, '\\');
        try out.append(a, ch);
    }
    assert(out.items.len >= text.len);
    return out.items;
}
