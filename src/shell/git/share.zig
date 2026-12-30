//! `stash`, `remote`, `push` and `rebase`, after git's builtin/stash.c, builtin/remote.c,
//! builtin/push.c with transport to a local repository, and the merge backend of
//! builtin/rebase.c with a file-level three-way merge.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const git = @import("git.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const work = @import("work.zig");
const patch = @import("patch.zig");
const revs = @import("revs.zig");
const changes = @import("changes.zig");
const history = @import("history.zig");
const repo_mod = @import("repo.zig");
const Ctx = git.Ctx;
const Repo = git.Repo;
const Error = git.Error;
const Item = work.Item;
const Oid = object.Oid;

fn eq(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

fn headLabel(r: *const Repo) Error!Bytes {
    assert(r.git_dir.len > 0);
    assert(r.git_dir[0] == '/');
    const oid = r.head() orelse return error.Missing;
    const c = try r.commit(oid);
    const where = if (r.headRef()) |ref| changes.shortRef(ref) else "(no branch)";
    return r.a.print(
        "{s}: {s} {s}",
        .{ where, try revs.abbrev(r, oid), history.subject(r.a, c.message) },
    );
}

/// The stash reflog, oldest first: one `OLD NEW SIGN\tMESSAGE` line per entry.
fn stashLog(r: *const Repo) Error![]Bytes {
    assert(r.git_dir.len > 0);
    const text = r.readFile(try r.path("logs/refs/stash")) orelse return &.{};
    var out: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (line.len > 82) try out.append(r.a, line);
    assert(out.items.len <= text.len);
    return out.items;
}

fn writeStashLog(r: *const Repo, lines: []const Bytes) Error!void {
    assert(lines.len <= max_len);
    assert(r.git_dir[0] == '/');
    if (lines.len == 0) {
        r.remove(try r.path("logs/refs/stash"));
        r.remove(try r.path("refs/stash"));
        return;
    }
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| try out.print(r.a, "{s}\n", .{l});
    try r.writeFile(try r.path("logs/refs/stash"), out.items);
    const last = lines[lines.len - 1];
    try r.writeFile(try r.path("refs/stash"), try r.a.print("{s}\n", .{last[41..81]}));
}

/// `git stash [push] [-q] [-m MSG]`, `list`, `pop`, `apply`, `drop` and `show`.
pub fn stash(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.needWork()) orelse return 128;
    var quiet = false;
    var message: ?Bytes = null;
    var sub: Bytes = "push";
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (eq(arg, "-m") and i + 1 < args.len) {
            i += 1;
            message = args[i];
        } else if (arg.len > 0 and arg[0] != '-' and i == 1) sub = arg;
    }
    if (eq(sub, "push") or eq(sub, "save")) return stashPush(c, &r, quiet, message);
    if (eq(sub, "list")) {
        const lines = try stashLog(&r);
        var out: std.ArrayList(u8) = .empty;
        var k = lines.len;
        while (k > 0) {
            k -= 1;
            const tab = std.mem.findScalar(u8, lines[k], '\t') orelse continue;
            try out.print(
                c.a,
                "stash@{{{d}}}: {s}\n",
                .{ lines.len - 1 - k, lines[k][tab + 1 ..] },
            );
        }
        try c.write(out.items);
        return 0;
    }
    if (eq(sub, "pop") or eq(sub, "apply")) return stashApply(c, &r, eq(sub, "pop"), quiet);
    if (eq(sub, "drop")) return stashDrop(c, &r, quiet);
    if (eq(sub, "show")) {
        const top = r.resolveRef("refs/stash") orelse return c.fatal(
            "No stash entries found.",
            .{},
        );
        const w = try r.commit(top);
        if (w.parents.len < 2) return notStash(c);
        const pairs = try patch.compare(
            c.a,
            try work.treeItems(&r, w.parents[0]),
            try work.flatten(&r, w.tree),
        );
        var out: std.ArrayList(u8) = .empty;
        try patch.stat(&r, &out, pairs, .{ .objects, .objects });
        try c.write(out.items);
        return 0;
    }
    c.err("error: unknown subcommand: `{s}'\n", .{sub});
    return 129;
}

/// Fails a stash entry whose commit lacks the parents `git stash push` writes, HEAD and the index.
/// `git update-ref` or a pushed repository can leave one.
fn notStash(c: *Ctx) u8 {
    assert(c.cwd.len > 0);
    return c.fatal("'refs/stash@{{0}}' is not a stash-like commit", .{});
}

fn stashPush(c: *Ctx, r: *Repo, quiet: bool, message: ?Bytes) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    const head = r.head() orelse return c.fatal("You do not have the initial commit yet", .{});
    const head_items = try work.headItems(r);
    const idx = try work.indexItems(c.a, try r.readIndex());
    const here = try changes.workItems(r, idx);
    const staged = try patch.compare(c.a, head_items, idx);
    const unstaged = try patch.compare(c.a, idx, here);
    if (staged.len == 0 and unstaged.len == 0) {
        if (!quiet) try c.write("No local changes to save\n");
        return 0;
    }
    const label = try headLabel(r);
    const who = git.identity(c, r, "COMMITTER") orelse return c.fatal(
        "unable to auto-detect email address",
        .{},
    );
    const index_tree = try work.writeTree(r, idx);
    const i_commit = try r.writeObject(
        .commit,
        try object.encodeCommit(
            c.a,
            .{
                .tree = index_tree,
                .parents = &.{head},
                .author = who,
                .committer = who,
                .message = try c.a.print("index on {s}\n", .{label}),
            },
        ),
    );
    const text = if (message) |m| try c.a.print(
        "On {s}: {s}",
        .{ changes.shortRef(r.headRef() orelse "HEAD"), m },
    ) else try c.a.print("WIP on {s}", .{label});
    for (here) |item| {
        if (item.mode == object.mode_submodule or r.hasObject(item.oid)) continue;
        _ = try r.writeObject(.blob, try patch.content(r, item, .work));
    }
    const w_tree = try work.writeTree(r, here);
    const w_commit = try r.writeObject(
        .commit,
        try object.encodeCommit(
            c.a,
            .{
                .tree = w_tree,
                .parents = &.{ head, i_commit },
                .author = who,
                .committer = who,
                .message = try c.a.print("{s}\n", .{text}),
            },
        ),
    );
    var lines: std.ArrayList(Bytes) = .empty;
    try lines.appendSlice(c.a, try stashLog(r));
    const old = r.resolveRef("refs/stash") orelse object.zero;
    try lines.append(
        c.a,
        try c.a.print(
            "{s} {s} {s}\t{s}",
            .{ &object.hex(old), &object.hex(w_commit), try who.line(c.a), text },
        ),
    );
    try writeStashLog(r, lines.items);
    try resetTo(r, head_items, here);
    if (!quiet) try c.out("Saved working directory and index state {s}\n", .{text});
    return 0;
}

/// Writes a tree's files over the work tree and the index, and removes the files only
/// `extra` holds.
fn resetTo(r: *const Repo, items: []const Item, extra: []const Item) Error!void {
    assert(r.work != null);
    var entries: std.ArrayList(index.Entry) = .empty;
    for (items) |i| {
        try entries.append(r.a, .{ .path = i.path, .oid = i.oid, .mode = i.mode, .size = 0 });
        if (try work.holds(r, i)) continue;
        try r.writeFile(try r.workPath(i.path), try r.read(i.oid, .blob));
    }
    for (extra) |e| {
        const kept = for (items) |i| {
            if (eq(i.path, e.path)) break true;
        } else false;
        if (!kept) r.remove(try r.workPath(e.path));
    }
    try r.writeIndex(entries.items);
    assert(entries.items.len == items.len);
}

fn stashApply(c: *Ctx, r: *Repo, pop: bool, quiet: bool) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    const top = r.resolveRef("refs/stash") orelse {
        c.err("No stash entries found.\n", .{});
        return 1;
    };
    const w = try r.commit(top);
    if (w.parents.len < 2) return notStash(c);
    const base_items = try work.treeItems(r, w.parents[0]);
    const index_items = try work.treeItems(r, w.parents[1]);
    const stashed = try work.flatten(r, w.tree);
    var entries: std.ArrayList(index.Entry) = .empty;
    for (try r.readIndex()) |e| try entries.append(c.a, e);
    for (try patch.compare(c.a, base_items, stashed)) |p| {
        if (p.new) |n| {
            try r.writeFile(try r.workPath(p.path), try r.read(n.oid, .blob));
        } else r.remove(try r.workPath(p.path));
    }
    for (try patch.compare(c.a, base_items, index_items)) |p| {
        if (p.old == null) if (p.new) |n| try entries.append(
            c.a,
            .{ .path = n.path, .oid = n.oid, .mode = n.mode, .size = 0 },
        );
    }
    try r.writeIndex(entries.items);
    if (!quiet) _ = try changes.status(c, &.{"status"});
    if (pop) return stashDrop(c, r, quiet);
    return 0;
}

fn stashDrop(c: *Ctx, r: *Repo, quiet: bool) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    const lines = try stashLog(r);
    if (lines.len == 0) {
        c.err("No stash entries found.\n", .{});
        return 1;
    }
    const top = lines[lines.len - 1];
    try writeStashLog(r, lines[0 .. lines.len - 1]);
    if (!quiet) try c.out("Dropped refs/stash@{{0}} ({s})\n", .{top[41..81]});
    return 0;
}

/// `git remote [-v]`, `add NAME URL`, `remove NAME` and `get-url NAME`.
pub fn remote(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.need()) orelse return 128;
    var verbose = false;
    var words: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| {
        if (eq(arg, "-v") or eq(arg, "--verbose")) {
            verbose = true;
        } else if (arg.len > 0 and arg[0] != '-') try words.append(c.a, arg);
    }
    const w = words.items;
    if (w.len >= 3 and eq(w[0], "add")) {
        if (r.config(try c.a.print("remote.{s}.url", .{w[1]})) != null)
            return c.fatal("remote {s} already exists.", .{w[1]});
        try r.setConfig(try c.a.print("remote.{s}.url", .{w[1]}), w[2]);
        try r.setConfig(
            try c.a.print("remote.{s}.fetch", .{w[1]}),
            try c.a.print("+refs/heads/*:refs/remotes/{s}/*", .{w[1]}),
        );
        return 0;
    }
    if (w.len >= 2 and eq(w[0], "get-url")) {
        const url = r.config(try c.a.print("remote.{s}.url", .{w[1]})) orelse
            return c.fatal("No such remote '{s}'", .{w[1]});
        try c.out("{s}\n", .{url});
        return 0;
    }
    var out: std.ArrayList(u8) = .empty;
    for (try remoteNames(&r)) |name| {
        const url = r.config(try c.a.print("remote.{s}.url", .{name})) orelse "";
        if (verbose) {
            try out.print(c.a, "{s}\t{s} (fetch)\n{s}\t{s} (push)\n", .{ name, url, name, url });
        } else try out.print(c.a, "{s}\n", .{name});
    }
    try c.write(out.items);
    return 0;
}

fn remoteNames(r: *const Repo) Error![]Bytes {
    assert(r.git_dir.len > 0);
    const text = r.readFile(try r.path("config")) orelse return &.{};
    var out: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, "[remote \"")) continue;
        const end = std.mem.findScalarPos(u8, line, 9, '"') orelse continue;
        try out.append(r.a, line[9..end]);
    }
    assert(out.items.len <= text.len);
    return out.items;
}

/// Copies every object a commit reaches that the other repository lacks.
fn copyObjects(from: *const Repo, to: *const Repo, tip: Oid) Error!void {
    assert(from.git_dir.len > 0);
    assert(to.git_dir.len > 0);
    var stack: std.ArrayList(Oid) = .empty;
    try stack.append(from.a, tip);
    var steps: u32 = 0;
    while (stack.pop()) |oid| : (steps += 1) {
        if (steps >= revs.max_commits) return error.Limit;
        if (to.hasObject(oid)) continue;
        const o = try from.readObject(oid);
        _ = try to.writeObject(o.kind, o.data);
        switch (o.kind) {
            .commit => {
                const cm = object.parseCommit(from.a, o.data) catch return error.Corrupt;
                try stack.append(from.a, cm.tree);
                try stack.appendSlice(from.a, cm.parents);
            },
            .tree => for (object.parseTree(from.a, o.data) catch return error.Corrupt) |e|
                try stack.append(from.a, e.oid),
            else => {},
        }
    }
}

/// The repository a remote's URL names, relative to the work tree's top.
fn openRemote(c: *Ctx, r: *const Repo, url: Bytes) Error!?Repo {
    assert(url.len > 0);
    const local = if (std.mem.startsWith(u8, url, "file://")) url["file://".len..] else url;
    const base = r.work orelse r.git_dir;
    const path = if (local.len > 0 and local[0] == '/') local else try c.sh.resolve(
        c.a,
        try c.a.print("{s}/{s}", .{ base, local }),
    );
    // As git's enter_repo, the remote is the path itself or the path with `.git`, never a
    // repository that holds the path.
    for ([_]Bytes{ path, try c.a.print("{s}.git", .{path}) }) |candidate| {
        const found = (try repo_mod.discover(c.sh, c.a, candidate)) orelse continue;
        assert(found.git_dir.len > 0);
        if (eq(found.work orelse found.git_dir, candidate)) return found;
    }
    return null;
}

/// Fails a remote that needs a network transport as git 2.55.0 without its remote helpers
/// or ssh does, with status 128. The shell has no transport, so it never reaches a host.
/// Returns null for a path on the volume.
fn refuseTransport(c: *Ctx, url: Bytes) ?u8 {
    assert(url.len > 0);
    assert(url.len <= max_len);
    if (std.mem.find(u8, url, "://")) |k| {
        const scheme = url[0..k];
        if (eq(scheme, "file")) return null;
        if (!eq(scheme, "ssh") and !eq(scheme, "git+ssh") and !eq(scheme, "ssh+git")) {
            c.err("git: 'remote-{s}' is not a git command. See 'git --help'.\n", .{scheme});
            return c.fatal("remote helper '{s}' aborted session", .{scheme});
        }
    } else {
        // The scp form `HOST:PATH` has its colon before any slash.
        const colon = std.mem.findScalar(u8, url, ':') orelse return null;
        const slash = std.mem.findScalar(u8, url, '/') orelse url.len;
        if (colon > slash) return null;
    }
    c.err("error: cannot run ssh: No such file or directory\n", .{});
    return c.fatal("unable to fork", .{});
}

/// `git push [-q] [-u] [REMOTE [BRANCH...]]` to a repository on the volume.
pub fn push(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.need()) orelse return 128;
    var quiet = false;
    var track = false;
    var words: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| {
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (eq(arg, "-u") or eq(arg, "--set-upstream")) {
            track = true;
        } else if (arg.len > 0 and arg[0] != '-') try words.append(c.a, arg);
    }
    const current = changes.shortRef(
        r.headRef() orelse return c.fatal("You are not currently on a branch.", .{}),
    );
    const remote_name = if (words.items.len > 0) words.items[0] else r.config(
        try c.a.print("branch.{s}.remote", .{current}),
    ) orelse "origin";
    if (words.items.len < 2 and !track and r.config(
        try c.a.print("branch.{s}.merge", .{current}),
    ) == null) {
        return c.fatal(
            "The current branch {s} has no upstream branch.\n" ++
                "To push the current branch and set the remote as upstream, use\n\n" ++
                "    git push --set-upstream {s} {s}\n",
            .{ current, remote_name, current },
        );
    }
    const url = r.config(try c.a.print("remote.{s}.url", .{remote_name})) orelse remote_name;
    if (refuseTransport(c, url)) |status| return status;
    const there = (try openRemote(c, &r, url)) orelse {
        _ = c.fatal("'{s}' does not appear to be a git repository", .{remote_name});
        return c.fatal(
            "Could not read from remote repository.\n\n" ++
                "Please make sure you have the correct access rights\nand the repository exists.",
            .{},
        );
    };
    const specs: []const Bytes = if (words.items.len > 1) words.items[1..] else &.{current};
    var report: std.ArrayList(u8) = .empty;
    var code: u8 = 0;
    for (specs) |spec| {
        if (try pushOne(c, &r, &there, remote_name, spec, &report)) code = 1;
        if (track) {
            const colon = std.mem.findScalar(u8, spec, ':');
            const src = if (colon) |k| spec[0..k] else spec;
            const dst = if (colon) |k| spec[k + 1 ..] else spec;
            try r.setConfig(try c.a.print("branch.{s}.remote", .{src}), remote_name);
            try r.setConfig(
                try c.a.print("branch.{s}.merge", .{src}),
                try c.a.print("refs/heads/{s}", .{dst}),
            );
            if (!quiet) try c.out(
                "branch '{s}' set up to track '{s}/{s}'.\n",
                .{ src, remote_name, dst },
            );
        }
    }
    if (!quiet or code != 0) c.err(
        "To {s}\n{s}",
        .{ url, report.items },
    );
    return code;
}

/// Pushes one `SRC[:DST]`. Returns whether the remote refused it.
fn pushOne(
    c: *Ctx,
    r: *const Repo,
    there: *const Repo,
    remote_name: Bytes,
    spec: Bytes,
    report: *std.ArrayList(u8),
) Error!bool {
    assert(spec.len > 0);
    assert(there.git_dir.len > 0);
    const colon = std.mem.findScalar(u8, spec, ':');
    const src = if (colon) |k| spec[0..k] else spec;
    const dst = if (colon) |k| spec[k + 1 ..] else spec;
    const oid = (try revs.resolve(r, src)) orelse {
        _ = c.fatal("src refspec {s} does not match any", .{src});
        return true;
    };
    const dst_ref = try c.a.print("refs/heads/{s}", .{dst});
    const old = there.resolveRef(dst_ref);
    if (old) |o| {
        if (std.mem.eql(u8, &o, &oid)) {
            try report.appendSlice(c.a, "Everything up-to-date\n");
            return false;
        }
        const ancestors = try revs.reach(r, &.{oid});
        const ff = for (ancestors) |x| {
            if (std.mem.eql(u8, &x, &o)) break true;
        } else false;
        if (!ff) {
            try report.print(
                c.a,
                " ! [rejected]        {s} -> {s} (non-fast-forward)\n",
                .{ src, dst },
            );
            return true;
        }
    }
    try copyObjects(r, there, oid);
    try there.updateRef(dst_ref, oid);
    try r.updateRef(try c.a.print("refs/remotes/{s}/{s}", .{ remote_name, dst }), oid);
    if (old) |o| {
        try report.print(
            c.a,
            "   {s}..{s}  {s} -> {s}\n",
            .{ object.hex(o)[0..7], object.hex(oid)[0..7], src, dst },
        );
    } else try report.print(c.a, " * [new branch]      {s} -> {s}\n", .{ src, dst });
    return false;
}

/// `git rebase [-q] UPSTREAM`: replays the branch's own commits onto UPSTREAM.
pub fn rebase(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.needWork()) orelse return 128;
    var quiet = false;
    var upstream: ?Bytes = null;
    for (args[1..]) |arg| {
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (arg.len > 0 and arg[0] != '-') upstream = arg;
    }
    const name = upstream orelse return c.fatal(
        "no upstream configured for the current branch",
        .{},
    );
    const onto = (try revs.resolve(&r, name)) orelse return c.fatal(
        "invalid upstream '{s}'",
        .{name},
    );
    const head = r.head() orelse return c.fatal("no commits yet", .{});
    const picks = try revs.walk(&r, &.{head}, &.{onto});
    std.mem.reverse(Oid, picks);
    const from_items = try work.headItems(&r);
    var tip = onto;
    for (picks) |pick| {
        tip = (try replay(c, &r, tip, pick)) orelse {
            c.err(
                "error: could not apply {s}... {s}\n",
                .{ try revs.abbrev(&r, pick), history.subject(c.a, (try r.commit(pick)).message) },
            );
            return 1;
        };
    }
    const to_items = try work.treeItems(&r, tip);
    try resetTo(&r, to_items, from_items);
    try r.advance(tip);
    if (!quiet) c.err("Successfully rebased and updated {s}.\n", .{r.headRef() orelse "HEAD"});
    return 0;
}

/// Whether two sides hold the same blob, or both lack the path.
fn sameItem(x: ?Item, y: ?Item) bool {
    if (x == null or y == null) return x == null and y == null;
    assert(x.?.path.len > 0);
    assert(y.?.path.len > 0);
    return std.mem.eql(u8, &x.?.oid, &y.?.oid);
}

/// One commit on a new base: each file takes the side that changed it, and a file both
/// sides changed differently stops the rebase.
fn replay(c: *Ctx, r: *const Repo, base: Oid, pick: Oid) Error!?Oid {
    assert(r.git_dir.len > 0);
    const cm = try r.commit(pick);
    const parent = if (cm.parents.len > 0) try work.treeItems(r, cm.parents[0]) else &.{};
    const theirs = try work.flatten(r, cm.tree);
    const ours = try work.treeItems(r, base);
    var merged: std.ArrayList(Item) = .empty;
    try merged.appendSlice(c.a, ours);
    assert(merged.items.len >= ours.len);
    for (try patch.compare(c.a, parent, theirs)) |p| {
        const at = for (merged.items, 0..) |m, k| {
            if (eq(m.path, p.path)) break k;
        } else null;
        const mine: ?Item = if (at) |k| merged.items[k] else null;
        const same_as_base = sameItem(mine, p.old);
        const same_as_theirs = sameItem(mine, p.new);
        if (!same_as_base and !same_as_theirs) return null;
        if (at) |k| _ = merged.orderedRemove(k);
        if (p.new) |n| try merged.append(c.a, n);
    }
    work.sortItems(merged.items);
    const tree = try work.writeTree(r, merged.items);
    const committer = git.identity(c, r, "COMMITTER") orelse cm.committer;
    const data = try object.encodeCommit(
        c.a,
        .{
            .tree = tree,
            .parents = &.{base},
            .author = cm.author,
            .committer = committer,
            .message = cm.message,
        },
    );
    return try r.writeObject(.commit, data);
}
