//! Check each durable transition while forwarding every operation to the real store.
const std = @import("std");
const Store = @import("sdk").Os.JobStore;
const Self = @This();
inner: Store,
job: []const u8 = "",
loads: u32 = 0,
writes: u32 = 0,
hash: std.hash.Wyhash = .init(0),
audit: ?std.Io = null,
intent: [64]u8 = undefined,

pub fn store(self: *Self) Store {
    return .{ .context = self, .load = load, .compare_exchange = exchange };
}

fn load(ctx: *anyopaque, id: []const u8, out: []u8) Store.Error!?Store.Head {
    const self: *Self = @ptrCast(@alignCast(ctx));
    if (self.loads != self.writes or !std.mem.eql(u8, self.job, id)) return error.Storage;
    const head = try self.inner.load(self.inner.context, id, out);
    if ((if (head) |h| h.token else 0) != self.loads % 5) return error.Storage;
    self.loads += 1;
    return head;
}

fn exchange(ctx: *anyopaque, p: Store.Proposal) Store.Error!Store.Exchange {
    const self: *Self = @ptrCast(@alignCast(ctx));
    if (self.loads != self.writes + 1 or !std.mem.eql(u8, self.job, p.id)) return error.Storage;
    const token = self.writes % 5;
    const expected: ?u64 = if (token == 0) null else token;
    if (p.expected != expected or p.head.len < 36) return error.Storage;
    const result = try self.inner.compare_exchange(self.inner.context, p);
    if (result != .stored or result.stored != token + 1) return error.Storage;
    self.writes += 1;
    self.intent = std.fmt.bytesToHex(p.head[0..32].*, .lower);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(p.head.len), .little);
    self.hash.update(p.id);
    self.hash.update(&len);
    self.hash.update(p.head);
    if (self.audit) |io| {
        const file = std.Io.File.stderr();
        file.writeStreamingAll(io, p.id) catch return error.Storage;
        file.writeStreamingAll(io, &len) catch return error.Storage;
        file.writeStreamingAll(io, p.head) catch return error.Storage;
    }
    return result;
}
