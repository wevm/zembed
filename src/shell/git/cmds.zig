//! Commands that change a repository: `init`, `add`, `rm`, `mv`, `commit`, `config`,
//! and `rev-parse`, after git's builtin/*.c.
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
const branches = @import("branches.zig");
const share = @import("share.zig");
const Ctx = git.Ctx;
const Repo = git.Repo;
const Error = git.Error;
const Item = work.Item;
const Oid = object.Oid;

pub const branch = branches.branch;
pub const checkout = branches.checkout;
pub const switchBranch = branches.switchBranch;
pub const restore = branches.restore;
pub const stash = share.stash;
pub const remote = share.remote;
pub const push = share.push;
pub const rebase = share.rebase;

fn eq(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

const config_text = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n" ++
    "\tbare = false\n\tlogallrefupdates = true\n";

const bare_config_text = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n" ++
    "\tbare = true\n";

/// `git init [-q] [-b NAME] [--bare] [DIR]`: the layout of git's templates without hooks.
pub fn init(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var quiet = false;
    var bare = false;
    var name: Bytes = "master";
    var dir: ?Bytes = null;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (eq(arg, "--bare")) {
            bare = true;
        } else if ((eq(arg, "-b") or eq(arg, "--initial-branch")) and i + 1 < args.len) {
            i += 1;
            name = args[i];
        } else if (std.mem.startsWith(u8, arg, "--initial-branch=")) {
            name = arg[17..];
        } else if (arg.len > 0 and arg[0] != '-') dir = arg;
    }
    const top = try c.absolute(dir orelse ".");
    const git_dir = if (bare) top else try c.a.print("{s}/.git", .{if (eq(top, "/")) "" else top});
    var r: Repo = .{
        .sh = c.sh,
        .a = c.a,
        .git_dir = git_dir,
        .work = if (bare) null else top,
        .prefix = "",
    };
    const again = c.sh.exists(c.a, try r.path("HEAD"));
    if (!again) {
        for ([_]Bytes{ "objects/info", "objects/pack", "refs/heads", "refs/tags", "info" }) |sub| {
            try r.mkdirs(try r.path(sub));
        }
        try r.writeFile(try r.path("HEAD"), try c.a.print("ref: refs/heads/{s}\n", .{name}));
        try r.writeFile(try r.path("config"), if (bare) bare_config_text else config_text);
        try r.writeFile(
            try r.path("description"),
            "Unnamed repository; edit this file 'description' to name the repository.\n",
        );
        try r.writeFile(
            try r.path("info/exclude"),
            "# git ls-files --others --exclude-from=.git/info/exclude\n",
        );
    }
    if (!quiet) try c.out("{s} empty Git repository in {s}/\n", .{
        if (again) "Reinitialized existing" else "Initialized", git_dir,
    });
    return 0;
}

/// The index as a mutable list sorted by path.
const Stage = struct {
    r: *const Repo,
    entries: std.ArrayList(index.Entry),

    fn load(r: *const Repo) Error!Stage {
        assert(r.git_dir.len > 0);
        const list = try r.readIndex();
        var entries: std.ArrayList(index.Entry) = .empty;
        try entries.appendSlice(r.a, list);
        assert(entries.items.len == list.len);
        return .{ .r = r, .entries = entries };
    }

    /// Stages the work tree's version of a path. Returns false when it is missing. An entry
    /// that already names the same blob stays as it is.
    fn put(s: *Stage, path: Bytes, mode: u32) Error!bool {
        assert(path.len > 0);
        assert(mode != 0);
        const file = (try work.workFile(s.r, path)) orelse return false;
        const links = file.item.mode == object.mode_link or mode == object.mode_link;
        const e: index.Entry = .{
            .path = path,
            .oid = file.item.oid,
            .mode = if (links) file.item.mode else mode,
            .size = file.size,
        };
        const at = index.find(s.entries.items, path);
        if (at.found) {
            const old = &s.entries.items[at.at];
            if (std.mem.eql(u8, &old.oid, &e.oid) and old.mode == e.mode) return true;
            old.* = e;
        } else try s.entries.insert(s.r.a, at.at, e);
        // A backend can name a blob that this repository lacks, as after `git init` on a mount.
        if (!s.r.hasObject(e.oid)) {
            _ = try s.r.writeObject(.blob, file.data orelse try patch.content(s.r, file.item, .work));
        }
        return true;
    }

    fn putItem(s: *Stage, item: Item) Error!void {
        assert(item.mode != 0);
        assert(item.path.len > 0);
        const e: index.Entry = .{
            .path = item.path,
            .oid = item.oid,
            .mode = item.mode,
            .size = 0,
        };
        const at = index.find(s.entries.items, item.path);
        if (at.found) s.entries.items[at.at] = e else try s.entries.insert(s.r.a, at.at, e);
    }

    fn drop(s: *Stage, path: Bytes) bool {
        assert(path.len > 0);
        const at = index.find(s.entries.items, path);
        if (!at.found) return false;
        assert(at.at < s.entries.items.len);
        _ = s.entries.orderedRemove(at.at);
        return true;
    }

    fn save(s: *Stage) Error!void {
        assert(s.entries.items.len <= index.max_entries);
        assert(s.r.git_dir.len > 0);
        try s.r.writeIndex(s.entries.items);
    }

    fn items(s: *const Stage) Error![]Item {
        assert(s.entries.items.len <= index.max_entries);
        assert(s.r.git_dir.len > 0);
        return work.indexItems(s.r.a, s.entries.items);
    }
};

/// Stages the work tree version of every path the spec names: changed and new files,
/// and removals of tracked files that left the work tree.
fn stageMatching(r: *const Repo, s: *Stage, spec: work.Pathspec, tracked_only: bool) Error!void {
    assert(r.work != null);
    if (!tracked_only) {
        var ig: work.Ignore = .{};
        for (try work.walk(r, &ig)) |f| {
            if (f.dir or f.ignored or !try spec.matches(r.a, f.path)) continue;
            // The loop below stages a tracked path under the mode its entry holds.
            if (index.find(s.entries.items, f.path).found) continue;
            _ = try s.put(f.path, object.mode_file);
        }
    }
    var k: u32 = 0;
    while (k < s.entries.items.len) {
        const e = s.entries.items[k];
        if (e.mode == object.mode_submodule or !try spec.matches(r.a, e.path)) {
            k += 1;
            continue;
        }
        if (try s.put(e.path, e.mode)) {
            k += 1;
        } else _ = s.drop(e.path);
    }
    assert(k <= s.entries.items.len);
}

/// `git add [-A | -u] [-f] PATHS`.
pub fn add(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var all = false;
    var update = false;
    var paths: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| {
        if (eq(arg, "-A") or eq(arg, "--all")) {
            all = true;
        } else if (eq(arg, "-u") or eq(arg, "--update")) {
            update = true;
        } else if (arg.len > 0 and (arg[0] != '-' or eq(arg, "-"))) try paths.append(c.a, arg);
    }
    var r = (try c.need()) orelse return 128;
    if (r.work == null) return c.fatal("this operation must be run in a work tree", .{});
    if (paths.items.len == 0 and !all and !update) {
        c.err(
            "Nothing specified, nothing added.\nhint: Maybe you wanted to say 'git add .'?\n",
            .{},
        );
        return 0;
    }
    var s = try Stage.load(&r);
    var ig: work.Ignore = .{};
    const found = try work.walk(&r, &ig);
    for (paths.items) |p| {
        const rel = work.topRelative(&r, p) catch return c.fatal(
            "{s}: '{s}' is outside repository",
            .{ p, p },
        );
        if (try namesSomething(&r, &s, found, rel)) continue;
        return c.fatal("pathspec '{s}' did not match any files", .{p});
    }
    for (paths.items) |p| {
        const rel = try work.topRelative(&r, p);
        for (found) |f| if (f.ignored and eq(f.path, rel)) {
            c.err(
                "The following paths are ignored by one of your .gitignore files:\n{s}\n" ++
                    "hint: Use -f if you really want to add them.\n",
                .{p},
            );
            return 1;
        };
    }
    try stageMatching(&r, &s, try work.pathspec(&r, paths.items), update);
    try s.save();
    return 0;
}

fn namesSomething(
    r: *const Repo,
    s: *const Stage,
    found: []const work.Found,
    rel: Bytes,
) Error!bool {
    assert(rel.len <= max_len);
    assert(r.work != null);
    if (rel.len == 0) return true;
    const single: work.Pathspec = .{ .items = &.{rel}, .globs = &.{try globOf(r.a, rel)} };
    for (found) |f| if (try single.matches(r.a, f.path)) return true;
    for (s.entries.items) |e| if (try single.matches(r.a, e.path)) return true;
    return false;
}

fn globOf(a: Allocator, rel: Bytes) Error!?@import("../glob.zig").Pattern {
    assert(rel.len <= max_len);
    const glob = @import("../glob.zig");
    if (!glob.special(rel, null, false)) return null;
    assert(rel.len > 0);
    return try glob.compile(a, rel, null, false);
}

/// `git rm [--cached] [-r] [-q] [-f] PATHS`.
pub fn rm(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var cached = false;
    var recursive = false;
    var quiet = false;
    var paths: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| {
        if (eq(arg, "--cached")) {
            cached = true;
        } else if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.findScalar(u8, arg, 'r') != null) recursive = true;
        } else if (arg.len > 0 and arg[0] != '-') try paths.append(c.a, arg);
    }
    var r = (try c.need()) orelse return 128;
    var s = try Stage.load(&r);
    var removed: std.ArrayList(Bytes) = .empty;
    for (paths.items) |p| {
        const rel = try work.topRelative(&r, p);
        const spec: work.Pathspec = .{ .items = &.{rel}, .globs = &.{try globOf(c.a, rel)} };
        var hit = false;
        for (s.entries.items) |e| {
            if (!try spec.matches(c.a, e.path)) continue;
            if (!eq(e.path, rel) and !recursive and (try globOf(c.a, rel)) == null)
                return c.fatal("not removing '{s}' recursively without -r", .{p});
            hit = true;
            try removed.append(c.a, e.path);
        }
        if (!hit) return c.fatal("pathspec '{s}' did not match any files", .{p});
    }
    var out: std.ArrayList(u8) = .empty;
    for (removed.items) |path| {
        _ = s.drop(path);
        if (!cached) r.remove(try r.workPath(path));
        if (!quiet) try out.print(c.a, "rm '{s}'\n", .{path});
    }
    try s.save();
    try c.write(out.items);
    return 0;
}

/// `git mv SOURCE DESTINATION`, or several sources into a directory.
pub fn mv(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var paths: std.ArrayList(Bytes) = .empty;
    for (args[1..]) |arg| if (arg.len > 0 and arg[0] != '-') try paths.append(c.a, arg);
    if (paths.items.len < 2) {
        c.err("usage: git mv [<options>] <source>... <destination>\n", .{});
        return 129;
    }
    var r = (try c.need()) orelse return 128;
    var s = try Stage.load(&r);
    const dest = paths.items[paths.items.len - 1];
    const into = c.sh.isDir(c.a, try c.absolute(dest));
    for (paths.items[0 .. paths.items.len - 1]) |src| {
        const from = try work.topRelative(&r, src);
        const to_arg = if (into) try c.a.print(
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, dest, "/"), std.fs.path.basename(src) },
        ) else dest;
        const to = try work.topRelative(&r, to_arg);
        var moved: std.ArrayList(index.Entry) = .empty;
        for (s.entries.items) |e| {
            const inside = std.mem.startsWith(u8, e.path, from) and e.path.len > from.len and
                e.path[from.len] == '/';
            if (eq(e.path, from) or inside) try moved.append(c.a, e);
        }
        for (moved.items) |e| {
            _ = s.drop(e.path);
            const tail = e.path[from.len..];
            try s.putItem(
                .{ .path = try c.a.print("{s}{s}", .{ to, tail }), .mode = e.mode, .oid = e.oid },
            );
        }
        if (moved.items.len == 0) return c.fatal(
            "not under version control, source={s}, destination={s}",
            .{ from, to },
        );
        _ = try @import("../builtins.zig").volumeOp(
            c.sh,
            .{ .op = .rename, .path = try c.absolute(src), .a = try c.absolute(to_arg) },
        );
    }
    try s.save();
    return 0;
}

const CommitOptions = struct {
    messages: std.ArrayList(Bytes) = .empty,
    all: bool = false,
    quiet: bool = false,
    allow_empty: bool = false,
    amend: bool = false,
};

fn commitArgs(c: *Ctx, args: []const Bytes, o: *CommitOptions) Error!?u8 {
    assert(args.len > 0);
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--allow-empty")) {
            o.allow_empty = true;
        } else if (eq(arg, "--amend")) {
            o.amend = true;
        } else if (eq(arg, "--quiet")) {
            o.quiet = true;
        } else if (std.mem.startsWith(u8, arg, "--message=")) {
            try o.messages.append(c.a, arg[10..]);
        } else if (eq(arg, "--message") or eq(arg, "-F") or eq(arg, "--file")) {
            if (i + 1 >= args.len) return c.fatal("option '{s}' requires a value", .{arg});
            i += 1;
            const text = if (eq(arg, "--message")) args[i] else c.sh.readFile(
                c.a,
                try c.absolute(args[i]),
            ) catch return c.fatal(
                "could not read log file '{s}'",
                .{args[i]},
            );
            try o.messages.append(c.a, text);
        } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
            if (try shortFlags(c, args, &i, o)) |code| return code;
        }
    }
    assert(i >= args.len);
    return null;
}

/// Bundled short flags such as `-qam MSG`: `m` takes the rest or the next argument.
fn shortFlags(c: *Ctx, args: []const Bytes, i: *u32, o: *CommitOptions) Error!?u8 {
    assert(i.* < args.len);
    const arg = args[i.*];
    for (arg[1..], 1..) |f, k| switch (f) {
        'a' => o.all = true,
        'q' => o.quiet = true,
        'm' => {
            if (k + 1 < arg.len) {
                try o.messages.append(c.a, arg[k + 1 ..]);
            } else {
                if (i.* + 1 >= args.len) return c.fatal("switch `m' requires a value", .{});
                i.* += 1;
                try o.messages.append(c.a, args[i.*]);
            }
            return null;
        },
        else => {},
    };
    assert(arg.len > 1);
    return null;
}

/// The `whitespace` cleanup of `-m` text: blanks end no line, and blank lines neither
/// start nor end the message nor repeat.
fn cleanup(a: Allocator, parts: []const Bytes) Error!Bytes {
    assert(parts.len <= max_len);
    assert(parts.len > 0);
    var out: std.ArrayList(u8) = .empty;
    for (parts, 0..) |part, k| {
        if (k > 0) try out.append(a, '\n');
        var blank = true;
        var it = std.mem.splitScalar(u8, part, '\n');
        var pending: u32 = 0;
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            if (line.len == 0) {
                if (!blank) pending += 1;
                continue;
            }
            if (pending > 0) try out.append(a, '\n');
            pending = 0;
            blank = false;
            try out.appendSlice(a, line);
            try out.append(a, '\n');
        }
    }
    return out.items;
}

/// `git commit [-a] [-q] [-m MSG]... [--allow-empty] [--amend]`.
pub fn commit(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var o: CommitOptions = .{};
    if (try commitArgs(c, args, &o)) |code| return code;
    var r = (try c.need()) orelse return 128;
    var s = try Stage.load(&r);
    if (o.all) try stageMatching(&r, &s, .{ .items = &.{}, .globs = &.{} }, true);
    const items = try s.items();
    const tree = try work.writeTree(&r, items);
    if (o.amend and head == null) return c.fatal("You have nothing to amend.", .{});
    const head = r.head();
    const parents: []const Oid = if (o.amend and head != null) (try r.commit(
        head.?,
    )).parents else if (head) |h| &.{h} else &.{};
    const old_items = if (parents.len > 0) try work.treeItems(&r, parents[0]) else &.{};
    if (!o.amend and !o.allow_empty and head != null and std.mem.eql(
        u8,
        &(try r.commit(head.?)).tree,
        &tree,
    )) {
        try s.save();
        return nothingToCommit(c, &r);
    }
    if (o.messages.items.len == 0) {
        if (!o.amend) {
            c.err("Aborting commit due to empty commit message.\n", .{});
            return 1;
        }
        try o.messages.append(c.a, (try r.commit(head.?)).message);
    }
    const message = try cleanup(c.a, o.messages.items);
    if (message.len == 0) {
        c.err("Aborting commit due to empty commit message.\n", .{});
        return 1;
    }
    const author = git.identity(c, &r, "AUTHOR") orelse return noIdentity(c);
    const committer = git.identity(c, &r, "COMMITTER") orelse return noIdentity(c);
    const data = try object.encodeCommit(
        c.a,
        .{
            .tree = tree,
            .parents = parents,
            .author = author,
            .committer = committer,
            .message = message,
        },
    );
    const oid = try r.writeObject(.commit, data);
    try r.advance(oid);
    try s.save();
    if (o.quiet) return 0;
    try report(c, &r, oid, parents.len == 0, old_items, items, message);
    return 0;
}

fn noIdentity(c: *Ctx) u8 {
    assert(c.cwd.len > 0);
    c.err(
        "Author identity unknown\n\n*** Please tell me who you are.\n\nRun\n\n" ++
            "  git config --global user.email \"you@example.com\"\n" ++
            "  git config --global user.name \"Your Name\"\n\n" ++
            "to set your account's default identity.\n" ++
            "Omit --global to set the identity only in this repository.\n\n",
        .{},
    );
    assert(c.cwd[0] == '/');
    return c.fatal("unable to auto-detect email address", .{});
}

fn nothingToCommit(c: *Ctx, r: *Repo) Error!u8 {
    assert(r.git_dir.len > 0);
    assert(c.cwd.len > 0);
    _ = try changes.status(c, &.{"status"});
    return 1;
}

/// `[main (root-commit) 5822f70] add a`, the diffstat summary, and created and deleted
/// files, as builtin/commit.c `print_summary` writes them.
fn report(
    c: *Ctx,
    r: *const Repo,
    oid: Oid,
    root: bool,
    old: []const Item,
    new: []const Item,
    message: Bytes,
) Error!void {
    assert(r.git_dir.len > 0);
    assert(message.len > 0);
    const a = c.a;
    var out: std.ArrayList(u8) = .empty;
    const where = if (r.headRef()) |ref| changes.shortRef(ref) else "detached HEAD";
    try out.print(
        a,
        "[{s}{s} {s}] {s}\n",
        .{
            where,
            if (root) " (root-commit)" else "",
            try revs.abbrev(r, oid),
            history.subject(a, message),
        },
    );
    const pairs = try patch.renames(a, try patch.compare(a, old, new));
    var t: patch.Totals = .{ .files = @intCast(pairs.len) };
    for (try patch.counts(r, pairs, .{ .objects, .objects })) |n| {
        t.added += n[0];
        t.removed += n[1];
    }
    try patch.summary(a, &out, t);
    for (pairs) |p| {
        if (p.from) |f| {
            try out.print(a, " rename {s} (100%)\n", .{try renameText(a, f, p.path)});
        } else if (p.old == null) {
            try out.print(a, " create mode {o} {s}\n", .{ p.new.?.mode, p.path });
        } else if (p.new == null) {
            try out.print(a, " delete mode {o} {s}\n", .{ p.old.?.mode, p.path });
        } else if (p.old.?.mode != p.new.?.mode) {
            try out.print(
                a,
                " mode change {o} => {o} {s}\n",
                .{ p.old.?.mode, p.new.?.mode, p.path },
            );
        }
    }
    try c.write(out.items);
}

/// `tests/{basic.rs => smoke.rs}`: a rename with its common directory and suffix outside
/// the braces (diff.c `pprint_rename`).
pub fn renameText(a: Allocator, from: Bytes, to: Bytes) Error!Bytes {
    assert(from.len > 0);
    assert(to.len > 0);
    var pre: u32 = 0;
    var k: u32 = 0;
    while (k < from.len and k < to.len and from[k] == to[k]) : (k += 1) {
        if (from[k] == '/') pre = k + 1;
    }
    var suf: u32 = 0;
    var m: u32 = 0;
    while (m < from.len - pre and m < to.len - pre and
        from[from.len - 1 - m] == to[to.len - 1 - m]) : (m += 1)
    {
        if (from[from.len - 1 - m] == '/') suf = m + 1;
    }
    if (pre == 0 and suf == 0) return a.print("{s} => {s}", .{ from, to });
    return a.print(
        "{s}{{{s} => {s}}}{s}",
        .{
            from[0..pre],
            from[pre .. from.len - suf],
            to[pre .. to.len - suf],
            from[from.len - suf ..],
        },
    );
}

/// `git rev-parse`: each option and revision prints one line, in order.
pub fn revParse(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var r = (try c.need()) orelse return 128;
    var out: std.ArrayList(u8) = .empty;
    var short: ?u32 = null;
    var abbrev_ref = false;
    var verify = false;
    for (args[1..]) |arg| {
        if (eq(arg, "--show-toplevel")) {
            const top = r.work orelse return c.fatal(
                "this operation must be run in a work tree",
                .{},
            );
            try out.print(c.a, "{s}\n", .{top});
        } else if (eq(arg, "--show-prefix")) {
            try out.print(c.a, "{s}\n", .{r.prefix});
        } else if (eq(arg, "--show-cdup")) {
            for (0..std.mem.countScalar(u8, r.prefix, '/')) |_| try out.appendSlice(c.a, "../");
            try out.append(c.a, '\n');
        } else if (eq(arg, "--git-dir")) {
            const rel = r.prefix.len == 0 and r.work != null;
            try out.print(c.a, "{s}\n", .{if (rel) ".git" else r.git_dir});
        } else if (eq(arg, "--absolute-git-dir")) {
            try out.print(c.a, "{s}\n", .{r.git_dir});
        } else if (eq(arg, "--is-inside-work-tree")) {
            try out.print(c.a, "{s}\n", .{if (r.work != null) "true" else "false"});
        } else if (eq(arg, "--is-bare-repository")) {
            try out.print(c.a, "{s}\n", .{if (r.work == null) "true" else "false"});
        } else if (eq(arg, "--is-inside-git-dir")) {
            try out.appendSlice(c.a, "false\n");
        } else if (eq(arg, "--abbrev-ref")) {
            abbrev_ref = true;
        } else if (eq(arg, "--short")) {
            short = 7;
        } else if (std.mem.startsWith(u8, arg, "--short=")) {
            short = std.fmt.parseInt(u32, arg[8..], 10) catch 7;
        } else if (eq(arg, "--verify") or eq(arg, "-q") or eq(arg, "--quiet")) {
            verify = true;
        } else if (eq(arg, "--")) {
            continue;
        } else if (!try revLine(c, &r, &out, arg, short, abbrev_ref)) {
            try c.write(out.items);
            if (verify) return c.fatal("Needed a single revision", .{});
            try c.out("{s}\n", .{arg});
            return c.fatal(
                "ambiguous argument '{s}': unknown revision or path not in the working tree.\n" ++
                    "Use '--' to separate paths from revisions, like this:\n" ++
                    "'git <command> [<revision>...] -- [<file>...]'",
                .{arg},
            );
        }
    }
    try c.write(out.items);
    return 0;
}

fn revLine(
    c: *Ctx,
    r: *const Repo,
    out: *std.ArrayList(u8),
    arg: Bytes,
    short: ?u32,
    abbrev_ref: bool,
) Error!bool {
    assert(arg.len <= max_len);
    assert(r.git_dir.len > 0);
    const oid = (try revs.resolve(r, arg)) orelse return false;
    if (abbrev_ref) {
        if (eq(arg, "HEAD") or eq(arg, "@")) {
            const ref = r.headRef();
            try out.print(c.a, "{s}\n", .{if (ref) |x| changes.shortRef(x) else "HEAD"});
        } else try out.print(
            c.a,
            "{s}\n",
            .{if (revs.refOf(r, arg)) |x| changes.shortRef(x) else arg},
        );
        return true;
    }
    if (short) |n| {
        const name = try revs.abbrev(r, oid);
        try out.print(c.a, "{s}\n", .{if (n > name.len) object.hex(oid)[0..@min(n, 40)] else name});
        return true;
    }
    try out.print(c.a, "{s}\n", .{&object.hex(oid)});
    return true;
}

/// `git config [--get] NAME [VALUE]`, `--list`, and `--unset`.
pub fn config(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var words: std.ArrayList(Bytes) = .empty;
    var list = false;
    for (args[1..]) |arg| {
        if (eq(arg, "--list") or eq(arg, "-l")) {
            list = true;
        } else if (arg.len > 0 and arg[0] != '-') try words.append(c.a, arg);
    }
    var r = (try c.need()) orelse return 128;
    if (list) {
        const text = r.readFile(try r.path("config")) orelse "";
        try c.write(try configList(c.a, text));
        return 0;
    }
    if (words.items.len == 0) {
        c.err("error: no action specified\n", .{});
        return 129;
    }
    if (words.items.len == 1) {
        const value = r.config(words.items[0]) orelse return 1;
        try c.out("{s}\n", .{value});
        return 0;
    }
    try r.setConfig(words.items[0], words.items[1]);
    return 0;
}

fn configList(a: Allocator, text: Bytes) Error!Bytes {
    assert(text.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var section: Bytes = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const close = std.mem.findScalarLast(u8, line, ']') orelse continue;
            const inner = line[1..close];
            const space = std.mem.findScalar(u8, inner, ' ');
            section = if (space) |s| try a.print(
                "{s}.{s}",
                .{ inner[0..s], std.mem.trim(u8, inner[s + 1 ..], " \"") },
            ) else inner;
            continue;
        }
        const e = std.mem.findScalar(u8, line, '=') orelse line.len;
        const key = std.mem.trim(u8, line[0..e], " \t");
        const value = if (e < line.len) std.mem.trim(u8, line[e + 1 ..], " \t") else "true";
        try out.print(a, "{s}.{s}={s}\n", .{ section, key, value });
    }
    assert(out.items.len <= max_len + text.len);
    return out.items;
}
