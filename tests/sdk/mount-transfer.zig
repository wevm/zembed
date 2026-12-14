//! Drive the public Zig mount over the transfer test's single-flight ASCII pipe.
const std = @import("std");
const sdk = @import("sdk");
const M = sdk.Mount;
const Bytes = []const u8;
const identity: M.Binding = .{
    .tenant = "demo",
    .provider = "sqlite",
    .workspace = "docs",
    .incarnation = "first",
};

pub fn main(init: std.process.Init) !void {
    var buf: [128]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buf);
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .mount = .{
            .binding = identity,
            .grants = .{ .read = true, .write = true, .max_bytes = 16 },
            .worker = .{
                .context = &input.interface,
                .binding = binding,
                .claim = claim,
                .execute = execute,
            },
        },
    });
    defer os.deinit();
    const session = try os.mount();
    const append: M.Request = .{ .id = "b", .path = "/w/log", .op = .append, .bytes = "AB" };
    var before: [16]u8 = undefined;
    var after: [16]u8 = undefined;
    const saved = try session.execute(append, &before);
    const fresh = try session.execute(.{ .id = "read", .path = "/w/log", .op = .read }, &after);
    const scope = try os.scope(.{ .mount = .{ .read = true, .max_bytes = 16 } });
    const reader = try scope.mount();
    var denied: [16]u8 = undefined;
    try std.testing.expectError(error.Denied, reader.execute(append, &denied));
    var line: [128]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "done\t{d}\t{s}\t{d}\t{s}\tdenied\n", .{
        saved.revision, saved.bytes, fresh.revision, fresh.bytes,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, result);
}

fn binding(_: *anyopaque) M.Binding {
    return identity;
}

// Only one response can be outstanding. Its bytes last until the next call.
fn rpc(ctx: *anyopaque, io: std.Io, line: Bytes) M.Error!Bytes {
    const input: *std.Io.Reader = @ptrCast(@alignCast(ctx));
    std.Io.File.stdout().writeStreamingAll(io, line) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Unavailable,
    };
    return (input.takeDelimiter('\n') catch return error.Unavailable) orelse error.Unavailable;
}

fn claim(ctx: *anyopaque, io: std.Io, b: M.Binding, g: M.Grants) M.Error!u32 {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "claim\t{s}\t{s}\t{s}\t{s}\t{}\t{}\t{d}\n", .{
        b.tenant, b.provider, b.workspace, b.incarnation, g.read, g.write, g.max_bytes,
    }) catch return error.Limit;
    return std.fmt.parseInt(u32, try rpc(ctx, io, line), 10) catch error.Invalid;
}

fn execute(ctx: *anyopaque, io: std.Io, epoch: u32, req: M.Request, out: []u8) M.Error!M.Reply {
    if (req.expected_revision != null) return error.Unsupported;
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "execute\t{d}\t{s}\t{s}\t{s}\t{s}\n", .{
        epoch, @tagName(req.op), req.id, req.path, req.bytes,
    }) catch return error.Limit;
    const answer = try rpc(ctx, io, line);
    const tab = std.mem.findScalar(u8, answer, '\t') orelse return error.Invalid;
    const bytes = answer[tab + 1 ..];
    if (bytes.len > out.len) return error.Limit;
    @memcpy(out[0..bytes.len], bytes);
    return .{
        .bytes = out[0..bytes.len],
        .revision = std.fmt.parseInt(u32, answer[0..tab], 10) catch return error.Invalid,
    };
}
