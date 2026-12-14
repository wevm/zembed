//! Build each revision's host tools for the CPU baseline shared by Linux runners.

const std = @import("std");

pub fn build(b: *std.Build) void {
    // The runner that executes these tools can lack instructions on the build runner.
    b.graph.host = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .cpu_model = .baseline,
    });
    @import("build.zig").build(b);
}
