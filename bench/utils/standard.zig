//! Measure the standard process entrypoint with the same registry and dispatch loop.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    return @import("command.zig").execute(init.minimal, init.io, init.gpa);
}
