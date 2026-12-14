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

    // CI copies this build file to both revisions. Link each driver to that revision's SDK.
    const files = b.addExecutable(.{
        .name = "bench-files",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/files.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "sdk", .module = b.modules.get("sdk").? }},
        }),
    });
    const tools = b.top_level_steps.get("metric-tools").?;
    tools.step.dependOn(&b.addInstallArtifact(files, .{}).step);
}
