//! Builds the frozen Zig engine as the programs that the Blood engine is compared with.
//! `tools/reference.sh` copies this file beside the `build.zig` of release v0.46.1, whose steps and
//! modules it uses, so every program links the engine exactly as that release built it.
//!
//! The release has most of the programs. This file adds the recorders of `conform --replay`, the
//! Python probe and the dump of the natives.
const std = @import("std");
const release = @import("build.zig");
const Compile = std.Build.Step.Compile;
const Module = std.Build.Module;

/// The steps of the release that install what they build.
const installs = [_][]const u8{
    "metric-tools", // zembed-cell, cell-snap, both Wasm cells, the shell's bench host
    "bench-python",
    "core",
    "core-wasm",
    "sdk-parity",
    "sdk-store",
};

/// The programs that a step of the release only runs or compiles, and that step.
const programs = [_][2][]const u8{
    .{ "checkpoints", "checkpoints" }, // writes a release's checkpoints with `ROOT --write`
    .{ "jsdiff", "jsdiff" },
    .{ "jsmod", "jsmod" },
    .{ "check-tools", "test262" },
    .{ "check-tools", "shellspec" },
    .{ "check-tools", "pyspec" },
    .{ "check-tools", "pyregr" },
};

pub fn build(b: *std.Build) void {
    release.build(b);
    const step = b.step("reference", "Install every program of the reference");
    for (installs) |name| step.dependOn(&b.top_level_steps.get(name).?.step);
    for (programs) |program| install(b, step, find(b, program[0], program[1]));

    // The simulation's cell, since the recorders stand between that driver and its engine.
    const cell = find(b, "check", "zembed_sim").root_module.import_table.get("cell").?;
    const recorders = b.step("recorders", "Install the recorders that `conform --replay` reads");
    record(b, recorders, cell);
    step.dependOn(recorders);

    const python = find(b, "check-tools", "pyregr").root_module.import_table.get("python").?;
    install(b, step, host(b, "pyprobe", "reference/pyprobe.zig", &.{
        .{ .name = "python", .module = python },
    }));
    // The natives are private to the interpreter, so the dump's root lies among its files.
    install(b, step, host(b, "natives", "src/python/reference_natives.zig", &.{
        .{ .name = "python_image", .module = python.import_table.get("python_image").? },
        .{ .name = "python_capi", .module = python.import_table.get("python_capi").? },
    }));
}

/// The program `name` that the step `from` of the release depends on, itself or through a run.
fn find(b: *std.Build, from: []const u8, name: []const u8) *Compile {
    const top = b.top_level_steps.get(from) orelse std.debug.panic("the release has no step {s}", .{from});
    for (top.step.dependencies.items) |direct| {
        if (named(direct, name)) |exe| return exe;
        for (direct.dependencies.items) |item| if (named(item, name)) |exe| return exe;
    }
    std.debug.panic("the step {s} of the release builds no {s}", .{ from, name });
}

fn named(step: *std.Build.Step, name: []const u8) ?*Compile {
    const exe = step.cast(Compile) orelse return null;
    return if (std.mem.eql(u8, exe.name, name)) exe else null;
}

fn install(b: *std.Build, step: *std.Build.Step, exe: *Compile) void {
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
}

fn module(b: *std.Build, root: []const u8, imports: []const Module.Import) *Module {
    return b.createModule(.{
        .root_source_file = b.path(root),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = imports,
    });
}

fn host(b: *std.Build, name: []const u8, root: []const u8, imports: []const Module.Import) *Compile {
    return b.addExecutable(.{ .name = name, .root_module = module(b, root, imports) });
}

/// The programs that write what the engine does with each cell to descriptor 3. Each is a driver of
/// the release, or one beside this file, over `record.zig` in place of the engine.
fn record(b: *std.Build, step: *std.Build.Step, cell: *Module) void {
    const recorder = module(b, "reference/record.zig", &.{
        .{ .name = "real_cell", .module = cell },
        .{ .name = "real_js", .module = cell.import_table.get("js").? },
    });
    const drivers = [_][2][]const u8{
        .{ "record-sim", "tests/sim/zembed.zig" },
        .{ "record-forge", "reference/forge.zig" },
        .{ "record-pairs", "tests/migration/pairs.zig" },
        .{ "record-syntax", "reference/syntax.zig" },
        .{ "record-thaw", "tests/thaw_fuzz.zig" },
        .{ "record-types", "tests/typescript.zig" },
    };
    for (drivers) |driver| {
        const root = module(b, driver[1], &.{
            .{ .name = "cell", .module = recorder },
            .{ .name = "js", .module = recorder },
            .{ .name = "jsgen", .module = module(b, "tools/jsgen.zig", &.{}) },
        });
        // The fuzz roots hold a test over their corpus and no `main`.
        const fuzz = std.mem.eql(u8, driver[0], "record-thaw") or std.mem.eql(u8, driver[0], "record-types");
        install(b, step, if (fuzz)
            b.addTest(.{ .name = driver[0], .root_module = root })
        else
            b.addExecutable(.{ .name = driver[0], .root_module = root }));
    }
}
