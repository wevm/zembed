//! One in-memory /work tree beside host backends mounted at their own paths, or one host backend
//! in place of the tree. The owner serializes calls and binds versions to its identity.
//! A path reaches the mount whose path is its longest whole-segment prefix, then the tree. A
//! directory above a mount or the tree lists its children and holds nothing else. A rename or a
//! link across two of them fails with `CrossDevice`, and a mount point never moves or goes
//! (`Busy`).
//! Specs core/002-volume and 003-files: a read and its revision are one observation. No host
//! I/O, reentry or suspension can intervene between the version check and publication.
const std = @import("std");
const blocks = @import("blocks.zig");
pub const storage = @import("storage.zig");
pub const takeover = @import("takeover.zig");
pub const overlay = @import("overlay.zig");
pub const live = @import("live.zig");
const wasm = @import("builtin").cpu.arch.isWasm();
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const default_root = "/work";
const directory = std.math.maxInt(u32);
const max_entries = 16384;
pub const max_path = 4096;
pub const max_roots = 8192;
pub const max_file = blocks.max_file;
pub const Reserve = blocks.Reserve;
pub const Output = blocks.Output;
pub const Runs = blocks.Runs;
pub const Upload = blocks.Upload;
pub const Meta = blocks.Meta;
pub const mode_type = blocks.mode_type;
pub const mode_file = blocks.mode_file;
pub const mode_directory = blocks.mode_directory;
pub const mode_link = blocks.mode_link;
pub const mode_fifo = blocks.mode_fifo;
/// Resolution follows at most this many symbolic links, as Linux does, then fails with `Loop`.
pub const max_hops = 40;
pub const Error = blocks.Error || error{
    Storage,
    Denied,
    InvalidPath,
    NotFound,
    Unsupported,
    NotDirectory,
    IsDirectory,
    NotEmpty,
    Exists,
    Loop,
    CrossDevice,
    Busy,
    /// A backend awaits an answer. The call changed nothing the volume owns, and the same
    /// request retried after the host's answer lands continues where it stopped.
    Pending,
};

/// Canonical roots separated by NUL. An empty list grants nothing.
pub const Access = struct {
    cwd: Bytes = default_root,
    read: Bytes = default_root,
    write: Bytes = default_root,
    // A stored owner must reopen with its original working directory.
    anchor: Bytes = default_root,
};

// The Rust and Wasm bridges share this wire order.
pub const Operation = enum(u32) {
    scope,
    seed,
    read,
    text,
    append,
    create,
    replace,
    edit,
    all,
    put,
    overwrite,
    upsert,
    stat,
    list,
    mkdir,
    rename,
    remove,
    copy,
    truncate,
    glob,
    mkdtemp,
    /// `start` holds the permission bits. With `whole`, a regular file becomes the named
    /// pipe that `start`'s type bits name, as `mkfifo` makes one.
    chmod,
    /// `atime` and `mtime` hold the new times. With `whole`, a final symbolic link takes
    /// them itself instead of its target.
    utimes,
    /// `path` names the new link and `a` holds its target.
    symlink,
    readlink,
    lstat,
    /// `path` names the existing file and `a` the new name.
    link,
    /// `start` holds the user id and `end` the group id.
    chown,
};
pub const Request = struct {
    op: Operation,
    path: Bytes,
    a: Bytes = "",
    b: Bytes = "",
    revision: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
    whole: bool = false,
    output: blocks.Output = .borrow,
    /// The host's clock in nanoseconds since the Unix epoch. Writes stamp it as the
    /// modification time. Null keeps the clock of the previous request.
    time: ?i64 = null,
    atime: i64 = 0,
    mtime: i64 = 0,
    /// The operation ID of the guest call that makes this request, which a backend's
    /// `operation` hook receives. Empty outside a journaled call, such as a host's own call.
    operation: Bytes = "",
    // Native hosts lend slices directly. Keep their requests free of the Wasm callback.
    upload: if (wasm) ?blocks.Upload else void = if (wasm) null else {},

    fn input(self: Request) blocks.Input {
        if (wasm and self.upload != null) return .{ .upload = self.upload.? };
        return .{ .bytes = self.a };
    }
};
pub const Status = enum(u32) { ok, conflict, no_match, ambiguous };

/// One entry kind in an external backend. A `link` reads as its target's path.
pub const Kind = enum(u8) { file, directory, link };
/// What a backend knows of one entry. A field left null reads as the default: permission bits
/// 0o644 for a file, 0o755 for a directory and 0o777 for a link, and times at the runtime clock.
pub const Stat = struct {
    kind: Kind,
    size: u64 = 0,
    /// The permission bits, at most 0o7777.
    mode: ?u32 = null,
    /// Nanoseconds since the Unix epoch.
    mtime: ?i64 = null,
    atime: ?i64 = null,
    /// The Git blob name of the entry's bytes, or of a link's target, if the backend knows it
    /// without a read. `git` then compares the file without loading it.
    blob: ?[20]u8 = null,
};
/// `Storage` reports any other backend failure. The volume never retries a failed call.
/// `InvalidPath` reports a name the backend's host cannot store, such as a backslash.
pub const Failure = error{
    NotFound,
    Exists,
    NotDirectory,
    IsDirectory,
    NotEmpty,
    Denied,
    Storage,
    CrossDevice,
    Busy,
    Pending,
    InvalidPath,
};

/// Names that one `list` call collects. The volume frees them after the call.
pub const Entries = struct {
    gpa: Allocator,
    items: std.ArrayList(struct { name: []u8, kind: Kind }) = .empty,

    pub fn add(self: *Entries, name: Bytes, kind: Kind) Failure!void {
        const bad = name.len == 0 or std.mem.findAny(u8, name, "/\x00") != null or
            std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
        if (bad or self.items.items.len >= max_entries) return error.Storage;
        const copy = self.gpa.dupe(u8, name) catch return error.Storage;
        self.items.append(self.gpa, .{ .name = copy, .kind = kind }) catch {
            self.gpa.free(copy);
            return error.Storage;
        };
    }

    pub fn deinit(self: *Entries) void {
        for (self.items.items) |item| self.gpa.free(item.name);
        self.items.deinit(self.gpa);
    }
};

/// Synchronous storage that replaces the in-memory tree. Paths are absolute below the volume
/// root, so `/work/src/a.ts` reaches the backend as `/src/a.ts` and the root as `/`. `write`
/// creates or replaces a file whose parent exists. `remove` deletes a file or an empty
/// directory. `rename` replaces an existing file or empty directory at the target.
pub const Backend = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, Bytes, *std.Io.Writer) Failure!void,
    list: *const fn (?*anyopaque, Bytes, *Entries) Failure!void,
    stat: *const fn (?*anyopaque, Bytes) Failure!Stat,
    /// A backend without `write` is read-only, and its owner mounts an overlay over it that
    /// keeps the edits. A volume mounts only a backend with all four change calls.
    write: ?*const fn (?*anyopaque, Bytes, Bytes) Failure!void = null,
    mkdir: ?*const fn (?*anyopaque, Bytes) Failure!void = null,
    remove: ?*const fn (?*anyopaque, Bytes) Failure!void = null,
    rename: ?*const fn (?*anyopaque, Bytes, Bytes) Failure!void = null,
    /// Makes a symbolic link at the path (the third argument) that holds the target (the
    /// second). Null refuses links with `Unsupported`.
    symlink: ?*const fn (?*anyopaque, Bytes, Bytes) Failure!void = null,
    /// Sets an entry's permission bits. Null refuses with `Unsupported`.
    chmod: ?*const fn (?*anyopaque, Bytes, u32) Failure!void = null,
    /// Sets an entry's access and modification times in nanoseconds, on a final link itself.
    /// Null refuses with `Unsupported`.
    utimes: ?*const fn (?*anyopaque, Bytes, i64, i64) Failure!void = null,
    /// Receives the runtime clock in nanoseconds before each call that reaches the backend,
    /// so a backend that stamps times stamps the same ones on replay.
    clock: ?*const fn (?*anyopaque, i64) void = null,
    /// Receives the request's operation ID before each call that reaches the backend, as
    /// `clock` receives the clock. A replay, a restore and a takeover repeat a change under the
    /// same ID, and one call changes each path at most once, so a backend that keeps a receipt
    /// per ID and path applies each change once.
    operation: ?*const fn (?*anyopaque, Bytes) void = null,
    /// Writes the revision the backend serves, such as a commit, or fails with `NotFound`
    /// when it names none. A read-only mount's `changes` reports it.
    version: ?*const fn (?*anyopaque, *std.Io.Writer) Failure!void = null,
    /// Called after every volume call, with whether the call ended with `Pending`. A backend
    /// that can pend keeps the call's answers until a call ends otherwise.
    attempt: ?*const fn (?*anyopaque, bool) void = null,
    /// Loads what the backend serves synchronously afterwards, such as a repository's file
    /// list. `Files.prepare` calls it, and a backend that waits on its host fails with
    /// `Pending` until its answers land. A repeat call after success does nothing.
    prepare: ?*const fn (?*anyopaque) Failure!void = null,
};
/// One backend at a canonical absolute guest path other than `/`.
pub const Mount = struct { path: Bytes, backend: Backend };
pub const max_mounts = 64;
pub const Reply = struct {
    status: Status = .ok,
    data: Bytes = "",
    path: Bytes = "",
    revision: u32 = 0,
    start: u32 = 0,
    count: u32 = 0,
    whole: bool = false,
    /// `stat` and `lstat` describe the entry here.
    meta: Meta = .{},
    /// `Stat.blob` of a backend's entry that no edit changed.
    blob: ?[20]u8 = null,
};

/// Milliseconds as nanoseconds, exact for whole milliseconds. Times past the year 2262
/// saturate, and NaN reads as 0.
pub fn nanoseconds(ms: f64) i64 {
    if (std.math.isNan(ms)) return 0;
    const clamped = std.math.clamp(ms, -9.2e12, 9.2e12);
    const whole = @trunc(clamped);
    const ns = @as(i64, @intFromFloat(whole)) * std.time.ns_per_ms +
        @as(i64, @intFromFloat(@round((clamped - whole) * std.time.ns_per_ms)));
    assert(@abs(ns) <= 9.3e18);
    return ns;
}

/// Nanoseconds as milliseconds, exact for whole milliseconds.
pub fn milliseconds(ns: i64) f64 {
    const whole: f64 = @floatFromInt(@divTrunc(ns, std.time.ns_per_ms));
    const part: f64 = @floatFromInt(@rem(ns, std.time.ns_per_ms));
    const ms = whole + part / std.time.ns_per_ms;
    assert(!std.math.isNan(ms));
    return ms;
}

fn below(base: Bytes, path: Bytes) bool {
    if (base.len == 1 and base[0] == '/') return path.len > 1 and path[0] == '/';
    return path.len > base.len and path[base.len] == '/' and std.mem.startsWith(u8, path, base);
}

/// The first index of `keys`, which are sorted, whose name is not less than `base` followed
/// by `byte`. It compares each name once, without joining the two.
fn joinedBound(keys: []const Bytes, base: Bytes, byte: u8) u32 {
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = keys[mid];
        const n = @min(key.len, base.len);
        const before = switch (std.mem.order(u8, key[0..n], base[0..n])) {
            .lt => true,
            .gt => false,
            .eq => key.len <= base.len or key[base.len] < byte,
        };
        if (before) lo = mid + 1 else hi = mid;
    }
    assert(lo <= keys.len);
    assert(lo == keys.len or !std.mem.lessThan(u8, keys[lo], base));
    return @intCast(lo);
}

// The first index from `from` whose key does not lie below `dir`, in sorted `keys`. Every
// key below `dir` sorts before `dir` with the byte after `/`, which is `0`, appended.
fn pastSubtree(keys: []const Bytes, from: u32, dir: Bytes) u32 {
    assert(from <= keys.len);
    assert(dir.len > 0);
    var lo: usize = from;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = keys[mid];
        const n = @min(key.len, dir.len);
        const before = switch (std.mem.order(u8, key[0..n], dir[0..n])) {
            .lt => true,
            .gt => false,
            .eq => key.len <= dir.len or key[dir.len] < '0',
        };
        if (before) lo = mid + 1 else hi = mid;
    }
    assert(lo >= from);
    return @intCast(lo);
}

// One name of a listing and its kind letter.
const Listed = struct { name: Bytes, kind: u8 };

fn lessListed(_: void, a: Listed, b: Listed) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn less(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

// A star consumes bytes within a component. A whole ** consumes path components.
fn component(pattern: Bytes, name: Bytes, fuel: *u32) Error!bool {
    var p: u32 = 0;
    var i: u32 = 0;
    var star: ?u32 = null;
    var retry: u32 = 0;
    while (i < name.len) {
        if (fuel.* == 0) return error.Limit;
        fuel.* -= 1;
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = p;
            retry = i;
        } else if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[i])) {
            p += 1;
            i += 1;
        } else {
            p = star orelse return false;
            retry += 1;
            i = retry;
        }
    }
    return std.mem.allEqual(u8, pattern[p..], '*');
}

/// Whether `name` matches `pattern`, where `*` and `?` stay within a component and a whole
/// `**` spans components. Each step spends one unit of `fuel`, and none left fails with `Limit`.
pub fn glob(pattern: Bytes, name: Bytes, fuel: *u32) Error!bool {
    var parts = std.mem.splitScalar(u8, pattern, '/');
    var names = std.mem.splitScalar(u8, name, '/');
    var star: ?@TypeOf(parts) = null;
    var retry = names;
    while (names.peek()) |part| {
        if (parts.next()) |pat| {
            if (std.mem.eql(u8, pat, "**")) {
                star = parts;
                retry = names;
                continue;
            }
            if (try component(pat, part, fuel)) {
                _ = names.next();
                continue;
            }
        }
        parts = star orelse return false;
        _ = retry.next() orelse return false;
        names = retry;
    }
    while (parts.next()) |pat| if (!std.mem.eql(u8, pat, "**")) return false;
    return true;
}

fn canonical(root: Bytes, path: Bytes) Error!void {
    if (path.len > max_path) return error.Limit;
    if (!std.mem.startsWith(u8, path, root)) return error.Denied;
    if (path.len == root.len) return;
    if (path[root.len] != '/') return error.Denied;
    if (std.mem.findAny(u8, path, "\x00") != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path[root.len + 1 ..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.Denied;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) return error.InvalidPath;
    }
}

/// Whether one of `roots`, canonical paths separated by NUL, holds `path`.
pub fn allows(roots: Bytes, path: Bytes) bool {
    if (roots.len == 0) return false;
    var it = std.mem.splitScalar(u8, roots, 0);
    while (it.next()) |prefix| {
        if (prefix.len == 1 and prefix[0] == '/' and path.len != 0 and path[0] == '/') return true;
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        if (path.len == prefix.len or path[prefix.len] == '/') return true;
    }
    return false;
}

// An absolute path in canonical form, or `/` itself.
fn absolute(path: Bytes) Error!void {
    if (path.len > max_path) return error.Limit;
    if (path.len == 0 or path[0] != '/') return error.Denied;
    if (path.len == 1) return;
    return canonical("", path);
}

// Whether `child` lies strictly below `path`, so `path` lists the next component of `child`.
fn aboveOf(path: Bytes, child: Bytes) bool {
    assert(child.len > 1);
    return below(path, child);
}

fn subset(volume: *const Volume, roots: Bytes, child: Bytes) Error!void {
    if (child.len > max_roots) return error.Limit;
    if (child.len == 0) return;
    var it = std.mem.splitScalar(u8, child, 0);
    while (it.next()) |path| {
        try volume.namespaced(path);
        if (!allows(roots, path)) return error.Denied;
    }
}

// Avoid wide integer multiplication helpers in the freestanding module. The hash is
// only a bucket selector. File identity always requires exact byte equality.
const NameContext = struct {
    pub fn hash(_: @This(), name: Bytes) u64 {
        // FNV-1a leaves the top bits, which the map keeps as each slot's fingerprint, nearly
        // equal for paths that differ near the end. murmur3's finalizer spreads every byte
        // over all 64 bits with 64-bit multiplies only.
        var h = std.hash.Fnv1a_64.hash(name);
        h ^= h >> 33;
        h *%= 0xff51afd7ed558ccd;
        h ^= h >> 33;
        h *%= 0xc4ceb9fe1a85ec53;
        return h ^ (h >> 33);
    }

    pub fn eql(_: @This(), a: Bytes, b: Bytes) bool {
        return std.mem.eql(u8, a, b);
    }
};
const Names = std.HashMapUnmanaged(Bytes, u32, NameContext, std.hash_map.default_max_load_percentage);
// Every directory below the root has one entry, keyed by the slice its name owns.
const Metas = std.HashMapUnmanaged(Bytes, Meta, NameContext, std.hash_map.default_max_load_percentage);

pub const Volume = struct {
    /// A manual interpreter rebuilds its frames from earlier replies before it resumes.
    /// The owner installs this hook only under the volume lock, for one interpreter step.
    pub const Trace = struct {
        context: *anyopaque,
        before: *const fn (*anyopaque, Access, Request) Error!?Reply,
        after: *const fn (*anyopaque, Error!Reply) Error!void,
    };

    // Borrowed names outlive removal. Charge them to the owner's name budget.
    const Entry = struct { name: Bytes, slot: u32 };
    // One stat that resolution read, by the slice it asked about. A null stat is a miss.
    const StatHit = struct { path: Bytes, stat: ?Stat };
    // The last backend file the volume read, in buffers it keeps across reads, so a later
    // fetch touches no fresh pages. `context` names the backend that served the bytes, and
    // `valid` says whether they still stand for `path`.
    const Cached = struct {
        context: ?*anyopaque = null,
        path: std.ArrayList(u8) = .empty,
        data: std.ArrayList(u8) = .empty,
        valid: bool = false,
    };

    trace: ?Trace = null,
    space: blocks.Space,
    names: Names = .empty,
    retired: std.ArrayList(Bytes) = .empty,
    files: std.ArrayList(blocks.File) = .empty,
    last: Entry = .{ .name = "", .slot = 0 },
    revision: u32 = 1,
    name_bytes: u32 = 0,
    /// Host backends by guest path, longest path first. The volume owns each path. Versions
    /// of their files come from a checksum of each file's bytes.
    mounts: std.ArrayList(Mount) = .empty,
    /// Whether the in-memory tree serves `root`. A lone backend at `root` replaces it.
    private: bool = true,
    /// The mount the current request reaches. Remote calls read it.
    current: Mount = undefined,
    // A remote path in a reply lasts until the next call, as reply data does.
    remote_path: std.ArrayList(u8) = .empty,
    /// Absolute guest path of the namespace. Only a backend can move it from /work.
    root: Bytes = default_root,
    dirs: Metas = .empty,
    root_meta: Meta = .fresh(mode_directory | 0o755, 0),
    /// The host clock of the latest request that carried one.
    now: i64 = 0,
    /// The current request's operation ID, which lasts until the next request.
    operation: Bytes = "",
    /// Symbolic links in the tree. Paths skip resolution while there are none.
    symlinks: u32 = 0,
    // Resolution writes the source and the destination of one request here.
    resolved: [2][max_path]u8 = undefined,
    // Each hop through a mount's link writes the other buffer, so its input stays readable.
    hops: [2][max_path]u8 = undefined,
    // The stat that resolution read for the path it returned, which the next stat of the same
    // slice takes once instead of asking the backend again.
    stat_hit: [2]?StatHit = .{ null, null },
    /// The whole backend file the last read fetched, which the reads after it at later
    /// offsets take instead of asking the backend again. A read from offset 0 fetches again,
    /// so each new reader sees the backend's current bytes. A change to the path or above it,
    /// or a stat of another size, drops the copy.
    cached: Cached = .{},
    /// The names in byte order, borrowed from `names`, so a listing reads only the names
    /// that share its directory's prefix instead of every name.
    sorted: std.ArrayList(Bytes) = .empty,
    /// Counts changes to `names`. `sorted` is current while `sorted_at` equals it.
    changes: u64 = 0,
    sorted_at: u64 = std.math.maxInt(u64),
    /// The count at the last listing. A second listing with no change between sorts.
    listed_at: u64 = std.math.maxInt(u64),

    pub fn init(gpa: Allocator) Volume {
        return .{ .space = .{ .gpa = gpa } };
    }

    /// An empty volume on the heap, for a caller that reaches volumes only by pointer, as a
    /// split core's shell does (src/files/split.zig).
    pub fn create(gpa: Allocator) Allocator.Error!*Volume {
        const self = try gpa.create(Volume);
        self.* = .init(gpa);
        assert(self.root.len > 0);
        return self;
    }

    /// Frees a volume from `create`.
    pub fn destroy(self: *Volume) void {
        const gpa = self.space.gpa;
        self.deinit();
        gpa.destroy(self);
    }

    /// Installs `trace`, or removes the hook for null. The volume copies it.
    pub fn setTrace(self: *Volume, trace: ?*const Trace) void {
        assert(trace == null or self.trace == null);
        self.trace = if (trace) |t| t.* else null;
    }

    /// The clock of the latest request that set one, in nanoseconds since the Unix epoch.
    pub fn currentTime(self: *const Volume) i64 {
        assert(self.root.len > 0);
        return self.now;
    }

    /// The canonical path the volume's root stands for.
    pub fn rootPath(self: *const Volume) Bytes {
        assert(self.root.len > 0);
        assert(self.root[0] == '/');
        return self.root;
    }

    pub fn deinit(self: *Volume) void {
        const gpa = self.space.gpa;
        var it = self.names.keyIterator();
        while (it.next()) |path| gpa.free(path.*);
        for (self.retired.items) |name| gpa.free(name);
        self.retired.deinit(gpa);
        self.names.deinit(gpa);
        self.sorted.deinit(gpa);
        self.dirs.deinit(gpa);
        for (self.files.items) |*file| file.blocks.deinit(gpa);
        self.files.deinit(gpa);
        self.remote_path.deinit(gpa);
        self.cached.path.deinit(gpa);
        if (self.cached.data.capacity > 0)
            gpa.rawFree(self.cached.data.allocatedSlice(), .@"1", @returnAddress());
        for (self.mounts.items) |m| gpa.free(m.path);
        self.mounts.deinit(gpa);
        if (self.root.ptr != default_root.ptr) gpa.free(self.root);
        self.space.deinit();
    }

    /// Replace the tree with `backend` at `path`, a canonical absolute path other than `/`.
    /// Call before the first operation. The private tree always lives at /work.
    pub fn setRoot(self: *Volume, path: Bytes, backend: Backend) Error!void {
        assert(self.mounts.items.len == 0);
        try self.mount(path, backend);
        errdefer self.space.gpa.free(self.mounts.pop().?.path);
        const copy = try self.space.gpa.dupe(u8, path);
        if (self.root.ptr != default_root.ptr) self.space.gpa.free(self.root);
        self.root = copy;
        self.private = false;
        assert(self.mounts.items.len == 1);
    }

    /// Show `backend` at `path`, a canonical absolute path other than `/`, beside the tree.
    /// Call before the first operation. Two mounts never share a path.
    pub fn mount(self: *Volume, path: Bytes, backend: Backend) Error!void {
        if (path.len < 2 or path.len > max_path or path[0] != '/') return error.InvalidPath;
        if (std.mem.findAny(u8, path, "\x00\\") != null) return error.InvalidPath;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                return error.InvalidPath;
        }
        if (backend.write == null or backend.mkdir == null or backend.remove == null or
            backend.rename == null) return error.Unsupported;
        if (self.mounts.items.len == max_mounts) return error.Limit;
        // Longest first, so the first mount that covers a path is its longest match.
        var at: u32 = 0;
        for (self.mounts.items) |m| {
            if (std.mem.eql(u8, m.path, path)) return error.Exists;
            if (m.path.len >= path.len) at += 1;
        }
        const copy = try self.space.gpa.dupe(u8, path);
        errdefer self.space.gpa.free(copy);
        try self.mounts.insert(self.space.gpa, at, .{ .path = copy, .backend = backend });
        assert(self.mounts.items.len <= max_mounts);
    }

    fn isDir(self: *const Volume, path: Bytes) bool {
        return std.mem.eql(u8, path, self.root) or self.names.get(path) == directory;
    }

    fn reserveName(self: *Volume, path: Bytes) Error![]u8 {
        if (self.names.count() >= max_entries or path.len > (4 << 20) - self.name_bytes)
            return error.Limit;
        try self.names.ensureUnusedCapacity(self.space.gpa, 1);
        return self.space.gpa.dupe(u8, path);
    }

    // The owner drops the entire tree on a failed seed.
    fn seedParents(self: *Volume, path: Bytes) Error!void {
        var at: u32 = @intCast(self.root.len + 1);
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const parent = path[0..i];
            at = @intCast(i + 1);
            if (self.isDir(parent)) continue;
            if (self.names.contains(parent)) return error.InvalidPath;
            try self.addDirectory(parent);
        }
    }

    // Count a new directory in its parent's links and stamp both.
    fn addDirectory(self: *Volume, path: Bytes) Error!void {
        try self.dirs.ensureUnusedCapacity(self.space.gpa, 1);
        const name = try self.reserveName(path);
        self.changes += 1;
        self.names.putAssumeCapacityNoClobber(name, directory);
        self.dirs.putAssumeCapacityNoClobber(name, .fresh(mode_directory | 0o755, self.now));
        self.name_bytes += @intCast(name.len);
        const parent = self.dirMeta(name[0..std.mem.findScalarLast(u8, name, '/').?]);
        parent.nlink += 1;
        parent.mtime = self.now;
        parent.ctime = self.now;
    }

    fn dropDirectory(self: *Volume, path: Bytes) void {
        self.changes += 1;
        const removed = self.names.fetchRemove(path).?;
        assert(removed.value == directory);
        const meta = self.dirs.fetchRemove(path).?;
        assert(meta.value.nlink == 2);
        self.dirMeta(path[0..std.mem.findScalarLast(u8, path, '/').?]).nlink -= 1;
        self.name_bytes -= @intCast(path.len);
        self.space.gpa.free(removed.key);
    }

    /// The metadata of an existing directory, which the volume owns.
    fn dirMeta(self: *Volume, path: Bytes) *Meta {
        if (path.len == self.root.len) return &self.root_meta;
        const meta = self.dirs.getPtr(path).?;
        assert(meta.mode & mode_type == mode_directory);
        return meta;
    }

    fn metaOf(self: *Volume, name: Bytes, slot: u32) *Meta {
        if (slot == directory) return self.dirMeta(name);
        assert(slot < self.files.items.len);
        return &self.files.items[slot].meta;
    }

    // A new or removed name changes its parent directory.
    fn touchParent(self: *Volume, path: Bytes) void {
        const at = std.mem.findScalarLast(u8, path, '/') orelse return;
        const parent = path[0..at];
        if (!self.isDir(parent)) return;
        const meta = self.dirMeta(parent);
        meta.mtime = self.now;
        meta.ctime = self.now;
    }

    // A read observes the literal path and the target. A write changes the target through it.
    fn readsPath(op: Operation) bool {
        return switch (op) {
            .read, .text, .stat, .list, .glob, .copy, .lstat, .readlink => true,
            .edit, .all, .replace, .rename, .link => true,
            else => false,
        };
    }

    fn writesPath(op: Operation) bool {
        return switch (op) {
            .read, .text, .stat, .list, .glob, .copy, .lstat, .readlink => false,
            else => true,
        };
    }

    // These operations act on a final link itself, never on its target. A utimes request
    // with `whole` sets the times of the link, as lutimes(3) and `touch -h` do.
    fn followsLast(r: Request) bool {
        return switch (r.op) {
            .lstat, .readlink, .remove, .rename, .symlink, .link, .mkdir => false,
            .utimes => !r.whole,
            else => true,
        };
    }

    // Both the literal path and its target must pass the grants, so a link never widens one.
    fn follow(self: *Volume, access: Access, r: Request, path: Bytes) Error!Bytes {
        assert(self.symlinks > 0);
        assert(self.private);
        try canonical(self.root, path);
        if (readsPath(r.op) and !allows(access.read, path)) return error.Denied;
        if (writesPath(r.op) and !allows(access.write, path)) return error.Denied;
        return self.resolve(path, followsLast(r), &self.resolved[0]);
    }

    /// Follow every symbolic link in `path`, and its last component only when `last` is set.
    /// The result lives in `out` and may leave the root, which `canonical` then refuses.
    fn resolve(self: *Volume, path: Bytes, last: bool, out: *[max_path]u8) Error!Bytes {
        assert(path.len > 0);
        assert(path[0] == '/');
        var pending: [max_path]u8 = undefined;
        var rest: Bytes = path[1..];
        var len: u32 = 0;
        var hops: u32 = 0;
        // Each pass consumes one component or replaces one of at most `max_hops` links.
        while (rest.len != 0) {
            const cut = std.mem.findScalar(u8, rest, '/') orelse rest.len;
            const part = rest[0..cut];
            rest = rest[@min(cut + 1, rest.len)..];
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                len = @intCast(std.mem.findScalarLast(u8, out[0..len], '/') orelse 0);
                continue;
            }
            if (len + 1 + part.len > max_path) return error.Limit;
            out[len] = '/';
            @memcpy(out[len + 1 ..][0..part.len], part);
            const end: u32 = @intCast(len + 1 + part.len);
            const slot = self.names.get(out[0..end]) orelse directory;
            const link = slot != directory and self.files.items[slot].meta.isLink();
            if (!link or (rest.len == 0 and !last)) {
                len = end;
                continue;
            }
            hops += 1;
            if (hops > max_hops) return error.Loop;
            const file = &self.files.items[slot];
            const target = try file.range(&self.space, 0, file.size(), .borrow);
            if (target.len == 0) return error.NotFound;
            const tail: u32 = if (rest.len == 0) 0 else @intCast(rest.len + 1);
            if (target.len + tail > max_path) return error.Limit;
            if (tail != 0) {
                @memmove(pending[target.len + 1 ..][0..rest.len], rest);
                pending[target.len] = '/';
            }
            @memcpy(pending[0..target.len], target);
            rest = pending[0 .. target.len + tail];
            if (target[0] == '/') len = 0;
        }
        assert(len <= max_path);
        if (len == 0) {
            out[0] = '/';
            return out[0..1];
        }
        return out[0..len];
    }

    fn missing(self: *const Volume, path: Bytes) Error {
        var at: u32 = @intCast(self.root.len + 1);
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const slot = self.names.get(path[0..i]) orelse return error.NotFound;
            if (slot != directory) return error.NotDirectory;
            at = @intCast(i + 1);
        }
        return error.NotFound;
    }

    /// Refuses `op` on the canonical absolute `path` as the tree's grants refuse it, before
    /// any lookup. A static inspection of a script reports the same verdict.
    pub fn permits(self: *const Volume, access: Access, op: Operation, path: Bytes) Error!void {
        assert(self.root.len > 0);
        assert(self.root[0] == '/');
        try canonical(self.root, path);
        // A rename or a hard link can expose bytes under a different read grant.
        if (readsPath(op) and !allows(access.read, path)) return error.Denied;
        if (writesPath(op) and !allows(access.write, path)) return error.Denied;
    }

    fn namespace(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        if (r.op == .mkdtemp) return self.temporary(access, path);
        try self.permits(access, r.op, path);
        if (r.op == .glob) {
            if (path.len == self.root.len) return .{};
            return self.enumerate(access, r, path);
        }
        if (r.op == .list) {
            if (!self.isDir(path)) {
                if (self.names.contains(path)) return error.NotDirectory;
                return self.missing(path);
            }
            return self.enumerate(access, r, path);
        }
        if (r.op == .stat or r.op == .lstat or r.op == .readlink) {
            if (path.len == self.root.len) {
                if (r.op == .readlink) return error.InvalidPath;
                return .{ .path = self.root, .whole = true, .meta = self.root_meta };
            }
            const e = self.names.getEntry(path) orelse return self.missing(path);
            const name = e.key_ptr.*;
            const slot = e.value_ptr.*;
            const meta = self.metaOf(name, slot).*;
            if (r.op == .readlink) {
                if (!meta.isLink()) return error.InvalidPath;
                const file = &self.files.items[slot];
                return .{ .data = try file.range(&self.space, 0, file.size(), r.output) };
            }
            if (slot == directory) return .{ .path = name, .whole = true, .meta = meta };
            const file = self.files.items[slot];
            return .{ .path = name, .count = file.size(), .revision = file.revision, .meta = meta };
        }
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        if (r.op == .mkdir) return self.makeDirectory(access, path, r.whole);
        if (r.op == .chmod or r.op == .chown or r.op == .utimes) return self.setMeta(r, path);
        if (path.len == self.root.len) return error.Denied;
        if (r.op == .symlink) return self.makeSymlink(r, path);
        if (r.op == .link) return self.hardLink(access, r, path);
        if (r.op != .copy and (std.mem.eql(u8, path, access.anchor) or below(path, access.anchor)))
            return error.Denied;
        return self.transfer(access, r, path);
    }

    fn temporary(self: *Volume, access: Access, prefix: Bytes) Error!Reply {
        if (prefix.len > max_path - 6 or self.revision == std.math.maxInt(u32))
            return error.Limit;
        var buf: [max_path]u8 = undefined;
        const path = buf[0 .. prefix.len + 6];
        @memcpy(path[0..prefix.len], prefix);
        // A private namespace needs uniqueness, not host randomness.
        for (0..self.names.count() + 1) |i| {
            var n = self.revision +% @as(u32, @intCast(i));
            for (path[prefix.len..]) |*byte| {
                byte.* = "0123456789abcdefghijklmnopqrstuvwxyz"[n % 36];
                n /= 36;
            }
            try canonical(self.root, path);
            if (!allows(access.write, path)) return error.Denied;
            if (!self.names.contains(path)) return self.makeDirectory(access, path, false);
        }
        return error.Limit;
    }

    fn makeDirectory(self: *Volume, access: Access, path: Bytes, recursive: bool) Error!Reply {
        if (self.isDir(path)) {
            if (recursive) return .{};
            return error.Exists;
        }
        if (self.names.contains(path)) return error.Exists;
        var first = path.len;
        while (first > self.root.len) {
            const parent = path[0..std.mem.findScalarLast(u8, path[0..first], '/').?];
            if (self.isDir(parent)) break;
            if (!recursive) return self.missing(path);
            if (!allows(access.write, parent)) return error.Denied;
            if (self.names.contains(parent)) return error.NotDirectory;
            first = parent.len;
        }
        var at = first;
        errdefer while (at > first) {
            at = std.mem.findScalarLast(u8, path[0..at], '/').?;
            self.dropDirectory(path[0..at]);
        };
        while (true) {
            try self.addDirectory(path[0..at]);
            if (at == path.len) {
                self.revision += 1;
                return .{ .path = self.names.getKey(path).?, .revision = self.revision };
            }
            at = std.mem.findScalarPos(u8, path, at + 1, '/') orelse path.len;
        }
    }

    fn setMeta(self: *Volume, r: Request, path: Bytes) Error!Reply {
        assert(r.op == .chmod or r.op == .chown or r.op == .utimes);
        var name = self.root;
        var slot: u32 = directory;
        if (path.len != self.root.len) {
            const e = self.names.getEntry(path) orelse return self.missing(path);
            name = e.key_ptr.*;
            slot = e.value_ptr.*;
        }
        const meta = self.metaOf(name, slot);
        switch (r.op) {
            .chmod => {
                const fifo = r.whole and r.start & mode_type == mode_fifo and
                    meta.mode & mode_type == mode_file;
                const kind = if (fifo) mode_fifo else meta.mode & mode_type;
                meta.mode = kind | (r.start & 0o7777);
            },
            .chown => {
                meta.uid = r.start;
                meta.gid = r.end;
            },
            else => {
                meta.atime = r.atime;
                meta.mtime = r.mtime;
            },
        }
        // Metadata changes publish a volume revision but keep every file observation valid.
        meta.ctime = self.now;
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
    }

    fn makeSymlink(self: *Volume, r: Request, path: Bytes) Error!Reply {
        assert(r.op == .symlink);
        if (self.names.contains(path)) return error.Exists;
        if (r.a.len == 0 or r.a.len > max_path) return error.InvalidPath;
        if (std.mem.findScalar(u8, r.a, 0) != null) return error.InvalidPath;
        const name = try self.insert(path, .{ .bytes = r.a });
        const file = &self.files.items[self.names.get(name).?];
        file.meta = .fresh(mode_link | 0o777, self.now);
        self.symlinks += 1;
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
    }

    fn hardLink(self: *Volume, access: Access, r: Request, source: Bytes) Error!Reply {
        assert(r.op == .link);
        const slot = self.names.get(source) orelse return self.missing(source);
        if (slot == directory) return error.IsDirectory;
        if (r.a.len == 0) return error.InvalidPath;
        var buf: [max_path]u8 = undefined;
        var dest = if (r.a[0] == '/') r.a else try join(&buf, access.cwd, r.a);
        try canonical(self.root, dest);
        if (!allows(access.write, dest)) return error.Denied;
        if (self.symlinks > 0) dest = try self.resolve(dest, false, &self.resolved[1]);
        try canonical(self.root, dest);
        if (!allows(access.write, dest) or dest.len == self.root.len) return error.Denied;
        if (self.names.contains(dest)) return error.Exists;
        if (!self.isDir(dest[0..std.mem.findScalarLast(u8, dest, '/').?]))
            return self.missing(dest);
        const name = try self.reserveName(dest);
        self.changes += 1;
        self.names.putAssumeCapacityNoClobber(name, slot);
        self.name_bytes += @intCast(name.len);
        const meta = &self.files.items[slot].meta;
        meta.nlink += 1;
        meta.ctime = self.now;
        self.touchParent(name);
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
    }

    fn enumerate(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        const base = if (r.op == .list) path else if (r.path[0] == '/') self.root else access.cwd;
        const gpa = self.space.gpa;
        var found: std.ArrayList(Bytes) = .empty;
        defer found.deinit(gpa);
        // A listing's names with their kinds, which `joinNames` sorts and writes.
        var listed: std.ArrayList(Listed) = .empty;
        defer listed.deinit(gpa);
        var len: u32 = 0;
        var fuel: u32 = 32 << 20;
        const keys = if (r.op == .list) try self.sortedNames() else null;
        // Names below `base` start with `base/`, so they fill the run of sorted names from
        // `base/` up to `base0`, as '0' follows '/'. Every name in the run is below `base`.
        const root = base.len == 1;
        var next: u32 = if (keys) |k| (if (root) 0 else joinedBound(k, base, '/')) else 0;
        const stop: u32 = if (keys) |k| (if (root) @intCast(k.len) else joinedBound(k, base, '0')) else 0;
        assert(next <= stop);
        var it = self.names.keyIterator();
        for (0..self.names.count() + 1) |_| {
            const key: Bytes = if (keys) |k| blk: {
                if (next == stop) break;
                next += 1;
                break :blk k[next - 1];
            } else (it.next() orelse break).*;
            if ((keys == null or root) and !below(base, key)) continue;
            assert(key.len > base.len);
            assert(key[if (root) 0 else base.len] == '/');
            const relative = key[base.len + 1 ..];
            if (r.op == .list) {
                if (std.mem.findScalar(u8, relative, '/') != null) continue;
            } else {
                if (!allows(access.read, key)) continue;
                if (!try glob(path[base.len + 1 ..], relative, &fuel)) continue;
            }
            if (found.items.len != 0) len += 1;
            len += @intCast(relative.len);
            try found.append(gpa, relative);
            // Only a typed listing writes kinds, so an untyped one skips the lookup per name.
            if (r.op == .list)
                try listed.append(gpa, .{ .name = relative, .kind = if (r.whole) self.kindOf(key) else 0 });
        }
        if (r.op == .list) {
            const known = found.items.len;
            try self.childNames(gpa, path, &found);
            for (found.items[known..]) |name|
                try listed.append(gpa, .{ .name = name, .kind = 'd' });
            // Children of one sorted run are already in byte order, so only a mount's name or
            // an unsorted scan needs the sort.
            const sorted = keys != null and found.items.len == known;
            return self.joinNames(listed.items, .{ .typed = r.whole, .sorted = sorted }, r.output);
        }
        if (len == 0) return .{};
        const dest = switch (r.output) {
            .buffer => |buf| if (len <= buf.len) buf[0..len] else return error.Limit,
            .reserve => |res| (res.allocate(res.context, len) orelse return error.OutOfMemory)[0..len],
            .borrow, .runs => blk: {
                try self.space.scratch.resize(gpa, len);
                break :blk self.space.scratch.items;
            },
        };
        std.sort.heap(Bytes, found.items, {}, less);
        var at: u32 = 0;
        for (found.items) |name| {
            if (at != 0) {
                dest[at] = 0;
                at += 1;
            }
            @memcpy(dest[at..][0..name.len], name);
            at += @intCast(name.len);
        }
        assert(at == len);
        if (r.output == .runs) return .{ .data = try r.output.runs.only(dest), .count = @intCast(found.items.len) };
        return .{ .data = dest, .count = @intCast(found.items.len) };
    }

    /// The sorted names when a listing has run since the last change, or null before. A
    /// script that changes a name between listings keeps the scan, which costs less than a
    /// sort per listing.
    /// The names directly below one directory, with their slots.
    pub const Children = struct {
        base: Bytes,
        names: *const Names,
        keys: ?[]const Bytes,
        at: u32 = 0,
        it: Names.Iterator,

        /// The next child's name below `base` and its slot. With fresh sorted names the
        /// children come in byte order, and a binary search skips each child's subtree.
        pub fn next(c: *Children) ?Entry {
            const base = c.base;
            for (0..max_entries + 1) |_| {
                const key, const slot = if (c.keys) |keys| blk: {
                    if (c.at >= keys.len or !std.mem.startsWith(u8, keys[c.at], base))
                        return null;
                    c.at += 1;
                    break :blk .{ keys[c.at - 1], @as(u32, 0) };
                } else blk: {
                    const e = c.it.next() orelse return null;
                    break :blk .{ e.key_ptr.*, e.value_ptr.* };
                };
                if (!below(base, key)) continue;
                const name = key[base.len + 1 ..];
                const slash = std.mem.findScalar(u8, name, '/') orelse {
                    if (c.keys == null) return .{ .name = name, .slot = slot };
                    return .{ .name = name, .slot = c.names.get(key).? };
                };
                // The names below one child form one run of the sorted names.
                if (c.keys) |keys| c.at = pastSubtree(keys, c.at, key[0 .. base.len + 1 + slash]);
            }
            unreachable;
        }
    };

    /// Iterates the names directly below `base`. A change to the volume ends the iteration's
    /// validity.
    pub fn children(self: *Volume, base: Bytes) Error!Children {
        assert(base.len > 1);
        assert(base[0] == '/');
        const keys = try self.sortedNames();
        const start = if (keys) |k| joinedBound(k, base, '/') else 0;
        return .{
            .base = base,
            .names = &self.names,
            .keys = keys,
            .at = start,
            .it = self.names.iterator(),
        };
    }

    fn sortedNames(self: *Volume) Error!?[]const Bytes {
        if (self.sorted_at == self.changes) return self.sorted.items;
        if (self.listed_at != self.changes) {
            self.listed_at = self.changes;
            return null;
        }
        const gpa = self.space.gpa;
        self.sorted.clearRetainingCapacity();
        try self.sorted.ensureTotalCapacity(gpa, self.names.count());
        var it = self.names.keyIterator();
        while (it.next()) |key| self.sorted.appendAssumeCapacity(key.*);
        std.sort.pdq(Bytes, self.sorted.items, {}, less);
        self.sorted_at = self.changes;
        return self.sorted.items;
    }

    fn hasChildren(self: *Volume, path: Bytes) bool {
        var it = self.names.keyIterator();
        while (it.next()) |name| if (below(path, name.*)) return true;
        return false;
    }

    fn transfer(self: *Volume, access: Access, r: Request, source: Bytes) Error!Reply {
        var buf: [max_path]u8 = undefined;
        const dest: Bytes = if (r.op == .remove) "" else blk: {
            if (r.a.len == 0) return error.InvalidPath;
            const path = if (r.a[0] == '/') r.a else try join(&buf, access.cwd, r.a);
            try canonical(self.root, path);
            if (!allows(access.write, path) or path.len == self.root.len) return error.Denied;
            if (self.symlinks == 0) break :blk path;
            // A copy writes through a final link. A rename replaces the link itself.
            const target = try self.resolve(path, r.op == .copy, &self.resolved[1]);
            try canonical(self.root, target);
            if (!allows(access.write, target) or target.len == self.root.len) return error.Denied;
            break :blk target;
        };
        const slot = self.names.get(source) orelse {
            const err = self.missing(source);
            if (r.op == .remove and r.start & 1 != 0 and err == error.NotFound) return .{};
            return err;
        };
        const dir = slot == directory;
        if (r.op == .remove and !dir) {
            if (r.start & 4 != 0) return error.NotDirectory;
            return self.unlink(source, slot);
        }
        if (r.op == .remove) {
            if (dir and r.start & 2 != 0) return error.IsDirectory;
            if (dir and !r.whole) {
                if (r.start & 4 == 0) return error.IsDirectory;
                if (self.hasChildren(source)) return error.NotEmpty;
            }
            if (!self.hasChildren(source)) return self.unlinkDirectory(source);
        } else {
            if (r.op == .copy and dir and (!r.whole or r.start & 2 == 0))
                return error.IsDirectory;
            if (std.mem.eql(u8, source, dest)) {
                if (r.op == .rename) return .{};
                return error.Exists;
            }
            if (below(source, dest) or below(dest, source)) return error.InvalidPath;
            if (!self.isDir(dest[0..std.mem.findScalarLast(u8, dest, '/').?]))
                return self.missing(dest);
            if (r.op == .rename and self.isDir(dest) and dir and self.hasChildren(dest))
                return error.NotEmpty;
        }
        return self.stageTree(r, source, dest);
    }

    // Removes one name of a file in place, where `stageTree` would copy every name. The last
    // name frees the file's pages, and the last slot moves into its place, so `files` stays
    // dense. Each step after the reservation cannot fail.
    fn unlink(self: *Volume, source: Bytes, slot: u32) Error!Reply {
        assert(slot != directory);
        assert(slot < self.files.items.len);
        try self.retired.ensureUnusedCapacity(self.space.gpa, 1);
        errdefer comptime unreachable;
        const removed = self.names.fetchRemove(source).?;
        self.retired.appendAssumeCapacity(removed.key);
        const file = &self.files.items[slot];
        if (file.meta.nlink > 1) {
            file.meta.nlink -= 1;
        } else {
            self.symlinks -= @intFromBool(file.meta.isLink());
            file.discard(&self.space);
            const last: u32 = @intCast(self.files.items.len - 1);
            if (slot != last) {
                file.* = self.files.items[last];
                var values = self.names.valueIterator();
                while (values.next()) |value| {
                    if (value.* == last) value.* = slot;
                }
            }
            self.files.items.len = last;
        }
        self.revision += 1;
        self.changes += 1;
        self.last = .{ .name = "", .slot = 0 };
        self.touchParent(removed.key);
        assert(self.files.items.len <= self.names.count());
        assert(self.space.live <= blocks.max_pages);
        return .{ .revision = self.revision };
    }

    // Removes one empty directory in place, as `unlink` removes a file.
    fn unlinkDirectory(self: *Volume, source: Bytes) Error!Reply {
        assert(source.len > self.root.len);
        assert(self.names.get(source).? == directory);
        try self.retired.ensureUnusedCapacity(self.space.gpa, 1);
        errdefer comptime unreachable;
        const removed = self.names.fetchRemove(source).?;
        self.retired.appendAssumeCapacity(removed.key);
        const gone = self.dirs.remove(removed.key);
        assert(gone);
        const parent = removed.key[0..std.mem.findScalarLast(u8, removed.key, '/').?];
        self.dirMeta(parent).nlink -= 1;
        self.revision += 1;
        self.changes += 1;
        self.last = .{ .name = "", .slot = 0 };
        self.touchParent(removed.key);
        return .{ .revision = self.revision };
    }

    // Mark copied slots in the private table until their pages exist. A rename
    // transfers the old slot instead. Neither operation mutates the live table.
    const copied = max_entries;

    fn stageTree(self: *Volume, r: Request, source: Bytes, dest: Bytes) Error!Reply {
        const gpa = self.space.gpa;
        var next = try self.names.clone(gpa);
        errdefer {
            var keys = next.keyIterator();
            while (keys.next()) |key| if (!self.names.contains(key.*)) gpa.free(key.*);
            next.deinit(gpa);
        }
        var dirs = try self.dirs.clone(gpa);
        errdefer dirs.deinit(gpa);
        var bytes = self.name_bytes;
        var retired: u32 = 0;
        var credit: u32 = 0;
        var buf: [max_path]u8 = undefined;
        var it = self.names.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.eql(u8, source, name) and !below(source, name)) continue;
            const slot = entry.value_ptr.*;
            if (r.op != .copy) {
                const removed = next.remove(name);
                assert(removed);
                if (slot == directory) {
                    const gone = dirs.remove(name);
                    assert(gone);
                }
                retired += 1;
            }
            if (r.op == .remove) continue;
            const suffix = name[source.len..];
            if (suffix.len > max_path - dest.len) return error.Limit;
            const target = buf[0 .. dest.len + suffix.len];
            @memcpy(target[0..dest.len], dest);
            @memcpy(target[dest.len..], suffix);
            const value = if (r.op == .copy and slot != directory) slot + copied else slot;
            const key = if (next.getEntry(target)) |existing| found: {
                const old = existing.value_ptr.*;
                if (r.op == .copy and r.start & 1 != 0) return error.Exists;
                if (old == directory and slot != directory) return error.IsDirectory;
                if (old != directory and slot == directory) return error.NotDirectory;
                // Pages of a file with another name stay live.
                if (old != directory and self.files.items[old].meta.nlink == 1)
                    credit += @intCast(self.files.items[old].live().len);
                existing.value_ptr.* = value;
                break :found existing.key_ptr.*;
            } else added: {
                if (next.count() >= max_entries or target.len > (4 << 20) - bytes)
                    return error.Limit;
                try next.ensureUnusedCapacity(gpa, 1);
                const copy = try gpa.dupe(u8, target);
                next.putAssumeCapacityNoClobber(copy, value);
                bytes += @intCast(target.len);
                break :added copy;
            };
            if (slot == directory) {
                const meta = self.dirs.get(name).?;
                // A copy is a new entry with the source's permissions and ownership.
                var moved = if (r.op == .copy) Meta.fresh(meta.mode, self.now) else meta;
                moved.uid = meta.uid;
                moved.gid = meta.gid;
                try dirs.put(gpa, key, moved);
            }
        }
        try self.retired.ensureUnusedCapacity(gpa, retired);
        try self.publish(next, dirs, credit);
        self.name_bytes = bytes;
        if (r.op != .copy) self.touchParent(source);
        if (r.op != .remove) self.touchParent(dest);
        return .{ .revision = self.revision };
    }

    fn publish(self: *Volume, next: Names, dirs: Metas, credit: u32) Error!void {
        const gpa = self.space.gpa;
        // Hard links share a slot, so each old slot moves once.
        const moved = try gpa.alloc(u32, self.files.items.len);
        defer gpa.free(moved);
        @memset(moved, directory);
        var files: std.ArrayList(blocks.File) = .empty;
        try files.ensureTotalCapacity(gpa, next.count());
        // Replaced pages count against the old tree, not the new one.
        self.space.live -= credit;
        errdefer {
            for (files.items) |*file| file.discard(&self.space);
            files.deinit(gpa);
            self.space.live += credit;
        }
        var it = next.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot == directory or slot < copied) continue;
            const src = self.files.items[slot - copied];
            entry.value_ptr.* = @intCast(files.items.len + copied);
            const file = files.addOneAssumeCapacity();
            var meta = Meta.fresh(src.meta.mode, self.now);
            meta.uid = src.meta.uid;
            meta.gid = src.meta.gid;
            file.* = .{ .revision = self.revision + 1, .meta = meta };
            for (0..src.live().len) |i| try file.restorePiece(&self.space, src.bytes(@intCast(i)));
        }
        self.space.live += credit;
        self.revision += 1;
        it = next.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot == directory) continue;
            if (slot >= copied) {
                entry.value_ptr.* -= copied;
                continue;
            }
            const renamed = self.names.get(entry.key_ptr.*) != slot;
            if (moved[slot] == directory) {
                const file = &self.files.items[slot];
                moved[slot] = @intCast(files.items.len);
                files.appendAssumeCapacity(file.*);
                file.* = .{};
            }
            if (renamed) files.items[moved[slot]].revision = self.revision;
            entry.value_ptr.* = moved[slot];
        }
        for (self.files.items) |*file| file.discard(&self.space);
        self.files.deinit(gpa);
        self.files = files;
        var keys = self.names.keyIterator();
        while (keys.next()) |key| {
            if (!next.contains(key.*)) self.retired.appendAssumeCapacity(key.*);
        }
        self.names.deinit(gpa);
        self.names = next;
        self.changes += 1;
        self.dirs.deinit(gpa);
        self.dirs = dirs;
        self.last = .{ .name = "", .slot = 0 };
        self.countLinks();
        assert(self.space.live <= blocks.max_pages);
    }

    // Recount names per file, subdirectories per directory and symbolic links after a tree
    // operation, which can add or drop any number of each.
    pub fn countLinks(self: *Volume) void {
        for (self.files.items) |*file| file.meta.nlink = 0;
        var values = self.dirs.valueIterator();
        while (values.next()) |meta| meta.nlink = 2;
        self.root_meta.nlink = 2;
        var it = self.names.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot != directory) {
                self.files.items[slot].meta.nlink += 1;
                continue;
            }
            const name = entry.key_ptr.*;
            self.dirMeta(name[0..std.mem.findScalarLast(u8, name, '/').?]).nlink += 1;
        }
        self.symlinks = 0;
        for (self.files.items) |file| {
            assert(file.meta.nlink > 0);
            self.symlinks += @intFromBool(file.meta.isLink());
        }
    }

    fn insert(self: *Volume, path: Bytes, input: blocks.Input) Error!Bytes {
        const gpa = self.space.gpa;
        const parent = path[0..std.mem.findScalarLast(u8, path, '/').?];
        if (!self.isDir(parent)) return self.missing(path);
        const name = try self.reserveName(path);
        errdefer gpa.free(name);
        try self.files.ensureUnusedCapacity(gpa, 1);
        var file: blocks.File = .{
            .revision = self.revision + 1,
            .meta = .fresh(mode_file | 0o644, self.now),
        };
        errdefer file.blocks.deinit(gpa);
        try file.overwrite(&self.space, input);
        self.changes += 1;
        self.names.putAssumeCapacityNoClobber(name, @intCast(self.files.items.len));
        self.name_bytes += @intCast(name.len);
        self.files.appendAssumeCapacity(file);
        self.touchParent(name);
        assert(self.files.items.len <= self.names.count());
        return name;
    }

    fn join(buf: *[max_path]u8, cwd: Bytes, path: Bytes) Error!Bytes {
        if (path.len >= max_path or cwd.len >= max_path - path.len) return error.Limit;
        // The root joins without a second separator.
        const base = if (cwd.len == 1) cwd[0..0] else cwd;
        const len = base.len + 1 + path.len;
        @memcpy(buf[0..base.len], base);
        buf[base.len] = '/';
        @memcpy(buf[base.len + 1 .. len], path);
        assert(len <= max_path);
        return buf[0..len];
    }

    /// Reply data lasts until the next call. Names remain valid until volume teardown.
    pub fn apply(self: *Volume, access: Access, r: Request) Error!Reply {
        if (self.trace) |t| if (try t.before(t.context, access, r)) |reply| return reply;
        const result = self.applyOnce(access, r);
        if (self.trace) |t| try t.after(t.context, result);
        const reply = result catch |err| {
            self.attempted(err == error.Pending);
            return err;
        };
        self.attempted(false);
        return reply;
    }

    fn attempted(self: *Volume, pending: bool) void {
        for (self.mounts.items) |m| {
            if (m.backend.attempt) |hook| hook(m.backend.context, pending);
        }
    }

    fn applyOnce(self: *Volume, access: Access, r: Request) Error!Reply {
        if (r.time) |time| self.now = time;
        self.operation = r.operation;
        // A simulation's root may fail a call before it changes anything, as a disk that
        // fails a write or a mode that changed meanwhile would (tests/sim/shell.zig).
        if (comptime @hasDecl(@import("root"), "volume_fault")) {
            if (@import("root").volume_fault.hit(r.op)) |err| return err;
        }
        if (r.op == .scope) {
            try subset(self, access.read, r.a);
            try subset(self, access.write, r.b);
            try self.namespaced(r.path);
            if (!std.mem.eql(u8, access.cwd, r.path) and
                !allows(access.read, r.path) and !allows(access.write, r.path)) return error.Denied;
            if (!try self.directoryAt(r.path)) return error.NotFound;
            return .{};
        }
        const cwd = access.cwd;
        if (r.path.len == 0) return error.InvalidPath;
        const here = r.op == .list or r.op == .stat or r.op == .lstat;
        if (here and std.mem.eql(u8, r.path, ".")) {
            if (self.mounts.items.len == 0) return self.namespace(access, r, cwd);
            switch (self.targetOf(cwd)) {
                .tree => return self.namespace(access, r, cwd),
                .virtual => return self.virtualPath(access, r, cwd),
                .mount => |m| {
                    self.current = m;
                    return self.remoteNamespace(access, r, cwd);
                },
            }
        }
        const relative = r.path[0] != '/';
        if (relative) {
            if (r.op == .edit or r.op == .all or r.op == .replace or r.op == .seed)
                return error.InvalidPath;
            if (r.path.len >= max_path or cwd.len >= max_path - r.path.len) return error.Limit;
        }
        // Safe builds fill the whole scratch buffer. Skip it when the path already exists.
        if (std.debug.runtime_safety) {
            if (!relative) return self.applyPath(access, r, r.path);
            const last = self.last.name;
            if (last.len == cwd.len + 1 + r.path.len and last[cwd.len] == '/' and
                std.mem.startsWith(u8, last, cwd) and std.mem.eql(u8, last[cwd.len + 1 ..], r.path))
                return self.applyPath(access, r, last);
        }
        var buf: [max_path]u8 = undefined;
        const path = if (!relative) r.path else try join(&buf, cwd, r.path);
        return self.applyPath(access, r, path);
    }

    fn applyPath(self: *Volume, access: Access, r: Request, literal: Bytes) Error!Reply {
        if (self.mounts.items.len != 0) {
            if (try self.across(access, r, literal)) |reply| return reply;
        }
        return self.routed(access, r, literal);
    }

    const Target = union(enum) { mount: Mount, tree, virtual };

    fn targetOf(self: *const Volume, path: Bytes) Target {
        for (self.mounts.items) |m| {
            if (std.mem.eql(u8, m.path, path) or below(m.path, path)) return .{ .mount = m };
        }
        if (!self.private) return .virtual;
        if (std.mem.eql(u8, path, self.root) or below(self.root, path)) return .tree;
        return .virtual;
    }

    fn sameTarget(a: Target, b: Target) bool {
        return switch (a) {
            .mount => |m| b == .mount and m.path.ptr == b.mount.path.ptr,
            .tree => b == .tree,
            .virtual => b == .virtual,
        };
    }

    // Whether `path` lies above a mount or the tree, as a directory that only lists them.
    fn above(self: *const Volume, path: Bytes) bool {
        for (self.mounts.items) |m| if (aboveOf(path, m.path)) return true;
        return self.private and aboveOf(path, self.root);
    }

    // Whether removing or moving `path` would take a mount point with it.
    fn holdsMount(self: *const Volume, path: Bytes) bool {
        for (self.mounts.items) |m| {
            if (std.mem.eql(u8, m.path, path) or below(path, m.path)) return true;
        }
        return false;
    }

    // A path the namespace can name: in the tree or a mount, or a directory above one.
    fn namespaced(self: *const Volume, path: Bytes) Error!void {
        if (self.mounts.items.len == 0 or !self.private) return canonical(self.root, path);
        try absolute(path);
        if (self.targetOf(path) == .virtual and !self.above(path)) return error.Denied;
    }

    // Mount points and the tree directly inside `path` appear in its listing once each.
    fn childNames(
        self: *const Volume,
        gpa: Allocator,
        path: Bytes,
        names: *std.ArrayList(Bytes),
    ) Error!void {
        if (!self.private) return;
        const count = self.mounts.items.len;
        for (0..count + 1) |i| {
            const child = if (i < count) self.mounts.items[i].path else self.root;
            if (!aboveOf(path, child)) continue;
            const rest = child[(if (path.len == 1) 0 else path.len) + 1 ..];
            const name = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
            assert(name.len != 0);
            for (names.items) |known| {
                if (std.mem.eql(u8, known, name)) break;
            } else try names.append(gpa, name);
        }
    }

    // Checks a call that moves a mount point or names a second mount before either changes.
    fn across(self: *Volume, access: Access, r: Request, source: Bytes) Error!?Reply {
        if (!self.private) return null;
        if ((r.op == .remove or r.op == .rename) and self.holdsMount(source)) {
            try absolute(source);
            if (!allows(access.write, source)) return error.Denied;
            return error.Busy;
        }
        if (r.op != .rename and r.op != .link and r.op != .copy) return null;
        if (r.a.len == 0) return null;
        var buf: [max_path]u8 = undefined;
        const dest = if (r.a[0] == '/') r.a else try join(&buf, access.cwd, r.a);
        try absolute(dest);
        if (r.op == .rename and self.holdsMount(dest)) {
            if (!allows(access.write, dest)) return error.Denied;
            return error.Busy;
        }
        if (sameTarget(self.targetOf(source), self.targetOf(dest))) return null;
        if (!allows(access.write, dest)) return error.Denied;
        if (r.op == .copy) return try self.copyAcross(access, r, source, dest);
        if (!allows(access.write, source)) return error.Denied;
        return error.CrossDevice;
    }

    // A file copy across mounts reads the whole file and writes it on the far side. A
    // directory copy fails with `CrossDevice`.
    fn copyAcross(
        self: *Volume,
        access: Access,
        r: Request,
        source: Bytes,
        dest: Bytes,
    ) Error!Reply {
        assert(r.op == .copy);
        const st = try self.routed(access, .{ .op = .stat, .path = source }, source);
        if (st.whole) return error.CrossDevice;
        const bytes = try self.routed(access, .{
            .op = .read,
            .path = source,
            .end = std.math.maxInt(u32),
        }, source);
        const gpa = self.space.gpa;
        const data = try gpa.dupe(u8, bytes.data);
        defer gpa.free(data);
        const op: Operation = if (r.start & 1 != 0) .put else .upsert;
        const reply = try self.routed(access, .{ .op = op, .path = dest, .a = data }, dest);
        if (reply.status == .conflict) return error.Exists;
        assert(reply.status == .ok);
        return .{ .revision = reply.revision };
    }

    fn virtualPath(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        try absolute(path);
        const here = r.op == .stat or r.op == .lstat or r.op == .list;
        // Traversal needs the directories above a grant, which list only what leads to one.
        if (here and self.above(path) and visible(access, path))
            return self.aboveDirectory(access, r, path);
        if (readsPath(r.op) and !allows(access.read, path)) return error.Denied;
        if (writesPath(r.op) and !allows(access.write, path)) return error.Denied;
        if (!self.above(path)) {
            // Nothing exists outside the mounts and the tree, and nothing can be made there.
            if (r.op == .glob) return .{};
            if (r.op == .remove and r.start & 1 != 0) return .{};
            if (writesPath(r.op) and r.op != .remove) return error.Denied;
            return error.NotFound;
        }
        switch (r.op) {
            .stat, .lstat, .list => return self.aboveDirectory(access, r, path),
            .glob => return .{},
            .mkdir => return if (r.whole) .{} else error.Exists,
            .remove, .rename => return error.Busy,
            .readlink => return error.InvalidPath,
            .read, .text, .append, .overwrite, .upsert, .truncate => return error.IsDirectory,
            else => return error.Denied,
        }
    }

    fn aboveDirectory(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        assert(self.above(path));
        if (r.op != .list) return .{
            .path = try self.remoteName(path),
            .whole = true,
            .meta = .fresh(mode_directory | 0o755, self.now),
        };
        const gpa = self.space.gpa;
        var names: std.ArrayList(Bytes) = .empty;
        defer names.deinit(gpa);
        try self.childNames(gpa, path, &names);
        var listed: std.ArrayList(Listed) = .empty;
        defer listed.deinit(gpa);
        var buf: [max_path]u8 = undefined;
        for (names.items) |name| {
            if (!visible(access, try join(&buf, path, name))) continue;
            try listed.append(gpa, .{ .name = name, .kind = 'd' });
        }
        return self.joinNames(listed.items, .{ .typed = r.whole }, r.output);
    }

    // Whether a grant covers `path` or lies below it.
    fn visible(access: Access, path: Bytes) bool {
        if (allows(access.read, path) or allows(access.write, path)) return true;
        for ([_]Bytes{ access.read, access.write }) |roots| {
            var it = std.mem.tokenizeScalar(u8, roots, 0);
            while (it.next()) |root| if (below(path, root)) return true;
        }
        return false;
    }

    // A seed restores names and a pattern or a prefix names no entry yet.
    fn resolvable(op: Operation) bool {
        return op != .seed and op != .glob and op != .mkdtemp;
    }

    // A link may lead from the tree or a mount to another of them, so each hop routes the
    // resolved path again, within the hop bound of one resolution.
    fn routed(self: *Volume, access: Access, r: Request, start: Bytes) Error!Reply {
        var literal = start;
        var hops: u32 = 0;
        self.stat_hit = .{ null, null };
        if (self.cached.valid) if (!observes(r.op)) {
            const c = self.cached;
            const touched = [_]Bytes{ start, r.a };
            for (touched) |p| {
                if (p.len == 0) continue;
                if (!std.mem.eql(u8, p, c.path.items) and !below(p, c.path.items)) continue;
                self.forget();
                break;
            }
        };
        const followed: ?Bytes = while (self.mounts.items.len != 0) : (hops += 1) {
            if (hops > max_hops) return error.Loop;
            switch (self.targetOf(literal)) {
                .tree => {
                    if (self.symlinks == 0 or !resolvable(r.op)) break null;
                    const path = try self.follow(access, r, literal);
                    if (self.targetOf(path) == .tree) break path;
                    literal = path;
                },
                .virtual => return self.virtualPath(access, r, literal),
                .mount => |m| {
                    self.current = m;
                    if (m.backend.clock) |clock| clock(m.backend.context, self.now);
                    if (m.backend.operation) |hook| hook(m.backend.context, self.operation);
                    if (!resolvable(r.op)) return self.remotePath(access, r, literal);
                    try canonical(m.path, literal);
                    if (readsPath(r.op) and !allows(access.read, literal)) return error.Denied;
                    if (writesPath(r.op) and !allows(access.write, literal)) return error.Denied;
                    const out = if (literal.ptr == &self.hops[0]) &self.hops[1] else &self.hops[0];
                    const path = try self.remoteFollow(literal, followsLast(r), out);
                    const next = self.targetOf(path);
                    if (next == .mount and next.mount.path.ptr == m.path.ptr)
                        return self.remotePath(access, r, path);
                    literal = path;
                },
            }
        } else null;
        const resolving = followed == null and self.symlinks != 0 and resolvable(r.op);
        const path = followed orelse if (resolving) try self.follow(access, r, literal) else literal;
        if (@backingInt(r.op) >= @backingInt(Operation.stat) and r.op != .truncate)
            return self.namespace(access, r, path);
        const guarded = r.op == .edit or r.op == .all or r.op == .replace;
        const hit = std.mem.eql(u8, self.last.name, path);
        if (!hit) try canonical(self.root, path);
        const reading = r.op == .read or r.op == .text;
        if ((reading or guarded) and !allows(access.read, path)) return error.Denied;
        if (!reading and !allows(access.write, path)) return error.Denied;
        if (path.len == self.root.len) return if (r.op == .seed) error.InvalidPath else error.IsDirectory;
        if (r.a.len > max_file or r.b.len > max_file) return error.Limit;
        if (wasm and r.upload != null) {
            if (r.op != .put and r.op != .overwrite and r.op != .seed and r.op != .upsert)
                return error.Unsupported;
            if (r.upload.?.len > max_file) return error.Limit;
        }
        if (r.op == .seed) try self.seedParents(path);
        const entry: ?Entry = if (hit) self.last else if (self.names.getEntry(path)) |e| found: {
            if (e.value_ptr.* == directory) {
                if (guarded) return .{ .status = .conflict };
                if (r.op == .seed) return error.InvalidPath;
                return error.IsDirectory;
            }
            self.last = .{ .name = e.key_ptr.*, .slot = e.value_ptr.* };
            break :found self.last;
        } else null;
        if (reading) {
            const e = entry orelse return self.missing(path);
            var reply = try self.read(&self.files.items[e.slot], r);
            // Only a text observation needs an owned path on the far side of the bridge.
            if (r.op == .text) {
                reply.path = e.name;
                reply.revision = self.files.items[e.slot].revision;
            }
            return reply;
        }
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        if (r.op == .create and !blocks.validText(r.a)) return error.InvalidText;
        const name = if (entry) |e| existing: {
            if (r.op == .seed) return error.InvalidPath;
            if (r.op == .create or r.op == .put) return .{ .status = .conflict };
            const file = &self.files.items[e.slot];
            if (guarded and r.revision != file.revision) return .{ .status = .conflict };
            const status = try self.change(file, r, false);
            if (status != .ok) return .{ .status = status };
            file.revision = self.revision + 1;
            file.meta.mtime = self.now;
            file.meta.ctime = self.now;
            break :existing e.name;
        } else missing: {
            if (guarded) return .{ .status = .conflict };
            if (r.op == .overwrite or r.op == .truncate) return self.missing(path);
            break :missing try self.insert(path, r.input());
        };
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
    }

    fn directoryAt(self: *Volume, path: Bytes) Error!bool {
        if (self.mounts.items.len == 0) return self.isDir(path);
        switch (self.targetOf(path)) {
            .tree => return self.isDir(path),
            .virtual => return self.above(path),
            .mount => |m| self.current = m,
        }
        return self.remoteDirectoryAt(path);
    }

    // The mount point and the directories above it are directories of the current mount.
    fn remoteDirectoryAt(self: *Volume, path: Bytes) Error!bool {
        if (path.len <= self.current.path.len) return true;
        const st = try self.remoteStat(path) orelse return false;
        return st.kind == .directory;
    }

    fn remoteFailure(failure: Failure) Error {
        return switch (failure) {
            error.NotFound => error.NotFound,
            error.Exists => error.Exists,
            error.NotDirectory => error.NotDirectory,
            error.IsDirectory => error.IsDirectory,
            error.NotEmpty => error.NotEmpty,
            error.Denied => error.Denied,
            error.Storage => error.Storage,
            error.CrossDevice => error.CrossDevice,
            error.Busy => error.Busy,
            error.Pending => error.Pending,
            error.InvalidPath => error.InvalidPath,
        };
    }

    fn hostPath(self: *const Volume, path: Bytes) Bytes {
        assert(std.mem.startsWith(u8, path, self.current.path));
        return if (path.len == self.current.path.len) "/" else path[self.current.path.len..];
    }

    // Whether `op` leaves every path as it was.
    fn observes(op: Operation) bool {
        return switch (op) {
            .read, .text, .stat, .lstat, .list, .glob, .readlink => true,
            else => false,
        };
    }

    fn forget(self: *Volume) void {
        self.cached.valid = false;
    }

    // The bytes of the backend file at `path`, which `found` describes. They stay in `cached`
    // until the next fetch, so they last at least until the next request.
    fn remoteBytes(self: *Volume, path: Bytes, found: Stat, r: Request) Error!Bytes {
        assert(found.kind != .directory);
        const c = &self.cached;
        const context = self.current.backend.context;
        if (c.valid and r.op == .read and r.start > 0 and c.context == context and
            c.data.items.len == found.size and std.mem.eql(u8, c.path.items, path))
            return c.data.items;
        const gpa = self.space.gpa;
        c.valid = false;
        try c.path.ensureTotalCapacity(gpa, path.len);
        // Raw memory skips the safe-mode fill of a buffer the read overwrites.
        const size: usize = @intCast(@min(found.size, max_file));
        if (c.data.capacity < size) {
            const raw = gpa.rawAlloc(size, .@"1", @returnAddress()) orelse
                return error.OutOfMemory;
            if (c.data.capacity > 0) gpa.rawFree(c.data.allocatedSlice(), .@"1", @returnAddress());
            c.data = .initBuffer(raw[0..size]);
        }
        c.data.items.len = 0;
        var out: std.Io.Writer.Allocating = .fromArrayList(gpa, &c.data);
        defer c.data = out.toArrayList();
        const backend = self.current.backend;
        backend.read(backend.context, self.hostPath(path), &out.writer) catch |failure|
            return remoteFailure(failure);
        if (out.written().len > max_file) return error.Limit;
        c.path.clearRetainingCapacity();
        c.path.appendSliceAssumeCapacity(path);
        c.context = context;
        c.valid = true;
        return out.written();
    }

    // A version names exact bytes, so an unchanged file keeps its version across calls.
    fn checksum(data: Bytes) u32 {
        return std.hash.Crc32.hash(data) | 1;
    }

    // The entry for a request that can read it, so a file past the read limit refuses.
    fn remoteStat(self: *Volume, path: Bytes) Error!?Stat {
        const st = try self.remoteEntry(path) orelse return null;
        if (st.kind == .file and st.size > max_file) return error.Limit;
        return st;
    }

    // The entry as `lstat` reports it. A blob's name lets `git` compare a file past the read
    // limit, which would otherwise look deleted.
    fn remoteEntry(self: *Volume, path: Bytes) Error!?Stat {
        if (path.len == self.current.path.len) return .{ .kind = .directory };
        for (&self.stat_hit) |*slot| if (slot.*) |hit| {
            if (hit.path.ptr != path.ptr or hit.path.len != path.len) continue;
            slot.* = null;
            return hit.stat;
        };
        const backend = self.current.backend;
        const st = backend.stat(backend.context, self.hostPath(path)) catch |failure| {
            if (failure == error.NotFound) return null;
            return remoteFailure(failure);
        };
        const most: u64 = if (st.blob == null) max_file else std.math.maxInt(u32);
        if (st.kind == .file and st.size > most) return error.Limit;
        return st;
    }

    // Follows the links of a mount path as Linux does: each link above the last component,
    // and the last one when `last` is set. The backend answers whole paths, so the walk asks
    // about components only after the whole path misses, from its parent up. The result may
    // leave the mount, and the caller routes it again.
    fn remoteFollow(self: *Volume, path: Bytes, last: bool, out: *[max_path]u8) Error!Bytes {
        const mount_path = self.current.path;
        assert(std.mem.startsWith(u8, path, mount_path));
        var current = path;
        var hops: u32 = 0;
        // Each pass returns or replaces one of at most `max_hops` links.
        while (std.mem.eql(u8, current, mount_path) or below(mount_path, current)) {
            if (current.len == mount_path.len) return current;
            const st = try self.remoteEntry(current);
            const link_end: usize = if (st) |found| blk: {
                if (found.kind != .link or !last) {
                    self.stat_hit = .{ .{ .path = current, .stat = st }, null };
                    return current;
                }
                break :blk current.len;
            } else blk: {
                // The miss and the directory above it answer the request's own stats, such
                // as the ones `remoteMissing` makes, without asking the backend again.
                self.stat_hit = .{ .{ .path = current, .stat = null }, null };
                var end = current.len;
                while (true) {
                    end = std.mem.findScalarLast(u8, current[0..end], '/').?;
                    if (end <= mount_path.len) return current;
                    const up = try self.remoteStat(current[0..end]) orelse continue;
                    if (up.kind != .link) {
                        self.stat_hit[1] = .{ .path = current[0..end], .stat = up };
                        return current;
                    }
                    break :blk end;
                }
            };
            hops += 1;
            if (hops > max_hops) return error.Loop;
            const target = try self.remoteRead(current[0..link_end]);
            defer self.space.gpa.free(target);
            if (target.len == 0) return error.NotFound;
            // The splice reuses `out`, so a stat kept by an address in it would name another path.
            self.stat_hit = .{ null, null };
            current = try splice(self.space.gpa, current, link_end, target, out);
        }
        return current;
    }

    // `path` with its link ending at `end` replaced by `target`, resolved against the link's
    // directory and normalized into `out`.
    fn splice(gpa: Allocator, path: Bytes, end: usize, target: Bytes, out: *[max_path]u8) Error!Bytes {
        assert(end <= path.len);
        assert(target.len > 0);
        const dir = path[0..std.mem.findScalarLast(u8, path[0..end], '/').?];
        const base: Bytes = if (target[0] == '/') "" else dir;
        const joined = try std.mem.concat(gpa, u8, &.{ base, "/", target, path[end..] });
        defer gpa.free(joined);
        var len: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, joined, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                len = std.mem.findScalarLast(u8, out[0..len], '/') orelse 0;
                continue;
            }
            if (len + 1 + part.len > max_path) return error.Limit;
            out[len] = '/';
            @memcpy(out[len + 1 ..][0..part.len], part);
            len += 1 + part.len;
        }
        if (len == 0) {
            out[0] = '/';
            len = 1;
        }
        assert(out[0] == '/');
        return out[0..len];
    }

    /// The caller frees the bytes.
    fn remoteRead(self: *Volume, path: Bytes) Error![]u8 {
        const backend = self.current.backend;
        var out: std.Io.Writer.Allocating = .init(self.space.gpa);
        errdefer out.deinit();
        backend.read(backend.context, self.hostPath(path), &out.writer) catch |failure|
            return remoteFailure(failure);
        if (out.written().len > max_file) return error.Limit;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }

    fn remoteWrite(self: *Volume, path: Bytes, data: Bytes) Error!void {
        if (data.len > max_file) return error.Limit;
        const backend = self.current.backend;
        backend.write.?(backend.context, self.hostPath(path), data) catch |failure|
            return remoteFailure(failure);
    }

    fn remoteList(self: *Volume, path: Bytes) Error!Entries {
        const backend = self.current.backend;
        var entries: Entries = .{ .gpa = self.space.gpa };
        errdefer entries.deinit();
        backend.list(backend.context, self.hostPath(path), &entries) catch |failure|
            return remoteFailure(failure);
        return entries;
    }

    fn remoteMissing(self: *Volume, path: Bytes) Error {
        // A directory above the path resolves every component above it, so only a missing
        // parent or one that is no directory needs the walk from the top.
        const parent = std.mem.findScalarLast(u8, path, '/').?;
        if (parent > self.current.path.len) {
            const st = self.remoteStat(path[0..parent]) catch |err| return err;
            if (st) |found| if (found.kind == .directory) return error.NotFound;
        }
        var at: u32 = @intCast(self.current.path.len + 1);
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const st = (self.remoteStat(path[0..i]) catch |err| return err) orelse
                return error.NotFound;
            if (st.kind != .directory) return error.NotDirectory;
            at = @intCast(i + 1);
        }
        return error.NotFound;
    }

    fn remoteName(self: *Volume, path: Bytes) Error!Bytes {
        // A caller can pass back the path of the previous reply.
        if (path.ptr == self.remote_path.items.ptr and path.len == self.remote_path.items.len)
            return path;
        if (path.len > max_path) return error.Limit;
        // A slice of the previous reply's path moves down in place. Any other path cannot
        // overlap the buffer, which a stack copy would cost a 4 KiB fill per call to keep.
        const old = self.remote_path.items;
        const start = @intFromPtr(old.ptr);
        if (@intFromPtr(path.ptr) >= start and @intFromPtr(path.ptr) < start + old.len) {
            std.mem.copyForwards(u8, old[0..path.len], path);
            self.remote_path.items.len = path.len;
            return self.remote_path.items;
        }
        self.remote_path.clearRetainingCapacity();
        try self.remote_path.appendSlice(self.space.gpa, path);
        return self.remote_path.items;
    }

    fn emit(self: *Volume, data: Bytes, output: blocks.Output) Error!Bytes {
        const dest = switch (output) {
            .buffer => |buf| if (data.len <= buf.len) buf[0..data.len] else return error.Limit,
            .reserve => |res| if (data.len == 0) return "" else (res.allocate(res.context, @intCast(data.len)) orelse return error.OutOfMemory)[0..data.len],
            .borrow => blk: {
                try self.space.scratch.resize(self.space.gpa, data.len);
                break :blk self.space.scratch.items;
            },
            // The caller's data outlives this call only in scratch.
            .runs => |runs| {
                try self.space.scratch.resize(self.space.gpa, data.len);
                @memcpy(self.space.scratch.items, data);
                return runs.only(self.space.scratch.items);
            },
        };
        @memcpy(dest, data);
        return dest;
    }

    /// The caller frees the bytes when `owned` is set.
    fn inputBytes(self: *Volume, r: Request) Error!struct { data: Bytes, owned: bool } {
        if (wasm and r.upload != null) {
            const upload = r.upload.?;
            const data = try self.space.gpa.alloc(u8, upload.len);
            upload.copy(data.ptr, 0, upload.len);
            return .{ .data = data, .owned = true };
        }
        return .{ .data = r.a, .owned = false };
    }

    fn lineAfter(data: Bytes, n: u32) u32 {
        var at: u32 = 0;
        var left = n;
        while (left > 0) : (left -= 1) {
            const i = std.mem.findScalarPos(u8, data, at, '\n') orelse return @intCast(data.len);
            at = @intCast(i + 1);
        }
        return at;
    }

    fn remoteText(self: *Volume, data: Bytes, r: Request) Error!Reply {
        if (r.start == 0 or r.end == 0) return error.InvalidRange;
        if (!blocks.validText(data)) return error.InvalidText;
        const breaks: u32 = @intCast(std.mem.count(u8, data, "\n"));
        const lines = breaks + @intFromBool(data.len != 0 and data[data.len - 1] != '\n');
        const skip = @min(lines, r.start - 1);
        const count = @min(lines - skip, r.end);
        const start = lineAfter(data, skip);
        const end = lineAfter(data, skip + count);
        return .{
            .data = try self.emit(data[start..end], r.output),
            .start = start,
            .count = count,
            .whole = start == 0 and end == data.len,
        };
    }

    fn lineBoundary(data: Bytes, pos: u32) bool {
        return pos == 0 or pos == data.len or data[pos - 1] == '\n';
    }

    /// The caller frees the result.
    fn remoteChange(self: *Volume, current: Bytes, r: Request, input: Bytes) Error!union(enum) {
        bytes: []u8,
        status: Status,
    } {
        const gpa = self.space.gpa;
        switch (r.op) {
            .append => {
                if (input.len > max_file - current.len) return error.Limit;
                const next = try gpa.alloc(u8, current.len + input.len);
                @memcpy(next[0..current.len], current);
                @memcpy(next[current.len..], input);
                return .{ .bytes = next };
            },
            .truncate => {
                if (r.start > max_file) return error.Limit;
                const next = try gpa.alloc(u8, r.start);
                const kept = @min(r.start, current.len);
                @memcpy(next[0..kept], current[0..kept]);
                @memset(next[kept..], 0);
                return .{ .bytes = next };
            },
            .overwrite, .upsert => return .{ .bytes = try gpa.dupe(u8, input) },
            else => {},
        }
        if (r.start > r.end or r.end > current.len or !lineBoundary(current, r.start) or
            !lineBoundary(current, r.end)) return error.InvalidRange;
        const whole = r.start == 0 and r.end == current.len;
        if (r.whole != whole or (!whole and r.op != .edit)) return error.InvalidRange;
        if (!blocks.validText(current)) return error.InvalidText;
        if (!blocks.validText(r.a) or !blocks.validText(r.b)) return error.InvalidText;
        if (r.op == .replace) return .{ .bytes = try gpa.dupe(u8, r.a) };
        if (r.a.len == 0) return error.InvalidText;
        const window = current[r.start..r.end];
        const first = find(window, r.a) orelse return .{ .status = .no_match };
        const unique = find(window[first + r.a.len ..], r.a) == null;
        if (!unique and r.op != .all) return .{ .status = .ambiguous };
        var count: u64 = 0;
        var rest = window;
        while (find(rest, r.a)) |i| : (count += 1) rest = rest[i + r.a.len ..];
        const len = current.len - count * r.a.len + count * r.b.len;
        if (len > max_file) return error.Limit;
        const next = try gpa.alloc(u8, @intCast(len));
        @memcpy(next[0..r.start], current[0..r.start]);
        var out = next[r.start..];
        rest = window;
        while (find(rest, r.a)) |i| {
            @memcpy(out[0..i], rest[0..i]);
            @memcpy(out[i..][0..r.b.len], r.b);
            out = out[i + r.b.len ..];
            rest = rest[i + r.a.len ..];
        }
        @memcpy(out[0..rest.len], rest);
        @memcpy(out[rest.len..], current[r.end..]);
        return .{ .bytes = next };
    }

    fn remoteParents(self: *Volume, path: Bytes) Error!void {
        const backend = self.current.backend;
        var at: u32 = @intCast(self.current.path.len + 1);
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            at = @intCast(i + 1);
            const st = try self.remoteStat(path[0..i]) orelse {
                backend.mkdir.?(backend.context, self.hostPath(path[0..i])) catch |failure|
                    return remoteFailure(failure);
                continue;
            };
            if (st.kind != .directory) return error.InvalidPath;
        }
    }

    fn remotePath(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        if (@backingInt(r.op) >= @backingInt(Operation.stat) and r.op != .truncate)
            return self.remoteNamespace(access, r, path);
        const guarded = r.op == .edit or r.op == .all or r.op == .replace;
        try canonical(self.current.path, path);
        const reading = r.op == .read or r.op == .text;
        if ((reading or guarded) and !allows(access.read, path)) return error.Denied;
        if (!reading and !allows(access.write, path)) return error.Denied;
        if (path.len == self.current.path.len) return if (r.op == .seed) error.InvalidPath else error.IsDirectory;
        if (r.a.len > max_file or r.b.len > max_file) return error.Limit;
        if (wasm and r.upload != null) {
            if (r.op != .put and r.op != .overwrite and r.op != .seed and r.op != .upsert)
                return error.Unsupported;
            if (r.upload.?.len > max_file) return error.Limit;
        }
        if (r.op == .seed) try self.remoteParents(path);
        const st = try self.remoteStat(path);
        if (st) |found| if (found.kind == .directory) {
            if (guarded) return .{ .status = .conflict };
            if (r.op == .seed) return error.InvalidPath;
            return error.IsDirectory;
        };
        const gpa = self.space.gpa;
        if (reading) {
            const found = st orelse return self.remoteMissing(path);
            const data = try self.remoteBytes(path, found, r);
            if (r.op == .read) {
                const from = @min(r.start, data.len);
                const end = @min(data.len, from +| r.end);
                // A borrowed reply lasts until the next request, and so does `cached`.
                if (r.output == .borrow) return .{ .data = data[from..end] };
                return .{ .data = try self.emit(data[from..end], r.output) };
            }
            var reply = try self.remoteText(data, r);
            reply.path = try self.remoteName(path);
            reply.revision = checksum(data);
            return reply;
        }
        if (r.op == .create and !blocks.validText(r.a)) return error.InvalidText;
        const input = try self.inputBytes(r);
        defer if (input.owned) gpa.free(input.data);
        if (st != null) {
            if (r.op == .seed) return error.InvalidPath;
            if (r.op == .create or r.op == .put) return .{ .status = .conflict };
            const current = try self.remoteRead(path);
            defer gpa.free(current);
            if (guarded and r.revision != checksum(current)) return .{ .status = .conflict };
            const outcome = try self.remoteChange(current, r, input.data);
            const next = switch (outcome) {
                .status => |status| return .{ .status = status },
                .bytes => |bytes| bytes,
            };
            defer gpa.free(next);
            try self.remoteWrite(path, next);
            return .{ .path = try self.remoteName(path), .revision = checksum(next) };
        }
        if (guarded) return .{ .status = .conflict };
        if (r.op == .overwrite or r.op == .truncate) return self.remoteMissing(path);
        const parent = path[0..std.mem.findScalarLast(u8, path, '/').?];
        if (!try self.remoteDirectoryAt(parent)) return self.remoteMissing(path);
        try self.remoteWrite(path, input.data);
        return .{ .path = try self.remoteName(path), .revision = checksum(input.data) };
    }

    fn remoteNamespace(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        if (r.op == .mkdtemp) return self.remoteTemporary(access, path);
        try canonical(self.current.path, path);
        if (readsPath(r.op) and !allows(access.read, path)) return error.Denied;
        if (writesPath(r.op) and !allows(access.write, path)) return error.Denied;
        // A backend has no owners or hard links. Links and modes need its optional calls.
        switch (r.op) {
            .chown, .link => return error.Unsupported,
            .chmod, .utimes, .symlink => return self.remoteMeta(r, path),
            else => {},
        }
        if (r.op == .glob) {
            if (path.len == self.current.path.len) return .{};
            return self.remoteGlob(access, r, path);
        }
        if (r.op == .list) {
            const st = try self.remoteStat(path) orelse return self.remoteMissing(path);
            if (st.kind != .directory) return error.NotDirectory;
            return self.remoteEnumerate(path, r);
        }
        if (r.op == .stat or r.op == .lstat or r.op == .readlink) {
            if (path.len == self.current.path.len) {
                if (r.op == .readlink) return error.InvalidPath;
                const dir = Meta.fresh(mode_directory | 0o755, self.now);
                return .{ .path = self.current.path, .whole = true, .meta = dir };
            }
            const found = if (r.op == .lstat) try self.remoteEntry(path) else try self.remoteStat(path);
            const st = found orelse return self.remoteMissing(path);
            if (r.op == .readlink) {
                if (st.kind != .link) return error.InvalidPath;
                const target = try self.remoteRead(path);
                defer self.space.gpa.free(target);
                return .{ .data = try self.emit(target, r.output) };
            }
            const name = try self.remoteName(path);
            const meta = self.statMeta(st);
            if (st.kind == .directory) return .{ .path = name, .whole = true, .meta = meta };
            // A file's revision comes from its bytes, which only `text` reads. A stat asks
            // the backend for nothing more, so its reply carries the size alone.
            return .{ .path = name, .count = @intCast(st.size), .meta = meta, .blob = st.blob };
        }
        if (r.op == .mkdir) return self.remoteDirectory(access, path, r.whole);
        if (path.len == self.current.path.len) return error.Denied;
        if (r.op != .copy and (std.mem.eql(u8, path, access.anchor) or below(path, access.anchor)))
            return error.Denied;
        return self.remoteTransfer(access, r, path);
    }

    // A backend's entry with the defaults for what it leaves out.
    fn statMeta(self: *const Volume, st: Stat) Meta {
        const kind: u32, const perm: u32 = switch (st.kind) {
            .file => .{ mode_file, 0o644 },
            .directory => .{ mode_directory, 0o755 },
            .link => .{ mode_link, 0o777 },
        };
        var meta = Meta.fresh(kind | ((st.mode orelse perm) & 0o7777), st.mtime orelse self.now);
        if (st.atime) |atime| meta.atime = atime;
        assert(meta.mode & mode_type == kind);
        return meta;
    }

    // A mode, times or a new link through the backend's optional calls.
    fn remoteMeta(self: *Volume, r: Request, path: Bytes) Error!Reply {
        assert(r.op == .chmod or r.op == .utimes or r.op == .symlink);
        const backend = self.current.backend;
        const host = self.hostPath(path);
        if (r.op == .symlink) {
            const make = backend.symlink orelse return error.Unsupported;
            if (path.len == self.current.path.len) return error.Exists;
            if (r.a.len == 0 or r.a.len > max_path) return error.InvalidPath;
            if (std.mem.findScalar(u8, r.a, 0) != null) return error.InvalidPath;
            if (try self.remoteStat(path) != null) return error.Exists;
            if (!try self.remoteDirectoryAt(path[0..std.mem.findScalarLast(u8, path, '/').?]))
                return self.remoteMissing(path);
            make(backend.context, r.a, host) catch |failure| return remoteFailure(failure);
            return .{ .path = try self.remoteName(path), .revision = 1 };
        }
        // A mount point keeps no metadata of its own.
        if (path.len == self.current.path.len) return error.Busy;
        if (r.op == .chmod) {
            const set = backend.chmod orelse return error.Unsupported;
            // A backend holds no named pipes.
            if (r.whole and r.start & mode_type == mode_fifo) return error.Unsupported;
            _ = try self.remoteStat(path) orelse return self.remoteMissing(path);
            set(backend.context, host, r.start & 0o7777) catch |failure|
                return remoteFailure(failure);
        } else {
            const set = backend.utimes orelse return error.Unsupported;
            _ = try self.remoteStat(path) orelse return self.remoteMissing(path);
            set(backend.context, host, r.atime, r.mtime) catch |failure|
                return remoteFailure(failure);
        }
        return .{ .path = try self.remoteName(path), .revision = 1 };
    }

    fn remoteTemporary(self: *Volume, access: Access, prefix: Bytes) Error!Reply {
        if (prefix.len > max_path - 6) return error.Limit;
        var buf: [max_path]u8 = undefined;
        const path = buf[0 .. prefix.len + 6];
        @memcpy(path[0..prefix.len], prefix);
        self.revision +%= 1;
        for (0..max_entries) |i| {
            var n = self.revision +% @as(u32, @intCast(i *% 7919));
            for (path[prefix.len..]) |*byte| {
                byte.* = "0123456789abcdefghijklmnopqrstuvwxyz"[n % 36];
                n /= 36;
            }
            try canonical(self.current.path, path);
            if (!allows(access.write, path)) return error.Denied;
            if (try self.remoteStat(path) == null) return self.remoteDirectory(access, path, false);
        }
        return error.Limit;
    }

    fn remoteDirectory(self: *Volume, access: Access, path: Bytes, recursive: bool) Error!Reply {
        const backend = self.current.backend;
        if (try self.remoteStat(path)) |st| {
            if (st.kind == .directory and recursive) return .{};
            return error.Exists;
        }
        var first = path.len;
        while (first > self.current.path.len) {
            const parent = path[0..std.mem.findScalarLast(u8, path[0..first], '/').?];
            const st = try self.remoteStat(parent);
            if (st) |found| {
                if (found.kind != .directory) return error.NotDirectory;
                break;
            }
            if (!recursive) return self.remoteMissing(path);
            if (!allows(access.write, parent)) return error.Denied;
            first = parent.len;
        }
        var at = first;
        while (true) {
            backend.mkdir.?(backend.context, self.hostPath(path[0..at])) catch |failure|
                return remoteFailure(failure);
            if (at == path.len) return .{ .path = try self.remoteName(path), .revision = 1 };
            at = std.mem.findScalarPos(u8, path, at + 1, '/') orelse path.len;
        }
    }

    fn remoteEnumerate(self: *Volume, path: Bytes, r: Request) Error!Reply {
        var entries = try self.remoteList(path);
        defer entries.deinit();
        const gpa = self.space.gpa;
        var names: std.ArrayList(Bytes) = .empty;
        defer names.deinit(gpa);
        var listed: std.ArrayList(Listed) = .empty;
        defer listed.deinit(gpa);
        for (entries.items.items) |item| {
            try names.append(gpa, item.name);
            const kind: u8 = switch (item.kind) {
                .directory => 'd',
                .link => 'l',
                .file => 'f',
            };
            try listed.append(gpa, .{ .name = item.name, .kind = kind });
        }
        const known = names.items.len;
        try self.childNames(gpa, path, &names);
        for (names.items[known..]) |name| try listed.append(gpa, .{ .name = name, .kind = 'd' });
        return self.joinNames(listed.items, .{ .typed = r.whole }, r.output);
    }

    // The kind letter of the entry named `key`, as a typed listing writes it.
    fn kindOf(self: *const Volume, key: Bytes) u8 {
        const slot = self.names.get(key).?;
        if (slot == directory) return 'd';
        const mode = self.files.items[slot].meta.mode & mode_type;
        if (mode == mode_link) return 'l';
        return if (mode == mode_fifo) 'p' else 'f';
    }

    // A listing's names in byte order, joined by NUL. A typed listing writes each name's kind
    // letter before it: `d` for a directory, `l` for a link, `p` for a FIFO and `f` otherwise.
    const Join = struct { typed: bool = false, sorted: bool = false };

    // Writes the names NUL-joined straight into the output, each after its kind when typed.
    fn joinNames(self: *Volume, names: []Listed, options: Join, output: blocks.Output) Error!Reply {
        if (names.len == 0) return .{};
        if (options.sorted) {
            assert(std.sort.isSorted(Listed, names[0..@min(names.len, 2)], {}, lessListed));
        } else std.sort.heap(Listed, names, {}, lessListed);
        var len: usize = names.len - 1;
        for (names) |n| len += n.name.len + @intFromBool(options.typed);
        const dest = switch (output) {
            .buffer => |buf| if (len <= buf.len) buf[0..len] else return error.Limit,
            .reserve => |res| (res.allocate(res.context, @intCast(len)) orelse return error.OutOfMemory)[0..len],
            .borrow, .runs => blk: {
                try self.space.scratch.resize(self.space.gpa, len);
                break :blk self.space.scratch.items;
            },
        };
        var at: usize = 0;
        for (names, 0..) |n, i| {
            if (i != 0) {
                dest[at] = 0;
                at += 1;
            }
            if (options.typed) {
                dest[at] = n.kind;
                at += 1;
            }
            @memcpy(dest[at..][0..n.name.len], n.name);
            at += n.name.len;
        }
        assert(at == len);
        const data = if (output == .runs) try output.runs.only(dest) else dest;
        return .{ .data = data, .count = @intCast(names.len) };
    }

    // Walk breadth first with a fixed entry budget. The backend owns no recursion.
    fn remoteGlob(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        const mount_path = self.current.path;
        const base = if (r.path[0] == '/') mount_path else access.cwd;
        // Names stay relative to a working directory above the mount, as the pattern is.
        const skip = if (base.len == 1) 1 else base.len + 1;
        const inside = std.mem.eql(u8, base, mount_path) or below(mount_path, base);
        const walk = if (inside) base else mount_path;
        const gpa = self.space.gpa;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        var queue: std.ArrayList(Bytes) = .empty;
        var found: std.ArrayList(Listed) = .empty;
        try queue.append(scratch, walk);
        var fuel: u32 = 32 << 20;
        var seen: u32 = 0;
        var head: u32 = 0;
        while (head < queue.items.len) : (head += 1) {
            const dir = queue.items[head];
            var entries = try self.remoteList(dir);
            defer entries.deinit();
            for (entries.items.items) |item| {
                seen += 1;
                if (seen > max_entries) return error.Limit;
                const child = try std.mem.concat(scratch, u8, &.{ dir, "/", item.name });
                if (child.len > max_path) return error.Limit;
                if (item.kind == .directory) try queue.append(scratch, child);
                if (!allows(access.read, child)) continue;
                const relative = child[skip..];
                if (try glob(path[skip..], relative, &fuel))
                    try found.append(scratch, .{ .name = relative, .kind = 'f' });
            }
        }
        return self.joinNames(found.items, .{}, r.output);
    }

    fn remoteTransfer(self: *Volume, access: Access, r: Request, source: Bytes) Error!Reply {
        var buf: [max_path]u8 = undefined;
        const dest: Bytes = if (r.op == .remove) "" else blk: {
            if (r.a.len == 0) return error.InvalidPath;
            const path = if (r.a[0] == '/') r.a else try join(&buf, access.cwd, r.a);
            try canonical(self.current.path, path);
            if (!allows(access.write, path) or path.len == self.current.path.len) return error.Denied;
            break :blk path;
        };
        const st = try self.remoteStat(source) orelse {
            const err = self.remoteMissing(source);
            if (r.op == .remove and r.start & 1 != 0 and err == error.NotFound) return .{};
            return err;
        };
        const dir = st.kind == .directory;
        const backend = self.current.backend;
        if (r.op == .remove) {
            if (!dir and r.start & 4 != 0) return error.NotDirectory;
            if (dir and r.start & 2 != 0) return error.IsDirectory;
            if (dir and !r.whole) {
                if (r.start & 4 == 0) return error.IsDirectory;
                var entries = try self.remoteList(source);
                defer entries.deinit();
                if (entries.items.items.len != 0) return error.NotEmpty;
            }
            try self.remoteTree(source, "", .remove);
            return .{ .revision = 1 };
        }
        if (r.op == .copy and dir and (!r.whole or r.start & 2 == 0)) return error.IsDirectory;
        if (std.mem.eql(u8, source, dest)) {
            if (r.op == .rename) return .{};
            return error.Exists;
        }
        if (below(source, dest) or below(dest, source)) return error.InvalidPath;
        if (!try self.remoteDirectoryAt(dest[0..std.mem.findScalarLast(u8, dest, '/').?]))
            return self.remoteMissing(dest);
        if (try self.remoteStat(dest)) |target| {
            if (r.op == .copy and r.start & 1 != 0) return error.Exists;
            if (target.kind == .directory and !dir) return error.IsDirectory;
            if (target.kind != .directory and dir) return error.NotDirectory;
            if (r.op == .rename and dir) {
                var entries = try self.remoteList(dest);
                defer entries.deinit();
                if (entries.items.items.len != 0) return error.NotEmpty;
            }
        }
        if (r.op == .rename) {
            const move = backend.rename.?;
            move(backend.context, self.hostPath(source), self.hostPath(dest)) catch |failure|
                return remoteFailure(failure);
        } else try self.remoteTree(source, dest, .copy);
        return .{ .revision = 1 };
    }

    // Copy parents before children and remove children before parents, within a budget.
    fn remoteTree(self: *Volume, source: Bytes, dest: Bytes, comptime mode: enum { copy, remove }) Error!void {
        const backend = self.current.backend;
        const gpa = self.space.gpa;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        const Item = struct { path: Bytes, kind: Kind };
        var order: std.ArrayList(Item) = .empty;
        const top = try self.remoteStat(source) orelse return self.remoteMissing(source);
        try order.append(scratch, .{ .path = source, .kind = top.kind });
        var head: u32 = 0;
        while (head < order.items.len) : (head += 1) {
            const item = order.items[head];
            if (item.kind != .directory) continue;
            var entries = try self.remoteList(item.path);
            defer entries.deinit();
            for (entries.items.items) |entry| {
                if (order.items.len >= max_entries) return error.Limit;
                const child = try std.mem.concat(scratch, u8, &.{ item.path, "/", entry.name });
                if (child.len > max_path) return error.Limit;
                try order.append(scratch, .{ .path = child, .kind = entry.kind });
            }
        }
        if (mode == .remove) {
            var i = order.items.len;
            while (i > 0) {
                i -= 1;
                const drop = backend.remove.?;
                drop(backend.context, self.hostPath(order.items[i].path)) catch |failure|
                    return remoteFailure(failure);
            }
            return;
        }
        for (order.items) |item| {
            const suffix = item.path[source.len..];
            if (suffix.len > max_path - dest.len) return error.Limit;
            const target = try std.mem.concat(scratch, u8, &.{ dest, suffix });
            if (item.kind == .directory) {
                if (try self.remoteStat(target) == null)
                    backend.mkdir.?(backend.context, self.hostPath(target)) catch |failure|
                        return remoteFailure(failure);
                continue;
            }
            const data = try self.remoteRead(item.path);
            defer gpa.free(data);
            if (item.kind == .link) {
                // A copy keeps a link a link, as `cp -R` does.
                const make = backend.symlink orelse return error.Unsupported;
                make(backend.context, data, self.hostPath(target)) catch |failure|
                    return remoteFailure(failure);
                continue;
            }
            try self.remoteWrite(target, data);
        }
    }

    fn read(self: *Volume, file: *blocks.File, r: Request) Error!Reply {
        if (r.op == .read) {
            const from = @min(r.start, file.size());
            const end = @min(file.size(), from +| r.end);
            return .{ .data = try file.range(&self.space, from, end, r.output) };
        }
        if (r.start == 0 or r.end == 0) return error.InvalidRange;
        try file.checkText();
        const lines = file.lineCount();
        const skip = @min(lines, r.start - 1);
        const count = @min(lines - skip, r.end);
        const start = file.after(skip);
        const end = file.after(skip + count);
        return .{
            .data = try file.range(&self.space, start, end, r.output),
            .start = start,
            .count = count,
            .whole = start == 0 and end == file.size(),
        };
    }

    /// Set the stored metadata of an existing entry. `countLinks` recounts links afterwards.
    pub fn restoreMeta(self: *Volume, path: Bytes, meta: Meta) Error!void {
        assert(self.private);
        const e = self.names.getEntry(path) orelse return error.NotFound;
        const slot = e.value_ptr.*;
        const kept = self.metaOf(e.key_ptr.*, slot);
        if ((slot == directory) != (meta.mode & mode_type == mode_directory)) return error.Storage;
        var next = meta;
        next.nlink = kept.nlink;
        kept.* = next;
    }

    /// Add another name for a stored file. `countLinks` recounts links afterwards.
    pub fn restoreLink(self: *Volume, path: Bytes, slot: u32) Error!void {
        assert(self.private);
        if (slot >= self.files.items.len) return error.Storage;
        try canonical(self.root, path);
        if (path.len == self.root.len or self.names.contains(path)) return error.Storage;
        if (!self.isDir(path[0..std.mem.findScalarLast(u8, path, '/').?])) return error.Storage;
        const name = try self.reserveName(path);
        self.changes += 1;
        self.names.putAssumeCapacityNoClobber(name, slot);
        self.name_bytes += @intCast(name.len);
    }

    // A receipt is not a grant. Check both rights even when the reference is stale.
    pub fn authorizeEdit(access: Access, path: Bytes) Error!void {
        // Receipts exist only for stored machines, which keep the private /work tree.
        try canonical(default_root, path);
        if (!allows(access.read, path) or !allows(access.write, path)) return error.Denied;
    }

    pub fn receiptName(self: *Volume, path: Bytes) Error!Bytes {
        if (self.names.getKey(path)) |name| return name;
        for (self.retired.items) |name| if (std.mem.eql(u8, name, path)) return name;
        if (path.len > (4 << 20) - self.name_bytes) return error.Limit;
        try self.retired.ensureUnusedCapacity(self.space.gpa, 1);
        const name = try self.space.gpa.dupe(u8, path);
        self.name_bytes += @intCast(name.len);
        self.retired.appendAssumeCapacity(name);
        return name;
    }

    // An edit on a stored file must detach the changed pages even at equal width.
    pub fn editStored(self: *Volume, name: Bytes, r: Request) Error!Reply {
        assert(r.op == .edit or r.op == .all);
        const entry = self.names.getEntry(name) orelse return .{ .status = .conflict };
        if (entry.value_ptr.* == directory) return .{ .status = .conflict };
        const file = &self.files.items[entry.value_ptr.*];
        // An observation always names a target. Editing a link would rewrite where it points.
        if (file.meta.isLink()) return .{ .status = .conflict };
        if (r.revision != file.revision) return .{ .status = .conflict };
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        const status = try self.change(file, r, true);
        if (status != .ok) return .{ .status = status };
        self.revision += 1;
        file.revision = self.revision;
        file.meta.mtime = self.now;
        file.meta.ctime = self.now;
        return .{ .path = entry.key_ptr.*, .revision = self.revision };
    }

    fn change(self: *Volume, file: *blocks.File, r: Request, comptime stored: bool) Error!Status {
        if (r.op == .append) {
            try file.append(&self.space, r.a);
            return .ok;
        }
        if (r.op == .truncate) {
            try file.truncate(&self.space, r.start);
            return .ok;
        }
        if (r.op == .overwrite or r.op == .upsert) {
            try file.overwrite(&self.space, r.input());
            return .ok;
        }
        if (r.start > r.end or r.end > file.size() or !file.boundary(r.start) or
            !file.boundary(r.end)) return error.InvalidRange;
        const whole = r.start == 0 and r.end == file.size();
        if (r.whole != whole or (!whole and r.op != .edit)) return error.InvalidRange;
        try file.checkText();
        if (!blocks.validText(r.a) or !blocks.validText(r.b)) return error.InvalidText;
        if (r.op == .replace) {
            try file.overwrite(&self.space, .{ .bytes = r.a });
            return .ok;
        }
        if (r.a.len == 0) return error.InvalidText;
        const window = try file.range(&self.space, r.start, r.end, .borrow);
        const first = find(window, r.a) orelse return .no_match;
        const rest = window[first + r.a.len ..];
        if (find(rest, r.a) == null) {
            const at = r.start + first;
            if (stored) {
                try file.splice(&self.space, at, at + @as(u32, @intCast(r.a.len)), r.b);
            } else try file.edit(&self.space, at, r.a, r.b);
            return .ok;
        }
        if (r.op != .all) return .ambiguous;
        var count: u64 = 1;
        var remaining = rest;
        while (find(remaining, r.a)) |i| : (count += 1) remaining = remaining[i + r.a.len ..];
        const len = window.len - count * r.a.len + count * r.b.len;
        if (len > max_file) return error.Limit;
        const replacement = try self.space.gpa.alloc(u8, @intCast(len));
        defer self.space.gpa.free(replacement);
        var out = replacement;
        remaining = window;
        while (find(remaining, r.a)) |i| {
            @memcpy(out[0..i], remaining[0..i]);
            @memcpy(out[i..][0..r.b.len], r.b);
            out = out[i + r.b.len ..];
            remaining = remaining[i + r.a.len ..];
        }
        @memcpy(out, remaining);
        try file.overwrite(&self.space, .{ .bytes = replacement });
        return .ok;
    }
};

// ReleaseSmall compares long common prefixes byte by byte at each candidate.
// Slide one fingerprint instead. Only exact byte equality can authorize an edit.
fn find(bytes: Bytes, needle: Bytes) ?u32 {
    assert(needle.len > 0);
    assert(bytes.len <= max_file);
    if (!wasm) return @intCast(std.mem.find(u8, bytes, needle) orelse return null);
    if (bytes.len < needle.len) return null;
    if (needle.len == 1)
        return @intCast(std.mem.findScalar(u8, bytes, needle[0]) orelse return null);
    const base = 16777619;
    var power: u32 = 1;
    var wanted: u32 = 0;
    var hash: u32 = 0;
    for (needle, 0..) |byte, i| {
        wanted = wanted *% base +% byte;
        hash = hash *% base +% bytes[i];
        power *%= base;
    }
    var i: u32 = 0;
    while (true) : (i += 1) {
        const end = i + needle.len;
        if (hash == wanted and std.mem.eql(u8, bytes[i..end], needle)) return i;
        if (end == bytes.len) return null;
        hash = hash *% base +% bytes[end] -% power *% bytes[i];
    }
}
