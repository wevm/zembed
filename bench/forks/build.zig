//! Build independent native drivers with the same clocks, workload and release flags.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const archive = b.option([]const u8, "sqlite", "Absolute path to libsqlite3.a") orelse
        "/usr/lib/x86_64-linux-gnu/libsqlite3.a";
    const sqlite_only = b.option(bool, "sqlite-only", "Build just the control") orelse false;
    for ([_][]const u8{ "sqlite", "zembed" }, 0..) |name, i| {
        if (sqlite_only and i == 1) break;
        const root = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .safe,
            .strip = true,
            .link_libc = true,
        });
        const options = b.addOptions();
        options.addOption(bool, "sqlite", i == 0);
        root.addOptions("config", options);
        if (i == 0) {
            root.addObjectFile(.{ .cwd_relative = archive });
            root.linkSystemLibrary("m", .{});
        } else {
            const dep = b.dependency("zembed", .{ .target = target, .optimize = .safe });
            root.addImport("sdk", dep.module("sdk"));
        }
        b.installArtifact(b.addExecutable(.{ .name = name, .root_module = root }));
    }
}
