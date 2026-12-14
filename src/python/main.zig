//! Python command with finite stdin and no host files. Zembed's --worker mode
//! exchanges one JSON frame per line instead of reading stdin as guest text.
const std = @import("std");
const python = @import("root.zig");
const bridge = @import("bridge.zig");
const File = std.Io.File;

// The command has no native signal handler that needs a separate stack.
pub const std_options: std.Options = .{ .signal_stack_size = null };

var buffer: [bridge.capacity + 1]u8 = undefined;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--worker")) return worker(io);

    const argv = try arena.alloc([]const u8, @max(1, args.len));
    argv[0] = "python3";
    if (args.len > 1) {
        for (args[1..], argv[1..]) |arg, *dest| dest.* = arg;
    }
    var stdin = File.stdin().readerStreaming(io, &.{});
    const len = try stdin.interface.readSliceShort(&buffer);
    if (len > bridge.capacity) {
        try File.stderr().writeStreamingAll(io, "python3: stdin exceeds 256 KiB\n");
        return 2;
    }
    const options: python.Options = .{
        .argv = argv,
        .stdin = buffer[0..len],
    };
    const result = bridge.runDenied(options) catch |err| {
        try File.stderr().writeStreamingAll(io, @errorName(err));
        try File.stderr().writeStreamingAll(io, "\n");
        return 2;
    };
    try File.stdout().writeStreamingAll(io, result.stdout);
    try File.stderr().writeStreamingAll(io, result.stderr);
    return result.code;
}

fn worker(io: std.Io) !u8 {
    var stdin = File.stdin().readerStreaming(io, &buffer);
    var bytes: [4096]u8 = undefined;
    var stdout = File.stdout().writerStreaming(io, &bytes);
    while (true) {
        const line = stdin.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return err,
            error.StreamTooLong => {
                // Reject the whole frame without treating a suffix as the next start.
                _ = stdin.interface.discardDelimiterInclusive('\n') catch |end| switch (end) {
                    error.EndOfStream => 0,
                    error.ReadFailed => return end,
                };
                try File.stdout().writeStreamingAll(io, "null\n");
                continue;
            },
        } orelse return 0;
        try stdout.interface.writeAll(bridge.exchange(line));
        try stdout.interface.writeByte('\n');
        try stdout.interface.flush();
    }
}
