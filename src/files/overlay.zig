//! Copy-on-write over a read-only backend. The backend serves `read`, `list` and `stat`, and
//! a private volume keeps every edit: written files and made directories under `/work/f`, and
//! a whiteout file under `/work/w` for each removed path the backend still holds. A whiteout
//! hides the path and everything below it, so a directory made again lists only its own
//! entries. The overlay answers the seven backend calls, so a volume mounts it like any other
//! backend. Each call asks the backend before it changes the private volume, so a call that
//! fails with `Pending` changed nothing and repeats whole.
const std = @import("std");
const volume = @import("volume.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Backend = volume.Backend;
const Failure = volume.Failure;
const Entries = volume.Entries;
const Stat = volume.Stat;
const directory = std.math.maxInt(u32);
const files_root = "/work/f";
const whiteout_root = "/work/w";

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

    pub const Commit = struct {
        context: *anyopaque,
        apply: *const fn (*anyopaque, *volume.Volume, volume.Request) Error!volume.Reply,
        /// Publishes a whole staged volume in one commit. Null refuses a staged apply.
        replace: ?*const fn (*anyopaque, *volume.Volume) Error!void = null,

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
            .attempt = attempt,
        };
    }

    fn attempt(context: ?*anyopaque, pending: bool) void {
        const lower = of(context).lower;
        if (lower.attempt) |hook| hook(lower.context, pending);
    }

    /// One mount's edits. Paths are absolute below the mount, and each list is sorted.
    pub const Changes = struct {
        /// Each file the overlay wrote, with its bytes.
        files: []const Changes.File = &.{},
        /// Each directory the overlay made that the backend lacks.
        directories: []const Bytes = &.{},
        /// Each path the overlay removed from the backend's view, with everything below it.
        deleted: []const Bytes = &.{},
        /// The revision the backend serves when the edits were read, or null.
        version: ?Bytes = null,

        pub const File = struct { path: Bytes, data: Bytes };
    };

    /// The edits so far. The arena owns the result. A whiteout under a directory the volume
    /// made again lists the directory in `deleted` and `directories`, so applying deletions
    /// first, then directories, then files, rebuilds the same view.
    pub fn changes(self: *Overlay, arena: Allocator) (Failure || Allocator.Error)!Changes {
        var files: std.ArrayList(Changes.File) = .empty;
        var dirs: std.ArrayList(Bytes) = .empty;
        var deleted: std.ArrayList(Bytes) = .empty;
        var it = self.upper.names.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const dir = entry.value_ptr.* == directory;
            if (below(whiteout_root, key)) {
                if (!dir) try deleted.append(arena, try arena.dupe(u8, key[whiteout_root.len..]));
                continue;
            }
            if (!below(files_root, key)) continue;
            const path = key[files_root.len..];
            if (dir) {
                const st = try self.lowerStat(path);
                const made = st == null or st.?.kind != .directory;
                if (made) try dirs.append(arena, try arena.dupe(u8, path));
                continue;
            }
            const end = std.math.maxInt(u32);
            const reply = try self.apply(.{ .op = .read, .path = key, .end = end });
            const data = try arena.dupe(u8, reply.data);
            try files.append(arena, .{ .path = try arena.dupe(u8, path), .data = data });
        }
        std.sort.heap(Changes.File, files.items, {}, struct {
            fn less(_: void, a: Changes.File, b: Changes.File) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        std.sort.heap(Bytes, dirs.items, {}, lessBytes);
        std.sort.heap(Bytes, deleted.items, {}, lessBytes);
        return .{
            .files = files.items,
            .directories = dirs.items,
            .deleted = deleted.items,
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

    /// Edits the view as `changes` describes: removes each deleted path with everything below
    /// it, makes each directory with its parents, then writes each file. The backend never
    /// changes. A path that is not absolute and canonical, or names the root, fails with
    /// `InvalidPath` before any edit.
    pub fn applyChanges(self: *Overlay, changes_: Changes) (Failure || error{InvalidPath})!void {
        for (changes_.deleted) |path| try valid(path);
        for (changes_.directories) |path| try valid(path);
        for (changes_.files) |file| try valid(file.path);
        for (changes_.deleted) |path| {
            const shown = try self.lowerStat(path) != null;
            var buf: [volume.max_path + 8]u8 = undefined;
            const own = try under(&buf, files_root, path);
            _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
            if (shown) try self.whiteout(path);
        }
        for (changes_.directories) |path| {
            var buf: [volume.max_path + 8]u8 = undefined;
            const own = try under(&buf, files_root, path);
            _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
        }
        for (changes_.files) |file| try write(self, file.path, file.data);
    }

    /// What a record shows at one path. `lower` shows the backend's entry, if any.
    const State = union(enum) {
        lower,
        gone,
        directory,
        file: Bytes,

        fn eql(a: State, b: State) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                .file => |data| std.mem.eql(u8, data, b.file),
                else => true,
            };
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

        fn of(arena: Allocator, c: Changes) Allocator.Error!Sorted {
            const sorted: Sorted = .{
                .files = try arena.dupe(Changes.File, c.files),
                .directories = try arena.dupe(Bytes, c.directories),
                .deleted = try arena.dupe(Bytes, c.deleted),
            };
            std.sort.heap(Changes.File, sorted.files, {}, lessFile);
            std.sort.heap(Bytes, sorted.directories, {}, lessBytes);
            std.sort.heap(Bytes, sorted.deleted, {}, lessBytes);
            return sorted;
        }

        fn has(names: []const Bytes, path: Bytes) bool {
            return std.sort.binarySearch(Bytes, names, path, orderBytes) != null;
        }

        // A file or directory the record names wins over a deletion above it, since a
        // record lists deletions first and then the entries made again.
        fn state(self: Sorted, path: Bytes) State {
            const Key = struct {
                fn order(key: Bytes, file: Changes.File) std.math.Order {
                    return std.mem.order(u8, key, file.path);
                }
            };
            if (std.sort.binarySearch(Changes.File, self.files, path, Key.order)) |i|
                return .{ .file = self.files[i].data };
            if (has(self.directories, path)) return .directory;
            var end = path.len;
            while (end > 0) {
                if (has(self.deleted, path[0..end])) return .gone;
                end = std.mem.findScalarLast(u8, path[0..end], '/').?;
            }
            return .lower;
        }

        fn collect(self: Sorted, arena: Allocator, out: *std.ArrayList(Bytes)) Allocator.Error!void {
            for (self.files) |file| try out.append(arena, file.path);
            try out.appendSlice(arena, self.directories);
            try out.appendSlice(arena, self.deleted);
        }
    };

    fn lessFile(_: void, a: Changes.File, b: Changes.File) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn orderBytes(key: Bytes, item: Bytes) std.math.Order {
        return std.mem.order(u8, key, item);
    }

    /// Compare a Hand's edits with the base it started from and with this overlay's own
    /// edits, path by path. A path the Hand left as the base showed it never changes, so a
    /// newer edit here survives. A path the base named and the Hand's edits omit returns to
    /// the backend's view, which drops a file the Hand removed. Changes nothing.
    pub fn merge(self: *Overlay, arena: Allocator, theirs: Changes, base: Changes) (Failure || Allocator.Error || error{InvalidPath})!Merge {
        for ([_]Changes{ theirs, base }) |record| {
            for (record.deleted) |path| try valid(path);
            for (record.directories) |path| try valid(path);
            for (record.files) |file| try valid(file.path);
        }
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
    pub fn applyMerged(self: *Overlay, theirs: Changes, changed: []const Bytes) (Failure || Allocator.Error)!void {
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
        for (changed) |path| switch (t.state(path)) {
            .lower, .gone => {
                const shown = try self.lowerStat(path) != null;
                var buf: [volume.max_path + 8]u8 = undefined;
                const own = try under(&buf, files_root, path);
                _ = try self.apply(.{ .op = .remove, .path = own, .whole = true, .start = 1 });
                var mark: [volume.max_path + 8]u8 = undefined;
                const marker = try under(&mark, whiteout_root, path);
                if (t.state(path) == .gone) {
                    if (shown) try self.whiteout(path);
                } else _ = try self.apply(.{ .op = .remove, .path = marker, .whole = true, .start = 1 });
            },
            .directory, .file => {},
        };
        for (changed) |path| if (t.state(path) == .directory) {
            var buf: [volume.max_path + 8]u8 = undefined;
            const own = try under(&buf, files_root, path);
            _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
        };
        for (changed) |path| switch (t.state(path)) {
            .file => |data| try write(self, path, data),
            else => {},
        };
        if (commit) |c| {
            const replace = c.replace orelse return error.Storage;
            replace(c.context, &self.upper) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Storage,
            };
        }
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
        var buf: [volume.max_path + 8]u8 = undefined;
        const slot = self.upper.names.get(try under(&buf, files_root, path)) orelse {
            if (path.len == 1) return .directory;
            return null;
        };
        return if (slot == directory) .directory else .file;
    }

    // Whether a whiteout covers `path` or a directory above it.
    fn hidden(self: *Overlay, path: Bytes) Failure!bool {
        var buf: [volume.max_path + 8]u8 = undefined;
        const full = try under(&buf, whiteout_root, path);
        var end = full.len;
        while (end > whiteout_root.len) {
            if (self.upper.names.get(full[0..end])) |slot| {
                if (slot != directory) return true;
            }
            end = std.mem.findScalarLast(u8, full[0..end], '/').?;
        }
        return false;
    }

    // What the backend holds at `path` that no whiteout hides.
    fn lowerStat(self: *Overlay, path: Bytes) Failure!?Stat {
        if (try self.hidden(path)) return null;
        return self.lower.stat(self.lower.context, path) catch |failure| switch (failure) {
            error.NotFound => null,
            else => failure,
        };
    }

    // A store that refuses an edit fails the call with `Storage`, and the owner fences.
    fn apply(self: *Overlay, r: volume.Request) Failure!volume.Reply {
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
        var buf: [volume.max_path + 8]u8 = undefined;
        const own = try under(&buf, root, path[0..cut]);
        _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
    }

    fn read(context: ?*anyopaque, path: Bytes, out: *std.Io.Writer) Failure!void {
        const self = of(context);
        if (try self.upperKind(path)) |kind| {
            if (kind == .directory) return error.IsDirectory;
            var buf: [volume.max_path + 8]u8 = undefined;
            const reply = try self.apply(.{
                .op = .read,
                .path = try under(&buf, files_root, path),
                .end = std.math.maxInt(u32),
            });
            out.writeAll(reply.data) catch return error.Storage;
            return;
        }
        if (try self.hidden(path)) return error.NotFound;
        return self.lower.read(self.lower.context, path, out);
    }

    fn stat(context: ?*anyopaque, path: Bytes) Failure!Stat {
        const self = of(context);
        if (try self.upperKind(path)) |kind| {
            if (kind == .directory) return .{ .kind = .directory };
            var buf: [volume.max_path + 8]u8 = undefined;
            const own = try under(&buf, files_root, path);
            const reply = try self.apply(.{ .op = .stat, .path = own });
            return .{ .kind = .file, .size = reply.count };
        }
        return try self.lowerStat(path) orelse error.NotFound;
    }

    fn list(context: ?*anyopaque, path: Bytes, entries: *Entries) Failure!void {
        const self = of(context);
        const kind = try self.upperKind(path);
        if (kind == .file) return error.NotDirectory;
        const veiled = try self.hidden(path);
        if (kind == null and veiled) return error.NotFound;
        // The backend's entries come first, and the volume's replace any of the same name.
        var lower: Entries = .{ .gpa = entries.gpa };
        defer lower.deinit();
        // A directory made only in the volume may lack a backend listing, but the root never
        // does: there NotFound means the backend itself is missing.
        if (!veiled) self.lower.list(self.lower.context, path, &lower) catch |failure| {
            if (failure != error.NotFound or kind == null or path.len == 1) return failure;
        };
        var buf: [volume.max_path + 8]u8 = undefined;
        const base = try under(&buf, files_root, path);
        var it = self.upper.names.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (key.len <= base.len + 1 or !std.mem.startsWith(u8, key, base)) continue;
            if (key[base.len] != '/') continue;
            const name = key[base.len + 1 ..];
            if (std.mem.findScalar(u8, name, '/') != null) continue;
            try entries.add(name, if (entry.value_ptr.* == directory) .directory else .file);
        }
        var child: [volume.max_path + 8]u8 = undefined;
        for (lower.items.items) |item| {
            const full = try concat(&child, path, item.name);
            if (try self.hidden(full)) continue;
            if (try self.upperKind(full) != null) continue;
            try entries.add(item.name, item.kind);
        }
    }

    fn concat(buf: *[volume.max_path + 8]u8, base: Bytes, name: Bytes) Failure!Bytes {
        const prefix = if (base.len == 1) 0 else base.len;
        if (prefix + 1 + name.len > volume.max_path) return error.Storage;
        @memcpy(buf[0..prefix], base[0..prefix]);
        buf[prefix] = '/';
        @memcpy(buf[prefix + 1 ..][0..name.len], name);
        return buf[0 .. prefix + 1 + name.len];
    }

    fn write(context: ?*anyopaque, path: Bytes, data: Bytes) Failure!void {
        const self = of(context);
        try self.parents(files_root, path);
        var buf: [volume.max_path + 8]u8 = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .upsert, .path = own, .a = data });
    }

    fn mkdir(context: ?*anyopaque, path: Bytes) Failure!void {
        const self = of(context);
        var buf: [volume.max_path + 8]u8 = undefined;
        const own = try under(&buf, files_root, path);
        _ = try self.apply(.{ .op = .mkdir, .path = own, .whole = true });
    }

    // The volume removes children first, so a directory here holds no visible entry.
    fn remove(context: ?*anyopaque, path: Bytes) Failure!void {
        const self = of(context);
        const shown = try self.lowerStat(path) != null;
        if (try self.upperKind(path)) |kind| {
            var buf: [volume.max_path + 8]u8 = undefined;
            _ = try self.apply(.{
                .op = .remove,
                .path = try under(&buf, files_root, path),
                .start = if (kind == .directory) 4 else 0,
            });
        } else if (!shown) return error.NotFound;
        if (shown) try self.whiteout(path);
    }

    // A whiteout replaces any whiteouts below it, since it hides them all.
    fn whiteout(self: *Overlay, path: Bytes) Failure!void {
        var buf: [volume.max_path + 8]u8 = undefined;
        const marker = try under(&buf, whiteout_root, path);
        _ = try self.apply(.{ .op = .remove, .path = marker, .whole = true, .start = 1 });
        try self.parents(whiteout_root, path);
        _ = try self.apply(.{ .op = .upsert, .path = marker });
    }

    // A file moves by copy. A directory the backend holds cannot move, as in Linux overlayfs
    // without redirects, so the caller copies it instead.
    fn rename(context: ?*anyopaque, path: Bytes, target: Bytes) Failure!void {
        const self = of(context);
        const shown = try self.lowerStat(path);
        const kind = try self.upperKind(path) orelse
            if (shown) |st| st.kind else return error.NotFound;
        var from: [volume.max_path + 8]u8 = undefined;
        var to: [volume.max_path + 8]u8 = undefined;
        if (kind == .directory) {
            if (shown != null) return error.CrossDevice;
            try self.parents(files_root, target);
            const dest = try under(&to, files_root, target);
            const own = try under(&from, files_root, path);
            _ = try self.apply(.{ .op = .rename, .path = own, .a = dest });
            return;
        }
        var data: std.Io.Writer.Allocating = .init(self.upper.space.gpa);
        defer data.deinit();
        try read(context, path, &data.writer);
        try write(context, target, data.written());
        try remove(context, path);
    }
};
