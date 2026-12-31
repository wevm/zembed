//! A consumer of the released Zig package, as Zeptos builds it: `zig fetch --save=zembed` on the
//! archive of a release, then `zig build run`. `tests/sdk/zig-package.ts` runs it, so a file the
//! build needs but `.paths` in build.zig.zon leaves out fails before a release ships it.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zembed = b.dependency("zembed", .{ .target = target, .optimize = optimize, .binding = true });
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sdk", .module = zembed.module("sdk") }},
    }) });
    const run = b.addRunArtifact(exe);
    run.expectStdOutEqual("4.0\n");
    b.step("run", "Run Python from the packed package").dependOn(&run.step);
}
