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
const host = @import("root");
const call = if (@hasDecl(host, "zembed_store_only") and host.zembed_store_only)
    Volume.applyStored
else
    Volume.apply;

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

pub const Entry = struct { path: Bytes, before: ?Bytes, after: ?Bytes };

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
        if (revision == 0 or count > 2 * files.max_entries) return error.InvalidRange;
        return .{ .cursor = cursor, .left = count, .revision = revision };
    }

    pub fn permitted(self: Iterator, access: files.Access) Error!bool {
        var check = self;
        var allowed = true;
        while (try check.next()) |entry| {
            if (!files.allows(access.read, entry.path) or !files.allows(access.write, entry.path))
                allowed = false;
        }
        return allowed;
    }

    pub fn next(self: *Iterator) Error!?Entry {
        if (self.left == 0) {
            if (self.cursor.rest.len != 0) return error.InvalidRange;
            return null;
        }
        const path = try self.cursor.required();
        if (!std.mem.lessThan(u8, self.previous, path)) return error.InvalidPath;
        self.previous = path;
        self.left -= 1;
        const before = try self.cursor.field();
        const after = try self.cursor.field();
        if (before == null and after == null) return error.InvalidRange;
        return .{ .path = path, .before = before, .after = after };
    }
};

// The directory prefix belongs only to private checkpoints, never to a review.
fn checkpoint(data: Bytes, stage: ?*Volume) Error!Iterator {
    if (data.len > limit) return error.Limit;
    var cursor: Cursor = .{ .rest = data };
    const dirs = try cursor.number();
    if (dirs > files.max_entries) return error.Limit;
    for (0..dirs) |_| {
        const path = try cursor.required();
        if (stage) |tree| try tree.seedDirectory(path);
    }
    return Iterator.init(cursor.rest);
}

fn read(tree: *Volume, path: Bytes) Error!Bytes {
    return (try call(tree, .{}, .{ .op = .read, .path = path, .end = files.max_file })).data;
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
    var record: Record = .{ .gpa = gpa };
    defer record.data.deinit(gpa);
    if (base == null) {
        try record.number(tree.names.count() - @as(u32, @intCast(tree.ordered.items.len)));
        var names = tree.names.iterator();
        while (names.next()) |entry| {
            if (entry.value_ptr.* == absent) try record.field(entry.key_ptr.*);
        }
    }
    var it = if (base) |data| try checkpoint(data, null) else null;
    try record.number(if (it) |i| i.revision else tree.revision);
    const at = record.data.items.len;
    try record.number(0);
    var count: u32 = 0;
    var old = if (it) |*i| try i.next() else null;
    var current = tree.ordered.items;
    while (old != null or current.len != 0) {
        const order = if (old == null) .gt else if (current.len == 0) .lt else std.mem.order(u8, old.?.path, current[0].name);
        const path = if (order == .lt) old.?.path else current[0].name;
        const before = if (order == .gt) null else old.?.after orelse return error.InvalidRange;
        const after = if (order == .lt) null else try read(tree, path);
        if (order != .gt) old = try it.?.next();
        if (order != .lt) current = current[1..];
        if (order == .eq and std.mem.eql(u8, before.?, after.?)) continue;
        if (base != null and !files.allows(access.read, path)) return error.Denied;
        try record.field(path);
        if (before) |bytes| try record.field(bytes) else try record.number(absent);
        if (after) |bytes| try record.field(bytes) else try record.number(absent);
        count += 1;
    }
    std.mem.writeInt(u32, record.data.items[at..][0..4], count, .little);
    return record.data.toOwnedSlice(gpa);
}

/// Seed a fresh volume. Discard partial state on every decoding or allocation error.
pub fn load(tree: *Volume, data: Bytes) Error!void {
    if (tree.revision != 1 or tree.names.count() != 0) return error.Unsupported;
    var stage = Volume.init(tree.space.gpa);
    errdefer stage.deinit();
    var it = try checkpoint(data, &stage);
    while (try it.next()) |entry| {
        if (entry.before != null) return error.InvalidRange;
        _ = try call(&stage, .{}, .{ .op = .seed, .path = entry.path, .a = entry.after.? });
    }
    stage.revision = it.revision;
    tree.deinit();
    tree.* = stage;
}

/// Recheck the parent under its owner lock. Never consult the mutable branch here.
pub fn apply(tree: *Volume, access: files.Access, data: Bytes) Error!files.Reply {
    var it = try Iterator.init(data);
    switch (plan.decide(it.revision, tree.revision, try it.permitted(access))) {
        .denied => return error.Denied,
        .conflict => return .{ .status = .conflict },
        .publish => {},
    }
    if (it.left == 0) return .{ .revision = tree.revision };
    if (tree.hasOpenHandles()) return error.Unsupported;
    if (tree.revision == absent) return error.Limit;
    // The volume already reserves a single write before it changes any bytes.
    if (it.left == 1) return write(tree, access, (try it.next()).?);
    const image = try encode(tree, .{}, null);
    defer tree.space.gpa.free(image);
    var stage = Volume.init(tree.space.gpa);
    defer stage.deinit();
    try load(&stage, image);
    stage.revision = 1;
    stage.next_descriptor = tree.next_descriptor;
    stage.name_bytes = tree.name_bytes;
    // Release slots before creating new names, even when a destination sorts first.
    for ([_]bool{ true, false }) |remove| {
        var pass = it;
        while (try pass.next()) |entry| {
            if ((entry.after == null) != remove) continue;
            const result = try write(&stage, access, entry);
            if (result.status != .ok) return result;
        }
    }
    stage.revision = tree.revision + 1;
    // Zig file references borrow names until owner teardown, even after publication.
    try stage.retired.ensureUnusedCapacity(tree.space.gpa, tree.retired.items.len);
    for (stage.retired.items) |*key| std.mem.swap(Bytes, key, tree.names.getKeyPtr(key.*).?);
    stage.retired.appendSliceAssumeCapacity(tree.retired.items);
    tree.retired.clearRetainingCapacity();
    for (stage.ordered.items) |*entry| {
        if (tree.names.getKeyPtr(entry.name)) |key| {
            std.mem.swap(Bytes, key, stage.names.getKeyPtr(entry.name).?);
            entry.name = stage.names.getKey(entry.name).?;
        }
    }
    stage.last = .{ .name = "", .slot = 0 };
    std.mem.swap(Volume, tree, &stage);
    return .{ .revision = tree.revision };
}

fn write(tree: *Volume, access: files.Access, entry: Entry) Error!files.Reply {
    if (entry.before) |bytes| {
        if (!std.mem.eql(u8, bytes, try read(tree, entry.path))) return .{ .status = .conflict };
    }
    const after = entry.after orelse return tree.removeReviewed(access, entry.path);
    return call(tree, access, .{
        .op = if (entry.before == null) .put else .overwrite,
        .path = entry.path,
        .a = after,
    });
}
