//! A read-only backend that serves one GitHub repository at a pinned commit. The first call
//! resolves `ref` to a commit with one request and loads every path and size with one
//! recursive Git Trees request, so later `list` and `stat` calls answer from memory. A tree
//! that GitHub truncates loads one directory at a time instead. A file's bytes load on its
//! first read from `raw.githubusercontent.com` at the pinned commit, and the backend keeps
//! them by blob SHA after it checks that SHA. The backend makes no request itself: a
//! `Fetcher` performs each GET, and a fetcher that waits on its host returns `Pending`, so the
//! volume call retries once the answer lands. A runtime mounts the backend read-only, so its
//! overlay keeps every edit.
const std = @import("std");
const volume = @import("files");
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
};

/// Glob steps one path may spend against one preload pattern.
const max_glob_steps: u32 = 1 << 14;

/// Blob bytes the backend keeps at most. Older blobs drop first, and a read loads them again.
pub const max_cache_bytes: u64 = 64 << 20;

// A blob's permission bits come from its Git mode: 0o755 for 100755, 0o644 otherwise.
const Entry = struct { path: []u8, kind: volume.Kind, size: u64, sha: [20]u8, mode: ?u32 = null };
const Blob = struct { sha: [20]u8, data: []u8 };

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

    /// Copies `options`. The backend borrows `fetcher` until `deinit`.
    pub fn init(gpa: Allocator, options: Options, fetcher: Fetcher) Allocator.Error!GitHub {
        assert(options.owner.len != 0);
        assert(options.repo.len != 0);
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
            },
            .fetcher = fetcher,
        };
    }

    pub fn deinit(self: *GitHub) void {
        for (self.entries.items) |entry| self.gpa.free(entry.path);
        self.entries.deinit(self.gpa);
        for (self.loaded.items) |dir| self.gpa.free(dir);
        self.loaded.deinit(self.gpa);
        for (self.blobs.items) |blob| self.gpa.free(blob.data);
        self.blobs.deinit(self.gpa);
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

    // Pins the commit, loads the file list and loads each file a preload glob matches. A
    // retry after `Pending` skips what already loaded.
    fn prepare(context: ?*anyopaque) Failure!void {
        const self = of(context);
        _ = try self.pin();
        try self.reach("");
        assert(self.commit != null);
        if (self.options.preload.len == 0) return;
        for (self.entries.items) |entry| {
            if (entry.kind != .file) continue;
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
        try self.reach(parentOf(name));
        const entry = self.find(name) orelse return error.NotFound;
        const size = if (entry.kind == .directory) 0 else entry.size;
        return .{ .kind = entry.kind, .size = size, .mode = entry.mode };
    }

    fn list(context: ?*anyopaque, path: []const u8, out: *volume.Entries) Failure!void {
        const self = of(context);
        const name = relative(path);
        if (name.len != 0) {
            try self.reach(parentOf(name));
            const entry = self.find(name) orelse return error.NotFound;
            if (entry.kind != .directory) return error.NotDirectory;
        }
        try self.reach(name);
        const first = self.lowerBound(name);
        for (self.entries.items[first..]) |entry| {
            const rest = childName(name, entry.path) orelse {
                if (std.mem.startsWith(u8, entry.path, name)) continue;
                break;
            };
            if (std.mem.findScalar(u8, rest, '/') != null) continue;
            try out.add(rest, entry.kind);
        }
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Failure!void {
        const self = of(context);
        const name = relative(path);
        if (name.len == 0) return error.IsDirectory;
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
        self.entries.ensureUnusedCapacity(self.gpa, tree.tree.len) catch return error.Storage;
        for (tree.tree) |item| {
            // A submodule has no bytes in this repository, so it stays out. A blob of mode
            // 120000 holds a symbolic link's target.
            const kind: volume.Kind = if (std.mem.eql(u8, item.type, "tree"))
                .directory
            else if (!std.mem.eql(u8, item.type, "blob"))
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
            self.entries.appendAssumeCapacity(.{ .path = owned, .kind = kind, .size = item.size, .sha = sha, .mode = mode });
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
        return if (std.mem.eql(u8, entry.path, name)) entry else null;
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
        if (!std.mem.eql(u8, &blobSha(data), &sha)) return error.Storage;
        const owned = body.toOwnedSlice() catch return error.Storage;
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

// Git names a blob by the SHA-1 of a `blob <size>` header, a zero byte and the bytes.
fn blobSha(data: []const u8) [20]u8 {
    var hash = std.crypto.hash.Sha1.init(.{});
    var header: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&header, "blob {d}\x00", .{data.len}) catch unreachable;
    hash.update(prefix);
    hash.update(data);
    var out: [20]u8 = undefined;
    hash.final(&out);
    return out;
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
