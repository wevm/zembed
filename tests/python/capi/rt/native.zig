//! Runs the C runtime's test program natively: `native REFERENCE` exits 1 when the output
//! differs from the file REFERENCE, which the same program printed on the host's libc.
//!
//! The executable also links the program's C++ half built on the host's libc++ and runs it
//! first, so the host's and the runtime's exception machinery live in one process.
const std = @import("std");
const host = @import("host.zig");

extern fn cxx_tests() void;

pub fn main(init: std.process.Init) !u8 {
    cxx_tests();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(1 << 20);
    const expected = try cwd.readFileAlloc(init.io, args[1], init.arena.allocator(), limit);
    const length = host.run();
    const actual = host.output()[0..length];
    if (std.mem.eql(u8, actual, expected)) return 0;
    const report = "the runtime printed:\n{s}\nthe host's libc printed:\n{s}\n";
    std.debug.print(report, .{ actual, expected });
    return 1;
}
