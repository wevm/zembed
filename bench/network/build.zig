//! Build the native network program driver against this checkout's public SDK.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const root = b.createModule(.{
        .root_source_file = b.path("native.zig"),
        .target = target,
        .optimize = .safe,
        .strip = true,
        .link_libc = true,
    });
    const dep = b.dependency("zembed", .{ .target = target, .optimize = .safe });
    root.addImport("sdk", dep.module("sdk"));
    root.linkSystemLibrary("sqlite3", .{});
    b.installArtifact(b.addExecutable(.{ .name = "network-sdk", .root_module = root }));
}
