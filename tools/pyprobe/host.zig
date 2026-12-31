//! The twin of `blood/apps/py_probe/host.blood`: an in-memory host for the machine. Both keep their
//! files in a list and answer alike, so a comparison of two runs covers the file natives, and a hash
//! of the list covers what the runs wrote. Its memory is an arena's, which a run drops whole.
const std = @import("std");
const python = @import("python");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Error = python.FileError;

const Kind = enum(u8) { file, directory, link };

/// The modification time of an entry nobody set one for.
const fresh = 7;
/// The most links a path follows.
const max_links = 8;
/// The largest file a write past the end makes.
const max_file = 16 << 20;

/// The bytes of a link are its target.
const Entry = struct {
    path: Bytes,
    data: std.ArrayList(u8) = .empty,
    kind: Kind,
    mode: u32,
    mtime: i64 = fresh,
    atime: i64 = fresh,
    uid: u32 = 0,
    gid: u32 = 0,
    ino: u64,
};

pub const Host = struct {
    arena: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    inodes: u64 = 0,
    ticks: i64 = 0,
    wall: i64 = 0,
    seed: u64 = 0,

    /// Adds the entries of a volume: a kind byte, the lengths of the path and the data, and both.
    pub fn load(h: *Host, volume: Bytes) Error!void {
        var at: usize = 0;
        while (at < volume.len) {
            const split = at + 9 + std.mem.readInt(u32, volume[at + 1 ..][0..4], .little);
            const end = split + std.mem.readInt(u32, volume[at + 5 ..][0..4], .little);
            try h.add(volume[at + 9 .. split], volume[split..end], if (volume[at] == 'd') .directory else .file);
            at = end;
        }
    }

    pub fn files(h: *Host, full: bool) python.Files {
        var f: python.Files = .{ .context = h, .read = read, .write = write, .stat = stat, .list = list, .remove = remove, .mkdir = mkdir, .rename = rename };
        if (!full) return f;
        f.utime = utime;
        f.read_range = readRange;
        f.write_at = writeAt;
        f.lstat = lstat;
        f.chmod = chmod;
        f.chown = chown;
        f.symlink = symlink;
        f.readlink = readlink;
        f.link = link;
        return f;
    }

    pub fn host(h: *Host) python.Host {
        return .{ .context = h, .clock = clock, .entropy = entropy };
    }

    /// Each entry's fields and data in one text, whose hash names the volume's state.
    pub fn state(h: *Host, out: *std.Io.Writer) !void {
        for (h.entries.items) |e| try out.print("{s} {d} {d} {d} {d} {d} {d} {d}\n{s}\n", .{
            e.path, @backingInt(e.kind), e.mode, e.mtime, e.atime, e.uid, e.gid, e.data.items.len, e.data.items,
        });
    }

    fn self(context: *anyopaque) *Host {
        return @ptrCast(@alignCast(context));
    }

    fn add(h: *Host, path: Bytes, data: Bytes, kind: Kind) Error!void {
        h.inodes += 1;
        var e: Entry = .{ .path = try h.arena.dupe(u8, path), .kind = kind, .ino = h.inodes, .mode = switch (kind) {
            .file => 0o644,
            .directory => 0o755,
            .link => 0o777,
        } };
        try e.data.appendSlice(h.arena, data);
        try h.entries.append(h.arena, e);
    }

    fn find(h: *Host, path: Bytes) ?*Entry {
        for (h.entries.items) |*e| if (std.mem.eql(u8, e.path, path)) return e;
        return null;
    }

    /// Where the links of `path` end, whether or not an entry is there.
    fn follow(h: *Host, path: Bytes) Error!Bytes {
        var at = path;
        for (0..max_links) |_| {
            const e = h.find(at) orelse return at;
            if (e.kind != .link) return at;
            const target = e.data.items;
            at = if (target.len > 0 and target[0] == '/') target else try std.mem.concat(h.arena, u8, &.{ parentOf(at), "/", target });
        }
        return error.Loop;
    }

    fn entry(h: *Host, path: Bytes) Error!*Entry {
        return h.find(try h.follow(path)) orelse error.NotFound;
    }

    fn file(h: *Host, path: Bytes) Error!*Entry {
        const e = try h.entry(path);
        return if (e.kind == .directory) error.IsDirectory else e;
    }

    fn needsParent(h: *Host, path: Bytes) Error!void {
        if ((try h.entry(parentOf(path))).kind != .directory) return error.NotDirectory;
    }

    /// Fails unless a new entry fits at `path`.
    fn needsRoom(h: *Host, path: Bytes) Error!void {
        if (h.find(path) != null) return error.Exists;
        try h.needsParent(path);
    }

    fn read(context: *anyopaque, path: Bytes, out: *std.ArrayList(u8), gpa: Allocator) Error!void {
        try out.appendSlice(gpa, (try self(context).file(path)).data.items);
    }

    fn readRange(context: *anyopaque, path: Bytes, start: u64, len: u64, out: *std.ArrayList(u8), gpa: Allocator) Error!void {
        const data = (try self(context).file(path)).data.items;
        const from: usize = @intCast(@min(start, data.len));
        try out.appendSlice(gpa, data[from..][0..@intCast(@min(len, data.len - from))]);
    }

    fn write(context: *anyopaque, path: Bytes, data: Bytes, append: bool) Error!void {
        const h = self(context);
        const to = try h.follow(path);
        if (h.find(to) == null) {
            try h.needsParent(to);
            try h.add(to, "", .file);
        }
        const e = try h.file(to);
        if (!append) e.data.clearRetainingCapacity();
        try e.data.appendSlice(h.arena, data);
    }

    fn writeAt(context: *anyopaque, path: Bytes, start: u64, data: Bytes) Error!void {
        const h = self(context);
        const e = try h.file(path);
        if (start > max_file) return error.NoSpace;
        const from: usize = @intCast(start);
        const old = e.data.items.len;
        if (from + data.len > old) {
            try e.data.resize(h.arena, from + data.len);
            @memset(e.data.items[old..], 0);
        }
        @memcpy(e.data.items[from..][0..data.len], data);
    }

    fn describe(e: *const Entry) python.Stat {
        return .{
            .directory = e.kind == .directory,
            .size = e.data.items.len,
            .mtime_ns = e.mtime,
            .mode = e.mode,
            .link = e.kind == .link,
            .atime_ns = e.atime,
            .uid = e.uid,
            .gid = e.gid,
            .ino = e.ino,
        };
    }

    fn stat(context: *anyopaque, path: Bytes) Error!python.Stat {
        return describe(try self(context).entry(path));
    }

    fn lstat(context: *anyopaque, path: Bytes) Error!python.Stat {
        return describe(self(context).find(path) orelse return error.NotFound);
    }

    fn list(context: *anyopaque, path: Bytes, out: *std.ArrayList(Bytes), gpa: Allocator) Error!void {
        const h = self(context);
        const dir = try h.entry(path);
        if (dir.kind != .directory) return error.NotDirectory;
        for (h.entries.items) |e| if (nameIn(e.path, dir.path)) |name| try out.append(gpa, try gpa.dupe(u8, name));
    }

    fn remove(context: *anyopaque, path: Bytes, directory: bool) Error!void {
        const h = self(context);
        const e = h.find(path) orelse return error.NotFound;
        if (directory and e.kind != .directory) return error.NotDirectory;
        if (!directory and e.kind == .directory) return error.IsDirectory;
        if (directory) for (h.entries.items) |other| if (nameIn(other.path, path) != null) return error.NotEmpty;
        _ = h.entries.orderedRemove(@divExact(@intFromPtr(e) - @intFromPtr(h.entries.items.ptr), @sizeOf(Entry)));
    }

    fn mkdir(context: *anyopaque, path: Bytes) Error!void {
        const h = self(context);
        try h.needsRoom(path);
        try h.add(path, "", .directory);
    }

    fn rename(context: *anyopaque, from: Bytes, to: Bytes) Error!void {
        const h = self(context);
        const e = h.find(from) orelse return error.NotFound;
        if (std.mem.eql(u8, from, to)) return;
        try h.needsParent(to);
        const below = try std.mem.concat(h.arena, u8, &.{ from, "/" });
        if (std.mem.startsWith(u8, to, below)) return error.Invalid;
        const moves_directory = e.kind == .directory;
        if (h.find(to)) |old| {
            if ((old.kind == .directory) != moves_directory) return if (moves_directory) error.NotDirectory else error.IsDirectory;
            try remove(context, to, moves_directory);
        }
        for (h.entries.items) |*x| {
            if (std.mem.eql(u8, x.path, from) or std.mem.startsWith(u8, x.path, below)) {
                x.path = try std.mem.concat(h.arena, u8, &.{ to, x.path[from.len..] });
            }
        }
    }

    fn utime(context: *anyopaque, path: Bytes, atime: i64, mtime: i64) Error!void {
        const e = try self(context).entry(path);
        e.atime = atime;
        e.mtime = mtime;
    }

    fn chmod(context: *anyopaque, path: Bytes, mode: u32) Error!void {
        (try self(context).entry(path)).mode = mode;
    }

    fn chown(context: *anyopaque, path: Bytes, uid: u32, gid: u32) Error!void {
        const e = try self(context).entry(path);
        e.uid = uid;
        e.gid = gid;
    }

    fn symlink(context: *anyopaque, target: Bytes, path: Bytes) Error!void {
        const h = self(context);
        try h.needsRoom(path);
        try h.add(path, target, .link);
    }

    fn readlink(context: *anyopaque, path: Bytes, out: *std.ArrayList(u8), gpa: Allocator) Error!void {
        const e = self(context).find(path) orelse return error.NotFound;
        if (e.kind != .link) return error.Invalid;
        try out.appendSlice(gpa, e.data.items);
    }

    fn link(context: *anyopaque, from: Bytes, to: Bytes) Error!void {
        const h = self(context);
        const e = try h.entry(from);
        if (e.kind == .directory) return error.NotPermitted;
        try h.needsRoom(to);
        try h.add(to, e.data.items, .file);
    }

    /// The wall clock reads `wall` and each other clock 1 us more per read, as without a host.
    fn clock(context: *anyopaque, which: python.Clock) i64 {
        const h = self(context);
        if (which == .realtime) return h.wall;
        h.ticks += 1000;
        return h.ticks;
    }

    /// Random bytes from Knuth's generator.
    fn entropy(context: *anyopaque, out: []u8) bool {
        const h = self(context);
        for (out) |*b| {
            h.seed = h.seed *% 6364136223846793005 +% 1442695040888963407;
            b.* = @intCast(h.seed >> 56);
        }
        return true;
    }
};

fn parentOf(path: Bytes) Bytes {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse 0;
    return if (slash == 0) "/" else path[0..slash];
}

/// The name of `path` in the directory `parent`, when it lies there itself.
fn nameIn(path: Bytes, parent: Bytes) ?Bytes {
    if (path.len < 2 or !std.mem.eql(u8, parentOf(path), parent)) return null;
    return path[if (parent.len == 1) 1 else parent.len + 1..];
}
