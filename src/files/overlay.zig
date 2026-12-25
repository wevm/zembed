//! Copy-on-write over a read-only backend. The backend serves `read`, `list` and `stat`, and
//! a private volume keeps every edit: written files, made directories and symbolic links under
//! `/work/f`, a whiteout file under `/work/w` for each removed path the backend still holds,
//! and a redirect under `/work/r` for each directory a rename moved. A whiteout hides the path
//! and everything below it, so a directory made again lists only its own entries. A directory
//! made where the backend held nothing is opaque too, so no lookup at or below it reaches the
//! backend, as a pure upper directory in Linux overlayfs (M9 of `specs/core/008-mounts`). A redirect
//! shows the backend's directory at another path without reading its files, as Linux overlayfs
//! does with `redirect_dir`. Below a redirect, only whiteouts below its path hide entries.
//! Private entries keep real modes and times. A copy-up starts from the backend's mode and
//! modification time, as overlayfs without `metacopy` does. The overlay answers the backend
//! calls, so a volume mounts it like any other backend. Each call asks the backend before it
//! changes the private volume, except for idempotent directory copy-ups, so a call that fails
//! with `Pending` repeats whole to the same result.
const std = @import("std");
const volume = @import("volume.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Backend = volume.Backend;
const Failure = volume.Failure;
const Entries = volume.Entries;
const Stat = volume.Stat;
const Digest = [32]u8;
const directory = std.math.maxInt(u32);
const files_root = "/work/f";
const whiteout_root = "/work/w";
// Each redirect file sits at the SHA-256 of its path, so nested redirects never collide, and
// holds the path, a zero byte and the backend's path.
const redirect_root = "/work/r";
const default_file = 0o644;
const default_directory = 0o755;
// The owner of an opaque private directory. The backend has no owners, so private entries
// keep owner 0 and this one carries the mark through renames, snapshots and restores.
const opaque_owner = 1;
/// The record a store's owner writes with each staged apply, as `replace` describes.
pub const applied_path = "/work/a";
const Path = [volume.max_path + 8]u8;

fn below(base: Bytes, path: Bytes) bool {
    return path.len > base.len and path[base.len] == '/' and std.mem.startsWith(u8, path, base);
}

fn lessBytes(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

/// One mount's edits over its backend. The owner keeps it at a fixed address.
pub const Overlay = struct {
    lower: Backend,
    upper: volume.Volume,
    /// Publishes each edit of the private volume, as a store's owner does. Null keeps edits
    /// in memory only.
    commit: ?Commit = null,
    /// The runtime clock the mounting volume sent last, which stamps private edits.
    now: i64 = 0,
    /// Paths for the calls that run on every lookup. A stack buffer of that size costs a
    /// 4 KiB fill per call in ReleaseSafe. Each function owns its buffers, and none of them
    /// reaches itself again while it holds one.
    scratch: Scratch = undefined,

    const Scratch = struct {
        kind: Path,
        stat: Path,
        hidden: Path,
        sealed: Path,
        lower: Path,
        read: [2]Path,
        list: [4]Path,
    };

    pub const Commit = struct {
        context: *anyopaque,
        apply: *const fn (*anyopaque, *volume.Volume, volume.Request) Error!volume.Reply,
        /// Publishes a whole staged volume in one commit. Null refuses a staged apply. The
        /// digest names the apply, as `fingerprint` computes it. The owner may write a record
        /// of it at `applied_path` as the staged volume's last edit, which `landed` reads.
        replace: ?*const fn (*anyopaque, *volume.Volume, *const Digest) Error!void = null,

        pub const Error = volume.storage.Error;
    };

    /// Takes a backend whose `read`, `list` and `stat` answer, and ignores its change calls.
    pub fn init(gpa: Allocator, lower: Backend) volume.Error!Overlay {
        var upper: volume.Volume = .init(gpa);
        errdefer upper.deinit();
        for ([_]Bytes{ files_root, whiteout_root }) |path|
            _ = try upper.apply(.{}, .{ .op = .mkdir, .path = path });
        assert(upper.names.count() == 2);
        return .{ .lower = lower, .upper = upper };
    }

    pub fn deinit(self: *Overlay) void {
        self.upper.deinit();
        self.* = undefined;
    }

    /// The backend a volume mounts. It borrows the overlay.
    pub fn backend(self: *Overlay) Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
            .symlink = symlink,
            .chmod = chmod,
            .utimes = utimes,
            .clock = clock,
            .attempt = attempt,
        };
    }

    fn attempt(context: ?*anyopaque, pending: bool) void {
        const lower = of(context).lower;
        if (lower.attempt) |hook| hook(lower.context, pending);
    }

    fn clock(context: ?*anyopaque, now: i64) void {
        of(context).now = now;
    }

    /// One mount's edits. Paths are absolute below the mount, and each list is sorted. Apply
    /// them in this order: the deletions outside every move's `to`, then the moves, then the
    /// other deletions, then directories, modes, files and links.
    pub const Changes = struct {
        /// Each file the overlay wrote, with its bytes and permission bits.
        files: []const Changes.File = &.{},
        /// Each directory the overlay made that the backend lacks.
        directories: []const Bytes = &.{},
        /// Each path the overlay removed from the backend's view, with everything below it.
        deleted: []const Bytes = &.{},
        /// Each symbolic link the overlay made, with its target.
        links: []const Link = &.{},
        /// Each directory whose permission bits differ from the backend's, or from 0o755 for a
        /// directory the overlay made.
        modes: []const Mode = &.{},
        /// Each directory a rename moved: the overlay shows the backend's `from` at `to`.
        moved: []const Move = &.{},
        /// The revision the backend serves when the edits were read, or null.
        version: ?Bytes = null,

        pub const File = struct { path: Bytes, data: Bytes, mode: u32 = default_file };
        pub const Link = struct { path: Bytes, target: Bytes };
        pub const Mode = struct { path: Bytes, mode: u32 };
        pub const Move = struct { from: Bytes, to: Bytes };
    };

    /// The edits so far. The arena owns the result. A whiteout under a directory the volume
    /// made again lists the directory in `deleted` and `directories`, so applying deletions
    /// first, then directories, then files, rebuilds the same view.
    pub fn changes(self: *Overlay, arena: Allocator) (Failure || Allocator.Error)!Changes {
        var files: std.ArrayList(Changes.File) = .empty;
        var dirs: std.ArrayList(Bytes) = .empty;
        var deleted: std.ArrayList(Bytes) = .empty;
        var links: std.ArrayList(Changes.Link) = .empty;
        var modes: std.ArrayList(Changes.Mode) = .empty;
        var moved: std.ArrayList(Changes.Move) = .empty;
        var keys: std.ArrayList(Bytes) = .empty;
        var it = self.upper.names.iterator();
        while (it.next()) |entry| try keys.append(arena, entry.key_ptr.*);
        for (keys.items) |key| {
            const slot = self.upper.names.get(key).?;
            const dir = slot == directory;
            if (below(whiteout_root, key)) {
                if (self.markAt(key) == .whiteout)
                    try deleted.append(arena, try arena.dupe(u8, key[whiteout_root.len..]));
                continue;
            }
            if (below(redirect_root, key)) {
                if (dir) continue;
                const pair = try self.redirectPair(arena, key);
                try moved.append(arena, .{ .from = pair.lower, .to = pair.view });
                continue;
            }
            if (!below(files_root, key)) continue;
            const path = try arena.dupe(u8, key[files_root.len..]);
            const own = try self.apply(.{ .op = .lstat, .path = key });
            const perm = own.meta.mode & 0o7777;
            if (dir) {
                const st = try self.lowerStat(path);
                const made = st == null or st.?.kind != .directory;
                if (made) try dirs.append(arena, path);
                const base: u32 = if (made) default_directory else st.?.mode orelse default_directory;
                if (perm != base) try modes.append(arena, .{ .path = path, .mode = perm });
                continue;
            }
            const end = std.math.maxInt(u32);
            if (own.meta.isLink()) {
                const reply = try self.apply(.{ .op = .readlink, .path = key, .end = end });
                try links.append(arena, .{ .path = path, .target = try arena.dupe(u8, reply.data) });
                continue;
            }
            const reply = try self.apply(.{ .op = .read, .path = key, .end = end });
            const data = try arena.dupe(u8, reply.data);
            try files.append(arena, .{ .path = path, .data = data, .mode = perm });
        }
        std.sort.heap(Changes.File, files.items, {}, lessFile);
        std.sort.heap(Bytes, dirs.items, {}, lessBytes);
        std.sort.heap(Bytes, deleted.items, {}, lessBytes);
        std.sort.heap(Changes.Link, links.items, {}, lessLink);
        std.sort.heap(Changes.Mode, modes.items, {}, lessMode);
        std.sort.heap(Changes.Move, moved.items, {}, lessMove);
        return .{
            .files = files.items,
            .directories = dirs.items,
            .deleted = deleted.items,
            .links = links.items,
            .modes = modes.items,
            .moved = moved.items,
            .version = try self.lowerVersion(arena),
        };
    }

    /// Check the two private roots before installing a checkpoint's edits.
    pub fn validUpper(upper: *const volume.Volume) bool {
        return upper.dirs.contains(files_root) and upper.dirs.contains(whiteout_root);
    }

    /// The backend's revision, owned by `arena`. A backend that names none returns null.
    pub fn lowerVersion(self: *Overlay, arena: Allocator) (Failure || Allocator.Error)!?Bytes {
        const version = self.lower.version orelse return null;
        var out: std.Io.Writer.Allocating = .init(arena);
        version(self.lower.context, &out.writer) catch |err| switch (err) {
            error.NotFound => return null,
            else => |e| return e,
        };
        return out.written();
    }

    /// Edits the view as `changes` describes, in the order `Changes` names. The backend never
    /// changes. A path that is not absolute and canonical, or names the root, fails with
    /// `InvalidPath` before any edit.
    pub fn applyChanges(self: *Overlay, changes_: Changes) (Failure || error{InvalidPath})!void {
        try validRecord(changes_);
        for ([_]bool{ false, true }) |inside| {
            if (inside) for (changes_.moved) |m| try self.move(m.to, m.from);
            for (changes_.deleted) |path| {
                if (movedUnder(changes_.moved, path) != inside) continue;
                const shown = try self.lowerStat(path) != null;
                var buf: Path = undefined;
                const own = try under(&buf, files_root, path);
                _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
                if (shown) try self.whiteout(path);
            }
        }
        for (changes_.directories) |path| try self.makeDirectory(path, true);
        for (changes_.modes) |entry| {
            if (try self.upperKind(entry.path) == null) try self.makeDirectory(entry.path, true);
            try self.setMode(entry.path, entry.mode);
        }
        for (changes_.files) |file| {
            try write(self, file.path, file.data);
            try self.setMode(file.path, file.mode);
        }
        for (changes_.links) |link| try self.makeLink(link.path, link.target);
    }

    // Whether a move's target holds `path` below it.
    fn movedUnder(moved: []const Changes.Move, path: Bytes) bool {
        for (moved) |m| if (below(m.to, path)) return true;
        return false;
    }

    fn validRecord(record: Changes) error{InvalidPath}!void {
        for (record.deleted) |path| try valid(path);
        for (record.directories) |path| try valid(path);
        for (record.files) |file| try valid(file.path);
        for (record.links) |link| try valid(link.path);
        for (record.modes) |entry| try valid(entry.path);
        for (record.moved) |m| {
            try valid(m.from);
            try valid(m.to);
        }
        for (record.links) |link| {
            if (link.target.len == 0 or link.target.len > volume.max_path) return error.InvalidPath;
        }
    }

    /// What a record shows at one path. `lower` shows the backend's entry, if any, and `moved`
    /// the backend's directory at `data`. An opaque entry was made again under a deletion of
    /// the path or a directory above it, so it hides whatever the backend holds below it.
    const State = struct {
        kind: enum { lower, gone, directory, file, link, moved },
        is_opaque: bool = false,
        /// A file's bytes, a link's target or a move's source.
        data: Bytes = "",
        /// A file's permission bits, or a directory's when they changed.
        mode: ?u32 = null,

        fn eql(a: State, b: State) bool {
            if (a.kind != b.kind or a.is_opaque != b.is_opaque) return false;
            if (a.mode != b.mode) return false;
            return std.mem.eql(u8, a.data, b.data);
        }

        // Whether applying the state starts by removing the path and hiding the backend's.
        fn hides(state: State) bool {
            return state.kind == .gone or state.is_opaque;
        }
    };

    /// The paths a Hand changed against its base, or the paths where the Hand and this
    /// overlay both changed the base differently. The arena owns both lists, sorted.
    pub const Merge = struct {
        changed: []const Bytes = &.{},
        conflicts: []const Bytes = &.{},
        /// Set when the backend's revision differs from the Hand's or the base's.
        version: ?Bytes = null,
        moved: bool = false,
    };

    // A record with sorted lists, so each lookup is a binary search.
    const Sorted = struct {
        files: []Changes.File,
        directories: []Bytes,
        deleted: []Bytes,
        links: []Changes.Link,
        modes: []Changes.Mode,
        moved: []Changes.Move,

        fn of(arena: Allocator, c: Changes) Allocator.Error!Sorted {
            const sorted: Sorted = .{
                .files = try arena.dupe(Changes.File, c.files),
                .directories = try arena.dupe(Bytes, c.directories),
                .deleted = try arena.dupe(Bytes, c.deleted),
                .links = try arena.dupe(Changes.Link, c.links),
                .modes = try arena.dupe(Changes.Mode, c.modes),
                .moved = try arena.dupe(Changes.Move, c.moved),
            };
            std.sort.heap(Changes.File, sorted.files, {}, lessFile);
            std.sort.heap(Bytes, sorted.directories, {}, lessBytes);
            std.sort.heap(Bytes, sorted.deleted, {}, lessBytes);
            std.sort.heap(Changes.Link, sorted.links, {}, lessLink);
            std.sort.heap(Changes.Mode, sorted.modes, {}, lessMode);
            std.sort.heap(Changes.Move, sorted.moved, {}, lessMove);
            return sorted;
        }

        fn has(names: []const Bytes, path: Bytes) bool {
            return std.sort.binarySearch(Bytes, names, path, orderBytes) != null;
        }

        fn find(comptime T: type, comptime field: []const u8, items: []const T, path: Bytes) ?T {
            const Key = struct {
                fn order(key: Bytes, item: T) std.math.Order {
                    return std.mem.order(u8, key, @field(item, field));
                }
            };
            const i = std.sort.binarySearch(T, items, path, Key.order) orelse return null;
            return items[i];
        }

        // A file, link or directory the record names wins over a deletion above it, since a
        // record lists deletions first and then the entries made again. Under a deletion it
        // is opaque, so the backend's entries below it stay hidden.
        fn state(self: Sorted, path: Bytes) State {
            if (find(Changes.Move, "to", self.moved, path)) |m|
                return .{ .kind = .moved, .data = m.from };
            const covered = self.covers(path);
            if (find(Changes.File, "path", self.files, path)) |file|
                return .{ .kind = .file, .is_opaque = covered, .data = file.data, .mode = file.mode };
            if (find(Changes.Link, "path", self.links, path)) |link|
                return .{ .kind = .link, .is_opaque = covered, .data = link.target };
            const mode: ?u32 = if (find(Changes.Mode, "path", self.modes, path)) |m| m.mode else null;
            if (has(self.directories, path))
                return .{ .kind = .directory, .is_opaque = covered, .mode = mode };
            if (covered) return .{ .kind = .gone };
            return .{ .kind = .lower, .mode = mode };
        }

        // Whether the record deletes `path` or a directory above it, below any move's target.
        fn covers(self: Sorted, path: Bytes) bool {
            assert(path.len > 1);
            assert(path[0] == '/');
            var end = path.len;
            while (end > 0) {
                if (has(self.deleted, path[0..end])) return true;
                end = std.mem.findScalarLast(u8, path[0..end], '/').?;
                if (end > 0 and find(Changes.Move, "to", self.moved, path[0..end]) != null)
                    return false;
            }
            return false;
        }

        fn collect(self: Sorted, arena: Allocator, out: *std.ArrayList(Bytes)) Allocator.Error!void {
            for (self.files) |file| try out.append(arena, file.path);
            try out.appendSlice(arena, self.directories);
            try out.appendSlice(arena, self.deleted);
            for (self.links) |link| try out.append(arena, link.path);
            for (self.modes) |entry| try out.append(arena, entry.path);
            for (self.moved) |m| try out.append(arena, m.to);
        }
    };

    fn lessFile(_: void, a: Changes.File, b: Changes.File) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn lessLink(_: void, a: Changes.Link, b: Changes.Link) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn lessMode(_: void, a: Changes.Mode, b: Changes.Mode) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn lessMove(_: void, a: Changes.Move, b: Changes.Move) bool {
        return std.mem.lessThan(u8, a.to, b.to);
    }

    fn orderBytes(key: Bytes, item: Bytes) std.math.Order {
        return std.mem.order(u8, key, item);
    }

    /// Compare a Hand's edits with the base it started from and with this overlay's own
    /// edits, path by path. A path the Hand left as the base showed it never changes, so a
    /// newer edit here survives. A path the base named and the Hand's edits omit returns to
    /// the backend's view, which drops a file the Hand removed. Changes nothing.
    pub fn merge(self: *Overlay, arena: Allocator, theirs: Changes, base: Changes) (Failure || Allocator.Error || error{InvalidPath})!Merge {
        try validRecord(theirs);
        try validRecord(base);
        const current = try self.lowerVersion(arena);
        for ([_]?Bytes{ theirs.version, base.version }) |pin| {
            const expected = pin orelse continue;
            if (current == null or !std.mem.eql(u8, current.?, expected))
                return .{ .version = current, .moved = true };
        }
        const t = try Sorted.of(arena, theirs);
        const b = try Sorted.of(arena, base);
        const o = try Sorted.of(arena, try self.changes(arena));
        var paths: std.ArrayList(Bytes) = .empty;
        inline for (.{ t, b, o }) |record| try record.collect(arena, &paths);
        std.sort.heap(Bytes, paths.items, {}, lessBytes);
        var changed: std.ArrayList(Bytes) = .empty;
        var conflicts: std.ArrayList(Bytes) = .empty;
        for (paths.items, 0..) |path, i| {
            if (i != 0 and std.mem.eql(u8, paths.items[i - 1], path)) continue;
            const was = b.state(path);
            const next = t.state(path);
            if (next.eql(was)) continue;
            const ours = o.state(path);
            if (ours.eql(next)) continue;
            if (!ours.eql(was)) {
                try conflicts.append(arena, path);
                continue;
            }
            try changed.append(arena, path);
        }
        assert(changed.items.len + conflicts.items.len <= paths.items.len);
        return .{ .changed = changed.items, .conflicts = conflicts.items, .version = current };
    }

    /// Set each path `merge` returned as changed to the state `theirs` shows, all at once.
    /// The edits go to a copy of the private volume, which replaces it only after every
    /// edit and the store's single commit succeed. Any failure leaves the old volume, and a
    /// failed commit also fences the store's owner, whose restore reads the old or new tree.
    pub fn applyMerged(self: *Overlay, theirs: Changes, changed: []const Bytes, note: *const Digest) (Failure || Allocator.Error)!void {
        const gpa = self.upper.space.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const t = try Sorted.of(arena, theirs);
        var image: std.Io.Writer.Allocating = .init(gpa);
        defer image.deinit();
        volume.storage.Image.pack(&self.upper, &image.writer) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return error.Storage,
        };
        var staged: volume.Volume = .init(gpa);
        defer staged.deinit();
        var rest: Bytes = image.written();
        volume.storage.Image.unpack(&staged, &rest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Storage,
        };
        assert(rest.len == 0);
        // The helpers edit `upper`, so the copy stands in for it until the edits finish.
        std.mem.swap(volume.Volume, &self.upper, &staged);
        const commit = self.commit;
        self.commit = null;
        defer self.commit = commit;
        errdefer std.mem.swap(volume.Volume, &self.upper, &staged);
        // Removals, whiteouts and moves come first, in path order, as in `applyChanges`, so a
        // move shows its directory before a deletion below it.
        for (changed) |path| try self.clearState(path, t.state(path));
        for (changed) |path| {
            const next = t.state(path);
            const dir = next.kind == .directory or (next.kind == .lower and next.mode != null);
            if (dir) try self.makeDirectory(path, true);
            if (dir and next.mode != null) try self.setMode(path, next.mode.?);
        }
        for (changed) |path| {
            const next = t.state(path);
            switch (next.kind) {
                .file => {
                    try write(self, path, next.data);
                    try self.setMode(path, next.mode.?);
                },
                .link => try self.makeLink(path, next.data),
                else => {},
            }
        }
        if (commit) |c| {
            const replace = c.replace orelse return error.Storage;
            replace(c.context, &self.upper, note) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Storage,
            };
        }
    }

    // The first pass of a staged apply: drop what the path held and hide or move the backend's.
    fn clearState(self: *Overlay, path: Bytes, next: State) Failure!void {
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        if (next.kind == .moved) {
            _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
            return self.move(path, next.data);
        }
        if (next.kind == .lower and next.mode != null) {
            if (try self.upperKind(path)) |kind| if (kind != .directory) {
                _ = try self.apply(.{ .op = .remove, .path = own, .start = 1 });
            };
            try self.dropRedirect(path);
            try self.dropMarks(path);
            return;
        }
        if (next.kind != .lower and !next.hides()) {
            try self.dropRedirect(path);
            return;
        }
        try self.dropRedirect(path);
        const shown = try self.lowerStat(path) != null;
        _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
        if (next.hides()) {
            if (shown) try self.whiteout(path);
        } else try self.dropMarks(path);
    }

    /// The digest of one apply: the Hand's edits and the base, each list sorted, so the same
    /// journaled record names the same apply in any order. A record without links, modes,
    /// moves or changed file modes hashes as it did before those fields existed.
    pub fn fingerprint(arena: Allocator, theirs: Changes, base: Changes) Allocator.Error!Digest {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Changes{ theirs, base }) |record| {
            const sorted = try Sorted.of(arena, record);
            assert(sorted.files.len == record.files.len);
            assert(sorted.deleted.len == record.deleted.len);
            var counts: [3][4]u8 = undefined;
            std.mem.writeInt(u32, &counts[0], @intCast(sorted.files.len), .little);
            std.mem.writeInt(u32, &counts[1], @intCast(sorted.directories.len), .little);
            std.mem.writeInt(u32, &counts[2], @intCast(sorted.deleted.len), .little);
            hash.update(std.mem.asBytes(&counts));
            for (sorted.files) |file| {
                feed(&hash, file.path);
                feed(&hash, file.data);
            }
            for (sorted.directories) |path| feed(&hash, path);
            for (sorted.deleted) |path| feed(&hash, path);
            hash.update(&.{@intFromBool(record.version != null)});
            feed(&hash, record.version orelse "");
            var extra: u32 = @intCast(sorted.links.len + sorted.modes.len + sorted.moved.len);
            for (sorted.files) |file| extra += @intFromBool(file.mode != default_file);
            if (extra == 0) continue;
            var sizes: [4][4]u8 = undefined;
            std.mem.writeInt(u32, &sizes[0], extra, .little);
            std.mem.writeInt(u32, &sizes[1], @intCast(sorted.links.len), .little);
            std.mem.writeInt(u32, &sizes[2], @intCast(sorted.modes.len), .little);
            std.mem.writeInt(u32, &sizes[3], @intCast(sorted.moved.len), .little);
            hash.update(std.mem.asBytes(&sizes));
            for (sorted.files) |file| if (file.mode != default_file) {
                feed(&hash, file.path);
                feed(&hash, std.mem.asBytes(&file.mode));
            };
            for (sorted.links) |link| {
                feed(&hash, link.path);
                feed(&hash, link.target);
            }
            for (sorted.modes) |entry| {
                feed(&hash, entry.path);
                feed(&hash, std.mem.asBytes(&entry.mode));
            }
            for (sorted.moved) |m| {
                feed(&hash, m.from);
                feed(&hash, m.to);
            }
        }
        return hash.finalResult();
    }

    fn feed(hash: *std.crypto.hash.sha2.Sha256, bytes: Bytes) void {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .little);
        hash.update(&len);
        hash.update(bytes);
    }

    /// The record of the last staged apply, if it is the private volume's last edit, so no
    /// edit followed it. The volume owns the bytes until its next edit.
    pub fn landed(upper: *volume.Volume) ?Bytes {
        const st = upper.apply(.{}, .{ .op = .stat, .path = applied_path }) catch return null;
        if (st.revision != upper.revision) return null;
        const end = std.math.maxInt(u32);
        const reply = upper.apply(.{}, .{ .op = .read, .path = applied_path, .end = end }) catch
            return null;
        assert(reply.data.len <= end);
        return reply.data;
    }

    fn valid(path: Bytes) error{InvalidPath}!void {
        if (path.len < 2 or path.len > volume.max_path or path[0] != '/') return error.InvalidPath;
        if (std.mem.findAny(u8, path, "\x00") != null) return error.InvalidPath;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                return error.InvalidPath;
        }
    }

    fn of(context: ?*anyopaque) *Overlay {
        return @ptrCast(@alignCast(context.?));
    }

    // The private path of `path` under `root`. The backend's root `/` maps to `root` itself.
    fn under(buf: *[volume.max_path + 8]u8, root: Bytes, path: Bytes) Failure!Bytes {
        assert(path.len > 0);
        assert(path[0] == '/');
        const rest = if (path.len == 1) "" else path;
        if (root.len + rest.len > volume.max_path) return error.Storage;
        @memcpy(buf[0..root.len], root);
        @memcpy(buf[root.len..][0..rest.len], rest);
        return buf[0 .. root.len + rest.len];
    }

    // The kind of the private entry at `path`, if any.
    fn upperKind(self: *Overlay, path: Bytes) Failure!?volume.Kind {
        const slot = self.upper.names.get(try under(&self.scratch.kind, files_root, path)) orelse {
            if (path.len == 1) return .directory;
            return null;
        };
        if (slot == directory) return .directory;
        return if (self.upper.files.items[slot].meta.isLink()) .link else .file;
    }

    // The private entry's kind, size, mode and times. It never follows a link.
    fn upperStat(self: *Overlay, path: Bytes, kind: volume.Kind) Failure!Stat {
        const at = try under(&self.scratch.stat, files_root, path);
        const reply = try self.apply(.{ .op = .lstat, .path = at });
        const size: u64 = if (kind == .directory) 0 else reply.count;
        return .{
            .kind = kind,
            .size = size,
            .mode = reply.meta.mode & 0o7777,
            .mtime = reply.meta.mtime,
            .atime = reply.meta.atime,
        };
    }

    // Whether a whiteout covers `path` or a directory above it, longer than `floor` bytes.
    // Without `self_too`, only the directories above count.
    fn hidden(self: *Overlay, path: Bytes, floor: usize, self_too: bool) Failure!bool {
        const full = try under(&self.scratch.hidden, whiteout_root, path);
        const last = if (self_too) full.len else std.mem.findScalarLast(u8, full, '/').?;
        // The private volume holds a file only below its directories, so the walk goes down
        // from `/work/w` and stops at the first prefix that holds nothing. Without whiteouts
        // that costs one lookup instead of one per directory above the path.
        var end = whiteout_root.len;
        while (end < last) {
            end = std.mem.findScalarPos(u8, full, end + 1, '/') orelse full.len;
            assert(end <= last);
            const prefix = full[0..end];
            const counts = end > whiteout_root.len + floor;
            const slot = self.upper.names.get(prefix) orelse return false;
            // A whiteout file hides everything below it, and nothing lies below it.
            if (slot != directory) return counts;
            if (counts and self.markAt(prefix) == .whiteout) return true;
        }
        return false;
    }

    // Whether an opaque private directory sits at `path` or above it, longer than `floor`
    // bytes, so the backend's entries there stay hidden (M9). Without `self_too`, only the
    // directories above count. The walk stops at the first prefix the volume lacks.
    fn opaqueAt(self: *Overlay, path: Bytes, floor: usize, self_too: bool) Failure!bool {
        const full = try under(&self.scratch.sealed, files_root, path);
        const last = if (self_too) full.len else std.mem.findScalarLast(u8, full, '/').?;
        var end = files_root.len;
        while (end < last) {
            end = std.mem.findScalarPos(u8, full, end + 1, '/') orelse full.len;
            assert(end <= last);
            const prefix = full[0..end];
            const slot = self.upper.names.get(prefix) orelse return false;
            if (slot != directory) return false;
            if (end <= files_root.len + floor) continue;
            const meta = self.upper.dirs.get(prefix) orelse continue;
            if (meta.uid == opaque_owner) return true;
        }
        return false;
    }

    // Whether `hidden` answers false for every name directly below `path`: its walk stops at
    // a missing prefix of the whiteout path of `path`, before any whiteout.
    fn hidesNothingBelow(self: *Overlay, path: Bytes) Failure!bool {
        if (self.upper.names.get(whiteout_root) == null) return true;
        const full = try under(&self.scratch.hidden, whiteout_root, path);
        var end = whiteout_root.len;
        while (end < full.len) {
            end = std.mem.findScalarPos(u8, full, end + 1, '/') orelse full.len;
            const prefix = full[0..end];
            const slot = self.upper.names.get(prefix) orelse return true;
            if (slot != directory) return false;
            if (self.markAt(prefix) == .whiteout) return false;
        }
        return false;
    }

    const Mark = enum { none, plain, whiteout };

    // A whiteout is a file under `/work/w`, or a directory of mode 0 that also holds the
    // whiteouts below it, as a redirect below a deletion needs. Any other directory there
    // only holds whiteouts.
    fn markAt(self: *Overlay, full: Bytes) Mark {
        const slot = self.upper.names.get(full) orelse return .none;
        if (slot != directory) return .whiteout;
        const meta = self.upper.dirs.get(full) orelse return .plain;
        return if (meta.mode & 0o7777 == 0) .whiteout else .plain;
    }

    // Make the whiteout directories above `path`, turning a whiteout file above it into the
    // directory form so it keeps hiding what it hid.
    fn markParents(self: *Overlay, path: Bytes) Failure!void {
        var buf: Path = undefined;
        const full = try under(&buf, whiteout_root, path);
        const end = std.mem.findScalarLast(u8, full, '/').?;
        var at: usize = whiteout_root.len;
        while (at < end) {
            at = std.mem.findScalarPos(u8, full, at + 1, '/') orelse full.len;
            if (at > end) at = end;
            const prefix = full[0..at];
            const slot = self.upper.names.get(prefix) orelse {
                _ = try self.apply(.{ .op = .mkdir, .path = prefix });
                continue;
            };
            if (slot == directory) continue;
            _ = try self.apply(.{ .op = .remove, .path = prefix });
            _ = try self.apply(.{ .op = .mkdir, .path = prefix });
            _ = try self.apply(.{ .op = .chmod, .path = prefix, .start = 0 });
        }
    }

    // Remove the whiteouts at and below `path`, if any.
    fn dropMarks(self: *Overlay, path: Bytes) Failure!void {
        var buf: Path = undefined;
        const full = try under(&buf, whiteout_root, path);
        if (self.markAt(full) == .none) return;
        _ = try self.apply(.{ .op = .remove, .path = full, .whole = true });
    }

    // Whether a whiteout sits at `path` itself.
    fn whiteoutAt(self: *Overlay, path: Bytes) Failure!bool {
        var buf: Path = undefined;
        return self.markAt(try under(&buf, whiteout_root, path)) == .whiteout;
    }

    // Whether the backend holds `path` once a redirect at the path itself goes, as a removal
    // or a move of the path leaves it.
    fn shownBelow(self: *Overlay, path: Bytes) Failure!bool {
        if (try self.whiteoutAt(path)) return false;
        return try self.lowerStatWith(path, .{ .self_too = false }) != null;
    }

    // Ask the backend everything a change at `path` asks before any private edit, so an
    // answer that arrives later leaves the private volume as it was. Later asks then read the
    // answers the backend keeps.
    fn warm(self: *Overlay, path: Bytes) Failure!void {
        var at: usize = 0;
        while (at < path.len) {
            at = std.mem.findScalarPos(u8, path, at + 1, '/') orelse path.len;
            if (try self.upperKind(path[0..at]) != null) continue;
            _ = try self.lowerStat(path[0..at]);
        }
        _ = try self.lowerStatWith(path, .{ .self_too = false });
    }

    const Lookup = struct {
        /// Whether a redirect and a whiteout at the path itself count, or only those above.
        self_too: bool = true,
    };

    // The backend's path behind `path`, or null when a whiteout hides it. The nearest
    // redirect at or above the path maps it, and only whiteouts below the redirect count.
    fn lowerOf(self: *Overlay, path: Bytes, out: *Path, options: Lookup) Failure!?Bytes {
        assert(path.len > 0);
        assert(path[0] == '/');
        var floor: usize = 0;
        var mapped: ?Bytes = null;
        if (self.upper.names.contains(redirect_root) and path.len > 1) {
            var end = path.len;
            if (!options.self_too) end = std.mem.findScalarLast(u8, path, '/').?;
            while (end > 0) : (end = std.mem.findScalarLast(u8, path[0..end], '/').?) {
                const lower = try self.redirectAt(path[0..end]) orelse continue;
                const rest = path[end..];
                if (lower.len + rest.len > volume.max_path) return error.Storage;
                @memcpy(out[0..lower.len], lower);
                @memcpy(out[lower.len..][0..rest.len], rest);
                mapped = out[0 .. lower.len + rest.len];
                floor = end;
                break;
            }
        }
        if (try self.hidden(path, floor, options.self_too)) return null;
        if (try self.opaqueAt(path, floor, options.self_too)) return null;
        return mapped orelse path;
    }

    // What the backend holds at `path` that no whiteout hides.
    fn lowerStat(self: *Overlay, path: Bytes) Failure!?Stat {
        return self.lowerStatWith(path, .{});
    }

    fn lowerStatWith(self: *Overlay, path: Bytes, options: Lookup) Failure!?Stat {
        const lower = try self.lowerOf(path, &self.scratch.lower, options) orelse return null;
        return self.lower.stat(self.lower.context, lower) catch |failure| switch (failure) {
            error.NotFound => null,
            else => failure,
        };
    }

    fn redirectKey(buf: *[redirect_root.len + 65]u8, path: Bytes) Bytes {
        var digest: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
        buf[0..redirect_root.len].* = redirect_root.*;
        buf[redirect_root.len] = '/';
        buf[redirect_root.len + 1 ..].* = std.fmt.bytesToHex(digest, .lower);
        return buf;
    }

    // The backend's path a redirect at `path` shows. The volume owns the bytes until its next
    // call.
    fn redirectAt(self: *Overlay, path: Bytes) Failure!?Bytes {
        var key_buf: [redirect_root.len + 65]u8 = undefined;
        const key = redirectKey(&key_buf, path);
        const slot = self.upper.names.get(key) orelse return null;
        assert(slot != directory);
        const reply = try self.apply(.{ .op = .read, .path = key, .end = std.math.maxInt(u32) });
        const cut = std.mem.findScalar(u8, reply.data, 0) orelse return error.Storage;
        if (!std.mem.eql(u8, reply.data[0..cut], path)) return null;
        return reply.data[cut + 1 ..];
    }

    const Pair = struct { view: Bytes, lower: Bytes };

    fn redirectPair(self: *Overlay, arena: Allocator, key: Bytes) (Failure || Allocator.Error)!Pair {
        const reply = try self.apply(.{ .op = .read, .path = key, .end = std.math.maxInt(u32) });
        const cut = std.mem.findScalar(u8, reply.data, 0) orelse return error.Storage;
        return .{
            .view = try arena.dupe(u8, reply.data[0..cut]),
            .lower = try arena.dupe(u8, reply.data[cut + 1 ..]),
        };
    }

    fn setRedirect(self: *Overlay, path: Bytes, lower: Bytes) Failure!void {
        var key_buf: [redirect_root.len + 65]u8 = undefined;
        const key = redirectKey(&key_buf, path);
        const gpa = self.upper.space.gpa;
        const data = std.mem.concat(gpa, u8, &.{ path, "\x00", lower }) catch return error.Storage;
        defer gpa.free(data);
        _ = try self.apply(.{ .op = .mkdir, .path = redirect_root, .whole = true });
        _ = try self.apply(.{ .op = .upsert, .path = key, .a = data });
    }

    fn dropRedirect(self: *Overlay, path: Bytes) Failure!void {
        if (!self.upper.names.contains(redirect_root)) return;
        var key_buf: [redirect_root.len + 65]u8 = undefined;
        _ = try self.apply(.{ .op = .remove, .path = redirectKey(&key_buf, path), .start = 1 });
    }

    // Rewrites each redirect at or below `from` to sit at the same place below `to`.
    fn moveRedirects(self: *Overlay, from: Bytes, to: Bytes) Failure!void {
        if (!self.upper.names.contains(redirect_root)) return;
        var arena_state = std.heap.ArenaAllocator.init(self.upper.space.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var keys: std.ArrayList(Bytes) = .empty;
        var it = self.upper.names.keyIterator();
        while (it.next()) |key| {
            if (below(redirect_root, key.*)) keys.append(arena, key.*) catch return error.Storage;
        }
        for (keys.items) |key| {
            const pair = self.redirectPair(arena, key) catch return error.Storage;
            const inside = std.mem.eql(u8, pair.view, from) or below(from, pair.view);
            if (!inside) continue;
            const next = std.mem.concat(arena, u8, &.{ to, pair.view[from.len..] }) catch
                return error.Storage;
            if (next.len > volume.max_path) return error.Storage;
            _ = try self.apply(.{ .op = .remove, .path = key });
            try self.setRedirect(next, pair.lower);
        }
    }

    // A store that refuses an edit fails the call with `Storage`, and the owner fences.
    fn apply(self: *Overlay, request: volume.Request) Failure!volume.Reply {
        var r = request;
        r.time = self.now;
        const result: Commit.Error!volume.Reply = if (self.commit) |c|
            c.apply(c.context, &self.upper, r)
        else
            self.upper.apply(.{}, r);
        return result catch |err| switch (err) {
            error.NotFound => error.NotFound,
            error.Exists => error.Exists,
            error.NotDirectory => error.NotDirectory,
            error.IsDirectory => error.IsDirectory,
            error.NotEmpty => error.NotEmpty,
            else => error.Storage,
        };
    }

    // Make the private directories above `path` under `root`.
    fn parents(self: *Overlay, root: Bytes, path: Bytes) Failure!void {
        const cut = std.mem.findScalarLast(u8, path, '/').?;
        if (cut == 0) return;
        var buf: Path = undefined;
        const own = try under(&buf, root, path[0..cut]);
        _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
    }

    // Make the private directories above `path`, or `path` itself too with `inclusive`. Each
    // one the backend also holds starts with the backend's mode and times, and each one it
    // lacks is opaque (M9). Making a directory that exists does nothing, so a retry after
    // `Pending` ends the same.
    fn makeDirectory(self: *Overlay, path: Bytes, inclusive: bool) Failure!void {
        const end = if (inclusive) path.len else std.mem.findScalarLast(u8, path, '/').?;
        var at: usize = 0;
        // Each pass makes one more component of at most `max_path` bytes.
        while (at < end) {
            at = std.mem.findScalarPos(u8, path, at + 1, '/') orelse path.len;
            if (at > end) at = end;
            const prefix = path[0..at];
            const kind = try self.upperKind(prefix);
            if (kind == .directory) continue;
            if (kind != null) return error.NotDirectory;
            const st = try self.lowerStat(prefix);
            var buf: Path = undefined;
            const own = try under(&buf, files_root, prefix);
            _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
            const found = st orelse {
                _ = try self.apply(.{ .op = .chown, .path = own, .start = opaque_owner });
                continue;
            };
            if (found.kind == .directory) try self.copyMeta(prefix, found);
        }
    }

    // Give the private entry at `path` the backend's mode and times.
    fn copyMeta(self: *Overlay, path: Bytes, st: Stat) Failure!void {
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        if (st.mode) |mode| _ = try self.apply(.{ .op = .chmod, .path = own, .start = mode & 0o7777 });
        const mtime = st.mtime orelse return;
        const atime = st.atime orelse mtime;
        _ = try self.apply(.{ .op = .utimes, .path = own, .atime = atime, .mtime = mtime, .whole = true });
    }

    fn setMode(self: *Overlay, path: Bytes, mode: u32) Failure!void {
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .chmod, .path = own, .start = mode & 0o7777, .whole = false });
    }

    fn makeLink(self: *Overlay, path: Bytes, target: Bytes) Failure!void {
        try self.makeDirectory(path, false);
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .remove, .path = own, .start = 1 });
        _ = try self.apply(.{ .op = .symlink, .path = own, .a = target });
    }

    // Copy the backend's entry at `path` into the private volume with its mode and times, as
    // a change to its metadata first needs.
    fn copyUp(self: *Overlay, path: Bytes) Failure!void {
        const st = try self.lowerStat(path) orelse return error.NotFound;
        if (st.kind == .directory) return self.makeDirectory(path, true);
        var lower_buf: Path = undefined;
        const lower = (try self.lowerOf(path, &lower_buf, .{})).?;
        var data: std.Io.Writer.Allocating = .init(self.upper.space.gpa);
        defer data.deinit();
        try self.lower.read(self.lower.context, lower, &data.writer);
        if (st.kind == .link) {
            try self.makeLink(path, data.written());
        } else {
            try write(self, path, data.written());
        }
        try self.copyMeta(path, st);
    }

    fn read(context: ?*anyopaque, path: Bytes, out: *std.Io.Writer) Failure!void {
        const self = of(context);
        if (try self.upperKind(path)) |kind| {
            if (kind == .directory) return error.IsDirectory;
            const reply = try self.apply(.{
                .op = if (kind == .link) .readlink else .read,
                .path = try under(&self.scratch.read[0], files_root, path),
                .end = std.math.maxInt(u32),
            });
            out.writeAll(reply.data) catch return error.Storage;
            return;
        }
        const lower = try self.lowerOf(path, &self.scratch.read[1], .{}) orelse
            return error.NotFound;
        return self.lower.read(self.lower.context, lower, out);
    }

    fn stat(context: ?*anyopaque, path: Bytes) Failure!Stat {
        const self = of(context);
        if (path.len == 1) return .{ .kind = .directory };
        if (try self.upperKind(path)) |kind| return self.upperStat(path, kind);
        return try self.lowerStat(path) orelse error.NotFound;
    }

    fn list(context: ?*anyopaque, path: Bytes, entries: *Entries) Failure!void {
        const self = of(context);
        const kind = try self.upperKind(path);
        if (kind != null and kind != .directory) return error.NotDirectory;
        const lower_path = try self.lowerOf(path, &self.scratch.list[0], .{});
        if (kind == null and lower_path == null) return error.NotFound;
        // The backend's entries come first, and the volume's replace any of the same name.
        var lower: Entries = .{ .gpa = entries.gpa };
        defer lower.deinit();
        // A directory made only in the volume may lack a backend listing, but the root never
        // does: there NotFound means the backend itself is missing.
        if (lower_path) |at| self.lower.list(self.lower.context, at, &lower) catch |failure| {
            if (failure != error.NotFound or kind == null or path.len == 1) return failure;
        };
        const base = try under(&self.scratch.list[1], files_root, path);
        var kids = self.upper.children(base) catch return error.Storage;
        while (kids.next()) |kid| {
            const name = kid.name;
            const slot = kid.slot;
            const child: volume.Kind = if (slot == directory)
                .directory
            else if (self.upper.files.items[slot].meta.isLink()) .link else .file;
            try entries.add(name, child);
        }
        // A directory the volume lacks holds no private names, and one no whiteout reaches
        // hides none, so a pristine directory takes its listing as the backend gives it.
        const private = kind != null;
        const hiding = !try self.hidesNothingBelow(path);
        for (lower.items.items) |item| {
            if (private or hiding) {
                const full = try concat(&self.scratch.list[2], path, item.name);
                if (private and try self.upperKind(full) != null) continue;
                if (hiding and try self.hidden(full, 0, true)) {
                    if (try self.lowerOf(full, &self.scratch.list[3], .{}) == null) continue;
                }
            }
            try entries.add(item.name, item.kind);
        }
    }

    fn concat(buf: *Path, base: Bytes, name: Bytes) Failure!Bytes {
        const prefix = if (base.len == 1) 0 else base.len;
        if (prefix + 1 + name.len > volume.max_path) return error.Storage;
        @memcpy(buf[0..prefix], base[0..prefix]);
        buf[prefix] = '/';
        @memcpy(buf[prefix + 1 ..][0..name.len], name);
        return buf[0 .. prefix + 1 + name.len];
    }

    // A new private copy of a backend file keeps the backend's permission bits.
    fn write(context: ?*anyopaque, path: Bytes, data: Bytes) Failure!void {
        const self = of(context);
        try self.warm(path);
        const fresh = try self.upperKind(path) == null;
        const st = if (fresh) try self.lowerStat(path) else null;
        try self.makeDirectory(path, false);
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .upsert, .path = own, .a = data });
        const found = st orelse return;
        if (found.kind != .file) return;
        if (found.mode) |mode| _ = try self.apply(.{ .op = .chmod, .path = own, .start = mode & 0o7777 });
    }

    fn mkdir(context: ?*anyopaque, path: Bytes) Failure!void {
        const self = of(context);
        try self.warm(path);
        try self.makeDirectory(path, true);
    }

    fn symlink(context: ?*anyopaque, target: Bytes, path: Bytes) Failure!void {
        const self = of(context);
        try self.warm(path);
        try self.makeLink(path, target);
    }

    fn chmod(context: ?*anyopaque, path: Bytes, mode: u32) Failure!void {
        const self = of(context);
        try self.warm(path);
        if (try self.upperKind(path) == null) try self.copyUp(path);
        try self.setMode(path, mode);
    }

    fn utimes(context: ?*anyopaque, path: Bytes, atime: i64, mtime: i64) Failure!void {
        const self = of(context);
        try self.warm(path);
        if (try self.upperKind(path) == null) try self.copyUp(path);
        var buf: Path = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .utimes, .path = own, .atime = atime, .mtime = mtime, .whole = true });
    }

    // The volume removes children first, so a directory here holds no visible entry. A
    // redirect at the path goes with it, so the whiteout covers only what the backend holds
    // at the path itself.
    fn remove(context: ?*anyopaque, path: Bytes) Failure!void {
        const self = of(context);
        const kind = try self.upperKind(path);
        const shown = try self.shownBelow(path);
        if (kind == null and try self.lowerStat(path) == null) return error.NotFound;
        if (kind) |k| {
            var buf: Path = undefined;
            _ = try self.apply(.{
                .op = .remove,
                .path = try under(&buf, files_root, path),
                .start = if (k == .directory) 4 else 0,
            });
        }
        try self.dropRedirect(path);
        if (shown) return self.whiteout(path);
        var mark: Path = undefined;
        const marker = try under(&mark, whiteout_root, path);
        if (self.markAt(marker) == .plain)
            _ = try self.apply(.{ .op = .remove, .path = marker, .whole = true });
    }

    // A whiteout replaces any whiteouts below it, since it hides them all.
    fn whiteout(self: *Overlay, path: Bytes) Failure!void {
        var buf: Path = undefined;
        const marker = try under(&buf, whiteout_root, path);
        try self.dropMarks(path);
        try self.markParents(path);
        _ = try self.apply(.{ .op = .upsert, .path = marker });
    }

    // A private entry moves within the volume. A backend file or link moves by copy with its
    // mode and times. A directory that shows the backend's moves by redirect, so no file
    // loads: the target shows the same backend directory, and the source hides it.
    fn rename(context: ?*anyopaque, path: Bytes, target: Bytes) Failure!void {
        const self = of(context);
        const kind = try self.upperKind(path) orelse
            if (try self.lowerStat(path)) |st| st.kind else return error.NotFound;
        try self.warm(path);
        try self.warm(target);
        if (kind != .directory) {
            if (try self.upperKind(path) == null) try self.copyUp(path);
            return self.moveOwn(path, target);
        }
        var lower_buf: Path = undefined;
        const lower = try self.lowerOf(path, &lower_buf, .{});
        if (lower) |at| if (self.lower.stat(self.lower.context, at)) |st| {
            if (st.kind == .directory) return self.moveRedirected(path, target, at);
        } else |failure| if (failure != error.NotFound) return failure;
        try self.clearTarget(target, false);
        try self.moveOwn(path, target);
        try self.moveRedirects(path, target);
    }

    // Move the private entry at `path` to `target`, then hide what the backend still shows
    // at `path`.
    fn moveOwn(self: *Overlay, path: Bytes, target: Bytes) Failure!void {
        const shown = try self.shownBelow(path);
        try self.makeDirectory(target, false);
        var from: Path = undefined;
        var to: Path = undefined;
        const source = try under(&from, files_root, path);
        _ = try self.apply(.{ .op = .rename, .path = source, .a = try under(&to, files_root, target) });
        try self.dropRedirect(path);
        if (shown) try self.whiteout(path);
    }

    // Empty the target of a directory rename, which the volume checked shows no entries. A
    // target that will show a redirect needs no whiteout, since the redirect replaces it.
    fn clearTarget(self: *Overlay, target: Bytes, redirected: bool) Failure!void {
        const shown = try self.lowerStatWith(target, .{ .self_too = false }) != null;
        var buf: Path = undefined;
        const own = try under(&buf, files_root, target);
        _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
        try self.dropRedirect(target);
        try self.dropMarks(target);
        if (shown and !redirected) try self.whiteout(target);
    }

    fn moveRedirected(self: *Overlay, path: Bytes, target: Bytes, lower_path: Bytes) Failure!void {
        const gpa = self.upper.space.gpa;
        const lower = gpa.dupe(u8, lower_path) catch return error.Storage;
        defer gpa.free(lower);
        const st = try self.lowerStat(path) orelse return error.NotFound;
        try self.clearTarget(target, true);
        var from: Path = undefined;
        var to: Path = undefined;
        const source = try under(&from, files_root, path);
        const dest = try under(&to, files_root, target);
        try self.makeDirectory(target, false);
        if (self.upper.names.get(source) == directory) {
            _ = try self.apply(.{ .op = .rename, .path = source, .a = dest });
        } else {
            _ = try self.apply(.{ .op = .mkdir, .path = dest });
            try self.copyMeta(target, st);
        }
        // Whiteouts below the source move with it, since they name entries of the same
        // backend directory.
        var mark_from: Path = undefined;
        var mark_to: Path = undefined;
        const marks = try under(&mark_from, whiteout_root, path);
        if (self.markAt(marks) == .plain) {
            try self.markParents(target);
            const dest_marks = try under(&mark_to, whiteout_root, target);
            _ = try self.apply(.{ .op = .rename, .path = marks, .a = dest_marks });
        }
        const shown = try self.shownBelow(path);
        try self.moveRedirects(path, target);
        try self.setRedirect(target, lower);
        if (shown) try self.whiteout(path);
    }

    // Show the backend's directory `lower` at `path`, as a record's move does. The path holds
    // nothing before, since `applyChanges` and `clearState` clear it.
    fn move(self: *Overlay, path: Bytes, lower: Bytes) Failure!void {
        const st = self.lower.stat(self.lower.context, lower) catch |failure| return failure;
        if (st.kind != .directory) return error.NotDirectory;
        try self.clearTarget(path, true);
        try self.makeDirectory(path, false);
        var buf: Path = undefined;
        _ = try self.apply(.{ .op = .mkdir, .path = try under(&buf, files_root, path) });
        try self.copyMeta(path, st);
        try self.setRedirect(path, lower);
    }
};
