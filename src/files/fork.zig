//! Private roots and immutable reviews. Only the SDK can associate a review with an owner.
//! Images contain named files in byte order, never descriptors, tools or host grants.
const std = @import("std");
const files = @import("volume.zig");
const plan = @import("fork_plan.zig");
const Volume = files.Volume;
const Error = files.Error;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const absent = std.math.maxInt(u32);
const limit = 16 << 20;

const Record = struct {
    gpa: Allocator,
    data: std.ArrayList(u8) = .empty,

    fn number(self: *Record, value: u32) Error!void {
        if (self.data.items.len > limit - 4) return error.Limit;
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.data.appendSlice(self.gpa, &buf);
    }

    fn field(self: *Record, value: Bytes) Error!void {
        try self.number(@intCast(value.len));
        if (value.len > limit - self.data.items.len) return error.Limit;
        try self.data.appendSlice(self.gpa, value);
    }
};

const Cursor = struct {
    rest: Bytes,

    fn number(self: *Cursor) Error!u32 {
        if (self.rest.len < 4) return error.InvalidRange;
        const value = std.mem.readInt(u32, self.rest[0..4], .little);
        self.rest = self.rest[4..];
        return value;
    }

    fn field(self: *Cursor) Error!?Bytes {
        const len = try self.number();
        if (len == absent) return null;
        if (len > self.rest.len) return error.InvalidRange;
        const value = self.rest[0..len];
        self.rest = self.rest[len..];
        return value;
    }

    fn required(self: *Cursor) Error!Bytes {
        return try self.field() orelse error.InvalidRange;
    }
};

pub const Entry = struct { path: Bytes, before: ?Bytes, after: Bytes };

/// Views borrow from a review until its owner releases it.
pub const Iterator = struct {
    cursor: Cursor,
    left: u32,
    revision: u32,
    previous: Bytes = "",

    pub fn init(data: Bytes) Error!Iterator {
        if (data.len > limit) return error.Limit;
        var cursor: Cursor = .{ .rest = data };
        const revision = try cursor.number();
        const count = try cursor.number();
        if (revision == 0 or count > 16384) return error.InvalidRange;
        return .{ .cursor = cursor, .left = count, .revision = revision };
    }

    pub fn next(self: *Iterator) Error!?Entry {
        if (self.left == 0) {
            if (self.cursor.rest.len != 0) return error.InvalidRange;
            return null;
        }
        const path = try self.cursor.required();
        if (!less({}, self.previous, path)) return error.InvalidPath;
        self.previous = path;
        self.left -= 1;
        return .{ .path = path, .before = try self.cursor.field(), .after = try self.cursor.required() };
    }
};

fn less(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

fn read(tree: *Volume, path: Bytes) Error!Bytes {
    return (try tree.apply(.{}, .{ .op = .read, .path = path, .end = files.max_file })).data;
}

/// Null base selects a private checkpoint. The caller owns the resulting bytes.
pub fn encode(tree: *Volume, access: files.Access, base: ?Bytes) Error![]u8 {
    // Decide before comparing bytes. Otherwise an empty diff can reveal a write-only value.
    if (base != null and access.write.len != 0) {
        var roots = std.mem.splitScalar(u8, access.write, 0);
        while (roots.next()) |root| {
            const readable = files.allows(access.read, root);
            switch (plan.authorize(readable)) {
                .denied => return error.Denied,
                .conflict => return error.Unsupported,
                .publish => {},
            }
        }
    }
    const gpa = tree.space.gpa;
    const paths = try gpa.alloc(Bytes, tree.names.count());
    defer gpa.free(paths);
    var n: u32 = 0;
    var names = tree.names.iterator();
    while (names.next()) |entry| {
        if (entry.value_ptr.* == absent) continue;
        paths[n] = entry.key_ptr.*;
        n += 1;
    }
    // Names are unique. Heap sort needs neither stable ordering nor a merge buffer.
    std.sort.heap(Bytes, paths[0..n], {}, less);
    var record: Record = .{ .gpa = gpa };
    defer record.data.deinit(gpa);
    var it = if (base) |data| try Iterator.init(data) else null;
    try record.number(if (it) |i| i.revision else tree.revision);
    try record.number(0);
    var count: u32 = 0;
    var old = if (it) |*i| try i.next() else null;
    for (paths[0..n]) |path| {
        const after = try read(tree, path);
        const before = if (old) |e| switch (std.mem.order(u8, e.path, path)) {
            .lt => return error.Unsupported,
            .eq => blk: {
                old = try it.?.next();
                if (std.mem.eql(u8, e.after, after)) continue;
                break :blk e.after;
            },
            .gt => null,
        } else null;
        if (base != null and !files.allows(access.read, path)) return error.Denied;
        try record.field(path);
        if (before) |bytes| try record.field(bytes) else try record.number(absent);
        try record.field(after);
        count += 1;
    }
    if (old != null) return error.Unsupported;
    std.mem.writeInt(u32, record.data.items[4..8], count, .little);
    return record.data.toOwnedSlice(gpa);
}

/// Seed a fresh volume. Discard partial state on every decoding or allocation error.
pub fn load(tree: *Volume, data: Bytes) Error!void {
    if (tree.revision != 1 or tree.names.count() != 0) return error.Unsupported;
    var stage = Volume.init(tree.space.gpa);
    errdefer stage.deinit();
    var it = try Iterator.init(data);
    while (try it.next()) |entry| {
        if (entry.before != null) return error.InvalidRange;
        _ = try stage.apply(.{}, .{ .op = .seed, .path = entry.path, .a = entry.after });
    }
    stage.revision = it.revision;
    tree.deinit();
    tree.* = stage;
}

/// Recheck the parent under its owner lock. Never consult the mutable branch here.
pub fn apply(tree: *Volume, access: files.Access, data: Bytes) Error!files.Reply {
    var it = try Iterator.init(data);
    var check = it;
    var allowed = true;
    while (try check.next()) |entry| {
        if (!files.allows(access.read, entry.path) or !files.allows(access.write, entry.path))
            allowed = false;
    }
    switch (plan.decide(it.revision, tree.revision, allowed)) {
        .denied => return error.Denied,
        .conflict => return .{ .status = .conflict },
        .publish => {},
    }
    if (it.left == 0) return .{ .revision = tree.revision };
    if (tree.revision == absent) return error.Limit;
    // The volume already reserves a single write before it changes any bytes.
    if (it.left == 1) return write(tree, access, (try it.next()).?);
    const image = try encode(tree, .{}, null);
    defer tree.space.gpa.free(image);
    var stage = Volume.init(tree.space.gpa);
    defer stage.deinit();
    try load(&stage, image);
    stage.revision = 1;
    while (try it.next()) |entry| {
        const result = try write(&stage, access, entry);
        if (result.status != .ok) return result;
    }
    stage.revision = tree.revision + 1;
    // Zig file references borrow names until owner teardown, even after publication.
    var keys = tree.names.keyIterator();
    while (keys.next()) |key| std.mem.swap(Bytes, key, stage.names.getKeyPtr(key.*).?);
    stage.last = .{ .name = "", .slot = 0 };
    std.mem.swap(Volume, tree, &stage);
    return .{ .revision = tree.revision };
}

fn write(tree: *Volume, access: files.Access, entry: Entry) Error!files.Reply {
    if (entry.before) |bytes| {
        if (!std.mem.eql(u8, bytes, try read(tree, entry.path))) return .{ .status = .conflict };
    }
    return tree.apply(access, .{
        .op = if (entry.before == null) .put else .overwrite,
        .path = entry.path,
        .a = entry.after,
    });
}
