//! One in-memory /work tree. The owner serializes calls and binds versions to its identity.
//! Specs core/002-volume and 003-files: a read and its revision are one observation. No host
//! I/O, reentry or suspension can intervene between the version check and publication.
const std = @import("std");
const blocks = @import("blocks.zig");
pub const storage = @import("storage.zig");
const wasm = @import("builtin").cpu.arch.isWasm();
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const root = "/work";
const directory = std.math.maxInt(u32);
const max_entries = 16384;
pub const max_path = 4096;
pub const max_roots = 8192;
pub const max_file = blocks.max_file;
pub const Reserve = blocks.Reserve;
pub const Error = blocks.Error || error{
    Denied,
    InvalidPath,
    NotFound,
    Unsupported,
    NotDirectory,
    IsDirectory,
    NotEmpty,
    Exists,
};

/// Canonical roots separated by NUL. An empty list grants nothing.
pub const Access = struct {
    cwd: Bytes = root,
    read: Bytes = root,
    write: Bytes = root,
    // A stored owner must reopen with its original working directory.
    anchor: Bytes = root,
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
    // Native hosts lend slices directly. Keep their requests free of the Wasm callback.
    upload: if (wasm) ?blocks.Upload else void = if (wasm) null else {},

    fn input(self: Request) blocks.Input {
        if (wasm and self.upload != null) return .{ .upload = self.upload.? };
        return .{ .bytes = self.a };
    }
};
pub const Status = enum(u32) { ok, conflict, no_match, ambiguous };
pub const Reply = struct {
    status: Status = .ok,
    data: Bytes = "",
    path: Bytes = "",
    revision: u32 = 0,
    start: u32 = 0,
    count: u32 = 0,
    whole: bool = false,
};

fn below(base: Bytes, path: Bytes) bool {
    return path.len > base.len and path[base.len] == '/' and std.mem.startsWith(u8, path, base);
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

fn glob(pattern: Bytes, name: Bytes, fuel: *u32) Error!bool {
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

fn canonical(path: Bytes) Error!void {
    if (path.len > max_path) return error.Limit;
    if (!std.mem.startsWith(u8, path, root)) return error.Denied;
    if (path.len == root.len) return;
    if (path[root.len] != '/') return error.Denied;
    if (std.mem.findAny(u8, path, "\x00\\") != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path[root.len + 1 ..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.Denied;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) return error.InvalidPath;
    }
}

fn allows(roots: Bytes, path: Bytes) bool {
    if (roots.len == 0) return false;
    // Every caller has already checked that path is canonical under the volume root.
    if (std.mem.eql(u8, roots, root)) return true;
    var it = std.mem.splitScalar(u8, roots, 0);
    while (it.next()) |prefix| {
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        if (path.len == prefix.len or path[prefix.len] == '/') return true;
    }
    return false;
}

fn subset(roots: Bytes, child: Bytes) Error!void {
    if (child.len > max_roots) return error.Limit;
    if (child.len == 0) return;
    var it = std.mem.splitScalar(u8, child, 0);
    while (it.next()) |path| {
        try canonical(path);
        if (!allows(roots, path)) return error.Denied;
    }
}

// Avoid wide integer multiplication helpers in the freestanding module. The hash is
// only a bucket selector. File identity always requires exact byte equality.
const Names = std.HashMapUnmanaged(Bytes, u32, struct {
    pub fn hash(_: @This(), name: Bytes) u64 {
        return std.hash.Fnv1a_64.hash(name);
    }

    pub fn eql(_: @This(), a: Bytes, b: Bytes) bool {
        return std.mem.eql(u8, a, b);
    }
}, std.hash_map.default_max_load_percentage);

pub const Volume = struct {
    // Borrowed names outlive removal. Charge them to the owner's name budget.
    const Entry = struct { name: Bytes, slot: u32 };

    space: blocks.Space,
    names: Names = .empty,
    retired: std.ArrayList(Bytes) = .empty,
    files: std.ArrayList(blocks.File) = .empty,
    last: Entry = .{ .name = "", .slot = 0 },
    revision: u32 = 1,
    name_bytes: u32 = 0,

    pub fn init(gpa: Allocator) Volume {
        return .{ .space = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Volume) void {
        const gpa = self.space.gpa;
        var it = self.names.keyIterator();
        while (it.next()) |path| gpa.free(path.*);
        for (self.retired.items) |name| gpa.free(name);
        self.retired.deinit(gpa);
        self.names.deinit(gpa);
        for (self.files.items) |*file| file.blocks.deinit(gpa);
        self.files.deinit(gpa);
        self.space.deinit();
    }

    fn isDir(self: *const Volume, path: Bytes) bool {
        return std.mem.eql(u8, path, root) or self.names.get(path) == directory;
    }

    fn reserveName(self: *Volume, path: Bytes) Error![]u8 {
        if (self.names.count() >= max_entries or path.len > (4 << 20) - self.name_bytes)
            return error.Limit;
        try self.names.ensureUnusedCapacity(self.space.gpa, 1);
        return self.space.gpa.dupe(u8, path);
    }

    // The owner drops the entire tree on a failed seed.
    fn seedParents(self: *Volume, path: Bytes) Error!void {
        var at: u32 = root.len + 1;
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const parent = path[0..i];
            at = @intCast(i + 1);
            if (self.isDir(parent)) continue;
            if (self.names.contains(parent)) return error.InvalidPath;
            const name = try self.reserveName(parent);
            self.names.putAssumeCapacityNoClobber(name, directory);
            self.name_bytes += @intCast(name.len);
        }
    }

    fn missing(self: *const Volume, path: Bytes) Error {
        var at: u32 = root.len + 1;
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const slot = self.names.get(path[0..i]) orelse return error.NotFound;
            if (slot != directory) return error.NotDirectory;
            at = @intCast(i + 1);
        }
        return error.NotFound;
    }

    fn namespace(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        if (r.op == .mkdtemp) return self.temporary(access, path);
        try canonical(path);
        const reading = r.op == .stat or r.op == .list or r.op == .glob or r.op == .copy;
        if (!allows(if (reading) access.read else access.write, path)) return error.Denied;
        // A rename can expose bytes under a different read grant.
        if (r.op == .rename and !allows(access.read, path)) return error.Denied;
        if (r.op == .glob) {
            if (path.len == root.len) return .{};
            return self.enumerate(access, r, path);
        }
        if (r.op == .list) {
            if (!self.isDir(path)) {
                if (self.names.contains(path)) return error.NotDirectory;
                return self.missing(path);
            }
            return self.enumerate(access, r, path);
        }
        if (r.op == .stat) {
            if (path.len == root.len) return .{ .path = root, .whole = true };
            const e = self.names.getEntry(path) orelse return self.missing(path);
            if (e.value_ptr.* == directory) return .{ .path = e.key_ptr.*, .whole = true };
            const file = self.files.items[e.value_ptr.*];
            return .{ .path = e.key_ptr.*, .count = file.size(), .revision = file.revision };
        }
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        if (r.op == .mkdir) return self.makeDirectory(access, path, r.whole);
        if (path.len == root.len) return error.Denied;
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
            try canonical(path);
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
        while (first > root.len) {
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
            const removed = self.names.fetchRemove(path[0..at]).?;
            self.name_bytes -= @intCast(at);
            self.space.gpa.free(removed.key);
        };
        while (true) {
            const name = try self.reserveName(path[0..at]);
            self.names.putAssumeCapacityNoClobber(name, directory);
            self.name_bytes += @intCast(at);
            if (at == path.len) {
                self.revision += 1;
                return .{ .path = name, .revision = self.revision };
            }
            at = std.mem.findScalarPos(u8, path, at + 1, '/') orelse path.len;
        }
    }

    fn enumerate(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        const base = if (r.op == .list) path else if (r.path[0] == '/') root else access.cwd;
        const gpa = self.space.gpa;
        var found: std.ArrayList(Bytes) = .empty;
        defer found.deinit(gpa);
        var len: u32 = 0;
        var fuel: u32 = 32 << 20;
        var it = self.names.keyIterator();
        while (it.next()) |key| {
            if (!below(base, key.*)) continue;
            const relative = key.*[base.len + 1 ..];
            if (r.op == .list) {
                if (std.mem.findScalar(u8, relative, '/') != null) continue;
            } else {
                if (!allows(access.read, key.*)) continue;
                if (!try glob(path[base.len + 1 ..], relative, &fuel)) continue;
            }
            if (found.items.len != 0) len += 1;
            len += @intCast(relative.len);
            try found.append(gpa, relative);
        }
        if (len == 0) return .{};
        const dest = switch (r.output) {
            .buffer => |buf| if (len <= buf.len) buf[0..len] else return error.Limit,
            .reserve => |res| (res.allocate(res.context, len) orelse return error.OutOfMemory)[0..len],
            .borrow => blk: {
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
        return .{ .data = dest, .count = @intCast(found.items.len) };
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
            try canonical(path);
            if (!allows(access.write, path) or path.len == root.len) return error.Denied;
            break :blk path;
        };
        const slot = self.names.get(source) orelse {
            const err = self.missing(source);
            if (r.op == .remove and r.start & 1 != 0 and err == error.NotFound) return .{};
            return err;
        };
        const dir = slot == directory;
        if (r.op == .remove) {
            if (!dir and r.start & 4 != 0) return error.NotDirectory;
            if (dir and r.start & 2 != 0) return error.IsDirectory;
            if (dir and !r.whole) {
                if (r.start & 4 == 0) return error.IsDirectory;
                if (self.hasChildren(source)) return error.NotEmpty;
            }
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
        var bytes = self.name_bytes;
        var retired: u32 = 0;
        var credit: u32 = 0;
        var buf: [max_path]u8 = undefined;
        var it = self.names.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.eql(u8, source, name) and !below(source, name)) continue;
            if (r.op != .copy) {
                const removed = next.remove(name);
                assert(removed);
                retired += 1;
            }
            if (r.op == .remove) continue;
            const slot = entry.value_ptr.*;
            const suffix = name[source.len..];
            if (suffix.len > max_path - dest.len) return error.Limit;
            const target = buf[0 .. dest.len + suffix.len];
            @memcpy(target[0..dest.len], dest);
            @memcpy(target[dest.len..], suffix);
            const value = if (r.op == .copy and slot != directory) slot + copied else slot;
            if (next.getPtr(target)) |existing| {
                if (r.op == .copy and r.start & 1 != 0) return error.Exists;
                if (existing.* == directory and slot != directory) return error.IsDirectory;
                if (existing.* != directory and slot == directory) return error.NotDirectory;
                if (existing.* != directory)
                    credit += @intCast(self.files.items[existing.*].live().len);
                existing.* = value;
            } else {
                if (next.count() >= max_entries or target.len > (4 << 20) - bytes)
                    return error.Limit;
                try next.ensureUnusedCapacity(gpa, 1);
                next.putAssumeCapacityNoClobber(try gpa.dupe(u8, target), value);
                bytes += @intCast(target.len);
            }
        }
        try self.retired.ensureUnusedCapacity(gpa, retired);
        try self.publish(next, credit);
        self.name_bytes = bytes;
        return .{ .revision = self.revision };
    }

    fn publish(self: *Volume, next: Names, credit: u32) Error!void {
        const gpa = self.space.gpa;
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
            file.* = .{ .revision = self.revision + 1 };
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
            const file = &self.files.items[slot];
            if (self.names.get(entry.key_ptr.*) != slot) file.revision = self.revision;
            entry.value_ptr.* = @intCast(files.items.len);
            files.appendAssumeCapacity(file.*);
            file.* = .{};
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
        self.last = .{ .name = "", .slot = 0 };
        assert(self.space.live <= blocks.max_pages);
    }

    fn insert(self: *Volume, path: Bytes, input: blocks.Input) Error!Bytes {
        const gpa = self.space.gpa;
        const parent = path[0..std.mem.findScalarLast(u8, path, '/').?];
        if (!self.isDir(parent)) return self.missing(path);
        const name = try self.reserveName(path);
        errdefer gpa.free(name);
        try self.files.ensureUnusedCapacity(gpa, 1);
        var file: blocks.File = .{ .revision = self.revision + 1 };
        errdefer file.blocks.deinit(gpa);
        try file.overwrite(&self.space, input);
        self.names.putAssumeCapacityNoClobber(name, @intCast(self.files.items.len));
        self.name_bytes += @intCast(name.len);
        self.files.appendAssumeCapacity(file);
        assert(self.files.items.len <= self.names.count());
        return name;
    }

    fn join(buf: *[max_path]u8, cwd: Bytes, path: Bytes) Error!Bytes {
        if (path.len >= max_path or cwd.len >= max_path - path.len) return error.Limit;
        const len = cwd.len + 1 + path.len;
        @memcpy(buf[0..cwd.len], cwd);
        buf[cwd.len] = '/';
        @memcpy(buf[cwd.len + 1 .. len], path);
        return buf[0..len];
    }

    /// Reply data lasts until the next call. Names remain valid until volume teardown.
    pub fn apply(self: *Volume, access: Access, r: Request) Error!Reply {
        if (r.op == .scope) {
            try subset(access.read, r.a);
            try subset(access.write, r.b);
            try canonical(r.path);
            if (!std.mem.eql(u8, access.cwd, r.path) and
                !allows(access.read, r.path) and !allows(access.write, r.path)) return error.Denied;
            if (!self.isDir(r.path)) return error.NotFound;
            return .{};
        }
        const cwd = access.cwd;
        if (r.path.len == 0) return error.InvalidPath;
        if ((r.op == .list or r.op == .stat) and std.mem.eql(u8, r.path, "."))
            return self.namespace(access, r, cwd);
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

    fn applyPath(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        if (@backingInt(r.op) >= @backingInt(Operation.stat) and r.op != .truncate)
            return self.namespace(access, r, path);
        const guarded = r.op == .edit or r.op == .all or r.op == .replace;
        const hit = std.mem.eql(u8, self.last.name, path);
        if (!hit) try canonical(path);
        const reading = r.op == .read or r.op == .text;
        if ((reading or guarded) and !allows(access.read, path)) return error.Denied;
        if (!reading and !allows(access.write, path)) return error.Denied;
        if (path.len == root.len) return if (r.op == .seed) error.InvalidPath else error.IsDirectory;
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
            break :existing e.name;
        } else missing: {
            if (guarded) return .{ .status = .conflict };
            if (r.op == .overwrite or r.op == .truncate) return self.missing(path);
            break :missing try self.insert(path, r.input());
        };
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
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

    // A receipt is not a grant. Check both rights even when the reference is stale.
    pub fn authorizeEdit(access: Access, path: Bytes) Error!void {
        try canonical(path);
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
        if (r.revision != file.revision) return .{ .status = .conflict };
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        const status = try self.change(file, r, true);
        if (status != .ok) return .{ .status = status };
        self.revision += 1;
        file.revision = self.revision;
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
