//! Recover a create receipt after a shell appends to the same live log.
const std = @import("std");
const sdk = @import("sdk");
const Mount = sdk.Mount;

pub fn main(init: std.process.Init) !void {
    var log = Log{ .arena = init.arena.allocator() };
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .mount = .{
            .binding = Log.workspace,
            .worker = log.worker(),
            .grants = .{ .read = true, .write = true, .max_bytes = 64 },
        },
    });
    defer os.deinit();

    const create: Mount.Request = .{
        .id = "start",
        .op = .create,
        .path = "/w/log",
        .bytes = "AB",
    };
    var buffer: [64]u8 = undefined;
    const first = try os.mount();
    _ = try first.execute(create, &buffer);

    var live = try os.sh.exec(.{ .source = "printf C >> /w/log; cat /w/log" });
    defer live.deinit();

    const next = try os.mount();
    const receipt = try next.execute(create, &buffer);
    const line = try init.arena.allocator().print("saved {s}, current {s}\n", .{
        receipt.bytes, live.stdout,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// A single driver serializes access to one append-only file and its receipts.
const Log = struct {
    const workspace: Mount.Binding = .{
        .tenant = "team",
        .provider = "local",
        .workspace = "project",
        .incarnation = "one",
    };
    const Entry = struct {
        id: []const u8,
        op: @FieldType(Mount.Request, "op"),
        bytes: []const u8,
        reply: Mount.Reply,
    };

    arena: std.mem.Allocator,
    epoch: u32 = 0,
    file: Mount.Reply = .{ .bytes = "", .revision = 0 },
    journal: [16]Entry = undefined,
    used: u32 = 0,

    fn worker(self: *Log) Mount.Worker {
        return .{
            .context = self,
            .binding = binding,
            .claim = claim,
            .execute = execute,
            .supports_create = true,
        };
    }

    fn binding(_: *anyopaque) Mount.Binding {
        return workspace;
    }

    fn claim(ctx: *anyopaque, _: std.Io, key: Mount.Binding, grants: Mount.Grants) Mount.Error!u32 {
        const self: *Log = @ptrCast(@alignCast(ctx));
        if (!key.matches(workspace) or !grants.read or !grants.write) return error.Denied;
        if (self.epoch == std.math.maxInt(u32)) return error.Limit;
        self.epoch += 1;
        return self.epoch;
    }

    fn execute(
        ctx: *anyopaque,
        _: std.Io,
        epoch: u32,
        req: Mount.Request,
        out: []u8,
    ) Mount.Error!Mount.Reply {
        const self: *Log = @ptrCast(@alignCast(ctx));
        if (epoch != self.epoch) return error.Fenced;
        if (!std.mem.eql(u8, req.path, "/w/log")) return error.NotFound;

        for (self.journal[0..self.used]) |entry| {
            if (!std.mem.eql(u8, entry.id, req.id)) continue;
            if (entry.op != req.op) return error.Conflict;
            if (!std.mem.eql(u8, entry.bytes, req.bytes)) return error.Conflict;
            return deliver(entry.reply, out);
        }

        if (self.used == self.journal.len or req.id.len > 256) return error.Limit;
        switch (req.op) {
            .create => if (self.file.revision != 0) return error.Conflict,
            .read => if (self.file.revision == 0) return error.NotFound,
            .append => {},
            else => return error.Unsupported,
        }

        const id = try self.arena.dupe(u8, req.id);
        const bytes = try self.arena.dupe(u8, req.bytes);
        if (req.op != .read) {
            if (self.file.bytes.len + bytes.len > out.len) return error.Limit;
            self.file.bytes = try self.arena.print("{s}{s}", .{ self.file.bytes, bytes });
            self.file.revision += 1;
        }
        self.journal[self.used] = .{ .id = id, .op = req.op, .bytes = bytes, .reply = self.file };
        self.used += 1;
        return deliver(self.file, out);
    }

    fn deliver(reply: Mount.Reply, out: []u8) Mount.Error!Mount.Reply {
        if (reply.bytes.len > out.len) return error.Limit;
        const bytes = out[0..reply.bytes.len];
        @memcpy(bytes, reply.bytes);
        return .{ .bytes = bytes, .revision = reply.revision };
    }
};
