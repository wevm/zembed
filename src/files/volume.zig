//! One in-memory /work tree. The owner serializes calls and binds versions to its identity.
//! Specs core/002-volume and 003-files: a read and its revision are one observation. No host
//! I/O, reentry or suspension can intervene between the version check and publication.
const std = @import("std");
const blocks = @import("blocks.zig");
pub const forks = @import("fork.zig");
const patch = @import("patch.zig");
const search = @import("search.zig");
pub const storage = @import("storage.zig");
const wasm = @import("builtin").cpu.arch.isWasm();
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const root = "/work";
const directory = std.math.maxInt(u32);
pub const max_entries = 16384;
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
    glob = 16,
    grep,
    patch,
    rename,
    rm,
    open,
    read_handle,
    dup,
    close,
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
pub const Status = enum(u32) { ok, conflict, no_match, ambiguous, invalid_patch = 16 };
pub const Reply = struct {
    paths: []const Bytes = &.{},
    status: Status = .ok,
    data: Bytes = "",
    path: Bytes = "",
    revision: u32 = 0,
    start: u32 = 0,
    count: u32 = 0,
    whole: bool = false,
};

fn join(buf: *[max_path]u8, cwd: Bytes, name: Bytes) Error!Bytes {
    if (name.len >= max_path or cwd.len >= max_path - name.len) return error.Limit;
    const len = cwd.len + 1 + name.len;
    assert(len <= buf.len);
    assert(len > cwd.len);
    @memcpy(buf[0..cwd.len], cwd);
    buf[cwd.len] = '/';
    @memcpy(buf[cwd.len + 1 .. len], name);
    return buf[0..len];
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

pub fn allows(roots: Bytes, path: Bytes) bool {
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
    const Cursor = struct { entry: Entry, offset: u32 = 0, refs: u32 = 1 };

    space: blocks.Space,
    names: Names = .empty,
    files: std.ArrayList(blocks.File) = .empty,
    last: Entry = .{ .name = "", .slot = 0 },
    revision: u32 = 1,
    name_bytes: u32 = 0,
    // SDK observations borrow names for the owner's lifetime, even after unlink.
    retired: std.ArrayList(Bytes) = .empty,
    ordered: std.ArrayList(search.Entry) = .empty,
    descriptors: std.AutoHashMapUnmanaged(u32, *Cursor) = .empty,
    next_descriptor: u32 = 1,
    vacant: u32 = 0,
    results: search.Results = .{},
    changed: std.ArrayList(Bytes) = .empty,

    pub fn init(gpa: Allocator) Volume {
        return .{ .space = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Volume) void {
        const gpa = self.space.gpa;
        var cursors = self.descriptors.valueIterator();
        while (cursors.next()) |cursor| {
            cursor.*.refs -= 1;
            if (cursor.*.refs == 0) gpa.destroy(cursor.*);
        }
        self.descriptors.deinit(gpa);
        for (self.retired.items) |name| gpa.free(name);
        self.retired.deinit(gpa);
        self.ordered.deinit(gpa);
        self.results.data.deinit(gpa);
        self.changed.deinit(gpa);
        var it = self.names.keyIterator();
        while (it.next()) |path| gpa.free(path.*);
        self.names.deinit(gpa);
        for (self.files.items) |*file| file.blocks.deinit(gpa);
        self.files.deinit(gpa);
        self.space.deinit();
    }

    pub fn hasOpenHandles(self: *const Volume) bool {
        return self.descriptors.count() != 0;
    }

    fn link(self: *Volume, name: Bytes, slot: u32) void {
        const at = search.lower(self.ordered.items, name);
        self.ordered.insertAssumeCapacity(at, .{ .name = name, .slot = slot });
        self.names.putAssumeCapacityNoClobber(name, slot);
    }

    fn unlink(self: *Volume, name: Bytes) void {
        const at = search.lower(self.ordered.items, name);
        const old = self.ordered.orderedRemove(at);
        assert(std.mem.eql(u8, name, old.name));
        const removed = self.names.remove(name);
        assert(removed);
        self.retired.appendAssumeCapacity(old.name);
        self.last = .{ .name = "", .slot = 0 };
    }

    // F6. A detached slot cannot return to the free set while any description owns it.
    fn reap(self: *Volume, slot: u32) void {
        const file = &self.files.items[slot];
        assert(!file.vacant);
        file.orphan = true;
        var it = self.descriptors.valueIterator();
        while (it.next()) |cursor| if (cursor.*.entry.slot == slot) return;
        file.discard(&self.space);
        self.vacant += 1;
    }

    pub fn removeReviewed(self: *Volume, access: Access, path: Bytes) Error!Reply {
        assert(!self.hasOpenHandles());
        try authorizeEdit(access, path);
        const name = try self.editName(path);
        return self.remove(.{ .name = name, .slot = self.names.get(name).? });
    }

    fn remove(self: *Volume, source: Entry) Error!Reply {
        assert(self.revision < std.math.maxInt(u32));
        try self.retired.ensureUnusedCapacity(self.space.gpa, 1);
        self.unlink(source.name);
        self.reap(source.slot);
        self.revision += 1;
        return .{ .revision = self.revision };
    }

    fn move(self: *Volume, access: Access, source: Entry, r: Request) Error!Reply {
        if (r.op == .rm) return self.remove(source);
        const gpa = self.space.gpa;
        try self.retired.ensureUnusedCapacity(gpa, 2);
        if (r.a.len == 0) return error.InvalidPath;
        var buf: [max_path]u8 = undefined;
        const dest = if (r.a[0] == '/') r.a else try join(&buf, access.cwd, r.a);
        try canonical(dest);
        // F5. Check the destination before looking up any of its entries.
        if (!allows(access.write, dest)) return error.Denied;
        if (self.isDir(dest)) return error.InvalidPath;
        if (std.mem.eql(u8, dest, source.name)) return .{ .revision = self.revision };
        if (!self.isDir(dest[0..std.mem.findScalarLast(u8, dest, '/').?]))
            return error.NotFound;
        const target = self.names.get(dest);
        const name = if (target != null) self.names.getKey(dest).? else new: {
            if (dest.len > (4 << 20) - self.name_bytes) return error.Limit;
            const owned = try gpa.dupe(u8, dest);
            self.name_bytes += @intCast(owned.len);
            break :new owned;
        };
        self.unlink(source.name);
        if (target) |slot| {
            self.names.getPtr(name).?.* = source.slot;
            self.ordered.items[search.lower(self.ordered.items, name)].slot = source.slot;
            self.reap(slot);
        } else self.link(name, source.slot);
        self.revision += 1;
        return .{ .revision = self.revision };
    }

    fn register(self: *Volume, cursor: *Cursor) Error!Reply {
        if (self.descriptors.count() >= 4096 or self.next_descriptor == 0) return error.Limit;
        const id = self.next_descriptor;
        try self.descriptors.putNoClobber(self.space.gpa, id, cursor);
        self.next_descriptor +%= 1;
        return .{ .count = id };
    }

    // F4. Each open owns an independent position, even on the same inode.
    fn open(self: *Volume, entry: Entry) Error!Reply {
        const cursor = try self.space.gpa.create(Cursor);
        errdefer self.space.gpa.destroy(cursor);
        cursor.* = .{ .entry = entry };
        return self.register(cursor);
    }

    fn handle(self: *Volume, access: Access, r: Request) Error!Reply {
        const cursor = self.descriptors.get(r.revision) orelse return error.NotFound;
        if (!allows(access.read, cursor.entry.name)) return error.Denied;
        const slot = cursor.entry.slot;
        const file = &self.files.items[slot];
        assert(!file.vacant);
        assert(cursor.refs > 0);
        if (r.op == .close) {
            const removed = self.descriptors.remove(r.revision);
            assert(removed);
            cursor.refs -= 1;
            if (cursor.refs == 0) {
                self.space.gpa.destroy(cursor);
                if (file.orphan) self.reap(slot);
            }
            return .{};
        }
        if (r.op == .dup) {
            const reply = try self.register(cursor);
            cursor.refs += 1;
            return reply;
        }
        // F1, F2. Read the live inode, never the current binding or an old byte copy.
        const start = @min(if (r.whole) r.start else cursor.offset, file.size());
        const end = @min(start +| r.end, file.size());
        const data = try file.range(&self.space, start, end, r.output);
        // F3. A short read advances every alias only after the output fits.
        if (!r.whole) cursor.offset += end - start;
        return .{ .data = data };
    }

    fn applyPatch(self: *Volume, access: Access, path: Bytes, r: Request) Error!Reply {
        if (r.revision != self.revision) return .{ .status = .conflict };
        if (self.revision == std.math.maxInt(u32) or r.a.len > max_file) return error.Limit;
        if (!blocks.validText(r.a)) return .{ .status = .invalid_patch };
        const gpa = self.space.gpa;
        const Change = struct { slot: u32, file: blocks.File = .{} };
        var staged: std.ArrayList(Change) = .empty;
        defer {
            for (staged.items) |*change_| change_.file.discard(&self.space);
            staged.deinit(gpa);
        }
        self.results.reset();
        self.changed.clearRetainingCapacity();
        var input = r.a;
        var buf: [max_path]u8 = undefined;
        while (patch.next(&input) catch return .{ .status = .invalid_patch }) |section| {
            if (staged.items.len == 256) return error.Limit;
            const name = try join(&buf, path, section.path);
            try canonical(name);
            if (!allows(access.write, name)) return error.Denied;
            const entry = self.names.getEntry(name) orelse return .{ .status = .no_match };
            const slot = entry.value_ptr.*;
            if (slot == directory) return error.InvalidPath;
            for (staged.items) |old| if (old.slot == slot) return .{ .status = .invalid_patch };
            const file = &self.files.items[slot];
            try file.checkText();
            const original = try file.range(&self.space, 0, file.size(), .borrow);
            const replacement = section.apply(gpa, original) catch |err| switch (err) {
                error.InvalidPatch => return .{ .status = .invalid_patch },
                error.NoMatch => return .{ .status = .no_match },
                else => |e| return e,
            };
            defer gpa.free(replacement);
            try self.changed.append(gpa, entry.key_ptr.*);
            try self.results.append(gpa, name, null);
            const next = try staged.addOne(gpa);
            next.* = .{ .slot = slot };
            try next.file.overwrite(&self.space, .{ .bytes = replacement });
        }
        if (staged.items.len == 0) return .{ .status = .invalid_patch };
        // Publication cannot fail. The same cleanup now drops the replaced pages.
        for (staged.items) |*item| std.mem.swap(blocks.File, &self.files.items[item.slot], &item.file);
        self.revision += 1;
        return .{ .paths = self.changed.items, .data = self.results.data.items, .count = @intCast(staged.items.len), .revision = self.revision };
    }

    fn isDir(self: *const Volume, path: Bytes) bool {
        return std.mem.eql(u8, path, root) or self.names.get(path) == directory;
    }

    fn less(_: void, a: Bytes, b: Bytes) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// Append visible children in byte order, including empty seeded directories.
    /// Names borrow the volume. The caller owns the list and supplies a canonical directory.
    pub fn children(self: *Volume, access: Access, dir: Bytes, gpa: Allocator, names: *std.ArrayList(Bytes)) Error!void {
        assert(names.items.len == 0);
        try canonical(dir);
        if (!allows(access.read, dir)) return error.Denied;
        if (!self.isDir(dir)) return error.NotFound;
        var it = self.names.keyIterator();
        while (it.next()) |entry| {
            const path = entry.*;
            if (path.len <= dir.len or path[dir.len] != '/' or
                !std.mem.startsWith(u8, path, dir)) continue;
            const name = path[dir.len + 1 ..];
            if (name[0] == '.' or std.mem.findScalar(u8, name, '/') != null) continue;
            try names.append(gpa, name);
        }
        std.sort.heap(Bytes, names.items, {}, less);
    }

    /// Direct ls borrows the volume's search buffer until the next call.
    pub fn list(self: *Volume, access: Access, operand: Bytes) Error!Reply {
        if (operand.len == 0) return error.InvalidPath;
        var buf: [max_path]u8 = undefined;
        const dir = if (std.mem.eql(u8, operand, ".")) access.cwd else if (operand[0] == '/')
            operand
        else
            try join(&buf, access.cwd, operand);
        const gpa = self.space.gpa;
        var names: std.ArrayList(Bytes) = .empty;
        defer names.deinit(gpa);
        self.children(access, dir, gpa, &names) catch |err| switch (err) {
            error.NotFound => if (self.names.contains(dir)) try names.append(gpa, operand) else return err,
            else => return err,
        };
        self.results.reset();
        const data = &self.results.data;
        for (names.items) |name| {
            try data.appendSlice(gpa, name);
            try data.append(gpa, '\n');
            // The inspection job rejects an oversized reply before exposing any prefix.
            if (data.items.len > 16384) break;
        }
        return .{ .data = data.items };
    }

    fn reserveName(self: *Volume, path: Bytes) Error![]u8 {
        if (self.names.count() >= max_entries or path.len > (4 << 20) - self.name_bytes)
            return error.Limit;
        try self.names.ensureUnusedCapacity(self.space.gpa, 1);
        return self.space.gpa.dupe(u8, path);
    }

    // A checkpoint also retains directories whose last file disappeared.
    pub fn seedDirectory(self: *Volume, path: Bytes) Error!void {
        try canonical(path);
        if (path.len == root.len or self.names.contains(path)) return error.InvalidPath;
        const name = try self.reserveName(path);
        self.names.putAssumeCapacityNoClobber(name, directory);
        self.name_bytes += @intCast(name.len);
    }

    // Only seeds can introduce directories. The owner drops the entire tree on a failed seed.
    fn seedParents(self: *Volume, path: Bytes) Error!void {
        var at: u32 = root.len + 1;
        while (std.mem.findScalarPos(u8, path, at, '/')) |i| {
            const parent = path[0..i];
            at = @intCast(i + 1);
            if (self.isDir(parent)) continue;
            try self.seedDirectory(parent);
        }
    }

    fn insert(self: *Volume, path: Bytes, input: blocks.Input) Error!Bytes {
        const gpa = self.space.gpa;
        const parent = path[0..std.mem.findScalarLast(u8, path, '/').?];
        if (!self.isDir(parent)) return error.NotFound;
        const name = try self.reserveName(path);
        errdefer gpa.free(name);
        try self.ordered.ensureUnusedCapacity(gpa, 1);
        if (self.vacant == 0) {
            if (self.files.items.len == max_entries) return error.Limit;
            try self.files.ensureUnusedCapacity(gpa, 1);
        }
        var file: blocks.File = .{};
        errdefer file.blocks.deinit(gpa);
        try file.overwrite(&self.space, input);
        const slot: u32 = if (self.vacant == 0) next: {
            self.files.appendAssumeCapacity(file);
            break :next @intCast(self.files.items.len - 1);
        } else reuse: {
            for (self.files.items, 0..) |*old, i| {
                if (!old.vacant) continue;
                old.* = file;
                self.vacant -= 1;
                break :reuse @intCast(i);
            }
            unreachable;
        };
        self.link(name, slot);
        self.name_bytes += @intCast(name.len);
        return name;
    }

    fn cachedRelative(self: *const Volume, cwd: Bytes, path: Bytes) bool {
        const last = self.last.name;
        if (last.len <= cwd.len or last[cwd.len] != '/') return false;
        return std.mem.eql(u8, last[cwd.len + 1 ..], path) and std.mem.startsWith(u8, last, cwd);
    }

    /// Reply data lasts until the next call. Names remain valid until volume teardown.
    pub fn apply(self: *Volume, access: Access, r: Request) Error!Reply {
        // Keep one dispatch path in the size-limited Wasm bridge. The cache holds no grant.
        const reading = r.op == .read or r.op == .text;
        if (!wasm and (reading or r.op == .append or r.op == .edit) and r.path.len != 0 and
            (std.mem.eql(u8, self.last.name, r.path) or
                (r.op != .edit and self.cachedRelative(access.cwd, r.path))))
        {
            const path = self.last.name;
            if (r.op != .append and !allows(access.read, path)) return error.Denied;
            if (!reading and !allows(access.write, path)) return error.Denied;
            if (r.op == .edit and r.revision != self.revision) return .{ .status = .conflict };
            if (r.a.len > max_file or r.b.len > max_file) return error.Limit;
            const file = &self.files.items[self.last.slot];
            if (reading) {
                var reply = try @call(.always_inline, read, .{ self, file, r });
                if (r.op == .text) {
                    reply.path = path;
                    reply.revision = self.revision;
                }
                return reply;
            }
            if (self.revision == std.math.maxInt(u32)) return error.Limit;
            if (r.op == .append) {
                try file.append(&self.space, r.a);
            } else {
                const status = try self.change(file, r, false);
                if (status != .ok) return .{ .status = status };
            }
            self.revision += 1;
            return .{ .path = path, .revision = self.revision };
        }
        return self.applyMode(access, r, false);
    }

    /// Stored edits detach changed pages before the codec compares their addresses.
    pub fn applyStored(self: *Volume, access: Access, r: Request) Error!Reply {
        return self.applyMode(access, r, true);
    }

    fn applyMode(self: *Volume, access: Access, r: Request, comptime stored: bool) Error!Reply {
        switch (r.op) {
            .read_handle, .dup, .close => return self.handle(access, r),
            else => {},
        }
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
        if (!wasm) {
            if (!relative) return self.applyPath(access, r, r.path, stored);
            if (self.cachedRelative(cwd, r.path))
                return self.applyPath(access, r, self.last.name, stored);
            return self.joined(access, r, stored);
        }
        var buf: [max_path]u8 = undefined;
        const path = if (!relative) r.path else try join(&buf, cwd, r.path);
        return self.applyPath(access, r, path, stored);
    }

    // Keep the 4 KiB stack probe off cached appends, even when the buffer needs no fill.
    noinline fn joined(self: *Volume, access: Access, r: Request, comptime stored: bool) Error!Reply {
        var buf: [max_path]u8 = undefined;
        return self.applyPath(access, r, try join(&buf, access.cwd, r.path), stored);
    }

    fn applyPath(self: *Volume, access: Access, r: Request, path: Bytes, comptime stored: bool) Error!Reply {
        const guarded = r.op == .edit or r.op == .all or r.op == .replace;
        const hit = std.mem.eql(u8, self.last.name, path);
        if (!hit) try canonical(path);
        if (r.op == .glob or r.op == .grep or r.op == .patch) {
            if (!allows(access.read, path)) return error.Denied;
            if (!self.isDir(path)) return error.NotFound;
            if (r.op == .patch) return self.applyPatch(access, path, r);
            if (r.a.len > max_path) return error.Limit;
            if (r.a.len == 0 or !blocks.validText(r.a)) return error.InvalidText;
            const whole = try search.scan(self, path, r);
            return .{ .data = self.results.data.items, .count = self.results.count, .whole = whole };
        }
        const reading = r.op == .read or r.op == .text or r.op == .open;
        // A rename can make the source bytes visible under a different read grant.
        if ((reading or guarded or r.op == .rename) and !allows(access.read, path))
            return error.Denied;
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
            if (r.op == .open) return self.open(e);
            var reply = try self.read(&self.files.items[e.slot], r);
            // Only a text observation needs an owned path on the far side of the bridge.
            if (r.op == .text) {
                reply.path = e.name;
                reply.revision = self.revision;
            }
            return reply;
        }
        if (self.revision == std.math.maxInt(u32)) return error.Limit;
        if (r.op == .rm or r.op == .rename)
            return self.move(access, entry orelse return error.NotFound, r);
        if (r.op == .create and !blocks.validText(r.a)) return error.InvalidText;
        const name = if (entry) |e| existing: {
            if (r.op == .seed) return error.InvalidPath;
            if (r.op == .create or r.op == .put) return .{ .status = .conflict };
            const status = try self.change(&self.files.items[e.slot], r, stored);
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
    pub fn authorizeEdit(access: Access, path: Bytes) Error!void {
        try canonical(path);
        if (!allows(access.read, path) or !allows(access.write, path)) return error.Denied;
    }

    // A saved edit can outlive its path. Zig callers borrow names until owner teardown.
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

    fn editName(self: *Volume, path: Bytes) Error!Bytes {
        const entry = self.names.getEntry(path) orelse return error.NotFound;
        if (entry.value_ptr.* == directory) return error.InvalidPath;
        return entry.key_ptr.*;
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
