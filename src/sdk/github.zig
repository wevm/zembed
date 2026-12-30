//! A read-only backend that serves one GitHub repository at a pinned commit. The first call
//! resolves `ref` to a commit with one request and loads every path and size with one
//! recursive Git Trees request, so later `list` and `stat` calls answer from memory. A tree
//! that GitHub truncates loads one directory at a time instead. A file's bytes load on its
//! first read from `raw.githubusercontent.com` at the pinned commit, and the backend keeps
//! them by blob SHA after it checks that SHA. The backend makes no request itself: a
//! `Fetcher` performs each GET, and a fetcher that waits on its host returns `Pending`, so the
//! volume call retries once the answer lands. A runtime mounts the backend read-only, so its
//! overlay keeps every edit.
//!
//! With `history`, the mount also serves a shallow `.git` whose HEAD is the pinned commit. One
//! request lists up to 100 commits, and HEAD's trees and the index come from the file list. An
//! older commit, tree or blob loads by its name on its first read. `.git/shallow` names each
//! parent outside the list, where history ends.
const std = @import("std");
const volume = @import("files");
const git = @import("history.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Failure = volume.Failure;

/// Performs one HTTP GET for the backend.
pub const Fetcher = struct {
    context: ?*anyopaque = null,
    /// Requests `url` with `headers`, one `Name: value` line each, writes the body to `out`
    /// and returns the HTTP status. A fetcher that waits on its host fails with `Pending`.
    get: *const fn (?*anyopaque, []const u8, []const u8, *std.Io.Writer) Failure!u16,
    /// Called after every volume call, with whether it ended with `Pending`.
    attempt: ?*const fn (?*anyopaque, bool) void = null,
};

/// The repository and revision to serve.
pub const Options = struct {
    owner: []const u8,
    repo: []const u8,
    /// A branch, tag or commit. `HEAD` names the default branch.
    ref: []const u8 = "HEAD",
    /// A token for private repositories and the higher rate limit, sent as a bearer token.
    token: ?[]const u8 = null,
    /// Globs relative to the repository root whose files `prepare` loads, for synchronous
    /// readers. After a truncated tree, they match only the root's entries.
    preload: []const []const u8 = &.{},
    /// The newest commits that `.git` holds, at most `max_history`. Zero serves no `.git`. A
    /// tree that GitHub truncates has no index, so `prepare` then fails with `Storage`.
    history: u32 = 0,
};

/// The most commits `history` asks for, in requests of 100.
pub const max_history: u32 = 1000;

/// Glob steps one path may spend against one preload pattern.
const max_glob_steps: u32 = 1 << 14;

/// Blob bytes the backend keeps at most. Older blobs drop first, and a read loads them again.
pub const max_cache_bytes: u64 = 64 << 20;

// A blob's permission bits come from its Git mode: 0o755 for 100755, 0o644 otherwise. Only the
// index and the trees show a submodule, which has no bytes in this repository.
const Entry = struct {
    path: []u8,
    kind: volume.Kind,
    size: u64,
    sha: [20]u8,
    mode: ?u32 = null,
    submodule: bool = false,

    fn gitMode(self: Entry) u32 {
        if (self.submodule) return git.mode_submodule;
        return switch (self.kind) {
            .directory => git.mode_tree,
            .link => git.mode_link,
            .file => 0o100000 | self.mode.?,
        };
    }
};
const Blob = struct { sha: [20]u8, data: []u8 };
/// An object's kind, and its place in the file list when HEAD's tree holds it. The root has none.
const Known = struct { kind: git.Kind, entry: ?u32 = null };

pub const GitHub = struct {
    gpa: Allocator,
    options: Options,
    fetcher: Fetcher,
    commit: ?[40]u8 = null,
    /// Every loaded entry, sorted by path. Paths have no leading slash.
    entries: std.ArrayList(Entry) = .empty,
    /// Whether one recursive request loaded the whole tree, or GitHub cut it off.
    complete: bool = false,
    truncated: bool = false,
    /// The directories loaded one at a time after a truncated tree, sorted. "" is the root.
    loaded: std.ArrayList([]u8) = .empty,
    /// Blobs by SHA, oldest first, with their total size.
    blobs: std.ArrayList(Blob) = .empty,
    cached: u64 = 0,
    /// Each object `.git` can name so far. A tree's entries join once it loads.
    known: std.AutoHashMapUnmanaged([20]u8, Known) = .empty,
    /// The listed commits' bytes, which never drop, so a walk makes no request for them.
    commits: std.AutoArrayHashMapUnmanaged([20]u8, []const u8) = .empty,
    /// The parents of listed commits that the list leaves out.
    shallow: std.AutoArrayHashMapUnmanaged([20]u8, void) = .empty,
    root: [20]u8 = undefined,
    index: []const u8 = "",
    listed: bool = false,
    /// Owns the commits' bytes.
    arena: std.heap.ArenaAllocator,

    /// Copies `options`. The backend borrows `fetcher` until `deinit`.
    pub fn init(gpa: Allocator, options: Options, fetcher: Fetcher) Allocator.Error!GitHub {
        assert(options.owner.len != 0);
        assert(options.repo.len != 0);
        assert(options.history <= max_history);
        const owner = try gpa.dupe(u8, options.owner);
        errdefer gpa.free(owner);
        const repo = try gpa.dupe(u8, options.repo);
        errdefer gpa.free(repo);
        const ref = try gpa.dupe(u8, options.ref);
        errdefer gpa.free(ref);
        const token = if (options.token) |text| try gpa.dupe(u8, text) else null;
        errdefer if (token) |text| gpa.free(text);
        const preload = try gpa.alloc([]const u8, options.preload.len);
        var copied: usize = 0;
        errdefer {
            for (preload[0..copied]) |pattern| gpa.free(pattern);
            gpa.free(preload);
        }
        for (options.preload, preload) |pattern, *slot| {
            slot.* = try gpa.dupe(u8, std.mem.trimStart(u8, pattern, "/"));
            copied += 1;
        }
        assert(copied == preload.len);
        return .{
            .gpa = gpa,
            .options = .{
                .owner = owner,
                .repo = repo,
                .ref = ref,
                .token = token,
                .preload = preload,
                .history = options.history,
            },
            .fetcher = fetcher,
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *GitHub) void {
        for (self.entries.items) |entry| self.gpa.free(entry.path);
        self.entries.deinit(self.gpa);
        for (self.loaded.items) |dir| self.gpa.free(dir);
        self.loaded.deinit(self.gpa);
        for (self.blobs.items) |blob| self.gpa.free(blob.data);
        self.blobs.deinit(self.gpa);
        self.known.deinit(self.gpa);
        self.commits.deinit(self.gpa);
        self.shallow.deinit(self.gpa);
        self.gpa.free(self.index);
        self.arena.deinit();
        self.gpa.free(self.options.owner);
        self.gpa.free(self.options.repo);
        self.gpa.free(self.options.ref);
        if (self.options.token) |token| self.gpa.free(token);
        for (self.options.preload) |pattern| self.gpa.free(pattern);
        self.gpa.free(self.options.preload);
        self.* = undefined;
    }

    /// The read-only volume backend. It borrows `self`.
    pub fn backend(self: *GitHub) volume.Backend {
        return .{
            .context = self,
            .read = read,
            .list = list,
            .stat = stat,
            .version = version,
            .attempt = attempt,
            .prepare = prepare,
        };
    }

    // Pins the commit, loads the file list and the history, and loads each file a preload glob
    // matches. A retry after `Pending` skips what already loaded.
    fn prepare(context: ?*anyopaque) Failure!void {
        const self = of(context);
        _ = try self.pin();
        try self.reach("");
        assert(self.commit != null);
        if (self.options.history != 0) try self.loadHistory();
        if (self.options.preload.len == 0) return;
        for (self.entries.items) |entry| {
            if (entry.kind != .file or entry.submodule) continue;
            const wanted = for (self.options.preload) |pattern| {
                var fuel: u32 = max_glob_steps;
                if (volume.glob(pattern, entry.path, &fuel) catch return error.Storage) break true;
            } else false;
            if (wanted and self.cachedBlob(entry.sha) == null) {
                _ = try self.loadBlob(entry.path, entry.sha, entry.size);
            }
        }
    }

    fn of(context: ?*anyopaque) *GitHub {
        return @ptrCast(@alignCast(context.?));
    }

    fn attempt(context: ?*anyopaque, pending: bool) void {
        const self = of(context);
        if (self.fetcher.attempt) |hook| hook(self.fetcher.context, pending);
    }

    fn version(context: ?*anyopaque, out: *std.Io.Writer) Failure!void {
        const self = of(context);
        const commit = try self.pin();
        out.writeAll(&commit) catch return error.Storage;
    }

    fn stat(context: ?*anyopaque, path: []const u8) Failure!volume.Stat {
        const self = of(context);
        const name = relative(path);
        if (name.len == 0) return .{ .kind = .directory };
        if (self.gitPath(name)) |path_| return self.gitStat(path_);
        try self.reach(parentOf(name));
        const entry = self.find(name) orelse return error.NotFound;
        const size = if (entry.kind == .directory) 0 else entry.size;
        const blob = if (entry.kind == .directory) null else entry.sha;
        return .{ .kind = entry.kind, .size = size, .mode = entry.mode, .blob = blob };
    }

    fn list(context: ?*anyopaque, path: []const u8, out: *volume.Entries) Failure!void {
        const self = of(context);
        const name = relative(path);
        if (self.gitPath(name)) |inside| return self.gitList(inside, out);
        if (name.len != 0) {
            try self.reach(parentOf(name));
            const entry = self.find(name) orelse return error.NotFound;
            if (entry.kind != .directory) return error.NotDirectory;
        }
        try self.reach(name);
        if (name.len == 0 and self.options.history != 0) try out.add(".git", .directory);
        const first = self.lowerBound(name);
        for (self.entries.items[first..]) |entry| {
            const rest = childName(name, entry.path) orelse {
                if (std.mem.startsWith(u8, entry.path, name)) continue;
                break;
            };
            if (entry.submodule or std.mem.findScalar(u8, rest, '/') != null) continue;
            try out.add(rest, entry.kind);
        }
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Failure!void {
        const self = of(context);
        const name = relative(path);
        if (name.len == 0) return error.IsDirectory;
        if (self.gitPath(name)) |inside| return self.gitRead(inside, out);
        try self.reach(parentOf(name));
        const entry = self.find(name) orelse return error.NotFound;
        if (entry.kind == .directory) return error.IsDirectory;
        const sha = entry.sha;
        const size = entry.size;
        const data = self.cachedBlob(sha) orelse try self.loadBlob(name, sha, size);
        out.writeAll(data) catch return error.Storage;
    }

    // Resolves `ref` to a commit once. A 40-digit hex ref is already a commit.
    fn pin(self: *GitHub) Failure![40]u8 {
        if (self.commit) |commit| return commit;
        const ref = self.options.ref;
        if (ref.len == 40 and isHex(ref)) {
            self.commit = ref[0..40].*;
            return self.commit.?;
        }
        var url: Text(volume.max_path * 3 + 256) = .{};
        try url.print("https://api.github.com/repos/{s}/{s}/commits/", .{ self.options.owner, self.options.repo });
        try url.escaped(ref);
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try self.get(url.text(), "application/vnd.github.sha", &body.writer);
        const answer = std.mem.trim(u8, body.written(), " \r\n");
        if (answer.len != 40 or !isHex(answer)) return error.Storage;
        self.commit = answer[0..40].*;
        assert(self.commit != null);
        return self.commit.?;
    }

    // Loads every directory from the root down to `dir`, so its entries are known.
    fn reach(self: *GitHub, dir: []const u8) Failure!void {
        if (self.complete) return;
        if (!self.truncated) try self.loadRecursive();
        if (self.complete) return;
        assert(self.truncated);
        var end: usize = 0;
        // Each pass loads one more directory of the chain, at most one per path segment.
        while (true) {
            try self.loadDirectory(dir[0..end]);
            if (end == dir.len) break;
            const next = std.mem.findScalarPos(u8, dir, end + 1, '/') orelse dir.len;
            assert(next > end);
            end = next;
        }
    }

    fn loadRecursive(self: *GitHub) Failure!void {
        const commit = try self.pin();
        var url: Text(volume.max_path * 3 + 256) = .{};
        try url.print("https://api.github.com/repos/{s}/{s}/git/trees/{s}?recursive=1", .{
            self.options.owner, self.options.repo, &commit,
        });
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try self.get(url.text(), "application/vnd.github+json", &body.writer);
        self.truncated = try self.addTree("", body.written());
        self.complete = !self.truncated;
        if (self.truncated) self.dropEntries();
        assert(self.complete != self.truncated);
    }

    // Loads one directory's direct entries after a truncated tree.
    fn loadDirectory(self: *GitHub, dir: []const u8) Failure!void {
        if (self.isLoaded(dir)) return;
        const sha: [40]u8 = if (dir.len == 0) try self.pin() else sha: {
            const entry = self.find(dir) orelse return error.NotFound;
            if (entry.kind != .directory) return error.NotDirectory;
            break :sha std.fmt.bytesToHex(entry.sha, .lower);
        };
        var url: Text(volume.max_path * 3 + 256) = .{};
        try url.print("https://api.github.com/repos/{s}/{s}/git/trees/{s}", .{
            self.options.owner, self.options.repo, &sha,
        });
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try self.get(url.text(), "application/vnd.github+json", &body.writer);
        if (try self.addTree(dir, body.written())) return error.Storage;
        try self.markLoaded(dir);
        assert(self.isLoaded(dir));
    }

    const TreeJson = struct {
        truncated: bool = false,
        tree: []const struct {
            path: []const u8,
            mode: []const u8 = "",
            type: []const u8,
            sha: []const u8,
            size: u64 = 0,
        },
    };

    // Adds a tree response's entries below `dir`, then sorts. Returns whether it was cut off.
    fn addTree(self: *GitHub, dir: []const u8, json: []const u8) Failure!bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const tree = std.json.parseFromSliceLeaky(TreeJson, arena.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch return error.Storage;
        const kept = self.entries.items.len;
        // A refused reply leaves no entry behind, since a retry adds each of them again.
        errdefer while (self.entries.items.len > kept) self.gpa.free(self.entries.pop().?.path);
        self.entries.ensureUnusedCapacity(self.gpa, tree.tree.len) catch return error.Storage;
        for (tree.tree) |item| {
            // A blob of mode 120000 holds a symbolic link's target.
            const submodule = std.mem.eql(u8, item.type, "commit");
            const kind: volume.Kind = if (std.mem.eql(u8, item.type, "tree"))
                .directory
            else if (!submodule and !std.mem.eql(u8, item.type, "blob"))
                continue
            else if (std.mem.eql(u8, item.mode, "120000")) .link else .file;
            const mode: ?u32 = if (kind != .file)
                null
            else if (std.mem.eql(u8, item.mode, "100755")) 0o755 else 0o644;
            if (item.sha.len != 40 or !isHex(item.sha)) return error.Storage;
            if (item.path.len == 0 or item.path.len > volume.max_path) return error.Storage;
            var sha: [20]u8 = undefined;
            _ = std.fmt.hexToBytes(&sha, item.sha) catch return error.Storage;
            const path = if (dir.len == 0)
                self.gpa.dupe(u8, item.path)
            else
                std.mem.concat(self.gpa, u8, &.{ dir, "/", item.path });
            const owned = path catch return error.Storage;
            self.entries.appendAssumeCapacity(.{ .path = owned, .kind = kind, .size = item.size, .sha = sha, .mode = mode, .submodule = submodule });
        }
        std.mem.sortUnstable(Entry, self.entries.items, {}, before);
        return tree.truncated;
    }

    fn before(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn dropEntries(self: *GitHub) void {
        for (self.entries.items) |entry| self.gpa.free(entry.path);
        self.entries.clearRetainingCapacity();
        assert(self.entries.items.len == 0);
    }

    fn lowerBound(self: *GitHub, name: []const u8) usize {
        return std.sort.lowerBound(Entry, self.entries.items, name, order);
    }

    fn order(name: []const u8, entry: Entry) std.math.Order {
        return std.mem.order(u8, name, entry.path);
    }

    fn find(self: *GitHub, name: []const u8) ?*Entry {
        const at = self.lowerBound(name);
        if (at == self.entries.items.len) return null;
        const entry = &self.entries.items[at];
        return if (!entry.submodule and std.mem.eql(u8, entry.path, name)) entry else null;
    }

    fn isLoaded(self: *GitHub, dir: []const u8) bool {
        for (self.loaded.items) |known| if (std.mem.eql(u8, known, dir)) return true;
        return false;
    }

    fn markLoaded(self: *GitHub, dir: []const u8) Failure!void {
        self.loaded.ensureUnusedCapacity(self.gpa, 1) catch return error.Storage;
        const owned = self.gpa.dupe(u8, dir) catch return error.Storage;
        self.loaded.appendAssumeCapacity(owned);
    }

    fn cachedBlob(self: *GitHub, sha: [20]u8) ?[]const u8 {
        for (self.blobs.items) |blob| if (std.mem.eql(u8, &blob.sha, &sha)) return blob.data;
        return null;
    }

    // Loads a file from the pinned commit and keeps it once its blob SHA matches the tree's.
    fn loadBlob(self: *GitHub, name: []const u8, sha: [20]u8, size: u64) Failure![]const u8 {
        const commit = try self.pin();
        var url: Text(volume.max_path * 3 + 256) = .{};
        try url.print("https://raw.githubusercontent.com/{s}/{s}/{s}/", .{
            self.options.owner, self.options.repo, &commit,
        });
        try url.escaped(name);
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try self.get(url.text(), "*/*", &body.writer);
        const data = body.written();
        if (data.len != size) return error.Storage;
        if (!std.mem.eql(u8, &git.name(.blob, data), &sha)) return error.Storage;
        return self.keep(sha, body.toOwnedSlice() catch return error.Storage);
    }

    // Takes `owned` into the cache.
    fn keep(self: *GitHub, sha: [20]u8, owned: []u8) Failure![]const u8 {
        errdefer self.gpa.free(owned);
        self.blobs.ensureUnusedCapacity(self.gpa, 1) catch return error.Storage;
        // Older blobs drop first, so the kept bytes stay within the bound.
        while (self.blobs.items.len != 0 and self.cached + owned.len > max_cache_bytes) {
            const old = self.blobs.orderedRemove(0);
            self.cached -= old.data.len;
            self.gpa.free(old.data);
        }
        self.blobs.appendAssumeCapacity(.{ .sha = sha, .data = owned });
        self.cached += owned.len;
        return owned;
    }

    // The path below `.git/`, empty for `.git` itself, or null for any other path.
    fn gitPath(self: *const GitHub, name: []const u8) ?[]const u8 {
        if (self.options.history == 0 or !std.mem.startsWith(u8, name, ".git")) return null;
        if (name.len == 4) return "";
        return if (name[4] == '/') name[5..] else null;
    }

    const files = [_][]const u8{ "HEAD", "config", "index", "shallow" };
    const directories = [_][]const u8{ "objects", "refs", "refs/heads", "refs/tags" };

    fn gitStat(self: *GitHub, name: []const u8) Failure!volume.Stat {
        try self.loadHistory();
        if (name.len == 0 or oneOf(&directories, name)) return .{ .kind = .directory };
        if (fanOf(name)) |byte| {
            var names = self.known.keyIterator();
            while (names.next()) |sha| if (sha[0] == byte) return .{ .kind = .directory };
            return error.NotFound;
        }
        // An object's size stays zero, since only a request tells it.
        if (objectOf(name)) |sha| {
            return if (self.known.contains(sha)) .{ .kind = .file } else error.NotFound;
        }
        if (!oneOf(&files, name)) return error.NotFound;
        var counted: std.Io.Writer.Discarding = .init(&.{});
        try self.gitRead(name, &counted.writer);
        return .{ .kind = .file, .size = counted.fullCount() };
    }

    fn gitList(self: *GitHub, name: []const u8, out: *volume.Entries) Failure!void {
        try self.loadHistory();
        if (fanOf(name)) |byte| {
            var names = self.known.keyIterator();
            while (names.next()) |sha| {
                if (sha[0] == byte) try out.add(std.fmt.bytesToHex(sha.*, .lower)[2..], .file);
            }
            return;
        }
        if (std.mem.eql(u8, name, "objects")) {
            var fans: std.StaticBitSet(256) = .empty;
            var names = self.known.keyIterator();
            while (names.next()) |sha| fans.set(sha[0]);
            var each = fans.iterator(.{});
            while (each.next()) |byte| {
                const text = std.fmt.bytesToHex([1]u8{@intCast(byte)}, .lower);
                try out.add(&text, .directory);
            }
            return;
        }
        if (name.len != 0 and !oneOf(&directories, name)) {
            return if (oneOf(&files, name) or objectOf(name) != null) error.NotDirectory else error.NotFound;
        }
        for (directories) |path| if (childName(name, path)) |rest| {
            if (std.mem.findScalar(u8, rest, '/') == null) try out.add(rest, .directory);
        };
        if (name.len == 0) for (files) |file| try out.add(file, .file);
    }

    fn gitRead(self: *GitHub, name: []const u8, out: *std.Io.Writer) Failure!void {
        try self.loadHistory();
        if (objectOf(name)) |sha| {
            const kind, const data = try self.object(sha);
            return git.writeLoose(out, kind, data) catch error.Storage;
        }
        if (name.len == 0 or oneOf(&directories, name) or fanOf(name) != null) return error.IsDirectory;
        if (std.mem.eql(u8, name, "HEAD")) {
            out.print("{s}\n", .{&self.commit.?}) catch return error.Storage;
        } else if (std.mem.eql(u8, name, "config")) {
            out.print("[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ++
                "[remote \"origin\"]\n\turl = https://github.com/{s}/{s}\n" ++
                "\tfetch = +refs/heads/*:refs/remotes/origin/*\n", .{ self.options.owner, self.options.repo }) catch
                return error.Storage;
        } else if (std.mem.eql(u8, name, "index")) {
            out.writeAll(self.index) catch return error.Storage;
        } else if (std.mem.eql(u8, name, "shallow")) {
            for (self.shallow.keys()) |sha| {
                out.print("{s}\n", .{&std.fmt.bytesToHex(sha, .lower)}) catch return error.Storage;
            }
        } else return error.NotFound;
    }

    const ListedJson = struct { sha: []const u8, commit: git.CommitJson, parents: []const git.ParentJson };

    // Lists the commits, then names every object of HEAD's tree. A retry after `Pending`
    // starts at the first page not yet read.
    fn loadHistory(self: *GitHub) Failure!void {
        if (self.listed) return;
        assert(self.options.history != 0);
        const commit = try self.pin();
        try self.reach("");
        if (self.truncated) return error.Storage;
        const size = @min(self.options.history, 100);
        // Each pass reads one full page or ends the loop.
        while (self.commits.count() < self.options.history) {
            assert(self.commits.count() % size == 0);
            var url: Text(1024) = .{};
            try url.print("https://api.github.com/repos/{s}/{s}/commits?sha={s}&per_page={d}&page={d}", .{
                self.options.owner, self.options.repo, &commit, size, self.commits.count() / size + 1,
            });
            if (try self.loadPage(url.text(), size) < size) break;
        }
        const head = git.parseOid(&commit).?;
        const text = self.commits.get(head) orelse return error.Storage;
        // Each commit's first line names its tree, and `commitOf` checked the digits.
        self.root = git.parseOid(text[5..45]).?;
        self.nameObjects() catch return error.Storage;
        self.listed = true;
    }

    // Reads one page of at most `size` commits whole or not at all, and returns the commits it
    // held. A longer page would shift every later one, so it is no reply to the request.
    fn loadPage(self: *GitHub, url: []const u8, size: u32) Failure!u32 {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try self.get(url, "application/vnd.github+json", &body.writer);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const page = try listOf(scratch.allocator(), body.written());
        if (page.len > size) return error.Storage;
        const before_page = self.commits.count();
        errdefer self.commits.shrinkRetainingCapacity(before_page);
        for (page) |item| {
            if (self.commits.count() == self.options.history) break;
            const sha = git.parseOid(item.sha) orelse return error.Storage;
            const text = try commitOf(scratch.allocator(), sha, item.commit, item.parents);
            const owned = self.arena.allocator().dupe(u8, text) catch return error.Storage;
            const slot = self.commits.getOrPut(self.gpa, sha) catch return error.Storage;
            if (slot.found_existing) return error.Storage;
            slot.value_ptr.* = owned;
        }
        return @intCast(self.commits.count() - before_page);
    }

    fn commitOf(
        arena: Allocator,
        sha: [20]u8,
        json: git.CommitJson,
        parents: []const git.ParentJson,
    ) Failure![]const u8 {
        if (git.parseOid(json.tree.sha) == null) return error.Storage;
        for (parents) |parent| if (git.parseOid(parent.sha) == null) return error.Storage;
        const text = (git.commitText(arena, sha, json, parents) catch return error.Storage) orelse
            return error.Storage;
        // A signed payload is GitHub's text, so its lines have had no check.
        return if (git.namesObjects(text)) text else error.Storage;
    }

    fn nameObjects(self: *GitHub) Allocator.Error!void {
        assert(self.complete);
        const gpa = self.gpa;
        var count: u32 = 0;
        try self.known.put(gpa, self.root, .{ .kind = .tree });
        for (self.entries.items, 0..) |entry, i| {
            if (entry.kind != .directory) count += 1;
            if (entry.submodule) continue;
            const kind: git.Kind = if (entry.kind == .directory) .tree else .blob;
            try self.known.put(gpa, entry.sha, .{ .kind = kind, .entry = @intCast(i) });
        }
        var each = self.commits.iterator();
        while (each.next()) |item| {
            try self.known.put(gpa, item.key_ptr.*, .{ .kind = .commit });
            try self.learnCommit(item.value_ptr.*);
            var lines = std.mem.splitScalar(u8, item.value_ptr.*[46..], '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "parent ")) break;
                const parent = git.parseOid(line[7..]).?;
                if (self.commits.contains(parent)) continue;
                try self.shallow.put(gpa, parent, {});
                try self.known.put(gpa, parent, .{ .kind = .commit });
            }
        }
        var index: git.Index = try .start(gpa, count);
        errdefer index.out.deinit(gpa);
        for (self.entries.items) |entry| if (entry.kind != .directory) try index.add(gpa, .{
            .path = entry.path,
            .mode = entry.gitMode(),
            .size = std.math.lossyCast(u32, entry.size),
            .oid = entry.sha,
        });
        self.index = try index.finish(gpa);
    }

    fn learn(self: *GitHub, sha: [20]u8, kind: git.Kind) Allocator.Error!void {
        const slot = try self.known.getOrPut(self.gpa, sha);
        if (!slot.found_existing) slot.value_ptr.* = .{ .kind = kind };
    }

    fn learnCommit(self: *GitHub, text: []const u8) Allocator.Error!void {
        try self.learn(git.parseOid(text[5..45]).?, .tree);
    }

    // An object's bytes, which last until the next object loads. A restored overlay can name an
    // older tree or blob that this backend has not reached yet, so an unknown name asks for each.
    // It asks for no commit, since a walk from one outside the list would never end.
    fn object(self: *GitHub, sha: [20]u8) Failure!struct { git.Kind, []const u8 } {
        assert(self.listed);
        if (self.known.get(sha)) |known| return .{ known.kind, try self.bytesOf(sha, known) };
        for ([_]git.Kind{ .tree, .blob }) |kind| {
            const data = self.bytesOf(sha, .{ .kind = kind }) catch |failure| switch (failure) {
                error.NotFound => continue,
                else => return failure,
            };
            self.learn(sha, kind) catch return error.Storage;
            return .{ kind, data };
        }
        return error.NotFound;
    }

    fn bytesOf(self: *GitHub, sha: [20]u8, known: Known) Failure![]const u8 {
        if (self.commits.get(sha)) |text| return text;
        if (self.cachedBlob(sha)) |data| return data;
        if (known.entry) |at| {
            const entry = self.entries.items[at];
            if (known.kind == .blob) return self.loadBlob(entry.path, sha, entry.size);
        }
        // HEAD's trees rebuild from the file list. A mode that Git no longer writes changes the
        // name, and the tree then loads as GitHub holds it.
        if (known.entry != null or std.mem.eql(u8, &sha, &self.root)) {
            const dir = if (known.entry) |at| self.entries.items[at].path else "";
            const text = self.listedTree(dir) catch return error.Storage;
            if (std.mem.eql(u8, &git.name(.tree, text), &sha)) return self.keep(sha, text);
            self.gpa.free(text);
        }
        return self.loadObject(sha, known.kind);
    }

    fn listedTree(self: *GitHub, dir: []const u8) Allocator.Error![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var children: std.ArrayList(git.Entry) = .empty;
        const first = if (dir.len == 0) 0 else self.lowerBound(try arena.print("{s}/", .{dir}));
        for (self.entries.items[first..]) |entry| {
            const rest = childName(dir, entry.path) orelse break;
            if (std.mem.findScalar(u8, rest, '/') != null) continue;
            try children.append(arena, .{ .mode = entry.gitMode(), .name = rest, .oid = entry.sha });
        }
        return self.gpa.dupe(u8, try git.treeText(arena, children.items));
    }

    // Loads an object by its name from the Git database API.
    fn loadObject(self: *GitHub, sha: [20]u8, kind: git.Kind) Failure![]const u8 {
        var url: Text(1024) = .{};
        const place = switch (kind) {
            .blob => "git/blobs/",
            .tree => "git/trees/",
            .commit => "commits?per_page=1&sha=",
        };
        try url.print("https://api.github.com/repos/{s}/{s}/{s}{s}", .{
            self.options.owner, self.options.repo, place, &std.fmt.bytesToHex(sha, .lower),
        });
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        const accept = if (kind == .blob) "application/vnd.github.raw+json" else "application/vnd.github+json";
        try self.get(url.text(), accept, &body.writer);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const data = switch (kind) {
            .blob => body.written(),
            .tree => try treeOf(scratch.allocator(), body.written()),
            .commit => try boundaryOf(scratch.allocator(), sha, body.written()),
        };
        // GitHub answers a commit's name with its tree, so another object's bytes read as a miss.
        if (kind != .commit and !std.mem.eql(u8, &git.name(kind, data), &sha)) return error.NotFound;
        if (kind == .commit) self.learnCommit(data) catch return error.Storage;
        if (kind == .tree) {
            var each: git.Tree = .{ .rest = data };
            while (each.next()) |entry| if (entry.mode != git.mode_submodule) {
                self.learn(entry.oid, if (entry.mode == git.mode_tree) .tree else .blob) catch return error.Storage;
            };
        }
        return self.keep(sha, self.gpa.dupe(u8, data) catch return error.Storage);
    }

    fn treeOf(arena: Allocator, json: []const u8) Failure![]const u8 {
        const tree = std.json.parseFromSliceLeaky(TreeJson, arena, json, .{
            .ignore_unknown_fields = true,
        }) catch return error.Storage;
        const entries = arena.alloc(git.Entry, tree.tree.len) catch return error.Storage;
        for (tree.tree, entries) |item, *entry| entry.* = .{
            .mode = std.fmt.parseInt(u32, item.mode, 8) catch return error.Storage,
            .name = item.path,
            .oid = git.parseOid(item.sha) orelse return error.Storage,
        };
        return git.treeText(arena, entries) catch error.Storage;
    }

    // A commit past the list's end, as a list of one.
    fn boundaryOf(arena: Allocator, sha: [20]u8, json: []const u8) Failure![]const u8 {
        const page = try listOf(arena, json);
        if (page.len != 1) return error.Storage;
        return commitOf(arena, sha, page[0].commit, page[0].parents);
    }

    fn listOf(arena: Allocator, json: []const u8) Failure![]const ListedJson {
        return std.json.parseFromSliceLeaky([]const ListedJson, arena, json, .{
            .ignore_unknown_fields = true,
        }) catch error.Storage;
    }

    // Sends one GET and maps its status: 404 and 422 read as a missing path, 401 and 403 as a
    // refusal, and any other status other than 200 as a storage failure.
    fn get(self: *GitHub, url: []const u8, accept: []const u8, out: *std.Io.Writer) Failure!void {
        var headers: Text(1024) = .{};
        try headers.print("Accept: {s}\nUser-Agent: zembed\nX-GitHub-Api-Version: 2022-11-28\n", .{accept});
        if (self.options.token) |token| try headers.print("Authorization: Bearer {s}\n", .{token});
        const status = try self.fetcher.get(self.fetcher.context, url, headers.text(), out);
        return switch (status) {
            200 => {},
            404, 422 => error.NotFound,
            401, 403 => error.Denied,
            else => error.Storage,
        };
    }
};

// A URL or header block of at most `size` bytes. A URL holds a path of at most
// `volume.max_path` bytes, each percent-encoded to three, after a prefix.
fn Text(comptime size: u32) type {
    return struct {
        buffer: [size]u8 = undefined,
        len: u32 = 0,

        const Self = @This();

        fn print(self: *Self, comptime format: []const u8, args: anytype) Failure!void {
            const written = std.fmt.bufPrint(self.buffer[self.len..], format, args) catch return error.Storage;
            self.len += @intCast(written.len);
            assert(self.len <= size);
        }

        // Appends `text` with every byte outside the unreserved set and `/` percent-encoded.
        fn escaped(self: *Self, raw: []const u8) Failure!void {
            for (raw) |byte| {
                const plain = std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~/", byte) != null;
                if (plain) try self.print("{c}", .{byte}) else try self.print("%{X:0>2}", .{byte});
            }
        }

        fn text(self: *const Self) []const u8 {
            return self.buffer[0..self.len];
        }
    };
}

fn oneOf(names: []const []const u8, name: []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

// The first byte of the objects in `objects/xx`.
fn fanOf(name: []const u8) ?u8 {
    if (name.len != 10 or !std.mem.startsWith(u8, name, "objects/")) return null;
    var byte: [1]u8 = undefined;
    _ = std.fmt.hexToBytes(&byte, name[8..]) catch return null;
    return byte[0];
}

// The object that `objects/xx/yy` holds.
fn objectOf(name: []const u8) ?[20]u8 {
    if (name.len != 49 or !std.mem.startsWith(u8, name, "objects/") or name[10] != '/') return null;
    var text: [40]u8 = undefined;
    text[0..2].* = name[8..10].*;
    text[2..].* = name[11..49].*;
    return git.parseOid(&text);
}

fn isHex(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn relative(path: []const u8) []const u8 {
    assert(path.len != 0);
    assert(path[0] == '/');
    return path[1..];
}

fn parentOf(name: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, name, '/') orelse return "";
    return name[0..slash];
}

// The part of `path` after `dir/`, or the whole path below the root.
fn childName(dir: []const u8, path: []const u8) ?[]const u8 {
    if (dir.len == 0) return path;
    if (path.len <= dir.len + 1) return null;
    if (!std.mem.startsWith(u8, path, dir) or path[dir.len] != '/') return null;
    return path[dir.len + 1 ..];
}
