//! Compile separate stripped consumers of each public SDK.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const config = .{ .target = target, .optimize = std.lang.Optimize.safe };
    const baseline = b.dependency("baseline", config).module("sdk");
    const prior = b.dependency("prior", config).module("sdk");
    const current = b.dependency("current", config).module("sdk");
    inline for (.{ "live", "stored", "recycle", "prior", "candidate" }, 0..) |name, i| {
        const options = b.addOptions();
        options.addOption(bool, "advance", i != 0);
        options.addOption(bool, "recycle", i == 2);
        const root = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .safe,
            .strip = true,
        });
        root.addImport("sdk", switch (i) {
            3 => prior,
            4 => current,
            else => baseline,
        });
        root.addOptions("config", options);
        const exe = b.addExecutable(.{ .name = name, .root_module = root });
        const install = b.addInstallArtifact(exe, .{});
        b.step(name, "Build " ++ name).dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }
}
