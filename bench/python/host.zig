//! The native host of the Python benchmark: Zembed's Python through the public Zig SDK.
//!
//! bench-python-host SCRIPT
//!
//! Creates a sandbox with `python()` at the SDK's ceilings, 10 billion fuel and a 64 MiB heap,
//! and runs SCRIPT with `sandbox.py.exec`. The script's stdout and stderr go to this process's,
//! and its status becomes the exit code. The runner times the process from spawn to exit.
const std = @import("std");
const assert = std.debug.assert;
const sdk = @import("sdk");

// Skip the 256 KiB signal stack that startup clears, as `zembed-cell` does.
pub const std_options: std.Options = .{ .signal_stack_size = null };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.Usage;
    const source = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(64 << 20));
    assert(source.len > 0);

    // The allocator `zembed-cell` ships with, not the checking one ReleaseSafe hands `main`.
    var sandbox = try sdk.Sandbox.create(std.heap.smp_allocator, io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{sdk.python()},
    });
    defer sandbox.deinit();
    var result = try sandbox.py.exec(source, .{});
    defer result.deinit();
    assert(result.stdout.len + result.stderr.len <= result.bytes.len);

    var buffer: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    try out.interface.writeAll(result.stdout);
    try out.interface.flush();
    var err = std.Io.File.stderr().writerStreaming(io, &buffer);
    try err.interface.writeAll(result.stderr);
    try err.interface.flush();
    std.process.exit(result.exit_code);
}
