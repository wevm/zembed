//! The Zig package that `zig fetch` takes from this repository: the module `sdk` of `bindings/zig`
//! over the C library. A release pins its libraries in `build.zig.zon`, and `-Dlibrary` or
//! `-Dlibraries` names a local one. `bindings/zig/build.zig` builds the suite and the examples.
const std = @import("std");
const binding = @import("bindings/zig/build.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = binding.add(b, "bindings/zig/", binding.arguments(b, target, optimize));
}
