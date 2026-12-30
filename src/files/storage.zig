//! Private publication, specs/core/005-store. One exclusive working volume per owner.
//! Only an acknowledged proposal can serve reads. A failed owner must reopen from storage.
//! The head also holds the owner generation and the roots of the network receipt journal,
//! so one exchange fences files, edit receipts and network receipts together
//! (specs/core/007-takeover G1).
const std = @import("std");
const fs = @import("volume.zig");
const takeover = @import("takeover.zig");
const File = @import("blocks.zig").File;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Sha = std.crypto.hash.sha2.Sha256;
const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
const assert = std.debug.assert;
pub const Digest = [32]u8;
pub const Error = fs.Error || error{
    AlreadyExists,
    Corrupt,
    Gap,
    Mismatch,
    OwnershipLost,
    Retired,
    Storage,
    Uncertain,
};
pub const Request = struct { stream: Bytes, sequence: u32 };
pub const Block = struct { digest: Digest, data: Bytes };
pub const max_head = 4096;
pub const max_batch = 256;
// The catalog contains at most 4 MiB of names and one leaf per live page.
pub const max_block = 5 << 20;
const fanout = 32;
const magic = "ZFS2";
/// Heads before the journal joined them. A new owner reads one and writes the current magic.
const legacy_magic = "ZFS1";
/// The journal hashes each effect into one of 32 chains, so 32 roots fit in the head.
pub const chains = 32;
/// Each machine journals at most this many claims.
pub const journal_ceiling: u32 = 4096;
const Ref = [40]u8;
const Page = struct { ref: Ref, address: [*]const u8 };
const Leaf = struct { ref: Ref, end: u32 };
const directory_mark = std.math.maxInt(u32);
const link_mark = std.math.maxInt(u32) - 1;
const meta_size = 3 * 4 + 4 * 8;

fn encodeMeta(meta: fs.Meta) [meta_size]u8 {
    var out: [meta_size]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], meta.mode, .little);
    std.mem.writeInt(u32, out[4..8], meta.uid, .little);
    std.mem.writeInt(u32, out[8..12], meta.gid, .little);
    std.mem.writeInt(i64, out[12..20], meta.atime, .little);
    std.mem.writeInt(i64, out[20..28], meta.mtime, .little);
    std.mem.writeInt(i64, out[28..36], meta.ctime, .little);
    std.mem.writeInt(i64, out[36..44], meta.birthtime, .little);
    return out;
}

// Link counts come from the names. A mode must name the kind the catalog stores.
fn decodeMeta(r: *Reader, kind: u32) Error!fs.Meta {
    const bytes = try r.read(meta_size);
    const mode = std.mem.readInt(u32, bytes[0..4], .little);
    if (mode & ~@as(u32, fs.mode_type | 0o7777) != 0) return error.Corrupt;
    const directory = kind == fs.mode_directory;
    if (directory != (mode & fs.mode_type == fs.mode_directory)) return error.Corrupt;
    if (!directory) switch (mode & fs.mode_type) {
        // A named pipe keeps its name and mode. Its bytes live in the run that opened it.
        fs.mode_file, fs.mode_link, fs.mode_fifo => {},
        else => return error.Corrupt,
    };
    return .{
        .mode = mode,
        .uid = std.mem.readInt(u32, bytes[4..8], .little),
        .gid = std.mem.readInt(u32, bytes[8..12], .little),
        .nlink = if (directory) 2 else 1,
        .atime = std.mem.readInt(i64, bytes[12..20], .little),
        .mtime = std.mem.readInt(i64, bytes[20..28], .little),
        .ctime = std.mem.readInt(i64, bytes[28..36], .little),
        .birthtime = std.mem.readInt(i64, bytes[36..44], .little),
    };
}

const Slot = struct { stream: Digest, input: Digest, sequence: u32, status: fs.Status, revision: u32 };
const Index = struct {
    path: Bytes,
    pages: std.ArrayList(Page) = .empty,
    leaves: std.ArrayList(Leaf) = .empty,

    fn deinit(self: *Index, gpa: Allocator) void {
        self.pages.deinit(gpa);
        self.leaves.deinit(gpa);
    }
};

pub fn digest(data: Bytes) Digest {
    var out: Digest = undefined;
    Sha.hash(data, &out, .{});
    return out;
}

fn le(n: u32) [4]u8 {
    return @bitCast(std.mem.nativeToLittle(u32, n));
}

fn number(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

fn hashParts(parts: []const Bytes) Digest {
    var hash = Sha.init(.{});
    for (parts) |part| {
        hash.update(&le(@intCast(part.len)));
        hash.update(part);
    }
    return hash.finalResult();
}

pub fn validId(id: Bytes) bool {
    return id.len > 0 and id.len <= 255 and std.mem.findScalar(u8, id, 0) == null and
        std.unicode.utf8ValidateSlice(id);
}

const Reader = struct {
    rest: Bytes,

    fn take(self: *Reader, n: u32) Error!Bytes {
        if (self.rest.len < n) return error.Corrupt;
        const result = self.rest[0..n];
        self.rest = self.rest[n..];
        return result;
    }

    fn read(self: *Reader, comptime n: u32) Error![n]u8 {
        return (try self.take(n))[0..n].*;
    }

    fn int(self: *Reader) Error!u32 {
        return number(&try self.read(4));
    }
};

pub const Image = struct {
    gpa: Allocator,
    key: Digest,
    machine: [16]u8,
    /// This owner's generation: 1 at creation, and one above the stored head after a claim.
    generation: takeover.Generation = 1,
    binding: Digest,
    cwd: Bytes,
    root: Digest = undefined,
    /// The revision the last seal recorded, which a journal entry seals again.
    revision: u32 = 0,
    slots: [32]Slot = undefined,
    used: u32 = 0,
    /// The journal: its count of claims and the newest entry of each chain.
    hops: u32 = 0,
    roots: [chains]?Digest = @splat(null),
    /// Chains whose root an older owner wrote under the legacy journal's own store ID.
    legacy: u32 = 0,
    /// Whether the claimed head predates the journal, so its receipts need adopting.
    migrate: bool = false,
    indexes: std.ArrayList(Index) = .empty,
    catalog: std.ArrayList(u8) = .empty,
    leaves: std.ArrayList(u8) = .empty,
    batch: std.ArrayList(Block) = .empty,
    envelope: [max_head]u8 = undefined,
    pending: u32 = 0,
    // The restore cursor visits the catalog, then each leaf and each of its pieces.
    need: ?Digest = null,
    file: u32 = 0,
    leaf: u32 = 0,
    page: u32 = 0,
    target_revision: u32 = 0,
    reading_catalog: bool = false,

    pub fn init(gpa: Allocator, key: Digest, nonce: [16]u8, id: Bytes, access: fs.Access) Error!Image {
        if (!validId(id)) return error.Unsupported;
        if (access.cwd.len > fs.max_path) return error.Limit;
        return .{
            .gpa = gpa,
            .key = key,
            .machine = nonce,
            .binding = hashParts(&.{ id, access.cwd, access.read, access.write }),
            .cwd = try gpa.dupe(u8, access.cwd),
        };
    }

    pub fn deinit(self: *Image) void {
        self.gpa.free(self.cwd);
        for (self.indexes.items) |*index| index.deinit(self.gpa);
        self.indexes.deinit(self.gpa);
        self.catalog.deinit(self.gpa);
        self.leaves.deinit(self.gpa);
        self.batch.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn create(self: *Image, tree: *fs.Volume) Error!void {
        for (self.indexes.items) |*index| index.deinit(self.gpa);
        self.indexes.clearRetainingCapacity();
        try self.indexes.resize(self.gpa, tree.files.items.len);
        for (self.indexes.items) |*index| index.* = .{ .path = "" };
        var it = tree.names.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot < self.indexes.items.len) self.indexes.items[slot].path = entry.key_ptr.*;
        }
        // Reserve before borrowing slices of the leaf buffer in the proposal.
        try self.leaves.ensureTotalCapacity(self.gpa, tree.space.live * (4 + @sizeOf(Ref)));
        for (self.indexes.items, tree.files.items) |*index, file| {
            assert(index.path.len > 0);
            try self.encode(index, file, .seed);
        }
        try self.directory(tree);
        self.seal(tree.revision);
    }

    fn add(self: *Image, data: Bytes) Error!Digest {
        if (data.len > max_block) return error.Limit;
        const key = digest(data);
        try self.batch.append(self.gpa, .{ .digest = key, .data = data });
        return key;
    }

    // A portable checkpoint owns its blocks. Emit them in the order the store reader
    // requests them, so a restore needs neither a hash table nor a second copy of the data.
    pub fn pack(tree: *fs.Volume, out: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
        var image = try Image.init(tree.space.gpa, @splat(0), @splat(0), "cell", .{});
        defer image.deinit();
        try image.create(tree);
        try out.writeAll(&le(tree.revision));
        try out.writeAll(&le(@intCast(image.catalog.items.len)));
        try out.writeAll(image.catalog.items);
        var leaves: Bytes = image.leaves.items;
        for (image.indexes.items, tree.files.items) |index, file| {
            var start: u32 = 0;
            for (index.leaves.items) |leaf| {
                assert(leaf.end > start);
                const n = 4 + (leaf.end - start) * @sizeOf(Ref);
                try out.writeAll(&le(n));
                try out.writeAll(leaves[0..n]);
                leaves = leaves[n..];
                while (start < leaf.end) : (start += 1) {
                    const data = file.bytes(start);
                    try out.writeAll(&le(@intCast(data.len)));
                    try out.writeAll(data);
                }
            }
        }
        assert(leaves.len == 0);
    }

    /// Read one private tree into an empty volume. The caller discards it on any error.
    pub fn unpack(tree: *fs.Volume, bytes: *Bytes) Error!void {
        assert(tree.revision == 1);
        assert(tree.mounts.items.len == 0);
        var r = Reader{ .rest = bytes.* };
        var image = try Image.init(tree.space.gpa, @splat(0), @splat(0), "cell", .{});
        defer image.deinit();
        image.target_revision = try r.int();
        image.reading_catalog = true;
        const catalog = try r.take(try r.int());
        image.root = digest(catalog);
        image.need = image.root;
        try image.feed(tree, catalog);
        while (image.need != null) try image.feed(tree, try r.take(try r.int()));
        bytes.* = r.rest;
    }

    fn directory(self: *Image, tree: *fs.Volume) Error!void {
        const buf = &self.catalog;
        buf.clearRetainingCapacity();
        try buf.appendSlice(self.gpa, "DIR4");
        try buf.appendSlice(self.gpa, &encodeMeta(tree.root_meta));
        for (self.indexes.items, tree.files.items) |index, file| {
            try buf.appendSlice(self.gpa, &le(@intCast(index.path.len)));
            try buf.appendSlice(self.gpa, index.path);
            try buf.appendSlice(self.gpa, &le(@intCast(index.leaves.items.len)));
            for (index.leaves.items) |leaf| try buf.appendSlice(self.gpa, &leaf.ref);
            try buf.appendSlice(self.gpa, &le(file.revision));
            try buf.appendSlice(self.gpa, &encodeMeta(file.meta));
        }
        // A directory has no page index. The reserved count distinguishes an empty file.
        var it = tree.names.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* < self.indexes.items.len) continue;
            const path = entry.key_ptr.*;
            try buf.appendSlice(self.gpa, &le(@intCast(path.len)));
            try buf.appendSlice(self.gpa, path);
            try buf.appendSlice(self.gpa, &le(directory_mark));
            try buf.appendSlice(self.gpa, &encodeMeta(tree.dirs.get(path).?));
        }
        // Hard links follow every directory, and each names the index of its file.
        it = tree.names.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot >= self.indexes.items.len) continue;
            const path = entry.key_ptr.*;
            if (path.ptr == self.indexes.items[slot].path.ptr) continue;
            try buf.appendSlice(self.gpa, &le(@intCast(path.len)));
            try buf.appendSlice(self.gpa, path);
            try buf.appendSlice(self.gpa, &le(link_mark));
            try buf.appendSlice(self.gpa, &le(slot));
        }
        self.root = try self.add(buf.items);
    }

    // Only splice allocates every changed page before releasing any old page. Pointer
    // equality on that one transition identifies unchanged prefix and suffix pages.
    fn encode(self: *Image, index: *Index, file: File, op: fs.Operation) Error!void {
        const n: u32 = @intCast(file.live().len);
        const old: u32 = @intCast(index.pages.items.len);
        const limit = if (op == .edit) @min(n, old) else 0;
        // An append can extend the last page in place, but no earlier page changes.
        var first: u32 = if (op == .append) old -| 1 else 0;
        while (first < limit and index.pages.items[first].address == file.bytes(first).ptr)
            first += 1;
        var tail: u32 = 0;
        while (tail < limit -| first and
            index.pages.items[old - tail - 1].address == file.bytes(n - tail - 1).ptr) tail += 1;
        try index.pages.ensureTotalCapacity(self.gpa, n);
        const pages = index.pages.allocatedSlice();
        @memmove(pages[n - tail .. n], pages[old - tail .. old]);
        index.pages.items.len = n;
        for (first..n - tail) |i| {
            const data = file.bytes(@intCast(i));
            const lines: u32 = @intCast(std.mem.countScalar(u8, data, '\n'));
            pages[i] = .{
                .address = data.ptr,
                .ref = (try self.add(data)) ++ le(@intCast(data.len)) ++ le(lines),
            };
        }
        var left: u32 = 0;
        var at: u32 = 0;
        const leaves = &index.leaves;
        while (left < leaves.items.len and leaves.items[left].end <= first) : (left += 1)
            at = leaves.items[left].end;
        var right: u32 = @intCast(leaves.items.len);
        var stop = n;
        while (right > left) {
            const start = if (right == 1) 0 else leaves.items[right - 2].end;
            if (start < old - tail) break;
            right -= 1;
            stop = n - (old - start);
        }
        // Absorb a small neighboring leaf rather than accumulating tiny leaves.
        if (stop - at < fanout / 2 and right < leaves.items.len) {
            stop = n - (old - leaves.items[right].end);
            right += 1;
        }
        const count = (stop - at + fanout - 1) / fanout;
        const keep: u32 = @intCast(leaves.items.len - right);
        try leaves.ensureTotalCapacity(self.gpa, left + count + keep);
        const all = leaves.allocatedSlice();
        @memmove(all[left + count ..][0..keep], leaves.items[right..]);
        leaves.items.len = left + count + keep;
        for (leaves.items[left + count ..]) |*leaf| leaf.end = n - (old - leaf.end);
        for (0..count) |i| {
            const end = at + (stop - at) / (count - @as(u32, @intCast(i)));
            all[left + i] = .{ .ref = try self.encodeLeaf(pages[at..end]), .end = end };
            at = end;
        }
        assert(at == stop);
    }

    fn encodeLeaf(self: *Image, pages: []const Page) Error!Ref {
        assert(pages.len > 0);
        assert(pages.len <= fanout);
        const start = self.leaves.items.len;
        self.leaves.appendSliceAssumeCapacity("IDX1");
        var size: u32 = 0;
        var lines: u32 = 0;
        for (pages) |*page| {
            self.leaves.appendSliceAssumeCapacity(&page.ref);
            size += number(page.ref[32..36]);
            lines += number(page.ref[36..40]);
        }
        return (try self.add(self.leaves.items[start..])) ++ le(size) ++ le(lines);
    }

    pub fn seal(self: *Image, revision: u32) void {
        comptime assert(4 + 32 + 16 + 8 + 4 + 32 + 12 + chains * 32 + 32 * 76 + 32 <= max_head);
        assert(self.legacy & ~self.present() == 0);
        assert(self.hops <= journal_ceiling);
        self.revision = revision;
        var out = std.Io.Writer.fixed(&self.envelope);
        const generation: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, self.generation));
        out.writeAll(magic ++ self.binding ++ self.machine ++ generation ++ le(revision) ++ self.root) catch unreachable;
        out.writeAll(&(le(self.hops) ++ le(self.present()) ++ le(self.legacy))) catch unreachable;
        for (self.roots) |root| if (root) |key| out.writeAll(&key) catch unreachable;
        for (self.slots[0..self.used]) |s| {
            const slot = s.stream ++ s.input ++ le(s.sequence) ++ le(@backingInt(s.status)) ++ le(s.revision);
            out.writeAll(&slot) catch unreachable;
        }
        var mac: Digest = undefined;
        Mac.create(&mac, out.buffered(), &self.key);
        out.writeAll(&mac) catch unreachable;
        self.pending = @intCast(out.buffered().len);
    }

    fn present(self: *const Image) u32 {
        var bits: u32 = 0;
        for (self.roots, 0..) |root, i| {
            if (root != null) bits |= @as(u32, 1) << @intCast(i);
        }
        assert(@popCount(bits) <= chains);
        return bits;
    }

    // The journal follows the root: the claim count, a bit per chain that has a root, the
    // bits of chains rooted in the legacy journal, then each root in chain order.
    fn readJournal(self: *Image, r: *Reader, stored: takeover.Generation) Error!void {
        assert(stored < self.generation);
        self.hops = try r.int();
        const bits = try r.int();
        self.legacy = try r.int();
        if (self.hops > journal_ceiling or self.legacy & ~bits != 0) return error.Corrupt;
        // Every claim adds at most one entry to its chain before a reply or settlement.
        if (self.hops == 0 and bits != 0) return error.Corrupt;
        for (&self.roots, 0..) |*root, i| {
            root.* = if (bits >> @intCast(i) & 1 != 0) try r.read(32) else null;
        }
        assert(self.present() == bits);
    }

    /// Stages one journal entry, and the outcome block it names, as the new root of `chain`.
    /// The owner publishes both with the next head. Entries and outcomes borrow until then.
    pub fn note(self: *Image, chain: u8, entry: Bytes, outcome: ?Bytes, claims: bool) Error!void {
        if (self.pending != 0 or self.need != null) return error.OwnershipLost;
        assert(self.batch.items.len == 0);
        assert(chain < chains);
        if (claims and self.hops >= journal_ceiling) return error.Limit;
        errdefer self.batch.clearRetainingCapacity();
        if (outcome) |data| _ = try self.add(data);
        self.roots[chain] = try self.add(entry);
        self.legacy &= ~(@as(u32, 1) << @intCast(chain));
        if (claims) self.hops += 1;
        self.seal(self.revision);
    }

    /// Takes the roots of a journal that an older owner kept under its own store ID. Its
    /// entries keep naming each other there, so the reader switches IDs at those roots.
    pub fn adopt(self: *Image, roots: [chains]?Digest, hops: u32) Error!void {
        assert(self.migrate);
        assert(self.pending != 0);
        if (hops > journal_ceiling) return error.Corrupt;
        self.roots = roots;
        self.legacy = self.present();
        self.hops = hops;
        self.migrate = false;
        self.seal(self.revision);
    }

    pub fn accept(self: *Image) void {
        assert(self.pending > 0);
        self.pending = 0;
        self.batch.clearRetainingCapacity();
        self.leaves.clearRetainingCapacity();
    }

    pub fn begin(self: *Image, head: Bytes) Error!void {
        if (head.len < 32 or head.len > max_head) return error.Corrupt;
        var r: Reader = .{ .rest = head[0 .. head.len - 32] };
        var mac: Digest = undefined;
        Mac.create(&mac, r.rest, &self.key);
        if (!std.crypto.timing_safe.eql(Digest, mac, head[r.rest.len..][0..32].*)) return error.Corrupt;
        const tag = try r.read(4);
        const old = std.mem.eql(u8, &tag, legacy_magic);
        if (!old and !std.mem.eql(u8, &tag, magic)) return error.Corrupt;
        if (!std.mem.eql(u8, &try r.read(32), &self.binding)) return error.Denied;
        self.machine = try r.read(16);
        // A legacy head held a random owner epoch. It counts as the first generation.
        const stored: takeover.Generation = if (old) blk: {
            _ = try r.read(16);
            break :blk 1;
        } else std.mem.readInt(u64, &try r.read(8), .little);
        if (stored == 0) return error.Corrupt;
        self.generation = takeover.successor(stored) orelse return error.Limit;
        self.migrate = old;
        self.target_revision = try r.int();
        self.root = try r.read(32);
        if (!old) try self.readJournal(&r, stored);
        while (r.rest.len != 0) {
            if (self.used == self.slots.len) return error.Corrupt;
            const stream = try r.read(32);
            const input = try r.read(32);
            const sequence = try r.int();
            const status = try r.int();
            const revision = try r.int();
            if (sequence == 0 or status > 3 or revision > self.target_revision) return error.Corrupt;
            if (self.find(stream) != self.used) return error.Corrupt;
            self.slots[self.used] = .{
                .stream = stream,
                .input = input,
                .sequence = sequence,
                .status = @fromBackingInt(status),
                .revision = revision,
            };
            self.used += 1;
        }
        self.reading_catalog = true;
        self.need = self.root;
    }

    fn readCatalog(self: *Image, tree: *fs.Volume, data: Bytes) Error!void {
        var r: Reader = .{ .rest = data };
        const tag = try r.read(4);
        const legacy = std.mem.eql(u8, &tag, "DIR1");
        // DIR3 predates metadata. Its entries keep the defaults of a fresh volume.
        const metadata = std.mem.eql(u8, &tag, "DIR4");
        if (!legacy and !metadata and !std.mem.eql(u8, &tag, "DIR3")) return error.Corrupt;
        if (self.target_revision == 0) return error.Corrupt;
        if (metadata) tree.root_meta = try decodeMeta(&r, fs.mode_directory);
        var total: u32 = 0;
        while (r.rest.len > 0) {
            const name = try r.take(try r.int());
            const count = try r.int();
            // One recursive change can introduce multiple names at one revision.
            if (!legacy) tree.revision = 1;
            if (!legacy and count == directory_mark) {
                if (!std.mem.startsWith(u8, name, "/work/")) return error.Corrupt;
                _ = try tree.apply(.{}, .{ .op = .mkdir, .path = name, .whole = true });
                if (metadata) try tree.restoreMeta(name, try decodeMeta(&r, fs.mode_directory));
                continue;
            }
            if (metadata and count == link_mark) {
                const index = try r.int();
                if (index >= self.indexes.items.len) return error.Corrupt;
                try tree.restoreLink(name, index);
                continue;
            }
            const reply = try tree.apply(.{}, .{ .op = .seed, .path = name });
            try self.indexes.append(self.gpa, .{ .path = reply.path });
            const index = &self.indexes.items[self.indexes.items.len - 1];
            if (count > @import("blocks.zig").max_pages - total) return error.Corrupt;
            total += count;
            try index.leaves.resize(self.gpa, count);
            for (index.leaves.items) |*leaf| leaf.* = .{ .ref = try r.read(40), .end = 0 };
            const revision = if (legacy) self.target_revision else try r.int();
            if (revision < 2 or revision > self.target_revision) return error.Corrupt;
            tree.files.items[self.indexes.items.len - 1].revision = revision;
            if (metadata) try tree.restoreMeta(reply.path, try decodeMeta(&r, fs.mode_file));
        }
        tree.countLinks();
        if (tree.revision > self.target_revision) return error.Corrupt;
        tree.revision = self.target_revision;
        self.reading_catalog = false;
    }

    fn readLeaf(self: *Image, index: *Index, data: Bytes) Error!void {
        var r: Reader = .{ .rest = data };
        if (!std.mem.eql(u8, &try r.read(4), "IDX1")) return error.Corrupt;
        if (r.rest.len == 0 or r.rest.len > fanout * 40) return error.Corrupt;
        const leaf = &index.leaves.items[self.leaf];
        var bytes: u32 = 0;
        var lines: u32 = 0;
        while (r.rest.len > 0) {
            const ref = try r.read(40);
            const len = number(ref[32..36]);
            const count = number(ref[36..40]);
            if (len == 0 or len > 4096 or count > len) return error.Corrupt;
            bytes += len;
            lines += count;
            try index.pages.append(self.gpa, .{ .ref = ref, .address = undefined });
        }
        if (bytes != number(leaf.ref[32..36]) or lines != number(leaf.ref[36..40]))
            return error.Corrupt;
        leaf.end = @intCast(index.pages.items.len);
    }

    // One verified object per step. Skip empty files without crossing a host boundary.
    pub fn feed(self: *Image, tree: *fs.Volume, data: Bytes) Error!void {
        const key = self.need orelse return error.Corrupt;
        if (data.len > max_block or !std.mem.eql(u8, &digest(data), &key)) return error.Corrupt;
        if (self.reading_catalog) {
            try self.readCatalog(tree, data);
        } else {
            const index = &self.indexes.items[self.file];
            if (self.page == index.pages.items.len) {
                try self.readLeaf(index, data);
            } else {
                const page = &index.pages.items[self.page];
                if (number(page.ref[32..36]) != data.len or
                    number(page.ref[36..40]) != std.mem.countScalar(u8, data, '\n')) return error.Corrupt;
                const file = &tree.files.items[self.file];
                try file.restorePiece(&tree.space, data);
                page.address = file.bytes(self.page).ptr;
                self.page += 1;
                if (self.page == index.pages.items.len) self.leaf += 1;
            }
        }
        while (self.file < self.indexes.items.len) : (self.file += 1) {
            const index = &self.indexes.items[self.file];
            if (self.page < index.pages.items.len) {
                self.need = index.pages.items[self.page].ref[0..32].*;
                return;
            }
            if (self.leaf < index.leaves.items.len) {
                self.need = index.leaves.items[self.leaf].ref[0..32].*;
                return;
            }
            self.leaf = 0;
            self.page = 0;
        }
        self.need = null;
        self.seal(tree.revision);
    }

    fn find(self: *Image, stream: Digest) u32 {
        for (self.slots[0..self.used], 0..) |*s, i| {
            if (std.mem.eql(u8, &stream, &s.stream)) return @intCast(i);
        }
        return self.used;
    }

    pub fn apply(self: *Image, tree: *fs.Volume, access: fs.Access, r: fs.Request, request: ?Request) Error!fs.Reply {
        if (self.pending != 0 or self.need != null) return error.OwnershipLost;
        if (r.a.len > fs.max_file or r.b.len > fs.max_file) return error.Limit;
        const edit = r.op == .edit or r.op == .all;
        if (edit) try fs.Volume.authorizeEdit(access, r.path);
        var receipt: ?Slot = null;
        var pos: u32 = 0;
        if (request) |req| {
            if (!edit or !validId(req.stream) or req.sequence == 0) return error.Unsupported;
            if (r.revision == 0) return error.Mismatch;
            const stream = digest(req.stream);
            const input = hashParts(&.{ &self.machine, r.path, &le(r.revision), &le(r.start), &le(r.end), &le(@intFromBool(r.whole)), &le(@backingInt(r.op)), r.a, r.b });
            pos = self.find(stream);
            if (pos == self.slots.len) return error.Limit;
            const last = if (pos < self.used) self.slots[pos].sequence else 0;
            if (req.sequence == last) {
                const slot = self.slots[pos];
                if (!std.mem.eql(u8, &input, &slot.input)) return error.Mismatch;
                return .{
                    .status = slot.status,
                    .path = try tree.receiptName(r.path),
                    .revision = slot.revision,
                };
            }
            if (req.sequence < last) return error.Retired;
            if (req.sequence - last != 1) return error.Gap;
            receipt = .{ .stream = stream, .input = input, .sequence = req.sequence, .status = undefined, .revision = undefined };
        }
        const before = tree.revision;
        var view = access;
        view.anchor = self.cwd;
        const result = if (edit) try tree.editStored(r.path, r) else try tree.apply(view, r);
        if (tree.revision == before and receipt == null) return result;
        // Beyond this point the cache is a private proposal. Even an encoding failure
        // fences the owner until a new claim rebuilds it from the committed root.
        self.pending = 1;
        if (receipt) |slot| {
            self.slots[pos] = slot;
            self.slots[pos].status = result.status;
            self.slots[pos].revision = tree.revision;
            self.used = @max(self.used, pos + 1);
        }
        if (result.status == .ok) {
            if (r.op == .rename or r.op == .remove or r.op == .copy) {
                try self.create(tree);
                return result;
            }
            // Metadata and a new name for a file change only the catalog.
            const catalog = switch (r.op) {
                .mkdir, .mkdtemp, .chmod, .chown, .utimes, .link => true,
                else => false,
            };
            if (!catalog) {
                const slot = tree.names.get(result.path).?;
                if (slot == self.indexes.items.len) try self.indexes.append(self.gpa, .{ .path = result.path });
                const file = tree.files.items[slot];
                try self.leaves.ensureTotalCapacity(self.gpa, file.live().len * (4 + @sizeOf(Ref)));
                try self.encode(&self.indexes.items[slot], file, r.op);
            }
            try self.directory(tree);
        }
        self.seal(tree.revision);
        return result;
    }
};
