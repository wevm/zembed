//! Drive a stored shell through the parent process's SQLite journal and head store.
const std = @import("std");
const sdk = @import("sdk");
const M = sdk.Mount;
const Store = sdk.Os.JobStore;
const Bytes = []const u8;
const Pipe = struct { input: *std.Io.Reader, io: std.Io, identity: M.Binding };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;
    var buffer: [65536]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var pipe: Pipe = .{ .input = &input.interface, .io = init.io, .identity = .{
        .tenant = "demo",
        .provider = "sqlite",
        .workspace = "docs",
        .incarnation = args[2],
    } };
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .mount = .{
            .binding = pipe.identity,
            .grants = .{ .read = true, .write = std.mem.eql(u8, args[3], "true"), .max_bytes = 128 },
            .worker = .{ .context = &pipe, .binding = binding, .claim = claim, .execute = execute, .supports_create = true },
        },
    });
    defer os.deinit();
    const view = try os.scope(.{ .programs = &.{ "fs", "sh", "cat", "printf" }, .limits = .{ .fuel = 100000, .memory_bytes = 8 << 20 } });
    var line: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    for (0..128) |_| {
        var result = view.sh.advance(.{ .job = "script", .source = args[1], .store = .{ .context = &pipe, .load = load, .compare_exchange = save } }) catch |err| {
            const code = std.ascii.lowerString(&line, @errorName(err));
            try stdout.writeStreamingAll(init.io, "error\t");
            try stdout.writeStreamingAll(init.io, code);
            return stdout.writeStreamingAll(init.io, "\n");
        } orelse continue;
        defer result.deinit();
        return stdout.writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "done\t{d}\t{x}\t{x}\n", .{ result.exit_code, result.stdout, result.stderr }));
    }
    return error.Limit;
}

fn binding(ctx: *anyopaque) M.Binding {
    const pipe: *Pipe = @ptrCast(@alignCast(ctx));
    return pipe.identity;
}

fn rpc(ctx: *anyopaque, line: Bytes) M.Error!Bytes {
    const pipe: *Pipe = @ptrCast(@alignCast(ctx));
    std.Io.File.stdout().writeStreamingAll(pipe.io, line) catch return error.Unavailable;
    const reply = (pipe.input.takeDelimiter('\n') catch return error.Unavailable) orelse return error.Unavailable;
    if (std.mem.eql(u8, reply, "uncertain")) return error.Uncertain;
    if (std.mem.eql(u8, reply, "conflict")) return error.Conflict;
    if (std.mem.eql(u8, reply, "not-found")) return error.NotFound;
    return reply;
}

fn load(ctx: *anyopaque, job: Bytes, out: []u8) Store.Error!?Store.Head {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "load\t{s}\n", .{job}) catch return error.Storage;
    const reply = rpc(ctx, line) catch return error.Storage;
    if (std.mem.eql(u8, reply, "0")) return null;
    const tab = std.mem.findScalar(u8, reply, '\t') orelse return error.Storage;
    const bytes = std.fmt.hexToBytes(out, reply[tab + 1 ..]) catch return error.Storage;
    return .{ .len = @intCast(bytes.len), .token = std.fmt.parseInt(u64, reply[0..tab], 10) catch return error.Storage };
}

fn save(ctx: *anyopaque, p: Store.Proposal) Store.Error!Store.Exchange {
    var buf: [65536]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "save\t{s}\t{d}\t{x}\n", .{ p.id, p.expected orelse 0, p.head }) catch return error.Storage;
    const reply = rpc(ctx, line) catch |err| switch (err) {
        error.Uncertain => return .uncertain,
        error.Conflict => return .conflict,
        else => return error.Storage,
    };
    return .{ .stored = std.fmt.parseInt(u64, reply, 10) catch return error.Storage };
}

fn claim(ctx: *anyopaque, _: std.Io, b: M.Binding, g: M.Grants) M.Error!u32 {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "claim\t{s}\t{s}\t{s}\t{s}\t{}\t{}\t{d}\n", .{
        b.tenant, b.provider, b.workspace, b.incarnation, g.read, g.write, g.max_bytes,
    }) catch return error.Limit;
    return std.fmt.parseInt(u32, try rpc(ctx, line), 10) catch error.Invalid;
}

fn execute(ctx: *anyopaque, _: std.Io, epoch: u32, req: M.Request, out: []u8) M.Error!M.Reply {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "execute\t{d}\t{s}\t{s}\t{s}\t{s}\t{d}\n", .{
        epoch, @tagName(req.op), req.id, req.path, req.bytes, req.expected_revision orelse 0,
    }) catch return error.Limit;
    const answer = try rpc(ctx, line);
    const tab = std.mem.findScalar(u8, answer, '\t') orelse return error.Invalid;
    const bytes = answer[tab + 1 ..];
    if (bytes.len > out.len) return error.Limit;
    @memcpy(out[0..bytes.len], bytes);
    return .{ .bytes = out[0..bytes.len], .revision = std.fmt.parseInt(u32, answer[0..tab], 10) catch return error.Invalid };
}
