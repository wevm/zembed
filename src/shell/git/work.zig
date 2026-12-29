//! Trees as flat path lists, the work tree with its ignore rules (gitignore.txt), and
//! pathspecs (glossary-content.txt, "pathspec"). Walks keep explicit stacks.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const glob = @import("../glob.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const repo_mod = @import("repo.zig");
const Repo = repo_mod.Repo;
const Error = repo_mod.Error;
const Oid = object.Oid;

/// The most files and directories one walk visits.
const max_walk = 1 << 20;

/// One file of a tree, the index or the work tree, by its path from the top.
pub const Item = struct { path: Bytes, mode: u32, oid: Oid };

fn lessItem(_: void, x: Item, y: Item) bool {
    assert(x.path.len <= max_len);
    assert(y.path.len <= max_len);
    return std.mem.lessThan(u8, x.path, y.path);
}

pub fn sortItems(items: []Item) void {
    assert(items.len <= max_walk);
    std.mem.sort(Item, items, {}, lessItem);
    assert(items.len <= max_walk);
}

/// Every file below a tree, sorted by path.
pub fn flatten(r: *const Repo, root: Oid) Error![]Item {
    assert(r.git_dir.len > 0);
    const Pending = struct { prefix: Bytes, oid: Oid };
    var stack: std.ArrayList(Pending) = .empty;
    try stack.append(r.a, .{ .prefix = "", .oid = root });
    assert(stack.items.len > 0);
    var out: std.ArrayList(Item) = .empty;
    var steps: u32 = 0;
    while (stack.pop()) |p| : (steps += 1) {
        if (steps >= max_walk) return error.Limit;
        for (try r.tree(p.oid)) |e| {
            const full = if (p.prefix.len == 0) e.name else try r.a.print(
                "{s}/{s}",
                .{ p.prefix, e.name },
            );
            if (e.mode == object.mode_tree) {
                try stack.append(r.a, .{ .prefix = full, .oid = e.oid });
            } else try out.append(r.a, .{ .path = full, .mode = e.mode, .oid = e.oid });
        }
    }
    sortItems(out.items);
    return out.items;
}

/// The files of HEAD's tree, or none before the first commit.
pub fn headItems(r: *const Repo) Error![]Item {
    assert(r.git_dir.len > 0);
    const oid = r.head() orelse return &.{};
    const c = try r.commit(oid);
    assert(c.parents.len <= max_len);
    return flatten(r, c.tree);
}

pub fn treeItems(r: *const Repo, commit_oid: Oid) Error![]Item {
    assert(r.git_dir.len > 0);
    const c = try r.commit(commit_oid);
    assert(c.parents.len <= max_len);
    return flatten(r, c.tree);
}

pub fn indexItems(a: Allocator, entries: []const index.Entry) Allocator.Error![]Item {
    assert(entries.len <= index.max_entries);
    const out = try a.alloc(Item, entries.len);
    for (entries, out) |e, *o| o.* = .{ .path = e.path, .mode = e.mode, .oid = e.oid };
    assert(out.len == entries.len);
    return out;
}

/// Writes the trees of sorted items, deepest directories first, and returns the root's.
pub fn writeTree(r: *const Repo, items: []const Item) Error!Oid {
    assert(items.len <= max_len);
    assert(items.len <= max_walk);
    var dirs: std.StringArrayHashMapUnmanaged(std.ArrayList(object.Entry)) = .empty;
    try dirs.put(r.a, "", .empty);
    for (items) |item| {
        var path = item.path;
        var entry: object.Entry = .{ .mode = item.mode, .name = "", .oid = item.oid };
        for (0..max_walk) |_| {
            const slash = std.mem.findScalarLast(u8, path, '/');
            const dir = if (slash) |s| path[0..s] else "";
            entry.name = if (slash) |s| path[s + 1 ..] else path;
            const slot = try dirs.getOrPut(r.a, dir);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(r.a, entry);
            if (slot.found_existing or dir.len == 0) break;
            entry = .{ .mode = object.mode_tree, .name = "", .oid = object.zero };
            path = dir;
        }
    }
    return writeDirs(r, &dirs);
}

/// Each directory's subtree entries hold a zero object until that directory is written.
fn writeDirs(
    r: *const Repo,
    dirs: *std.StringArrayHashMapUnmanaged(std.ArrayList(object.Entry)),
) Error!Oid {
    assert(dirs.count() > 0);
    const keys = try r.a.dupe(Bytes, dirs.keys());
    std.mem.sort(Bytes, keys, {}, deeperFirst);
    var done: std.StringHashMapUnmanaged(Oid) = .empty;
    for (keys) |dir| {
        const list = dirs.getPtr(dir).?;
        for (list.items) |*e| {
            if (e.mode != object.mode_tree) continue;
            const sub = if (dir.len == 0) e.name else try r.a.print("{s}/{s}", .{ dir, e.name });
            e.oid = done.get(sub) orelse return error.Corrupt;
        }
        try done.put(r.a, dir, try r.writeObject(.tree, try object.encodeTree(r.a, list.items)));
    }
    assert(done.count() == keys.len);
    return done.get("").?;
}

fn deeperFirst(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    const dx = std.mem.countScalar(u8, x, '/') + @intFromBool(x.len > 0);
    const dy = std.mem.countScalar(u8, y, '/') + @intFromBool(y.len > 0);
    if (dx != dy) return dx > dy;
    return std.mem.lessThan(u8, x, y);
}

/// One line of a `.gitignore`, scoped to the directory that holds it.
const Rule = struct {
    base: Bytes,
    pattern: glob.Pattern,
    negate: bool,
    dir_only: bool,
    /// A pattern with a slash before its end matches the path from `base`.
    anchored: bool,
};

pub const Ignore = struct {
    rules: std.ArrayList(Rule) = .empty,

    /// Adds the rules of one ignore file in `base`, a directory path from the top.
    pub fn load(ig: *Ignore, a: Allocator, base: Bytes, text: Bytes) Error!void {
        assert(base.len <= max_len);
        assert(text.len <= max_len);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            var line = std.mem.trimEnd(u8, raw, " \r");
            if (line.len == 0 or line[0] == '#') continue;
            const negate = line[0] == '!';
            if (negate) line = line[1..];
            const dir_only = line.len > 0 and line[line.len - 1] == '/';
            if (dir_only) line = line[0 .. line.len - 1];
            if (line.len == 0) continue;
            const anchored = std.mem.findScalar(u8, line, '/') != null;
            if (line[0] == '/') line = line[1..];
            try ig.rules.append(a, .{
                .base = base,
                .pattern = try glob.compile(a, line, null, false),
                .negate = negate,
                .dir_only = dir_only,
                .anchored = anchored,
            });
        }
    }

    /// Whether a path from the top is ignored. The last matching rule decides.
    pub fn ignored(ig: *const Ignore, a: Allocator, path: Bytes, is_dir: bool) Error!bool {
        assert(path.len <= max_len);
        var result = false;
        for (ig.rules.items) |rule| {
            if (rule.dir_only and !is_dir) continue;
            const rel = within(rule.base, path) orelse continue;
            const subject = if (rule.anchored) rel else std.fs.path.basename(rel);
            if (try glob.matches(a, rule.pattern, subject, false)) result = !rule.negate;
        }
        assert(ig.rules.items.len <= max_len);
        return result;
    }
};

fn within(base: Bytes, path: Bytes) ?Bytes {
    assert(base.len <= max_len);
    assert(path.len <= max_len);
    if (base.len == 0) return path;
    if (path.len <= base.len or !std.mem.startsWith(u8, path, base)) return null;
    if (path[base.len] != '/') return null;
    return path[base.len + 1 ..];
}

/// A file or a directory of the work tree that the walk reached.
pub const Found = struct { path: Bytes, dir: bool, ignored: bool };

/// Lists the work tree below the top, skipping `.git`. A directory that ignore rules
/// cover appears once and its contents not at all.
pub fn walk(r: *const Repo, ig: *Ignore) Error![]Found {
    assert(r.work != null);
    var out: std.ArrayList(Found) = .empty;
    var stack: std.ArrayList(Bytes) = .empty;
    try stack.append(r.a, "");
    assert(stack.items.len > 0);
    if (r.readFile(try r.path("info/exclude"))) |text| try ig.load(r.a, "", text);
    var steps: u32 = 0;
    while (stack.pop()) |dir| : (steps += 1) {
        if (steps >= max_walk) return error.Limit;
        const names = try r.sh.listKinds(r.a, try r.workPath(dir));
        // A directory's rules cover only the names below it, which the loop below reaches
        // first. A `.gitignore` the listing lacks is missing.
        for (names) |named| if (std.mem.eql(u8, named.name, ".gitignore")) {
            try loadIgnore(r, ig, dir);
        };
        for (names) |named| {
            const name = named.name;
            if (std.mem.eql(u8, name, ".git")) continue;
            const rel = if (dir.len == 0) name else try r.a.print("{s}/{s}", .{ dir, name });
            // Git tracks a link itself, so the walk never enters the directory it names.
            const is_dir = named.kind == 'd';
            const ign = try ig.ignored(r.a, rel, is_dir);
            try out.append(r.a, .{ .path = rel, .dir = is_dir, .ignored = ign });
            if (is_dir and !ign) try stack.append(r.a, rel);
        }
    }
    std.mem.sort(Found, out.items, {}, lessFound);
    return out.items;
}

fn lessFound(_: void, x: Found, y: Found) bool {
    assert(x.path.len <= max_len);
    assert(y.path.len <= max_len);
    return std.mem.lessThan(u8, x.path, y.path);
}

fn loadIgnore(r: *const Repo, ig: *Ignore, dir: Bytes) Error!void {
    assert(r.work != null);
    assert(dir.len <= max_len);
    const file = try r.workPath(if (dir.len == 0) ".gitignore" else try r.a.print(
        "{s}/.gitignore",
        .{dir},
    ));
    if (r.readFile(file)) |text| try ig.load(r.a, dir, text);
}

/// A work tree file as `git add` would stage it. A backend that knows the blob's name spares
/// the read, and `data` is then null.
pub const File = struct { item: Item, size: u32, data: ?Bytes };

/// The work tree's file or link at a path from the top, or null when neither is there. The
/// mode tells only a link from a file.
pub fn workFile(r: *const Repo, rel: Bytes) Error!?File {
    assert(rel.len > 0);
    assert(r.work != null);
    const abs = try r.workPath(rel);
    const found = r.lstat(abs) orelse return null;
    if (found.whole) return null;
    const link = found.meta.isLink();
    const mode = if (link) object.mode_link else object.mode_file;
    if (found.blob) |oid| {
        const item: Item = .{ .path = rel, .mode = mode, .oid = oid };
        return .{ .item = item, .size = found.count, .data = null };
    }
    const data = (if (link) try r.readLink(abs) else r.readFile(abs)) orelse return null;
    const item: Item = .{ .path = rel, .mode = mode, .oid = object.name(.blob, data) };
    return .{ .item = item, .size = @intCast(data.len), .data = data };
}

pub fn workBlob(r: *const Repo, rel: Bytes) Error!?Item {
    assert(rel.len > 0);
    assert(r.work != null);
    return if (try workFile(r, rel)) |file| file.item else null;
}

/// Whether the work tree already holds an item's file.
pub fn holds(r: *const Repo, item: Item) Error!bool {
    assert(item.path.len > 0);
    assert(item.mode != 0);
    if (item.mode == object.mode_submodule) return true;
    const here = (try workBlob(r, item.path)) orelse return false;
    if ((here.mode == object.mode_link) != (item.mode == object.mode_link)) return false;
    return std.mem.eql(u8, &here.oid, &item.oid);
}

/// Paths the user named, each relative to the top: a file, a directory, or a glob.
pub const Pathspec = struct {
    items: []const Bytes,
    globs: []const ?glob.Pattern,

    pub fn all(p: Pathspec) bool {
        assert(p.items.len == p.globs.len);
        assert(p.items.len <= max_len);
        return p.items.len == 0;
    }

    pub fn matches(p: Pathspec, a: Allocator, path: Bytes) Error!bool {
        assert(p.items.len == p.globs.len);
        assert(path.len <= max_len);
        if (p.items.len == 0) return true;
        for (p.items, p.globs) |item, g| {
            if (item.len == 0 or std.mem.eql(u8, item, path)) return true;
            if (std.mem.startsWith(u8, path, item) and path.len > item.len and
                (path[item.len] == '/' or item[item.len - 1] == '/')) return true;
            if (g) |pattern| if (try glob.matches(a, pattern, path, false)) return true;
        }
        return false;
    }
};

/// Turns paths relative to the working directory into a pathspec from the top.
pub fn pathspec(r: *const Repo, args: []const Bytes) Error!Pathspec {
    assert(args.len <= max_len);
    const items = try r.a.alloc(Bytes, args.len);
    const globs = try r.a.alloc(?glob.Pattern, args.len);
    for (args, items, globs) |arg, *item, *g| {
        item.* = try topRelative(r, arg);
        g.* = if (glob.special(item.*, null, false))
            try glob.compile(r.a, item.*, null, false)
        else
            null;
    }
    assert(items.len == globs.len);
    return .{ .items = items, .globs = globs };
}

/// A path typed in the working directory, as a path from the top of the work tree.
pub fn topRelative(r: *const Repo, arg: Bytes) Error!Bytes {
    assert(arg.len <= max_len);
    assert(r.git_dir[0] == '/');
    const top = r.work orelse return arg;
    const abs = try r.sh.resolve(r.a, arg);
    if (std.mem.eql(u8, abs, top)) return "";
    const rel = within(if (std.mem.eql(u8, top, "/")) "" else top, abs) orelse
        return error.Missing;
    const keep_slash = arg.len > 0 and arg[arg.len - 1] == '/';
    return if (keep_slash) r.a.print("{s}/", .{rel}) else rel;
}

/// A path from the top, as the working directory sees it: `../README.md` from `src`.
pub fn cwdRelative(r: *const Repo, path: Bytes) Error!Bytes {
    assert(path.len <= max_len);
    var prefix = r.prefix;
    var ups: u32 = 0;
    for (0..max_walk) |_| {
        if (prefix.len == 0 or std.mem.startsWith(u8, path, prefix)) break;
        const trimmed = prefix[0 .. prefix.len - 1];
        prefix = if (std.mem.findScalarLast(u8, trimmed, '/')) |s| prefix[0 .. s + 1] else "";
        ups += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..ups) |_| try out.appendSlice(r.a, "../");
    try out.appendSlice(r.a, path[prefix.len..]);
    assert(out.items.len >= path.len - prefix.len);
    return out.items;
}
