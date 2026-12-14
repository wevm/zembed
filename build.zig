//! zembed build. `zig build` installs `zembed-cell`. `zig build verify` compiles everything and
//! runs the integration checks beside each other. `zig build spec lab mutate` model-checks the
//! packets and plants the recorded bugs those checks must catch, which CI splits with
//! `-Dpackets=`.
//!
//! Modules for consumers: `zembed`, the engine (`src/zembed.zig`), and `cell`, a cell on it with
//! fuel slices, nested host calls, and snapshots (`src/cell/cell.zig`). Artifacts: `zembed-cell`,
//! the cell process, and the lazy path `zembed-cell.wasm`, which the `wasm` step installs.
//!
//! `test` runs every Verify group. `src/build/tests.zig` groups the same steps by language
//! and concern. `verify` keeps the offline engine checks. Nightly runs the deeper model checks,
//! proofs, mutations and fuzz targets separately.
//!
//! The spec steps need Java and tla2tools.jar: `-Djava=` and `-Dtla2tools=`, or the `JAVA` and
//! `TLA2TOOLS_JAR` environment variables. The wasm step needs Binaryen's `wasm-opt`:
//! `-Dwasm-opt=`, `WASM_OPT`, or `wasm-opt` on `PATH`. `proofs` needs `-Dlean=`. Each fails when
//! its tool is missing, so no check passes by skipping.
const std = @import("std");
const tests = @import("src/build/tests.zig");

const zig_version: std.SemanticVersion = .{ .major = 0, .minor = 17, .patch = 1 };

comptime {
    // Fail early and plainly on any other compiler (AGENTS.md, Zig rules, Version).
    const builtin = @import("builtin");
    if (builtin.zig_version.order(zig_version) != .eq)
        @compileError(std.fmt.comptimePrint("zembed needs Zig {f}, found {f}", .{ zig_version, builtin.zig_version }));
}

/// A packet: a stateful part with a TLA+ model, a lab, and planted bugs.
const Packet = struct {
    name: []const u8,
    dir: []const u8,
    /// The configs whose state graphs the lab walks.
    labs: []const Lab,
    /// The module the lab imports under the packet's name.
    module: []const u8,
};

/// One lab run: a config, and the lab's arguments after the graph.
const Lab = struct {
    config: []const u8,
    args: []const []const u8,
    /// A walk at large bounds, which `lab` runs only with `-Dfull`. `mutate` walks it always.
    deep: bool = false,
};

const Model = struct { name: []const u8, dir: []const u8 };
const file_model: Model = .{ .name = "files", .dir = "specs/core/003-files" };
const recovery_model: Model = .{ .name = "recovery", .dir = "specs/core/009-recovery" };
// A model precedes its core. Move its entry to packets when the lab can walk real code.
const models = [_]Model{
    .{ .name = "kernel", .dir = "specs/core/001-kernel" },
    .{ .name = "volume", .dir = "specs/core/002-volume" },
    .{ .name = "handoff", .dir = "specs/core/004-handoff" },
    .{ .name = "store", .dir = "specs/core/005-store" },
};

const network = Packet{
    .name = "network",
    .dir = "specs/core/010-network",
    .labs = &.{.{ .config = "network", .args = &.{} }},
    .module = "src/net/journal.zig",
};

const packets = [_]Packet{
    .{ .name = "cursor", .dir = "specs/shell/015-cursor", .labs = &.{
        .{ .config = "cursor-lab", .args = &.{} },
    }, .module = "src/utils/cursor.zig" },
    .{ .name = "admission", .dir = "specs/shell/002-admission", .labs = &.{
        .{ .config = "admission-lab", .args = &.{} },
    }, .module = "src/shell/admission.zig" },
    .{ .name = "forks", .dir = "specs/core/007-forks", .labs = &.{
        .{ .config = "forks", .args = &.{} },
    }, .module = "src/files/fork_plan.zig" },
    .{ .name = "mounts", .dir = "specs/core/008-mounts", .labs = &.{
        .{ .config = "mounts", .args = &.{} },
    }, .module = "src/mount/recovery.zig" },
    // Each graph records its own pipe capacity.
    .{ .name = "jobpipes", .dir = "specs/core/006-jobs", .labs = &.{
        .{ .config = "jobpipes", .args = &.{} },
        .{ .config = "jobpipes-one", .args = &.{} },
    }, .module = "src/kernel/pipe.zig" },
    .{ .name = recovery_model.name, .dir = recovery_model.dir, .labs = &.{
        .{ .config = "recovery", .args = &.{} },
    }, .module = "src/recovery/protocol.zig" },
    .{ .name = file_model.name, .dir = file_model.dir, .labs = &.{
        .{ .config = "files", .args = &.{} },
    }, .module = "src/files/volume.zig" },
    network,
    // The arguments are each config's `Budget` and `Slice`.
    .{ .name = "cellrun", .dir = "specs/javascript/018-cells", .labs = &.{
        .{ .config = "cellrun-lab", .args = &.{ "3", "1" } },
        .{ .config = "cellrun-whole", .args = &.{ "4", "0" } },
    }, .module = "src/cell/cellrun.zig" },
    // The arguments are each config's `N` and `R`. The lab drives the whole engine.
    .{ .name = "jobs", .dir = "specs/javascript/011-promises", .labs = &.{
        .{ .config = "jobs-lab", .args = &.{ "2", "3" } },
    }, .module = "src/zembed.zig" },
    // The argument is each config's `N`. The lab drives the whole engine with modules.
    .{ .name = "modules", .dir = "specs/javascript/012-modules", .labs = &.{
        .{ .config = "modules-lab", .args = &.{"2"} },
    }, .module = "src/zembed.zig" },
    .{ .name = "python", .dir = "specs/python/009-delivery", .labs = &.{
        .{ .config = "python", .args = &.{"4"} },
    }, .module = "src/python/delivery.zig" },
};

const Images = struct { stored: *std.Build.Module, compressed: *std.Build.Module };

const Library = enum { esnext, web, node };

// Keep library internals in one lexical scope, separate from custom setup scripts.
fn imageScripts(b: *std.Build, lib: Library, custom: []const std.Build.LazyPath) []const std.Build.LazyPath {
    if (lib == .esnext) return custom;
    const web = .{ "bind", "utf8", "console", "random", "noble/crypto", "idna/data", "web", "bytes" };
    const node = .{
        "buffer",  "host",   "events", "process",     "path",           "fs",     "util",            "assert", "child-process",
        "crypto",  "module", "os",     "querystring", "string-decoder", "timers", "timers-promises", "url",    "zlib",
        "globals",
    };
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(b.allocator, "(() => { 'use strict';") catch @panic("OOM");
    // Nanocode's decoder compiles modules to guest functions under the cell's own limits.
    parts.append(
        b.allocator,
        "Object.defineProperty(globalThis, 'WebAssembly', { writable: true, configurable: true, value: (function(WebAssembly) {\n" ++
            @embedFile("src/lib/wasm/runtime.js") ++ "\n})({}) });",
    ) catch @panic("OOM");
    inline for (web ++ node, 0..) |file, i| {
        if (i < web.len or lib == .node) {
            parts.append(b.allocator, @embedFile("src/lib/" ++ file ++ ".js")) catch @panic("OOM");
        }
    }
    parts.append(b.allocator, "})();") catch @panic("OOM");
    const source = std.mem.join(b.allocator, "\n", parts.items) catch @panic("OOM");
    const scripts = b.allocator.alloc(std.Build.LazyPath, custom.len + 1) catch @panic("OOM");
    scripts[0] = b.addWriteFiles().add("library.js", source);
    @memcpy(scripts[1..], custom);
    return scripts;
}

fn buildImages(b: *std.Build, tool: *std.Build.Step.Compile, scripts: []const std.Build.LazyPath, contract: []const u8) Images {
    const run = b.addRunArtifact(tool);
    const files = b.addWriteFiles();
    _ = files.addCopyFile(run.addOutputFileArg("realm.img"), "realm.img");
    const heap = run.addOutputFileArg("realm.stored");
    _ = files.addCopyFile(heap, "realm.stored");
    run.addFileArg(b.path("src/cell/prelude.js"));
    _ = files.addCopyFile(run.addOutputFileArg("prelude.lz"), "prelude.lz");
    if (scripts.len != 0 or contract.len != 0) {
        run.addArg(contract);
        for (scripts) |script| run.addFileArg(script);
    }
    // Linux maps the stored heap copy-on-write at a whole-page offset. Wasm downloads
    // only the compressed template and expands it once per instance.
    // macOS reads frozen objects directly and needs only heap alignment, not page padding.
    const stored = "const alignment = if (@import(\"builtin\").os.tag == .macos) 16 else 16 << 10;\n" ++
        "const data align(alignment) = @embedFile(\"realm.stored\").*;\n" ++
        "pub const bytes: []const u8 = &data;\n";
    const compressed = "pub const bytes = @embedFile(\"realm.img\");\n" ++
        "pub const source = @embedFile(\"prelude.lz\");\n";
    // An initializer may change any global the sample program needs. Only train on
    // the standard realm, even when the host embeds its own scripts.
    const training = if (scripts.len == 0) heap else blk: {
        const standard = b.addRunArtifact(tool);
        _ = standard.addOutputFileArg("realm.img");
        const base = standard.addOutputFileArg("realm.stored");
        standard.addFileArg(b.path("src/cell/prelude.js"));
        _ = standard.addOutputFileArg("prelude.lz");
        break :blk base;
    };
    const bootstrap = b.addWriteFiles();
    _ = bootstrap.addCopyFile(training, "realm.stored");
    const image = b.createModule(.{ .root_source_file = bootstrap.add("bootstrap.zig", stored) });
    const backend = jsCellModule(b, b.graph.host, .Debug, image);
    const generator = devTool(b, "dictionary", "tools/dictionary.zig", &.{
        .{ .name = "cell", .module = backend },
        .{ .name = "js", .module = backend.import_table.get("js").? },
    });
    const generate = b.addRunArtifact(generator);
    _ = files.addCopyFile(generate.addOutputFileArg("dictionary.lz"), "dictionary.lz");
    const dict = "pub const dictionary = @embedFile(\"dictionary.lz\");\n";
    return .{
        .stored = b.createModule(.{ .root_source_file = files.add("stored.zig", stored ++ dict) }),
        .compressed = b.createModule(.{ .root_source_file = files.add("image.zig", compressed ++ dict) }),
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const java = b.option([]const u8, "java", "Java runtime for TLC") orelse b.graph.environ_map.get("JAVA") orelse "java";
    const tla2tools = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse b.graph.environ_map.get("TLA2TOOLS_JAR");
    // Main and the nightly pass -Dfull: the simulation over its full seeds, and the model checks
    // and lab walks at large bounds (`deep` in `check.tsv` and `packets`).
    const full = b.option(bool, "full", "Run the simulation over its full seeds and model-check deep bounds (default off)") orelse false;
    const wasm_opt = b.option([]const u8, "wasm-opt", "Binaryen wasm-opt for the wasm module") orelse b.graph.environ_map.get("WASM_OPT") orelse "wasm-opt";
    const strip = b.option(bool, "strip", "Strip zembed-cell (default: on outside Debug)") orelse (optimize != .debug);

    // The engine, the module consumers import.
    const zembed = b.addModule("zembed", .{ .root_source_file = b.path("src/zembed.zig"), .target = target, .optimize = optimize });

    // The realm image each cell restores, recorded at build time from a realm that ran
    // `builtins.js` and compiled the cell's prelude as source 1 (tools/jsimage.zig).
    const js_host = b.createModule(.{ .root_source_file = b.path("src/zembed.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    const jsimage = devTool(b, "jsimage", "tools/jsimage.zig", &.{.{ .name = "js", .module = js_host }});
    const lib = b.option(Library, "lib", "Cell library (default: esnext)") orelse .esnext;
    const setup_scripts = b.option([]const std.Build.LazyPath, "image-script", "Trusted setup scripts in execution order") orelse &.{};
    const scripts = imageScripts(b, lib, setup_scripts);
    const contract = b.option([]const u8, "image-contract", "Host operation contract for snapshot compatibility") orelse "";
    const images = buildImages(b, jsimage, scripts, contract);
    const realm_image = images.compressed;
    const realm_stored = images.stored;

    // The cell, the second module consumers import, on the engine above.
    const bare_wasm = target.result.cpu.arch.isWasm() and target.result.os.tag == .freestanding;
    const cell = b.addModule("cell", .{
        .root_source_file = b.path("src/cell/cell.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !bare_wasm and target.result.os.tag != .linux,
        .imports = &.{
            .{ .name = "js", .module = zembed },
            .{ .name = "realm_image", .module = if (bare_wasm) realm_image else realm_stored },
            .{ .name = "cellrun", .module = b.createModule(.{ .root_source_file = b.path("src/cell/cellrun.zig"), .target = target, .optimize = optimize }) },
        },
    });
    const volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
    const kernel = b.addModule("kernel", .{
        .root_source_file = b.path("src/kernel/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const shell = shellModule(b, volume, kernel);
    const checkpoint = b.createModule(.{
        .root_source_file = b.path("src/shell/checkpoint.zig"),
        .imports = &.{
            .{ .name = "shell", .module = shell },
            .{ .name = "mount", .module = shell.import_table.get("mount").? },
        },
    });
    const python_vm = b.createModule(.{ .root_source_file = b.path("src/python/root.zig") });
    const utility_jobs = utilityModule(b, shell);
    const recovery = b.createModule(.{
        .root_source_file = b.path("src/recovery/bridge.zig"),
        .target = target,
        .optimize = optimize,
    });
    recovery.addImport("kernel", kernel);
    recovery.addImport("shell", shell);
    recovery.addImport("python_vm", python_vm);
    recovery.addImport("utility_jobs", utility_jobs);
    const net_kernel = b.createModule(.{ .root_source_file = b.path("src/net/kernel.zig") });
    const sdk = b.addModule("sdk", .{
        .root_source_file = b.path("src/sdk/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend", .module = cell },
            .{ .name = "files", .module = volume },
            .{ .name = "python_vm", .module = python_vm },
            .{ .name = "shell", .module = shell },
            .{ .name = "checkpoint", .module = checkpoint },
            .{ .name = "utility_jobs", .module = utility_jobs },
            .{ .name = "mount", .module = shell.import_table.get("mount").? },
            .{ .name = "kernel", .module = kernel },
            .{ .name = "recovery", .module = recovery },
            .{ .name = "net_kernel", .module = net_kernel },
            .{ .name = "network", .module = b.createModule(.{ .root_source_file = b.path("src/net/root.zig") }) },
        },
    });
    const zembed_cell = b.addExecutable(.{ .name = "zembed-cell", .root_module = b.createModule(.{ .root_source_file = b.path("src/cell/main.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "backend", .module = cell }} }) });
    zembed_cell.root_module.strip = strip;
    // Linux cells build JS traces from VM frames. Keep native unwinding for debug builds.
    if (strip and target.result.os.tag == .linux) zembed_cell.root_module.unwind_tables = .none;
    b.installArtifact(zembed_cell);
    // The cell for JavaScript hosts, wasm32-wasi since the cell reads the clock through libc.
    const cell_wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wasm_backend = jsCellModule(b, cell_wasm_target, .ReleaseSmall, realm_image);
    const pack = devTool(b, "pack", "tools/pack.zig", &.{.{ .name = "js", .module = js_host }});
    const custom = scripts.len != 0;
    const cell_wasm = cellWasm(b, wasm_opt, wasm_backend, pack, .plain, custom, lib);
    const typed_wasm = cellWasm(b, wasm_opt, wasm_backend, pack, .typed, custom, lib);
    const latency = b.addSystemCommand(&.{ "node", "--no-warnings" });
    latency.addFileArg(b.path("bench/compilation.mjs"));
    latency.addFileArg(cellWasm(b, wasm_opt, wasm_backend, pack, .timed, custom, lib));
    latency.has_side_effects = true;
    b.step("type-latency", "Measure type erasure inside the Wasm compiler").dependOn(&latency.step);
    const typed_step = b.step("wasm-ts", "Build the cell with both JavaScript and TypeScript");
    typed_step.dependOn(&b.addInstallBinFile(typed_wasm, "zembed-cell-ts.wasm").step);
    b.addNamedLazyPath("zembed-cell-ts.wasm", typed_wasm);
    const wasm_step = b.step("wasm", "Build zembed-cell.wasm for JavaScript hosts");
    wasm_step.dependOn(&b.addInstallBinFile(cell_wasm, "zembed-cell.wasm").step);
    const wasm_volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
    const wasm_kernel = b.createModule(.{ .root_source_file = b.path("src/kernel/root.zig") });
    const wasm_shell = shellModule(b, wasm_volume, wasm_kernel);
    const wasm_utilities = utilityModule(b, wasm_shell);
    const recovery_step = b.step("wasm-recovery", "Build portable job recovery");
    wasm_step.dependOn(recovery_step);
    var recovery_base: std.Build.LazyPath = undefined;
    inline for (.{ "base", "bridge", "cell", "checkpoint" }) |root| {
        const stored_shell = comptime std.mem.eql(u8, root, "checkpoint");
        const programs = comptime std.mem.eql(u8, root, "bridge");
        const base = comptime std.mem.eql(u8, root, "base");
        const name = if (stored_shell) "zembed-shell-checkpoint" else if (programs) "zembed-recovery-programs" else if (base) "zembed-recovery" else "zembed-recovery-cell";
        const durable = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(if (stored_shell) "src/shell/checkpoint.zig" else "src/recovery/" ++ root ++ ".zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
        }) });
        durable.root_module.addImport("kernel", wasm_kernel);
        if (stored_shell) {
            durable.root_module.addImport("shell", wasm_shell);
            durable.root_module.addImport("mount", wasm_shell.import_table.get("mount").?);
        }
        if (programs) {
            durable.root_module.addImport("shell", wasm_shell);
            durable.root_module.addImport("python_vm", b.createModule(.{ .root_source_file = b.path("src/python/root.zig") }));
        }
        durable.root_module.addImport("utility_jobs", wasm_utilities);
        durable.entry = .disabled;
        durable.rdynamic = true;
        durable.stack_size = if (programs or stored_shell) 512 << 10 else 128 << 10;
        const compress = b.addSystemCommand(&.{ wasm_opt, "-Oz", "--strip-debug", "--strip-producers", "--all-features", "--disable-custom-descriptors" });
        if (base) compress.addArgs(&.{ "--flatten", "--rereloop", "-Oz", "--converge" });
        compress.addArtifactArg(durable);
        compress.addArg("-o");
        const recovery_wasm = compress.addOutputFileArg(name ++ ".wasm");
        if (base) recovery_base = recovery_wasm;
        recovery_step.dependOn(&b.addInstallBinFile(recovery_wasm, name ++ ".wasm").step);
        b.addNamedLazyPath(name ++ ".wasm", recovery_wasm);
    }
    const guard = b.addExecutable(.{ .name = "zembed-mount", .root_module = b.createModule(.{
        .root_source_file = b.path("src/mount/bridge.zig"),
        .imports = &.{.{ .name = "mount", .module = wasm_shell.import_table.get("mount").? }},
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .strip = true,
        .unwind_tables = .none,
    }) });
    guard.entry = .disabled;
    guard.rdynamic = true;
    guard.stack_size = 128 << 10;
    const optimize_guard = b.addSystemCommand(&.{ wasm_opt, "-Oz", "--converge", "--strip-debug", "--strip-producers", "--all-features", "--disable-custom-descriptors" });
    optimize_guard.addArtifactArg(guard);
    optimize_guard.addArg("-o");
    const guard_wasm = optimize_guard.addOutputFileArg("zembed-mount.wasm");
    wasm_step.dependOn(&b.addInstallBinFile(guard_wasm, "zembed-mount.wasm").step);
    b.addNamedLazyPath("zembed-mount.wasm", guard_wasm);
    const python = b.addExecutable(.{ .name = "zembed-python", .root_module = b.createModule(.{
        .root_source_file = b.path("src/python/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    }) });
    b.step("python", "Install the Python comparison host").dependOn(&b.addInstallArtifact(python, .{}).step);
    const py = b.addExecutable(.{ .name = "zembed-python", .root_module = b.createModule(.{
        .root_source_file = b.path("src/python/bridge.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .strip = true,
        .unwind_tables = .none,
    }) });
    const net = b.addExecutable(.{ .name = "zembed-net", .root_module = b.createModule(.{
        .root_source_file = b.path("src/net/bridge.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .strip = true,
        .unwind_tables = .none,
    }) });
    const jobs = b.addExecutable(.{ .name = "zembed-jobs", .root_module = b.createModule(.{
        .root_source_file = b.path("src/kernel/bridge.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .strip = true,
        .unwind_tables = .none,
    }) });
    py.entry = .disabled;
    py.rdynamic = true;
    py.stack_size = 512 << 10;
    py.max_memory = 5 << 20;
    const reduce = b.addSystemCommand(&.{ wasm_opt, "-Oz", "--strip-debug", "--strip-producers", "--all-features", "--disable-custom-descriptors" });
    reduce.addArtifactArg(py);
    reduce.addArg("-o");
    const py_wasm = reduce.addOutputFileArg("zembed-python.wasm");
    const py_step = b.step("wasm-python", "Build the standalone Python interpreter");
    py_step.dependOn(&b.addInstallBinFile(py_wasm, "zembed-python.wasm").step);
    wasm_step.dependOn(py_step);
    b.addNamedLazyPath("zembed-python.wasm", py_wasm);
    jobs.root_module.addImport("kernel", wasm_kernel);
    jobs.root_module.addImport("utility_jobs", wasm_utilities);
    const wasm_net_kernel = b.createModule(.{ .root_source_file = b.path("src/net/kernel.zig") });
    jobs.root_module.addImport("net_kernel", wasm_net_kernel);
    jobs.entry = .disabled;
    jobs.rdynamic = true;
    jobs.stack_size = 128 << 10;
    const compact = b.addSystemCommand(&.{ wasm_opt, "-Oz", "--strip-debug", "--strip-producers", "--all-features", "--disable-custom-descriptors" });
    compact.addArtifactArg(jobs);
    compact.addArg("-o");
    const jobs_wasm = compact.addOutputFileArg("zembed-jobs.wasm");
    const jobs_step = b.step("wasm-jobs", "Build the standalone command scheduler");
    jobs_step.dependOn(&b.addInstallBinFile(jobs_wasm, "zembed-jobs.wasm").step);
    wasm_step.dependOn(jobs_step);
    b.addNamedLazyPath("zembed-jobs.wasm", jobs_wasm);
    const fs_step = b.step("wasm-fs", "Build the private filesystem with and without shell support");
    wasm_step.dependOn(fs_step);
    var volumes: [3]std.Build.LazyPath = undefined;
    for ([_][]const u8{ "zembed-fs", "zembed-sh", "zembed-store" }, &volumes, 0..) |name, *image, index| {
        const files = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path("src/files/bridge.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
            }),
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
        }) });
        files.root_module.addImport("files", wasm_volume);
        if (index == 1) files.root_module.addImport("shell", wasm_shell);
        files.entry = .disabled;
        const config = b.addOptions();
        config.addOption(bool, "shell", index == 1);
        config.addOption(bool, "stored", index == 2);
        files.root_module.addOptions("config", config);
        files.rdynamic = true;
        files.stack_size = 128 << 10;
        const shrink = b.addSystemCommand(&.{
            wasm_opt,                            "-Oz",                             "--converge",              "--strip-debug",       "--strip-producers",
            "--enable-bulk-memory-opt",          "--enable-call-indirect-overlong", "--enable-extended-const", "--enable-multivalue", "--enable-mutable-globals",
            "--enable-nontrapping-float-to-int", "--enable-sign-ext",               "--enable-simd",
        });
        // Rebuild control flow after inlining the shell and its stream utilities.
        if (index == 1) shrink.addArgs(&.{ "--flatten", "--rereloop", "-Oz", "--reorder-functions" });
        shrink.addArtifactArg(files);
        shrink.addArg("-o");
        const filename = b.fmt("{s}.wasm", .{name});
        image.* = shrink.addOutputFileArg(filename);
        fs_step.dependOn(&b.addInstallBinFile(image.*, filename).step);
        b.addNamedLazyPath(filename, image.*);
    }
    net.entry = .disabled;
    net.rdynamic = true;
    net.stack_size = 128 << 10;
    const minimize = b.addSystemCommand(&.{ wasm_opt, "-Oz", "--strip-debug", "--strip-producers", "--all-features", "--disable-custom-descriptors" });
    minimize.addArtifactArg(net);
    minimize.addArg("-o");
    const net_wasm = minimize.addOutputFileArg("zembed-net.wasm");
    const net_step = b.step("wasm-net", "Build the standalone HTTP planner");
    net_step.dependOn(&b.addInstallBinFile(net_wasm, "zembed-net.wasm").step);
    wasm_step.dependOn(net_step);
    b.addNamedLazyPath("zembed-net.wasm", net_wasm);
    // A consumer installs the module under its own name: `dependency.namedLazyPath("zembed-cell.wasm")`.
    b.addNamedLazyPath("zembed-cell.wasm", cell_wasm);

    // A package that depends on zembed configures only the modules and artifacts above, as
    // ZLS does, so it never reads the tables below or builds the oracle.
    if (!b.isRoot()) return;

    const bridge = b.createModule(.{ .root_source_file = b.path("src/files/bridge.zig") });
    const native_options = b.addOptions();
    native_options.addOption(bool, "sqlite", b.option(bool, "sqlite", "Link the Rust SQLite adapter") orelse false);
    bridge.addOptions("config", native_options);
    bridge.addImport("stores", b.createModule(.{
        .root_source_file = b.path("src/sdk/stores.zig"),
        .imports = &.{.{ .name = "files", .module = volume }},
    }));
    bridge.addImport("files", volume);
    bridge.addImport("shell", shell);
    const jobs_bridge = b.createModule(.{ .root_source_file = b.path("src/kernel/bridge.zig") });
    jobs_bridge.addImport("kernel", kernel);
    jobs_bridge.addImport("utility_jobs", utility_jobs);
    jobs_bridge.addImport("net_kernel", net_kernel);
    const rust = b.addLibrary(.{
        .name = "zembed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bindings/rust/bridge.zig"),
            .target = target,
            .optimize = optimize,
            .pic = !bare_wasm,
            .strip = strip,
            .imports = &.{
                .{ .name = "backend", .module = cell },
                .{ .name = "fs_bridge", .module = bridge },
                .{ .name = "jobs_bridge", .module = jobs_bridge },
                .{ .name = "checkpoint", .module = checkpoint },
                .{ .name = "recovery", .module = recovery },
                .{ .name = "mount_bridge", .module = b.createModule(.{
                    .root_source_file = b.path("src/mount/bridge.zig"),
                    .imports = &.{.{ .name = "mount", .module = shell.import_table.get("mount").? }},
                }) },
                .{ .name = "net_bridge", .module = b.createModule(.{ .root_source_file = b.path("src/net/bridge.zig") }) },
            },
        }),
    });
    rust.link_function_sections = true;
    if (strip and target.result.os.tag == .linux) rust.root_module.unwind_tables = .none;
    rust.bundle_compiler_rt = true;
    b.step("rust", "Build the native Rust bridge").dependOn(&b.addInstallArtifact(rust, .{}).step);

    const check = b.step("check", "Compile everything, run nothing");
    // The examples and simulation already compile their own programs in CI.
    const tools = b.step("check-tools", "Compile the cell, test262 runner and labs");
    check.dependOn(tools);
    tools.dependOn(&zembed_cell.step);
    const hosts = b.step("test-hosts", "Check migration, wasm fleets and typed cells");
    const native_tests = b.step("test-native", "Run corpora, module graphs and benchmark smoke tests");

    inline for (.{ "sdk-parity", "mount-transfer", "shell-transfer" }, .{ "parity", "mount-transfer", "shell-transfer" }) |name, file| {
        const driver = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/sdk/" ++ file ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "sdk", .module = sdk }},
            }),
        });
        b.step(name, "Install the Zig SDK transcript host").dependOn(
            &b.addInstallArtifact(driver, .{}).step,
        );
    }

    const py_files = b.addExecutable(.{ .name = "python-files", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/python/files.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("bench-python-files", "Install the private file comparison host").dependOn(&b.addInstallArtifact(py_files, .{}).step);
    const file_bench = b.addExecutable(.{ .name = "bench-files", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/files.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("bench-files", "Measure the private volume through the Zig SDK").dependOn(
        &b.addRunArtifact(file_bench).step,
    );

    const workload = b.createModule(.{
        .root_source_file = b.path("tests/sdk/examples/programs.zig"),
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    });
    const os_bench = b.addExecutable(.{ .name = "bench-os", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/os/native.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{ .{ .name = "sdk", .module = sdk }, .{ .name = "workload", .module = workload } },
    }) });
    b.step("bench-os", "Install the Linux SDK workload").dependOn(
        &b.addInstallArtifact(os_bench, .{}).step,
    );

    // Each program in examples/, built against the public modules and run.
    const examples = b.step("examples", "Build and run each example");
    const utils = b.addModule("utils", .{
        .root_source_file = b.path("src/utils/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_utils = b.step("test-utils", "Exercise utility input and output limits");
    const utility_sim = b.addExecutable(.{ .name = "utility-jobs", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sim/utils.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kernel", .module = kernel },
            .{ .name = "utility_jobs", .module = utility_jobs },
        },
    }) });
    test_utils.dependOn(&parallel(b.addRunArtifact(utility_sim)).step);
    const install_stage = b.createModule(.{ .root_source_file = b.path("src/utils/install.zig") });
    install_stage.addImport("kernel", kernel);
    const process_sim = b.addExecutable(.{ .name = "utility-process", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sim/utility_process.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kernel", .module = kernel },
            .{ .name = "jobs", .module = utility_jobs },
            .{ .name = "install", .module = install_stage },
        },
    }) });
    test_utils.dependOn(&parallel(b.addRunArtifact(process_sim)).step);
    const transfer = b.addSystemCommand(&.{"node"});
    transfer.addFileArg(b.path("tests/sim/utility_cut.ts"));
    for ([_]bool{ false, true }) |freestanding| {
        const platform = if (freestanding) b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
        }) else b.graph.host;
        const probe = b.addExecutable(.{
            .name = "utility-cut",
            .root_module = b.createModule(.{
                .root_source_file = b.path(if (freestanding)
                    "tests/sim/utility_cut.zig"
                else
                    "tests/sim/utility_writer.zig"),
                .target = platform,
                .optimize = if (freestanding) .ReleaseSmall else .Debug,
                .imports = &.{.{ .name = "utils", .module = b.createModule(.{
                    .root_source_file = b.path("src/utils/root.zig"),
                    .target = platform,
                }) }},
            }),
        });
        if (freestanding) {
            probe.entry = .disabled;
            probe.rdynamic = true;
            probe.stack_size = 256 << 10;
        }
        transfer.addArtifactArg(probe);
    }
    test_utils.dependOn(&transfer.step);
    examples.dependOn(test_utils);
    const shell_tests = b.step("test:shell", "Run private shell transcripts");
    const shell_cuts = b.addExecutable(.{ .name = "shell-cuts", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sim/shell.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "shell", .module = shell }, .{ .name = "files", .module = volume } },
    }) });
    shell_tests.dependOn(&parallel(b.addRunArtifact(shell_cuts)).step);
    check.dependOn(&shell_cuts.step);
    const exchange = parallel(b.addSystemCommand(&.{ "node", "--no-warnings" }));
    exchange.addFileArg(b.path("tests/sim/shell_exchange.mjs"));
    for ([_]bool{ false, true }) |bare| {
        const owner = b.addExecutable(.{ .name = "shell-owner", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/shell_owner.zig"),
            .target = if (bare) b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }) else target,
            .optimize = if (bare) .ReleaseSmall else optimize,
            .imports = &.{.{ .name = "shell", .module = if (bare) wasm_shell else shell }},
        }) });
        if (bare) {
            owner.entry = .disabled;
            owner.rdynamic = true;
        }
        exchange.addArtifactArg(owner);
    }
    shell_tests.dependOn(&exchange.step);
    native_tests.dependOn(shell_tests);
    const probe = b.addExecutable(.{ .name = "shell-probe", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/shell_probe.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    if (target.result.os.tag == .linux) probe.root_module.unwind_tables = .none;
    b.step("shell-probe", "Build the isolated shell driver").dependOn(&b.addInstallArtifact(probe, .{}).step);
    const programs = b.step("test:programs", "Resume a cell after a shared workspace change");
    const test_jobs = b.step("test-jobs", "Simulate job schedules and process loss");
    const schedules = b.addExecutable(.{ .name = "job-schedules", .root_module = b.createModule(.{
        .root_source_file = b.path("specs/core/006-jobs/dst/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kernel", .module = kernel }},
    }) });
    test_jobs.dependOn(&parallel(b.addRunArtifact(schedules)).step);
    const py_jobs = b.addExecutable(.{ .name = "python-jobs", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/python/jobs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kernel", .module = kernel },
            .{ .name = "python_job", .module = b.createModule(.{
                .root_source_file = b.path("src/python/job.zig"),
                .imports = &.{.{ .name = "kernel", .module = kernel }},
            }) },
        },
    }) });
    test_jobs.dependOn(&parallel(b.addRunArtifact(py_jobs)).step);
    const checkpoints = b.step("test:python:restore", "Resume Python file calls in fresh hosts");
    for ([_][]const u8{ "portable", "receipts", "transfer" }) |name| {
        const bare = std.mem.eql(u8, name, "transfer");
        const codec = b.createModule(.{ .root_source_file = b.path("src/python/continuation.zig") });
        const host = b.addExecutable(.{
            .name = b.fmt("python-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/python/{s}.zig", .{name})),
                .target = if (bare) py.root_module.resolved_target.? else b.graph.host,
                .optimize = if (bare) .ReleaseSmall else optimize,
                .imports = &.{.{ .name = "py", .module = codec }},
            }),
        });
        if (bare) {
            host.entry = .disabled;
            host.rdynamic = true;
            host.stack_size = 512 << 10;
            const run = parallel(b.addSystemCommand(&.{"node"}));
            run.addFileArg(b.path("tests/python/transfer.ts"));
            run.addArtifactArg(host);
            checkpoints.dependOn(&run.step);
        } else checkpoints.dependOn(&parallel(b.addRunArtifact(host)).step);
    }
    native_tests.dependOn(checkpoints);
    examples.dependOn(test_jobs);
    const stored_host = b.addExecutable(.{ .name = "sdk-store", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sdk/store.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    stored_host.root_module.linkSystemLibrary("sqlite3", .{});
    b.step("sdk-store", "Install the SQLite recovery host").dependOn(
        &b.addInstallArtifact(stored_host, .{}).step,
    );
    const store_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sdk/store_fuzz.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("fuzz-store", "Fuzz stored file recovery through the Zig SDK").dependOn(&b.addRunArtifact(store_fuzz).step);
    native_tests.dependOn(&b.addRunArtifact(store_fuzz).step);
    const transcripts = [_][]const u8{
        "sdk",  "os",       "files",  "forks",   "python", "pylib", "shell", "programs",
        "jobs", "recovery", "mounts", "network", "store",  "utils",
    };
    const imports = [_]std.Build.Module.Import{
        .{ .name = "zembed", .module = zembed },
        .{ .name = "cell", .module = cell },
        .{ .name = "sdk", .module = sdk },
        .{ .name = "utils", .module = utils },
    };
    for (transcripts ++ [_][]const u8{ "evaluate", "cell", "hello" }) |name| {
        const demo = b.addExecutable(.{
            .name = b.fmt("demo-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &imports,
            }),
        });
        check.dependOn(&demo.step);
        const run = parallel(b.addRunArtifact(demo));
        examples.dependOn(&run.step);
        b.step(demo.name, b.fmt("Run examples/{s}.zig", .{name})).dependOn(&run.step);
    }
    // The parity drivers consume the original executable names and exact stdout.
    for (transcripts) |name| {
        const exe = b.addExecutable(.{
            .name = b.fmt("example-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/sdk/examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &imports,
            }),
        });
        check.dependOn(&exe.step);
        const run = parallel(b.addRunArtifact(exe));
        examples.dependOn(&run.step);
        if (std.mem.eql(u8, name, "utils")) test_utils.dependOn(&run.step);
        if (std.mem.eql(u8, name, "shell")) shell_tests.dependOn(&run.step);
        if (std.mem.eql(u8, name, "programs")) programs.dependOn(&run.step);
        if (std.mem.eql(u8, name, "files"))
            b.top_level_steps.get("sdk-parity").?.step.dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "mounts")) {
            b.step("mounts", "Install the live mount transcript host").dependOn(
                &b.addInstallArtifact(exe, .{}).step,
            );
        }
        if (std.mem.eql(u8, name, "jobs")) {
            b.step("jobs-example", "Install the job transcript host").dependOn(
                &b.addInstallArtifact(exe, .{}).step,
            );
        }
        if (std.mem.eql(u8, name, "recovery")) {
            b.step("example-recovery", "Install the recovery example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        }
    }

    // Each case of tests/js on the engine against its recorded replies, ReleaseSafe whatever the
    // command line's mode, as `cell-metrics` measures it.
    const host_cell = jsCellModule(b, b.graph.host, .ReleaseSafe, realm_stored);
    const host_js = host_cell.import_table.get("js").?;
    // The two processes share no address space or image encoding, only the checkpoint bytes.
    const migration_root = "tests/migration/main.zig";
    const native = hostTool(b, "migration-native", migration_root, &.{.{ .name = "backend", .module = host_cell }});
    const wasi = b.addExecutable(.{ .name = "migration-wasi", .root_module = b.createModule(.{
        .root_source_file = b.path(migration_root),
        .target = cell_wasm_target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
        .imports = &.{.{ .name = "backend", .module = wasm_backend }},
    }) });
    const migration = parallel(b.addSystemCommand(&.{ "node", "--no-warnings" }));
    migration.addFileArg(b.path("tests/migration/check.mjs"));
    migration.addArtifactArg(native);
    migration.addArtifactArg(wasi);
    hosts.dependOn(&migration.step);
    const invalid = b.addWriteFiles();
    const image_test = parallel(b.addSystemCommand(&.{ "node", "--no-warnings" }));
    for ([_][2][]const u8{
        .{ "ClockDuringSetup", "globalThis.created = Date.now()" },
        .{ "RandomDuringSetup", "globalThis.id = Math.random()" },
        .{ "PendingJobs", "queueMicrotask(() => {})" },
    }) |case| {
        const reject = b.addRunArtifact(jsimage);
        _ = reject.addOutputFileArg("realm.img");
        _ = reject.addOutputFileArg("realm.stored");
        reject.addFileArg(b.path("src/cell/prelude.js"));
        _ = reject.addOutputFileArg("prelude.lz");
        reject.addArg("ledger-1");
        reject.addFileArg(invalid.add(case[0], case[1]));
        reject.expectExitCode(1);
        reject.expectStdErrMatch(b.fmt("error: {s}", .{case[0]}));
        image_test.step.dependOn(&reject.step);
    }
    image_test.addFileArg(b.path("tests/migration/image.mjs"));
    // A retained function with more than 255 source positions needs a wide line table.
    var wide: std.ArrayList(u8) = .empty;
    wide.appendSlice(b.allocator, "globalThis.wide = x => {\n") catch @panic("OOM");
    for (0..300) |_| wide.appendSlice(b.allocator, "x++;\n") catch @panic("OOM");
    wide.appendSlice(b.allocator, "return x; };") catch @panic("OOM");
    const setup = [_]std.Build.LazyPath{ b.path("examples/image.js"), invalid.add("wide.js", wide.items) };
    const ledger = buildImages(b, jsimage, &setup, "ledger-1");
    const changed = buildImages(b, jsimage, &setup, "ledger-2");
    for ([_]*std.Build.Module{ ledger.stored, ledger.compressed, changed.stored }, 0..) |image, i| {
        const portable = image == ledger.compressed;
        const platform = if (portable) cell_wasm_target else b.graph.host;
        const mode: std.builtin.OptimizeMode = if (portable) .ReleaseSmall else .Debug;
        const backend = jsCellModule(b, platform, mode, image);
        const exe = b.addExecutable(.{
            .name = b.fmt("example-image-{d}", .{i}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/image.zig"),
                .target = platform,
                .optimize = mode,
                .imports = &.{.{ .name = "cell", .module = backend }},
            }),
        });
        image_test.addArtifactArg(exe);
    }
    examples.dependOn(&image_test.step);
    b.step("test-image", "Exchange custom image snapshots across hosts").dependOn(&image_test.step);
    const library_test = parallel(b.addSystemCommand(&.{ "node", "--no-warnings" }));
    library_test.addFileArg(b.path("tests/lib/run.mjs"));
    library_test.addArg(@tagName(lib));
    library_test.addArtifactArg(zembed_cell);
    library_test.addFileArg(cell_wasm);
    if (lib != .esnext) {
        const entropy = b.addExecutable(.{
            .name = "library-entropy",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/lib/harness/entropy.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "sdk", .module = sdk }},
            }),
        });
        library_test.addArtifactArg(entropy);
    }
    hosts.dependOn(&library_test.step);
    b.step("test-lib", "Check the selected library on native and Wasm").dependOn(&library_test.step);
    const wasm_fleet = parallel(b.addSystemCommand(&.{ "node", "--no-warnings" }));
    wasm_fleet.addFileArg(b.path("tests/migration/fleet.mjs"));
    wasm_fleet.addFileArg(cell_wasm);
    hosts.dependOn(&wasm_fleet.step);
    b.step("migration", "Resume native and Wasm cells across hosts").dependOn(&migration.step);
    const diff_zembed = hostTool(b, "zembed-cell", "src/cell/main.zig", &.{.{ .name = "backend", .module = host_cell }});
    // Stripped, as `zembed-cell` ships, since `cell-metrics` measures it.
    diff_zembed.root_module.strip = true;
    if (b.graph.host.result.os.tag == .linux) diff_zembed.root_module.unwind_tables = .none;
    const pairs = hostTool(b, "type-pairs", "tests/migration/pairs.zig", &.{
        .{ .name = "cell", .module = host_cell },
    });
    tests.typescript(b, diff_zembed, cell_wasm, typed_wasm, pairs, hosts);
    const jsdiff_exe = devTool(b, "jsdiff", "tools/jsdiff.zig", &.{});
    const jsdiff_run = parallel(b.addRunArtifact(jsdiff_exe));
    jsdiff_run.addArtifactArg(diff_zembed);
    jsdiff_run.setCwd(b.path("."));
    if (b.option([]const u8, "jscase", "Run one jsdiff case by name")) |name| jsdiff_run.addArgs(&.{ "--only", name });
    jsdiff_run.addDirectoryArg(b.path("tests/js"));
    jsdiff_run.addArg("--departures");
    jsdiff_run.addFileArg(b.path("tests/js/departures.txt"));
    const jsdiff = b.step("jsdiff", "Run cells on the engine against their recorded replies");
    jsdiff.dependOn(&jsdiff_run.step);

    // The tables of `\p{...}` from the Unicode Character Database.
    if (b.option([]const u8, "ucd", "A directory of Unicode Character Database 17.0.0 files, for the unicode step")) |ucd| {
        const unicode_run = b.addRunArtifact(devTool(b, "unicode", "tools/unicode.zig", &.{}));
        unicode_run.setCwd(b.path("."));
        unicode_run.has_side_effects = true;
        unicode_run.addArgs(&.{ ucd, "src/unicode.bin", "src/mappings.bin" });
        b.step("unicode", "Write src/unicode.bin from the UCD files in -Ducd=DIR").dependOn(&unicode_run.step);
    } else b.step("unicode", "Write src/unicode.bin from the UCD files in -Ducd=DIR").dependOn(&b.addFail("the unicode step needs -Ducd=DIR").step);

    // Run test262 over djs's active set, against tests/test262/zembed-failures.txt, and ES module graphs
    // against their recorded output (tools/jsmod.zig). Both load modules through the engine's
    // linker, which their roots turn on with `zembed_modules`.
    {
        const t262_exe = hostTool(b, "test262", "tools/test262.zig", &.{ .{ .name = "js", .module = host_js }, .{ .name = "cell", .module = host_cell } });
        t262_exe.root_module.link_libc = true;
        tests.javascript(b, t262_exe);
        tools.dependOn(&t262_exe.step);

        const jsmod_exe = hostTool(b, "jsmod", "tools/jsmod.zig", &.{ .{ .name = "js", .module = host_js }, .{ .name = "cell", .module = host_cell } });
        jsmod_exe.root_module.link_libc = true;
        const jsmod_run = parallel(b.addRunArtifact(jsmod_exe));
        jsmod_run.setCwd(b.path("."));
        jsmod_run.addArg("tests/js/modules.txt");
        if (b.option([]const u8, "jsmod-case", "Run one jsmod case by name")) |name| jsmod_run.addArgs(&.{ "--only", name });
        b.step("jsmod", "Run ES module graphs on the engine against their recorded output").dependOn(&jsmod_run.step);
        native_tests.dependOn(&jsmod_run.step);
    }

    // The snapshot reader reads bytes from outside the process, so it is fuzzed past the
    // checksum (src/snapshot_fuzz.zig). `test` runs its corpus once, and an input reads and
    // collects a whole realm, about 100 ms under the fuzzer's coverage, so the search has its own
    // step: zig build fuzz-snapshot --fuzz=N.
    const snapshot_fuzz = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/snapshot_fuzz.zig"), .target = target, .optimize = .ReleaseSafe }) });
    b.step("fuzz-snapshot", "Fuzz the snapshot reader past its checksum: zig build fuzz-snapshot --fuzz[=N]").dependOn(&b.addRunArtifact(snapshot_fuzz).step);
    native_tests.dependOn(&b.addRunArtifact(snapshot_fuzz).step);

    const shell_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/shell/fuzz.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "shell", .module = shell }},
    }) });
    b.step("fuzz-shell", "Fuzz shell admission and execution").dependOn(&b.addRunArtifact(shell_fuzz).step);
    native_tests.dependOn(&b.addRunArtifact(shell_fuzz).step);

    const patch_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/files/patch.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    }) });
    const corpus = b.addRunArtifact(patch_fuzz);
    b.step("fuzz-patch", "Fuzz unified diffs and exact line matches").dependOn(&corpus.step);
    native_tests.dependOn(&corpus.step);
    const py_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/python/fuzz.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "python_vm", .module = b.createModule(.{ .root_source_file = b.path("src/python/root.zig") }) }},
    }) });
    b.step("fuzz-python", "Fuzz Python module admission before execution").dependOn(&b.addRunArtifact(py_fuzz).step);
    native_tests.dependOn(&b.addRunArtifact(py_fuzz).step);
    const net_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/net_kernel.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sdk", .module = sdk },
            .{ .name = "kernel", .module = kernel },
            .{ .name = "net_kernel", .module = net_kernel },
        },
    }) });
    native_tests.dependOn(&b.addRunArtifact(net_tests).step);

    const net_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/network/redirect.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "network", .module = b.createModule(.{
            .root_source_file = b.path("src/net/root.zig"),
        }) }},
    }) });
    const net_corpus = b.addRunArtifact(net_fuzz);
    b.step("fuzz-network", "Fuzz HTTP redirect admission").dependOn(&net_corpus.step);
    native_tests.dependOn(&net_corpus.step);

    const type_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/typescript.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "cell", .module = host_cell }},
    }) });
    const type_corpus = b.addRunArtifact(type_fuzz);
    b.step("fuzz-typescript", "Fuzz type erasure through a cell").dependOn(&type_corpus.step);
    native_tests.dependOn(&type_corpus.step);

    // Tidy: layering, banned APIs, prose, and formatting.
    const tidy_run = parallel(b.addRunArtifact(devTool(b, "tidy", "tools/tidy.zig", &.{})));
    tidy_run.setCwd(b.path("."));
    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("tools"), b.path("tests"), b.path("bench"), b.path("examples") }, .check = true });
    const tidy = b.step("tidy", "Check layering, banned APIs, prose, and formatting");
    tidy.dependOn(&tidy_run.step);
    tidy.dependOn(&fmt.step);

    // The two checks Uphill scores in its testing category (.agents/uphill/uphill.yaml).
    const conventions_run = b.addRunArtifact(devTool(b, "conventions", "tools/conventions.zig", &.{}));
    conventions_run.setCwd(b.path("."));
    conventions_run.has_side_effects = true;
    b.step("conventions", "Write the unit-test check as Uphill metric lines").dependOn(&conventions_run.step);

    // Spec, lab, mutate, mutants, trace.
    const graph_mod = b.createModule(.{ .root_source_file = b.path("tools/graph.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    const tlc_exe = devTool(b, "tlc", "tools/tlc.zig", &.{});
    const mutate_exe = devTool(b, "mutate", "tools/mutate.zig", &.{});
    const trace_exe = devTool(b, "trace", "tools/trace.zig", &.{});
    const spec = b.step("spec", "Model-check every packet and require each config's verdict");
    const lab = b.step("lab", "Walk each stateful part along its model's state graph");
    const mutate = b.step("mutate", "Plant each recorded bug and require a check to catch it");
    const trace = b.step("trace", "Require every law to have an invariant, a mutation, and a test");
    const mutants = b.step("mutants", "Plant each packet's bugs in a copy of the tree and require each one's integration check to catch it");
    const only_packets = b.option([]const u8, "packets", "Check only these packets, comma separated, with sim-NAME for a simulation's planted bugs (default all)");
    const only_rows = b.option([]const u8, "rows", "Check only these check.tsv rows and lab walks, comma separated (default all)");
    const mutate_shard = parseShard(b.option([]const u8, "mutate-shard", "Plant only bugs I, I+N, I+2N, and so on, as I/N (default 0/1)") orelse "0/1");
    var last_tree_run: ?*std.Build.Step.Run = null;
    // Host grants have a verdict table but no engine step or state-graph lab.
    if (selected(only_packets, "sandbox")) {
        _ = modelCheck(b, .{ .step = spec, .exe = tlc_exe, .java = java, .jar = tla2tools, .dir = "specs/javascript/032-sandbox/tla", .labs = &.{}, .spec = "Sandbox", .full = full, .rows = only_rows });
    }
    for (models) |model| {
        if (!selected(only_packets, model.name)) continue;
        _ = modelCheck(b, .{
            .step = spec,
            .exe = tlc_exe,
            .java = java,
            .jar = tla2tools,
            .dir = b.pathJoin(&.{ model.dir, "tla" }),
            .labs = &.{},
            .spec = capitalized(b, model.name),
            .full = full,
            .rows = only_rows,
        });
        const run = parallel(b.addRunArtifact(trace_exe));
        run.setCwd(b.path("."));
        run.addArgs(&.{ model.dir, "--model" });
        trace.dependOn(&run.step);
    }
    for (packets) |packet| {
        if (!selected(only_packets, packet.name)) continue;
        const dir = b.pathJoin(&.{ packet.dir, "tla" });
        // TLC dumps each lab config's graph while it checks the config's row.
        const dumps = modelCheck(b, .{ .step = spec, .exe = tlc_exe, .java = java, .jar = tla2tools, .dir = dir, .labs = packet.labs, .spec = capitalized(b, packet.name), .full = full, .rows = only_rows });

        const lab_exe = b.addExecutable(.{
            .name = b.fmt("{s}_lab", .{packet.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/labs/{s}_lab.zig", .{packet.name})),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
                .imports = &.{
                    .{ .name = packet.name, .module = b.createModule(.{ .root_source_file = b.path(packet.module), .target = b.graph.host, .optimize = .ReleaseSafe }) },
                    .{ .name = "graph", .module = graph_mod },
                },
            }),
        });
        tools.dependOn(&lab_exe.step);
        // The check script gets each lab's graph and arguments, in the order of `labs`.
        var lab_check: std.ArrayList([]const u8) = .empty;
        lab_check.appendSlice(b.allocator, &.{ b.fmt("tests/labs/{s}_check.sh", .{packet.name}), b.graph.zig_exe }) catch @panic("OOM");
        const tree_run = b.addRunArtifact(mutate_exe);
        tree_run.setCwd(b.path("."));
        tree_run.addArgs(&.{ b.fmt("{s}/mutations.json", .{dir}), "--tree", b.graph.zig_exe, "--shard", b.fmt("{d}/{d}", .{ mutate_shard.index, mutate_shard.count }) });
        tree_run.has_side_effects = true;
        // One tree copy at a time: every packet's run writes `/tmp/zembed-mutant-tree`.
        if (last_tree_run) |prev| tree_run.step.dependOn(&prev.step);
        last_tree_run = tree_run;
        mutants.dependOn(&tree_run.step);

        for (packet.labs, dumps) |config, dump| {
            const graph = b.fmt("/tmp/zembed-graph-{s}.dot", .{config.config});
            const lab_run = parallel(b.addRunArtifact(lab_exe));
            lab_run.setName(b.fmt("lab {s}", .{config.config}));
            lab_run.addArg(graph);
            lab_run.addArgs(config.args);
            lab_run.step.dependOn(dump);
            if ((full or !config.deep) and selected(only_rows, config.config)) lab.dependOn(&lab_run.step);

            lab_check.append(b.allocator, graph) catch @panic("OOM");
            lab_check.appendSlice(b.allocator, config.args) catch @panic("OOM");
        }
        _ = plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}/mutations.json", .{dir}), .name = packet.name, .check = lab_check.items, .after = dumps, .shard = mutate_shard });

        const trace_run = parallel(b.addRunArtifact(trace_exe));
        trace_run.setCwd(b.path("."));
        trace_run.addArg(packet.dir);
        trace.dependOn(&trace_run.step);
    }

    // Lean proofs of what the models check only within bounds. Each file must check with no
    // output, so a `sorry` or a warning fails as an error does, and each planted bug must break
    // its proof. The proof's executable model then answers generated runs that the lab compares
    // with the Zig core (tests/labs/fuel_lab.zig).
    const proofs = b.step("proofs", "Check the Lean proofs, require each planted bug to break one, and compare the model with the core");
    if (b.option([]const u8, "lean", "Lean 4 for the proofs step")) |lean_exe| {
        // Forks and network have Zig labs, so their TLC rows belong to packets instead of models.
        const core_proofs = models ++ [_]Model{
            file_model,
            recovery_model,
            .{ .name = "forks", .dir = "specs/core/007-forks" },
            .{ .name = network.name, .dir = network.dir },
        };
        for (core_proofs) |model| {
            const file = b.fmt("{s}/lean/{s}.lean", .{ model.dir, capitalized(b, model.name) });
            _ = plantAll(b, .{
                .step = proofs,
                .exe = mutate_exe,
                .table = b.pathJoin(&.{ model.dir, "lean/mutations.json" }),
                .name = b.fmt("proofs-{s}", .{model.name}),
                .check = &.{ "specs/javascript/018-cells/lean/proofs_check.sh", lean_exe, file },
                .after = &.{},
                .shard = mutate_shard,
            });
        }
        _ = plantAll(b, .{
            .step = proofs,
            .exe = mutate_exe,
            .table = "specs/javascript/032-sandbox/lean/mutations.json",
            .name = "proofs-sandbox",
            .check = &.{ "specs/javascript/018-cells/lean/proofs_check.sh", lean_exe, "specs/javascript/032-sandbox/lean/Sandbox.lean" },
            .after = &.{},
            .shard = mutate_shard,
        });
        _ = plantAll(b, .{
            .step = proofs,
            .exe = mutate_exe,
            .table = "specs/core/008-mounts/lean/proofs.mutations.json",
            .name = "proofs-mounts",
            .check = &.{
                "specs/javascript/018-cells/lean/proofs_check.sh",
                lean_exe,
                "specs/core/008-mounts/lean/Mounts.lean",
            },
            .after = &.{},
            .shard = mutate_shard,
        });
        const execution = "specs/javascript/018-cells/lean/Execution.lean";
        const register_lab = parallel(b.addSystemCommand(&.{ lean_exe, "--run" }));
        register_lab.addFileArg(b.path(execution));
        register_lab.addArtifactArg(diff_zembed);
        register_lab.expectStdOutEqual("Register lab: 144 cells matched the stack model\n");
        proofs.dependOn(&register_lab.step);
        _ = plantAll(b, .{
            .step = proofs,
            .exe = mutate_exe,
            .table = "specs/javascript/018-cells/lean/execution.mutations.json",
            .name = "proofs-execution",
            .check = &.{ "specs/javascript/018-cells/lean/proofs_check.sh", lean_exe, execution },
            .after = &.{},
            .shard = mutate_shard,
        });
        const proved = parallel(b.addSystemCommand(&.{ lean_exe, "specs/javascript/018-cells/lean/Fuel.lean" }));
        proved.setCwd(b.path("."));
        proved.addFileInput(b.path("specs/javascript/018-cells/lean/Fuel.lean"));
        proved.expectStdOutEqual("");
        proofs.dependOn(&proved.step);
        _ = plantAll(b, .{ .step = proofs, .exe = mutate_exe, .table = "specs/javascript/018-cells/lean/proofs.mutations.json", .name = "proofs-cellrun", .check = &.{ "specs/javascript/018-cells/lean/proofs_check.sh", lean_exe }, .after = &.{}, .shard = mutate_shard });
        const fuel_lab = b.addExecutable(.{ .name = "fuel_lab", .root_module = b.createModule(.{ .root_source_file = b.path("tests/labs/fuel_lab.zig"), .target = b.graph.host, .optimize = .ReleaseSafe, .imports = &.{.{ .name = "cellrun", .module = b.createModule(.{ .root_source_file = b.path("src/cell/cellrun.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }) }} }) });
        const fuel_run = parallel(b.addRunArtifact(fuel_lab));
        fuel_run.setCwd(b.path("."));
        fuel_run.addArgs(&.{ lean_exe, "specs/javascript/018-cells/lean/Fuel.lean" });
        proofs.dependOn(&fuel_run.step);
        _ = plantAll(b, .{ .step = proofs, .exe = mutate_exe, .table = "specs/javascript/018-cells/lean/fuel.mutations.json", .name = "fuel-cellrun", .check = &.{ "tests/labs/fuel_check.sh", b.graph.zig_exe, lean_exe }, .after = &.{}, .shard = mutate_shard });
    } else proofs.dependOn(&b.addFail("the proofs step needs -Dlean=PATH to Lean 4").step);

    // The deterministic simulation (tests/sim/zembed.zig) over seeds `-Dseed` to `-Dseed + -Dseeds`.
    // A seed alone replays one run with its trace. Without either, it runs `gate_seeds`, or `seeds`
    // with `-Dfull`. Its planted bugs join `mutate` as `sim-zembed`.
    const sim_step = b.step("sim", "Run the deterministic simulation over a range of seeds");
    const cuts = b.addExecutable(.{ .name = "recovery-cuts", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sim/recovery.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "recovery", .module = recovery },
            .{ .name = "kernel", .module = kernel },
        },
    }) });
    const run_cuts = parallel(b.addRunArtifact(cuts));
    sim_step.dependOn(&run_cuts.step);
    b.step("sim-recovery", "Cut every durable job transition").dependOn(&run_cuts.step);
    const sim_seed = b.option(u64, "seed", "First simulation seed (default 0)");
    const sim_seeds = b.option(u64, "seeds", "Seeds to run (default the simulation's, or 1 with -Dseed)");
    const sim_shard = parseShard(b.option([]const u8, "sim-shard", "Run only part I of N of the seeds, as I/N (default 0/1)") orelse "0/1");
    // ReleaseSafe, as shipped, with every safety check: 400 seeds took 79 s with the build on 4
    // cores, where a Debug build took 4 minutes to run them.
    const sim_mode: std.builtin.OptimizeMode = .ReleaseSafe;
    if (selected(only_packets, network.name)) {
        const exe = b.addExecutable(.{ .name = "network_sim", .root_module = b.createModule(.{
            .root_source_file = b.path(network.dir ++ "/dst/run.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{.{ .name = "journal", .module = b.createModule(.{
                .root_source_file = b.path(network.module),
                .target = b.graph.host,
                .optimize = sim_mode,
            }) }},
        }) });
        check.dependOn(&exe.step);
        sim_step.dependOn(&parallel(b.addRunArtifact(exe)).step);
    }
    // Each seed runs one cell five times or so, about 50 ms in Debug. Odd seeds walk the cases of
    // tests/js, so 200 seeds reach the first 100. `mutate_seeds` covers each planted bug's first
    // failing seed about twice over.
    const Sim = struct { seeds: u64, gate_seeds: u64, mutate_seeds: u64, tables: []const []const u8 };
    const sim: Sim = .{ .seeds = 4000, .gate_seeds = 400, .mutate_seeds = 200, .tables = &.{
        "tests/sim/zembed",
        "specs/javascript/018-cells/dst/zembed_cell",
        "tests/sim/zembed_engine",
        "tests/sim/zembed_strings",
        "tests/sim/zembed_run",
        "tests/sim/zembed_gc",
    } };
    {
        const sim_cell = jsCellModule(b, b.graph.host, sim_mode, realm_stored);
        sim_cell.link_libc = true;
        const exe = b.addExecutable(.{ .name = "zembed_sim", .root_module = b.createModule(.{ .root_source_file = b.path("tests/sim/zembed.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{
            .{ .name = "js", .module = sim_cell.import_table.get("js").? },
            .{ .name = "cell", .module = sim_cell },
            .{ .name = "jsgen", .module = b.createModule(.{ .root_source_file = b.path("tools/jsgen.zig"), .target = b.graph.host, .optimize = sim_mode }) },
        } }) });
        check.dependOn(&exe.step);
        const first = sim_seed orelse 0;
        const count = sim_seeds orelse if (sim_seed != null) 1 else if (full) sim.seeds else sim.gate_seeds;
        // Shard I of N runs the Ith of N equal parts of the range, the last one shorter.
        const chunk = std.math.divCeil(u64, count, sim_shard.count) catch unreachable;
        const skip = @min(count, chunk * sim_shard.index);
        // Three workers share one full-run binary. The build runner limits concurrency with -j.
        const length = @min(chunk, count - skip);
        if (length == 0) std.debug.panic("empty simulation shard", .{});
        const batch = if (full) std.math.divCeil(u64, length, 3) catch unreachable else length;
        var start: u64 = 0;
        while (start < length) {
            const size = @min(batch, length - start);
            const run = b.addRunArtifact(exe);
            run.setCwd(b.path("."));
            run.addArg(b.fmt("{d}", .{first + skip + start}));
            run.addArg(b.fmt("{d}", .{size}));
            if (sim_seed != null and sim_seeds == null) {
                run.addArg("--trace");
                run.has_side_effects = true;
            } else _ = parallel(run);
            // The network packet's integration mutants need only the hop schedules.
            if (!std.mem.eql(u8, only_packets orelse "", network.name)) sim_step.dependOn(&run.step);
            start += size;
        }
        tests.simulation(b, exe, sim_step);
        var offset: u32 = 0;
        if (selected(only_packets, "sim-zembed")) for (sim.tables, 0..) |table, index| {
            const sim_check: []const []const u8 = &.{ "tests/sim/zembed_check.sh", b.graph.zig_exe, "0", b.fmt("{d}", .{sim.mutate_seeds}) };
            offset += plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}.mutations.json", .{table}), .name = b.fmt("sim-{s}", .{std.fs.path.basename(table)}), .check = sim_check, .after = &.{}, .shard = mutate_shard, .clean = index == 0, .offset = offset });
            // The first table's clean run occupies a slot before the next table's bugs.
            if (index == 0) offset += 1;
        };
    }

    // Sizes against bench/budgets.zon: the stripped ReleaseSafe cell and the wasm module.
    const budget_cell = if (target.query.isNative()) diff_zembed else cross: {
        const backend = jsCellModule(b, target, .ReleaseSafe, realm_stored);
        const exe = b.addExecutable(.{
            .name = "zembed-cell-budget",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/cell/main.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
                .strip = true,
                .imports = &.{.{ .name = "backend", .module = backend }},
            }),
        });
        if (target.result.os.tag == .linux) exe.root_module.unwind_tables = .none;
        break :cross exe;
    };
    const budget_run = parallel(b.addRunArtifact(devTool(b, "budget", "bench/budget.zig", &.{})));
    budget_run.addFileArg(b.path("bench/budgets.zon"));
    budget_run.addArg("cell_bytes");
    budget_run.addArtifactArg(budget_cell);
    budget_run.addArg("wasm_bytes");
    budget_run.addFileArg(cell_wasm);
    budget_run.addArg("typed_wasm_bytes");
    budget_run.addFileArg(typed_wasm);
    budget_run.addArg("fs_wasm_bytes");
    budget_run.addFileArg(volumes[0]);
    budget_run.addArg("sh_wasm_bytes");
    budget_run.addFileArg(volumes[1]);
    budget_run.addArg("store_wasm_bytes");
    budget_run.addFileArg(volumes[2]);
    budget_run.addArg("recovery_wasm_bytes");
    budget_run.addFileArg(recovery_base);
    const budget = b.step("budget", "Check the sizes of zembed-cell and zembed-cell.wasm against bench/budgets.zon");
    budget.dependOn(&budget_run.step);

    // The cell metrics: the same cells on the engine and, with -Dcell-metrics-djs= and
    // -Dcell-metrics-ibex=, djs and ibex, written as metric lines that Uphill scores. The
    // cells build ReleaseSafe and stripped, as `zembed-cell` ships, whatever the command line's mode.
    const runner = hostTool(b, "cell-metrics", "bench/cells.zig", &.{});
    const snap = hostTool(b, "cell-snap", "bench/cell_snap.zig", &.{.{ .name = "backend", .module = host_cell }});
    const binaries = b.step("metric-tools", "Install the programs Uphill runs in paired rounds");
    for ([_]*std.Build.Step.Compile{ runner, diff_zembed, snap }) |exe| {
        binaries.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    binaries.dependOn(wasm_step);
    binaries.dependOn(typed_step);
    const cell_metrics_run = b.addRunArtifact(runner);
    const metrics = b.addRunArtifact(runner);
    const bench = b.addRunArtifact(runner);
    const smoke = parallel(b.addRunArtifact(runner));
    for ([_]*std.Build.Step.Run{ cell_metrics_run, metrics, bench, smoke }) |run| {
        run.addArg("--zembed");
        run.addArtifactArg(diff_zembed);
        run.addArg("--snap");
        run.addArtifactArg(snap);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
    }
    metrics.addArg("--execution");
    metrics.addFileArg(cell_wasm);
    b.step("bench-metrics", "Time native and Wasm benchmarks for Uphill").dependOn(&metrics.step);
    bench.addArgs(&.{ "--bench", "3" });
    bench.addPassthruArgs();
    b.step("bench", "Compare workload time and peak memory on local JS engines").dependOn(&bench.step);
    smoke.addArgs(&.{ "--bench", "1" });
    native_tests.dependOn(&smoke.step);
    const density = hostTool(b, "cell-memory", "bench/memory.zig", &.{.{ .name = "backend", .module = host_cell }});
    const measure = b.addRunArtifact(density);
    measure.addArg(b.option([]const u8, "cells", "Number of concurrent cells") orelse "100");
    measure.has_side_effects = true;
    b.step("cell-memory", "Measure live cell fleets on Linux").dependOn(&measure.step);
    if (b.graph.host.result.os.tag == .linux and b.graph.host.result.cpu.arch == .x86_64) {
        const fleet = parallel(b.addRunArtifact(density));
        fleet.addArg("512");
        native_tests.dependOn(&fleet.step);
    }
    cell_metrics_run.addArgs(&.{ "--djs", b.option([]const u8, "cell-metrics-djs", "djs CLI binary for the cell metrics") orelse "" });
    cell_metrics_run.addArgs(&.{ "--ibex", b.option([]const u8, "cell-metrics-ibex", "ibex CLI binary for the cell metrics") orelse "" });
    cell_metrics_run.addArg("--wasm");
    cell_metrics_run.addPrefixedFileArg("zembed=", cell_wasm);
    cell_metrics_run.addArgs(&.{ "--wasm", b.fmt("djs={s}", .{b.option([]const u8, "cell-metrics-djs-wasm", "djs's shipped wasm module for the cell metrics") orelse ""}) });
    b.step("cell-metrics", "Measure cells on the engine, djs, and ibex for Uphill").dependOn(&cell_metrics_run.step);

    const verify = b.step("verify", "Compile everything and run the integration checks");
    const slices = b.addExecutable(.{ .name = "python-slices", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sim/python.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "python_vm", .module = b.createModule(.{ .root_source_file = b.path("src/python/root.zig") }) }},
    }) });
    const py_sim = b.step("sim-python", "Compare sliced Python execution with single steps");
    py_sim.dependOn(&parallel(b.addRunArtifact(slices)).step);
    sim_step.dependOn(py_sim);
    for ([_]*std.Build.Step{ check, hosts, native_tests, examples, jsdiff, sim_step, tidy, trace, wasm_step, budget }) |s| verify.dependOn(s);
    tests.groups(b, wasm_opt);
}

/// The cell on the engine for `target`, with the realm image it restores.
fn jsCellModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, realm_image: *std.Build.Module) *std.Build.Module {
    const js = b.createModule(.{ .root_source_file = b.path("src/zembed.zig"), .target = target, .optimize = optimize });
    const cellrun = b.createModule(.{ .root_source_file = b.path("src/cell/cellrun.zig"), .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = b.path("src/cell/cell.zig"),
        .target = target,
        .optimize = optimize,
        // Linux cells use the kernel directly. Other hosts read clocks and entropy through libc.
        .link_libc = target.result.os.tag != .linux,
        .imports = &.{
            .{ .name = "js", .module = js },
            .{ .name = "realm_image", .module = realm_image },
            .{ .name = "cellrun", .module = cellrun },
        },
    });
}

/// A cell as a wasm32-wasi reactor, with fx's size flags, through `wasm-opt -Oz`.
fn cellWasm(
    b: *std.Build,
    wasm_opt: []const u8,
    backend: *std.Build.Module,
    pack: *std.Build.Step.Compile,
    mode: enum { plain, typed, timed },
    custom: bool,
    lib: Library,
) std.Build.LazyPath {
    const cell_wasm = b.addExecutable(.{
        .name = "zembed-cell",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cell/wasm.zig"),
            .target = backend.resolved_target,
            .optimize = .ReleaseSmall,
            .imports = &.{.{ .name = "backend", .module = backend }},
        }),
    });
    const features = b.addOptions();
    features.addOption(bool, "custom_image", custom);
    features.addOption(u32, "lib", @backingInt(lib));
    features.addOption(bool, "typescript", mode != .plain);
    features.addOption(bool, "timed", mode == .timed);
    cell_wasm.root_module.addOptions("features", features);
    cell_wasm.root_module.addImport("js", backend.import_table.get("js").?);
    const stack = 16 << 20;
    cell_wasm.stack_size = stack;
    features.addOption(u32, "data_start", stack);
    cell_wasm.root_module.single_threaded = true;
    cell_wasm.root_module.strip = true;
    cell_wasm.root_module.unwind_tables = .none;
    cell_wasm.entry = .disabled;
    cell_wasm.rdynamic = true;
    cell_wasm.wasi_exec_model = .reactor;
    // Repeat size passes to a fixed point. The typed SDK saves another 1,496 bytes.
    const run = b.addSystemCommand(&.{
        wasm_opt,                            "-Oz",                             "--converge",              "--strip-debug",       "--strip-producers",
        "--enable-bulk-memory-opt",          "--enable-call-indirect-overlong", "--enable-extended-const", "--enable-multivalue", "--enable-mutable-globals",
        "--enable-nontrapping-float-to-int", "--enable-sign-ext",               "--reorder-functions",
    });
    run.addArtifactArg(cell_wasm);
    run.addArg("-o");
    const packed_module = b.addRunArtifact(pack);
    packed_module.addArg(b.fmt("{d}", .{stack}));
    packed_module.addFileArg(run.addOutputFileArg("zembed-cell.wasm"));
    return packed_module.addOutputFileArg("zembed-cell.wasm");
}

/// One packet's verdict table for `modelCheck`.
const Verdicts = struct {
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    java: []const u8,
    jar: ?[]const u8,
    /// `specs/<series>/<chapter>/tla`, from the repository root.
    dir: []const u8,
    /// The configs whose state graphs the packet's lab walks.
    labs: []const Lab,
    /// The packet's TLA+ spec name, such as `Jobs`.
    spec: []const u8,
    /// Whether `step` also checks the rows marked `deep`.
    full: bool,
    /// The configs `step` checks, comma separated, or null for every row.
    rows: ?[]const u8,
};

fn utilityModule(b: *std.Build, shell: *std.Build.Module) *std.Build.Module {
    const adapter = b.createModule(.{ .root_source_file = b.path("src/utils/jobs.zig") });
    inline for (.{ "kernel", "utils" }) |name| {
        adapter.addImport(name, shell.import_table.get(name).?);
    }
    return adapter;
}

fn shellModule(b: *std.Build, volume: *std.Build.Module, kernel: *std.Build.Module) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path("src/shell/root.zig") });
    module.addImport("mount", b.createModule(.{ .root_source_file = b.path("src/mount/root.zig") }));
    module.addImport("files", volume);
    module.addImport("kernel", kernel);
    module.addImport("utils", b.createModule(.{ .root_source_file = b.path("src/utils/root.zig") }));
    return module;
}

/// One step per row of the packet's `check.tsv` (`tools/tlc.zig --config`), so the build runner
/// model-checks every config beside the others. Returns the step that dumps each lab config's
/// graph to `/tmp/zembed-graph-<config>.dot`, in the order of `labs`: the config's row, which
/// then runs TLC once for both, or a plain dump for a lab config without a row. The table is
/// read here, so a changed table configures the build again.
fn modelCheck(b: *std.Build, verdicts: Verdicts) []const *std.Build.Step {
    const table_path = b.fmt("{s}/check.tsv", .{verdicts.dir});
    b.dependOnFileContents(b.path(table_path));
    const path = b.root.joinString(b.allocator, table_path) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20)) catch |err| std.debug.panic("{s}: {t}", .{ table_path, err });
    const jar = verdicts.jar orelse "missing: pass -Dtla2tools= or set TLA2TOOLS_JAR";
    const dumps = b.allocator.alloc(?*std.Build.Step, verdicts.labs.len) catch @panic("OOM");
    @memset(dumps, null);
    var rows: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next();
        const config = fields.next() orelse std.debug.panic("{s}: a row without a config: {s}", .{ table_path, line });
        _ = fields.next();
        const deep = if (fields.next()) |mark| std.mem.eql(u8, mark, "deep") else false;
        const run = parallel(b.addRunArtifact(verdicts.exe));
        run.setName(b.fmt("tlc {s}", .{config}));
        run.addArgs(&.{ verdicts.java, jar, "--config", config });
        for (verdicts.labs, dumps) |lab, *dump| if (std.mem.eql(u8, lab.config, config)) {
            run.addArgs(&.{ "--dump", b.fmt("/tmp/zembed-graph-{s}", .{config}) });
            dump.* = &run.step;
        };
        run.addArg(verdicts.dir);
        if ((verdicts.full or !deep) and selected(verdicts.rows, config)) verdicts.step.dependOn(&run.step);
        rows += 1;
    }
    std.debug.assert(rows > 0);
    const steps = b.allocator.alloc(*std.Build.Step, verdicts.labs.len) catch @panic("OOM");
    for (verdicts.labs, dumps, steps) |lab, row, *step| step.* = row orelse plain: {
        const dump = parallel(b.addSystemCommand(&.{ verdicts.java, "-XX:+UseParallelGC", "-cp", jar, "tlc2.TLC", "-workers", "1", "-cleanup", "-metadir", b.fmt("/tmp/zembed-lab-{s}", .{lab.config}), "-dump", "dot,actionlabels", b.fmt("/tmp/zembed-graph-{s}", .{lab.config}), "-config", b.fmt("{s}.cfg", .{lab.config}), b.fmt("{s}.tla", .{verdicts.spec}) }));
        dump.setName(b.fmt("tlc dump {s}", .{lab.config}));
        dump.setCwd(b.path(verdicts.dir));
        break :plain &dump.step;
    };
    return steps;
}

/// Whether `name` is in the comma-separated `list`, where no list selects every name.
fn selected(list: ?[]const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    var names = std.mem.tokenizeScalar(u8, list orelse return true, ',');
    while (names.next()) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

/// One table of planted bugs for `plantAll`: the check its mutants must fail, and the steps the
/// check needs first, such as the TLC dumps a lab walks.
const Planted = struct {
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    /// A `mutations.json`, from the repository root.
    table: []const u8,
    /// The table's name in step names, such as `jobs` or `sim-zembed`.
    name: []const u8,
    check: []const []const u8,
    after: []const *std.Build.Step,
    shard: Shard,
    /// Whether to run the check on the unpatched tree. Tables that share one check run it once.
    clean: bool = true,
    /// The bugs of earlier tables that share the shard count, so a shard plants one bug of all
    /// of them rather than one of each.
    offset: u32 = 0,
};

/// `-Dmutate-shard` and `-Dsim-shard`: parts `index`, `index + count`, and so on.
const Shard = struct { index: u32, count: u32 };

fn parseShard(text: []const u8) Shard {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse std.debug.panic("shard {s}: expected I/N", .{text});
    const index = std.fmt.parseInt(u32, text[0..slash], 10) catch std.debug.panic("shard {s}: expected I/N", .{text});
    const count = std.fmt.parseInt(u32, text[slash + 1 ..], 10) catch std.debug.panic("shard {s}: expected I/N", .{text});
    if (count == 0 or index >= count) std.debug.panic("shard {s}: I must be below N", .{text});
    return .{ .index = index, .count = count };
}

/// The table's clean check and one step per mutation (`tools/mutate.zig`), so the build runner
/// runs every mutant beside the others. `mutate` fails when either fails, so a caught mutant
/// never passes on a check that fails unpatched. The table is read here, so a changed table
/// configures the build again.
fn plantAll(b: *std.Build, planted: Planted) u32 {
    std.debug.assert(planted.check.len > 0);
    b.dependOnFileContents(b.path(planted.table));
    const path = b.root.joinString(b.allocator, planted.table) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20)) catch |err| std.debug.panic("{s}: {t}", .{ planted.table, err });
    const Table = struct { code: []const struct { id: []const u8 } };
    const table = std.json.parseFromSliceLeaky(Table, b.allocator, text, .{ .ignore_unknown_fields = true }) catch |err| std.debug.panic("{s}: {t}", .{ planted.table, err });
    std.debug.assert(table.code.len > 0);

    const clean = parallel(b.addRunArtifact(planted.exe));
    clean.setName(b.fmt("mutate {s} unpatched", .{planted.name}));
    clean.setCwd(b.path("."));
    clean.addArgs(&.{ planted.table, "--clean" });
    clean.addArgs(planted.check);
    for (planted.after) |step| clean.step.dependOn(step);
    // The unpatched check counts as one bug after the last, so a shard of two splits it from
    // the first bug.
    const bugs: u32 = @intCast(table.code.len);
    const count = planted.shard.count;
    if (planted.clean and (planted.offset + bugs) % count == planted.shard.index) planted.step.dependOn(&clean.step);
    for (table.code, 0..) |mutation, index| {
        if ((planted.offset + index) % count != planted.shard.index) continue;
        const run = parallel(b.addRunArtifact(planted.exe));
        run.setName(b.fmt("mutate {s} {s}", .{ planted.name, mutation.id }));
        run.setCwd(b.path("."));
        run.addArgs(&.{ planted.table, "--index", b.fmt("{d}", .{index}) });
        run.addArgs(planted.check);
        for (planted.after) |step| run.step.dependOn(step);
        planted.step.dependOn(&run.step);
    }
    return bugs;
}

/// `run` as a check that runs every time, beside other steps. A run step that inherits stdio
/// holds the build runner's stderr lock until its process exits (`lib/compiler/Maker/Step/Run.zig`
/// in Zig 0.17.1), so checks ran one at a time. This one pipes stderr, which the runner prints
/// when the step ends, and drops stdout.
fn parallel(run: *std.Build.Step.Run) *std.Build.Step.Run {
    run.has_side_effects = true;
    run.expectExitCode(0);
    return run;
}

/// A tool that checks or drives others, built Debug for the host: it builds in seconds, and none
/// of them is CPU-bound.
fn devTool(b: *std.Build, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = b.graph.host, .optimize = .Debug, .imports = imports }),
    });
}

/// A tool whose own speed is measured or matters, built ReleaseSafe for the host.
fn hostTool(b: *std.Build, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = b.graph.host, .optimize = .ReleaseSafe, .imports = imports }),
    });
}

fn capitalized(b: *std.Build, name: []const u8) []const u8 {
    const out = b.allocator.dupe(u8, name) catch @panic("out of memory");
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}
