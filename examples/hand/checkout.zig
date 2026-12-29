//! A reference Hand adapter over a git checkout. `push` writes a runtime's change record for a
//! read-only mount onto a checkout of the record's commit, and `pull` reads the checkout back
//! as a record that `fs.apply` merges against the record pushed. A host copies this file,
//! opens a checkout, pushes, runs its native command there, pulls and applies.
//!
//! Git compares the disk with the commit, so `pull` reads only the files that differ and
//! leaves out what `.gitignore` names, such as build output. Git tracks no empty directory and
//! no permission bits beyond the executable bit. `pull` therefore reports a directory only when
//! it holds a change or the pushed record named it, and a file's mode only when the file
//! differs. A move in the pushed record comes back as a move while its target still holds a
//! directory. A move the command makes comes back as deletions and files.
//!
//! The adapter runs `git` and writes only inside the checkout and its `.git` directory. It
//! never writes a record path at or below `/.git`, since a guest's `.git/config` or hook could
//! run code on the Hand. A guest's `git add` or `git commit` on a mount with history leaves
//! such paths. `push` skips them, and `pull` repeats the base's, so `fs.apply` keeps the
//! guest's commits in the runtime and the Hand commits for itself. An edit below a symbolic
//! link of the checkout fails with `Escapes`, so a record never writes through one.
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// One read-only mount's edits, as `fs.changes` returns them and `fs.apply` takes them.
pub const Changes = sdk.Runtime.Files.Changes;

/// Bytes `pull` reads from one file at most. A larger file fails with `TooLarge`.
pub const max_file_bytes: u32 = 64 << 20;
/// Bytes one git command may print, such as the list of every directory of the commit.
const max_git_output: u32 = 256 << 20;
/// The index file the adapter's own git commands use, inside the checkout's `.git`.
const index_name = "zembed-index";
/// The directory a moved tree passes through, inside the checkout's `.git`.
const stash_name = "zembed-move";
/// The mode the overlay gives a directory it makes.
const default_directory: u32 = 0o755;

/// The adapter's own failures. File and process errors pass through unchanged.
pub const Error = error{
    /// The record names another commit than the checkout's.
    Revision,
    /// A record path is not absolute and canonical, or names the root.
    InvalidPath,
    /// A record path lies below a symbolic link of the checkout.
    Escapes,
    /// A git command failed. Its standard error goes to the log.
    Git,
};

/// A git checkout that serves as a Hand for one read-only mount.
pub const Checkout = struct {
    gpa: Allocator,
    io: std.Io,
    /// The checkout's root, absolute. The caller owns it.
    root: []const u8,
    dir: Dir,
    /// The checkout's `.git` directory, absolute.
    git_dir: []u8,
    /// The commit at HEAD when the checkout opened, in hex. Records name it as `version`.
    commit: [40]u8,
    /// The host's environment, for git.
    environ: std.process.Environ.Map,
    /// The host's environment with `GIT_INDEX_FILE` set to the adapter's own index.
    indexed: std.process.Environ.Map,

    /// What `open` reads.
    pub const Options = struct {
        /// The checkout's root, an absolute path that outlives the checkout.
        root: []const u8,
        /// The environment git runs with.
        environ: *const std.process.Environ.Map,
    };

    /// What `pull` compares against.
    pub const Pull = struct {
        /// The record pushed last, which `fs.apply` also takes as `base`.
        base: Changes = .{},
    };

    const Git = enum { plain, indexed };

    /// Opens the checkout at `options.root` and pins the commit at its HEAD.
    pub fn open(gpa: Allocator, io: std.Io, options: Options) !Checkout {
        assert(std.fs.path.isAbsolute(options.root));
        var self: Checkout = .{
            .gpa = gpa,
            .io = io,
            .root = options.root,
            .dir = try Dir.cwd().openDir(io, options.root, .{}),
            .git_dir = &.{},
            .commit = undefined,
            .environ = undefined,
            .indexed = undefined,
        };
        errdefer self.dir.close(io);
        self.environ = try options.environ.clone(gpa);
        errdefer self.environ.deinit();
        self.indexed = try options.environ.clone(gpa);
        errdefer self.indexed.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const head = try self.git(arena, .plain, &.{ "rev-parse", "--verify", "HEAD^{commit}" });
        const hex = std.mem.trimEnd(u8, head, "\n");
        if (hex.len != self.commit.len) return error.Git;
        @memcpy(&self.commit, hex);
        const git_dir = try self.git(arena, .plain, &.{ "rev-parse", "--absolute-git-dir" });
        self.git_dir = try gpa.dupe(u8, std.mem.trimEnd(u8, git_dir, "\n"));
        errdefer gpa.free(self.git_dir);
        const index = try std.fs.path.join(arena, &.{ self.git_dir, index_name });
        try self.indexed.put("GIT_INDEX_FILE", index);
        assert(std.fs.path.isAbsolute(self.git_dir));
        return self;
    }

    pub fn deinit(self: *Checkout) void {
        self.dir.close(self.io);
        self.gpa.free(self.git_dir);
        self.environ.deinit();
        self.indexed.deinit();
        self.* = undefined;
    }

    /// Makes the checkout show what `changes` shows over the commit. It resets tracked files to
    /// the commit and removes untracked ones, keeps ignored files, then applies the record in
    /// the order `Changes` names, without the paths at or below `/.git`. A record of another
    /// commit fails with `Revision` and an invalid path with `InvalidPath`, both before any edit.
    pub fn push(self: *Checkout, changes: Changes) !void {
        if (changes.version) |version| {
            if (!std.mem.eql(u8, version, &self.commit)) return error.Revision;
        }
        try validRecord(changes);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        _ = try self.git(arena, .plain, &.{ "reset", "--hard", "-q", &self.commit });
        _ = try self.git(arena, .plain, &.{ "clean", "-fdq" });
        // The deletions outside every move's target come first, then the moves, which read the
        // commit, then the deletions inside a target.
        for (changes.deleted) |path| {
            if (inGit(path) or movedUnder(changes.moved, path)) continue;
            try self.remove(path);
        }
        for (changes.moved) |move| {
            if (inGit(move.from) or inGit(move.to)) continue;
            try self.materialize(arena, move);
        }
        for (changes.deleted) |path| {
            if (inGit(path) or !movedUnder(changes.moved, path)) continue;
            try self.remove(path);
        }
        for (changes.directories) |path| {
            if (!inGit(path)) try self.makeDirectory(path, default_directory);
        }
        for (changes.modes) |entry| {
            if (!inGit(entry.path)) try self.makeDirectory(entry.path, entry.mode);
        }
        for (changes.files) |file| if (!inGit(file.path)) try self.writeFile(file);
        for (changes.links) |link| if (!inGit(link.path)) try self.writeLink(link);
        assert(changes.version == null or std.mem.eql(u8, changes.version.?, &self.commit));
    }

    /// The checkout's edits over the commit, as a record for `fs.apply` with `options.base` as
    /// its base. The arena owns the result. Every list is sorted, as `fs.changes` sorts it.
    pub fn pull(self: *Checkout, arena: Allocator, options: Pull) !Changes {
        var scan: Scan = .{ .checkout = self, .arena = arena };
        defer self.dropIndex();
        try scan.load(options.base);
        try scan.compare();
        return scan.finish(options.base);
    }

    // Runs git in the checkout. The arena owns the output.
    fn git(self: *Checkout, arena: Allocator, kind: Git, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ "git", "-C", self.root });
        try argv.appendSlice(arena, args);
        const result = try std.process.run(arena, self.io, .{
            .argv = argv.items,
            .environ_map = if (kind == .indexed) &self.indexed else &self.environ,
            .stdout_limit = .limited(max_git_output),
            .stderr_limit = .limited(1 << 20),
        });
        if (!result.term.success()) {
            std.log.err("git {s}: {s}", .{ args[0], result.stderr });
            return error.Git;
        }
        assert(argv.items.len == args.len + 3);
        return result.stdout;
    }

    fn dropIndex(self: *Checkout) void {
        const index = self.indexed.get("GIT_INDEX_FILE").?;
        Dir.cwd().deleteFile(self.io, index) catch {};
    }

    // The kind of the entry at a record path, without following a final link.
    fn kindAt(self: *Checkout, path: []const u8) !?std.Io.File.Kind {
        assert(path.len > 1);
        assert(path[0] == '/');
        const options: Dir.StatFileOptions = .{ .follow_symlinks = false };
        const stat = self.dir.statFile(self.io, path[1..], options) catch |err|
            switch (err) {
                error.FileNotFound, error.NotDir => return null,
                else => |e| return e,
            };
        return stat.kind;
    }

    // Fails with `Escapes` when a directory above `path` is a symbolic link.
    fn contained(self: *Checkout, path: []const u8) !void {
        assert(path[0] == '/');
        var at: usize = 1;
        while (std.mem.indexOfScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            const kind = try self.kindAt(path[0..slash]) orelse return;
            if (kind == .sym_link) return error.Escapes;
        }
        assert(at <= path.len);
    }

    fn remove(self: *Checkout, path: []const u8) !void {
        try self.contained(path);
        try self.dir.deleteTree(self.io, path[1..]);
        assert(try self.kindAt(path) == null);
    }

    fn makeParent(self: *Checkout, path: []const u8) !void {
        const parent = std.fs.path.dirname(path[1..]) orelse return;
        assert(parent.len < path.len);
        try self.dir.createDirPath(self.io, parent);
    }

    fn makeDirectory(self: *Checkout, path: []const u8, mode: u32) !void {
        try self.contained(path);
        const kind = try self.kindAt(path);
        if (kind != null and kind.? != .directory) try self.dir.deleteTree(self.io, path[1..]);
        try self.dir.createDirPath(self.io, path[1..]);
        try self.dir.setFilePermissions(self.io, path[1..], .fromMode(@intCast(mode)), .{});
        assert(try self.kindAt(path) == .directory);
    }

    fn writeFile(self: *Checkout, file: Changes.File) !void {
        try self.contained(file.path);
        const kind = try self.kindAt(file.path);
        if (kind != null and kind.? != .file) try self.dir.deleteTree(self.io, file.path[1..]);
        try self.makeParent(file.path);
        try self.dir.writeFile(self.io, .{ .sub_path = file.path[1..], .data = file.data });
        const mode: std.Io.File.Permissions = .fromMode(@intCast(file.mode));
        try self.dir.setFilePermissions(self.io, file.path[1..], mode, .{});
        assert(try self.kindAt(file.path) == .file);
    }

    fn writeLink(self: *Checkout, link: Changes.Link) !void {
        try self.contained(link.path);
        try self.dir.deleteTree(self.io, link.path[1..]);
        try self.makeParent(link.path);
        try self.dir.symLink(self.io, link.target, link.path[1..], .{});
        assert(try self.kindAt(link.path) == .sym_link);
    }

    // Writes the commit's tree at `move.from` to `move.to`. Git checks it out into a stash
    // inside `.git` with the adapter's own index, and a rename puts it in place.
    fn materialize(self: *Checkout, arena: Allocator, move: Changes.Move) !void {
        try self.contained(move.to);
        const stash = try std.fs.path.join(arena, &.{ self.git_dir, stash_name });
        try Dir.cwd().deleteTree(self.io, stash);
        try Dir.cwd().createDirPath(self.io, stash);
        defer Dir.cwd().deleteTree(self.io, stash) catch {};
        defer self.dropIndex();
        const work_tree = try arena.print("--work-tree={s}", .{stash});
        _ = try self.git(arena, .indexed, &.{
            work_tree, "checkout", &self.commit, "--", move.from[1..],
        });
        try self.makeParent(move.to);
        const from = try std.fs.path.join(arena, &.{ stash, move.from[1..] });
        try Dir.rename(Dir.cwd(), from, self.dir, move.to[1..], self.io);
        assert(try self.kindAt(move.to) == .directory);
    }
};

// One `pull`: git's view of the disk against the commit, and the record it builds.
const Scan = struct {
    checkout: *Checkout,
    arena: Allocator,
    /// Every directory of the commit, as a record path.
    trees: std.StringHashMapUnmanaged(void) = .empty,
    /// The pushed moves whose targets still hold a directory, none inside another's target.
    moves: std.ArrayList(Changes.Move) = .empty,
    files: std.ArrayList(Changes.File) = .empty,
    links: std.ArrayList(Changes.Link) = .empty,
    deleted: std.StringArrayHashMapUnmanaged(void) = .empty,
    directories: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// One entry of a git listing: a mode, an object and a record path.
    const Entry = struct { mode: []const u8, sha: []const u8, path: []const u8 };

    // Fills the adapter's index from the disk and loads the commit's directories and the
    // moves that still hold.
    fn load(self: *Scan, base: Changes) !void {
        const c = self.checkout;
        // A copy of the checkout's index keeps git's file times, so `add` rereads only the
        // files that changed. Without one, git reads every file once.
        const index = c.indexed.get("GIT_INDEX_FILE").?;
        const own = try std.fs.path.join(self.arena, &.{ c.git_dir, "index" });
        Dir.cwd().copyFile(own, Dir.cwd(), index, c.io, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        _ = try c.git(self.arena, .indexed, &.{ "read-tree", "-m", &c.commit });
        _ = try c.git(self.arena, .indexed, &.{ "add", "-A" });
        const trees = try c.git(self.arena, .plain, &.{
            "ls-tree", "-r", "-d", "-z", "--name-only", &c.commit,
        });
        var names = std.mem.splitScalar(u8, trees, 0);
        while (names.next()) |name| {
            if (name.len == 0) continue;
            try self.trees.put(self.arena, try std.mem.concat(self.arena, u8, &.{ "/", name }), {});
        }
        for (base.moved) |move| {
            if (inGit(move.from) or inGit(move.to)) continue;
            if (try c.kindAt(move.to) != .directory) continue;
            if (movedUnder(base.moved, move.to)) continue;
            try self.moves.append(self.arena, move);
        }
        assert(self.moves.items.len <= base.moved.len);
    }

    // Collects every path that differs from the commit, or from a held move's source.
    fn compare(self: *Scan) !void {
        const c = self.checkout;
        const raw = try c.git(self.arena, .indexed, &.{
            "diff-index", "--cached", "--raw", "-z", "--no-renames", &c.commit,
        });
        var fields = std.mem.splitScalar(u8, raw, 0);
        while (fields.next()) |meta| {
            if (meta.len == 0) continue;
            const name = fields.next() orelse return error.Git;
            // A raw line reads `:old new sha sha status`.
            var parts = std.mem.tokenizeScalar(u8, meta, ' ');
            _ = parts.next() orelse return error.Git;
            const mode = parts.next() orelse return error.Git;
            _ = parts.next() orelse return error.Git;
            _ = parts.next() orelse return error.Git;
            const status = parts.next() orelse return error.Git;
            const path = try std.mem.concat(self.arena, u8, &.{ "/", name });
            if (self.heldMove(path) != null) continue;
            if (status[0] == 'D') try self.gone(path) else try self.present(path, mode);
        }
        for (self.moves.items) |move| try self.compareMove(move);
    }

    // Compares the disk below a held move's target with the commit below its source.
    fn compareMove(self: *Scan, move: Changes.Move) !void {
        const c = self.checkout;
        const listed = try c.git(self.arena, .plain, &.{
            "ls-tree", "-r", "-z", "--full-tree", &c.commit, "--", move.from[1..],
        });
        var source: std.StringHashMapUnmanaged(Entry) = .empty;
        var lines = std.mem.splitScalar(u8, listed, 0);
        while (lines.next()) |line| {
            // A tree line reads `mode type sha\tpath`.
            const entry = try parseEntry(self.arena, line, 2) orelse continue;
            try source.put(self.arena, entry.path[move.from.len..], entry);
        }
        const staged = try c.git(self.arena, .indexed, &.{
            "ls-files", "-s", "-z", "--", move.to[1..],
        });
        lines = std.mem.splitScalar(u8, staged, 0);
        while (lines.next()) |line| {
            // An index line reads `mode sha stage\tpath`.
            const entry = try parseEntry(self.arena, line, 1) orelse continue;
            const rest = entry.path[move.to.len..];
            if (source.fetchRemove(rest)) |kv| {
                const same = std.mem.eql(u8, kv.value.mode, entry.mode) and
                    std.mem.eql(u8, kv.value.sha, entry.sha);
                if (same) continue;
            }
            try self.present(entry.path, entry.mode);
        }
        var left = source.iterator();
        while (left.next()) |kv| {
            try self.gone(try std.mem.concat(self.arena, u8, &.{ move.to, kv.key_ptr.* }));
        }
        assert(source.count() == 0 or self.deleted.count() > 0);
    }

    // The held move whose target holds `path`, or is `path`.
    fn heldMove(self: *const Scan, path: []const u8) ?Changes.Move {
        for (self.moves.items) |move| {
            if (std.mem.eql(u8, move.to, path) or below(move.to, path)) return move;
        }
        return null;
    }

    // Whether the backend's view, before any deletion, holds a directory at `path`.
    fn backendDirectory(self: *const Scan, path: []const u8) !bool {
        const move = self.heldMove(path) orelse return self.trees.contains(path);
        if (move.to.len == path.len) return true;
        const mapped = try std.mem.concat(self.arena, u8, &.{ move.from, path[move.to.len..] });
        assert(mapped.len > move.from.len);
        return self.trees.contains(mapped);
    }

    // Records the removal of `path`, or of the highest directory above it the disk lost.
    fn gone(self: *Scan, path: []const u8) !void {
        assert(path[0] == '/');
        var at: usize = 1;
        while (std.mem.indexOfScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            if (try self.checkout.kindAt(path[0..slash]) != .directory) {
                return self.deleted.put(self.arena, path[0..slash], {});
            }
        }
        try self.deleted.put(self.arena, path, {});
    }

    // Records the file or link at `path` with its bytes, and each directory above it that the
    // backend lacks. Git's mode 160000 names a submodule, which the record leaves out.
    fn present(self: *Scan, path: []const u8, mode: []const u8) !void {
        const c = self.checkout;
        if (std.mem.eql(u8, mode, "160000")) return;
        var at: usize = 1;
        while (std.mem.indexOfScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            const parent = path[0..slash];
            if (try self.backendDirectory(parent)) continue;
            try self.directories.put(self.arena, parent, {});
        }
        if (std.mem.eql(u8, mode, "120000")) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const len = try c.dir.readLink(c.io, path[1..], &buf);
            const target = try self.arena.dupe(u8, buf[0..len]);
            return self.links.append(self.arena, .{ .path = path, .target = target });
        }
        const data = try c.dir.readFileAlloc(c.io, path[1..], self.arena, .limited(max_file_bytes));
        const stat = try c.dir.statFile(c.io, path[1..], .{ .follow_symlinks = false });
        const perm: u32 = @intCast(stat.permissions.toMode() & 0o7777);
        try self.files.append(self.arena, .{ .path = path, .data = data, .mode = perm });
    }

    // Repeats the base's edits at or below `/.git`, which `push` skipped, so `fs.apply` finds
    // them as the Hand started and keeps the runtime's.
    fn keepGit(self: *Scan, base: Changes) !void {
        for (base.files) |file| if (inGit(file.path)) try self.files.append(self.arena, file);
        for (base.links) |link| if (inGit(link.path)) try self.links.append(self.arena, link);
        for (base.deleted) |path| if (inGit(path)) try self.deleted.put(self.arena, path, {});
        for (base.directories) |path| {
            if (inGit(path)) try self.directories.put(self.arena, path, {});
        }
        for (base.moved) |move| {
            if (inGit(move.from) or inGit(move.to)) try self.moves.append(self.arena, move);
        }
        assert(self.moves.items.len <= base.moved.len);
    }

    // Adds what git cannot list: the pushed directories that remain, and changed modes.
    fn finish(self: *Scan, base: Changes) !Changes {
        const c = self.checkout;
        for (base.directories) |path| {
            if (inGit(path)) continue;
            if (try c.kindAt(path) != .directory) continue;
            if (try self.backendDirectory(path)) continue;
            try self.directories.put(self.arena, path, {});
        }
        // A move's target that the commit held was removed before the move, as the base says.
        for (self.moves.items) |move| for (base.deleted) |path| {
            if (std.mem.eql(u8, path, move.to)) try self.deleted.put(self.arena, path, {});
        };
        var modes: std.ArrayList(Changes.Mode) = .empty;
        var candidates: std.ArrayList([]const u8) = .empty;
        try candidates.appendSlice(self.arena, self.directories.keys());
        for (base.modes) |entry| try candidates.append(self.arena, entry.path);
        sortPaths(candidates.items);
        var last: []const u8 = "";
        for (candidates.items) |path| {
            if (std.mem.eql(u8, path, last) or inGit(path)) continue;
            last = path;
            if (try c.kindAt(path) != .directory) continue;
            const stat = try c.dir.statFile(c.io, path[1..], .{});
            const perm: u32 = @intCast(stat.permissions.toMode() & 0o7777);
            if (perm == default_directory) continue;
            try modes.append(self.arena, .{ .path = path, .mode = perm });
        }
        for (base.modes) |entry| if (inGit(entry.path)) try modes.append(self.arena, entry);
        try self.keepGit(base);
        const deleted = self.deleted.keys();
        const directories = self.directories.keys();
        sortPaths(deleted);
        sortPaths(directories);
        std.mem.sortUnstable(Changes.File, self.files.items, {}, lessPath(Changes.File));
        std.mem.sortUnstable(Changes.Link, self.links.items, {}, lessPath(Changes.Link));
        std.mem.sortUnstable(Changes.Mode, modes.items, {}, lessPath(Changes.Mode));
        std.mem.sortUnstable(Changes.Move, self.moves.items, {}, lessMove);
        return .{
            .files = self.files.items,
            .directories = directories,
            .deleted = deleted,
            .links = self.links.items,
            .modes = modes.items,
            .moved = self.moves.items,
            .version = try self.arena.dupe(u8, &c.commit),
        };
    }
};

// Parses `mode ... sha\tpath` into a record path, with `skip` fields from the mode to the SHA.
// A blank line returns null. The arena owns the path.
fn parseEntry(arena: Allocator, line: []const u8, skip: u32) !?Scan.Entry {
    if (line.len == 0) return null;
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.Git;
    var parts = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
    const mode = parts.next() orelse return error.Git;
    var sha = parts.next() orelse return error.Git;
    // An index line puts the SHA first, a tree line puts the type first.
    if (skip == 2) sha = parts.next() orelse return error.Git;
    assert(sha.len == 40 or sha.len == 64);
    const path = try std.mem.concat(arena, u8, &.{ "/", line[tab + 1 ..] });
    return .{ .mode = mode, .sha = sha, .path = path };
}

fn below(base: []const u8, path: []const u8) bool {
    return path.len > base.len and path[base.len] == '/' and std.mem.startsWith(u8, path, base);
}

fn movedUnder(moved: []const Changes.Move, path: []const u8) bool {
    for (moved) |move| if (below(move.to, path)) return true;
    return false;
}

fn sortPaths(paths: [][]const u8) void {
    std.mem.sortUnstable([]const u8, paths, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
}

fn lessPath(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less;
}

// Whether a record path is `/.git` or lies below it.
fn inGit(path: []const u8) bool {
    return std.mem.eql(u8, path, "/.git") or std.mem.startsWith(u8, path, "/.git/");
}

fn lessMove(_: void, a: Changes.Move, b: Changes.Move) bool {
    return std.mem.lessThan(u8, a.to, b.to);
}

// A record path is absolute and canonical and names no root.
fn validPath(path: []const u8) Error!void {
    if (path.len < 2 or path[0] != '/' or path[path.len - 1] == '/') return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    var part: ?[]const u8 = parts.first();
    while (part) |name| : (part = parts.next()) {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            return error.InvalidPath;
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
    }
}

fn validRecord(record: Changes) Error!void {
    for (record.deleted) |path| try validPath(path);
    for (record.directories) |path| try validPath(path);
    for (record.files) |file| try validPath(file.path);
    for (record.links) |link| {
        try validPath(link.path);
        if (link.target.len == 0) return error.InvalidPath;
    }
    for (record.modes) |entry| try validPath(entry.path);
    for (record.moved) |move| {
        try validPath(move.from);
        try validPath(move.to);
    }
}
