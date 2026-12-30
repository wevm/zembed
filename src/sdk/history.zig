//! Git objects and an index rebuilt from GitHub's REST replies, for the `.git` directory that
//! `github.zig` serves. Trees and blobs rebuild exactly. GitHub reports a commit's times in
//! UTC, so `commitText` tries each time zone in use until the bytes have the commit's name. A
//! signed commit rebuilds from the payload GitHub verified. A commit with a header the API
//! leaves out, such as `mergetag`, matches no try and keeps UTC times without that header.
//! Every function here is pure: `github.zig` makes the requests and checks the names.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Oid = [20]u8;
pub const Kind = enum { blob, tree, commit };

pub const mode_tree: u32 = 0o40000;
pub const mode_link: u32 = 0o120000;
pub const mode_submodule: u32 = 0o160000;

/// A commit as a `commits` reply holds it.
pub const CommitJson = struct {
    author: Person,
    committer: Person,
    message: Bytes,
    tree: struct { sha: Bytes },
    verification: struct { payload: ?Bytes = null, signature: ?Bytes = null } = .{},

    pub const Person = struct { name: Bytes = "", email: Bytes = "", date: Bytes };
};
pub const ParentJson = struct { sha: Bytes };

/// Minutes east of UTC of the zones in use, with the most common ones first.
const zones = [_]i32{
    0,   -480, -420, 60,   120,  -300, -240, 480,  330,  540,  -360, 180, 600, 660, 420,
    780, -180, 720,  300,  240,  210,  270,  345,  360,  390,  525,  570, 630, 765, 825,
    840, -60,  -120, -150, -210, -540, -570, -600, -660, -720,
};

/// The name Git gives an object: the SHA-1 of its header and its bytes.
pub fn name(kind: Kind, data: Bytes) Oid {
    var hash = std.crypto.hash.Sha1.init(.{});
    var buffer: [32]u8 = undefined;
    hash.update(header(&buffer, kind, data.len));
    hash.update(data);
    var out: Oid = undefined;
    hash.final(&out);
    return out;
}

fn header(buffer: *[32]u8, kind: Kind, len: u64) Bytes {
    const text = std.fmt.bufPrint(buffer, "{t} {d}\x00", .{ kind, len }) catch unreachable;
    assert(text.len >= 7);
    return text;
}

pub fn parseOid(text: Bytes) ?Oid {
    if (text.len != 40) return null;
    var out: Oid = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

/// The bytes of commit `oid`, which `arena` owns. Null for a date GitHub never sends.
pub fn commitText(
    arena: Allocator,
    oid: Oid,
    json: CommitJson,
    parents: []const ParentJson,
) Allocator.Error!?Bytes {
    if (json.verification.payload) |payload| if (json.verification.signature) |signature| {
        if (try signedText(arena, oid, payload, signature)) |text| return text;
    };
    const written = seconds(json.author.date) orelse return null;
    const committed = seconds(json.committer.date) orelse return null;
    var head: std.ArrayList(u8) = .empty;
    try head.print(arena, "tree {s}\n", .{json.tree.sha});
    for (parents) |parent| try head.print(arena, "parent {s}\n", .{parent.sha});
    // One person at one moment used one zone, which spares a merge the search over pairs.
    const single = written == committed and std.mem.eql(u8, json.author.email, json.committer.email);
    for ([_]bool{ true, false }) |same| {
        if (!same and single) break;
        for (zones) |theirs| for (zones) |ours| {
            if ((theirs == ours) != same) continue;
            // GitHub drops the newline that ends most messages.
            for ([_]Bytes{ "\n", "" }) |end| {
                const text = try unsignedText(arena, head.items, json, .{ written, committed }, .{ theirs, ours }, end);
                if (std.mem.eql(u8, &name(.commit, text), &oid)) return text;
                arena.free(text);
            }
        };
    }
    return try unsignedText(arena, head.items, json, .{ written, committed }, .{ 0, 0 }, "\n");
}

/// Whether commit `text` starts with a `tree` line and any `parent` lines that each hold an
/// object's name.
pub fn namesObjects(text: Bytes) bool {
    if (text.len < 46 or !std.mem.startsWith(u8, text, "tree ") or text[45] != '\n') return false;
    if (parseOid(text[5..45]) == null) return false;
    var lines = std.mem.splitScalar(u8, text[46..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "parent ")) break;
        if (parseOid(line[7..]) == null) return false;
    }
    return true;
}

fn unsignedText(
    arena: Allocator,
    head: Bytes,
    json: CommitJson,
    times: [2]i64,
    offsets: [2]i32,
    end: Bytes,
) Allocator.Error!Bytes {
    assert(head.len > 40);
    var authored: [5]u8 = undefined;
    var committed: [5]u8 = undefined;
    return arena.print("{s}author {s} <{s}> {d} {s}\ncommitter {s} <{s}> {d} {s}\n\n{s}{s}", .{
        head,
        json.author.name,
        json.author.email,
        times[0],
        zoneText(&authored, offsets[0]),
        json.committer.name,
        json.committer.email,
        times[1],
        zoneText(&committed, offsets[1]),
        json.message,
        end,
    });
}

// The signature is the last header, and each of its lines after the first starts with a space.
fn signedText(arena: Allocator, oid: Oid, payload: Bytes, signature: Bytes) Allocator.Error!?Bytes {
    const split = std.mem.find(u8, payload, "\n\n") orelse return null;
    const trimmed = std.mem.trimEnd(u8, signature, "\n");
    for ([_]Bytes{ "", "\n", "\n\n" }) |tail| {
        const folded = try std.mem.replaceOwned(u8, arena, try arena.print("{s}{s}", .{ trimmed, tail }), "\n", "\n ");
        for ([_]Bytes{ "", "\n" }) |end| {
            const text = try arena.print("{s}\ngpgsig {s}{s}{s}", .{ payload[0..split], folded, payload[split..], end });
            if (std.mem.eql(u8, &name(.commit, text), &oid)) return text;
        }
    }
    return null;
}

fn zoneText(out: *[5]u8, minutes: i32) Bytes {
    const span: u32 = @abs(minutes);
    assert(span < 24 * 60);
    const sign: u8 = if (minutes < 0) '-' else '+';
    return std.fmt.bufPrint(out, "{c}{d:0>2}{d:0>2}", .{ sign, span / 60, span % 60 }) catch unreachable;
}

/// Seconds since the epoch of `2026-12-28T00:00:00Z`, the one form GitHub sends.
fn seconds(text: Bytes) ?i64 {
    if (text.len != 20 or text[19] != 'Z') return null;
    var part: [6]i64 = undefined;
    for ([_]u8{ 0, 5, 8, 11, 14, 17 }, [_]u8{ 4, 2, 2, 2, 2, 2 }, &part) |at, len, *slot| {
        slot.* = std.fmt.parseInt(u32, text[at..][0..len], 10) catch return null;
    }
    const year, const month, const day, const hour, const minute, const second = part;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    // Count years from March, so a leap day ends its year.
    const y = if (month <= 2) year - 1 else year;
    const m = @mod(month + 9, 12);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) +
        @divFloor(153 * m + 2, 5) + day - 1 - 719_468;
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

pub const Entry = struct { mode: u32, name: Bytes, oid: Oid };

/// A tree object of `entries`, which it sorts as Git does: a directory's name ends in `/`.
pub fn treeText(arena: Allocator, entries: []Entry) Allocator.Error!Bytes {
    // Heap sort adds the least code to the Wasm core, and GitHub sends most trees in order.
    std.sort.heap(Entry, entries, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            const shared = @min(a.name.len, b.name.len);
            const order = std.mem.order(u8, a.name[0..shared], b.name[0..shared]);
            return if (order == .eq) end(a, shared) < end(b, shared) else order == .lt;
        }
        fn end(entry: Entry, at: usize) u8 {
            if (at < entry.name.len) return entry.name[at];
            return if (entry.mode == mode_tree) '/' else 0;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        try out.print(arena, "{o} {s}\x00", .{ entry.mode, entry.name });
        try out.appendSlice(arena, &entry.oid);
    }
    return out.items;
}

/// Reads a tree object entry by entry. A damaged tree ends early.
pub const Tree = struct {
    rest: Bytes,

    pub fn next(self: *Tree) ?Entry {
        const space = std.mem.findScalar(u8, self.rest, ' ') orelse return null;
        const nul = std.mem.findScalarPos(u8, self.rest, space, 0) orelse return null;
        if (self.rest.len < nul + 21) return null;
        const mode = std.fmt.parseInt(u32, self.rest[0..space], 8) catch return null;
        const entry: Entry = .{
            .mode = mode,
            .name = self.rest[space + 1 .. nul],
            .oid = self.rest[nul + 1 ..][0..20].*,
        };
        self.rest = self.rest[nul + 21 ..];
        return entry;
    }
};

/// The bytes of one stored block of a zlib stream, at most.
const max_stored = std.math.maxInt(u16);

/// Writes an object's loose file: a zlib stream that stores its header and bytes.
pub fn writeLoose(out: *std.Io.Writer, kind: Kind, data: Bytes) std.Io.Writer.Error!void {
    var buffer: [32]u8 = undefined;
    const head = header(&buffer, kind, data.len);
    var sum: std.hash.Adler32 = .{};
    sum.update(head);
    sum.update(data);
    try out.writeAll("\x78\x01");
    try writeStored(out, head, data.len == 0);
    var at: usize = 0;
    while (at < data.len) {
        const size = @min(data.len - at, max_stored);
        try writeStored(out, data[at..][0..size], at + size == data.len);
        at += size;
    }
    assert(at == data.len);
    try out.writeInt(u32, sum.adler, .big);
}

fn writeStored(out: *std.Io.Writer, data: Bytes, last: bool) std.Io.Writer.Error!void {
    assert(data.len <= max_stored);
    const size: u16 = @intCast(data.len);
    try out.writeByte(@intFromBool(last));
    try out.writeInt(u16, size, .little);
    try out.writeInt(u16, ~size, .little);
    try out.writeAll(data);
}

pub const Staged = struct { path: Bytes, mode: u32, size: u32, oid: Oid };

/// Writes a version 2 index of `count` entries, one `add` call each in path order.
pub const Index = struct {
    out: std.ArrayList(u8) = .empty,

    pub fn start(gpa: Allocator, count: u32) Allocator.Error!Index {
        var self: Index = .{};
        try self.out.appendSlice(gpa, "DIRC");
        try self.int(gpa, u32, 2);
        try self.int(gpa, u32, count);
        assert(self.out.items.len == 12);
        return self;
    }

    // The times, device, inode and owner stay zero, so Git compares each file by content.
    pub fn add(self: *Index, gpa: Allocator, entry: Staged) Allocator.Error!void {
        assert(entry.path.len > 0);
        const first = self.out.items.len;
        try self.out.appendNTimes(gpa, 0, 24);
        try self.int(gpa, u32, entry.mode);
        try self.out.appendNTimes(gpa, 0, 8);
        try self.int(gpa, u32, entry.size);
        try self.out.appendSlice(gpa, &entry.oid);
        try self.int(gpa, u16, @intCast(@min(entry.path.len, 0xfff)));
        try self.out.appendSlice(gpa, entry.path);
        // One to eight zero bytes end the path and align the next entry.
        try self.out.appendNTimes(gpa, 0, 8 - (self.out.items.len - first) % 8);
        assert((self.out.items.len - first) % 8 == 0);
    }

    pub fn finish(self: *Index, gpa: Allocator) Allocator.Error![]u8 {
        var sum: Oid = undefined;
        std.crypto.hash.Sha1.hash(self.out.items, &sum, .{});
        try self.out.appendSlice(gpa, &sum);
        return self.out.toOwnedSlice(gpa);
    }

    fn int(self: *Index, gpa: Allocator, comptime T: type, value: T) Allocator.Error!void {
        try self.out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(T, value)));
    }
};
