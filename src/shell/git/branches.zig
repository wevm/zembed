//! Commands that move between commits and share them: `branch`, `checkout`, `switch`,
//! `restore`, `stash`, `remote`, `push` and `rebase`, after git's builtin/*.c. Moving to
//! another commit keeps a local change to a file both commits hold alike, and refuses to
//! overwrite one to a file they differ in, as unpack-trees.c does.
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

fn find(items: []const Item, path: Bytes) ?Item {
    assert(items.len <= max_len);
    assert(path.len <= max_len);
    for (items) |i| if (eq(i.path, path)) return i;
    return null;
}

fn sameOid(x: ?Item, y: ?Item) bool {
    if (x == null or y == null) return x == null and y == null;
    assert(x != null);
    assert(y != null);
    return std.mem.eql(u8, &x.?.oid, &y.?.oid);
}

/// Moves the work tree and the index from one tree's files to another's. Returns the
/// paths whose local changes the move would lose, and changes nothing when there are any.
fn moveTree(r: *const Repo, from: []const Item, to: []const Item) Error![]Bytes {
    assert(from.len <= max_len);
    assert(r.work != null);
    const idx = try work.indexItems(r.a, try r.readIndex());
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (from) |i| try paths.put(r.a, i.path, {});
    for (to) |i| try paths.put(r.a, i.path, {});
    var lost: std.ArrayList(Bytes) = .empty;
    for (paths.keys()) |p| {
        const old = find(from, p);
        const new = find(to, p);
        if (sameOid(old, new)) continue;
        const staged = find(idx, p);
        const here = try work.workBlob(r, p);
        if (!sameOid(staged, old) or !sameOid(here, staged)) {
            if (!(sameOid(staged, new) and sameOid(here, new))) try lost.append(r.a, p);
        }
    }
    if (lost.items.len > 0) return lost.items;
    var entries: std.ArrayList(index.Entry) = .empty;
    for (idx) |i| if (sameOid(
        find(from, i.path),
        find(to, i.path),
    )) try entries.append(r.a, entry(i));
    for (to) |i| if (!sameOid(find(from, i.path), i)) try entries.append(r.a, entry(i));
    for (paths.keys()) |p| {
        const old = find(from, p);
        const new = find(to, p);
        if (sameOid(old, new)) continue;
        if (new) |n| {
            try r.writeFile(try r.workPath(p), try r.read(n.oid, .blob));
        } else r.remove(try r.workPath(p));
    }
    try r.writeIndex(entries.items);
    return &.{};
}

fn entry(i: Item) index.Entry {
    assert(i.path.len > 0);
    assert(i.mode != 0);
    return .{ .path = i.path, .oid = i.oid, .mode = i.mode, .size = 0 };
}

fn refuse(c: *Ctx, lost: []const Bytes, verb: Bytes) u8 {
    assert(lost.len > 0);
    c.err(
        "error: Your local changes to the following files would be overwritten by {s}:\n",
        .{verb},
    );
    for (lost) |p| c.err("\t{s}\n", .{p});
    c.err("Please commit your changes or stash them before you switch branches.\nAborting\n", .{});
    assert(verb.len > 0);
    return 1;
}

/// Points HEAD at a branch or a commit and moves the work tree there.
fn moveHead(c: *Ctx, r: *Repo, target: Oid, ref: ?Bytes) Error!?u8 {
    assert(r.git_dir.len > 0);
    const from = try work.headItems(r);
    const to = try work.treeItems(r, target);
    const lost = try moveTree(r, from, to);
    if (lost.len > 0) return refuse(c, lost, "checkout");
    if (ref) |name| {
        try r.writeFile(try r.path("HEAD"), try c.a.print("ref: {s}\n", .{name}));
    } else try r.writeFile(try r.path("HEAD"), try c.a.print("{s}\n", .{&object.hex(target)}));
    assert(r.git_dir[0] == '/');
    return null;
}

fn branchRef(a: Allocator, name: Bytes) Error!Bytes {
    assert(name.len > 0);
    assert(name.len <= max_len);
    return a.print("refs/heads/{s}", .{name});
}

/// `git branch`: list, `--show-current`, create, `-d`, `-D` and `-m`.
pub fn branch(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.need()) orelse return 128;
    var words: std.ArrayList(Bytes) = .empty;
    var mode: enum { list, current, delete, move, remotes, all } = .list;
    for (args[1..]) |arg| {
        if (eq(arg, "--show-current")) {
            mode = .current;
        } else if (eq(arg, "-d") or eq(arg, "-D") or eq(arg, "--delete")) {
            mode = .delete;
        } else if (eq(arg, "-m") or eq(arg, "-M") or eq(arg, "--move")) {
            mode = .move;
        } else if (eq(arg, "-r") or eq(arg, "--remotes")) {
            mode = .remotes;
        } else if (eq(arg, "-a") or eq(arg, "--all")) {
            mode = .all;
        } else if (arg.len > 0 and arg[0] != '-') try words.append(c.a, arg);
    }
    switch (mode) {
        .current => {
            if (r.headRef()) |ref| try c.out("{s}\n", .{changes.shortRef(ref)});
            return 0;
        },
        .delete => return deleteBranches(c, &r, words.items),
        .move => return moveBranch(c, &r, words.items),
        .list, .remotes, .all => if (words.items.len == 0) return listBranches(
            c,
            &r,
            mode == .remotes,
            mode != .list,
        ),
    }
    const name = words.items[0];
    const ref = try branchRef(c.a, name);
    if (r.resolveRef(ref) != null) return c.fatal("a branch named '{s}' already exists", .{name});
    const start = if (words.items.len > 1) try revs.resolve(&r, words.items[1]) else r.head();
    const oid = start orelse return c.fatal(
        "not a valid object name: '{s}'",
        .{if (words.items.len > 1) words.items[1] else "HEAD"},
    );
    try r.updateRef(ref, oid);
    return 0;
}

fn listBranches(c: *Ctx, r: *const Repo, remotes: bool, all: bool) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    var out: std.ArrayList(u8) = .empty;
    const current = r.headRef();
    if (current == null and !remotes) {
        if (r.head()) |h| try out.print(
            c.a,
            "* (HEAD detached at {s})\n",
            .{try revs.abbrev(r, h)},
        );
    }
    if (!remotes) for (try refNames(r, "refs/heads")) |name| {
        const ref = try branchRef(c.a, name);
        const mark: Bytes = if (current != null and eq(current.?, ref)) "* " else "  ";
        try out.print(c.a, "{s}{s}\n", .{ mark, name });
    };
    if (remotes or all) for (try refNames(r, "refs/remotes")) |name| {
        try out.print(c.a, "  {s}{s}\n", .{ if (all) "remotes/" else "", name });
    };
    try c.write(out.items);
    return 0;
}

/// Names below a refs directory, nested ones with their slashes, sorted.
pub fn refNames(r: *const Repo, dir: Bytes) Error![]Bytes {
    assert(dir.len <= max_len);
    assert(dir.len > 0);
    var out: std.ArrayList(Bytes) = .empty;
    var stack: std.ArrayList(Bytes) = .empty;
    try stack.append(r.a, "");
    var steps: u32 = 0;
    while (stack.pop()) |sub| : (steps += 1) {
        if (steps >= revs.max_commits) return error.Limit;
        const abs = try r.path(if (sub.len == 0) dir else try r.a.print("{s}/{s}", .{ dir, sub }));
        for (try r.sh.listDir(r.a, abs)) |name| {
            const rel = if (sub.len == 0) name else try r.a.print("{s}/{s}", .{ sub, name });
            if (r.sh.isDir(r.a, try r.a.print("{s}/{s}", .{ abs, name }))) {
                try stack.append(r.a, rel);
            } else try out.append(r.a, rel);
        }
    }
    std.mem.sort(Bytes, out.items, {}, lessBytes);
    return out.items;
}

fn lessBytes(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.lessThan(u8, x, y);
}

fn deleteBranches(c: *Ctx, r: *const Repo, names: []const Bytes) Error!u8 {
    assert(names.len <= max_len);
    assert(r.git_dir[0] == '/');
    var code: u8 = 0;
    for (names) |name| {
        const ref = try branchRef(c.a, name);
        const oid = r.resolveRef(ref) orelse {
            c.err("error: branch '{s}' not found\n", .{name});
            code = 1;
            continue;
        };
        if (r.headRef() != null and eq(r.headRef().?, ref)) {
            c.err(
                "error: cannot delete branch '{s}' used by worktree at '{s}'\n",
                .{ name, r.work orelse r.git_dir },
            );
            code = 1;
            continue;
        }
        r.remove(try r.path(ref));
        try c.out("Deleted branch {s} (was {s}).\n", .{ name, try revs.abbrev(r, oid) });
    }
    return code;
}

fn moveBranch(c: *Ctx, r: *const Repo, names: []const Bytes) Error!u8 {
    assert(names.len <= max_len);
    assert(r.git_dir[0] == '/');
    if (names.len == 0) return c.fatal("branch name required", .{});
    const old = if (names.len > 1) names[0] else changes.shortRef(
        r.headRef() orelse return c.fatal("cannot rename the current branch while not on any", .{}),
    );
    const new = names[names.len - 1];
    const oid = r.resolveRef(try branchRef(c.a, old)) orelse return c.fatal(
        "no branch named '{s}'",
        .{old},
    );
    try r.updateRef(try branchRef(c.a, new), oid);
    r.remove(try r.path(try branchRef(c.a, old)));
    if (r.headRef()) |ref| if (eq(ref, try branchRef(c.a, old))) {
        try r.writeFile(try r.path("HEAD"), try c.a.print("ref: refs/heads/{s}\n", .{new}));
    };
    return 0;
}

const Move = struct {
    create: ?Bytes = null,
    force: bool = false,
    detach: bool = false,
    quiet: bool = false,
    target: ?Bytes = null,
    paths: std.ArrayList(Bytes) = .empty,
    dash: bool = false,
};

fn moveArgs(c: *Ctx, args: []const Bytes, m: *Move, create_flags: []const Bytes) Error!void {
    assert(args.len > 0);
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (m.dash) {
            try m.paths.append(c.a, arg);
        } else if (eq(arg, "--")) {
            m.dash = true;
        } else if (eq(arg, "-q") or eq(arg, "--quiet")) {
            m.quiet = true;
        } else if (eq(arg, "--detach")) {
            m.detach = true;
        } else if (eq(arg, "-f") or eq(arg, "--force")) {
            m.force = true;
        } else if (inList(create_flags, arg) and i + 1 < args.len) {
            i += 1;
            m.create = args[i];
        } else if (arg.len > 0 and arg[0] != '-') {
            if (m.target == null) m.target = arg else try m.paths.append(c.a, arg);
        }
    }
    assert(i >= args.len);
}

fn inList(list: []const Bytes, arg: Bytes) bool {
    assert(list.len <= max_len);
    assert(arg.len <= max_len);
    for (list) |x| if (eq(x, arg)) return true;
    return false;
}

/// `git checkout [-q] [-b NAME] [REV] [-- PATHS]`.
pub fn checkout(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var m: Move = .{};
    try moveArgs(c, args, &m, &.{ "-b", "-B" });
    var r = (try c.needWork()) orelse return 128;
    const lone_path = m.target != null and m.create == null and
        try isPathNotRev(&r, m.target.?);
    if (m.dash or m.paths.items.len > 0 or lone_path) {
        var paths = m.paths;
        var source: ?Bytes = m.target;
        if (!m.dash and m.target != null and try isPathNotRev(&r, m.target.?)) {
            try paths.insert(c.a, 0, m.target.?);
            source = null;
        }
        return restorePaths(c, &r, paths.items, source, true, source != null);
    }
    return moveTo(c, &r, &m);
}

fn isPathNotRev(r: *const Repo, name: Bytes) Error!bool {
    assert(name.len > 0);
    if ((try revs.resolve(r, name)) != null) return false;
    assert(r.git_dir.len > 0);
    return r.work != null and r.sh.exists(r.a, try r.sh.resolve(r.a, name));
}

/// `git switch [-q] [-c NAME] [--detach] BRANCH`.
pub fn switchBranch(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var m: Move = .{};
    try moveArgs(c, args, &m, &.{ "-c", "-C", "--create" });
    var r = (try c.needWork()) orelse return 128;
    if (m.target == null and m.create == null) return c.fatal(
        "missing branch or commit argument",
        .{},
    );
    if (m.target != null and m.create == null and !m.detach and revs.refOf(
        &r,
        m.target.?,
    ) == null) {
        return c.fatal("invalid reference: {s}", .{m.target.?});
    }
    return moveTo(c, &r, &m);
}

fn moveTo(c: *Ctx, r: *Repo, m: *const Move) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    if (m.create) |name| {
        const start_name = m.target orelse "HEAD";
        const start = (try revs.resolve(r, start_name)) orelse return c.fatal(
            "'{s}' is not a commit and a branch '{s}' cannot be created from it",
            .{ start_name, name },
        );
        const ref = try branchRef(c.a, name);
        if (r.resolveRef(ref) != null and !m.force) return c.fatal(
            "a branch named '{s}' already exists",
            .{name},
        );
        if (try moveHead(c, r, start, ref)) |code| return code;
        try r.updateRef(ref, start);
        if (!m.quiet) c.err("Switched to a new branch '{s}'\n", .{name});
        return 0;
    }
    const name = m.target orelse return c.fatal("you must specify a branch", .{});
    const ref = try branchRef(c.a, name);
    if (!m.detach and r.resolveRef(ref) != null) {
        if (r.headRef() != null and eq(r.headRef().?, ref)) {
            if (!m.quiet) c.err("Already on '{s}'\n", .{name});
            return 0;
        }
        if (try moveHead(c, r, r.resolveRef(ref).?, ref)) |code| return code;
        if (!m.quiet) c.err("Switched to branch '{s}'\n", .{name});
        return 0;
    }
    const oid = (try revs.resolve(r, name)) orelse return c.fatal(
        "invalid reference: {s}",
        .{name},
    );
    if (try moveHead(c, r, oid, null)) |code| return code;
    if (!m.quiet) {
        const cm = try r.commit(oid);
        c.err(
            "HEAD is now at {s} {s}\n",
            .{ try revs.abbrev(r, oid), history.subject(c.a, cm.message) },
        );
    }
    return 0;
}

/// `git restore [--staged] [--worktree] [--source=REV] PATHS`.
pub fn restore(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var staged = false;
    var worktree = false;
    var source: ?Bytes = null;
    var paths: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--staged") or eq(arg, "-S")) {
            staged = true;
        } else if (eq(arg, "--worktree") or eq(arg, "-W")) {
            worktree = true;
        } else if ((eq(arg, "--source") or eq(arg, "-s")) and i + 1 < args.len) {
            i += 1;
            source = args[i];
        } else if (std.mem.startsWith(u8, arg, "--source=")) {
            source = arg[9..];
        } else if (arg.len > 0 and arg[0] != '-') try paths.append(c.a, arg);
    }
    if (paths.items.len == 0) return c.fatal("you must specify path(s) to restore", .{});
    var r = (try c.needWork()) orelse return 128;
    if (!staged) worktree = true;
    const from = if (source == null and staged) "HEAD" else source;
    return restorePaths(c, &r, paths.items, from, worktree, staged);
}

/// Copies the named files from a revision, or from the index when there is none, into
/// the index and the work tree.
fn restorePaths(
    c: *Ctx,
    r: *Repo,
    paths: []const Bytes,
    source: ?Bytes,
    to_work: bool,
    to_index: bool,
) Error!u8 {
    assert(paths.len > 0);
    assert(r.git_dir.len > 0);
    const spec = try work.pathspec(r, paths);
    const idx_entries = try r.readIndex();
    const from_items = if (source) |name| blk: {
        const oid = (try revs.resolve(r, name)) orelse return c.fatal(
            "invalid reference: {s}",
            .{name},
        );
        break :blk try work.treeItems(r, oid);
    } else try work.indexItems(c.a, idx_entries);
    var entries: std.ArrayList(index.Entry) = .empty;
    var hit = false;
    for (idx_entries) |e| {
        if (to_index and try spec.matches(c.a, e.path)) continue;
        try entries.append(c.a, e);
    }
    for (from_items) |item| {
        if (!try spec.matches(c.a, item.path)) continue;
        hit = true;
        if (to_index) try entries.append(c.a, entry(item));
        if (to_work and !try work.holds(r, item))
            try r.writeFile(try r.workPath(item.path), try r.read(item.oid, .blob));
    }
    if (to_index) for (idx_entries) |e| {
        if (try spec.matches(c.a, e.path)) hit = true;
    };
    if (!hit) return c.fatal("pathspec '{s}' did not match any file(s) known to git", .{paths[0]});
    if (to_index) try r.writeIndex(entries.items);
    return 0;
}
