//! Private publication, specs/core/005-store. One exclusive working volume per owner.
//! Only an acknowledged proposal can serve reads. A failed owner must reopen from storage.
const std = @import("std");
const fs = @import("volume.zig");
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
const magic = "ZFS1";
const Ref = [40]u8;
const Page = struct { ref: Ref, address: [*]const u8 };
const Leaf = struct { ref: Ref, end: u32 };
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
    epoch: [16]u8,
    binding: Digest,
    root: Digest = undefined,
    slots: [32]Slot = undefined,
    used: u32 = 0,
    indexes: std.ArrayList(Index) = .empty,
    catalog: std.ArrayList(u8) = .empty,
    prefix: u32 = 0,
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
        return .{
            .gpa = gpa,
            .key = key,
            .machine = nonce,
            .epoch = nonce,
            .binding = hashParts(&.{ id, access.cwd, access.read, access.write }),
        };
    }

    pub fn deinit(self: *Image) void {
        for (self.indexes.items) |*index| index.deinit(self.gpa);
        self.indexes.deinit(self.gpa);
        self.catalog.deinit(self.gpa);
        self.leaves.deinit(self.gpa);
        self.batch.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn create(self: *Image, tree: *fs.Volume) Error!void {
        // A review can replace the page pool and leave holes in the slot array.
        for (self.indexes.items) |*index| index.deinit(self.gpa);
        self.indexes.clearRetainingCapacity();
        try self.indexes.resize(self.gpa, tree.files.items.len);
        for (self.indexes.items) |*index| index.* = .{ .path = "" };
        const dirs = tree.names.count() - @as(u32, @intCast(tree.ordered.items.len));
        self.catalog.clearRetainingCapacity();
        try self.catalog.appendSlice(self.gpa, if (dirs == 0) "DIR1" else "DIR2");
        if (dirs != 0) try self.catalog.appendSlice(self.gpa, &le(dirs));
        var it = tree.names.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            const path = entry.key_ptr.*;
            if (slot < self.indexes.items.len) {
                self.indexes.items[slot].path = path;
            } else {
                try self.catalog.appendSlice(self.gpa, &le(@intCast(path.len)));
                try self.catalog.appendSlice(self.gpa, path);
            }
        }
        self.prefix = @intCast(self.catalog.items.len);
        // Reserve before borrowing slices of the leaf buffer in the proposal.
        try self.leaves.ensureTotalCapacity(self.gpa, tree.space.live * (4 + @sizeOf(Ref)));
        for (self.indexes.items, tree.files.items) |*index, file| {
            if (file.vacant or file.orphan) continue;
            assert(index.path.len > 0);
            try self.encode(index, file, .seed);
        }
        try self.directory();
        self.seal(tree.revision);
    }

    fn add(self: *Image, data: Bytes) Error!Digest {
        if (data.len > max_block) return error.Limit;
        const key = digest(data);
        try self.batch.append(self.gpa, .{ .digest = key, .data = data });
        return key;
    }

    fn directory(self: *Image) Error!void {
        const buf = &self.catalog;
        buf.items.len = self.prefix;
        for (self.indexes.items) |index| {
            if (index.path.len == 0) continue;
            try buf.appendSlice(self.gpa, &le(@intCast(index.path.len)));
            try buf.appendSlice(self.gpa, index.path);
            try buf.appendSlice(self.gpa, &le(@intCast(index.leaves.items.len)));
            for (index.leaves.items) |leaf| try buf.appendSlice(self.gpa, &leaf.ref);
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
        comptime assert(4 + 32 + 16 + 16 + 4 + 32 + 32 * 76 + 32 <= max_head);
        var out = std.Io.Writer.fixed(&self.envelope);
        out.writeAll(magic ++ self.binding ++ self.machine ++ self.epoch ++ le(revision) ++ self.root) catch unreachable;
        for (self.slots[0..self.used]) |s| {
            const slot = s.stream ++ s.input ++ le(s.sequence) ++ le(@backingInt(s.status)) ++ le(s.revision);
            out.writeAll(&slot) catch unreachable;
        }
        var mac: Digest = undefined;
        Mac.create(&mac, out.buffered(), &self.key);
        out.writeAll(&mac) catch unreachable;
        self.pending = @intCast(out.buffered().len);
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
        if (!std.mem.eql(u8, &try r.read(4), magic)) return error.Corrupt;
        if (!std.mem.eql(u8, &try r.read(32), &self.binding)) return error.Denied;
        self.machine = try r.read(16);
        if (std.mem.eql(u8, &try r.read(16), &self.epoch)) return error.Corrupt;
        self.target_revision = try r.int();
        self.root = try r.read(32);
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
        if (std.mem.eql(u8, &tag, "DIR2")) {
            const count = try r.int();
            if (count > fs.max_entries) return error.Corrupt;
            for (0..count) |_| try tree.seedDirectory(try r.take(try r.int()));
        } else if (!std.mem.eql(u8, &tag, "DIR1")) return error.Corrupt;
        self.prefix = @intCast(data.len - r.rest.len);
        try self.catalog.appendSlice(self.gpa, data[0..self.prefix]);
        var total: u32 = 0;
        while (r.rest.len > 0) {
            const name = try r.take(try r.int());
            // A single review can add multiple names at one revision.
            tree.revision = 1;
            const reply = try tree.applyStored(.{}, .{ .op = .seed, .path = name });
            try self.indexes.append(self.gpa, .{ .path = reply.path });
            const index = &self.indexes.items[self.indexes.items.len - 1];
            const count = try r.int();
            if (count > @import("blocks.zig").max_pages - total) return error.Corrupt;
            total += count;
            try index.leaves.resize(self.gpa, count);
            for (index.leaves.items) |*leaf| leaf.* = .{ .ref = try r.read(40), .end = 0 };
        }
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

    const Reservation = struct { pos: u32, slot: Slot };

    fn reserve(self: *Image, req: Request, input: Digest, receipt: *?Reservation) Error!?Slot {
        if (!validId(req.stream) or req.sequence == 0) return error.Unsupported;
        const stream = digest(req.stream);
        const pos = self.find(stream);
        if (pos == self.slots.len) return error.Limit;
        const last = if (pos < self.used) self.slots[pos].sequence else 0;
        if (req.sequence == last) {
            const slot = self.slots[pos];
            if (!std.mem.eql(u8, &input, &slot.input)) return error.Mismatch;
            return slot;
        }
        if (req.sequence < last) return error.Retired;
        if (req.sequence - last != 1) return error.Gap;
        receipt.* = .{ .pos = pos, .slot = .{
            .stream = stream,
            .input = input,
            .sequence = req.sequence,
            .status = undefined,
            .revision = undefined,
        } };
        return null;
    }

    // Fence the private proposal before any allocation. Only accept can reopen the owner.
    fn propose(self: *Image, receipt: ?Reservation, status: fs.Status, revision: u32) void {
        self.pending = 1;
        if (receipt) |entry| {
            self.slots[entry.pos] = entry.slot;
            self.slots[entry.pos].status = status;
            self.slots[entry.pos].revision = revision;
            self.used = @max(self.used, entry.pos + 1);
        }
    }

    pub fn review(self: *Image, tree: *fs.Volume, access: fs.Access, data: Bytes, request: ?Request) Error!fs.Reply {
        if (self.pending != 0 or self.need != null) return error.OwnershipLost;
        var receipt: ?Reservation = null;
        if (request) |req| {
            const entries = try fs.forks.Iterator.init(data);
            if (!try entries.permitted(access)) return error.Denied;
            const input = hashParts(&.{ &self.machine, "apply", data });
            if (try self.reserve(req, input, &receipt)) |slot|
                return .{ .status = slot.status, .revision = slot.revision };
        }
        const before = tree.revision;
        const result = try fs.forks.apply(tree, access, data);
        if (before == tree.revision and receipt == null) return result;
        self.propose(receipt, result.status, tree.revision);
        if (before == tree.revision) self.seal(before) else try self.create(tree);
        return result;
    }

    pub fn apply(self: *Image, tree: *fs.Volume, access: fs.Access, r: fs.Request, request: ?Request) Error!fs.Reply {
        if (self.pending != 0 or self.need != null) return error.OwnershipLost;
        if (r.a.len > fs.max_file or r.b.len > fs.max_file) return error.Limit;
        const edit = r.op == .edit or r.op == .all;
        if (edit) try fs.Volume.authorizeEdit(access, r.path);
        var receipt: ?Reservation = null;
        if (request) |req| {
            if (!edit) return error.Unsupported;
            if (r.revision == 0) return error.Mismatch;
            const input = hashParts(&.{ &self.machine, r.path, &le(r.revision), &le(r.start), &le(r.end), &le(@intFromBool(r.whole)), &le(@backingInt(r.op)), r.a, r.b });
            if (try self.reserve(req, input, &receipt)) |slot|
                return .{ .status = slot.status, .path = try tree.receiptName(r.path), .revision = slot.revision };
        }
        const before = tree.revision;
        const result = try tree.applyStored(access, r);
        if (tree.revision == before and receipt == null) return result;
        self.propose(receipt, result.status, tree.revision);
        if (tree.revision != before) {
            try self.update(tree, r.op, result);
            try self.directory();
        }
        self.seal(tree.revision);
        return result;
    }

    fn update(self: *Image, tree: *fs.Volume, op: fs.Operation, result: fs.Reply) Error!void {
        assert(result.status == .ok);
        if (op == .rename or op == .rm) {
            // A detached slot can outlive its name. Drop its page cache before reuse.
            for (self.indexes.items, tree.files.items) |*index, file| {
                if (!file.vacant and !file.orphan) continue;
                index.deinit(self.gpa);
                index.* = .{ .path = "" };
            }
            for (tree.ordered.items) |entry| self.indexes.items[entry.slot].path = entry.name;
        } else if (op == .patch) {
            // The batch borrows leaf slices until the single head exchange.
            try self.leaves.ensureTotalCapacity(self.gpa, tree.space.live * (4 + @sizeOf(Ref)));
            for (result.paths) |path| {
                const slot = tree.names.get(path).?;
                try self.encode(&self.indexes.items[slot], tree.files.items[slot], op);
            }
        } else {
            const slot = tree.names.get(result.path).?;
            if (slot == self.indexes.items.len) try self.indexes.append(self.gpa, .{ .path = result.path });
            self.indexes.items[slot].path = result.path;
            const file = tree.files.items[slot];
            try self.leaves.ensureTotalCapacity(self.gpa, file.live().len * (4 + @sizeOf(Ref)));
            try self.encode(&self.indexes.items[slot], file, op);
        }
    }
};
