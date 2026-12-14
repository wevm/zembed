//! Build both test processes as consumers of the public SDK.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zembed", .{ .target = target, .optimize = optimize }).module("sdk");
    for ([_][]const u8{ "transfer", "transfer-worker" }) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("../{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }) });
        b.installArtifact(exe);
    }
}
