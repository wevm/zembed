//! Drive the SDK against the serial Nanocode worker in live.rs at pin 3bd6e6f9.
const std = @import("std");
const sdk = @import("sdk");
const M = sdk.Mount;
const binding: M.Binding = .{
    .tenant = "bench",
    .provider = "nanocode",
    .workspace = "live",
    .incarnation = "one",
};

const Worker = struct {
    epoch: u32 = 0,

    fn current(_: *anyopaque) M.Binding {
        return binding;
    }

    fn claim(ctx: *anyopaque, _: std.Io, actual: M.Binding, grants: M.Grants) M.Error!u32 {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        if (!actual.matches(binding) or !grants.read or !grants.write) return error.Denied;
        self.epoch += 1;
        return self.epoch;
    }

    fn execute(ctx: *anyopaque, io: std.Io, epoch: u32, req: M.Request, out: []u8) M.Error!M.Reply {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        if (epoch != self.epoch) return error.Fenced;
        // Only these ASCII fixtures use this line protocol. The worker answers one call at a time.
        if (std.mem.findAny(u8, req.path, "\t\n") != null) return error.Invalid;
        if (std.mem.findAny(u8, req.bytes, "\t\n") != null) return error.Invalid;
        var buf: [8192]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}\t{s}\t{d}\t{s}\n", .{
            @tagName(req.op), req.path, req.expected_revision orelse 0, req.bytes,
        }) catch return error.Limit;
        std.Io.File.stdout().writeStreamingAll(io, line) catch return error.Unavailable;
        var input = std.Io.File.stdin().readerStreaming(io, &buf);
        const reply = (input.interface.takeDelimiter('\n') catch return error.Unavailable) orelse
            return error.Unavailable;
        if (std.mem.eql(u8, reply, "missing")) return error.NotFound;
        const split = std.mem.findScalar(u8, reply, '\t') orelse return error.Invalid;
        const revision = std.fmt.parseInt(u32, reply[0..split], 10) catch return error.Invalid;
        const bytes = reply[split + 1 ..];
        if (bytes.len > out.len) return error.Limit;
        @memcpy(out[0..bytes.len], bytes);
        return .{ .bytes = out[0..bytes.len], .revision = revision };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedScript;
    var worker: Worker = .{};
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.sh(), sdk.fs() },
        .mount = .{
            .binding = binding,
            .grants = .{ .read = true, .write = true, .max_bytes = 4096 },
            .worker = .{
                .context = &worker,
                .binding = Worker.current,
                .claim = Worker.claim,
                .execute = Worker.execute,
            },
        },
    });
    defer os.deinit();
    const stdout = std.Io.File.stdout();
    var result = os.sh.exec(.{ .source = args[1] }) catch |err| {
        try stdout.writeStreamingAll(init.io, "end\t");
        try stdout.writeStreamingAll(init.io, @errorName(err));
        return stdout.writeStreamingAll(init.io, "\n");
    };
    defer result.deinit();
    if (result.exit_code != 0 or result.stderr.len != 0) return error.ShellFailure;
    try stdout.writeStreamingAll(init.io, "end\tok\n");
    try stdout.writeStreamingAll(init.io, result.stdout);
}
