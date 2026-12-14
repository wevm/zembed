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
pub const Error = blocks.Error || error{ Denied, InvalidPath, NotFound, Unsupported };

/// Canonical roots separated by NUL. An empty list grants nothing.
pub const Access = struct {
    cwd: Bytes = root,
    read: Bytes = root,
    write: Bytes = root,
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
    // Names and slot numbers are stable. A hash table entry or a file pointer is not.
    const Entry = struct { name: Bytes, slot: u32 };

    space: blocks.Space,
    names: Names = .empty,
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

    // Only seeds can introduce directories. The owner drops the entire tree on a failed seed.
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

    fn insert(self: *Volume, path: Bytes, input: blocks.Input) Error!Bytes {
        const gpa = self.space.gpa;
        const parent = path[0..std.mem.findScalarLast(u8, path, '/').?];
        if (!self.isDir(parent)) return error.NotFound;
        const name = try self.reserveName(path);
        errdefer gpa.free(name);
        try self.files.ensureUnusedCapacity(gpa, 1);
        var file: blocks.File = .{};
        errdefer file.blocks.deinit(gpa);
        try file.overwrite(&self.space, input);
        self.names.putAssumeCapacityNoClobber(name, @intCast(self.files.items.len));
        self.name_bytes += @intCast(name.len);
        self.files.appendAssumeCapacity(file);
        assert(self.files.items.len <= self.names.count());
        return name;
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
        const path = if (!relative) r.path else joined: {
            const len = cwd.len + 1 + r.path.len;
            @memcpy(buf[0..cwd.len], cwd);
            buf[cwd.len] = '/';
            @memcpy(buf[cwd.len + 1 .. len], r.path);
            break :joined buf[0..len];
        };
        return self.applyPath(access, r, path);
    }

    fn applyPath(self: *Volume, access: Access, r: Request, path: Bytes) Error!Reply {
        const guarded = r.op == .edit or r.op == .all or r.op == .replace;
        const hit = std.mem.eql(u8, self.last.name, path);
        if (!hit) try canonical(path);
        const reading = r.op == .read or r.op == .text;
        if ((reading or guarded) and !allows(access.read, path)) return error.Denied;
        if (!reading and !allows(access.write, path)) return error.Denied;
        if (path.len == root.len) return error.InvalidPath;
        if (guarded and r.revision != self.revision) return .{ .status = .conflict };
        if (r.a.len > max_file or r.b.len > max_file) return error.Limit;
        if (wasm and r.upload != null) {
            if (r.op != .put and r.op != .overwrite and r.op != .seed) return error.Unsupported;
            if (r.upload.?.len > max_file) return error.Limit;
        }
        if (r.op == .seed) try self.seedParents(path);
        const entry: ?Entry = if (hit) self.last else if (self.names.getEntry(path)) |e| found: {
            if (e.value_ptr.* == directory) return error.InvalidPath;
            self.last = .{ .name = e.key_ptr.*, .slot = e.value_ptr.* };
            break :found self.last;
        } else null;
        if (reading) {
            const e = entry orelse return error.NotFound;
            var reply = try self.read(&self.files.items[e.slot], r);
            // Only a text observation needs an owned path on the far side of the bridge.
            if (r.op == .text) {
                reply.path = e.name;
                reply.revision = self.revision;
            }
            return reply;
        }
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        if (r.op == .create and !blocks.validText(r.a)) return error.InvalidText;
        const name = if (entry) |e| existing: {
            if (r.op == .seed) return error.InvalidPath;
            if (r.op == .create or r.op == .put) return .{ .status = .conflict };
            const status = try self.change(&self.files.items[e.slot], r, false);
            if (status != .ok) return .{ .status = status };
            break :existing e.name;
        } else missing: {
            if (guarded) return .{ .status = .conflict };
            if (r.op == .overwrite) return error.NotFound;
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
    pub fn authorizeEdit(self: *Volume, access: Access, path: Bytes) Error!Bytes {
        try canonical(path);
        if (!allows(access.read, path) or !allows(access.write, path)) return error.Denied;
        const entry = self.names.getEntry(path) orelse return error.NotFound;
        if (entry.value_ptr.* == directory) return error.InvalidPath;
        return entry.key_ptr.*;
    }

    // An edit on a stored file must detach the changed pages even at equal width.
    pub fn editStored(self: *Volume, name: Bytes, r: Request) Error!Reply {
        assert(r.op == .edit or r.op == .all);
        if (r.revision != self.revision) return .{ .status = .conflict };
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        const status = try self.change(&self.files.items[self.names.get(name).?], r, true);
        if (status != .ok) return .{ .status = status };
        self.revision += 1;
        return .{ .path = name, .revision = self.revision };
    }

    fn change(self: *Volume, file: *blocks.File, r: Request, comptime stored: bool) Error!Status {
        if (r.op == .append) {
            try file.append(&self.space, r.a);
            return .ok;
        }
        if (r.op == .overwrite) {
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
