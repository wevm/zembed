//! A consumer of the packed zembed package, as Zeptos builds it: `zig fetch --save=zembed` on
//! the archive of a commit, then `zig build run`. Verify runs it, so a file the build needs but
//! `.paths` in build.zig.zon leaves out fails before a release ships it.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zembed = b.dependency("zembed", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sdk", .module = zembed.module("sdk") },
            .{ .name = "python_image", .module = zembed.module("python-image") },
        },
    }) });
    const run = b.addRunArtifact(exe);
    run.expectStdOutEqual("4.0\n");
    b.step("run", "Run Python from the packed package").dependOn(&run.step);
}
